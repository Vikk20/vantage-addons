#
# Vantage add-ons, shared part: the vantage-netd service (device
# identity, DNS names, the connection sampler, the GeoIP reader and the
# off-router sync), the browser modules every add-on page uses, the
# device page and the off-router storage page. Installed as a dependency
# of the luci-app-vantage-* add-ons of this repository; on its own it
# runs nothing (vantage-netd starts only while an add-on is installed).
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=vantage-addons-common
PKG_VERSION:=0.2.10
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage add-ons: shared service and pages
LUCI_DESCRIPTION:=Shared part of the Vantage add-ons: the vantage-netd \
	service (device identity, DNS names, connection sampler, GeoIP \
	reader, off-router storage over SSH), browser modules, the device \
	page and the off-router storage page. Writes nothing to flash but \
	on a user's action.
# conntrack (conntrack-tools), dbclient (dropbear) and gzip are used when
# present and are no dependencies: the pages say what is missing
LUCI_DEPENDS:=+luci-app-vantage +rpcd +ucode +ucode-mod-fs +ucode-mod-ubus \
	+ucode-mod-uloop +ucode-mod-uci +ucode-mod-rtnl +ucode-mod-struct \
	+ucode-mod-socket
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

define Package/vantage-addons-common/conffiles
/etc/config/vantage_addons
/etc/vantage-addons/
endef

# The service's own run directories go with the package (fixed paths
# only); rpcd lets go of the groups on removal. Nothing on an upgrade
# (opkg: "postrm upgrade"; apk runs none).
define Package/vantage-addons-common/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		rm -rf /var/run/vantage-sync /var/run/vantage-netd
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
