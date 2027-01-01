'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '../..');
const DOM_STUB_PATH = fs.existsSync(path.join(ROOT, 'tests/dom-stub.js'))
	? path.join(ROOT, 'tests/dom-stub.js')
	: path.resolve(ROOT, '../vantage-addons/tests/dom-stub.js');

const { install, fdom } = require(DOM_STUB_PATH);

if (!global.document) install();
global.fetch = () => Promise.resolve({ ok: true, text: () => Promise.resolve('') });
global._ = (s) => s;
global.N_ = (n, one, many) => n === 1 ? one : many;
if (!String.prototype.format) {
	Object.defineProperty(String.prototype, 'format', {
		value: function() {
			let i = 0;
			const args = arguments;
			return this.replace(/%(%|s|d|\.?\d*f)/g, (m, k) => {
				if (k === '%') return '%';
				const v = args[i++];
				if (k === 's') return String(v);
				if (k === 'd') return String(Math.trunc(+v));
				const p = /\.(\d+)f/.exec(k);
				return (+v).toFixed(p ? +p[1] : 6);
			});
		}
	});
}

function makeEnv() {
	const rpc = {
		answers: {},
		calls: [],
		declared: [],
		declare(o) {
			rpc.declared.push(o);
			return function() {
				const args = Array.prototype.slice.call(arguments);
				rpc.calls.push({ object: o.object, method: o.method, args });
				const a = rpc.answers[o.object + ' ' + o.method];
				const v = typeof a === 'function' ? a.apply(null, args) : a;
				return v instanceof Error ? Promise.reject(v) : Promise.resolve(v === undefined ? null : v);
			};
		}
	};

	const baseclass = { extend: (proto) => Object.create(proto) };
	const view = { extend: (proto) => Object.create(proto) };

	global.L = {
		url: (p) => '/cgi-bin/luci/' + p,
		resource: (p) => '/luci-static/resources/' + p,
		env: { resource_version: 'test', cgi_base: '/cgi-bin', sessionid: 'sess123' },
		resolveDefault: (p, d) => Promise.resolve(p).catch(() => d)
	};

	const kit = {
		DASH: '—',
		normMac: (m) => /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/i.test(String(m || '')) ? String(m).toLowerCase() : null,
		mac: (m) => String(m || '').toUpperCase(),
		bytes: (b) => b + ' B',
		count: (n) => String(n),
		clock: (u) => '21:04',
		when: (u) => '21:04',
		ago: (u) => '5 s ago',
		displayName: (d) => (d && d.name) || '—',
		deviceLink: (d) => E('a', { 'class': 'vx-dev', 'href': '/cgi-bin/luci/admin/status/vantage_device#mac=' + d.mac }, [ (d && d.name) || d.mac ]),
		sens: (v) => E('span', { 'class': 'vx-sens' }, [ v == null ? '' : String(v) ]),
		applyPrivate: () => {},
		css: () => Promise.resolve(),
		card: (t, body) => E('section', { 'class': 'vx-card' }, [ t ? E('h3', {}, [ t ]) : '' ].concat(body)),
		banner: (k, text) => E('div', { 'class': 'vx-banner vx-banner-' + k }, [ text ]),
		empty: (text) => E('p', { 'class': 'vx-empty' }, [ text ])
	};

	let grantedMap = {};
	const acl = {
		load: () => Promise.resolve(acl),
		setGranted: (m) => { grantedMap = m || {}; },
		can: (obj, method) => Array.isArray(grantedMap[obj]) && (grantedMap[obj].includes(method) || grantedMap[obj].includes('*')),
		any: (obj) => Array.isArray(grantedMap[obj]) && grantedMap[obj].length > 0
	};

	const tbl = {
		create(o) {
			const tbody = E('tbody');
			const el = E('table', {}, [ tbody ]);
			return {
				el,
				update(rows) {
					while (tbody.firstChild) tbody.removeChild(tbody.firstChild);
					if (!rows || !rows.length) {
						tbody.appendChild(E('tr', {}, [ E('td', { 'class': 'vx-empty' }, [ o.empty || '' ]) ]));
						return;
					}
					rows.forEach((r) => {
						tbody.appendChild(E('tr', {}, o.columns.map((c) => {
							const v = c.render ? c.render(r) : r[c.key];
							return E('td', {}, [ v != null && typeof v === 'object' ? v : String(v == null ? '' : v) ]);
						})));
					});
				}
			};
		}
	};

	function loadMod(relPath) {
		const src = fs.readFileSync(path.join(ROOT, 'luci-app-vantage-actions/htdocs/luci-static/resources', relPath), 'utf8');
		const builtin = {
			baseclass, view, rpc, dom: fdom,
			'vantage.addons.kit': kit,
			'vantage.addons.nav': { head: () => E('header', {}, []), badge: () => E('span', {}, []) },
			'vantage.addons.acl': acl,
			'vantage.addons.table': tbl,
			'vantage.addons.devicon': { el: () => E('span', { 'class': 'vt-av vt-av-sm' }, []) }
		};
		const params = [], values = [];
		for (const m of src.matchAll(/^'require ([\w./-]+)(?: as (\w+))?';$/gm)) {
			params.push(m[2] || m[1]);
			values.push(builtin[m[1]]);
		}
		return new Function(...params, src)(...values);
	}

	return { rpc, kit, acl, loadMod };
}

function flush() { return new Promise((r) => setImmediate(r)); }

test('panel/actions.js: controls absent when ACL methods not granted', async () => {
	const env = makeEnv();
	const panel = env.loadMod('vantage/addons/panel/actions.js');

	env.acl.setGranted({});
	const none = await panel.load({ mac: '00:00:5e:00:53:01', device: { mac: '00:00:5e:00:53:01', name: 'Phone' }, kit: env.kit, acl: env.acl });
	assert.strictEqual(none, null);
	assert.strictEqual(env.rpc.calls.length, 0);

	// Only capture granted (block & rename absent)
	env.acl.setGranted({ 'luci.vantage.actions': [ 'caps', 'capture_start', 'capture_status', 'capture_stop', 'capture_discard' ] });
	env.rpc.answers['luci.vantage.actions caps'] = { v: 1, nft: true, conntrack: true, tcpdump: true, table: 'ok' };
	const ctx = { mac: '00:00:5e:00:53:01', device: { mac: '00:00:5e:00:53:01', name: 'Phone' }, kit: env.kit, acl: env.acl };
	const d = await panel.load(ctx);
	const el = panel.render(d, ctx);
	const btns = el.querySelectorAll('button').map(b => b.textContent);
	assert.deepStrictEqual(btns, [ 'Record 30 s of traffic' ]);
});

test('panel/actions.js: missing tcpdump shows install message to capture admin', async () => {
	const env = makeEnv();
	const panel = env.loadMod('vantage/addons/panel/actions.js');
	env.acl.setGranted({ 'luci.vantage.actions': [ 'caps', 'capture_start', 'capture_status', 'capture_stop', 'capture_discard' ] });
	env.rpc.answers['luci.vantage.actions caps'] = { v: 1, nft: true, conntrack: true, tcpdump: false, table: 'ok' };
	const ctx = { mac: '00:00:5e:00:53:01', device: { mac: '00:00:5e:00:53:01', name: 'Phone' }, kit: env.kit, acl: env.acl };
	const el = panel.render(await panel.load(ctx), ctx);
	assert.ok(el.textContent.includes('Install tcpdump-mini to capture traffic.'));
	assert.strictEqual(el.querySelectorAll('button').length, 0);
});

test('panel/actions.js: block confirmation shows private MAC and AP notes; unblock has no confirm', async () => {
	const env = makeEnv();
	const panel = env.loadMod('vantage/addons/panel/actions.js');
	env.acl.setGranted({ 'luci.vantage.actions': [ 'caps', 'blocked', 'block', 'unblock' ] });
	env.rpc.answers['luci.vantage.actions caps'] = { v: 1, nft: true, conntrack: true, tcpdump: false, table: 'ok' };
	env.rpc.answers['luci.vantage.actions blocked'] = { v: 1, rows: [], total: 0 };
	env.rpc.answers['luci.vantage.actions block'] = { ok: true };
	env.rpc.answers['luci.vantage.actions unblock'] = { ok: true };

	const ctx = {
		mac: '02:00:5e:00:53:0a',
		device: { mac: '02:00:5e:00:53:0a', name: 'Phone', attach: { kind: 'ap', ap: 'ap-hall' } },
		kit: env.kit,
		acl: env.acl
	};
	const el = panel.render(await panel.load(ctx), ctx);
	el.querySelectorAll('button').find(b => b.textContent === 'Block internet').click();
	assert.ok(el.textContent.includes('uses a private address'));
	assert.ok(el.textContent.includes('stays connected to ap-hall'));
	el.querySelector('input').value = 'Bedtime';
	env.rpc.answers['luci.vantage.actions blocked'] = { v: 1, rows: [ { mac: '02:00:5e:00:53:0a', note: 'Bedtime', since: 1700000000 } ], total: 1 };
	el.querySelectorAll('button').find(b => b.textContent === 'Block').click();
	await flush(); await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'block').args, [ '02:00:5e:00:53:0a', 'Bedtime' ]);
	assert.ok(el.textContent.includes('Internet blocked since'));

	// Unblock needs no confirmation
	env.rpc.answers['luci.vantage.actions blocked'] = { v: 1, rows: [], total: 0 };
	el.querySelectorAll('button').find(b => b.textContent === 'Unblock').click();
	await flush(); await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'unblock').args, [ '02:00:5e:00:53:0a' ]);
});

test('panel/actions.js: capture flow, cgi-download fields, and discard', async () => {
	const env = makeEnv();
	const panel = env.loadMod('vantage/addons/panel/actions.js');
	assert.strictEqual(panel.captureFilename('Living room TV', new Date(2026, 11, 17, 21, 4)), 'Living-room-TV-20261217-2104.pcap');
	const fields = panel.buildDownloadFields('0123456789abcdef', 'client-03-20261217-2104.pcap');
	assert.deepStrictEqual(fields, {
		action: '/cgi-bin/cgi-download',
		sessionid: 'sess123',
		path: '/var/run/vantage-capture/0123456789abcdef.pcap',
		filename: 'client-03-20261217-2104.pcap',
		mimetype: 'application/vnd.tcpdump.pcap'
	});

	env.acl.setGranted({ 'luci.vantage.actions': [ 'caps', 'capture_start', 'capture_status', 'capture_stop', 'capture_discard' ] });
	env.rpc.answers['luci.vantage.actions caps'] = { v: 1, nft: true, conntrack: true, tcpdump: true, table: 'ok' };
	env.rpc.answers['luci.vantage.actions capture_start'] = { id: '0123456789abcdef' };
	env.rpc.answers['luci.vantage.actions capture_status'] = { state: 'stopped_cap', bytes: 16777216, packets: 12000, left_s: 0 };
	env.rpc.answers['luci.vantage.actions capture_discard'] = { ok: true };

	const ctx = { mac: '00:00:5e:00:53:01', device: { mac: '00:00:5e:00:53:01', name: 'client-03' }, kit: env.kit, acl: env.acl };
	const el = panel.render(await panel.load(ctx), ctx);
	el.querySelectorAll('button').find(b => b.textContent === 'Record 30 s of traffic').click();
	assert.ok(el.textContent.includes('including contents of unencrypted traffic'));
	el.querySelectorAll('button').find(b => b.textContent === 'Start').click();
	await flush();
	await new Promise((r) => setTimeout(r, 1100));
	assert.ok(el.textContent.includes('Stopped early'));
	el.querySelectorAll('button').find(b => b.textContent === 'Discard').click();
	await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'capture_discard').args, [ '0123456789abcdef' ]);
});

test('panel/actions.js: rename tabs for Vantage alias and DHCP name', async () => {
	const env = makeEnv();
	const panel = env.loadMod('vantage/addons/panel/actions.js');
	env.acl.setGranted({
		'luci.vantage.actions': [ 'caps', 'dhcp_name_get', 'dhcp_name_set', 'dhcp_name_clear' ],
		'luci.vantage': [ 'set_alias' ]
	});
	env.rpc.answers['luci.vantage.actions caps'] = { v: 1, nft: true, conntrack: true, tcpdump: false, table: 'ok' };
	env.rpc.answers['luci.vantage.actions dhcp_name_get'] = { ours: false, name: 'nas', ip: '192.0.2.11' };
	env.rpc.answers['luci.vantage set_alias'] = { ok: true };

	const ctx = { mac: '00:00:5e:00:53:02', device: { mac: '00:00:5e:00:53:02', name: 'nas', ip4: [ '192.0.2.11' ] }, kit: env.kit, acl: env.acl };
	const el = panel.render(await panel.load(ctx), ctx);
	el.querySelectorAll('button').find(b => b.textContent === 'Rename').click();
	assert.ok(el.querySelectorAll('[role="tab"]').length === 2);
	el.querySelector('input').value = 'Media NAS';
	el.querySelectorAll('button').find(b => b.textContent === 'Save').click();
	await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'set_alias').args, [ '00:00:5e:00:53:02', 'Media NAS', '' ]);

	// Switch to DHCP tab when unowned -> read-only
	el.querySelectorAll('button').find(b => b.textContent === 'Rename').click();
	el.querySelectorAll('[role="tab"]').find(b => b.textContent === 'DHCP name').click();
	assert.ok(el.textContent.includes('This name is set in DHCP and DNS settings.'));

	// Owned DHCP name -> edit, save with IP, and clear
	env.rpc.answers['luci.vantage.actions dhcp_name_get'] = { ours: true, name: 'nas-box', ip: '192.0.2.21' };
	env.rpc.answers['luci.vantage.actions dhcp_name_set'] = { ok: true };
	env.rpc.answers['luci.vantage.actions dhcp_name_clear'] = { ok: true };
	const el2 = panel.render(await panel.load(ctx), ctx);
	el2.querySelectorAll('button').find(b => b.textContent === 'Rename').click();
	el2.querySelectorAll('[role="tab"]').find(b => b.textContent === 'DHCP name').click();
	const dhcpInputs = el2.querySelectorAll('input');
	dhcpInputs[0].value = 'living-nas';
	dhcpInputs[1].checked = true;
	dhcpInputs[2].value = '192.0.2.21';
	el2.querySelectorAll('button').find(b => b.textContent === 'Save').click();
	await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'dhcp_name_set').args, [ '00:00:5e:00:53:02', 'living-nas', '192.0.2.21' ]);

	el2.querySelectorAll('button').find(b => b.textContent === 'Rename').click();
	el2.querySelectorAll('[role="tab"]').find(b => b.textContent === 'DHCP name').click();
	el2.querySelectorAll('button').find(b => b.textContent === 'Clear').click();
	await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'dhcp_name_clear').args, [ '00:00:5e:00:53:02' ]);
});

test('view/vantage/blocked.js: rules status, table, picker, unblock, reapply', async () => {
	const env = makeEnv();
	const view = env.loadMod('view/vantage/blocked.js');
	env.acl.setGranted({
		'luci.vantage.actions': [ 'caps', 'blocked', 'block', 'unblock', 'reapply' ],
		'luci.vantage.addons': [ 'devices' ]
	});
	env.rpc.answers['luci.vantage.actions caps'] = { v: 1, nft: true, conntrack: true, tcpdump: true, table: 'missing' };
	env.rpc.answers['luci.vantage.actions blocked'] = { v: 1, rows: [], total: 0 };
	env.rpc.answers['luci.vantage.addons devices'] = { v: 1, devices: [
		{ mac: '00:00:5e:00:53:01', name: 'Living room TV', seen: 100 }
	] };
	env.rpc.answers['luci.vantage.actions reapply'] = { ok: true, table: 'ok' };
	env.rpc.answers['luci.vantage.actions block'] = { ok: true };
	env.rpc.answers['luci.vantage.actions unblock'] = { ok: true };

	const loaded = await view.load();
	const el = view.render(loaded);
	assert.ok(el.textContent.includes('Rules missing'));
	assert.ok(el.textContent.includes('No device is blocked.'));

	env.rpc.answers['luci.vantage.actions caps'] = { v: 1, nft: true, conntrack: true, tcpdump: true, table: 'ok' };
	el.querySelectorAll('button').find(b => b.textContent === 'Re-apply').click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('Rules active'));

	// Block via picker
	el.querySelectorAll('button').find(b => b.textContent === 'Block a device...').click();
	const inputs = el.querySelectorAll('input');
	inputs[0].value = '00:00:5e:00:53:01';
	inputs[1].value = 'Paused';
	env.rpc.answers['luci.vantage.actions blocked'] = { v: 1, rows: [ { mac: '00:00:5e:00:53:01', note: 'Paused', since: 1700000000 } ], total: 1 };
	el.querySelectorAll('button').find(b => b.textContent === 'Block').click();
	await flush(); await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'block').args, [ '00:00:5e:00:53:01', 'Paused' ]);
	assert.ok(el.textContent.includes('Living room TV'));

	// Unblock row
	env.rpc.answers['luci.vantage.actions blocked'] = { v: 1, rows: [], total: 0 };
	el.querySelectorAll('button').find(b => b.textContent === 'Unblock').click();
	await flush(); await flush();
	assert.deepStrictEqual(env.rpc.calls.find(c => c.method === 'unblock').args, [ '00:00:5e:00:53:01' ]);
	assert.ok(el.textContent.includes('No device is blocked.'));
});
