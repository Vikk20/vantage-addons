'use strict';
'require baseclass';
'require vantage.fmt as fmt';

/* Shared helpers of the Vantage add-on pages: formatting as the dashboard
   formats (its own vantage.fmt), device names with their source tag and a
   link to the device page, Hide details for screenshots, Low-power router.
   No visible words of its own: callers pass translated strings in. */

var PRIVATE_KEY = 'vantage.private.v1';   /* the dashboard's key (#286) */
var LOW_POLL_S = 30;
var HOLD_MS = 10000;
var cssPromise = null;
var held = null, heldAt = 0;

function root() {
	return typeof document !== 'undefined' ? document.documentElement : null;
}

/* ubus serialises an empty table as [] and an empty reply as 0 */
function record(v) { return v != null && typeof v === 'object' && !Array.isArray(v); }
function table(v) { return record(v) ? v : (Array.isArray(v) && !v.length) || v === 0 || v === undefined ? {} : null; }

function lowPower() {
	var r = root();
	return !!(r && r.getAttribute && r.getAttribute('data-vt-power') === 'low');
}

function reducedMotion() {
	return !!(typeof window !== 'undefined' && window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
}

function inside(slot, n) {
	for (; n; n = n.parentNode)
		if (n === slot) return true;
	return false;
}

function nameOf(n) { return n.getAttribute('data-key') || n.getAttribute('aria-label'); }

function list(slot, sel) { return Array.prototype.slice.call(slot.querySelectorAll(sel)); }

function readPrivate() {
	try { return window.localStorage.getItem(PRIVATE_KEY) === '1'; } catch (e) { return false; }
}

/* the parameters after '#' (a=1&b=2): LuCI caches views by path, so pages
   take their arguments from the hash */
function hashParams(hash) {
	var out = {}, h = String(hash != null ? hash : (typeof location !== 'undefined' ? location.hash : '') || '');
	if (h.charAt(0) === '#') h = h.substring(1);
	h.split('&').forEach(function(p) {
		var i = p.indexOf('=');
		if (i <= 0) return;
		try { out[decodeURIComponent(p.substring(0, i))] = decodeURIComponent(p.substring(i + 1)); } catch (e) {}
	});
	return out;
}

function normMac(m) {
	var s = String(m == null ? '' : m).toLowerCase();
	return /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/.test(s) ? s : null;
}

return baseclass.extend({
	fmt: fmt,
	DASH: fmt.DASH,
	PRIVATE_KEY: PRIVATE_KEY,
	record: record,
	table: table,
	normMac: normMac,
	hashParams: hashParams,
	lowPower: lowPower,
	reducedMotion: reducedMotion,
	readPrivate: readPrivate,

	/* number formats: the dashboard's */
	bytes: function(b) { return fmt.bytes(b); },
	bits: function(bps) { return fmt.bits(bps); },
	dbm: function(v) { return fmt.dbm(v); },
	pct: function(p, digits) { return fmt.pct(p, digits); },
	duration: function(s) { return fmt.duration(s); },
	count: function(n) { return fmt.count(n); },
	mac: function(m) { return fmt.mac(m); },
	/* UNIX seconds -> "how long ago", from the browser's clock */
	ago: function(unix, nowMs) {
		if (unix == null || !isFinite(+unix)) return fmt.DASH;
		return fmt.ago(Math.max(0, (nowMs != null ? nowMs : Date.now()) - unix * 1000));
	},
	/* the time, with the date in front when it is not today's */
	when: function(unix, nowMs) {
		if (unix == null || !isFinite(+unix)) return fmt.DASH;
		var d = new Date(unix * 1000), n = new Date(nowMs != null ? nowMs : Date.now());
		var day = d.toDateString() === n.toDateString() ? '' : d.toLocaleDateString([], { day: 'numeric', month: 'short' }) + ' ';
		return day + this.clock(unix);
	},
	clock: function(unix) {
		if (unix == null || !isFinite(+unix)) return fmt.DASH;
		return new Date(unix * 1000).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
	},

	/* polling: the page's own every, or 30 s on a Low-power router */
	pollSeconds: function(s) { return lowPower() ? Math.max(s, LOW_POLL_S) : s; },

	/* A list of `slot` has the focus, so it may be open and a redraw would
	   close it: a poll leaves the drawing out, for 10 s at most. */
	heldOpen: function(slot) {
		var a = document.activeElement;
		if (!a || a.tagName !== 'SELECT' || !inside(slot, a)) {
			held = null;
			return false;
		}
		if (held !== a) {
			held = a;
			heldAt = Date.now();
		}
		return Date.now() - heldAt < HOLD_MS;
	},

	/* draw() rebuilds what is in `slot`. What has the focus (found again by
	   its aria-label or data-key) keeps it, a text field its text and
	   cursor too, and wide tables and long lists stay scrolled where they
	   were. A list does not get the focus back: heldOpen would take it for
	   an open one. */
	redraw: function(slot, draw) {
		var a = document.activeElement, sel = '.vx-table-wrap, .vx-lp-pick-list';
		var name = a && a !== slot && a.tagName !== 'SELECT' && inside(slot, a) ? nameOf(a) : null;
		var text = name && a.tagName === 'INPUT' && /^(text|search)$/.test(a.getAttribute('type') || 'text');
		var from = text ? a.selectionStart : null, to = text ? a.selectionEnd : null;
		var at = list(slot, sel).map(function(w) { return [ w.scrollLeft, w.scrollTop ]; });
		draw();
		list(slot, sel).forEach(function(w, i) {
			if (at[i] && at[i][0]) w.scrollLeft = at[i][0];
			if (at[i] && at[i][1]) w.scrollTop = at[i][1];
		});
		if (!name) return;
		var next = list(slot, a.tagName.toLowerCase()).filter(function(n) { return nameOf(n) === name; })[0];
		if (!next || next.disabled || document.activeElement === next) return;
		if (text) next.value = a.value;
		next.focus({ preventScroll: true });
		if (text) try { next.setSelectionRange(from, to); } catch (e) {}
	},

	deviceUrl: function(mac) {
		return L.url('admin/status/vantage_device') + '#mac=' + encodeURIComponent(mac);
	},
	drawerUrl: function(mac) {
		return L.url('admin/dashboard') + '#client=' + encodeURIComponent(mac);
	},

	/* a value Hide details for screenshots covers */
	sens: function(v) {
		return E('span', { 'class': 'vx-sens' }, [ v == null ? '' : String(v) ]);
	},

	/* the page's root: covered as the dashboard covers it, while the
	   dashboard's switch is on in this browser */
	applyPrivate: function(el, on) {
		if (!el || !el.classList) return;
		el.classList.add('vt-app');
		el.classList.toggle('vx-private', on == null ? readPrivate() : !!on);
	},

	/* "Private address 53:0a" and the like: the daemon's words for names
	   it made itself, put in the browser's language. labels: { private:
	   '%s', vendor: '%s %s', router: '...' } (translated by the caller) */
	displayName: function(d, labels) {
		if (!d) return fmt.DASH;
		var tail = d.mac && d.mac.length === 17 ? d.mac.substring(12) : '';
		if (d.src === 'router' && labels && labels.router) return labels.router;
		if (d.src === 'private' && labels && labels.private) return labels.private.format(tail);
		return d.name != null && d.name !== '' ? String(d.name) : fmt.DASH;
	},

	/* the name's source as Vantage tags it; labels: { alias: 'Alias', ... } */
	srcTag: function(src, labels) {
		var t = labels && labels[src];
		return t ? E('span', { 'class': 'vx-tag vx-tag-' + String(src).replace(/[^a-z-]/g, '') }, [ t ]) : '';
	},

	/* a device's name, linking to its page, with its source tag */
	deviceLink: function(d, labels, opts) {
		var mac = d && normMac(d.mac), name = this.displayName(d, labels && labels.names);
		var text = E('span', { 'class': 'vx-sens' }, [ name ]);
		var link = mac && !(opts && opts.nolink) ? E('a', { 'class': 'vx-dev', 'href': this.deviceUrl(mac) }, [ text ]) : E('span', { 'class': 'vx-dev' }, [ text ]);
		return E('span', { 'class': 'vx-devname' }, [ link, opts && opts.notag ? '' : this.srcTag(d && d.src, labels && labels.tags) ]);
	},

	/* a device's coloured initials, its hue fixed by the name (the
	   dashboard's avatars are tinted the same way) */
	avatar: function(name) {
		var n = String(name || '?'), h = 0;
		for (var i = 0; i < n.length; i++) h = (h * 31 + n.charCodeAt(i)) | 0;
		var hues = [ '#38bdf8', '#a78bfa', '#4ade80', '#fbbf24', '#f472b6', '#fb923c', '#2dd4bf', '#818cf8' ];
		var letters = n.replace(/[^A-Za-z0-9 ]/g, '').trim().split(/\s+/).filter(Boolean);
		var ini = letters.length > 1 ? letters[0].charAt(0) + letters[1].charAt(0) : (letters[0] || '?').substring(0, 2);
		return E('span', { 'class': 'vx-avatar', 'aria-hidden': 'true', 'style': '--vx-hue:' + hues[Math.abs(h) % hues.length] }, [ ini.toUpperCase() ]);
	},

	/* one row of a <dl>: value is a text or a node */
	kv: function(label, value) {
		return [ E('dt', {}, [ label ]), E('dd', {}, [ value == null ? fmt.DASH : value ]) ];
	},

	/* the add-ons' stylesheet, adopted once a page as the dashboard adopts
	   its own (no <link>: LuCI views build their DOM from E() only) */
	css: function() {
		if (cssPromise) return cssPromise;
		var get = function(path) {
			return fetch(L.resource(path) + '?v=' + L.env.resource_version).then(function(r) { return r.ok ? r.text() : ''; }).catch(function() { return ''; });
		};
		/* the dashboard's own stylesheet first (its tokens and components,
		   as the Access points page adopts it), then the add-ons' */
		cssPromise = Promise.all([ get('vantage/app.css'), get('vantage/addons/addons.css') ]).then(function(texts) {
			if (!('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
			var sheets = texts.filter(Boolean).map(function(t) { var s = new CSSStyleSheet(); s.replaceSync(t); return s; });
			document.adoptedStyleSheets = document.adoptedStyleSheets.concat(sheets);
		}).catch(function() {});
		return cssPromise;
	},

	card: function(title, body, cls) {
		return E('section', { 'class': 'vx-card' + (cls ? ' ' + cls : '') }, [
			title ? E('h3', { 'class': 'vx-card-title' }, [ title ]) : ''
		].concat(body));
	},

	banner: function(kind, text) {
		return E('div', { 'class': 'vx-banner vx-banner-' + (kind || 'info'), 'role': kind === 'err' ? 'alert' : 'status' }, [ text ]);
	},

	empty: function(text) {
		return E('p', { 'class': 'vx-empty' }, [ text ]);
	}
});
