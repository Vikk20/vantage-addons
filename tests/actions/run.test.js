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
	const local = path.join(ROOT, 'dev/.tools/bin/ucode');
	if (fs.existsSync(local)) return local;
	const sibling = path.resolve(ROOT, '../vantage-addons/dev/.tools/bin/ucode');
	if (fs.existsSync(sibling)) return sibling;
	return null;
}

const UCODE = findUcode();

test('ucode actions suite', { skip: !UCODE && 'no host ucode binary found' }, () => {
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-act-'));
	const args = [
		'-S',
		'-L', path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode'),
		'-L', path.join(ROOT, 'luci-app-vantage-actions/root/usr/share/ucode'),
		'-L', path.join(ROOT, 'tests/ucode/lib'),
		path.join(__dirname, 'ucode.test.uc')
	];
	try {
		const r = spawnSync(UCODE, args, {
			cwd: ROOT,
			encoding: 'utf8',
			timeout: 60000,
			env: Object.assign({}, process.env, { VX_TMP: tmp })
		});
		assert.strictEqual(r.status, 0, r.stdout + r.stderr);
	} finally {
		fs.rmSync(tmp, { recursive: true, force: true });
	}
});
