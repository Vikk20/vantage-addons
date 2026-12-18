'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync, execFileSync } = require('child_process');

const ROOT = path.resolve(__dirname, '../..');
const PKG = path.join(ROOT, 'luci-app-vantage-wifi');
const { load, rpc, poll, DOM, flush } = require('../luci-stub');

function findUcode() {
	if (process.env.UCODE && fs.existsSync(process.env.UCODE)) return process.env.UCODE;
	const candidates = [
		path.join(ROOT, 'dev/.tools/bin/ucode')
	];
	for (const p of candidates) if (fs.existsSync(p)) return p;
	return null;
}

const UCODE = findUcode();
const UPSTREAM_REPO = process.env.VANTAGE_UPSTREAM || path.join(__dirname, '../../../luci-theme-vantage');

// Install sessionStorage + prompt + URL helpers on the stub window/global
function ensureBrowserApis() {
	const sess = new Map();
	global.window.sessionStorage = {
		getItem: k => sess.has(k) ? sess.get(k) : null,
		setItem: (k, v) => sess.set(k, String(v)),
		removeItem: k => sess.delete(k)
	};
	global.window.prompt = () => null;
	global.window.setTimeout = () => 0;
	global.Blob = class Blob { constructor(parts) { this.text = parts.join(''); } };
	global.URL = { createObjectURL: () => 'blob:test', revokeObjectURL: () => {} };
	global.document.body = DOM.html;
	return sess;
}

test('wifi view: pure formatting, advice, hints, filters, strip & retries', () => {
	const page = load('view.vantage.wifi');
	assert.strictEqual(page.bandLabel('2g'), '2.4 GHz');
	assert.strictEqual(page.bandLabel('5g'), '5 GHz');
	assert.strictEqual(page.bandLabel('6g'), '6 GHz');
	assert.strictEqual(page.formatChannel({ channel: 36, from: 36, to: 64 }), '36 (36–64)');
	assert.strictEqual(page.formatChannel({ channel: 6, from: 6, to: 6 }), '6');
	assert.strictEqual(page.formatMode({ gen: 6, width: 80, nss: 2 }), 'Wi-Fi 6 · 80 MHz · 2x2');

	assert.ok(page.healthLine({ busy_pct: 78, weak: 2 }).includes('78 %'));
	assert.ok(page.healthLine({ busy_pct: 20, weak: 3 }).includes('3 devices'));
	assert.ok(page.healthLine({ busy_pct: 20, weak: 0, retries_over: 2 }).includes('2 devices'));
	assert.strictEqual(page.healthLine({ busy_pct: 20, weak: 0, retries_over: 0 }), 'Healthy.');

	assert.ok(page.hintText({ kind: 'cochannel', args: { ch: 6, hosts: [ 'router', 'ap-hall' ] } }).includes('channel 6'));
	assert.ok(page.hintText({ kind: 'overlap', args: { band: '5g', from: 36, to: 64 } }).includes('36–64'));
	assert.ok(page.hintText({ kind: 'crowded', args: { ch: 6, count: 12, better: [ 1, 11 ] } }).includes('12 networks'));

	assert.ok(page.adviceText({ kind: 'fast_5g' }).includes('Nothing to change'));
	assert.ok(page.adviceText({ kind: 'use_2g', args: { dbm5: -71, dbm2: -62, ssid_2g: 'Harbor-2G' } }).includes('Harbor-2G'));
	assert.ok(page.adviceText({ kind: 'both_weak', args: { best_dbm: -74, best_band: '2g' } }).includes('Moving an access point'));
	assert.ok(page.adviceText({ kind: 'high_retries', args: { retries_pct: 22, ch: 36 } }).includes('22 %'));
	assert.ok(page.adviceText({ kind: 'measure_other', args: { missing_band: '2g' } }).includes('2.4 GHz'));
	assert.strictEqual(page.adviceText({ kind: 'unmeasured' }), 'Not measured yet.');

	const sorted = page.sortWalkDevices([
		{ mac: '00:00:5e:00:53:01', name: 'TV' },
		{ mac: '02:00:5e:00:53:0a', name: 'Pixel Phone' },
		{ mac: '00:00:5e:00:53:03', name: 'Printer' }
	]);
	assert.strictEqual(sorted[0].name, 'Pixel Phone', 'phones sorted first');

	const rb = page.retryBuckets([
		{ retries_pct: 3 },
		{ retries_pct: 18 },
		{ retries_pct: null }
	]);
	assert.strictEqual(rb.over, 1);
	assert.strictEqual(rb.buckets[0].items.length, 1);
	assert.strictEqual(rb.buckets[3].items.length, 1);

	const lay = page.stripLayout([
		{ signal: -60 },
		{ signal: -61 },
		{ signal: -75 }
	], -72);
	assert.strictEqual(lay.pts[1].row, 0);
	assert.strictEqual(lay.pts[2].row, 1, 'stations within 2 dB stack');
});

test('AC 10: timeline mode declares only station/stations, zero writes, sessionStorage only', () => {
	const sess = ensureBrowserApis();
	const before = rpc.declared.length;
	const tlSrc = fs.readFileSync(path.join(PKG, 'htdocs/luci-static/resources/vantage/addons/wifi-timeline.js'), 'utf8');
	const declaredInTl = [ ...tlSrc.matchAll(/rpc\.declare\(\{\s*object:\s*'([^']+)',\s*method:\s*'([^']+)'/g) ].map(m => m[1] + ' ' + m[2]);
	assert.deepStrictEqual(declaredInTl.sort(), [ 'luci.vantage.wifi station', 'luci.vantage.wifi stations' ], 'only station and stations declared in timeline');

	const tl = load('vantage.addons.wifi-timeline');
	const st = { mac: '02:00:5e:00:53:0a', running: true, points: [], marks: [], recent: [] };
	tl.addPoint(st, { t: 1000, signal: -58, band: '5g', host: 'router', rate: 866700 });
	tl.addPoint(st, { t: 1001, signal: -60, band: '5g', host: 'router', rate: 866700 });
	tl.addPoint(st, { t: 1015, signal: -72, band: '2g', host: 'ap-hall', rate: 144400 });
	tl.addMark(st, 'Kitchen', 1000);
	tl.addMark(st, 'Hallway', 1015);
	tl.writeStore(st);
	assert.ok(sess.has(tl.STORAGE_KEY), 'stored in sessionStorage');

	const gaps = tl.timelineGaps(st.points, 3);
	assert.strictEqual(gaps.length, 1);
	assert.strictEqual(gaps[0].sec, 14);

	const sums = tl.markSummaries(st.points, st.marks);
	assert.strictEqual(sums[0].room, 'Kitchen');
	assert.strictEqual(sums[0].median, -59);
	assert.strictEqual(sums[1].room, 'Hallway');
	assert.strictEqual(sums[1].median, -72);

	const csv = tl.buildCsv(st.points, st.marks);
	assert.ok(csv.includes('timestamp,iso_time,signal_dbm') && csv.includes('Kitchen') && csv.includes('Hallway'));
	assert.ok(rpc.declared.length >= before);
});

test('wifi view: renders Radios, Devices, Channels, Walk test with ACL split, screenshot & low-power', async () => {
	ensureBrowserApis();
	const page = load('view.vantage.wifi');
	const acl = load('vantage.addons.acl');
	acl.acls = null;
	poll.added.length = 0;
	rpc.calls.length = 0;

	DOM.html.setAttribute('data-vt-power', 'low');
	DOM.store.set('vantage.private.v1', '1');
	location.hash = '#tab=radios';

	const plugin = require('../../dev/fixtures/addons/wifi-plugin.js');
	const store = {};
	rpc.answers['session access'] = {
		ubus: {
			'luci.vantage.wifi': [ 'status', 'radios', 'stations', 'station', 'channels', 'rooms', 'walk_status' ]
		}
	};
	for (const m of Object.keys(plugin.POLICY)) {
		rpc.answers['luci.vantage.wifi ' + m] = function() {
			const keys = Object.keys(plugin.POLICY[m]);
			const argsObj = {};
			keys.forEach((k, i) => { if (arguments[i] !== undefined) argsObj[k] = arguments[i]; });
			return plugin.call(store, m, argsObj).result[1];
		};
	}

	const data = await page.load();
	const el = page.render(data);
	assert.ok(el.classList.contains('vx-private'), 'honours screenshot mode');
	assert.ok(el.textContent.includes('Harbor') && el.textContent.includes('ap-hall') && !el.textContent.includes('Not reporting: timeout'), 'an access point that is off takes no room');
	assert.ok(el.querySelectorAll('button').every(b => !b.textContent.includes('Scan now') && !b.textContent.includes('Take readings')), 'read-only ACL hides admin & walk buttons');
	assert.ok(poll.added.some(p => p.s === 30), 'low-power slows normal poll to 30 s');

	// Switch to Channels tab as admin
	acl.use({
		ubus: {
			'luci.vantage.wifi': [ 'status', 'radios', 'stations', 'station', 'channels', 'rooms', 'walk_status', 'scan', 'room_add', 'walk_start', 'walk_cancel' ]
		}
	});
	const tabs = el.querySelectorAll('.vx-wifi-tab');
	tabs[2].click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('OakNet-5G') || el.textContent.includes('Channel map'));
	assert.ok(el.querySelectorAll('button').some(b => b.textContent.includes('Scan now')), 'admin sees Scan now');

	// Switch to Walk tab and pick device
	tabs[3].click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('Living room') && el.textContent.includes('Take readings in Living room'));

	// What the phone heard of every access point
	const scan = { at: 1, on: 'ap1', on_band: '5g', aps: [
		{ host: 'router', band: '5g', ch: 149, dbm: -58, n: 2 }, { host: 'ap1', band: '5g', ch: 36, dbm: -72, n: 2 },
		{ host: 'ap1', band: '2g', ch: 6, dbm: -50, n: 2 }, { host: 'ap2', band: '5g', ch: 149, dbm: null, n: 0 } ] };
	const sum = page.scanSummary(scan);
	assert.deepStrictEqual([ sum.best.host, sum.best.band, sum.gain ], [ 'router', '5g', 14 ]);
	data[5].rooms[0].scan = scan;
	location.hash = '#tab=walk';
	const el2 = page.render(data);
	el2.querySelectorAll('.vx-wifi-tab')[3].click();
	await flush(); await flush();
	assert.ok(el2.textContent.includes('Every access point by room') && el2.textContent.includes('14 dB weaker than the best'), 'scan table');

	DOM.html.removeAttribute('data-vt-power');
	DOM.store.delete('vantage.private.v1');
});

test('device panel: hidden for wired devices, shows signal and charts for Wi-Fi', async () => {
	const panel = load('vantage.addons.panel.wifi');
	const kit = load('vantage.addons.kit');
	await assert.rejects(
		panel.load({ mac: '00:00:5e:00:53:02', device: { attach: { kind: 'wired' } } }),
		'wired device rejects so panel stays hidden'
	);

	const plugin = require('../../dev/fixtures/addons/wifi-plugin.js');
	rpc.answers['luci.vantage.wifi station'] = (mac) => plugin.call({}, 'station', { mac }).result[1];
	const data = await panel.load({ mac: '00:00:5e:00:53:01', device: { attach: { kind: 'wifi', band: '5g' } } });
	const node = panel.render(data, { mac: '00:00:5e:00:53:01', kit });
	assert.ok(node.textContent.includes('5 GHz') && node.textContent.includes('Wi-Fi 5'));
	assert.strictEqual(node.querySelectorAll('svg').length, 3, '1h signal, 1h link rate, and 24h signal charts');
});

test('replay stand-in: luci.vantage.wifi exercises all methods cleanly', () => {
	const plugin = require('../../dev/fixtures/addons/wifi-plugin.js');
	const store = {};
	assert.strictEqual(plugin.OBJECT, 'luci.vantage.wifi');
	assert.strictEqual(plugin.call(store, 'status', {}).result[1].sources.nl80211, true);
	const added = plugin.call(store, 'room_add', { name: 'Porch' }).result[1];
	assert.ok(added.id);
	assert.strictEqual(plugin.call(store, 'room_rename', { id: added.id, name: 'Deck' }).result[1].ok, true);
	assert.strictEqual(plugin.call(store, 'walk_start', { mac: '02:00:5e:00:53:0a', room: added.id, n: 5 }).result[1].ok, true);
	assert.strictEqual(plugin.call(store, 'walk_cancel', {}).result[1].ok, true);
	assert.strictEqual(plugin.call(store, 'room_delete', { id: added.id }).result[1].ok, true);
	assert.strictEqual(plugin.call(store, 'scan', { radio: 'ap:0:radio0' }).result[1].error, 'invalid');
	assert.strictEqual(plugin.call(store, 'scan', { radio: 'router:radio0' }).result[1].ok, true);
	assert.strictEqual(plugin.call(store, 'scan', { radio: 'router:radio0' }).result[1].error, 'busy');
});

test('ucode suite wifi.test.uc', { skip: !UCODE && 'no host ucode binary' }, () => {
	const libCommon = path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode');
	const libWifi = path.join(PKG, 'root/usr/share/ucode');
	const libTest = path.join(ROOT, 'tests/ucode/lib');
	const libStubs = path.join(__dirname, 'stubs');
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-wifi-uc-'));
	try {
		const r = spawnSync(UCODE, [ '-S', '-L', libCommon, '-L', libWifi, '-L', libTest, '-L', libStubs, path.join(__dirname, 'wifi.test.uc') ], {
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

test('ucode lint: wifi ucode has no forward references and compiles cleanly', { skip: !UCODE && 'no host ucode binary' }, () => {
	const ucFiles = [
		path.join(PKG, 'root/usr/share/ucode/vantage/addons/wifi/nl.uc'),
		path.join(PKG, 'root/usr/share/ucode/vantage/addons/wifi/aps.uc'),
		path.join(PKG, 'root/usr/share/ucode/vantage/addons/wifi/walk.uc'),
		path.join(PKG, 'root/usr/share/ucode/vantage/addons/wifi/core.uc'),
		path.join(PKG, 'root/usr/share/ucode/vantage/addons/mod/wifi.uc')
	];
	const fwd = spawnSync('python3', [ path.join(ROOT, 'dev/tools/ucode-forward-refs.py'), ...ucFiles ], { encoding: 'utf8' });
	assert.strictEqual(fwd.status, 0, fwd.stdout + fwd.stderr);

	const stubs = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-wifi-lint-'));
	try {
		for (const m of [ 'uloop', 'ubus', 'uci', 'rtnl', 'nl80211' ])
			fs.writeFileSync(path.join(stubs, m + '.uc'), 'export const stub = true;\n');
		for (const f of ucFiles) {
			const isMod = !/\/mod\/wifi\.uc$/.test(f);
			const r = spawnSync(UCODE, [
				'-L', stubs,
				'-L', path.join(PKG, 'root/usr/share/ucode'),
				'-L', path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode'),
				isMod ? '-cmodule' : '-c', '-o', '/dev/null', f
			], { encoding: 'utf8' });
			assert.strictEqual(r.status, 0, f + ': ' + r.stderr);
		}
	} finally {
		fs.rmSync(stubs, { recursive: true, force: true });
	}
});

test('security: DOM sinks and documentation addresses on wifi files', () => {
	const { check } = require(path.join(ROOT, 'dev/tools/check-addresses.js'));
	const bad = check([
		PKG,
		__dirname,
		path.join(ROOT, 'dev/fixtures/addons/wifi-plugin.js')
	]);
	assert.deepStrictEqual(bad, []);

	if (fs.existsSync(path.join(UPSTREAM_REPO, '.git'))) {
		const checker = execFileSync('git', [ '-C', UPSTREAM_REPO, 'show', 'origin/HEAD:security-tests/check_dom_sinks.js' ], { encoding: 'utf8' });
		const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-wifi-dom-'));
		try {
			const script = path.join(tmp, 'check_dom_sinks.js');
			fs.writeFileSync(script, checker);
			const r = spawnSync(process.execPath, [ script, path.join(PKG, 'htdocs') ], { encoding: 'utf8' });
			assert.strictEqual(r.status, 0, r.stdout + r.stderr);
		} finally {
			fs.rmSync(tmp, { recursive: true, force: true });
		}
	}
});
