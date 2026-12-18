// vantage-addons-common: the governor. Each sampling job measures its own
// wall time and stretches its interval so that it stays within a share of
// one core: next = max(configured, last run * k), k = 100 idle (1 %),
// 16 with a viewer (about 6 %). cost() reports the process's own CPU
// share and RSS from /proc/self.
// SPDX-License-Identifier: GPL-3.0-or-later
//
//   let j = job('table', 60000, 3000);    idle and viewing intervals (ms)
//   let res = run(j, fn);                 times fn(), returns its result
//   every(j, viewing) -> ms               interval to arm the timer with
//   report(j) -> { every_ms, last_ms, avg_ms, skipped }

'use strict';

import { readfile } from 'fs';

const K_IDLE = 100;
const K_VIEW = 16;

export function now_ms() {
	let t = clock(true);
	return t[0] * 1000 + int(t[1] / 1000000);
}

function now_us() {
	let t = clock(true);
	return t[0] * 1000000 + int(t[1] / 1000);
}

export function job(name, idle_ms, view_ms) {
	return { name, idle_ms: int(idle_ms), view_ms: int(view_ms ?? idle_ms), last_ms: 0, avg_ms: 0, runs: 0, skipped: 0, every_ms: int(idle_ms) };
}

export function set(j, idle_ms, view_ms) {
	j.idle_ms = int(idle_ms);
	j.view_ms = int(view_ms ?? idle_ms);
}

// record one run's wall time (ms, may be fractional)
export function took(j, ms) {
	j.last_ms = ms;
	j.avg_ms = j.runs ? (j.avg_ms * 0.8 + ms * 0.2) : ms;
	j.runs++;
}

export function run(j, fn, ...args) {
	let t0 = now_us();
	let res = fn(...args);
	took(j, (now_us() - t0) / 1000.0);
	return res;
}

export function skip(j) {
	j.skipped++;
}

export function every(j, viewing) {
	let base = viewing ? j.view_ms : j.idle_ms, k = viewing ? K_VIEW : K_IDLE;
	let ms = int(j.last_ms * k);
	j.every_ms = (ms > base) ? ms : base;
	return j.every_ms;
}

export function report(j) {
	return {
		every_ms: j.every_ms,
		last_ms: int(j.last_ms + 0.5),
		avg_ms: int(j.avg_ms + 0.5),
		skipped: j.skipped
	};
}

// the process's own cost: CPU % of one core since the previous call, RSS.
// stat_text / status_text and hz only for tests.
let prev = null;

export function cost(stat_text, status_text, at_ms, hz) {
	let stat = stat_text ?? readfile('/proc/self/stat', 1024) ?? '';
	let status = status_text ?? readfile('/proc/self/status', 4096) ?? '';
	let at = at_ms ?? now_ms();
	hz ??= 100;

	// fields after the ")" of comm: state is 3rd, utime 14th, stime 15th
	let p = rindex(stat, ')'), f = split(substr(stat, p + 2), ' ');
	let ticks = int(f[11] ?? 0) + int(f[12] ?? 0);

	let rss = 0, i = index(status, 'VmRSS:');
	if (i >= 0) {
		let line = substr(status, i + 6, 32);
		rss = int(trim(split(line, 'k')[0]));
	}

	let pct = null;
	if (prev != null && at > prev.at)
		pct = int(((ticks - prev.ticks) * 1000.0 / hz) / (at - prev.at) * 1000) / 10.0;
	prev = { ticks, at };

	return { cpu_pct: pct, rss_kb: rss };
}

export function reset_cost() {
	prev = null;
}
