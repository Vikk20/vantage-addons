#
# Vantage Data map: where internet traffic goes (3D globe, per country,
# ASN and owner totals, live and daily) using a local VGEO GeoIP file.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-geo
PKG_VERSION:=0.2.8
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage Data map: traffic by country, network and owner
LUCI_DESCRIPTION:=Shows where the home's internet traffic goes on an \
	orthographic globe and per-country, network and owner lists, live \
	and up to 30 days, using a local GeoIP database pulled from off-router \
	storage.
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +rpcd +ucode \
	+ucode-mod-fs +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-uci \
	+ucode-mod-struct
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

define Package/luci-app-vantage-geo/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	[ -x /etc/init.d/vantage-netd ] && /etc/init.d/vantage-netd restart >/dev/null 2>&1
	killall -HUP rpcd 2>/dev/null
}
exit 0
endef

define Package/luci-app-vantage-geo/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		uci -q delete vantage_addons.geo && uci -q commit vantage_addons
		if [ -x /etc/init.d/vantage-netd ]; then
			if [ -z "$$(ls /usr/share/vantage-addons/addons.d 2>/dev/null)" ]; then
				/etc/init.d/vantage-netd stop >/dev/null 2>&1
				/etc/init.d/vantage-netd disable >/dev/null 2>&1
			else
				/etc/init.d/vantage-netd restart >/dev/null 2>&1
			fi
		fi
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
