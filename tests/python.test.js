'use strict';
/* the Python suites: server receiver, GeoIP builder, favicon cache (each
   run isolated, -I, from the repository root) */
const test = require('node:test');
const assert = require('node:assert');
const { spawnSync } = require('child_process');
const { ROOT } = require('./helpers');

const SUITES = [
	'server/vantage-sync/test_recv.py',
	'tools/geo-build/test_build.py',
	'tests/geodb/test_geodb.py',
	'tests/favicons/test_favicons.py'
];

for (const s of SUITES) {
	test(`python ${s}`, () => {
		const r = spawnSync('python3', [ '-B', '-m', 'unittest', s ], { cwd: ROOT, encoding: 'utf8', timeout: 120000,
			env: Object.assign({}, process.env, { PYTHONDONTWRITEBYTECODE: '1' }) });
		if (r.status !== 0) assert.fail(`${s} exited ${r.status}\n${r.stdout}${r.stderr}`);
	});
}
