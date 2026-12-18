// prints vantage-vpnd's answers over the fixtures, as JSON (tests/vpn/
// ucode.test.js holds dev/fixtures/addons/vpn/answers.json to them)
'use strict';

import * as fake from 'fake';
import { start } from 'vantage.addons.vpn.daemon';

let a = fake.env({ admin: true }), d = start(a.D);
let r = fake.env({ admin: false }), dr = start(r.D);
let vpn = d.objects['luci.vantage.vpn'];
let req = { args: { ubus_rpc_session: '0123' } };

print(sprintf('%.J\n', {
	wg_get: vpn.wg_get.call(req),
	wg_hosts: vpn.wg_hosts.call(req),
	ts_get_admin: vpn.ts_get.call(req),
	ts_get: dr.objects['luci.vantage.vpn'].ts_get.call(req),
	tile: d.objects['vantage.tile.wgvpn'].status.call(req)
}));
