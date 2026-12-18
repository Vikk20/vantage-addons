'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { ROOT, packages } = require('../helpers');
const { load, rpc, poll, DOM, required, flush } = require('../luci-stub');

function findUcode() {
	if (process.env.UCODE && fs.existsSync(process.env.UCODE)) return process.env.UCODE;
	for (const p of [
		path.join(ROOT, 'dev/.tools/bin/ucode'),
		path.join(ROOT, '../vantage-addons/dev/.tools/bin/ucode')
	]) {
		if (fs.existsSync(p)) return p;
	}
	return null;
}

const UCODE = findUcode();
const UCODE_DIR = path.join(ROOT, 'tests/ucode');

test('ucode geo.test.uc', { skip: !UCODE && 'no host ucode (dev/tools/build-ucode.sh or $UCODE)' }, () => {
	const libs = packages().map(p => path.join(ROOT, p, 'root/usr/share/ucode')).filter(d => fs.existsSync(d));
	const args = [ '-S' ];
	for (const l of libs.concat([ path.join(UCODE_DIR, 'lib'), path.join(UCODE_DIR, 'stubs') ]))
		args.push('-L', l);
	args.push(path.join(__dirname, 'geo.test.uc'));
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-geo-uc-'));
	const env = Object.assign({}, process.env, { VX_TMP: tmp, TZ: 'IST-5:30' });
	try {
		const r = spawnSync(UCODE, args, { cwd: ROOT, encoding: 'utf8', timeout: 60000, env });
		if (r.status !== 0)
			assert.fail(`geo.test.uc exited ${r.status}\n${r.stdout}${r.stderr}`);
	} finally {
		fs.rmSync(tmp, { recursive: true, force: true });
	}
});

test('geo view: renders headline, globe, attribution, lists, hash state, and admin controls', async () => {
	const view = load('view.vantage.geo');
	load('vantage.addons.acl').use({
		ubus: {
			'luci.vantage.geo': [ 'status', 'summary', 'destinations', 'device', 'set_home', 'db_fetch' ],
			'luci.vantage.sync': [ 'status' ]
		}
	});

	assert.strictEqual(view.periodEnabled('live', null), true);
	assert.strictEqual(view.periodEnabled('yesterday', { first: '2026-12-17', last: '2026-12-17' }), false);
	assert.strictEqual(view.periodEnabled('yesterday', { first: '2026-12-16', last: '2026-12-17' }), true);
	assert.strictEqual(view.periodEnabled('30d', { first: '2026-12-01', last: '2026-12-17' }), true);
	assert.strictEqual(view.dbStateText({ state: 'missing' }).kind, 'warn');
	assert.strictEqual(view.dbStateText({ state: 'ok', month: '2026-12' }).text, 'Location data from 2026-12');

	const geoPlugin = require('../../dev/fixtures/addons/luci.vantage.geo-plugin.js');
	const syncPlugin = require('../../dev/fixtures/addons/sync-plugin.js');
	const store = {};

	rpc.calls.length = 0;
	rpc.answers['luci.vantage.geo status'] = () => geoPlugin.call(store, 'status', {}).result[1];
	rpc.answers['luci.vantage.geo summary'] = (p, m, d) => geoPlugin.call(store, 'summary', { period: p, mac: m, dir: d }).result[1];
	rpc.answers['luci.vantage.geo destinations'] = (p, m) => geoPlugin.call(store, 'destinations', { period: p, mac: m }).result[1];
	rpc.answers['luci.vantage.geo set_home'] = (cc, asn, lat, lon) => geoPlugin.call(store, 'set_home', { cc, asn, lat, lon }).result[1];
	rpc.answers['luci.vantage.geo db_fetch'] = () => geoPlugin.call(store, 'db_fetch', {}).result[1];
	rpc.answers['luci.vantage.sync status'] = () => syncPlugin.call(store, 'status', {}).result[1];

	/* Stub canvas getContext and history.replaceState for globe/hash in DOM stub */
	const origGetCtx = Object.getPrototypeOf(E('canvas')).getContext;
	const origHistory = global.history;
	global.history = { replaceState: (_s, _t, u) => { location.hash = u; } };
	Object.getPrototypeOf(E('canvas')).getContext = () => new Proxy({ measureText: (t) => ({ width: t.length * 7 }) }, {
		get: (o, k) => k in o ? o[k] : () => {},
		set: (o, k, v) => { o[k] = v; return true; }
	});

	try {
		location.hash = '#p=today&mac=00%3A00%3A5e%3A00%3A53%3A01';
		const loaded = await view.load();
		const el = view.render(loaded);
		const text = el.textContent;

		assert.ok(text.includes('70 %'), 'home share displayed');
		assert.ok(text.includes('IP geolocation by DB-IP'), 'DB-IP attribution present');
		assert.ok(text.includes('ASN data: iptoasn.com'), 'iptoasn attribution present');
		assert.ok(text.includes('Land: Natural Earth'), 'Natural Earth attribution present');
		assert.ok(el.querySelectorAll('a').some(a => a.getAttribute('href') === 'https://db-ip.com'), 'DB-IP link present');
		assert.ok(text.includes('Busiest destinations'), 'destinations card shown for today');
		assert.ok(text.includes('cdn.example.net'), 'destination host shown');

		/* Select SG country row -> updates location.hash and filters ASN list */
		const sgBtn = el.querySelectorAll('button.vx-geo-row-btn').find(b => b.textContent.includes('SG'));
		assert.ok(sgBtn, 'SG country button rendered');
		sgBtn.click();
		assert.ok(location.hash.includes('cc=SG'), 'hash reflects selected country');

		/* Switch to 7 days -> destinations card hidden */
		el.querySelectorAll('button').find(b => b.textContent === '7 days').click();
		await flush(); await flush();
		assert.ok(location.hash.includes('p=7d'), 'hash reflects period switch');
		assert.ok(!el.textContent.includes('Busiest destinations'), 'destinations hidden outside Live/Today');
	} finally {
		if (origHistory === undefined) delete global.history;
		else global.history = origHistory;
		if (origGetCtx === undefined) delete Object.getPrototypeOf(E('canvas')).getContext;
		else Object.getPrototypeOf(E('canvas')).getContext = origGetCtx;
	}
});

test('geo view: missing DB and unset home prompts admin, read-only hides buttons', async () => {
	const view = load('view.vantage.geo');
	load('vantage.addons.acl').use({
		ubus: { 'luci.vantage.geo': [ 'status', 'summary', 'destinations' ], 'luci.vantage.sync': [ 'status' ] }
	});
	DOM.html.setAttribute('data-vt-power', 'low');
	DOM.store.set('vantage.private.v1', '1');
	poll.added.length = 0;

	rpc.answers['luci.vantage.geo status'] = {
		v: 1, db: { state: 'missing', source: 'server' },
		home: { cc: null, asn: null, from: 'none' },
		days: { first: null, last: null }, sync: {}
	};
	rpc.answers['luci.vantage.geo summary'] = {
		v: 1, at: 100, period: 'live', total: [ 0, 0 ], home_share: null, cdn_share: 0, unplaced_share: 0,
		countries: [], asns: [], owners: [], devices: []
	};
	rpc.answers['luci.vantage.geo destinations'] = { v: 1, at: 100, rows: [], total: 0 };

	const origGetCtx = Object.getPrototypeOf(E('canvas')).getContext;
	Object.getPrototypeOf(E('canvas')).getContext = () => new Proxy({ measureText: () => ({ width: 20 }) }, {
		get: (o, k) => k in o ? o[k] : () => {},
		set: (o, k, v) => { o[k] = v; return true; }
	});
	try {
		location.hash = '#p=live';
		const loaded = await view.load();
		const el = view.render(loaded);
		assert.ok(el.classList.contains('vx-private'), 'screenshot mode applied');
		assert.ok(poll.added.some(p => p.s >= 30), 'low-power slows live poll to 30s');
		assert.ok(el.textContent.includes('Set home to see what stays in the country'));
		assert.ok(el.textContent.includes('Location data is not on the router yet'));
		assert.ok(!el.textContent.includes('Fetch now'), 'Fetch now hidden for read-only login');
	} finally {
		DOM.html.removeAttribute('data-vt-power');
		DOM.store.delete('vantage.private.v1');
		if (origGetCtx === undefined) delete Object.getPrototypeOf(E('canvas')).getContext;
		else Object.getPrototypeOf(E('canvas')).getContext = origGetCtx;
	}
});

test('geo device panel: renders top countries and link to Data map', async () => {
	const panel = load('vantage.addons.panel.geo');
	const kit = load('vantage.addons.kit');
	const geoPlugin = require('../../dev/fixtures/addons/luci.vantage.geo-plugin.js');
	rpc.answers['luci.vantage.geo device'] = geoPlugin.call({}, 'device', { mac: '00:00:5e:00:53:01' }).result[1];
	const ctx = { mac: '00:00:5e:00:53:01', kit };
	const data = await panel.load(ctx);
	const node = panel.render(data, ctx);
	assert.ok(node.textContent.includes('IN'));
	assert.ok(node.textContent.includes('72 %'));
	assert.ok(node.querySelector('a').getAttribute('href').endsWith('admin/insights/map#p=today&mac=00%3A00%3A5e%3A00%3A53%3A01'));
});
