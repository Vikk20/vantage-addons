'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const zlib = require('zlib');
const { spawnSync } = require('child_process');
const { ROOT, packages, ucode } = require('../helpers');
const { load, rpc, poll, required, flush } = require('../luci-stub');

const UCODE = ucode();
const UCODE_DIR = path.join(ROOT, 'tests/ucode');

for (const SUITE of [ 'flows.test.uc', 'flood.test.uc' ])
test('ucode ' + SUITE, { skip: !UCODE && 'no host ucode (dev/tools/build-ucode.sh or $UCODE)' }, () => {
	const libs = packages().map(p => path.join(ROOT, p, 'root/usr/share/ucode')).filter(d => fs.existsSync(d));
	const args = [ '-S' ];
	for (const l of libs.concat([ path.join(__dirname, 'stubs'), path.join(UCODE_DIR, 'lib'), path.join(UCODE_DIR, 'stubs') ]))
		args.push('-L', l);
	args.push(path.join(__dirname, SUITE));
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-flows-uc-'));
	const env = Object.assign({}, process.env, { VX_TMP: tmp, VX_ETC: path.join(tmp, 'etc') });
	try {
		const r = spawnSync(UCODE, args, { cwd: ROOT, encoding: 'utf8', timeout: 60000, env });
		if (r.status !== 0)
			assert.fail(`${SUITE} exited ${r.status}\n${r.stdout}${r.stderr}`);
	} finally {
		fs.rmSync(tmp, { recursive: true, force: true });
	}
});

test('apps.json matches apps.tsv and every app resolves to an icon or explicit no-logo', () => {
	const chk = spawnSync('python3', [ path.join(ROOT, 'luci-app-vantage-flows/apps/build.py'), '--check' ], { encoding: 'utf8' });
	assert.strictEqual(chk.status, 0, chk.stderr);

	const apps = JSON.parse(fs.readFileSync(path.join(ROOT, 'luci-app-vantage-flows/root/usr/share/vantage-addons/apps.json'), 'utf8')).apps;
	const nologo = JSON.parse(fs.readFileSync(path.join(ROOT, 'luci-app-vantage-flows/apps/no-logo.json'), 'utf8')).no_logo;
	const iconsDir = path.join(ROOT, 'vantage-addons-icons/htdocs/luci-static/resources/vantage-addons/icons');
	const map = JSON.parse(fs.readFileSync(path.join(iconsDir, 'map.json'), 'utf8'));

	const shards = {};
	for (const f of fs.readdirSync(iconsDir)) {
		if (!/^[a-z0]\.json\.gz$/.test(f)) continue;
		Object.assign(shards, JSON.parse(zlib.gunzipSync(fs.readFileSync(path.join(iconsDir, f))).toString('utf8')));
	}

	assert.ok(apps.length >= 100, 'catalogue has at least 100 apps');
	assert.ok(apps.some(a => a.id === 'google'), 'catalogue includes Google entry');
	for (const a of apps) {
		const slug = map.app[a.id];
		if (slug) {
			assert.ok(shards[slug], `${a.id}: slug ${slug} exists in icon shards`);
			assert.ok(!nologo[a.id], `${a.id} has a logo so must not be in no-logo.json`);
		} else {
			assert.ok(nologo[a.id], `${a.id} has no slug in map.json.app and is not listed in no-logo.json`);
		}
	}
	assert.strictEqual(map.app.whatsapp, 'whatsapp', 'whatsapp resolves via catalogue');
	assert.strictEqual(map.app.google, 'google', 'google resolves via catalogue');
	assert.strictEqual(map.dom['whatsapp.net'], 'whatsapp', 'whatsapp.net mapped in map.json');
	assert.strictEqual(map.dom['google.com'], 'google', 'google.com mapped in map.json');
});

test('flowkit: DecompressionStream gzip shard loading and 3:1 brand colour contrast', async () => {
	const fk = load('vantage.addons.flowkit');
	fk.resetCache();

	const iconsDir = path.join(ROOT, 'vantage-addons-icons/htdocs/luci-static/resources/vantage-addons/icons');
	const origFetch = global.fetch;
	global.fetch = (url) => {
		const clean = String(url).split('?')[0];
		if (clean.endsWith('/flows.css'))
			return Promise.resolve({ ok: true, text: () => Promise.resolve('') });
		const name = path.basename(clean);
		const file = path.join(iconsDir, name);
		if (!fs.existsSync(file)) return Promise.resolve({ ok: false, status: 404 });
		const buf = fs.readFileSync(file);
		if (name.endsWith('.json'))
			return Promise.resolve({ ok: true, json: () => Promise.resolve(JSON.parse(buf.toString('utf8'))) });
		const stream = new ReadableStream({
			start(ctrl) { ctrl.enqueue(new Uint8Array(buf)); ctrl.close(); }
		});
		return Promise.resolve({ ok: true, body: stream });
	};

	try {
		/* Snapchat yellow #FFFC00 on white card -> below 3:1 -> dark neutral chip */
		assert.strictEqual(fk.contrastMode('FFFC00', [ 255, 255, 255 ]), 'dark');
		/* Netflix #E50914 on white card -> >= 3:1 -> null (direct brand colour) */
		assert.strictEqual(fk.contrastMode('E50914', [ 255, 255, 255 ]), null);
		/* Black #000000 on dark card -> below 3:1 -> light neutral chip */
		assert.strictEqual(fk.contrastMode('000000', [ 20, 22, 26 ]), 'light');

		const chip = fk.appChip({ id: 'whatsapp', name: 'WhatsApp' }, { rate: 1400000, colourMode: 'brand' });
		await flush(); await flush(); await new Promise(r => setTimeout(r, 20));
		const svg = chip.querySelector('svg');
		assert.ok(svg, 'DecompressionStream inflated w.json.gz and inserted SVG');
		const p = svg.querySelector('path');
		assert.strictEqual(p.getAttribute('fill'), '#ffffff', 'white logo on the brand tile');
		const box = chip.querySelector('.vx-app-icon');
		assert.ok(box.classList.contains('vx-app-icon-brand'), 'brand tile');
		assert.match(box.getAttribute('style'), /#25D366/, 'brand colour as the tile');
	} finally {
		global.fetch = origFetch;
		fk.resetCache();
	}
});

test('flows view: Using now, Live, Settings and pure filters', async () => {
	const view = load('view.vantage.flows');
	load('vantage.addons.acl').use({
		ubus: { 'luci.vantage.flows': [ 'status', 'devices', 'device', 'live', 'lookups', 'set_dns', 'test_dns', 'set_dnsmasq_log' ] }
	});

	assert.strictEqual(view.parseTab('#live', true), 'live');
	assert.strictEqual(view.parseTab('#settings', false), 'now', 'Settings hidden without admin ACL');
	assert.strictEqual(view.parseTab('#settings', true), 'settings');

	const filtered = view.filterDevices([
		{ name: 'Quiet', mac: '00:00:5e:00:53:05', net: 'lan', up: 1000, down: 2000, apps: [] },
		{ name: 'TV', mac: '00:00:5e:00:53:01', net: 'lan', up: 150000, down: 8000000, apps: [ { id: 'youtube', name: 'YouTube' } ] }
	], { showQuiet: false });
	assert.strictEqual(filtered.length, 1, 'quiet devices hidden by default');
	assert.strictEqual(filtered[0].name, 'TV');

	assert.deepEqual(view.dropLiveRows([ { k: 'a' }, { k: 'b' } ], [ 'a' ]).map((r) => r.k), [ 'b' ]);
	assert.equal(view.dropLiveRows([ { k: 'a' } ], undefined).length, 1);
	const merged = view.mergeLiveRows([ { k: 'a', first: 10, last: 10 } ], [ { k: 'a', first: 10, last: 15 }, { k: 'b', first: 20, last: 20 } ], 2);
	assert.strictEqual(merged.length, 2);
	assert.strictEqual(merged[0].k, 'b');

	const now = 1797501700;
	rpc.answers['luci.vantage.flows status'] = {
		v: 1, acct: true, offload: 'none', events: 'missing',
		table: { count: 100, max: 131072, every_ms: 3000, last_ms: 10, view_ms: 3000 },
		dns: { source: 'adguard', state: 'ok', names: 50, gap: false },
		geo: { state: 'ok', built: now - 3600 }, cost: { cpu_pct: 0.3, rss_kb: 10240 },
		adguard_url: 'http://192.0.2.11:3000', adguard_user: 'admin', has_password: true, dnsmasq_log: false
	};
	rpc.answers['luci.vantage.flows devices'] = {
		v: 1, at: now, total: 1,
		devices: [ {
			mac: '02:00:5e:00:53:0a', name: 'Phone', src: 'alias', ip4: [ '192.0.2.40' ], ip6: [], net: 'lan',
			up: 1400000, down: 200000, flows: 1,
			apps: [ { id: 'whatsapp', name: 'WhatsApp', cat: 'call', up: 1400000, down: 200000, flows: 1, conf: 'name' } ],
			activity: { kind: 'call', app: 'whatsapp', app_name: 'WhatsApp', video: true, conf: 'name' },
			call: { app: 'whatsapp', video: true, since: now - 30, sent: 1400000, recv: 200000, legs: [], hints: [], series: [] }
		} ]
	};
	rpc.answers['luci.vantage.flows test_dns'] = { ok: true, items: 214, newest_age_s: 3, client_share: 61 };
	rpc.answers['luci.vantage.flows set_dns'] = { ok: true };

	location.hash = '#now';
	const data = await view.load();
	const el = view.render(data);
	assert.ok(el.textContent.includes('On a WhatsApp video call'));
	assert.ok(el.textContent.includes('Call'));

	/* Switch to Settings and verify password is never pre-filled and Test works */
	el.querySelectorAll('button').find(b => b.textContent === 'Settings').click();
	await flush();
	assert.ok(el.textContent.includes('A password is saved'), 'saved password masked');
	assert.ok(el.textContent.includes('Install `conntrack`'.replace(/`/g, '')) || el.textContent.includes('install conntrack'));
	el.querySelectorAll('button').find(b => b.textContent === 'Test').click();
	await flush(); await flush();
	assert.ok(el.textContent.includes('Read 214 lookups'));
});

test('device panel and replay stand-ins', async () => {
	const panel = load('vantage.addons.panel.flows');
	const kit = load('vantage.addons.kit');
	const acl = load('vantage.addons.acl').use({
		ubus: { 'luci.vantage.flows': [ 'device', 'lookups' ] }
	});
	const flowsPlugin = require('../../dev/fixtures/addons/luci.vantage.flows-plugin.js');
	const tilePlugin = require('../../dev/fixtures/addons/vantage.tile.apps-plugin.js');
	const store = {};

	const dv = flowsPlugin.call(store, 'device', { mac: '02:00:5e:00:53:0a' }).result[1];
	const lk = flowsPlugin.call(store, 'lookups', { mac: '02:00:5e:00:53:0a' }).result[1];
	rpc.answers['luci.vantage.flows device'] = dv;
	rpc.answers['luci.vantage.flows lookups'] = lk;

	const ctx = { mac: '02:00:5e:00:53:0a', device: dv.device, kit, acl };
	const loaded = await panel.load(ctx);
	const node = panel.render(loaded, ctx);
	const text = node.textContent;
	assert.ok(text.includes('You send'), 'call sent split');
	assert.ok(text.includes('You receive'), 'call receive split');
	assert.ok(text.includes('Example Mobile ISP (IN)'), 'direct peer network shown');
	assert.ok(text.includes('Loss and delay cannot be measured'), 'disclaimer present');

	const tile = tilePlugin.call(store, 'status', {}).result[1];
	assert.strictEqual(tile.v, 1);
	assert.strictEqual(tile.title, 'Using now');
	assert.strictEqual(tile.items[0].value, 1);
});
