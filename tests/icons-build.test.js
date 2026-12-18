'use strict';
/* tools/icons-build against a tiny invented Simple Icons release */
const test = require('node:test');
const assert = require('node:assert');
const cp = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
const zlib = require('zlib');

const ROOT = path.join(__dirname, '..');
const TOOL = path.join(ROOT, 'tools/icons-build');
const FIX = path.join(__dirname, 'fixtures/icons');
const TGZ = path.join(FIX, 'simple-icons-0.0.1.tgz');
const SHARDS = 'abcdefghijklmnopqrstuvwxyz0'.split('');

function run(out, extra) {
	return cp.execFileSync('python3', ['-I', TOOL, '--tarball', TGZ,
		'--catalogue', path.join(FIX, 'catalogue.json'), '--out', out, '--check']
		.concat(extra || []), { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
}

function tmp() {
	return fs.mkdtempSync(path.join(os.tmpdir(), 'icons-build-'));
}

function gunzipJson(file) {
	return JSON.parse(zlib.gunzipSync(fs.readFileSync(file)).toString('utf8'));
}

test('shards, map and licence from the fixture release', () => {
	const out = tmp();
	try {
		const log = run(out);
		assert.match(log, /simple-icons 0\.0\.1: 3 icons, 0 skipped/);
		const files = fs.readdirSync(out).sort();
		assert.deepStrictEqual(files, ['ICONS-LICENSE', 'map.json', 'map.json.gz']
			.concat(SHARDS.map(s => s + '.json.gz')).sort());

		assert.deepStrictEqual(gunzipJson(path.join(out, 'z.json.gz')),
			{ zorbly: ['1A2B3C', 'M0 0h24v24H0z'] });
		assert.deepStrictEqual(gunzipJson(path.join(out, 'q.json.gz')),
			{ quuxcast: ['FF6600', 'M12 0a12 12 0 1 0 0 24 12 12 0 0 0 0-24z'] });
		assert.deepStrictEqual(gunzipJson(path.join(out, '0.json.gz')),
			{ '9lives': ['00AA55', 'M2 2l20 20M22 2L2 22'] });
		assert.deepStrictEqual(gunzipJson(path.join(out, 'a.json.gz')), {});

		const map = JSON.parse(fs.readFileSync(path.join(out, 'map.json'), 'utf8'));
		assert.deepStrictEqual(map, {
			v: 1, release: '0.0.1',
			app: { quux: 'quuxcast', zorbly: 'zorbly' },
			dom: {
				'9lives.example': '9lives',        /* alias; github.com source ignored */
				'quuxcast.example': 'quuxcast',    /* press. subdomain rolled up */
				'qxcdn.example': 'quuxcast',       /* catalogue */
				'zorbly.example': 'zorbly'         /* source host, www. stripped */
			}
		});
		assert.deepStrictEqual(gunzipJson(path.join(out, 'map.json.gz')), map);

		const lic = fs.readFileSync(path.join(out, 'ICONS-LICENSE'), 'utf8');
		assert.match(lic, /Simple Icons 0\.0\.1/);
		assert.match(lic, /CC0 1\.0/);
		assert.match(lic, /trademarks of their/);
		assert.match(lic, /^quuxcast {2}"Quuxcast" {2}CC-BY-4\.0/m);
		assert.match(lic, /SHA-256: [0-9a-f]{64}/);
	} finally {
		fs.rmSync(out, { recursive: true, force: true });
	}
});

test('--raw also writes plain shards', () => {
	const out = tmp();
	try {
		run(out, ['--raw']);
		assert.deepStrictEqual(JSON.parse(fs.readFileSync(path.join(out, 'z.json'), 'utf8')),
			{ zorbly: ['1A2B3C', 'M0 0h24v24H0z'] });
		/* a later run without --raw removes them again */
		run(out);
		assert.ok(!fs.existsSync(path.join(out, 'z.json')));
	} finally {
		fs.rmSync(out, { recursive: true, force: true });
	}
});

test('two runs are byte-identical', () => {
	const a = tmp(), b = tmp();
	try {
		run(a, ['--raw']);
		run(b, ['--raw']);
		const fa = fs.readdirSync(a).sort();
		assert.deepStrictEqual(fs.readdirSync(b).sort(), fa);
		for (const f of fa)
			assert.ok(fs.readFileSync(path.join(a, f)).equals(fs.readFileSync(path.join(b, f))), f);
		/* gzip header: no name, mtime 0 */
		const h = fs.readFileSync(path.join(a, 'map.json.gz'));
		assert.strictEqual(h[3] & 0x08, 0);
		assert.strictEqual(h.readUInt32LE(4), 0);
	} finally {
		fs.rmSync(a, { recursive: true, force: true });
		fs.rmSync(b, { recursive: true, force: true });
	}
});

test('bad tarball and wrong release are refused', () => {
	const out = tmp();
	try {
		const bad = path.join(out, 'bad.tgz');
		fs.writeFileSync(bad, 'not a tarball');
		const r = cp.spawnSync('python3', ['-I', TOOL, '--tarball', bad, '--out', out],
			{ encoding: 'utf8' });
		assert.notStrictEqual(r.status, 0);
		assert.match(r.stderr, /cannot read tarball/);
		const w = cp.spawnSync('python3', ['-I', TOOL, '--tarball', TGZ,
			'--release', '9.9.9', '--out', out], { encoding: 'utf8' });
		assert.notStrictEqual(w.status, 0);
		assert.match(w.stderr, /not 9\.9\.9/);
	} finally {
		fs.rmSync(out, { recursive: true, force: true });
	}
});
