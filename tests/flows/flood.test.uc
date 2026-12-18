// A torrent client's load: thousands of open flows, peers that come and go.
// Bounds what is kept and how often the whole table is walked.
'use strict';
import * as t from 't';
import * as fs from 'fs';
const mod_flows = require('vantage.addons.mod.flows').init;

const MAC = '00:00:5e:00:53:01', N = 3000;
let cur_s = 1797501700, ms = 1000000, walks = 0, flows = {}, closed = [], batch_cb = null;
function flow(i) {
	let ip = sprintf('198.51.%d.%d', 100 + int(i / 250), 1 + i % 250);
	return { key: '0|tcp|192.0.2.10|' + ip + '|' + i + '|6881', mac: MAC, dev: '192.0.2.10', remote: ip, proto: 'tcp', rport: 6881, lport: i, dir: 'out', egress: 'wan', first: ms, last: ms, o: [ 0, 0, 0, 0 ], rs: 100, rr: 100, still: 0 };
}
for (let i = 0; i < N; i++) { let f = flow(i); flows[f.key] = f; }
let inst = mod_flows({
	now: () => cur_s,
	budget: { now_ms: () => ms, cost: () => ({ cpu_pct: 1, rss_kb: 1 }) },
	config: () => ({ tile: '1' }),
	uci: () => ({ load: () => true, get: () => null, foreach: () => null }),
	viewer: () => null,
	dns: { want: () => null, lookup: () => null, status: () => ({ source: 'none' }) },
	geoip: { lookup: () => null, status: () => ({ state: 'ok', built: 1 }) },
	identity: { list: () => ({ devices: [ { mac: MAC, name: 'PC' } ] }), device: () => ({ mac: MAC, name: 'PC' }), name: () => [ 'PC', 'alias' ] },
	ubus: { call: () => null },
	sampler: { want: (f) => { batch_cb = f; }, flows: () => { walks++; return flows; }, closed: () => closed, status: () => ({}), focus: () => true },
	paths: { apps: fs.getcwd() + '/luci-app-vantage-flows/root/usr/share/vantage-addons/apps.json', etc: '/nonexistent', geo_db: '/nonexistent', nf_acct: '/nonexistent', nf_count: '/nonexistent', nf_max: '/nonexistent', logread: '/nonexistent', initd_dnsmasq: '/nonexistent' }
});
let o = inst.objects['luci.vantage.flows'];

// ten viewers in one second: one walk
walks = 0;
for (let i = 0; i < 10; i++)
	o.devices.call({ args: {} });
t.eq(walks, 1, 'viewers share one answer');
ms += 1100;
o.devices.call({ args: {} });
t.eq(walks, 2, 'a new answer after a second');
o.live.call({ args: { limit: 10 } });
o.live.call({ args: { limit: 20 } });
t.eq(length(o.live.call({ args: { limit: 20 } }).rows), 20, 'answers are kept per argument set');

// an hour of peers: only the last minute's are remembered
for (let m = 0; m < 60; m++) {
	cur_s += 60; ms += 60000;
	batch_cb(map([ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 ], (j) => ({ key: 'x' + m + j, mac: MAC, dev: '192.0.2.10', remote: sprintf('203.0.%d.%d', m, j), proto: 'tcp', rport: 6881, d_sent: 1, d_recv: 1, d_ps: 1, d_pr: 1, dt_ms: 0, closed: true })));
}
t.ok(length(keys(inst._dev_st()[MAC].p2p_remotes)) <= 20, 'old peers are forgotten');
t.done();
