// Unit tests for luci-app-vantage-perf ucode module (vantage.addons.perf)
// Covers the model, tile, programs, boots,
// UCI perf_group overrides and printable name sanitization.
'use strict';

import * as t from 't';
import * as fs from 'fs';
import * as ring from 'vantage.addons.ring';
import * as perf from 'vantage.addons.perf';

const TMP = getenv('VX_TMP') ?? '/tmp';
const MB = 1024 * 1024;

// ---- AC 1 & AC 2: Two /proc snapshots 10 s apart, group assignment & CPU sum ----

let stat_t0 = join('\n', [
	'cpu  10000 100 5000 84000 500 200 200 0 0 0',
	'cpu0 2500 25 1250 21000 125 50 50 0 0 0',
	'cpu1 2500 25 1250 21000 125 50 50 0 0 0',
	'cpu2 2500 25 1250 21000 125 50 50 0 0 0',
	'cpu3 2500 25 1250 21000 125 50 50 0 0 0',
	'btime 1700000000'
]);

// +10 s = +4000 total jiffies across 4 cores:
// busy delta = 1000 (25.0 %): user +450, sys +350, irq +100, softirq +100, idle +2900, iowait +100
let stat_t1 = join('\n', [
	'cpu  10450 100 5350 86900 600 300 300 0 0 0',
	'cpu0 2650 25 1350 21675 150 75 75 0 0 0',
	'cpu1 2600 25 1325 21750 150 75 75 0 0 0',
	'cpu2 2600 25 1350 21725 150 75 75 0 0 0',
	'cpu3 2600 25 1325 21750 150 75 75 0 0 0',
	'btime 1700000000'
]);

let mem_ok = join('\n', [
	'MemTotal:         488448 kB',
	'MemFree:          112640 kB',
	'MemAvailable:     219136 kB',
	'Buffers:           24576 kB',
	'Cached:            94208 kB',
	'Shmem:             12288 kB',
	'Slab:              38912 kB',
	'KernelStack:        2048 kB',
	'PageTables:         4096 kB',
	'SwapTotal:             0 kB',
	'SwapFree:              0 kB'
]);

// Process tree:
//   pid 1: procd (system)
//   pid 2: kthreadd (kernel)
//   pid 10: mt76-tx (ppid 2 -> wifi kernel thread)
//   pid 11: wg-crypt-wg0 (ppid 2 -> vpn kernel thread)
//   pid 12: kworker/0:1 (ppid 2 -> kernel)
//   pid 100: hostapd (ppid 1, procd service wpad -> wifi)
//   pid 200: dnsmasq (ppid 1, procd service dnsmasq -> dns)
//   pid 300: rpcd (ppid 1, comm rpcd -> web)
//   pid 301: plugin-helper (ppid 300, child of rpcd -> web via ancestor rule)
//   pid 400: netd (ppid 1, procd service vantage-netd -> vantage)
//   pid 401: conntrack (ppid 400, child of vantage-netd -> vantage)
//   pid 500: customd (ppid 1, unknown procd service my_extra_svc -> other, prog my_extra_svc)
//   pid 600: stray (ppid 1, no service, no rule -> other, prog stray)
//   pid 700: short-child (started AFTER t0 uptime 10000 -> counts from start!)
let svc_list = {
	wpad: { instances: { inst0: { running: true, pid: 100 } } },
	dnsmasq: { instances: { cfg01: { running: true, pid: 200 } } },
	'vantage-netd': { instances: { inst0: { running: true, pid: 400 } } },
	my_extra_svc: { instances: { inst0: { running: true, pid: 500 } } }
};

let procs_t0 = {
	'1': perf.parse_proc_stat(1, '1 (procd) S 0 1 1 0 -1 4194560 0 0 0 0 10 10 0 0 20 0 1 0 1 0 0 0'),
	'2': perf.parse_proc_stat(2, '2 (kthreadd) S 0 0 0 0 -1 2129984 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0 0'),
	'10': perf.parse_proc_stat(10, '10 (mt76-tx) S 2 0 0 0 -1 2129984 0 0 0 0 100 50 0 0 20 0 1 0 5 0 0 0'),
	'11': perf.parse_proc_stat(11, '11 (wg-crypt-wg0) S 2 0 0 0 -1 2129984 0 0 0 0 20 10 0 0 20 0 1 0 6 0 0 0'),
	'12': perf.parse_proc_stat(12, '12 (kworker/0:1) S 2 0 0 0 -1 2129984 0 0 0 0 40 20 0 0 20 0 1 0 7 0 0 0'),
	'100': perf.parse_proc_stat(100, '100 (hostapd) S 1 100 100 0 -1 4194304 0 0 0 0 200 100 0 0 20 0 1 0 50 0 0 0'),
	'200': perf.parse_proc_stat(200, '200 (dnsmasq) S 1 200 200 0 -1 4194304 0 0 0 0 300 50 0 0 20 0 1 0 60 0 0 0'),
	'300': perf.parse_proc_stat(300, '300 (rpcd) S 1 300 300 0 -1 4194304 0 0 0 0 50 20 0 0 20 0 1 0 70 0 0 0'),
	'301': perf.parse_proc_stat(301, '301 (luastuff) S 300 300 300 0 -1 4194304 0 0 0 0 10 10 0 0 20 0 1 0 80 0 0 0'),
	'400': perf.parse_proc_stat(400, '400 (netd) S 1 400 400 0 -1 4194304 0 0 0 0 100 40 0 0 20 0 1 0 90 0 0 0'),
	'401': perf.parse_proc_stat(401, '401 (conntrack) S 400 400 400 0 -1 4194304 0 0 0 0 30 20 0 0 20 0 1 0 100 0 0 0'),
	'500': perf.parse_proc_stat(500, '500 (customd) S 1 500 500 0 -1 4194304 0 0 0 0 10 10 0 0 20 0 1 0 110 0 0 0'),
	'600': perf.parse_proc_stat(600, '600 (stray) S 1 600 600 0 -1 4194304 0 0 0 0 5 5 0 0 20 0 1 0 120 0 0 0')
};

// Deltas:
//   mt76-tx: +120 (wifi)
//   wg-crypt-wg0: +40 (vpn)
//   kworker: +40 (kernel) + irq/softirq +200 -> 240 (kernel)
//   hostapd: +160 (wifi -> wifi total 280 = 7.0%)
//   dnsmasq: +100 (dns -> 2.5%)
//   rpcd: +40, luastuff: +40 (web -> 80 = 2.0%)
//   netd: +40, conntrack: +80 (vantage -> 120 = 3.0%)
//   customd: +40, stray (700 started after t0): +60 (other -> 100 = 2.5%)
//   Sum of tracked pids + irq = 120+40+40+200+160+100+40+40+40+80+40+60 = 960
//   Remaining short-lived = 1000 - 960 = 40 (1.0%)
let procs_t1 = {
	'1': perf.parse_proc_stat(1, '1 (procd) S 0 1 1 0 -1 4194560 0 0 0 0 10 10 0 0 20 0 1 0 1 0 0 0'),
	'2': perf.parse_proc_stat(2, '2 (kthreadd) S 0 0 0 0 -1 2129984 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0 0'),
	'10': perf.parse_proc_stat(10, '10 (mt76-tx) S 2 0 0 0 -1 2129984 0 0 0 0 200 70 0 0 20 0 1 0 5 0 0 0'),
	'11': perf.parse_proc_stat(11, '11 (wg-crypt-wg0) S 2 0 0 0 -1 2129984 0 0 0 0 50 20 0 0 20 0 1 0 6 0 0 0'),
	'12': perf.parse_proc_stat(12, '12 (kworker/0:1) S 2 0 0 0 -1 2129984 0 0 0 0 60 40 0 0 20 0 1 0 7 0 0 0'),
	'100': perf.parse_proc_stat(100, '100 (hostapd) S 1 100 100 0 -1 4194304 0 0 0 0 300 160 0 0 20 0 1 0 50 0 0 0'),
	'200': perf.parse_proc_stat(200, '200 (dnsmasq) S 1 200 200 0 -1 4194304 0 0 0 0 380 70 0 0 20 0 1 0 60 0 0 0'),
	'300': perf.parse_proc_stat(300, '300 (rpcd) S 1 300 300 0 -1 4194304 0 0 0 0 70 40 0 0 20 0 1 0 70 0 0 0'),
	'301': perf.parse_proc_stat(301, '301 (luastuff) S 300 300 300 0 -1 4194304 0 0 0 0 30 30 0 0 20 0 1 0 80 0 0 0'),
	'400': perf.parse_proc_stat(400, '400 (netd) S 1 400 400 0 -1 4194304 0 0 0 0 120 60 0 0 20 0 1 0 90 0 0 0'),
	'401': perf.parse_proc_stat(401, '401 (conntrack) S 400 400 400 0 -1 4194304 0 0 0 0 80 50 0 0 20 0 1 0 100 0 0 0'),
	'500': perf.parse_proc_stat(500, '500 (customd) S 1 500 500 0 -1 4194304 0 0 0 0 30 30 0 0 20 0 1 0 110 0 0 0'),
	'600': perf.parse_proc_stat(600, '600 (stray) S 1 600 600 0 -1 4194304 0 0 0 0 5 5 0 0 20 0 1 0 120 0 0 0'),
	'700': perf.parse_proc_stat(700, '700 (late) S 1 700 700 0 -1 4194304 0 0 0 0 40 20 0 0 20 0 1 0 10500 0 0 0')
};

// PSS values for user procs
for (let pid, p in procs_t0)
	p.pss = pid * 1024;
for (let pid, p in procs_t1)
	p.pss = pid * 1024;

let eng = perf.create({}, { service_list: () => svc_list });
let r0 = perf.sample(eng, {
	at: 1700000100,
	uptime: 100.0,
	stat: perf.parse_stat(stat_t0),
	mem: perf.parse_meminfo(mem_ok),
	load: perf.parse_loadavg('0.42 0.51 0.48 1/120 700'),
	temp: 52.4,
	pstore: false,
	procs: procs_t0
});
t.eq(r0, null, 'first snapshot sets baseline');

let r1 = perf.sample(eng, {
	at: 1700000110,
	uptime: 110.0,
	stat: perf.parse_stat(stat_t1),
	mem: perf.parse_meminfo(mem_ok),
	load: perf.parse_loadavg('0.42 0.51 0.48 1/120 700'),
	temp: 52.4,
	pstore: false,
	procs: procs_t1
});
t.ok(r1 != null, 'second snapshot produces sample');
t.eq(r1.cpu, 25.0, 'total cpu busy share 25.0 %');
t.eq(length(r1.cores), 4, '4 cores reported');

let gmap = {};
let gsum = 0;
for (let g in r1.groups) {
	gmap[g.id] = g;
	gsum += g.cpu;
}
let diff = gsum - r1.cpu;
if (diff < 0) diff = -diff;
t.ok(diff <= 0.5, 'AC1: group shares + short sum to busy share within 0.5 (' + gsum + ' vs ' + r1.cpu + ')');
t.eq(gmap.wifi.cpu, 7.0, 'AC2: mt76 + hostapd in wifi');
t.eq(gmap.dns.cpu, 2.5, 'dns group share');
t.eq(gmap.vpn.cpu, 1.0, 'wg-crypt in vpn');
t.eq(gmap.web.cpu, 2.0, 'AC2: rpcd + child in web');
t.eq(gmap.vantage.cpu, 3.0, 'AC2: vantage-netd + child in vantage');
t.eq(gmap.kernel.cpu, 6.0, 'kernel receives kworker + irq + softirq');
t.eq(gmap.other.cpu, 2.5, 'AC2: unknown service + stray + late proc in other');
t.eq(gmap.short.cpu, 1.0, 'short-lived remainder');

let other_progs = perf.get_programs(eng, 'other').programs;
t.ok(length(filter(other_progs, (p) => p.name == 'my_extra_svc')) == 1, 'AC2: unknown procd service appears under its service name');

// ---- AC 7: pstore false vs true ----
t.eq(perf.get_status(eng).pstore, false, 'AC7: pstore false without pstore mount');
t.eq(perf.has_pstore(true, 'none /sys/fs/pstore pstore rw 0 0\n'), true, 'has_pstore true when mounted');
t.eq(perf.has_pstore(true, 'tmpfs /tmp tmpfs rw 0 0\n'), false, 'has_pstore false when not mounted');

// ---- Parse helpers: smaps_rollup, statm, printable sanitization ----
t.eq(perf.parse_smaps_pss('Rss: 4000 kB\nPss: 1234 kB\n'), 1234 * 1024, 'parse smaps_rollup Pss');
t.eq(perf.parse_statm_rss('500 120 80 1 0 100 0', 4096), 120 * 4096, 'parse statm fallback');
let bad_proc = perf.parse_proc_stat(999, '999 (bad\x07name) S 1 999 999 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0 0');
t.eq(perf.classify_proc(999, { '999': bad_proc }, {}, []).prog, 'unknown', 'control chars in comm rejected by printable sanitizer');

// ---- UCI perf_group override ----
let eng_u = perf.create({ groups: [ { id: 'media', label: 'Media', services: [ 'jellyfin' ], comms: [ 'ffmpeg*' ] } ] }, {});
let ps_u = {
	'10': perf.parse_proc_stat(10, '10 (ffmpeg-worker) S 1 10 10 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0 0'),
	'20': perf.parse_proc_stat(20, '20 (node) S 1 20 20 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0 0')
};
t.eq(perf.classify_proc(10, ps_u, {}, eng_u.cfg.groups).group, 'media', 'custom perf_group comm wildcard');
t.eq(perf.classify_proc(20, ps_u, { '20': 'jellyfin' }, eng_u.cfg.groups).group, 'media', 'custom perf_group service');

// ---- AC 3 & AC 4: 90 min ring rolling + 24 h avg/max + peak moments spacing ----
let eng_r = perf.create({}, {});
let base_t = 1700000000;
let base_s = perf.parse_stat(stat_t0);
let step_s = perf.parse_stat(stat_t0);
let m_ok = perf.parse_meminfo(mem_ok);

// Baseline
perf.sample(eng_r, { at: base_t, uptime: 100, stat: base_s, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });

// 90 minutes of 60 s samples; inject spikes at +10 min (60%), +12 min (55% - <5m apart), +25 min (50%), +70 min (40%)
for (let m = 1; m <= 90; m++) {
	let t_cur = base_t + m * 60;
	let busy_pct = (m == 10) ? 60 : (m == 12) ? 55 : (m == 25) ? 50 : (m == 70) ? 40 : 10;
	let total_add = 1000;
	let busy_add = busy_pct * 10;
	let idle_add = total_add - busy_add;
	step_s = {
		cpu: { total: step_s.cpu.total + total_add, busy: step_s.cpu.busy + busy_add, irq: step_s.cpu.irq + busy_add },
		cores: map(step_s.cores, (c) => ({ total: c.total + 250, busy: c.busy + int(busy_add / 4), irq: c.irq })),
		btime: step_s.btime
	};
	perf.sample(eng_r, { at: t_cur, uptime: 100 + m * 60, stat: step_s, mem: m_ok, load: [ 0.5, 0.4, 0.3 ], procs: {} });
}

let h1 = perf.get_history(eng_r, '1h', base_t + 90 * 60);
t.eq(length(h1.buckets), 60, 'AC3: 1h ring has 60 buckets');
t.eq(h1.buckets[0].t, int((base_t + 31 * 60) / 60) * 60, 'AC3: 1h ring rolled over 90 min');
t.eq(h1.buckets[59].t, int((base_t + 90 * 60) / 60) * 60, 'AC3: newest 1h bucket is m=90');

let h24 = perf.get_history(eng_r, '24h', base_t + 90 * 60);
t.eq(length(h24.buckets), 288, 'AC3: 24h ring has 288 buckets');
// Bucket containing m=10 (60% max) and other 10% minutes: max must be 60.0 and avg < 60.0
let found_peak_bucket = false;
for (let b in h24.buckets) {
	if (b && b.total[1] == 60.0) {
		found_peak_bucket = true;
		t.ok(b.total[0] < 60.0 && b.total[0] > 10.0, 'AC3: 24h bucket avg < max');
	}
}
t.ok(found_peak_bucket, 'AC3: 24h bucket preserved max 60.0');

// Peak moments on a fresh ring inside last 1h: spikes at +40m (60%), +42m (55% skipped <5m), +46m (50%), +55m (40%)
let eng_p = perf.create({}, {});
let ps = perf.parse_stat(stat_t0);
perf.sample(eng_p, { at: base_t, uptime: 100, stat: ps, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });
for (let m = 1; m <= 60; m++) {
	let pct = (m == 40) ? 60 : (m == 42) ? 55 : (m == 46) ? 50 : (m == 55) ? 40 : 10;
	ps = {
		cpu: { total: ps.cpu.total + 1000, busy: ps.cpu.busy + pct * 10, irq: ps.cpu.irq + pct * 10 },
		cores: map(ps.cores, (c) => ({ total: c.total + 250, busy: c.busy + int(pct * 2.5), irq: c.irq })),
		btime: ps.btime
	};
	perf.sample(eng_p, { at: base_t + m * 60, uptime: 100 + m * 60, stat: ps, mem: m_ok, load: [ 0.5, 0.4, 0.3 ], procs: {} });
}
let hp = perf.get_history(eng_p, '1h', base_t + 60 * 60);
t.eq(length(hp.busiest), 3, 'AC4: 3 busiest moments');
t.eq([ hp.busiest[0].cpu, hp.busiest[1].cpu, hp.busiest[2].cpu ], [ 60.0, 50.0, 40.0 ], 'AC4: 55% at +42m skipped (<5m from +40m)');

// ---- AC 5: Low-memory warning hysteresis ----
let m_low = perf.parse_meminfo(replace(mem_ok, 'MemAvailable:     219136 kB', 'MemAvailable:      32768 kB')); // 32 MB (< max(10% of 477=47.7, 48MB))
let m_mid = perf.parse_meminfo(replace(mem_ok, 'MemAvailable:     219136 kB', 'MemAvailable:      50176 kB')); // 49 MB (> 48MB, < 48*1.1=52.8MB)
let eng_w = perf.create({}, {});
let ws = perf.parse_stat(stat_t0);
let tick_s = () => {
	ws = { cpu: { total: ws.cpu.total + 1000, busy: ws.cpu.busy + 100, irq: ws.cpu.irq }, cores: ws.cores, btime: ws.btime };
	return ws;
};
perf.sample(eng_w, { at: 1000, uptime: 100, stat: ws, mem: m_ok, load: [ 0, 0, 0 ], procs: {} });
let w1 = perf.sample(eng_w, { at: 1010, uptime: 110, stat: tick_s(), mem: m_low, load: [ 0, 0, 0 ], procs: {} });
t.eq(w1.warn, null, 'AC5: 1 low sample does not trigger');
let w2 = perf.sample(eng_w, { at: 1020, uptime: 120, stat: tick_s(), mem: m_low, load: [ 0, 0, 0 ], procs: {} });
t.eq(w2.warn.kind, 'low_mem', 'AC5: 2 consecutive low samples trigger warning');
t.eq(perf.get_tile(eng_w).state, 'warn', 'tile state warn while low_mem active');
let w3 = perf.sample(eng_w, { at: 1500, uptime: 600, stat: tick_s(), mem: m_mid, load: [ 0, 0, 0 ], procs: {} });
t.eq(w3.warn.kind, 'low_mem', 'AC5: stays active below threshold + 10% even after 5 min');
let w4 = perf.sample(eng_w, { at: 1600, uptime: 700, stat: tick_s(), mem: m_ok, load: [ 0, 0, 0 ], procs: {} });
t.eq(w4.warn.kind, 'low_mem', 'AC5: starts 5 min timer when crossing threshold + 10%');
let w5 = perf.sample(eng_w, { at: 1899, uptime: 999, stat: tick_s(), mem: m_ok, load: [ 0, 0, 0 ], procs: {} });
t.eq(w5.warn.kind, 'low_mem', 'AC5: not cleared before 5 min');
let w6 = perf.sample(eng_w, { at: 1900, uptime: 1000, stat: tick_s(), mem: m_ok, load: [ 0, 0, 0 ], procs: {} });
t.eq(w6.warn, null, 'AC5: cleared after 5 min above threshold + 10%');
t.eq(perf.get_tile(eng_w).state, 'ok', 'tile state returns to ok');

// ---- AC 6: Restore from inbox perf-24h & perf-boots ----
let t_0210 = 1700010600; // multiple of 300: 1700010600 % 300 == 0
let t_0209 = t_0210 - 60;
let t_0245 = t_0210 + 35 * 60; // 35 min gap

let old_ring = ring.create(300, 288);
ring.add(old_ring, t_0210 - 300, { t: t_0210 - 300, n: 5, total: [ 12.0, 18.0 ], groups: { wifi: [ 4.0, 6.0, 10 * MB ] }, mem_used: 200 * MB, mem_avail: 270 * MB, load1: 0.3, temp: 50.0, cores: [ 12.0 ] }, (b, s) => s);
ring.add(old_ring, t_0210, { t: t_0210, n: 5, total: [ 14.0, 22.0 ], groups: { wifi: [ 5.0, 8.0, 10 * MB ] }, mem_used: 205 * MB, mem_avail: 265 * MB, load1: 0.4, temp: 51.0, cores: [ 14.0 ] }, (b, s) => s);

// Case A: clean_stop at 02:09 -> kind 'clean'
let eng_c = perf.create({}, {});
let cs = perf.parse_stat(stat_t0);
cs.btime = t_0245;
perf.sample(eng_c, { at: t_0245, uptime: 5, stat: cs, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });
cs = { cpu: { total: cs.cpu.total + 1000, busy: cs.cpu.busy + 150, irq: cs.cpu.irq }, cores: cs.cores, btime: t_0245 };
perf.sample(eng_c, { at: t_0245 + 10, uptime: 15, stat: cs, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });

perf.merge_inbox(eng_c, 'perf-24h', { v: 1, blob: 'perf-24h', router: 'r1', at: t_0209, data: old_ring }, t_0245 + 10);
perf.merge_inbox(eng_c, 'perf-boots', { v: 1, blob: 'perf-boots', router: 'r1', at: t_0209, data: { v: 1, boots: [], clean_stop: t_0209 } }, t_0245 + 10);

let hc = perf.get_history(eng_c, '24h', t_0245 + 10);
t.eq(length(hc.gaps), 1, 'AC6: one gap across reboot');
t.eq(hc.gaps[0].from, t_0210, 'AC6: gap from 02:10');
t.eq(hc.gaps[0].to, t_0245, 'AC6: gap to 02:45');
t.eq(hc.gaps[0].boot.kind, 'clean', 'AC6: clean_stop at 02:09 gives kind clean');
t.eq(hc.gaps[0].boot.gap_s, 35 * 60, 'AC6: gap_s 35 min');

// Case A2: no real-time clock: this boot's clock lags behind the stop made
// in the previous boot until NTP sets it; then the gap is from the stop
let t_stop = t_0210 + 600, t_lag = t_stop - 20, t_real = t_stop + 15;
let eng_k = perf.create({}, {});
eng_k.boot_id = 'bbbbbbbb-0000-0000-0000-000000000002';
let ks = perf.parse_stat(stat_t0);
ks.btime = t_lag;
perf.sample(eng_k, { at: t_lag + 5, uptime: 5, stat: ks, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });
perf.merge_inbox(eng_k, 'perf-24h', old_ring, t_lag + 6);
perf.merge_inbox(eng_k, 'perf-boots', { v: 1, boots: [], clean_stop: t_stop, clean_boot_id: 'aaaaaaaa-0000-0000-0000-000000000001' }, t_lag + 6);
t.eq([ perf.get_boots(eng_k).boots[0].kind, perf.get_boots(eng_k).boots[0].gap_s ], [ 'clean', 0 ], 'stop from the previous boot counts though the clock lags; gap not known yet');
ks = { cpu: { total: ks.cpu.total + 1000, busy: ks.cpu.busy + 150, irq: ks.cpu.irq }, cores: ks.cores, btime: t_real };
perf.sample(eng_k, { at: t_real + 40, uptime: 40, stat: ks, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });
let bk = perf.get_boots(eng_k).boots;
t.eq([ length(bk), bk[0].at, bk[0].kind, bk[0].gap_s ], [ 1, t_real, 'clean', 15 ], 'NTP step moves the boot, gap from the stop');
t.ok(eng_k.boots_changed, 'boots to be written out again');
// a stop made in this same boot (a restart) is no clean shutdown before it
let eng_s = perf.create({}, {});
eng_s.boot_id = 'cccccccc-0000-0000-0000-000000000003';
let ss2 = perf.parse_stat(stat_t0);
ss2.btime = t_real;
perf.sample(eng_s, { at: t_real + 5, uptime: 5, stat: ss2, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });
perf.merge_inbox(eng_s, 'perf-24h', old_ring, t_real + 6);
perf.merge_inbox(eng_s, 'perf-boots', { v: 1, boots: [], clean_stop: t_real + 3, clean_boot_id: 'cccccccc-0000-0000-0000-000000000003' }, t_real + 6);
t.eq(perf.get_boots(eng_s).boots[0].kind, 'unclean', 'stop of this same boot ignored');

// Case B: no clean_stop -> kind 'unclean'
let eng_u2 = perf.create({}, {});
let us = perf.parse_stat(stat_t0);
us.btime = t_0245;
perf.sample(eng_u2, { at: t_0245, uptime: 5, stat: us, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });
us = { cpu: { total: us.cpu.total + 1000, busy: us.cpu.busy + 150, irq: us.cpu.irq }, cores: us.cores, btime: t_0245 };
perf.sample(eng_u2, { at: t_0245 + 10, uptime: 15, stat: us, mem: m_ok, load: [ 0.2, 0.2, 0.2 ], procs: {} });
perf.merge_inbox(eng_u2, 'perf-24h', old_ring, t_0245 + 10);
perf.merge_inbox(eng_u2, 'perf-boots', { v: 1, boots: [] }, t_0245 + 10);
let bc = perf.get_boots(eng_u2);
t.eq(bc.boots[0].kind, 'unclean', 'AC6: no clean_stop gives kind unclean');

// ---- programs <= 20 cap & boots <= 20 cap ----
let eng_cap = perf.create({}, {});
let many_procs = {};
for (let i = 10; i < 45; i++)
	many_procs[i] = perf.parse_proc_stat(i, sprintf('%d (app%02d) S 1 %d %d 0 -1 0 0 0 0 0 %d 0 0 0 20 0 1 0 1 0 0 0', i, i, i, i, i));
let cs2 = perf.parse_stat(stat_t0);
perf.sample(eng_cap, { at: 1000, uptime: 100, stat: cs2, mem: m_ok, load: [ 0, 0, 0 ], procs: many_procs });
cs2 = { cpu: { total: cs2.cpu.total + 1000, busy: cs2.cpu.busy + 200, irq: cs2.cpu.irq }, cores: cs2.cores, btime: cs2.btime };
perf.sample(eng_cap, { at: 1010, uptime: 110, stat: cs2, mem: m_ok, load: [ 0, 0, 0 ], procs: many_procs });
let pg_other = perf.get_programs(eng_cap, 'other');
t.eq(length(pg_other.programs), 20, 'programs capped at 20');
t.eq(pg_other.total, 35, 'programs total reports 35');
t.eq(perf.get_programs(eng_cap, 'nonexistent'), { error: 'invalid' }, 'invalid group rejected');

// ---- Daemon start(), /proc & /sys filesystem reading, ubus & clean_stop ----
let P = {
	proc: TMP + '/proc',
	sys_thermal: TMP + '/sys/thermal',
	sys_hwmon: TMP + '/sys/hwmon',
	pstore: TMP + '/sys/pstore',
	mounts: TMP + '/proc/mounts',
	run: TMP + '/run-perf',
	sync_run: TMP + '/sync'
};
fs.mkdir(P.proc);
fs.mkdir(P.proc + '/1');
fs.mkdir(P.proc + '/200');
fs.mkdir(TMP + '/sys');
fs.mkdir(P.sys_thermal);
fs.mkdir(P.sys_thermal + '/thermal_zone0');
fs.writefile(P.proc + '/stat', stat_t0);
fs.writefile(P.proc + '/meminfo', mem_ok);
fs.writefile(P.proc + '/loadavg', '0.42 0.51 0.48 1/50 200\n');
fs.writefile(P.proc + '/uptime', '100.00 380.00\n');
fs.writefile(P.proc + '/mounts', 'tmpfs /tmp tmpfs rw 0 0\n');
fs.writefile(P.sys_thermal + '/thermal_zone0/temp', '54200\n');
fs.writefile(P.proc + '/1/stat', '1 (procd) S 0 1 1 0 -1 0 0 0 0 0 10 10 0 0 20 0 1 0 1 0 0 0\n');
fs.writefile(P.proc + '/200/stat', '200 (dnsmasq) S 1 200 200 0 -1 0 0 0 0 0 300 50 0 0 20 0 1 0 60 0 0 0\n');
fs.writefile(P.proc + '/200/smaps_rollup', 'Rss: 8000 kB\nPss: 4096 kB\n');

// a Wi-Fi chip, hotter than the processor, does not stand for it
fs.mkdir(P.sys_hwmon);
for (let h in [ [ 'hwmon0', 'mt7915_phy0', 62000 ], [ 'hwmon1', 'k10temp', 51000 ] ]) {
	fs.mkdir(P.sys_hwmon + '/' + h[0]);
	fs.writefile(P.sys_hwmon + '/' + h[0] + '/name', h[1] + '\n');
	fs.writefile(P.sys_hwmon + '/' + h[0] + '/temp1_input', h[2] + '\n');
}
let none = { sys_thermal: TMP + '/nothing', sys_hwmon: P.sys_hwmon };
t.eq(perf.read_temp(P), 54.2, 'temperature: the thermal zone');
t.eq(perf.read_temp(none), 51.0, 'temperature: the CPU chip where there is no zone');
fs.unlink(P.sys_hwmon + '/hwmon1/temp1_input');
t.eq(perf.read_temp(none), 62.0, 'temperature: the only sensor there is');

let pub = {}, ubus_calls = [], listeners = {};
let ubus_d = {
	publish: (name, m) => { pub[name] = m; return { name }; },
	listener: (ev, cb) => { listeners[ev] = cb; },
	call: (obj, m, args) => {
		push(ubus_calls, [ obj, m, args ]);
		if (obj == 'service' && m == 'list')
			return svc_list;
		return {};
	}
};
let timers_d = [];
let uloop_d = {
	timer: (ms, cb) => {
		let tm = { ms, cb };
		tm.set = (x) => { tm.ms = x; };
		tm.cancel = () => { tm.ms = null; };
		push(timers_d, tm);
		return tm;
	}
};
let uci_d = () => ({
	load: () => true,
	get_all: (c, s) => (s == 'perf') ? { enabled: '1', tile: '1', idle_every: '30', view_every: '10' } : {},
	get: () => 'auto',
	foreach: () => null
});
let cur_t = 1700000200;
let d = perf.start({ ubus: ubus_d, uloop: uloop_d, uci: uci_d, paths: P, now: () => cur_t });

t.ok(pub['luci.vantage.perf'] != null, 'daemon publishes luci.vantage.perf');
t.ok(pub['vantage.tile.perf'] != null, 'daemon publishes vantage.tile.perf');
t.ok(pub['vantage.perfd'] != null, 'daemon publishes internal vantage.perfd');

// Advance /proc/stat + /proc/200/stat and trigger sample tick
cur_t += 10;
fs.writefile(P.proc + '/stat', stat_t1);
fs.writefile(P.proc + '/uptime', '110.00 410.00\n');
fs.writefile(P.proc + '/200/stat', '200 (dnsmasq) S 1 200 200 0 -1 0 0 0 0 0 380 70 0 0 20 0 1 0 60 0 0 0\n');
timers_d[0].cb();

let n_ans = pub['luci.vantage.perf'].now.call({ args: {} });
t.eq(n_ans.temp, 54.2, 'daemon reads thermal_zone temp');
t.eq(n_ans.cpu, 25.0, 'daemon computes cpu from fs');
let tile_ans = pub['vantage.tile.perf'].status.call({ args: {} });
t.eq([ tile_ans.v, tile_ans.title, tile_ans.icon, tile_ans.state ], [ 1, 'Performance', 'cpu', 'ok' ], 'tile format');
t.eq(length(tile_ans.items), 3, 'tile has 3 items');

// clean_stop writes outbox + has vantage.netd push both blobs, waiting
pub['vantage.perfd'].clean_stop.call({ args: {} });
let pb_out = json(fs.readfile(P.sync_run + '/out/perf-boots.json'));
t.eq(pb_out.clean_stop, cur_t, 'clean_stop writes clean_stop timestamp to perf-boots outbox');
let fl = filter(ubus_calls, (c) => c[0] == 'vantage.netd' && c[1] == 'flush');
t.ok(length(fl) == 1 && join(',', sort([ ...(fl[0][2]?.blobs ?? []) ])) == 'perf-24h,perf-boots', 'clean_stop has vantage.netd flush perf-boots and perf-24h');

// a start cut short by the next one (a package upgrade) loses no history
{
	let filled = (r24) => sprintf('%J', r24);
	let was = filled(d.eng.r24);
	let st = json(fs.readfile(P.sync_run + '/out/perf-24h.json'));
	t.ok(st != null, 'a copy of this boot is there');
	fs.writefile(P.run + '/state.json', sprintf('%J', { boot_id: d.eng.boot_id, boot_at: d.eng.boot_at, r24: st, boots: [] }));
	perf.start({ ubus: ubus_d, uloop: uloop_d, uci: uci_d, paths: P, now: () => cur_t });
	t.ok(fs.access(P.run + '/state.json'), 'the saved state outlives the start');
	// without it: from the copy for the storage server
	fs.unlink(P.run + '/state.json');
	let d3 = perf.start({ ubus: ubus_d, uloop: uloop_d, uci: uci_d, paths: P, now: () => cur_t });
	t.eq(filled(d3.eng.r24), was, 'the history is back after a crash');
}

t.done();
