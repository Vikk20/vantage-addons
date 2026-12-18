#!/usr/bin/env node
'use strict';
/* Documentation addresses only in the tree (spec 00-overview section 2):
   fails on a private, shared (CGNAT) or link-local IPv4 address, a global
   IPv6 address outside 2001:db8::/32, a unique-local IPv6 address other
   than the bare fd00:: example, or a MAC outside 00:00:5E:00:53:xx (first
   octet 00-0F), 01:00:5E:90:10:xx, 02:00:5E:xx:xx:xx and the all-zero /
   all-one addresses. Without arguments: every file git would publish.
     node dev/tools/check-addresses.js [paths...] */
const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const ROOT = path.resolve(__dirname, '../..');
const BINARY = /\.(png|jpe?g|gif|ico|webp|apk|ipk|gz|xz|zst|zip|tar|woff2?|ttf|pdf|bin|vgeo)$/i;
const SKIP = [ /^spec\//, /^LICENSE$/ ];

function v4bad(a) {
	const o = a.split('.').map(Number);
	if (o.some(x => x > 255)) return false;
	return o[0] === 10 || (o[0] === 172 && o[1] >= 16 && o[1] <= 31) || (o[0] === 192 && o[1] === 168) ||
		(o[0] === 100 && o[1] >= 64 && o[1] <= 127) || (o[0] === 169 && o[1] === 254);
}

function v6bad(a) {
	const lc = a.toLowerCase();
	const first = parseInt(lc.split(':')[0] || '0', 16);
	if (lc.split(':')[0] === '' ) return false;
	if ((first & 0xe000) === 0x2000) return !/^2001:0?db8(:|$)/.test(lc);
	if ((first & 0xfe00) === 0xfc00) return lc !== 'fd00::';
	return false;
}

function macBad(m) {
	const h = m.toLowerCase().replace(/[^0-9a-f]/g, '');
	if (h === '000000000000' || h === 'ffffffffffff') return false;
	if (/^0[0-9a-f]005e0053/.test(h)) return false;
	if (h.startsWith('01005e9010')) return false;
	if (h.startsWith('02005e')) return false;
	return true;
}

function scan(file, rel) {
	const out = [];
	const text = fs.readFileSync(file, 'utf8');
	if (text.includes('\0')) return out;
	text.split('\n').forEach((line, i) => {
		for (const m of line.matchAll(/(?<![\d.])(\d{1,3}(?:\.\d{1,3}){3})(?![\d]|\.\d)/g))
			if (v4bad(m[1])) out.push(`${rel}:${i + 1}: IPv4 ${m[1]}`);
		for (const m of line.matchAll(/(?<![\w:.])((?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{0,4}|(?:[0-9a-fA-F]{1,4}:)+:[0-9a-fA-F:]*)(?![\w:])/g))
			if (v6bad(m[1])) out.push(`${rel}:${i + 1}: IPv6 ${m[1]}`);
		for (const m of line.matchAll(/(?<![\w:-])([0-9a-fA-F]{2}(?:[:-][0-9a-fA-F]{2}){5})(?![\w:-])/g))
			if (macBad(m[1])) out.push(`${rel}:${i + 1}: MAC ${m[1]}`);
	});
	return out;
}

function list(args) {
	if (args.length) {
		const out = [];
		for (const a of args) {
			const p = path.resolve(a);
			if (fs.statSync(p).isDirectory()) {
				(function rec(d) {
					for (const e of fs.readdirSync(d, { withFileTypes: true })) {
						if (e.name === '.git' || e.name === 'node_modules' || e.name === '.tools') continue;
						const f = path.join(d, e.name);
						e.isDirectory() ? rec(f) : out.push(f);
					}
				})(p);
			}
			else out.push(p);
		}
		return out;
	}
	return execFileSync('git', [ 'ls-files', '-co', '--exclude-standard' ], { cwd: ROOT, encoding: 'utf8' })
		.split('\n').filter(Boolean).map(f => path.join(ROOT, f));
}

function check(args) {
	const bad = [];
	for (const f of list(args || [])) {
		const rel = path.relative(ROOT, f);
		if (BINARY.test(f) || SKIP.some(r => r.test(rel)) || !fs.existsSync(f)) continue;
		bad.push(...scan(f, rel));
	}
	return bad;
}

module.exports = { check, v4bad, v6bad, macBad };

if (require.main === module) {
	const bad = check(process.argv.slice(2));
	bad.forEach(b => console.log(b));
	console.log(bad.length ? `${bad.length} finding(s)` : 'clean');
	process.exit(bad.length ? 1 : 0);
}
