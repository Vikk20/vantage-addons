'use strict';
/* Test loader for SQM browser view: delegates to tests/luci-stub.js when
   present (after merge into main branch), otherwise supplies a compatible
   DOM + LuCI + common-module stub so tests/sqm runs standalone too. */
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '../..');
const SHARED_STUB = path.join(ROOT, 'tests/luci-stub.js');

if (fs.existsSync(SHARED_STUB) && fs.existsSync(path.join(ROOT, 'vantage-addons-common/htdocs/luci-static/resources/vantage/addons/kit.js'))) {
	const base = require(SHARED_STUB);
	const origLoad = base.load;
	const ui = { menu: { load: () => Promise.resolve(null) } };
	const shared = {
		ui,
		'vantage.addons.acl': origLoad('vantage.addons.acl'),
		'vantage.addons.kit': origLoad('vantage.addons.kit'),
		'vantage.addons.chart': origLoad('vantage.addons.chart')
	};
	function load(name, stubs) {
		if (!stubs && name in shared) return shared[name];
		return origLoad(name, Object.assign({}, shared, stubs || {}));
	}
	module.exports = Object.assign({}, base, { load, ui });
} else {
	/* Standalone minimal DOM & LuCI stub */
	class Node {
		constructor() { this.parentNode = null; this.childNodes = []; }
		get firstChild() { return this.childNodes[0] || null; }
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
			this.value = '';
			this.checked = false;
			this.disabled = false;
		}
		setAttribute(k, v) { this.attributes.set(k, String(v)); if (k === 'value') this.value = String(v); }
		getAttribute(k) { return this.attributes.has(k) ? this.attributes.get(k) : null; }
		hasAttribute(k) { return this.attributes.has(k); }
		removeAttribute(k) { this.attributes.delete(k); }
		addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); }
		dispatch(ev, extra) { (this.listeners[ev] || []).forEach(fn => fn(Object.assign({ type: ev, target: this, preventDefault() {} }, extra))); }
		click() { if (!this.disabled) this.dispatch('click'); }
		all() { const out = []; (function rec(n) { n.children.forEach(c => { out.push(c); rec(c); }); })(this); return out; }
		matches(sel) {
			const m = /^([a-z0-9]*)(?:\.([\w-]+))?(?:\[([\w-]+)(?:="([^"]*)")?\])?$/i.exec(sel);
			if (!m) throw new Error('unsupported selector: ' + sel);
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
		if (typeof kids === 'string') throw new Error('E(): bare string children forbidden');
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
		createDocumentFragment: () => new Fragment(),
		adoptedStyleSheets: []
	};
	global.window = {
		localStorage: { getItem: k => store.has(k) ? store.get(k) : null, setItem: (k, v) => store.set(k, String(v)), removeItem: k => store.delete(k) },
		matchMedia: () => ({ matches: false })
	};
	global.E = E;
	global.fetch = () => Promise.resolve({ ok: true, text: () => Promise.resolve('') });
	global._ = (s) => s;
	if (!String.prototype.format)
		Object.defineProperty(String.prototype, 'format', {
			value: function() {
				let i = 0; const args = arguments;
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
	const dom = {
		create: E,
		content(node, kids) { while (node.firstChild) node.removeChild(node.firstChild); flat(kids, []).forEach(n => node.appendChild(n)); return node; }
	};
	const rpc = {
		answers: {}, calls: [],
		declare(o) {
			return function() {
				const args = Array.prototype.slice.call(arguments);
				rpc.calls.push({ object: o.object, method: o.method, args });
				const a = rpc.answers[o.object + ' ' + o.method];
				const v = typeof a === 'function' ? a.apply(null, args) : a;
				return Promise.resolve(v === undefined ? null : v);
			};
		}
	};
	const poll = { added: [], add(fn, s) { poll.added.push({ fn, s }); } };
	const view = { extend: (p) => Object.create(p) };
	const ui = { menu: { load: () => Promise.resolve(null) } };
	global.L = {
		url: (p) => '/cgi-bin/luci/' + p,
		resource: (p) => '/luci-static/resources/' + p,
		env: { resource_version: 'test' },
		resolveDefault: (p, d) => Promise.resolve(p).catch(() => d)
	};
	const kit = {
		DASH: '—',
		css: () => Promise.resolve(),
		applyPrivate: (el) => { if (store.get('vantage.private.v1') === '1') el.classList.add('vx-private'); },
		pollSeconds: (s) => html.getAttribute('data-vt-power') === 'low' ? Math.max(s, 30) : s,
		bits: (b) => b == null ? '—' : b + ' bit/s',
		bytes: (b) => b == null ? '—' : b + ' B',
		count: (n) => String(n),
		ago: (u) => u + ' s',
		clock: (u) => String(u),
		kv: (l, v) => [ E('dt', {}, [ l ]), E('dd', {}, [ v == null ? '—' : v ]) ],
		card: (title, body) => E('section', { 'class': 'vx-card' }, [ title ? E('h3', { 'class': 'vx-card-title' }, [ title ]) : '' ].concat(body)),
		banner: (kind, text) => E('div', { 'class': 'vx-banner vx-banner-' + kind }, [ text ]),
		empty: (text) => E('p', { 'class': 'vx-empty' }, [ text ])
	};
	const chart = {
		render: (o) => E('div', { 'class': 'vx-chart', 'aria-label': o.label || '' }, [ String((o.t || []).length) + ' pts' ])
	};
	const acl = {
		acls: null,
		load() { return Promise.resolve(this); },
		use(a) { this.acls = a || {}; return this; },
		can(obj, m) {
			const u = this.acls && this.acls.ubus;
			if (!u) return false;
			return (Array.isArray(u[obj]) && (u[obj].includes(m) || u[obj].includes('*'))) ||
				(Array.isArray(u['*']) && u['*'].includes('*'));
		}
	};
	function load(name, stubs) {
		const builtin = { view, rpc, poll, dom, ui, 'vantage.addons.kit': kit, 'vantage.addons.chart': chart, 'vantage.addons.acl': acl };
		if (stubs && name in stubs) return stubs[name];
		if (name in builtin) return builtin[name];
		const f = path.join(ROOT, 'luci-app-vantage-sqm/htdocs/luci-static/resources', name.replace(/\./g, '/') + '.js');
		const src = fs.readFileSync(f, 'utf8');
		const params = [], values = [];
		for (const m of src.matchAll(/^'require ([\w.-]+)(?: as (\w+))?';$/gm)) {
			params.push(m[2] || m[1]);
			values.push(load(m[1], stubs));
		}
		return new Function(...params, src)(...values);
	}
	function flush() { return new Promise((r) => setImmediate(r)); }
	module.exports = { load, rpc, poll, ui, DOM: { html, store }, flush };
}
