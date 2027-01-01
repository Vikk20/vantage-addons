#
# Vantage Router WAN: an optional add-on to the Vantage dashboard
# (luci-app-vantage). Shows the router's WAN IPv4 and IPv6 addresses
# on the router (from netifd) and on access points (from the off-router
# sync channel, blob 'wan'), as the vantage.tile.wan provider tile and
# the Network -> Router WAN page.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-wan
PKG_VERSION:=0.2.3
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage Router WAN tile and status
LUCI_DESCRIPTION:=Shows the router's WAN IPv4 and IPv6 addresses on the \
	Vantage dashboard (vantage.tile.wan) and on Network -> Router WAN. \
	On a router it reads netifd and pushes the 'wan' blob via \
	vantage-netd sync; on an access point it reads the 'wan' blob \
	back from off-router storage.
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +ucode +ucode-mod-fs \
	+ucode-mod-ubus +ucode-mod-uci
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

# vantage-netd loads add-on modules and serves the device page only while
# an add-on's marker is in addons.d: restart it to pick this one up.
define Package/luci-app-vantage-wan/postinst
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
# its uci section goes; vantage-netd restarts without the module and
# stays stopped when no add-on is left.
define Package/luci-app-vantage-wan/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		uci -q delete vantage_addons.wan && uci -q commit vantage_addons
		[ -x /etc/init.d/vantage-netd ] && /etc/init.d/vantage-netd restart >/dev/null 2>&1
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
