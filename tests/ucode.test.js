'use strict';
/* Runs every tests/ucode/*.test.uc with a host ucode: $UCODE, else
   dev/.tools/bin/ucode (dev/tools/build-ucode.sh). Without one the suites
   are skipped. Module paths: each package's root/usr/share/ucode, then
   tests/ucode/lib and tests/ucode/stubs (ubus, uci, uloop stand-ins). */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { ROOT, packages, ucode } = require('./helpers');

const UCODE = ucode();
const DIR = path.join(__dirname, 'ucode');
const libs = packages().map(p => path.join(ROOT, p, 'root/usr/share/ucode')).filter(d => fs.existsSync(d));

for (const f of fs.readdirSync(DIR).filter(f => f.endsWith('.test.uc')).sort()) {
	test(`ucode ${f}`, { skip: !UCODE && 'no host ucode (dev/tools/build-ucode.sh or $UCODE)' }, () => {
		const args = [ '-S' ];
		for (const l of libs.concat([ path.join(DIR, 'lib'), path.join(DIR, 'stubs') ])) args.push('-L', l);
		args.push(path.join(DIR, f));
		/* a scratch directory of its own; the sync suites' fake dbclient
		   runs the real receiver with its storage there */
		const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vx-ucode-'));
		const env = Object.assign({}, process.env, { VX_TMP: tmp, FAKE_ROOT: tmp,
			FAKE_RECV: path.join(ROOT, 'server/vantage-sync/vantage-sync-recv') });
		try {
			const r = spawnSync(UCODE, args, { cwd: ROOT, encoding: 'utf8', timeout: 120000, env });
			if (r.status !== 0) assert.fail(`${f} exited ${r.status}\n${r.stdout}${r.stderr}`);
		} finally {
			fs.rmSync(tmp, { recursive: true, force: true });
		}
	});
}
