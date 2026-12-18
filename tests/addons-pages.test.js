'use strict';
/* the device page and the off-router storage page */
const test = require('node:test');
const assert = require('node:assert');
const { load, rpc, poll, required, flush } = require('./luci-stub');

const DEV = { mac: '00:00:5e:00:53:01', name: 'Living room TV', src: 'alias', ip4: [ '192.0.2.21' ], ip6: [], net: 'lan',
	attach: { kind: 'ap', ap: 'ap-hall', ssid: 'Harbor-5G', band: '5g', signal: -52 }, seen: 1 };

test('device page: header, ACL-gated panels, missing panels left out', async () => {
	const page = load('view.vantage.addons-device');
	load('vantage.addons.acl').acls = null;      /* a fresh page reads the session again */
	location.hash = '#mac=00:00:5E:00:53:01';
	rpc.answers['session access'] = { ubus: { 'luci.vantage.addons': [ 'device' ], 'luci.vantage.flows': [ 'device' ], 'luci.vantage.geo': [ 'device' ] } };
	rpc.answers['luci.vantage.addons device'] = (mac) => mac === '00:00:5e:00:53:01' ? { v: 1, device: DEV } : { error: 'not_found' };
	/* flows ships a panel; geo's does not load; wifi is not granted */
	let asked = [];
	required['vantage.addons.panel.flows'] = { order: 1, title: () => 'Using now', poll: 5, load: (ctx) => { asked.push(ctx.mac); return Promise.resolve({ n: 3 }); }, render: (d) => E('p', {}, [ 'flows ' + d.n ]) };
	required['vantage.addons.panel.wifi'] = { order: 2, load: () => { throw new Error('must not be asked'); }, render: () => null };
	const data = await page.load();
	assert.strictEqual(data[3], '00:00:5e:00:53:01');
	const el = page.render(data);
	await flush(); await flush();
	assert.strictEqual(el.querySelector('h2').textContent, 'Living room TVAlias');
	const text = el.textContent;
	assert.ok(text.includes('Wi-Fi %s on %s (%s)'.format('Harbor-5G', 'ap-hall', '5 GHz')));
	assert.ok(el.querySelector('a.btn').getAttribute('href').endsWith('#client=00%3A00%3A5e%3A00%3A53%3A01'), 'link to the drawer');
	assert.deepStrictEqual(asked, [ '00:00:5e:00:53:01' ]);
	assert.strictEqual(el.querySelectorAll('section').length, 2, 'header and the one panel that loaded');
	assert.ok(text.includes('flows 3'));
	assert.ok(el.querySelectorAll('.vx-sens').length >= 3, 'MAC, addresses and name covered for screenshots');
	assert.ok(poll.added.some(p => p.s === 5), 'panel polls at its own pace');
});

test('device page: no MAC, unknown device', async () => {
	const page = load('view.vantage.addons-device');
	location.hash = '';
	let el = page.render(await page.load());
	assert.ok(el.textContent.includes('No device given'));
	location.hash = '#mac=00:00:5e:00:53:99';
	el = page.render(await page.load());
	assert.ok(el.textContent.includes('not known to the router'));
	assert.deepStrictEqual(page.headerRows({ mac: 'router', ip4: [], ip6: [] })[0], [ 'MAC address', null, true ]);
	assert.strictEqual(page.attachText({ kind: 'wifi', band: '2g' }), 'Wi-Fi on this router (%s)'.format('2.4 GHz'));
	assert.strictEqual(page.attachText(null), null);
});

test('sync page: status lines', () => {
	const page = load('view.vantage.addons-sync');
	assert.strictEqual(page.statusLine(null).kind, 'warn');
	assert.ok(page.statusLine({ v: 1, enabled: false }).text.includes('history is lost at restart'));
	assert.ok(page.statusLine({ v: 1, enabled: true, error: 'connect', blobs: { 'perf-24h': { pending: true } } }).text.includes('not loaded yet'));
	const late = page.statusLine({ v: 1, enabled: true, error: 'hostkey', last_ok: 100, blobs: {} });
	assert.strictEqual(late.kind, 'err');
	assert.ok(late.text.includes('Not saved off-router since') && late.text.includes('trust it again'));
	assert.strictEqual(page.statusLine({ v: 1, enabled: true, last_ok: 100, blobs: {} }).kind, 'ok');
	assert.ok(page.errorText('weird').includes('weird'));
});

test('sync page: setup, probe and trust go through the daemon only', async () => {
	const page = load('view.vantage.addons-sync');
	rpc.calls.length = 0;
	rpc.answers['luci.vantage.sync sync_setup'] = { ok: true, line: 'restrict,command="x" ssh-ed25519 AAAA vantage-r1' };
	rpc.answers['luci.vantage.sync sync_probe'] = { ok: true, fingerprint: 'SHA256:abc' };
	rpc.answers['luci.vantage.sync sync_trust'] = { ok: true };
	const el = page.render({ v: 1, enabled: false, host: '', blobs: { 'perf-24h': { pushed: 1, size: 10 } } });
	const inputs = el.querySelectorAll('input');
	inputs[0].value = ' 192.0.2.11 ';
	inputs[3].value = 'r1';
	el.querySelectorAll('button')[0].click();
	await flush(); await flush();
	const setup = rpc.calls.find(c => c.method === 'sync_setup');
	assert.deepStrictEqual(setup.args, [ '192.0.2.11', 22, 'vantage-sync', 'r1' ]);
	assert.ok(el.querySelector('code').textContent.startsWith('restrict,'), 'the authorized_keys line is shown');
	const connect = el.querySelectorAll('button').find(b => b.textContent === 'Connect');
	connect.click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('SHA256:abc'));
	el.querySelectorAll('button').find(b => b.textContent === 'Trust this server').click();
	await flush(); await flush();
	assert.deepStrictEqual(rpc.calls.find(c => c.method === 'sync_trust').args, [ 'SHA256:abc' ], 'trusts exactly the fingerprint shown');
	assert.strictEqual(el.querySelector('tbody').querySelectorAll('tr').length, 1, 'one row per blob');
});

test('replay stand-ins answer what the pages read', async () => {
	const addons = require('../dev/fixtures/addons/addons-plugin.js');
	const sync = require('../dev/fixtures/addons/sync-plugin.js');
	const store = {};
	const d = addons.call(store, 'device', { mac: '00:00:5E:00:53:01' }).result[1];
	const page = load('view.vantage.addons-device');
	assert.ok(page.headerRows(d.device).length >= 5);
	assert.deepStrictEqual(addons.call(store, 'device', { mac: 'x' }).result[1], { error: 'invalid' });
	const sp = load('view.vantage.addons-sync');
	const st = () => sync.call(store, 'status', {}).result[1];
	assert.ok(sp.statusLine(st()).text.includes('is off'));
	assert.ok(sync.call(store, 'sync_setup', { host: '192.0.2.11', port: 22, user: 'vantage-sync', router_id: 'home' }).result[1].line.includes('vantage-sync-recv home'));
	const fp = sync.call(store, 'sync_probe', {}).result[1].fingerprint;
	assert.deepStrictEqual(sync.call(store, 'sync_trust', { fingerprint: fp }).result[1], { ok: true });
	assert.deepStrictEqual(sync.call(store, 'set', { enabled: true, interval: 30 }).result[1], { ok: true });
	sync.call(store, 'sync_now', { blob: '' });
	assert.strictEqual(sp.statusLine(st()).kind, 'ok');
	assert.strictEqual(sp.blobRows(st()).length, 3);
});
