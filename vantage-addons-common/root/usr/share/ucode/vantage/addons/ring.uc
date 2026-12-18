// vantage-addons-common: fixed-size time series (e.g. 60 one-minute or
// 288 five-minute buckets). A ring is a plain object, so it goes into a
// sync blob as it is and comes back with load().
// SPDX-License-Identifier: GPL-3.0-or-later
//
//   let r = create(60, 60);              step 60 s, 60 buckets
//   add(r, t, sample[, fold]);           fold(bucket|null, sample) -> bucket
//   series(r, now) -> [ bucket|null ]    oldest first, `size` long, ending at now's slot
//   load(obj) -> ring|null               a dump of another process (validated)
//   merge_older(r, other)                take other's buckets older than r's oldest own one

'use strict';

// default fold: count, sums of the numbers, maxima in `max`
export function fold_sum(b, s) {
	b ??= { n: 0, max: {} };
	b.n++;
	for (let k, v in s) {
		if (type(v) != 'int' && type(v) != 'double')
			continue;
		b[k] = (b[k] ?? 0) + v;
		if (b.max[k] == null || v > b.max[k])
			b.max[k] = v;
	}
	return b;
}

export function create(step, size) {
	return { v: 1, step: int(step), size: int(size), b: [] };
}

function slot(r, t) {
	return int(t / r.step) * r.step;
}

export function add(r, t, sample, fold) {
	let ts = slot(r, t), i = int(ts / r.step) % r.size, cur = r.b[i];

	if (cur != null && cur.t > ts)
		return null;          // older than what the slot holds now: dropped
	if (cur != null && cur.t != ts)
		cur = null;

	let b = (fold ?? fold_sum)(cur, sample);
	b.t = ts;
	r.b[i] = b;
	return b;
}

// buckets from now - (size-1)*step to now, null where nothing was added
export function series(r, now) {
	let end = slot(r, now), out = [];
	for (let k = r.size - 1; k >= 0; k--) {
		let ts = end - k * r.step, b = r.b[int(ts / r.step) % r.size];
		push(out, (b != null && b.t == ts) ? b : null);
	}
	return out;
}

export function oldest(r) {
	let t = null;
	for (let b in r.b)
		if (b != null && (t == null || b.t < t))
			t = b.t;
	return t;
}

export function load(o) {
	if (type(o) != 'object' || o.v != 1 || type(o.step) != 'int' || type(o.size) != 'int' ||
	    o.step < 1 || o.size < 1 || o.size > 10000 || type(o.b) != 'array' || length(o.b) > o.size)
		return null;
	let r = create(o.step, o.size);
	for (let b in o.b)
		if (type(b) == 'object' && type(b.t) == 'int' && b.t % o.step == 0)
			r.b[int(b.t / o.step) % o.size] = b;
	return r;
}

// history pulled back after a restart: buckets older than our first own
// one (and still inside the window at `now`) are taken over
export function merge_older(r, other, now) {
	if (other == null || other.step != r.step)
		return 0;
	let first = oldest(r) ?? slot(r, now) + r.step, from = slot(r, now) - (r.size - 1) * r.step, n = 0;
	for (let b in other.b) {
		if (b == null || b.t >= first || b.t < from)
			continue;
		let i = int(b.t / r.step) % r.size;
		if (r.b[i] == null || r.b[i].t < b.t) {
			r.b[i] = b;
			n++;
		}
	}
	return n;
}
