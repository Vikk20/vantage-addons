// vantage-addons-common: the off-router sync client's schedule (spec 06).
// Decides what to pull and push and when; one transfer at a time. The
// transfers themselves are /usr/libexec/vantage-addons/sync-ssh, started
// by the daemon through io.run(). Pure apart from io, so the rules can be
// tested without a network:
//
//   let s = create(cfg, io);
//     cfg = { enabled, interval (s), blobs: [ names ] }
//     io  = { run(verb, blob, done(res)), mtime(blob) -> int|null,
//             now() -> s, pulled(blob), save(state) }
//     res = { ok: true, gen? } | { error: 'connect'|'timeout'|'hostkey'|'missing'|... }
//   boot(s); tick(s); push_now(s, blob|null); pull_now(s, blob|null); configure(s, cfg)
//   owed(s) -> [ blobs ]; pushed(s, blob, mtime, res) (a push made outside tick)
//   status(s) -> the answer of luci.vantage.sync status
//
// A blob is never pushed while its pull is pending: a fresh, empty state
// would overwrite the history the server keeps. Nor is an outbox copy
// written before the pull completed: it lacks the pulled history.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

// pull retries: 30 s, 1, 2, 5, 10 min, then every 10 min until it works.
// Never given up: a push without the pull would replace the history the
// server keeps by the little counted since the boot.
const PULL_RETRY = [ 30, 60, 120, 300, 600 ];
const PULL_RETRY_MAX = 600;
const PUSH_RETRY_MIN = 60;
const PUSH_RETRY_MAX = 600;
// errors that will not go away by trying again soon
const FINAL = { denied: true, bad: true, quota: true, usage: true, invalid: true, too_large: true };

export const BLOBS = [ 'geo-days', 'perf-24h', 'perf-boots', 'wifi-rooms', 'sqm-tests', 'roam-log', 'wan' ];

function blank() {
	return { pull: 'off', tries: 0, next_try: 0, pushed_mtime: null, skip_mtime: null,
		pushed: null, pulled: null, gen: null, size: null, error: null, force: false, push_wait: 0, push_backoff: 0 };
}

export function pull_now(s, blob) {
	let now = s.io.now();
	for (let n, b in s.b) {
		if (blob != null && blob != n)
			continue;
		b.pull = 'pending';
		b.tries = 0;
		b.next_try = now;
	}
}

export function configure(s, cfg) {
	let was = s.cfg.enabled;
	s.cfg = { enabled: !!cfg.enabled, interval: cfg.interval ?? 1800, blobs: cfg.blobs ?? BLOBS };
	for (let n in s.cfg.blobs)
		s.b[n] ??= blank();
	// switched on after boot: pull first, as at a boot
	if (s.booted && s.cfg.enabled && !was)
		pull_now(s);
}

export function create(cfg, io) {
	let s = { cfg: {}, io, b: {}, busy: null, last_ok: null, last_err: null, error: null, booted: false };
	configure(s, cfg);
	return s;
}

export function boot(s) {
	s.booted = true;
	if (s.cfg.enabled)
		pull_now(s);
}

export function push_now(s, blob) {
	for (let n, b in s.b)
		if (blob == null || blob == n)
			b.force = true;
}

function pushable(s, n, b, now) {
	if (b.pull != 'done')
		return false;
	if (now < b.push_wait)
		return false;
	let m = s.io.mtime(n);
	if (m == null || m === b.pushed_mtime || m === b.skip_mtime)
		return false;
	return b.force || b.pushed == null || now - b.pushed >= s.cfg.interval;
}

// the next transfer, or null
function next(s, now) {
	for (let n, b in s.b)
		// a wait longer than any retry: the clock was set back meanwhile
		if (b.pull == 'pending' && (b.next_try <= now || b.next_try - now > PULL_RETRY_MAX))
			return [ 'get', n ];
	for (let n, b in s.b)
		if (pushable(s, n, b, now))
			return [ 'put', n ];
	return null;
}

function failed(s, code, now) {
	s.last_err = now;
	s.error = code;
}

export function state(s) {
	return { v: 1, last_ok: s.last_ok, last_err: s.last_err, error: s.error, blobs: s.b };
}

function done(s, verb, n, mtime, res) {
	let now = s.io.now(), b = s.b[n];
	s.busy = null;

	if (verb == 'get') {
		if (res.ok || res.error == 'missing') {
			b.pull = 'done';
			b.pulled = res.ok ? now : null;
			b.error = null;
			if (res.ok) {
				// an outbox copy written before the pull lacks what was
				// pulled: never push it; the module writes a merged one
				// (now, or soon from another process), which goes out
				let before = s.io.mtime(n);
				s.io.pulled(n);
				if (before != null && s.io.mtime(n) === before)
					b.skip_mtime = before;
			}
		}
		else {
			let i = b.tries < length(PULL_RETRY) ? b.tries : length(PULL_RETRY) - 1;
			b.tries++;
			b.next_try = now + PULL_RETRY[i];
			b.error = res.error;
		}
	}
	else {
		// a push asked for stays owed until it went or was refused; a copy
		// written while the one before it was sent is owed still
		if ((res.ok || FINAL[res.error]) && s.io.mtime(n) === mtime)
			b.force = false;
		if (res.ok) {
			b.pushed_mtime = mtime;
			b.pushed = now;
			b.gen = res.gen ?? b.gen;
			b.size = res.size ?? b.size;
			b.error = null;
			b.push_backoff = 0;
			b.push_wait = 0;
		}
		else if (FINAL[res.error]) {
			// this version of the blob is skipped; the next one is tried
			b.skip_mtime = mtime;
			b.error = res.error;
		}
		else {
			b.push_backoff = b.push_backoff ? b.push_backoff * 2 : PUSH_RETRY_MIN;
			if (b.push_backoff > PUSH_RETRY_MAX)
				b.push_backoff = PUSH_RETRY_MAX;
			b.push_wait = now + b.push_backoff;
			b.error = res.error;
		}
	}

	if (res.ok || res.error == 'missing') {
		s.last_ok = now;
		s.error = null;
	}
	else
		failed(s, res.error, now);

	s.io.save(state(s));
}

// one step: starts at most one transfer; true if one was started
export function tick(s) {
	if (!s.cfg.enabled || s.busy)
		return false;
	let now = s.io.now(), op = next(s, now);
	if (!op)
		return false;
	let mtime = (op[0] == 'put') ? s.io.mtime(op[1]) : null;
	s.busy = op;
	s.io.run(op[0], op[1], (res) => {
		done(s, op[0], op[1], mtime, res ?? { error: 'local' });
		tick(s);
	});
	return true;
}

// a push made outside tick() (the waiting one at stop): book it like one
// of tick's, without touching the transfer tick() may have under way
export function pushed(s, n, mtime, res) {
	let b = s.b[n];
	if (!b || !res?.ok)
		return;
	b.force = false;
	b.pushed_mtime = mtime;
	b.pushed = s.io.now();
	b.gen = res.gen ?? b.gen;
	b.size = res.size ?? b.size;
	b.error = null;
	b.push_backoff = 0;
	b.push_wait = 0;
	s.last_ok = b.pushed;
	s.error = null;
	s.io.save(state(s));
}

// pushes still owed (for the final push at stop)
export function owed(s) {
	let now = s.io.now(), out = [];
	for (let n, b in s.b) {
		let keep = b.force;
		b.force = true;
		if (pushable(s, n, b, now + PUSH_RETRY_MAX))
			push(out, n);
		b.force = keep;
	}
	return out;
}

// restore what a previous run of the daemon (same boot) knew
export function restore(s, st) {
	if (type(st?.blobs) != 'object')
		return;
	s.last_ok = st.last_ok; s.last_err = st.last_err; s.error = st.error;
	for (let n, b in st.blobs)
		if (s.b[n] && type(b) == 'object')
			for (let k in [ 'pull', 'pushed_mtime', 'pushed', 'pulled', 'gen', 'size', 'error' ])
				s.b[n][k] = b[k];
	// a pull that was under way when the daemon went (or that an older
	// version had given up): try it again
	for (let n, b in s.b)
		if (b.pull == 'pending' || b.pull == 'failed') {
			b.pull = 'pending';
			b.next_try = 0;
		}
}

export function status(s) {
	let blobs = {};
	for (let n, b in s.b) {
		let o = {};
		if (b.pushed != null) o.pushed = b.pushed;
		if (b.pulled != null) o.pulled = b.pulled;
		if (b.size != null) o.size = b.size;
		if (b.error != null) o.error = b.error;
		if (b.pull == 'pending') o.pending = true;
		blobs[n] = o;
	}
	let out = { v: 1, enabled: s.cfg.enabled, blobs };
	if (s.last_ok != null) out.last_ok = s.last_ok;
	if (s.last_err != null) out.last_err = s.last_err;
	if (s.error != null) out.error = s.error;
	return out;
}
