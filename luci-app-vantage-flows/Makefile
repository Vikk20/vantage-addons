#
# Vantage live connections and Using now: per-device internet apps,
# live connection list, DNS name sources (AdGuard Home and dnsmasq),
# call detection (sent/received split, relay vs direct, hints), optional
# dashboard tile (vantage.tile.apps) and device page panel.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-flows
PKG_VERSION:=0.2.6
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage live connections and Using now
LUCI_DESCRIPTION:=Shows per-device internet apps, live connections, \
	call quality diagnostics (sent vs received, relay vs direct, other \
	network) and a dashboard "Using now" tile. Uses vantage-netd with \
	AdGuard Home or dnsmasq DNS names and optional GeoIP owners.
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +rpcd +ucode \
	+ucode-mod-fs +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-uci \
	+ucode-mod-socket +ucode-mod-struct
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.14)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

define Package/luci-app-vantage-flows/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	[ -x /etc/init.d/vantage-netd ] && /etc/init.d/vantage-netd restart >/dev/null 2>&1
	killall -HUP rpcd 2>/dev/null
}
exit 0
endef

define Package/luci-app-vantage-flows/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		uci -q delete vantage_addons.flows && uci -q commit vantage_addons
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
