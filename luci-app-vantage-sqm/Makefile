#
# Vantage SQM: Queue (SQM) provider tile, page, per-tin delay monitor,
# and latency-under-load test for the Vantage dashboard.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-sqm
PKG_VERSION:=0.2.5
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage SQM / cake monitor and latency test
LUCI_DESCRIPTION:=Shows SQM/cake queue rates, drops, ECN marks, backlog, \
	per-tin delay, 10-minute/24-hour history, a dashboard provider tile, \
	and an admin-only latency-under-load test with saved results.
LUCI_DEPENDS:=+vantage-addons-common +tc
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

define Package/luci-app-vantage-sqm/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		/etc/init.d/vantage-sqmd stop 2>/dev/null
		/etc/init.d/vantage-sqmd disable 2>/dev/null
		rm -rf /var/run/vantage-sqm
		uci -q delete vantage_addons.sqm && uci commit vantage_addons
		if [ -z "$$(ls /usr/share/vantage-addons/addons.d 2>/dev/null)" ]; then
			/etc/init.d/vantage-netd stop 2>/dev/null
			/etc/init.d/vantage-netd disable 2>/dev/null
		fi
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
