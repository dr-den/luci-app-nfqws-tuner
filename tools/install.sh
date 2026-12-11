#!/bin/sh
# Install luci-app-nfqws-tuner directly from a source checkout, no SDK needed.
#
#   scp -r luci-app-nfqws-tuner root@192.168.1.1:/tmp/
#   ssh root@192.168.1.1 sh /tmp/luci-app-nfqws-tuner/tools/install.sh
#
# Safe to re-run (upgrade). Existing /etc/config/nfqws is kept; the previous
# init script and config are backed up to /root/nfqws-tuner-backup-<date>/.
set -e

SRC=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$SRC/root/etc/init.d/nfqws" ] || { echo "run from a luci-app-nfqws-tuner checkout"; exit 1; }

BK=/root/nfqws-tuner-backup-$(date +%Y%m%d-%H%M%S)
mkdir -p "$BK"
cp /etc/init.d/nfqws "$BK/" 2>/dev/null || true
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
	/usr/share/rpcd/ucode /www/luci-static/resources/view/nfqws; do
	chmod 755 "$d"
done
chmod 755 /etc/init.d/nfqws /usr/libexec/nfqws-tuner/*.sh /etc/uci-defaults/80_luci-nfqws-tuner

# Prebuilt translations (generated from po/ by tools/po2lmo.py)
if [ -d "$SRC/dist" ]; then
	mkdir -p /usr/lib/lua/luci/i18n
	for f in "$SRC"/dist/*.lmo; do
		[ -f "$f" ] && cp "$f" /usr/lib/lua/luci/i18n/ && chmod 644 "/usr/lib/lua/luci/i18n/$(basename "$f")"
	done
fi

# First-install defaults (creates /etc/config/nfqws if missing)
sh /etc/uci-defaults/80_luci-nfqws-tuner && rm -f /etc/uci-defaults/80_luci-nfqws-tuner

rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
/etc/init.d/rpcd reload

/etc/init.d/nfqws enable
BIN=$(uci -q get nfqws.main.nfqws_bin || true); BIN=${BIN:-/usr/bin/nfqws}
if [ -x "$BIN" ]; then
	/etc/init.d/nfqws restart
	sleep 1
	pgrep -f "nfqws --[q]num=" >/dev/null && echo "nfqws: running" || echo "nfqws: NOT running, see logread -e nfqws"
else
	echo "WARNING: $BIN not found. Install nfqws from zapret, then: /etc/init.d/nfqws restart"
fi
echo "Done. LuCI: Services -> NFQWS (reload the page with Ctrl+F5)."
