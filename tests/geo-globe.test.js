'use strict';
/* luci-app-vantage-geo: the globe's geometry, hit-testing, drawing on a
   recording canvas, size budgets and the absence of DOM sinks */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { load, file } = require('./luci-stub');

const globe = load('vantage.addons.globe');
const M = globe.math;
const near = (a, b, msg, eps) => assert.ok(Math.abs(a - b) < (eps || 1e-9), `${msg}: ${a} vs ${b}`);

test('globe: projection centre, antipode, limb', () => {
	for (const [ lat, lon ] of [ [ 0, 0 ], [ 20, 78 ], [ -33.9, 151.2 ], [ 60, -170 ] ]) {
		const fr = M.frame(lat, lon);
		const q = M.project(fr, M.vec(lat, lon));
		near(q.x, 0, 'centre x');
		near(q.y, 0, 'centre y');
		assert.ok(q.vis, 'centre visible');
		const s = M.toScreen(q, 160, 160, 150);
		assert.deepStrictEqual(s.map(Math.round), [ 160, 160 ], 'centre maps to the canvas centre');
		const anti = M.project(fr, M.vec(-lat, M.wrapLon(lon + 180)));
		near(anti.z, -1, 'antipode behind');
		assert.ok(!anti.vis, 'antipode hidden');
	}
	const fr = M.frame(0, 0);
	const east = M.project(fr, M.vec(0, 90));
	near(east.x, 1, 'east limb x');
	const north = M.project(fr, M.vec(45, 0));
	assert.ok(north.y > 0, 'north is up');
	assert.ok(M.toScreen(north, 100, 100, 50)[1] < 100, 'north above the centre on screen');
	/* a lifted point just behind the limb but outside the disc is seen */
	assert.ok(M.project(fr, [ -0.1, 1.2, 0 ]).vis, 'lifted beyond the limb');
	assert.ok(!M.project(fr, [ -0.5, 0.5, 0 ]).vis, 'behind the disc');
});

test('globe: slerp and arc points', () => {
	const a = M.vec(20, 78), b = M.vec(1.3, 103.8);
	const s0 = M.slerp(a, b, 0), s1 = M.slerp(a, b, 1), sm = M.slerp(a, b, 0.5);
	for (let i = 0; i < 3; i++) { near(s0[i], a[i], 'start'); near(s1[i], b[i], 'end'); }
	near(Math.hypot(...sm), 1, 'stays on the sphere');
	near(Math.hypot(...sm.map((x, i) => x - a[i])), Math.hypot(...sm.map((x, i) => x - b[i])), 'midpoint equidistant');
	const pts = M.arcPoints(a, b, 32);
	assert.strictEqual(pts.length, 33);
	for (let i = 0; i < 3; i++) { near(pts[0][i], a[i], 'arc start'); near(pts[32][i], b[i], 'arc end'); }
	const h = M.arcHeight(a, b);
	near(Math.hypot(...pts[16]), 1 + h, 'lifted most in the middle');
	assert.ok(h > 0 && h < 0.25);
	near(M.arcHeight(M.vec(0, 0), M.vec(0, 179)), 0.25, 'capped at a quarter radius');
	assert.strictEqual(M.arcHeight(a, a), 0);
	near(Math.hypot(...M.slerp(a, a, 0.3)), 1, 'same point');
});

test('globe: hit-testing and label nudging', () => {
	const ms = [ { cc: 'IN', x: 100, y: 100 }, { cc: 'SG', x: 108, y: 100 }, { cc: 'DE', x: 10, y: 10 } ];
	assert.strictEqual(M.hitTest(ms, 101, 101, 12), 'IN');
	assert.strictEqual(M.hitTest(ms, 107, 99, 12), 'SG', 'nearest wins');
	assert.strictEqual(M.hitTest(ms, 60, 60, 12), null);
	const boxes = M.nudge([ { x: 0, y: 10, w: 50, h: 16 }, { x: 10, y: 12, w: 50, h: 16 }, { x: 200, y: 12, w: 50, h: 16 } ]);
	assert.strictEqual(boxes[0].y, 10);
	assert.strictEqual(boxes[1].y, 27, 'moved below the first');
	assert.strictEqual(boxes[2].y, 12, 'no overlap, not moved');
});

test('globe: land data decodes to plausible dots, countries have points', () => {
	const pts = M.landPoints(globe.data);
	assert.ok(pts.length > 3000 && pts.length < 8000, 'land cells ' + pts.length);
	assert.deepStrictEqual(globe.point('in'), globe.data.cc.IN, 'case-insensitive');
	assert.ok(globe.point('IN')[0] > 8 && globe.point('IN')[0] < 35 && globe.point('IN')[1] > 68 && globe.point('IN')[1] < 97, 'India is where India is');
	assert.ok(globe.point('SG') && globe.point('HK'), 'small countries have points');
	assert.strictEqual(globe.point('ZZ'), null);
});

function fakeCanvas() {
	const ops = [];
	const ctx = new Proxy({ measureText: (t) => ({ width: t.length * 7 }) }, {
		get: (o, k) => k in o ? o[k] : (typeof k === 'string' ? (...a) => ops.push([ k, ...a ]) : undefined),
		set: (o, k, v) => { o[k] = v; ops.push([ '=' + k, v ]); return true; }
	});
	const listeners = {};
	const attrs = {};
	return {
		ops, listeners, attrs, clientWidth: 320,
		getContext: () => ctx,
		getBoundingClientRect: () => ({ left: 0, top: 0, width: 320, height: 320 }),
		addEventListener: (k, fn) => { listeners[k] = fn; },
		removeEventListener: (k) => { delete listeners[k]; },
		setAttribute: (k, v) => { attrs[k] = v; }
	};
}

test('globe: draws arcs, markers and labels; input rotates and selects', () => {
	const c = fakeCanvas();
	let far = null, picked = [];
	const g = globe.create(c, { reducedMotion: () => true, label: (a) => a.cc + ' ' + Math.round(a.share * 100) + ' %', ariaLabel: (n) => 'arcs to ' + n, onFar: (l) => { far = l; } });
	g.onSelect((cc) => picked.push(cc));
	g.setData({ home: [ 20, 78 ], arcs: [
		{ cc: 'IN', lat: 20, lon: 78, share: 0.7 },
		{ cc: 'SG', lat: 1.3, lon: 103.8, share: 0.2, dashed: true },
		{ cc: 'US', lat: 39, lon: -98, share: 0.1, selected: true },
		{ cc: 'XX', lat: null, lon: null, share: 0.1 }
	] });
	assert.strictEqual(c.attrs['aria-label'], 'arcs to 3', 'unplaced left out');
	assert.strictEqual(c.attrs.role, 'img');
	assert.strictEqual(c.attrs.tabindex, '0');
	g.drawNow();
	const st = g.state();
	assert.strictEqual(st.size, 320);
	assert.strictEqual(c.width, 320 * 1);
	near(st.lat, 20, 'centred on home');
	assert.deepStrictEqual(st.markers.map(m => m.cc).sort(), [ 'IN', 'SG' ]);
	assert.deepStrictEqual(far, [ 'US' ], 'far side reported');
	const texts = c.ops.filter(o => o[0] === 'fillText').map(o => o[1]);
	assert.deepStrictEqual(texts.sort(), [ 'IN 70 %', 'SG 20 %' ]);
	assert.ok(c.ops.some(o => o[0] === 'setLineDash' && o[1].length === 2), 'dashed arc');
	/* click on a marker selects it */
	const sg = st.markers.find(m => m.cc === 'SG');
	c.listeners.pointerdown({ clientX: sg.x, clientY: sg.y, pointerId: 1 });
	c.listeners.pointerup({ clientX: sg.x + 1, clientY: sg.y });
	assert.deepStrictEqual(picked, [ 'SG' ]);
	/* drag rotates, no selection */
	c.listeners.pointerdown({ clientX: 100, clientY: 100 });
	c.listeners.pointermove({ clientX: 160, clientY: 100 });
	c.listeners.pointerup({ clientX: 160, clientY: 100 });
	assert.ok(g.state().lon < 78 - 10, 'dragged east-to-west');
	assert.deepStrictEqual(picked, [ 'SG' ]);
	/* keys */
	const lon = g.state().lon;
	let prevented = 0;
	c.listeners.keydown({ key: 'ArrowRight', preventDefault: () => prevented++ });
	near(g.state().lon, lon + 10, 'arrow rotates 10 degrees', 1e-6);
	c.listeners.keydown({ key: 'Home', preventDefault: () => prevented++ });
	near(g.state().lon, 78, 'Home recentres instantly under reduced motion', 1e-6);
	c.listeners.keydown({ key: 'a', preventDefault: () => prevented++ });
	assert.strictEqual(prevented, 2);
	g.rotateTo(1.3, 103.8, true);
	near(g.state().lon, 103.8, 'no animation under reduced motion', 1e-6);
	g.destroy();
	assert.deepStrictEqual(Object.keys(c.listeners), []);
});

test('globe: size budgets and no DOM sinks', () => {
	const js = file('vantage.addons.globe'), data = file('vantage.addons.globe-data');
	assert.ok(fs.statSync(js).size <= 20 * 1024, 'globe.js <= 20 KB: ' + fs.statSync(js).size);
	assert.ok(fs.statSync(data).size <= 16 * 1024, 'globe-data.js <= 16 KB: ' + fs.statSync(data).size);
	for (const f of [ js, data ]) {
		const src = fs.readFileSync(f, 'utf8');
		assert.ok(!/innerHTML|outerHTML|insertAdjacentHTML|document\.write|\bE\(|createElement|eval\(|new Function/.test(src), path.basename(f) + ': no DOM sinks');
		assert.ok(!/https?:\/\//.test(src), path.basename(f) + ': nothing fetched');
	}
});
