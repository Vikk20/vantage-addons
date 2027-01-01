'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as roam from 'vantage.addons.roam';

let mod_roam = require('vantage.addons.mod.roam');
const T = getenv('VX_TMP');
const F = 'tests/roam/fixtures/';

const MAC1 = '00:00:5e:00:53:01';
const MAC2 = '00:00:5e:00:53:02';
const BSSID_R5 = '02:00:5e:00:53:10';
const BSSID_R2 = '02:00:5e:00:53:11';
const BSSID_AP5 = '02:00:5e:00:53:20';
const KEY_AP = 'AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB';
const KEY_ROUTER = 'AAAAC3NzaC1lZDI1NTE5AAAAICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg';
const KEY_OTHER = 'AAAAC3NzaC1lZDI1NTE5AAAAIDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAw';

// ---- 1. log fixture parsing (FT, reason codes, BTM, btm-nudge) ------------
let iface_map = {
	'phy1-ap0': { bssid: BSSID_AP5, ssid: 'Harbor-5G', band: '5g', ch: 149 },
	'phy0-ap0': { bssid: BSSID_R2, ssid: 'Harbor-2G', band: '2g', ch: 6 }
};
let lines = split(trim(fs.readfile(F + 'hostapd.log')), '\n');
let parsed = [];
let base_t = 1734456000000;
for (let i = 0; i < length(lines); i++) {
	let ev = roam.parse_hostapd_line(lines[i], base_t + i * 1000, 'ap-upstairs', iface_map);
	if (ev) push(parsed, ev);
}
t.eq(length(parsed), 8, 'all 8 fixture lines parsed');
t.eq([ parsed[0].kind, parsed[0].auth, parsed[0].band, parsed[0].ch ], [ 'auth', 'ft', '5g', 149 ], 'FT auth parsed');
t.eq([ parsed[1].kind, parsed[1].mac, parsed[1].ssid ], [ 'join', MAC1, 'Harbor-5G' ], 'associated parsed');
t.eq([ parsed[2].kind, parsed[2].src ], [ 'join', 'log' ], 'AP-STA-CONNECTED parsed');
t.eq([ parsed[3].kind, parsed[3].signal, parsed[3].cands, parsed[3].src ], [ 'btm_req', -87, [ BSSID_AP5 ], 'nudge' ], 'btm-nudge parsed');
t.eq([ parsed[4].kind, parsed[4].btm_status, parsed[4].target ], [ 'btm_resp', 0, BSSID_AP5 ], 'BSS-TM-RESP parsed');
t.eq([ parsed[5].kind, parsed[5].reason, parsed[5].by ], [ 'leave', 4, 'ap' ], 'inactivity deauth -> reason 4');
t.eq(parsed[6].kind, 'leave', 'AP-STA-DISCONNECTED parsed');
t.eq([ parsed[7].kind, parsed[7].reason, parsed[7].by ], [ 'leave', 8, 'sta' ], 'disassociated Reason 8 parsed');

// ---- 2. agent dedup (2 s) & FT carry + offline queue ----------------------
let ag = roam.agent_create('ap-upstairs');
let a0 = roam.agent_push(ag, { t: 10000, mac: MAC1, kind: 'auth', iface: 'phy1-ap0', auth: 'ft', src: 'log' });
t.ok(a0.emit != null, 'auth emitted');
let a1 = roam.agent_push(ag, { t: 10100, mac: MAC1, kind: 'join', iface: 'phy1-ap0', band: '5g', ch: 149, src: 'ubus' });
t.eq(a1.emit.auth, 'ft', 'join inherits recent FT auth');
let a2 = roam.agent_push(ag, { t: 10200, mac: MAC1, kind: 'join', iface: 'phy1-ap0', band: '5g', signal: -58, src: 'log' });
t.eq([ a2.merged, a2.emit.signal ], [ true, -58 ], 'duplicate within 2 s merges richest signal');
let a3 = roam.agent_push(ag, { t: 10300, mac: MAC1, kind: 'join', iface: 'phy1-ap0', band: '5g', src: 'log' });
t.eq([ a3.merged, a3.emit ], [ true, null ], 'duplicate adding nothing is suppressed');

for (let i = 0; i < 2005; i++)
	roam.agent_queue_push(ag, { t: 1000 + i, unit: 'ap-upstairs', mac: MAC1, kind: 'join' });
t.eq(length(ag.queue), 2000, 'offline queue capped at 2000');
let drained = roam.agent_queue_drain(ag);
t.eq([ length(drained), drained[0].late, length(ag.queue) ], [ 2000, true, 0 ], 'drain marks late: true and empties queue');

// ---- 3. move merging (leave + 300 ms join; band change; FT overlap) -------
let eng = roam.engine_create();
let t0 = 1734456000000;
roam.engine_ingest(eng, { t: t0, unit: 'router', mac: MAC1, kind: 'join', iface: 'phy1-ap0', bssid: BSSID_R5, ssid: 'Harbor', band: '5g', ch: 149, signal: -60, src: 'ubus' }, t0);
roam.engine_ingest(eng, { t: t0 + 5000, unit: 'router', mac: MAC1, kind: 'leave', iface: 'phy1-ap0', signal: -84, reason: 3, src: 'log' }, t0 + 5000);
let mv = roam.engine_ingest(eng, { t: t0 + 5300, unit: 'ap-upstairs', mac: MAC1, kind: 'join', iface: 'phy1-ap0', bssid: BSSID_AP5, ssid: 'Harbor', band: '5g', ch: 149, signal: -58, auth: 'ft', src: 'log' }, t0 + 5300);
t.eq(mv.kind, 'move', 'leave + 300ms join yields move');
t.eq(mv.gap_ms, 300, 'gap_ms = 300');
t.eq([ mv.from.unit, mv.from.signal, mv.to.unit, mv.to.signal, mv.auth ], [ 'router', -84, 'ap-upstairs', -58, 'ft' ], 'move from/to fields');
// Only 2 events in ring: initial join + merged move (tentative leave was folded into move)
t.eq(map(eng.events, (e) => e.kind), [ 'join', 'move' ], 'tentative leave folded into single move');

// Band change on same unit -> move
let band_mv = roam.engine_ingest(eng, { t: t0 + 20000, unit: 'ap-upstairs', mac: MAC1, kind: 'join', iface: 'phy0-ap0', bssid: BSSID_R2, ssid: 'Harbor', band: '2g', ch: 6, signal: -64, src: 'ubus' }, t0 + 20000);
t.eq([ band_mv.kind, band_mv.from.unit, band_mv.from.band, band_mv.to.unit, band_mv.to.band ], [ 'move', 'ap-upstairs', '5g', 'ap-upstairs', '2g' ], 'band change on same unit yields move');

// ---- 4. ping-pong (>= 3 moves in 120 s; clears after 10 min quiet) --------
let eng_pp = roam.engine_create();
let tp = 1734456000000;
roam.engine_ingest(eng_pp, { t: tp, unit: 'router', mac: MAC2, kind: 'join', band: '5g', signal: -63 }, tp);
roam.engine_ingest(eng_pp, { t: tp + 10000, unit: 'ap-upstairs', mac: MAC2, kind: 'join', band: '5g', signal: -65 }, tp + 10000);
t.eq(length(roam.pingpong_list(eng_pp, tp + 10000)), 0, '1 move: not ping-pong');
roam.engine_ingest(eng_pp, { t: tp + 40000, unit: 'router', mac: MAC2, kind: 'join', band: '5g', signal: -63 }, tp + 40000);
t.eq(length(roam.pingpong_list(eng_pp, tp + 40000)), 0, '2 moves: not ping-pong');
roam.engine_ingest(eng_pp, { t: tp + 100000, unit: 'ap-upstairs', mac: MAC2, kind: 'join', band: '5g', signal: -65 }, tp + 100000);
let pp_now = roam.pingpong_list(eng_pp, tp + 100000);
t.eq(length(pp_now), 1, '3 moves in 100 s yields pingpong');
t.eq([ pp_now[0].mac, pp_now[0].moves, pp_now[0].units ], [ MAC2, 3, [ 'ap-upstairs', 'router' ] ], 'pingpong fields');
t.eq(length(filter(eng_pp.events, (e) => e.kind == 'pingpong')), 1, 'exactly one pingpong event emitted');
// Still flagged at 9 min 59 s
t.eq(length(roam.pingpong_list(eng_pp, tp + 100000 + 599000)), 1, 'stays flagged before 10 min');
// Clears after 10 min quiet
t.eq(length(roam.pingpong_list(eng_pp, tp + 100000 + 600000)), 0, 'clears after 10 min quiet');

// Equal-signal note on summary
let sum_pp = roam.build_summary(eng_pp, 'today', tp + 110000);
t.eq(sum_pp.top_movers[0].equal_signal, true, 'equal_signal flagged when within 3 dB (-63 vs -65)');

// ---- 5. nudge + move within 15 s + BTM status ----------------------------
let eng_btm = roam.engine_create();
let tb = 1734456000000;
roam.engine_ingest(eng_btm, { t: tb, unit: 'router', mac: MAC1, kind: 'join', band: '5g', signal: -70 }, tb);
roam.engine_ingest(eng_btm, { t: tb + 10000, unit: 'router', mac: MAC1, kind: 'btm_req', iface: 'phy1-ap0', signal: -87, cands: [ BSSID_AP5 ], src: 'nudge' }, tb + 10000);
let bmv = roam.engine_ingest(eng_btm, { t: tb + 15000, unit: 'ap-upstairs', mac: MAC1, kind: 'join', band: '5g', signal: -58, auth: 'ft', src: 'ubus' }, tb + 15000);
t.eq(bmv.after_nudge, true, 'move within 15 s marked after_nudge');
roam.engine_ingest(eng_btm, { t: tb + 15200, unit: 'router', mac: MAC1, kind: 'btm_resp', btm_status: 0, target: BSSID_AP5, src: 'log' }, tb + 15200);
t.eq(bmv.btm_status, 0, 'btm_resp status attached to move');
let dev_view = roam.build_device(eng_btm, MAC1, tb + 20000);
t.eq([ length(dev_view.lanes), length(dev_view.connectors), length(dev_view.nudges) ], [ 2, 1, 1 ], 'device lanes/connectors/nudges');
t.eq([ dev_view.connectors[0].after_nudge, dev_view.connectors[0].btm_status ], [ true, 0 ], 'connector carries nudge & status');

// ---- 6. roam-ingest line validation & unit override & rate limit ---------
let rl = { sec: 0, count: 0 };
let big = '{"t":1734456000000,"mac":"00:00:5e:00:53:01","kind":"join","ssid":"' + replace(sprintf('%2050s', ''), / /g, 'a') + '"}';
t.eq(roam.ingest_process_line(big, 'ap-upstairs', rl, 100).error, 'too_large', 'rejects > 2 KiB line');
t.eq(roam.ingest_process_line('{not json', 'ap-upstairs', rl, 100).error, 'bad_json', 'rejects bad JSON');
t.eq(roam.ingest_process_line('{"t":1734456000000,"mac":"ff:ff:ff:ff:ff:ff","kind":"join"}', 'ap-upstairs', rl, 100).error, 'invalid', 'rejects multicast/broadcast MAC');
t.eq(roam.ingest_process_line('{"t":1734456000000,"mac":"00:00:5e:00:53:01","kind":"evil"}', 'ap-upstairs', rl, 100).error, 'invalid', 'rejects unknown kind');
let ok_in = roam.ingest_process_line('{"t":1734456000000,"unit":"spoofed","mac":"00:00:5e:00:53:01","kind":"join"}', 'ap-upstairs', rl, 100);
t.eq([ ok_in.ok, ok_in.event.unit ], [ true, 'ap-upstairs' ], 'always overrides unit from argv');
// Rate limit: 50/s
let rl2 = { sec: 0, count: 0 }, passed = 0, limited = 0;
for (let i = 0; i < 60; i++) {
	let r = roam.ingest_process_line('{"t":1734456000000,"mac":"00:00:5e:00:53:01","kind":"join"}', 'ap-upstairs', rl2, 200);
	if (r.ok) passed++;
	else if (r.error == 'rate_limit') limited++;
}
t.eq([ passed, limited ], [ 50, 10 ], 'ingest rate limit 50/s');

// ---- 7. pairing codes & safe authorized_keys handling ---------------------
let code = roam.make_ap_code(KEY_AP, 'ap-upstairs');
t.eq(roam.parse_ap_code(code), { key: KEY_AP, name: 'ap-upstairs' }, 'AP code roundtrip');
t.eq(roam.parse_ap_code('vantage-roam 1 ssh-ed25519 bad ap'), null, 'bad key rejected');
t.eq(roam.parse_ap_code('vantage-roam 1 ssh-ed25519 ' + KEY_AP + ' ../bad'), null, 'bad unit name rejected');

let rcode = roam.make_router_reply(KEY_ROUTER, '192.0.2.1', 2222);
t.eq(roam.parse_router_reply(rcode), { host_key: KEY_ROUTER, addr: '192.0.2.1', port: 2222 }, 'router reply roundtrip');

let existing_auth = 'ssh-ed25519 ' + KEY_OTHER + ' admin@workstation\n';
let added = roam.safe_add_auth_line(existing_auth, KEY_AP, 'ap-upstairs');
t.ok(added.ok && added.changed, 'safe_add_auth_line adds forced command');
t.ok(index(added.text, existing_auth) == 0, 'unrelated admin key line preserved byte for byte');
t.ok(index(added.text, 'command="/usr/libexec/vantage-addons/roam-ingest ap-upstairs",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 ' + KEY_AP) >= 0, 'forced command line format');
t.eq(roam.safe_add_auth_line(added.text, KEY_AP, 'ap-upstairs').changed, false, 'idempotent add');
t.eq(roam.safe_add_auth_line(existing_auth, KEY_OTHER, 'ap-upstairs').error, 'duplicate', 'refuses overwriting admin key');
let removed = roam.safe_remove_auth_line(added.text, 'ap-upstairs');
t.eq([ removed.ok, removed.text ], [ true, existing_auth ], 'safe_remove_auth_line restores unrelated keys untouched');
t.eq(roam.read_authorized_keys('/nonexistent', () => null, () => ({ size: 100 })), null, 'unreadable existing authorized_keys refused');

// ---- 8. 7-day / 20,000-event ring trim & duplicate-free restore -----------
let eng_ring = roam.engine_create({ keep_days: 7, max_events: 5 });
let now_r = 1734456000000;
for (let i = 0; i < 8; i++)
	roam.engine_ingest(eng_ring, { t: now_r - (10 - i) * 5000, unit: 'router', mac: MAC1, kind: 'join' }, now_r);
t.eq(length(eng_ring.events), 5, 'ring trimmed to max_events=5');
let blob = roam.export_blob(eng_ring, now_r);
// Add an expired (>7d) event and a duplicate into blob
push(blob.events, { t: now_r - 8 * 86400 * 1000, unit: 'router', mac: MAC1, kind: 'join', id: 'router:old:' + MAC1 + ':join' });
let eng_rest = roam.engine_create({ keep_days: 7, max_events: 100 });
let add1 = roam.restore_blob(eng_rest, blob, now_r);
let add2 = roam.restore_blob(eng_rest, blob, now_r);
t.eq([ add1, add2, length(eng_rest.events) ], [ 5, 0, 5 ], 'restore drops >7d events and merges without duplicates');

// ---- 9. mod/roam.uc integration (router + AP + pairing + tile) -----------
let fake_etc = T + '/etc', fake_run = T + '/run', fake_db = T + '/dropbear';
fs.mkdir(fake_etc); fs.mkdir(fake_run); fs.mkdir(fake_db);
fs.writefile(fake_db + '/authorized_keys', existing_auth);
fs.writefile(fake_db + '/dropbear_ed25519_host_key', 'fake-host-key');

let fake_dropbearkey = T + '/dropbearkey';
fs.writefile(fake_dropbearkey, '#!/bin/sh\nf=; y=0\nwhile [ $# -gt 0 ]; do case $1 in -f) f=$2; shift;; -y) y=1;; esac; shift; done\nif [ $y = 1 ]; then\n  case $f in *host_key) k="' + KEY_ROUTER + '";; *) k="' + KEY_AP + '";; esac\n  echo "ssh-ed25519 $k root@test"\n  exit 0\nfi\necho priv > "$f"\n');
fs.chmod(fake_dropbearkey, 0755);

let outbox_saved = {}, inbox_data = null, pulled_cb = null, usteer_res = {};
let cur_ms = 1734456000000;
let mod_paths = {
	etc: fake_etc, run: fake_run, auth: fake_db + '/authorized_keys',
	host_key: fake_db + '/dropbear_ed25519_host_key', sh: '/bin/sh',
	logread: '/nonexistent/logread', dbclient: '/nonexistent/dbclient', dropbearkey: fake_dropbearkey
};

let ctx_r = {
	now_ms: () => cur_ms,
	now: () => int(cur_ms / 1000),
	paths: mod_paths,
	config: () => ({ enabled: '1', role: 'router', unit: 'router', usteer_poll: '0' }),
	uci: () => ({ load: () => true, get: () => '192.0.2.1', foreach: () => null }),
	socket: null,
	viewer: () => null,
	identity: { name: (m) => m == MAC1 ? [ 'Client 01', 'alias' ] : null },
	ubus: {
		list: () => [ 'hostapd.phy1-ap0' ],
		call: (obj, m) => {
			if (obj == 'hostapd.phy1-ap0' && m == 'get_status') return { bssid: BSSID_R5, ssid: 'Harbor', freq: 5745, channel: 149 };
			if (obj == 'hostapd.phy1-ap0' && m == 'get_clients') return { freq: 5745, clients: { [MAC1]: { signal: -61 } } };
			if (obj == 'network.interface' && m == 'dump') return { interface: [ { interface: 'lan', 'ipv4-address': [ { address: '192.0.2.1' } ] } ] };
			if (obj == 'usteer' && m == 'get_clients') return usteer_res;
			return null;
		}
	},
	uloop: { timer: () => ({ set: () => null, cancel: () => null }) },
	sync: {
		outbox: (b, d) => { outbox_saved[b] = d; return true; },
		inbox: (b) => inbox_data,
		on_pulled: (b, cb) => { pulled_cb = cb; },
		status: () => ({ v: 1, enabled: true, blobs: { 'roam-log': { pending: false } } })
	}
};

let inst = mod_roam.init(ctx_r);
let ro = inst.objects['luci.vantage.roam'];
let ti = inst.objects['vantage.tile.roam'];
let rd = inst.objects['vantage.roamd'];
let ra = inst.objects['vantage.roamagent'];

// Pairing roundtrip
let pc = ro.pair_code.call({ args: {} });
t.ok(pc.ok && index(pc.code, 'vantage-roam 1 ssh-ed25519 ') == 0, 'pair_code generates key & code');
let pa = ro.pair_add.call({ args: { code: roam.make_ap_code(KEY_AP, 'ap-upstairs') } });
t.ok(pa.ok && index(pa.reply, 'vantage-roam-router 1 ssh-ed25519 ' + KEY_ROUTER + ' 192.0.2.1 22') == 0, 'pair_add writes auth & returns reply');
t.ok(index(fs.readfile(fake_db + '/authorized_keys'), existing_auth) == 0, 'authorized_keys keeps unrelated line');
let pf = ro.pair_finish.call({ args: { code: pa.reply } });
t.ok(pf.ok && fs.access(fake_etc + '/roam.peer') && fs.access(fake_etc + '/roam_known_hosts'), 'pair_finish writes peer & known_hosts');

// Hostapd notification + btm-nudge + ingest -> move -> tile
inst._handle_hostapd_notify('phy1-ap0', 'assoc', { address: MAC1, signal: -61 });
t.eq(ro.status.call({ args: {} }).types_seen.assoc, 1, 'status counts ubus notification types seen');
t.eq(ra.btm.call({ args: { mac: MAC1, iface: 'hostapd.phy1-ap0', signal: -87, cands: [ BSSID_AP5 ] } }).ok, true, 'vantage.roamagent btm succeeds');
cur_ms += 4000;
t.eq(rd.ingest.call({ args: { _state: 'connected', unit: 'ap-upstairs' } }).ok, true, 'ingest _state connected');
t.eq(rd.ingest.call({ args: { t: cur_ms, unit: 'ap-upstairs', mac: MAC1, kind: 'join', band: '5g', ch: 149, signal: -56, auth: 'ft', src: 'ubus' } }).ok, true, 'ingest AP join');

let evs = ro.events.call({ args: { mac: MAC1, limit: 10 } });
t.eq(evs.events[0].kind, 'move', 'move recorded via ubus API');
t.eq(evs.events[0].after_nudge, true, 'move marked after_nudge');
t.eq(evs.events[0].name, 'Client 01', 'identity name enriched');

let tile = ti.status.call({ args: {} });
t.eq([ tile.v, tile.icon, tile.page, tile.state ], [ 1, 'wifi', 'admin/insights/roaming', 'ok' ], 'tile fields');
t.eq([ tile.items[0].value, tile.items[1].value ], [ 1, 1 ], 'tile moves & nudges today');

// Beacon requests: not on this unit -> sent down; a report comes back
let got_rep = null;
ctx_r.ubus.event = (n, m) => { got_rep = [ n, m ]; };
ctx_r.beacon.request({ id: 7, mac: MAC2, op: 81, ch: 1, ssid: 'Harbor' });
t.eq(got_rep, [ 'vantage.roam.down', { id: 7, mac: MAC2, op: 81, ch: 1, ssid: 'Harbor' } ], 'beacon request goes down to the APs');
ctx_r.beacon.on_report = (r) => { got_rep = r; };
ctx_r.beacon.request({ id: 8, mac: MAC1, op: 81, ch: 1, ssid: 'Harbor' });
t.eq(got_rep, { id: 8, mac: MAC1, err: 'unsupported' }, 'local phone without 802.11k');
t.eq(rd.beacon.call({ args: { id: 9, mac: MAC2, bssid: BSSID_AP5, rcpi: 78, mode: 0 } }).ok, true, 'roamd beacon');
t.eq(got_rep, { id: 9, mac: MAC2, bssid: BSSID_AP5, rcpi: 78, mode: 0 }, 'report handed to the Wi-Fi add-on');
t.eq(roam.ingest_process_line('{"kind":"beacon","id":9,"mac":"' + MAC2 + '","bssid":"x","rcpi":78}', 'ap-upstairs', null, 1).error, 'invalid', 'bad beacon report rejected');
t.ok(roam.ingest_process_line('{"kind":"beacon","id":9,"mac":"' + MAC2 + '","bssid":"' + BSSID_AP5 + '","rcpi":78}', 'ap-upstairs', null, 1).beacon != null, 'beacon line accepted');

// Remove paired AP cleanly
t.eq(ro.pair_remove.call({ args: { name: 'ap-upstairs' } }).ok, true, 'pair_remove removes AP');
t.eq(fs.readfile(fake_db + '/authorized_keys'), existing_auth, 'authorized_keys restored to original');

// A change of band on one unit, then a real disconnect within 10 s
{
	let e = roam.engine_create({}), b = { unit: 'router', mac: MAC1, src: 'log' };
	roam.engine_ingest(e, { ...b, t: 1000000, kind: 'join', iface: 'phy0-ap0', band: '2g' }, 1000000);
	t.eq(roam.engine_ingest(e, { ...b, t: 1100000, kind: 'join', iface: 'phy1-ap0', band: '5g' }, 1100000).kind, 'move', 'band change is a move');
	t.eq(roam.engine_ingest(e, { ...b, t: 1101000, kind: 'leave', iface: 'phy0-ap0', band: '2g' }, 1101000), null, 'the old radio reports it late');
	roam.engine_ingest(e, { ...b, t: 1200000, kind: 'join', iface: 'phy0-ap0', band: '2g' }, 1200000);
	t.eq(roam.engine_ingest(e, { ...b, t: 1204000, kind: 'leave', iface: 'phy0-ap0', band: '2g' }, 1204000)?.kind, 'leave', 'leaving the new radio is a disconnect');
	t.eq(e.sta[MAC1].attach, null, 'and the device is gone');
}

// hostapd's own cleanup, 5 to 30 s after the device went, is no second departure
{
	let e = roam.engine_create({}), b = { mac: MAC1, src: 'log' };
	let leaves = () => { let n = 0; for (let d, r in e.days) n += r.leaves; return n; };
	let in_ = (t, unit, iface) => roam.engine_ingest(e, { ...b, t, unit, iface, kind: 'join', band: '5g' }, t);
	let out = (t, unit, iface) => roam.engine_ingest(e, { ...b, t, unit, iface, kind: 'leave' }, t);
	in_(1000000, 'router', 'phy1-ap0');
	in_(1100000, 'ap-upstairs', 'phy1-ap0');
	t.eq(out(1125000, 'router', 'phy1-ap0'), null, 'moved on: the old unit drops it 25 s later');
	t.eq(leaves(), 0, 'not counted');
	t.ok(e.sta[MAC1].attach?.unit == 'ap-upstairs', 'and it stays where it is');
	t.eq(out(1200000, 'ap-upstairs', 'phy1-ap0')?.kind, 'leave', 'a real departure');
	t.eq(out(1206000, 'ap-upstairs', 'phy1-ap0'), null, 'cleanup 6 s later');
	// another device's event in between prunes what is pending
	roam.engine_ingest(e, { mac: MAC2, src: 'log', t: 1215000, unit: 'router', iface: 'phy0-ap0', kind: 'join', band: '2g' }, 1215000);
	t.eq(out(1230000, 'ap-upstairs', 'phy1-ap0'), null, 'cleanup 30 s later');
	t.eq(leaves(), 1, 'one departure');
	in_(1300000, 'ap-upstairs', 'phy1-ap0');
	t.eq(out(1400000, 'ap-upstairs', 'phy1-ap0')?.kind, 'leave', 'the next one counts again');
}

// usteer: what is connected at the start joined before; later, only what holds
{
	let on = { connected: true, freq: 5745, signal: -60 };
	let i2, now0 = cur_ms, evn = () => length(i2.objects['luci.vantage.roam'].events.call({ args: { limit: 100 } }).events);
	let tms = [];
	inbox_data = null;
	usteer_res = { [MAC1]: { 'hostapd.phy1-ap0': on } };
	i2 = mod_roam.init({
		...ctx_r,
		config: () => ({ enabled: '1', role: 'router', unit: 'router', usteer_poll: '30' }),
		uloop: { timer: (ms, cb) => { let x = { ms, cb, set: () => null, cancel: () => null }; push(tms, x); return x; } }
	});
	t.eq(evn(), 0, 'no join made up at the start');
	// the 30 s timers are the signal poll and, after it, usteer
	let look = () => { cur_ms += 30000; filter(tms, (x) => x.ms == 30000)[1].cb(); };
	look();
	t.eq(evn(), 0, 'and none on the next look');
	usteer_res[MAC2] = { 'hostapd.phy1-ap0': on };
	look();
	t.eq(evn(), 0, 'a new one: first look');
	look();
	t.eq(evn(), 1, 'second look: a join');
	usteer_res['02:00:5e:00:53:77'] = { 'hostapd.phy1-ap0': on, 'hostapd.phy0-ap0': { ...on, freq: 2437 } };
	look(); look(); look();
	t.eq(evn(), 1, 'claimed by two radios: no guess');
	i2.stop();
	cur_ms = now0;
	usteer_res = {};
}

t.ok(type(rd.ingest.args.cands) == 'array', 'ingest takes the candidates of an AP\'s nudge');

// Login frames from made-up addresses do not fill the memory
{
	let e = roam.engine_create({}), a = roam.agent_create('router');
	roam.engine_ingest(e, { t: 1000, unit: 'router', mac: MAC1, kind: 'join', iface: 'phy0-ap0', band: '2g', src: 'log' }, 1000);
	for (let i = 0; i < 6000; i++) {
		let ev = { t: 2000 + i * 10, unit: 'router', mac: sprintf('02:00:5e:01:%02x:%02x', i >> 8, i & 255), kind: 'auth', auth: 'open', src: 'log' };
		roam.agent_push(a, ev);
		roam.engine_ingest(e, ev, ev.t);
	}
	t.ok(length(e.sta) <= 2049 && e.sta[MAC1]?.attach, 'engine: bounded, the joined device is kept: ' + length(e.sta));
	t.ok(length(a.recent_ev) <= 800 && length(a.recent_auth) <= 800, 'agent: bounded: ' + length(a.recent_ev));
}

// Stop flushes roam-log to sync outbox
inst.stop();
t.ok(outbox_saved['roam-log'] && length(outbox_saved['roam-log'].events) >= 3, 'stop saves roam-log to sync outbox');

t.done();
