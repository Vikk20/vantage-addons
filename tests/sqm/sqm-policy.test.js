'use strict';
/* Pins luci-app-vantage-sqm ACLs, rpc.declare coverage, programs started,
   paths written, UCI commits, DOM sinks, private addresses, and .pot. */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '../..');
const PKG = 'luci-app-vantage-sqm';
const PKG_DIR = path.join(ROOT, PKG);

const POLICY = {
	acl: {
		'luci-app-vantage-sqm': {
			read: {
				'luci.vantage.sqm': [ 'status', 'now', 'history', 'tests' ],
				'luci.vantage.sync': [ 'status' ]
			}
		},
		'luci-app-vantage-sqm-admin': {
			read: { 'luci.vantage.sqm': [ 'test_status' ] },
			write: { 'luci.vantage.sqm': [ 'test_start', 'set_test' ] }
		},
		'vantage-tile-sqm': {
			read: { 'vantage.tile.sqm': [ 'status' ] }
		}
	},
	external: [],
	unused: [ 'vantage.tile.sqm status' ],
	programs: [
		'/bin/kill', '/bin/ping', '/bin/sh', '/bin/uclient-fetch',
		'/sbin/start-stop-daemon', '/sbin/tc', '/usr/bin/curl',
		'/usr/libexec/vantage-addons/sqm-test', '/usr/sbin/tc'
	],
	writes: [ '/var/run/vantage-sqm', '/var/run/vantage-sync' ],
	commits: [ 'CONFIG' ]
};

function walk(dir) {
	const out = [];
	if (!fs.existsSync(dir)) return out;
	(function rec(d) {
		for (const e of fs.readdirSync(d, { withFileTypes: true })) {
			const p = path.join(d, e.name);
			if (e.isDirectory()) rec(p);
			else if (e.isFile()) out.push(path.relative(dir, p));
		}
	})(dir);
	return out.sort();
}

function files(re) {
	return walk(PKG_DIR).filter(f => re.test(f)).map(f => path.join(PKG_DIR, f));
}

function acls() {
	const out = {};
	for (const f of files(/^root\/usr\/share\/rpcd\/acl\.d\/.*\.json$/)) {
		const j = JSON.parse(fs.readFileSync(f, 'utf8'));
		for (const g in j) {
			out[g] = {};
			for (const kind of [ 'read', 'write' ]) {
				if (!j[g][kind]) continue;
				assert.deepStrictEqual(Object.keys(j[g][kind]).filter(x => x !== 'ubus'), []);
				out[g][kind] = j[g][kind].ubus;
			}
			assert.ok(typeof j[g].description === 'string' && j[g].description.length > 10);
		}
	}
	return out;
}

test('sqm policy: ACL groups match spec', () => {
	assert.deepStrictEqual(acls(), POLICY.acl);
});

test('sqm policy: every rpc.declare granted and every grant used', () => {
	const granted = new Set();
	for (const g of Object.values(acls()))
		for (const kind of [ 'read', 'write' ])
			for (const [ o, ms ] of Object.entries(g[kind] || {}))
				for (const m of ms) granted.add(o + ' ' + m);

	const used = new Set();
	for (const f of files(/^htdocs\/.*\.js$/)) {
		const src = fs.readFileSync(f, 'utf8');
		for (const m of src.matchAll(/rpc\.declare\(\{\s*object:\s*'([^']+)',\s*method:\s*'([^']+)'/g))
			used.add(m[1] + ' ' + m[2]);
		assert.ok(!/rpc\.declare\(\{\s*object:\s*[^'\s]/.test(src));
	}
	for (const c of used)
		assert.ok(granted.has(c) || POLICY.external.includes(c), `${c} called but not granted`);
	for (const c of granted)
		assert.ok(used.has(c) || POLICY.unused.includes(c), `${c} granted but unused`);
});

test('sqm policy: menu depends on package ACL', () => {
	const groups = Object.keys(acls());
	for (const f of files(/^root\/usr\/share\/luci\/menu\.d\/.*\.json$/)) {
		const j = JSON.parse(fs.readFileSync(f, 'utf8'));
		for (const [ node, e ] of Object.entries(j)) {
			const dep = e.depends && e.depends.acl;
			assert.ok(Array.isArray(dep) && dep.length, node);
			for (const g of dep) assert.ok(groups.includes(g), g);
		}
	}
});

test('sqm policy: programs started, writes, and commits', () => {
	const code = files(/^root\//).filter(f => {
		const head = fs.readFileSync(f, 'utf8').slice(0, 64);
		return /\.uc$/.test(f) || /^#!.*(ucode|\/sh|rc\.common)/.test(head);
	});
	const progs = new Set();
	const writes = new Set();
	const commits = new Set();
	for (const f of code) {
		const src = fs.readFileSync(f, 'utf8');
		for (const m of src.matchAll(/'(\/(?:usr\/)?s?bin\/[\w.-]+|\/usr\/libexec\/[\w./-]+|\/etc\/init\.d\/[\w.-]*)'/g))
			progs.add(m[1]);
		assert.ok(!/system\(\s*['"`]/.test(src.replace(/^\s*\/\/.*$/gm, '')), `${f}: system() takes an array`);
		for (const m of src.matchAll(/'(\/(?:var\/run|tmp|etc|overlay)\/[\w.-]+)/g)) {
			const p = m[1];
			if ([ '/etc/init.d', '/tmp/dhcp.leases', '/etc/config' ].includes(p) || p.startsWith('/etc/init.d/')) continue;
			writes.add(p);
		}
		assert.ok(!/\/overlay\//.test(src));
		for (const m of src.matchAll(/\.commit\(\s*([^)]*)\)/g)) commits.add(m[1].trim());
	}
	assert.deepStrictEqual([ ...progs ].sort(), POLICY.programs.slice().sort());
	assert.deepStrictEqual([ ...writes ].sort(), POLICY.writes.slice().sort());
	assert.deepStrictEqual([ ...commits ].sort(), POLICY.commits.slice().sort());
});

test('sqm policy: documentation addresses only in sqm files, tests, and fixtures', () => {
	const checker = path.join(ROOT, 'dev/tools/check-addresses.js');
	const { check } = require(checker);
	const bad = check([
		PKG_DIR,
		path.join(ROOT, 'tests/sqm'),
		path.join(ROOT, 'dev/fixtures/addons')
	]);
	assert.deepStrictEqual(bad, []);
});

const sinkCheck = path.join(process.env.VANTAGE_UPSTREAM || path.join(__dirname, '../../../luci-theme-vantage'), 'security-tests/check_dom_sinks.js');
test('sqm policy: DOM sinks check passes on htdocs', { skip: !fs.existsSync(sinkCheck) && 'no Vantage checkout' }, () => {
	const { spawnSync } = require('child_process');
	const r = spawnSync(process.execPath, [ sinkCheck, path.join(PKG_DIR, 'htdocs') ], { encoding: 'utf8' });
	assert.strictEqual(r.status, 0, r.stdout + r.stderr);
});

test('sqm policy: pot template covers all strings', () => {
	const { scanCode } = require('../../dev/i18n/update');
	const pot = fs.readFileSync(path.join(PKG_DIR, 'po/templates/vantage-sqm.pot'), 'utf8');
	const found = [];
	for (const f of files(/^htdocs\/.*\.js$/))
		scanCode(fs.readFileSync(f, 'utf8'), (id) => found.push(id));
	for (const id of found) {
		const esc = '"' + id.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n') + '"';
		assert.ok(pot.includes('msgid ' + esc), 'missing in pot: ' + id);
	}
});
