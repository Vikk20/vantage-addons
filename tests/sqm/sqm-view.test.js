'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { load, rpc, poll, ui, DOM, flush } = require('./stub');

const ROOT = path.resolve(__dirname, '../..');
const DATA = JSON.parse(fs.readFileSync(path.join(ROOT, 'dev/fixtures/addons/sqm-data.json'), 'utf8'));

/* Port of upstream model.tile() contract rules (docs/TILES.md & 08-sqm.md #6) */
const TILE_UNITS = [ '', '%', 'ms', 's', 'dBm', 'dB', 'MHz', 'B', 'bit/s' ];
const TILE_ICONS = [ 'pulse', 'globe', 'signal', 'port', 'lock', 'cpu', 'memory', 'disk', 'router', 'wifi', 'users' ];
const TILE_LEVELS = [ 'ok', 'warn', 'err', 'off' ];
const TILE_PAGE = /^admin(\/[A-Za-z0-9_-]{1,32}){1,4}$/;
const TILE_NUM_MAX = 1e15;

function validateTile(reply) {
	assert.ok(reply && typeof reply === 'object' && !Array.isArray(reply));
	assert.strictEqual(reply.v, 1);
	assert.ok(typeof reply.title === 'string' && reply.title.length >= 1 && reply.title.length <= 32);
	if (reply.icon != null) assert.ok(TILE_ICONS.includes(reply.icon));
	if (reply.state != null) assert.ok(TILE_LEVELS.includes(reply.state));
	if (reply.note != null) assert.ok(typeof reply.note === 'string' && reply.note.length <= 64);
	if (reply.every != null) assert.ok(Number.isInteger(reply.every) && reply.every >= 5 && reply.every <= 300);
	if (reply.page != null) assert.ok(TILE_PAGE.test(reply.page));
	assert.ok(Array.isArray(reply.items) && reply.items.length <= 8);
	const seen = new Set();
	for (const x of reply.items) {
		assert.ok(typeof x.label === 'string' && x.label.length >= 1 && x.label.length <= 32);
		assert.ok(!seen.has(x.label.toLowerCase()), 'unique label: ' + x.label);
		seen.add(x.label.toLowerCase());
		const unit = x.unit == null ? '' : x.unit;
		assert.ok(TILE_UNITS.includes(unit), 'valid unit: ' + unit);
		if (x.value != null) {
			assert.ok(typeof x.value === 'number' && isFinite(x.value) && Math.abs(x.value) < TILE_NUM_MAX);
		} else {
			assert.ok(typeof x.text === 'string' && x.text.length > 0 && x.text.length <= 48);
		}
		if (x.rate) {
			assert.ok(x.value != null && x.value >= 0 && (unit === '' || unit === 'B'));
			assert.ok(x.max == null, 'max never with rate');
		}
		if (x.max != null) {
			assert.ok(!x.rate && x.value != null && x.max > 0 && x.max < TILE_NUM_MAX);
		}
		if (x.level != null) assert.ok(TILE_LEVELS.includes(x.level));
	}
}

test('sqm view: pure model helpers', () => {
	const page = load('view.vantage.sqm');
	assert.strictEqual(page.gradeTone('A'), 'ok');
	assert.strictEqual(page.gradeTone('C'), 'warn');
	assert.strictEqual(page.gradeTone('F'), 'err');
	assert.strictEqual(page.fmtMs(3.95), '3.95 ms');
	assert.strictEqual(page.fmtSignedMs(-4), '−4 ms');
	assert.strictEqual(page.fmtSignedMs(6), '+6 ms');
	assert.strictEqual(page.hasMenuPath({ children: { admin: { children: { network: { children: { sqm: {} } } } } } }, 'admin/network/sqm'), true);
	assert.strictEqual(page.hasMenuPath({ children: {} }, 'admin/network/sqm'), false);

	const cmp = page.comparePrevious(DATA.tests);
	assert.strictEqual(cmp.length, 2);
	assert.strictEqual(cmp[0].diff_ms, -10.5);
	assert.strictEqual(cmp[1].diff_ms, null);

	const dm = page.dirModel({ rate: 100000000, conf_rate: 200000000, saturated: false, is_cake: true, tins: [] });
	assert.strictEqual(dm.pct, 50);

	const b = page.statusBanners({ sqm_installed: true }, { v: 1, enabled: true, warn: { kind: 'drops', args: { dir: 'down', value: 75, limit: 50 } }, dirs: { down: { saturated: true }, up: { saturated: false } } });
	assert.strictEqual(b.length, 2);
	assert.ok(b[0].text.includes('75/s'));
	assert.ok(b[1].text.includes('shaper is full'));
});

test('sqm view: renders directions, tins, charts, SQM settings link, and admin test card', async () => {
	const acl = load('vantage.addons.acl');
	acl.use({
		ubus: {
			'luci.vantage.sqm': [ 'status', 'now', 'history', 'tests', 'test_start', 'test_status', 'set_test' ],
			'luci.vantage.sync': [ 'status' ]
		}
	});
	ui.menu.load = () => Promise.resolve({ children: { admin: { children: { network: { children: { sqm: { title: 'SQM QoS' } } } } } } });

	const sqmPlugin = require('../../dev/fixtures/addons/luci.vantage.sqm-plugin');
	rpc.answers['luci.vantage.sqm status'] = () => sqmPlugin.call(null, 'status', {}).result[1];
	rpc.answers['luci.vantage.sqm now'] = () => sqmPlugin.call(null, 'now', {}).result[1];
	rpc.answers['luci.vantage.sqm history'] = (r) => sqmPlugin.call(null, 'history', { range: r }).result[1];
	rpc.answers['luci.vantage.sqm tests'] = () => sqmPlugin.call(null, 'tests', {}).result[1];
	rpc.answers['luci.vantage.sqm set_test'] = (t, d, u) => sqmPlugin.call(null, 'set_test', { target: t, down_url: d, up_url: u }).result[1];
	rpc.answers['luci.vantage.sqm test_start'] = () => sqmPlugin.call(null, 'test_start', {}).result[1];
	rpc.answers['luci.vantage.sqm test_status'] = (id) => sqmPlugin.call(null, 'test_status', { id }).result[1];
	rpc.answers['luci.vantage.sync status'] = { v: 1, enabled: true, blobs: {} };

	poll.added.length = 0;
	rpc.calls.length = 0;
	const page = load('view.vantage.sqm');
	const loaded = await page.load();
	const el = page.render(loaded);
	const txt = el.textContent;

	assert.ok(txt.includes('Download (ingress)') && txt.includes('Upload (egress)'));
	assert.ok(txt.includes('Best effort') && txt.includes('Voice'));
	assert.ok(el.querySelector('a').getAttribute('href').endsWith('admin/network/sqm'), 'link to LuCI SQM settings');
	assert.ok(txt.includes('Test latency under load'), 'admin test button visible');
	assert.ok(poll.added.some(p => p.s === 2), 'polls every 2 s');

	// Toggle 24 h history
	const btn24 = el.querySelectorAll('button').find(b => b.textContent === '24 h');
	btn24.click();
	await flush();
	assert.ok(rpc.calls.some(c => c.method === 'history' && c.args[0] === '24h'));

	// Click test -> confirmation "Uses the full line for about 30 seconds." -> Start test
	el.querySelectorAll('button').find(b => b.textContent === 'Test latency under load').click();
	assert.ok(el.textContent.includes('Uses the full line for about 30 seconds.'));
	el.querySelectorAll('button').find(b => b.textContent === 'Start test').click();
	await flush();
	assert.ok(rpc.calls.some(c => c.method === 'test_start'));
});

test('sqm view: read-only ACL hides admin controls, non-cake & SQM off states, low-power & screenshot mode', async () => {
	const acl = load('vantage.addons.acl');
	acl.use({ ubus: { 'luci.vantage.sqm': [ 'status', 'now', 'history', 'tests' ], 'luci.vantage.sync': [ 'status' ] } });
	DOM.html.setAttribute('data-vt-power', 'low');
	DOM.store.set('vantage.private.v1', '1');
	poll.added.length = 0;

	rpc.answers['luci.vantage.sqm status'] = { v: 1, sqm_installed: true, queues: [], every_ms: 10000, config: {} };
	rpc.answers['luci.vantage.sqm now'] = {
		v: 1, enabled: true, qdisc: 'fq_codel', is_cake: false,
		dirs: {
			down: { rate: 1000, conf_rate: 0, drops: 1, drops_ps: 0, marks: 0, marks_ps: 0, backlog: 0, mem_used: 0, mem_limit: 0, cap_est: 0, is_cake: false, tins: [] },
			up: { rate: 500, conf_rate: 0, drops: 0, drops_ps: 0, marks: 0, marks_ps: 0, backlog: 0, mem_used: 0, mem_limit: 0, cap_est: 0, is_cake: false, tins: [] }
		}
	};
	rpc.answers['luci.vantage.sqm history'] = { v: 1, range: '10m', step_s: 2, points: [] };
	rpc.answers['luci.vantage.sqm tests'] = { v: 1, tests: [], total: 0 };

	const page = load('view.vantage.sqm');
	const el = page.render(await page.load());
	assert.ok(!el.textContent.includes('Test latency under load'), 'admin test button hidden');
	assert.ok(el.textContent.includes('Per-tin detail needs cake.'), 'non-cake message shown');
	assert.ok(el.classList.contains('vx-private'), 'screenshot mode respected');
	assert.ok(poll.added.some(p => p.s === 30), 'low-power slows poll to 30 s');

	DOM.html.removeAttribute('data-vt-power');
	DOM.store.delete('vantage.private.v1');
});

test('sqm replay stand-ins pass tile contract and serve valid responses', () => {
	const tilePlugin = require('../../dev/fixtures/addons/vantage.tile.sqm-plugin');
	const ans = tilePlugin.call(null, 'status', {});
	assert.strictEqual(ans.result[0], 0);
	validateTile(ans.result[1]);
	assert.strictEqual(tilePlugin.OBJECT, 'vantage.tile.sqm');

	const sqmPlugin = require('../../dev/fixtures/addons/luci.vantage.sqm-plugin');
	assert.strictEqual(sqmPlugin.OBJECT, 'luci.vantage.sqm');
	assert.strictEqual(sqmPlugin.call(null, 'status', {}).result[0], 0);
	assert.strictEqual(sqmPlugin.call(null, 'unknown', {}).result[0], 3);
});
