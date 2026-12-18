'use strict';
/* Loads LuCI browser modules for linkpool tests. Uses the repository's
   tests/luci-stub.js when present (merged tree), and falls back to the
   shared scaffolding in ../vantage-addons when run inside an isolated worktree. */

const fs = require('fs');
const path = require('path');

const WORKTREE_ROOT = path.resolve(__dirname, '../..');
const COMMON_ROOT = fs.existsSync(path.join(WORKTREE_ROOT, 'tests/luci-stub.js'))
	? WORKTREE_ROOT
	: path.resolve(WORKTREE_ROOT, '../vantage-addons');

if (fs.existsSync(path.join(WORKTREE_ROOT, 'tests/luci-stub.js')) &&
	fs.existsSync(path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool'))) {
	module.exports = require('../luci-stub');
} else {
	const { install, fdom } = require(path.join(COMMON_ROOT, 'tests/dom-stub'));
	const DOM = install();
	global.fetch = () => Promise.resolve({ ok: true, text: () => Promise.resolve('') });
	global._ = (s) => s;
	global.N_ = (n, one, many) => n === 1 ? one : many;
	if (!String.prototype.format) {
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
	}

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
	const ui = { notifications: [], addNotification(t, body, cls) { ui.notifications.push({ t, body, cls }); } };

	global.L = {
		url: (p) => '/cgi-bin/luci/' + p,
		resource: (p) => '/luci-static/resources/' + p,
		env: { resource_version: 'test' },
		resolveDefault: (p, d) => Promise.resolve(p).catch(() => d),
		require: (name) => required[name] ? Promise.resolve(required[name]) : Promise.reject(new Error('no module ' + name))
	};

	const fmt = {
		DASH: '—',
		bytes: (b) => b == null ? '—' : b + ' B',
		bits: (b) => b == null ? '—' : b + ' bit/s',
		dbm: (v) => v == null ? '—' : (v < 0 ? '−' + Math.abs(v) : String(v)) + ' dBm',
		pct: (p) => p == null ? '—' : p + ' %',
		duration: (s) => s + ' s',
		count: (n) => String(n),
		mac: (m) => String(m).toUpperCase(),
		ago: (ms) => Math.round(ms / 1000) + ' s ago',
		rateParts: (d, u) => ({ dn: String(d), up: String(u), unit: 'bit/s' })
	};

	function resolveModuleFile(name) {
		const rel = path.join('htdocs/luci-static/resources', name.replace(/\./g, '/') + '.js');
		const candidates = [
			path.join(WORKTREE_ROOT, 'luci-app-vantage-linkpool', rel),
			path.join(COMMON_ROOT, 'vantage-addons-common', rel)
		];
		for (const f of candidates) {
			if (fs.existsSync(f)) return f;
		}
		throw new Error('module not found: ' + name);
	}

	const cache = new Map();
	function load(name, stubs) {
		const builtin = { baseclass, view, rpc, poll, dom: fdom, ui, 'vantage.fmt': fmt };
		if (stubs && name in stubs) return stubs[name];
		if (name in builtin) return builtin[name];
		if (!stubs && cache.has(name)) return cache.get(name);
		const src = fs.readFileSync(resolveModuleFile(name), 'utf8');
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
	module.exports = { load, file: resolveModuleFile, rpc, poll, fmt, DOM, required, flush, ui };
}
