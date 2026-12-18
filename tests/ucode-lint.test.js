'use strict';
/* ucode hoists nothing: a function named before its declaration is an
   undeclared global at run time (dev/tools/ucode-forward-refs.py); and
   every router-side ucode file compiles (with a host ucode) */
const test = require('node:test');
const assert = require('node:assert');
const path = require('path');
const { spawnSync } = require('child_process');
const { ROOT, packages, walk, ucode } = require('./helpers');

function sources() {
	const out = [];
	for (const p of packages()) {
		if (!require('fs').existsSync(path.join(ROOT, p, 'root'))) continue;
		for (const f of walk(path.join(ROOT, p, 'root')))
			if (/\.uc$/.test(f) || /usr\/libexec\//.test(f) || /rpcd\/ucode\//.test(f)) out.push(path.join(ROOT, p, 'root', f));
	}
	return out.filter(f => /\.uc$/.test(f) || /^#!.*ucode/.test(require('fs').readFileSync(f, 'utf8').slice(0, 40)));
}

test('no forward references to functions', () => {
	const r = spawnSync('python3', [ path.join(ROOT, 'dev/tools/ucode-forward-refs.py'), ...sources() ], { encoding: 'utf8' });
	assert.strictEqual(r.status, 0, r.stdout + r.stderr);
});

test('every ucode file compiles', { skip: !ucode() && 'no host ucode (dev/tools/build-ucode.sh)' }, () => {
	/* the device-only modules (no host build) as empty namespaces */
	const fs = require('fs'), os = require('os');
	const stubs = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-lint-'));
	for (const m of [ 'uloop', 'ubus', 'uci', 'rtnl', 'nl80211' ]) fs.writeFileSync(path.join(stubs, m + '.uc'), 'export const stub = true;\n');
	const L = [ '-L', stubs ];
	for (const p of packages()) L.push('-L', path.join(ROOT, p, 'root/usr/share/ucode'));
	for (const f of sources()) {
		/* mod/*.uc are loaded with require(): a script ending in a return */
		const mod = /\.uc$/.test(f) && !/\/vantage\/addons\/mod\/[^/]+\.uc$/.test(f) ? 'module' : '';
		const r = spawnSync(ucode(), [ ...L, mod ? '-cmodule' : '-c', '-o', '/dev/null', f ], { encoding: 'utf8' });
		assert.strictEqual(r.status, 0, f + ': ' + r.stderr);
	}
});

/* index()/rindex() with a third (start) argument: the router's ucode
   ignores it and searches from 0, so a scan loop never advances (netd
   pegged a core in flows' match_domain). Use index(substr(s, from), x). */
test('no index()/rindex() with a start offset', () => {
	const bad = [];
	for (const f of sources()) {
		const src = require('fs').readFileSync(f, 'utf8');
		const re = /(?<![\w.$])(r?index)\s*\(/g;
		let m;
		while ((m = re.exec(src))) {
			let i = re.lastIndex, depth = 1, commas = 0, q = null;
			for (; i < src.length && depth; i++) {
				const c = src[i];
				if (q) { if (c === '\\') i++; else if (c === q) q = null; }
				else if (c === '\'' || c === '"' || c === '`') q = c;
				else if ('([{'.includes(c)) depth++;
				else if (')]}'.includes(c)) depth--;
				else if (c === ',' && depth === 1) commas++;
			}
			if (commas >= 2)
				bad.push(path.relative(ROOT, f) + ':' + (src.slice(0, m.index).split('\n').length) + ' ' + m[1] + '()');
		}
	}
	assert.deepStrictEqual(bad, []);
});
