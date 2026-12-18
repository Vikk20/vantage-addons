'use strict';
'require view';
'require rpc';
'require poll';
'require dom';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';

/* Insights -> Overview: one coloured card per installed add-on page with
   its live headline, read from the add-on's own provider tile
   (vantage.tile.<id> status, the same answer the dashboard shows). */

function itemHeadline(items) {
	var first = items.filter(function(i) { return i && i.value != null; })[0];
	if (first) {
		var txt = itemText(first);
		if (txt) return { val: txt, label: first.label || '' };
	}
	var txtItem = items.filter(function(i) { return i && i.text; })[0];
	if (txtItem)
		return { val: String(txtItem.text), label: txtItem.label || '' };
	var rowItem = items.filter(function(i) { return i && Array.isArray(i.rows) && i.rows.length && Array.isArray(i.rows[0]); })[0];
	if (rowItem)
		return { val: String(rowItem.rows[0][0] || ''), label: String(rowItem.rows[0][1] || rowItem.label || '') };
	return null;
}
var TILE = {
	flows: rpc.declare({ object: 'vantage.tile.apps', method: 'status' }),
	perf: rpc.declare({ object: 'vantage.tile.perf', method: 'status' }),
	roam: rpc.declare({ object: 'vantage.tile.roam', method: 'status' }),
	sqm: rpc.declare({ object: 'vantage.tile.sqm', method: 'status' }),
	linkpool: rpc.declare({ object: 'vantage.tile.uplinks', method: 'status' }),
	vpn: rpc.declare({ object: 'vantage.tile.wgvpn', method: 'status' }),
	wan: rpc.declare({ object: 'vantage.tile.wan', method: 'status' })
};

function itemText(it) {
	if (!it || it.value == null) return null;
	var v = it.value, u = it.unit || '';
	if (u === 'B') return kit.bytes(v);
	if (u === 'B/s') return kit.bytes(v) + '/s';
	if (u === 'bit/s' || u === 'bps') return kit.bits(v);
	if (u === 's') return kit.duration(v);
	if (u === '%') return (Math.round(v * 10) / 10) + ' %';
	return String(v) + (u ? ' ' + u : '');
}

return view.extend({
	load: function() {
		return Promise.all([ kit.css(), nav.installed() ]);
	},

	card: function(p) {
		var big = E('div', { 'class': 'vx-hubcard-big', 'hidden': 'hidden' }, [ '' ]);
		var note = E('div', { 'class': 'vx-hubcard-note' }, [ p.sub ]);
		var a = E('a', { 'class': 'vx-card vx-hubcard', 'href': L.url(p.path), 'style': '--vx-hue:' + p.hue }, [
			E('div', { 'class': 'vx-hubcard-top' }, [
				nav.badge(p.id, 'md'),
				E('div', { 'class': 'vx-row-main' }, [
					E('span', { 'class': 'vx-hubcard-title' }, [ p.title ])
				])
			]),
			big, note
		]);
		return { el: a, big: big, note: note, id: p.id };
	},

	fill: function(c, t) {
		if (!t || t.v !== 1) {
			c.big.hidden = true;
			return;
		}
		var items = Array.isArray(t.items) ? t.items : [];
		var head = itemHeadline(items);
		c.big.hidden = !head || !head.val;
		dom.content(c.big, head && head.val ? [ kit.sens(head.val), head.label ? E('span', { 'class': 'vx-hubcard-unit' }, [ ' ' + head.label ]) : '' ] : []);
		if (t.note) dom.content(c.note, [ kit.sens(String(t.note)) ]);
	},

	render: function(data) {
		var self = this, have = data[1] || {};
		var cards = nav.PAGES.filter(function(p) { return p.id !== 'hub' && have[p.id]; }).map(function(p) { return self.card(p); });
		var root = E('div', { 'class': 'vx-app vx-hubpage' }, [
			nav.head('hub'),
			cards.length ? E('div', { 'class': 'vx-hub' }, cards.map(function(c) { return c.el; }))
				: kit.empty(_('No add-on pages are installed.'))
		]);
		kit.applyPrivate(root);

		var refresh = function() {
			return Promise.all(cards.map(function(c) {
				if (!TILE[c.id]) { c.big.hidden = true; return null; }
				return L.resolveDefault(TILE[c.id](), null).then(function(t) { self.fill(c, t); });
			}));
		};
		refresh();
		poll.add(refresh, kit.pollSeconds(15));
		return root;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
