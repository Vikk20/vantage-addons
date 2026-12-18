'use strict';
/* Loads a package's LuCI modules (htdocs/luci-static/resources/<name>.js)
   in Node the way LuCI does: the file is the body of a function whose
   parameters are its 'require X [as Y]' names. baseclass.extend() and
   view.extend() return the object itself. rpc.declare() returns a
   function answering from `rpc.answers[object + ' ' + method]`. */
const fs = require('fs');
const path = require('path');
const { install, fdom } = require('./dom-stub');
const { ROOT, packages } = require('./helpers');

const DOM = install();
/* the stylesheet fetch of kit.css(): an empty sheet */
global.fetch = () => Promise.resolve({ ok: true, text: () => Promise.resolve('') });

global._ = (s) => s;
global.N_ = (n, one, many) => n === 1 ? one : many;
if (!String.prototype.format)
	Object.defineProperty(String.prototype, 'format', {
		value: function() {
			let i = 0;
			const args = arguments;
			return this.replace(/%(%|s|d|\.?\d*f)/g, (m, k) => {
				if (k === '%') return '%';
				const v = args[i++];
				if (k === 's') return String(v);
				if (k === 'd') return String(Math.trunc(+v));
				const p = /\.(\d+)f/.exec(k);
				return (+v).toFixed(p ? +p[1] : 6);
			});
		}
	});

const rpc = {
	answers: {},
	calls: [],
	declared: [],
	declare(o) {
		rpc.declared.push(o);
		return function() {
			const args = Array.prototype.slice.call(arguments);
			rpc.calls.push({ object: o.object, method: o.method, args });
			const a = rpc.answers[o.object + ' ' + o.method];
			const v = typeof a === 'function' ? a.apply(null, args) : a;
			return v instanceof Error ? Promise.reject(v) : Promise.resolve(v === undefined ? null : v);
		};
	}
};

const poll = { added: [], add(fn, s) { poll.added.push({ fn, s }); } };
const baseclass = { extend: (proto) => Object.create(proto) };
const view = { extend: (proto) => Object.create(proto) };
const required = {};

global.L = {
	url: (p) => '/cgi-bin/luci/' + p,
	resource: (p) => '/luci-static/resources/' + p,
	env: { resource_version: 'test' },
	resolveDefault: (p, d) => Promise.resolve(p).catch(() => d),
	require: (name) => required[name] ? Promise.resolve(required[name]) : Promise.reject(new Error('no module ' + name))
};

/* the dashboard's vantage.fmt, as far as our modules use it */
const fmt = {
	DASH: '—',
	bytes: (b) => b == null ? '—' : b + ' B',
	bits: (b) => b == null ? '—' : b + ' bit/s',
	dbm: (v) => v == null ? '—' : (v < 0 ? '−' + Math.abs(v) : String(v)) + ' dBm',
	pct: (p) => p == null ? '—' : p + ' %',
	duration: (s) => s + ' s',
	count: (n) => String(n),
	mac: (m) => String(m).toUpperCase(),
	ago: (ms) => Math.round(ms / 1000) + ' s ago'
};

/* the dashboard's vantage.kit: its avatar */
const vkit = {
	icon: (name) => E('svg', { 'class': 'vt-ico', 'data-icon': name || 'device' }, []),
	avatar: (c, small) => E('span', { 'class': 'vt-av' + (small ? ' vt-av-sm' : '') }, [ vkit.icon(c && c.icon) ])
};

function file(name) {
	for (const p of packages()) {
		const f = path.join(ROOT, p, 'htdocs/luci-static/resources', name.replace(/\./g, '/') + '.js');
		if (fs.existsSync(f)) return f;
	}
	throw new Error('module not found: ' + name);
}

const cache = new Map();
function load(name, stubs) {
	const builtin = { baseclass, view, rpc, poll, dom: fdom, ui: {}, 'vantage.fmt': fmt, 'vantage.kit': vkit };
	if (stubs && name in stubs) return stubs[name];
	if (name in builtin) return builtin[name];
	if (!stubs && cache.has(name)) return cache.get(name);
	const src = fs.readFileSync(file(name), 'utf8');
	const params = [], values = [];
	for (const m of src.matchAll(/^'require ([\w.-]+)(?: as (\w+))?';$/gm)) {
		params.push(m[2] || m[1]);
		values.push(load(m[1], stubs));
	}
	const mod = new Function(...params, src)(...values);
	if (!stubs) cache.set(name, mod);
	required[name] = mod;
	return mod;
}

function flush() { return new Promise((r) => setImmediate(r)); }

module.exports = { load, file, rpc, poll, fmt, DOM, required, flush };
