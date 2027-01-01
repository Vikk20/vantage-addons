'use strict';
'require view';
'require rpc';
'require poll';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';

/* Router WAN (Network -> Router WAN): displays the router's WAN IPv4
   and IPv6 addresses. On a router, vantage-netd reads netifd and pushes
   the 'wan' blob via off-router storage; on an access point, it reads
   the 'wan' blob back. */

var callStatus = rpc.declare({ object: 'luci.vantage.wan', method: 'status' });
var callRefresh = rpc.declare({ object: 'luci.vantage.wan', method: 'refresh' });
var callSet = rpc.declare({ object: 'luci.vantage.wan', method: 'set', params: [ 'enabled', 'mode', 'iface4', 'iface6' ] });
var callSyncStatus = rpc.declare({ object: 'luci.vantage.sync', method: 'status' });

var MODES = [
	[ 'auto', _('Automatic') ],
	[ 'router', _('Router (read local WAN)') ],
	[ 'ap', _('Access point (read via sync)') ]
];

function errorText(code) {
	switch (code) {
	case 'connect': return _('The storage server is not reachable.');
	case 'timeout': return _('The storage server did not answer in time.');
	case 'hostkey': return _('The storage server\'s key changed. Check it and trust it again.');
	case 'denied': return _('The server refused this unit\'s key or id.');
	case 'missing': return _('No WAN addresses stored on the server yet.');
	case 'nokey': return _('Off-router storage is not set up on this unit yet.');
	case 'invalid': return _('Check the mode and interface names.');
	default: return _('Sync error (%s).').format(code || '?');
	}
}

/* pure helpers exported for tests */
function statusBanner(st, sync) {
	if (!st || !st.v)
		return { kind: 'warn', text: _('The WAN status service is not running (vantage-netd).') };
	if (!st.enabled)
		return { kind: 'warn', text: _('Router WAN reporting is disabled.') };
	if (st.role === 'ap') {
		var syncOn = sync ? !!sync.enabled : !!(st.sync && st.sync.enabled);
		if (!syncOn)
			return { kind: 'warn', text: _('Off-router storage is off: AP mode cannot fetch the router\'s WAN addresses.') };
		if (st.v4 || st.v6) {
			if (st.error)
				return { kind: 'warn', text: _('Showing last known WAN addresses; %s').format(errorText(st.error)) };
			return { kind: 'ok', text: _('Loaded from off-router storage.') };
		}
		if (st.error)
			return { kind: 'err', text: errorText(st.error) };
		return { kind: 'info', text: _('Waiting for the router\'s WAN addresses from off-router storage.') };
	}
	if (st.v4 || st.v6)
		return { kind: 'ok', text: _('Reading WAN addresses from this router.') };
	return { kind: 'warn', text: _('No WAN address is currently up.') };
}

function summaryText(st) {
	if (!st)
		return kit.DASH;
	var parts = [];
	if (st.v4) parts.push(st.v4);
	if (st.v6) parts.push(st.v6);
	return parts.length ? parts.join(' \u00b7 ') : kit.DASH;
}

function roleLabel(st) {
	var base = (st && st.role === 'ap') ? _('Access point') : _('Router');
	if (st && st.mode === 'auto')
		return _('%s (automatic)').format(base);
	return base;
}

function detailRows(st, sync) {
	if (!st || !st.v)
		return [];
	var rows = [
		[ _('Role'), roleLabel(st), false ],
		[ _('WAN IPv4'), st.v4 || null, true ],
		[ _('WAN IPv6'), st.v6 || null, true ]
	];
	if (st.role === 'router')
		rows.push([ _('Interfaces'), (st.iface4 || 'wan') + ' / ' + (st.iface6 || 'wan6'), false ]);
	else if (st.source)
		rows.push([ _('Router id'), st.source, true ]);
	rows.push([ _('Last updated'), st.at != null ? kit.ago(st.at) + ' (' + kit.clock(st.at) + ')' : null, false ]);
	var s = (sync && sync.blobs && sync.blobs.wan) || st.sync;
	if (s) {
		var when = st.role === 'ap' ? s.pulled : s.pushed;
		var label = st.role === 'ap' ? _('Last pulled') : _('Last pushed');
		rows.push([ label, when != null ? kit.ago(when) + ' (' + kit.clock(when) + ')' : null, false ]);
	}
	return rows;
}

return view.extend({
	statusBanner: statusBanner,
	summaryText: summaryText,
	detailRows: detailRows,
	errorText: errorText,

	load: function() {
		return Promise.all([
			kit.css(),
			acl.load(),
			L.resolveDefault(callStatus(), null),
			L.resolveDefault(callSyncStatus(), null)
		]).then(function(r) {
			return { st: r[2], sync: r[3] };
		});
	},

	notify: function(slot, kind, text) {
		while (slot.firstChild) slot.removeChild(slot.firstChild);
		if (text) slot.appendChild(kit.banner(kind, text));
	},

	act: function(label, fn, cls) {
		var btn = E('button', { 'type': 'button', 'class': cls ? 'btn cbi-button ' + cls : 'btn cbi-button' }, [ label ]);
		btn.addEventListener('click', function() {
			btn.disabled = true;
			Promise.resolve(fn()).catch(function() {}).then(function() { btn.disabled = false; });
		});
		return btn;
	},

	paintSummary: function(box, st, sync) {
		while (box.firstChild) box.removeChild(box.firstChild);
		var dl = E('dl', { 'class': 'vx-kvgrid' });
		detailRows(st, sync).forEach(function(r) {
			if (r[1] == null) return;
			var v = r[2] ? kit.sens(r[1]) : r[1];
			dl.appendChild(E('div', {}, [ E('dt', {}, [ r[0] ]), E('dd', {}, [ v ]) ]));
		});
		if (dl.firstChild)
			box.appendChild(dl);
		else
			box.appendChild(kit.empty(_('No WAN addresses reported yet.')));
		if (st && st.role === 'ap' && !(sync && sync.enabled)) {
			box.appendChild(E('p', {}, [
				E('a', { 'href': L.url('admin/insights/storage') }, [ _('Open Off-router storage') ])
			]));
		}
	},

	render: function(data) {
		var self = this;
		var st = (data && data.st) || {};
		var sync = (data && data.sync) || null;
		var root = E('div', { 'class': 'vx-app vx-wan' }, [ nav.head('wan') ]);
		kit.applyPrivate(root);

		var top = E('div');
		var summaryBox = E('div');
		var msg = E('div');

		var b = statusBanner(st.v ? st : null, sync);
		top.appendChild(kit.banner(b.kind, b.text));
		this.paintSummary(summaryBox, st, sync);

		var canRefresh = acl.can('luci.vantage.wan', 'refresh');
		var canSet = acl.can('luci.vantage.wan', 'set');

		var refreshBtn = canRefresh ? this.act(_('Refresh now'), function() {
			return Promise.all([ L.resolveDefault(callRefresh(), null), L.resolveDefault(callSyncStatus(), null) ]).then(function(res) {
				var next = res[0], nextSync = res[1] || sync;
				if (next && next.v) {
					st = next;
					sync = nextSync;
					var bn = statusBanner(st, sync);
					self.notify(top, bn.kind, bn.text);
					self.paintSummary(summaryBox, st, sync);
					self.notify(msg, null, null);
				}
				else
					self.notify(msg, 'err', _('The router refused or did not answer.'));
			});
		}) : '';

		var summaryCard = kit.card(null, [
			E('div', { 'class': 'vx-card-head' }, [
				E('h3', { 'class': 'vx-card-title', 'style': 'margin-right:auto' }, [ _('Addresses') ]),
				refreshBtn
			]),
			summaryBox,
			canSet ? '' : msg
		]);

		root.appendChild(top);

		if (canSet) {
			var on = E('input', { 'type': 'checkbox', 'class': 'vx-switch', 'role': 'switch', 'checked': st.enabled !== false ? 'checked' : null, 'aria-label': _('Enable Router WAN reporting') });
			var mode = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Mode') }, MODES.map(function(m) {
				return E('option', { 'value': m[0], 'selected': (st.mode || 'auto') === m[0] ? 'selected' : null }, [ m[1] ]);
			}));
			var iface4 = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'value': st.iface4 || 'wan', 'aria-label': _('IPv4 WAN interface') });
			var iface6 = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'value': st.iface6 || 'wan6', 'aria-label': _('IPv6 WAN interface') });

			var settingsCard = kit.card(_('Settings'), [
				E('div', { 'class': 'vx-form' }, [
					E('label', {}, [ _('Enable Router WAN reporting') ]), on,
					E('label', {}, [ _('Mode') ]), mode,
					E('label', {}, [ _('IPv4 WAN interface') ]), iface4,
					E('label', {}, [ _('IPv6 WAN interface') ]), iface6
				]),
				E('div', { 'class': 'vx-actions' }, [
					this.act(_('Save'), function() {
						return callSet(on.checked, mode.value, iface4.value.trim(), iface6.value.trim()).then(function(res) {
							if (!res || res.error)
								return self.notify(msg, 'err', errorText(res && res.error));
							st = res;
							var bn = statusBanner(st, sync);
							self.notify(top, bn.kind, bn.text);
							self.paintSummary(summaryBox, st, sync);
							self.notify(msg, 'ok', _('Saved.'));
						}, function() {
							self.notify(msg, 'err', errorText(null));
						});
					}, 'cbi-button-apply')
				]),
				msg
			]);
			root.appendChild(E('div', { 'class': 'vx-grid' }, [ summaryCard, settingsCard ]));
		}
		else {
			root.appendChild(summaryCard);
		}

		poll.add(function() {
			return Promise.all([ L.resolveDefault(callStatus(), null), L.resolveDefault(callSyncStatus(), null) ]).then(function(res) {
				if (!res[0] || !res[0].v) {
					var off = statusBanner(null);
					self.notify(top, off.kind, off.text);
					return;
				}
				st = res[0];
				sync = res[1];
				var bn = statusBanner(st, sync);
				self.notify(top, bn.kind, bn.text);
				self.paintSummary(summaryBox, st, sync);
			});
		}, kit.pollSeconds(60));

		return root;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
