'use strict';
/* tools/oui-build against an invented fixture CSV */
const test = require('node:test');
const assert = require('node:assert');
const cp = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const ROOT = path.join(__dirname, '..');
const TOOL = path.join(ROOT, 'tools/oui-build');
const CSV = path.join(ROOT, 'tests/fixtures/oui.csv');

function tmp() {
	return fs.mkdtempSync(path.join(os.tmpdir(), 'oui-build-'));
}

function run(args) {
	return cp.spawnSync('python3', [ '-I', TOOL ].concat(args), { encoding: 'utf8' });
}

test('oui-build produces deterministic VOUI v1 binary from fixture CSV', () => {
	const dir = tmp();
	try {
		const outA = path.join(dir, 'a.bin');
		const outB = path.join(dir, 'b.bin');
		const r1 = run([ '--csv', CSV, '--out', outA ]);
		assert.strictEqual(r1.status, 0, r1.stderr);
		assert.match(r1.stdout, /MA-L=28 MA-M=1 MA-S=1/);

		const r2 = run([ '--csv', CSV, '--out', outB, '-q' ]);
		assert.strictEqual(r2.status, 0, r2.stderr);
		assert.strictEqual(r2.stdout, '');

		const bufA = fs.readFileSync(outA);
		const bufB = fs.readFileSync(outB);
		assert.ok(bufA.equals(bufB), 'two runs are byte-identical');
		assert.strictEqual(bufA.subarray(0, 4).toString('ascii'), 'VOUI');
		assert.strictEqual(bufA.readUInt16BE(4), 1);
		assert.strictEqual(bufA.readUInt32BE(8), 28);
		assert.strictEqual(bufA.readUInt32BE(12), 1);
		assert.strictEqual(bufA.readUInt32BE(16), 1);
	} finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
});

test('oui-build drops MA-S and MA-M when over budget and fails if MA-L still exceeds it', () => {
	const dir = tmp();
	try {
		const outFull = path.join(dir, 'full.bin');
		const rFull = run([ '--csv', CSV, '--out', outFull ]);
		assert.strictEqual(rFull.status, 0, rFull.stderr);
		const fullSize = fs.statSync(outFull).size;

		const outMal = path.join(dir, 'mal.bin');
		const rDrop = run([ '--csv', CSV, '--out', outMal, '--budget', String(fullSize - 1) ]);
		assert.strictEqual(rDrop.status, 0, rDrop.stderr);
		assert.match(rDrop.stdout, /dropped MA-S/);
		assert.strictEqual(fs.readFileSync(outMal).readUInt32BE(16), 0);

		const rTooSmall = run([ '--csv', CSV, '--out', path.join(dir, 'fail.bin'), '--budget', '64' ]);
		assert.notStrictEqual(rTooSmall.status, 0);
		assert.match(rTooSmall.stderr, /exceeds budget/);
	} finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
});

test('oui-build rejects malformed CSV', () => {
	const dir = tmp();
	try {
		const bad = path.join(dir, 'bad.csv');
		fs.writeFileSync(bad, 'ColA,ColB\n1,2\n');
		const r = run([ '--csv', bad, '--out', path.join(dir, 'out.bin') ]);
		assert.notStrictEqual(r.status, 0);
		assert.match(r.stderr, /missing Assignment/);
	} finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
});
