// luci-app-vantage-sqm: SQM/cake config, tc parser (JSON and text),
// delta/rate engine, spike and saturation state machine, RAM history
// rings, tile builder, and latency-test helpers.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as v from 'vantage.addons.validate';
import * as ring from 'vantage.addons.ring';

// Cloudflare's speed test answers from the nearest PoP (anycast); it
// serves at most ~100 MB a request, enough for one stream's 10 s phase
export const DEFAULT_DOWN_URL = 'https://speed.cloudflare.com/__down?bytes=90000000';
export const RING_10M_MAX = 300;
export const RING_24H_STEP = 60;
export const RING_24H_SIZE = 1440;
export const TEST_RATE_LIMIT_S = 600;
export const MAX_TESTS = 20;
export const SPIKE_HITS = 3;
export const SPIKE_CLEAR_MS = 30000;
export const SAT_HOLD_MS = 30000;
export const TEST_BUSY_PCT = 0.20;
export const SAT_PCT = 0.95;

const TIN_NAMES = {
	besteffort: [ 'Best effort' ],
	diffserv3: [ 'Bulk', 'Best effort', 'Voice' ],
	diffserv4: [ 'Bulk', 'Best effort', 'Video', 'Voice' ],
	diffserv8: [ 'Tin 0', 'Tin 1', 'Tin 2', 'Tin 3', 'Tin 4', 'Tin 5', 'Tin 6', 'Tin 7' ]
};

const MONTHS = [ 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec' ];

function round1(x) {
	return (x == null || x != x) ? 0 : int(x * 10 + 0.5) / 10.0;
}

function round2(x) {
	return (x == null || x != x) ? 0 : int(x * 100 + 0.5) / 100.0;
}

function num0(x) {
	return (type(x) == 'int' || type(x) == 'double') && x == x && x >= 0 ? x : 0;
}

export function valid_iface(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 15)
		return null;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		let ok = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) ||
			(c >= 48 && c <= 57) || c == 46 || c == 95 || c == 45;
		if (!ok)
			return null;
	}
	return s;
}

export function ifb_name(iface) {
	let name = valid_iface(iface);
	return name ? valid_iface('ifb4' + name) : null;
}

export function valid_target(s) {
	if (s == null || s == '')
		return '';
	if (type(s) != 'string' || length(s) > 253)
		return null;
	return v.ip(s) ?? v.dnsname(s);
}

export function valid_url(s) {
	if (s == null || s == '')
		return '';
	if (type(s) != 'string' || length(s) > 300)
		return null;
	if (substr(s, 0, 7) != 'http://' && substr(s, 0, 8) != 'https://')
		return null;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (c <= 0x20 || c >= 0x7f)
			return null;
	}
	let rest = substr(s, substr(s, 0, 8) == 'https://' ? 8 : 7);
	let slash = index(rest, '/');
	let authority = (slash >= 0) ? substr(rest, 0, slash) : rest;
	if (!length(authority) || index(authority, '@') >= 0)
		return null;
	return s;
}

export function valid_test_id(s) {
	if (type(s) != 'string' || length(s) != 16)
		return null;
	for (let i = 0; i < 16; i++) {
		let c = ord(s, i);
		if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 102)))
			return null;
	}
	return s;
}

export function read_queues(c) {
	c.load('sqm');
	let out = [];
	c.foreach('sqm', 'queue', (s) => {
		let iface = valid_iface(s.interface);
		if (!iface)
			return;
		let up_kbit = v.int_in(s.upload ?? '0', 0, 100000000) ?? 0;
		let down_kbit = v.int_in(s.download ?? '0', 0, 100000000) ?? 0;
		let overhead = v.int_in(s.overhead ?? '0', 0, 256);
		push(out, {
			iface,
			ifb: ifb_name(iface),
			qdisc: (type(s.qdisc) == 'string' && length(s.qdisc) <= 32) ? s.qdisc : 'cake',
			script: (type(s.script) == 'string' && length(s.script) <= 64) ? s.script : '',
			linklayer: (type(s.linklayer) == 'string' && length(s.linklayer) <= 32) ? s.linklayer : 'none',
			overhead: overhead ?? 0,
			down_kbit,
			up_kbit,
			enabled: s.enabled == '1'
		});
	});
	return out;
}

export function read_cfg(c) {
	c.load('vantage_addons');
	let s = c.get_all('vantage_addons', 'sqm') ?? {};
	let a = v.int_in(s.grade_a_ms ?? '5', 1, 5000) ?? 5;
	let b = v.int_in(s.grade_b_ms ?? '30', 1, 5000) ?? 30;
	let cm = v.int_in(s.grade_c_ms ?? '60', 1, 5000) ?? 60;
	let d = v.int_in(s.grade_d_ms ?? '200', 1, 5000) ?? 200;
	let down_url = (s.test_down_url == null) ? DEFAULT_DOWN_URL : (valid_url(s.test_down_url) ?? '');
	let up_url = (s.test_up_url == null) ? '' : (valid_url(s.test_up_url) ?? '');
	return {
		warn_drops: v.int_in(s.warn_drops ?? '50', 1, 1000000) ?? 50,
		warn_delay_ms: v.int_in(s.warn_delay_ms ?? '30', 1, 10000) ?? 30,
		test_target: valid_target(s.test_target ?? '') ?? '',
		test_down_url: down_url,
		test_up_url: up_url,
		thresholds: { a, b, c: cm, d }
	};
}

export function active_queue(queues) {
	for (let q in queues ?? [])
		if (q.enabled)
			return q;
	return null;
}

export function tin_names(diffserv, count) {
	let list = TIN_NAMES[diffserv];
	if (list && length(list) == count)
		return list;
	if (count == 1)
		return TIN_NAMES.besteffort;
	if (count == 3)
		return TIN_NAMES.diffserv3;
	if (count == 4)
		return TIN_NAMES.diffserv4;
	if (count == 8)
		return TIN_NAMES.diffserv8;
	let out = [];
	for (let i = 0; i < count; i++)
		push(out, 'Tin ' + i);
	return out;
}

function norm_tin(t, name) {
	return {
		name,
		thr: int(num0(t.threshold_rate) * 8),
		sent_bytes: int(num0(t.sent_bytes)),
		sent_packets: int(num0(t.sent_packets)),
		backlog_bytes: int(num0(t.backlog_bytes)),
		target_ms: round2(num0(t.target_us) / 1000.0),
		interval_ms: round2(num0(t.interval_us) / 1000.0),
		avg_ms: round2(num0(t.avg_delay_us) / 1000.0),
		peak_ms: round2(num0(t.peak_delay_us) / 1000.0),
		base_ms: round2(num0(t.base_delay_us) / 1000.0),
		drops: int(num0(t.drops)),
		marks: int(num0(t.ecn_mark)),
		ack_drops: int(num0(t.ack_drops)),
		sparse: int(num0(t.sparse_flows)),
		bulk: int(num0(t.bulk_flows)),
		unresponsive: int(num0(t.unresponsive_flows))
	};
}

function pick_qdisc(list) {
	if (type(list) != 'array' || !length(list))
		return null;
	for (let q in list)
		if (type(q) == 'object' && q.kind == 'cake' && (q.root || q.parent == 'root'))
			return q;
	for (let q in list)
		if (type(q) == 'object' && q.kind == 'cake')
			return q;
	for (let q in list)
		if (type(q) == 'object' && q.kind != 'ingress' && q.kind != 'clsact')
			return q;
	return type(list[0]) == 'object' ? list[0] : null;
}

export function parse_tc_json(text) {
	if (type(text) != 'string' || !length(trim(text)))
		return null;
	let arr = null;
	try { arr = json(text); } catch (e) { arr = null; }
	let q = pick_qdisc(arr);
	if (!q || type(q.kind) != 'string')
		return null;

	let is_cake = (q.kind == 'cake');
	let opts = (type(q.options) == 'object') ? q.options : {};
	let diffserv = (type(opts.diffserv) == 'string') ? opts.diffserv : null;
	let raw_tins = (is_cake && type(q.tins) == 'array') ? q.tins : [];
	let names = tin_names(diffserv, length(raw_tins));
	let tins = [];
	let total_marks = 0;

	for (let i = 0; i < length(raw_tins); i++) {
		let nt = norm_tin(raw_tins[i] ?? {}, names[i]);
		total_marks += nt.marks;
		push(tins, nt);
	}

	return {
		kind: q.kind,
		is_cake,
		bytes: int(num0(q.bytes)),
		packets: int(num0(q.packets)),
		drops: int(num0(q.drops)),
		overlimits: int(num0(q.overlimits)),
		backlog: int(num0(q.backlog)),
		qlen: int(num0(q.qlen)),
		mem_used: int(num0(q.memory_used)),
		mem_limit: int(num0(q.memory_limit)),
		cap_est: int(num0(q.capacity_estimate) * 8),
		options: {
			bandwidth: int(num0(opts.bandwidth) * 8),
			diffserv,
			nat: !!opts.nat,
			ingress: !!opts.ingress
		},
		marks: total_marks,
		tins
	};
}

function parse_size_bytes(tok) {
	if (type(tok) != 'string')
		return 0;
	let m = match(tok, /^([0-9]+(\.[0-9]+)?)(b|Ki?b|Mi?b|Gi?b|B|Ki?B|Mi?B|Gi?B)?$/);
	if (!m)
		return 0;
	let val = +m[1];
	if (val != val)
		return 0;
	let u = lc(m[3] ?? 'b');
	let mul = 1;
	if (substr(u, 0, 1) == 'k') mul = 1024;
	else if (substr(u, 0, 1) == 'm') mul = 1024 * 1024;
	else if (substr(u, 0, 1) == 'g') mul = 1024 * 1024 * 1024;
	return int(val * mul);
}

function parse_rate_bps(tok) {
	if (type(tok) != 'string')
		return 0;
	let m = match(tok, /^([0-9]+(\.[0-9]+)?)(bit|Kbit|Mbit|Gbit|Tbit|bps|Kbps|Mbps|Gbps)$/i);
	if (!m)
		return 0;
	let val = +m[1];
	if (val != val)
		return 0;
	let u = lc(m[3]);
	let mul = 1;
	if (u == 'kbit') mul = 1000;
	else if (u == 'mbit') mul = 1000000;
	else if (u == 'gbit') mul = 1000000000;
	else if (u == 'tbit') mul = 1000000000000;
	else if (u == 'bps') mul = 8;
	else if (u == 'kbps') mul = 8000;
	else if (u == 'mbps') mul = 8000000;
	else if (u == 'gbps') mul = 8000000000;
	return int(val * mul);
}

function parse_delay_us(tok) {
	if (type(tok) != 'string')
		return 0;
	let m = match(tok, /^([0-9]+(\.[0-9]+)?)(us|ms|s)$/);
	if (!m)
		return 0;
	let val = +m[1];
	if (val != val)
		return 0;
	if (m[3] == 'us') return int(val);
	if (m[3] == 'ms') return int(val * 1000);
	return int(val * 1000000);
}

export function parse_tc_text(text) {
	if (type(text) != 'string' || !length(trim(text)))
		return null;
	let blocks = [], cur = null;
	for (let raw in split(text, '\n')) {
		if (substr(raw, 0, 6) == 'qdisc ') {
			let m = match(raw, /^qdisc\s+(\S+)\s+(.*)$/);
			if (m) {
				cur = { kind: m[1], head: raw, lines: [ raw ] };
				push(blocks, cur);
			}
		}
		else if (cur) {
			push(cur.lines, raw);
		}
	}
	let chosen = pick_qdisc(blocks);
	if (!chosen)
		return null;

	let is_cake = (chosen.kind == 'cake');
	let opts = { bandwidth: 0, diffserv: null, nat: false, ingress: false };
	let bw = match(chosen.head, /\bbandwidth\s+(\S+)/);
	if (bw && bw[1] != 'unlimited')
		opts.bandwidth = parse_rate_bps(bw[1]);
	let ds = match(chosen.head, /\b(diffserv3|diffserv4|diffserv8|besteffort)\b/);
	if (ds)
		opts.diffserv = ds[1];
	if (match(chosen.head, /\bnat\b/))
		opts.nat = true;
	if (match(chosen.head, /\bingress\b/))
		opts.ingress = true;

	let res = {
		kind: chosen.kind,
		is_cake,
		bytes: 0,
		packets: 0,
		drops: 0,
		overlimits: 0,
		backlog: 0,
		qlen: 0,
		mem_used: 0,
		mem_limit: 0,
		cap_est: 0,
		options: opts,
		marks: 0,
		tins: []
	};

	let rows = {};
	for (let line in chosen.lines) {
		let t = trim(line);
		let m;
		if ((m = match(t, /^Sent\s+(\d+)\s+bytes\s+(\d+)\s+pkt\s+\(dropped\s+(\d+),\s+overlimits\s+(\d+)/))) {
			res.bytes = int(m[1]);
			res.packets = int(m[2]);
			res.drops = int(m[3]);
			res.overlimits = int(m[4]);
		}
		else if ((m = match(t, /^backlog\s+(\S+)\s+(\d+)p\b/))) {
			res.backlog = parse_size_bytes(m[1]);
			res.qlen = int(m[2]);
		}
		else if ((m = match(t, /^memory used:\s+(\S+)\s+of\s+(\S+)/))) {
			res.mem_used = parse_size_bytes(m[1]);
			res.mem_limit = parse_size_bytes(m[2]);
		}
		else if ((m = match(t, /^capacity estimate:\s+(\S+)/))) {
			res.cap_est = parse_rate_bps(m[1]);
		}
		else if (is_cake) {
			let f = split(t, /\s+/);
			if (length(f) >= 2 && index([
				'thresh', 'target', 'interval', 'pk_delay', 'av_delay', 'sp_delay',
				'backlog', 'pkts', 'bytes', 'drops', 'marks', 'ack_drop',
				'sp_flows', 'bk_flows', 'un_flows'
			], f[0]) >= 0) {
				rows[f[0]] = slice(f, 1);
			}
		}
	}

	if (is_cake && (rows.bytes || rows.thresh)) {
		let n = length(rows.bytes ?? rows.thresh);
		let names = tin_names(opts.diffserv, n);
		let total_marks = 0;
		for (let i = 0; i < n; i++) {
			let nt = norm_tin({
				threshold_rate: rows.thresh ? parse_rate_bps(rows.thresh[i]) / 8 : 0,
				sent_bytes: rows.bytes ? int(rows.bytes[i] ?? 0) : 0,
				sent_packets: rows.pkts ? int(rows.pkts[i] ?? 0) : 0,
				backlog_bytes: rows.backlog ? parse_size_bytes(rows.backlog[i]) : 0,
				target_us: rows.target ? parse_delay_us(rows.target[i]) : 0,
				interval_us: rows.interval ? parse_delay_us(rows.interval[i]) : 0,
				peak_delay_us: rows.pk_delay ? parse_delay_us(rows.pk_delay[i]) : 0,
				avg_delay_us: rows.av_delay ? parse_delay_us(rows.av_delay[i]) : 0,
				base_delay_us: rows.sp_delay ? parse_delay_us(rows.sp_delay[i]) : 0,
				drops: rows.drops ? int(rows.drops[i] ?? 0) : 0,
				ecn_mark: rows.marks ? int(rows.marks[i] ?? 0) : 0,
				ack_drops: rows.ack_drop ? int(rows.ack_drop[i] ?? 0) : 0,
				sparse_flows: rows.sp_flows ? int(rows.sp_flows[i] ?? 0) : 0,
				bulk_flows: rows.bk_flows ? int(rows.bk_flows[i] ?? 0) : 0,
				unresponsive_flows: rows.un_flows ? int(rows.un_flows[i] ?? 0) : 0
			}, names[i]);
			total_marks += nt.marks;
			push(res.tins, nt);
		}
		res.marks = total_marks;
	}

	return res;
}

function fold_1m(b, s) {
	if (!b) {
		b = {
			n: 0,
			down_rate: 0, up_rate: 0,
			down_drops_ps: 0, up_drops_ps: 0,
			down_marks_ps: 0, up_marks_ps: 0,
			down_backlog: 0, up_backlog: 0,
			down_avg_ms: 0, down_peak_ms: 0,
			up_avg_ms: 0, up_peak_ms: 0,
			down_tins: [], up_tins: []
		};
	}
	b.n++;
	for (let k in [ 'down_rate', 'up_rate', 'down_drops_ps', 'up_drops_ps', 'down_marks_ps', 'up_marks_ps', 'down_backlog', 'up_backlog', 'down_avg_ms', 'up_avg_ms' ])
		b[k] += (s[k] ?? 0);
	if ((s.down_peak_ms ?? 0) > b.down_peak_ms) b.down_peak_ms = s.down_peak_ms;
	if ((s.up_peak_ms ?? 0) > b.up_peak_ms) b.up_peak_ms = s.up_peak_ms;
	for (let d in [ 'down_tins', 'up_tins' ]) {
		let src = s[d] ?? [];
		for (let i = 0; i < length(src); i++) {
			let cur = b[d][i] ?? [ 0, 0 ];
			let a = cur[0] + (src[i][0] ?? 0);
			let p = ((src[i][1] ?? 0) > cur[1]) ? src[i][1] : cur[1];
			b[d][i] = [ a, p ];
		}
	}
	return b;
}

export function create_tracker() {
	return {
		prev: { down: null, up: null },
		last_now: null,
		spike_hits: 0,
		below_since_ms: null,
		warn: null,
		sat_since: { down: null, up: null },
		sat: { down: false, up: false },
		h10m: [],
		h24h: ring.create(RING_24H_STEP, RING_24H_SIZE)
	};
}

function busiest_tin(tins) {
	if (!length(tins))
		return null;
	let best = tins[0];
	for (let i = 1; i < length(tins); i++) {
		let t = tins[i];
		if (t.sent_bytes > best.sent_bytes || (t.sent_bytes == best.sent_bytes && t.avg_ms > best.avg_ms))
			best = t;
	}
	return best;
}

function dir_step(prev, q, conf_kbit, now_ms) {
	if (!q) {
		return {
			present: false,
			rate: 0,
			conf_rate: conf_kbit > 0 ? conf_kbit * 1000 : 0,
			drops: 0, drops_ps: 0,
			marks: 0, marks_ps: 0,
			backlog: 0, mem_used: 0, mem_limit: 0, cap_est: 0,
			is_cake: false, saturated: false,
			avg_ms: 0, peak_ms: 0,
			tins: []
		};
	}

	let conf_rate = conf_kbit > 0 ? conf_kbit * 1000 : q.options.bandwidth;
	let rate = 0, drops_ps = 0, marks_ps = 0;
	let dt = prev ? (now_ms - prev.at_ms) / 1000.0 : 0;

	if (prev && dt > 0 && q.bytes >= prev.bytes) {
		rate = int((q.bytes - prev.bytes) * 8 / dt);
		if (q.drops >= prev.drops)
			drops_ps = round1((q.drops - prev.drops) / dt);
		if (q.marks >= prev.marks)
			marks_ps = round1((q.marks - prev.marks) / dt);
	}

	let tins = [];
	for (let i = 0; i < length(q.tins); i++) {
		let t = q.tins[i];
		let tr = 0;
		if (prev && dt > 0 && prev.tins && prev.tins[i] != null && t.sent_bytes >= prev.tins[i])
			tr = int((t.sent_bytes - prev.tins[i]) * 8 / dt);
		push(tins, {
			name: t.name,
			thr: t.thr,
			rate: tr,
			avg_ms: t.avg_ms,
			peak_ms: t.peak_ms,
			base_ms: t.base_ms,
			drops: t.drops,
			marks: t.marks,
			sparse: t.sparse,
			bulk: t.bulk
		});
	}

	let bus = busiest_tin(q.tins);
	let peak_ms = 0;
	for (let t in q.tins)
		if (t.peak_ms > peak_ms)
			peak_ms = t.peak_ms;

	return {
		present: true,
		rate,
		conf_rate,
		drops: q.drops,
		drops_ps,
		marks: q.marks,
		marks_ps,
		backlog: q.backlog,
		mem_used: q.mem_used,
		mem_limit: q.mem_limit,
		cap_est: q.cap_est,
		is_cake: q.is_cake,
		diffserv: q.options.diffserv,
		saturated: false,
		avg_ms: bus ? bus.avg_ms : 0,
		peak_ms,
		tins
	};
}

function snap(q, now_ms) {
	if (!q)
		return null;
	let tb = [];
	for (let t in q.tins)
		push(tb, t.sent_bytes);
	return { bytes: q.bytes, drops: q.drops, marks: q.marks, at_ms: now_ms, tins: tb };
}

function check_spike_dir(dir, cfg) {
	if (!dir.present)
		return null;
	if (dir.drops_ps > cfg.warn_drops)
		return { kind: 'drops', value: dir.drops_ps, limit: cfg.warn_drops };
	if (dir.mem_limit > 0 && dir.backlog > dir.mem_limit * 0.5)
		return { kind: 'backlog', value: dir.backlog, limit: int(dir.mem_limit * 0.5) };
	for (let t in dir.tins) {
		if ((t.name == 'Bulk' || t.name == 'Best effort') && t.avg_ms > cfg.warn_delay_ms)
			return { kind: 'delay', tin: t.name, value: t.avg_ms, limit: cfg.warn_delay_ms };
	}
	return null;
}

function compact_dir(d) {
	let tins = [];
	for (let t in d.tins)
		push(tins, [ t.avg_ms, t.peak_ms ]);
	return {
		rate: d.rate,
		drops_ps: d.drops_ps,
		marks_ps: d.marks_ps,
		backlog: d.backlog,
		avg_ms: d.avg_ms,
		peak_ms: d.peak_ms,
		tins
	};
}

export function step(tr, q_down, q_up, queue, cfg, now_ms, wall_s) {
	let d_down = dir_step(tr.prev.down, q_down, queue?.down_kbit ?? 0, now_ms);
	let d_up = dir_step(tr.prev.up, q_up, queue?.up_kbit ?? 0, now_ms);
	tr.prev.down = snap(q_down, now_ms);
	tr.prev.up = snap(q_up, now_ms);

	// Saturation (>95% of configured rate for 30 s)
	let dirs_map = { down: d_down, up: d_up };
	for (let k in [ 'down', 'up' ]) {
		let d = dirs_map[k];
		if (d.conf_rate > 0 && d.rate > d.conf_rate * SAT_PCT) {
			tr.sat_since[k] ??= now_ms;
			if (now_ms - tr.sat_since[k] >= SAT_HOLD_MS)
				tr.sat[k] = true;
		}
		else {
			tr.sat_since[k] = null;
			tr.sat[k] = false;
		}
		d.saturated = tr.sat[k];
	}

	// Spike (warn after 3 samples, clear after 30 s below)
	let sp_down = check_spike_dir(d_down, cfg);
	let sp_up = check_spike_dir(d_up, cfg);
	let sp = sp_down ? { dir: 'down', ...sp_down } : (sp_up ? { dir: 'up', ...sp_up } : null);

	if (sp) {
		tr.spike_hits++;
		tr.below_since_ms = null;
		if (tr.spike_hits >= SPIKE_HITS)
			tr.warn = { kind: sp.kind, args: sp };
	}
	else if (tr.warn) {
		tr.below_since_ms ??= now_ms;
		if (now_ms - tr.below_since_ms >= SPIKE_CLEAR_MS) {
			tr.warn = null;
			tr.spike_hits = 0;
			tr.below_since_ms = null;
		}
	}
	else {
		tr.spike_hits = 0;
	}

	let qdisc = q_up?.kind ?? q_down?.kind ?? queue?.qdisc ?? 'cake';
	let diffserv = q_up?.options?.diffserv ?? q_down?.options?.diffserv ?? null;
	let is_cake = !!(q_up?.is_cake || q_down?.is_cake);

	let res = {
		v: 1,
		at: wall_s,
		enabled: !!queue?.enabled,
		qdisc,
		diffserv,
		is_cake,
		dirs: {
			down: {
				rate: d_down.rate, conf_rate: d_down.conf_rate,
				drops: d_down.drops, drops_ps: d_down.drops_ps,
				marks: d_down.marks, marks_ps: d_down.marks_ps,
				backlog: d_down.backlog, mem_used: d_down.mem_used,
				mem_limit: d_down.mem_limit, cap_est: d_down.cap_est,
				is_cake: d_down.is_cake, saturated: d_down.saturated,
				avg_ms: d_down.avg_ms, peak_ms: d_down.peak_ms,
				tins: d_down.tins
			},
			up: {
				rate: d_up.rate, conf_rate: d_up.conf_rate,
				drops: d_up.drops, drops_ps: d_up.drops_ps,
				marks: d_up.marks, marks_ps: d_up.marks_ps,
				backlog: d_up.backlog, mem_used: d_up.mem_used,
				mem_limit: d_up.mem_limit, cap_est: d_up.cap_est,
				is_cake: d_up.is_cake, saturated: d_up.saturated,
				avg_ms: d_up.avg_ms, peak_ms: d_up.peak_ms,
				tins: d_up.tins
			}
		}
	};
	if (tr.warn)
		res.warn = tr.warn;
	tr.last_now = res;

	// History rings (only when at least one direction has data)
	if (queue?.enabled && (q_down || q_up)) {
		push(tr.h10m, {
			t: wall_s,
			down: compact_dir(d_down),
			up: compact_dir(d_up)
		});
		if (length(tr.h10m) > RING_10M_MAX)
			tr.h10m = slice(tr.h10m, length(tr.h10m) - RING_10M_MAX);

		ring.add(tr.h24h, wall_s, {
			down_rate: d_down.rate, up_rate: d_up.rate,
			down_drops_ps: d_down.drops_ps, up_drops_ps: d_up.drops_ps,
			down_marks_ps: d_down.marks_ps, up_marks_ps: d_up.marks_ps,
			down_backlog: d_down.backlog, up_backlog: d_up.backlog,
			down_avg_ms: d_down.avg_ms, down_peak_ms: d_down.peak_ms,
			up_avg_ms: d_up.avg_ms, up_peak_ms: d_up.peak_ms,
			down_tins: compact_dir(d_down).tins,
			up_tins: compact_dir(d_up).tins
		}, fold_1m);
	}

	return res;
}

export function history_answer(tr, range, wall_s) {
	if (range != '10m' && range != '24h')
		return { error: 'invalid' };
	if (range == '10m') {
		let cutoff = wall_s - 600, pts = [];
		for (let p in tr.h10m)
			if (p.t >= cutoff)
				push(pts, p);
		return { v: 1, range: '10m', step_s: 2, points: pts };
	}
	let raw = ring.series(tr.h24h, wall_s);
	let pts = [];
	for (let b in raw) {
		if (!b || !b.n)
			continue;
		let dtins = [], utins = [];
		for (let x in b.down_tins)
			push(dtins, [ round2(x[0] / b.n), x[1] ]);
		for (let x in b.up_tins)
			push(utins, [ round2(x[0] / b.n), x[1] ]);
		push(pts, {
			t: b.t,
			down: {
				rate: int(b.down_rate / b.n),
				drops_ps: round1(b.down_drops_ps / b.n),
				marks_ps: round1(b.down_marks_ps / b.n),
				backlog: int(b.down_backlog / b.n),
				avg_ms: round2(b.down_avg_ms / b.n),
				peak_ms: b.down_peak_ms,
				tins: dtins
			},
			up: {
				rate: int(b.up_rate / b.n),
				drops_ps: round1(b.up_drops_ps / b.n),
				marks_ps: round1(b.up_marks_ps / b.n),
				backlog: int(b.up_backlog / b.n),
				avg_ms: round2(b.up_avg_ms / b.n),
				peak_ms: b.up_peak_ms,
				tins: utins
			}
		});
	}
	return { v: 1, range: '24h', step_s: RING_24H_STEP, points: pts };
}

function format_short_date(unix) {
	if (type(unix) != 'int' || unix <= 0)
		return '';
	let tm = localtime(unix);
	if (!tm)
		return '';
	return sprintf('%d %s', tm.mday, MONTHS[tm.mon - 1] ?? '');
}

export function format_last_test(t) {
	if (!t || type(t.grade) != 'string')
		return null;
	let ms = (t.added_ms != null) ? int(t.added_ms + 0.5) : 0;
	let d = format_short_date(t.at);
	let s = d ? sprintf('%s · +%d ms · %s', t.grade, ms, d) : sprintf('%s · +%d ms', t.grade, ms);
	return (length(s) > 48) ? substr(s, 0, 48) : s;
}

export function tile(now_ans, last_test) {
	if (!now_ans || !now_ans.enabled) {
		return {
			v: 1,
			title: 'Queue (SQM)',
			icon: 'pulse',
			every: 5,
			page: 'admin/insights/sqm',
			state: 'off',
			note: 'SQM is off',
			items: []
		};
	}

	let d = now_ans.dirs.down, u = now_ans.dirs.up;
	let delay_ms = (d.avg_ms > u.avg_ms) ? d.avg_ms : u.avg_ms;
	let warn = !!now_ans.warn;
	let note = now_ans.diffserv ? (now_ans.qdisc + ' · ' + now_ans.diffserv) : now_ans.qdisc;
	if (length(note) > 64)
		note = substr(note, 0, 64);

	let dn_item = { label: 'Download', value: d.rate, unit: 'bit/s', trend: true };
	if (d.conf_rate > 0)
		dn_item.max = d.conf_rate;
	let up_item = { label: 'Upload', value: u.rate, unit: 'bit/s', trend: true };
	if (u.conf_rate > 0)
		up_item.max = u.conf_rate;

	let items = [
		dn_item,
		up_item,
		{ label: 'Delay', value: round1(delay_ms), unit: 'ms', level: warn ? 'warn' : 'ok' },
		{ label: 'Drops', value: d.drops + u.drops, rate: true },
		{ label: 'ECN marks', value: d.marks + u.marks, rate: true }
	];

	let lt = format_last_test(last_test);
	if (lt)
		push(items, { label: 'Last test', text: lt });

	return {
		v: 1,
		title: 'Queue (SQM)',
		icon: 'pulse',
		every: 5,
		page: 'admin/insights/sqm',
		state: warn ? 'warn' : 'ok',
		note,
		items
	};
}

// ---- latency under load test helpers ----------------------------------------

export function parse_ping(text) {
	if (type(text) != 'string')
		return { rtts: [], median_ms: null, p90_ms: null, loss_pct: 100 };
	let rtts = [], loss = null;
	for (let line in split(text, '\n')) {
		let m = match(line, /time=([0-9]+(\.[0-9]+)?)\s*ms/);
		if (m) {
			let val = +m[1];
			if (val == val && val >= 0)
				push(rtts, val);
		}
		let lm = match(line, /([0-9]+(\.[0-9]+)?)%\s+packet loss/);
		if (lm) {
			let lv = +lm[1];
			if (lv == lv)
				loss = round1(lv);
		}
	}
	if (!length(rtts))
		return { rtts: [], median_ms: null, p90_ms: null, loss_pct: loss ?? 100 };

	sort(rtts, (a, b) => a - b);
	let n = length(rtts);
	let med = (n % 2 == 1) ? rtts[int(n / 2)] : (rtts[int(n / 2) - 1] + rtts[int(n / 2)]) / 2.0;
	let p90_idx = int((90 * n + 99) / 100) - 1;
	if (p90_idx < 0) p90_idx = 0;
	if (p90_idx >= n) p90_idx = n - 1;

	return {
		rtts,
		median_ms: round2(med),
		p90_ms: round2(rtts[p90_idx]),
		loss_pct: loss ?? round1((50 - n) * 2)
	};
}

export function grade_added(added_ms, th) {
	let a = th?.a ?? 5, b = th?.b ?? 30, c = th?.c ?? 60, d = th?.d ?? 200;
	if (added_ms < a) return 'A';
	if (added_ms < b) return 'B';
	if (added_ms < c) return 'C';
	if (added_ms < d) return 'D';
	return 'F';
}

export function score_test(idle, down, up, th) {
	let base = idle?.median_ms ?? 0;
	let d_add = (down && down.p90_ms != null) ? (down.p90_ms - base) : 0;
	let u_add = (up && up.p90_ms != null) ? (up.p90_ms - base) : 0;
	if (d_add < 0) d_add = 0;
	if (u_add < 0) u_add = 0;
	let added = (down || up) ? ((d_add > u_add) ? d_add : u_add) : ((idle?.p90_ms ?? base) - base);
	if (added < 0) added = 0;
	added = round1(added);
	return {
		added_ms: added,
		down_added_ms: down ? round1(d_add) : null,
		up_added_ms: up ? round1(u_add) : null,
		grade: grade_added(added, th)
	};
}

export function resolve_wan_gateway(dump, iface_name) {
	if (type(dump) != 'object' || type(dump.interface) != 'array')
		return null;
	// First check matching interface by l3_device/device/interface
	for (let pass = 0; pass < 2; pass++) {
		for (let i in dump.interface) {
			if (pass == 0 && iface_name && i.interface != iface_name && i.l3_device != iface_name && i.device != iface_name)
				continue;
			for (let r in i.route ?? []) {
				if ((r.target == '0.0.0.0' || r.target == '::') && r.mask == 0 && r.nexthop && r.nexthop != '0.0.0.0' && r.nexthop != '::') {
					let ip = v.ip(r.nexthop);
					if (ip)
						return ip;
				}
			}
			for (let a in i['ipv4-address'] ?? []) {
				if (a.ptpaddress) {
					let ip = v.ipv4(a.ptpaddress);
					if (ip)
						return ip;
				}
			}
		}
	}
	return null;
}

export function merge_tests(local_list, inbox_obj) {
	let by_id = {}, out = [];
	let src_in = (type(inbox_obj?.data?.tests) == 'array') ? inbox_obj.data.tests :
		(type(inbox_obj?.tests) == 'array' ? inbox_obj.tests : []);

	for (let list in [ local_list ?? [], src_in ]) {
		for (let t in list) {
			if (type(t) != 'object' || type(t.id) != 'string' || !valid_test_id(t.id))
				continue;
			if (!by_id[t.id]) {
				by_id[t.id] = t;
				push(out, t);
			}
		}
	}
	sort(out, (a, b) => (b.at ?? 0) - (a.at ?? 0));
	if (length(out) > MAX_TESTS)
		out = slice(out, 0, MAX_TESTS);
	return out;
}

// busybox ping takes whole seconds for -i only ("invalid number '0.2'"),
// so on it a 10 s phase gets 10 samples instead of 50
// uclient-fetch stalls on a POST body over ~512 KB, so upload needs curl
// (P.curl set only when installed); the same 16 MiB body to the URL 8
// times in one run keeps a stream busy for the whole phase on a fast line
function up_argv(P, up_url, upload_file) {
	if (!up_url || !P.curl)
		return null;
	let a = [ P.curl, '-s', '-m', '15', '--data-binary', '@' + upload_file ];
	for (let i = 0; i < 8; i++)
		push(a, '-o', '/dev/null', up_url);
	return a;
}

export function test_argvs(P, target, down_url, up_url, upload_file, busybox_ping) {
	return {
		ping: busybox_ping
			? [ P.ping, '-c', '10', '-i', '1', '-W', '1', target ]
			: [ P.ping, '-c', '50', '-i', '0.2', '-W', '1', target ],
		down: down_url ? [ P.uclient_fetch, '-q', '-O', '/dev/null', '-T', '15', down_url ] : null,
		up: up_argv(P, up_url, upload_file)
	};
}
