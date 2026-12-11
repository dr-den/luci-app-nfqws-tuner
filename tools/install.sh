#!/bin/sh
# Install luci-app-nfqws-tuner directly from a source checkout, no SDK needed.
# Also auto-installs missing OpenWrt dependencies and deploys nfqws (bol-van/zapret)
# if the binary is not present on the router.
#
#   scp -r luci-app-nfqws-tuner root@192.168.1.1:/tmp/
#   ssh root@192.168.1.1 sh /tmp/luci-app-nfqws-tuner/tools/install.sh
#
# Safe to re-run (upgrade). Existing /etc/config/nfqws is kept; the previous
# init scripts and config are backed up to /root/nfqws-tuner-backup-<date>/.
set -e

SRC=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$SRC/root/etc/init.d/nfqws" ] || { echo "run from a luci-app-nfqws-tuner checkout"; exit 1; }

BK=/root/nfqws-tuner-backup-$(date +%Y%m%d-%H%M%S)
mkdir -p "$BK"
cp /etc/init.d/nfqws "$BK/" 2>/dev/null || true
cp /etc/init.d/nfqws-watchdog "$BK/" 2>/dev/null || true
cp /etc/config/nfqws "$BK/config.nfqws" 2>/dev/null || true
echo "backup: $BK"

# Copy file by file. Never "cp -a tree/. /": that also copies the modes of
# the uploaded directories (scp may create them 0700) onto /etc, /usr, /www,
# and ubusd, running as user "ubus", can then no longer read /etc/passwd.
install_tree() { # <src-dir> <dst-prefix>
	(cd "$1" && find . -type f) | while read -r f; do
		f=${f#./}
		mkdir -p "$2/$(dirname "$f")"
		cp "$1/$f" "$2/$f"
		chmod 644 "$2/$f"
	done
}
install_tree "$SRC/root" ""
install_tree "$SRC/htdocs" "/www"
for d in /usr/libexec/nfqws-tuner /usr/share/nfqws-tuner /usr/share/nfqws-tuner/fake \
	/usr/share/nfqws-tuner/probes /usr/share/rpcd/ucode /www/luci-static/resources/view/nfqws; do
	chmod 755 "$d"
done
chmod 755 /etc/init.d/nfqws /etc/init.d/nfqws-watchdog \
	/usr/libexec/nfqws-tuner/*.sh /usr/libexec/nfqws-tuner/*.uc \
	/etc/uci-defaults/80_luci-nfqws-tuner

# Prebuilt translations (generated from po/ by tools/po2lmo.py)
if [ -d "$SRC/dist" ]; then
	mkdir -p /usr/lib/lua/luci/i18n
	for f in "$SRC"/dist/*.lmo; do
		[ -f "$f" ] && cp "$f" /usr/lib/lua/luci/i18n/ && chmod 644 "/usr/lib/lua/luci/i18n/$(basename "$f")"
	done
fi

# First-install & upgrade defaults (preserves existing strategies/settings)
sh /etc/uci-defaults/80_luci-nfqws-tuner && rm -f /etc/uci-defaults/80_luci-nfqws-tuner

rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
# Bump LuCI's pkgs_update_time (?v=...) so browsers and SPA themes fetch updated JS/i18n
[ -f /lib/apk/db/installed ] && touch /lib/apk/db/installed
[ -f /usr/lib/opkg/status ] && touch /usr/lib/opkg/status
/etc/init.d/rpcd reload

# Auto-deploy runtime deps and nfqws binary if missing
BIN=$(uci -q get nfqws.main.nfqws_bin || true); BIN=${BIN:-/usr/bin/nfqws}
if [ ! -x "$BIN" ]; then
	echo "nfqws binary not found at $BIN -- deploying automatically..."
	/usr/libexec/nfqws-tuner/install-nfqws.sh || echo "WARNING: automatic nfqws install failed; you can retry from LuCI -> Services -> NFQWS."
else
	/usr/libexec/nfqws-tuner/install-nfqws.sh --deps-only || true
fi

/etc/init.d/nfqws enable
/etc/init.d/nfqws-watchdog enable
if [ -x "$BIN" ]; then
	/etc/init.d/nfqws restart
	/etc/init.d/nfqws-watchdog restart 2>/dev/null || true
	sleep 1
	pgrep -f "nfqws --[q]num=" >/dev/null && echo "nfqws: running" || echo "nfqws: NOT running, see logread -e nfqws"
else
	echo "WARNING: $BIN not found. Install from LuCI -> Services -> NFQWS or run /usr/libexec/nfqws-tuner/install-nfqws.sh"
fi
echo "Done. LuCI: Services -> NFQWS (reload the page with Ctrl+F5)."
