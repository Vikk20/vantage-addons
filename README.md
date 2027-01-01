# Vantage add-ons

Optional LuCI add-ons for the [Vantage](https://github.com/anothaDev/luci-theme-vantage)
dashboard on OpenWrt 25.12. Each add-on is its own package; they share
`vantage-addons-common`: one small daemon (`vantage-netd`: device
identity, DNS names, connection sampler, GeoIP reader, off-router
storage), the browser modules the pages use, a device page and the
Off-router storage page. Requires luci-app-vantage 1.3.9 or later; the
linkpool roles on the dashboard's WAN cards need 1.5.2.

Nothing here writes to flash on its own: runtime state lives in
`/var/run`; history that should outlive a restart goes to a server on
your network over SSH (`server/vantage-sync/`).

![Overview page](docs/screenshots/overview.png)

This is an independent project, not part of Vantage. It is young (0.x) and
has run on one home network: one router and two access points.

## Packages

| Package | What |
|---|---|
| `luci-app-vantage-flows` | Live connections, and which apps each device is using now |
| `luci-app-vantage-geo` | Data map: traffic by country, network and owner, from a local GeoIP file |
| `luci-app-vantage-wifi` | Radio and station health, channel map, room-by-room walk test |
| `luci-app-vantage-roam` | Joins, leaves, moves and ping-ponging across the router and access points |
| `luci-app-vantage-perf` | Router processor and memory use by service group |
| `luci-app-vantage-sqm` | SQM/cake rates, delay and drops, and a latency-under-load test |
| `luci-app-vantage-actions` | Block a device (allowed ports can stay open), short packet capture, DHCP name |
| `luci-app-vantage-vpn` | WireGuard routing per device (pbr) and Tailscale controls |
| `luci-app-vantage-linkpool` | Status and controls for [linkpool](https://github.com/Vikk20/linkpool) multi-WAN, and each line's role, share and health on the dashboard's WAN cards |
| `luci-app-vantage-wan` | The router's WAN addresses, also on an access point's dashboard |
| `vantage-addons-common` | Shared service (`vantage-netd`), browser modules, device page, Off-router storage page |
| `vantage-addons-icons` | Brand logos for the app names (about 2.1 MB) |

| | |
|---|---|
| ![Connections](docs/screenshots/connections.png) | ![Data map](docs/screenshots/map.png) |
| ![Walk test](docs/screenshots/wifi-walk-test.png) | ![Roaming](docs/screenshots/roaming.png) |
| ![Queue](docs/screenshots/sqm.png) | ![Performance](docs/screenshots/performance.png) |

Screenshots use the made-up data in `dev/fixtures/addons/`.

## Install

Install [Vantage](https://github.com/anothaDev/luci-theme-vantage) first.
Then, once, add the signed package feed on the device (OpenWrt 25.12):

    wget -O /etc/apk/keys/vantage-addons.pem https://vikk20.github.io/vantage-addons/vantage-addons.pem
    echo "https://vikk20.github.io/vantage-addons/packages.adb" > /etc/apk/repositories.d/vantage-addons.list
    apk update

and install the add-ons you want; `vantage-addons-common` comes with them:

    apk add luci-app-vantage-flows luci-app-vantage-wifi

Log out of LuCI and in again to see the new pages. The same files are on the
[releases](https://github.com/Vikk20/vantage-addons/releases) page, to install
by hand with `apk add ./<file>.apk` once the key is in place.

## Build

apk-tools 3 with `apk mkpkg` (OpenWrt's own apk lacks it) and `unshare -r`
or `fakeroot`:

    dev/build-apk.sh vantage-addons-common    # -> dist/<name>-<ver>-r<rel>.apk
    dev/build-all.sh                          # every package
    APK=/path/to/apk APK_SIGN_KEY=key.pem dev/build-all.sh

The Makefiles are luci.mk Makefiles: in an OpenWrt SDK with the LuCI feed
the packages build the usual way, translations included. `dev/build-apk.sh`
lays files out as luci.mk does (`htdocs/` to `/www/`, `root/` to `/`) and
takes depends, conffiles and the package scripts from the Makefile.

Install by hand on the device: `apk add --allow-untrusted <file>.apk`.

## Test

    dev/tools/build-ucode.sh      # once: a host ucode in dev/.tools/
    node --test tests/            # everything (Node 22)
    python3 -m unittest server/vantage-sync/test_recv.py

`node --test tests/` runs the ucode unit tests (with the host ucode; they
are skipped without it), the browser-module and page tests against small
DOM/LuCI stubs (`tests/dom-stub.js`, `tests/luci-stub.js`), the ACL and
program policy (`tests/acl-policy.test.js`), the documentation-address
check, the translation templates check, the ucode lint and the overlay
patch check. Also run upstream's DOM-sink checker on the pages:

    node <vantage>/security-tests/check_dom_sinks.js vantage-addons-common/htdocs

Translation templates: `node dev/i18n/update.js` (writes
`<pkg>/po/templates/*.pot`; the test fails when they are out of date).

Benchmark of the connection sampler: `dev/bench/conntrack.uc` (see its
header).

## Pages without a router (replay)

Upstream's replay server serves the pages from a recording of a device;
`dev/fixtures/addons/` holds stand-ins for this repository's ubus objects
(`*-plugin.js`) and the uci defaults:

    node <vantage>/dev/replay/server.js --mirror <recording> \
        --theme-dir <vantage>/luci-theme-vantage/htdocs/luci-static/vantage \
        --app-dir <vantage>/luci-app-vantage \
        --app-dir vantage-addons-common \
        --fixtures dev/fixtures/addons --demo

Then open `/cgi-bin/luci/admin/system/vantage_sync` or
`/cgi-bin/luci/admin/status/vantage_device#mac=00:00:5e:00:53:01`.

## Vantage changes

Changes needed in luci-app-vantage itself are patches in `overlay/`
against the baseline in `overlay/VANTAGE_BASELINE`; see `overlay/README.md`.

## Adding an add-on package

1. `luci-app-vantage-<x>/Makefile` (copy the common one: `+vantage-addons-common`
   in `LUCI_DEPENDS`).
2. A marker `root/usr/share/vantage-addons/addons.d/luci-app-vantage-<x>`
   (empty file): vantage-netd runs only while one is installed.
3. Router side: `root/usr/share/ucode/vantage/addons/mod/<x>.uc`, loaded
   by vantage-netd with `require()`, so it ends with `return { init };`
   (no `export`). `init(ctx)` gets the shared context (identity, DNS names,
   sampler, sync, budget, config; see `netd.uc`) and returns
   `{ objects: { 'luci.vantage.<x>': { method: { call, args } } }, stop? }`.
4. Device page panel: `htdocs/luci-static/resources/vantage/addons/panel/<id>.js`
   (contract at the top of `view/vantage/addons-device.js`), shown when
   the login's ACL grants something of its object.
5. ACL group `luci-app-vantage-<x>` and its entry in `POLICY` in
   `tests/acl-policy.test.js`; menu entries depend on the group.
6. `node dev/i18n/update.js`, `node --test tests/`, `dev/build-apk.sh luci-app-vantage-<x>`.

## Credits

Data: DB-IP Lite (CC BY 4.0), iptoasn.com, Natural
Earth, Simple Icons (see `ICONS-LICENSE`). Logos belong to their owners.

## License

GPL-3.0-or-later, see `LICENSE`.
