#
# luci-app-nfqws-tuner -- LuCI UI to keep, test and apply nfqws (zapret)
# DPI-bypass strategies.
#
# Build inside an OpenWrt SDK / buildroot with the LuCI feed:
#   cp -r luci-app-nfqws-tuner <sdk>/package/
#   make package/luci-app-nfqws-tuner/compile V=s
#
# This software is licensed under the MIT License, see LICENSE.

include $(TOPDIR)/rules.mk

LUCI_TITLE:=NFQWS strategy tuner (zapret DPI bypass, YouTube tests)
LUCI_DESCRIPTION:=Keep a list of nfqws strategies, test each one in isolation \
	against YouTube (site, API, thumbnails, real video stream) and apply the \
	best one. nfqws itself (zapret) must be installed separately.
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +curl +jsonfilter +nftables +kmod-nft-queue
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-nfqws-tuner
PKG_VERSION:=1.0.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=Your Name <you@example.com>

define Package/luci-app-nfqws-tuner/conffiles
/etc/config/nfqws
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
