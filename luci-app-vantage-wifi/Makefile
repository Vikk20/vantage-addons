#
# Vantage Wi-Fi health and walk test: optional add-on to the Vantage
# dashboard (luci-app-vantage). Shows per-radio and per-station health
# on the router and paired APs, channel map from cached scan results,
# signal strip, retries, and room-by-room / timeline walk test.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-wifi
PKG_VERSION:=0.3.4
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage Wi-Fi health and walk test
LUCI_DESCRIPTION:=Shows Wi-Fi radio and station health on the router and \
	paired access points (signal, link rates, retries, airtime, busy \
	time), channel map with cached neighbour scan results, signal \
	strip, and a room-by-room and timeline coverage walk test.
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +ucode +ucode-mod-fs \
	+ucode-mod-ubus +ucode-mod-uloop +ucode-mod-nl80211
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

define Package/luci-app-vantage-wifi/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	[ -x /etc/init.d/vantage-netd ] && /etc/init.d/vantage-netd restart >/dev/null 2>&1
	killall -HUP rpcd 2>/dev/null
}
exit 0
endef

define Package/luci-app-vantage-wifi/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		rm -rf /var/run/vantage-wifi
		uci -q delete vantage_addons.wifi && uci -q commit vantage_addons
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
