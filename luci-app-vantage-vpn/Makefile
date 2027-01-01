#
# Vantage VPN: an optional add-on to the Vantage dashboard
# (luci-app-vantage). One page under VPN with two tabs: WireGuard (the
# tunnel's details, On/Off, the LAN devices routed through it by a pbr
# policy keyed on MAC, and a picker of the devices online) and Tailscale
# (state, login link, peers, Up/Down, settings), and the provider tile
# wgvpn. A service of its own (vantage-vpnd, ucode under procd) answers
# luci.vantage.vpn and vantage.tile.wgvpn from what it reads on demand;
# it changes the pbr config and tailscaled's prefs only in its write
# methods, after validating them.
#
# Replaces luci-app-vantage-wgvpn (provided below, so apk can swap the
# two) and takes over the page of an earlier Tailscale package.
# Upstream's luci-app-vantage-tailscale draws the Tailscale tile: this
# package ships no file, object, service or ACL group of that one.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-vpn
PKG_VERSION:=0.2.4
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later
# apk: a provided name is owned (name=version), so the two cannot be
# installed together
PKG_PROVIDES:=luci-app-vantage-wgvpn

LUCI_TITLE:=Vantage VPN: WireGuard routing and Tailscale controls
LUCI_DESCRIPTION:=A VPN page for the Vantage dashboard: the WireGuard \
	tunnel's details, On/Off and the LAN devices routed through it (a pbr \
	policy keyed on MAC), and Tailscale's state, login, peers, Up/Down and \
	settings, plus the wgvpn dashboard tile. Writes the pbr config and \
	Tailscale's settings only when an administrator changes them.
# wg and pbr are what the WireGuard tab manages; Tailscale is optional
# (its tab shows only where tailscaled's socket exists)
LUCI_DEPENDS:=+luci-app-vantage +vantage-addons-common +wireguard-tools +pbr \
	+ucode +ucode-mod-fs +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-uci \
	+ucode-mod-rtnl +ucode-mod-socket +ucode-mod-struct
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

# The default scripts stop and disable vantage-vpnd before the package
# goes. Then: the tile's ACL link (made at the first install, or by the
# Dashboard tiles page) and the add-on's uci section go; rpcd lets go of
# the groups (a hangup, as upstream's add-ons send). /etc/config/vantage-
# wgvpn stays: the tunnel setup can be older than this package.
# None of it on an upgrade (opkg: "postrm upgrade"; apk runs none).
define Package/luci-app-vantage-vpn/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		[ -L /usr/share/rpcd/acl.d/vantage-tile-wgvpn.json ] && rm -f /usr/share/rpcd/acl.d/vantage-tile-wgvpn.json
		uci -q delete vantage_addons.vpn && uci -q commit vantage_addons
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
