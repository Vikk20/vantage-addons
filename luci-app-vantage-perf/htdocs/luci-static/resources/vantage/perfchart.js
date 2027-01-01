'use strict';
'require baseclass';

/* Synchronized charts for luci-app-vantage-perf: stacked area (CPU by
   service group) and line with dashed total reference (memory used),
   with hatched gap shading, gap hover text, shared crosshair (pointer,
   left/right arrow keys, and programmatic focus from Peak moments).
   No visible strings of its own: callers pass translated labels. */

var SVGNS = 'http://www.w3.org/2000/svg';
var W = 600;

function svgRect(cls, x, y, w, h, fill) {
	var el = document.createElementNS(SVGNS, 'rect');
	el.setAttribute('class', cls);
	el.setAttribute('x', String(x));
	el.setAttribute('y', String(y));
	el.setAttribute('width', String(w));
	el.setAttribute('height', String(h));
	if (fill) el.setAttribute('fill', fill);
	return el;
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

function svgPath(cls, d) {
	var el = document.createElementNS(SVGNS, 'path');
	el.setAttribute('class', cls);
	el.setAttribute('d', d);
	return el;
}

function svgDefsHatch(hatchId) {
	var defs = document.createElementNS(SVGNS, 'defs');
	var pat = document.createElementNS(SVGNS, 'pattern');
	pat.setAttribute('id', hatchId);
	pat.setAttribute('width', '8');
	pat.setAttribute('height', '8');
	pat.setAttribute('patternUnits', 'userSpaceOnUse');
	pat.setAttribute('patternTransform', 'rotate(45)');
	pat.appendChild(svgLine('vx-perf-hatch', 0, 0, 0, 8));
	defs.appendChild(pat);
	return defs;
}

function num(v) {
	return v != null && v !== '' && isFinite(+v) ? +v : null;
}

function nicePctMax(v) {
	if (!(v > 0)) return 20;
	return Math.min(100, Math.max(20, Math.ceil(v / 10) * 10));
}

function model(o, w, h) {
	var t = o.t || [], n = t.length, stack = o.kind === 'stack';
	var series = (o.series || []).map(function(s) {
		return (s.values || []).map(num);
	});
	var top = 0, i, k;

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
	var hi = num(o.max) != null ? num(o.max) : (o.pct ? nicePctMax(top) : Math.max(1, top));
	if (hi <= lo) hi = lo + 1;

	var t0 = n ? t[0] : 0, t1 = n ? t[n - 1] : 1;
	if (t1 <= t0) t1 = t0 + 1;
	var x = function(ms) { return Math.round((ms - t0) / (t1 - t0) * w * 10) / 10; };
	var y = function(v) { return Math.round((h - (Math.min(hi, Math.max(lo, v)) - lo) / (hi - lo) * h) * 10) / 10; };

	/* gaps: explicit gap spans from daemon + any null runs in buckets */
	var gaps = [], fromIdx = null;
	for (i = 0; i < n; i++) {
		var hole = base[i] == null;
		if (hole && fromIdx == null) fromIdx = i > 0 ? i - 1 : 0;
		if (!hole && fromIdx != null) {
			gaps.push({ x1: x(t[fromIdx]), x2: x(t[i]), from: t[fromIdx], to: t[i] });
			fromIdx = null;
		}
	}
	if (fromIdx != null && n > 0)
		gaps.push({ x1: x(t[fromIdx]), x2: w, from: t[fromIdx], to: t[n - 1] });

	/* attach boot metadata from o.gaps when a boot falls in the span */
	(o.gaps || []).forEach(function(dg) {
		var gf = dg.from * 1000, gt = dg.to * 1000;
		gaps.forEach(function(g) {
			if (dg.boot && !(gt < g.from || gf > g.to))
				g.boot = dg.boot;
		});
	});

	var acc = [];
	for (i = 0; i < n; i++) acc.push(0);
	var paths = series.map(function(vals, idx) {
		var runs = [], run = [];
		for (i = 0; i < n; i++) {
			var v = vals[i];
			if (base[i] == null || v == null) {
				if (run.length) { runs.push(run); run = []; }
				continue;
			}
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
		return {
			d: d,
			cls: (o.series[idx] && o.series[idx].cls) || ('vx-pchart-c' + ((idx % 10) + 1))
		};
	});

	var ticks = [ lo, lo + (hi - lo) / 2, hi ].map(function(v) { return { v: v, y: y(v) }; });
	var refY = num(o.refLine) != null ? y(num(o.refLine)) : null;

	return { w: w, h: h, lo: lo, hi: hi, base: base, paths: paths, gaps: gaps, ticks: ticks, refY: refY, x: x, y: y };
}

function nearest(t, frac) {
	if (!t.length) return -1;
	var target = t[0] + frac * (t[t.length - 1] - t[0]), best = 0;
	for (var i = 1; i < t.length; i++)
		if (Math.abs(t[i] - target) < Math.abs(t[best] - target)) best = i;
	return best;
}

function buildChart(o, hatchId) {
	var h = o.height || 160, m = model(o, W, h), yFmt = o.yFmt || String, kind = o.kind || 'line';
	var kids = [ svgDefsHatch(hatchId) ];

	m.gaps.forEach(function(g) {
		kids.push(svgRect('vx-perf-gap', g.x1, 0, Math.max(2, g.x2 - g.x1), h, 'url(#' + hatchId + ')'));
	});

	m.ticks.forEach(function(tk) {
		kids.push(svgLine('vx-chart-grid', 0, W, tk.y, tk.y));
	});

	if (m.refY != null) {
		kids.push(svgLine('vx-perf-refline', 0, W, m.refY, m.refY));
	}

	m.paths.forEach(function(p) {
		if (p.d)
			kids.push(svgPath('vx-chart-' + kind + ' ' + p.cls, p.d));
	});

	var cross = svgLine('vx-chart-cross', 0, 0, 0, h);
	cross.setAttribute('visibility', 'hidden');
	kids.push(cross);

	var plot = document.createElementNS(SVGNS, 'svg');
	plot.setAttribute('class', 'vx-chart-svg');
	plot.setAttribute('viewBox', '0 0 ' + W + ' ' + h);
	plot.setAttribute('preserveAspectRatio', 'none');
	plot.setAttribute('role', 'img');
	plot.setAttribute('tabindex', '0');
	plot.setAttribute('aria-label', o.label || '');
	kids.forEach(function(k) { plot.appendChild(k); });

	var axis = E('div', { 'class': 'vx-chart-axis' }, m.ticks.slice().reverse().map(function(tk) {
		return E('span', {}, [ yFmt(tk.v) ]);
	}));
	var tip = E('div', { 'class': 'vx-chart-tip', 'hidden': 'hidden' });
	var wrap = E('div', { 'class': 'vx-chart' }, [ axis, E('div', { 'class': 'vx-chart-plot' }, [ plot, tip ]) ]);

	return { o: o, m: m, plot: plot, cross: cross, tip: tip, wrap: wrap };
}

function showAt(c, idx) {
	var o = c.o, m = c.m, t = o.t || [];
	if (idx < 0 || idx >= t.length) return;
	var x = m.x(t[idx]);
	c.cross.setAttribute('x1', x);
	c.cross.setAttribute('x2', x);
	c.cross.setAttribute('visibility', 'visible');

	var lines = [];
	if (m.base[idx] == null) {
		var gap = null, ms = t[idx];
		m.gaps.forEach(function(g) {
			if (!gap && ms >= g.from && ms <= g.to) gap = g;
		});
		lines.push(o.gapFmt ? o.gapFmt(gap) : (o.xFmt ? o.xFmt(ms) : ''));
	}
	else {
		if (o.xFmt) lines.push(o.xFmt(t[idx]));
		(o.series || []).forEach(function(s) {
			var v = num((s.values || [])[idx]);
			if (v != null && (v > 0 || (o.series || []).length <= 2))
				lines.push((s.label ? s.label + ': ' : '') + (o.yFmt ? o.yFmt(v) : v));
		});
	}

	while (c.tip.firstChild) c.tip.removeChild(c.tip.firstChild);
	lines.forEach(function(l) {
		if (l) c.tip.appendChild(E('div', {}, [ l ]));
	});
	c.tip.removeAttribute('hidden');
	place(c.tip, x / W);
}

/* within the plot: on a phone the figures were cut off at its edge */
function place(tip, share) {
	var box = tip.parentNode, w = box && box.clientWidth, half = (tip.offsetWidth || 0) / 2;
	if (w > 0 && half > 0)
		tip.style.left = Math.round(Math.max(half, Math.min(w - half, share * w))) + 'px';
	else
		tip.style.left = Math.round(share * 100) + '%';
}

function hide(c) {
	c.cross.setAttribute('visibility', 'hidden');
	c.tip.setAttribute('hidden', 'hidden');
}

var seq = 0;

return baseclass.extend({
	model: model,
	nicePctMax: nicePctMax,
	nearest: nearest,

	/* Two synchronized charts sharing one crosshair (pointer + arrow keys + focusTime) */
	pair: function(optsA, optsB) {
		var idA = 'vx-perf-h-' + (++seq), idB = 'vx-perf-h-' + (++seq);
		var charts = [ buildChart(optsA, idA), buildChart(optsB, idB) ];
		var active = -1;

		function setIndex(i) {
			var t = (optsA.t && optsA.t.length) ? optsA.t : (optsB.t || []);
			if (!t.length) return;
			active = Math.max(0, Math.min(t.length - 1, i));
			charts.forEach(function(c) { showAt(c, active); });
		}

		function clear() {
			active = -1;
			charts.forEach(hide);
		}

		charts.forEach(function(c) {
			c.plot.addEventListener('mousemove', function(ev) {
				var t = c.o.t || [];
				if (!t.length) return;
				var r = c.plot.getBoundingClientRect();
				var frac = r.width ? Math.min(1, Math.max(0, (ev.clientX - r.left) / r.width)) : 0;
				setIndex(nearest(t, frac));
			});
			c.plot.addEventListener('mouseleave', clear);
			c.plot.addEventListener('keydown', function(ev) {
				var t = c.o.t || [];
				if (!t.length) return;
				if (ev.key === 'ArrowLeft') {
					ev.preventDefault();
					setIndex(active < 0 ? t.length - 1 : active - 1);
				}
				else if (ev.key === 'ArrowRight') {
					ev.preventDefault();
					setIndex(active < 0 ? 0 : active + 1);
				}
				else if (ev.key === 'Escape') {
					clear();
				}
			});
		});

		return {
			first: charts[0].wrap,
			second: charts[1].wrap,
			focusTime: function(unixSec) {
				var t = optsA.t || [], target = unixSec * 1000, best = -1, bestD = Infinity;
				for (var i = 0; i < t.length; i++) {
					var d = Math.abs(t[i] - target);
					if (d < bestD) { bestD = d; best = i; }
				}
				if (best >= 0) setIndex(best);
			},
			clear: clear
		};
	}
});
