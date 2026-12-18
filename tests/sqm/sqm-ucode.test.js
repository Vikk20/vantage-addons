'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const ROOT = path.resolve(__dirname, '../..');
const UCODE = process.env.UCODE ||
	path.join(ROOT, 'dev/.tools/bin/ucode');
const HAS_UCODE = fs.existsSync(UCODE);

function sqmUcodeFiles() {
	const base = path.join(ROOT, 'luci-app-vantage-sqm/root');
	return [
		path.join(base, 'usr/share/ucode/vantage/sqm.uc'),
		path.join(base, 'usr/share/ucode/vantage/sqmd.uc'),
		path.join(base, 'usr/share/ucode/vantage/sqm_test.uc'),
		path.join(base, 'usr/libexec/vantage-addons/sqmd'),
		path.join(base, 'usr/libexec/vantage-addons/sqm-test')
	];
}

test('sqm ucode: no forward references to functions', () => {
	const tool = path.join(ROOT, 'dev/tools/ucode-forward-refs.py');
	const r = spawnSync('python3', [ tool, ...sqmUcodeFiles() ], { encoding: 'utf8' });
	assert.strictEqual(r.status, 0, r.stdout + r.stderr);
});

test('sqm ucode: every file compiles cleanly', { skip: !HAS_UCODE && 'no host ucode binary' }, () => {
	const stubs = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-sqm-lint-'));
	try {
		for (const m of [ 'uloop', 'ubus', 'uci' ])
			fs.writeFileSync(path.join(stubs, m + '.uc'), 'export const stub = true;\n');
		const L = [
			'-L', stubs,
			'-L', path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode'),
			'-L', path.join(ROOT, 'luci-app-vantage-sqm/root/usr/share/ucode')
		];
		for (const f of sqmUcodeFiles()) {
			const mod = f.endsWith('.uc') ? '-cmodule' : '-c';
			const r = spawnSync(UCODE, [ ...L, mod, '-o', '/dev/null', f ], { encoding: 'utf8' });
			assert.strictEqual(r.status, 0, f + ': ' + r.stderr);
		}
	} finally {
		fs.rmSync(stubs, { recursive: true, force: true });
	}
});

test('sqm ucode: unit & worker suite (tests/sqm/sqm.test.uc)', { skip: !HAS_UCODE && 'no host ucode binary' }, () => {
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-sqm-uc-'));
	const args = [
		'-S',
		'-L', path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode'),
		'-L', path.join(ROOT, 'luci-app-vantage-sqm/root/usr/share/ucode'),
		'-L', path.join(ROOT, 'tests/ucode/lib'),
		path.join(__dirname, 'sqm.test.uc')
	];
	try {
		const r = spawnSync(UCODE, args, { cwd: ROOT, encoding: 'utf8', timeout: 60000, env: Object.assign({}, process.env, { VX_TMP: tmp }) });
		assert.strictEqual(r.status, 0, `sqm.test.uc exited ${r.status}\n${r.stdout}${r.stderr}`);
	} finally {
		fs.rmSync(tmp, { recursive: true, force: true });
	}
});
