'use strict';

const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const WORKTREE_ROOT = path.resolve(__dirname, '../..');
const COMMON_ROOT = fs.existsSync(path.join(WORKTREE_ROOT, 'dev/tools/ucode-forward-refs.py'))
	? WORKTREE_ROOT
	: path.resolve(WORKTREE_ROOT, '../vantage-addons');
const UPSTREAM_DOM_SINK = path.join(process.env.VANTAGE_UPSTREAM || path.join(__dirname, '../../../luci-theme-vantage'), 'security-tests/check_dom_sinks.js');

function findUcode() {
	if (process.env.UCODE) return process.env.UCODE;
	for (const root of [ WORKTREE_ROOT, COMMON_ROOT ]) {
		const p = path.join(root, 'dev/.tools/bin/ucode');
		if (fs.existsSync(p)) return p;
	}
	return null;
}

const UCODE = findUcode();

for (const file of [ 'tile.test.uc', 'uplinks.test.uc' ]) test(`ucode: ${file} passes`, { skip: !UCODE && 'no host ucode' }, () => {
	const args = [
		'-S',
		'-L', path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool/root/usr/share/ucode'),
		'-L', path.join(WORKTREE_ROOT, 'tests/ucode/lib'),
		path.join(__dirname, file)
	];
	const r = spawnSync(UCODE, args, { cwd: WORKTREE_ROOT, encoding: 'utf8', timeout: 30000 });
	assert.strictEqual(r.status, 0, r.stdout + r.stderr);
});

test('ucode: no forward references and compiles cleanly', { skip: !UCODE && 'no host ucode' }, () => {
	const tileMod = path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool/root/usr/share/ucode/vantage/addons/linkpool_tile.uc');
	const tilePlugin = path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool/root/usr/share/rpcd/ucode/vantage.tile.uplinks');
	const uplinkPlugin = path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool/root/usr/share/rpcd/ucode/vantage.uplink.lpool');
	const fw = spawnSync('python3', [ path.join(COMMON_ROOT, 'dev/tools/ucode-forward-refs.py'), tileMod, tilePlugin, uplinkPlugin ], { encoding: 'utf8' });
	assert.strictEqual(fw.status, 0, fw.stdout + fw.stderr);

	const stubs = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-lp-lint-'));
	try {
		fs.writeFileSync(path.join(stubs, 'ubus.uc'), 'export function connect() { return null; }\n');
		const libArgs = [ '-L', stubs, '-L', path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool/root/usr/share/ucode') ];
		const c1 = spawnSync(UCODE, [ ...libArgs, '-cmodule', '-o', '/dev/null', tileMod ], { encoding: 'utf8' });
		assert.strictEqual(c1.status, 0, c1.stderr);
		const c2 = spawnSync(UCODE, [ ...libArgs, '-c', '-o', '/dev/null', tilePlugin ], { encoding: 'utf8' });
		assert.strictEqual(c2.status, 0, c2.stderr);
		const c3 = spawnSync(UCODE, [ ...libArgs, '-c', '-o', '/dev/null', uplinkPlugin ], { encoding: 'utf8' });
		assert.strictEqual(c3.status, 0, c3.stderr);
	} finally {
		fs.rmSync(stubs, { recursive: true, force: true });
	}
});

test('security: DOM sinks clean in linkpool htdocs', { skip: !fs.existsSync(UPSTREAM_DOM_SINK) && 'no upstream check_dom_sinks.js' }, () => {
	const r = spawnSync(process.execPath, [ UPSTREAM_DOM_SINK, path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool/htdocs') ], { encoding: 'utf8' });
	assert.strictEqual(r.status, 0, r.stdout + r.stderr);
});

test('security: documentation addresses only in linkpool files', () => {
	const checker = path.join(COMMON_ROOT, 'dev/tools/check-addresses.js');
	const { check } = require(checker);
	const bad = check([
		path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool'),
		path.join(WORKTREE_ROOT, 'dev/fixtures/addons'),
		path.join(WORKTREE_ROOT, 'tests/linkpool')
	]);
	assert.deepStrictEqual(bad, []);
});

test('i18n: vantage-linkpool.pot matches sources', () => {
	const { scanCode } = require(path.join(COMMON_ROOT, 'dev/i18n/update'));
	const pkgDir = path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool');
	const walk = (d, out) => {
		if (!fs.existsSync(d)) return out;
		for (const e of fs.readdirSync(d, { withFileTypes: true })) {
			const p = path.join(d, e.name);
			e.isDirectory() ? walk(p, out) : out.push(p);
		}
		return out;
	};
	const entries = new Map();
	const add = (file) => (id, plural, ctx) => {
		if (!id) return;
		const k = (ctx || '') + '\u0004' + id;
		const e = entries.get(k) || { id, plural, ctx, files: new Set() };
		e.files.add(path.relative(WORKTREE_ROOT, file));
		entries.set(k, e);
	};
	for (const f of walk(path.join(pkgDir, 'htdocs'), []).concat(walk(path.join(pkgDir, 'root'), [])).sort()) {
		if (/\.(js|uc)$/.test(f) || (/\/usr\/libexec\//.test(f) && !/\.(json|css)$/.test(f)))
			scanCode(fs.readFileSync(f, 'utf8'), add(f));
		if (/\/menu\.d\/.*\.json$/.test(f))
			for (const e of Object.values(JSON.parse(fs.readFileSync(f, 'utf8')))) if (e.title) add(f)(e.title);
		if (/\/acl\.d\/.*\.json$/.test(f))
			for (const e of Object.values(JSON.parse(fs.readFileSync(f, 'utf8')))) if (e.description) add(f)(e.description);
	}
	const po = (s) => '"' + s.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n').replace(/\t/g, '\\t') + '"';
	let expected = 'msgid ""\nmsgstr "Content-Type: text/plain; charset=UTF-8"\n';
	for (const e of [ ...entries.values() ].sort((a, b) => a.id < b.id ? -1 : a.id > b.id ? 1 : (a.ctx || '') < (b.ctx || '') ? -1 : 1)) {
		expected += '\n';
		for (const f of [ ...e.files ].sort()) expected += '#: ' + f + '\n';
		if (e.ctx) expected += 'msgctxt ' + po(e.ctx) + '\n';
		expected += 'msgid ' + po(e.id) + '\n';
		if (e.plural) expected += 'msgid_plural ' + po(e.plural) + '\nmsgstr[0] ""\nmsgstr[1] ""\n';
		else expected += 'msgstr ""\n';
	}
	const cur = fs.readFileSync(path.join(pkgDir, 'po/templates/vantage-linkpool.pot'), 'utf8');
	assert.strictEqual(cur, expected);
});
