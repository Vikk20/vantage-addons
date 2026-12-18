'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync, execFileSync } = require('child_process');
const { load, rpc, poll, DOM, required, flush } = require('../luci-stub');

const ROOT = path.resolve(__dirname, '../..');
const PKG = path.join(ROOT, 'luci-app-vantage-roam');
const UPSTREAM_REPO = process.env.VANTAGE_UPSTREAM || path.join(__dirname, '../../../luci-theme-vantage');

function findUcode() {
	if (process.env.UCODE && fs.existsSync(process.env.UCODE)) return process.env.UCODE;
	const p = path.join(ROOT, 'dev/.tools/bin/ucode');
	return fs.existsSync(p) ? p : null;
}

const UCODE = findUcode();

test('roam view: pure formatters, reason names and sync banner', () => {
	const page = load('view.vantage.roam');
	assert.strictEqual(page.reasonLabel(4), 'inactivity (4)');
	assert.strictEqual(page.reasonLabel(8), 'leaving (disassoc) (8)');
	assert.strictEqual(page.reasonLabel(99), 'reason 99');
	assert.strictEqual(page.kindLabel('move'), 'Move');
	assert.strictEqual(page.kindLabel('btm_req'), 'Nudge');
	assert.strictEqual(page.authGapText({ auth: 'ft', gap_ms: 38, after_nudge: true }), 'FT \u00b7 38 ms \u00b7 after nudge');
	assert.strictEqual(page.reasonOrBtmText({ btm_status: 0 }), 'accepted');
	assert.strictEqual(page.reasonOrBtmText({ reason: 15 }), '4-way handshake timeout (15)');
	assert.strictEqual(page.syncBanner({ enabled: false }).kind, 'info');
	assert.strictEqual(page.syncBanner({ enabled: true, error: 'connect', blobs: { 'roam-log': { pending: true } } }).kind, 'warn');
});

test('roam view: read-only ACL hides pairing controls; honours screenshot & low-power', async () => {
	const page = load('view.vantage.roam');
	const acl = load('vantage.addons.acl');
	acl.acls = null;
	poll.added.length = 0;
	rpc.calls.length = 0;
	DOM.html.setAttribute('data-vt-power', 'low');
	DOM.store.set('vantage.private.v1', '1');

	const roamPlugin = require('../../dev/fixtures/addons/luci.vantage.roam-plugin.js');
	const store = {};
	rpc.answers['session access'] = {
		ubus: {
			'luci.vantage.roam': [ 'status', 'summary', 'events', 'device' ],
			'luci.vantage.sync': [ 'status' ]
		}
	};
	rpc.answers['luci.vantage.roam status'] = () => roamPlugin.call(store, 'status', {}).result[1];
	rpc.answers['luci.vantage.roam summary'] = (period) => roamPlugin.call(store, 'summary', { period }).result[1];
	rpc.answers['luci.vantage.roam events'] = (mac, unit, kind, since, before, limit, pingpong_only) =>
		roamPlugin.call(store, 'events', { mac, unit, kind, since, before, limit, pingpong_only }).result[1];
	rpc.answers['luci.vantage.sync status'] = { v: 1, enabled: true, last_ok: 1734456000, blobs: {} };

	const data = await page.load();
	const el = page.render(data);
	assert.ok(el.classList.contains('vx-private'), 'honours screenshot mode');
	assert.ok(el.querySelectorAll('.vx-sens').length >= 3, 'device names and units covered for screenshots');
	assert.ok(el.textContent.includes('within 3 dB (-63 / -65 dBm)'), 'equal-signal note rendered');
	assert.ok(el.textContent.includes('Ping-pong alerts'), 'ping-pong card rendered');
	assert.ok(!el.textContent.includes('Agents and pairing'), 'read-only login does not see pairing card');
	assert.ok(poll.added.some(p => p.s >= 30), 'poll interval >= 30 s in low-power mode');

	DOM.html.removeAttribute('data-vt-power');
	DOM.store.delete('vantage.private.v1');
});

test('roam view: admin ACL shows pairing controls and calls pair_code / pair_add / pair_remove', async () => {
	const page = load('view.vantage.roam');
	const acl = load('vantage.addons.acl');
	acl.acls = null;
	rpc.calls.length = 0;

	const roamPlugin = require('../../dev/fixtures/addons/luci.vantage.roam-plugin.js');
	const store = {};
	rpc.answers['session access'] = {
		ubus: {
			'luci.vantage.roam': [ 'status', 'summary', 'events', 'device', 'pair_code', 'pair_add', 'pair_finish', 'pair_remove' ],
			'luci.vantage.sync': [ 'status' ]
		}
	};
	rpc.answers['luci.vantage.roam status'] = () => roamPlugin.call(store, 'status', {}).result[1];
	rpc.answers['luci.vantage.roam summary'] = (period) => roamPlugin.call(store, 'summary', { period }).result[1];
	rpc.answers['luci.vantage.roam events'] = () => roamPlugin.call(store, 'events', {}).result[1];
	rpc.answers['luci.vantage.roam pair_code'] = () => roamPlugin.call(store, 'pair_code', {}).result[1];
	rpc.answers['luci.vantage.roam pair_add'] = (code) => roamPlugin.call(store, 'pair_add', { code }).result[1];
	rpc.answers['luci.vantage.roam pair_finish'] = (code) => roamPlugin.call(store, 'pair_finish', { code }).result[1];
	rpc.answers['luci.vantage.roam pair_remove'] = (name) => roamPlugin.call(store, 'pair_remove', { name }).result[1];
	rpc.answers['luci.vantage.sync status'] = { v: 1, enabled: false, blobs: {} };

	const el = page.render(await page.load());
	assert.ok(el.textContent.includes('Agents and pairing'), 'admin sees pairing card');

	const genBtn = el.querySelectorAll('button').find(b => b.textContent.includes('pairing code'));
	genBtn.click();
	await flush(); await flush();
	const apCode = rpc.calls.find(c => c.method === 'pair_code');
	assert.ok(apCode, 'pair_code invoked');
	assert.ok(el.textContent.includes('vantage-roam 1 ssh-ed25519'), 'displays AP pairing code');

	const inputs = el.querySelectorAll('input');
	const apInput = inputs.find(i => (i.getAttribute('placeholder') || '').includes('vantage-roam 1'));
	apInput.value = 'vantage-roam 1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB ap-hall';
	const addBtn = el.querySelectorAll('button').find(b => b.textContent === 'Add AP');
	addBtn.click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('vantage-roam-router 1 ssh-ed25519'), 'displays router reply code');
});

test('roam panel: lane chart geometry and device page integration', async () => {
	const panel = load('vantage.addons.panel.roam');
	const roamPlugin = require('../../dev/fixtures/addons/luci.vantage.roam-plugin.js');
	const store = {};
	const devData = roamPlugin.call(store, 'device', { mac: '00:00:5e:00:53:02' }).result[1];

	const m = panel.laneChartModel(devData, 600);
	assert.strictEqual(m.lanes.length, 2);
	assert.strictEqual(m.connectors.length, 1);
	assert.strictEqual(m.connectors[0].after_nudge, true);
	assert.strictEqual(m.nudges.length, 1);

	const devicePage = load('view.vantage.addons-device');
	load('vantage.addons.acl').acls = null;
	location.hash = '#mac=00:00:5e:00:53:02';
	rpc.answers['session access'] = {
		ubus: { 'luci.vantage.addons': [ 'device' ], 'luci.vantage.roam': [ 'device' ] }
	};
	rpc.answers['luci.vantage.addons device'] = {
		v: 1,
		device: { mac: '00:00:5e:00:53:02', name: 'client-02', src: 'dhcp', ip4: [ '192.0.2.22' ], ip6: [], net: 'lan', seen: 1 }
	};
	rpc.answers['luci.vantage.roam device'] = () => devData;
	required['vantage.addons.panel.roam'] = panel;

	const el = devicePage.render(await devicePage.load());
	await flush(); await flush();
	assert.ok(el.textContent.includes('Roaming'), 'roam panel title shown');
	assert.ok(el.textContent.includes('4 moves in 2 min'), 'ping-pong badge shown on device panel');
	assert.ok(el.querySelector('svg'), '24h lane chart SVG rendered');
});

test('tile contract matches upstream model.tile() validator', {
	skip: !fs.existsSync(path.join(UPSTREAM_REPO, '.git')) && 'no upstream repo'
}, () => {
	const tilePlugin = require('../../dev/fixtures/addons/vantage.tile.roam-plugin.js');
	const rawTile = tilePlugin.call({}, 'status', {}).result[1];
	const modelSrc = execFileSync('git', [ '-C', UPSTREAM_REPO, 'show', 'origin/HEAD:luci-app-vantage/htdocs/luci-static/resources/vantage/model.js' ], { encoding: 'utf8' });
	const fmtSrc = execFileSync('git', [ '-C', UPSTREAM_REPO, 'show', 'origin/HEAD:luci-app-vantage/htdocs/luci-static/resources/vantage/fmt.js' ], { encoding: 'utf8' });
	const baseclass = { extend: p => Object.create(p) };
	const fmt = new Function('baseclass', fmtSrc)(baseclass);
	const model = new Function('baseclass', 'fmt', modelSrc)(baseclass, fmt);
	const parsed = model.tile(rawTile);
	assert.ok(parsed, 'model.tile() accepts roam replay tile');
	assert.strictEqual(parsed.title, 'Roaming');
	assert.strictEqual(parsed.icon, 'wifi');
	assert.strictEqual(parsed.state, 'warn');
	assert.deepStrictEqual(parsed.page, [ 'admin', 'insights', 'roaming' ]);
	assert.strictEqual(parsed.items.length, 3);
});

test('ucode suite roam.test.uc', { skip: !UCODE && 'no host ucode' }, () => {
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-roam-uc-'));
	try {
		const args = [
			'-S',
			'-L', path.join(PKG, 'root/usr/share/ucode'),
			'-L', path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode'),
			'-L', path.join(ROOT, 'tests/ucode/lib'),
			'-L', path.join(__dirname, 'stubs'),
			path.join(__dirname, 'roam.test.uc')
		];
		const r = spawnSync(UCODE, args, {
			cwd: ROOT,
			encoding: 'utf8',
			timeout: 30000,
			env: Object.assign({}, process.env, { VX_TMP: tmp })
		});
		assert.strictEqual(r.status, 0, (r.stdout || '') + (r.stderr || ''));
	} finally {
		fs.rmSync(tmp, { recursive: true, force: true });
	}
});

test('ucode lint: roam files have no forward refs and compile cleanly', { skip: !UCODE && 'no host ucode' }, () => {
	const core = path.join(PKG, 'root/usr/share/ucode/vantage/addons/roam.uc');
	const mod = path.join(PKG, 'root/usr/share/ucode/vantage/addons/mod/roam.uc');
	const ingest = path.join(PKG, 'root/usr/libexec/vantage-addons/roam-ingest');
	const down = path.join(PKG, 'root/usr/libexec/vantage-addons/roam-down');
	const fw = spawnSync('python3', [ path.join(ROOT, 'dev/tools/ucode-forward-refs.py'), core, mod, ingest, down ], { encoding: 'utf8' });
	assert.strictEqual(fw.status, 0, fw.stdout + fw.stderr);

	const stubs = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-roam-lint-'));
	try {
		for (const m of [ 'ubus', 'uci', 'uloop' ])
			fs.writeFileSync(path.join(stubs, m + '.uc'), 'export const stub = true;\n');
		const libs = [
			'-L', stubs,
			'-L', path.join(PKG, 'root/usr/share/ucode'),
			'-L', path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode')
		];
		const cCore = spawnSync(UCODE, [ ...libs, '-cmodule', '-o', '/dev/null', core ], { encoding: 'utf8' });
		assert.strictEqual(cCore.status, 0, cCore.stderr);
		for (const script of [ mod, ingest, down ]) {
			const c = spawnSync(UCODE, [ ...libs, '-c', '-o', '/dev/null', script ], { encoding: 'utf8' });
			assert.strictEqual(c.status, 0, script + ': ' + c.stderr);
		}
	} finally {
		fs.rmSync(stubs, { recursive: true, force: true });
	}
});

test('security: DOM sinks and documentation addresses clean for roam', () => {
	if (fs.existsSync(path.join(UPSTREAM_REPO, '.git'))) {
		const checker = execFileSync('git', [ '-C', UPSTREAM_REPO, 'show', 'origin/HEAD:security-tests/check_dom_sinks.js' ], { encoding: 'utf8' });
		const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-roam-dom-'));
		try {
			const script = path.join(tmp, 'check_dom_sinks.js');
			fs.writeFileSync(script, checker);
			const r = spawnSync(process.execPath, [ script, path.join(PKG, 'htdocs') ], { encoding: 'utf8' });
			assert.strictEqual(r.status, 0, r.stdout + r.stderr);
		} finally {
			fs.rmSync(tmp, { recursive: true, force: true });
		}
	}
	const { check } = require('../../dev/tools/check-addresses');
	const bad = check([
		PKG,
		__dirname,
		path.join(ROOT, 'dev/fixtures/addons/luci.vantage.roam-plugin.js'),
		path.join(ROOT, 'dev/fixtures/addons/vantage.tile.roam-plugin.js')
	]);
	assert.deepStrictEqual(bad, []);
});
