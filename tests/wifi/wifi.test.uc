'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as nl from 'vantage.addons.wifi.nl';
import * as aps from 'vantage.addons.wifi.aps';
import * as walk from 'vantage.addons.wifi.walk';
import * as apscan from 'vantage.addons.wifi.apscan';
import * as core from 'vantage.addons.wifi.core';

const T = getenv('VX_TMP') || '/tmp';
const F = 'tests/wifi/fixtures/';

let wireless_fix = json(fs.readfile(F + 'wireless-status.json'));
let ifaces_fix = json(fs.readfile(F + 'nl-interfaces.json'));
let wiphy_fix = json(fs.readfile(F + 'nl-wiphy.json'));
let sta_t1 = json(fs.readfile(F + 'nl-stations-t1.json'));
let sta_t2 = json(fs.readfile(F + 'nl-stations-t2.json'));
let sv_t1 = json(fs.readfile(F + 'nl-survey-t1.json'));
let sv_t2 = json(fs.readfile(F + 'nl-survey-t2.json'));
let scan_fix = json(fs.readfile(F + 'nl-scan.json'));
let aps_fix = json(fs.readfile(F + 'aps-report.json'));

// ---- AC 1: station delta retries_pct & gen decoding -------------------------
let s1_t1 = nl.parse_stations(sta_t1['phy1-ap0']);
let s1_t2 = nl.parse_stations(sta_t2['phy1-ap0']);
t.eq(length(s1_t1), 3, 'three stations parsed on 5G');
t.eq([ s1_t1[0].gen, s1_t1[1].gen, s1_t1[2].gen ], [ 6, 5, 7 ], 'Wi-Fi gen HE=6 VHT=5 EHT=7');
let s0_t1 = nl.parse_stations(sta_t1['phy0-ap0']);
t.eq(s0_t1[0].gen, 4, 'Wi-Fi gen HT=4');

// Δtx_packets = 1000, Δtx_retries = 180 -> 18 %
let d_18 = nl.station_deltas({ t: 1000, ...s1_t1[0] }, { t: 1000, ...s1_t1[0] }, { t: 1010, ...s1_t2[0] });
t.eq(d_18.retries_pct, 18.0, 'AC1: 180/1000 retries -> 18%');
t.eq(d_18.failed_pct, 1.0, '10/1000 failed -> 1%');
t.eq(d_18.airtime_pct, 10.0, '1s duration over 10s -> 10% airtime');
t.eq(d_18.rate, { rx: 800000, tx: 1600000 }, 'byte deltas -> bit/s');

// Δtx_packets = 30 (< 50) -> retries_pct null
let d_30 = nl.station_deltas({ t: 1000, ...s1_t1[1] }, { t: 1000, ...s1_t1[1] }, { t: 1010, ...s1_t2[1] });
t.eq(d_30.retries_pct, null, 'AC1: < 50 packets -> null retries_pct');
t.eq(d_30.failed_pct, null, 'AC1: < 50 packets -> null failed_pct');

// Counter reset -> null, never negative
let d_rst = nl.station_deltas({ t: 1000, ...s1_t2[0] }, { t: 1000, ...s1_t2[0] }, { t: 1010, ...s1_t1[0] });
t.eq([ d_rst.retries_pct, d_rst.airtime_pct, d_rst.rate ], [ null, null, null ], 'counter reset gives null');

// ---- AC 2: survey deltas & reset -------------------------------------------
let sv0_1 = nl.parse_survey(sv_t1['phy0-ap0']);
let sv0_2 = nl.parse_survey(sv_t2['phy0-ap0']);
let sv_ok = nl.survey_deltas(sv0_1, sv0_2);
t.eq(sv_ok, { busy_pct: 25.0, tx_pct: 10.0 }, 'AC2: survey busy_pct=25, tx_pct=10');

let sv1_1 = nl.parse_survey(sv_t1['phy1-ap0']);
let sv1_2 = nl.parse_survey(sv_t2['phy1-ap0']);
let sv_rst = nl.survey_deltas(sv1_1, sv1_2);
t.eq(sv_rst, { busy_pct: null, tx_pct: null }, 'AC2: survey counter reset gives null');

// ---- AC 3: keys dropped at source ------------------------------------------
let red = nl.reduce_wireless(wireless_fix);
let red_txt = sprintf('%J', red);
t.ok(index(red_txt, 'SUPER_SECRET_PASSPHRASE') < 0 && index(red_txt, 'ANOTHER_SECRET_VALUE') < 0, 'AC3: reduce_wireless strips keys');

// ---- AC 4: aps adapter -----------------------------------------------------
let ap_res = aps.adapt(aps_fix, {}, 1000, { weak_dbm: -72, retries_warn: 15 });
t.eq(length(ap_res.radios), 3, 'two ok radios on ap-hall + one offline radio on ap-loft');
t.eq(ap_res.radios[2].ap_state, 'offline', 'AC4: offline AP yields ap_state offline');
t.eq(ap_res.radios[2].clients, 0, 'AC4: offline AP has 0 clients');
t.eq(length(ap_res.stations), 2, 'AC4: two stations from ok AP');
t.eq([ ap_res.stations[0].source, ap_res.stations[0].retries_pct ], [ 'ap', null ], 'AC4: AP station source=ap, retries_pct=null');

// ---- AC 5: walk measurement rules ------------------------------------------
let w = walk.create_walk();
walk.start_walk(w, { room: 'room-1', mac: '02:00:5e:00:53:0a', band: '5g', host: 'router', ifname: 'phy1-ap0', channel: 36, source: 'local', n: 10, now: 1000 });
// inactive_ms = 3000 rejected
let r_idle = walk.step_walk(w, { source: 'local', host: 'router', band: '5g', signal: -60, inactive_ms: 3000 }, 1001);
t.eq(r_idle.waiting, true, 'AC5: inactive_time 3000ms not accepted');
t.eq(length(w.readings), 0, 'AC5: reading count stays 0');
// 10 readings [-60..-69] -> median -64.5, verdict good
for (let i = 0; i < 10; i++) {
	let sig = -60 - i;
	walk.step_walk(w, { source: 'local', host: 'router', band: '5g', signal: sig, inactive_ms: 100, tx_rate: 866700, tx_packets: 1000 + i * 20, tx_retries: 10 + i * 2 }, 1002 + i);
}
t.eq(w.state, 'done', 'AC5: walk completes at 10 readings');
t.eq(w.result.median, -64.5, 'AC5: median of [-60..-69] is -64.5');
t.eq(walk.verdict(w.result.median, {}), 'good', 'AC5: -64.5 is good');

// Band change once restarts, twice yields error: moved
let w_mv = walk.create_walk();
walk.start_walk(w_mv, { room: 'room-1', mac: '02:00:5e:00:53:0a', band: '5g', host: 'router', ifname: 'phy1-ap0', channel: 36, source: 'local', n: 5, now: 2000 });
t.eq(walk.step_walk(w_mv, { source: 'local', host: 'router', band: '2g', signal: -58, inactive_ms: 100 }, 2001).restarted, true, 'AC5: first band change restarts');
t.eq(walk.step_walk(w_mv, { source: 'local', host: 'router', band: '5g', signal: -60, inactive_ms: 100 }, 2002).error, 'moved', 'AC5: second band change gives error moved');

// 30s idle -> no_readings
let w_nr = walk.create_walk();
walk.start_walk(w_nr, { room: 'room-1', mac: '02:00:5e:00:53:0a', band: '5g', host: 'router', ifname: 'phy1-ap0', channel: 36, source: 'local', n: 5, now: 3000 });
t.eq(walk.step_walk(w_nr, { source: 'local', host: 'router', band: '5g', signal: -60, inactive_ms: 2500 }, 3030).error, 'no_readings', '30s inactive gives no_readings');

// ---- AC 6: all 6 advice table rows -----------------------------------------
let adv_cfg = { walk_good: -67, retries_warn: 15 };
t.eq(walk.advice_for({ results: { '5g': { median: -58, retries_pct: 5, channel: 36 } } }, adv_cfg, 'Harbor-2G').kind, 'fast_5g', 'AC6: fast_5g');
t.eq(walk.advice_for({ results: { '5g': { median: -71, retries_pct: 4 }, '2g': { median: -61, retries_pct: 4 } } }, adv_cfg, 'Harbor-2G').kind, 'use_2g', 'AC6: use_2g');
t.eq(walk.advice_for({ results: { '5g': { median: -74 }, '2g': { median: -72 } } }, adv_cfg, 'Harbor-2G').kind, 'both_weak', 'AC6: both_weak');
t.eq(walk.advice_for({ results: { '5g': { median: -60, retries_pct: 22, channel: 36 } } }, adv_cfg, 'Harbor-2G').kind, 'high_retries', 'AC6: high_retries');
t.eq(walk.advice_for({ results: { '5g': { median: -72 } } }, adv_cfg, 'Harbor-2G').kind, 'measure_other', 'AC6: measure_other');
t.eq(walk.advice_for({ results: {} }, adv_cfg, 'Harbor-2G').kind, 'unmeasured', 'AC6: unmeasured');

// ---- AC 7, 8, 9 & full core integration ------------------------------------
let cur_time = 1000;
let cur_sta = sta_t1, cur_sv = sv_t1, scan_reqs = 0;
let outbox_data = {};
let inbox_data = {};
let sync_pulled_cb = null;

let nl_stub = {
	const: {
		NLM_F_DUMP: 0x300,
		NL80211_CMD_GET_WIPHY: 1,
		NL80211_CMD_GET_INTERFACE: 5,
		NL80211_CMD_GET_STATION: 17,
		NL80211_CMD_GET_SCAN: 32,
		NL80211_CMD_TRIGGER_SCAN: 33,
		NL80211_CMD_GET_SURVEY: 50,
		NL80211_IFTYPE_AP: 3,
		NL80211_CHAN_WIDTH_20: 1,
		NL80211_CHAN_WIDTH_80: 3
	},
	request: (cmd, flags, msg) => {
		if (cmd == 1) return wiphy_fix;
		if (cmd == 5) return ifaces_fix;
		if (cmd == 17) return cur_sta[msg?.dev] ?? [];
		if (cmd == 50) return cur_sv[msg?.dev] ?? [];
		if (cmd == 32) return scan_fix[msg?.dev] ?? [];
		if (cmd == 33) { scan_reqs++; return true; }
		return null;
	}
};

let net_dir = T + '/net';
fs.mkdir(net_dir);
for (let ifn in [ 'phy0-ap0', 'phy1-ap0' ]) {
	fs.mkdir(net_dir + '/' + ifn);
	fs.mkdir(net_dir + '/' + ifn + '/statistics');
	fs.writefile(net_dir + '/' + ifn + '/statistics/rx_bytes', '1000000');
	fs.writefile(net_dir + '/' + ifn + '/statistics/tx_bytes', '2000000');
}

let wifi_dir = T + '/wifi1';
let timers = [];
function make_ctx() {
	return {
		now: () => cur_time,
		config: () => ({ enabled: '1', idle_every: '60', view_every: '10', weak_dbm: '-72', retries_warn: '15', use_aps: '1' }),
		viewer: () => null,
		viewing: () => true,
		low_power: () => false,
		identity: {
			device: (mac) => (mac == '00:00:5e:00:53:01') ? { name: 'Living room TV', src: 'alias' } : null,
			name: () => null
		},
		ubus: {
			call: (obj, m) => {
				if (obj == 'network.wireless' && m == 'status') return wireless_fix;
				if (obj == 'vantage.collector' && m == 'report') return aps_fix;
				return null;
			}
		},
		uloop: {
			timer: (ms, cb) => {
				let tm = { ms, cb };
				// like uloop: cancel() frees the timer, a later set() crashes
				tm.set = (x) => { if (tm.freed) die('set() on a cancelled timer'); tm.ms = x; };
				tm.cancel = () => { tm.ms = null; tm.freed = true; };
				push(timers, tm);
				return tm;
			}
		},
		sync: {
			inbox: (b) => inbox_data[b] ?? null,
			outbox: (b, d) => { outbox_data[b] = d; return true; },
			push_now: () => true,
			on_pulled: (b, cb) => { if (b == 'wifi-rooms') sync_pulled_cb = cb; },
			status: () => ({ v: 1, enabled: true, last_ok: 990, blobs: { 'wifi-rooms': { pushed: 990 } } })
		}
	};
}

let inst = core.create(make_ctx(), { nl80211: nl_stub, paths: { run: wifi_dir, rooms: wifi_dir + '/rooms.json', net: net_dir } });
let m = inst.methods;

// Second sample 10 s later
cur_time = 1010;
cur_sta = sta_t2;
cur_sv = sv_t2;
inst.sample_local();
inst.sample_aps();

let r_st = m.status.call({ args: {} });
t.eq(r_st.sources, { nl80211: true, survey: true, aps: 'ok' }, 'status sources');

let r_rad = m.radios.call({ args: {} });
t.eq(length(r_rad.radios), 5, '2 local + 3 AP radios');
t.eq([ r_rad.radios[0].band, r_rad.radios[1].band ], [ '2g', '5g' ], 'local radios ordered 2g then 5g');

let r_stas = m.stations.call({ args: {} });
t.eq(r_stas.total, 6, '4 local + 2 AP stations');
let r_stas_5g = m.stations.call({ args: { band: '5g', host: 'router' } });
t.eq(r_stas_5g.total, 3, 'filtered stations band=5g host=router');

let r_one = m.station.call({ args: { mac: '02:00:5e:00:53:0a' } });
t.eq(r_one.station.retries_pct, 18.0, 'station detail retries_pct=18');
t.eq(m.station.call({ args: { mac: 'bad' } }), { error: 'invalid' }, 'station invalid mac');

// AC 8: Channels hints + no BSSIDs in neighbours
let r_ch2 = m.channels.call({ args: { band: '2g' } });
let co_hints = filter(r_ch2.hints, (h) => h.kind == 'cochannel');
t.eq(length(co_hints), 1, 'AC8: cochannel hint on channel 6');
t.eq(co_hints[0].args.ch, 6, 'AC8: cochannel ch=6');
t.eq(length(r_ch2.neighbours), 3, 'AC8: own BSSID excluded from neighbours');
let ch_json = sprintf('%J', r_ch2);
t.ok(index(ch_json, '02:00:5e:99:') < 0 && index(ch_json, '"bssid"') < 0, 'AC8: neighbour list never contains a BSSID');

// AC 9: Scan refused for AP radios, rate-limited to 60s for local radios
t.eq(m.scan.call({ args: { radio: 'ap:0:radio0' } }), { error: 'invalid' }, 'AC9: scan refused for AP radio');
t.eq(m.scan.call({ args: { radio: 'router:radio0' } }), { ok: true }, 'AC9: first local scan succeeds');
t.eq(m.scan.call({ args: { radio: 'router:radio0' } }), { error: 'busy' }, 'AC9: second local scan within 60s returns busy');
cur_time = 1075;
t.eq(m.scan.call({ args: { radio: 'router:radio0' } }), { ok: true }, 'AC9: local scan allowed after 60s');

// Room CRUD + validation + AC 7 sync restore
t.eq(m.room_add.call({ args: { name: 'Bad\u202eName' } }), { error: 'invalid' }, 'rejects bidi control chars');
let added = m.room_add.call({ args: { name: 'Kitchen' } });
t.ok(added.id != null, 'room_add returns id');
t.eq(m.room_add.call({ args: { name: 'kitchen' } }), { error: 'invalid' }, 'rejects duplicate room name');
t.eq(m.room_rename.call({ args: { id: added.id, name: 'Dining room' } }), { ok: true }, 'room_rename ok');
t.ok(outbox_data['wifi-rooms'] != null, 'wifi-rooms written to outbox');

// A measurement through RPC and its timer, again after a cancel
let wk = { mac: '02:00:5e:00:53:0a', room: added.id, n: 3 };
for (let round in [ 1, 2 ]) {
	t.eq(m.walk_start.call({ args: wk }), { ok: true }, 'walk_start ' + round);
	let live = filter(timers, (x) => x.cb == inst.poll_walk_tick && !x.freed);
	t.eq(length(live), 1, 'one live walk timer ' + round);
	live[0].cb();
	t.eq(m.walk_status.call({ args: {} }).state, 'measuring', 'still measuring after a tick ' + round);
	t.eq(m.walk_cancel.call({ args: {} }), { ok: true }, 'walk_cancel ' + round);
}

// AC 7: Simulate daemon restart restoring from sync inbox
inbox_data['wifi-rooms'] = { v: 1, blob: 'wifi-rooms', router: 'r1', at: 1070, data: outbox_data['wifi-rooms'] };
let wifi_dir2 = T + '/wifi2';
let inst2 = core.create(make_ctx(), { nl80211: nl_stub, paths: { run: wifi_dir2, rooms: wifi_dir2 + '/rooms.json', net: net_dir } });
let r_restored = inst2.methods.rooms.call({ args: {} });
t.eq(length(r_restored.rooms), 1, 'AC7: restored 1 room from sync inbox');
t.eq(r_restored.rooms[0].name, 'Dining room', 'AC7: restored room name matches');

// AC 3: Grep ALL method answers for any Wi-Fi secret key
let all_answers = sprintf('%J', [
	r_st, r_rad, r_stas, r_one, r_ch2,
	m.channels.call({ args: { band: '5g' } }),
	m.rooms.call({ args: {} }),
	m.walk_status.call({ args: {} })
]);
t.ok(index(all_answers, 'SUPER_SECRET_PASSPHRASE') < 0 && index(all_answers, 'ANOTHER_SECRET_VALUE') < 0, 'AC3: no secret key in any method reply');

// Also verify mod/wifi.uc loads cleanly via require()
let mod_wifi = require('vantage.addons.mod.wifi');
let mod_inst = mod_wifi.init(make_ctx());
t.ok(mod_inst.objects['luci.vantage.wifi'] != null, 'mod/wifi.uc publishes luci.vantage.wifi');

// All-AP scan: one request at a time, retries where a channel is shared
let M = '02:00:5e:00:53:0a', A = '02:00:5e:00:53:a1', B = '02:00:5e:00:53:b1', C2 = '02:00:5e:00:53:a2';
let tg = apscan.targets_of([
	{ host: 'router', band: '5g', channel: 149, bssid: A, ssid: 'Harbor' },
	{ host: 'ap2', band: '5g', channel: 149, bssid: B, ssid: 'Harbor' },
	{ host: 'router', band: '2g', channel: 1, bssid: C2, ssid: 'Harbor' },
	{ host: 'router', band: '2g', channel: 1, bssid: '02:00:5e:00:53:a3', ssid: 'Guest' }
], [ 'Harbor' ]);
t.eq(length(tg), 3, 'scan: other networks left out');
let sc = apscan.create(M, tg), nid = 0, rq, sent = {};
while ((rq = apscan.next(sc, ++nid)) != null) {
	sent[rq.ch] = (sent[rq.ch] ?? 0) + 1;
	apscan.report(sc, { id: rq.id - 1, mac: M, bssid: A, rcpi: 200, mode: 0 });   // stale id
	if (rq.ch == 149)
		apscan.report(sc, { id: rq.id, mac: M, bssid: (sent[149] == 3) ? A : B, rcpi: (sent[149] == 3) ? 66 : 78, mode: 0 });
	else
		apscan.report(sc, { id: rq.id, mac: M, bssid: C2, rcpi: 90, mode: 0 });
}
t.eq(sent, { '149': 4, '1': 2 }, 'scan: shared channel retried, then stops');
t.eq(sc.state, 'done', 'scan: done');
t.eq(map(apscan.results(sc), (r) => r.dbm), [ -77.0, -71.0, -65.0 ], 'scan: median dBm per access point');
let sx = apscan.create(M, tg);
for (let i = 1; i <= 3; i++) { apscan.next(sx, i); apscan.timeout(sx); }
t.eq(sx.state, 'no_answer', 'scan: silent phone gives up');
let su = apscan.create(M, tg);
apscan.next(su, 1); apscan.report(su, { id: 1, mac: M, err: 'unsupported' });
t.eq(su.state, 'unsupported', 'scan: no 802.11k');
let srm = { rooms: [ { id: 'room-1', name: 'X', results: {} } ] };
t.ok(walk.record_scan(srm, 'room-1', { at: 5, aps: apscan.results(sc), on: 'ap2', on_band: '5g' }), 'scan recorded');
t.eq(walk.normalize_store(srm).rooms[0].scan.aps[1].host, 'ap2', 'scan survives the store');

// devices that left are forgotten: the window after a minute, the rest after a day
{
	let c9 = core.create(make_ctx(), { nl80211: nl_stub, paths: { run: wifi_dir, rooms: wifi_dir + '/rooms.json', net: net_dir } });
	let st9 = c9._st ? c9._st() : c9.st;
	cur_time = 5000;
	c9.sample_local();
	let gone = '02:00:5e:00:53:7f';
	st9.sta_win[gone] = [ { t: 4000 } ];
	st9.sta_hist[gone] = { seen: 4000, live: [] };
	cur_time = 5010;
	c9.sample_local();
	t.ok(!st9.sta_win[gone] && st9.sta_hist[gone] && length(keys(st9.sta_win)) > 0, 'sample window dropped, history kept');
	cur_time = 5000 + 90000;
	c9.sample_local();
	t.ok(!st9.sta_hist[gone], 'history dropped after a day');
}

// scan: asked as an access point must, and results kept past the kernel's 30 s
{
	let asked = null, heard = scan_fix, refuse = false;
	let stub = { ...nl_stub, request: (cmd, flags, msg) => {
		if (cmd == 33) { asked = msg; return refuse ? null : true; }
		if (cmd == 32) return heard[msg?.dev] ?? [];
		return nl_stub.request(cmd, flags, msg);
	} };
	cur_time = 200000;
	let c = make_ctx(); c.uloop = null;
	let w = core.create(c, { nl80211: stub, paths: { run: wifi_dir, rooms: wifi_dir + '/rooms.json', net: net_dir } });
	let n0 = length(w.methods.channels.call({ args: { band: '2g' } }).neighbours);
	t.ok(n0 > 0, 'neighbours heard');
	let rid = filter(w.methods.radios.call({ args: {} }).radios, (r) => r.source == 'local')[0].id;
	refuse = true;
	t.eq(w.methods.scan.call({ args: { radio: rid } }), { error: 'unavailable' }, 'refused by the kernel: said');
	refuse = false;
	t.eq(w.methods.scan.call({ args: { radio: rid } }).ok, true, 'scan');
	t.ok(asked.scan_flags == 4 && length(asked.scan_ssids) == 1, 'with the access point flag');
	heard = {};
	cur_time += 60;
	w.sample_scan();
	let ch = w.methods.channels.call({ args: { band: '2g' } });
	t.eq(length(ch.neighbours), n0, 'still there a minute later');
	t.ok(ch.neighbours[0].seen_s >= 60 && ch.neighbours[0].seen_at == null, 'with its age');
	t.eq(ch.scan_at, cur_time - 60, 'time of the scan asked for');

	// gone: said so, with the time of its last reading
	let mac = '02:00:5e:00:53:0a', keep = cur_sta;
	cur_sta = {};
	cur_time += 100;
	w.sample_local();
	let so = w.methods.station.call({ args: { mac } });
	t.eq([ so.gone, so.read_at ], [ true, 200000 ], 'left: not a reading of now');
	cur_sta = keep;
}

// an access point's report counts once, and not one from before the start
{
	let w = walk.create_walk();
	walk.start_walk(w, { room: 'r', mac: 'x', band: '5g', host: 'ap2', source: 'ap', n: 3, now: 1000 });
	let o = (sig) => ({ source: 'ap', host: 'ap2', band: '5g', signal: -60, ap_sig: sig });
	t.ok(walk.step_walk(w, o(990), 1001).waiting, 'from before');
	t.eq(walk.step_walk(w, o(1005), 1010).got, 1, 'new');
	t.ok(walk.step_walk(w, o(1005), 1020).waiting, 'the same again');
	t.eq(walk.step_walk(w, o(1015), 1021).got, 2, 'the next');
}
t.eq(walk.advice_for({ results: { '5g': { median: -72.0 }, '2g': { median: -60.0 } } }, adv_cfg, 'x').args.dbm5, -72, 'advice names the measured signal');
t.eq(core.compute_hints ? filter(core.compute_hints('2g', [ { ch: 1, enabled: true }, { ch: 6, enabled: true }, { ch: 11, enabled: true } ],
	[ { host: 'router', primary: 1, from: 1, to: 1 }, { host: 'a', primary: 6, from: 6, to: 6 }, { host: 'b', primary: 11, from: 11, to: 11 } ],
	[ { ch: 1 }, { ch: 1 }, { ch: 1 } ]), (h) => h.kind == 'crowded') : [], [], 'no advice to move onto our own access points');

t.done();
