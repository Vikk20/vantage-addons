// luci-app-vantage-geo: pure aggregation, daily persistence merge, summary
// and destination builders, validation and VGEO CRC32 check (spec 02-geo).
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import { unpack } from 'struct';
import * as v from 'vantage.addons.validate';

export const LIVE_WIN_S = 60;
export const DAYS_MAX = 30;
export const DAYS_CAP = 2 * 1024 * 1024;
export const CAP_COUNTRIES = 60;
export const CAP_ASNS = 50;
export const CAP_OWNERS = 50;
export const CAP_DEVICES = 128;
export const CAP_DESTS = 50;

const ASN_DAY_TOP = 200;
const OWN_DAY_TOP = 100;
const DEV_TOP = 20;
const MAX_SIZE = 16 * 1024 * 1024;

// ---- CRC32 (IEEE 802.3) -------------------------------------------------

let CRC_TAB = null;

function crc_table() {
	if (CRC_TAB)
		return CRC_TAB;
	let t = [];
	for (let i = 0; i < 256; i++) {
		let c = i;
		for (let k = 0; k < 8; k++)
			c = (c & 1) ? (0xedb88320 ^ ((c >> 1) & 0x7fffffff)) : ((c >> 1) & 0x7fffffff);
		push(t, c);
	}
	CRC_TAB = t;
	return t;
}

export function verify_vgeo_crc(path) {
	let st = fs.stat(path);
	if (!st || st.type != 'file' || st.size < 64 || st.size > MAX_SIZE)
		return false;
	let fh = fs.open(path, 'r');
	if (!fh)
		return false;
	let h = fh.read(64);
	let u = (h && length(h) == 64) ? unpack('>4sHHI8sIIIHHIIIIIII', h) : null;
	if (!u || u[0] != 'VGEO' || u[1] != 1) {
		fh.close();
		return false;
	}
	let want = u[16];
	let tab = crc_table();
	let crc = 0xffffffff;
	for (;;) {
		let buf = fh.read(16384);
		if (buf == null || buf == '')
			break;
		for (let i = 0; i < length(buf); i++) {
			let b = ord(buf, i);
			crc = tab[(crc ^ b) & 0xff] ^ ((crc >> 8) & 0x00ffffff);
		}
	}
	fh.close();
	let got = (crc ^ 0xffffffff) & 0xffffffff;
	// ucode integers are signed 64-bit; unpack '>I' produces unsigned 0..4294967295
	if (got < 0)
		got += 4294967296;
	return got === want;
}

// ---- helpers ------------------------------------------------------------

export function local_date(ts) {
	let lt = localtime(ts);
	if (!lt)
		return '1970-01-01';
	return sprintf('%04d-%02d-%02d', lt.year, lt.mon, lt.mday);
}

export function is_public_v4(ip) {
	let a = iptoarr(ip);
	if (!a || length(a) != 4)
		return false;
	if (a[0] == 10 || a[0] == 127 || a[0] == 0 || a[0] >= 224)
		return false;
	if (a[0] == 172 && a[1] >= 16 && a[1] <= 31)
		return false;
	if (a[0] == 192 && a[1] == 168)
		return false;
	if (a[0] == 100 && a[1] >= 64 && a[1] <= 127)
		return false;
	if (a[0] == 169 && a[1] == 254)
		return false;
	return true;
}

export function round_half_deg(x) {
	let y = x * 2;
	return ((y >= 0) ? int(y + 0.5) : int(y - 0.5)) / 2.0;
}

export function validate_home(args) {
	let out = {};
	if (exists(args, 'cc')) {
		let s = args.cc;
		if (s == null || s === '')
			out.cc = '';
		else if (type(s) == 'string' && match(s, /^[A-Z]{2}$/))
			out.cc = s;
		else
			return { error: 'invalid' };
	}
	if (exists(args, 'asn')) {
		let a = args.asn;
		if (a == null || a === '' || a === 0)
			out.asn = '';
		else {
			let n = v.int_in(a, 1, 4294967295);
			if (n == null)
				return { error: 'invalid' };
			out.asn = '' + n;
		}
	}
	if (exists(args, 'lat')) {
		let vlat = args.lat;
		if (vlat == null || vlat === '')
			out.lat = '';
		else if ((type(vlat) == 'int' || type(vlat) == 'double') && vlat >= -90 && vlat <= 90)
			out.lat = sprintf('%.1f', round_half_deg(vlat));
		else
			return { error: 'invalid' };
	}
	if (exists(args, 'lon')) {
		let vlon = args.lon;
		if (vlon == null || vlon === '')
			out.lon = '';
		else if ((type(vlon) == 'int' || type(vlon) == 'double') && vlon >= -180 && vlon <= 180)
			out.lon = sprintf('%.1f', round_half_deg(vlon));
		else
			return { error: 'invalid' };
	}
	return out;
}

function add_pair(map, key, sent, recv) {
	if (!key)
		return;
	let p = map[key];
	if (!p)
		map[key] = [ sent, recv ];
	else {
		p[0] += sent;
		p[1] += recv;
	}
}

function merge_pair_map(dst, src) {
	for (let k, p in src ?? {}) {
		if (type(p) == 'array' && length(p) >= 2)
			add_pair(dst, k, int(p[0] ?? 0), int(p[1] ?? 0));
	}
}

function pair_val(p, dir) {
	if (!p)
		return 0;
	if (dir == 'sent')
		return p[0] ?? 0;
	if (dir == 'recv')
		return p[1] ?? 0;
	return (p[0] ?? 0) + (p[1] ?? 0);
}

// keys by value, the largest first. As padded text, for sort()'s own
// comparison: a compare function in script costs the router half a second
// for a week's networks.
function ranked(m, val, n) {
	let l = [];
	for (let k, p in m)
		push(l, sprintf('%017d %s', int(val(p)), k));
	l = reverse(sort(l));
	if (n != null && length(l) > n)
		l = slice(l, 0, n);
	return map(l, (x) => substr(x, 18));
}

function top_n_keys(m, n, dir) {
	return ranked(m, (p) => pair_val(p, dir), n);
}

// all but the n largest go into "other"
function top_map_other(m, meta, n) {
	if (length(keys(m)) - (m.other ? 1 : 0) <= n)
		return;
	let os = m.other ? m.other[0] : 0;
	let or = m.other ? m.other[1] : 0;
	delete m.other;
	for (let k in slice(ranked(m, (p) => p[0] + p[1]), n)) {
		os += m[k][0];
		or += m[k][1];
		delete m[k];
		if (meta)
			delete meta[k];
	}
	if (os > 0 || or > 0)
		m.other = [ os, or ];
}

function trim_dest_map(dest, limit) {
	if (length(keys(dest)) <= limit)
		return;
	for (let k in slice(ranked(dest, (d) => d.sent + d.recv), limit))
		delete dest[k];
}

// ---- state --------------------------------------------------------------

export function create_state() {
	return {
		live: [],           // array of { t, items: { k -> { mac, remote, host, app, cc, asn, asn_name, cc_reg, owner, owner_name, flags, sent, recv } } }
		days: {},           // date -> day record
		dirty: false
	};
}

function new_day(date, ts) {
	return {
		date,
		cc: {},
		asn: {},
		asn_meta: {},
		owner: {},
		own_meta: {},
		dev: {},
		dest: {},
		unplaced: [ 0, 0 ],
		first: ts,
		last: ts
	};
}

function ensure_day(st, date, ts) {
	let d = st.days[date];
	if (!d)
		d = st.days[date] = new_day(date, ts);
	if (d.first == null || ts < d.first)
		d.first = ts;
	if (d.last == null || ts > d.last)
		d.last = ts;
	return d;
}

export function live_prune(st, now) {
	let cutoff = now - LIVE_WIN_S;
	let keep = [];
	for (let b in st.live)
		if (b.t > cutoff)
			push(keep, b);
	st.live = keep;
}

// into the live bucket of second t, keyed by mac + remote
function live_add(st, buckets, t, it, s, r) {
	let bucket = buckets[t];
	if (!bucket) {
		for (let b in st.live)
			if (b.t == t)
				bucket = b;
		if (!bucket)
			push(st.live, bucket = { t, items: {} });
		buckets[t] = bucket;
	}
	let mac = it.mac ?? '', remote = it.remote ?? '', lk = mac + '|' + remote, li = bucket.items[lk];
	if (!li)
		li = bucket.items[lk] = {
			mac, remote, host: it.host ?? null, app: it.app ?? null,
			cc: it.cc ?? null, asn: (it.asn != null) ? ('' + it.asn) : null, asn_name: it.asn_name ?? null,
			cc_reg: it.cc_reg ?? null,
			owner: it.owner ?? null, owner_name: it.owner_name ?? null,
			flags: int(it.flags ?? 0), sent: 0, recv: 0
		};
	else {
		if (it.host && !li.host) li.host = it.host;
		if (it.app && !li.app) li.app = it.app;
	}
	li.sent += s;
	li.recv += r;
}

// what one device moved with a destination: [ sent, recv ], or true where
// only that it did is known (a day stored before this was kept)
function mac_add(macs, m, p) {
	if (type(p) != 'array') {
		macs[m] ??= true;
		return;
	}
	let c = macs[m];
	macs[m] = (type(c) == 'array') ? [ c[0] + int(p[0] ?? 0), c[1] + int(p[1] ?? 0) ] : [ int(p[0] ?? 0), int(p[1] ?? 0) ];
}

export function record_batch(st, ts, items) {
	if (!length(items))
		return;
	let buckets = {};
	let date = local_date(ts);
	let day = ensure_day(st, date, ts);
	st.dirty = true;

	for (let it in items) {
		let s = int(it.sent ?? 0), r = int(it.recv ?? 0);
		if (s <= 0 && r <= 0)
			continue;
		let mac = it.mac ?? '';
		let remote = it.remote ?? '';
		let cc = it.cc;
		let asn = (it.asn != null) ? ('' + it.asn) : null;
		let owner = it.owner;
		let app = it.app;
		let host = it.host;

		// a read after an idle minute holds that minute's bytes: spread over
		// it, or the live window would show up to two minutes as one
		let dt = int((it.dt_ms ?? 0) / 1000), n = (dt < 10) ? 1 : ((dt > 60) ? 6 : int(dt / 10));
		for (let i = 0; i < n; i++) {
			let ps = int(s * (i + 1) / n) - int(s * i / n), pr = int(r * (i + 1) / n) - int(r * i / n);
			if (ps || pr)
				live_add(st, buckets, ts - int(dt * i / n), it, ps, pr);
		}

		// daily totals
		if (cc)
			add_pair(day.cc, cc, s, r);
		else {
			day.unplaced[0] += s;
			day.unplaced[1] += r;
		}

		if (asn) {
			add_pair(day.asn, asn, s, r);
			day.asn_meta[asn] ??= {
				name: it.asn_name ?? ('AS' + asn),
				cc: it.cc_reg ?? cc ?? null,
				flags: int(it.flags ?? 0)
			};
		}

		if (owner) {
			add_pair(day.owner, owner, s, r);
			day.own_meta[owner] ??= {
				name: it.owner_name ?? owner,
				flags: int(it.flags ?? 0)
			};
		}
		else if (asn) {
			let oid = 'as' + asn;
			add_pair(day.owner, oid, s, r);
			day.own_meta[oid] ??= {
				name: it.asn_name ?? ('AS' + asn),
				flags: int(it.flags ?? 0)
			};
		}

		if (mac) {
			let dv = day.dev[mac];
			if (!dv)
				dv = day.dev[mac] = { cc: {}, owner: {}, apps: {} };
			if (cc)
				add_pair(dv.cc, cc, s, r);
			else {
				dv.un ??= [ 0, 0 ];
				dv.un[0] += s;
				dv.un[1] += r;
			}
			if (owner || asn)
				add_pair(dv.owner, owner ?? ('as' + asn), s, r);
			if (app) {
				add_pair(dv.apps, app, s, r);
				if (cc) {
					dv.cc_apps ??= {};
					dv.cc_apps[cc] ??= {};
					add_pair(dv.cc_apps[cc], app, s, r);
				}
			}
		}

		let dk = remote;
		let ds = day.dest[dk];
		if (!ds) {
			ds = day.dest[dk] = {
				ip: remote, host: host ?? null, app: app ?? null,
				cc: cc ?? null, owner: owner ?? null, owner_name: it.owner_name ?? null,
				asn: asn ? int(asn) : null, asn_name: it.asn_name ?? null,
				sent: 0, recv: 0, macs: {}
			};
		}
		else {
			if (host && !ds.host) ds.host = host;
			if (app && !ds.app) ds.app = app;
		}
		ds.sent += s;
		ds.recv += r;
		if (!cc) {
			ds.un ??= [ 0, 0 ];
			ds.un[0] += s;
			ds.un[1] += r;
		}
		if (mac)
			mac_add(ds.macs, mac, [ s, r ]);
	}

	// bound per-day maps immediately if huge
	if (length(keys(day.dest)) > CAP_DESTS * 4)
		trim_dest_map(day.dest, CAP_DESTS * 2);
}

// traffic recorded while the IP database was missing: once it is there,
// look the kept destinations up again and move their bytes from unplaced
// to their country/network/owner. Returns the bytes placed.
export function replace_unplaced(st, lookup) {
	let moved = 0;
	for (let dt, day in st.days) {
		for (let ip, ds in day.dest) {
			if (!ds.ip || (ds.cc && !ds.un))
				continue;
			let r = lookup(ds.ip);
			if (!r?.cc)
				continue;
			let s = int(ds.un ? ds.un[0] : ds.sent ?? 0), rv = int(ds.un ? ds.un[1] : ds.recv ?? 0);
			delete ds.un;
			// a destination placed by network but not country already counts under its network
			let had_asn = (ds.asn != null);
			ds.cc = r.cc;
			ds.asn ??= r.asn ?? null;
			ds.asn_name ??= r.asn_name ?? null;
			ds.owner ??= r.owner ?? null;
			ds.owner_name ??= r.owner_name ?? null;
			let us = (day.unplaced[0] < s) ? day.unplaced[0] : s;
			let ur = (day.unplaced[1] < rv) ? day.unplaced[1] : rv;
			day.unplaced[0] -= us;
			day.unplaced[1] -= ur;
			add_pair(day.cc, r.cc, us, ur);
			let asn = (r.asn != null) ? ('' + r.asn) : null;
			if (asn && !had_asn) {
				add_pair(day.asn, asn, us, ur);
				day.asn_meta[asn] ??= { name: r.asn_name ?? ('AS' + asn), cc: r.cc, flags: int(r.flags ?? 0) };
				let oid = r.owner ?? ('as' + asn);
				add_pair(day.owner, oid, us, ur);
				day.own_meta[oid] ??= { name: r.owner_name ?? r.asn_name ?? ('AS' + asn), flags: int(r.flags ?? 0) };
			}
			let macs = keys(ds.macs ?? {});
			if (length(macs) == 1 && day.dev[macs[0]]) {
				let dv = day.dev[macs[0]];
				add_pair(dv.cc, r.cc, us, ur);
				if (dv.un) {
					dv.un[0] = max(0, dv.un[0] - us);
					dv.un[1] = max(0, dv.un[1] - ur);
				}
			}
			moved += us + ur;
		}
	}
	for (let b in st.live)
		for (let lk, it in b.items) {
			if (it.cc || !it.remote)
				continue;
			let r = lookup(it.remote);
			if (!r?.cc)
				continue;
			it.cc = r.cc;
			it.cc_reg ??= r.cc;
			if (it.asn == null && r.asn != null) {
				it.asn = '' + r.asn;
				it.asn_name ??= r.asn_name ?? null;
			}
			it.owner ??= r.owner ?? null;
			it.owner_name ??= r.owner_name ?? null;
			it.flags ||= int(r.flags ?? 0);
		}
	if (moved > 0)
		st.dirty = true;
	return moved;
}

export function compact_days(st, max_days, cap_bytes) {
	max_days ??= DAYS_MAX;
	cap_bytes ??= DAYS_CAP;
	let dates = sort(keys(st.days));
	while (length(dates) > max_days) {
		let old = shift(dates);
		delete st.days[old];
	}
	for (let dt in dates) {
		let d = st.days[dt];
		top_map_other(d.asn, d.asn_meta, ASN_DAY_TOP);
		top_map_other(d.owner, d.own_meta, OWN_DAY_TOP);
		trim_dest_map(d.dest, CAP_DESTS);
		for (let mac, dv in d.dev) {
			top_map_other(dv.owner, null, DEV_TOP);
			top_map_other(dv.apps, null, DEV_TOP);
		}
	}
	// enforce 2 MiB JSON cap: drop dev detail on oldest days first, then dest
	let enc = () => length(sprintf('%J', { days: st.days }));
	if (enc() > cap_bytes) {
		for (let dt in dates) {
			if (enc() <= cap_bytes)
				break;
			st.days[dt].dev = {};
		}
		for (let dt in dates) {
			if (enc() <= cap_bytes)
				break;
			st.days[dt].dest = {};
		}
	}
}

export function export_days(st) {
	compact_days(st, DAYS_MAX, DAYS_CAP);
	let out = {}, newest = '';
	for (let dt in keys(st.days))
		if (dt > newest)
			newest = dt;
	for (let dt, d in st.days) {
		let dest_list = [];
		for (let k, ds in d.dest) {
			push(dest_list, {
				ip: ds.ip, host: ds.host, app: ds.app, cc: ds.cc,
				owner: ds.owner, owner_name: ds.owner_name,
				asn: ds.asn, asn_name: ds.asn_name,
				sent: ds.sent, recv: ds.recv,
				macs: keys(ds.macs), un: ds.un,
				// per device, asked for of today only
				...((dt == newest) ? { by: ds.macs } : {})
			});
		}
		sort(dest_list, (a, b) => (b.sent + b.recv) - (a.sent + a.recv));
		if (length(dest_list) > CAP_DESTS)
			dest_list = slice(dest_list, 0, CAP_DESTS);
		out[dt] = {
			date: d.date, cc: d.cc, asn: d.asn, asn_meta: d.asn_meta,
			owner: d.owner, own_meta: d.own_meta, dev: d.dev,
			dest: dest_list, unplaced: d.unplaced, first: d.first, last: d.last
		};
	}
	return { days: out };
}

export function merge_inbox(st, env, now) {
	let data = env?.data ?? env;
	let in_days = data?.days;
	if (type(in_days) != 'object')
		return false;
	let today = local_date(now);
	for (let dt, ind in in_days) {
		if (type(ind) != 'object')
			continue;
		let cur = st.days[dt];
		if (dt < today && !cur) {
			// older day not seen locally yet: take server day as-is
			let d = new_day(dt, ind.first ?? now);
			d.last = ind.last ?? d.first;
			d.cc = ind.cc ?? {};
			d.asn = ind.asn ?? {};
			d.asn_meta = ind.asn_meta ?? {};
			d.owner = ind.owner ?? {};
			d.own_meta = ind.own_meta ?? {};
			d.dev = ind.dev ?? {};
			d.unplaced = ind.unplaced ?? [ 0, 0 ];
			for (let ds in ind.dest ?? []) {
				if (!ds?.ip) continue;
				let mm = {};
				for (let m in ds.macs ?? []) mac_add(mm, m, ds.by?.[m]);
				d.dest[ds.ip] = { ...ds, macs: mm, by: null };
			}
			st.days[dt] = d;
		}
		else {
			// today (or day we already accumulated on): add server totals to since-boot totals
			let d = ensure_day(st, dt, ind.first ?? now);
			if (ind.last != null && (d.last == null || ind.last > d.last))
				d.last = ind.last;
			merge_pair_map(d.cc, ind.cc);
			merge_pair_map(d.asn, ind.asn);
			for (let k, m in ind.asn_meta ?? {}) d.asn_meta[k] ??= m;
			merge_pair_map(d.owner, ind.owner);
			for (let k, m in ind.own_meta ?? {}) d.own_meta[k] ??= m;
			if (type(ind.unplaced) == 'array' && length(ind.unplaced) >= 2) {
				d.unplaced[0] += int(ind.unplaced[0] ?? 0);
				d.unplaced[1] += int(ind.unplaced[1] ?? 0);
			}
			for (let mac, idv in ind.dev ?? {}) {
				let dv = d.dev[mac];
				if (!dv)
					dv = d.dev[mac] = { cc: {}, owner: {}, apps: {} };
				merge_pair_map(dv.cc, idv.cc);
				merge_pair_map(dv.owner, idv.owner);
				if (idv.un) {
					dv.un ??= [ 0, 0 ];
					dv.un[0] += int(idv.un[0]);
					dv.un[1] += int(idv.un[1]);
				}
				merge_pair_map(dv.apps, idv.apps);
				for (let cc, am in idv.cc_apps ?? {}) {
					dv.cc_apps ??= {};
					dv.cc_apps[cc] ??= {};
					merge_pair_map(dv.cc_apps[cc], am);
				}
			}
			for (let ds in ind.dest ?? []) {
				if (!ds?.ip) continue;
				let curds = d.dest[ds.ip];
				if (!curds) {
					let mm = {};
					for (let m in ds.macs ?? []) mac_add(mm, m, ds.by?.[m]);
					d.dest[ds.ip] = { ...ds, macs: mm, by: null };
				}
				else {
					curds.sent += int(ds.sent ?? 0);
					curds.recv += int(ds.recv ?? 0);
					let un = ds.un ?? (ds.cc ? null : [ ds.sent, ds.recv ]);
					if (un) {
						curds.un ??= [ 0, 0 ];
						curds.un[0] += int(un[0] ?? 0);
						curds.un[1] += int(un[1] ?? 0);
					}
					for (let m in ds.macs ?? []) mac_add(curds.macs, m, ds.by?.[m]);
				}
			}
		}
	}
	compact_days(st, DAYS_MAX, DAYS_CAP);
	return true;
}

// ---- query builders -----------------------------------------------------

function date_shift(now, days_ago) {
	let lt = localtime(now);
	return local_date(timelocal({ ...lt, mday: lt.mday - days_ago, hour: 12, isdst: -1 }));
}

function period_dates(period, now) {
	if (period == 'today')
		return [ local_date(now) ];
	if (period == 'yesterday')
		return [ date_shift(now, 1) ];
	let n = (period == '7d') ? 7 : 30;
	let out = [];
	for (let i = 0; i < n; i++)
		push(out, date_shift(now, i));
	return out;
}

export function days_bounds(st) {
	let dates = sort(keys(st.days));
	if (!length(dates))
		return { first: null, last: null };
	return { first: dates[0], last: dates[length(dates) - 1] };
}

export function build_summary(st, args, now, home_cc, dev_name) {
	let period = v.oneof(args?.period ?? 'today', [ 'live', 'today', 'yesterday', '7d', '30d' ]) ?? 'today';
	let dir = v.oneof(args?.dir ?? 'both', [ 'both', 'recv', 'sent' ]) ?? 'both';
	let mac = (args?.mac && args.mac != '') ? v.mac(args.mac) : null;
	if (args?.mac && args.mac != '' && !mac)
		return { error: 'invalid' };

	let cc_map = {}, asn_map = {}, asn_meta = {}, own_map = {}, own_meta = {}, dev_map = {}, cc_apps = {};
	let unplaced = [ 0, 0 ], total = [ 0, 0 ];

	if (period == 'live') {
		live_prune(st, now);
		for (let b in st.live) {
			for (let lk, it in b.items) {
				if (it.mac) {
					add_pair(dev_map, it.mac, it.sent, it.recv);
				}
				if (mac && it.mac != mac)
					continue;
				total[0] += it.sent;
				total[1] += it.recv;
				if (it.cc) {
					add_pair(cc_map, it.cc, it.sent, it.recv);
					if (it.app) {
						cc_apps[it.cc] ??= {};
						add_pair(cc_apps[it.cc], it.app, it.sent, it.recv);
					}
				}
				else {
					unplaced[0] += it.sent;
					unplaced[1] += it.recv;
				}
				if (it.asn) {
					add_pair(asn_map, it.asn, it.sent, it.recv);
					asn_meta[it.asn] ??= { name: it.asn_name ?? ('AS' + it.asn), cc: it.cc_reg ?? it.cc ?? null, flags: it.flags };
				}
				let oid = it.owner ?? (it.asn ? ('as' + it.asn) : null);
				if (oid) {
					add_pair(own_map, oid, it.sent, it.recv);
					own_meta[oid] ??= { name: it.owner_name ?? it.asn_name ?? ('AS' + it.asn), flags: it.flags };
				}
			}
		}
	}
	else {
		for (let dt in period_dates(period, now)) {
			let d = st.days[dt];
			if (!d)
				continue;
			for (let dmac, dv in d.dev) {
				let ds = 0, dr = 0;
				for (let k, p in dv.cc) { ds += p[0]; dr += p[1]; }
				ds += dv.un?.[0] ?? 0; dr += dv.un?.[1] ?? 0;
				add_pair(dev_map, dmac, ds, dr);
			}
			if (mac) {
				let dv = d.dev[mac];
				if (!dv)
					continue;
				for (let k, p in dv.cc) {
					add_pair(cc_map, k, p[0], p[1]);
					total[0] += p[0]; total[1] += p[1];
				}
				unplaced[0] += dv.un?.[0] ?? 0; unplaced[1] += dv.un?.[1] ?? 0;
				total[0] += dv.un?.[0] ?? 0; total[1] += dv.un?.[1] ?? 0;
				for (let k, p in dv.owner) {
					add_pair(own_map, k, p[0], p[1]);
					own_meta[k] ??= d.own_meta[k] ?? { name: k, flags: 0 };
				}
				for (let cc, am in dv.cc_apps ?? {}) {
					cc_apps[cc] ??= {};
					merge_pair_map(cc_apps[cc], am);
				}
			}
			else {
				merge_pair_map(cc_map, d.cc);
				merge_pair_map(asn_map, d.asn);
				for (let k, m in d.asn_meta) asn_meta[k] ??= m;
				merge_pair_map(own_map, d.owner);
				for (let k, m in d.own_meta) own_meta[k] ??= m;
				unplaced[0] += d.unplaced[0];
				unplaced[1] += d.unplaced[1];
				for (let k, p in d.cc) { total[0] += p[0]; total[1] += p[1]; }
				total[0] += d.unplaced[0]; total[1] += d.unplaced[1];
				for (let dmac, dv in d.dev) {
					for (let cc, am in dv.cc_apps ?? {}) {
						cc_apps[cc] ??= {};
						merge_pair_map(cc_apps[cc], am);
					}
				}
			}
		}
	}

	let denom = pair_val(total, dir);
	let share_of = (b) => (denom > 0) ? ((b * 1.0) / denom) : 0;

	let home_bytes = home_cc ? pair_val(cc_map[home_cc], dir) : 0;
	let cdn_bytes = 0;
	for (let oid, p in own_map)
		if ((own_meta[oid]?.flags ?? 0) & 1)
			cdn_bytes += pair_val(p, dir);

	let countries = [];
	for (let cc in top_n_keys(cc_map, CAP_COUNTRIES, dir)) {
		let p = cc_map[cc];
		let apps = cc_apps[cc] ? top_n_keys(cc_apps[cc], 3, dir) : [];
		push(countries, {
			cc,
			bytes: p,
			share: share_of(pair_val(p, dir)),
			apps
		});
	}

	let asns = [];
	for (let asn in top_n_keys(asn_map, CAP_ASNS, dir)) {
		if (asn == 'other')
			continue;
		let p = asn_map[asn];
		let m = asn_meta[asn] ?? {};
		push(asns, {
			asn: int(asn),
			name: m.name ?? ('AS' + asn),
			cc: m.cc ?? null,
			flags: int(m.flags ?? 0),
			bytes: pair_val(p, dir),
			share: share_of(pair_val(p, dir))
		});
	}

	let owners = [];
	for (let oid in top_n_keys(own_map, CAP_OWNERS, dir)) {
		if (oid == 'other')
			continue;
		let p = own_map[oid];
		let m = own_meta[oid] ?? {};
		push(owners, {
			id: oid,
			name: m.name ?? oid,
			flags: int(m.flags ?? 0),
			bytes: pair_val(p, dir),
			share: share_of(pair_val(p, dir))
		});
	}

	// the rest of the networks/owners not listed, and the traffic with
	// none known (unplaced: no database then, or a private range)
	let rest_none = (map, listed) => {
		let all = 0, shown = 0;
		for (let k, p in map) all += pair_val(p, dir);
		for (let x in listed) shown += x.bytes;
		let none = denom - all;
		return [ share_of(all - shown), share_of(none > 0 ? none : 0) ];
	};
	let ar = mac ? [ null, null ] : rest_none(asn_map, asns), orr = rest_none(own_map, owners);

	let devices = [];
	for (let dmac in top_n_keys(dev_map, CAP_DEVICES, dir)) {
		let p = dev_map[dmac];
		push(devices, {
			mac: dmac,
			name: dev_name ? dev_name(dmac) : dmac,
			bytes: pair_val(p, dir)
		});
	}

	return {
		v: 1,
		at: now,
		period,
		total,
		unplaced,
		home_share: home_cc ? share_of(home_bytes) : null,
		cdn_share: share_of(cdn_bytes),
		unplaced_share: share_of(pair_val(unplaced, dir)),
		countries,
		asns,
		asn_rest_share: ar[0],
		asn_none_share: ar[1],
		owners,
		owner_rest_share: orr[0],
		owner_none_share: orr[1],
		devices
	};
}

export function build_destinations(st, args, now) {
	let period = v.oneof(args?.period ?? 'live', [ 'live', 'today' ]) ?? 'live';
	let mac = (args?.mac && args.mac != '') ? v.mac(args.mac) : null;
	if (args?.mac && args.mac != '' && !mac)
		return { error: 'invalid' };

	let rows = [];
	if (period == 'live') {
		live_prune(st, now);
		let by_ip = {};
		for (let b in st.live) {
			for (let lk, it in b.items) {
				if (mac && it.mac != mac)
					continue;
				let r = by_ip[it.remote];
				if (!r) {
					r = by_ip[it.remote] = {
						ip: it.remote, host: it.host, app: it.app,
						cc: it.cc, owner: it.owner_name ?? it.owner,
						asn: it.asn ? int(it.asn) : null, asn_name: it.asn_name,
						sent: 0, recv: 0, macs: {}
					};
				}
				else {
					if (it.host && !r.host) r.host = it.host;
					if (it.app && !r.app) r.app = it.app;
				}
				r.sent += it.sent;
				r.recv += it.recv;
				if (it.mac)
					r.macs[it.mac] = true;
			}
		}
		for (let ip, r in by_ip) {
			push(rows, {
				host: r.host, ip: r.ip, app: r.app, cc: r.cc,
				owner: r.owner, asn: r.asn, asn_name: r.asn_name,
				sent: r.sent, recv: r.recv,
				rate: [ int(r.sent / LIVE_WIN_S), int(r.recv / LIVE_WIN_S) ],
				macs: keys(r.macs)
			});
		}
	}
	else {
		let d = st.days[local_date(now)];
		if (d) {
			for (let ip, ds in d.dest) {
				if (mac && !ds.macs[mac])
					continue;
				let p = (mac && type(ds.macs[mac]) == 'array' && length(ds.macs) > 1) ? ds.macs[mac] : [ ds.sent, ds.recv ];
				push(rows, {
					host: ds.host, ip: ds.ip, app: ds.app, cc: ds.cc,
					owner: ds.owner_name ?? ds.owner, asn: ds.asn, asn_name: ds.asn_name,
					sent: p[0], recv: p[1],
					macs: keys(ds.macs)
				});
			}
		}
	}

	sort(rows, (a, b) => (b.sent + b.recv) - (a.sent + a.recv));
	let total = length(rows);
	if (total > CAP_DESTS)
		rows = slice(rows, 0, CAP_DESTS);
	return { v: 1, at: now, rows, total };
}

export function build_device(st, mac, now) {
	let m = v.mac(mac);
	if (!m)
		return { error: 'invalid' };
	let d = st.days[local_date(now)];
	let cc_map = d?.dev?.[m]?.cc ?? {};
	let total = 0;
	for (let k, p in cc_map)
		total += p[0] + p[1];
	let out = [];
	for (let cc in top_n_keys(cc_map, 5, 'both')) {
		let p = cc_map[cc];
		let b = p[0] + p[1];
		push(out, { cc, bytes: b, share: total > 0 ? ((b * 1.0) / total) : 0 });
	}
	return { v: 1, today: out };
}
