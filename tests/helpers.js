'use strict';
/* shared paths for the suites */
const fs = require('fs');
const path = require('path');

const ROOT = path.join(__dirname, '..');

/* package directories: top-level dirs with a Makefile */
function packages() {
	return fs.readdirSync(ROOT, { withFileTypes: true })
		.filter(e => e.isDirectory() && fs.existsSync(path.join(ROOT, e.name, 'Makefile')))
		.map(e => e.name).sort();
}

function ucode() {
	if (process.env.UCODE) return process.env.UCODE;
	const local = path.join(ROOT, 'dev/.tools/bin/ucode');
	return fs.existsSync(local) ? local : null;
}

/* every file under dir (relative paths), skipping .git and dev/.tools */
function walk(dir, skip) {
	const out = [];
	(function rec(d) {
		for (const e of fs.readdirSync(d, { withFileTypes: true })) {
			const p = path.join(d, e.name);
			const rel = path.relative(dir, p);
			if (skip && skip(rel, e)) continue;
			if (e.isDirectory()) rec(p);
			else if (e.isFile()) out.push(rel);
		}
	})(dir);
	return out.sort();
}

module.exports = { ROOT, packages, ucode, walk };
