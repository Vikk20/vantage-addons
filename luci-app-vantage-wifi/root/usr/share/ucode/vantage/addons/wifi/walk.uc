// luci-app-vantage-wifi: walk test measurement state machine, rooms,
// verdict thresholds, advice rules and RAM persistence.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as v from 'vantage.addons.validate';

export const MAX_ROOMS = 24;
export const WALK_IDLE_TIMEOUT_S = 30;
export const WALK_TOTAL_TIMEOUT_S = 180;

const VALID_BANDS = [ '2g', '5g', '6g' ];

function cp_len(s) {
	let n = 0, i = 0, len = length(s);
	while (i < len) {
		let b = ord(s, i);
		i += (b < 0x80) ? 1 : (b < 0xe0) ? 2 : (b < 0xf0) ? 3 : 4;
		n++;
	}
	return n;
}

export function validate_room_name(s) {
	let nm = v.display(s);
	if (!nm || cp_len(nm) > 32)
		return null;
	return nm;
}

export function verdict(dbm, cfg) {
	if (type(dbm) != 'int' && type(dbm) != 'double')
		return null;
	let exc = cfg?.walk_excellent ?? -55;
	let good = cfg?.walk_good ?? -67;
	let fair = cfg?.walk_fair ?? -75;
	if (dbm >= exc) return 'excellent';
	if (dbm >= good) return 'good';
	if (dbm >= fair) return 'fair';
	return 'poor';
}

export function median(vals) {
	if (!length(vals))
		return null;
	let s = sort(slice(vals), (a, b) => a - b);
	let n = length(s), m = int(n / 2);
	return (n % 2 == 1) ? s[m] : (s[m - 1] + s[m]) / 2.0;
}

function scan_best(scan, band) {
	let best = null;
	for (let a in scan?.aps ?? [])
		if (a.band == band && a.dbm != null && (best == null || a.dbm > best))
			best = a.dbm;
	return (best != null) ? { median: best } : null;
}

// First matching advice rule
export function advice_for(room, cfg, ssid_2g) {
	let res = room?.results ?? {};
	let r5 = res['5g'], r2 = res['2g'], r6 = res['6g'];
	// a band the phone was not on: what it heard of it in the all-AP scan
	r5 ??= scan_best(room?.scan, '5g');
	r2 ??= scan_best(room?.scan, '2g');
	let good = cfg?.walk_good ?? -67;
	let ret_warn = cfg?.retries_warn ?? 15;

	// High retries with good signal takes precedence over "Nothing to change"
	for (let b in [ '5g', '2g', '6g' ]) {
		let r = res[b];
		if (r && r.median >= good && r.retries_pct != null && r.retries_pct > ret_warn) {
			return {
				kind: 'high_retries',
				args: { retries_pct: int(r.retries_pct + 0.5), ch: r.channel ?? 0, band: b }
			};
		}
	}

	if (r5 && r5.median >= good)
		return { kind: 'fast_5g', args: {} };

	if (r5 && r5.median < good && r2 && r2.median >= good) {
		return {
			kind: 'use_2g',
			args: { dbm5: int(r5.median - 0.5), dbm2: int(r2.median - 0.5), ssid_2g: ssid_2g ?? null }
		};
	}

	if (r5 && r2 && r5.median < good && r2.median < good) {
		let best_band = (r2.median >= r5.median) ? '2g' : '5g';
		let best_dbm = int(((best_band == '2g') ? r2.median : r5.median) - 0.5);
		return { kind: 'both_weak', args: { best_dbm, best_band } };
	}

	if (r5 && !r2)
		return { kind: 'measure_other', args: { missing_band: '2g' } };
	if (r2 && !r5)
		return { kind: 'measure_other', args: { missing_band: '5g' } };
	if (r6 && !r5 && !r2)
		return { kind: 'measure_other', args: { missing_band: '5g' } };

	return { kind: 'unmeasured', args: {} };
}

export function rooms_summary(rooms, cfg) {
	let good = cfg?.walk_good ?? -67;
	let good5 = 0, good2 = 0, measured = 0;
	for (let rm in rooms) {
		let r = rm.results ?? {};
		if (r['5g'] || r['2g'] || r['6g'])
			measured++;
		if (r['5g'] && r['5g'].median >= good)
			good5++;
		if (r['2g'] && r['2g'].median >= good)
			good2++;
	}
	return { good5, good2, measured, total: length(rooms) };
}

function clean_result(r) {
	if (type(r) != 'object' || (type(r.median) != 'int' && type(r.median) != 'double'))
		return null;
	let out = {
		median: r.median,
		min: r.min ?? r.median,
		max: r.max ?? r.median,
		n: r.n ?? 1,
		host: v.display(r.host ?? 'router') ?? 'router',
		at: r.at ?? 0
	};
	if (r.rate_median != null) out.rate_median = r.rate_median;
	if (r.retries_pct != null) out.retries_pct = r.retries_pct;
	if (r.channel != null) out.channel = r.channel;
	if (type(r.prev) == 'object' && r.prev.median != null)
		out.prev = { median: r.prev.median, at: r.prev.at ?? 0 };
	return out;
}

function clean_scan(s) {
	if (type(s) != 'object' || type(s.aps) != 'array')
		return null;
	let aps = [];
	for (let a in s.aps) {
		let host = v.display(a?.host), band = v.oneof(a?.band, VALID_BANDS);
		if (!host || !band || length(aps) >= 32)
			continue;
		let dbm = (type(a.dbm) == 'int' || type(a.dbm) == 'double') ? a.dbm : null;
		push(aps, { host, band, ch: v.int_in(a.ch, 1, 255), dbm, n: v.int_in(a.n, 0, 99) ?? 0 });
	}
	if (!length(aps))
		return null;
	let out = { at: v.int_in(s.at, 0, 0x7fffffff) ?? 0, aps };
	let on = v.display(s.on), on_band = v.oneof(s.on_band, VALID_BANDS);
	if (on && on_band) { out.on = on; out.on_band = on_band; }
	return out;
}

export function record_scan(store, id, scan) {
	let cs = clean_scan(scan);
	for (let rm in store.rooms) {
		if (cs && rm.id == id) {
			rm.scan = cs;
			return true;
		}
	}
	return false;
}

export function normalize_store(raw) {
	let d = (type(raw?.data) == 'object' && raw.blob == 'wifi-rooms') ? raw.data : raw;
	if (type(d) != 'object' || type(d.rooms) != 'array')
		return null;
	let out = [], seen = {};
	for (let rm in d.rooms) {
		if (length(out) >= MAX_ROOMS)
			break;
		let id = v.ident(rm?.id);
		let name = validate_room_name(rm?.name);
		if (!id || !name || seen[id])
			continue;
		seen[id] = true;
		let results = {};
		for (let b in VALID_BANDS) {
			let cr = clean_result(rm.results?.[b]);
			if (cr)
				results[b] = cr;
		}
		let scan = clean_scan(rm.scan);
		push(out, { id, name, results, ...(scan ? { scan } : {}) });
	}
	return { v: 1, seq: d.seq ?? 0, rooms: out };
}

export function load_rooms(path) {
	let text = fs.readfile(path, 1024 * 1024);
	if (!text)
		return { v: 1, seq: 0, rooms: [] };
	let parsed = null;
	try { parsed = json(text); } catch (e) { parsed = null; }
	return normalize_store(parsed) ?? { v: 1, seq: 0, rooms: [] };
}

export function save_rooms(dir, file, store) {
	fs.mkdir(dir, 0700);
	fs.chmod(dir, 0700);
	let tmp = file + '.tmp';
	if (fs.writefile(tmp, sprintf('%J', store)) == null)
		return false;
	fs.chmod(tmp, 0600);
	return fs.rename(tmp, file);
}

export function add_room(store, name) {
	let nm = validate_room_name(name);
	if (!nm)
		return { error: 'invalid' };
	if (length(store.rooms) >= MAX_ROOMS)
		return { error: 'too_large' };
	for (let rm in store.rooms)
		if (lc(rm.name) == lc(nm))
			return { error: 'invalid' };
	let seq = (store.seq ?? 0) + 1;
	let id = 'room-' + seq;
	// Ensure id uniqueness even if older rooms exist
	let used = {};
	for (let rm in store.rooms) used[rm.id] = true;
	while (used[id]) { seq++; id = 'room-' + seq; }
	store.seq = seq;
	push(store.rooms, { id, name: nm, results: {} });
	return { id };
}

export function rename_room(store, id, name) {
	let rid = v.ident(id), nm = validate_room_name(name);
	if (!rid || !nm)
		return { error: 'invalid' };
	for (let rm in store.rooms)
		if (rm.id != rid && lc(rm.name) == lc(nm))
			return { error: 'invalid' };
	for (let rm in store.rooms) {
		if (rm.id == rid) {
			rm.name = nm;
			return { ok: true };
		}
	}
	return { error: 'not_found' };
}

export function delete_room(store, id) {
	let rid = v.ident(id);
	if (!rid)
		return { error: 'invalid' };
	for (let i = 0; i < length(store.rooms); i++) {
		if (store.rooms[i].id == rid) {
			splice(store.rooms, i, 1);
			return { ok: true };
		}
	}
	return { error: 'not_found' };
}

export function delete_result(store, id, band) {
	let rid = v.ident(id), b = v.oneof(band, VALID_BANDS);
	if (!rid || !b)
		return { error: 'invalid' };
	for (let rm in store.rooms) {
		if (rm.id == rid) {
			if (!rm.results?.[b])
				return { error: 'not_found' };
			delete rm.results[b];
			return { ok: true };
		}
	}
	return { error: 'not_found' };
}

export function record_result(store, id, band, res) {
	for (let rm in store.rooms) {
		if (rm.id != id)
			continue;
		let prev = rm.results[band];
		let entry = {
			median: res.median,
			min: res.min,
			max: res.max,
			n: res.n,
			host: res.host,
			at: res.at
		};
		if (res.rate_median != null) entry.rate_median = res.rate_median;
		if (res.retries_pct != null) entry.retries_pct = res.retries_pct;
		if (res.channel != null) entry.channel = res.channel;
		if (prev)
			entry.prev = { median: prev.median, at: prev.at };
		rm.results[band] = entry;
		return true;
	}
	return false;
}

export function create_walk() {
	return {
		state: 'idle',
		room: null,
		mac: null,
		band: null,
		host: null,
		ifname: null,
		channel: null,
		source: null,
		n: 0,
		readings: [],
		restarts: 0,
		started_at: 0,
		last_ok_at: 0,
		last_ap_sig: null,
		result: null,
		error: null
	};
}

export function start_walk(w, params) {
	if (w.state == 'measuring')
		return { error: 'busy' };
	w.state = 'measuring';
	w.room = params.room;
	w.mac = params.mac;
	w.band = params.band;
	w.host = params.host;
	w.ifname = params.ifname;
	w.channel = params.channel;
	w.source = params.source;
	w.n = params.n;
	w.readings = [];
	w.restarts = 0;
	w.started_at = params.now;
	w.last_ok_at = params.now;
	w.last_ap_sig = null;
	w.result = null;
	w.error = null;
	return { ok: true };
}

export function cancel_walk(w) {
	w.state = 'idle';
	w.room = null;
	w.mac = null;
	w.band = null;
	w.host = null;
	w.ifname = null;
	w.channel = null;
	w.source = null;
	w.n = 0;
	w.readings = [];
	w.result = null;
	w.error = null;
	return { ok: true };
}

function finish_walk(w, now) {
	let sigs = [], rates = [];
	for (let r in w.readings) {
		push(sigs, r.signal);
		if (r.tx_rate != null)
			push(rates, r.tx_rate);
	}
	let med = median(sigs);
	let mn = sigs[0], mx = sigs[0];
	for (let s in sigs) {
		if (s < mn) mn = s;
		if (s > mx) mx = s;
	}
	let rmed = length(rates) ? median(rates) : null;
	let retries_pct = null;
	if (w.source == 'local' && length(w.readings) >= 2) {
		let f = w.readings[0], l = w.readings[length(w.readings) - 1];
		if (f.tx_packets != null && l.tx_packets != null &&
		    f.tx_retries != null && l.tx_retries != null &&
		    l.tx_packets >= f.tx_packets && l.tx_retries >= f.tx_retries) {
			let dp = l.tx_packets - f.tx_packets;
			if (dp >= 50)
				retries_pct = int(((l.tx_retries - f.tx_retries) * 100.0 / dp) * 10 + 0.5) / 10.0;
		}
	}
	w.state = 'done';
	w.result = {
		room: w.room,
		band: w.band,
		host: w.host,
		n: length(w.readings),
		median: med,
		min: mn,
		max: mx,
		rate_median: rmed,
		retries_pct,
		channel: w.channel,
		at: now
	};
	return { done: true, result: w.result };
}

// Advance measurement with one observation at `now`.
// obs: null (not currently found) | { band, host, ifname?, channel?, signal, inactive_ms?, tx_rate?, tx_packets?, tx_retries?, ap_sig? }
export function step_walk(w, obs, now) {
	if (w.state != 'measuring')
		return { state: w.state };

	if (now - w.started_at >= WALK_TOTAL_TIMEOUT_S) {
		w.state = 'error';
		w.error = 'timeout';
		return { error: 'timeout' };
	}

	if (!obs || obs.signal == null) {
		if (now - w.last_ok_at >= WALK_IDLE_TIMEOUT_S) {
			w.state = 'error';
			w.error = 'no_readings';
			return { error: 'no_readings' };
		}
		return { waiting: true };
	}

	// Band or host changed mid-way: restart once, then error: 'moved'
	if (obs.band != w.band || obs.host != w.host) {
		if (w.restarts >= 1) {
			w.state = 'error';
			w.error = 'moved';
			return { error: 'moved' };
		}
		w.restarts++;
		w.readings = [];
		w.band = obs.band;
		w.host = obs.host;
		w.ifname = obs.ifname ?? null;
		w.channel = obs.channel ?? null;
		w.source = obs.source ?? w.source;
		w.last_ok_at = now;
		w.last_ap_sig = null;
		return { restarted: true };
	}

	// Local station must have sent recently (inactive_ms <= 1000)
	if (w.source == 'local') {
		if (obs.inactive_ms == null || obs.inactive_ms > 1000) {
			if (now - w.last_ok_at >= WALK_IDLE_TIMEOUT_S) {
				w.state = 'error';
				w.error = 'no_readings';
				return { error: 'no_readings' };
			}
			return { waiting: true };
		}
	}
	else {
		// AP station: accept only when a fresh report arrives
		// (ap_sig: when it was measured; its age is in whole seconds)
		if (obs.ap_sig != null && (obs.ap_sig < w.started_at || (w.last_ap_sig != null && obs.ap_sig <= w.last_ap_sig + 1))) {
			if (now - w.last_ok_at >= WALK_IDLE_TIMEOUT_S) {
				w.state = 'error';
				w.error = 'no_readings';
				return { error: 'no_readings' };
			}
			return { waiting: true };
		}
		w.last_ap_sig = obs.ap_sig;
	}

	w.last_ok_at = now;
	push(w.readings, {
		t: now,
		signal: obs.signal,
		tx_rate: obs.tx_rate ?? null,
		tx_packets: obs.tx_packets ?? null,
		tx_retries: obs.tx_retries ?? null
	});

	if (length(w.readings) >= w.n)
		return finish_walk(w, now);

	return { accepted: true, got: length(w.readings), n: w.n };
}

export function walk_status(w) {
	let out = {
		v: 1,
		state: w.state,
		n: w.n,
		got: length(w.readings),
		readings: map(w.readings, (r) => [ r.t, r.signal ])
	};
	if (w.room != null) out.room = w.room;
	if (w.mac != null) out.mac = w.mac;
	if (w.band != null) out.band = w.band;
	if (w.host != null) out.host = w.host;
	if (w.result != null) out.result = w.result;
	if (w.error != null) out.error = w.error;
	return out;
}
