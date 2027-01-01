'use strict';
'require baseclass';

/* Time series charts for the add-on pages: line, area, stacked area and
   bars, drawn as SVG through createElementNS and attributes (no markup
   strings). Colours come from the theme (--v-chart-1..5 through the
   vx-chart-N classes of addons.css). A gap (a null, or no sample for
   longer than gapMs) is shaded, never bridged. model() is pure, so the
   geometry is tested without a browser.

     chart.render({
       kind: 'line'|'area'|'stack'|'bar',
       t: [ ms, ... ],                       sample times, ascending
       series: [ { values: [ n|null ], label, cls: 1..5 } ],
       height: 160, yFmt: fn(v) -> text, xFmt: fn(ms) -> text,
       min: 0, max: null, gapMs: null,
       label: 'aria label (translated)'
     }) -> element */

var SVGNS = 'http://www.w3.org/2000/svg';
var W = 600;

/* SVG elements with literal tags and attribute names only */
function rect(cls, x, y, w, h) {
	var el = document.createElementNS(SVGNS, 'rect');
	el.setAttribute('class', cls);
	el.setAttribute('x', String(x));
	el.setAttribute('y', String(y));
	el.setAttribute('width', String(w));
	el.setAttribute('height', String(h));
	return el;
}

function hline(cls, x1, x2, y1, y2) {
	var el = document.createElementNS(SVGNS, 'line');
	el.setAttribute('class', cls);
	el.setAttribute('x1', String(x1));
	el.setAttribute('x2', String(x2));
	el.setAttribute('y1', String(y1));
	el.setAttribute('y2', String(y2));
	return el;
}

function pathEl(cls, d) {
	var el = document.createElementNS(SVGNS, 'path');
	el.setAttribute('class', cls);
	el.setAttribute('d', d);
	return el;
}

function num(v) { return v != null && v !== '' && isFinite(+v) ? +v : null; }

/* a round top for the y axis: 1, 2 or 5 times a power of ten */
function niceMax(v) {
	if (!(v > 0)) return 1;
	var p = Math.pow(10, Math.floor(Math.log(v) / Math.LN10)), m = v / p;
	return (m <= 1 ? 1 : m <= 2 ? 2 : m <= 5 ? 5 : 10) * p;
}

function model(o, w, h) {
	var t = o.t || [], n = t.length, stack = o.kind === 'stack' || o.kind === 'bar';
	var series = (o.series || []).map(function(s) { return (s.values || []).map(num); });
	var top = 0, i, k;

	/* stacked sums (a null in any series is a gap for the column) */
	var base = [];
	for (i = 0; i < n; i++) {
		var sum = 0, gap = false;
		for (k = 0; k < series.length; k++) {
			var v = series[k][i];
			if (v == null) gap = true;
			if (stack) sum += v || 0;
			else if (v != null && v > top) top = v;
		}
		base.push(gap ? null : sum);
		if (stack && !gap && sum > top) top = sum;
	}

	var lo = num(o.min) != null ? num(o.min) : 0;
	var hi = num(o.max) != null ? num(o.max) : niceMax(top);
	if (hi <= lo) hi = lo + 1;
	var t0 = n ? t[0] : 0, t1 = n ? t[n - 1] : 1;
	if (t1 <= t0) t1 = t0 + 1;
	var x = function(ms) { return Math.round((ms - t0) / (t1 - t0) * w * 10) / 10; };
	var y = function(v) { return Math.round((h - (Math.min(hi, Math.max(lo, v)) - lo) / (hi - lo) * h) * 10) / 10; };

	/* gaps: nulls, and holes in time longer than gapMs */
	var gaps = [], from = null;
	for (i = 0; i < n; i++) {
		var hole = base[i] == null;
		if (!hole && o.gapMs && i > 0 && t[i] - t[i - 1] > o.gapMs) gaps.push([ x(t[i - 1]), x(t[i]) ]);
		if (hole && from == null) from = i > 0 ? x(t[i - 1]) : 0;
		if (!hole && from != null) { gaps.push([ from, x(t[i]) ]); from = null; }
	}
	if (from != null) gaps.push([ from, w ]);

	/* one path per series: runs of points split at gaps */
	var acc = [];
	for (i = 0; i < n; i++) acc.push(0);
	var paths = series.map(function(vals, k) {
		var runs = [], run = [];
		for (i = 0; i < n; i++) {
			var v = vals[i], broken = base[i] == null || (o.gapMs && i > 0 && t[i] - t[i - 1] > o.gapMs);
			if (broken && run.length) { runs.push(run); run = []; }
			if (base[i] == null || v == null) continue;
			var lower = stack ? acc[i] : lo, upper = stack ? acc[i] + v : v;
			run.push([ x(t[i]), y(upper), y(lower) ]);
			if (stack) acc[i] = upper;
		}
		if (run.length) runs.push(run);
		var d = runs.map(function(r) {
			var line = r.map(function(p, j) { return (j ? 'L' : 'M') + p[0] + ' ' + p[1]; }).join(' ');
			if (o.kind === 'line') return line;
			var back = r.slice().reverse().map(function(p) { return 'L' + p[0] + ' ' + p[2]; }).join(' ');
			return line + ' ' + back + ' Z';
		}).join(' ');
		return { d: d, cls: (o.series[k] && o.series[k].cls) || (k % 5) + 1 };
	});

	var ticks = [ lo, lo + (hi - lo) / 2, hi ].map(function(v) { return { v: v, y: y(v) }; });
	return { w: w, h: h, lo: lo, hi: hi, paths: paths, gaps: gaps, ticks: ticks, x: x, y: y };
}

/* the sample nearest to a fraction of the width */
function nearest(t, frac) {
	if (!t.length) return -1;
	var target = t[0] + frac * (t[t.length - 1] - t[0]), best = 0;
	for (var i = 1; i < t.length; i++)
		if (Math.abs(t[i] - target) < Math.abs(t[best] - target)) best = i;
	return best;
}

/* within the plot: on a phone the figures were cut off at its edge */
function place(tip, share) {
	var box = tip.parentNode, w = box && box.clientWidth, half = (tip.offsetWidth || 0) / 2;
	if (w > 0 && half > 0)
		tip.style.left = Math.round(Math.max(half, Math.min(w - half, share * w))) + 'px';
	else
		tip.style.left = Math.round(share * 100) + '%';
}

return baseclass.extend({
	model: model,
	niceMax: niceMax,
	nearest: nearest,

	render: function(o) {
		var h = o.height || 160, m = model(o, W, h), yFmt = o.yFmt || String, kind = o.kind || 'line';
		var kids = [];
		m.gaps.forEach(function(g) {
			kids.push(rect('vx-chart-gap', g[0], 0, Math.max(1, g[1] - g[0]), h));
		});
		m.ticks.forEach(function(tk) {
			kids.push(hline('vx-chart-grid', 0, W, tk.y, tk.y));
		});
		m.paths.forEach(function(p) {
			if (p.d) kids.push(pathEl('vx-chart-' + kind + ' vx-chart-' + p.cls, p.d));
		});
		var cross = hline('vx-chart-cross', 0, 0, 0, h);
		cross.setAttribute('visibility', 'hidden');
		kids.push(cross);

		var plot = document.createElementNS(SVGNS, 'svg');
		plot.setAttribute('class', 'vx-chart-svg');
		plot.setAttribute('viewBox', '0 0 ' + W + ' ' + h);
		plot.setAttribute('preserveAspectRatio', 'none');
		plot.setAttribute('role', 'img');
		if (o.label) plot.setAttribute('aria-label', o.label);
		kids.forEach(function(k) { plot.appendChild(k); });
		var axis = E('div', { 'class': 'vx-chart-axis' }, m.ticks.slice().reverse().map(function(tk) {
			return E('span', {}, [ yFmt(tk.v) ]);
		}));
		var tip = E('div', { 'class': 'vx-chart-tip', 'hidden': 'hidden' });
		var wrap = E('div', { 'class': 'vx-chart' }, [ axis, E('div', { 'class': 'vx-chart-plot' }, [ plot, tip ]) ]);

		/* crosshair: the nearest sample's values, as text */
		plot.addEventListener('mousemove', function(ev) {
			var r = plot.getBoundingClientRect(), i = nearest(o.t || [], r.width ? (ev.clientX - r.left) / r.width : 0);
			if (i < 0) return;
			var x = m.x(o.t[i]);
			cross.setAttribute('x1', x);
			cross.setAttribute('x2', x);
			cross.setAttribute('visibility', 'visible');
			var lines = [ o.xFmt ? o.xFmt(o.t[i]) : '' ].concat((o.series || []).map(function(s) {
				var v = num((s.values || [])[i]);
				return (s.label ? s.label + ': ' : '') + (v == null ? '—' : yFmt(v));
			}));
			while (tip.firstChild) tip.removeChild(tip.firstChild);
			lines.forEach(function(l) { if (l) tip.appendChild(E('div', {}, [ l ])); });
			tip.removeAttribute('hidden');
			place(tip, x / W);
		});
		plot.addEventListener('mouseleave', function() {
			cross.setAttribute('visibility', 'hidden');
			tip.setAttribute('hidden', 'hidden');
		});
		return wrap;
	}
});
