'use strict';
/* what a refresh must leave alone: a newer choice, typed text, an open
   list, rows loaded by hand */
const test = require('node:test');
const assert = require('node:assert');
const { load, rpc, poll, flush } = require('./luci-stub');

const later = () => { let done; const p = new Promise(r => { done = r; }); return { p, done }; };
const settle = async () => { for (let i = 0; i < 6; i++) await flush(); };

function canvas() {
	Object.getPrototypeOf(E('canvas')).getContext = () => new Proxy({ measureText: () => ({ width: 20 }) }, {
		get: (o, k) => k in o ? o[k] : () => {}, set: (o, k, v) => { o[k] = v; return true; }
	});
	global.history = { replaceState: (_s, _t, u) => { location.hash = u; } };
}

test('kit.redraw keeps the field being typed in; kit.heldOpen ends after 10 s', () => {
	const kit = load('vantage.addons.kit');
	const slot = E('div');
	const draw = () => {
		while (slot.firstChild) slot.removeChild(slot.firstChild);
		slot.appendChild(E('input', { 'type': 'search', 'aria-label': 'Find', 'value': '' }));
		slot.appendChild(E('div', { 'class': 'vx-table-wrap' }));
		slot.appendChild(E('select', { 'aria-label': 'Pick' }));
	};
	draw();
	const before = slot.querySelector('input');
	before.focus();
	before.value = 'lap';
	before.setSelectionRange(2, 2);
	slot.querySelector('.vx-table-wrap').scrollLeft = 40;
	kit.redraw(slot, draw);
	const after = slot.querySelector('input');
	assert.notStrictEqual(after, before);
	assert.strictEqual(document.activeElement, after);
	assert.deepStrictEqual([ after.value, after.selectionStart ], [ 'lap', 2 ]);
	assert.strictEqual(slot.querySelector('.vx-table-wrap').scrollLeft, 40);
	assert.strictEqual(kit.heldOpen(slot), false);

	slot.querySelector('select').focus();
	const real = Date.now;
	try {
		assert.strictEqual(kit.heldOpen(slot), true);
		assert.strictEqual(kit.heldOpen(E('div')), false, 'a list elsewhere');
		assert.strictEqual(kit.heldOpen(slot), true);
		Date.now = () => real() + 11000;
		assert.strictEqual(kit.heldOpen(slot), false);
	} finally {
		Date.now = real;
		document.activeElement = null;
	}
});

test('data map: a late answer does not replace a newer choice; no summary is not fatal', async () => {
	canvas();
	const view = load('view.vantage.geo');
	load('vantage.addons.acl').use({ ubus: { 'luci.vantage.geo': [ 'status', 'summary', 'destinations' ], 'luci.vantage.sync': [ 'status' ] } });
	const sum = (cc) => ({ v: 1, total: [ 10, 10 ], home_share: 0.5, cdn_share: 0, unplaced_share: 0,
		countries: [ { cc, share: 1, bytes: 20, sent: 10, recv: 10 } ], asns: [], owners: [], devices: [] });
	rpc.answers['luci.vantage.geo status'] = { v: 1, db: { state: 'ok', month: '2026-12' }, home: { cc: 'SG' }, days: { first: '2026-11-01', last: '2026-12-17' }, sync: {} };
	rpc.answers['luci.vantage.geo destinations'] = { v: 1, rows: [ { ip: '192.0.2.9', cc: 'SG', macs: [], rate: [ 1, 1 ] } ], total: 1 };
	rpc.answers['luci.vantage.sync status'] = { v: 1, enabled: false, blobs: {} };
	rpc.answers['luci.vantage.geo summary'] = null;
	location.hash = '#p=live';
	poll.added.length = 0;
	const el = view.render(await view.load());
	assert.ok(el.textContent.includes('By network'));

	const wait = { '7d': later(), '30d': later() };
	rpc.answers['luci.vantage.geo summary'] = (p) => wait[p].p;
	const press = (t) => el.querySelectorAll('button').find(b => b.textContent === t).click();
	press('7 days');
	press('30 days');
	wait['30d'].done(sum('NL'));
	await settle();
	assert.ok(el.textContent.includes('NL'));
	wait['7d'].done(sum('JP'));
	await settle();
	assert.ok(!el.textContent.includes('JP'), 'the 7 days answer came late');

	/* a long period is not added up at the live pace */
	rpc.calls.length = 0;
	await poll.added[0].fn();
	assert.strictEqual(rpc.calls.length, 0);
});

test('performance: programs of one group are not filed under another', async () => {
	const page = load('view.vantage.perf');
	const plugin = require('../dev/fixtures/addons/luci.vantage.perf-plugin.js');
	load('vantage.addons.acl').acls = null;
	rpc.answers['session access'] = { ubus: { 'luci.vantage.perf': [ 'status', 'now', 'history', 'programs', 'boots' ], 'luci.vantage.addons': [ 'services' ], 'luci.vantage.sync': [ 'status' ] } };
	rpc.answers['luci.vantage.addons services'] = { v: 1, services: { perf: { installed: true, enabled: true, running: true } } };
	[ 'status', 'now', 'boots' ].forEach(m => { rpc.answers['luci.vantage.perf ' + m] = () => plugin.call({}, m, {}).result[1]; });
	rpc.answers['luci.vantage.perf history'] = (range) => plugin.call({}, 'history', { range }).result[1];
	const progs = (name) => ({ v: 1, programs: [ { name, cpu: 1, mem: 1024, n: 1 } ] });
	let first = null;
	rpc.answers['luci.vantage.perf programs'] = (g) => { first = g; return progs('program of ' + g); };
	poll.added.length = 0;
	const el = page.render(await page.load());
	const rows = () => el.querySelectorAll('tr.vx-perf-svc-row');
	rows()[0].click();
	await settle();
	assert.ok(first && el.textContent.includes('program of ' + first));
	const slow = later();
	rpc.answers['luci.vantage.perf programs'] = (g) => g === first ? slow.p : new Promise(() => {});
	const tick = poll.added[0].fn();
	rows()[1].click();       /* another group, while the poll is under way */
	slow.done(progs('program of ' + first));
	await tick;
	assert.ok(!el.textContent.includes('program of ' + first), 'the first group\'s programs under the second');
});

test('roam log: rows loaded by hand stay through a refresh', () => {
	const page = load('view.vantage.roam');
	const ev = (...t) => t.map(x => ({ t: x }));
	const shown = ev(50, 40, 30, 20, 10);
	assert.deepStrictEqual(page.olderRows(shown, ev(60, 50, 40), null), ev(30, 20, 10));
	assert.deepStrictEqual(page.olderRows(shown, ev(60, 50, 40), 20), ev(30, 20), 'outside the period');
	assert.deepStrictEqual(page.olderRows(shown, ev(90, 80, 70), null), [], 'rows between would be missing');
	assert.deepStrictEqual(page.olderRows(ev(50, 40), ev(50, 40), null), []);
	assert.deepStrictEqual(page.olderRows(shown, [], null), []);
});

test('connections: the search keeps the focus while the list is redrawn', async () => {
	const page = load('view.vantage.flows');
	load('vantage.addons.acl').use({ ubus: { 'luci.vantage.flows': [ 'status', 'devices', 'live' ] } });
	rpc.answers['luci.vantage.flows status'] = { v: 1, dns: { source: 'none' } };
	rpc.answers['luci.vantage.flows devices'] = { v: 1, devices: [] };
	location.hash = '';
	const el = page.render(await page.load());
	await settle();
	for (const text of [ 't', 'tv' ]) {
		const box = el.querySelector('input.vx-search');
		if (text === 't') box.focus();
		assert.strictEqual(document.activeElement, box, 'before "' + text + '"');
		box.value = text;
		box.dispatch('input');
	}
	assert.strictEqual(document.activeElement, el.querySelector('input.vx-search'));
	assert.strictEqual(el.querySelector('input.vx-search').value, 'tv');
	document.activeElement = null;
});

test('uplinks: a typed MAC address and an open list stay through the poll', async () => {
	const page = load('view.vantage.linkpool');
	const plugin = require('../dev/fixtures/addons/linkpool-plugin');
	load('vantage.addons.acl').use({ ubus: { linkpool: [ 'status', 'set' ], 'luci-rpc': [ 'getHostHints' ] } });
	const st = Object.assign(plugin.status(plugin.initialState()), { scope: 'hosts' });
	rpc.answers['linkpool status'] = () => JSON.parse(JSON.stringify(st));
	rpc.answers['luci-rpc getHostHints'] = {};
	poll.added.length = 0;
	const el = page.render(await page.load());
	const mac = () => el.querySelectorAll('input').find(i => i.getAttribute('aria-label') === 'Device MAC address');
	mac().value = '00:00:5E';
	mac().dispatch('input');
	const old = mac();
	await poll.added[0].fn();
	assert.notStrictEqual(mac(), old);
	assert.strictEqual(mac().value, '00:00:5E');
	const sel = el.querySelector('select');
	sel.focus();
	await poll.added[0].fn();
	assert.strictEqual(el.querySelector('select'), sel, 'not rebuilt while open');
	document.activeElement = null;
});

test('kit.redraw: a button found by its key keeps the focus, long lists their place', () => {
	const kit = load('vantage.addons.kit');
	const slot = E('div');
	const draw = () => {
		while (slot.firstChild) slot.removeChild(slot.firstChild);
		slot.appendChild(E('button', { 'data-key': 'one' }, [ '1' ]));
		slot.appendChild(E('div', { 'class': 'vx-lp-pick-list' }));
	};
	draw();
	slot.querySelector('button').focus();
	slot.querySelector('.vx-lp-pick-list').scrollTop = 120;
	const old = slot.querySelector('button');
	kit.redraw(slot, draw);
	assert.notEqual(slot.querySelector('button'), old);
	assert.equal(document.activeElement, slot.querySelector('button'));
	assert.equal(slot.querySelector('.vx-lp-pick-list').scrollTop, 120);
});
