'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');

const ROOT = path.resolve(__dirname, '../..');
const PKG_DIR = path.join(ROOT, 'luci-app-vantage-actions');

function walk(dir, out = []) {
	if (!fs.existsSync(dir)) return out;
	for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
		const p = path.join(dir, e.name);
		if (e.isDirectory()) walk(p, out);
		else if (e.isFile()) out.push(p);
	}
	return out.sort();
}

test('policy: ACL JSON groups, grants, and menu dependencies match spec', () => {
	const acl = JSON.parse(fs.readFileSync(path.join(PKG_DIR, 'root/usr/share/rpcd/acl.d/luci-app-vantage-actions.json'), 'utf8'));
	assert.deepStrictEqual(Object.keys(acl).sort(), [
		'luci-app-vantage-actions-block',
		'luci-app-vantage-actions-capture',
		'luci-app-vantage-actions-rename'
	]);
	assert.deepStrictEqual(acl['luci-app-vantage-actions-block'].read, {
		ubus: { 'luci.vantage.actions': [ 'caps', 'blocked' ], 'luci.vantage.addons': [ 'devices' ] }
	});
	assert.deepStrictEqual(acl['luci-app-vantage-actions-block'].write, {
		ubus: { 'luci.vantage.actions': [ 'block', 'unblock', 'reapply' ] }
	});
	assert.deepStrictEqual(acl['luci-app-vantage-actions-capture'].read, {
		ubus: { 'luci.vantage.actions': [ 'caps', 'capture_status' ] },
		file: { '/var/run/vantage-capture/*.pcap': [ 'read' ] },
		'cgi-io': [ 'download' ]
	});
	assert.deepStrictEqual(acl['luci-app-vantage-actions-capture'].write, {
		ubus: { 'luci.vantage.actions': [ 'capture_start', 'capture_stop', 'capture_discard' ] }
	});
	assert.deepStrictEqual(acl['luci-app-vantage-actions-rename'].read, {
		ubus: { 'luci.vantage.actions': [ 'caps', 'dhcp_name_get' ] }
	});
	assert.deepStrictEqual(acl['luci-app-vantage-actions-rename'].write, {
		ubus: { 'luci.vantage.actions': [ 'dhcp_name_set', 'dhcp_name_clear' ] }
	});
	for (const g of Object.values(acl))
		assert.ok(typeof g.description === 'string' && g.description.length > 20);

	// Every rpc.declare in htdocs is granted (except external luci.vantage set_alias) and every grant is called
	const granted = new Set();
	for (const g of Object.values(acl))
		for (const k of [ 'read', 'write' ])
			for (const [ o, ms ] of Object.entries((g[k] && g[k].ubus) || {}))
				for (const m of ms) granted.add(o + ' ' + m);

	const used = new Set();
	for (const f of walk(path.join(PKG_DIR, 'htdocs')).filter(f => f.endsWith('.js'))) {
		const src = fs.readFileSync(f, 'utf8');
		for (const m of src.matchAll(/rpc\.declare\(\{\s*object:\s*'([^']+)',\s*method:\s*'([^']+)'/g))
			used.add(m[1] + ' ' + m[2]);
	}
	for (const c of used)
		assert.ok(granted.has(c) || c === 'luci.vantage set_alias', `ungranted rpc.declare: ${c}`);
	for (const c of granted)
		assert.ok(used.has(c), `unused ACL grant: ${c}`);

	const menu = JSON.parse(fs.readFileSync(path.join(PKG_DIR, 'root/usr/share/luci/menu.d/luci-app-vantage-actions.json'), 'utf8'));
	assert.deepStrictEqual(menu['admin/insights/blocked'].depends.acl, [ 'luci-app-vantage-actions-block' ]);
	assert.strictEqual(menu['admin/insights/blocked'].order, 90);
});

test('policy: pinned router programs, paths, and no shell string interpolation', () => {
	const routerFiles = walk(path.join(PKG_DIR, 'root')).filter(f => {
		const head = fs.readFileSync(f, 'utf8').slice(0, 64);
		return /\.uc$/.test(f) || /^#!.*(ucode|\/sh|rc\.common)/.test(head);
	});
	const foundPrograms = new Set();
	const foundWrites = new Set();
	const foundCommits = new Set();

	for (const f of routerFiles) {
		const src = fs.readFileSync(f, 'utf8');
		for (const m of src.matchAll(/'(\/(?:usr\/)?s?bin\/[\w.-]+|\/usr\/libexec\/[\w./-]+|\/etc\/init\.d\/[\w.-]*)'/g))
			foundPrograms.add(m[1]);
		assert.ok(!/system\(\s*['"`]/.test(src.replace(/^\s*\/\/.*$/gm, '')), `${f}: system() must take an argv array`);
		for (const m of src.matchAll(/'(\/(?:var\/run|tmp|etc|overlay)\/[\w.-]+)/g)) {
			const p = m[1];
			if ([ '/etc/init.d', '/tmp/dhcp.leases', '/etc/config', '/etc/vantage' ].includes(p) || p.startsWith('/etc/init.d/'))
				continue;
			foundWrites.add(p);
		}
		assert.ok(!/\/overlay\//.test(src), `${f}: never touch /overlay`);
		for (const m of src.matchAll(/\.commit\(\s*([^)]*)\)/g))
			foundCommits.add(m[1].trim());
	}

	assert.deepStrictEqual([ ...foundPrograms ].sort(), [
		'/bin/kill',
		'/bin/sh',
		'/etc/init.d/dnsmasq',
		'/etc/init.d/vantage-block',
		'/sbin/start-stop-daemon',
		'/usr/bin/tcpdump',
		'/usr/libexec/vantage-actions/block-apply',
		'/usr/libexec/vantage-actions/capture',
		'/usr/sbin/conntrack',
		'/usr/sbin/nft',
		'/usr/sbin/tcpdump'
	]);
	assert.deepStrictEqual([ ...foundWrites ].sort(), [ '/var/run/vantage-capture' ]);
	assert.deepStrictEqual([ ...foundCommits ].sort(), [ 'CONFIG', 'DHCP_CONFIG' ]);
});

test('policy: ucode forward-ref check passes', () => {
	const tool = fs.existsSync(path.join(ROOT, 'dev/tools/ucode-forward-refs.py'))
		? path.join(ROOT, 'dev/tools/ucode-forward-refs.py')
		: path.resolve(ROOT, '../vantage-addons/dev/tools/ucode-forward-refs.py');
	const files = walk(path.join(PKG_DIR, 'root')).filter(f => /\.uc$/.test(f) || /^#!.*ucode/.test(fs.readFileSync(f, 'utf8').slice(0, 40)));
	const r = spawnSync('python3', [ tool, ...files ], { encoding: 'utf8' });
	assert.strictEqual(r.status, 0, r.stdout + r.stderr);
});

test('policy: documentation addresses only', () => {
	const checkerPath = fs.existsSync(path.join(ROOT, 'dev/tools/check-addresses.js'))
		? path.join(ROOT, 'dev/tools/check-addresses.js')
		: path.resolve(ROOT, '../vantage-addons/dev/tools/check-addresses.js');
	const { check } = require(checkerPath);
	const findings = check([
		PKG_DIR,
		path.join(ROOT, 'dev/fixtures/addons/actions-plugin.js'),
		path.join(ROOT, 'tests/actions')
	]);
	assert.deepStrictEqual(findings, []);
});

test('replay stand-in: actions-plugin.js covers block, capture, and dhcp_name', () => {
	const plugin = require(path.join(ROOT, 'dev/fixtures/addons/actions-plugin.js'));
	assert.strictEqual(plugin.OBJECT, 'luci.vantage.actions');
	const store = {};
	assert.strictEqual(plugin.call(store, 'caps', {}).result[1].table, 'ok');
	assert.deepStrictEqual(plugin.call(store, 'block', { mac: '00:00:5e:00:53:fe' }).result[1], { error: 'invalid' });
	assert.deepStrictEqual(plugin.call(store, 'block', { mac: '00:00:5e:00:53:ff' }).result[1], { error: 'invalid' });
	assert.deepStrictEqual(plugin.call(store, 'block', { mac: '00:00:5e:00:53:01', note: 'Test' }).result[1], { ok: true });
	assert.strictEqual(plugin.call(store, 'blocked', {}).result[1].total, 2);
	assert.deepStrictEqual(plugin.call(store, 'unblock', { mac: '00:00:5e:00:53:01' }).result[1], { ok: true });

	const cap = plugin.call(store, 'capture_start', { mac: '00:00:5e:00:53:01', seconds: 30 }).result[1];
	assert.match(cap.id, /^[a-f0-9]{16}$/);
	assert.deepStrictEqual(plugin.call(store, 'capture_stop', { id: cap.id }).result[1], { ok: true });
	assert.strictEqual(plugin.call(store, 'capture_status', { id: cap.id }).result[1].state, 'done');
	assert.deepStrictEqual(plugin.call(store, 'capture_discard', { id: cap.id }).result[1], { ok: true });

	assert.deepStrictEqual(plugin.call(store, 'dhcp_name_set', { mac: '00:00:5e:00:53:02', name: 'x' }).result[1], { error: 'not_ours' });
	assert.deepStrictEqual(plugin.call(store, 'dhcp_name_set', { mac: '00:00:5e:00:53:01', name: 'nas' }).result[1], { error: 'taken' });
	assert.deepStrictEqual(plugin.call(store, 'dhcp_name_set', { mac: '00:00:5e:00:53:01', name: 'tv-01', ip: '192.0.2.21' }).result[1], { ok: true });
	assert.deepStrictEqual(plugin.call(store, 'dhcp_name_clear', { mac: '00:00:5e:00:53:01' }).result[1], { ok: true });
});

test('policy: no forbidden DOM sinks in htdocs JS', () => {
	for (const f of walk(path.join(PKG_DIR, 'htdocs')).filter(f => f.endsWith('.js'))) {
		const src = fs.readFileSync(f, 'utf8');
		assert.ok(!/\b(innerHTML|outerHTML|insertAdjacentHTML|document\.write)\b/.test(src), `${f}: forbidden DOM sink`);
	}
});

test('policy: ucode files compile with host ucode', () => {
	const ucode = process.env.UCODE && fs.existsSync(process.env.UCODE) ? process.env.UCODE
		: (fs.existsSync(path.join(ROOT, 'dev/.tools/bin/ucode')) ? path.join(ROOT, 'dev/.tools/bin/ucode')
			: path.resolve(ROOT, '../vantage-addons/dev/.tools/bin/ucode'));
	if (!fs.existsSync(ucode)) return;
	const os = require('os');
	const stubs = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-compile-'));
	try {
		for (const m of [ 'uloop', 'ubus', 'uci' ])
			fs.writeFileSync(path.join(stubs, m + '.uc'), 'export const stub = true;\n');
		const L = [
			'-L', path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode'),
			'-L', path.join(PKG_DIR, 'root/usr/share/ucode'),
			'-L', stubs
		];
		const files = walk(path.join(PKG_DIR, 'root')).filter(f => /\.uc$/.test(f) || /^#!.*ucode/.test(fs.readFileSync(f, 'utf8').slice(0, 40)));
		for (const f of files) {
			const r = spawnSync(ucode, [ ...L, f.endsWith('.uc') ? '-cmodule' : '-c', '-o', '/dev/null', f ], { encoding: 'utf8' });
			assert.strictEqual(r.status, 0, `${f}: ${r.stderr}`);
		}
	} finally {
		fs.rmSync(stubs, { recursive: true, force: true });
	}
});

test('policy: i18n pot template is up to date', () => {
	const potPath = path.join(PKG_DIR, 'po/templates/vantage-actions.pot');
	const cur = fs.readFileSync(potPath, 'utf8');
	const updaterPath = fs.existsSync(path.join(ROOT, 'dev/i18n/update.js'))
		? path.join(ROOT, 'dev/i18n/update.js')
		: path.resolve(ROOT, '../vantage-addons/dev/i18n/update.js');
	const { scanCode } = require(updaterPath);
	const entries = new Map();
	const add = (file) => (id, plural, ctx) => {
		if (!id) return;
		const key = (ctx || '') + '\u0004' + id;
		const e = entries.get(key) || { id, plural, ctx, files: new Set() };
		e.files.add(path.relative(ROOT, file));
		entries.set(key, e);
	};
	for (const f of walk(path.join(PKG_DIR, 'htdocs')).concat(walk(path.join(PKG_DIR, 'root')))) {
		if (/\.(js|uc)$/.test(f) || /\/usr\/libexec\//.test(f) && !/\.(json|css)$/.test(f))
			scanCode(fs.readFileSync(f, 'utf8'), add(f));
		if (/\/menu\.d\/.*\.json$/.test(f))
			for (const e of Object.values(JSON.parse(fs.readFileSync(f, 'utf8')))) if (e.title) add(f)(e.title);
		if (/\/acl\.d\/.*\.json$/.test(f))
			for (const e of Object.values(JSON.parse(fs.readFileSync(f, 'utf8')))) if (e.description) add(f)(e.description);
	}
	const po = (s) => '"' + s.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n').replace(/\t/g, '\\t') + '"';
	let out = 'msgid ""\nmsgstr "Content-Type: text/plain; charset=UTF-8"\n';
	const sorted = [ ...entries.values() ].sort((a, b) => a.id < b.id ? -1 : a.id > b.id ? 1 : (a.ctx || '') < (b.ctx || '') ? -1 : 1);
	for (const e of sorted) {
		out += '\n';
		for (const f of [ ...e.files ].sort()) out += '#: ' + f + '\n';
		if (e.ctx) out += 'msgctxt ' + po(e.ctx) + '\n';
		out += 'msgid ' + po(e.id) + '\n';
		if (e.plural) out += 'msgid_plural ' + po(e.plural) + '\nmsgstr[0] ""\nmsgstr[1] ""\n';
		else out += 'msgstr ""\n';
	}
	assert.strictEqual(cur, out);
});
