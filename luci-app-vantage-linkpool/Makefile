#
# Vantage Uplinks (linkpool): optional add-on to the Vantage dashboard
# (luci-app-vantage). Shows linkpool multi-uplink status and controls on
# Network -> Uplinks, its roles and shares on the WAN cards (vantage.uplink.lpool),
# a provider tile (vantage.tile.uplinks, off by default),
# and a device page panel when flows is installed.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-linkpool
PKG_VERSION:=0.3.2
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage Uplinks (linkpool)
LUCI_DESCRIPTION:=Shows linkpool multi-uplink status, per-line health and \
	learned capacity, and load-balancing controls on the Vantage dashboard \
	(Network -> Uplinks), with an optional provider tile (off by default) \
	and a device page panel.
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +linkpool +rpcd +rpcd-mod-ucode +ucode +ucode-mod-ubus
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

# vantage-netd loads add-on modules and serves the device page only while
# an add-on's marker is in addons.d: restart it to pick this one up.
define Package/luci-app-vantage-linkpool/postinst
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
# the tile switch (a symlink in acl.d) goes; vantage-netd restarts without the module and
# stays stopped when no add-on is left.
define Package/luci-app-vantage-linkpool/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		rm -f /usr/share/rpcd/acl.d/vantage-tile-uplinks.json
		[ -x /etc/init.d/vantage-netd ] && /etc/init.d/vantage-netd restart >/dev/null 2>&1
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
