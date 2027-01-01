#
# Vantage actions: block a device's internet (dedicated inet vantage_block
# nftables table), record a short RAM-only packet capture (.pcap download),
# and manage static DHCP hostnames. Admin-only ACL groups.
#
# This is free software, licensed under the GNU General Public License,
# version 3 or (at your option) any later version.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-vantage-actions
PKG_VERSION:=0.2.4
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

LUCI_TITLE:=Vantage actions: block, capture, DHCP name
LUCI_DESCRIPTION:=Per-device controls for Vantage: block internet access \
	via a dedicated nftables table, record bounded RAM-only packet \
	captures (with tcpdump-mini), and manage static DHCP hostnames. \
	Admin-only ACL groups.
# tcpdump-mini and conntrack (conntrack-tools) are optional at run time.
LUCI_DEPENDS:=+vantage-addons-common +rpcd +ucode +ucode-mod-fs +ucode-mod-uci +nftables
LUCI_EXTRA_DEPENDS:=luci-app-vantage (>=1.3.9), vantage-addons-common (>=0.2.15)
LUCI_PKGARCH:=all
LUCI_MINIFY_CSS:=0

PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

# On removal (not upgrade): stop and disable vantage-block (unblocking
# devices), remove our block sections and marked dhcp host sections,
# clean /var/run/vantage-capture, and reload rpcd.
define Package/luci-app-vantage-actions/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	[ "$${1:-}" = upgrade ] || [ "$${PKG_UPGRADE:-}" = 1 ] || {
		/etc/init.d/vantage-block stop 2>/dev/null
		/etc/init.d/vantage-block disable 2>/dev/null
		while uci -q delete vantage_addons.@block[0]; do :; done
		uci -q commit vantage_addons 2>/dev/null
		ucode -e 'import * as uci from "uci"; let c = uci.cursor(); c.load("dhcp"); let del = []; c.foreach("dhcp", "host", (s) => { if (s.vantage_addons == "1") push(del, s[".name"]); }); if (length(del)) { for (let k in del) c.delete("dhcp", k); c.commit("dhcp"); system(["/etc/init.d/dnsmasq", "reload"], 10000); }' 2>/dev/null
		rm -rf /var/run/vantage-capture
		killall -HUP rpcd 2>/dev/null
	}
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
