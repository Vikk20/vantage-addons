// luci-app-vantage-perf: performance monitor daemon core (vantage-perfd).
// Reads /proc, /sys and procd service list; assigns each process to a
// service group; keeps 1 h (60 x 1 min) and 24 h (288 x 5 min) rings;
// tracks peak moments, low-memory warning and restarts; publishes
// luci.vantage.perf, vantage.tile.perf (when enabled) and vantage.perfd
// (internal clean_stop).
//
// Starts nothing itself. Writes only to /var/run/vantage-perf/ and
// /var/run/vantage-sync/out/.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as ring from 'vantage.addons.ring';
import * as budget from 'vantage.addons.budget';
import * as v from 'vantage.addons.validate';

export const PATHS = {
	proc: '/proc',
	sys_thermal: '/sys/class/thermal',
	sys_hwmon: '/sys/class/hwmon',
	pstore: '/sys/fs/pstore',
	mounts: '/proc/mounts',
	run: '/var/run/vantage-perf',
	sync_run: '/var/run/vantage-sync'
};

const CONFIG = 'vantage_addons';
const PAGE_SIZE = 4096;
const USER_HZ = 100;
const SVC_REFRESH_S = 300;
const SYNC_PUSH_S = 1800;
const MAX_PROGS = 20;
const MAX_BOOTS_KEEP = 50;
const MAX_BOOTS_RET = 20;
// a boot time that moves by more than this: the clock was set, not drifting
const BOOT_STEP_S = 5;

export const DEFAULT_GROUPS = [
	{ id: 'wifi', label: 'Wi-Fi' },
	{ id: 'dns', label: 'Addresses and names' },
	{ id: 'netctl', label: 'Network control' },
	{ id: 'vpn', label: 'VPN and remote access' },
	{ id: 'web', label: 'Web interface' },
	{ id: 'vantage', label: 'Vantage add-ons' },
	{ id: 'system', label: 'Router system' },
	{ id: 'other', label: 'Other services' },
	{ id: 'kernel', label: 'Packet work' },
	{ id: 'short', label: 'Short-lived programs' }
];

const BUILTIN_SVC = {
	wpad: 'wifi', hostapd: 'wifi',
	dnsmasq: 'dns', odhcpd: 'dns', umdns: 'dns',
	network: 'netctl', firewall: 'netctl', pbr: 'netctl', sqm: 'netctl', linkpool: 'netctl',
	tailscale: 'vpn', openvpn: 'vpn',
	uhttpd: 'web', rpcd: 'web',
	ubus: 'system', log: 'system', sysntpd: 'system', dropbear: 'system', cron: 'system', urngd: 'system'
};

const BUILTIN_SVC_PREFIX = [
	[ 'wireguard', 'vpn' ],
	[ 'vantage-', 'vantage' ]
];

const BUILTIN_COMM = {
	hostapd: 'wifi', wpa_supplicant: 'wifi',
	dnsmasq: 'dns', odhcpd: 'dns', udhcpc: 'dns', odhcp6c: 'dns',
	netifd: 'netctl', pppd: 'netctl', nft: 'netctl', fw4: 'netctl',
	tailscaled: 'vpn',
	uhttpd: 'web', rpcd: 'web',
	procd: 'system', ubusd: 'system', logd: 'system', logread: 'system', crond: 'system', ntpd: 'system', dropbear: 'system'
};

function round1(x) {
	return int(x * 10 + 0.5) / 10.0;
}

function round2(x) {
	return int(x * 100 + 0.5) / 100.0;
}

function clamp(x, lo, hi) {
	return (x < lo) ? lo : (x > hi) ? hi : x;
}

function clean_name(s) {
	return v.display(s) ?? 'unknown';
}

function is_digits(s) {
	if (type(s) != 'string' || !length(s))
		return false;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (c < 48 || c > 57)
			return false;
	}
	return ord(s, 0) != 48;
}

// ---- /proc and /sys parsers (pure) ----------------------------------------

function cpu_fields(parts) {
	let vals = [], total = 0;
	for (let i = 1; i < length(parts) && length(vals) < 8; i++) {
		if (!length(parts[i]))
			continue;
		let n = int(parts[i]);
		push(vals, n);
		total += n;
	}
	if (length(vals) < 4)
		return null;
	let idle = vals[3] ?? 0, iowait = vals[4] ?? 0, irq = vals[5] ?? 0, softirq = vals[6] ?? 0;
	let busy = total - idle - iowait;
	return { total, busy: (busy > 0) ? busy : 0, irq: irq + softirq };
}

export function parse_stat(text) {
	if (type(text) != 'string')
		return null;
	let cpu = null, cores = [], btime = null;
	for (let line in split(text, '\n')) {
		if (substr(line, 0, 4) == 'cpu ') {
			cpu = cpu_fields(split(line, ' '));
		}
		else if (substr(line, 0, 3) == 'cpu') {
			let sp = index(line, ' ');
			if (sp > 3) {
				let idx = substr(line, 3, sp - 3);
				if (idx == '' + int(idx)) {
					let f = cpu_fields(split(line, ' '));
					if (f)
						cores[int(idx)] = f;
				}
			}
		}
		else if (substr(line, 0, 6) == 'btime ') {
			btime = int(trim(substr(line, 6)));
		}
	}
	return cpu ? { cpu, cores, btime } : null;
}

export function parse_loadavg(text) {
	if (type(text) != 'string')
		return [ 0, 0, 0 ];
	let f = split(trim(text), ' ');
	return [
		round2(+(f[0] ?? 0)),
		round2(+(f[1] ?? 0)),
		round2(+(f[2] ?? 0))
	];
}

export function parse_uptime(text) {
	if (type(text) != 'string')
		return 0;
	let f = split(trim(text), ' ');
	return +(f[0] ?? 0);
}

export function parse_meminfo(text) {
	if (type(text) != 'string')
		return null;
	let m = {};
	for (let line in split(text, '\n')) {
		let c = index(line, ':');
		if (c <= 0)
			continue;
		let k = substr(line, 0, c);
		let rest = trim(substr(line, c + 1));
		let sp = index(rest, ' ');
		let kb = int(sp > 0 ? substr(rest, 0, sp) : rest);
		m[k] = kb * 1024;
	}
	if (!m.MemTotal)
		return null;
	let total = m.MemTotal;
	let free = m.MemFree ?? 0;
	let buffers = m.Buffers ?? 0;
	let cached = m.Cached ?? 0;
	let shmem = m.Shmem ?? 0;
	let avail = m.MemAvailable ?? (free + buffers + ((cached > shmem) ? (cached - shmem) : 0));
	if (avail > total)
		avail = total;
	let used = (total > avail) ? (total - avail) : 0;
	return {
		total,
		used,
		avail,
		free,
		cache: cached,
		buffers,
		shmem,
		slab: m.Slab ?? 0,
		kernel_known: (m.Slab ?? 0) + (m.KernelStack ?? 0) + (m.PageTables ?? 0),
		swap_total: m.SwapTotal ?? 0,
		swap_free: m.SwapFree ?? 0
	};
}

export function parse_proc_stat(pid, text) {
	if (type(text) != 'string')
		return null;
	let l = index(text, '('), r = rindex(text, ')');
	if (l < 0 || r <= l)
		return null;
	let comm = substr(text, l + 1, r - l - 1);
	let f = split(trim(substr(text, r + 2)), ' ');
	if (length(f) < 20)
		return null;
	return {
		pid: int(pid),
		comm,
		ppid: int(f[1]),
		ticks: int(f[11]) + int(f[12]),
		starttime: int(f[19])
	};
}

export function parse_smaps_pss(text) {
	if (type(text) != 'string')
		return null;
	let i = index(text, 'Pss:');
	if (i < 0)
		return null;
	let line = trim(split(substr(text, i + 4, 32), '\n')[0]);
	let sp = index(line, ' ');
	return int(sp > 0 ? substr(line, 0, sp) : line) * 1024;
}

export function parse_statm_rss(text, page_size) {
	if (type(text) != 'string')
		return 0;
	let f = split(trim(text), ' ');
	return int(f[1] ?? 0) * (page_size ?? PAGE_SIZE);
}

export function has_pstore(pstore_ok, mounts_text) {
	if (!pstore_ok)
		return false;
	if (type(mounts_text) != 'string')
		return true;
	for (let line in split(mounts_text, '\n')) {
		let f = split(line, ' ');
		if (f[1] == '/sys/fs/pstore' && f[2] == 'pstore')
			return true;
	}
	return false;
}

// ---- group classification -------------------------------------------------

function match_pat(pat, val) {
	if (type(pat) != 'string' || !length(pat))
		return false;
	if (substr(pat, -1) == '*')
		return substr(val, 0, length(pat) - 1) == substr(pat, 0, -1);
	return pat == val;
}

function match_kthread(comm) {
	if (substr(comm, 0, 4) == 'mt76' || substr(comm, 0, 8) == 'napi/phy')
		return 'wifi';
	if (substr(comm, 0, 9) == 'wg-crypt-')
		return 'vpn';
	return 'kernel';
}

function svc_group(svc, custom) {
	for (let g in custom)
		for (let p in g.services)
			if (match_pat(p, svc))
				return g.id;
	if (BUILTIN_SVC[svc])
		return BUILTIN_SVC[svc];
	for (let pair in BUILTIN_SVC_PREFIX)
		if (substr(svc, 0, length(pair[0])) == pair[0])
			return pair[1];
	return 'other';
}

function comm_group(comm, custom) {
	for (let g in custom)
		for (let p in g.comms)
			if (match_pat(p, comm))
				return g.id;
	if (BUILTIN_COMM[comm])
		return BUILTIN_COMM[comm];
	if (substr(comm, 0, 8) == 'vantage-')
		return 'vantage';
	return null;
}

export function classify_proc(pid, procs, pid_svc, custom) {
	let p = procs[pid];
	if (!p)
		return { group: 'other', prog: 'unknown' };

	if (p.pid == 2 || p.ppid == 2)
		return { group: match_kthread(p.comm), prog: clean_name(p.comm) };

	// Rule 2: procd service of this process or nearest ancestor (pid > 2)
	let cur = pid, depth = 0, seen = {};
	while (cur != null && cur > 2 && !seen[cur] && depth++ < 32) {
		seen[cur] = true;
		let svc = pid_svc['' + cur];
		if (svc)
			return { group: svc_group(svc, custom), prog: clean_name(svc) };
		cur = procs[cur]?.ppid;
	}

	// Rule 3 & 4: comm of process, or inherit nearest ancestor (pid > 2)
	cur = pid;
	depth = 0;
	seen = {};
	while (cur != null && cur > 2 && !seen[cur] && depth++ < 32) {
		seen[cur] = true;
		let cp = procs[cur];
		if (!cp)
			break;
		let g = comm_group(cp.comm, custom);
		if (g)
			return { group: g, prog: clean_name(p.comm) };
		cur = cp.ppid;
	}

	// Rule 5: other named by comm
	return { group: 'other', prog: clean_name(p.comm) };
}

// ---- rings, buckets, peak moments, gaps -----------------------------------

function perf_fold(b, s) {
	b ??= { n: 0, cpu_s: 0, cpu_m: 0, g: {}, mu: 0, ma: 0, l1: 0, ts: 0, tn: 0, c: [] };
	b.n++;
	b.cpu_s += s.cpu;
	if (s.cpu > b.cpu_m)
		b.cpu_m = s.cpu;
	for (let id, g in s.groups) {
		let e = b.g[id];
		if (!e) {
			e = [ 0, 0, 0 ];
			b.g[id] = e;
		}
		e[0] += g.cpu;
		if (g.cpu > e[1])
			e[1] = g.cpu;
		e[2] += g.mem;
	}
	b.mu += s.mem_used;
	b.ma += s.mem_avail;
	b.l1 += s.load1;
	if (s.temp != null) {
		b.ts += s.temp;
		b.tn++;
	}
	for (let k = 0; k < length(s.cores); k++)
		b.c[k] = (b.c[k] ?? 0) + s.cores[k];
	return b;
}

function format_bucket(b) {
	if (!b)
		return null;
	if (b.total)
		return b;
	let n = b.n || 1, groups = {};
	for (let id, e in b.g)
		groups[id] = [ round1(e[0] / n), round1(e[1]), int(e[2] / n) ];
	let cores = [];
	for (let v in b.c)
		push(cores, round1(v / n));
	return {
		t: b.t,
		n,
		total: [ round1(b.cpu_s / n), round1(b.cpu_m) ],
		groups,
		mem_used: int(b.mu / n),
		mem_avail: int(b.ma / n),
		load1: round2(b.l1 / n),
		temp: b.tn ? round1(b.ts / b.tn) : null,
		cores
	};
}

export function pick_busiest(buckets, min_gap) {
	let cands = [];
	for (let b in buckets) {
		if (!b || !b.total)
			continue;
		let best_g = 'other', best_v = -1;
		for (let id, vals in b.groups ?? {}) {
			if (vals[1] > best_v) {
				best_v = vals[1];
				best_g = id;
			}
		}
		push(cands, { t: b.t, cpu: b.total[1], group: best_g, group_cpu: (best_v >= 0) ? best_v : 0 });
	}
	sort(cands, (a, b) => (b.cpu - a.cpu) || (b.t - a.t));
	let out = [];
	for (let c in cands) {
		let ok = true;
		for (let p in out)
			if ((c.t >= p.t ? c.t - p.t : p.t - c.t) < min_gap)
				ok = false;
		if (ok) {
			push(out, c);
			if (length(out) >= 3)
				break;
		}
	}
	return out;
}

export function find_gaps(buckets, step, boots) {
	let gaps = [], prev_t = null;
	for (let b in buckets) {
		if (b != null) {
			if (prev_t != null && b.t - prev_t > step) {
				let g = { from: prev_t, to: b.t };
				for (let bt in boots) {
					if (bt.at >= prev_t && bt.at < b.t + step) {
						g.boot = bt;
						break;
					}
				}
				push(gaps, g);
			}
			prev_t = b.t;
		}
	}
	return gaps;
}

function newest_t(r) {
	let t = null;
	for (let b in r?.b ?? [])
		if (b != null && (t == null || b.t > t))
			t = b.t;
	return t;
}

// ---- core engine ----------------------------------------------------------

function group_catalog(custom) {
	let list = [], seen = {};
	for (let g in DEFAULT_GROUPS) {
		list[length(list)] = { id: g.id, label: null };
		seen[g.id] = length(list) - 1;
	}
	for (let g in custom) {
		if (seen[g.id] != null) {
			if (g.label)
				list[seen[g.id]].label = g.label;
		}
		else {
			push(list, { id: g.id, label: g.label ?? g.id });
			seen[g.id] = length(list) - 1;
		}
	}
	return list;
}

export function create(cfg, io) {
	cfg ??= {};
	let custom = cfg.groups ?? [];
	return {
		cfg: {
			idle_every: cfg.idle_every ?? 30,
			view_every: cfg.view_every ?? 10,
			smaps_every: cfg.smaps_every ?? 60,
			low_mem_pct: cfg.low_mem_pct ?? 10,
			low_mem_min_mb: cfg.low_mem_min_mb ?? 48,
			tile: cfg.tile ?? true,
			groups: custom
		},
		catalog: group_catalog(custom),
		io: io ?? {},
		r1: ring.create(60, 60),
		r24: ring.create(300, 288),
		boots: [],
		boot_at: null,
		clean_stop_at: null,
		clean_stop_boot: null,
		boot_id: null,
		boots_changed: false,
		pre_boot_last_t: null,
		prev_stat: null,
		prev_procs: null,
		prev_uptime_ticks: 0,
		pss_cache: {},
		last_pss_at: null,
		pid_svc: {},
		last_svc_at: null,
		low_streak: 0,
		warn_active: false,
		above_since: null,
		last_now: null,
		last_progs: {},
		last_at: null,
		last_sync_push: null,
		pstore: false
	};
}

function update_low_mem(eng, t, mem, groups) {
	let pct_bytes = int(mem.total * eng.cfg.low_mem_pct / 100);
	let min_bytes = eng.cfg.low_mem_min_mb * 1024 * 1024;
	let thresh = (pct_bytes > min_bytes) ? pct_bytes : min_bytes;
	let clear_thresh = thresh + int(thresh / 10);

	if (!eng.warn_active) {
		if (mem.avail < thresh) {
			eng.low_streak++;
			if (eng.low_streak >= 2) {
				eng.warn_active = true;
				eng.above_since = null;
			}
		}
		else {
			eng.low_streak = 0;
		}
	}
	else {
		if (mem.avail > clear_thresh) {
			eng.above_since ??= t;
			if (t - eng.above_since >= 300) {
				eng.warn_active = false;
				eng.low_streak = 0;
				eng.above_since = null;
			}
		}
		else {
			eng.above_since = null;
		}
	}

	if (!eng.warn_active)
		return null;

	let top_g = 'other', top_m = -1;
	for (let g in groups) {
		if (g.mem > top_m) {
			top_m = g.mem;
			top_g = g.id;
		}
	}
	return { kind: 'low_mem', avail: mem.avail, group: top_g, group_mem: top_m > 0 ? top_m : 0 };
}

function map_service_list(svc_reply) {
	let out = {};
	for (let sname, s in svc_reply ?? {}) {
		for (let iname, inst in s?.instances ?? {}) {
			if (type(inst?.pid) == 'int')
				out['' + inst.pid] = sname;
		}
	}
	return out;
}

// clean_from: the boot id the clean stop was made in, when known; a stop
// made in another boot counts even if it looks later than this boot (the
// clock of a boot without a real-time clock lags until NTP sets it)
function classify_boot(bat, prev_boot_at, prev_last_t, clean_stop, clean_from, boot_id) {
	let gap_s = (prev_last_t != null && bat > prev_last_t) ? (bat - prev_last_t) : 0;
	let kind = 'unknown';
	let other_boot = (clean_from != null && boot_id != null && clean_from != boot_id);
	if (clean_from != null && boot_id != null && clean_from == boot_id)
		clean_stop = null;
	if (clean_stop != null && (clean_stop <= bat || other_boot) && (prev_boot_at == null || clean_stop > prev_boot_at)) {
		kind = 'clean';
		// down from the stop on, not from an older last sample; a boot
		// clock behind the stop: not known until NTP sets it
		if (bat <= clean_stop)
			gap_s = 0;
		else if (prev_last_t == null || clean_stop > prev_last_t)
			gap_s = bat - clean_stop;
	}
	else if (prev_last_t != null) {
		kind = 'unclean';
	}
	return { at: bat, gap_s, kind };
}

function record_boot(eng, prev_last_t, clean_stop) {
	let bat = eng.boot_at;
	if (bat == null)
		return;
	let idx = -1;
	for (let i = 0; i < length(eng.boots); i++) {
		let b = eng.boots[i];
		if ((b.at >= bat ? b.at - bat : bat - b.at) <= 120) {
			idx = i;
			break;
		}
	}
	let prev_boot = null;
	for (let i = 0; i < length(eng.boots); i++) {
		if (i != idx) {
			prev_boot = eng.boots[i].at;
			break;
		}
	}
	let info = classify_boot(bat, prev_boot, prev_last_t, clean_stop, eng.clean_stop_boot, eng.boot_id);
	if (idx >= 0) {
		if (info.gap_s > 0)
			eng.boots[idx].gap_s = info.gap_s;
		if (info.kind != 'unknown')
			eng.boots[idx].kind = info.kind;
		return;
	}
	unshift(eng.boots, info);
	if (length(eng.boots) > MAX_BOOTS_KEEP)
		eng.boots = slice(eng.boots, 0, MAX_BOOTS_KEEP);
}

function absdiff(a, b) {
	return (a >= b) ? a - b : b - a;
}

export function sample(eng, snap) {
	let t = snap.at;
	let stat = snap.stat;
	let mem = snap.mem;
	if (!stat || !mem)
		return null;

	if (eng.boot_at == null)
		eng.boot_at = stat.btime ?? int(t - (snap.uptime ?? 0));
	else if (stat.btime != null && absdiff(stat.btime, eng.boot_at) > BOOT_STEP_S) {
		// the clock was set (NTP after a boot without a real-time clock):
		// the boot happened at the corrected time; reclassify it
		let old = eng.boot_at;
		eng.boot_at = stat.btime;
		for (let b in eng.boots)
			if (absdiff(b.at, old) <= 120) {
				b.at = stat.btime;
				break;
			}
		record_boot(eng, eng.pre_boot_last_t, eng.clean_stop_at);
		eng.boots_changed = true;
	}

	if (snap.pstore != null)
		eng.pstore = !!snap.pstore;

	let uptime_ticks = int((snap.uptime ?? 0) * USER_HZ);
	let procs = snap.procs ?? {};

	// Refresh procd service map every 5 min or when a non-kernel pid is unknown
	let need_svc = (eng.last_svc_at == null || t - eng.last_svc_at >= SVC_REFRESH_S);
	if (!need_svc && length(keys(eng.pid_svc))) {
		for (let pid, p in procs) {
			if (p.pid > 2 && p.ppid != 2 && eng.pid_svc['' + pid] == null && (!eng.prev_procs || !eng.prev_procs[pid])) {
				need_svc = true;
				break;
			}
		}
	}
	if (need_svc && eng.io.service_list) {
		let sl = eng.io.service_list();
		if (type(sl) == 'object') {
			eng.pid_svc = map_service_list(sl);
			eng.last_svc_at = t;
		}
	}
	else if (snap.pid_svc) {
		eng.pid_svc = snap.pid_svc;
		eng.last_svc_at = t;
	}

	// PSS pass every smaps_every s (plus fallback for unseen non-kernel pids)
	let do_pss = (eng.last_pss_at == null || t - eng.last_pss_at >= eng.cfg.smaps_every);
	let next_pss = {};
	for (let pid, p in procs) {
		if (p.pid == 2 || p.ppid == 2) {
			next_pss[pid] = 0;
			continue;
		}
		let cached = eng.pss_cache[pid];
		let valid = (cached != null && eng.prev_procs?.[pid]?.starttime == p.starttime);
		if (do_pss || !valid) {
			let m = (p.pss != null) ? p.pss : (eng.io.read_pss ? eng.io.read_pss(pid) : null);
			if (m == null)
				m = (p.statm_rss != null) ? p.statm_rss : (eng.io.read_statm ? eng.io.read_statm(pid) : 0);
			next_pss[pid] = m ?? 0;
		}
		else {
			next_pss[pid] = cached;
		}
	}
	eng.pss_cache = next_pss;
	if (do_pss)
		eng.last_pss_at = t;

	// First snapshot sets baseline only (unless prev_stat provided)
	if (!eng.prev_stat) {
		eng.prev_stat = stat;
		eng.prev_procs = procs;
		eng.prev_uptime_ticks = uptime_ticks;
		return null;
	}

	let d_total = stat.cpu.total - eng.prev_stat.cpu.total;
	if (d_total <= 0) {
		eng.prev_stat = stat;
		eng.prev_procs = procs;
		eng.prev_uptime_ticks = uptime_ticks;
		return null;
	}
	let d_busy = stat.cpu.busy - eng.prev_stat.cpu.busy;
	if (d_busy < 0)
		d_busy = 0;
	let d_irq = stat.cpu.irq - eng.prev_stat.cpu.irq;
	if (d_irq < 0)
		d_irq = 0;

	let cores = [];
	for (let k = 0; k < length(stat.cores); k++) {
		let cur_c = stat.cores[k], prv_c = eng.prev_stat.cores[k];
		if (!cur_c || !prv_c || cur_c.total <= prv_c.total)
			push(cores, 0);
		else
			push(cores, clamp(round1(100.0 * (cur_c.busy - prv_c.busy) / (cur_c.total - prv_c.total)), 0, 100));
	}

	// Accumulate CPU ticks and PSS per group & per program
	let g_ticks = {}, g_mem = {}, progs = {};
	for (let g in eng.catalog) {
		g_ticks[g.id] = 0;
		g_mem[g.id] = 0;
		progs[g.id] = {};
	}

	let sum_pid_ticks = 0;
	for (let pid, p in procs) {
		let prv = eng.prev_procs[pid];
		let dt = 0;
		if (prv && prv.starttime == p.starttime) {
			dt = p.ticks - prv.ticks;
			if (dt < 0)
				dt = 0;
		}
		else if (p.starttime > eng.prev_uptime_ticks) {
			dt = p.ticks;
		}

		let cl = classify_proc(pid, procs, eng.pid_svc, eng.cfg.groups);
		let gid = (g_ticks[cl.group] != null) ? cl.group : 'other';
		let mem_b = next_pss[pid] ?? 0;

		g_ticks[gid] += dt;
		g_mem[gid] += mem_b;
		sum_pid_ticks += dt;

		let pg = progs[gid][cl.prog];
		if (!pg) {
			pg = { name: cl.prog, procs: 0, ticks: 0, mem: 0 };
			progs[gid][cl.prog] = pg;
		}
		pg.procs++;
		pg.ticks += dt;
		pg.mem += mem_b;
	}

	g_ticks.kernel += d_irq;
	let short_ticks = d_busy - sum_pid_ticks - d_irq;
	if (short_ticks < 0)
		short_ticks = 0;
	g_ticks.short += short_ticks;

	let total_cpu = clamp(round1(100.0 * d_busy / d_total), 0, 100);
	let groups = [], ring_groups = {}, svc_mem_sum = 0;
	for (let g in eng.catalog) {
		let cpu_pct = clamp(round1(100.0 * g_ticks[g.id] / d_total), 0, 100);
		let m = g_mem[g.id];
		svc_mem_sum += m;
		let item = { id: g.id, cpu: cpu_pct, mem: m };
		if (g.label != null)
			item.label = g.label;
		push(groups, item);
		ring_groups[g.id] = { cpu: cpu_pct, mem: m };
	}

	// Build sorted programs lists (top 20)
	let out_progs = {};
	for (let gid, map in progs) {
		let arr = [];
		for (let pname, pg in map)
			push(arr, { name: pname, procs: pg.procs, cpu: clamp(round1(100.0 * pg.ticks / d_total), 0, 100), mem: pg.mem });
		sort(arr, (a, b) => (b.cpu - a.cpu) || (b.mem - a.mem) || (a.name < b.name ? -1 : 1));
		out_progs[gid] = { programs: slice(arr, 0, MAX_PROGS), total: length(arr) };
	}
	eng.last_progs = out_progs;

	// Kernel memory: slab + stacks + page tables + unaccounted rest
	let reclaimable = ((mem.cache > mem.shmem) ? (mem.cache - mem.shmem) : 0) + mem.buffers;
	let rest = mem.total - mem.free - reclaimable - mem.shmem - svc_mem_sum - mem.kernel_known;
	let kernel_mem = mem.kernel_known + ((rest > 0) ? rest : 0);

	let mem_out = {
		total: mem.total,
		used: mem.used,
		avail: mem.avail,
		free: mem.free,
		cache: mem.cache,
		buffers: mem.buffers,
		shmem: mem.shmem,
		slab: mem.slab,
		kernel: kernel_mem
	};
	if (mem.swap_total > 0) {
		mem_out.swap_total = mem.swap_total;
		mem_out.swap_free = mem.swap_free;
	}

	let load = snap.load ?? [ 0, 0, 0 ];
	let warn = update_low_mem(eng, t, mem, groups);

	let now_obj = {
		v: 1,
		at: t,
		cpu: total_cpu,
		cores,
		load,
		mem: mem_out,
		groups
	};
	if (snap.temp != null)
		now_obj.temp = snap.temp;
	if (warn)
		now_obj.warn = warn;

	let rsample = {
		cpu: total_cpu,
		groups: ring_groups,
		mem_used: mem.used,
		mem_avail: mem.avail,
		load1: load[0],
		temp: snap.temp,
		cores
	};
	ring.add(eng.r1, t, rsample, perf_fold);
	ring.add(eng.r24, t, rsample, perf_fold);

	eng.prev_stat = stat;
	eng.prev_procs = procs;
	eng.prev_uptime_ticks = uptime_ticks;
	eng.last_now = now_obj;
	eng.last_at = t;

	return now_obj;
}

// ---- boots, sync inbox/outbox, clean_stop ---------------------------------

export function export_boots(eng, clean_stop) {
	let o = { v: 1, boots: slice(eng.boots, 0, MAX_BOOTS_KEEP) };
	if (clean_stop != null) {
		o.clean_stop = clean_stop;
		if (eng.boot_id != null)
			o.clean_boot_id = eng.boot_id;
	}
	return o;
}

export function merge_inbox(eng, blob, raw, now_ts) {
	if (type(raw) != 'object')
		return false;
	let data = (raw.v == 1 && exists(raw, 'data')) ? raw.data : raw;
	if (type(data) != 'object')
		return false;

	if (blob == 'perf-24h') {
		let r = ring.load(data);
		if (!r)
			return false;
		let last_t = newest_t(r);
		if (last_t != null)
			eng.pre_boot_last_t = last_t;
		ring.merge_older(eng.r24, r, now_ts);
		if (eng.boot_at != null)
			record_boot(eng, eng.pre_boot_last_t, eng.clean_stop_at);
		return true;
	}

	if (blob == 'perf-boots') {
		let list = (type(data.boots) == 'array') ? data.boots : [];
		let merged = [];
		for (let b in list)
			if (type(b) == 'object' && type(b.at) == 'int')
				push(merged, { at: b.at, gap_s: int(b.gap_s ?? 0), kind: v.oneof(b.kind, [ 'clean', 'unclean', 'unknown' ]) ?? 'unknown' });
		sort(merged, (a, b) => b.at - a.at);
		eng.boots = slice(merged, 0, MAX_BOOTS_KEEP);
		if (type(data.clean_stop) == 'int') {
			eng.clean_stop_at = data.clean_stop;
			eng.clean_stop_boot = (type(data.clean_boot_id) == 'string') ? data.clean_boot_id : null;
		}
		record_boot(eng, eng.pre_boot_last_t, eng.clean_stop_at);
		return true;
	}

	return false;
}

// ---- API answers ----------------------------------------------------------

export function get_status(eng, every_ms, sync_st, cost) {
	return {
		v: 1,
		every_ms: every_ms ?? (eng.cfg.view_every * 1000),
		pstore: eng.pstore,
		cores: eng.last_now ? length(eng.last_now.cores) : (eng.prev_stat ? length(eng.prev_stat.cores) : 0),
		mem_total: eng.last_now ? eng.last_now.mem.total : 0,
		sync: sync_st ?? {},
		cost: cost ?? { cpu_pct: null, rss_kb: 0 }
	};
}

export function get_now(eng) {
	return eng.last_now ?? { error: 'unavailable' };
}

export function get_history(eng, range, now_ts) {
	if (range != '1h' && range != '24h')
		return { error: 'invalid' };
	let r = (range == '1h') ? eng.r1 : eng.r24;
	let step = r.step;
	let raw = ring.series(r, now_ts ?? eng.last_at ?? 0);
	let buckets = [];
	for (let b in raw)
		push(buckets, format_bucket(b));
	return {
		v: 1,
		range,
		step,
		buckets,
		busiest: pick_busiest(buckets, (range == '1h') ? 300 : 1800),
		gaps: find_gaps(buckets, step, eng.boots)
	};
}

export function get_programs(eng, group) {
	let ok = false;
	for (let g in eng.catalog)
		if (g.id == group)
			ok = true;
	if (!ok)
		return { error: 'invalid' };
	let p = eng.last_progs[group] ?? { programs: [], total: 0 };
	return { v: 1, at: eng.last_at ?? 0, programs: p.programs, total: p.total };
}

export function get_boots(eng) {
	return { v: 1, boots: slice(eng.boots, 0, MAX_BOOTS_RET) };
}

export function get_tile(eng) {
	let n = eng.last_now;
	if (!n)
		return { v: 1, title: 'Performance', icon: 'cpu', state: 'off', every: 30, page: 'admin/insights/performance', note: 'Starting up', items: [] };

	let sorted = slice(n.groups);
	sort(sorted, (a, b) => (b.cpu - a.cpu) || (b.mem - a.mem));

	let labels = {};
	for (let g in DEFAULT_GROUPS)
		labels[g.id] = g.label;
	for (let g in eng.cfg.groups)
		if (g.label)
			labels[g.id] = g.label;

	let busiest = labels[sorted[0]?.id] ?? sorted[0]?.id ?? 'Other services';
	let rows = [];
	for (let i = 0; i < length(sorted) && length(rows) < 5; i++) {
		let g = sorted[i];
		if (g.cpu <= 0 && length(rows) >= 3)
			continue;
		push(rows, [ labels[g.id] ?? g.id, sprintf('%.1f %%', g.cpu) ]);
	}

	return {
		v: 1,
		title: 'Performance',
		icon: 'cpu',
		every: 30,
		page: 'admin/insights/performance',
		state: n.warn ? 'warn' : 'ok',
		note: 'Busiest: ' + busiest,
		items: [
			{ label: 'Processor', value: n.cpu, unit: '%', max: 100, trend: true },
			{ label: 'Memory available', value: n.mem.avail, unit: 'B' },
			{ label: 'Top services', rows }
		]
	};
}

// ---- daemon wiring --------------------------------------------------------

// the processor's: the hottest thermal zone or CPU chip. A Wi-Fi chip or a
// disk is often hotter and stands for it only where there is neither.
const CPU_CHIP = /^(coretemp|k8temp|k10temp|zenpower|cpu)/;

export function read_temp(P) {
	let cpu = null, any = null;
	let take = (path, is_cpu) => {
		let s = fs.readfile(path, 64);
		let mc = (s != null) ? int(trim(s)) : null;
		if (type(mc) != 'int' || mc <= -40000 || mc >= 200000)
			return;
		if (is_cpu && (cpu == null || mc > cpu))
			cpu = mc;
		if (any == null || mc > any)
			any = mc;
	};
	for (let d in fs.lsdir(P.sys_thermal) ?? [])
		if (substr(d, 0, 12) == 'thermal_zone')
			take(P.sys_thermal + '/' + d + '/temp', true);
	for (let d in fs.lsdir(P.sys_hwmon) ?? []) {
		if (substr(d, 0, 5) != 'hwmon')
			continue;
		let dir = P.sys_hwmon + '/' + d, is_cpu = !!match(trim(fs.readfile(dir + '/name', 64) ?? ''), CPU_CHIP);
		for (let f in fs.lsdir(dir) ?? [])
			if (substr(f, 0, 4) == 'temp' && substr(f, -6) == '_input')
				take(dir + '/' + f, is_cpu);
	}
	let best = cpu ?? any;
	return (best != null) ? round1(best / 1000.0) : null;
}

function read_procs(P) {
	let procs = {};
	for (let name in fs.lsdir(P.proc) ?? []) {
		if (!is_digits(name))
			continue;
		let txt = fs.readfile(P.proc + '/' + name + '/stat', 512);
		if (!txt)
			continue;
		let p = parse_proc_stat(name, txt);
		if (p)
			procs[p.pid] = p;
	}
	return procs;
}

function atomic_write(path, data) {
	let tmp = path + '.tmp';
	if (fs.writefile(tmp, sprintf('%J', data)) == null)
		return false;
	fs.chmod(tmp, 0600);
	return fs.rename(tmp, path);
}

export function start(D) {
	const P = D.paths ?? PATHS;
	const ubus = D.ubus, uloop = D.uloop;
	let log = D.log ?? ((m) => warn('vantage-perfd: ' + m + '\n'));
	let now = D.now ?? (() => time());

	fs.mkdir(P.run, 0700);
	fs.chmod(P.run, 0700);

	function load_cfg() {
		let c = D.uci();
		c.load(CONFIG);
		let s = c.get_all(CONFIG, 'perf') ?? {};
		let groups = [];
		c.foreach(CONFIG, 'perf_group', (g) => {
			let id = v.ident(g.id ?? '');
			if (!id)
				return;
			let svcs = (type(g.service) == 'array') ? g.service : (g.service ? [ g.service ] : []);
			let comms = (type(g.comm) == 'array') ? g.comm : (g.comm ? [ g.comm ] : []);
			push(groups, { id, label: v.display(g.label ?? ''), services: svcs, comms });
		});
		return {
			idle_every: v.int_in(s.idle_every ?? '30', 5, 3600) ?? 30,
			view_every: v.int_in(s.view_every ?? '10', 2, 600) ?? 10,
			smaps_every: v.int_in(s.smaps_every ?? '60', 10, 3600) ?? 60,
			low_mem_pct: v.int_in(s.low_mem_pct ?? '10', 1, 90) ?? 10,
			low_mem_min_mb: v.int_in(s.low_mem_min_mb ?? '48', 4, 4096) ?? 48,
			tile: s.tile != '0',
			low_power: v.oneof(c.get(CONFIG, 'common', 'low_power') ?? 'auto', [ 'auto', '0', '1' ]) ?? 'auto',
			groups
		};
	}

	let cfg = load_cfg();
	let viewer_ttl = 60;
	let viewed_at = null;

	function low_power() {
		if (cfg.low_power != 'auto')
			return cfg.low_power == '1';
		let c = D.uci();
		c.load('vantage_theme');
		return (c.get('vantage_theme', 'main', 'low_power') ?? c.get('vantage_theme', 'theme', 'low_power')) == '1';
	}

	function viewing() {
		return viewed_at != null && (now() - viewed_at) < viewer_ttl && !low_power();
	}

	let io = {
		service_list: () => ubus.call('service', 'list'),
		read_pss: (pid) => parse_smaps_pss(fs.readfile(P.proc + '/' + pid + '/smaps_rollup', 1024)),
		read_statm: (pid) => parse_statm_rss(fs.readfile(P.proc + '/' + pid + '/statm', 128), PAGE_SIZE)
	};

	let eng = create(cfg, io);
	let job = budget.job('sample', cfg.idle_every * 1000, cfg.view_every * 1000);

	function outbox(blob, data) {
		let dir = P.sync_run + '/out';
		fs.mkdir(P.sync_run, 0700);
		fs.mkdir(dir, 0700);
		return atomic_write(dir + '/' + blob + '.json', data);
	}

	function read_sync_state() {
		let s = null;
		try { s = json(fs.readfile(P.sync_run + '/state.json', 262144)); } catch (e) { s = null; }
		if (type(s) != 'object')
			return {};
		let out = {};
		if (s.last_ok != null) out.last_ok = s.last_ok;
		if (s.error != null) out.error = s.error;
		return out;
	}

	function take_snap() {
		let t = now();
		let st = parse_stat(fs.readfile(P.proc + '/stat', 8192));
		let mem = parse_meminfo(fs.readfile(P.proc + '/meminfo', 8192));
		let load = parse_loadavg(fs.readfile(P.proc + '/loadavg', 128));
		let uptime = parse_uptime(fs.readfile(P.proc + '/uptime', 128));
		let pstore = has_pstore(fs.stat(P.pstore)?.type == 'directory', fs.readfile(P.mounts, 16384));
		let procs = read_procs(P);
		return sample(eng, { at: t, stat: st, mem, load, uptime, temp: read_temp(P), pstore, procs });
	}

	// Take baseline and restore RAM state (same-boot restart) or sync inbox
	let bid = trim(fs.readfile(P.proc + '/sys/kernel/random/boot_id', 64) ?? '');
	eng.boot_id = match(bid, /^[0-9a-f-]{36}$/) ? bid : null;
	take_snap();
	let ram_saved = null;
	try { ram_saved = json(fs.readfile(P.run + '/state.json', 4 * 1024 * 1024)); } catch (e) { ram_saved = null; }
	// same boot: by its id (the boot time moves when NTP sets the clock)
	let same = (type(ram_saved) == 'object') &&
		((eng.boot_id != null && ram_saved.boot_id != null) ? ram_saved.boot_id == eng.boot_id : ram_saved.boot_at == eng.boot_at);
	if (same) {
		let r1 = ring.load(ram_saved.r1), r24 = ring.load(ram_saved.r24);
		if (r1) eng.r1 = r1;
		if (r24) eng.r24 = r24;
		if (type(ram_saved.boots) == 'array') eng.boots = ram_saved.boots;
	}
	// our own copies of this boot (the directory is in RAM): the one saved at
	// the last stop is kept, as a start may be cut short by the next one, and
	// the one for the storage server is newer after a crash
	let kept = null;
	try { kept = ring.load(json(fs.readfile(P.sync_run + '/out/perf-24h.json', 4 * 1024 * 1024))); } catch (e) { kept = null; }
	if (kept) {
		let newer = (newest_t(kept) ?? 0) > (newest_t(eng.r24) ?? 0);
		let old = newer ? eng.r24 : kept;
		if (newer)
			eng.r24 = kept;
		ring.merge_older(eng.r24, old, now());
	}

	for (let b in [ 'perf-boots', 'perf-24h' ]) {
		let raw = null;
		try { raw = json(fs.readfile(P.sync_run + '/in/' + b + '.json', 4 * 1024 * 1024)); } catch (e) { raw = null; }
		if (raw)
			merge_inbox(eng, b, raw, now());
	}
	if (!length(eng.boots))
		record_boot(eng, null, null);
	outbox('perf-boots', export_boots(eng, null));

	if (ubus.listener) {
		ubus.listener('vantage.sync.pulled', (ev, msg) => {
			let b = msg?.blob;
			if (b != 'perf-24h' && b != 'perf-boots')
				return;
			let raw = null;
			try { raw = json(fs.readfile(P.sync_run + '/in/' + b + '.json', 4 * 1024 * 1024)); } catch (e) { raw = null; }
			if (raw && merge_inbox(eng, b, raw, now())) {
				outbox('perf-boots', export_boots(eng, null));
				outbox('perf-24h', eng.r24);
			}
		});
	}

	let timer = null;
	function tick() {
		let t = now();
		budget.run(job, take_snap);
		if (eng.boots_changed) {
			eng.boots_changed = false;
			outbox('perf-boots', export_boots(eng, null));
			ubus.call('vantage.netd', 'sync_now', { blob: 'perf-boots' });
		}
		if (eng.last_sync_push == null || t - eng.last_sync_push >= SYNC_PUSH_S) {
			outbox('perf-24h', eng.r24);
			eng.last_sync_push = t;
		}
		timer.set(budget.every(job, viewing()));
	}
	timer = uloop.timer(300, tick);

	const SESSION = { ubus_rpc_session: '' };

	let api_methods = {
		status: {
			call: (req) => {
				viewed_at = now();
				return get_status(eng, budget.every(job, viewing()), read_sync_state(), budget.cost());
			},
			args: SESSION
		},
		now: {
			call: (req) => {
				viewed_at = now();
				return get_now(eng);
			},
			args: SESSION
		},
		history: {
			call: (req) => {
				viewed_at = now();
				return get_history(eng, req.args?.range ?? '1h', now());
			},
			args: { range: '', ...SESSION }
		},
		programs: {
			call: (req) => {
				viewed_at = now();
				return get_programs(eng, req.args?.group ?? '');
			},
			args: { group: '', ...SESSION }
		},
		boots: {
			call: (req) => {
				viewed_at = now();
				return get_boots(eng);
			},
			args: SESSION
		}
	};

	if (!ubus.publish('luci.vantage.perf', api_methods))
		log('could not publish luci.vantage.perf');

	if (cfg.tile) {
		ubus.publish('vantage.tile.perf', {
			status: {
				call: (req) => {
					viewed_at = now();
					return get_tile(eng);
				},
				args: SESSION
			}
		});
	}

	ubus.publish('vantage.perfd', {
		clean_stop: {
			call: (req) => {
				let t = now();
				atomic_write(P.run + '/state.json', { boot_at: eng.boot_at, boot_id: eng.boot_id, r1: eng.r1, r24: eng.r24, boots: eng.boots });
				outbox('perf-24h', eng.r24);
				outbox('perf-boots', export_boots(eng, t));
				// pushed before we return (netd waits for the transfers):
				// the boot after this one finds the stop and the last sample
				let r = ubus.call('vantage.netd', 'flush', { blobs: [ 'perf-boots', 'perf-24h' ] });
				return { ok: true, pushed: r?.pushed ?? [] };
			}
		}
	});

	return { eng, job, take_snap, methods: api_methods };
}
