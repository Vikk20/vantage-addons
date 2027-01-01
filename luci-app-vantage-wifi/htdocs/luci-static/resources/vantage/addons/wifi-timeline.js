'use strict';
'require baseclass';
'require rpc';
'require poll';
'require vantage.addons.kit as kit';
'require vantage.addons.table as table';

/* Read-only Wi-Fi walk test in Timeline mode (upstream issue #306). Keeps all samples in sessionStorage only,
   makes zero write RPCs, and declares only `station` and `stations`. */

var callStations = rpc.declare({ object: 'luci.vantage.wifi', method: 'stations', params: [ 'band', 'host' ] });
var callStation = rpc.declare({ object: 'luci.vantage.wifi', method: 'station', params: [ 'mac' ] });

var STORAGE_KEY = 'vx.wifi.timeline.v1';
var MAX_POINTS = 3600;
var SVGNS = 'http://www.w3.org/2000/svg';

function readStore() {
	try {
		var raw = window.sessionStorage && window.sessionStorage.getItem(STORAGE_KEY);
		if (!raw) return { mac: null, running: false, points: [], marks: [], recent: [] };
		var o = JSON.parse(raw);
		if (!o || typeof o !== 'object') return { mac: null, running: false, points: [], marks: [], recent: [] };
		return {
			mac: kit.normMac(o.mac),
			running: !!o.running,
			points: Array.isArray(o.points) ? o.points.slice(-MAX_POINTS) : [],
			marks: Array.isArray(o.marks) ? o.marks : [],
			recent: Array.isArray(o.recent) ? o.recent.slice(0, 12) : []
		};
	} catch (e) {
		return { mac: null, running: false, points: [], marks: [], recent: [] };
	}
}

function writeStore(st) {
	try {
		if (window.sessionStorage)
			window.sessionStorage.setItem(STORAGE_KEY, JSON.stringify({
				mac: st.mac,
				running: !!st.running,
				points: (st.points || []).slice(-MAX_POINTS),
				marks: st.marks || [],
				recent: (st.recent || []).slice(0, 12)
			}));
	} catch (e) {}
}

function addPoint(st, pt) {
	if (!pt || typeof pt.t !== 'number' || typeof pt.signal !== 'number') return st;
	var pts = st.points;
	var prev = pts.length ? pts[pts.length - 1] : null;
	/* the same reading again (an access point reports every few seconds) */
	if (prev && pt.t <= prev.t && prev.t - pt.t < 300)
		return st;
	pts.push({
		t: pt.t,
		signal: pt.signal,
		band: pt.band || null,
		host: pt.host || null,
		rate: pt.rate != null ? pt.rate : null
	});
	if (pts.length > MAX_POINTS)
		st.points = pts.slice(pts.length - MAX_POINTS);
	return st;
}

function addMark(st, room, t) {
	var nm = String(room == null ? '' : room).trim();
	if (!nm) return st;
	st.marks.push({ t: t, room: nm });
	var rec = [ nm ].concat((st.recent || []).filter(function(r) { return r !== nm; })).slice(0, 12);
	st.recent = rec;
	return st;
}

function timelineGaps(points, gapSec) {
	var gaps = [], thr = gapSec || 3;
	for (var i = 1; i < points.length; i++) {
		var dt = points[i].t - points[i - 1].t;
		if (dt > thr)
			gaps.push({ from: points[i - 1].t, to: points[i].t, sec: Math.round(dt) });
	}
	return gaps;
}

function medianNum(arr) {
	if (!arr.length) return null;
	var s = arr.slice().sort(function(a, b) { return a - b; });
	var m = Math.floor(s.length / 2);
	return (s.length % 2 === 1) ? s[m] : (s[m - 1] + s[m]) / 2;
}

function markSummaries(points, marks) {
	if (!marks || !marks.length) return [];
	var sorted = marks.slice().sort(function(a, b) { return a.t - b.t; });
	var out = [];
	for (var i = 0; i < sorted.length; i++) {
		var from = sorted[i].t;
		var to = (i + 1 < sorted.length) ? sorted[i + 1].t : Infinity;
		var sigs = [], bands = {}, hosts = {};
		for (var j = 0; j < points.length; j++) {
			var p = points[j];
			if (p.t >= from && p.t < to) {
				sigs.push(p.signal);
				if (p.band) bands[p.band] = true;
				if (p.host) hosts[p.host] = true;
			}
		}
		out.push({
			room: sorted[i].room,
			at: from,
			median: medianNum(sigs),
			bands: Object.keys(bands),
			hosts: Object.keys(hosts),
			count: sigs.length
		});
	}
	return out;
}

function csvCell(v) {
	var s = String(v == null ? '' : v);
	if (/[",\r\n]/.test(s)) return '"' + s.replace(/"/g, '""') + '"';
	return s;
}

function buildCsv(points, marks) {
	var byT = {};
	(marks || []).forEach(function(m) { byT[m.t] = m.room; });
	var lines = [ 'timestamp,iso_time,signal_dbm,band,host,tx_rate_kbps,room_mark' ];
	(points || []).forEach(function(p) {
		lines.push([
			p.t,
			new Date(p.t * 1000).toISOString(),
			p.signal,
			p.band || '',
			p.host || '',
			p.rate != null ? p.rate : '',
			byT[p.t] || ''
		].map(csvCell).join(','));
	});
	return lines.join('\n') + '\n';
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

function svgRect(cls, x, y, w, h) {
	var el = document.createElementNS(SVGNS, 'rect');
	el.setAttribute('class', cls);
	el.setAttribute('x', String(x));
	el.setAttribute('y', String(y));
	el.setAttribute('width', String(w));
	el.setAttribute('height', String(h));
	return el;
}

function svgCircle(cls, cx, cy, r) {
	var el = document.createElementNS(SVGNS, 'circle');
	el.setAttribute('class', cls);
	el.setAttribute('cx', String(cx));
	el.setAttribute('cy', String(cy));
	el.setAttribute('r', String(r));
	return el;
}

function svgPath(cls, d) {
	var el = document.createElementNS(SVGNS, 'path');
	el.setAttribute('class', cls);
	el.setAttribute('d', d);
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

function bandCls(band) {
	return band === '6g' ? '6g' : band === '5g' ? '5g' : '2g';
}

function renderChart(points, marks, bandName) {
	if (!points.length)
		return kit.empty(_('Start a walk test to plot signal over time.'));

	var W = 900, H = 175, padL = 36, padR = 12, padT = 18, padB = 22;
	var pw = W - padL - padR, ph = H - padT - padB;
	var svg = svgRoot('vx-wifi-svg', '0 0 ' + W + ' ' + H, _('Walk test timeline chart'));

	var t0 = points[0].t, t1 = points[points.length - 1].t;
	if (t1 <= t0) t1 = t0 + 1;
	var xOf = function(t) { return padL + Math.round((t - t0) / (t1 - t0) * pw * 10) / 10; };
	var yOf = function(dbm) {
		var clamped = Math.max(-90, Math.min(-30, dbm));
		return padT + Math.round((-30 - clamped) / 60 * ph * 10) / 10;
	};

	// Horizontal dBm gridlines
	[ -30, -50, -67, -75, -90 ].forEach(function(dbm) {
		var y = yOf(dbm);
		svg.appendChild(svgLine(dbm === -67 ? 'vx-walk-thresh' : 'vx-chart-grid', padL, W - padR, y, y));
		svg.appendChild(svgText('vx-wifi-strip-label', padL - 4, y + 3, 'end', String(dbm)));
	});

	// Gaps (shaded + "gap Ns")
	var gaps = timelineGaps(points, 3);
	gaps.forEach(function(g) {
		var x1 = xOf(g.from), x2 = xOf(g.to), gw = Math.max(4, x2 - x1);
		svg.appendChild(svgRect('vx-chart-gap', x1, padT, gw, ph));
		svg.appendChild(svgText('vx-tl-gap-lbl', x1 + gw / 2, padT + ph / 2, 'middle', _('gap %d s').format(g.sec)));
	});

	// Band/AP change vertical markers
	for (var i = 1; i < points.length; i++) {
		if (points[i].band !== points[i - 1].band || points[i].host !== points[i - 1].host) {
			var rx = xOf(points[i].t);
			svg.appendChild(svgLine('vx-tl-roam-line', rx, rx, padT, padT + ph));
			svg.appendChild(svgText('vx-tl-mark-lbl', rx + 3, padT + ph - 4, null, (bandName(points[i].band) || '') + (points[i].host ? ' · ' + points[i].host : '')));
		}
	}

	// Signal segments split at gaps and band changes
	var segs = [], cur = null;
	for (var k = 0; k < points.length; k++) {
		var p = points[k], prev = k > 0 ? points[k - 1] : null;
		var broken = prev && ((p.t - prev.t > 3) || p.band !== prev.band);
		if (broken && cur) { segs.push(cur); cur = null; }
		if (!cur) {
			cur = { cls: bandCls(p.band), pts: [] };
			if (prev && p.t - prev.t <= 3 && p.band !== prev.band)
				cur.pts.push([ xOf(prev.t), yOf(prev.signal) ]);
		}
		cur.pts.push([ xOf(p.t), yOf(p.signal) ]);
	}
	if (cur) segs.push(cur);

	segs.forEach(function(s) {
		if (s.pts.length === 1) {
			svg.appendChild(svgCircle('vx-chart-dot vx-wifi-tl-' + s.cls, s.pts[0][0], s.pts[0][1], 3));
			return;
		}
		var d = s.pts.map(function(pt, idx) { return (idx ? 'L' : 'M') + pt[0] + ' ' + pt[1]; }).join(' ');
		svg.appendChild(svgPath('vx-chart-line vx-wifi-tl-' + s.cls, d));
	});

	// Room marks
	(marks || []).forEach(function(m) {
		if (m.t < t0 || m.t > t1) return;
		var mx = xOf(m.t);
		svg.appendChild(svgLine('vx-tl-mark-line', mx, mx, padT, padT + ph));
		svg.appendChild(svgText('vx-tl-mark-lbl', mx + 2, padT - 4, null, m.room));
	});

	// Start/end time labels
	svg.appendChild(svgText('vx-wifi-strip-label', padL, H - 4, null, kit.clock(t0)));
	svg.appendChild(svgText('vx-wifi-strip-label', W - padR, H - 4, 'end', kit.clock(t1)));

	return svg;
}

return baseclass.extend({
	STORAGE_KEY: STORAGE_KEY,
	MAX_POINTS: MAX_POINTS,
	readStore: readStore,
	writeStore: writeStore,
	addPoint: addPoint,
	addMark: addMark,
	timelineGaps: timelineGaps,
	markSummaries: markSummaries,
	buildCsv: buildCsv,
	callStations: callStations,
	callStation: callStation,

	mount: function(opts) {
		var st = readStore();
		if (opts && opts.mac && opts.mac !== st.mac && !st.running) {
			st.mac = opts.mac;
			writeStore(st);
		}
		var bandName = (opts && opts.bandLabel) || function(b) { return b || ''; };
		var marking = false, markNode = null;
		var wrap = E('div', { 'class': 'vx-tl-wrap' });
		var markTable = table.create({
			columns: [
				{ key: 'room', label: _('Room') },
				{ key: 'median', label: _('Median signal'), num: true, render: function(r) { return r.median != null ? kit.dbm(Math.round(r.median)) : kit.DASH; } },
				{ key: 'bands', label: _('Bands'), render: function(r) { return r.bands.map(bandName).join(', ') || kit.DASH; } },
				{ key: 'hosts', label: _('Access point'), render: function(r) { return r.hosts.length ? kit.sens(r.hosts.join(', ')) : kit.DASH; } },
				{ key: 'count', label: _('Readings'), num: true, render: function(r) { return kit.count(r.count); } }
			],
			empty: _('No room marks recorded yet.')
		});

		function paint() {
			while (wrap.firstChild) wrap.removeChild(wrap.firstChild);
			var mac = (opts && opts.getMac) ? opts.getMac() : st.mac;
			var btns = E('div', { 'class': 'vx-actions' });
			if (!st.running) {
				btns.appendChild(E('button', {
					'type': 'button',
					'class': 'btn cbi-button cbi-button-action',
					'disabled': mac ? null : 'disabled',
					'click': function() {
						st.mac = mac;
						st.running = true;
						writeStore(st);
						paint();
					}
				}, [ _('Start') ]));
			} else {
				btns.appendChild(E('button', {
					'type': 'button',
					'class': 'btn cbi-button cbi-button-negative',
					'click': function() {
						st.running = false;
						writeStore(st);
						paint();
					}
				}, [ _('Stop') ]));
			}

			btns.appendChild(E('button', {
				'type': 'button',
				'class': 'btn cbi-button',
				'click': function() { marking = !marking; markNode = null; paint(); }
			}, [ _('Mark room') ]));

			btns.appendChild(E('button', {
				'type': 'button',
				'class': 'btn cbi-button',
				'disabled': st.points.length ? null : 'disabled',
				'click': function() {
					var csv = buildCsv(st.points, st.marks);
					var blob = new Blob([ csv ], { type: 'text/csv;charset=utf-8' });
					var url = URL.createObjectURL(blob);
					var a = E('a', { 'href': /* dom-safe: in-memory CSV blob URL */ url, 'download': 'wifi-walk-timeline.csv' });
					document.body.appendChild(a);
					a.click();
					document.body.removeChild(a);
					URL.revokeObjectURL(url);
				}
			}, [ _('Export CSV') ]));

			btns.appendChild(E('button', {
				'type': 'button',
				'class': 'btn cbi-button',
				'disabled': (st.points.length || st.marks.length) ? null : 'disabled',
				'click': function() {
					st.points = [];
					st.marks = [];
					st.running = false;
					writeStore(st);
					paint();
				}
			}, [ _('Clear') ]));

			var markBar = '';
			if (marking && markNode)
				markBar = markNode;      /* with what was typed */
			else if (marking) {
				var inp = E('input', {
					'type': 'text',
					'class': 'cbi-input-text',
					'placeholder': _('Room name'),
					'aria-label': _('Room name'),
					'list': 'vx-tl-recent'
				});
				var dl = E('datalist', { 'id': 'vx-tl-recent' }, (st.recent || []).map(function(nm) {
					return E('option', { 'value': nm });
				}));
				markBar = markNode = E('div', { 'class': 'vx-actions' }, [
					inp, dl,
					E('button', {
						'type': 'button',
						'class': 'btn cbi-button cbi-button-apply',
						'click': function() {
							var val = String(inp.value || '').trim();
							if (!val) return;
							var t = st.points.length ? st.points[st.points.length - 1].t : Math.floor(Date.now() / 1000);
							addMark(st, val, t);
							writeStore(st);
							marking = false;
							markNode = null;
							paint();
						}
					}, [ _('Save mark') ])
				]);
			}

			var statusTxt = st.running
				? _('Recording in this browser tab (%d readings)').format(st.points.length)
				: _('Tab-only mode: samples stay in this browser tab (%d readings).').format(st.points.length);

			var bandsSeen = {};
			st.points.forEach(function(p) { if (p.band) bandsSeen[p.band] = true; });
			var leg = [ '2g', '5g', '6g' ].filter(function(b) { return bandsSeen[b]; });
			var legendNode = leg.length ? E('div', { 'class': 'vx-wifi-legend' }, leg.map(function(b) {
				return E('span', { 'class': 'vx-wifi-leg-item' }, [
					E('span', { 'class': 'vx-wifi-leg-sw vx-wifi-leg-' + b, 'aria-hidden': 'true' }),
					bandName(b)
				]);
			})) : '';

			wrap.appendChild(kit.card(_('Timeline walk test'), [
				E('p', { 'class': 'vx-muted' }, [ statusTxt ]),
				btns,
				markBar,
				renderChart(st.points, st.marks, bandName),
				legendNode
			]));

			markTable.update(markSummaries(st.points, st.marks));
			wrap.appendChild(kit.card(_('Marked rooms'), [ markTable.el ]));
		}

		function tick() {
			if (!st.running) return Promise.resolve();
			var mac = (opts && opts.getMac) ? opts.getMac() : st.mac;
			if (!mac) return Promise.resolve();
			return L.resolveDefault(callStation(mac), null).then(function(res) {
				/* gone: a gap, not its last signal again */
				if (!res || !res.station || res.gone) return;
				var s = res.station;
				var sig = s.signal_avg != null ? s.signal_avg : s.signal;
				if (sig == null) return;
				addPoint(st, {
					t: res.read_at || res.at || Math.floor(Date.now() / 1000),
					signal: sig,
					band: s.band,
					host: s.host === 'router' ? _('This router') : s.host,
					rate: s.tx_rate
				});
				writeStore(st);
				if (opts && opts.onSample) opts.onSample(res);
				if (!marking) paint();
			});
		}

		paint();
		return {
			el: wrap,
			state: st,
			tick: tick,
			paint: paint
		};
	}
});
