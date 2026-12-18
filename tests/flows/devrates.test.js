'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { load, rpc, flush } = require('../luci-stub');

/* devrates: each device's traffic from the dashboard's counters (Wi-Fi
   stations, paired access points' reports, ports), conntrack's as the
   fallback */

const A = '02:00:5e:00:53:0a', B = '02:00:5e:00:53:0b', C = '02:00:5e:00:53:0c', D = '02:00:5e:00:53:0d';
const AP = '02:00:5e:00:53:f1';

const WIRELESS = {
	radio0: { interfaces: [
		{ ifname: 'phy0-mesh0', config: { mode: 'mesh' } },
		{ ifname: 'phy0-ap0', config: { mode: 'ap' } }
	] },
	radio1: { interfaces: [ { ifname: 'phy1-ap0', config: { mode: 'ap' } }, { ifname: 'bad name;', config: { mode: 'ap' } } ] }
};

function assoc(bytes) {
	return (dev) => dev === 'phy1-ap0'
		? [ { mac: A.toUpperCase(), rx: { bytes: bytes.rx }, tx: { bytes: bytes.tx } } ]
		: [];
}

const COLLECTOR = {
	aps: [
		{ id: 'ap1', state: 'ok', age: 4, report: {
			mac: AP, macs: [ AP ],
			stations: [ { mac: B, ifname: 'phy1-ap0', rx: 64000, tx: 2000000 }, { mac: '02:00:5e:00:53:0e', ifname: 'phy1-ap0', rx: null, tx: null } ],
			wired: [ { mac: C, port: 'lan2', rx: 1000000, tx: 30000000 } ]
		} },
		{ id: 'ap2', state: 'offline', age: 300, report: {
			mac: '02:00:5e:00:53:f2', stations: [ { mac: '02:00:5e:00:53:0f', ifname: 'phy0-ap0', rx: 5, tx: 5 } ]
		} }
	]
};

const WIRED = { hosts: [
	{ mac: AP, port: 'lan1' }, { mac: B, port: 'lan1' }, { mac: C, port: 'lan1' },
	{ mac: D, port: 'lan3' },
	{ mac: '02:00:5e:00:53:f2', port: 'lan2' }
] };

test('devrates pure helpers', () => {
	const dr = load('vantage.addons.devrates');
	assert.deepStrictEqual(dr.apIfnames(WIRELESS), [ 'phy0-ap0', 'phy1-ap0' ], 'access-point interfaces only, names checked');

	const sc = dr.stationCounters('phy1-ap0', [ { mac: A.toUpperCase(), rx: { bytes: 10 }, tx: { bytes: 20 } }, { mac: 'nope', rx: { bytes: 1 }, tx: { bytes: 1 } } ]);
	assert.deepStrictEqual(Object.keys(sc), [ A ]);
	assert.strictEqual(sc[A].src, 'wifi phy1-ap0');

	const ap = dr.apRates(COLLECTOR);
	assert.deepStrictEqual(ap.sta[B], { up: 64000, down: 2000000 }, 'AP station rx is its upload');
	assert.deepStrictEqual(ap.wired[C], { up: 1000000, down: 30000000 });
	assert.ok(!ap.sta['02:00:5e:00:53:0e'], 'no rate yet: left out, not 0');
	assert.ok(!ap.sta['02:00:5e:00:53:0f'], 'offline access point: none of its rates');
	assert.ok(ap.own[AP] && ap.known[B] && ap.known['02:00:5e:00:53:0f']);

	const lone = dr.lonePorts(WIRED, ap);
	assert.deepStrictEqual(Object.assign({}, lone), { lan3: D }, 'shared port, and a paired access point alone on its port, are no host\'s');

	assert.strictEqual(dr.step({ rx: 0, tx: 0, at: 0, src: 'x' }, { rx: 1000, tx: 2000, at: 2000, src: 'x' }).up, 4000);
	assert.strictEqual(dr.step({ rx: 0, tx: 0, at: 0, src: 'x' }, { rx: 1000, tx: 2000, at: 2000, src: 'y' }), null, 'source changed');
	assert.strictEqual(dr.step({ rx: 5000, tx: 0, at: 0, src: 'x' }, { rx: 1000, tx: 2000, at: 2000, src: 'x' }), null, 'counter went back');
	assert.strictEqual(dr.step({ rx: 0, tx: 0, at: 0, src: 'x' }, { rx: 1, tx: 1, at: 500, src: 'x' }), null, 'under a second');
	assert.strictEqual(dr.step({ rx: 0, tx: 0, at: 0, src: 'x' }, { rx: 1, tx: 1, at: 60000, src: 'x' }), null, 'a gap is no rate now');

	assert.strictEqual(dr.portCounter('lan3', { state: 'ok', ports: { lan3: { rx_bytes: 5, tx_bytes: 6, at: 100 } } }, null).src, 'chip lan3');
	assert.strictEqual(dr.portCounter('lan3', { state: 'busy', ports: {} }, { lan3: { statistics: { rx_bytes: 5, tx_bytes: 6 } } }).src, 'dev lan3');
	assert.strictEqual(dr.portCounter('lan3', null, {}), null);

	const merged = dr.merge([ { mac: A, up: 10, down: 20 }, { mac: D, up: 1, down: 2 } ], { [A]: { up: 100, down: 200, src: 'wifi' } });
	assert.deepStrictEqual([ merged[0].up, merged[0].down, merged[0].flowUp, merged[0].flowDown, merged[0].rateSrc ], [ 100, 200, 10, 20, 'wifi' ]);
	assert.strictEqual(merged[1].rateSrc, undefined, 'no counter: conntrack sums stand');
});

test('devrates sampler: two samples rate every source; ACL gates calls', async () => {
	const dr = load('vantage.addons.devrates');
	let bytes = { rx: 1000, tx: 5000 }, chip = { rx_bytes: 0, tx_bytes: 0, at: 1000 };
	rpc.answers['luci.vantage wireless'] = WIRELESS;
	rpc.answers['iwinfo assoclist'] = (dev) => assoc(bytes)(dev);
	rpc.answers['vantage.collector report'] = COLLECTOR;
	rpc.answers['luci.vantage wired'] = WIRED;
	rpc.answers['luci.vantage.ports counters'] = () => ({ state: 'ok', ports: { lan3: chip } });
	rpc.answers['network.device status'] = {};

	rpc.calls.length = 0;
	const none = dr.create(null);
	const r0 = await none.sample(1000);
	assert.deepStrictEqual(Object.keys(r0), [], 'no grants: nothing');
	assert.strictEqual(rpc.calls.length, 0, 'no grants: no call');

	const s = dr.create(() => true);
	const r1 = await s.sample(10000);
	assert.ok(!r1[A], 'one sample: no Wi-Fi rate yet');
	assert.strictEqual(r1[B].src, 'ap', 'the access point\'s rate at once');
	assert.strictEqual(r1[C].src, 'ap-port');

	bytes = { rx: 1000 + 125000, tx: 5000 + 1250000 };
	chip = { rx_bytes: 250000, tx_bytes: 500000, at: 3000 };
	const r2 = await s.sample(12000);
	assert.deepStrictEqual(r2[A], { up: 500000, down: 5000000, src: 'wifi' }, 'station rx (from it) is up, tx is down');
	assert.deepStrictEqual(r2[D], { up: 1000000, down: 2000000, src: 'port' }, 'lone port by the chip\'s own clock');
	assert.strictEqual(await s.sample(12500), r2, 'under a second: the last rates');
	assert.strictEqual(s.last(), r2);

	/* only Wi-Fi granted: no collector, no wired, no ports call */
	rpc.calls.length = 0;
	const w = dr.create((o, m) => (o === 'luci.vantage' && m === 'wireless') || o === 'iwinfo');
	await w.sample(1000);
	const objs = new Set(rpc.calls.map(c => c.object + ' ' + c.method));
	assert.deepStrictEqual([ ...objs ].sort(), [ 'iwinfo assoclist', 'luci.vantage wireless' ]);
});

test('flows view: device rows take counter rates; idle devices listed when busy', async () => {
	const view = load('view.vantage.flows');
	const acl = load('vantage.addons.acl');
	const now = 1797501700;
	acl.use({ ubus: {
		'luci.vantage.flows': [ 'status', 'devices', 'device', 'live', 'lookups' ],
		'luci.vantage': [ 'wireless', 'wired' ], 'iwinfo': [ 'assoclist' ], 'vantage.collector': [ 'report' ]
	} });
	rpc.answers['luci.vantage wireless'] = WIRELESS;
	rpc.answers['iwinfo assoclist'] = () => [];
	rpc.answers['vantage.collector report'] = COLLECTOR;
	rpc.answers['luci.vantage wired'] = { hosts: [] };
	rpc.answers['luci.vantage.flows status'] = { v: 1, acct: true, offload: 'sw', table: {}, dns: {}, geo: {}, cost: {} };
	rpc.answers['luci.vantage.flows devices'] = {
		v: 1, at: now, total: 1,
		devices: [ { mac: B, name: 'Laptop', src: 'alias', ip4: [], ip6: [], net: 'lan', up: 100, down: 200, flows: 3,
			apps: [], activity: { kind: 'quiet', conf: 'name' } } ],
		idle: [
			{ mac: C, name: 'NAS', src: 'alias', ip4: [], ip6: [], net: 'lan', up: 0, down: 0, flows: 0, apps: [], activity: { kind: 'quiet', conf: 'name' } },
			{ mac: D, name: 'Lamp', src: 'alias', ip4: [], ip6: [], net: 'lan', up: 0, down: 0, flows: 0, apps: [], activity: { kind: 'quiet', conf: 'name' } }
		]
	};

	const rows = view.deviceRows(rpc.answers['luci.vantage.flows devices'], { [B]: { up: 64000, down: 2000000, src: 'ap' } });
	assert.strictEqual(rows.length, 3);
	assert.strictEqual(rows[0].down, 2000000);
	assert.ok(view.rateTitle(rows[0]).includes('access point'));
	assert.ok(view.rateTitle(rows[1]).includes('connection tracking'));

	location.hash = '#now';
	const data = await view.load();
	const el = view.render(data);
	await flush();
	const text = el.textContent;
	assert.ok(text.includes('Laptop'), 'device with frozen conntrack counters shown by its AP rate');
	assert.ok(text.includes('2000000 bit/s'), 'AP-reported down rate');
	assert.ok(text.includes('Active right now'), 'quiet by conntrack, busy by counters');
	assert.ok(text.includes('NAS') && text.includes('Active on the local network'), 'idle device busy on its port');
	assert.ok(!text.includes('Lamp'), 'idle and quiet: hidden');
	const span = el.querySelectorAll('span').find(s => s.getAttribute && /from its port on an access point/.test(s.getAttribute('title') || ''));
	assert.ok(span, 'rate tooltip names its source');
});

test('device panel: traffic line from counters, else conntrack', async () => {
	const panel = load('vantage.addons.panel.flows');
	const kit = load('vantage.addons.kit');
	const acl = load('vantage.addons.acl').use({ ubus: {
		'luci.vantage.flows': [ 'device' ], 'vantage.collector': [ 'report' ]
	} });
	rpc.answers['vantage.collector report'] = COLLECTOR;
	rpc.answers['luci.vantage.flows device'] = { v: 1, device: { mac: B, up: 1, down: 2, apps: [], activity: { kind: 'quiet' } }, flows: [] };
	const ctx = { mac: B, device: {}, kit, acl };
	/* the panel's sampler answers its last rates within a second */
	await new Promise((r) => setTimeout(r, 1100));
	const node = panel.render(await panel.load(ctx), ctx);
	assert.ok(node.textContent.includes('2000000 bit/s'), node.textContent);
	assert.ok(node.textContent.includes('as its access point counts it'));
	assert.ok(node.textContent.includes('Active on the local network'));

	const plain = panel.trafficLine({ up: 5, down: 7 }, null, kit);
	assert.ok(plain.textContent.includes('7 bit/s') && plain.textContent.includes('internet connections only'));
});
