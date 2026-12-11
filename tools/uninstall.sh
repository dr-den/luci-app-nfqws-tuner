#!/bin/sh
# Remove luci-app-nfqws-tuner installed by tools/install.sh.
# Keeps /etc/config/nfqws unless --purge is given. nfqws itself is not touched.

/etc/init.d/nfqws stop 2>/dev/null
/etc/init.d/nfqws disable 2>/dev/null
ubus call nfqws-tuner stop >/dev/null 2>&1

rm -f /etc/init.d/nfqws \
	/etc/uci-defaults/80_luci-nfqws-tuner \
	/usr/share/rpcd/ucode/nfqws-tuner.uc \
	/usr/share/rpcd/acl.d/luci-app-nfqws-tuner.json \
	/usr/share/luci/menu.d/luci-app-nfqws-tuner.json \
	/usr/lib/lua/luci/i18n/nfqws-tuner.*.lmo
rm -rf /usr/libexec/nfqws-tuner /usr/share/nfqws-tuner \
	/www/luci-static/resources/view/nfqws /tmp/nfqws-tuner
nft delete table inet nfqws_tuner 2>/dev/null

[ "$1" = "--purge" ] && rm -f /etc/config/nfqws

rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
/etc/init.d/rpcd reload
echo "luci-app-nfqws-tuner removed."
