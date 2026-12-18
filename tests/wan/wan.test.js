'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { load, rpc, poll, DOM, flush } = require('../luci-stub');
const { ROOT } = require('../helpers');

const PKG = path.join(ROOT, 'luci-app-vantage-wan');
/* a checkout of luci-theme-vantage (upstream): its tile model and DOM-sink checker */
const VANTAGE = process.env.VANTAGE_SRC || null;
const hasVantage = !!(VANTAGE && fs.existsSync(path.join(VANTAGE, 'security-tests/check_dom_sinks.js')));
const vfile = (rel) => fs.readFileSync(path.join(VANTAGE, rel), 'utf8');

test('wan view: pure statusBanner, summaryText, detailRows', () => {
	const page = load('view.vantage.wan');
	assert.strictEqual(page.statusBanner(null, null).kind, 'warn');
	assert.strictEqual(page.statusBanner({ v: 1, enabled: false }, null).kind, 'warn');
	assert.strictEqual(page.statusBanner({ v: 1, enabled: true, role: 'router', v4: '203.0.113.2' }, null).kind, 'ok');
	assert.strictEqual(page.statusBanner({ v: 1, enabled: true, role: 'router' }, null).kind, 'warn');
	assert.ok(page.statusBanner({ v: 1, enabled: true, role: 'ap' }, { enabled: false }).text.includes('Off-router storage is off'));
	assert.strictEqual(page.statusBanner({ v: 1, enabled: true, role: 'ap', v4: '203.0.113.2' }, { enabled: true }).kind, 'ok');
	assert.strictEqual(page.statusBanner({ v: 1, enabled: true, role: 'ap', v4: '203.0.113.2', error: 'timeout' }, { enabled: true }).kind, 'warn');
	assert.strictEqual(page.statusBanner({ v: 1, enabled: true, role: 'ap', error: 'connect' }, { enabled: true }).kind, 'err');
	assert.strictEqual(page.statusBanner({ v: 1, enabled: true, role: 'ap' }, { enabled: true }).kind, 'info');

	assert.strictEqual(page.summaryText({ v4: '203.0.113.2', v6: '2001:db8::2' }), '203.0.113.2 \u00b7 2001:db8::2');
	assert.strictEqual(page.summaryText({ v4: '203.0.113.2' }), '203.0.113.2');
	assert.strictEqual(page.summaryText({}), '—');

	const rows = page.detailRows({ v: 1, role: 'router', mode: 'auto', iface4: 'wan', iface6: 'wan6', v4: '203.0.113.2', v6: '2001:db8::2', at: 100 });
	assert.strictEqual(rows[0][1], 'Router (automatic)');
	assert.strictEqual(rows[1][2], true, 'IPv4 marked sensitive');
	assert.strictEqual(rows[2][2], true, 'IPv6 marked sensitive');
	assert.strictEqual(rows[3][1], 'wan / wan6');
});

test('wan view: read-only ACL hides admin controls; screenshot & low-power honoured', async () => {
	const page = load('view.vantage.wan');
	const acl = load('vantage.addons.acl');
	acl.acls = null;
	poll.added.length = 0;
	rpc.calls.length = 0;
	DOM.html.setAttribute('data-vt-power', 'low');
	DOM.store.set('vantage.private.v1', '1');

	rpc.answers['session access'] = {
		ubus: {
			'luci.vantage.wan': [ 'status' ],
			'luci.vantage.sync': [ 'status' ]
		}
	};
	rpc.answers['luci.vantage.wan status'] = {
		v: 1, enabled: true, mode: 'auto', role: 'ap', iface4: 'wan', iface6: 'wan6',
		v4: '203.0.113.2', v6: '2001:db8::2', at: 1734456789, source: 'router', error: null
	};
	rpc.answers['luci.vantage.sync status'] = { v: 1, enabled: true, blobs: { wan: { pulled: 1734456790 } } };

	const data = await page.load();
	const el = page.render(data);
	assert.ok(el.classList.contains('vx-private'), 'honours screenshot mode');
	assert.ok(el.querySelectorAll('.vx-sens').length >= 3, 'addresses and source marked sensitive');
	assert.ok(el.textContent.includes('203.0.113.2') && el.textContent.includes('2001:db8::2'));
	assert.strictEqual(el.querySelectorAll('button').length, 0, 'read-only login sees no Refresh or Save button');
	assert.strictEqual(el.querySelectorAll('input').length, 0, 'read-only login sees no settings form');
	assert.ok(poll.added.some(p => p.s === 60), 'poll interval >= 30s');

	DOM.html.removeAttribute('data-vt-power');
	DOM.store.delete('vantage.private.v1');
});

test('wan view: admin ACL shows refresh and settings and calls set/refresh', async () => {
	const page = load('view.vantage.wan');
	const acl = load('vantage.addons.acl');
	acl.acls = null;
	rpc.calls.length = 0;

	rpc.answers['session access'] = {
		ubus: {
			'luci.vantage.wan': [ 'status', 'refresh', 'set' ],
			'luci.vantage.sync': [ 'status' ]
		}
	};
	rpc.answers['luci.vantage.wan status'] = {
		v: 1, enabled: true, mode: 'auto', role: 'router', iface4: 'wan', iface6: 'wan6',
		v4: '203.0.113.2', v6: '2001:db8::2', at: 1734456789
	};
	rpc.answers['luci.vantage.wan refresh'] = {
		ok: true, v: 1, enabled: true, mode: 'auto', role: 'router', iface4: 'wan', iface6: 'wan6',
		v4: '198.51.100.7', v6: '2001:db8::2', at: 1734456800
	};
	rpc.answers['luci.vantage.wan set'] = (enabled, mode, iface4, iface6) => ({
		ok: true, v: 1, enabled, mode, role: mode === 'ap' ? 'ap' : 'router',
		iface4, iface6, v4: '198.51.100.7', v6: '2001:db8::2', at: 1734456810
	});

	const data = await page.load();
	const el = page.render(data);
	const btns = el.querySelectorAll('button');
	assert.strictEqual(btns.length, 2, 'Refresh now + Save buttons');

	btns[0].click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('198.51.100.7'), 'refresh updates summary');

	const selects = el.querySelectorAll('select');
	selects[0].value = 'ap';
	const inputs = el.querySelectorAll('input');
	inputs[1].value = 'wan';
	inputs[2].value = 'wan6';
	btns[1].click();
	await flush(); await flush();
	const setCall = rpc.calls.find(c => c.method === 'set');
	assert.deepStrictEqual(setCall.args, [ true, 'ap', 'wan', 'wan6' ]);
	assert.ok(el.textContent.includes('Saved.'));
});

test('replay stand-ins: luci.vantage.wan and vantage.tile.wan', () => {
	const wanPlugin = require('../../dev/fixtures/addons/wan-plugin.js');
	const tilePlugin = require('../../dev/fixtures/addons/vantage.tile.wan-plugin.js');
	const store = {};

	assert.strictEqual(wanPlugin.OBJECT, 'luci.vantage.wan');
	const st = wanPlugin.call(store, 'status', {}).result[1];
	assert.strictEqual(st.v, 1);
	assert.strictEqual(st.v4, '203.0.113.2');
	assert.strictEqual(st.v6, '2001:db8::2');

	assert.deepStrictEqual(wanPlugin.call(store, 'set', { enabled: true, mode: 'bad', iface4: 'wan', iface6: 'wan6' }).result[1], { error: 'invalid' });
	const updated = wanPlugin.call(store, 'set', { enabled: true, mode: 'ap', iface4: 'wan', iface6: 'wan6' }).result[1];
	assert.strictEqual(updated.ok, true);
	assert.strictEqual(updated.role, 'ap');

	assert.strictEqual(tilePlugin.OBJECT, 'vantage.tile.wan');
	const tile = tilePlugin.call(store, 'status', {}).result[1];
	assert.strictEqual(tile.v, 1);
	assert.strictEqual(tile.title, 'Router WAN');
	assert.strictEqual(tile.page, 'admin/insights/wan');
	assert.deepStrictEqual(tile.items[0].rows, [ [ '203.0.113.2', 'IPv4' ], [ '2001:db8::2', 'IPv6' ] ]);
});

test('tile contract matches upstream model.tile() validator', { skip: !hasVantage && 'no $VANTAGE_SRC' }, () => {
	const tilePlugin = require('../../dev/fixtures/addons/vantage.tile.wan-plugin.js');
	const rawTile = tilePlugin.call({}, 'status', {}).result[1];
	const modelSrc = vfile('luci-app-vantage/htdocs/luci-static/resources/vantage/model.js');
	const fmtSrc = vfile('luci-app-vantage/htdocs/luci-static/resources/vantage/fmt.js');
	const baseclass = { extend: p => Object.create(p) };
	const fmt = new Function('baseclass', fmtSrc)(baseclass);
	const model = new Function('baseclass', 'fmt', modelSrc)(baseclass, fmt);
	const parsed = model.tile(rawTile);
	assert.ok(parsed, 'model.tile() accepts replay tile');
	assert.strictEqual(parsed.title, 'Router WAN');
	assert.deepStrictEqual(parsed.page, [ 'admin', 'insights', 'wan' ]);
	assert.strictEqual(parsed.items.length, 1);
	assert.deepStrictEqual(parsed.items[0].rows, [ [ '203.0.113.2', 'IPv4' ], [ '2001:db8::2', 'IPv6' ] ]);
});

test('security: DOM sink check on luci-app-vantage-wan/htdocs', { skip: !hasVantage && 'no $VANTAGE_SRC' }, () => {
	const r = spawnSync(process.execPath, [ path.join(VANTAGE, 'security-tests/check_dom_sinks.js'), path.join(PKG, 'htdocs') ], { encoding: 'utf8' });
	assert.strictEqual(r.status, 0, r.stdout + r.stderr);
});
