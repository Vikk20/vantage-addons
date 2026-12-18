'use strict';
/* Test loader for tests/perf/: delegates to tests/luci-stub.js when present
   (after merge with vantage-addons-common), otherwise provides a local
   DOM/LuCI stub with matching semantics so tests/perf/ runs standalone. */
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '../..');
const SHARED = path.join(__dirname, '../luci-stub.js');

if (fs.existsSync(SHARED)) {
	module.exports = require(SHARED);
}
else {
	class Node {
		constructor() { this.parentNode = null; this.childNodes = []; }
		get firstChild() { return this.childNodes[0] || null; }
		get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
		get children() { return this.childNodes.filter(n => n instanceof Element); }
		appendChild(n) {
			if (n instanceof Fragment) { n.childNodes.slice().forEach(c => this.appendChild(c)); return n; }
			if (n.parentNode) n.parentNode.removeChild(n);
			n.parentNode = this;
			this.childNodes.push(n);
			return n;
		}
		removeChild(n) {
			const i = this.childNodes.indexOf(n);
			if (i < 0) throw new Error('not a child');
			this.childNodes.splice(i, 1);
			n.parentNode = null;
			return n;
		}
		get textContent() { return this.childNodes.map(c => c.textContent).join(''); }
	}
	class Text extends Node {
		constructor(t) { super(); this.data = String(t); }
		get textContent() { return this.data; }
	}
	class Fragment extends Node {}
	class ClassList {
		constructor(el) { this.el = el; }
		list() { return (this.el.getAttribute('class') || '').split(/\s+/).filter(Boolean); }
		contains(c) { return this.list().includes(c); }
		add(...cs) { const l = this.list(); cs.forEach(c => { if (!l.includes(c)) l.push(c); }); this.el.setAttribute('class', l.join(' ')); }
		remove(...cs) { this.el.setAttribute('class', this.list().filter(c => !cs.includes(c)).join(' ')); }
		toggle(c, on) { if (on === undefined) on = !this.contains(c); on ? this.add(c) : this.remove(c); return on; }
	}
	class Element extends Node {
		constructor(tag, ns) {
			super();
			this.tagName = String(tag).toUpperCase();
			this.namespaceURI = ns || null;
			this.attributes = new Map();
			this.listeners = {};
			this.style = {};
			this.classList = new ClassList(this);
			this.disabled = false;
		}
		setAttribute(k, v) { this.attributes.set(k, String(v)); }
		getAttribute(k) { return this.attributes.has(k) ? this.attributes.get(k) : null; }
		hasAttribute(k) { return this.attributes.has(k); }
		removeAttribute(k) { this.attributes.delete(k); }
		addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); }
		dispatch(ev, extra) { (this.listeners[ev] || []).forEach(fn => fn(Object.assign({ type: ev, target: this, preventDefault() {} }, extra))); }
		click() { if (!this.disabled) this.dispatch('click'); }
		getBoundingClientRect() { return { left: 0, top: 0, width: 600, height: 160 }; }
		all() { const out = []; (function rec(n) { n.children.forEach(c => { out.push(c); rec(c); }); })(this); return out; }
		matches(sel) {
			const m = /^([a-z0-9]*)(?:\.([\w-]+))?(?:\[([\w-]+)(?:="([^"]*)")?\])?$/i.exec(sel);
			if (!m) throw new Error('selector not supported: ' + sel);
			if (m[1] && this.tagName !== m[1].toUpperCase()) return false;
			if (m[2] && !this.classList.contains(m[2])) return false;
			if (m[3] && (!this.hasAttribute(m[3]) || (m[4] !== undefined && this.getAttribute(m[3]) !== m[4]))) return false;
			return true;
		}
		querySelectorAll(sel) { return this.all().filter(e => e.matches(sel)); }
		querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
	}
	function flat(kids, out) {
		(Array.isArray(kids) ? kids : [ kids ]).forEach(k => {
			if (k == null) return;
			out.push(k instanceof Node ? k : new Text(String(k)));
		});
		return out;
	}
	function E(tag, attrs, kids) {
		if (Array.isArray(tag)) { const f = new Fragment(); flat(tag, []).forEach(n => f.appendChild(n)); return f; }
		if (attrs instanceof Node || Array.isArray(attrs) || typeof attrs === 'string') { kids = attrs; attrs = null; }
		const el = new Element(tag);
		for (const k in attrs || {}) {
			const v = attrs[k];
			if (v == null) continue;
			if (typeof v === 'function') el.addEventListener(k, v);
			else el.setAttribute(k, typeof v === 'object' ? JSON.stringify(v) : v);
		}
		if (typeof kids === 'string') throw new Error('E(): a bare string as children is markup in LuCI; wrap it in an array');
		flat(kids == null ? [] : kids, []).forEach(n => el.appendChild(n));
		return el;
	}
	const store = new Map();
	const html = new Element('html');
	global.Node = Node;
	global.document = {
		documentElement: html,
		createElement: t => new Element(t),
		createElementNS: (ns, t) => new Element(t, ns),
		createTextNode: t => new Text(t),
		createDocumentFragment: () => new Fragment()
	};
	global.window = {
		localStorage: { getItem: k => store.has(k) ? store.get(k) : null, setItem: (k, v) => store.set(k, String(v)), removeItem: k => store.delete(k) },
		matchMedia: () => ({ matches: false })
	};
	global.location = { hash: '' };
	global.E = E;
	global.fetch = () => Promise.resolve({ ok: true, text: () => Promise.resolve('') });
	global._ = (s) => s;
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
	global.L = {
		url: (p) => '/cgi-bin/luci/' + p,
		resource: (p) => '/luci-static/resources/' + p,
		env: { resource_version: 'test' },
		resolveDefault: (p, d) => Promise.resolve(p).catch(() => d)
	};

	const kitShim = {
		DASH: '—',
		css: () => Promise.resolve(),
		applyPrivate: (el) => {
			if (el && el.classList) el.classList.toggle('vx-private', global.window.localStorage.getItem('vantage.private.v1') === '1');
		},
		pollSeconds: (s) => (html.getAttribute('data-vt-power') === 'low' ? Math.max(s, 30) : s),
		clock: (unix) => {
			if (unix == null || !isFinite(+unix)) return '—';
			const d = new Date(unix * 1000);
			const p = n => (n < 10 ? '0' : '') + n;
			return p(d.getHours()) + ':' + p(d.getMinutes());
		},
		duration: (s) => s + ' s',
		kv: (l, v) => [ E('dt', {}, [ l ]), E('dd', {}, [ v == null ? '—' : v ]) ],
		card: (t, b, cls) => E('section', { 'class': 'vx-card' + (cls ? ' ' + cls : '') }, [ t ? E('h3', { 'class': 'vx-card-title' }, [ t ]) : '' ].concat(b)),
		banner: (k, t) => E('div', { 'class': 'vx-banner vx-banner-' + (k || 'info'), 'role': k === 'err' ? 'alert' : 'status' }, [ t ]),
		empty: (t) => E('p', { 'class': 'vx-empty' }, [ t ])
	};
	const aclShim = {
		acls: null,
		load: () => {
			if (aclShim.acls) return Promise.resolve(aclShim);
			const fn = rpc.declare({ object: 'session', method: 'access' });
			return fn().then(a => { aclShim.acls = a || {}; return aclShim; });
		},
		use: (a) => { aclShim.acls = a || {}; return aclShim; },
		can: (obj, m) => {
			const u = aclShim.acls && aclShim.acls.ubus;
			if (!u) return false;
			const has = (l) => Array.isArray(l) && (l.includes(m) || l.includes('*'));
			return has(u[obj]) || has(u['*']);
		}
	};

	const cache = new Map();
	function findFile(name) {
		const f = path.join(ROOT, 'luci-app-vantage-perf/htdocs/luci-static/resources', name.replace(/\./g, '/') + '.js');
		if (fs.existsSync(f)) return f;
		throw new Error('module not found: ' + name);
	}
	function load(name) {
		const builtin = { baseclass, view, rpc, poll, 'vantage.addons.kit': kitShim, 'vantage.addons.acl': aclShim };
		if (name in builtin) return builtin[name];
		if (cache.has(name)) return cache.get(name);
		const src = fs.readFileSync(findFile(name), 'utf8');
		const params = [], values = [];
		for (const m of src.matchAll(/^'require ([\w.-]+)(?: as (\w+))?';$/gm)) {
			params.push(m[2] || m[1]);
			values.push(load(m[1]));
		}
		const mod = new Function(...params, src)(...values);
		cache.set(name, mod);
		return mod;
	}
	module.exports = { load, rpc, poll, DOM: { html, store }, flush: () => new Promise(r => setImmediate(r)) };
}
