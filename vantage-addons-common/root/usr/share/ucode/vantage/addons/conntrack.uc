// vantage-addons-common: the connection sampler. Reads conntrack (the
// /proc table, `conntrack -L -o extended` output, `conntrack -E` events),
// keeps the internet flows of LAN devices and turns their counters into
// per-read deltas for the flows and geo modules.
// SPDX-License-Identifier: GPL-3.0-or-later
//
//   let s = create({
//     classify: fn(addr) -> 'l' (LAN) | 'r' (router) | 'i' (internet) | 'x' (skip),
//     mac_of:   fn(addr) -> mac | null,
//     egress_of: fn(reply_dst, v6) -> interface name | null,
//     include_router: bool, keep_s: 1800
//   });
//   read_table(s, next_line, now_ms, { max_entries, budget_ms, clock }) -> { batch, partial, lines, kept }
//   read_lines(s, lines, now_ms)              focused reads (no "gone" detection)
//   event(s, line, now_ms) -> batch item | null
//   flows(s) / closed(s)
//
// Cost: lines that are not LAN <-> internet are dropped after two string
// searches, before the line is tokenised.

'use strict';

const MAX_CLOSED = 2000;
const MAX_OPEN = 15000;     // entries kept (about 4 KB each with the modules' state)
const MAX_DEVICE = 6000;    // of one device: a torrent client must not crowd out the rest
const CLOSED_SLACK = 500;   // trimmed in lumps: a slice per closed entry costs the whole list
const CLS_CACHE = 50000;
const NOISE_CACHE = 20000;

export function create(o) {
	return {
		classify: o.classify, mac_of: o.mac_of, egress_of: o.egress_of ?? (() => null),
		include_router: !!o.include_router, keep_s: o.keep_s ?? 1800,
		cls: {}, ncls: 0,
		e: {}, ne: 0,       // key -> entry, and how many
		nd: {},             // device -> how many
		t: {},              // line's tuple text -> entry (unchanged-line shortcut)
		n: {}, nn: 0,       // tuple texts of lines not kept
		closed: [],
		gone: {},           // key -> entry closed by a read, its DESTROY still to come
		pass: 0,            // completed full passes
		offset: 0,          // line to resume a partial read at
		baseline: true,     // the first full pass after start sets counters only
		last_ms: null, pass_start: 0,
		back: 0, back_at: null, reset_at: null,   // counters that went back
		stats: { lines: 0, kept: 0, offload: 0, hw_offload: 0, partial: false, full: false }
	};
}

function cls(s, a) {
	let c = s.cls[a];
	if (c == null) {
		if (s.ncls >= CLS_CACHE) {
			s.cls = {};
			s.ncls = 0;
		}
		c = s.cls[a] = s.classify(a);
		s.ncls++;
	}
	return c;
}

// forget cached classes (LAN subnets or the identity table changed)
export function reclassify(s) {
	s.cls = {};
	s.ncls = 0;
	s.n = {};
	s.nn = 0;
}

// The same entry in the next read has the same tuple text (protocol and
// the original direction's addresses and ports) and, while it does not
// move, the same text from " packets=" on (counters, reply tuple, flags,
// zone). An unchanged line costs a lookup and a string compare, not a
// parse: most of a table is idle at any time. Without accounting (no
// " packets=") every line takes the full path.
// line -> [ tuple, rest ] | null
function texts(line) {
	let i = index(line, ' src='), j = index(line, ' packets=');
	if (i < 0 || j < i)
		return null;
	return [ substr(line, 9, 12) + substr(line, i, j - i), substr(line, j) ];
}

const START_MS = 120000;
const PROTOS = { tcp: 1, udp: 1, icmp: 1, icmpv6: 1, udplite: 1, sctp: 1, dccp: 1, gre: 1, unknown: 1 };

// the whole line -> fields; null if it is not a flow we can read
// A line of /proc/net/nf_conntrack or of `conntrack -L/-E`, split once
// on blanks and '=' (one builtin call; tokens are then read by position,
// not by a loop: this runs for up to 131072 lines a pass, see
// dev/bench/conntrack.uc):
//   [ipv4 2] tcp 6 7440 ESTABLISHED src A dst B sport X dport Y
//     packets P bytes N [UNREPLIED] src C dst D sport .. [ASSURED] mark 0 zone 0 use 2
const SEP = regexp('[ =]+');

// One IPv6 address has two spellings: /proc/net/nf_conntrack writes all of
// it (2001:0db8:0000:..., always 39 characters), conntrack -L and -E the
// short form, as every other table here does. Unless both become the short
// one, a connection is two entries, counted twice, and its device is not
// found by the long one.
const LONG6 = 39, ADDR_CACHE = 8192;
let short6 = {}, nshort6 = 0;

function addr(a) {
	if (length(a) != LONG6)
		return a;
	let c = short6[a];
	if (c == null) {
		if (nshort6 >= ADDR_CACHE) {
			short6 = {};
			nshort6 = 0;
		}
		let b = iptoarr(a);
		c = short6[a] = b ? arrtoip(b) : a;
		nshort6++;
	}
	return c;
}

// one side starting at t[k] == 'src' -> next index, filling o
function side(t, k, o) {
	o.src = addr(t[k + 1]);
	if (t[k + 2] != 'dst')
		return -1;
	o.dst = addr(t[k + 3]);
	k += 4;
	let w = t[k];
	if (w == 'sport') {
		o.sport = t[k + 1];
		o.dport = t[k + 3];
		k += 4;
	}
	else if (w == 'type') {
		o.type = t[k + 1];
		o.code = t[k + 3];
		k += 4;
		if (t[k] == 'id') {
			o.id = t[k + 1];
			k += 2;
		}
	}
	if (t[k] == 'packets') {
		o.packets = t[k + 1];
		o.bytes = t[k + 3];
		k += 4;
	}
	return k;
}

// flags in brackets from t[k] on -> next index
function flags(t, k, f) {
	while (ord(t[k], 0) == 91) {
		f[substr(t[k], 1, -1)] = true;
		k++;
	}
	return k;
}

export function parse(line) {
	let t = split(line, SEP);
	let i = (t[5] == 'src') ? 5 : (t[6] == 'src') ? 6 : (t[4] == 'src') ? 4 : (t[7] == 'src') ? 7 : (t[3] == 'src') ? 3 : (t[8] == 'src') ? 8 : 0;
	if (!i)
		return null;
	// before src: proto, its number, then a timeout and a TCP state when
	// there (a DESTROY event has neither)
	let c0 = ord(t[i - 1], 0), st = (c0 >= 65 && c0 <= 90) ? t[i - 1] : null;
	let proto = PROTOS[t[i - 3]] ? t[i - 3] : PROTOS[t[i - 4]] ? t[i - 4] : PROTOS[t[i - 2]] ? t[i - 2] : null;
	if (proto == null)
		return null;
	let o = { proto, state: (proto == 'tcp') ? st : null, orig: {}, reply: {}, flags: {}, zone: '0' };
	let k = side(t, i, o.orig);
	if (k < 0)
		return null;
	k = flags(t, k, o.flags);
	if (t[k] == 'src') {
		k = side(t, k, o.reply);
		if (k < 0)
			return o;
		k = flags(t, k, o.flags);
	}
	if (t[k] == 'mark')
		k += 2;
	if (t[k] == 'secctx')
		k += 2;
	if (t[k] == 'zone')
		o.zone = t[k + 1];
	return o;
}

function key(o) {
	let a = o.orig;
	if (o.proto == 'icmp' || o.proto == 'icmpv6')
		return o.zone + '|' + o.proto + '|' + a.src + '|' + a.dst + '|' + (a.type ?? '') + '|' + (a.id ?? '');
	return o.zone + '|' + o.proto + '|' + a.src + '|' + a.dst + '|' + (a.sport ?? '') + '|' + (a.dport ?? '');
}

// orig src / dst classes -> null (skip) or [ dir, device addr, remote addr ]
function side_of(s, osrc, odst, rsrc) {
	let cs = cls(s, osrc), cd = cls(s, odst);
	// meant for the internet, answered at home: a redirect, such as of DNS
	// queries to the router's own resolver. Nothing of it left the house.
	if (cd == 'i' && rsrc != null && cls(s, rsrc) != 'i')
		return null;
	if (cs == 'l' && cd == 'i')
		return 'out';
	if (cs == 'r' && cd == 'i')
		return s.include_router ? 'router' : null;
	if (cs == 'i' && rsrc != null && cls(s, rsrc) == 'l')
		return 'in';
	return null;
}

// cheap look at a line: orig src, orig dst and the reply src, from
// small windows of the line (no split, no copy of its rest)
function peek(line) {
	let i = index(line, ' src=');
	if (i < 0)
		return null;
	let w = substr(line, i + 5, 96), sp = index(w, ' ');
	if (sp < 0 || substr(w, sp + 1, 4) != 'dst=')
		return null;
	let d = substr(w, sp + 5), dp = index(d, ' ');
	let j = rindex(line, ' src='), c = null;
	if (j > i) {
		c = substr(line, j + 5, 48);
		let cp = index(c, ' ');
		if (cp >= 0)
			c = substr(c, 0, cp);
	}
	return [ addr(substr(w, 0, sp)), addr((dp < 0) ? d : substr(d, 0, dp)), (c != null) ? addr(c) : null ];
}

function to_flow(s, o, dir, now) {
	let a = o.orig, r = o.reply, v6 = index(a.src, ':') >= 0;
	let dev_addr, remote, rport, lport;
	if (dir == 'in') {
		dev_addr = r.src; remote = a.src;
		rport = a.sport; lport = r.sport;
	}
	else {
		dev_addr = a.src; remote = a.dst;
		rport = a.dport; lport = a.sport;
	}
	let mac = (dir == 'router') ? 'router' : s.mac_of(dev_addr);
	if (!mac)
		return null;
	return {
		key: key(o), mac, dev: dev_addr, remote, proto: o.proto,
		rport: (rport != null) ? int(rport) : null, lport: (lport != null) ? int(lport) : null,
		dir: (dir == 'in') ? 'in' : 'out',
		egress: s.egress_of(r.dst, v6)
	};
}

// counters in the direction of the device: sent, received
function counters(o, dir) {
	let os = int(o.orig.bytes ?? 0), rs = int(o.reply.bytes ?? 0);
	let op = int(o.orig.packets ?? 0), rp = int(o.reply.packets ?? 0);
	return (dir == 'in') ? [ rs, os, rp, op ] : [ os, rs, op, rp ];
}

function emit(e, d, dt_ms) {
	return {
		key: e.key, mac: e.mac, dev: e.dev, remote: e.remote, rport: e.rport, lport: e.lport, proto: e.proto,
		dir: e.dir, egress: e.egress, d_sent: d[0], d_recv: d[1], d_ps: d[2], d_pr: d[3], dt_ms
	};
}

function room(s, mac) {
	return s.ne < MAX_OPEN && (s.nd[mac] ?? 0) < MAX_DEVICE;
}

function keep(s, k, e) {
	s.e[k] = e;
	s.ne++;
	s.nd[e.mac] = (s.nd[e.mac] ?? 0) + 1;
}

// let go of the n oldest closed entries
function drop_closed(s, n) {
	for (let i = 0; i < n; i++) {
		let e = s.closed[i];
		if (s.gone[e.key] === e)
			delete s.gone[e.key];
	}
	s.closed = slice(s.closed, n);
}

// An expired entry is no longer in the table's listing, but its DESTROY
// comes only when the kernel collects it, up to a minute or so later, with
// the final counters: those bytes were counted already. So an entry that a
// read found gone keeps its counters for that event (or for a later read,
// if a shifting table had only hidden it). -> the entry, once, or null
function take_gone(s, k) {
	let g = s.gone[k];
	if (g)
		delete s.gone[k];
	return g;
}

// what c holds beyond the counters already taken
function beyond(c, o) {
	let d = [ c[0] - o[0], c[1] - o[1], c[2] - o[2], c[3] - o[3] ];
	return (d[0] < 0 || d[1] < 0 || d[2] < 0 || d[3] < 0) ? c : d;
}

// one line of the table: update the entry, push its delta
function take(s, o, dir, now, batch, dt_ms, pass, quiet) {
	let k = key(o), e = s.e[k];
	let c = counters(o, dir);
	if (o.flags.OFFLOAD)
		s.stats.offload++;
	if (o.flags.HW_OFFLOAD)
		s.stats.hw_offload++;
	if (!e) {
		let f = to_flow(s, o, dir, now);
		if (!f)
			return;
		if (!room(s, f.mac)) {
			s.stats.full = true;
			return;
		}
		e = f;
		e.first = now;
		e.o = c;
		e.rs = 0; e.rr = 0; e.still = 0;
		e.state = o.state;
		e.last = now;
		e.at = now;
		e.pass = pass;
		keep(s, k, e);
		let g = take_gone(s, k);
		if (!quiet && !s.baseline)
			push(batch, emit(e, g ? beyond(c, g.o) : c, dt_ms));
		return;
	}
	let d = [ c[0] - e.o[0], c[1] - e.o[1], c[2] - e.o[2], c[3] - e.o[3] ];
	// a counter went back: the entry was replaced or its counters were
	// reset (see resets()), what they hold is new
	if (d[0] < 0 || d[1] < 0 || d[2] < 0 || d[3] < 0) {
		d = c;
		s.back++;
	}
	e.o = c;
	e.state = o.state ?? e.state;
	e.pass = pass;
	// since this entry was last read: a big table takes several reads
	if (e.at != null && now > e.at)
		dt_ms = now - e.at;
	e.at = now;
	if (d[0] || d[1]) {
		e.last = now;
		e.moved = true;
	}
	// only what moved: the modules sum deltas, and an idle entry's rate
	// decays in rates() all the same
	if (!quiet && (d[0] || d[1] || d[2] || d[3]))
		push(batch, emit(e, d, dt_ms));
}

function close(s, e, now) {
	if (s.e[e.key]) {
		s.ne--;
		if (--s.nd[e.mac] <= 0)
			delete s.nd[e.mac];
	}
	delete s.e[e.key];
	if (e.tx != null && s.t[e.tx] === e)
		delete s.t[e.tx];
	delete e.tx;
	delete e.sig;
	e.closed = now;
	push(s.closed, e);
	if (length(s.closed) > MAX_CLOSED + CLOSED_SLACK)
		drop_closed(s, length(s.closed) - MAX_CLOSED);
}

// rates (bit/s) from this read's batch; a flow still for two reads is 0
function rates(s, batch, now) {
	let moved = {};
	for (let b in batch) {
		let e = s.e[b.key];
		if (!e || b.dt_ms <= 0)
			continue;
		let up = b.d_sent * 8000.0 / b.dt_ms, down = b.d_recv * 8000.0 / b.dt_ms;
		e.rs = 0.5 * e.rs + 0.5 * up;
		e.rr = 0.5 * e.rr + 0.5 * down;
		if (b.d_sent || b.d_recv) {
			e.still = 0;
			moved[b.key] = true;
		}
	}
	// not moving: as a zero delta would (half the rate), none after 2 reads
	for (let k, e in s.e)
		if (!moved[k] && e.at === now) {
			if (++e.still >= 2)
				e.rs = e.rr = 0;
			else {
				e.rs *= 0.5;
				e.rr *= 0.5;
			}
		}
}

// Another program that resets the kernel's counters as it reads them
// (nlbwmon does, every 30 s) takes what moved since our last read with it:
// totals come out too low and nothing here can tell by how much. Several
// counters going back in one pass, twice within RESET_MS, is such a program.
const RESET_MIN = 3, RESET_MS = 600000;

function resets(s, now) {
	if (s.back >= RESET_MIN) {
		if (s.back_at != null && now - s.back_at < RESET_MS)
			s.reset_at = now;
		s.back_at = now;
	}
	s.back = 0;
}

export function zeroed(s, now) {
	return s.reset_at != null && now - s.reset_at < RESET_MS;
}

function prune_closed(s, now) {
	let cut = now - s.keep_s * 1000, i = 0;
	while (i < length(s.closed) && s.closed[i].closed < cut)
		i++;
	if (i)
		drop_closed(s, i);
}

// a read of the whole table (or what the budget allows of it).
// next_line() -> line | null. o.resumed: next_line goes on where the last,
// partial read stopped, so nothing is skipped here.
export function read_table(s, next_line, now, o) {
	let max = o?.max_entries ?? 20000, budget = o?.budget_ms ?? 400, clk = o?.clock;
	let batch = [], dt_ms = (s.last_ms != null) ? now - s.last_ms : 0;
	let n = 0, skip = o?.resumed ? 0 : s.offset, kept = 0, partial = false, pass = s.pass + 1, t0 = clk ? clk() : 0;

	s.stats.offload = s.stats.hw_offload = 0;
	if (s.offset == 0) {
		s.pass_start = now;
		s.stats.full = false;
	}

	for (let line = next_line(); line != null; line = next_line()) {
		if (skip > 0) {
			skip--;
			continue;
		}
		n++;
		let tx = texts(line), e = tx ? s.t[tx[0]] : null;
		if (e && e.sig === tx[1] && s.e[e.key] === e) {
			e.pass = pass;
			e.at = now;
			kept++;
		}
		else if (!tx || !s.n[tx[0]]) {
			let p = peek(line), dir = p ? side_of(s, p[0], p[1], p[2]) : null;
			let f = dir ? parse(line) : null;
			if (f) {
				take(s, f, dir, now, batch, dt_ms, pass, false);
				kept++;
				e = s.e[key(f)];
				if (e && tx) {
					if (e.tx != null && e.tx != tx[0] && s.t[e.tx] === e)
						delete s.t[e.tx];
					e.tx = tx[0];
					e.sig = tx[1];
					s.t[tx[0]] = e;
				}
			}
			else if (tx && p) {
				if (s.nn >= NOISE_CACHE) {
					s.n = {};
					s.nn = 0;
				}
				s.n[tx[0]] = true;
				s.nn++;
			}
		}
		if (n >= max || (clk && (n & 255) == 0 && clk() - t0 > budget)) {
			partial = true;
			break;
		}
	}

	if (partial) {
		s.offset += n;
	}
	else {
		// a pass is complete: what it did not see has gone. One of several
		// reads can miss a live entry as the table shifts: gone after two
		let seen = (s.offset > 0) ? pass - 1 : pass;
		s.offset = 0;
		s.pass = pass;
		for (let k, e in s.e)
			if ((e.pass != -1 && e.pass < seen) || (e.pass == -1 && e.first < s.pass_start))
				close(s, e, now), s.gone[k] = e;
		if (s.baseline)
			s.based_at = now;
		s.baseline = false;
		resets(s, now);
	}
	s.last_ms = now;
	rates(s, batch, now);
	prune_closed(s, now);
	s.stats.lines = n;
	s.stats.kept = kept;
	s.stats.partial = partial;
	return { batch, partial, lines: n, kept };
}

// focused reads (conntrack -L -s/-d <ip>): deltas, no gone detection
export function read_lines(s, lines, now) {
	let batch = [], dt_ms = (s.last_ms != null) ? now - s.last_ms : 0;
	for (let line in lines) {
		let p = peek(line);
		if (!p)
			continue;
		let dir = side_of(s, p[0], p[1], p[2]);
		if (!dir)
			continue;
		let f = parse(line);
		if (f)
			take(s, f, dir, now, batch, dt_ms, s.e[key(f)]?.pass ?? s.pass, false);
	}
	return batch;
}

// conntrack -E -e NEW,DESTROY -o timestamp:
// "[1765000000.123456]\t    [NEW] tcp      6 120 SYN_SENT src=... "
// "[1765000000.123456]\t[DESTROY] tcp      6 src=... packets=.. bytes=.. src=..."
export function event(s, line, now) {
	let kind = null, i = index(line, '[NEW]');
	if (i >= 0)
		kind = 'new';
	else if ((i = index(line, '[DESTROY]')) >= 0)
		kind = 'destroy';
	else
		return null;
	let body = substr(line, i + ((kind == 'new') ? 5 : 9));
	let p = peek(body);
	if (!p)
		return null;
	let dir = side_of(s, p[0], p[1], p[2]);
	if (!dir)
		return null;
	let o = parse(body);
	if (!o)
		return null;
	let k = key(o), e = s.e[k];

	if (kind == 'new') {
		if (e)
			return null;
		let f = to_flow(s, o, dir, now);
		if (!f || !room(s, f.mac))
			return null;
		f.first = now; f.last = now; f.o = [ 0, 0, 0, 0 ]; f.rs = 0; f.rr = 0; f.still = 0;
		f.state = o.state;
		take_gone(s, k);    // the same addresses and ports, a new connection
		f.pass = -1;        // not seen by a table read yet: not "gone" either
		keep(s, k, f);
		return null;
	}

	let c = counters(o, dir);
	let g = e ? null : take_gone(s, k);
	if (g) {
		// closed already: only what moved since
		let item = emit(g, beyond(c, g.o), 0);
		g.o = c;
		item.closed = true;
		return item;
	}
	if (!e) {
		// closed around our start: never seen by a read, or no longer listed
		// then, and its bytes may be in the restored history already
		if (s.baseline || now - (s.based_at ?? 0) < START_MS)
			return null;
		e = to_flow(s, o, dir, now);
		if (!e)
			return null;
		e.first = now; e.o = [ 0, 0, 0, 0 ]; e.rs = 0; e.rr = 0;
		keep(s, k, e);
	}
	let d = [ c[0] - e.o[0], c[1] - e.o[1], c[2] - e.o[2], c[3] - e.o[3] ];
	// reset since the last read: what the counters hold is new
	if (d[0] < 0 || d[1] < 0 || d[2] < 0 || d[3] < 0)
		d = c;
	e.o = c;
	e.last = now;
	let item = emit(e, d, 0);
	item.closed = true;
	close(s, e, now);
	return item;
}


export function flows(s) {
	return s.e;
}

export function closed(s) {
	return s.closed;
}

export function stats(s) {
	return s.stats;
}
