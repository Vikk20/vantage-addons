'use strict';
'require baseclass';
'require rpc';

/* Device page panel (vantage/addons/panel/roam.js): ping-pong badge,
   24 h lane chart (lanes = unit * band, bars = attached spans,
   connectors = moves, diamond markers = nudges) and last 20 roam events. */

var callDeviceRoam = rpc.declare({ object: 'luci.vantage.roam', method: 'device', params: [ 'mac' ], expect: { '': {} }, reject: true });

var SVGNS = 'http://www.w3.org/2000/svg';
var LANE_W = 600;
var LANE_H = 28;
var LANE_GAP = 8;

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

function bandLabel(b) {
	if (b === '2g') return _('2.4 GHz');
	if (b === '5g') return _('5 GHz');
	if (b === '6g') return _('6 GHz');
	return b || '?';
}

function reasonText(r) {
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
	if (r == null) return null;
	return map[r] ? _('%s (reason %d)').format(map[r], r) : _('reason %d').format(r);
}

function radioText(r) {
	if (!r || !r.unit) return '';
	var parts = [ r.unit ];
	if (r.band) parts.push(bandLabel(r.band));
	if (r.ch != null) parts.push(_('ch %d').format(r.ch));
	if (r.signal != null) parts.push(_('%d dBm').format(r.signal));
	return parts.join(' \u00b7 ');
}

function eventSummary(ev) {
	if (!ev) return '';
	if (ev.kind === 'move') {
		var s = _('%s \u2192 %s').format(radioText(ev.from), radioText(ev.to));
		var extra = [];
		if (ev.auth === 'ft') extra.push(_('fast transition'));
		else if (ev.auth) extra.push(String(ev.auth).toUpperCase());
		if (ev.gap_ms != null) extra.push(_('%d ms gap').format(ev.gap_ms));
		if (ev.after_nudge) {
			if (ev.btm_status === 0) extra.push(_('after nudge, accepted'));
			else if (ev.btm_status != null) extra.push(_('after nudge, status %d').format(ev.btm_status));
			else extra.push(_('after nudge'));
		}
		return extra.length ? s + ', ' + extra.join(', ') : s;
	}
	if (ev.kind === 'btm_req') {
		var ans = ev.btm_status === 0 ? _('accepted') : (ev.btm_status != null ? _('status %d').format(ev.btm_status) : _('sent'));
		return ev.signal != null
			? _('nudge from %s at %d dBm, %s').format(ev.unit || '?', ev.signal, ans)
			: _('nudge from %s, %s').format(ev.unit || '?', ans);
	}
	if (ev.kind === 'leave') {
		var rs = reasonText(ev.reason);
		return rs ? _('left %s: %s').format(ev.unit || '?', rs) : _('left %s').format(ev.unit || '?');
	}
	if (ev.kind === 'join') {
		return _('joined %s').format(radioText(ev));
	}
	if (ev.kind === 'pingpong') {
		return _('ping-pong: %d moves across %s').format(ev.moves || 0, (ev.units || []).join(', '));
	}
	return String(ev.kind || '');
}

function bandRank(b) {
	return b === '2g' ? 0 : b === '5g' ? 1 : b === '6g' ? 2 : 3;
}

/* Pure geometry for the 24 h lane chart: tested without a browser */
function laneChartModel(data, width) {
	var w = width || LANE_W;
	var lanes = (data && Array.isArray(data.lanes)) ? data.lanes.slice().sort(function(a, b) {
		var ua = String(a.unit || ''), ub = String(b.unit || '');
		return (ua < ub ? -1 : ua > ub ? 1 : 0) || (bandRank(a.band) - bandRank(b.band));
	}) : [];
	var fromMs = (data && data.from_ms) || 0;
	var toMs = (data && data.to_ms) || (fromMs + 86400000);
	if (toMs <= fromMs) toMs = fromMs + 86400000;
	var xOf = function(t) {
		var f = (t - fromMs) / (toMs - fromMs);
		if (f < 0) f = 0;
		if (f > 1) f = 1;
		return Math.round(f * w * 10) / 10;
	};

	var yIndex = Object.create(null);
	var laneRows = lanes.map(function(ln, idx) {
		var y = idx * (LANE_H + LANE_GAP);
		yIndex[ln.id] = y + LANE_H / 2;
		var bars = (ln.spans || []).map(function(sp) {
			var x1 = xOf(sp.from), x2 = xOf(sp.to);
			return { x: x1, y: y + 4, w: Math.max(2, Math.round((x2 - x1) * 10) / 10), h: LANE_H - 8 };
		});
		return { id: ln.id, unit: ln.unit, band: ln.band, y: y, h: LANE_H, bars: bars };
	});

	var conns = (data && Array.isArray(data.connectors)) ? data.connectors.map(function(c) {
		var x = xOf(c.t);
		var y1 = yIndex[c.from_lane];
		var y2 = yIndex[c.to_lane];
		if (y1 == null || y2 == null) return null;
		return { x: x, y1: y1, y2: y2, after_nudge: !!c.after_nudge };
	}).filter(Boolean) : [];

	var nudges = (data && Array.isArray(data.nudges)) ? data.nudges.map(function(n) {
		var x = xOf(n.t);
		var y = yIndex[n.lane];
		if (y == null) return null;
		return { x: x, y: y, btm_status: n.btm_status };
	}).filter(Boolean) : [];

	var totalH = lanes.length ? (lanes.length * LANE_H + (lanes.length - 1) * LANE_GAP) : LANE_H;
	return { w: w, h: totalH, lanes: laneRows, connectors: conns, nudges: nudges };
}

function svgRect(cls, x, y, w, h, rx) {
	var el = document.createElementNS(SVGNS, 'rect');
	el.setAttribute('class', cls);
	el.setAttribute('x', String(x));
	el.setAttribute('y', String(y));
	el.setAttribute('width', String(w));
	el.setAttribute('height', String(h));
	el.setAttribute('rx', String(rx));
	return el;
}

function svgLine(cls, x1, y1, x2, y2) {
	var el = document.createElementNS(SVGNS, 'line');
	el.setAttribute('class', cls);
	el.setAttribute('x1', String(x1));
	el.setAttribute('y1', String(y1));
	el.setAttribute('x2', String(x2));
	el.setAttribute('y2', String(y2));
	return el;
}

function svgPolygon(cls, points) {
	var el = document.createElementNS(SVGNS, 'polygon');
	el.setAttribute('class', cls);
	el.setAttribute('points', points);
	return el;
}

function renderLaneChart(data) {
	var m = laneChartModel(data, LANE_W);
	var svg = document.createElementNS(SVGNS, 'svg');
	svg.setAttribute('class', 'vx-roam-lanes-svg');
	svg.setAttribute('viewBox', '0 0 ' + m.w + ' ' + m.h);
	svg.setAttribute('preserveAspectRatio', 'none');
	svg.setAttribute('role', 'img');
	svg.setAttribute('aria-label', _('24-hour roaming lane chart'));

	m.lanes.forEach(function(ln) {
		svg.appendChild(svgRect('vx-roam-lane-bg', 0, ln.y, m.w, ln.h, 4));
		ln.bars.forEach(function(b) {
			svg.appendChild(svgRect('vx-roam-lane-bar', b.x, b.y, b.w, b.h, 3));
		});
	});

	m.connectors.forEach(function(c) {
		var cx = Math.max(2, Math.min(m.w - 2, c.x));
		svg.appendChild(svgLine('vx-roam-lane-conn' + (c.after_nudge ? ' vx-roam-lane-conn-nudge' : ''), cx, c.y1, cx, c.y2));
	});

	m.nudges.forEach(function(n) {
		var rx = 8, ry = 4.5;
		var nx = Math.max(rx, Math.min(m.w - rx, n.x));
		var pts = nx + ',' + (n.y - ry) + ' ' + (nx + rx) + ',' + n.y + ' ' + nx + ',' + (n.y + ry) + ' ' + (nx - rx) + ',' + n.y;
		svg.appendChild(svgPolygon('vx-roam-lane-nudge', pts));
	});

	var labels = E('div', { 'class': 'vx-roam-lane-labels' }, m.lanes.map(function(ln) {
		return E('span', { 'class': 'vx-sens' }, [ _('%s \u00b7 %s').format(ln.unit, bandLabel(ln.band)) ]);
	}));

	return E('div', { 'class': 'vx-roam-lanes-wrap' }, [
		E('div', { 'class': 'vx-roam-lanes-grid' }, [
			labels,
			svg,
			E('div', { 'class': 'vx-roam-axis' }, [
				E('span', {}, [ _('24 h ago') ]),
				E('span', {}, [ _('12 h ago') ]),
				E('span', {}, [ _('Now') ])
			])
		])
	]);
}

return baseclass.extend({
	order: 25,
	poll: 15,

	title: function() {
		return _('Roaming');
	},

	load: function(ctx) {
		if (!ctx || !ctx.acl || !ctx.acl.can('luci.vantage.roam', 'device'))
			return Promise.reject(new Error('denied'));
		return Promise.all([
			loadRoamCss(),
			L.resolveDefault(callDeviceRoam(ctx.mac), null)
		]).then(function(r) {
			return r[1];
		});
	},

	render: function(data, ctx) {
		var kit = ctx.kit;
		if (!data || data.error)
			return kit.empty(_('Roam history is not available right now.'));

		var parts = [];
		if (data.pingpong && data.pingpong.active) {
			parts.push(kit.banner('warn', _('%d moves in 2 min across %s%s').format(
				data.pingpong.moves || 0,
				(data.pingpong.units || []).join(', '),
				data.pingpong.after_nudge ? _(' (after nudges)') : ''
			)));
		}

		if (Array.isArray(data.lanes) && data.lanes.length)
			parts.push(renderLaneChart(data));
		else
			parts.push(kit.empty(_('No roaming activity in the last 24 hours.')));

		var evs = Array.isArray(data.events) ? data.events : [];
		if (evs.length) {
			parts.push(E('ul', { 'class': 'vx-roam-list' }, evs.map(function(ev) {
				return E('li', { 'class': 'vx-roam-item' }, [
					E('span', { 'class': 'vx-mono' }, [ kit.clock(Math.floor((ev.t || 0) / 1000)) ]),
					E('span', { 'class': 'vx-sens' }, [ eventSummary(ev) ])
				]);
			})));
		}

		return E('div', {}, parts);
	},

	laneChartModel: laneChartModel,
	eventSummary: eventSummary,
	reasonText: reasonText
});
