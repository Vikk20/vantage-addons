'use strict';
import * as fs from 'fs';
import * as t from 't';
import * as geo from 'vantage.addons.geo';
const mod_geo = require('vantage.addons.mod.geo');

let tmp = getenv('VX_TMP') || '/tmp';
let geo_dir = tmp + '/vantage-geo';
fs.mkdir(geo_dir, 0700);

// 1. VGEO validation: bad magic, bad CRC, > 16 MiB
let bad_magic = geo_dir + '/bad_magic.vgeo';
fs.writefile(bad_magic, 'BAD!0123456789abcdef0123456789abcdef0123456789abcdef0123456789ab');
t.eq(geo.verify_vgeo_crc(bad_magic), false, 'bad magic refused');

let valid_raw = fs.readfile('tests/fixtures/geo.vgeo');
t.ok(valid_raw && length(valid_raw) > 64, 'fixture geo.vgeo present');
let ok_copy = geo_dir + '/ok.vgeo';
fs.writefile(ok_copy, valid_raw);
t.eq(geo.verify_vgeo_crc(ok_copy), true, 'fixture VGEO CRC passes');

let bad_crc = geo_dir + '/bad_crc.vgeo';
// flip last byte in body
let last = ord(valid_raw, length(valid_raw) - 1) ^ 0xff;
fs.writefile(bad_crc, substr(valid_raw, 0, length(valid_raw) - 1) + chr(last));
t.eq(geo.verify_vgeo_crc(bad_crc), false, 'corrupted VGEO CRC refused');

// 2. Module init with bad DB -> status.db.state == "bad"
let cfg_map = { geo: { enabled: '1', db_path: bad_crc } };
let now_ts = 1797532190; // 2026-12-17 23:59:50 in TZ=IST-5:30
let ubus_state = {
	wan: { 'ipv4-address': [ { address: '203.0.113.2' } ] }
};
let uci_saved = {};
function fake_uci() {
	return {
		load: () => true,
		get: (c, s, o) => o ? uci_saved[s]?.[o] : (s == 'geo' ? 'geo' : null),
		get_all: (c, s) => cfg_map[s] ?? {},
		set: (c, s, o, v) => {
			if (v == null) { uci_saved[s] ??= {}; }
			else { uci_saved[s] ??= {}; uci_saved[s][o] = v; }
		},
		commit: () => true
	};
}

let inboxes = {}, outboxes = {}, pulled_cbs = {};
let ctx_bad = {
	now: () => now_ts,
	config: (s) => cfg_map[s] ?? {},
	uci: fake_uci,
	ubus: { call: (obj, m) => obj == 'network.interface.wan' ? ubus_state.wan : null },
	paths: { geo: { dir: geo_dir, db: ok_copy, tmp: geo_dir + '/tmp.vgeo', meta: geo_dir + '/geo.json', gzip: '/bin/gzip', sh: '/bin/sh' } }
};
let inst_bad = mod_geo.init(ctx_bad);
let st_bad = inst_bad.objects['luci.vantage.geo'].status.call({});
t.eq(st_bad.db.state, 'bad', 'bad CRC sets status.db.state = bad');
inst_bad.stop();

// 3. Home detection: public WAN 203.0.113.2 -> CC from fixture DB ('SG'), CGNAT -> none
cfg_map = { geo: { enabled: '1', db_path: ok_copy } };
let ctx_ok = {
	now: () => now_ts,
	config: (s) => cfg_map[s] ?? {},
	uci: fake_uci,
	ubus: { call: (obj, m) => obj == 'network.interface.wan' ? ubus_state.wan : null },
	identity: { name: (m) => m == '00:00:5e:00:53:01' ? 'Living room TV' : m },
	dns: { lookup: () => ({ name: 'cdn.example.net', own: false }) },
	flows_classify: (k) => k == 'k1' ? { host: 'cdn.example.net', app: 'youtube' } : null,
	sync: {
		inbox: (b) => inboxes[b] ?? null,
		outbox: (b, d) => { outboxes[b] = d; return true; },
		on_pulled: (b, fn) => { pulled_cbs[b] ??= []; push(pulled_cbs[b], fn); },
		status: () => ({ enabled: true, last_ok: now_ts - 60 })
	},
	paths: { geo: { dir: geo_dir, db: ok_copy, tmp: geo_dir + '/tmp.vgeo', meta: geo_dir + '/geo.json', gzip: '/bin/gzip', sh: '/bin/sh' } }
};

let inst = mod_geo.init(ctx_ok);
t.ok(ctx_ok.geoip != null, 'ctx.geoip exposed');
let st_wan = inst.objects['luci.vantage.geo'].status.call({});
t.eq(st_wan.db.state, 'ok', 'valid DB opens');
t.eq(st_wan.home.cc, 'SG', 'public WAN 203.0.113.2 maps to SG');
t.eq(st_wan.home.from, 'wan', 'home from wan');

// CGNAT WAN -> none
ubus_state.wan = { 'ipv4-address': [ { address: join('.', [ '100', '64', '0', '1' ]) } ] };
let st_cg = inst.objects['luci.vantage.geo'].status.call({});
t.eq(st_cg.home.from, 'none', 'CGNAT WAN gives home.from = none');
t.eq(st_cg.home.cc, null, 'CGNAT WAN gives null home.cc');

// set_home validation & 0.5 deg rounding
t.eq(inst.objects['luci.vantage.geo'].set_home.call({ args: { cc: 'bad' } }).error, 'invalid', 'rejects invalid cc');
t.eq(inst.objects['luci.vantage.geo'].set_home.call({ args: { lat: 95 } }).error, 'invalid', 'rejects lat > 90');
let sh = inst.objects['luci.vantage.geo'].set_home.call({ args: { cc: 'IN', asn: 64500, lat: 19.8, lon: 77.7 } });
t.eq(sh.ok, true, 'set_home succeeds');
t.eq(uci_saved.geo.home_lat, '20.0', 'lat rounded to 0.5 deg');
t.eq(uci_saved.geo.home_lon, '77.5', 'lon rounded to 0.5 deg');
cfg_map.geo.home_cc = 'IN';
cfg_map.geo.home_asn = '64500';

// 4. Daily accumulation crossing local midnight in IST-5:30
// 1797532190 = 2026-12-17 23:59:50 IST; 1797532210 = 2026-12-18 00:00:10 IST
let d1 = geo.local_date(1797532190);
let d2 = geo.local_date(1797532210);
t.eq(d1, '2026-12-17', 'before midnight IST');
t.eq(d2, '2026-12-18', 'after midnight IST');

now_ts = 1797532190;
inst._on_batch([
	{ key: 'k1', mac: '00:00:5e:00:53:01', dev: '192.0.2.21', remote: '198.51.100.7', d_sent: 100, d_recv: 900 }
]);
now_ts = 1797532210;
inst._on_batch([
	{ key: 'k1', mac: '00:00:5e:00:53:01', dev: '192.0.2.21', remote: '203.0.113.5', d_sent: 200, d_recv: 800 }
]);

let raw_st = inst._state();
t.eq(raw_st.days['2026-12-17'].cc.IN, [ 100, 900 ], 'day 1 split accurate');
t.eq(raw_st.days['2026-12-18'].cc.SG, [ 200, 800 ], 'day 2 split accurate');

// 5. Restore after reboot: inbox 10 GB for today + 1 GB since boot = 11 GB
let st_restore = geo.create_state();
let gb10 = 10000000000, gb1 = 1000000000;
geo.record_batch(st_restore, now_ts, [
	{ mac: '00:00:5e:00:53:01', remote: '198.51.100.7', cc: 'IN', asn: 64500, asn_name: 'ISP', owner: 'example', owner_name: 'Example', flags: 3, sent: 0, recv: gb1 }
]);
geo.merge_inbox(st_restore, {
	v: 1, blob: 'geo-days', router: 'r1', at: now_ts - 30,
	data: {
		days: {
			'2026-12-18': { date: '2026-12-18', cc: { IN: [ 0, gb10 ] }, asn: { '64500': [ 0, gb10 ] }, asn_meta: {}, owner: {}, own_meta: {}, dev: {}, dest: [], unplaced: [ 0, 0 ], first: now_ts - 3600, last: now_ts - 30 },
			'2026-12-17': { date: '2026-12-17', cc: { SG: [ 100, 400 ] }, asn: {}, asn_meta: {}, owner: {}, own_meta: {}, dev: {}, dest: [], unplaced: [ 0, 0 ], first: now_ts - 90000, last: now_ts - 80000 }
		}
	}
}, now_ts);
let sum_today = geo.build_summary(st_restore, { period: 'today' }, now_ts, 'IN', null);
t.eq(sum_today.total[1], gb10 + gb1, 'today merges 10 GB server + 1 GB local = 11 GB');
t.ok(sum_today.countries[0].share > 0.99, 'share is floating-point fraction, not integer 0');
let sum_yest = geo.build_summary(st_restore, { period: 'yesterday' }, now_ts, 'IN', null);
t.eq(sum_yest.total[1], 400, 'yesterday restored from server');

// 6. Live summary, destinations, device endpoints
let live_sum = inst.objects['luci.vantage.geo'].summary.call({ args: { period: 'live' } });
t.eq(length(live_sum.countries), 2, 'live summary has both countries');
let live_dest = inst.objects['luci.vantage.geo'].destinations.call({ args: { period: 'live' } });
t.eq(live_dest.rows[0].app, 'youtube', 'live destinations include app from flows_classify');
let dev_top = inst.objects['luci.vantage.geo'].device.call({ args: { mac: '00:00:5e:00:53:01' } });
t.eq(dev_top.today[0].cc, 'SG', 'device today top country');

inst.stop();
t.ok(outboxes['geo-days'] != null, 'stop() saves geo-days to outbox');

// 7. Traffic recorded with no database is placed once there is one; the
//    "rest" of the networks excludes the traffic with none known
let st_u = geo.create_state();
geo.record_batch(st_u, now_ts, [
	{ mac: '00:00:5e:00:53:01', remote: '203.0.113.9', sent: 100, recv: 900 },
	{ mac: '00:00:5e:00:53:01', remote: '198.51.100.99', sent: 0, recv: 1000 }
]);
t.eq(geo.build_summary(st_u, { period: 'today' }, now_ts, 'IN', null).asn_none_share, 1.0, 'all unknown before the database');
let moved = geo.replace_unplaced(st_u, (ip) => ip == '203.0.113.9' ? { cc: 'US', asn: 64501, asn_name: 'Net', owner: null, owner_name: null, flags: 0 } : { cc: null });
t.eq(moved, 1000, 'placed bytes');
let su = geo.build_summary(st_u, { period: 'today' }, now_ts, 'IN', null);
t.eq(su.unplaced, [ 0, 1000 ], 'unplaced keeps only the unknown one');
t.eq(su.countries[0].cc, 'US', 'country now known');
t.eq(su.asns[0].asn, 64501, 'network now known');
t.eq([ su.asn_rest_share, su.asn_none_share ], [ 0.0, 0.5 ], 'rest 0, unknown half');
t.eq(st_u.days[geo.local_date(now_ts)].dev['00:00:5e:00:53:01'].cc.US, [ 100, 900 ], 'device placed');
t.eq(geo.replace_unplaced(st_u, (ip) => null), 0, 'idempotent');

// one device: its own bytes per destination, unplaced ones, and an idle minute
{
	let A = '00:00:5e:00:53:01', B = '00:00:5e:00:53:02', g = geo.create ? geo.create() : geo.create_state();
	geo.record_batch(g, now_ts, [
		{ mac: A, remote: '203.0.113.9', cc: 'US', asn: 64501, sent: 10, recv: 90 },
		{ mac: B, remote: '203.0.113.9', cc: 'US', asn: 64501, sent: 100, recv: 9900 },
		{ mac: A, remote: '198.51.100.99', sent: 0, recv: 50 }
	]);
	let sm = geo.build_summary(g, { period: 'today', mac: A }, now_ts, 'IN', null);
	t.eq([ sm.total, sm.unplaced ], [ [ 10, 140 ], [ 0, 50 ] ], 'device total with what has no country');
	let row = () => filter(geo.build_destinations(g, { period: 'today', mac: A }, now_ts).rows, (r) => r.ip == '203.0.113.9')[0];
	t.eq([ row().sent, row().recv ], [ 10, 90 ], 'not what the other one moved');
	let env = json(sprintf('%J', geo.export_days(g)));
	g = geo.create ? geo.create() : geo.create_state();
	geo.merge_inbox(g, { data: env }, now_ts);
	t.eq([ row().sent, row().recv ], [ 10, 90 ], 'kept over a restart');
	g = geo.create ? geo.create() : geo.create_state();
	geo.record_batch(g, now_ts, [ { mac: A, remote: '203.0.113.9', cc: 'US', sent: 0, recv: 60000, dt_ms: 60000 } ]);
	let at = (x) => geo.build_destinations(g, { period: 'live', mac: A }, x).rows[0]?.recv ?? 0;
	t.eq(at(now_ts), 60000, 'an idle minute: all in the window');
	t.ok(at(now_ts + 30) <= 40000 && at(now_ts + 30) >= 20000, 'half a minute on, about half: ' + at(now_ts + 30));
}

t.done();
