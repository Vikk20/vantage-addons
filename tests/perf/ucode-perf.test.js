'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const ROOT = path.resolve(__dirname, '../..');

function findUcode() {
	if (process.env.UCODE && fs.existsSync(process.env.UCODE)) return process.env.UCODE;
	const candidates = [
		path.join(ROOT, 'dev/.tools/bin/ucode')
	];
	for (const p of candidates) if (fs.existsSync(p)) return p;
	return null;
}

const UCODE = findUcode();

test('ucode perf.test.uc', { skip: !UCODE && 'no host ucode binary' }, () => {
	const libCommon = path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode');
	const libPerf = path.join(ROOT, 'luci-app-vantage-perf/root/usr/share/ucode');
	const libTest = path.join(ROOT, 'tests/ucode/lib');
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-perf-uc-'));
	try {
		const r = spawnSync(UCODE, [ '-S', '-L', libCommon, '-L', libPerf, '-L', libTest, path.join(__dirname, 'perf.test.uc') ], {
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
