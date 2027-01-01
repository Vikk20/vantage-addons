'use strict';
import * as t from 't';
import * as ring from 'vantage.addons.ring';

let r = ring.create(60, 4);
ring.add(r, 1000, { cpu: 10 });
ring.add(r, 1010, { cpu: 30 });
ring.add(r, 1070, { cpu: 5 });
let s = ring.series(r, 1100);
t.eq(length(s), 4, 'series length');
t.eq(s[0], null, 'empty slot');
t.eq(s[1].n, 2, 'two samples in one bucket');
t.eq(s[1].cpu, 40, 'sum');
t.eq(s[1].max.cpu, 30, 'max');
t.eq(s[2].cpu, 5, 'newest');
t.eq(s[3], null, 'nothing yet in the current minute');
t.eq(ring.add(r, 720, { cpu: 1 }), null, 'older than the slot: dropped');
// wraps around: slot of 960 reused by 1200
ring.add(r, 1200, { cpu: 7 });
s = ring.series(r, 1200);
t.eq(s[3].cpu, 7, 'wrapped newest');
t.eq(s[0].t, 1020, 'oldest kept');

let dump = json(sprintf('%J', r));
let back = ring.load(dump);
t.eq(ring.series(back, 1200), s, 'dump and load');
t.eq(ring.load({ v: 2 }), null, 'bad dump');
t.eq(ring.load({ v: 1, step: 60, size: 2, b: [ {}, {}, {} ] }), null, 'too many');

// pulled history: older buckets are taken, newer own ones stay
let mine = ring.create(60, 10);
ring.add(mine, 1200, { cpu: 1 });
let old = ring.create(60, 10);
ring.add(old, 900, { cpu: 9 });
ring.add(old, 1200, { cpu: 99 });
t.eq(ring.merge_older(mine, old, 1200), 1, 'one bucket merged');
let m = ring.series(mine, 1200);
t.eq(m[9].cpu, 1, 'own bucket kept');
t.eq(m[4].cpu, 9, 'old bucket taken');
// our oldest bucket is from a clock that was behind: history still comes in
{
	let now = 1700000000, r = ring.create(300, 288), o = ring.create(300, 288);
	for (let i = 200; i > 0; i--)
		ring.add(o, now - i * 300, { x: 1 });
	ring.add(r, now - 30 * 3600, { x: 9 });
	t.eq(ring.merge_older(r, o, now), 200, 'all of it');
}

t.done();
