'use strict';
'require baseclass';

/* A sortable, searchable table with a sticky header (addons.css), drawn
   in windows of rows once it holds more than VIRTUAL rows, so a long
   list costs only what is on screen. view() and windowOf() are pure.

     var t = table.create({
       columns: [ { key, label, sort: fn(row) -> value | null, render: fn(row) -> node|text, cls, num: bool } ],
       search: fn(row) -> text,          what the search box matches
       placeholder: 'Search',            (translated) also the box's aria-label
       empty: 'Nothing yet',             (translated)
       sort: { key, desc }
     });
     t.el; t.update(rows); */

var VIRTUAL = 300;
var ROW_PX = 36;
var OVERSCAN = 20;

function cmp(a, b) {
	if (a == null && b == null) return 0;
	if (a == null) return 1;
	if (b == null) return -1;
	if (typeof a === 'number' && typeof b === 'number') return a - b;
	return String(a).localeCompare(String(b), undefined, { numeric: true, sensitivity: 'base' });
}

/* rows -> filtered by the search words (all must match), sorted */
function view(rows, cols, state, search) {
	var words = String(state.q || '').toLowerCase().split(/\s+/).filter(Boolean);
	var out = rows;
	if (words.length && search)
		out = rows.filter(function(r) {
			var hay = String(search(r) || '').toLowerCase();
			return words.every(function(w) { return hay.indexOf(w) >= 0; });
		});
	var col = null;
	cols.forEach(function(c) { if (c.key === state.key) col = c; });
	if (col) {
		var get = col.sort || function(r) { return r[col.key]; }, dir = state.desc ? -1 : 1;
		/* stable: equal values keep their order */
		out = out.map(function(r, i) { return [ r, i ]; }).sort(function(a, b) {
			var c = cmp(get(a[0]), get(b[0]));
			if (c && (get(a[0]) == null || get(b[0]) == null)) return c;
			return c * dir || a[1] - b[1];
		}).map(function(p) { return p[0]; });
	}
	return out;
}

/* the rows to draw for a scroll position: [ from, to ) */
function windowOf(n, scrollTop, viewPx, rowPx) {
	if (n <= VIRTUAL) return { from: 0, to: n };
	var first = Math.max(0, Math.floor(scrollTop / rowPx) - OVERSCAN);
	var last = Math.min(n, Math.ceil((scrollTop + viewPx) / rowPx) + OVERSCAN);
	return { from: first, to: Math.max(first, last) };
}

function text(v) {
	return v != null && typeof v === 'object' ? v : String(v == null ? '' : v);
}

return baseclass.extend({
	VIRTUAL: VIRTUAL,
	view: view,
	windowOf: windowOf,

	create: function(o) {
		var cols = o.columns || [], state = { key: o.sort ? o.sort.key : null, desc: !!(o.sort && o.sort.desc), q: '' };
		var rows = [], shown = [];
		var body = E('tbody'), heads = {};
		var thead = E('thead', {}, [ E('tr', {}, cols.map(function(c) {
			var btn = E('button', { 'type': 'button', 'class': 'vx-th-btn', 'click': function() {
				state.desc = state.key === c.key ? !state.desc : !!c.num;
				state.key = c.key;
				draw();
			} }, [ c.label ]);
			return heads[c.key] = E('th', { 'class': (c.cls || '') + (c.num ? ' vx-num' : ''), 'scope': 'col' }, [ c.sort === false ? c.label : btn ]);
		})) ]);
		var input = o.search ? E('input', { 'type': 'search', 'class': 'vx-search', 'placeholder': o.placeholder || '', 'aria-label': o.placeholder || '',
			'input': function() { state.q = input.value; draw(); } }) : '';
		var scroller = E('div', { 'class': 'vx-table-wrap', 'scroll': function() { if (shown.length > VIRTUAL) paint(); } }, [
			E('table', { 'class': 'vx-table' }, [ thead, body ])
		]);
		var el = E('div', { 'class': 'vx-tablebox' }, [ input, scroller ]);

		function row(r) {
			return E('tr', {}, cols.map(function(c) {
				return E('td', { 'class': (c.cls || '') + (c.num ? ' vx-num' : '') }, [ text(c.render ? c.render(r) : r[c.key]) ]);
			}));
		}

		function spacer(px) {
			return E('tr', { 'class': 'vx-spacer', 'aria-hidden': 'true' }, [ E('td', { 'colspan': String(cols.length), 'height': String(px) }) ]);
		}

		function paint() {
			var w = windowOf(shown.length, scroller.scrollTop || 0, scroller.clientHeight || 600, ROW_PX);
			var kids = [];
			if (w.from > 0) kids.push(spacer(w.from * ROW_PX));
			for (var i = w.from; i < w.to; i++) kids.push(row(shown[i]));
			if (w.to < shown.length) kids.push(spacer((shown.length - w.to) * ROW_PX));
			if (!shown.length && o.empty) kids.push(E('tr', {}, [ E('td', { 'class': 'vx-empty', 'colspan': String(cols.length) }, [ o.empty ]) ]));
			while (body.firstChild) body.removeChild(body.firstChild);
			kids.forEach(function(k) { body.appendChild(k); });
		}

		function draw() {
			shown = view(rows, cols, state, o.search);
			cols.forEach(function(c) {
				heads[c.key].setAttribute('aria-sort', state.key === c.key ? (state.desc ? 'descending' : 'ascending') : 'none');
			});
			paint();
		}

		return {
			el: el,
			state: state,
			update: function(r) { rows = Array.isArray(r) ? r : []; draw(); },
			shown: function() { return shown; }
		};
	}
});
