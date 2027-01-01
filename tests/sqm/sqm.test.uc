'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as sqm from 'vantage.sqm';
import * as sqmd from 'vantage.sqmd';
import * as sqm_test from 'vantage.sqm_test';

const T = getenv('VX_TMP');
const F = 'tests/sqm/fixtures/';

// ---- 1. JSON & Text tc parsing (diffserv4 + fq_codel) -----------------------

let j_down = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
let j_up = sqm.parse_tc_json(fs.readfile(F + 'cake-up.json'));
let t_down = sqm.parse_tc_text(fs.readfile(F + 'cake-down.txt'));
let t_fq = sqm.parse_tc_text(fs.readfile(F + 'fq-codel.txt'));

t.ok(j_down && j_down.is_cake, 'cake-down JSON parsed');
t.eq(j_down.options.diffserv, 'diffserv4', 'down diffserv4');
t.eq(j_down.options.bandwidth, 200000000, 'down bandwidth bit/s');
t.eq(j_down.cap_est, 200000000, 'down cap_est bit/s');
t.eq(j_down.bytes, 482000000, 'down bytes');
t.eq(j_down.drops, 120, 'down drops');
t.eq(j_down.marks, 42, 'down marks sum');
t.eq(length(j_down.tins), 4, '4 tins');
t.eq([ j_down.tins[0].name, j_down.tins[1].name, j_down.tins[2].name, j_down.tins[3].name ],
	[ 'Bulk', 'Best effort', 'Video', 'Voice' ], 'diffserv4 tin names');
t.eq(j_down.tins[1].avg_ms, 3.95, 'Best effort avg_ms');
t.eq(j_down.tins[1].peak_ms, 14.8, 'Best effort peak_ms');
t.eq(j_down.tins[1].base_ms, 0.32, 'Best effort base_ms');

t.ok(j_up && j_up.is_cake, 'cake-up JSON skips ingress qdisc and picks root cake');
t.eq(j_up.bytes, 96500000, 'up bytes');
t.eq(j_up.marks, 12, 'up marks');

// Text fallback matches JSON totals and tin metrics
t.ok(t_down && t_down.is_cake, 'cake-down text parsed');
t.eq(t_down.bytes, j_down.bytes, 'text bytes == JSON bytes');
t.eq(t_down.packets, j_down.packets, 'text packets == JSON packets');
t.eq(t_down.drops, j_down.drops, 'text drops == JSON drops');
t.eq(t_down.marks, j_down.marks, 'text marks == JSON marks');
t.eq(t_down.backlog, j_down.backlog, 'text backlog == JSON backlog');
t.eq(t_down.mem_used, j_down.mem_used, 'text mem_used == JSON mem_used');
t.eq(t_down.mem_limit, j_down.mem_limit, 'text mem_limit == JSON mem_limit');
t.eq(t_down.cap_est, j_down.cap_est, 'text cap_est == JSON cap_est');
t.eq(length(t_down.tins), 4, 'text 4 tins');
t.eq(t_down.tins[1].avg_ms, j_down.tins[1].avg_ms, 'text tin avg_ms == JSON');

t.ok(t_fq && !t_fq.is_cake, 'fq_codel is non-cake');
t.eq(t_fq.bytes, 1024000, 'fq_codel bytes');
t.eq(t_fq.drops, 3, 'fq_codel drops');
t.eq(t_fq.tins, [], 'fq_codel has no tins');

// ---- 2. Rate deltas, spike (3 samples / 30 s clear), saturation ------------

let cfg = { warn_drops: 50, warn_delay_ms: 30, test_target: '', test_down_url: '', test_up_url: '', thresholds: { a: 5, b: 30, c: 60, d: 200 } };
let queue = { iface: 'pppoe-wan', ifb: 'ifb4pppoe-wan', qdisc: 'cake', script: 'piece_of_cake.qos', linklayer: 'ethernet', overhead: 44, down_kbit: 200000, up_kbit: 50000, enabled: true };
let tr = sqm.create_tracker();

// Baseline sample at t=1000 ms
let qd0 = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
let qu0 = sqm.parse_tc_json(fs.readfile(F + 'cake-up.json'));
let n0 = sqm.step(tr, qd0, qu0, queue, cfg, 1000, 1000);
t.eq(n0.dirs.down.rate, 0, 'first sample rate 0');

// +2 s: +25,000,000 bytes down -> 100,000,000 bit/s (100 Mbit/s)
let qd1 = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
qd1.bytes += 25000000;
qd1.tins[1].sent_bytes += 25000000;
qd1.drops += 4;
qd1.marks += 6;
let n1 = sqm.step(tr, qd1, qu0, queue, cfg, 3000, 1002);
t.eq(n1.dirs.down.rate, 100000000, 'down rate from byte delta = 100 Mbit/s');
t.eq(n1.dirs.down.tins[1].rate, 100000000, 'tin rate from byte delta');
t.eq(n1.dirs.down.drops_ps, 2.0, 'drops_ps');
t.eq(n1.dirs.down.marks_ps, 3.0, 'marks_ps');
t.eq(n1.warn, null, 'no spike yet');

// Spike rule: drops_ps > 50 for 3 consecutive samples
function spike_sample(tr_in, base_q, step_idx, ms, s, drops_add) {
	let q = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
	q.bytes = base_q.bytes + step_idx * 1000000;
	q.drops = base_q.drops + drops_add;
	base_q.bytes = q.bytes;
	base_q.drops = q.drops;
	return sqm.step(tr_in, q, qu0, queue, cfg, ms, s);
}

let bq = { bytes: qd1.bytes, drops: qd1.drops };
let sp1 = spike_sample(tr, bq, 1, 5000, 1004, 150);  // 75/s -> hit 1
t.eq(sp1.warn, null, 'spike hit 1 does not warn');
let sp2 = spike_sample(tr, bq, 2, 7000, 1006, 150);  // 75/s -> hit 2
t.eq(sp2.warn, null, 'spike hit 2 does not warn');
let sp3 = spike_sample(tr, bq, 3, 9000, 1008, 150);  // 75/s -> hit 3 -> WARN
t.ok(sp3.warn && sp3.warn.kind == 'drops', 'spike hit 3 triggers warn');

// Below for 20 s -> still warned; below for 30 s -> cleared
let cl1 = spike_sample(tr, bq, 4, 19000, 1018, 0);
t.ok(cl1.warn != null, 'warn remains after 10 s below');
let cl2 = spike_sample(tr, bq, 5, 39000, 1038, 0);
t.ok(cl2.warn != null, 'warn still active at 20 s below');
let cl3 = spike_sample(tr, bq, 6, 49000, 1048, 0);
t.eq(cl3.warn, null, 'warn cleared after 30 s below');

// Delay spike on Best effort (> 30 ms for 3 samples) and backlog (> 0.5 * mem_limit)
let tr2 = sqm.create_tracker();
for (let i = 0; i < 3; i++) {
	let q = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
	q.tins[1].avg_ms = 35.0;
	q.tins[1].sent_bytes += i * 1000;
	q.bytes += i * 1000;
	let r = sqm.step(tr2, q, qu0, queue, cfg, 1000 + i * 2000, 1000 + i * 2);
	if (i < 2) t.eq(r.warn, null, 'delay hit ' + (i + 1) + ' no warn');
	else t.ok(r.warn && r.warn.kind == 'delay', 'delay hit 3 triggers warn');
}

let tr_bl = sqm.create_tracker();
for (let i = 0; i < 3; i++) {
	let q = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
	q.backlog = 3000000;
	q.bytes += i * 1000;
	let r = sqm.step(tr_bl, q, qu0, queue, cfg, 1000 + i * 2000, 1000 + i * 2);
	if (i < 2) t.eq(r.warn, null, 'backlog hit ' + (i + 1) + ' no warn');
	else t.ok(r.warn && r.warn.kind == 'backlog', 'backlog > 0.5 * mem_limit triggers warn');
}

// Saturation: > 95% of 200 Mbit/s (> 190 Mbit/s) for 30 s
let tr3 = sqm.create_tracker();
let sat_bytes = 0;
let sat_q0 = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
sqm.step(tr3, sat_q0, qu0, queue, cfg, 0, 1000);
for (let i = 1; i <= 4; i++) {
	// 10 s steps, 245,000,000 bytes per 10s = 196 Mbit/s (> 95% of 200 Mbit/s)
	sat_bytes += 245000000;
	let q = sqm.parse_tc_json(fs.readfile(F + 'cake-down.json'));
	q.bytes = sat_q0.bytes + sat_bytes;
	let sr = sqm.step(tr3, q, qu0, queue, cfg, i * 10000, 1000 + i * 10);
	if (i < 4) t.ok(!sr.dirs.down.saturated, 'not saturated before 30 s at i=' + i);
	else t.ok(sr.dirs.down.saturated, 'saturated after 30 s above 95%');
}

// History 10m and 24h
let h10 = sqm.history_answer(tr3, '10m', 1040);
t.eq(h10.range, '10m', '10m range');
t.ok(length(h10.points) >= 4, '10m points recorded');
let h24 = sqm.history_answer(tr3, '24h', 1040);
t.eq(h24.range, '24h', '24h range');
t.ok(length(h24.points) >= 1, '24h bucket recorded');
t.eq(sqm.history_answer(tr3, 'bad', 1040).error, 'invalid', 'invalid range rejected');

// ---- 3. Tile answer --------------------------------------------------------

let tile_off = sqm.tile({ enabled: false }, null);
t.eq(tile_off.state, 'off', 'tile off state');
t.eq(tile_off.note, 'SQM is off', 'tile off note');

let last_test = { id: '0123456789abcdef', at: 1797206400, grade: 'A', added_ms: 4.0 };
let tile_ok = sqm.tile(n1, last_test);
t.eq(tile_ok.v, 1, 'tile v=1');
t.eq(tile_ok.title, 'Queue (SQM)', 'tile title');
t.eq(tile_ok.page, 'admin/insights/sqm', 'tile page');
t.eq(tile_ok.state, 'ok', 'tile state ok');
t.eq(tile_ok.note, 'cake · diffserv4', 'tile note');
t.eq(tile_ok.items[0].max, 200000000, 'tile download max');
t.ok(!tile_ok.items[0].rate, 'tile download max has no rate');
t.eq(tile_ok.items[2].label, 'Delay', 'tile delay item');
t.eq(tile_ok.items[2].value, 4.0, 'tile delay = max busiest tin avg_ms');
t.eq(tile_ok.items[3].rate, true, 'drops rate true');
t.eq(tile_ok.items[5].text, 'A · +4 ms · 14 Dec', 'last test text');

// ---- 4. Ping, grades, validation, gateway, merge --------------------------

let pr = sqm.parse_ping(fs.readfile(F + 'ping-ok.txt'));
t.eq(length(pr.rtts), 10, '10 ping RTTs parsed');
t.eq(pr.median_ms, 8.11, 'ping median');
t.eq(pr.p90_ms, 9.15, 'ping p90');
t.eq(pr.loss_pct, 0.0, 'ping loss');

let PP = { ping: '/bin/ping', uclient_fetch: '/bin/uclient-fetch' };
t.eq(join(' ', sqm.test_argvs(PP, '192.0.2.1', null, null, null, false).ping), '/bin/ping -c 50 -i 0.2 -W 1 192.0.2.1', 'iputils ping: 50 at 0.2 s');
t.eq(join(' ', sqm.test_argvs(PP, '192.0.2.1', null, null, null, true).ping), '/bin/ping -c 10 -i 1 -W 1 192.0.2.1', 'busybox ping: whole-second interval');

let th = { a: 5, b: 30, c: 60, d: 200 };
t.eq(sqm.grade_added(4.9, th), 'A', 'grade A');
t.eq(sqm.grade_added(5.0, th), 'B', 'grade B lower bound');
t.eq(sqm.grade_added(29.9, th), 'B', 'grade B upper bound');
t.eq(sqm.grade_added(30.0, th), 'C', 'grade C');
t.eq(sqm.grade_added(59.9, th), 'C', 'grade C upper');
t.eq(sqm.grade_added(60.0, th), 'D', 'grade D');
t.eq(sqm.grade_added(199.9, th), 'D', 'grade D upper');
t.eq(sqm.grade_added(200.0, th), 'F', 'grade F');

let sc = sqm.score_test({ median_ms: 8 }, { p90_ms: 14 }, { p90_ms: 19 }, th);
t.eq(sc.added_ms, 11.0, 'worse of down/up added latency');
t.eq(sc.grade, 'B', '11 ms is grade B');

t.eq(sqm.valid_iface('pppoe-wan'), 'pppoe-wan', 'valid iface');
t.eq(sqm.valid_iface('eth0;id'), null, 'reject shell chars in iface');
t.eq(sqm.valid_iface('too_long_interface_name'), null, 'reject >15 chars');
t.eq(sqm.valid_url('https://sin-speed.hetzner.com/1GB.bin'), 'https://sin-speed.hetzner.com/1GB.bin', 'valid https url');
t.eq(sqm.valid_url('ftp://192.0.2.1/file'), null, 'reject non-http(s) url');
t.eq(sqm.valid_url('https://user@192.0.2.1/a'), null, 'reject userinfo');
t.eq(sqm.valid_target('198.51.100.1'), '198.51.100.1', 'valid IPv4 target');
t.eq(sqm.valid_target('2001:db8::1'), '2001:db8::1', 'valid IPv6 target');
t.eq(sqm.valid_target('bad target!'), null, 'reject invalid target');

let gw = sqm.resolve_wan_gateway({
	interface: [
		{ interface: 'lan', l3_device: 'br-lan', route: [] },
		{ interface: 'wan', l3_device: 'pppoe-wan', route: [ { target: '0.0.0.0', mask: 0, nexthop: '198.51.100.1' } ] }
	]
}, 'pppoe-wan');
t.eq(gw, '198.51.100.1', 'WAN gateway resolved');

// ---- 5. sqmd service lifecycle & test rate limit --------------------------

let now_s = 10000;
let now_ms_val = 10000000;
let launched = [];
let published = {}, synced = [], commits = [];
let cfg_store = {
	sqm: { q1: { '.type': 'queue', enabled: '1', interface: 'pppoe-wan', download: '200000', upload: '50000', qdisc: 'cake', script: 'piece_of_cake.qos', linklayer: 'ethernet', overhead: '44' } },
	vantage_addons: { common: { '.type': 'common', viewer_ttl: '60', low_power: 'auto' }, sqm: { '.type': 'sqm', test_target: '', test_down_url: 'https://sin-speed.hetzner.com/1GB.bin', test_up_url: '' } },
	vantage_theme: {}
};
let uci_stub = () => ({
	load: () => true,
	get: (c, s, o) => (o == null) ? cfg_store[c]?.[s]?.['.type'] : cfg_store[c]?.[s]?.[o],
	get_all: (c, s) => cfg_store[c]?.[s],
	set: (c, s, o, val) => { cfg_store[c] ??= {}; if (val == null) cfg_store[c][s] = { '.type': o }; else cfg_store[c][s][o] = val; return true; },
	commit: (c) => push(commits, c),
	foreach: (c, typ, cb) => { for (let k, sec in cfg_store[c] ?? {}) if (sec['.type'] == typ) cb(sec); }
});
let ubus_stub = {
	publish: (n, m) => { published[n] = m; return { name: n }; },
	call: (o, m, a) => {
		if (o == 'network.interface' && m == 'dump')
			return { interface: [ { interface: 'wan', l3_device: 'pppoe-wan', route: [ { target: '0.0.0.0', mask: 0, nexthop: '198.51.100.1' } ] } ] };
		if (o == 'vantage.netd' && m == 'sync_now')
			push(synced, a);
		return null;
	}
};
let timers = [];
let uloop_stub = {
	timer: (ms, cb) => {
		let tm = { ms, cb };
		tm.set = (x) => { tm.ms = x; };
		tm.cancel = () => { tm.ms = null; };
		push(timers, tm);
		return tm;
	}
};
let run_dir = T + '/sqmd-run';
let sync_dir = T + '/sync-run';
let d_tc_bytes = 482000000;
let d_inst = sqmd.start({
	paths: { ...sqmd.PATHS, run: run_dir, sync_run: sync_dir, sqm_run: F + 'cake-down.json' },
	ubus: ubus_stub,
	uloop: uloop_stub,
	uci: uci_stub,
	now: () => now_s,
	now_ms: () => now_ms_val,
	read_tc: (iface) => {
		let q = sqm.parse_tc_json(fs.readfile(F + (substr(iface, 0, 4) == 'ifb4' ? 'cake-down.json' : 'cake-up.json')));
		if (substr(iface, 0, 4) == 'ifb4') q.bytes = d_tc_bytes;
		return q;
	},
	launch_worker: (id) => { push(launched, id); return 0; }
});

t.ok(published['luci.vantage.sqm'] && published['vantage.tile.sqm'], 'sqmd publishes both ubus objects');
let st_ans = published['luci.vantage.sqm'].status.call({ args: {} });
t.eq(st_ans.v, 1, 'status v=1');
t.eq(st_ans.sqm_installed, true, 'sqm_installed');
t.eq(length(st_ans.queues), 1, '1 queue');

// set_test rejects invalid URL and accepts valid
t.eq(published['luci.vantage.sqm'].set_test.call({ args: { down_url: 'javascript:alert(1)' } }).error, 'invalid', 'bad url rejected');
let set_ok = published['luci.vantage.sqm'].set_test.call({ args: { target: '198.51.100.1', down_url: 'https://198.51.100.10/1GB.bin', up_url: 'https://198.51.100.10/up' } });
t.eq(set_ok.ok, true, 'set_test accepted');
t.eq(commits, [ 'vantage_addons' ], 'committed vantage_addons');

// test_start launches worker and enforces 10-min rate limit
fs.writefile(run_dir + '/0123456789abcdef.req', '{}');
fs.writefile(run_dir + '/0123456789abcdef.state', '{}');
let ts1 = published['luci.vantage.sqm'].test_start.call({ args: {} });
t.eq(length(filter(fs.lsdir(run_dir), (f) => index(f, '0123456789abcdef') == 0)), 0, 'files of the test before are gone');
t.ok(sqm.valid_test_id(ts1.id), 'test_start returns 16-hex id');
t.eq(length(launched), 1, 'worker launched once');
let req_saved = json(fs.readfile(run_dir + '/' + ts1.id + '.req'));
t.eq(req_saved.target, '198.51.100.1', 'req file has target');

// Simulate worker completion
fs.writefile(run_dir + '/' + ts1.id + '.state', sprintf('%J\n', {
	v: 1, id: ts1.id, state: 'done', phase: 'done', elapsed_s: 20,
	result: { id: ts1.id, at: now_s, target: '198.51.100.1', mode: 'load', idle: { median_ms: 8.1, p90_ms: 9.2 }, down: { p90_ms: 12.1, rate_bps: 192000000 }, added_ms: 4.0, grade: 'A', settings: req_saved.settings }
}));
d_inst.check_active_test();
t.eq(length(published['luci.vantage.sqm'].tests.call({ args: {} }).tests), 1, 'finished test recorded');
t.ok(fs.access(sync_dir + '/out/sqm-tests.json'), 'sync outbox written');
t.eq(synced[0].blob, 'sqm-tests', 'sync_now triggered for sqm-tests');

// Rate limited within 10 min
now_s += 120;
let ts2 = published['luci.vantage.sqm'].test_start.call({ args: {} });
t.eq(ts2.error, 'rate', 'refused within 10 min');

// ---- 6. Real worker test: argv, upload file cleanup, hung fetch killed ------

let wdir = T + '/worker';
let bin_dir = T + '/fakebin';
fs.mkdir(wdir, 0700);
fs.mkdir(bin_dir, 0700);

let argv_log = wdir + '/argv.log';
// Fake ping: checks argv, prints 3 RTT lines quickly
fs.writefile(bin_dir + '/ping', sprintf('#!/bin/sh\necho "ping $*" >> "%s"\necho "64 bytes from 198.51.100.1: seq=0 ttl=64 time=8.0 ms"\necho "64 bytes from 198.51.100.1: seq=1 ttl=64 time=8.2 ms"\necho "64 bytes from 198.51.100.1: seq=2 ttl=64 time=8.5 ms"\necho "0%% packet loss"\n', argv_log));
fs.chmod(bin_dir + '/ping', 0755);

// Fake uclient-fetch: records argv and upload.bin presence, then hangs (sleep 30) so worker MUST kill it
let hung_pid_file = wdir + '/hung.pids';
fs.writefile(bin_dir + '/uclient-fetch', sprintf('#!/bin/sh\necho "fetch $*" >> "%s"\necho "$$" >> "%s"\nif [ -f "%s/upload.bin" ]; then echo "upload_present" >> "%s"; fi\nexec sleep 30\n', argv_log, hung_pid_file, wdir, argv_log));
fs.writefile(bin_dir + '/curl', sprintf('#!/bin/sh\necho "curl $*" >> "%s"\necho "$$" >> "%s"\nif [ -f "%s/upload.bin" ]; then echo "upload_present" >> "%s"; fi\nexec sleep 30\n', argv_log, hung_pid_file, wdir, argv_log));
fs.chmod(bin_dir + '/uclient-fetch', 0755);
fs.chmod(bin_dir + '/curl', 0755);

// Fake tc: serves cake-down.json
fs.writefile(bin_dir + '/tc', sprintf('#!/bin/sh\necho "tc $*" >> "%s"\ncat "%s"\n', argv_log, fs.getcwd() + '/' + F + 'cake-down.json'));
fs.chmod(bin_dir + '/tc', 0755);

let wid = 'abcdef0123456789';
fs.writefile(wdir + '/' + wid + '.req', sprintf('%J\n', {
	id: wid,
	at: 1797206400,
	target: '198.51.100.1',
	down_url: 'https://198.51.100.10/1GB.bin',
	up_url: 'https://198.51.100.10/upload',
	iface: 'pppoe-wan',
	ifb: 'ifb4pppoe-wan',
	settings: { download: 200000, upload: 50000, overhead: 44, linklayer: 'ethernet', script: 'piece_of_cake.qos' },
	thresholds: { a: 5, b: 30, c: 60, d: 200 }
}));

let seq_pid = 0;
let queue_cbs = [];
let loop_done = false;
let worker_uloop = {
	init: () => true,
	end: () => { loop_done = true; },
	timer: (ms, cb) => ({ ms, cb, cancel: () => {} }),
	process: (cmd, args, env, cb) => {
		if (index(cmd, 'uclient-fetch') >= 0 || index(cmd, 'curl') >= 0) {
			let pf = wdir + '/bg-' + (++seq_pid) + '.pid';
			system([ '/bin/sh', '-c', 'pf="$1"; shift; "$@" </dev/null >/dev/null 2>&1 & echo $! > "$pf"', 'sh', pf, cmd, ...args ]);
			let bpid = int(trim(fs.readfile(pf, 64) ?? '0'));
			fs.unlink(pf);
			return { pid: () => bpid };
		}
		// Ping wrapper: run synchronously then queue completion callback
		push(queue_cbs, () => {
			let rc = system([ cmd, ...args ]);
			cb(rc);
		});
		return { pid: () => 0 };
	},
	run: () => {
		while (!loop_done && length(queue_cbs)) {
			let fn = shift(queue_cbs);
			fn();
		}
	}
};

let rc_w = sqm_test.run_worker([ wid ], {
	run: wdir,
	sh: '/bin/sh',
	ping: bin_dir + '/ping',
	uclient_fetch: bin_dir + '/uclient-fetch',
	curl: bin_dir + '/curl',
	tc: bin_dir + '/tc',
	tc_alt: bin_dir + '/tc',
	kill: '/bin/kill'
}, worker_uloop, { upload_bytes: 65536, phase_timeout_ms: 5000, deadline_ms: 20000 });

t.eq(rc_w, 0, 'worker exited cleanly');
t.ok(!fs.access(wdir + '/upload.bin'), 'upload file deleted after test');

let wstate = json(fs.readfile(wdir + '/' + wid + '.state'));
t.eq(wstate.state, 'done', 'worker state is done');
t.eq(wstate.result.grade, 'A', 'worker graded result');
t.ok(wstate.result.down && wstate.result.up, 'worker ran both download and upload');

let alog = fs.readfile(argv_log);
t.ok(index(alog, 'ping -c 50 -i 0.2 -W 1 198.51.100.1') >= 0, 'pinned ping argv');
t.ok(index(alog, 'fetch -q -O /dev/null -T 15 https://198.51.100.10/1GB.bin') >= 0, 'pinned download fetch argv');
t.ok(index(alog, 'curl -s -m 15 --data-binary @' + wdir + '/upload.bin -o /dev/null https://198.51.100.10/upload -o /dev/null https://198.51.100.10/upload') >= 0, 'pinned upload curl argv');
t.ok(index(alog, 'upload_present') >= 0, 'upload file existed during upload phase');

// Confirm hung uclient-fetch children were killed
let hpids = split(trim(fs.readfile(hung_pid_file) ?? ''), '\n');
t.eq(length(hpids), 5, '3 down + 2 up fetches started');
for (let p in hpids) {
	let stp = fs.readfile('/proc/' + p + '/stat');
	t.ok(!stp || index(stp, ') Z ') >= 0, 'hung fetch pid ' + p + ' killed');
}

t.done();
