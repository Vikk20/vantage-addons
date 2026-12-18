'use strict';
/* overlay/*.patch apply to the Vantage baseline (overlay/VANTAGE_BASELINE),
   checked in a scratch copy of the files they touch */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { ROOT } = require('./helpers');

const UP = process.env.VANTAGE_UPSTREAM || path.join(ROOT, '..', 'luci-theme-vantage');
const base = (fs.readFileSync(path.join(ROOT, 'overlay/VANTAGE_BASELINE'), 'utf8').match(/\b[0-9a-f]{7,40}\b/) || [])[0];
const have = base && fs.existsSync(path.join(UP, '.git')) &&
	spawnSync('git', [ '-C', UP, 'cat-file', '-e', base + '^{commit}' ]).status === 0;
const patches = fs.readdirSync(path.join(ROOT, 'overlay')).filter(f => f.endsWith('.patch')).sort();

for (const p of patches) {
	test(`overlay ${p} applies to the baseline`, { skip: !have && 'no Vantage checkout with the baseline commit' }, () => {
		const file = path.join(ROOT, 'overlay', p);
		const touched = [ ...fs.readFileSync(file, 'utf8').matchAll(/^\+\+\+ b\/(\S+)/gm) ].map(m => m[1]);
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-overlay-'));
		const tar = path.join(dir, 'base.tar');
		const ar = spawnSync('git', [ '-C', UP, 'archive', '-o', tar, base, '--', ...touched ], { encoding: 'utf8' });
		assert.strictEqual(ar.status, 0, ar.stderr);
		assert.strictEqual(spawnSync('tar', [ '-xf', tar, '-C', dir ]).status, 0);
		const r = spawnSync('git', [ 'apply', '--check', file ], { cwd: dir, encoding: 'utf8' });
		assert.strictEqual(r.status, 0, r.stderr);
		fs.rmSync(dir, { recursive: true, force: true });
	});
}
