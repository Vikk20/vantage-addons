'use strict';
'require view';
'require rpc';
'require poll';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.addons.table as tbl';
'require vantage.addons.flowkit as fk';
'require vantage.addons.devicon as devicon';
'require vantage.addons.devrates as devrates';

/* Status -> Connections: Using now (#now), Live (#live), Settings (#settings).
   All DOM built via E() with text nodes only; pure filter/merge helpers
   exposed for tests. */

var callStatus = rpc.declare({ object: 'luci.vantage.flows', method: 'status', expect: { '': {} } });
var callDevices = rpc.declare({ object: 'luci.vantage.flows', method: 'devices', expect: { '': {} } });
var callLive = rpc.declare({ object: 'luci.vantage.flows', method: 'live', params: [ 'since', 'limit', 'proto', 'mac', 'open_only' ], expect: { '': {} } });
var callSetDns = rpc.declare({ object: 'luci.vantage.flows', method: 'set_dns', params: [ 'source', 'url', 'user', 'password' ], expect: { '': {} } });
var callTestDns = rpc.declare({ object: 'luci.vantage.flows', method: 'test_dns', expect: { '': {} } });
var callSetDnsmasqLog = rpc.declare({ object: 'luci.vantage.flows', method: 'set_dnsmasq_log', params: [ 'on' ], expect: { '': {} } });

var MAX_LIVE_CLIENT = 500;
var LIVE_RESYNC = 30;   /* every so many polls the whole list is asked for */
var QUIET_BPS = 8000;

function parseTab(hash, canAdmin) {
	var h = String(hash != null ? hash : (typeof location !== 'undefined' ? location.hash : '') || '').replace(/^#/, '');
	if (h === 'live') return 'live';
	if (h === 'settings' && canAdmin) return 'settings';
	return 'now';
}

function filterDevices(devices, opts) {
	var list = Array.isArray(devices) ? devices : [];
	var q = String((opts && opts.q) || '').toLowerCase().trim();
	var net = (opts && opts.net) || '';
	var showQuiet = !!(opts && opts.showQuiet);
	return list.filter(function(d) {
		if (!showQuiet && (d.up || 0) < QUIET_BPS && (d.down || 0) < QUIET_BPS)
			return false;
		if (net && d.net !== net)
			return false;
		if (q) {
			var hay = [ d.name, d.mac ].concat(d.ip4 || [], d.ip6 || [], (d.apps || []).map(function(a) { return a.name || a.id; })).join(' ').toLowerCase();
			if (hay.indexOf(q) < 0) return false;
		}
		return true;
	}).sort(function(a, b) {
		return ((b.up || 0) + (b.down || 0)) - ((a.up || 0) + (a.down || 0)) ||
			(String(a.name || '') < String(b.name || '') ? -1 : String(a.name || '') > String(b.name || '') ? 1 : 0);
	});
}

function mergeLiveRows(existing, incoming, maxRows) {
	var cap = maxRows || MAX_LIVE_CLIENT;
	var map = Object.create(null);
	(existing || []).forEach(function(r) { if (r && r.k) map[r.k] = r; });
	(incoming || []).forEach(function(r) { if (r && r.k) map[r.k] = r; });
	var out = Object.keys(map).map(function(k) { return map[k]; });
	out.sort(function(a, b) { return (b.first - a.first) || (b.last - a.last); });
	return out.length > cap ? out.slice(0, cap) : out;
}

function dropLiveRows(rows, keys) {
	if (!Array.isArray(keys) || !keys.length) return rows;
	var gone = Object.create(null);
	keys.forEach(function(k) { gone[k] = true; });
	return rows.filter(function(r) { return !gone[r.k]; });
}

function filterLiveRows(rows, opts) {
	var list = Array.isArray(rows) ? rows : [];
	var q = String((opts && opts.q) || '').toLowerCase().trim();
	var proto = (opts && opts.proto) || '';
	var mac = (opts && opts.mac) || '';
	var openOnly = opts && opts.openOnly !== false;
	return list.filter(function(r) {
		if (openOnly && r.open === false) return false;
		if (proto === 'tcp' && r.proto !== 'tcp') return false;
		if (proto === 'udp' && r.proto !== 'udp') return false;
		if (proto === 'other' && (r.proto === 'tcp' || r.proto === 'udp')) return false;
		if (mac && r.mac !== mac) return false;
		if (q) {
			var hay = [ r.name, r.mac, r.host, r.rip, r.app_name, r.app, r.owner_name, r.rport ].join(' ').toLowerCase();
			if (hay.indexOf(q) < 0) return false;
		}
		return true;
	});
}

/* the device's list rate in words: whose counters it is. Counters
   count the whole device, the network inside included; the app split
   beside it is of its internet connections only (conntrack) */
function rateTitle(d) {
	var src = {
		'wifi': _('Whole device, from this router\'s Wi-Fi counters'),
		'ap': _('Whole device, as its access point counts it'),
		'ap-port': _('Whole device, from its port on an access point'),
		'port': _('Whole device, from its port on this router')
	}[d.rateSrc];
	if (!src) return _('Internet connections only (connection tracking)');
	return src + '; ' + _('internet connections: %s').format('\u2193 ' + kit.bits(d.flowDown || 0) + '  \u2191 ' + kit.bits(d.flowUp || 0));
}

/* devices with connections and those without (idle), with the counters'
   rates where a source counts them */
function deviceRows(dv, rates) {
	var list = ((dv && dv.devices) || []).concat((dv && dv.idle) || []);
	return devrates.merge(list, rates);
}

function clockHms(unix) {
	if (unix == null || !isFinite(+unix)) return kit.DASH;
	var d = new Date(unix * 1000);
	var p = function(n) { return (n < 10 ? '0' : '') + n; };
	return p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
}

return view.extend({
	load: function() {
		var self = this;
		return Promise.all([
			kit.css(),
			fk.css(),
			acl.load().then(function() {
				/* the first counters: the base the next poll rates against */
				self.rates = devrates.create(function(o, m) { return acl.can(o, m); });
				return self.rates.sample();
			}),
			L.resolveDefault(callStatus(), null),
			L.resolveDefault(callDevices(), null)
		]).then(function(r) {
			return { status: r[3], devices: r[4] };
		});
	},

	render: function(initial) {
		var canAdmin = acl.can('luci.vantage.flows', 'set_dns');
		var rates = this.rates || devrates.create(null);
		var lb = fk.labels();
		var state = {
			tab: parseTab(null, canAdmin),
			status: initial.status,
			devices: initial.devices,
			nowQ: '',
			nowNet: '',
			showQuiet: false,
			liveRows: [],
			livePending: [],
			liveCursor: 0,
			livePolls: 0,
			liveGone: [],
			liveLoaded: false,
			livePaused: false,
			liveQ: '',
			liveProto: '',
			liveMac: '',
			liveOpenOnly: true,
			liveSort: { key: 'first', desc: true },
			expandedKey: null,
			settingsInit: false,
			dnsSource: (initial.status && initial.status.dns && initial.status.dns.source) || 'none',
			agUrl: (initial.status && initial.status.adguard_url) || '',
			agUser: (initial.status && initial.status.adguard_user) || '',
			agPass: '',
			replacePass: false,
			testResult: null,
			saveMsg: null,
			saveErr: null
		};

		var root = E('div', { 'class': 'vx-app vx-flows' }, [ nav.head('flows') ]);
		kit.applyPrivate(root);

		var tabsSlot = E('div');
		var bodySlot = E('div');

		function logoColour() {
			return (state.status && state.status.logo_colour) || 'brand';
		}

		function setTab(next) {
			if (next === 'settings' && !canAdmin) next = 'now';
			state.tab = next;
			if (typeof location !== 'undefined') {
				if (next === 'live') location.hash = '#live';
				else if (next === 'settings') location.hash = '#settings';
				else location.hash = '#now';
			}
			drawTabs();
			drawBody();
			if (next === 'live' && !state.liveLoaded)
				pollLive();
		}

		function drawTabs() {
			while (tabsSlot.firstChild) tabsSlot.removeChild(tabsSlot.firstChild);
			var btns = [
				E('button', { 'type': 'button', 'aria-pressed': state.tab === 'now' ? 'true' : 'false', 'click': function() { setTab('now'); } }, [ _('Using now') ]),
				E('button', { 'type': 'button', 'aria-pressed': state.tab === 'live' ? 'true' : 'false', 'click': function() { setTab('live'); } }, [ _('Live') ])
			];
			if (canAdmin)
				btns.push(E('button', { 'type': 'button', 'aria-pressed': state.tab === 'settings' ? 'true' : 'false', 'click': function() { setTab('settings'); } }, [ _('Settings') ]));
			tabsSlot.appendChild(E('div', { 'class': 'vx-seg', 'role': 'tablist', 'aria-label': _('Connections views') }, btns));
		}

		function drawNow() {
			var box = E('div', { 'class': 'vx-flows-list' });
			var st = state.status, dv = state.devices;

			if (!dv && !st) {
				box.appendChild(kit.banner('warn', _('Connections service is not running.')));
				return box;
			}
			if (dv && dv.error) {
				box.appendChild(kit.banner('warn', _('Connections service is not running.')));
				return box;
			}

			var cov = fk.coverageBanner(st);
			if (cov)
				box.appendChild(kit.banner(cov.kind, cov.text));

			var raw = deviceRows(dv, rates.last());
			var nets = {};
			raw.forEach(function(d) { if (d.net) nets[d.net] = true; });
			var netKeys = Object.keys(nets).sort();

			var searchEl = E('input', {
				'type': 'search', 'class': 'vx-search', 'value': state.nowQ,
				'placeholder': _('Search name, IP, MAC or app'), 'aria-label': _('Search name, IP, MAC or app'),
				'input': function() { state.nowQ = searchEl.value; drawBody(); }
			});
			var barKids = [ searchEl ];
			if (netKeys.length > 1) {
				var sel = E('select', {
					'aria-label': _('Network'),
					'change': function() { state.nowNet = sel.value; drawBody(); }
				}, [ E('option', { 'value': '' }, [ _('All networks') ]) ].concat(netKeys.map(function(n) {
					return E('option', { 'value': n, 'selected': state.nowNet === n ? 'selected' : null }, [ n ]);
				})));
				barKids.push(sel);
			}
			var qCb = E('input', {
				'type': 'checkbox', 'checked': state.showQuiet ? 'checked' : null,
				'change': function() { state.showQuiet = !!qCb.checked; drawBody(); }
			});
			barKids.push(E('label', { 'class': 'vx-flows-check' }, [ qCb, _('Show quiet devices') ]));
			box.appendChild(E('div', { 'class': 'vx-flows-bar' }, barKids));

			if (!dv) {
				box.appendChild(E('div', { 'class': 'vx-skel' }));
				box.appendChild(E('div', { 'class': 'vx-skel' }));
				return box;
			}

			if (!raw.length) {
				box.appendChild(kit.card(null, [ kit.empty(_('No device is using the internet right now.')) ]));
				return box;
			}

			var shown = filterDevices(raw, { q: state.nowQ, net: state.nowNet, showQuiet: state.showQuiet });
			if (!shown.length) {
				/* the known devices are listed even when idle: no match with
				   no search and no network picked means all are quiet */
				var searching = !!String(state.nowQ || '').trim() || !!state.nowNet;
				box.appendChild(kit.card(null, [ kit.empty(searching ? _('Nothing matches the search.') : _('No device is busy right now.')) ]));
				return box;
			}

			var group = E('div', { 'class': 'vx-card vx-flows-group' });
			box.appendChild(group);
			shown.forEach(function(d) {
				var metaKids = [];
				if (d.net && d.net !== 'lan')
					metaKids.push(E('span', { 'class': 'vx-tag' }, [ d.net ]));
				var att = fk.attachShort(d.attach);
				if (att)
					metaKids.push(E('span', { 'class': 'vx-sens' }, [ att ]));

				var act = d.activity || { kind: 'quiet', conf: 'name' };
				var busy = !!d.rateSrc && ((d.up || 0) >= QUIET_BPS || (d.down || 0) >= QUIET_BPS);
				/* quiet by its connections, busy by its counters: traffic
				   inside the network, or offloaded past conntrack's count */
				var actText = act.kind === 'quiet' && busy
					? (d.flows ? _('Active right now') : _('Active on the local network'))
					: fk.activityText(act);
				var sentenceKids = [ E('span', {}, [ actText ]) ];
				if (act.conf && act.conf !== 'name' && act.kind !== 'quiet')
					sentenceKids.push(E('span', { 'class': 'vx-tag' }, [ _('likely') ]));
				if (d.call && !d.call.ended)
					sentenceKids.push(E('span', { 'class': 'vx-pill is-ok vx-call-badge' }, [ '\u260e ', _('Call') ]));

				var apps = d.apps || [];
				var chips = apps.slice(0, 3).map(function(a) {
					return fk.appChip(a, { rate: Math.max(a.up || 0, a.down || 0), colourMode: logoColour() });
				});
				if (apps.length > 3)
					chips.push(E('span', { 'class': 'vx-tag' }, [ '+%d'.format(apps.length - 3) ]));

				var row = E('div', { 'class': 'vx-flows-item' }, [
					E('div', { 'class': 'vx-flows-row' }, [
						E('div', { 'class': 'vx-flows-who' }, [
							devicon.el({ mac: d.mac, name: d.name, vendor: d.vendor, icon: d.icon }, false),
							E('div', { 'class': 'vx-flows-dev' }, [
								kit.deviceLink(d, lb),
								metaKids.length ? E('div', { 'class': 'vx-flows-meta' }, metaKids) : ''
							])
						]),
						E('div', { 'class': 'vx-flows-act' }, [
							E('div', { 'class': 'vx-flows-sentence' }, sentenceKids),
							chips.length ? E('div', { 'class': 'vx-flows-chips' }, chips) : ''
						]),
						E('div', { 'class': 'vx-flows-rates' }, [
							E('span', { 'title': rateTitle(d) }, [ '\u2193 ' + kit.bits(d.down || 0) + '  \u2191 ' + kit.bits(d.up || 0) ]),
							E('span', { 'class': 'vx-flows-count' }, [ N_(d.flows || 0, '%d open', '%d open').format(d.flows || 0) ])
						])
					])
				]);
				group.appendChild(row);
			});

			return box;
		}

		function drawLive() {
			var box = E('div', { 'class': 'vx-flows-list' });
			var st = state.status;
			var cov = fk.coverageBanner(st);
			if (cov) box.appendChild(kit.banner(cov.kind, cov.text));

			var searchEl = E('input', {
				'type': 'search', 'class': 'vx-search', 'value': state.liveQ,
				'placeholder': _('Search device, destination, app or port'), 'aria-label': _('Search device, destination, app or port'),
				'input': function() { state.liveQ = searchEl.value; drawBody(); }
			});
			var protoSel = E('select', {
				'aria-label': _('Protocol'),
				'change': function() { state.liveProto = protoSel.value; drawBody(); }
			}, [
				E('option', { 'value': '', 'selected': state.liveProto === '' ? 'selected' : null }, [ _('All protocols') ]),
				E('option', { 'value': 'tcp', 'selected': state.liveProto === 'tcp' ? 'selected' : null }, [ 'TCP' ]),
				E('option', { 'value': 'udp', 'selected': state.liveProto === 'udp' ? 'selected' : null }, [ 'UDP' ]),
				E('option', { 'value': 'other', 'selected': state.liveProto === 'other' ? 'selected' : null }, [ _('Other') ])
			]);

			var devList = (state.devices && state.devices.devices) || [];
			var devSel = E('select', {
				'aria-label': _('Device'),
				'change': function() { state.liveMac = devSel.value; drawBody(); }
			}, [ E('option', { 'value': '' }, [ _('All devices') ]) ].concat(devList.map(function(d) {
				return E('option', { 'value': d.mac, 'selected': state.liveMac === d.mac ? 'selected' : null }, [ kit.displayName(d, lb.names) ]);
			})));

			var openCb = E('input', {
				'type': 'checkbox', 'checked': state.liveOpenOnly ? 'checked' : null,
				'change': function() {
					state.liveOpenOnly = !!openCb.checked;
					state.liveCursor = state.livePolls = 0;
					pollLive();
				}
			});
			var pauseBtn = E('button', {
				'type': 'button', 'class': 'btn cbi-button',
				'click': function() {
					state.livePaused = !state.livePaused;
					if (!state.livePaused) {
						state.liveRows = mergeLiveRows(dropLiveRows(state.liveRows, state.liveGone), state.livePending, MAX_LIVE_CLIENT);
						state.livePending = [];
						state.liveGone = [];
						state.livePolls = 0;
					}
					drawBody();
				}
			}, [ state.livePaused ? _('Resume') : _('Pause') ]);

			var barKids = [ searchEl, protoSel, devSel, E('label', { 'class': 'vx-flows-check' }, [ openCb, _('Only open') ]), pauseBtn ];
			if (state.livePaused && state.livePending.length)
				barKids.push(E('span', { 'class': 'vx-tag' }, [ _('%d new').format(state.livePending.length) ]));

			box.appendChild(E('div', { 'class': 'vx-flows-bar' }, barKids));

			if (!state.liveLoaded) {
				box.appendChild(E('div', { 'class': 'vx-skel' }));
				return box;
			}

			var cols = [
				{ key: 'first', label: _('First seen'), num: true },
				{ key: 'name', label: _('Device') },
				{ key: 'host', label: _('Destination'), sort: function(r) { return r.host || r.rip || ''; } },
				{ key: 'app', label: _('App'), sort: function(r) { return r.app_name || r.app || ''; } },
				{ key: 'owner', label: _('Owner · Country'), sort: function(r) { return (r.owner_name || '') + ' ' + (r.cc || ''); } },
				{ key: 'proto', label: _('Proto') },
				{ key: 'rport', label: _('Port'), num: true },
				{ key: 'sent_total', label: _('Sent'), num: true },
				{ key: 'recv_total', label: _('Received'), num: true },
				{ key: 'rate', label: _('Rate'), num: true, sort: function(r) { return (r.sent || 0) + (r.recv || 0); } },
				{ key: 'age', label: _('Age'), num: true, sort: function(r) { return (r.last || 0) - (r.first || 0); } }
			];

			var filtered = filterLiveRows(state.liveRows, {
				q: state.liveQ, proto: state.liveProto, mac: state.liveMac, openOnly: state.liveOpenOnly
			});
			var sorted = tbl.view(filtered, cols, state.liveSort, null);

			if (!state.liveRows.length) {
				box.appendChild(kit.card(null, [ kit.empty(_('No internet connections yet.')) ]));
				return box;
			}
			if (!sorted.length) {
				box.appendChild(kit.card(null, [ kit.empty(_('Nothing matches.')) ]));
				return box;
			}

			var thead = E('thead', {}, [ E('tr', {}, cols.map(function(c) {
				var btn = E('button', {
					'type': 'button', 'class': 'vx-th-btn',
					'click': function() {
						state.liveSort.desc = state.liveSort.key === c.key ? !state.liveSort.desc : !!c.num;
						state.liveSort.key = c.key;
						drawBody();
					}
				}, [ c.label ]);
				return E('th', {
					'class': c.num ? 'vx-num' : '', 'scope': 'col',
					'aria-sort': state.liveSort.key === c.key ? (state.liveSort.desc ? 'descending' : 'ascending') : 'none'
				}, [ btn ]);
			})) ]);

			var tbody = E('tbody');
			sorted.forEach(function(r) {
				var isOpen = state.expandedKey === r.k;
				var destText = r.host || r.rip || kit.DASH;
				var devLinkOrName = r.mac
					? E('a', { 'class': 'vx-dev vx-sens', 'href': L.url('admin/status/vantage_device') + '#mac=' + encodeURIComponent(r.mac) }, [ r.name || r.mac ])
					: E('span', { 'class': 'vx-sens' }, [ r.name || '' ]);
				var devCell = E('span', { 'class': 'vx-devname' }, [
					devicon.el({ mac: r.mac, name: r.name, vendor: r.vendor, icon: r.icon }, true),
					devLinkOrName
				]);
				var appCell = r.app
					? fk.appChip({ id: r.app, name: r.app_name || r.app }, { host: r.host, colourMode: logoColour() })
					: (r.owner_flags & 1) && r.owner_name
						? E('span', { 'class': 'vx-muted' }, [ _('Content network: %s').format(r.owner_name) ])
						: E('span', { 'class': 'vx-muted' }, [ _('Other') ]);
				var ownerCell = (r.owner_name || r.cc)
					? [ r.owner_name || '', r.cc ? (r.owner_name ? ' · ' : '') + r.cc : '' ].join('')
					: '';
				var rateCell = r.open
					? '\u2191 ' + kit.bits(r.sent || 0) + ' / \u2193 ' + kit.bits(r.recv || 0)
					: '';
				var ageS = Math.max(0, (r.last || 0) - (r.first || 0));

				var tr = E('tr', {
					'class': 'vx-flows-tr',
					'aria-expanded': isOpen ? 'true' : 'false',
					'click': function(ev) {
						if (ev.target && ev.target.tagName === 'A') return;
						state.expandedKey = isOpen ? null : r.k;
						drawBody();
					}
				}, [
					E('td', { 'class': 'vx-num vx-mono' }, [ clockHms(r.first) ]),
					E('td', {}, [ devCell ]),
					E('td', { 'title': r.rip || '' }, [
						E('span', { 'class': 'vx-sens' }, [ destText ]),
						r.host && r.rip ? E('div', { 'class': 'vx-flows-subip vx-mono vx-sens' }, [ r.rip ]) : ''
					]),
					E('td', {}, [ appCell ]),
					E('td', {}, [ ownerCell ]),
					E('td', { 'class': 'vx-mono' }, [ String(r.proto || '').toUpperCase() ]),
					E('td', { 'class': 'vx-num vx-mono' }, [ r.rport != null ? String(r.rport) : '' ]),
					E('td', { 'class': 'vx-num' }, [ kit.bytes(r.sent_total || 0) ]),
					E('td', { 'class': 'vx-num' }, [ kit.bytes(r.recv_total || 0) ]),
					E('td', { 'class': 'vx-num' }, [ rateCell ]),
					E('td', { 'class': 'vx-num' }, [ kit.duration(ageS) ])
				]);
				tbody.appendChild(tr);
				if (isOpen) {
					tbody.appendChild(E('tr', {}, [
						E('td', { 'colspan': '11' }, [ fk.flowDetailNode(r) ])
					]));
				}
			});

			box.appendChild(kit.card(null, [
				E('div', { 'class': 'vx-table-wrap' }, [
					E('table', { 'class': 'vx-table' }, [ thead, tbody ])
				])
			]));
			return box;
		}

		function drawSettings() {
			var box = E('div', { 'class': 'vx-flows-list' });
			var st = state.status || {};
			if (!state.settingsInit) {
				state.settingsInit = true;
				state.dnsSource = (st.dns && st.dns.source) || 'none';
				state.agUrl = st.adguard_url || '';
				state.agUser = st.adguard_user || '';
			}

			var radios = [ 'adguard', 'dnsmasq', 'none' ].map(function(val) {
				var label = val === 'adguard' ? _('AdGuard Home') : val === 'dnsmasq' ? _("Router's DNS log (dnsmasq)") : _('None');
				var inp = E('input', {
					'type': 'radio', 'name': 'vx_dns_src', 'value': val,
					'checked': state.dnsSource === val ? 'checked' : null,
					'change': function() { state.dnsSource = val; state.saveErr = null; state.saveMsg = null; drawBody(); }
				});
				return E('label', {}, [ inp, label ]);
			});

			var formChildren = [
				E('div', { 'class': 'vx-radio-row', 'role': 'radiogroup', 'aria-label': _('Name source') }, radios)
			];

			if (state.dnsSource === 'adguard') {
				var urlInp = E('input', {
					'type': 'text', 'value': state.agUrl, 'placeholder': 'http://192.0.2.11:3000',
					'input': function() { state.agUrl = urlInp.value; }
				});
				var userInp = E('input', {
					'type': 'text', 'value': state.agUser,
					'input': function() { state.agUser = userInp.value; }
				});

				var passControl;
				if (st.has_password && !state.replacePass) {
					passControl = E('div', { 'class': 'vx-flows-bar' }, [
						E('span', { 'class': 'vx-muted' }, [ _('A password is saved') ]),
						E('button', {
							'type': 'button', 'class': 'btn cbi-button',
							'click': function() { state.replacePass = true; drawBody(); }
						}, [ _('Replace') ])
					]);
				}
				else {
					var passInp = E('input', {
						'type': 'password', 'value': state.agPass, 'autocomplete': 'new-password',
						'input': function() { state.agPass = passInp.value; }
					});
					passControl = passInp;
				}

				formChildren.push(E('div', { 'class': 'vx-form' }, [
					E('label', {}, [ _('AdGuard Home URL') ]), urlInp,
					E('label', {}, [ _('User') ]), userInp,
					E('label', {}, [ _('Password') ]), passControl,
					E('span', {}, [ _('Poll interval') ]),
					E('span', { 'class': 'vx-muted' }, [ _('Every %d s (3 s while viewing)').format(st.adguard_poll || 10) ])
				]));
			}
			else if (state.dnsSource === 'dnsmasq') {
				var dmOn = !!st.dnsmasq_log;
				formChildren.push(kit.banner('info',
					_('Query logging turns on dnsmasq logqueries, which restarts DNS for a moment and fills the router in-memory system log faster (older log lines are pushed out sooner).')));
				formChildren.push(E('div', { 'class': 'vx-actions' }, [
					E('button', {
						'type': 'button', 'class': 'btn cbi-button',
						'click': function() {
							callSetDnsmasqLog(!dmOn).then(function() {
								return callStatus();
							}).then(function(next) {
								if (next) state.status = next;
								drawBody();
							});
						}
					}, [ dmOn ? _('Turn dnsmasq query logging off') : _('Turn dnsmasq query logging on') ])
				]));
			}

			var actRow = [
				E('button', {
					'type': 'button', 'class': 'btn cbi-button cbi-button-apply',
					'click': function() {
						state.saveErr = null; state.saveMsg = null;
						callSetDns(state.dnsSource, state.agUrl.trim(), state.agUser.trim(), state.agPass || null).then(function(res) {
							if (res && res.error) {
								state.saveErr = fk.dnsErrorText(res.error);
								drawBody();
								return;
							}
							state.agPass = '';
							state.replacePass = false;
							state.saveMsg = _('Saved.');
							return callStatus().then(function(next) {
								if (next) state.status = next;
								drawBody();
							});
						});
					}
				}, [ _('Save') ])
			];
			if (state.dnsSource !== 'none') {
				actRow.push(E('button', {
					'type': 'button', 'class': 'btn cbi-button',
					'click': function() {
						state.testResult = null;
						callTestDns().then(function(r) {
							state.testResult = r;
							drawBody();
						});
					}
				}, [ _('Test') ]));
			}
			formChildren.push(E('div', { 'class': 'vx-actions' }, actRow));

			if (state.saveErr)
				formChildren.push(kit.banner('err', state.saveErr));
			if (state.saveMsg)
				formChildren.push(kit.banner('ok', state.saveMsg));
			if (state.testResult) {
				var tr = state.testResult;
				if (tr.ok) {
					var parts = [ N_(tr.items || 0, 'Read %d lookup', 'Read %d lookups').format(tr.items || 0) ];
					if (tr.newest_age_s != null) parts.push(_('newest %s ago').format(kit.duration(tr.newest_age_s)));
					parts.push(_('%d %% name a client other than the router').format(tr.client_share || 0));
					formChildren.push(kit.banner('ok', parts.join('; ')));
				}
				else {
					formChildren.push(kit.banner('err', fk.dnsErrorText(tr.error)));
				}
			}

			box.appendChild(kit.card(_('Name source'), formChildren));

			// Status block
			var tb = st.table || {}, dn = st.dns || {}, gs = st.geo || {}, cs = st.cost || {};
			var evText = {
				'on': _('on'),
				'off': _('off'),
				'missing': _('not installed (install conntrack for exact totals of short connections)'),
				'flood': _('paused after high event rate')
			}[st.events] || String(st.events || kit.DASH);
			var geoText = gs.state === 'ok' ? _('ready')
				: gs.state === 'old' ? _('old (rebuild or sync)')
				: gs.state === 'bad' ? _('unreadable')
				: _('not on the router');
			if (gs.built) geoText += ' (' + kit.clock(gs.built) + ')';

			var costParts = [];
			if (cs.cpu_pct != null) costParts.push(_('%s %% CPU').format(String(cs.cpu_pct)));
			if (cs.rss_kb) costParts.push(_('%d MB RAM').format(Math.round(cs.rss_kb / 1024)));
			var kvs = [].concat(
				kit.kv(_('Byte accounting'), st.acct === false ? _('off (nf_conntrack_acct=0)')
					: st.zeroed ? _('too low: another program resets the counters (nlbwmon?)') : _('on')),
				kit.kv(_('Flow offload'), st.offload === 'hw' ? _('hardware') : st.offload === 'sw' ? _('software') : _('none')),
				st.events ? kit.kv(_('Event stream'), evText) : [],
				kit.kv(_('Connection table'), _('%s / %s entries · every %d s · last read %d ms').format(
					kit.count(tb.count || 0), kit.count(tb.max || 0), Math.round((tb.every_ms || 3000) / 1000), tb.last_ms || 0)),
				kit.kv(_('Name cache'), _('%s addresses').format(kit.count(dn.names || 0))),
				kit.kv(_('GeoIP database'), geoText),
				costParts.length ? kit.kv(_('Daemon cost'), costParts.join(' · ')) : []
			);
			var statusKids = [ E('dl', { 'class': 'vx-kvs' }, kvs) ];
			if (dn.source && dn.source !== 'none' && st.no_dns_devices > 0) {
				statusKids.push(E('p', { 'class': 'vx-muted' }, [
					N_(st.no_dns_devices, '%d device looks up nothing through the router (may use encrypted DNS).', '%d devices look up nothing through the router (may use encrypted DNS).').format(st.no_dns_devices)
				]));
			}
			box.appendChild(kit.card(_('Status'), statusKids));

			return box;
		}

		function drawBody() {
			kit.redraw(bodySlot, paintBody);
		}

		/* a poll's redraw: not under an open list */
		function pollBody() {
			if (!kit.heldOpen(bodySlot)) drawBody();
		}

		function paintBody() {
			while (bodySlot.firstChild) bodySlot.removeChild(bodySlot.firstChild);
			if (state.tab === 'live') bodySlot.appendChild(drawLive());
			else if (state.tab === 'settings' && canAdmin) bodySlot.appendChild(drawSettings());
			else bodySlot.appendChild(drawNow());
		}

		function pollLive() {
			var openOnly = state.liveOpenOnly;
			/* the whole list now and then, so what was missed while the tab
			   slept or the service restarted does not stay */
			var whole = !state.livePaused && state.livePolls % LIVE_RESYNC === 0;
			state.livePolls++;
			return L.resolveDefault(callLive(whole ? 0 : state.liveCursor || 0, MAX_LIVE_CLIENT, '', '', openOnly), null).then(function(r) {
				/* asked with the other filter: its cursor would skip rows */
				if (!r || r.error || openOnly !== state.liveOpenOnly) return;
				state.liveLoaded = true;
				if (r.cursor) state.liveCursor = r.cursor;
				if (state.livePaused) {
					state.livePending = mergeLiveRows(dropLiveRows(state.livePending, r.gone), r.rows || [], MAX_LIVE_CLIENT);
					state.liveGone = state.liveGone.concat(r.gone || []);
				}
				else
					state.liveRows = mergeLiveRows(whole && openOnly ? [] : dropLiveRows(state.liveRows, r.gone), r.rows || [], MAX_LIVE_CLIENT);
				if (state.tab === 'live') pollBody();
			});
		}

		drawTabs();
		drawBody();
		if (state.tab === 'live') pollLive();
		/* the counters' first rates: two samples a couple of seconds
		   apart, not a whole poll later */
		if (typeof setTimeout === 'function') {
			var t = setTimeout(function() {
				rates.sample().then(function() { if (state.tab === 'now') pollBody(); });
			}, 2000);
			if (t && t.unref) t.unref();
		}

		poll.add(function() {
			if (typeof document !== 'undefined' && document.hidden) return;
			if (state.tab === 'now') {
				return Promise.all([
					L.resolveDefault(callStatus(), null),
					L.resolveDefault(callDevices(), null),
					rates.sample()
				]).then(function(r) {
					if (r[0] && !r[0].error) state.status = r[0];
					if (r[1] && !r[1].error) state.devices = r[1];
					if (state.tab === 'now') pollBody();
				});
			}
		}, kit.pollSeconds(5));

		poll.add(function() {
			if (typeof document !== 'undefined' && document.hidden) return;
			if (state.tab === 'live') return pollLive();
		}, kit.lowPower() ? 5 : 2);

		if (typeof window !== 'undefined' && window.addEventListener) {
			window.addEventListener('hashchange', function() {
				var t = parseTab(null, canAdmin);
				if (t !== state.tab) setTab(t);
			});
		}

		[ E('h2', {}, [ _('Connections') ]), tabsSlot, bodySlot ].forEach(function(n) { root.appendChild(n); });
		return root;
	},

	/* pure helpers for tests */
	parseTab: parseTab,
	filterDevices: filterDevices,
	mergeLiveRows: mergeLiveRows,
	dropLiveRows: dropLiveRows,
	filterLiveRows: filterLiveRows,
	deviceRows: deviceRows,
	rateTitle: rateTitle,

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
