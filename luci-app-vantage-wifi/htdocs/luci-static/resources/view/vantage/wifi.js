'use strict';
'require view';
'require rpc';
'require poll';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.addons.table as table';
'require vantage.addons.wifi-timeline as timeline';
'require vantage.addons.devicon as devicon';

/* Wi-Fi health and walk test:
   Radios, Devices, Channels and Walk test (Rooms + Timeline).
   DOM built strictly via E() / createElementNS with text nodes. */

var callStatus = rpc.declare({ object: 'luci.vantage.wifi', method: 'status' });
var callRadios = rpc.declare({ object: 'luci.vantage.wifi', method: 'radios' });
var callStations = rpc.declare({ object: 'luci.vantage.wifi', method: 'stations', params: [ 'band', 'host' ] });
var callStation = rpc.declare({ object: 'luci.vantage.wifi', method: 'station', params: [ 'mac' ] });
var callChannels = rpc.declare({ object: 'luci.vantage.wifi', method: 'channels', params: [ 'band' ] });
var callRooms = rpc.declare({ object: 'luci.vantage.wifi', method: 'rooms' });
var callWalkStatus = rpc.declare({ object: 'luci.vantage.wifi', method: 'walk_status' });

var callRoomAdd = rpc.declare({ object: 'luci.vantage.wifi', method: 'room_add', params: [ 'name' ] });
var callRoomRename = rpc.declare({ object: 'luci.vantage.wifi', method: 'room_rename', params: [ 'id', 'name' ] });
var callRoomDelete = rpc.declare({ object: 'luci.vantage.wifi', method: 'room_delete', params: [ 'id' ] });
var callResultDelete = rpc.declare({ object: 'luci.vantage.wifi', method: 'result_delete', params: [ 'id', 'band' ] });
var callWalkStart = rpc.declare({ object: 'luci.vantage.wifi', method: 'walk_start', params: [ 'mac', 'room', 'n' ] });
var callWalkCancel = rpc.declare({ object: 'luci.vantage.wifi', method: 'walk_cancel' });
var callScan = rpc.declare({ object: 'luci.vantage.wifi', method: 'scan', params: [ 'radio' ] });

var WALK_MAC_KEY = 'vx.wifi.walk.mac';
var SVGNS = 'http://www.w3.org/2000/svg';
var RETRY_BUCKETS = [
	{ label: '0-5', lo: 0, hi: 5 },
	{ label: '5-10', lo: 5, hi: 10 },
	{ label: '10-15', lo: 10, hi: 15 },
	{ label: '15-20', lo: 15, hi: 20 },
	{ label: '20-25', lo: 20, hi: 25 },
	{ label: '25-35', lo: 25, hi: 35 },
	{ label: '35+', lo: 35, hi: Infinity }
];
var PHONE_HINT_RE = /\b(iphone|ipad|pixel|galaxy|android|phone|tablet|oneplus|xiaomi|redmi|poco|oppo|vivo|realme|huawei|honor|nothing|fairphone)\b/i;

var wifiCssPromise = null;
function loadCss() {
	if (wifiCssPromise) return wifiCssPromise;
	wifiCssPromise = Promise.all([
		kit.css(),
		fetch(L.resource('vantage/addons/wifi.css') + '?v=' + L.env.resource_version)
			.then(function(r) { return r.ok ? r.text() : ''; })
			.then(function(text) {
				if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
				var sheet = new CSSStyleSheet();
				sheet.replaceSync(text);
				document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
			}).catch(function() {})
	]);
	return wifiCssPromise;
}

/* one order on every unit: 2.4 GHz, 5 GHz, 6 GHz */
function byBand(list) {
	var o = function(r) { var m = String(r.band || '').match(/[\d.]+/); return m ? +m[0] : 99; };
	return list.slice().sort(function(a, b) { return o(a) - o(b); });
}

function svgRoot(cls, viewBox, label) {
	var el = document.createElementNS(SVGNS, 'svg');
	el.setAttribute('class', cls);
	el.setAttribute('viewBox', viewBox);
	el.setAttribute('role', 'img');
	el.setAttribute('aria-label', label);
	keepScale(el, +String(viewBox).split(' ')[2] || 0);
	return el;
}

/* the chart stretches to its card; text and dots keep their size on
   screen: --vx-k is viewBox units per pixel, which the CSS multiplies */
function keepScale(el, vbw) {
	if (!vbw || typeof ResizeObserver !== 'function') return;
	new ResizeObserver(function(ent) {
		var w = ent[0] && ent[0].contentRect.width;
		if (w > 0) el.style.setProperty('--vx-k', (vbw / w).toFixed(3));
	}).observe(el);
}

function svgLine(cls, x1, x2, y1, y2) {
	var el = document.createElementNS(SVGNS, 'line');
	el.setAttribute('class', cls);
	el.setAttribute('x1', String(x1));
	el.setAttribute('x2', String(x2));
	el.setAttribute('y1', String(y1));
	el.setAttribute('y2', String(y2));
	return el;
}

function svgRect(cls, x, y, w, h, rx) {
	var el = document.createElementNS(SVGNS, 'rect');
	el.setAttribute('class', cls);
	el.setAttribute('x', String(x));
	el.setAttribute('y', String(y));
	el.setAttribute('width', String(w));
	el.setAttribute('height', String(h));
	if (rx != null) el.setAttribute('rx', String(rx));
	return el;
}

function svgText(cls, x, y, anchor, str) {
	var el = document.createElementNS(SVGNS, 'text');
	el.setAttribute('class', cls);
	el.setAttribute('x', String(x));
	el.setAttribute('y', String(y));
	if (anchor) el.setAttribute('text-anchor', anchor);
	el.appendChild(document.createTextNode(String(str)));
	return el;
}

function bandLabel(b) {
	return { '2g': _('2.4 GHz'), '5g': _('5 GHz'), '6g': _('6 GHz') }[b] || (b ? String(b) : kit.DASH);
}

function hostLabel(h) {
	return h === 'router' ? _('This router') : (h || kit.DASH);
}

function verdictWord(v) {
	return {
		excellent: _('Excellent'),
		good: _('Good'),
		fair: _('Fair'),
		poor: _('Weak')
	}[v] || kit.DASH;
}

function verdictOf(dbm) {
	if (dbm == null || !isFinite(+dbm)) return null;
	if (dbm >= -55) return 'excellent';
	if (dbm >= -67) return 'good';
	if (dbm >= -75) return 'fair';
	return 'poor';
}

function formatChannel(r) {
	if (!r || r.channel == null) return kit.DASH;
	if (r.from != null && r.to != null && r.to > r.from)
		return '%d (%d–%d)'.format(r.channel, r.from, r.to);
	return String(r.channel);
}

function formatMode(s) {
	var parts = [];
	if (s.gen) parts.push(_('Wi-Fi %d').format(s.gen));
	if (s.width) parts.push(_('%d MHz').format(s.width));
	if (s.nss) parts.push('%dx%d'.format(s.nss, s.nss));
	return parts.length ? parts.join(' · ') : kit.DASH;
}

function fmtPhy(kbit) {
	if (kbit == null || kbit <= 0) return kit.DASH;
	if (kit.fmt && kit.fmt.phyRate) return kit.fmt.phyRate(kbit);
	return kit.bits(kbit * 1000);
}

function fmtRates(rx, tx) {
	if (kit.fmt && kit.fmt.rates) return kit.fmt.rates(rx, tx);
	if (rx === 0 && tx === 0) return _('idle');
	return '↓ ' + kit.bits(rx) + '  ↑ ' + kit.bits(tx);
}

function fmtN(n, one, many) {
	if (kit.fmt && kit.fmt.N_) return kit.fmt.N_(n, one, many);
	return N_(n, one, many);
}

function formatPhyPair(txKbit, rxKbit) {
	if (txKbit == null && rxKbit == null) return kit.DASH;
	var tx = txKbit != null ? fmtPhy(txKbit) : kit.DASH;
	var rx = rxKbit != null ? fmtPhy(rxKbit) : kit.DASH;
	return tx + ' / ' + rx;
}

function labels() {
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

function healthLine(r) {
	if (!r) return _('Healthy.');
	if (r.ap_state && r.ap_state !== 'ok')
		return _('Access point is not reporting.');
	if (r.busy_pct != null && r.busy_pct >= 70)
		return _('Channel very busy (%d %): devices will be slower.').format(Math.round(r.busy_pct));
	if (r.weak > 0)
		return fmtN(r.weak, '%d device has a weak signal.', '%d devices have a weak signal.').format(r.weak);
	if (r.retries_over > 0)
		return fmtN(r.retries_over, 'Retries high on %d device.', 'Retries high on %d devices.').format(r.retries_over);
	return _('Healthy.');
}

function apMissingCell() {
	return E('span', {
		'class': 'vx-muted',
		'title': _('This access point\'s report does not include it.')
	}, [ kit.DASH ]);
}

function stripLayout(stations, weakDbm) {
	var weak = weakDbm != null ? weakDbm : -72;
	var pts = (stations || []).filter(function(s) {
		var sig = s.signal_avg != null ? s.signal_avg : s.signal;
		return sig != null;
	}).map(function(s) {
		var sig = s.signal_avg != null ? s.signal_avg : s.signal;
		return { sta: s, sig: Math.max(-90, Math.min(-30, sig)), rawSig: sig, row: 0 };
	}).sort(function(a, b) { return a.sig - b.sig; });

	var stacks = [];
	pts.forEach(function(p) {
		var row = 0;
		for (var i = 0; i < stacks.length; i++) {
			if (Math.abs(stacks[i].sig - p.sig) <= 2 && stacks[i].row === row)
				row++;
		}
		p.row = row;
		stacks.push(p);
	});
	return { weak: weak, pts: pts };
}

/* who is on a radio: a row per device, weakest first (what needs
   attention leads), its maker's logo, signal as a bar in the verdict's
   colour, link speed, and retries only when they are a problem */
var LIST_MAX = 6;
function renderStationList(stations) {
	var rows = (stations || []).map(function(s) {
		var sig = s.signal_avg != null ? s.signal_avg : s.signal;
		return { s: s, sig: sig, v: s.verdict || verdictOf(sig) || 'good' };
	}).sort(function(a, b) {
		return (a.sig == null) - (b.sig == null) || (a.sig - b.sig);
	});
	if (!rows.length)
		return E('div', { 'class': 'vx-wifi-stalist vx-wifi-stalist-empty' }, [ E('span', { 'class': 'vx-muted' }, [ _('No devices connected') ]) ]);

	var row = function(x) {
		var s = x.s, pct = x.sig == null ? 0 : Math.max(4, Math.min(100, (x.sig + 90) / 60 * 100));
		var retry = s.retries_pct != null && s.retries_pct > 15;
		return E('a', {
			'class': 'vx-wifi-sta is-' + x.v,
			'href': s.mac ? L.url('admin/status/vantage_device') + '#mac=' + encodeURIComponent(s.mac) : null,
			'title': [ s.name || s.mac, s.vendor, s.tx_rate ? fmtPhy(s.tx_rate) : null ].filter(Boolean).join(' · ')
		}, [
			devicon.el({ mac: s.mac, name: s.name, vendor: s.vendor, icon: s.icon }, true),
			E('span', { 'class': 'vx-wifi-sta-name' }, [ s.name || s.mac || kit.DASH ]),
			E('span', { 'class': 'vx-wifi-sta-warn' }, retry ? [ _('%d %% retries').format(Math.round(s.retries_pct)) ] : []),
			E('span', { 'class': 'vx-wifi-sta-bar' }, [ E('span', { 'style': 'width:' + pct.toFixed(0) + '%' }) ]),
			E('span', { 'class': 'vx-wifi-sta-dbm' }, [ x.sig != null ? kit.dbm(x.sig) : kit.DASH ]),
			E('span', { 'class': 'vx-wifi-sta-rate' }, [ s.tx_rate ? fmtPhy(s.tx_rate) : '' ])
		]);
	};

	var list = E('div', { 'class': 'vx-wifi-stalist' }, rows.slice(0, LIST_MAX).map(row));
	if (rows.length > LIST_MAX) {
		var more = E('button', { 'type': 'button', 'class': 'vx-linkbtn vx-wifi-more' }, [
			_('Show %d more').format(rows.length - LIST_MAX)
		]);
		more.addEventListener('click', function() {
			rows.slice(LIST_MAX).forEach(function(x) { list.insertBefore(row(x), more); });
			more.remove();
		});
		list.appendChild(more);
	}
	return list;
}

function renderSignalStrip(stations, weakDbm) {
	var lay = stripLayout(stations, weakDbm);
	var W = 500, pad = 16, pw = W - pad * 2;
	var maxRow = 0;
	lay.pts.forEach(function(p) { if (p.row > maxRow) maxRow = p.row; });
	var baseY = 26 + maxRow * 12;
	var H = baseY + 20;
	var xOf = function(dbm) { return pad + Math.round((dbm - (-90)) / 60 * pw * 10) / 10; };

	var svg = svgRoot('vx-wifi-svg', '0 0 ' + W + ' ' + H, _('Signal distribution across connected devices'));

	var wx = xOf(Math.max(-90, Math.min(-30, lay.weak)));
	svg.appendChild(svgRect('vx-wifi-strip-zone', pad, 6, Math.max(0, wx - pad), baseY - 6));
	svg.appendChild(svgLine('vx-wifi-strip-axis', pad, W - pad, baseY, baseY));

	[ -80, -70, -60, -50, -40 ].forEach(function(dbm) {
		var x = xOf(dbm);
		svg.appendChild(svgLine('vx-wifi-strip-axis', x, x, baseY, baseY + 4));
		svg.appendChild(svgText('vx-wifi-strip-label', x, baseY + 15, 'middle', String(dbm)));
	});

	lay.pts.forEach(function(p) {
		var cx = xOf(p.sig), cy = baseY - 8 - p.row * 12;
		var v = p.sta.verdict || verdictOf(p.rawSig) || 'good';
		var tip = (p.sta.name || p.sta.mac) + ' · ' + kit.dbm(p.rawSig) + (p.sta.tx_rate ? ' · ' + fmtPhy(p.sta.tx_rate) : '');
		var c = document.createElementNS(SVGNS, 'circle');
		c.setAttribute('cx', String(cx));
		c.setAttribute('cy', String(cy));
		c.setAttribute('r', '4.5');
		c.setAttribute('tabindex', '0');
		c.setAttribute('role', 'button');
		c.setAttribute('aria-label', tip);
		c.setAttribute('class', 'vx-wifi-strip-dot vx-wifi-dot-' + v);
		var ttl = document.createElementNS(SVGNS, 'title');
		ttl.appendChild(document.createTextNode(tip));
		c.appendChild(ttl);
		c.addEventListener('click', function() {
			if (p.sta.mac) window.location.href = L.url('admin/status/vantage_device') + '#mac=' + encodeURIComponent(p.sta.mac);
		});
		svg.appendChild(c);
	});

	return svg;
}

function retryBuckets(stations) {
	var out = RETRY_BUCKETS.map(function(b) {
		return { label: b.label, lo: b.lo, hi: b.hi, items: [] };
	});
	var over = 0;
	(stations || []).forEach(function(s) {
		if (s.retries_pct == null) return;
		var pct = +s.retries_pct;
		if (pct > 15) over++;
		for (var i = 0; i < out.length; i++) {
			if (pct >= out[i].lo && pct < out[i].hi) {
				out[i].items.push(s);
				break;
			}
		}
	});
	return { buckets: out, over: over };
}

function stationFilter(stations, f) {
	return (stations || []).filter(function(s) {
		if (f.band && f.band !== 'all' && s.band !== f.band) return false;
		if (f.host && f.host !== 'all' && s.host !== f.host) return false;
		if (f.weakOnly) {
			var weak = s.verdict === 'poor' || s.verdict === 'fair';
			var retry = s.retries_pct != null && s.retries_pct > 15;
			if (!weak && !retry) return false;
		}
		return true;
	});
}

function hintText(h) {
	if (!h || !h.kind) return '';
	var a = h.args || {};
	if (h.kind === 'cochannel')
		return _('Two of your radios share channel %d (%s).').format(a.ch, (a.hosts || []).map(hostLabel).join(', '));
	if (h.kind === 'overlap')
		return _('Your %s radios overlap on %d–%d.').format(bandLabel(a.band), a.from, a.to);
	if (h.kind === 'crowded') {
		var list = (a.better || []).map(function(c) { return String(c); }).join(', ');
		return _('%d networks nearby on channel %d; channels %s have fewer.').format(a.count, a.ch, list);
	}
	return '';
}

function adviceText(a) {
	if (!a || !a.kind) return '';
	var args = a.args || {};
	if (a.kind === 'fast_5g')
		return _('Fast 5 GHz here. Nothing to change.');
	if (a.kind === 'use_2g') {
		var base = _('5 GHz is weak here (%d dBm) but 2.4 GHz holds up (%d dBm). Devices that stay in this room do better on 2.4 GHz.').format(args.dbm5, args.dbm2);
		if (args.ssid_2g)
			base += ' ' + _('Use the 2.4 GHz network "%s".').format(args.ssid_2g);
		return base;
	}
	if (a.kind === 'both_weak')
		return _('Both bands are weak here. The strongest you reached was %d dBm (%s). Moving an access point closer, or adding one, would help.').format(args.best_dbm, bandLabel(args.best_band));
	if (a.kind === 'high_retries')
		return _('Signal is fine but many frames are resent (%d %%): likely interference on channel %d. Try another channel under Channels.').format(args.retries_pct, args.ch);
	if (a.kind === 'measure_other')
		return args.missing_band === '2g'
			? _('Measure 2.4 GHz here too: connect the phone to a 2.4 GHz-only network for the test.')
			: _('Measure 5 GHz here too: connect the phone to a 5 GHz network for the test.');
	return _('Not measured yet.');
}

/* what the room test's all-AP scan says: the best access point of a room and
   whether the phone sat on a clearly weaker one of the same band */
function scanSummary(scan) {
	var best = null, used = null;
	((scan && scan.aps) || []).forEach(function(a) {
		if (a.dbm == null) return;
		if (a.host === scan.on && a.band === scan.on_band) used = a;
		/* 5 GHz wins while it is good: the stronger 2.4 GHz is the slower one */
		var rank = function(x) { return (x.band !== '2g' && x.dbm >= -67 ? 1000 : 0) + x.dbm; };
		if (!best || rank(a) > rank(best)) best = a;
	});
	var gain = (best && used && best !== used && best.band === used.band) ? Math.round(best.dbm - used.dbm) : 0;
	return { best: best, used: used, gain: gain >= 8 ? gain : 0 };
}

function scanNote(scan) {
	if (!scan) return '';
	if (scan.state === 'running') return _('Asking the phone about every access point: %d of %d').format(scan.got || 0, scan.total || 0);
	if (scan.state === 'unsupported') return _('This device cannot report other access points (no 802.11k beacon reports).');
	if (scan.state === 'no_answer') return _('The device did not answer the scan of all access points. Keep its screen on and try again.');
	if (scan.state === 'unavailable') return _('The scan of all access points needs the Roaming add-on.');
	return '';
}

function summaryText(sum) {
	if (!sum || !sum.total) return _('Add rooms to measure Wi-Fi coverage around the home.');
	var unmeas = sum.total - sum.measured;
	var txt = _('%d of %d rooms get a good 5 GHz signal').format(sum.good5, sum.total);
	if (unmeas > 0) txt += '; ' + fmtN(unmeas, '%d not measured', '%d not measured').format(unmeas);
	return txt + '.';
}

function sortWalkDevices(stations) {
	var seen = {};
	var list = [];
	(stations || []).forEach(function(s) {
		if (!s.mac || seen[s.mac]) return;
		seen[s.mac] = true;
		list.push(s);
	});
	var isPhone = function(s) { return PHONE_HINT_RE.test(String(s.name || '')); };
	list.sort(function(a, b) {
		var pa = isPhone(a) ? 0 : 1, pb = isPhone(b) ? 0 : 1;
		if (pa !== pb) return pa - pb;
		return String(a.name || a.mac).localeCompare(String(b.name || b.mac));
	});
	return list;
}

function apStateBadge(state) {
	if (state === 'ok')
		return E('span', { 'class': 'vx-wifi-badge vx-wifi-badge-ok' }, [ _('Reporting') ]);
	if (state === 'offline')
		return E('span', { 'class': 'vx-wifi-badge vx-wifi-badge-err' }, [ _('Not reporting: timeout') ]);
	if (state === 'error')
		return E('span', { 'class': 'vx-wifi-badge vx-wifi-badge-err' }, [ _('Not reporting: error') ]);
	return E('span', { 'class': 'vx-wifi-badge vx-wifi-badge-warn' }, [ _('Waiting for report') ]);
}

function renderRadioCard(r, stationsForRadio) {
	var isAp = r.source === 'ap';
	var apOffline = isAp && r.ap_state && r.ap_state !== 'ok';
	var med = r.signal_median;
	var medVerdict = verdictOf(med);
	var hasRate = !!(r.rate && (r.rate.rx != null || r.rate.tx != null));
	var rateNode = hasRate
		? E('span', { 'class': 'vx-wifi-nowrap' }, [
			'↓ ' + kit.bits(r.rate.rx),
			E('br'),
			'↑ ' + kit.bits(r.rate.tx)
		])
		: (isAp ? apMissingCell() : kit.DASH);

	var statCell = function(label, val, sub) {
		return E('div', { 'class': 'vx-wifi-stat' }, [
			E('div', { 'class': 'vx-wifi-stat-k' }, [ label ]),
			E('div', { 'class': 'vx-wifi-stat-v' }, [ val ]),
			sub ? E('div', { 'class': 'vx-wifi-stat-sub' }, [ sub ]) : ''
		]);
	};

	var busyNode;
	if (r.busy_pct != null) {
		busyNode = E('div', {}, [
			E('span', {}, [ kit.pct(Math.round(r.busy_pct)) ]),
			E('div', { 'class': 'vx-wifi-meter' }, [
				E('div', { 'class': 'vx-wifi-meter-fill', 'style': 'width:' + Math.max(0, Math.min(100, Math.round(r.busy_pct))) + '%' })
			])
		]);
	} else {
		busyNode = isAp ? apMissingCell() : kit.DASH;
	}

	var medNode = med != null
		? E('span', { 'class': medVerdict ? ('vx-wifi-v-' + medVerdict) : '' }, [
			E('span', { 'class': 'vx-wifi-dot' }),
			kit.dbm(Math.round(med))
		])
		: kit.DASH;

	/* an access point's report leaves some figures out: show only what is known */
	var known = function(v) { return !isAp || v != null; };
	var stats = [];
	if (!apOffline || r.channel != null) stats.push(statCell(_('Channel'), formatChannel(r)));
	if (known(r.width)) stats.push(statCell(_('Width'), r.width != null ? _('%d MHz').format(r.width) : kit.DASH));
	if (known(r.txpower)) stats.push(statCell(_('Power'), r.txpower != null ? _('%d dBm').format(r.txpower) : kit.DASH));
	stats.push(statCell(_('Devices'), kit.count(r.clients)));
	if (!apOffline || med != null) stats.push(statCell(_('Median signal'), medNode));
	if (known(r.busy_pct)) stats.push(statCell(_('Busy'), busyNode, r.tx_pct != null ? _('of which this radio sending: %d\u00a0%').format(Math.round(r.tx_pct)) : null));
	if (!apOffline || hasRate) stats.push(statCell(_('Traffic now'), rateNode));
	var grid = E('div', { 'class': 'vx-wifi-stats' }, stats);

	var health = healthLine(r), ok = health === _('Healthy.');
	var kids = [
		E('div', { 'class': 'vx-wifi-card-head' }, [
			E('span', { 'class': 'vx-wifi-card-band' }, [ r.band ? bandLabel(r.band) : _('Access point') ]),
			(r.ssids && r.ssids.length) ? E('span', { 'class': 'vx-wifi-card-ssids vx-sens' }, [ r.ssids.join(', ') ]) : '',
			E('span', { 'class': 'vx-wifi-health ' + (apOffline ? 'is-err' : ok ? 'is-ok' : 'is-warn') }, [ apOffline ? _('Not reporting') : ok ? _('Healthy') : health.replace(/\.$/, '') ])
		]),
		grid
	];

	if (!apOffline)
		kids.push(renderStationList(stationsForRadio));
	else
		kids.push(E('div', { 'class': 'vx-wifi-stalist vx-wifi-stalist-empty' }, [ E('span', { 'class': 'vx-muted' }, [ _('No live readings while access point is offline.') ]) ]));

	return kit.card(null, kids, 'vx-wifi-radio-card');
}

function renderChannelAxis(chData, hostRadios, onScan, canScan, scanBusy) {
	var channels = (chData && chData.channels) || [];
	var own = (chData && chData.own) || [];
	var neighbours = (chData && chData.neighbours) || [];

	if (!channels.length) {
		var seen = {};
		own.forEach(function(o) { seen[o.primary] = true; });
		neighbours.forEach(function(n) { seen[n.ch] = true; });
		channels = Object.keys(seen).map(function(c) { return { ch: +c, dfs: false, enabled: true }; })
			.sort(function(a, b) { return a.ch - b.ch; });
	}
	if (!channels.length)
		return kit.empty(_('No channel data reported for this band.'));

	var W = 920, pad = 20, pw = W - pad * 2;
	var n = channels.length;
	var step = pw / n;
	var idxOf = {};
	channels.forEach(function(c, i) { idxOf[c.ch] = i; });
	var xCenter = function(ch) {
		var i = idxOf[ch];
		if (i != null) return pad + (i + 0.5) * step;
		var best = 0;
		for (var k = 1; k < n; k++)
			if (Math.abs(channels[k].ch - ch) < Math.abs(channels[best].ch - ch)) best = k;
		return pad + (best + 0.5) * step;
	};

	var nbCounts = {};
	neighbours.forEach(function(nb) { nbCounts[nb.ch] = (nbCounts[nb.ch] || 0) + 1; });

	var ownH = Math.max(1, own.length) * 28;
	var H = ownH + 58;
	var bandVar = chData.band === '2g' ? 'var(--vt-b2, var(--vt-chart-2))' : chData.band === '6g' ? 'var(--vt-b6, var(--vt-chart-4))' : 'var(--vt-b5, var(--vt-chart-3))';
	var svg = svgRoot('vx-wifi-svg', '0 0 ' + W + ' ' + H, _('Wi-Fi channel map for %s').format(bandLabel(chData.band)));
	svg.setAttribute('style', '--vx-band-col:' + bandVar);

	// Own radio spans
	own.forEach(function(o, row) {
		var y = 6 + row * 28;
		var fromX = xCenter(o.from != null ? o.from : o.primary) - step * 0.42;
		var toX = xCenter(o.to != null ? o.to : o.primary) + step * 0.42;
		var boxW = Math.max(step * 0.84, toX - fromX);
		var isAp = o.source === 'ap';
		var dashed = isAp && !o.width;
		svg.appendChild(svgRect(
			(isAp ? 'vx-wifi-ch-ap' : 'vx-wifi-ch-own') + (dashed ? ' vx-wifi-ch-dashed' : ''),
			fromX, y, boxW, 22, 6
		));
		var px = xCenter(o.primary) - step * 0.35;
		svg.appendChild(svgRect('vx-wifi-ch-pri', px, y + 2, step * 0.7, 18, 4));
		var lbl = hostLabel(o.host) + ' · ch ' + o.primary;
		var fits = boxW >= lbl.length * 6.4 + 14;
		if (fits)
			svg.appendChild(svgText('vx-wifi-ch-lbl', fromX + 8, y + 15, null, lbl));
		else if (fromX + boxW + lbl.length * 6.4 + 10 < W - pad)
			svg.appendChild(svgText('vx-wifi-ch-lbl', fromX + boxW + 6, y + 15, null, lbl));
		else
			svg.appendChild(svgText('vx-wifi-ch-lbl', fromX - 6, y + 15, 'end', lbl));
	});

	// Channel axis + DFS + neighbour count badges
	var axisY = ownH + 16;
	svg.appendChild(svgLine('vx-wifi-strip-axis', pad, W - pad, axisY, axisY));
	channels.forEach(function(c, i) {
		var cx = pad + (i + 0.5) * step;
		svg.appendChild(svgText('vx-wifi-strip-label', cx, axisY + 14, 'middle', String(c.ch)));
		if (c.dfs)
			svg.appendChild(svgText('vx-wifi-ch-dfs', cx, axisY + 25, 'middle', _('radar')));
		var cnt = nbCounts[c.ch] || 0;
		if (cnt > 0) {
			svg.appendChild(svgRect('vx-wifi-ch-nb-badge', cx - 9, axisY + 27, 18, 13, 6));
			svg.appendChild(svgText('vx-wifi-ch-nb-txt', cx, axisY + 37, 'middle', String(cnt)));
		}
	});

	var scanRow = E('div', { 'class': 'vx-actions', 'style': 'justify-content:space-between' }, [
		E('span', { 'class': 'vx-muted' }, [
			chData.scan_at != null ? _('Last scan: %s').format(kit.ago(chData.scan_at)) : _('Not scanned yet.')
		])
	]);

	if (canScan) {
		var btns = E('div', { 'class': 'vx-actions' });
		(hostRadios || []).filter(function(r) { return r.source === 'local' && r.band === chData.band; }).forEach(function(r) {
			btns.appendChild(E('button', {
				'type': 'button',
				'class': 'btn cbi-button',
				'disabled': scanBusy[r.id] ? 'disabled' : null,
				'click': function() { onScan(r.id); }
			}, [ _('Scan now (%s)').format(bandLabel(r.band)) ]));
		});
		if (btns.firstChild) scanRow.appendChild(btns);
	}

	var legend = E('div', { 'class': 'vx-wifi-legend', 'style': '--vx-band-col:' + bandVar }, [
		E('span', { 'class': 'vx-wifi-leg-item' }, [ E('span', { 'class': 'vx-wifi-ch-sw', 'aria-hidden': 'true' }), _('This router') ]),
		E('span', { 'class': 'vx-wifi-leg-item' }, [ E('span', { 'class': 'vx-wifi-ch-sw vx-wifi-ch-sw-ap', 'aria-hidden': 'true' }), _('Access point') ]),
		E('span', { 'class': 'vx-wifi-leg-item' }, [ E('span', { 'class': 'vx-wifi-ch-nb-pill', 'aria-hidden': 'true' }, [ 'n' ]), _('Nearby networks') ])
	]);

	return E('div', { 'class': 'vx-wifi-ch-axis' }, [ svg, legend, scanRow ]);
}

function renderWalkScale(sig, readings) {
	var W = 900, H = 42, pad = 16, pw = W - pad * 2;
	var xOf = function(dbm) {
		var c = Math.max(-90, Math.min(-30, dbm));
		return pad + Math.round((c - (-90)) / 60 * pw * 10) / 10;
	};
	var svg = svgRoot('vx-wifi-svg', '0 0 ' + W + ' ' + H, _('Signal strength scale'));
	var defs = document.createElementNS(SVGNS, 'defs');
	var cp = document.createElementNS(SVGNS, 'clipPath');
	var cpId = 'vx-walk-track-' + Math.random().toString(36).slice(2, 8);
	cp.setAttribute('id', cpId);
	cp.appendChild(svgRect('', pad, 6, pw, 18, 9));
	defs.appendChild(cp);
	svg.appendChild(defs);

	var grp = document.createElementNS(SVGNS, 'g');
	grp.setAttribute('clip-path', 'url(#' + cpId + ')');
	var zones = [
		[ -90, -75, 'vx-walk-zone-poor' ],
		[ -75, -67, 'vx-walk-zone-fair' ],
		[ -67, -55, 'vx-walk-zone-good' ],
		[ -55, -30, 'vx-walk-zone-exc' ]
	];
	zones.forEach(function(z) {
		var x1 = xOf(z[0]), x2 = xOf(z[1]);
		grp.appendChild(svgRect(z[2], x1, 6, x2 - x1, 18));
	});
	svg.appendChild(grp);
	(readings || []).forEach(function(r) {
		var tx = xOf(r[1]);
		svg.appendChild(svgLine('vx-walk-tick', tx, tx, 8, 22));
	});
	if (sig != null) {
		var nx = xOf(sig);
		svg.appendChild(svgLine('vx-walk-needle', nx, nx, 3, 27));
	}
	[ -80, -70, -60, -50, -40 ].forEach(function(dbm) {
		var lx = xOf(dbm);
		svg.appendChild(svgText('vx-wifi-strip-label', lx, 40, 'middle', String(dbm)));
	});
	return svg;
}

function renderRoomsChart(rooms) {
	if (!rooms || !rooms.length) return kit.empty(_('No rooms added yet.'));
	var has6 = rooms.some(function(r) { return r.results && r.results['6g']; });
	var bands = has6 ? [ '2g', '5g', '6g' ] : [ '2g', '5g' ];
	var W = 900, H = 175, padL = 36, padR = 12, padT = 12, padB = 34;
	var pw = W - padL - padR, ph = H - padT - padB;
	var yOf = function(dbm) {
		var c = Math.max(-90, Math.min(-30, dbm));
		return padT + Math.round((-30 - c) / 60 * ph * 10) / 10;
	};
	var svg = svgRoot('vx-wifi-svg', '0 0 ' + W + ' ' + H, _('Room signal comparison chart'));
	[ -30, -55, -67, -75, -90 ].forEach(function(dbm) {
		var y = yOf(dbm);
		svg.appendChild(svgLine(dbm === -67 ? 'vx-walk-thresh' : 'vx-chart-grid', padL, W - padR, y, y));
		svg.appendChild(svgText('vx-wifi-strip-label', padL - 4, y + 3, 'end', String(dbm)));
	});

	var colW = pw / rooms.length;
	var barW = Math.min(20, (colW - 10) / bands.length);
	rooms.forEach(function(rm, idx) {
		var cx = padL + (idx + 0.5) * colW;
		var startX = cx - (bands.length * barW + (bands.length - 1) * 4) / 2;
		bands.forEach(function(b, bi) {
			var res = rm.results && rm.results[b];
			var bx = startX + bi * (barW + 4);
			if (res && res.median != null) {
				var topY = yOf(res.median);
				svg.appendChild(svgRect('vx-wifi-bar-' + b, bx, topY, barW, Math.max(2, padT + ph - topY), 3));
			} else {
				svg.appendChild(svgRect('vx-chart-gap', bx, padT + ph - 6, barW, 6, 3));
			}
		});
		svg.appendChild(svgText('vx-wifi-strip-label', cx, padT + ph + 15, 'middle', rm.name.length > 18 ? rm.name.substring(0, 17) + '…' : rm.name));
	});
	var legend = E('div', { 'class': 'vx-wifi-legend' }, bands.map(function(b) {
		return E('span', { 'class': 'vx-wifi-leg-item' }, [
			E('span', { 'class': 'vx-wifi-leg-sw vx-wifi-leg-' + b, 'aria-hidden': 'true' }),
			bandLabel(b)
		]);
	}).concat([
		E('span', { 'class': 'vx-muted' }, [ _('Dashed line: −67 dBm (good 5 GHz)') ])
	]));
	return E('div', { 'style': 'display:flex;flex-direction:column;gap:var(--vt-sp-2,.5rem)' }, [ svg, legend ]);
}

return view.extend({
	title: _('Wi-Fi health'),

	bandLabel: bandLabel,
	hostLabel: hostLabel,
	verdictWord: verdictWord,
	verdictOf: verdictOf,
	formatChannel: formatChannel,
	formatMode: formatMode,
	healthLine: healthLine,
	hintText: hintText,
	adviceText: adviceText,
	summaryText: summaryText,
	sortWalkDevices: sortWalkDevices,
	scanSummary: scanSummary,
	stationFilter: stationFilter,
	retryBuckets: retryBuckets,
	stripLayout: stripLayout,

	load: function() {
		var hp = kit.hashParams();
		var tab = hp.tab || 'radios';
		return Promise.all([
			acl.load(),
			loadCss(),
			L.resolveDefault(callStatus(), null),
			L.resolveDefault(callRadios(), { radios: [] }),
			L.resolveDefault(callStations('', ''), { stations: [], total: 0 }),
			L.resolveDefault(callRooms(), { rooms: [], summary: { good5: 0, good2: 0, measured: 0, total: 0 }, saved: {} }),
			L.resolveDefault(callWalkStatus(), { state: 'idle' }),
			tab
		]);
	},

	render: function(data) {
		var status = data[2];
		var radiosData = data[3] || { radios: [] };
		var stationsData = data[4] || { stations: [], total: 0 };
		var roomsData = data[5] || { rooms: [], summary: {}, saved: {} };
		var walkData = data[6] || { state: 'idle' };
		var activeTab = data[7] || 'radios';
		if ([ 'radios', 'devices', 'channels', 'walk' ].indexOf(activeTab) < 0)
			activeTab = 'radios';

		var root = E('div', { 'class': 'vx-app vx-wifi' }, [ nav.head('wifi') ]);
		kit.applyPrivate(root);

		if (!status || status.error) {
			root.appendChild(kit.banner('warn', _('Wi-Fi monitoring is not available right now (is vantage-netd running?).')));
			return root;
		}

		var lb = labels();
		var state = {
			tab: activeTab,
			status: status,
			radios: byBand(radiosData.radios || []),
			stations: stationsData.stations || [],
			rooms: roomsData,
			walk: walkData,
			walkMode: 'rooms',
			walkMac: null,
			walkStation: null,
			selectedRoom: (roomsData.rooms && roomsData.rooms[0]) ? roomsData.rooms[0].id : null,
			devFilter: { band: 'all', host: 'all', weakOnly: false },
			chBand: '5g',
			chData: null,
			scanBusy: {},
			banner: null
		};

		try {
			state.walkMac = kit.normMac(window.localStorage && window.localStorage.getItem(WALK_MAC_KEY));
		} catch (e) {}

		var pickInitialBand = function() {
			var bands = {};
			state.radios.forEach(function(r) { if (r.band) bands[r.band] = true; });
			if (bands['5g']) return '5g';
			if (bands['2g']) return '2g';
			if (bands['6g']) return '6g';
			return '5g';
		};
		state.chBand = pickInitialBand();

		var tabsBar = E('div', { 'class': 'vx-wifi-tabs', 'role': 'tablist' });
		var body = E('div', { 'class': 'vx-wifi-body' });
		var bannerSlot = E('div');
		var tlInstance = null;

		var devicesTable = table.create({
			columns: [
				{ key: 'name', label: _('Device'), cls: 'vx-wifi-nowrap', render: function(s) {
					return E('span', { 'class': 'vx-devcell' }, [
						devicon.el({ mac: s.mac, name: s.name, vendor: s.vendor, icon: s.icon }, true),
						kit.deviceLink({ mac: s.mac, name: s.name, src: s.src }, lb)
					]);
				} },
				{ key: 'host', label: _('Host'), cls: 'vx-wifi-nowrap', render: function(s) { return kit.sens(hostLabel(s.host)); } },
				{ key: 'band', label: _('Band'), cls: 'vx-wifi-nowrap', render: function(s) { return bandLabel(s.band); } },
				{ key: 'ssid', label: _('SSID'), cls: 'vx-wifi-nowrap', render: function(s) { return s.ssid ? kit.sens(s.ssid) : ''; } },
				{ key: 'signal', label: _('Signal'), num: true, cls: 'vx-wifi-nowrap', sort: function(s) { return s.signal_avg != null ? s.signal_avg : s.signal; },
					render: function(s) {
						var sig = s.signal_avg != null ? s.signal_avg : s.signal;
						if (sig == null) return '';
						var v = s.verdict || verdictOf(sig) || 'good';
						var pct = Math.max(0, Math.min(100, Math.round((sig - (-90)) / 60 * 100)));
						return E('span', { 'class': 'vx-wifi-v-' + v }, [
							E('span', { 'class': 'vx-wifi-sigbar' }, [
								E('span', { 'class': 'vx-wifi-sigbar-fill', 'style': 'width:' + pct + '%' })
							]),
							kit.dbm(sig) + ' · ' + verdictWord(v)
						]);
					}
				},
				{ key: 'tx_rate', label: _('Link'), num: true, cls: 'vx-wifi-nowrap', render: function(s) {
					if (s.tx_rate == null && s.rx_rate == null) return '';
					var tx = s.tx_rate != null ? fmtPhy(s.tx_rate) : kit.DASH;
					var rx = s.rx_rate != null ? fmtPhy(s.rx_rate) : kit.DASH;
					return E('span', {}, [ tx, E('br'), rx ]);
				} },
				{ key: 'gen', label: _('Mode'), cls: 'vx-wifi-nowrap', render: function(s) { return (s.gen || s.width || s.nss) ? formatMode(s) : ''; } },
				{ key: 'retries_pct', label: _('Retries'), num: true, render: function(s) { return s.retries_pct != null ? kit.pct(s.retries_pct, 1) : ''; } },
				{ key: 'failed_pct', label: _('Failed'), num: true, render: function(s) { return s.failed_pct != null ? kit.pct(s.failed_pct, 1) : ''; } },
				{ key: 'airtime_pct', label: _('Airtime'), num: true, render: function(s) { return s.airtime_pct != null ? kit.pct(s.airtime_pct, 1) : ''; } },
				{ key: 'traffic', label: _('Traffic now'), num: true, cls: 'vx-wifi-nowrap', sort: function(s) { return s.rate ? ((s.rate.rx || 0) + (s.rate.tx || 0)) : null; },
					render: function(s) {
						if (!s.rate) return '';
						if (s.rate.rx === 0 && s.rate.tx === 0) return _('idle');
						return E('span', {}, [ '↓ ' + kit.bits(s.rate.rx), E('br'), '↑ ' + kit.bits(s.rate.tx) ]);
					}
				},
				{ key: 'connected_s', label: _('Connected'), num: true, cls: 'vx-wifi-nowrap', render: function(s) { return s.connected_s != null ? kit.duration(s.connected_s) : ''; } }
			],
			search: function(s) { return [ s.name, s.mac, s.ssid, hostLabel(s.host) ].filter(Boolean).join(' '); },
			placeholder: _('Search by name or MAC'),
			empty: _('No Wi-Fi devices connected.'),
			sort: { key: 'signal', desc: false }
		});

		function setBanner(kind, text) {
			state.banner = text ? { kind: kind, text: text } : null;
			while (bannerSlot.firstChild) bannerSlot.removeChild(bannerSlot.firstChild);
			if (state.banner) bannerSlot.appendChild(kit.banner(state.banner.kind, state.banner.text));
		}

		function renderTabs() {
			while (tabsBar.firstChild) tabsBar.removeChild(tabsBar.firstChild);
			[
				[ 'radios', _('Radios') ],
				[ 'devices', _('Devices') ],
				[ 'channels', _('Channels') ],
				[ 'walk', _('Walk test') ]
			].forEach(function(item) {
				tabsBar.appendChild(E('button', {
					'type': 'button',
					'role': 'tab',
					'class': 'vx-wifi-tab',
					'aria-selected': state.tab === item[0] ? 'true' : 'false',
					'click': function() {
						state.tab = item[0];
						try {
							if (item[0] === 'radios') window.location.hash = '#tab=radios';
							else if (item[0] === 'devices') window.location.hash = '#tab=devices';
							else if (item[0] === 'channels') window.location.hash = '#tab=channels';
							else if (item[0] === 'walk') window.location.hash = '#tab=walk';
						} catch (e) {}
						renderTabs();
						paintTab();
						if (item[0] === 'channels' && !state.chData)
							fetchChannels();
					}
				}, [ item[1] ]));
			});
		}

		function fetchChannels() {
			var band = state.chBand;
			return L.resolveDefault(callChannels(band), null).then(function(res) {
				if (res && !res.error && state.chBand === band) {
					state.chData = res;
					if (state.tab === 'channels') paintTab();
				}
			});
		}

		function renderRadiosTab() {
			if (!state.radios.length)
				return [ kit.card(null, [ kit.empty(_('No Wi-Fi radios found.')) ]) ];

			var byRadio = {};
			state.stations.forEach(function(s) {
				(byRadio[s.radio] = byRadio[s.radio] || []).push(s);
			});

			var out = [];
			var localRadios = state.radios.filter(function(r) { return r.source === 'local'; });
			if (localRadios.length) {
				out.push(E('div', { 'class': 'vx-wifi-group-head' }, [
					E('h3', {}, [ _('This router') ])
				]));
				out.push(E('div', { 'class': 'vx-grid' }, localRadios.map(function(r) {
					return renderRadioCard(r, byRadio[r.id] || []);
				})));
			}

			var apGroups = {}, apOrder = [];
			state.radios.filter(function(r) { return r.source === 'ap'; }).forEach(function(r) {
				if (!apGroups[r.host]) {
					apGroups[r.host] = { state: r.ap_state, age: r.age, radios: [] };
					apOrder.push(r.host);
				}
				apGroups[r.host].radios.push(r);
			});

			/* an access point that is simply off takes no room; one that
			   needs a hand (host key, key refused, add-on missing) stays */
			var OFF = { timeout: true, unreachable: true, offline: true };
			apOrder.filter(function(apName) { return !OFF[apGroups[apName].state]; }).forEach(function(apName) {
				var g = apGroups[apName];
				out.push(E('div', { 'class': 'vx-wifi-group-head' }, [
					E('h3', { 'class': 'vx-sens' }, [ apName ]),
					apStateBadge(g.state),
					g.age != null ? E('span', { 'class': 'vx-muted' }, [ _('%d s ago').format(g.age) ]) : ''
				]));
				out.push(E('div', { 'class': 'vx-grid' }, g.radios.map(function(r) {
					return renderRadioCard(r, byRadio[r.id] || []);
				})));
			});

			if (state.status && state.status.every_ms) {
				out.push(E('p', { 'class': 'vx-muted' }, [
					_('Sampling every %d s.').format(Math.round(state.status.every_ms / 1000))
				]));
			}
			return out;
		}

		function renderDevicesTab() {
			var hosts = {};
			state.radios.forEach(function(r) { hosts[r.host] = true; });
			var hostOpts = [ E('option', { 'value': 'all' }, [ _('All hosts') ]) ].concat(
				Object.keys(hosts).map(function(h) {
					return E('option', { 'value': h, 'selected': state.devFilter.host === h ? 'selected' : null }, [ hostLabel(h) ]);
				})
			);

			var bandSel = E('select', {
				'aria-label': _('Filter by band'),
				'change': function() { state.devFilter.band = bandSel.value; paintTab(); }
			}, [
				E('option', { 'value': 'all', 'selected': state.devFilter.band === 'all' ? 'selected' : null }, [ _('All bands') ]),
				E('option', { 'value': '2g', 'selected': state.devFilter.band === '2g' ? 'selected' : null }, [ _('2.4 GHz') ]),
				E('option', { 'value': '5g', 'selected': state.devFilter.band === '5g' ? 'selected' : null }, [ _('5 GHz') ]),
				E('option', { 'value': '6g', 'selected': state.devFilter.band === '6g' ? 'selected' : null }, [ _('6 GHz') ])
			]);

			var hostSel = E('select', {
				'aria-label': _('Filter by host'),
				'change': function() { state.devFilter.host = hostSel.value; paintTab(); }
			}, hostOpts);

			var weakChk = E('input', {
				'type': 'checkbox',
				'class': 'vx-switch',
				'role': 'switch',
				'checked': state.devFilter.weakOnly ? 'checked' : null,
				'change': function() { state.devFilter.weakOnly = !!weakChk.checked; paintTab(); }
			});

			var filtered = stationFilter(state.stations, state.devFilter);
			var groupSummary = [];
			var byHost = {};
			filtered.forEach(function(s) {
				var g = (byHost[s.host] = byHost[s.host] || { total: 0, weak: 0 });
				g.total++;
				if (s.verdict === 'poor' || s.verdict === 'fair') g.weak++;
			});
			Object.keys(byHost).forEach(function(h) {
				var g = byHost[h];
				groupSummary.push(E('span', { 'class': 'vx-pill' + (g.weak > 0 ? ' is-warn' : '') }, [
					g.weak > 0
						? _('%s · %d devices · %d weak').format(hostLabel(h), g.total, g.weak)
						: _('%s · %d devices').format(hostLabel(h), g.total)
				]));
			});

			devicesTable.update(filtered);
			return [
				kit.card(null, [
					E('div', { 'class': 'vx-wifi-devbar' }, [
						E('div', { 'class': 'vx-wifi-filters' }, [
							bandSel,
							hostSel,
							E('label', { 'class': 'vx-wifi-filter-chk' }, [ weakChk, _('Weak or retrying only') ])
						]),
						groupSummary.length ? E('div', { 'class': 'vx-actions' }, groupSummary) : ''
					]),
					devicesTable.el
				])
			];
		}

		function renderChannelsTab() {
			var bands = [ '2g', '5g' ];
			if (state.radios.some(function(r) { return r.band === '6g'; }))
				bands.push('6g');

			var bandBar = E('div', { 'class': 'vx-wifi-tabs' }, bands.map(function(b) {
				return E('button', {
					'type': 'button',
					'class': 'vx-wifi-tab',
					'aria-selected': state.chBand === b ? 'true' : 'false',
					'click': function() {
						state.chBand = b;
						state.chData = null;
						paintTab();
						fetchChannels();
					}
				}, [ bandLabel(b) ]);
			}));

			if (!state.chData)
				return [ bandBar, kit.card(null, [ kit.empty(_('Loading channel map...')) ]) ];

			var canScan = acl.can('luci.vantage.wifi', 'scan');
			var onScan = function(radioId) {
				if (!window.confirm(_('Scanning takes a few seconds and can briefly slow devices on this radio.')))
					return;
				state.scanBusy[radioId] = true;
				paintTab();
				L.resolveDefault(callScan(radioId), { error: 'unavailable' }).then(function(res) {
					state.scanBusy[radioId] = false;
					if (res && res.ok) {
						setBanner('info', _('Scan started; updating results shortly.'));
						window.setTimeout(fetchChannels, 4500);
					} else {
						setBanner('warn', res && res.error === 'busy'
							? _('A scan ran recently on this radio. Wait a minute before scanning again.')
							: _('Could not start a scan on this radio.'));
					}
					paintTab();
				});
			};

			var cards = [ bandBar ];
			(state.chData.hints || []).forEach(function(h) {
				var txt = hintText(h);
				if (txt) cards.push(kit.banner('warn', txt));
			});
			cards.push(kit.card(_('Channel map'), [ renderChannelAxis(state.chData, state.radios, onScan, canScan, state.scanBusy) ]));

			var nbTable = table.create({
				columns: [
					{ key: 'ssid', label: _('Network'), render: function(nb) { return kit.sens(nb.ssid || _('(hidden)')); } },
					{ key: 'ch', label: _('Channel'), num: true, render: function(nb) {
						return (nb.from != null && nb.to != null && nb.to > nb.from) ? '%d (%d–%d)'.format(nb.ch, nb.from, nb.to) : String(nb.ch);
					} },
					{ key: 'width', label: _('Width'), num: true, render: function(nb) { return nb.width ? _('%d MHz').format(nb.width) : kit.DASH; } },
					{ key: 'signal', label: _('Signal'), num: true, render: function(nb) { return kit.dbm(nb.signal); } },
					{ key: 'seen_s', label: _('Last seen'), num: true, render: function(nb) { return kit.duration(nb.seen_s); } }
				],
				empty: _('No neighbouring networks cached.'),
				sort: { key: 'signal', desc: true }
			});
			nbTable.update(state.chData.neighbours || []);
			cards.push(kit.card(_('Nearby networks'), [ nbTable.el ]));
			return cards;
		}

		function currentWalkStation() {
			if (state.walkStation && state.walkStation.mac === state.walkMac)
				return state.walkStation;
			return state.stations.filter(function(s) { return s.mac === state.walkMac; })[0] || null;
		}

		function renderWalkTab() {
			var devs = sortWalkDevices(state.stations);
			if (!state.walkMac && devs.length)
				state.walkMac = devs[0].mac;

			var devSel = E('select', {
				'aria-label': _('Which device is this?'),
				'change': function() {
					state.walkMac = devSel.value || null;
					state.walkStation = null;
					try {
						if (state.walkMac && window.localStorage) window.localStorage.setItem(WALK_MAC_KEY, state.walkMac);
					} catch (e) {}
					paintTab();
				}
			}, devs.length ? devs.map(function(s) {
				var sel = s.mac === state.walkMac ? 'selected' : null;
				return E('option', { 'value': s.mac, 'selected': sel }, [
					(s.name || s.mac) + ' (' + bandLabel(s.band) + ')'
				]);
			}) : [ E('option', { 'value': '' }, [ _('No Wi-Fi devices connected.') ]) ]);

			var cur = currentWalkStation();
			var sig = cur ? (cur.signal_avg != null ? cur.signal_avg : cur.signal) : null;
			var v = cur ? (cur.verdict || verdictOf(sig)) : null;
			var attachLine = cur
				? (cur.source === 'ap'
					? _('%s on %s (from %s, %d s ago)').format(bandLabel(cur.band), cur.host, cur.host, cur.age || 0)
					: _('%s on %s').format(bandLabel(cur.band), hostLabel(cur.host)))
				: _('Select a connected Wi-Fi device to see live readings.');

			var modeSwitch = E('div', { 'class': 'vx-wifi-tabs vx-walk-head-right', 'role': 'tablist' }, [
				E('button', {
					'type': 'button', 'role': 'tab', 'class': 'vx-wifi-tab',
					'aria-selected': state.walkMode === 'rooms' ? 'true' : 'false',
					'click': function() { state.walkMode = 'rooms'; paintTab(); }
				}, [ _('Rooms') ]),
				E('button', {
					'type': 'button', 'role': 'tab', 'class': 'vx-wifi-tab',
					'aria-selected': state.walkMode === 'timeline' ? 'true' : 'false',
					'click': function() { state.walkMode = 'timeline'; paintTab(); }
				}, [ _('Timeline') ])
			]);

			var headerCard = kit.card(null, [
				E('div', { 'class': 'vx-head' }, [
					E('label', { 'class': 'vx-walk-dev' }, [
						_('Which device is this?'),
						cur ? devicon.el({ mac: cur.mac, name: cur.name, vendor: cur.vendor, icon: cur.icon }, true) : '',
						devSel
					]),
					modeSwitch
				]),
				E('div', { 'class': 'vx-walk-gauge' }, [
					E('div', { 'class': 'vx-walk-big ' + (v ? 'vx-wifi-v-' + v : '') }, [ sig != null ? kit.dbm(sig) : kit.DASH ]),
					E('div', {}, [
						E('div', { 'class': 'vx-wifi-stat-v' }, [ v ? verdictWord(v) : kit.DASH ]),
						E('div', { 'class': 'vx-muted vx-sens' }, [ attachLine ]),
						cur && cur.tx_rate ? E('div', { 'class': 'vx-wifi-stat-sub' }, [ _('Link rate: %s').format(fmtPhy(cur.tx_rate)) ]) : ''
					])
				]),
				renderWalkScale(sig, state.walk && state.walk.state === 'measuring' ? state.walk.readings : [])
			]);

			if (state.walkMode === 'timeline') {
				if (!tlInstance) {
					tlInstance = timeline.mount({
						mac: state.walkMac,
						getMac: function() { return state.walkMac; },
						bandLabel: bandLabel,
						onSample: function(res) { state.walkStation = res.station; }
					});
				} else {
					tlInstance.paint();
				}
				return [ headerCard, tlInstance.el ];
			}

			// Rooms mode
			var canWalk = acl.can('luci.vantage.wifi', 'walk_start');
			var rooms = (state.rooms && state.rooms.rooms) || [];
			if (!state.selectedRoom && rooms.length)
				state.selectedRoom = rooms[0].id;
			var selRoom = rooms.filter(function(r) { return r.id === state.selectedRoom; })[0] || null;

			var refreshRooms = function() {
				return L.resolveDefault(callRooms(), null).then(function(r) {
					if (r && !r.error) { state.rooms = r; paintTab(); }
				});
			};

			var chips = E('div', { 'class': 'vx-walk-chips' }, rooms.map(function(rm) {
				var active = selRoom && rm.id === selRoom.id;
				var chipKids = [
					E('span', {}, [ rm.name ])
				];
				if (canWalk && active) {
					chipKids.push(E('button', {
						'type': 'button',
						'class': 'btn cbi-button',
						'aria-label': _('Rename %s').format(rm.name),
						'click': function(ev) {
							ev.stopPropagation();
							var next = window.prompt(_('Room name'), rm.name);
							if (!next || next === rm.name) return;
							L.resolveDefault(callRoomRename(rm.id, next), null).then(function(r) {
								if (r && r.error) setBanner('warn', _('Could not rename room.'));
								refreshRooms();
							});
						}
					}, [ _('Rename') ]));
					chipKids.push(E('button', {
						'type': 'button',
						'class': 'btn cbi-button',
						'aria-label': _('Delete %s').format(rm.name),
						'click': function(ev) {
							ev.stopPropagation();
							L.resolveDefault(callRoomDelete(rm.id), null).then(function() {
								if (state.selectedRoom === rm.id) state.selectedRoom = null;
								refreshRooms();
							});
						}
					}, [ '×' ]));
				}
				return E('div', {
					'class': 'vx-walk-chip' + (active ? ' vx-walk-chip-active' : ''),
					'role': 'button',
					'tabindex': '0',
					'click': function() { state.selectedRoom = rm.id; paintTab(); }
				}, chipKids);
			}));

			if (canWalk) {
				chips.appendChild(E('button', {
					'type': 'button',
					'class': 'btn cbi-button',
					'click': function() {
						var nm = window.prompt(_('New room name'));
						if (!nm) return;
						L.resolveDefault(callRoomAdd(nm), null).then(function(r) {
							if (r && r.id) { state.selectedRoom = r.id; setBanner(null, null); }
							else setBanner('warn', _('Could not add room (1–32 characters, unique name).'));
							refreshRooms();
						});
					}
				}, [ _('New room') ]));
			}

			var measureRow = [];
			var w = state.walk || { state: 'idle' };
			if (w.state === 'measuring') {
				measureRow.push(E('p', {}, [
					_('%d of %d readings').format(w.got || 0, w.n || 10)
				]));
				if (scanNote(w.scan)) measureRow.push(E('p', { 'class': 'vx-muted' }, [ scanNote(w.scan) ]));
				if (canWalk) {
					measureRow.push(E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-negative',
						'click': function() {
							L.resolveDefault(callWalkCancel(), null).then(function() {
								state.walk = { state: 'idle' };
								paintTab();
							});
						}
					}, [ _('Cancel') ]));
				}
			} else {
				if (w.state === 'error' && w.error) {
					var errMsg = {
						no_readings: _('No readings: is the phone still on Wi-Fi?'),
						moved: _('The phone moved to another radio while measuring.'),
						timeout: _('Measurement timed out.')
					}[w.error] || _('Walk measurement failed.');
					measureRow.push(kit.banner('warn', errMsg));
				}
				if (scanNote(w.scan)) measureRow.push(E('p', { 'class': 'vx-muted' }, [ scanNote(w.scan) ]));
				if (canWalk) {
					var est = cur && cur.source === 'ap' ? _('Takes about 60 s') : _('Takes about 20 s');
					measureRow.push(E('div', { 'class': 'vx-actions' }, [
						E('button', {
							'type': 'button',
							'class': 'btn cbi-button cbi-button-action',
							'disabled': (selRoom && state.walkMac) ? null : 'disabled',
							'click': function() {
								if (!selRoom || !state.walkMac) return;
								L.resolveDefault(callWalkStart(state.walkMac, selRoom.id, 0), null).then(function(res) {
									if (!res || res.error) {
										setBanner('warn', res && res.error === 'not_connected'
											? _('This device is not connected to Wi-Fi right now.')
											: _('Could not start measurement.'));
									} else {
										setBanner(null, null);
										L.resolveDefault(callWalkStatus(), null).then(function(ws) {
											if (ws) state.walk = ws;
											paintTab();
										});
									}
								});
							}
						}, [ selRoom ? _('Take readings in %s').format(selRoom.name) : _('Choose or add a room') ]),
						E('span', { 'class': 'vx-muted' }, [ est ])
					]));
				}
			}

			var resRows = [];
			rooms.forEach(function(rm) {
				[ '2g', '5g', '6g' ].forEach(function(b) {
					var r = rm.results && rm.results[b];
					if (!r) return;
					var delta = (r.prev && r.prev.median != null) ? Math.round(r.median - r.prev.median) : null;
					var deltaTxt = delta == null ? '' : ((delta >= 0 ? '+' : '') + delta + ' dB');
					resRows.push({
						id: rm.id, band: b, room: rm.name, median: r.median,
						verdict: verdictOf(r.median), rate_median: r.rate_median,
						retries_pct: r.retries_pct, host: r.host, at: r.at, delta: deltaTxt, deltaNum: delta
					});
				});
			});

			var resTable = table.create({
				columns: [
					{ key: 'room', label: _('Room'), cls: 'vx-wifi-nowrap' },
					{ key: 'band', label: _('Band'), cls: 'vx-wifi-nowrap', render: function(r) { return bandLabel(r.band); } },
					{ key: 'median', label: _('Median signal'), num: true, cls: 'vx-wifi-nowrap', render: function(r) { return kit.dbm(Math.round(r.median)); } },
					{ key: 'verdict', label: _('Verdict'), render: function(r) {
						var cls = r.verdict === 'excellent' ? 'is-ok' : r.verdict === 'good' ? 'is-info' : (r.verdict === 'fair' ? 'is-warn' : 'is-err');
						return E('span', { 'class': 'vx-pill ' + cls }, [ verdictWord(r.verdict) ]);
					} },
					{ key: 'delta', label: _('Change'), num: true, cls: 'vx-wifi-nowrap', render: function(r) {
						if (!r.delta) return '';
						var c = r.deltaNum > 0 ? 'vx-wifi-delta-pos' : r.deltaNum < 0 ? 'vx-wifi-delta-neg' : '';
						return c ? E('span', { 'class': c }, [ r.delta ]) : r.delta;
					} },
					{ key: 'rate_median', label: _('Link rate'), num: true, cls: 'vx-wifi-nowrap', render: function(r) { return r.rate_median != null ? fmtPhy(r.rate_median) : ''; } },
					{ key: 'retries_pct', label: _('Retries'), num: true, render: function(r) { return r.retries_pct != null ? kit.pct(r.retries_pct, 1) : ''; } },
					{ key: 'host', label: _('Where'), cls: 'vx-wifi-nowrap', render: function(r) { return kit.sens(hostLabel(r.host)); } },
					{ key: 'at', label: _('When'), cls: 'vx-wifi-nowrap', render: function(r) { return kit.ago(r.at); } },
					{ key: 'del', label: '', cls: 'vx-num', sort: false, render: function(r) {
						if (!canWalk) return '';
						return E('button', {
							'type': 'button',
							'class': 'btn cbi-button cbi-button-negative',
							'click': function() {
								L.resolveDefault(callResultDelete(r.id, r.band), null).then(refreshRooms);
							}
						}, [ _('Delete') ]);
					} }
				],
				empty: _('No room measurements saved yet.')
			});
			resTable.update(resRows);

			// All access points, as the phone hears them in each room
			var apCols = [], apSeen = {}, scanRows = [];
			rooms.forEach(function(rm) {
				if (!rm.scan) return;
				var row = { id: rm.id, room: rm.name, at: rm.scan.at, sum: scanSummary(rm.scan) };
				rm.scan.aps.forEach(function(a) {
					var k = a.host + '|' + a.band;
					if (!apSeen[k]) { apSeen[k] = true; apCols.push({ k: k, host: a.host, band: a.band }); }
					row[k] = a.dbm;
				});
				scanRows.push(row);
			});
			apCols.sort(function(a, b) {
				return a.band === b.band ? String(a.host).localeCompare(String(b.host)) : (a.band === '2g' ? 1 : b.band === '2g' ? -1 : 0);
			});
			var scanTable = table.create({
				columns: [
					{ key: 'room', label: _('Room'), cls: 'vx-wifi-nowrap' },
					{ key: 'best', label: _('Best here'), sort: false, cls: 'vx-wifi-nowrap', render: function(r) {
						return r.sum.best ? kit.sens(hostLabel(r.sum.best.host) + ' ' + bandLabel(r.sum.best.band)) : kit.DASH;
					} }
				].concat(apCols.map(function(c) {
					return { key: c.k, label: hostLabel(c.host) + ' ' + bandLabel(c.band), num: true, cls: 'vx-wifi-nowrap', render: function(r) {
						if (r[c.k] == null) return kit.DASH;
						return E('span', { 'class': 'vx-wifi-v-' + verdictOf(r[c.k]) }, [ kit.dbm(Math.round(r[c.k])) ]);
					} };
				})).concat([
					{ key: 'note', label: _('Phone was on'), sort: false, render: function(r) {
						if (!r.sum.used) return '';
						var on = hostLabel(r.sum.used.host) + ' ' + bandLabel(r.sum.used.band);
						return r.sum.gain
							? E('span', { 'class': 'vx-pill is-warn' }, [ _('%s, %d dB weaker than the best').format(on, r.sum.gain) ])
							: on;
					} },
					{ key: 'at', label: _('When'), cls: 'vx-wifi-nowrap', render: function(r) { return kit.ago(r.at); } }
				]),
				empty: _('No scan of all access points yet. It runs with every room test.')
			});
			scanTable.update(scanRows);

			// Group advice lines
			var advGroups = {}, advOrder = [];
			rooms.forEach(function(rm) {
				var txt = adviceText(rm.advice);
				if (!advGroups[txt]) { advGroups[txt] = []; advOrder.push(txt); }
				advGroups[txt].push(rm.name);
			});

			var savedInfo = state.rooms && state.rooms.saved;
			var savedNote = savedInfo && savedInfo.last_ok
				? _('Saved off-router (%s).').format(kit.ago(savedInfo.last_ok))
				: _('Saved in router RAM; enable Off-router storage to keep across reboots.');

			var advNodes = [];
			advOrder.forEach(function(txt) {
				kit.kv(advGroups[txt].join(', '), txt).forEach(function(n) { advNodes.push(n); });
			});

			return [
				headerCard,
				kit.card(_('Rooms'), [ chips ].concat(measureRow)),
				kit.card(_('Coverage by room'), [
					E('p', {}, [ summaryText(state.rooms && state.rooms.summary) ]),
					renderRoomsChart(rooms)
				]),
				kit.card(_('Advice'), advOrder.length ? [
					E('dl', { 'class': 'vx-kvs' }, advNodes)
				] : [ kit.empty(_('Add rooms to get per-room placement advice.')) ]),
				kit.card(_('Every access point by room'), [
					scanTable.el,
					E('p', { 'class': 'vx-muted' }, [ _('Measured by the phone itself, so it can differ from the readings above, which the access point takes. A dash: the phone did not report it, often because a stronger one shares the channel.') ])
				]),
				kit.card(_('Saved results'), [
					resTable.el,
					E('p', { 'class': 'vx-muted' }, [ savedNote ])
				])
			];
		}

		/* a poll must not replace the button under a finger or close an
		   open device list: hold its repaint for a moment after a press */
		var holdUntil = 0;
		body.addEventListener('pointerdown', function(ev) {
			var sel = ev.target && ev.target.tagName === 'SELECT';
			holdUntil = Date.now() + (sel ? 10000 : 700);
		});
		function pollPaint() {
			if (Date.now() >= holdUntil) paintTab();
		}

		function paintTab() { kit.redraw(body, drawTab); }

		function drawTab() {
			holdUntil = 0;
			while (body.firstChild) body.removeChild(body.firstChild);
			var nodes = state.tab === 'radios' ? renderRadiosTab()
				: state.tab === 'devices' ? renderDevicesTab()
				: state.tab === 'channels' ? renderChannelsTab()
				: renderWalkTab();
			nodes.forEach(function(n) { body.appendChild(n); });
		}

		renderTabs();
		paintTab();
		if (state.tab === 'channels')
			fetchChannels();

		root.appendChild(E('div', { 'class': 'vx-head' }, [
			E('h2', {}, [ _('Wi-Fi health') ])
		]));
		root.appendChild(tabsBar);
		root.appendChild(bannerSlot);
		root.appendChild(body);

		// Normal 10 s (30 s low-power) poll for radios/devices/channels/rooms
		poll.add(function() {
			var band = state.chBand;
			return Promise.all([
				L.resolveDefault(callStatus(), null),
				L.resolveDefault(callRadios(), null),
				L.resolveDefault(callStations('', ''), null),
				state.tab === 'channels' ? L.resolveDefault(callChannels(band), null) : Promise.resolve(null),
				state.tab === 'walk' ? L.resolveDefault(callRooms(), null) : Promise.resolve(null)
			]).then(function(res) {
				if (res[0] && !res[0].error) state.status = res[0];
				if (res[1] && Array.isArray(res[1].radios)) state.radios = byBand(res[1].radios);
				if (res[2] && Array.isArray(res[2].stations)) state.stations = res[2].stations;
				if (res[3] && !res[3].error && state.chBand === band) state.chData = res[3];
				if (res[4] && !res[4].error) state.rooms = res[4];
				pollPaint();
			});
		}, kit.pollSeconds(10));

		// 1 s walk test / live gauge poll while Walk tab is open
		poll.add(function() {
			if (state.tab !== 'walk') return Promise.resolve();
			if (state.walkMode === 'timeline' && tlInstance && tlInstance.state.running)
				return tlInstance.tick();
			if (state.walkMode === 'rooms') {
				var jobs = [];
				if (state.walkMac) {
					jobs.push(L.resolveDefault(callStation(state.walkMac), null).then(function(r) {
						if (r && r.station) state.walkStation = r.gone ? null : r.station;
					}));
				}
				if (state.walk && (state.walk.state === 'measuring' || (state.walk.scan && state.walk.scan.state === 'running'))) {
					jobs.push(L.resolveDefault(callWalkStatus(), null).then(function(ws) {
						if (!ws) return;
						var was = state.walk.state, wasScan = state.walk.scan && state.walk.scan.state;
						state.walk = ws;
						if ((was === 'measuring' && ws.state === 'done') || (wasScan === 'running' && ws.scan && ws.scan.state === 'done')) {
							L.resolveDefault(callRooms(), null).then(function(rm) {
								if (rm && !rm.error) state.rooms = rm;
								paintTab();
							});
							return;
						}
					}));
				}
				if (!jobs.length) return Promise.resolve();
				return Promise.all(jobs).then(pollPaint);
			}
			return Promise.resolve();
		}, 1);

		return root;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
