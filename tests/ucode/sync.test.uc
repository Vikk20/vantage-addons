'use strict';
import * as t from 't';
import * as sync from 'vantage.addons.sync';

// io double: a clock, outbox mtimes, a queue of transfers to answer by hand
let clock = 1000, mtimes = {}, runs = [], pulled = [], saved = null, on_pull = null;
let io = {
	now: () => clock,
	mtime: (b) => mtimes[b],
	run: (verb, blob, done) => push(runs, { verb, blob, done }),
	pulled: (b) => { push(pulled, b); on_pull?.(b); },
	save: (st) => saved = st
};
function answer(res) {
	let r = shift(runs);
	r.done(res);
	return r;
}

let s = sync.create({ enabled: true, interval: 1800, blobs: [ 'perf-24h', 'wifi-rooms' ] }, io);
sync.boot(s);
mtimes['perf-24h'] = 990;
t.ok(sync.tick(s), 'starts a transfer');
t.eq([ runs[0].verb, runs[0].blob ], [ 'get', 'perf-24h' ], 'pulls first');
t.ok(!sync.tick(s), 'one at a time');

// the server is down: the pull is retried, and the push held back
let r = answer({ error: 'connect' });
t.eq([ runs[0].verb, runs[0].blob ], [ 'get', 'wifi-rooms' ], 'next pull');
answer({ error: 'connect' });
t.eq(length(runs), 0, 'no push while pulls are pending');
t.eq(sync.status(s).blobs['perf-24h'], { error: 'connect', pending: true }, 'status says pending');
clock += 29;
t.ok(!sync.tick(s), 'retry not before 30 s');
clock += 1;
sync.tick(s);
t.eq(runs[0].verb, 'get', 'retry is a pull, still no push');
answer({ error: 'timeout' });
t.eq(runs[0].blob, 'wifi-rooms', 'other blob retried in turn');
answer({ error: 'timeout' });
t.eq(length(runs), 0, 'nothing else to do');
clock += 60;
sync.tick(s);
// the server is back: the pull succeeds, merges, and releases the push
on_pull = (b) => { mtimes[b] = 1100; };
answer({ ok: true });
on_pull = null;
t.eq(pulled, [ 'perf-24h' ], 'pulled event');
t.eq([ runs[0].verb, runs[0].blob ], [ 'get', 'wifi-rooms' ], 'other pull still first');
answer({ error: 'missing' });
t.eq([ runs[0].verb, runs[0].blob ], [ 'put', 'perf-24h' ], 'push released after the pull');
answer({ ok: true, gen: 7, size: 321 });
t.eq(sync.status(s).blobs['perf-24h'].size, 321, 'pushed size');
t.ok(!sync.tick(s), 'unchanged blob not pushed again');
mtimes['perf-24h'] = 1200;
t.ok(!sync.tick(s), 'changed, but within the interval');
sync.push_now(s, 'perf-24h');
t.ok(sync.tick(s), 'push now');
answer({ error: 'quota' });
t.ok(!sync.tick(s), 'quota: this version skipped');
mtimes['perf-24h'] = 1300;
sync.push_now(s);
sync.tick(s);
answer({ error: 'connect' });
t.ok(!sync.tick(s), 'push backoff');
clock += 61;
t.ok(sync.tick(s), 'retried after 60 s');
answer({ ok: true });
t.eq(saved.blobs['perf-24h'].pushed_mtime, 1300, 'state saved');

// written again while the push ran: still owed, not an interval later
mtimes['perf-24h'] = 1400;
sync.push_now(s, 'perf-24h');
sync.tick(s);
mtimes['perf-24h'] = 1401;
answer({ ok: true });
t.eq([ runs[0]?.verb, runs[0]?.blob ], [ 'put', 'perf-24h' ], 'the newer copy goes at once');
answer({ ok: true });
t.ok(!length(runs) && !sync.tick(s), 'then it is done');

// a pull that keeps failing is retried for as long as it takes: a push
// before it would overwrite the history the server keeps
let s2 = sync.create({ enabled: true, interval: 60, blobs: [ 'roam-log' ] }, io);
mtimes['roam-log'] = 5;
sync.boot(s2);
for (let i = 0; i < 40; i++) {
	clock += 600;
	if (sync.tick(s2)) {
		t.eq(runs[0].verb, 'get', 'still pulling, no push');
		answer({ error: (i % 2) ? 'connect' : 'bad' });
	}
}
t.eq(s2.b['roam-log'].pull, 'pending', 'pull never given up');
t.eq(length(runs), 0, 'no push before the pull');
clock += 600;
sync.tick(s2);
answer({ ok: true });
t.eq(s2.b['roam-log'].pull, 'done', 'pulled in the end');

// a boot after a power cut: the clock is hours behind until NTP sets it
{
	let c = 1000000, r = [], m = { 'geo-days': '1.1' };
	let b = sync.create({ enabled: true, interval: 60, blobs: [ 'geo-days' ] }, {
		now: () => c, mtime: (x) => m[x], save: () => null, pulled: () => null,
		run: (verb, blob, done) => push(r, { verb, blob, done })
	});
	sync.boot(b);
	sync.tick(b);
	shift(r).done({ error: 'connect' });
	c += 9 * 3600;
	sync.tick(b);
	shift(r).done({ error: 'connect' });
	c += 600;
	sync.tick(b);
	t.eq(r[0]?.verb, 'get', 'clock set forward: still a pull, not a push');
	shift(r).done({ error: 'connect' });
	c -= 9 * 3600;
	sync.tick(b);
	t.eq(r[0]?.verb, 'get', 'clock set back: the retry does not wait for hours');
	shift(r).done({ ok: true });
}

// a daemon restarted after an older version had given up pulls again
{
	let r = [];
	let b = sync.create({ enabled: true, interval: 60, blobs: [ 'geo-days' ] }, {
		now: () => clock, mtime: (x) => '1.1', save: () => null, pulled: () => null,
		run: (verb, blob, done) => push(r, { verb, blob, done })
	});
	sync.restore(b, { blobs: { 'geo-days': { pull: 'failed', error: 'connect' } } });
	sync.tick(b);
	t.eq(r[0]?.verb, 'get', 'a given-up pull is taken up again');
}

// disabled: nothing at all; enabling pulls first
let s3 = sync.create({ enabled: false, blobs: [ 'sqm-tests' ] }, io);
sync.boot(s3);
t.ok(!sync.tick(s3), 'disabled does nothing');
sync.configure(s3, { enabled: true, blobs: [ 'sqm-tests' ] });
runs = [];
sync.tick(s3);
t.eq(runs[0].verb, 'get', 'enabled later: pull first');
t.eq(sync.status(s3).enabled, true, 'status');

// an outbox copy written before the pull and not rewritten by the merge
// (or rewritten later, by another process) is never pushed
{
	let m2 = {}, r2 = [];
	let s2 = sync.create({ enabled: true, interval: 1800, blobs: [ 'geo-days' ] }, {
		now: () => clock, mtime: (b) => m2[b], save: () => null, pulled: () => null,
		run: (verb, blob, done) => push(r2, { verb, blob, done })
	});
	sync.boot(s2);
	m2['geo-days'] = '500.1';
	sync.tick(s2);
	shift(r2).done({ ok: true });
	t.eq(length(r2), 0, 'stale pre-pull outbox not pushed');
	t.ok(!sync.tick(s2), 'still not pushed');
	m2['geo-days'] = '500.2';
	t.ok(sync.tick(s2), 'merged copy (same second, new inode) pushed');
	t.eq([ r2[0].verb, r2[0].blob ], [ 'put', 'geo-days' ], 'put');
	shift(r2).done({ ok: true });
	// a push made outside tick is booked
	m2['geo-days'] = '600.3';
	sync.pushed(s2, 'geo-days', '600.3', { ok: true, gen: 9 });
	t.eq(sync.owed(s2), [], 'nothing owed after a booked push');
}

t.done();
