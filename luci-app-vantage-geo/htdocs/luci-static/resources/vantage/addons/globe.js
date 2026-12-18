'use strict';
'require baseclass';
'require vantage.addons.globe-data as gdata';

/* A dotted globe on a plain 2D canvas (orthographic projection), with arcs
   from home to destination countries. Our own code, no library. Redraws
   only when something changes (data, size, rotation, theme); the only
   loops are a 600 ms turn (none under reduced motion) and the optional
   auto-rotation. No DOM is built from data: labels are fillText().

     var g = globe.create(canvas, {
       reducedMotion: fn -> bool,
       label: fn(arc) -> text,          an arc's label (largest 6)
       ariaLabel: fn(n) -> text,        "Globe: arcs from home to n countries"
       onFar: fn([ cc ])                destinations behind the globe, when it changes
     });
     g.setData({ home: [ lat, lon ], arcs: [ { cc, lat, lon, share, dashed, selected } ] });
     g.rotateTo(lat, lon, animate); g.onSelect(fn(cc)); g.resize(); g.destroy();
     g.setAutoRotate(on); g.redraw()

   The pure geometry is exported as math for the tests. */

var D2R = Math.PI / 180;
var ARC_SEGS = 32;
var TURN_MS = 600;
var MAX_LABELS = 6;
var HIT_PX = 12;
var KEY_STEP = 10;

/* ---- geometry ----------------------------------------------------------- */

function vec(lat, lon) {
	var a = lat * D2R, b = lon * D2R, c = Math.cos(a);
	return [ c * Math.cos(b), c * Math.sin(b), Math.sin(a) ];
}

function dot(a, b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }

/* the view frame of a globe centred on (lat0, lon0): forward, east, north */
function frame(lat0, lon0) {
	var a = lat0 * D2R, b = lon0 * D2R;
	return {
		f: vec(lat0, lon0),
		e: [ -Math.sin(b), Math.cos(b), 0 ],
		n: [ -Math.sin(a) * Math.cos(b), -Math.sin(a) * Math.sin(b), Math.cos(a) ]
	};
}

/* a point (unit sphere, or lifted above it) -> { x, y } in radii from the
   centre (y up), z towards the viewer, vis: not hidden by the sphere */
function project(fr, p) {
	var x = dot(p, fr.e), y = dot(p, fr.n), z = dot(p, fr.f);
	return { x: x, y: y, z: z, vis: z >= 0 || x * x + y * y >= 1 };
}

function toScreen(q, cx, cy, r) {
	return [ cx + q.x * r, cy - q.y * r ];
}

/* spherical interpolation between unit vectors */
function slerp(a, b, t) {
	var d = Math.max(-1, Math.min(1, dot(a, b))), w = Math.acos(d);
	if (w < 1e-6) return [ a[0], a[1], a[2] ];
	var s = Math.sin(w), ka = Math.sin((1 - t) * w) / s, kb = Math.sin(t * w) / s;
	return [ ka * a[0] + kb * b[0], ka * a[1] + kb * b[1], ka * a[2] + kb * b[2] ];
}

/* lift in the middle of an arc: proportional to the angle, at most 0.25 r
   (reached at 90 degrees) */
function arcHeight(a, b) {
	var w = Math.acos(Math.max(-1, Math.min(1, dot(a, b))));
	return w < 1e-6 ? 0 : Math.min(0.25, 0.25 * w / (Math.PI / 2));
}

/* the great circle home -> destination, lifted: segs + 1 points */
function arcPoints(a, b, segs) {
	var n = segs || ARC_SEGS, h = arcHeight(a, b), out = [];
	for (var i = 0; i <= n; i++) {
		var t = i / n, p = slerp(a, b, t), k = 1 + h * Math.sin(Math.PI * t);
		out.push([ p[0] * k, p[1] * k, p[2] * k ]);
	}
	return out;
}

/* nearest marker within px of (x, y), or null */
function hitTest(markers, x, y, px) {
	var best = null, lim = (px || HIT_PX) * (px || HIT_PX);
	for (var i = 0; i < markers.length; i++) {
		var m = markers[i], dx = m.x - x, dy = m.y - y, d = dx * dx + dy * dy;
		if (d <= lim && (!best || d < best.d)) best = { cc: m.cc, d: d };
	}
	return best ? best.cc : null;
}

/* labels [ { x, y, w, h } ] (top-left boxes) moved down until none overlap */
function nudge(boxes) {
	var placed = [];
	boxes.slice().sort(function(a, b) { return a.y - b.y; }).forEach(function(b) {
		for (var moved = true, k = 0; moved && k < 20; k++) {
			moved = false;
			for (var i = 0; i < placed.length; i++) {
				var o = placed[i];
				if (b.x < o.x + o.w && o.x < b.x + b.w && b.y < o.y + o.h && o.y < b.y + b.h) {
					b.y = o.y + o.h + 1;
					moved = true;
				}
			}
		}
		placed.push(b);
	});
	return boxes;
}

/* the land mask -> unit vectors of land cell centres (cached) */
var landCache = null;
function landPoints(data) {
	if (landCache && landCache.src === data.land) return landCache.pts;
	var bin = typeof atob === 'function' ? atob(data.land || '') : '', cols = data.cols || 180, rows = data.rows || 90;
	var cell = 180 / rows, pts = [];
	for (var i = 0; i < cols * rows && (i >> 3) < bin.length; i++)
		if (bin.charCodeAt(i >> 3) & (0x80 >> (i & 7)))
			pts.push(vec(90 - cell / 2 - Math.floor(i / cols) * cell, -180 + cell / 2 + (i % cols) * cell));
	landCache = { src: data.land, pts: pts };
	return pts;
}

function wrapLon(l) { return ((l + 180) % 360 + 360) % 360 - 180; }
function clampLat(l) { return Math.max(-85, Math.min(85, l)); }
function ease(t) { return t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2; }

/* ---- the globe ------------------------------------------------------------ */

function colour(cs, name, fb) {
	var v = cs && cs.getPropertyValue ? String(cs.getPropertyValue(name) || '').trim() : '';
	return v || fb;
}

function create(canvas, opts) {
	opts = opts || {};
	var ctx = canvas.getContext ? canvas.getContext('2d') : null;
	var st = {
		lat: 20, lon: 0, home: null, arcs: [], size: 0, dpr: 1, markers: [], far: null,
		pending: 0, turn: null, auto: 0, drag: null, sel: [], gone: false
	};
	var raf = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : function(fn) { return setTimeout(function() { fn(Date.now()); }, 16); };
	var caf = typeof cancelAnimationFrame === 'function' ? cancelAnimationFrame : clearTimeout;
	var reduced = function() { return !!(opts.reducedMotion && opts.reducedMotion()); };

	function schedule() {
		if (st.pending || st.gone) return;
		st.pending = raf(function() { st.pending = 0; draw(); });
	}

	function resize() {
		var w = Math.round(canvas.clientWidth || (canvas.getBoundingClientRect ? canvas.getBoundingClientRect().width : 0) || 320);
		w = Math.min(640, Math.max(120, w));
		var dpr = Math.min(2, (typeof window !== 'undefined' && window.devicePixelRatio) || 1);
		if (w === st.size && dpr === st.dpr) return;
		st.size = w;
		st.dpr = dpr;
		canvas.width = Math.round(w * dpr);
		canvas.height = Math.round(w * dpr);
		schedule();
	}

	function geom() {
		var c = st.size / 2;
		return { cx: c, cy: c, r: c - 8 };
	}

	function polyline(pts) {
		ctx.beginPath();
		ctx.moveTo(pts[0][0], pts[0][1]);
		for (var i = 1; i < pts.length; i++) ctx.lineTo(pts[i][0], pts[i][1]);
		ctx.stroke();
	}

	function drawArc(a, fr, g, homeV, dv, col, anySel) {
		var pts = arcPoints(homeV, dv, ARC_SEGS).map(function(p) { return project(fr, p); });
		ctx.lineWidth = 1 + 5 * Math.sqrt(Math.max(0, Math.min(1, a.share || 0)));
		ctx.strokeStyle = a.selected ? col.accent : col.arc;
		ctx.setLineDash(a.dashed ? [ 5, 4 ] : []);
		ctx.lineCap = 'round';
		var front = anySel && !a.selected ? 0.4 : 1, run = [], vis = null;
		var flush = function() {
			if (run.length > 1) {
				ctx.globalAlpha = vis ? front : 0.15;
				polyline(run);
			}
		};
		pts.forEach(function(q) {
			var s = toScreen(q, g.cx, g.cy, g.r);
			if (vis !== null && q.vis !== vis) {
				var last = run[run.length - 1];
				flush();
				run = [ last ];
			}
			vis = q.vis;
			run.push(s);
		});
		flush();
		ctx.globalAlpha = 1;
		ctx.setLineDash([]);
	}

	function draw() {
		if (!ctx || st.gone) return;
		var cs = typeof getComputedStyle === 'function' ? getComputedStyle(canvas) : null;
		var col = {
			surface: colour(cs, '--vt-surface-2', colour(cs, '--v-surface-2', '#f2f4f7')),
			line: colour(cs, '--vt-line', colour(cs, '--v-line', '#d0d5dd')),
			land: colour(cs, '--vt-text-3', colour(cs, '--v-text-3', '#667085')),
			arc: colour(cs, '--vt-chart-1', colour(cs, '--v-chart-1', '#2e90fa')),
			accent: colour(cs, '--vt-accent', colour(cs, '--v-accent', '#7a5af8')),
			text: colour(cs, '--vt-text', colour(cs, '--v-text', '#101828')),
			bg: colour(cs, '--vt-surface', colour(cs, '--v-surface', '#ffffff'))
		};
		var g = geom(), fr = frame(st.lat, st.lon), homeV = st.home ? vec(st.home[0], st.home[1]) : null;
		ctx.setTransform(st.dpr, 0, 0, st.dpr, 0, 0);
		ctx.clearRect(0, 0, st.size, st.size);
		ctx.globalAlpha = 1;
		ctx.setLineDash([]);

		/* sphere and rim */
		ctx.beginPath();
		ctx.arc(g.cx, g.cy, g.r, 0, 2 * Math.PI);
		ctx.fillStyle = col.surface;
		ctx.fill();
		ctx.lineWidth = 1;
		ctx.strokeStyle = col.line;
		ctx.stroke();

		/* land dots, front hemisphere */
		var land = landPoints(gdata);
		ctx.fillStyle = col.land;
		ctx.globalAlpha = 0.35;
		for (var i = 0; i < land.length; i++) {
			var v = land[i];
			if (dot(v, fr.f) <= 0) continue;
			ctx.fillRect(g.cx + dot(v, fr.e) * g.r - 1, g.cy - dot(v, fr.n) * g.r - 1, 2, 2);
		}
		ctx.globalAlpha = 1;

		/* arcs: smallest first, the selected one last */
		var anySel = st.arcs.some(function(a) { return a.selected; });
		var order = st.arcs.slice().sort(function(a, b) { return (a.selected ? 1 : 0) - (b.selected ? 1 : 0) || a.share - b.share; });
		var markers = [], far = [];
		order.forEach(function(a) {
			var dv = vec(a.lat, a.lon), dq = project(fr, dv);
			if (homeV) drawArc(a, fr, g, homeV, dv, col, anySel);
			if (dq.vis) {
				var s = toScreen(dq, g.cx, g.cy, g.r);
				markers.push({ cc: a.cc, x: s[0], y: s[1], a: a });
				ctx.beginPath();
				ctx.arc(s[0], s[1], a.selected ? 4.5 : 3, 0, 2 * Math.PI);
				ctx.fillStyle = a.selected ? col.accent : col.arc;
				ctx.fill();
			}
			else
				far.push(a.cc);
		});

		/* home */
		if (homeV) {
			var hq = project(fr, homeV);
			if (hq.vis) {
				var hs = toScreen(hq, g.cx, g.cy, g.r);
				ctx.beginPath();
				ctx.arc(hs[0], hs[1], 5.5, 0, 2 * Math.PI);
				ctx.fillStyle = col.accent;
				ctx.fill();
				ctx.lineWidth = 2;
				ctx.strokeStyle = col.bg;
				ctx.stroke();
			}
		}

		/* labels of the largest visible arcs, nudged apart */
		ctx.font = '600 12px sans-serif';
		ctx.textBaseline = 'top';
		var top = markers.slice().sort(function(a, b) { return b.a.share - a.a.share; }).slice(0, MAX_LABELS);
		var boxes = top.map(function(m) {
			var t = opts.label ? String(opts.label(m.a)) : m.cc;
			var w = ctx.measureText ? ctx.measureText(t).width : t.length * 7;
			return { x: Math.max(2, Math.min(st.size - w - 8, m.x + 6)), y: m.y - 7, w: w + 6, h: 16, t: t };
		});
		nudge(boxes).forEach(function(b) {
			ctx.globalAlpha = 0.85;
			ctx.fillStyle = col.bg;
			ctx.fillRect(b.x - 2, b.y - 1, b.w, b.h);
			ctx.globalAlpha = 1;
			ctx.fillStyle = col.text;
			ctx.fillText(b.t, b.x + 1, b.y + 1);
		});

		st.markers = markers;
		var fk = far.sort().join(',');
		if (fk !== st.far) {
			st.far = fk;
			if (opts.onFar) opts.onFar(far);
		}
	}

	/* ---- rotation ---- */

	function stopTurn() {
		if (st.turn) { caf(st.turn.id); st.turn = null; }
	}

	function rotateTo(lat, lon, animate) {
		stopTurn();
		lat = clampLat(+lat || 0);
		lon = wrapLon(+lon || 0);
		if (!animate || reduced()) {
			st.lat = lat;
			st.lon = lon;
			schedule();
			return;
		}
		var from = { lat: st.lat, lon: st.lon }, dl = wrapLon(lon - st.lon), t0 = null;
		var step = function(ts) {
			if (st.gone) return;
			if (t0 == null) t0 = ts;
			var k = Math.min(1, (ts - t0) / TURN_MS), e = ease(k);
			st.lat = from.lat + (lat - from.lat) * e;
			st.lon = wrapLon(from.lon + dl * e);
			draw();
			st.turn = k < 1 ? { id: raf(step) } : null;
		};
		st.turn = { id: raf(step) };
	}

	function setAutoRotate(on) {
		if (st.auto) { caf(st.auto); st.auto = 0; }
		if (!on || reduced()) return;
		var spin = function() {
			if (st.gone) return;
			if (!st.drag) st.lon = wrapLon(st.lon + 0.15);
			draw();
			st.auto = raf(spin);
		};
		st.auto = raf(spin);
	}

	/* ---- input ---- */

	function local(ev) {
		var r = canvas.getBoundingClientRect ? canvas.getBoundingClientRect() : { left: 0, top: 0 };
		return [ ev.clientX - r.left, ev.clientY - r.top ];
	}

	function select(cc) {
		st.sel.forEach(function(fn) { fn(cc); });
	}

	var on = {
		pointerdown: function(ev) {
			stopTurn();
			st.drag = { p: local(ev), lat: st.lat, lon: st.lon, moved: false };
			if (canvas.setPointerCapture && ev.pointerId != null) try { canvas.setPointerCapture(ev.pointerId); } catch (e) {}
		},
		pointermove: function(ev) {
			if (!st.drag) return;
			var p = local(ev), dx = p[0] - st.drag.p[0], dy = p[1] - st.drag.p[1], r = geom().r || 1;
			if (Math.abs(dx) + Math.abs(dy) > 3) st.drag.moved = true;
			if (!st.drag.moved) return;
			st.lon = wrapLon(st.drag.lon - dx / r / D2R);
			st.lat = clampLat(st.drag.lat + dy / r / D2R);
			schedule();
		},
		pointerup: function(ev) {
			var d = st.drag;
			st.drag = null;
			if (d && !d.moved) {
				var p = local(ev), cc = hitTest(st.markers, p[0], p[1], HIT_PX);
				if (cc) select(cc);
			}
		},
		pointercancel: function() { st.drag = null; },
		dblclick: function(ev) {
			if (ev.preventDefault) ev.preventDefault();
			if (st.home) rotateTo(st.home[0], st.home[1], true);
		},
		keydown: function(ev) {
			var k = ev.key, done = true;
			if (k === 'ArrowLeft') rotateTo(st.lat, st.lon - KEY_STEP, false);
			else if (k === 'ArrowRight') rotateTo(st.lat, st.lon + KEY_STEP, false);
			else if (k === 'ArrowUp') rotateTo(st.lat + KEY_STEP, st.lon, false);
			else if (k === 'ArrowDown') rotateTo(st.lat - KEY_STEP, st.lon, false);
			else if (k === 'Home') { if (st.home) rotateTo(st.home[0], st.home[1], true); }
			else done = false;
			if (done && ev.preventDefault) ev.preventDefault();
		}
	};
	Object.keys(on).forEach(function(k) { canvas.addEventListener(k, on[k]); });
	canvas.setAttribute('tabindex', '0');
	canvas.setAttribute('role', 'img');

	/* theme switches and size changes redraw */
	var ro = typeof ResizeObserver === 'function' ? new ResizeObserver(function() { resize(); }) : null;
	if (ro) ro.observe(canvas);
	var mo = typeof MutationObserver === 'function' && typeof document !== 'undefined' ? new MutationObserver(schedule) : null;
	if (mo) mo.observe(document.documentElement, { attributes: true });
	var mq = typeof window !== 'undefined' && window.matchMedia ? window.matchMedia('(prefers-color-scheme: dark)') : null;
	if (mq && mq.addEventListener) mq.addEventListener('change', schedule);

	resize();

	return {
		setData: function(d) {
			d = d || {};
			var had = !!st.home;
			st.home = Array.isArray(d.home) && isFinite(d.home[0]) && isFinite(d.home[1]) && d.home[0] !== null ? [ +d.home[0], +d.home[1] ] : null;
			st.arcs = (Array.isArray(d.arcs) ? d.arcs : []).filter(function(a) { return a && a.lat != null && a.lon != null && isFinite(a.lat) && isFinite(a.lon); });
			if (opts.ariaLabel) canvas.setAttribute('aria-label', String(opts.ariaLabel(st.arcs.length)));
			if (!had && st.home) { st.lat = clampLat(st.home[0]); st.lon = wrapLon(st.home[1]); }
			schedule();
		},
		rotateTo: rotateTo,
		onSelect: function(fn) { if (typeof fn === 'function') st.sel.push(fn); },
		resize: resize,
		redraw: schedule,
		setAutoRotate: setAutoRotate,
		/* for the tests */
		state: function() { return { lat: st.lat, lon: st.lon, markers: st.markers.slice(), size: st.size }; },
		drawNow: draw,
		destroy: function() {
			st.gone = true;
			stopTurn();
			if (st.auto) caf(st.auto);
			if (st.pending) caf(st.pending);
			Object.keys(on).forEach(function(k) { canvas.removeEventListener(k, on[k]); });
			if (ro) ro.disconnect();
			if (mo) mo.disconnect();
			if (mq && mq.removeEventListener) mq.removeEventListener('change', schedule);
		}
	};
}

return baseclass.extend({
	create: create,
	data: gdata,
	/* the country's reference point, or null */
	point: function(cc) {
		var p = gdata && gdata.cc && gdata.cc[String(cc || '').toUpperCase()];
		return p ? [ p[0], p[1] ] : null;
	},
	math: {
		vec: vec, frame: frame, project: project, toScreen: toScreen, slerp: slerp,
		arcHeight: arcHeight, arcPoints: arcPoints, hitTest: hitTest, nudge: nudge,
		landPoints: landPoints, wrapLon: wrapLon
	}
});
