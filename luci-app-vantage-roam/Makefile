#
# Vantage Wi-Fi roaming monitor: router-wide roam timelines across the
# router and paired access points, ping-pong detection, 802.11v BTM nudge
# correlation, and optional dashboard tile (vantage.tile.roam).
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-roam
PKG_VERSION:=0.3.7
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage Wi-Fi roaming monitor
LUCI_DESCRIPTION:=Tracks Wi-Fi device joins, leaves, moves, fast \
	transitions, disconnect reasons, 802.11v BTM nudges and ping-pong \
	loops across the router and paired access points (pushed over SSH \
	with a forced-command key), plus a per-device lane chart and \
	optional dashboard tile. Writes nothing to flash except on explicit \
	pairing.
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +rpcd +ucode \
	+ucode-mod-fs +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-uci \
	+ucode-mod-socket
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

define Package/luci-app-vantage-roam/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	[ -x /etc/init.d/vantage-netd ] && /etc/init.d/vantage-netd restart >/dev/null 2>&1
	killall -HUP rpcd 2>/dev/null
}
exit 0
endef

define Package/luci-app-vantage-roam/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		rm -rf /var/run/vantage-roam
		uci -q delete vantage_addons.roam && uci -q commit vantage_addons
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
