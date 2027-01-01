#!/usr/bin/env node
'use strict';
/* Translation templates: po/templates/<catalogue>.pot of every package,
   from _('...'), _('...', 'context') and N_(n, '...', '...') in its
   htdocs/ JavaScript and ucode, its menu titles and its ACL group
   descriptions. File-only "#:" locations, entries sorted, as upstream's
   dev/i18n/update.sh writes them.
     node dev/i18n/update.js            write the templates
     node dev/i18n/update.js --check    fail if a template is out of date */
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '../..');

function packages() {
	return fs.readdirSync(ROOT, { withFileTypes: true })
		.filter(e => e.isDirectory() && fs.existsSync(path.join(ROOT, e.name, 'Makefile')))
		.map(e => e.name).sort();
}

/* the catalogue of a package: luci-app-vantage-x -> vantage-x */
function catalogue(pkg) {
	if (pkg === 'vantage-addons-common') return 'vantage-addons';
	return pkg.replace(/^luci-(app|lib|mod)-/, '');
}

function walk(dir, out) {
	if (!fs.existsSync(dir)) return out;
	for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
		const p = path.join(dir, e.name);
		if (e.isDirectory()) walk(p, out);
		else out.push(p);
	}
	return out;
}

/* a JavaScript/ucode string literal at s[i] (quote ' or ") -> [ value, end ] */
function literal(s, i) {
	const q = s[i];
	if (q !== '\'' && q !== '"') return null;
	let v = '', j = i + 1;
	for (; j < s.length && s[j] !== q; j++) {
		if (s[j] === '\n') return null;
		if (s[j] === '\\') {
			const c = s[++j];
			const u = c === 'u' && /^[0-9a-f]{4}/i.exec(s.slice(j + 1, j + 5));
			if (u) {
				v += String.fromCharCode(parseInt(u[0], 16));
				j += 4;
			}
			else v += c === 'n' ? '\n' : c === 't' ? '\t' : c;
		}
		else v += s[j];
	}
	return j < s.length ? [ v, j + 1 ] : null;
}

function skipWs(s, i) {
	while (i < s.length && /\s/.test(s[i])) i++;
	return i;
}

function scanCode(src, add) {
	const re = /(?<![\w.$])(N?_)\(/g;
	let m;
	while ((m = re.exec(src))) {
		let i = skipWs(src, m.index + m[0].length);
		if (m[1] === 'N_') {
			/* N_(n, 'one', 'many'[, 'ctx']): skip the count */
			let depth = 0;
			for (; i < src.length; i++) {
				if (src[i] === '(') depth++;
				else if (src[i] === ')') depth--;
				else if (src[i] === ',' && depth === 0) break;
			}
			i = skipWs(src, i + 1);
			const one = literal(src, i);
			if (!one) continue;
			i = skipWs(src, one[1]);
			if (src[i] !== ',') continue;
			const many = literal(src, skipWs(src, i + 1));
			if (!many) continue;
			i = skipWs(src, many[1]);
			let ctx = null;
			if (src[i] === ',') { const c = literal(src, skipWs(src, i + 1)); if (c) ctx = c[0]; }
			add(one[0], many[0], ctx);
			continue;
		}
		const a = literal(src, i);
		if (!a) continue;
		i = skipWs(src, a[1]);
		let ctx = null;
		if (src[i] === ',') { const c = literal(src, skipWs(src, i + 1)); if (c) ctx = c[0]; }
		add(a[0], null, ctx);
	}
}

function po(s) {
	return '"' + s.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n').replace(/\t/g, '\\t') + '"';
}

function template(pkg) {
	const dir = path.join(ROOT, pkg), entries = new Map();
	const add = (file) => (id, plural, ctx) => {
		if (!id) return;
		const key = (ctx || '') + '\u0004' + id;
		const e = entries.get(key) || { id, plural, ctx, files: new Set() };
		e.files.add(path.relative(ROOT, file));
		entries.set(key, e);
	};
	for (const f of walk(path.join(dir, 'htdocs'), []).concat(walk(path.join(dir, 'root'), [])).sort()) {
		if (/\.(js|uc)$/.test(f) || /\/usr\/libexec\//.test(f) && !/\.(json|css)$/.test(f))
			scanCode(fs.readFileSync(f, 'utf8'), add(f));
		if (/\/menu\.d\/.*\.json$/.test(f))
			for (const e of Object.values(JSON.parse(fs.readFileSync(f, 'utf8')))) if (e.title) add(f)(e.title);
		if (/\/acl\.d\/.*\.json$/.test(f))
			for (const e of Object.values(JSON.parse(fs.readFileSync(f, 'utf8')))) if (e.description) add(f)(e.description);
	}
	let out = 'msgid ""\nmsgstr "Content-Type: text/plain; charset=UTF-8"\n';
	const sorted = [ ...entries.values() ].sort((a, b) => a.id < b.id ? -1 : a.id > b.id ? 1 : (a.ctx || '') < (b.ctx || '') ? -1 : 1);
	for (const e of sorted) {
		out += '\n';
		for (const f of [ ...e.files ].sort()) out += '#: ' + f + '\n';
		if (e.ctx) out += 'msgctxt ' + po(e.ctx) + '\n';
		out += 'msgid ' + po(e.id) + '\n';
		if (e.plural) out += 'msgid_plural ' + po(e.plural) + '\nmsgstr[0] ""\nmsgstr[1] ""\n';
		else out += 'msgstr ""\n';
	}
	return entries.size ? out : null;
}

function run(check) {
	const stale = [];
	for (const pkg of packages()) {
		const t = template(pkg);
		const file = path.join(ROOT, pkg, 'po', 'templates', catalogue(pkg) + '.pot');
		const cur = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : null;
		if (t === cur) continue;
		if (check) { stale.push(path.relative(ROOT, file)); continue; }
		if (t == null) { fs.unlinkSync(file); continue; }
		fs.mkdirSync(path.dirname(file), { recursive: true });
		fs.writeFileSync(file, t);
		console.log('wrote ' + path.relative(ROOT, file));
	}
	return stale;
}

module.exports = { run, template, scanCode, catalogue };

if (require.main === module) {
	const stale = run(process.argv.includes('--check'));
	if (stale.length) {
		console.error('out of date (run node dev/i18n/update.js): ' + stale.join(', '));
		process.exit(1);
	}
}
