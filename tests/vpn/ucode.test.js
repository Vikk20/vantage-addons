'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { ROOT } = require('../helpers');

function findUcode() {
	if (process.env.UCODE && fs.existsSync(process.env.UCODE)) return process.env.UCODE;
	for (const p of [
		path.join(ROOT, 'dev/.tools/bin/ucode'),
		path.join(ROOT, '../vantage-addons/dev/.tools/bin/ucode')
	]) {
		if (fs.existsSync(p)) return p;
	}
	return null;
}

const UCODE = findUcode();
const VPN_UC = path.join(__dirname, 'ucode');
const LIBS = [
	path.join(ROOT, 'tests/ucode/lib'),
	VPN_UC,
	path.join(ROOT, 'vantage-addons-common/root/usr/share/ucode'),
	path.join(ROOT, 'luci-app-vantage-vpn/root/usr/share/ucode')
];

function runUc(file) {
	const args = [ '-S' ];
	for (const l of LIBS) args.push('-L', l);
	args.push(path.join(VPN_UC, file));
	return spawnSync(UCODE, args, { cwd: ROOT, encoding: 'utf8', timeout: 60000 });
}

for (const f of [ 'model.test.uc', 'daemon.test.uc' ]) {
	test(`ucode vpn/${f}`, { skip: !UCODE && 'no host ucode (dev/tools/build-ucode.sh or $UCODE)' }, () => {
		const r = runUc(f);
		if (r.status !== 0)
			assert.fail(`${f} exited ${r.status}\n${r.stdout}${r.stderr}`);
	});
}

test('vpn answers.json matches vantage-vpnd fixtures', { skip: !UCODE && 'no host ucode (dev/tools/build-ucode.sh or $UCODE)' }, () => {
	const r = runUc('answers.uc');
	if (r.status !== 0)
		assert.fail(`answers.uc exited ${r.status}\n${r.stdout}${r.stderr}`);
	const ansPath = path.join(ROOT, 'dev/fixtures/addons/vpn/answers.json');
	if (process.env.VPN_UPDATE === '1')
		fs.writeFileSync(ansPath, r.stdout);
	const expected = JSON.parse(fs.readFileSync(ansPath, 'utf8'));
	assert.deepStrictEqual(JSON.parse(r.stdout), expected);
});
