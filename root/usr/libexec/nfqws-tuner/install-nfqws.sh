#!/bin/sh
# Self-deployer for nfqws (bol-van/zapret) and OpenWrt runtime dependencies.
#
# Usage: install-nfqws.sh [--force] [--deps-only] [--url <tarball_url>]
# Works on OpenWrt 25.x (apk) and 23.05/24.10 (opkg), all zapret Linux arches.
set -e

FORCE=0
DEPS_ONLY=0
CUSTOM_URL=""
FALLBACK_TAG="v72.13"
LOCK="/var/lock/nfqws-install.lock"

while [ $# -gt 0 ]; do
	case "$1" in
		--force) FORCE=1 ;;
		--deps-only) DEPS_ONLY=1 ;;
		--url) shift; CUSTOM_URL="$1" ;;
	esac
	shift
done

BIN=$(uci -q get nfqws.main.nfqws_bin || true); BIN=${BIN:-/usr/bin/nfqws}
[ -n "$CUSTOM_URL" ] || CUSTOM_URL=$(uci -q get nfqws.main.zapret_url || true)

log() {
	printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"
	logger -t nfqws-install "$*" 2>/dev/null || true
}

exec 8>"$LOCK"
flock -n 8 || { log "ERROR: another nfqws installation is already running"; exit 1; }

# Try normal curl first (uses router proxy/VPN if GitHub is blocked), then direct WAN as nobody.
fetch() {
	local url="$1" out="$2" tout="${3:-60}"
	if curl -fsSL --connect-timeout 10 -m "$tout" -o "$out" "$url" 2>/dev/null; then
		return 0
	fi
	if command -v start-stop-daemon >/dev/null 2>&1; then
		start-stop-daemon -S -p /var/run/nfqws-install.nopid -c nobody:nogroup \
			-x /usr/bin/curl -- -fsSL --connect-timeout 10 -m "$tout" -o "$out" "$url" 2>/dev/null && return 0
	fi
	return 1
}

install_deps() {
	local missing=""
	command -v nft >/dev/null 2>&1 || missing="$missing nftables"
	command -v curl >/dev/null 2>&1 || missing="$missing curl"
	command -v jsonfilter >/dev/null 2>&1 || missing="$missing jsonfilter"
	command -v ucode >/dev/null 2>&1 || missing="$missing rpcd-mod-ucode"
	if [ ! -e /sys/module/nft_queue ] && ! ls /lib/modules/*/nft_queue.ko* >/dev/null 2>&1; then
		missing="$missing kmod-nft-queue"
	fi
	if [ ! -f /etc/ssl/certs/ca-certificates.crt ] && [ ! -d /etc/ssl/certs ]; then
		missing="$missing ca-bundle"
	fi
	[ -n "$missing" ] || { log "Dependencies OK"; return 0; }

	log "Installing missing packages:$missing"
	if command -v apk >/dev/null 2>&1; then
		apk update || log "WARNING: apk update failed, continuing with local cache"
		# shellcheck disable=SC2086
		apk add $missing
	elif command -v opkg >/dev/null 2>&1; then
		opkg update || log "WARNING: opkg update failed, continuing with local cache"
		# shellcheck disable=SC2086
		opkg install $missing
	else
		log "ERROR: neither apk nor opkg found; install manually:$missing"
		return 1
	fi
	log "Dependencies installed"
}

detect_arches() {
	local m elf_class="" elf_end=""
	m=$(uname -m)
	if [ -r /bin/sh ] && command -v dd >/dev/null 2>&1 && command -v hexdump >/dev/null 2>&1; then
		elf_class=$(dd if=/bin/sh bs=1 skip=4 count=1 2>/dev/null | hexdump -e '1/1 "%02x"')
		elf_end=$(dd if=/bin/sh bs=1 skip=5 count=1 2>/dev/null | hexdump -e '1/1 "%02x"')
	fi
	case "$m" in
		x86_64|amd64) echo "linux-x86_64" ;;
		i386|i486|i586|i686) echo "linux-x86" ;;
		aarch64|arm64) echo "linux-arm64 linux-arm" ;;
		armv*|arm) echo "linux-arm" ;;
		mips64*)
			if [ "$elf_end" = "01" ]; then echo "linux-mipsel linux-mips64"
			else echo "linux-mips64 linux-mips"; fi ;;
		mips*)
			if [ "$elf_end" = "01" ]; then echo "linux-mipsel linux-lexra"
			else echo "linux-mips"; fi ;;
		ppc*) echo "linux-ppc" ;;
		*) echo "linux-$m" ;;
	esac
}

install_deps
[ "$DEPS_ONLY" = 1 ] && exit 0

if [ "$FORCE" != 1 ] && [ -x "$BIN" ]; then
	ver=$("$BIN" --version 2>&1 | head -n 1 || true)
	if [ -n "$ver" ]; then
		log "nfqws already installed at $BIN ($ver). Use --force to reinstall/update."
		exit 0
	fi
fi

TMP="/tmp/nfqws-install.$$"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM
mkdir -p "$TMP"

TAG="$FALLBACK_TAG"
TAR_URL=""
SHA_URL=""
TAR_NAME=""

if [ -n "$CUSTOM_URL" ]; then
	TAR_URL="$CUSTOM_URL"
	TAR_NAME=$(basename "$CUSTOM_URL")
	log "Using custom tarball URL: $TAR_URL"
else
	log "Querying latest bol-van/zapret release..."
	if fetch "https://api.github.com/repos/bol-van/zapret/releases/latest" "$TMP/rel.json" 15; then
		t=$(jsonfilter -i "$TMP/rel.json" -e '@.tag_name' 2>/dev/null || true)
		[ -n "$t" ] && TAG="$t"
	else
		log "GitHub API unavailable, falling back to $FALLBACK_TAG"
	fi
	TAR_NAME="zapret-${TAG}-openwrt-embedded.tar.gz"
	TAR_URL="https://github.com/bol-van/zapret/releases/download/${TAG}/${TAR_NAME}"
	SHA_URL="https://github.com/bol-van/zapret/releases/download/${TAG}/sha256sum.txt"
	log "Target zapret release: $TAG ($TAR_NAME)"
fi

log "Downloading $TAR_URL ..."
if ! fetch "$TAR_URL" "$TMP/$TAR_NAME" 120; then
	log "ERROR: failed to download $TAR_URL"
	exit 1
fi
size=$(wc -c < "$TMP/$TAR_NAME" 2>/dev/null || echo 0)
log "Downloaded $size bytes"

if [ -n "$SHA_URL" ] && command -v sha256sum >/dev/null 2>&1; then
	if ! fetch "$SHA_URL" "$TMP/sha256sum.txt" 20; then
		log "WARNING: could not fetch sha256sum.txt, skipping checksum check"
	fi
fi

ARCHES=$(detect_arches)
log "Detected candidate architectures: $ARCHES (uname -m: $(uname -m))"

# Inspect tarball top-level prefix and extract matching nfqws binary + fake payloads
PREFIX=$(tar -tzf "$TMP/$TAR_NAME" 2>/dev/null | head -n 1 | cut -d/ -f1)
[ -n "$PREFIX" ] || { log "ERROR: invalid or corrupted tar.gz archive"; exit 1; }

FOUND=""
for arch in $ARCHES; do
	member="${PREFIX}/binaries/${arch}/nfqws"
	if tar -xzf "$TMP/$TAR_NAME" -C "$TMP" "$member" 2>/dev/null && [ -f "$TMP/$member" ]; then
		if [ -f "$TMP/sha256sum.txt" ] && command -v sha256sum >/dev/null 2>&1; then
			expected=$(awk -v f="$member" '$2 == f || $2 == "*" f {print $1; exit}' "$TMP/sha256sum.txt")
			if [ -n "$expected" ]; then
				actual=$(sha256sum "$TMP/$member" | awk '{print $1}')
				if [ "$expected" != "$actual" ]; then
					log "ERROR: SHA-256 mismatch for $member! expected=$expected actual=$actual"
					exit 1
				fi
				log "SHA-256 verified OK for ${arch}/nfqws ($actual)"
			fi
		fi
		chmod 755 "$TMP/$member"
		ver=$("$TMP/$member" --version 2>&1 | head -n 1 || true)
		if [ -n "$ver" ]; then
			log "Verified binary for ${arch}: $ver"
			FOUND="$TMP/$member"
			break
		else
			log "Binary for ${arch} failed to execute on this CPU, trying next candidate"
		fi
	fi
done

if [ -z "$FOUND" ]; then
	log "ERROR: no working nfqws binary found in archive for architectures: $ARCHES"
	exit 1
fi

# Optionally sync any missing fake payloads from the archive
if tar -xzf "$TMP/$TAR_NAME" -C "$TMP" "${PREFIX}/files/fake" 2>/dev/null && [ -d "$TMP/${PREFIX}/files/fake" ]; then
	mkdir -p /usr/share/nfqws-tuner/fake
	for f in "$TMP/${PREFIX}/files/fake"/*.bin; do
		[ -f "$f" ] || continue
		dst="/usr/share/nfqws-tuner/fake/$(basename "$f")"
		[ -f "$dst" ] || { cp "$f" "$dst" && chmod 644 "$dst"; }
	done
fi

mkdir -p "$(dirname "$BIN")"
cp "$FOUND" "$BIN.new"
chmod 755 "$BIN.new"
mv -f "$BIN.new" "$BIN"
log "Installed nfqws to $BIN"

if [ "$(uci -q get nfqws.main.enabled || echo 1)" != "0" ] && [ -x /etc/init.d/nfqws ]; then
	log "Restarting nfqws service..."
	/etc/init.d/nfqws restart >/dev/null 2>&1 || true
fi

log "Done: $($BIN --version 2>&1 | head -n 1)"
exit 0
