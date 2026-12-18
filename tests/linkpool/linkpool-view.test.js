'use strict';

const test = require('node:test');
const assert = require('node:assert');
const path = require('path');
const { load, rpc, poll, DOM, flush } = require('./stub-loader');

const linkpoolPlugin = require('../../dev/fixtures/addons/linkpool-plugin');
const tilePlugin = require('../../dev/fixtures/addons/vantage.tile.uplinks-plugin');

const HINTS = {
	'00:00:5E:00:53:01': { name: 'client-01', ipaddrs: [ '192.0.2.21' ], ip6addrs: [] },
	'00:00:5E:00:53:02': { name: 'client-02', ipaddrs: [ '192.0.2.22' ], ip6addrs: [] }
};

function makeStatus(overrides) {
	const s = linkpoolPlugin.status(linkpoolPlugin.initialState());
	return Object.assign(s, overrides || {});
}

test('view.vantage.linkpool pure model helpers', () => {
	const page = load('view.vantage.linkpool');
	assert.deepStrictEqual(page.healthInfo('healthy'), { level: 'ok', label: 'Healthy' });
	assert.deepStrictEqual(page.healthInfo('degraded'), { level: 'warn', label: 'Slow' });
	assert.deepStrictEqual(page.healthInfo('no-internet'), { level: 'err', label: 'No internet' });
	assert.strictEqual(page.modeText('auto'), 'Main + overflow');
	assert.strictEqual(page.modeText('conn'), 'Per connection');

	const st = makeStatus();
	assert.strictEqual(page.shareText(st.links[0], st), 'Primary · busy');
	assert.strictEqual(page.shareText(st.links[1], st), 'Overflow 40%');
	assert.strictEqual(page.shareText(st.links[1], Object.assign({}, st, { enabled: false })), 'Standby (balancing off)');
	assert.strictEqual(page.healthDetail({ state: 'healthy', rtt: 12, base_rtt: 9, loss: 0 }), '12 ms RTT · baseline 9 ms');
	assert.strictEqual(page.healthDetail({ state: 'disabled' }), null);
	assert.strictEqual(page.mtuText({ mtu4: 1492, mtu6: 1400 }), 'IPv4 1492 · IPv6 1400');
	assert.strictEqual(page.mtuText({ mtu4: 1492, mtu6: 1492 }), '1492');

	const hosts = page.buildHostList([ '00:00:5E:00:53:09', '00:00:5e:00:53:01' ], HINTS);
	assert.strictEqual(hosts.length, 3);
	assert.strictEqual(hosts[0].selected, true);
	assert.strictEqual(hosts[2].selected, false);
	assert.ok(page.sameMacSet([ '00:00:5E:00:53:01' ], [ '00:00:5e:00:53:01' ]));
});

test('view.vantage.linkpool: service unavailable state', async () => {
	const page = load('view.vantage.linkpool');
	const acl = load('vantage.addons.acl');
	acl.use({ ubus: { linkpool: [ 'status' ] } });
	rpc.answers['linkpool status'] = new Error('not found');
	rpc.answers['luci-rpc getHostHints'] = {};

	const data = await page.load();
	const el = page.render(data);
	assert.ok(el.textContent.includes('linkpool service is not running.'));
});

test('view.vantage.linkpool: read-only user sees cards without write controls', async () => {
	const page = load('view.vantage.linkpool');
	const acl = load('vantage.addons.acl');
	acl.use({ ubus: { linkpool: [ 'status' ], 'luci-rpc': [ 'getHostHints' ] } });
	const st = makeStatus();
	rpc.answers['linkpool status'] = st;
	rpc.answers['luci-rpc getHostHints'] = HINTS;

	const el = page.render(await page.load());
	assert.strictEqual(el.querySelectorAll('button').length, 0, 'no switch/action buttons for read-only login');
	assert.strictEqual(el.querySelectorAll('select').length, 0, 'no selects for read-only login');
	assert.ok(el.textContent.includes('Fiber WAN'));
	assert.ok(el.textContent.includes('USB Tether'));
	assert.ok(el.textContent.includes('2001:db8:2::14'));
	assert.ok(el.textContent.includes('1400'));
	assert.ok(el.querySelectorAll('.vx-sens').length >= 4, 'addresses masked for screenshot mode');
});

test('view.vantage.linkpool: admin controls, mode/scope change, and chosen-device picker', async () => {
	const page = load('view.vantage.linkpool');
	const acl = load('vantage.addons.acl');
	acl.use({ ubus: { linkpool: [ 'status', 'set' ], 'luci-rpc': [ 'getHostHints' ] } });
	rpc.calls.length = 0;

	const store = {};
	rpc.answers['linkpool status'] = () => linkpoolPlugin.call(store, 'status', {}).result[1];
	rpc.answers['linkpool set'] = (enabled, scope, balance, hosts) => {
		const args = {};
		if (enabled !== undefined) args.enabled = enabled;
		if (scope !== undefined) args.scope = scope;
		if (balance !== undefined) args.balance = balance;
		if (hosts !== undefined) args.hosts = hosts;
		return linkpoolPlugin.call(store, 'set', args).result[1];
	};
	rpc.answers['luci-rpc getHostHints'] = HINTS;

	window.localStorage.setItem('vantage.private.v1', '1');
	const el = page.render(await page.load());
	assert.ok(el.classList.contains('vx-private'), 'honours screenshot mode');
	window.localStorage.removeItem('vantage.private.v1');

	// Switch off
	const sw = el.querySelector('button.vx-lp-switch');
	assert.strictEqual(sw.getAttribute('aria-checked'), 'true');
	sw.click();
	await flush(); await flush();
	assert.strictEqual(el.querySelector('button.vx-lp-switch').getAttribute('aria-checked'), 'false');

	// Change mode to conn
	const selects = el.querySelectorAll('select');
	selects[0].value = 'conn';
	selects[0].dispatch('change');
	await flush(); await flush();
	assert.ok(el.textContent.includes('Every new connection picks a line'));

	// Switch scope to hosts -> device picker appears
	el.querySelectorAll('select')[1].value = 'hosts';
	el.querySelectorAll('select')[1].dispatch('change');
	await flush(); await flush();
	const checkboxes = el.querySelectorAll('input[type="checkbox"]');
	assert.strictEqual(checkboxes.length, 2, 'two devices in picker');

	// Add invalid MAC -> shows inline error, no rpc call
	const beforeSetCalls = rpc.calls.filter(c => c.method === 'set').length;
	const macInput = el.querySelector('input[type="text"]');
	macInput.value = 'not-a-mac';
	const addBtn = el.querySelectorAll('button').find(b => b.textContent === 'Add MAC');
	addBtn.click();
	assert.ok(el.textContent.includes('Enter a valid MAC address'));
	assert.strictEqual(rpc.calls.filter(c => c.method === 'set').length, beforeSetCalls);

	// Add valid MAC & Apply
	el.querySelector('input[type="text"]').value = '00:00:5E:00:53:09';
	el.querySelectorAll('button').find(b => b.textContent === 'Add MAC').click();
	const applyBtn = el.querySelectorAll('button').find(b => b.textContent.startsWith('Apply devices'));
	assert.strictEqual(applyBtn.disabled, false);
	applyBtn.click();
	await flush(); await flush();

	const lastSet = rpc.calls.filter(c => c.method === 'set').pop();
	assert.deepStrictEqual(lastSet.args[3], [ '00:00:5e:00:53:01', '00:00:5e:00:53:09' ]);
});

test('vantage.addons.panel.linkpool: egress grouping and ACL gating', async () => {
	const panel = load('vantage.addons.panel.linkpool');
	const acl = load('vantage.addons.acl');
	const kit = load('vantage.addons.kit');

	// Denied when neither linkpool nor flows granted
	acl.use({ ubus: {} });
	await assert.rejects(() => panel.load({ mac: '00:00:5e:00:53:01', acl, kit }));

	// Granted both linkpool and flows
	acl.use({ ubus: { linkpool: [ 'status' ], 'luci.vantage.flows': [ 'device' ] } });
	rpc.answers['linkpool status'] = makeStatus({ scope: 'hosts', hosts: [ '00:00:5e:00:53:01' ] });
	rpc.answers['luci.vantage.flows device'] = {
		v: 1,
		flows: [
			{ egress: 'wan', open: true, recv: 100000, sent: 20000 },
			{ egress: 'wan_6', open: true, recv: 50000, sent: 5000 },
			{ egress: 'tether', open: true, recv: 400000, sent: 10000 },
			{ egress: 'tether', open: false, recv: 999999, sent: 999999 }
		]
	};

	const data = await panel.load({ mac: '00:00:5e:00:53:01', acl, kit });
	const el = panel.render(data, { mac: '00:00:5e:00:53:01', acl, kit });
	assert.ok(el.textContent.includes('Eligible for load balancing.'));
	assert.ok(el.textContent.includes('Fiber WAN (wan)'));
	assert.ok(el.textContent.includes('USB Tether (tether)'));
	assert.ok(el.textContent.includes('1 flows · ↓ 400000 bit/s'), 'closed flows excluded');
});

test('replay stand-ins: linkpool-plugin and vantage.tile.uplinks-plugin', () => {
	const store = {};
	assert.strictEqual(linkpoolPlugin.OBJECT, 'linkpool');
	assert.strictEqual(tilePlugin.OBJECT, 'vantage.tile.uplinks');

	const rTile = tilePlugin.call(store, 'status', {});
	assert.strictEqual(rTile.result[0], 0);
	const t = rTile.result[1];
	assert.strictEqual(t.v, 1);
	assert.strictEqual(t.title, 'Uplinks');
	assert.strictEqual(t.state, 'ok');
	assert.strictEqual(t.note, 'Load balancing on · main + overflow');
	assert.strictEqual(t.items[0].unit, 'bit/s');
	assert.strictEqual(t.items[0].trend, true);
	assert.strictEqual(t.items[1].rows.length, 2);

	const badSet = linkpoolPlugin.call(store, 'set', { scope: 'invalid' });
	assert.strictEqual(badSet.result[1].ok, false);
	const badMethod = tilePlugin.call(store, 'unknown', {});
	assert.strictEqual(badMethod.result[0], 6);
});
