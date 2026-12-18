'use strict';
/* Replay stand-in for luci.vantage.sqm */
const fs = require('fs');
const path = require('path');

const OBJECT = 'luci.vantage.sqm';
const DATA = JSON.parse(fs.readFileSync(path.join(__dirname, 'sqm-data.json'), 'utf8'));

let config = Object.assign({}, DATA.config);
let tests = DATA.tests.slice();
let active = null;
let dropsCum = DATA.now.dirs.down.drops + DATA.now.dirs.up.drops;
let marksCum = DATA.now.dirs.down.marks + DATA.now.dirs.up.marks;

function history(range) {
	const r = range === '24h' ? '24h' : '10m';
	const step = r === '24h' ? 60 : 2;
	const n = r === '24h' ? 60 : 30;
	const now = Math.floor(Date.now() / 1000);
	const points = [];
	for (let i = n - 1; i >= 0; i--) {
		const wave = Math.sin(i / 4) * 0.2 + 1;
		points.push({
			t: now - i * step,
			down: { rate: Math.round(72000000 * wave), drops_ps: 0.4, marks_ps: 1.0, backlog: 1514, avg_ms: +(3.5 * wave).toFixed(2), peak_ms: +(12.0 * wave).toFixed(2), tins: [] },
			up: { rate: Math.round(11000000 * wave), drops_ps: 0, marks_ps: 0.2, backlog: 0, avg_ms: +(2.1 * wave).toFixed(2), peak_ms: +(8.0 * wave).toFixed(2), tins: [] }
		});
	}
	return { v: 1, range: r, step_s: step, points };
}

function call(store, method, args) {
	args = args && typeof args === 'object' ? args : {};
	const at = Math.floor(Date.now() / 1000);
	if (method === 'status') {
		return { result: [ 0, { v: 1, sqm_installed: true, queues: DATA.queues, every_ms: 2000, config, cost: { every_ms: 2000, last_ms: 8, avg_ms: 8, skipped: 0 } } ] };
	}
	if (method === 'now') {
		const out = JSON.parse(JSON.stringify(DATA.now));
		out.at = at;
		dropsCum += 1;
		marksCum += 2;
		out.dirs.down.drops = dropsCum;
		out.dirs.down.marks = marksCum;
		return { result: [ 0, out ] };
	}
	if (method === 'history') {
		if (args.range !== '10m' && args.range !== '24h') return { result: [ 0, { error: 'invalid' } ] };
		return { result: [ 0, history(args.range) ] };
	}
	if (method === 'tests') {
		return { result: [ 0, { v: 1, tests, total: tests.length, active, next_allowed_at: null } ] };
	}
	if (method === 'set_test') {
		if (typeof args.target === 'string') config.target = args.target;
		if (typeof args.down_url === 'string') config.down_url = args.down_url;
		if (typeof args.up_url === 'string') config.up_url = args.up_url;
		return { result: [ 0, { ok: true, config } ] };
	}
	if (method === 'test_start') {
		if (active && active.state === 'running') return { result: [ 0, { error: 'busy' } ] };
		const id = '0123456789abcdef';
		active = { v: 1, id, state: 'running', phase: 'idle', started_at: at, elapsed_s: 0, ticks: 0 };
		return { result: [ 0, { id } ] };
	}
	if (method === 'test_status') {
		if (!active || args.id !== active.id) return { result: [ 0, { error: 'not_found' } ] };
		active.ticks++;
		active.elapsed_s = active.ticks;
		if (active.ticks === 2) active.phase = 'download';
		if (active.ticks >= 4) {
			const res = Object.assign({}, tests[0], { id: active.id, at });
			active = { v: 1, id: active.id, state: 'done', phase: 'done', elapsed_s: 4, result: res };
		}
		return { result: [ 0, active ] };
	}
	return { result: [ 3 ] };
}

module.exports = { OBJECT, call };
