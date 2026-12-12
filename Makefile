#
# luci-app-nfqws-tuner -- LuCI UI to deploy, keep, test, watchdog and apply
# nfqws (zapret) DPI-bypass strategies.
#
# Build inside an OpenWrt SDK / buildroot with the LuCI feed:
#   cp -r luci-app-nfqws-tuner <sdk>/package/
#   make package/luci-app-nfqws-tuner/compile V=s
#
# This software is licensed under the MIT License, see LICENSE.

include $(TOPDIR)/rules.mk

LUCI_TITLE:=NFQWS strategy tuner (zapret DPI bypass, YouTube tests & watchdog)
LUCI_DESCRIPTION:=Deploy nfqws (zapret), keep a list of strategies, test each one \
	in isolation against YouTube (site, API, thumbnails, avatars, real video stream, \
	QUIC), auto-failover with a hysteresis watchdog and apply the best one.
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-socket +curl +jsonfilter +nftables +kmod-nft-queue
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-nfqws-tuner
PKG_VERSION:=1.1.1
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=Your Name <you@example.com>

define Package/luci-app-nfqws-tuner/conffiles
/etc/config/nfqws
endef

define Package/luci-app-nfqws-tuner/postinst
#!/bin/sh
if [ -z "$${IPKG_INSTROOT}" ]; then
	[ -f /etc/uci-defaults/80_luci-nfqws-tuner ] && sh /etc/uci-defaults/80_luci-nfqws-tuner && rm -f /etc/uci-defaults/80_luci-nfqws-tuner
	BIN=$$(uci -q get nfqws.main.nfqws_bin || true); BIN=$${BIN:-/usr/bin/nfqws}
	if [ ! -x "$$BIN" ] && [ -x /usr/libexec/nfqws-tuner/install-nfqws.sh ]; then
		/usr/libexec/nfqws-tuner/install-nfqws.sh >/tmp/nfqws-tuner-postinst.log 2>&1 || true
	fi
	/etc/init.d/nfqws enable >/dev/null 2>&1 || true
	/etc/init.d/nfqws-watchdog enable >/dev/null 2>&1 || true
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
	/etc/init.d/rpcd reload >/dev/null 2>&1 || true
fi
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
