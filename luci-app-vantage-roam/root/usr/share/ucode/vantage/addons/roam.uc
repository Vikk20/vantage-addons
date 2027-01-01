// luci-app-vantage-roam: pure core for roam event normalisation, hostapd log
// parsing, pairing code/authorized_keys management, router-side move merging,
// ping-pong detection, 7-day RAM ring, and sync persistence (spec 09-roam.md).
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as v from 'vantage.addons.validate';

export const MAX_EVENTS = 20000;
export const KEEP_DAYS = 7;
export const KEEP_MS = KEEP_DAYS * 86400 * 1000;
export const MOVE_WINDOW_MS = 10000;
export const DEDUP_WINDOW_MS = 2000;
export const AUTH_CARRY_MS = 5000;
export const NUDGE_WINDOW_MS = 15000;
export const PINGPONG_N = 3;
export const PINGPONG_WINDOW_MS = 120000;
export const PINGPONG_CLEAR_MS = 600000;
export const QUEUE_MAX = 2000;
export const INGEST_LINE_MAX = 2048;
export const INGEST_RATE_MAX = 50;
export const AUTH_MAX_BYTES = 262144;
export const SIGNAL_CACHE_MS = 60000;
export const ROAM_INGEST_CMD = '/usr/libexec/vantage-addons/roam-ingest';

const KINDS = [ 'join', 'leave', 'auth', 'btm_req', 'btm_resp' ];
const ALL_KINDS = [ 'join', 'leave', 'auth', 'btm_req', 'btm_resp', 'move', 'pingpong' ];
const BANDS = [ '2g', '5g', '6g' ];
const AUTHS = [ 'ft', 'sae', 'psk', 'open' ];
const SRCS = [ 'ubus', 'log', 'nudge', 'usteer' ];
const BYS = [ 'sta', 'ap' ];

const RE_UNIT = /^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$/;
const RE_IFACE = /^[A-Za-z0-9_.-]{1,15}$/;
const RE_KEY = /^AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+\/]{43}$/;
const BLOB_HEAD = '\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20';

function no_nul(s) {
	return type(s) == 'string' && index(s, "\x00") < 0;
}

export function valid_unit(s) {
	return (no_nul(s) && match(s, RE_UNIT)) ? s : null;
}

export function valid_iface(s) {
	return (no_nul(s) && match(s, RE_IFACE)) ? s : null;
}

export function valid_mac(s) {
	let m = no_nul(s) ? v.mac(s) : null;
	if (!m || m == '00:00:00:00:00:00' || v.mac_multicast(m))
		return null;
	return m;
}

export function valid_key(s) {
	if (!no_nul(s) || !match(s, RE_KEY))
		return null;
	let b = b64dec(s);
	return (type(b) == 'string' && length(b) == 51 && substr(b, 0, 19) == BLOB_HEAD) ? s : null;
}

export function band_of_freq(freq) {
	if (type(freq) != 'int' || freq <= 0)
		return null;
	if (freq >= 5925)
		return '6g';
	if (freq >= 4900)
		return '5g';
	return '2g';
}

export function chan_of_freq(freq) {
	if (type(freq) != 'int' || freq <= 0)
		return null;
	if (freq == 2484)
		return 14;
	if (freq >= 2412 && freq <= 2472)
		return int((freq - 2407) / 5);
	if (freq >= 5000 && freq < 5925)
		return int((freq - 5000) / 5);
	if (freq >= 5955 && freq <= 7115)
		return int((freq - 5950) / 5);
	return null;
}

// ---- pairing codes & authorized_keys --------------------------------------

export function make_ap_code(pubkey, name) {
	let k = valid_key(pubkey), n = valid_unit(name);
	return (k && n) ? sprintf('vantage-roam 1 ssh-ed25519 %s %s', k, n) : null;
}

export function parse_ap_code(code) {
	if (!no_nul(code) || length(code) > 512)
		return null;
	let f = split(trim(code), /\s+/);
	if (length(f) != 5 || f[0] != 'vantage-roam' || f[1] != '1' || f[2] != 'ssh-ed25519')
		return null;
	let k = valid_key(f[3]), n = valid_unit(f[4]);
	return (k && n) ? { key: k, name: n } : null;
}

export function make_router_reply(host_key, addr, port) {
	let k = valid_key(host_key), a = v.host(addr), p = v.int_in(port, 1, 65535);
	return (k && a && p != null) ? sprintf('vantage-roam-router 1 ssh-ed25519 %s %s %d', k, a, p) : null;
}

export function parse_router_reply(code) {
	if (!no_nul(code) || length(code) > 512)
		return null;
	let f = split(trim(code), /\s+/);
	if (length(f) != 6 || f[0] != 'vantage-roam-router' || f[1] != '1' || f[2] != 'ssh-ed25519')
		return null;
	let k = valid_key(f[3]), a = v.host(f[4]), p = v.int_in(f[5], 1, 65535);
	return (k && a && p != null) ? { host_key: k, addr: a, port: p } : null;
}

export function auth_line(pubkey, name) {
	let k = valid_key(pubkey), n = valid_unit(name);
	if (!k || !n)
		return null;
	return sprintf('command="%s %s",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 %s vantage-roam@%s',
		ROAM_INGEST_CMD, n, k, n);
}

export function parse_auth_line(line) {
	if (!no_nul(line))
		return null;
	let m = match(trim(line), /^command="\/usr\/libexec\/vantage-addons\/roam-ingest ([A-Za-z0-9][A-Za-z0-9._-]{0,31})",[^ ]+ ssh-ed25519 (AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+\/]{43})( .*)?$/);
	if (!m)
		return null;
	let n = valid_unit(m[1]), k = valid_key(m[2]);
	return (n && k) ? { name: n, key: k } : null;
}

function split_lines_keep(text) {
	if (text == null || text == '')
		return [];
	let lines = split(text, '\n');
	if (length(lines) && lines[length(lines) - 1] == '')
		pop(lines);
	return lines;
}

export function safe_add_auth_line(text, pubkey, name) {
	let line = auth_line(pubkey, name);
	if (!line)
		return { error: 'invalid' };
	let lines = split_lines_keep(text ?? '');
	for (let l in lines) {
		let p = parse_auth_line(l);
		if (p) {
			if (p.key == pubkey && p.name == name)
				return { ok: true, changed: false, lines, text: length(lines) ? join('\n', lines) + '\n' : '' };
			if (p.key == pubkey || p.name == name)
				return { error: 'duplicate' };
		}
		else if (index(l, pubkey) >= 0) {
			return { error: 'duplicate' };
		}
	}
	push(lines, line);
	let out = join('\n', lines) + '\n';
	if (length(out) > AUTH_MAX_BYTES)
		return { error: 'too_large' };
	return { ok: true, changed: true, lines, text: out };
}

export function safe_remove_auth_line(text, name) {
	let n = valid_unit(name);
	if (!n)
		return { error: 'invalid' };
	let lines = split_lines_keep(text ?? ''), left = [], removed = false;
	for (let l in lines) {
		let p = parse_auth_line(l);
		if (p && p.name == n) {
			removed = true;
			continue;
		}
		push(left, l);
	}
	if (!removed)
		return { error: 'not_found' };
	let out = length(left) ? join('\n', left) + '\n' : '';
	return { ok: true, lines: left, text: out };
}

export function read_authorized_keys(path, read_fn, stat_fn) {
	let rf = read_fn ?? ((p, n) => fs.readfile(p, n));
	let sf = stat_fn ?? ((p) => fs.stat(p));
	let st = sf(path);
	if (!st)
		return '';
	if (st.size > AUTH_MAX_BYTES)
		return null;
	let text = rf(path, AUTH_MAX_BYTES + 1);
	if (text == null || length(text) > AUTH_MAX_BYTES)
		return null;
	return text;
}

export function write_file_safe(path, text, write_fn, chmod_fn, rename_fn, stat_fn) {
	let tmp = path + '.vantage-roam';
	let wf = write_fn ?? ((p, d) => fs.writefile(p, d));
	let cf = chmod_fn ?? ((p, m) => fs.chmod(p, m));
	let rf = rename_fn ?? ((a, b) => fs.rename(a, b));
	let sf = stat_fn ?? ((p) => fs.stat(p));
	if (wf(tmp, text) == null)
		return false;
	cf(tmp, 0600);
	let st = sf(tmp);
	if (!st || st.size != length(text))
		return false;
	return !!rf(tmp, path);
}

// ---- event validation & normalisation -------------------------------------

export function event_id(ev) {
	let u = ev.unit ?? ev.to?.unit ?? ev.from?.unit ?? 'router';
	return sprintf('%s:%d:%s:%s', u, ev.t, ev.mac, ev.kind);
}

export function validate_ingest(raw, forced_unit) {
	if (type(raw) != 'object')
		return null;
	let t = (type(raw.t) == 'int') ? raw.t : (type(raw.t) == 'double' && raw.t == int(raw.t)) ? int(raw.t) : null;
	if (t == null || t <= 0 || t > 9999999999999)
		return null;
	let mac = valid_mac(raw.mac);
	if (!mac)
		return null;
	let kind = v.oneof(raw.kind, KINDS);
	if (!kind)
		return null;
	let unit = forced_unit ? valid_unit(forced_unit) : valid_unit(raw.unit ?? 'router');
	if (!unit)
		return null;

	let ev = { t, unit, mac, kind };

	if (raw.iface != null) {
		let ifn = valid_iface(raw.iface);
		if (!ifn)
			return null;
		ev.iface = ifn;
	}
	if (raw.bssid != null) {
		let b = valid_mac(raw.bssid);
		if (!b)
			return null;
		ev.bssid = b;
	}
	if (raw.ssid != null) {
		if (!no_nul(raw.ssid) || length(raw.ssid) > 64)
			return null;
		let ss = v.display(raw.ssid);
		if (ss)
			ev.ssid = ss;
	}
	if (raw.band != null) {
		let bd = v.oneof(raw.band, BANDS);
		if (!bd)
			return null;
		ev.band = bd;
	}
	if (raw.ch != null) {
		let ch = v.int_in(raw.ch, 1, 255);
		if (ch == null)
			return null;
		ev.ch = ch;
	}
	if (raw.signal != null) {
		let sg = v.int_in(raw.signal, -120, -1);
		if (sg == null)
			return null;
		ev.signal = sg;
	}
	if (raw.auth != null) {
		let au = v.oneof(raw.auth, AUTHS);
		if (!au)
			return null;
		ev.auth = au;
	}
	if (raw.reason != null) {
		let r = v.int_in(raw.reason, 0, 65535);
		if (r == null)
			return null;
		ev.reason = r;
	}
	if (raw.by != null) {
		let by = v.oneof(raw.by, BYS);
		if (!by)
			return null;
		ev.by = by;
	}
	if (raw.btm_status != null) {
		let bs = v.int_in(raw.btm_status, 0, 255);
		if (bs == null)
			return null;
		ev.btm_status = bs;
	}
	if (raw.target != null) {
		let tg = valid_mac(raw.target);
		if (!tg)
			return null;
		ev.target = tg;
	}
	if (raw.cands != null) {
		if (type(raw.cands) != 'array' || length(raw.cands) > 16)
			return null;
		let cs = [];
		for (let c in raw.cands) {
			let cm = valid_mac(c);
			if (!cm)
				return null;
			push(cs, cm);
		}
		ev.cands = cs;
	}
	if (raw.src != null) {
		let sr = v.oneof(raw.src, SRCS);
		if (!sr)
			return null;
		ev.src = sr;
	}
	else {
		ev.src = 'ubus';
	}
	if (raw.late === true)
		ev.late = true;

	ev.id = event_id(ev);
	return ev;
}

// ---- beacon requests (Wi-Fi room test) ------------------------------------

// router -> unit: ask the phone `mac` what it hears on one channel
export function valid_beacon_req(o) {
	let id = v.int_in(o?.id, 1, 0x7fffffff), mac = valid_mac(o?.mac);
	let op = v.int_in(o?.op, 1, 255), ch = v.int_in(o?.ch, 1, 255);
	let ssid = (type(o?.ssid) == 'string' && length(o.ssid) >= 1 && length(o.ssid) <= 32) ? o.ssid : null;
	return (id != null && mac && op != null && ch != null && ssid) ? { id, mac, op, ch, ssid } : null;
}

// unit -> router: one report of that phone
export function valid_beacon_rep(o) {
	let id = v.int_in(o?.id, 1, 0x7fffffff), mac = valid_mac(o?.mac);
	if (id == null || !mac)
		return null;
	if (o.err != null)
		return (o.err == 'unsupported' || o.err == 'failed') ? { id, mac, err: o.err } : null;
	let rcpi = v.int_in(o.rcpi, 0, 255), mode = v.int_in(o.mode ?? 0, 0, 255);
	// a refusal (mode != 0) names no network
	let bssid = valid_mac(o.bssid) ?? '';
	return (rcpi != null && mode != null && (bssid || mode)) ? { id, mac, bssid, rcpi, mode } : null;
}

export function ingest_process_line(line, forced_unit, rl, now_sec) {
	if (type(line) != 'string')
		return { error: 'invalid' };
	let s = replace(line, /[\r\n]+$/, '');
	if (length(s) == 0)
		return { skip: true };
	if (length(s) > INGEST_LINE_MAX)
		return { error: 'too_large' };
	let unit = valid_unit(forced_unit);
	if (!unit)
		return { error: 'invalid' };

	let sec = now_sec ?? time();
	if (rl) {
		if (rl.sec != sec) {
			rl.sec = sec;
			rl.count = 0;
		}
		if (rl.count >= INGEST_RATE_MAX)
			return { error: 'rate_limit' };
		rl.count++;
	}

	let raw = null;
	try { raw = json(s); } catch (e) { raw = null; }
	if (type(raw) != 'object')
		return { error: 'bad_json' };

	if (raw.kind == 'beacon') {
		let rep = valid_beacon_rep(raw);
		return rep ? { ok: true, beacon: rep } : { error: 'invalid' };
	}
	let ev = validate_ingest(raw, unit);
	if (!ev)
		return { error: 'invalid' };
	return { ok: true, event: ev };
}

// ---- hostapd & btm-nudge log parser ---------------------------------------

function extract_reason(rest) {
	let m = match(rest, /[Rr]eason[ =:]+([0-9]{1,5})/);
	if (m)
		return v.int_in(m[1], 0, 65535);
	m = match(rest, /reason_code=([0-9]{1,5})/);
	if (m)
		return v.int_in(m[1], 0, 65535);
	if (index(rest, 'inactivity') >= 0)
		return 4;
	if (index(rest, 'local deauth') >= 0 || index(rest, 'local') >= 0)
		return 3;
	return null;
}

function attach_iface_info(ev, iface_map) {
	if (!ev || !ev.iface || !iface_map)
		return ev;
	let info = iface_map[ev.iface];
	if (!info)
		return ev;
	if (!ev.bssid && info.bssid) ev.bssid = info.bssid;
	if (!ev.ssid && info.ssid) ev.ssid = info.ssid;
	if (!ev.band && info.band) ev.band = info.band;
	if (ev.ch == null && info.ch != null) ev.ch = info.ch;
	return ev;
}

export function parse_hostapd_line(line, t_ms, unit, iface_map) {
	if (!no_nul(line) || length(line) > 2048)
		return null;
	let s = trim(line);
	if (!length(s))
		return null;

	// btm-nudge fallback line: btm-nudge: {"mac":"...","iface":"...","signal":-87,"cands":[...]}
	let bm = match(s, /btm-nudge:\s*(\{.*\})$/);
	if (bm) {
		let o = null;
		try { o = json(bm[1]); } catch (e) { o = null; }
		if (type(o) != 'object')
			return null;
		let mac = valid_mac(o.mac);
		if (!mac)
			return null;
		let iface = o.iface ? valid_iface(replace(o.iface, /^hostapd\./, '')) : null;
		let ev = {
			t: t_ms, unit: unit ?? 'router', mac, kind: 'btm_req',
			src: 'nudge'
		};
		if (iface) ev.iface = iface;
		let sig = v.int_in(o.signal, -120, -1);
		if (sig != null) ev.signal = sig;
		if (type(o.cands) == 'array') {
			let cs = [];
			for (let c in o.cands) {
				let cm = valid_mac(c);
				if (cm && length(cs) < 16)
					push(cs, cm);
			}
			ev.cands = cs;
		}
		attach_iface_info(ev, iface_map);
		ev.id = event_id(ev);
		return ev;
	}

	// strip syslog prefix ending with "hostapd: " if present
	let hi = index(s, 'hostapd: ');
	if (hi >= 0)
		s = substr(s, hi + 9);

	let m = match(s, /^([A-Za-z0-9_.-]{1,15}):\s+(.+)$/);
	if (!m)
		return null;
	let iface = valid_iface(m[1]), rest = m[2];
	if (!iface)
		return null;

	let ev = null;

	// BSS-TM-RESP <mac> ... status_code=<n> ... [target_bssid=<bssid>]
	let btm = match(rest, /^BSS-TM-RESP\s+([0-9A-Fa-f:.-]{12,17})\b(.*)$/);
	if (btm) {
		let mac = valid_mac(btm[1]);
		if (!mac)
			return null;
		let tail = btm[2];
		let sc = match(tail, /\bstatus_code=([0-9]{1,3})/);
		let tb = match(tail, /\btarget_bssid=([0-9A-Fa-f:.-]{12,17})/);
		ev = { t: t_ms, unit: unit ?? 'router', mac, kind: 'btm_resp', iface, src: 'log' };
		if (sc) ev.btm_status = v.int_in(sc[1], 0, 255);
		if (tb) {
			let tg = valid_mac(tb[1]);
			if (tg) ev.target = tg;
		}
		attach_iface_info(ev, iface_map);
		ev.id = event_id(ev);
		return ev;
	}

	// AP-STA-CONNECTED <mac> / AP-STA-DISCONNECTED <mac>
	let conn = match(rest, /^AP-STA-(CONNECTED|DISCONNECTED)\s+([0-9A-Fa-f:.-]{12,17})\b/);
	if (conn) {
		let mac = valid_mac(conn[2]);
		if (!mac)
			return null;
		ev = {
			t: t_ms, unit: unit ?? 'router', mac,
			kind: conn[1] == 'CONNECTED' ? 'join' : 'leave',
			iface, src: 'log'
		};
		attach_iface_info(ev, iface_map);
		ev.id = event_id(ev);
		return ev;
	}

	// STA <mac> IEEE 802.11: ...
	let sta = match(rest, /^STA\s+([0-9A-Fa-f:.-]{12,17})\s+IEEE 802\.11:\s+(.+)$/);
	if (!sta)
		return null;
	let mac = valid_mac(sta[1]), msg = sta[2];
	if (!mac)
		return null;

	if (index(msg, 'authentication OK (FT)') >= 0 || index(msg, 'FT authentication') >= 0) {
		ev = { t: t_ms, unit: unit ?? 'router', mac, kind: 'auth', iface, auth: 'ft', src: 'log' };
	}
	else if (index(msg, 'authenticated') == 0 || index(msg, 'authentication OK') >= 0) {
		let auth = (index(msg, '(FT)') >= 0) ? 'ft' : (index(msg, 'SAE') >= 0) ? 'sae' : null;
		ev = { t: t_ms, unit: unit ?? 'router', mac, kind: 'auth', iface, src: 'log' };
		if (auth) ev.auth = auth;
	}
	else if (index(msg, 'associated') == 0) {
		ev = { t: t_ms, unit: unit ?? 'router', mac, kind: 'join', iface, src: 'log' };
		if (index(msg, '(FT)') >= 0 || index(msg, 'FT') >= 0)
			ev.auth = 'ft';
	}
	else if (index(msg, 'disassociated') == 0 || index(msg, 'deauthenticated') >= 0) {
		ev = { t: t_ms, unit: unit ?? 'router', mac, kind: 'leave', iface, src: 'log' };
		let r = extract_reason(msg);
		if (r != null) ev.reason = r;
		if (index(msg, 'inactivity') >= 0 || index(msg, 'local') >= 0)
			ev.by = 'ap';
		else if (index(msg, 'STA is leaving') >= 0 || index(msg, 'disassociated due to') >= 0 || index(msg, 'deauthenticated due to') >= 0)
			ev.by = (r == 3 || r == 8) ? 'sta' : 'ap';
	}

	if (!ev)
		return null;
	attach_iface_info(ev, iface_map);
	ev.id = event_id(ev);
	return ev;
}

// ---- unit agent normaliser & queue ----------------------------------------

export function agent_create(unit) {
	return {
		unit: valid_unit(unit) ?? 'router',
		recent_auth: {},   // mac -> { auth, t }
		recent_ev: {},     // mac -> { last_kind, by_kind: { kind: ev } }
		seen_types: {},    // ubus/log event type counts
		queue: []          // offline queue on AP
	};
}

// A passer-by can send login frames from any number of made-up addresses:
// what is remembered per address is bounded.
const AGENT_STA_MAX = 512;
const ENGINE_STA_MAX = 2048;

function agent_forget(ag, t) {
	if (length(ag.recent_ev) <= AGENT_STA_MAX && length(ag.recent_auth) <= AGENT_STA_MAX)
		return;
	let old = (x) => x.t == null || t - x.t > AUTH_CARRY_MS + DEDUP_WINDOW_MS;
	for (let m in [ 'recent_ev', 'recent_auth' ]) {
		for (let mac in keys(ag[m]))
			if (old(ag[m][mac]))
				delete ag[m][mac];
		if (length(ag[m]) > AGENT_STA_MAX)
			ag[m] = {};
	}
}

function engine_forget(eng, t) {
	for (let mac in keys(eng.sta)) {
		let x = eng.sta[mac];
		if (!x.attach && !x.pending_leave && !x.pingpong?.active && t - (x.seen ?? 0) > eng.pingpong_clear_ms)
			delete eng.sta[mac];
	}
	// still too many, all of them recent: those that never joined
	if (length(eng.sta) > ENGINE_STA_MAX)
		for (let mac in keys(eng.sta))
			if (!eng.sta[mac].attach && !eng.sta[mac].last_join_ev_id)
				delete eng.sta[mac];
}

function merge_fields(dst, src) {
	for (let k in [ 'iface', 'bssid', 'ssid', 'band', 'ch', 'signal', 'auth', 'reason', 'by', 'btm_status', 'target', 'cands' ]) {
		if (src[k] != null && (dst[k] == null || (k == 'auth' && src[k] == 'ft')))
			dst[k] = src[k];
	}
	if (dst.src == 'ubus' && src.src == 'log' && (src.reason != null || src.auth != null || src.btm_status != null))
		dst.src = src.src;
	return dst;
}

// Normalises one unit-side event, attaches recent FT auth if applicable,
// and deduplicates same (unit, mac, kind) within 2 s keeping richest fields.
// Returns { emit: ev | null, merged: bool }.
export function agent_push(ag, raw) {
	let ev = validate_ingest(raw, ag.unit);
	if (!ev)
		return { emit: null, merged: false };

	ag.seen_types[ev.src + ':' + ev.kind] = (ag.seen_types[ev.src + ':' + ev.kind] ?? 0) + 1;

	if (ev.kind == 'auth' && ev.auth)
		ag.recent_auth[ev.mac] = { auth: ev.auth, t: ev.t };

	if (ev.kind == 'join' && !ev.auth) {
		let ra = ag.recent_auth[ev.mac];
		if (ra && ev.t >= ra.t && ev.t - ra.t <= AUTH_CARRY_MS)
			ev.auth = ra.auth;
	}

	agent_forget(ag, ev.t);
	let rec = ag.recent_ev[ev.mac];
	if (!rec)
		rec = ag.recent_ev[ev.mac] = { last_kind: null, by_kind: {} };
	rec.t = ev.t;

	// Opposite transition clears dedup of the earlier kind so fast real
	// leave -> join or join -> leave is not swallowed
	if (ev.kind == 'join' && rec.last_kind == 'leave')
		delete rec.by_kind.join;
	else if (ev.kind == 'leave' && rec.last_kind == 'join')
		delete rec.by_kind.leave;

	let prev = rec.by_kind[ev.kind];
	if (prev && ev.t >= prev.t && ev.t - prev.t <= DEDUP_WINDOW_MS) {
		let had_auth = prev.auth, had_reason = prev.reason, had_sig = prev.signal, had_bs = prev.btm_status;
		merge_fields(prev, ev);
		rec.last_kind = ev.kind;
		let enriched = (prev.auth != had_auth) || (prev.reason != had_reason) || (prev.signal != had_sig) || (prev.btm_status != had_bs);
		return { emit: enriched ? { ...prev } : null, merged: true };
	}

	rec.by_kind[ev.kind] = ev;
	rec.last_kind = ev.kind;
	return { emit: ev, merged: false };
}

export function agent_queue_push(ag, ev) {
	if (length(ag.queue) >= QUEUE_MAX)
		shift(ag.queue);
	push(ag.queue, ev);
}

export function agent_queue_drain(ag) {
	let out = ag.queue;
	ag.queue = [];
	for (let ev in out)
		ev.late = true;
	return out;
}

// ---- router engine: move merging, ping-pong, ring, summary, lanes ---------

export function day_key(t_ms) {
	let tm = localtime(int(t_ms / 1000));
	return sprintf('%04d-%02d-%02d', tm.year, tm.mon, tm.mday);
}

function empty_day() {
	return {
		moves: 0, joins: 0, leaves: 0, nudges: 0,
		btm_accepted: 0, btm_declined: 0, pingpongs: 0,
		units: {}, macs: {}
	};
}

function day_rec(eng, t_ms) {
	let k = day_key(t_ms);
	return (eng.days[k] ??= empty_day());
}

function unit_day(d, unit) {
	return (d.units[unit] ??= { in: 0, out: 0, nudges: 0 });
}

function mac_day(d, mac) {
	return (d.macs[mac] ??= { moves: 0, pingpongs: 0, pairs: {} });
}

export function engine_create(opts) {
	return {
		max_events: opts?.max_events ?? MAX_EVENTS,
		keep_days: opts?.keep_days ?? KEEP_DAYS,
		keep_ms: (opts?.keep_days ?? KEEP_DAYS) * 86400 * 1000,
		pingpong_n: opts?.pingpong_n ?? PINGPONG_N,
		pingpong_window_ms: opts?.pingpong_window_ms ?? PINGPONG_WINDOW_MS,
		pingpong_clear_ms: opts?.pingpong_clear_ms ?? PINGPONG_CLEAR_MS,
		events: [],
		by_id: {},
		sta: {},
		days: {},
		agents: {},
		types_seen: {},
		dirty: false
	};
}

function remove_event_by_id(eng, id) {
	if (!id || !eng.by_id[id])
		return null;
	delete eng.by_id[id];
	for (let i = length(eng.events) - 1; i >= 0; i--) {
		if (eng.events[i].id == id) {
			let removed = eng.events[i];
			splice(eng.events, i, 1);
			return removed;
		}
	}
	return null;
}

function find_event_by_id(eng, id) {
	if (!id || !eng.by_id[id])
		return null;
	for (let i = length(eng.events) - 1; i >= 0; i--) {
		if (eng.events[i].id == id)
			return eng.events[i];
	}
	return null;
}

function add_ring_event(eng, ev) {
	ev.id ??= event_id(ev);
	if (eng.by_id[ev.id])
		return false;
	eng.by_id[ev.id] = true;
	// keep ascending order by t (usually appended at end)
	let n = length(eng.events);
	if (n == 0 || eng.events[n - 1].t <= ev.t) {
		push(eng.events, ev);
	}
	else {
		let pos = n;
		while (pos > 0 && eng.events[pos - 1].t > ev.t)
			pos--;
		splice(eng.events, pos, 0, ev);
	}
	eng.dirty = true;
	return true;
}

export function engine_prune(eng, now_ms) {
	let cutoff = now_ms - eng.keep_ms;
	let drop = 0;
	let n = length(eng.events);
	while (drop < n && eng.events[drop].t < cutoff) {
		delete eng.by_id[eng.events[drop].id];
		drop++;
	}
	if (drop > 0) {
		splice(eng.events, 0, drop);
		eng.dirty = true;
	}
	while (length(eng.events) > eng.max_events) {
		let rm = shift(eng.events);
		delete eng.by_id[rm.id];
		eng.dirty = true;
	}
	// prune stale day buckets older than keep_days + 1
	let old_day = day_key(cutoff - 86400 * 1000);
	for (let k in keys(eng.days))
		if (k < old_day)
			delete eng.days[k];

	// clear expired ping-pong flags after 10 min without a move
	for (let mac, s in eng.sta) {
		if (s.pingpong?.active && (now_ms - s.pingpong.last_move >= eng.pingpong_clear_ms))
			s.pingpong.active = false;
		if (s.pending_leave && (now_ms - s.pending_leave.left_at > MOVE_WINDOW_MS))
			s.pending_leave = null;
	}
}

function record_pair_signals(md, move_ev) {
	let ua = move_ev.from?.unit, ub = move_ev.to?.unit;
	if (!ua || !ub)
		return;
	let pair_key = (ua <= ub) ? (ua + '\t' + ub) : (ub + '\t' + ua);
	let p = md.pairs[pair_key] ??= { a: (ua <= ub) ? ua : ub, b: (ua <= ub) ? ub : ua, count: 0, sig_a_sum: 0, sig_a_n: 0, sig_b_sum: 0, sig_b_n: 0 };
	p.count++;
	if (move_ev.from?.signal != null) {
		if (ua == p.a) { p.sig_a_sum += move_ev.from.signal; p.sig_a_n++; }
		else { p.sig_b_sum += move_ev.from.signal; p.sig_b_n++; }
	}
	if (move_ev.to?.signal != null) {
		if (ub == p.a) { p.sig_a_sum += move_ev.to.signal; p.sig_a_n++; }
		else { p.sig_b_sum += move_ev.to.signal; p.sig_b_n++; }
	}
}

function check_pingpong(eng, s, mac, move_ev) {
	let t = move_ev.t;
	// Expire active ping-pong if 10 min passed before this move
	if (s.pingpong?.active && (t - s.pingpong.last_move >= eng.pingpong_clear_ms))
		s.pingpong.active = false;

	s.moves_win ??= [];
	push(s.moves_win, {
		t,
		u1: move_ev.from?.unit,
		u2: move_ev.to?.unit,
		after_nudge: !!move_ev.after_nudge
	});
	// Keep only moves within pingpong_window_ms (120 s)
	let win = [];
	for (let m in s.moves_win)
		if (t - m.t <= eng.pingpong_window_ms)
			push(win, m);
	s.moves_win = win;

	if (length(win) < eng.pingpong_n)
		return;

	let uset = {}, nudged = false;
	for (let m in win) {
		if (m.u1) uset[m.u1] = true;
		if (m.u2) uset[m.u2] = true;
		if (m.after_nudge) nudged = true;
	}
	let units = sort(keys(uset));

	if (!s.pingpong?.active) {
		let since = win[0].t;
		s.pingpong = {
			active: true,
			since,
			last_move: t,
			moves: length(win),
			units,
			after_nudge: nudged
		};
		let pp_ev = {
			t, unit: move_ev.to?.unit ?? 'router', mac, kind: 'pingpong',
			units, moves: length(win), since,
			...(nudged ? { after_nudge: true } : {}),
			src: move_ev.src ?? 'ubus'
		};
		pp_ev.id = event_id(pp_ev);
		if (add_ring_event(eng, pp_ev)) {
			let d = day_rec(eng, t);
			d.pingpongs++;
			mac_day(d, mac).pingpongs++;
		}
	}
	else {
		for (let u in s.pingpong.units ?? [])
			uset[u] = true;
		s.pingpong.units = sort(keys(uset));
		s.pingpong.last_move = t;
		s.pingpong.moves++;
		if (nudged) s.pingpong.after_nudge = true;
	}
}

function same_attachment(a, ev) {
	if (!a)
		return false;
	if (a.unit != ev.unit)
		return false;
	if (a.band && ev.band && a.band != ev.band)
		return false;
	if (a.bssid && ev.bssid && a.bssid != ev.bssid)
		return false;
	if (!a.band && !ev.band && !a.bssid && !ev.bssid && a.iface && ev.iface && a.iface != ev.iface)
		return false;
	return true;
}

function abs_diff(a, b) {
	return (a >= b) ? (a - b) : (b - a);
}

export function engine_ingest(eng, raw, now_ms) {
	let ev = validate_ingest(raw, null);
	if (!ev)
		return null;

	let t_now = now_ms ?? ev.t;
	let ag = (eng.agents[ev.unit] ??= { state: 'streaming', last_event: 0, events: 0, seen_types: {} });
	if (ev.t > ag.last_event)
		ag.last_event = ev.t;
	ag.events++;
	let tk = ev.src + ':' + ev.kind;
	ag.seen_types[tk] = (ag.seen_types[tk] ?? 0) + 1;
	eng.types_seen[tk] = (eng.types_seen[tk] ?? 0) + 1;

	if (!eng.sta[ev.mac] && length(eng.sta) >= ENGINE_STA_MAX)
		engine_forget(eng, t_now);
	let s = (eng.sta[ev.mac] ??= {});
	s.seen = ev.t;

	if (ev.kind == 'auth') {
		if (ev.auth)
			s.recent_auth = { unit: ev.unit, auth: ev.auth, t: ev.t };
		// Attach FT auth to a recent join/move on the same unit within 2 s
		if (ev.auth && s.last_join_ev_id) {
			let jev = find_event_by_id(eng, s.last_join_ev_id);
			if (jev && (jev.to?.unit ?? jev.unit) == ev.unit && abs_diff(ev.t, jev.t) <= DEDUP_WINDOW_MS) {
				if (!jev.auth || ev.auth == 'ft') {
					jev.auth = ev.auth;
					eng.dirty = true;
				}
			}
		}
		return null;
	}

	if (ev.kind == 'btm_req') {
		if (add_ring_event(eng, ev)) {
			let d = day_rec(eng, ev.t);
			d.nudges++;
			unit_day(d, ev.unit).nudges++;
		}
		s.last_nudge = { t: ev.t, unit: ev.unit, iface: ev.iface, signal: ev.signal, cands: ev.cands, ev_id: ev.id, counted_resp: false };
		return ev;
	}

	if (ev.kind == 'btm_resp') {
		if (s.last_nudge && ev.t >= s.last_nudge.t && ev.t - s.last_nudge.t <= NUDGE_WINDOW_MS) {
			let req_ev = find_event_by_id(eng, s.last_nudge.ev_id);
			if (req_ev) {
				if (ev.btm_status != null) req_ev.btm_status = ev.btm_status;
				if (ev.target) req_ev.target = ev.target;
				eng.dirty = true;
			}
			if (!s.last_nudge.counted_resp && ev.btm_status != null) {
				s.last_nudge.counted_resp = true;
				let d = day_rec(eng, s.last_nudge.t);
				if (ev.btm_status == 0) d.btm_accepted++;
				else d.btm_declined++;
			}
			s.last_nudge.btm_status = ev.btm_status;
			s.last_nudge.target = ev.target;
			if (s.last_move && s.last_move.after_nudge && ev.t - s.last_nudge.t <= NUDGE_WINDOW_MS) {
				let mev = find_event_by_id(eng, s.last_move.ev_id);
				if (mev && ev.btm_status != null) {
					mev.btm_status = ev.btm_status;
					eng.dirty = true;
				}
			}
			return req_ev ?? ev;
		}
		add_ring_event(eng, ev);
		if (ev.btm_status != null) {
			let d = day_rec(eng, ev.t);
			if (ev.btm_status == 0) d.btm_accepted++;
			else d.btm_declined++;
		}
		return ev;
	}

	if (ev.kind == 'join') {
		if (!ev.auth && s.recent_auth && s.recent_auth.unit == ev.unit && ev.t >= s.recent_auth.t && ev.t - s.recent_auth.t <= AUTH_CARRY_MS)
			ev.auth = s.recent_auth.auth;

		// Dedup duplicate join on the same radio within 2 s
		if (same_attachment(s.attach, ev) && ev.t >= s.attach.joined_at && ev.t - s.attach.joined_at <= DEDUP_WINDOW_MS) {
			if (ev.signal != null && s.attach.signal_first == null) s.attach.signal_first = ev.signal;
			if (ev.auth && (!s.attach.auth || ev.auth == 'ft')) s.attach.auth = ev.auth;
			let jev = find_event_by_id(eng, s.last_join_ev_id);
			if (jev) {
				if (jev.kind == 'move') {
					if (ev.signal != null && jev.to.signal == null) jev.to.signal = ev.signal;
					if (ev.ch != null && jev.to.ch == null) jev.to.ch = ev.ch;
					if (ev.ssid && !jev.to.ssid) jev.to.ssid = ev.ssid;
					if (ev.bssid && !jev.to.bssid) jev.to.bssid = ev.bssid;
				}
				else {
					merge_fields(jev, ev);
				}
				if (ev.auth && (!jev.auth || ev.auth == 'ft')) jev.auth = ev.auth;
				eng.dirty = true;
			}
			return null;
		}

		// Case A: pending leave within 10 s before join -> merge into one move
		let pl = s.pending_leave;
		if (pl && ev.t >= pl.left_at && (ev.t - pl.left_at <= MOVE_WINDOW_MS) && !same_attachment(pl, ev)) {
			let old_leave = remove_event_by_id(eng, pl.ev_id);
			if (old_leave) {
				let od = day_rec(eng, old_leave.t);
				if (od.leaves > 0) od.leaves--;
				let oud = unit_day(od, pl.unit);
				if (oud.out > 0) oud.out--;
			}
			let nudged = !!(s.last_nudge && ev.t >= s.last_nudge.t && ev.t - s.last_nudge.t <= NUDGE_WINDOW_MS);
			let move_ev = {
				t: ev.t,
				unit: ev.unit,
				mac: ev.mac,
				kind: 'move',
				from: {
					unit: pl.unit, iface: pl.iface, bssid: pl.bssid,
					ssid: pl.ssid, band: pl.band, ch: pl.ch, signal: pl.signal
				},
				to: {
					unit: ev.unit, iface: ev.iface, bssid: ev.bssid,
					ssid: ev.ssid, band: ev.band, ch: ev.ch, signal: ev.signal
				},
				auth: ev.auth,
				gap_ms: ev.t - pl.left_at,
				...(nudged ? { after_nudge: true, ...(s.last_nudge.btm_status != null ? { btm_status: s.last_nudge.btm_status } : {}) } : {}),
				src: ev.src
			};
			move_ev.id = event_id(move_ev);
			if (add_ring_event(eng, move_ev)) {
				let d = day_rec(eng, move_ev.t);
				d.moves++;
				unit_day(d, pl.unit).out++;
				unit_day(d, ev.unit).in++;
				let md = mac_day(d, ev.mac);
				md.moves++;
				record_pair_signals(md, move_ev);
				check_pingpong(eng, s, ev.mac, move_ev);
			}
			s.pending_leave = null;
			s.attach = {
				unit: ev.unit, iface: ev.iface, bssid: ev.bssid, ssid: ev.ssid,
				band: ev.band, ch: ev.ch, signal_first: ev.signal, signal_last: ev.signal,
				auth: ev.auth, joined_at: ev.t
			};
			s.last_join_ev_id = move_ev.id;
			s.last_move = { t: move_ev.t, ev_id: move_ev.id, from_unit: pl.unit, from_iface: pl.iface, after_nudge: nudged };
			engine_prune(eng, t_now);
			return move_ev;
		}

		// Case B: currently attached to another unit/band (FT / no leave yet) -> move
		if (s.attach && !same_attachment(s.attach, ev)) {
			let a = s.attach;
			let nudged = !!(s.last_nudge && ev.t >= s.last_nudge.t && ev.t - s.last_nudge.t <= NUDGE_WINDOW_MS);
			let move_ev = {
				t: ev.t,
				unit: ev.unit,
				mac: ev.mac,
				kind: 'move',
				from: {
					unit: a.unit, iface: a.iface, bssid: a.bssid,
					ssid: a.ssid, band: a.band, ch: a.ch, signal: a.signal_last
				},
				to: {
					unit: ev.unit, iface: ev.iface, bssid: ev.bssid,
					ssid: ev.ssid, band: ev.band, ch: ev.ch, signal: ev.signal
				},
				auth: ev.auth,
				gap_ms: null,
				...(nudged ? { after_nudge: true, ...(s.last_nudge.btm_status != null ? { btm_status: s.last_nudge.btm_status } : {}) } : {}),
				src: ev.src
			};
			move_ev.id = event_id(move_ev);
			if (add_ring_event(eng, move_ev)) {
				let d = day_rec(eng, move_ev.t);
				d.moves++;
				unit_day(d, a.unit).out++;
				unit_day(d, ev.unit).in++;
				let md = mac_day(d, ev.mac);
				md.moves++;
				record_pair_signals(md, move_ev);
				check_pingpong(eng, s, ev.mac, move_ev);
			}
			s.pending_leave = null;
			s.last_move = { t: move_ev.t, ev_id: move_ev.id, from_unit: a.unit, from_iface: a.iface, after_nudge: nudged };
			s.attach = {
				unit: ev.unit, iface: ev.iface, bssid: ev.bssid, ssid: ev.ssid,
				band: ev.band, ch: ev.ch, signal_first: ev.signal, signal_last: ev.signal,
				auth: ev.auth, joined_at: ev.t
			};
			s.last_join_ev_id = move_ev.id;
			engine_prune(eng, t_now);
			return move_ev;
		}

		// Plain join
		s.pending_leave = null;
		s.attach = {
			unit: ev.unit, iface: ev.iface, bssid: ev.bssid, ssid: ev.ssid,
			band: ev.band, ch: ev.ch, signal_first: ev.signal, signal_last: ev.signal,
			auth: ev.auth, joined_at: ev.t
		};
		if (add_ring_event(eng, ev)) {
			let d = day_rec(eng, ev.t);
			d.joins++;
			unit_day(d, ev.unit).in++;
		}
		s.last_join_ev_id = ev.id;
		engine_prune(eng, t_now);
		return ev;
	}

	if (ev.kind == 'leave') {
		// Dedup duplicate leave on same unit/iface within 2 s
		if (s.pending_leave && s.pending_leave.unit == ev.unit && s.pending_leave.iface == ev.iface &&
		    ev.t >= s.pending_leave.left_at && ev.t - s.pending_leave.left_at <= DEDUP_WINDOW_MS) {
			let lev = find_event_by_id(eng, s.pending_leave.ev_id);
			if (lev) {
				merge_fields(lev, ev);
				eng.dirty = true;
			}
			if (ev.signal != null && s.pending_leave.signal == null) s.pending_leave.signal = ev.signal;
			if (ev.reason != null && s.pending_leave.reason == null) s.pending_leave.reason = ev.reason;
			return null;
		}

		// Late leave for a move already created in Case B (within 10 s after move).
		// After a change of radio on one unit, a leave of the new radio is real.
		if (s.last_move && s.last_move.from_unit == ev.unit &&
		    (!ev.iface || !s.last_move.from_iface || ev.iface == s.last_move.from_iface) && ev.t >= s.last_move.t && ev.t - s.last_move.t <= MOVE_WINDOW_MS) {
			let mev = find_event_by_id(eng, s.last_move.ev_id);
			if (mev) {
				if (mev.gap_ms == null)
					mev.gap_ms = 0;
				if (ev.signal != null && mev.from.signal == null)
					mev.from.signal = ev.signal;
				eng.dirty = true;
			}
			s.last_move = null;
			return null;
		}

		// hostapd drops what it still holds of a device 5 to 30 s after the
		// device went: with the device on another radio, or its departure from
		// this one known already, that is no second departure
		let other = s.attach && (s.attach.unit != ev.unit ||
			(ev.iface && s.attach.iface && ev.iface != s.attach.iface));
		let known = !s.attach && s.last_leave && s.last_leave.unit == ev.unit &&
			(!ev.iface || !s.last_leave.iface || ev.iface == s.last_leave.iface);
		if (other || known)
			return null;

		let a = (s.attach && s.attach.unit == ev.unit) ? s.attach : null;
		let leave_ev = {
			t: ev.t, unit: ev.unit, mac: ev.mac, kind: 'leave',
			iface: ev.iface ?? a?.iface,
			bssid: ev.bssid ?? a?.bssid,
			ssid: ev.ssid ?? a?.ssid,
			band: ev.band ?? a?.band,
			ch: ev.ch ?? a?.ch,
			signal: ev.signal ?? a?.signal_last,
			...(ev.reason != null ? { reason: ev.reason } : {}),
			...(ev.by ? { by: ev.by } : {}),
			src: ev.src
		};
		leave_ev.id = event_id(leave_ev);
		if (add_ring_event(eng, leave_ev)) {
			let d = day_rec(eng, leave_ev.t);
			d.leaves++;
			unit_day(d, ev.unit).out++;
		}
		s.pending_leave = {
			unit: leave_ev.unit, iface: leave_ev.iface, bssid: leave_ev.bssid,
			ssid: leave_ev.ssid, band: leave_ev.band, ch: leave_ev.ch,
			signal: leave_ev.signal, left_at: leave_ev.t,
			reason: leave_ev.reason, by: leave_ev.by, ev_id: leave_ev.id
		};
		// kept past the 10 s of pending_leave: the cleanup comes later
		s.last_leave = { unit: leave_ev.unit, iface: leave_ev.iface };
		if (a && (!ev.band || !a.band || ev.band == a.band))
			s.attach = null;
		engine_prune(eng, t_now);
		return leave_ev;
	}

	return null;
}

// a device found connected at the daemon's start: it joined before, so this is
// where it is, not an event
export function engine_seed(eng, ev) {
	let s = (eng.sta[ev.mac] ??= {});
	if (s.attach)
		return false;
	s.seen = ev.t;
	s.attach = {
		unit: ev.unit, iface: ev.iface, bssid: ev.bssid, ssid: ev.ssid,
		band: ev.band, ch: ev.ch, signal_first: ev.signal, signal_last: ev.signal,
		auth: null, joined_at: ev.t
	};
	return true;
}

// ---- sync blob serialisation & restore ------------------------------------

export function export_blob(eng, now_ms) {
	engine_prune(eng, now_ms);
	return {
		v: 1,
		at: int(now_ms / 1000),
		events: eng.events,
		days: eng.days
	};
}

function recompute_days_from_events(eng) {
	let days = {};
	for (let ev in eng.events) {
		let k = day_key(ev.t);
		let d = (days[k] ??= empty_day());
		if (ev.kind == 'move') {
			d.moves++;
			if (ev.from?.unit) unit_day(d, ev.from.unit).out++;
			if (ev.to?.unit) unit_day(d, ev.to.unit).in++;
			let md = mac_day(d, ev.mac);
			md.moves++;
			record_pair_signals(md, ev);
		}
		else if (ev.kind == 'join') {
			d.joins++;
			unit_day(d, ev.unit).in++;
		}
		else if (ev.kind == 'leave') {
			d.leaves++;
			unit_day(d, ev.unit).out++;
		}
		else if (ev.kind == 'btm_req') {
			d.nudges++;
			unit_day(d, ev.unit).nudges++;
			if (ev.btm_status != null) {
				if (ev.btm_status == 0) d.btm_accepted++;
				else d.btm_declined++;
			}
		}
		else if (ev.kind == 'btm_resp' && ev.btm_status != null) {
			if (ev.btm_status == 0) d.btm_accepted++;
			else d.btm_declined++;
		}
		else if (ev.kind == 'pingpong') {
			d.pingpongs++;
			mac_day(d, ev.mac).pingpongs++;
		}
	}
	return days;
}

export function restore_blob(eng, raw, now_ms) {
	if (type(raw) != 'object')
		return 0;
	let data = (raw.v == 1 && raw.blob == 'roam-log' && type(raw.data) == 'object') ? raw.data : raw;
	if (type(data.events) != 'array')
		return 0;
	let cutoff = now_ms - eng.keep_ms, added = 0;
	for (let ev in data.events) {
		if (type(ev) != 'object' || type(ev.t) != 'int' || ev.t < cutoff)
			continue;
		let mac = valid_mac(ev.mac), kind = v.oneof(ev.kind, ALL_KINDS);
		if (!mac || !kind)
			continue;
		let id = (type(ev.id) == 'string' && length(ev.id) <= 96) ? ev.id : event_id(ev);
		if (eng.by_id[id])
			continue;
		let copy = { ...ev, mac, kind, id };
		if (add_ring_event(eng, copy))
			added++;
	}
	engine_prune(eng, now_ms);
	// Recompute days from the deduplicated merged ring, preserving any older
	// day counters (above what remained in the ring) using max.
	let comp = recompute_days_from_events(eng);
	if (type(data.days) == 'object') {
		for (let k, od in data.days) {
			if (type(od) != 'object' || length(k) != 10)
				continue;
			if (!comp[k])
				comp[k] = od;
		}
	}
	eng.days = comp;
	eng.dirty = false;
	return added;
}

// ---- query builders (summary, events, device lanes, tile) -----------------

export function pingpong_list(eng, now_ms, name_fn) {
	engine_prune(eng, now_ms);
	let out = [];
	for (let mac, s in eng.sta) {
		if (!s.pingpong?.active)
			continue;
		let nm = name_fn ? name_fn(mac) : null;
		push(out, {
			mac,
			name: nm ? nm[0] : mac,
			src: nm ? nm[1] : null,
			units: s.pingpong.units ?? [],
			moves: s.pingpong.moves ?? 0,
			since: s.pingpong.since,
			after_nudge: !!s.pingpong.after_nudge
		});
	}
	return sort(out, (a, b) => (b.moves - a.moves) || (b.since - a.since));
}

export function build_summary(eng, period, now_ms, name_fn) {
	engine_prune(eng, now_ms);
	let p = v.oneof(period ?? 'today', [ '1h', 'today', '7d' ]) ?? 'today';
	let pp = pingpong_list(eng, now_ms, name_fn);

	let moves = 0, joins = 0, leaves = 0, nudges = 0, btm_accepted = 0, btm_declined = 0;
	let units_map = {}, macs_map = {};

	if (p == '1h') {
		let since = now_ms - 3600 * 1000;
		for (let ev in eng.events) {
			if (ev.t < since)
				continue;
			if (ev.kind == 'move') {
				moves++;
				if (ev.from?.unit) (units_map[ev.from.unit] ??= { in: 0, out: 0, nudges: 0 }).out++;
				if (ev.to?.unit) (units_map[ev.to.unit] ??= { in: 0, out: 0, nudges: 0 }).in++;
				let md = (macs_map[ev.mac] ??= { moves: 0, pairs: {} });
				md.moves++;
				record_pair_signals(md, ev);
			}
			else if (ev.kind == 'join') {
				joins++;
				(units_map[ev.unit] ??= { in: 0, out: 0, nudges: 0 }).in++;
			}
			else if (ev.kind == 'leave') {
				leaves++;
				(units_map[ev.unit] ??= { in: 0, out: 0, nudges: 0 }).out++;
			}
			else if (ev.kind == 'btm_req') {
				nudges++;
				(units_map[ev.unit] ??= { in: 0, out: 0, nudges: 0 }).nudges++;
				if (ev.btm_status == 0) btm_accepted++;
				else if (ev.btm_status != null) btm_declined++;
			}
		}
	}
	else {
		let today = day_key(now_ms);
		let keys_want = (p == 'today') ? [ today ] : sort(keys(eng.days));
		for (let dk in keys_want) {
			let d = eng.days[dk];
			if (!d)
				continue;
			moves += d.moves ?? 0;
			joins += d.joins ?? 0;
			leaves += d.leaves ?? 0;
			nudges += d.nudges ?? 0;
			btm_accepted += d.btm_accepted ?? 0;
			btm_declined += d.btm_declined ?? 0;
			for (let u, ud in d.units ?? {}) {
				let tu = (units_map[u] ??= { in: 0, out: 0, nudges: 0 });
				tu.in += ud.in ?? 0;
				tu.out += ud.out ?? 0;
				tu.nudges += ud.nudges ?? 0;
			}
			for (let m, md in d.macs ?? {}) {
				let tm = (macs_map[m] ??= { moves: 0, pairs: {} });
				tm.moves += md.moves ?? 0;
				for (let pk, pr in md.pairs ?? {}) {
					let tp = (tm.pairs[pk] ??= { a: pr.a, b: pr.b, count: 0, sig_a_sum: 0, sig_a_n: 0, sig_b_sum: 0, sig_b_n: 0 });
					tp.count += pr.count ?? 0;
					tp.sig_a_sum += pr.sig_a_sum ?? 0;
					tp.sig_a_n += pr.sig_a_n ?? 0;
					tp.sig_b_sum += pr.sig_b_sum ?? 0;
					tp.sig_b_n += pr.sig_b_n ?? 0;
				}
			}
		}
	}

	let units = [];
	for (let u in sort(keys(units_map)))
		push(units, { unit: u, ...units_map[u] });

	let top_movers = [];
	for (let mac, md in macs_map) {
		if (!(md.moves > 0))
			continue;
		let best_pair = null;
		for (let pk, pr in md.pairs)
			if (!best_pair || pr.count > best_pair.count)
				best_pair = pr;
		let nm = name_fn ? name_fn(mac) : null;
		let row = {
			mac,
			name: nm ? nm[0] : mac,
			src: nm ? nm[1] : null,
			moves: md.moves,
			unit_a: best_pair?.a ?? null,
			unit_b: best_pair?.b ?? null,
			equal_signal: false,
			sig_a: null,
			sig_b: null
		};
		if (best_pair && best_pair.sig_a_n > 0 && best_pair.sig_b_n > 0) {
			let sa = int(best_pair.sig_a_sum / best_pair.sig_a_n);
			let sb = int(best_pair.sig_b_sum / best_pair.sig_b_n);
			row.sig_a = sa;
			row.sig_b = sb;
			if (abs_diff(sa, sb) <= 3)
				row.equal_signal = true;
		}
		push(top_movers, row);
	}
	top_movers = slice(sort(top_movers, (a, b) => (b.moves - a.moves) || ((a.mac < b.mac) ? -1 : 1)), 0, 20);

	return {
		v: 1, at: int(now_ms / 1000), period: p,
		moves, joins, leaves, nudges, btm_accepted, btm_declined,
		pingpong_now: length(pp),
		units, top_movers, pingpong: pp
	};
}

export function query_events(eng, q, now_ms, name_fn) {
	engine_prune(eng, now_ms);
	let mac = q?.mac ? valid_mac(q.mac) : null;
	if (q?.mac && !mac)
		return { error: 'invalid' };
	let unit = q?.unit ? valid_unit(q.unit) : null;
	if (q?.unit && !unit)
		return { error: 'invalid' };
	let kind = q?.kind ? v.oneof(q.kind, ALL_KINDS) : null;
	if (q?.kind && !kind)
		return { error: 'invalid' };
	let limit = (q?.limit != null && q.limit != 0) ? v.int_in(q.limit, 1, 500) : 100;
	if (limit == null)
		return { error: 'invalid' };
	let since = (q?.since != null && q.since > 0) ? int(q.since) : null;
	let before = (q?.before != null && q.before > 0) ? int(q.before) : null;
	if (since != null && since < 10000000000) since *= 1000;
	if (before != null && before < 10000000000) before *= 1000;
	let pp_only = q?.pingpong_only === true || q?.pingpong_only === 1 || q?.pingpong_only === '1';

	let pp_macs = {};
	if (pp_only) {
		for (let m, s in eng.sta)
			if (s.pingpong?.active)
				pp_macs[m] = true;
	}

	let matches = [];
	for (let i = length(eng.events) - 1; i >= 0; i--) {
		let ev = eng.events[i];
		if (since != null && ev.t < since)
			break;
		if (before != null && ev.t >= before)
			continue;
		if (mac && ev.mac != mac)
			continue;
		if (kind && ev.kind != kind)
			continue;
		if (unit && ev.unit != unit && ev.from?.unit != unit && ev.to?.unit != unit)
			continue;
		if (pp_only && !pp_macs[ev.mac] && ev.kind != 'pingpong')
			continue;
		push(matches, ev);
	}

	let total = length(matches);
	let page = slice(matches, 0, limit);
	let rows = [];
	for (let ev in page) {
		let nm = name_fn ? name_fn(ev.mac) : null;
		push(rows, {
			...ev,
			name: nm ? nm[0] : ev.mac,
			name_src: nm ? nm[1] : null
		});
	}
	return {
		v: 1, at: int(now_ms / 1000),
		events: rows, total,
		has_more: total > length(rows)
	};
}

function lane_id(unit, band) {
	return unit + ' · ' + (band ?? '?');
}

export function build_device(eng, mac_raw, now_ms) {
	let mac = valid_mac(mac_raw);
	if (!mac)
		return { error: 'invalid' };
	engine_prune(eng, now_ms);

	let from_ms = now_ms - 86400 * 1000;
	let to_ms = now_ms;
	let dev_events = [];
	for (let ev in eng.events)
		if (ev.mac == mac)
			push(dev_events, ev);

	// Reconstruct 24 h presence spans, move connectors, and nudge markers
	let lanes_map = {}, lanes_order = [];
	let connectors = [], nudges = [];
	let open = null;

	function ensure_lane(unit, band) {
		let id = lane_id(unit, band);
		if (!lanes_map[id]) {
			lanes_map[id] = { id, unit, band: band ?? null, spans: [] };
			push(lanes_order, id);
		}
		return lanes_map[id];
	}

	// Determine initial state at from_ms from events before from_ms
	for (let ev in dev_events) {
		if (ev.t >= from_ms)
			break;
		if (ev.kind == 'join')
			open = { unit: ev.unit, band: ev.band, ch: ev.ch, signal: ev.signal, from: from_ms };
		else if (ev.kind == 'move' && ev.to?.unit)
			open = { unit: ev.to.unit, band: ev.to.band, ch: ev.to.ch, signal: ev.to.signal, from: from_ms };
		else if (ev.kind == 'leave')
			open = null;
	}

	for (let ev in dev_events) {
		if (ev.t < from_ms)
			continue;
		if (ev.kind == 'join') {
			if (open) {
				let ln = ensure_lane(open.unit, open.band);
				push(ln.spans, { from: open.from, to: ev.t, ch: open.ch, signal: open.signal });
			}
			open = { unit: ev.unit, band: ev.band, ch: ev.ch, signal: ev.signal, from: ev.t };
		}
		else if (ev.kind == 'leave') {
			if (open) {
				let ln = ensure_lane(open.unit, open.band);
				push(ln.spans, { from: open.from, to: ev.t, ch: open.ch, signal: open.signal });
				open = null;
			}
		}
		else if (ev.kind == 'move') {
			let fu = ev.from?.unit, fb = ev.from?.band;
			let tu = ev.to?.unit ?? ev.unit, tb = ev.to?.band;
			if (open) {
				let ln = ensure_lane(open.unit, open.band);
				push(ln.spans, { from: open.from, to: ev.t, ch: open.ch, signal: open.signal });
			}
			else if (fu) {
				ensure_lane(fu, fb);
			}
			ensure_lane(tu, tb);
			push(connectors, {
				t: ev.t,
				from_lane: fu ? lane_id(fu, fb) : null,
				to_lane: lane_id(tu, tb),
				auth: ev.auth ?? null,
				gap_ms: ev.gap_ms,
				after_nudge: !!ev.after_nudge,
				btm_status: ev.btm_status ?? null
			});
			open = { unit: tu, band: tb, ch: ev.to?.ch, signal: ev.to?.signal, from: ev.t };
		}
		else if (ev.kind == 'btm_req') {
			let lid = open ? lane_id(open.unit, open.band) : lane_id(ev.unit, ev.band);
			ensure_lane(open ? open.unit : ev.unit, open ? open.band : ev.band);
			push(nudges, {
				t: ev.t,
				lane: lid,
				signal: ev.signal ?? null,
				btm_status: ev.btm_status ?? null,
				cands: ev.cands ?? []
			});
		}
	}

	if (open) {
		let ln = ensure_lane(open.unit, open.band);
		push(ln.spans, { from: open.from, to: to_ms, ch: open.ch, signal: open.signal });
	}

	let lanes = [];
	for (let id in lanes_order)
		push(lanes, lanes_map[id]);

	let last20 = [];
	for (let i = length(dev_events) - 1; i >= 0 && length(last20) < 20; i--)
		push(last20, dev_events[i]);

	let s = eng.sta[mac];
	let pp = (s?.pingpong?.active) ? {
		active: true,
		units: s.pingpong.units,
		moves: s.pingpong.moves,
		since: s.pingpong.since,
		after_nudge: !!s.pingpong.after_nudge
	} : null;

	return {
		v: 1, at: int(now_ms / 1000), mac,
		window_ms: 86400 * 1000, from_ms, to_ms,
		pingpong: pp,
		lanes, connectors, nudges,
		events: last20
	};
}

export function build_tile(eng, now_ms, name_fn, role) {
	// an access point streams its events to the router, which counts them
	if (role == 'ap')
		return { v: 1, title: 'Roaming', icon: 'wifi', every: 15, page: 'admin/insights/roaming',
			state: 'ok', note: 'Counted on the router', items: [] };
	engine_prune(eng, now_ms);
	let d = eng.days[day_key(now_ms)] ?? empty_day();
	let pp = pingpong_list(eng, now_ms, name_fn);
	let items = [
		{ label: 'Moves today', value: d.moves ?? 0 },
		{ label: 'Nudges today', value: d.nudges ?? 0 }
	];
	let rows = [];
	for (let p in slice(pp, 0, 8)) {
		let units_str = join(' \u21c4 ', slice(p.units ?? [], 0, 2));
		push(rows, [ p.name, sprintf('%s \u00b7 %d moves', units_str || '?', p.moves) ]);
	}
	if (length(rows) > 0)
		push(items, { label: 'Ping-pong', rows, total: length(pp) });

	return {
		v: 1,
		title: 'Roaming',
		icon: 'wifi',
		every: 15,
		page: 'admin/insights/roaming',
		state: length(pp) > 0 ? 'warn' : 'ok',
		note: length(pp) > 0 ? sprintf('%d %s ping-ponging', length(pp), length(pp) == 1 ? 'device' : 'devices') : 'Steady',
		items
	};
}
