Fixtures of luci-app-vantage-vpn (documentation addresses and invented
keys only). The clock of every answer is `now` in `state.json`.

- `state.json`: what vantage-vpnd reads, as its stand-ins hand it over:
  uci configs (`vantage-wgvpn`, `pbr`, `dhcp`, `vantage`), netifd's
  interface status, the rtnl neighbour dump, `/tmp/dhcp.leases`
- `wg-dump.txt`: `wg show wg0 dump` (tab-separated)
- `ts-status.json`, `ts-prefs.json`: tailscaled's LocalAPI status and prefs
- `answers.json`: vantage-vpnd's answers for the above, made by the ucode
  module (`tests/vpn/ucode/answers.uc`) and held to it by
  `tests/vpn/ucode.test.js` (`VPN_UPDATE=1` rewrites it); the replay
  stand-ins (`../luci.vantage.vpn-plugin.js`,
  `../vantage.tile.wgvpn-plugin.js`) answer from it
