'use strict';
/* A small DOM for the browser modules' tests: elements, text nodes,
   attributes, classList, events and E() as LuCI defines it. E() refuses
   a bare string as children (LuCI would set it as markup): pages must
   pass text inside an array. */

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
	replaceChild(n, old) {
		const i = this.childNodes.indexOf(old);
		if (i < 0) throw new Error('not a child');
		if (n.parentNode) n.parentNode.removeChild(n);
		this.childNodes[i] = n;
		n.parentNode = this;
		old.parentNode = null;
		return old;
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
		this.scrollTop = 0;
		this.clientHeight = 600;
	}
	setAttribute(k, v) {
		this.attributes.set(k, String(v));
		if (k === 'value') this.value = String(v);
		if (k === 'checked') this.checked = true;
	}
	getAttribute(k) { return this.attributes.has(k) ? this.attributes.get(k) : null; }
	hasAttribute(k) { return this.attributes.has(k); }
	removeAttribute(k) { this.attributes.delete(k); }
	addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); }
	dispatch(ev, extra) { (this.listeners[ev] || []).forEach(fn => fn(Object.assign({ type: ev, target: this, preventDefault() {} }, extra))); }
	focus() { document.activeElement = this; }
	setSelectionRange(a, b) { this.selectionStart = a; this.selectionEnd = b; }
	click() { if (!this.disabled) this.dispatch('click'); }
	getBoundingClientRect() { return { left: 0, top: 0, width: 600, height: 160 }; }
	all() { const out = []; (function rec(n) { n.children.forEach(c => { out.push(c); rec(c); }); })(this); return out; }
	/* '.class', 'tag', 'tag.class', '[attr=value]' only */
	matches(sel) {
		if (sel.includes(',')) return sel.split(',').some(x => this.matches(x.trim()));
		const m = /^([a-z0-9]*)(?:\.([\w-]+))?(?:\[([\w-]+)(?:="([^"]*)")?\])?$/i.exec(sel);
		if (!m) throw new Error('selector not supported by the stub: ' + sel);
		if (m[1] && this.tagName !== m[1].toUpperCase()) return false;
		if (m[2] && !this.classList.contains(m[2])) return false;
		if (m[3] && (!this.hasAttribute(m[3]) || (m[4] !== undefined && this.getAttribute(m[3]) !== m[4]))) return false;
		return true;
	}
	querySelectorAll(sel) { return this.all().filter(e => e.matches(sel)); }
	querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
}

/* as LuCI's dom.append(): items of the array are nodes or text; an array
   inside it is not walked but becomes the text of String(array) */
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

function install() {
	const store = new Map();
	const html = new Element('html');
	global.Node = Node;
	global.document = {
		documentElement: html,
		createElement: t => new Element(t),
		createElementNS: (ns, t) => new Element(t, ns),
		createTextNode: t => new Text(t),
		createDocumentFragment: () => new Fragment(),
		hidden: false
	};
	global.window = global.window || {};
	Object.assign(global.window, {
		localStorage: { getItem: k => store.has(k) ? store.get(k) : null, setItem: (k, v) => store.set(k, String(v)), removeItem: k => store.delete(k) },
		matchMedia: () => ({ matches: false }),
		listeners: {},
		addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); },
		confirm: () => true,
		location: { reload() {} }
	});
	global.location = { hash: '' };
	global.E = E;
	return { html, store };
}

const fdom = {
	create: E,
	content(node, kids) { while (node.firstChild) node.removeChild(node.firstChild); flat(kids, []).forEach(n => node.appendChild(n)); return node; },
	append(node, kids) { flat(kids, []).forEach(n => node.appendChild(n)); return node; }
};

module.exports = { install, E, Element, Text, Fragment, fdom };
