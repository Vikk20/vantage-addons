'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.addons.devicon as devicon';

/* Uplinks page (Network -> Uplinks, admin/network/vantage_linkpool):
   shows linkpool's per-line health, share, learned capacity, flows, IPv6
   and MTU, plus load-balancing switch, mode, scope and chosen-device
   picker via `linkpool set`. Read-only users (without `linkpool set`)
   see status without editable controls. */

var callStatus = rpc.declare({ object: 'linkpool', method: 'status', expect: { '': {} }, reject: true });
var callSet = rpc.declare({ object: 'linkpool', method: 'set', params: [ 'enabled', 'scope', 'balance', 'hosts' ], expect: { '': {} }, reject: true });
var callHostHints = rpc.declare({ object: 'luci-rpc', method: 'getHostHints', expect: { '': {} } });

var POLL_S = 5;
var lpCssPromise = null;

function loadLinkpoolCss() {
	if (lpCssPromise) return lpCssPromise;
	lpCssPromise = fetch(L.resource('vantage/addons/linkpool.css') + '?v=' + L.env.resource_version).then(function(r) {
		return r.ok ? r.text() : '';
	}).then(function(text) {
		if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
		var sheet = new CSSStyleSheet();
		sheet.replaceSync(text);
		document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
	}).catch(function() {});
	return lpCssPromise;
}

function healthInfo(state) {
	switch (state) {
	case 'healthy': return { level: 'ok', label: _('Healthy') };
	case 'degraded': return { level: 'warn', label: _('Slow') };
	case 'no-internet': return { level: 'err', label: _('No internet') };
	case 'checking': return { level: 'info', label: _('Checking') };
	case 'down': return { level: 'off', label: _('Down') };
	default: return { level: 'off', label: state ? String(state) : _('Unknown') };
	}
}

function modeText(balance) {
	switch (balance) {
	case 'auto': return _('Main + overflow');
	case 'dest': return _('Per site');
	case 'conn': return _('Per connection');
	case 'host': return _('Per device');
	default: return balance ? String(balance) : kit.DASH;
	}
}

function modeHint(balance) {
	switch (balance) {
	case 'auto': return _('New connections stay on the primary line until download or upload saturates, then overflow onto extra lines.');
	case 'dest': return _('Each destination site stays on one line while multi-connection downloads spread across all lines.');
	case 'conn': return _('Every new connection picks a line for maximum combined throughput; a site may see multiple addresses.');
	case 'host': return _('Each LAN device stays on one line.');
	default: return '';
	}
}

function shareText(l, st) {
	if (!l) return kit.DASH;
	if (!st || !st.enabled)
		return (l.main || l.primary) ? _('Primary (balancing off)') : _('Standby (balancing off)');
	if (st.balance === 'auto') {
		if (l.role === 'primary' || l.primary)
			return st.busy ? _('Primary · busy') : _('Primary');
		if (l.role === 'standby' || !l.active)
			return _('Standby');
		return _('Overflow %d%%').format(l.weight4 != null ? l.weight4 : (l.weight || 0));
	}
	if (l.role === 'standby' || !l.active)
		return _('Standby');
	if (l.up4 && l.up6 && l.weight4 !== l.weight6)
		return _('IPv4 %d%% · IPv6 %d%%').format(l.weight4 || 0, l.weight6 || 0);
	return _('%d%%').format(l.weight4 != null ? l.weight4 : (l.weight || 0));
}

function healthDetail(h) {
	if (!h || typeof h !== 'object' || h.state === 'disabled') return null;
	var parts = [];
	if (h.rtt != null) parts.push(_('%d ms RTT').format(h.rtt));
	if (h.base_rtt != null) parts.push(_('baseline %d ms').format(h.base_rtt));
	if (h.loss != null && h.loss > 0) parts.push(_('%d%% loss').format(h.loss));
	if (!parts.length && h.state) return healthInfo(h.state).label;
	return parts.length ? parts.join(' · ') : null;
}

/* not known is not nothing */
function mbit(v) { return v != null ? String(v) : kit.DASH; }

function capacityText(l) {
	if (!l) return kit.DASH;
	var hasEst = l.capacity_est != null || l.capacity_up_est != null;
	var hasCfg = l.capacity != null || l.capacity_up != null;
	var est = hasEst ? _('↓ %s / ↑ %s Mbit/s').format(mbit(l.capacity_est), mbit(l.capacity_up_est)) : null;
	if (est) {
		if (hasCfg && (l.capacity_est !== l.capacity || l.capacity_up_est !== l.capacity_up))
			return est + ' (' + _('configured %s / %s').format(mbit(l.capacity), mbit(l.capacity_up)) + ')';
		return est;
	}
	if (hasCfg)
		return _('↓ %s / ↑ %s Mbit/s').format(mbit(l.capacity), mbit(l.capacity_up));
	return kit.DASH;
}

function mtuText(l) {
	if (!l) return kit.DASH;
	if (l.mtu4 != null && l.mtu6 != null && l.mtu4 !== l.mtu6)
		return _('IPv4 %d · IPv6 %d').format(l.mtu4, l.mtu6);
	if (l.mtu4 != null) return String(l.mtu4);
	if (l.mtu6 != null) return String(l.mtu6);
	return kit.DASH;
}

/* first: the devices to put first (those saved), so that a row does not move
   under the pointer as it is ticked; else the selected ones */
function buildHostList(selectedMacs, hints, first) {
	var lead = Object.create(null);
	(Array.isArray(first) ? first : Array.isArray(selectedMacs) ? selectedMacs : []).forEach(function(m) {
		lead[kit.normMac(m)] = true;
	});
	var selected = Object.create(null);
	var byMac = Object.create(null);
	(Array.isArray(selectedMacs) ? selectedMacs : []).forEach(function(m) {
		var norm = kit.normMac(m);
		if (!norm) return;
		selected[norm] = true;
		byMac[norm] = { mac: norm, name: '', ip4: '', selected: true };
	});
	var h = kit.record(hints) ? hints : {};
	Object.keys(h).forEach(function(k) {
		var norm = kit.normMac(k);
		var rec = h[k];
		if (!norm || !kit.record(rec)) return;
		var cur = byMac[norm] || { mac: norm, name: '', ip4: '', vendor: '', icon: '', selected: !!selected[norm] };
		if (rec.name) cur.name = String(rec.name);
		if (rec.vendor) cur.vendor = String(rec.vendor);
		if (rec.icon) cur.icon = String(rec.icon);
		if (Array.isArray(rec.ipaddrs) && rec.ipaddrs.length) cur.ip4 = String(rec.ipaddrs[0]);
		byMac[norm] = cur;
	});
	return Object.keys(byMac).map(function(m) { return byMac[m]; }).sort(function(a, b) {
		if (!!lead[a.mac] !== !!lead[b.mac]) return lead[a.mac] ? -1 : 1;
		var an = (a.name || a.mac).toLowerCase(), bn = (b.name || b.mac).toLowerCase();
		return an < bn ? -1 : an > bn ? 1 : (a.mac < b.mac ? -1 : a.mac > b.mac ? 1 : 0);
	});
}

function sameMacSet(a, b) {
	var sa = (a || []).map(function(m) { return kit.normMac(m); }).filter(Boolean).sort();
	var sb = (b || []).map(function(m) { return kit.normMac(m); }).filter(Boolean).sort();
	if (sa.length !== sb.length) return false;
	for (var i = 0; i < sa.length; i++) if (sa[i] !== sb[i]) return false;
	return true;
}

function addrLine(iface, addr, gw) {
	if (!iface && !addr && !gw) return null;
	var parts = [];
	if (iface) parts.push(iface);
	if (addr) parts.push(addr);
	if (gw) parts.push(_('via %s').format(gw));
	return parts.join(' · ');
}

function notifyError(slot, msg) {
	while (slot.firstChild) slot.removeChild(slot.firstChild);
	if (msg) slot.appendChild(kit.banner('err', msg));
	if (msg) {
		try { ui.addNotification(null, E('p', {}, [ msg ]), 'warning'); } catch (e) {}
	}
}

return view.extend({
	title: _('Uplinks'),

	load: function() {
		return Promise.all([
			acl.load(),
			kit.css(),
			loadLinkpoolCss(),
			L.resolveDefault(callStatus(), null),
			L.resolveDefault(callHostHints(), {})
		]);
	},

	render: function(data) {
		var self = this;
		var st = data && data[3] && Array.isArray(data[3].links) ? data[3] : null;
		var hints = (data && data[4]) || {};
		var canWrite = acl.can('linkpool', 'set');

		var root = E('div', { 'class': 'vx-app vx-lp' }, [ nav.head('linkpool') ]);
		kit.applyPrivate(root);

		var warnBox = E('div');
		var errBox = E('div');
		var ctlBox = E('div');
		var linesBox = E('div', { 'class': 'vx-grid' });
		var eventsBox = E('div');

		root.appendChild(E('h2', {}, [ _('Uplinks') ]));
		root.appendChild(warnBox);
		root.appendChild(errBox);
		root.appendChild(ctlBox);
		root.appendChild(linesBox);
		root.appendChild(eventsBox);

		var state = {
			st: st,
			hints: hints,
			busySet: false,
			draftHosts: null,
			saved: [],      /* the devices of the last good answer */
			gen: 0,         /* counts what was set: an answer from before it is old */
			macText: '',
			macError: ''
		};

		function setDraftFromStatus(s) {
			state.draftHosts = (s && Array.isArray(s.hosts) ? s.hosts : [])
				.map(function(m) { return kit.normMac(m); }).filter(Boolean);
		}
		function draftDirty() { return !!state.draftHosts && !sameMacSet(state.draftHosts, state.saved); }
		function take(s, force) {
			if (force || !draftDirty()) setDraftFromStatus(s);
			state.saved = s.hosts || [];
			state.st = s;
		}
		if (st) state.saved = st.hosts || [];
		if (st) setDraftFromStatus(st);

		function applySet(args) {
			if (state.busySet || !canWrite) return;
			state.busySet = true;
			state.gen++;
			notifyError(errBox, null);
			paint();
			callSet(args.enabled, args.scope, args.balance, args.hosts).then(function(r) {
				if (r && r.status && Array.isArray(r.status.links)) {
					take(r.status, !!args.hosts);
				} else if (!r || !r.ok) {
					notifyError(errBox, _('Load balancing: %s').format((r && r.error) || _('no answer')));
				}
			}).catch(function(e) {
				notifyError(errBox, _('Load balancing: %s').format((e && e.message) || e || '?'));
			}).then(function() {
				state.busySet = false;
				paint();
			});
		}

		function buildCardHead(s) {
			var activeOn = !!(s.enabled && s.active);
			var pillState = s.enabled ? (activeOn ? 'is-ok' : 'is-warn') : '';
			var badgeTxt = s.enabled ? (activeOn ? _('Load balancing on') : _('Standby (extra lines down)')) : _('Load balancing off');
			return E('div', { 'class': 'vx-card-head' }, [
				E('h3', { 'class': 'vx-card-title' }, [ _('Load balancing') ]),
				E('div', { 'class': 'vx-lp-head-meta' }, [
					E('span', { 'class': 'vx-pill ' + pillState }, [
						E('span', { 'class': 'vx-dot ' + pillState, 'aria-hidden': 'true' }),
						badgeTxt
					]),
					E('div', { 'class': 'vx-lp-summary' }, [
						E('span', {}, [ _('Combined: ↓ %s · ↑ %s').format(kit.bits(s.rx_bps), kit.bits(s.tx_bps)) ]),
						E('span', {}, [ _('%d flows').format(s.flows_total || 0) ])
					])
				])
			]);
		}

		function renderWarnings(s) {
			while (warnBox.firstChild) warnBox.removeChild(warnBox.firstChild);
			if (!s) {
				warnBox.appendChild(kit.banner('warn', _('linkpool service is not running.')));
				return;
			}
			(s.warnings || []).forEach(function(w) {
				warnBox.appendChild(kit.banner('warn', String(w)));
			});
		}

		function renderControls(s) {
			kit.redraw(ctlBox, function() { paintControls(s); });
		}

		function paintControls(s) {
			while (ctlBox.firstChild) ctlBox.removeChild(ctlBox.firstChild);
			if (!s) return;

			var cardHead = buildCardHead(s);
			if (!canWrite) {
				var roList = E('dl', { 'class': 'vx-kvs' });
				kit.kv(_('Mode'), modeText(s.balance)).forEach(function(n) { roList.appendChild(n); });
				kit.kv(_('Scope'), s.scope === 'hosts' ? _('Chosen devices (%d)').format((s.hosts || []).length) : _('Whole LAN')).forEach(function(n) { roList.appendChild(n); });
				ctlBox.appendChild(kit.card(null, [ cardHead, roList ]));
				return;
			}

			var dotState = s.enabled ? (s.active ? 'is-ok' : 'is-warn') : 'is-err';
			var swBtn = E('button', {
				'type': 'button',
				'class': 'btn cbi-button vx-lp-switch',
				'role': 'switch',
				'aria-checked': String(!!s.enabled),
				'aria-label': _('Load balancing'),
				'title': s.enabled ? _('Turn off: new connections stay on the main line') : _('Turn on load balancing'),
				'click': function() { applySet({ enabled: !s.enabled }); }
			}, [
				E('span', { 'class': 'vx-dot ' + dotState, 'aria-hidden': 'true' }),
				state.busySet ? _('Saving…') : (s.enabled ? _('On') : _('Off'))
			]);
			swBtn.disabled = state.busySet;

			var modeSel = E('select', {
				'class': 'cbi-input-select',
				'aria-label': _('Balancing mode'),
				'title': _('How new connections pick a line'),
				'change': function(ev) { applySet({ balance: ev.target.value }); }
			}, [
				E('option', { 'value': 'auto' }, [ _('Main + overflow') ]),
				E('option', { 'value': 'dest' }, [ _('Per site') ]),
				E('option', { 'value': 'conn' }, [ _('Per connection') ]),
				E('option', { 'value': 'host' }, [ _('Per device') ])
			]);
			modeSel.value = s.balance || 'auto';
			modeSel.disabled = state.busySet;

			var scopeSel = E('select', {
				'class': 'cbi-input-select',
				'aria-label': _('Balancing scope'),
				'title': _('Which devices are balanced'),
				'change': function(ev) { applySet({ scope: ev.target.value }); }
			}, [
				E('option', { 'value': 'lan' }, [ _('Whole LAN') ]),
				E('option', { 'value': 'hosts' }, [ _('Chosen devices') ])
			]);
			scopeSel.value = s.scope || 'lan';
			scopeSel.disabled = state.busySet;

			var controls = E('div', { 'class': 'vx-lp-controls' }, [
				E('div', { 'class': 'vx-lp-field' }, [ E('label', {}, [ _('Status') ]), swBtn ]),
				E('div', { 'class': 'vx-lp-field' }, [ E('label', {}, [ _('Mode') ]), modeSel ]),
				E('div', { 'class': 'vx-lp-field' }, [ E('label', {}, [ _('Scope') ]), scopeSel ])
			]);

			var body = [ controls ];
			var hint = modeHint(s.balance);
			if (hint) body.push(E('p', { 'class': 'vx-lp-hint' }, [ hint ]));

			if (s.scope === 'hosts') {
				var curDraft = state.draftHosts || [];
				var rows = buildHostList(curDraft, state.hints, s.hosts || []);
				var dirty = !sameMacSet(curDraft, s.hosts || []);

				var listEl = E('div', { 'class': 'vx-lp-pick-list' }, rows.length ? rows.map(function(row) {
					var cb = E('input', {
						'type': 'checkbox',
						'aria-label': row.name ? _('%s (%s)').format(row.name, kit.mac(row.mac)) : kit.mac(row.mac),
						'change': function(ev) {
							var next = (state.draftHosts || []).filter(function(m) { return m !== row.mac; });
							if (ev.target.checked) next.push(row.mac);
							state.draftHosts = next;
							state.macError = '';
							renderControls(state.st);
						}
					});
					cb.checked = row.selected;
					cb.disabled = state.busySet;
					return E('label', { 'class': 'vx-lp-pick-row' }, [
						cb,
						devicon.el({ mac: row.mac, name: row.name, vendor: row.vendor, icon: row.icon }, true),
						E('span', { 'class': 'vx-lp-pick-name' }, [ kit.sens(row.name || kit.mac(row.mac)) ]),
						row.ip4 ? E('span', { 'class': 'vx-lp-pick-meta' }, [ kit.sens(row.ip4) ]) : '',
						E('span', { 'class': 'vx-lp-pick-meta' }, [ kit.sens(kit.mac(row.mac)) ])
					]);
				}) : [ kit.empty(_('No LAN devices seen yet. Add a MAC address below.')) ]);

				var macInput = E('input', {
					'type': 'text',
					'class': 'cbi-input-text',
					'placeholder': '00:00:5E:00:53:01',
					'aria-label': _('Device MAC address'),
					'value': state.macText,
					'input': function() { state.macText = macInput.value; }
				});
				var addBtn = E('button', {
					'type': 'button',
					'class': 'btn cbi-button',
					'click': function() {
						var norm = kit.normMac(macInput.value.trim());
						if (!norm) {
							state.macError = _('Enter a valid MAC address (00:00:5E:00:53:01).');
							renderControls(state.st);
							return;
						}
						state.macError = '';
						state.macText = '';
						if ((state.draftHosts || []).indexOf(norm) < 0)
							state.draftHosts = (state.draftHosts || []).concat([ norm ]);
						renderControls(state.st);
					}
				}, [ _('Add MAC') ]);
				addBtn.disabled = state.busySet;

				var applyHostsBtn = E('button', {
					'type': 'button',
					'class': 'btn cbi-button cbi-button-action',
					'click': function() { applySet({ hosts: state.draftHosts || [] }); }
				}, [ _('Apply devices (%d)').format(curDraft.length) ]);
				applyHostsBtn.disabled = state.busySet || !dirty;

				var pickerKids = [
					E('div', { 'class': 'vx-head' }, [
						E('strong', {}, [ _('Chosen devices') ]),
						E('span', { 'class': 'vx-head-sub' }, [
							curDraft.length === 1 ? _('1 device selected') : _('%d devices selected').format(curDraft.length)
						])
					]),
					listEl,
					E('div', { 'class': 'vx-lp-add-row' }, [ macInput, addBtn, applyHostsBtn ])
				];
				if (state.macError)
					pickerKids.push(kit.banner('err', state.macError));

				body.push(E('div', { 'class': 'vx-lp-picker' }, pickerKids));
			}

			ctlBox.appendChild(kit.card(null, [ cardHead ].concat(body)));
		}

		function renderLines(s) {
			while (linesBox.firstChild) linesBox.removeChild(linesBox.firstChild);
			if (!s || !Array.isArray(s.links)) return;
			if (!s.links.length) {
				linesBox.appendChild(kit.card(_('Uplinks'), [ kit.empty(_('No uplink interfaces configured.')) ]));
				return;
			}

			s.links.forEach(function(l) {
				var hi = healthInfo(l.state);
				var pillLvl = (hi.level === 'ok' || hi.level === 'warn' || hi.level === 'err') ? ('is-' + hi.level) : '';
				var head = E('div', { 'class': 'vx-lp-line-head' }, [
					E('h3', { 'class': 'vx-card-title' }, [ l.label || l.name || '?' ]),
					E('div', { 'class': 'vx-lp-badges' }, [
						E('span', { 'class': 'vx-pill' }, [ shareText(l, s) ]),
						E('span', { 'class': 'vx-pill ' + pillLvl }, [
							E('span', { 'class': 'vx-dot ' + pillLvl, 'aria-hidden': 'true' }),
							hi.label
						])
					])
				]);

				var dl = E('dl', { 'class': 'vx-kvs' });
				var rows = [];
				rows.push([ _('Rate'), _('↓ %s · ↑ %s').format(kit.bits(l.rx_bps), kit.bits(l.tx_bps)), false ]);
				var h4 = healthDetail(l.health4);
				var h6 = healthDetail(l.health6);
				if (h4) rows.push([ _('IPv4 health'), h4, false ]);
				if (h6) rows.push([ _('IPv6 health'), h6, false ]);
				if (!h4 && !h6) rows.push([ _('Health'), hi.label, false ]);
				var cap = capacityText(l);
				if (cap !== kit.DASH) rows.push([ _('Learned capacity'), cap, false ]);
				rows.push([ _('Flows'), kit.count(l.flows || 0), false ]);
				var v4 = addrLine(l.iface4, l.addr4, l.gw4);
				if (v4) rows.push([ _('IPv4'), v4, true ]);
				var v6 = addrLine(l.iface6, l.addr6, l.gw6);
				if (v6) rows.push([ _('IPv6'), v6, true ]);
				var mtu = mtuText(l);
				if (mtu !== kit.DASH) rows.push([ _('MTU'), mtu, false ]);
				if (l.device || l.stats)
					rows.push([ _('Device'), [ l.device, l.stats ].filter(Boolean).join(' · '), false ]);

				rows.forEach(function(r) {
					var val = r[2] ? kit.sens(r[1]) : r[1];
					kit.kv(r[0], val).forEach(function(n) { dl.appendChild(n); });
				});

				linesBox.appendChild(kit.card(null, [ head, dl ]));
			});
		}

		function renderEvents(s) {
			while (eventsBox.firstChild) eventsBox.removeChild(eventsBox.firstChild);
			if (!s || !Array.isArray(s.events) || !s.events.length) return;
			var items = s.events.slice(-10).reverse().map(function(ev) {
				return E('li', {}, [
					E('span', { 'class': 'vx-lp-ev-t' }, [ kit.when(ev.t) ]),
					E('span', {}, [ String(ev.msg || '') ])
				]);
			});
			eventsBox.appendChild(kit.card(_('Recent events'), [ E('ul', { 'class': 'vx-lp-events' }, items) ]));
		}

		function paint(polled) {
			var s = state.st;
			renderWarnings(s);
			if (!polled || !kit.heldOpen(ctlBox)) renderControls(s);
			renderLines(s);
			renderEvents(s);
		}

		paint();

		poll.add(function() {
			if (document.hidden) return Promise.resolve();
			var gen = state.gen;
			return L.resolveDefault(callStatus(), null).then(function(next) {
				if (gen !== state.gen || state.busySet) return;
				if (next && Array.isArray(next.links)) take(next);
				else state.st = null;
				paint(true);
			});
		}, kit.pollSeconds(POLL_S));

		return root;
	},

	/* pure helpers exposed for unit tests */
	healthInfo: healthInfo,
	modeText: modeText,
	shareText: shareText,
	healthDetail: healthDetail,
	capacityText: capacityText,
	mtuText: mtuText,
	buildHostList: buildHostList,
	sameMacSet: sameMacSet,

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
