'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { load, rpc, poll, DOM, flush } = require('../luci-stub');

const ROOT = path.resolve(__dirname, '../..');
const ANSWERS = JSON.parse(fs.readFileSync(path.join(ROOT, 'dev/fixtures/addons/vpn/answers.json'), 'utf8'));

test('vpnmodel: pure helpers, host sorting, and Tailscale validation', () => {
	const m = load('vantage.addons.vpnmodel');
	assert.strictEqual(m.wgDot('connected'), 'ok');
	assert.strictEqual(m.wgDot('down'), 'off');
	assert.strictEqual(m.wgDot('missing'), 'err');
	assert.strictEqual(m.tsDot('Running'), 'ok');
	assert.strictEqual(m.tsDot('Stopped'), 'off');
	assert.deepStrictEqual(m.splitAddrs([ '198.51.100.2/32', '2001:db8:100::2/128' ]), {
		v4: [ '198.51.100.2/32' ],
		v6: [ '2001:db8:100::2/128' ]
	});

	const pick = m.pickRows(ANSWERS.wg_hosts.hosts, ANSWERS.wg_get.macs);
	assert.ok(pick.every(h => h.online && !ANSWERS.wg_get.macs.includes(h.mac)));
	assert.strictEqual(m.pickRows([], []).length, 0, 'empty online list handled');

	assert.deepStrictEqual(m.toggled([ '00:00:5e:00:53:01' ], '00:00:5E:00:53:02', true), [ '00:00:5e:00:53:01', '00:00:5e:00:53:02' ]);
	assert.deepStrictEqual(m.toggled([ '00:00:5e:00:53:01' ], '00:00:5e:00:53:01', false), []);
	assert.deepStrictEqual(m.parseRoutes('192.0.2.0/24, 2001:db8::/48'), { list: [ '192.0.2.0/24', '2001:db8::/48' ] });
	assert.strictEqual(m.parseRoutes('0.0.0.0/0').error, 'invalid');
	assert.strictEqual(m.validHostname('router-1'), true);
	assert.strictEqual(m.validHostname('-bad'), false);
	assert.strictEqual(m.deviceChoice(ANSWERS.wg_get, ANSWERS.wg_get.macs[0]), 'wg');
	assert.strictEqual(m.deviceChoice(ANSWERS.wg_get, '00:00:5e:00:53:99'), 'off');
});

test('vpn view: renders WireGuard and Tailscale tabs, ACL gating, and actions', async () => {
	const ui = {
		notifications: [],
		addNotification: (_t, node, kind) => ui.notifications.push({ text: node.textContent, kind }),
		createHandlerFn: (_ctx, fn) => fn,
		showModal: () => {},
		hideModal: () => {}
	};
	const acl = load('vantage.addons.acl').use({
		ubus: {
			'luci.vantage.vpn': [ 'wg_get', 'wg_hosts', 'ts_get', 'wg_up', 'wg_down', 'wg_set', 'ts_up', 'ts_down', 'ts_set' ]
		}
	});
	const view = load('view.vantage.vpn', { ui, 'vantage.addons.acl': acl });

	const vpnPlugin = require('../../dev/fixtures/addons/luci.vantage.vpn-plugin.js');
	const store = {};
	rpc.calls.length = 0;
	rpc.answers['luci.vantage.vpn wg_get'] = () => vpnPlugin.call(store, 'wg_get', {}).result[1];
	rpc.answers['luci.vantage.vpn wg_hosts'] = () => vpnPlugin.call(store, 'wg_hosts', {}).result[1];
	rpc.answers['luci.vantage.vpn ts_get'] = () => vpnPlugin.call(store, 'ts_get', {}).result[1];
	rpc.answers['luci.vantage.vpn wg_set'] = (macs) => vpnPlugin.call(store, 'wg_set', { macs }).result[1];
	rpc.answers['luci.vantage.vpn ts_set'] = (prefs) => vpnPlugin.call(store, 'ts_set', { prefs }).result[1];

	poll.added.length = 0;
	DOM.store.set('vantage.private.v1', '1');
	try {
		const loaded = await view.load();
		const el = view.render(loaded);
		assert.ok(el.classList.contains('vx-private'), 'screenshot mode applied');
		assert.ok(el.textContent.includes('Example exit'), 'WireGuard label shown');
		assert.ok(el.textContent.includes('Devices'), 'routed devices section shown');
		assert.ok(el.textContent.includes('Add devices'), 'admin Add device button visible');
		assert.ok(poll.added.some(p => p.s === 10), 'polls every 10 s');

		/* Switch to Tailscale tab */
		el.querySelectorAll('button').find(b => b.textContent === 'Tailscale').click();
		await flush(); await flush();
		assert.ok(el.textContent.includes('open the login page'), 'Tailscale authURL rendered');
		assert.ok(el.textContent.includes('Peers'), 'Tailscale peers rendered');
	} finally {
		DOM.store.delete('vantage.private.v1');
	}
});

test('vpn view: read-only ACL hides write controls and Tailscale tab hides when not installed', async () => {
	const ui = { addNotification: () => {}, createHandlerFn: (_c, fn) => fn, showModal: () => {}, hideModal: () => {} };
	const acl = load('vantage.addons.acl').use({
		ubus: { 'luci.vantage.vpn': [ 'wg_get', 'wg_hosts', 'ts_get' ] }
	});
	const view = load('view.vantage.vpn', { ui, 'vantage.addons.acl': acl });

	rpc.answers['luci.vantage.vpn wg_get'] = ANSWERS.wg_get;
	rpc.answers['luci.vantage.vpn wg_hosts'] = { v: 1, hosts: [], total: 0 };
	rpc.answers['luci.vantage.vpn ts_get'] = { v: 1, installed: false };

	const loaded = await view.load();
	const el = view.render(loaded);
	assert.ok(!el.textContent.includes('Turn off'), 'no WireGuard toggle for read-only');
	assert.ok(!el.textContent.includes('Add devices'), 'no Add device for read-only');
	assert.ok(!el.textContent.includes('Tailscale'), 'Tailscale tab hidden when not installed');
});

test('vpn device panel and replay tile stand-in', async () => {
	const panel = load('vantage.addons.panel.vpn');
	const kit = load('vantage.addons.kit');
	const acl = load('vantage.addons.acl').use({
		ubus: { 'luci.vantage.vpn': [ 'wg_get', 'wg_set' ] }
	});
	const mac = ANSWERS.wg_get.macs[0];
	rpc.answers['luci.vantage.vpn wg_get'] = ANSWERS.wg_get;
	rpc.answers['luci.vantage.vpn wg_set'] = (macs) => ({ ok: true, macs });

	const ctx = { mac, kit, acl };
	const data = await panel.load(ctx);
	const node = panel.render(data, ctx);
	const sel = node.querySelector('select');
	assert.ok(sel, 'device panel renders select for admin');
	assert.ok(node.textContent.includes('Send through VPN'));

	const tilePlugin = require('../../dev/fixtures/addons/vantage.tile.wgvpn-plugin.js');
	const tile = tilePlugin.call({}, 'status', {}).result[1];
	assert.strictEqual(tile.v, 1);
	assert.strictEqual(tile.title, 'WireGuard VPN');
	assert.strictEqual(tile.page, 'admin/insights/vpn');
});

test('vpn view: the poll leaves unsaved Tailscale settings alone', async () => {
	const ui = { addNotification: () => {}, createHandlerFn: (_c, fn) => fn, showModal: () => {}, hideModal: () => {} };
	const acl = load('vantage.addons.acl').use({ ubus: { 'luci.vantage.vpn': [ 'wg_get', 'wg_hosts', 'ts_get', 'ts_set' ] } });
	const view = load('view.vantage.vpn', { ui, 'vantage.addons.acl': acl });
	const plugin = require('../../dev/fixtures/addons/luci.vantage.vpn-plugin.js');
	const store = {};
	[ 'wg_get', 'wg_hosts', 'ts_get' ].forEach(m => { rpc.answers['luci.vantage.vpn ' + m] = () => plugin.call(store, m, {}).result[1]; });
	poll.added.length = 0;
	const el = view.render(await view.load());
	el.querySelectorAll('button').find(b => b.textContent === 'Tailscale').click();
	await flush(); await flush();
	const name = () => el.querySelector('input[id="vx-ts-hostname"]');
	const first = name();
	await poll.added[0].fn();
	assert.notStrictEqual(name(), first, 'untouched: redrawn');
	name().value = 'edge-router';
	el.querySelector('.vx-form').dispatch('input');
	await poll.added[0].fn();
	assert.strictEqual(name().value, 'edge-router');
});
