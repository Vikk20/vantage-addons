'use strict';
'require view';
'require rpc';
'require poll';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.addons.table as vtable';
'require vantage.addons.devicon as devicon';

/* Network -> Roaming (luci-app-vantage-roam): network-wide roam log across
   the router and paired APs, summary per unit, top movers (with equal-signal
   warning), ping-pong alerts, filterable/searchable event table with
   pagination, and admin AP pairing controls. */

var callStatus = rpc.declare({ object: 'luci.vantage.roam', method: 'status' });
var callSummary = rpc.declare({ object: 'luci.vantage.roam', method: 'summary', params: [ 'period' ] });
var callEvents = rpc.declare({ object: 'luci.vantage.roam', method: 'events', params: [ 'mac', 'unit', 'kind', 'since', 'before', 'limit', 'pingpong_only' ] });
var callPairCode = rpc.declare({ object: 'luci.vantage.roam', method: 'pair_code' });
var callPairAdd = rpc.declare({ object: 'luci.vantage.roam', method: 'pair_add', params: [ 'code' ] });
var callPairFinish = rpc.declare({ object: 'luci.vantage.roam', method: 'pair_finish', params: [ 'code' ] });
var callPairRemove = rpc.declare({ object: 'luci.vantage.roam', method: 'pair_remove', params: [ 'name' ] });
var callSyncStatus = rpc.declare({ object: 'luci.vantage.sync', method: 'status' });

var PAGE_LIMIT = 500;

var roamCssPromise = null;
function loadRoamCss() {
	if (roamCssPromise) return roamCssPromise;
	if (typeof fetch !== 'function') return Promise.resolve();
	roamCssPromise = fetch(L.resource('vantage/addons/roam.css') + '?v=' + L.env.resource_version).then(function(r) {
		return r.ok ? r.text() : '';
	}).then(function(text) {
		if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
		var sheet = new CSSStyleSheet();
		sheet.replaceSync(text);
		document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
	}).catch(function() {});
	return roamCssPromise;
}

function setText(el, s) {
	while (el.firstChild) el.removeChild(el.firstChild);
	el.appendChild(document.createTextNode(String(s == null ? '' : s)));
}

function deviceLabels() {
	return {
		tags: {
			'alias': _('Alias'),
			'dhcp-static': _('Static lease'),
			'dhcp': _('DHCP'),
			'mdns': _('mDNS'),
			'vendor': _('Vendor'),
			'private': _('Private address'),
			'router': _('Router')
		},
		names: { 'private': _('Private address %s'), 'router': _('This router') }
	};
}

function bandText(b) {
	if (b === '2g') return _('2.4 GHz');
	if (b === '5g') return _('5 GHz');
	if (b === '6g') return _('6 GHz');
	return b || '';
}

function reasonLabel(r) {
	var map = {
		1: _('unspecified'),
		2: _('previous authentication no longer valid'),
		3: _('leaving (deauth)'),
		4: _('inactivity'),
		5: _('AP unable to handle all stations'),
		8: _('leaving (disassoc)'),
		15: _('4-way handshake timeout'),
		23: _('802.1X authentication failed'),
		34: _('too many unacknowledged frames')
	};
	if (r == null) return '';
	return map[r] ? _('%s (%d)').format(map[r], r) : _('reason %d').format(r);
}

function kindLabel(k) {
	if (k === 'move') return _('Move');
	if (k === 'join') return _('Join');
	if (k === 'leave') return _('Leave');
	if (k === 'btm_req') return _('Nudge');
	if (k === 'btm_resp') return _('BTM answer');
	if (k === 'pingpong') return _('Ping-pong');
	return String(k || '');
}

function radioDesc(r) {
	if (!r || !r.unit) return '';
	var p = [ r.unit ];
	if (r.band) p.push(bandText(r.band));
	if (r.ch != null) p.push(_('ch %d').format(r.ch));
	if (r.signal != null) p.push(_('%d dBm').format(r.signal));
	return p.join(' \u00b7 ');
}

function pathDesc(ev) {
	if (!ev) return '';
	if (ev.kind === 'move')
		return _('%s \u2192 %s').format(radioDesc(ev.from), radioDesc(ev.to));
	if (ev.kind === 'btm_req')
		return radioDesc({ unit: ev.unit, band: ev.band, ch: ev.ch, signal: ev.signal });
	if (ev.kind === 'pingpong')
		return _('%s (%d moves)').format((ev.units || []).join(', '), ev.moves || 0);
	return radioDesc(ev);
}

function authGapText(ev) {
	if (!ev) return '';
	var out = [];
	if (ev.auth === 'ft') out.push(_('FT'));
	else if (ev.auth) out.push(String(ev.auth).toUpperCase());
	if (ev.gap_ms != null) out.push(_('%d ms').format(ev.gap_ms));
	if (ev.after_nudge) out.push(_('after nudge'));
	return out.join(' \u00b7 ');
}

function reasonOrBtmText(ev) {
	if (!ev) return '';
	if (ev.reason != null) return reasonLabel(ev.reason);
	if (ev.btm_status != null)
		return ev.btm_status === 0 ? _('accepted') : _('declined (%d)').format(ev.btm_status);
	return '';
}

function syncBanner(sync) {
	if (!sync) return null;
	if (!sync.enabled)
		return { kind: 'info', text: _('Off-router storage is off: roam history is kept in RAM only and is lost at restart.') };
	var blob = sync.blobs && sync.blobs['roam-log'];
	if (blob && blob.pending && sync.error)
		return { kind: 'warn', text: _('History from before the restart is not loaded yet (storage server not reachable).') };
	if (sync.error && sync.last_ok)
		return { kind: 'warn', text: _('Not saved off-router since %s.').format(kit.when(sync.last_ok)) };
	return null;
}

/* Rows of `shown` older than the fresh first page, still inside the
   period. None when the two do not meet: rows between would be missing. */
function olderRows(shown, fresh, since) {
	if (!fresh.length || shown.length <= fresh.length) return [];
	var oldest = fresh[fresh.length - 1].t;
	if (!shown.some(function(e) { return e.t >= oldest; })) return [];
	return shown.filter(function(e) { return e.t < oldest && (since == null || e.t >= since); });
}

function periodSinceMs(period, nowMs) {
	var now = nowMs != null ? nowMs : Date.now();
	if (period === '1h') return now - 3600 * 1000;
	if (period === '7d') return now - 7 * 86400 * 1000;
	var d = new Date(now);
	d.setHours(0, 0, 0, 0);
	return d.getTime();
}

function agentStateLabel(s) {
	if (s === 'streaming') return _('Streaming');
	if (s === 'reconnecting') return _('Reconnecting');
	if (s === 'local') return _('This unit');
	if (s === 'not_paired') return _('Not paired');
	return String(s || '');
}

return view.extend({
	title: _('Roaming'),

	load: function() {
		return Promise.all([
			acl.load(),
			kit.css(),
			loadRoamCss(),
			L.resolveDefault(callStatus(), null),
			L.resolveDefault(callSummary('today'), null),
			L.resolveDefault(callEvents(undefined, undefined, undefined, undefined, undefined, 200, false), null),
			L.resolveDefault(callSyncStatus(), null)
		]);
	},

	render: function(data) {
		var status = data[3], summary = data[4], evRes = data[5], sync = data[6];
		var isAdmin = acl.can('luci.vantage.roam', 'pair_add');
		var root = E('div', { 'class': 'vx-app vx-roam' }, [ nav.head('roam') ]);
		kit.applyPrivate(root);

		if (!status || status.error) {
			root.appendChild(kit.banner('warn', _('Roaming monitor is not available (is vantage-netd running?).')));
			return root;
		}

		var state = {
			period: 'today',
			mac: '',
			unit: '',
			kind: '',
			pingpongOnly: false,
			events: (evRes && Array.isArray(evRes.events)) ? evRes.events.slice() : [],
			hasMore: !!(evRes && evRes.has_more),
			summary: summary,
			status: status,
			sync: sync
		};

		var lb = deviceLabels();
		var bannerSlot = E('div');
		var summarySlot = E('div');
		var moversSlot = E('div');
		var ppSlot = E('div');
		var agentsSlot = E('div');
		var olderBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button', 'click': function() { loadMore(); } }, [ _('Load older') ]);
		var countNote = E('span', { 'class': 'vx-muted' });

		function drawBanner() {
			while (bannerSlot.firstChild) bannerSlot.removeChild(bannerSlot.firstChild);
			var b = syncBanner(state.sync);
			if (b) bannerSlot.appendChild(kit.banner(b.kind, b.text));
		}

		function drawSummary() {
			while (summarySlot.firstChild) summarySlot.removeChild(summarySlot.firstChild);
			var sm = state.summary || {};
			var nudgeHint = sm.nudges ? E('div', { 'class': 'vx-hint' }, [ _('%d accepted · %d declined').format(sm.btm_accepted || 0, sm.btm_declined || 0) ]) : '';
			var stats = E('div', { 'class': 'vx-stats' }, [
				E('div', { 'class': 'vx-stat' }, [
					E('div', { 'class': 'vx-stat-label' }, [ _('Moves') ]),
					E('div', { 'class': 'vx-stat-value' }, [ String(sm.moves || 0) ])
				]),
				E('div', { 'class': 'vx-stat' }, [
					E('div', { 'class': 'vx-stat-label' }, [ _('Joins') ]),
					E('div', { 'class': 'vx-stat-value' }, [ String(sm.joins || 0) ])
				]),
				E('div', { 'class': 'vx-stat' }, [
					E('div', { 'class': 'vx-stat-label' }, [ _('Leaves') ]),
					E('div', { 'class': 'vx-stat-value' }, [ String(sm.leaves || 0) ])
				]),
				E('div', { 'class': 'vx-stat' }, [
					E('div', { 'class': 'vx-stat-label' }, [ _('Nudges') ]),
					E('div', { 'class': 'vx-stat-value' }, [ String(sm.nudges || 0) ]),
					nudgeHint
				]),
				E('div', { 'class': 'vx-stat' }, [
					E('div', { 'class': 'vx-stat-label' }, [ _('Ping-pong now') ]),
					E('div', { 'class': 'vx-stat-value' }, [ String(sm.pingpong_now || 0) ])
				])
			]);

			var unitRows = (sm.units || []).map(function(u) {
				return E('tr', {}, [
					E('td', { 'class': 'vx-sens' }, [ u.unit ]),
					E('td', { 'class': 'vx-num' }, [ String(u.in || 0) ]),
					E('td', { 'class': 'vx-num' }, [ String(u.out || 0) ]),
					E('td', { 'class': 'vx-num' }, [ String(u.nudges || 0) ])
				]);
			});
			var unitTable = unitRows.length
				? E('div', { 'class': 'vx-table-wrap' }, [
					E('table', { 'class': 'vx-table' }, [
						E('thead', {}, [ E('tr', {}, [
							E('th', {}, [ _('Unit') ]),
							E('th', { 'class': 'vx-num' }, [ _('In') ]),
							E('th', { 'class': 'vx-num' }, [ _('Out') ]),
							E('th', { 'class': 'vx-num' }, [ _('Nudges') ])
						]) ]),
						E('tbody', {}, unitRows)
					])
				])
				: kit.empty(_('No unit activity recorded for this period yet.'));

			var unitMeta = E('span', { 'class': 'vx-head-sub vx-roam-unit-meta' }, [
				_('Unit %s (%s)').format((state.status && state.status.unit) || 'router', (state.status && state.status.role) || 'router')
			]);
			summarySlot.appendChild(kit.card(null, [
				E('div', { 'class': 'vx-card-head' }, [
					E('h3', { 'class': 'vx-card-title' }, [ _('Summary') ]),
					unitMeta
				]),
				stats,
				unitTable
			]));
		}

		function drawPingPong() {
			while (ppSlot.firstChild) ppSlot.removeChild(ppSlot.firstChild);
			var list = (state.summary && state.summary.pingpong) || [];
			if (!list.length) return;
			ppSlot.appendChild(kit.card(_('Ping-pong alerts'), [
				E('ul', { 'class': 'vx-roam-list' }, list.map(function(p) {
					return E('li', { 'class': 'vx-roam-item' }, [
						E('span', { 'class': 'vx-roam-who' }, [
							devicon.el({ mac: p.mac, name: p.name, vendor: p.vendor, icon: p.icon }, true),
							kit.deviceLink({ mac: p.mac, name: p.name, src: p.src }, lb),
							E('span', { 'class': 'vx-pill is-warn' }, [
								_('%d moves').format(p.moves || 0)
							]),
							p.after_nudge ? E('span', { 'class': 'vx-tag' }, [ _('after nudges') ]) : ''
						]),
						E('span', { 'class': 'vx-sens vx-muted' }, [
							_('%s \u00b7 since %s').format((p.units || []).join(' \u21c4 '), kit.when(Math.floor((p.since || 0) / 1000)))
						])
					]);
				}))
			]));
		}

		function drawTopMovers() {
			while (moversSlot.firstChild) moversSlot.removeChild(moversSlot.firstChild);
			var list = (state.summary && state.summary.top_movers) || [];
			var body = list.length
				? [ E('ul', { 'class': 'vx-roam-list' }, list.map(function(r) {
					var pair = r.unit_a && r.unit_a === r.unit_b ? _('%s, between its bands').format(r.unit_a)
						: (r.unit_a && r.unit_b) ? _('%s \u21c4 %s').format(r.unit_a, r.unit_b) : '';
					var who = E('div', { 'class': 'vx-roam-who' }, [
						devicon.el({ mac: r.mac, name: r.name, vendor: r.vendor, icon: r.icon }, true),
						kit.deviceLink({ mac: r.mac, name: r.name, src: r.src }, lb),
						pair ? E('span', { 'class': 'vx-sens vx-muted' }, [ pair ]) : ''
					]);
					var left = [ who ];
					if (r.equal_signal && r.sig_a != null && r.sig_b != null) {
						left.push(E('div', { 'class': 'vx-roam-note' }, [
							_('Signal from both is within 3 dB (%d / %d dBm); likely to keep moving between them').format(r.sig_a, r.sig_b)
						]));
					}
					return E('li', { 'class': 'vx-roam-item' }, [
						E('div', { 'class': 'vx-roam-item-main' }, left),
						E('span', { 'class': 'vx-num' }, [ N_(r.moves || 0, '%d move', '%d moves').format(r.moves || 0) ])
					]);
				})) ]
				: [ kit.empty(_('No moves recorded for this period yet.')) ];
			moversSlot.appendChild(kit.card(_('Most moves'), body));
		}

		var tbl = vtable.create({
			columns: [
				{
					key: 't',
					label: _('Time'),
					cls: 'vx-mono',
					sort: function(r) { return r.t || 0; },
					render: function(r) { return kit.when(Math.floor((r.t || 0) / 1000)); }
				},
				{
					key: 'name',
					label: _('Device'),
					sort: function(r) { return r.name || r.mac || ''; },
					render: function(r) {
						return E('span', { 'class': 'vx-devname' }, [
							devicon.el({ mac: r.mac, name: r.name, vendor: r.vendor, icon: r.icon }, true),
							kit.deviceLink({ mac: r.mac, name: r.name, src: r.name_src }, lb)
						]);
					}
				},
				{
					key: 'kind',
					label: _('Event'),
					render: function(r) { return kindLabel(r.kind); }
				},
				{
					key: 'path',
					label: _('From \u2192 To'),
					sort: function(r) { return pathDesc(r); },
					render: function(r) { return kit.sens(pathDesc(r)); }
				},
				{
					key: 'auth',
					label: _('FT / Gap'),
					sort: function(r) { return r.gap_ms != null ? r.gap_ms : 999999; },
					render: function(r) { return authGapText(r); }
				},
				{
					key: 'reason',
					label: _('Reason'),
					sort: function(r) { return r.reason != null ? r.reason : (r.btm_status != null ? r.btm_status : 999); },
					render: function(r) { return reasonOrBtmText(r); }
				},
				{
					key: 'src',
					label: _('Source'),
					render: function(r) { return (r.src || '') + (r.late ? ' (late)' : ''); }
				}
			],
			search: function(r) {
				return [ r.name, r.mac, r.unit, r.from && r.from.unit, r.to && r.to.unit, pathDesc(r), reasonOrBtmText(r), r.src ].filter(Boolean).join(' ');
			},
			placeholder: _('Search device, unit, reason'),
			empty: _('No roam events match the current filters.'),
			sort: { key: 't', desc: true }
		});

		function updateTable() {
			tbl.update(state.events);
			olderBtn.style.display = state.hasMore ? '' : 'none';
			setText(countNote, _('%d events shown').format(state.events.length));
		}

		function filterKey() {
			return [ state.period, state.mac, state.unit, state.kind, state.pingpongOnly ].join('|');
		}

		var shownKey = filterKey();

		function reloadFiltered() {
			var since = periodSinceMs(state.period);
			var key = filterKey();
			return Promise.all([
				L.resolveDefault(callSummary(state.period), null),
				L.resolveDefault(callEvents(state.mac || undefined, state.unit || undefined, state.kind || undefined, since != null ? String(since) : undefined, undefined, PAGE_LIMIT, state.pingpongOnly), null)
			]).then(function(r) {
				/* the filter changed meanwhile: its own answer draws */
				if (key !== filterKey()) return;
				if (r[0] && !r[0].error) state.summary = r[0];
				if (r[1] && Array.isArray(r[1].events)) {
					/* the poll keeps the rows 'Load older' added */
					var older = key === shownKey ? olderRows(state.events, r[1].events, since) : [];
					shownKey = key;
					state.events = r[1].events.concat(older);
					if (!older.length) state.hasMore = !!r[1].has_more;
				}
				drawSummary();
				drawPingPong();
				drawTopMovers();
				updateTable();
			});
		}

		function loadMore() {
			if (!state.events.length || olderBtn.disabled) return;
			var key = filterKey();
			olderBtn.disabled = true;
			var oldest = state.events[state.events.length - 1].t;
			var since = periodSinceMs(state.period);
			L.resolveDefault(callEvents(state.mac || undefined, state.unit || undefined, state.kind || undefined, since != null ? String(since) : undefined, oldest != null ? String(oldest) : undefined, PAGE_LIMIT, state.pingpongOnly), null).then(function(r) {
				olderBtn.disabled = false;
				if (key !== filterKey() || !r || !Array.isArray(r.events)) return;
				state.events = state.events.concat(r.events);
				state.hasMore = !!r.has_more;
				updateTable();
			});
		}

		var periodBtns = {};
		var periodSeg = E('div', { 'class': 'vx-seg', 'role': 'group', 'aria-label': _('Period') }, [
			[ '1h', _('1 hour') ],
			[ 'today', _('Today') ],
			[ '7d', _('7 days') ]
		].map(function(item) {
			var b = E('button', {
				'type': 'button',
				'aria-pressed': String(state.period === item[0]),
				'click': function() {
					if (state.period === item[0]) return;
					state.period = item[0];
					Object.keys(periodBtns).forEach(function(k) {
						periodBtns[k].setAttribute('aria-pressed', String(k === state.period));
					});
					reloadFiltered();
				}
			}, [ item[1] ]);
			periodBtns[item[0]] = b;
			return b;
		}));
		var unitSelect = E('select', { 'aria-label': _('Unit'), 'change': function() { state.unit = unitSelect.value; reloadFiltered(); } }, [
			E('option', { 'value': '' }, [ _('All units') ])
		].concat((state.status.agents || []).map(function(a) {
			return E('option', { 'value': a.unit }, [ a.unit ]);
		})));
		var kindSelect = E('select', { 'aria-label': _('Event kind'), 'change': function() { state.kind = kindSelect.value; reloadFiltered(); } }, [
			E('option', { 'value': '' }, [ _('All events') ]),
			E('option', { 'value': 'move' }, [ _('Moves') ]),
			E('option', { 'value': 'join' }, [ _('Joins') ]),
			E('option', { 'value': 'leave' }, [ _('Leaves') ]),
			E('option', { 'value': 'btm_req' }, [ _('Nudges') ]),
			E('option', { 'value': 'pingpong' }, [ _('Ping-pong') ])
		]);
		var macInput = E('input', { 'type': 'text', 'placeholder': _('Filter MAC'), 'aria-label': _('Filter by MAC address'), 'change': function() { state.mac = macInput.value.trim(); reloadFiltered(); } });
		var ppCheck = E('input', { 'type': 'checkbox', 'change': function() { state.pingpongOnly = ppCheck.checked; reloadFiltered(); } });

		var eventsCard = kit.card(_('Events'), [
			E('div', { 'class': 'vx-roam-toolbar' }, [
				unitSelect, kindSelect, macInput,
				E('label', {}, [ ppCheck, ' ', _('Ping-pong only') ])
			]),
			tbl.el,
			E('div', { 'class': 'vx-actions' }, [ olderBtn, countNote ])
		]);

		var agentsBody = E('tbody');
		var agentsBuilt = false;

		function drawAgents() {
			if (!isAdmin) return;
			var st = state.status || {};
			var list = st.agents || [];
			while (agentsBody.firstChild) agentsBody.removeChild(agentsBody.firstChild);
			list.forEach(function(a) {
				var seen = Object.keys(a.seen_types || {}).map(function(k) { return k + ' (' + a.seen_types[k] + ')'; }).join(', ');
				var act = a.paired ? E('button', {
					'type': 'button',
					'class': 'btn cbi-button vx-danger',
					'click': function() {
						L.resolveDefault(callPairRemove(a.unit), null).then(function() {
							return L.resolveDefault(callStatus(), null);
						}).then(function(ns) {
							if (ns && !ns.error) { state.status = ns; drawAgents(); }
						});
					}
				}, [ _('Remove') ]) : '';
				var pillCls = a.state === 'streaming' || a.state === 'local' ? 'is-ok' : 'is-warn';
				agentsBody.appendChild(E('tr', {}, [
					E('td', { 'class': 'vx-sens' }, [ a.unit ]),
					E('td', {}, [ E('span', { 'class': 'vx-pill ' + pillCls }, [
						E('span', { 'class': 'vx-dot ' + pillCls, 'aria-hidden': 'true' }),
						agentStateLabel(a.state)
					]) ]),
					E('td', { 'class': 'vx-num' }, [ a.self && a.role === 'ap' ? '\u2014' : String(a.events || 0) ]),
					E('td', { 'class': 'vx-muted' }, [ seen || '' ]),
					E('td', { 'class': 'vx-roam-act-col' }, [ act ])
				]));
			});
			if (agentsBuilt) return;
			agentsBuilt = true;

			var apCodeOut = E('code', { 'class': 'vx-code', 'hidden': 'hidden' });
			var routerReplyOut = E('code', { 'class': 'vx-code', 'hidden': 'hidden' });
			var pairFeedback = E('div');
			var apCodeInput = E('input', { 'type': 'text', 'placeholder': _('Paste AP code (vantage-roam 1 ...)'), 'aria-label': _('Access point pairing code') });
			var routerReplyInput = E('input', { 'type': 'text', 'placeholder': _('Paste router reply (vantage-roam-router 1 ...)'), 'aria-label': _('Router pairing reply') });

			function showMsg(kind, text) {
				while (pairFeedback.firstChild) pairFeedback.removeChild(pairFeedback.firstChild);
				if (text) pairFeedback.appendChild(kit.banner(kind, text));
			}

			var genBtn = E('button', {
				'type': 'button', 'class': 'btn cbi-button',
				'click': function() {
					L.resolveDefault(callPairCode(), null).then(function(r) {
						if (!r || !r.ok) return showMsg('err', _('Could not generate pairing code (%s).').format((r && r.error) || 'error'));
						setText(apCodeOut, r.code);
						apCodeOut.removeAttribute('hidden');
						showMsg('ok', _('Copy this code to the router Roaming page.'));
					});
				}
			}, [ _('Show this unit\'s pairing code') ]);

			var addBtn = E('button', {
				'type': 'button', 'class': 'btn cbi-button-action',
				'click': function() {
					L.resolveDefault(callPairAdd(apCodeInput.value.trim()), null).then(function(r) {
						if (!r || !r.ok) return showMsg('err', _('Could not add AP (%s).').format((r && r.error) || 'error'));
						setText(routerReplyOut, r.reply || r.code || '');
						routerReplyOut.removeAttribute('hidden');
						showMsg('ok', _('Added %s. Paste the reply code back on that AP.').format(r.ap));
						return L.resolveDefault(callStatus(), null).then(function(ns) {
							if (ns && !ns.error) { state.status = ns; drawAgents(); }
						});
					});
				}
			}, [ _('Add AP') ]);

			var finishBtn = E('button', {
				'type': 'button', 'class': 'btn ' + (st.role !== 'router' ? 'cbi-button-action' : 'cbi-button'),
				'click': function() {
					L.resolveDefault(callPairFinish(routerReplyInput.value.trim()), null).then(function(r) {
						if (!r || !r.ok) return showMsg('err', _('Could not finish pairing (%s).').format((r && r.error) || 'error'));
						showMsg('ok', _('Paired with router %s:%d.').format(r.peer.addr, r.peer.port));
						return L.resolveDefault(callStatus(), null).then(function(ns) {
							if (ns && !ns.error) { state.status = ns; drawAgents(); }
						});
					});
				}
			}, [ _('Finish AP pairing') ]);

			var pairBox = E('div', { 'class': 'vx-roam-pair-box' }, [
				pairFeedback,
				st.role === 'ap' ? '' : E('div', { 'class': 'vx-roam-pair-sec' }, [
					E('div', { 'class': 'vx-roam-pair-lbl' }, [ _('Pair an access point') ]),
					E('div', { 'class': 'vx-roam-pair-row' }, [ apCodeInput, addBtn ]),
					routerReplyOut
				]),
				E('div', { 'class': 'vx-roam-pair-sec' }, [
					E('div', { 'class': 'vx-roam-pair-lbl' }, [ _('Pair this unit with a router') ]),
					E('div', { 'class': 'vx-roam-pair-row' }, [ genBtn ]),
					apCodeOut,
					E('div', { 'class': 'vx-roam-pair-row' }, [ routerReplyInput, finishBtn ])
				])
			]);

			agentsSlot.appendChild(kit.card(_('Agents and pairing'), [
				E('div', { 'class': 'vx-table-wrap' }, [
					E('table', { 'class': 'vx-table' }, [
						E('thead', {}, [ E('tr', {}, [
							E('th', {}, [ _('Unit') ]),
							E('th', {}, [ _('State') ]),
							E('th', { 'class': 'vx-num' }, [ _('Events') ]),
							E('th', {}, [ _('Types seen') ]),
							E('th', { 'class': 'vx-roam-act-col' }, [ _('Action') ])
						]) ]),
						agentsBody
					])
				]),
				pairBox
			]));
		}

		/* an access point streams its events to the router, which counts
		   the moves of every unit: point there instead of showing zeros */
		var onAp = !!(state.status && state.status.role === 'ap');
		root.appendChild(E('h2', {}, [ _('Roaming') ]));
		if (onAp) {
			var peer = state.status.peer, host = peer && peer.addr ? String(peer.addr) : null;
			root.appendChild(kit.card(_('Counted on the router'), [
				E('p', {}, [ _('This access point sends its roaming events to the router. Moves, ping-pong and events for every unit are on the router\'s Roaming page.') ]),
				host ? E('p', {}, [ _('Router:') + ' ', E('strong', { 'class': 'vx-sens' }, [ host ]), ' \u00b7 ' + _('Insights \u2192 Roaming') ])
					: E('p', { 'class': 'vx-muted' }, [ _('Not paired with a router yet: pair it below.') ])
			]));
		}
		else {
			root.appendChild(periodSeg);
			root.appendChild(bannerSlot);
			root.appendChild(ppSlot);
			root.appendChild(summarySlot);
			root.appendChild(moversSlot);
			root.appendChild(eventsCard);
		}
		if (isAdmin) root.appendChild(agentsSlot);

		drawBanner();
		drawPingPong();
		drawSummary();
		drawTopMovers();
		updateTable();
		drawAgents();

		poll.add(function() {
			return Promise.all([
				L.resolveDefault(callStatus(), null),
				L.resolveDefault(callSyncStatus(), null),
				reloadFiltered()
			]).then(function(r) {
				if (r[0] && !r[0].error) state.status = r[0];
				if (r[1] && !r[1].error) state.sync = r[1];
				drawBanner();
				drawAgents();
			});
		}, kit.pollSeconds(15));

		return root;
	},

	/* pure helpers exposed for unit tests */
	reasonLabel: reasonLabel,
	kindLabel: kindLabel,
	pathDesc: pathDesc,
	authGapText: authGapText,
	olderRows: olderRows,
	reasonOrBtmText: reasonOrBtmText,
	syncBanner: syncBanner,
	agentStateLabel: agentStateLabel,

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
