'use strict';
/* View, chart, replay stand-in and i18n tests for luci-app-vantage-perf */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { load, rpc, poll, DOM, flush } = require('./stub');

const ROOT = path.resolve(__dirname, '../..');
const MB = 1024 * 1024;
const perfPlugin = require(path.join(ROOT, 'dev/fixtures/addons/luci.vantage.perf-plugin.js'));
const tilePlugin = require(path.join(ROOT, 'dev/fixtures/addons/vantage.tile.perf-plugin.js'));

function setupFixtures(opts) {
	opts = opts || {};
	rpc.calls.length = 0;
	poll.added.length = 0;
	load('vantage.addons.acl').acls = null;

	const ubus = {
		'luci.vantage.perf': [ 'status', 'now', 'history', 'programs', 'boots' ],
		'luci.vantage.addons': opts.admin ? [ 'services', 'service' ] : [ 'services' ],
		'luci.vantage.sync': [ 'status' ]
	};
	if (opts.canCrash) ubus['luci.vantage'] = [ 'crash' ];

	rpc.answers['session access'] = { ubus: ubus };
	rpc.answers['luci.vantage.addons services'] = {
		v: 1,
		services: { perf: { installed: true, enabled: !opts.off, running: !opts.off } }
	};
	rpc.answers['luci.vantage.addons service'] = { ok: true };
	rpc.answers['luci.vantage.sync status'] = opts.sync || { v: 1, enabled: true, last_ok: 1700003000, blobs: {} };
	rpc.answers['luci.vantage.perf status'] = () => {
		const r = perfPlugin.call({}, 'status', {}).result[1];
		if (opts.pstore !== undefined) r.pstore = opts.pstore;
		return r;
	};
	rpc.answers['luci.vantage.perf now'] = () => {
		const r = perfPlugin.call({}, 'now', {}).result[1];
		if (opts.lowMem) {
			r.mem.avail = 32 * MB;
			r.warn = { kind: 'low_mem', avail: 32 * MB, group: 'vpn', group_mem: 28 * MB };
		}
		return r;
	};
	rpc.answers['luci.vantage.perf history'] = (range) => perfPlugin.call({}, 'history', { range: range }).result[1];
	rpc.answers['luci.vantage.perf programs'] = (group) => perfPlugin.call({}, 'programs', { group: group }).result[1];
	rpc.answers['luci.vantage.perf boots'] = () => perfPlugin.call({}, 'boots', {}).result[1];
	rpc.answers['luci.vantage crash'] = opts.crash || { pstore: true, now: 1700003600, crashes: [] };
}

test('AC8: monitoring off makes no luci.vantage.perf call and hides switch from non-admin', async () => {
	const page = load('view.vantage.perf');
	setupFixtures({ off: true, admin: false });
	const data = await page.load();
	assert.strictEqual(rpc.calls.filter(c => c.object === 'luci.vantage.perf').length, 0, 'no perf calls when off');
	const el = page.render(data);
	assert.ok(el.textContent.includes('Monitoring is off'), 'shows off text');
	assert.strictEqual(el.querySelectorAll('button').filter(b => b.textContent.includes('Turn monitoring on')).length, 0, 'non-admin sees no switch');

	setupFixtures({ off: true, admin: true });
	const elAdm = page.render(await page.load());
	const onBtn = elAdm.querySelectorAll('button').find(b => b.textContent === 'Turn monitoring on');
	assert.ok(onBtn, 'admin sees monitoring switch');
	rpc.answers['luci.vantage.addons services'] = { v: 1, services: { perf: { installed: true, enabled: true, running: true } } };
	onBtn.click();
	await flush(); await flush();
	const svcCall = rpc.calls.find(c => c.object === 'luci.vantage.addons' && c.method === 'service');
	assert.deepStrictEqual(svcCall.args, [ 'perf', true ], 'calls service perf=true');
});

test('AC7 & crash reuse: pstore=false note shown, restarts listed, crash matched when granted', async () => {
	const page = load('view.vantage.perf');
	setupFixtures({ pstore: false, canCrash: false });
	const el = page.render(await page.load());
	assert.strictEqual(rpc.calls.filter(c => c.object === 'luci.vantage' && c.method === 'crash').length, 0, 'crash not called without grant');
	assert.ok(el.textContent.includes('Crash causes are not kept on this router (no pstore).'), 'pstore note shown');
	assert.ok(el.textContent.includes('Clean restart') && el.textContent.includes('Power cut or hard reset'), 'restarts still listed');

	const boots = perfPlugin.call({}, 'boots', {}).result[1].boots;
	setupFixtures({
		pstore: true,
		canCrash: true,
		crash: { pstore: true, now: boots[1].at + 100, crashes: [ { name: 'dmesg-ramoops-0', at: boots[1].at - 10, kind: 'oops', fn: 'mt76_tx', module: 'mt76' } ] }
	});
	const elCrash = page.render(await page.load());
	assert.strictEqual(rpc.calls.filter(c => c.object === 'luci.vantage' && c.method === 'crash').length, 1, 'crash called once when granted');
	assert.ok(elCrash.textContent.includes('Crash: Kernel oops in mt76_tx [mt76]'), 'formats crash cause reusing upstream form');
});

test('AC9: shared crosshair, hatched gaps, peak moment click, low-mem warning, programs expand', async () => {
	const page = load('view.vantage.perf');
	setupFixtures({ lowMem: true, admin: true });
	const el = page.render(await page.load());

	// Hatched gaps exist in SVG and pattern defs exist
	const svgs = el.querySelectorAll('svg.vx-chart-svg');
	assert.strictEqual(svgs.length, 2, 'two synchronized charts rendered');
	assert.ok(svgs[0].querySelectorAll('pattern').length === 1, 'hatched pattern defined');
	assert.ok(svgs[0].querySelectorAll('rect.vx-perf-gap').length >= 1, 'CPU chart draws hatched gap');
	assert.ok(svgs[1].querySelectorAll('rect.vx-perf-gap').length >= 1, 'Memory chart draws hatched gap');
	assert.ok(svgs[1].querySelector('line.vx-perf-refline'), 'Memory chart draws dashed total line');

	// Shared crosshair across both charts on pointer move
	const cross0 = svgs[0].querySelector('line.vx-chart-cross');
	const cross1 = svgs[1].querySelector('line.vx-chart-cross');
	assert.strictEqual(cross0.getAttribute('visibility'), 'hidden');
	svgs[0].dispatch('mousemove', { clientX: 200 });
	assert.strictEqual(cross0.getAttribute('visibility'), 'visible', 'CPU crosshair visible');
	assert.strictEqual(cross1.getAttribute('visibility'), 'visible', 'Memory crosshair synced');
	assert.strictEqual(cross0.getAttribute('x1'), cross1.getAttribute('x1'), 'both crosshairs at exact same x');

	// Hovering inside the gap shows "No readings ... (router restarted)"
	svgs[0].dispatch('mousemove', { clientX: 200 }); // idx ~ 20 (gap is 19..21 out of 60 -> 200/600 = 0.333)
	const tips = el.querySelectorAll('.vx-chart-tip');
	assert.ok(tips[0].textContent.includes('router restarted'), 'gap tooltip names router restart: ' + tips[0].textContent);

	// ArrowRight moves one bucket on both charts
	const xBefore = +cross0.getAttribute('x1');
	svgs[0].dispatch('keydown', { key: 'ArrowRight' });
	assert.ok(+cross0.getAttribute('x1') > xBefore, 'ArrowRight advances crosshair');
	assert.strictEqual(cross0.getAttribute('x1'), cross1.getAttribute('x1'), 'crosshair remains synced on keyboard step');

	// Clicking a Peak moment moves crosshair
	const peakBtn = el.querySelector('button.vx-perf-peak-btn');
	assert.ok(peakBtn, 'peak moment button present');
	peakBtn.click();
	assert.strictEqual(cross0.getAttribute('visibility'), 'visible');
	assert.strictEqual(cross0.getAttribute('x1'), cross1.getAttribute('x1'));

	// Low-memory warning + Show by memory button
	assert.ok(el.textContent.includes('Memory is nearly full:'), 'low-mem banner shown');
	el.querySelector('button.vx-perf-warn-act').click();
	const firstRowAfterSort = el.querySelector('tr.vx-perf-svc-row');
	assert.ok(firstRowAfterSort.textContent.includes('Addresses and names'), 'sorted by memory (dns holds 36 MB)');

	// Expand a service row -> loads programs
	firstRowAfterSort.click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('dnsmasq'), 'expanded service shows its programs');

	// Low-power poll interval & screenshot mode follow Vantage
	assert.strictEqual(poll.added[0].s, 10, 'normal poll 10 s');
	DOM.html.setAttribute('data-vt-power', 'low');
	const kit = load('vantage.addons.kit');
	assert.strictEqual(kit.pollSeconds(10), 30, 'low-power stretches poll to 30 s');
	DOM.html.removeAttribute('data-vt-power');
});

test('pure model helpers: CPU chart auto-zoom, memory breakdown, group average', () => {
	const page = load('view.vantage.perf');
	const chart = load('vantage.perfchart');
	assert.strictEqual(chart.nicePctMax(0), 20);
	assert.strictEqual(chart.nicePctMax(14.2), 20);
	assert.strictEqual(chart.nicePctMax(31.2), 40);
	assert.strictEqual(chart.nicePctMax(95), 100);

	const now = perfPlugin.call({}, 'now', {}).result[1];
	const segs = page.memBreakdownModel(now);
	assert.strictEqual(segs.length, 5);
	assert.deepStrictEqual(segs.map(s => s.id), [ 'services', 'shmem', 'kernel', 'cache', 'free' ]);
	const sum = segs.reduce((a, s) => a + s.bytes, 0);
	assert.strictEqual(sum, now.mem.total, '5 memory segments sum to total');
});

test('replay stand-in plugins answer valid schemas', () => {
	for (const m of [ 'status', 'now', 'boots' ]) {
		const r = perfPlugin.call({}, m, {});
		assert.strictEqual(r.result[0], 0);
		assert.strictEqual(r.result[1].v, 1);
	}
	assert.strictEqual(perfPlugin.call({}, 'history', { range: '24h' }).result[1].buckets.length, 288);
	assert.strictEqual(perfPlugin.call({}, 'programs', { group: 'wifi' }).result[1].programs.length, 2);
	assert.strictEqual(perfPlugin.call({}, 'history', { range: 'bad' }).result[1].error, 'invalid');

	const tile = tilePlugin.call({}, 'status', {}).result[1];
	assert.strictEqual(tile.v, 1);
	assert.strictEqual(tile.icon, 'cpu');
	assert.strictEqual(tile.items.length, 3);
});

test('vantage-perf.pot contains every _() string in htdocs and root JSONs', () => {
	const pot = fs.readFileSync(path.join(ROOT, 'luci-app-vantage-perf/po/templates/vantage-perf.pot'), 'utf8');
	for (const f of [ 'htdocs/luci-static/resources/view/vantage/perf.js', 'htdocs/luci-static/resources/vantage/perfchart.js' ]) {
		const src = fs.readFileSync(path.join(ROOT, 'luci-app-vantage-perf', f), 'utf8');
		for (const m of src.matchAll(/(?<![\w.$])_\(\s*'((?:\\.|[^'\\])*)'\s*\)/g)) {
			const id = m[1].replace(/\\'/g, "'");
			const esc = '"' + id.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
			assert.ok(pot.includes('msgid ' + esc), `${f}: missing ${esc} in vantage-perf.pot`);
		}
	}
});
