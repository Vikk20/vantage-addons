#
# Vantage performance monitor: CPU and memory by service group, 1 h and
# 24 h charts, peak moments, low-memory warning, restarts and optional
# dashboard tile (vantage.tile.perf).
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-perf
PKG_VERSION:=0.2.8
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage performance monitor
LUCI_DESCRIPTION:=Shows router CPU and memory use by service group \
	(Wi-Fi, DNS/DHCP, network control, VPN, web interface, Vantage \
	add-ons, router system, kernel packet work, other), 1 h and 24 h \
	charts, peak moments, low-memory warning and restarts, plus an \
	optional dashboard tile. Reads /proc and /sys only; writes nothing \
	to flash except on explicit user action.
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +rpcd +ucode \
	+ucode-mod-fs +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-uci
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

# vantage-netd loads add-on modules and serves the device page only while
# an add-on's marker is in addons.d: restart it to pick this one up.
define Package/luci-app-vantage-perf/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	/etc/init.d/vantage-netd restart >/dev/null 2>&1
	killall -HUP rpcd 2>/dev/null
}
exit 0
endef

# On removal (not an upgrade: opkg "postrm upgrade", apk runs none):
# its run directory and uci section go; vantage-netd restarts without the module and
# stays stopped when no add-on is left.
define Package/luci-app-vantage-perf/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		rm -rf /var/run/vantage-perf
		uci -q delete vantage_addons.perf && uci -q commit vantage_addons
		[ -x /etc/init.d/vantage-netd ] && /etc/init.d/vantage-netd restart >/dev/null 2>&1
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
