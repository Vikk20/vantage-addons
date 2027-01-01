'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as ct from 'vantage.addons.conntrack';
import * as dn from 'vantage.addons.dnsnames';
import * as geoip from 'vantage.addons.geoip';
import * as fl from 'vantage.addons.flows';
import { start, PATHS } from 'vantage.addons.netd';
const uci_stub = require('uci');

const T = getenv('VX_TMP'), F = 'tests/fixtures/';
const APPS_PATH = fs.getcwd() + '/luci-app-vantage-flows/root/usr/share/vantage-addons/apps.json';
const FLOWS_MOD = fs.getcwd() + '/luci-app-vantage-flows/root/usr/share/ucode/vantage/addons/mod';

// ---- 1. Catalogue and matching rules (section 6 & 12.8) ----
let cat = fl.load_catalogue(APPS_PATH);
t.ok(length(keys(cat.by_id)) >= 100, 'catalogue has >= 100 apps');
t.eq(fl.match_domain(cat.dom, 'rr2---sn-x.googlevideo.com').id, 'youtube', 'googlevideo -> youtube');
t.eq(fl.match_domain(cat.dom, 'mmg.whatsapp.net').id, 'whatsapp', 'mmg.whatsapp.net -> whatsapp');
t.eq(fl.match_domain(cat.dom, 'notwhatsapp.net'), null, 'label boundary enforced');
t.eq(fl.match_domain(cat.dom, 'meet.google.com').id, 'meet', 'longest suffix beats google.com');
t.eq(fl.match_domain(cat.dom, 'www.google.com').id, 'google', 'google entry matches');
t.eq(fl.match_domain(cat.dom, 'a.b.c.d.unknown-zz.example'), null, 'multi-label miss ends (no match)');
t.eq(fl.match_domain(cat.dom, 'x.y.z.rr2---sn-x.googlevideo.com.').id, 'youtube', 'deep suffix, trailing dot');

let c_cname = fl.classify_flow(cat, { name: 'alias.example.net', chain: [ 'cdn.whatsapp.net' ] }, null, 'tcp', 443, 'wan', '198.51.100.10');
t.eq([ c_cname.app, c_cname.conf, c_cname.media ], [ 'whatsapp', 'name', true ], 'CNAME chain media match');

let c_netflix = fl.classify_flow(cat, null, { owner: 'netflix', owner_name: 'Netflix', flags: 0 }, 'tcp', 443, 'wan', '198.51.100.11');
t.eq([ c_netflix.app, c_netflix.conf ], [ 'netflix', 'owner' ], 'owner_unique -> netflix');

let c_meta = fl.classify_flow(cat, null, { owner: 'meta', owner_name: 'Meta', flags: 0 }, 'tcp', 443, 'wan', '198.51.100.12');
t.eq([ c_meta.app, c_meta.conf ], [ 'meta', 'owner' ], 'multi-app owner -> meta');
t.ok(index(c_meta.cand, 'whatsapp') >= 0 && index(c_meta.cand, 'instagram') >= 0, 'meta candidates listed');

let c_quic = fl.classify_flow(cat, null, null, 'udp', 443, 'wan', '198.51.100.13');
t.eq(c_quic.app, null, 'QUIC 443 adds no app');

let c_ts = fl.classify_flow(cat, null, null, 'udp', 41641, 'tailscale0', '100.64.' + '0.5');
t.eq(c_ts.app, 'tailscale', 'egress tailscale0 recognised');

// ---- 2. Full module integration via netd.start() (criteria 1, 2, 3, 4, 12, 14) ----
let published = {}, timers = [], procs = [];
let now_s = 1797501700, now_ms = 1000000;
let ubus = {
	publish: (name, m) => { published[name] = m; return { name }; },
	list: () => [ 'network.interface', 'dhcp' ],
	event: () => null,
	call: (obj, method) => {
		if (obj == 'network.interface' && method == 'dump')
			return { interface: [
				{ interface: 'lan', l3_device: 'br-lan', 'ipv4-address': [ { address: '192.0.2.1', mask: 24 } ],
				  'ipv6-prefix-assignment': [ { address: '2001:db8::', mask: 64, 'local-address': { address: '2001:db8::1', mask: 64 } } ] },
				{ interface: 'wan', l3_device: 'wan', 'ipv4-address': [ { address: '203.0.113.2', mask: 24 } ] },
				{ interface: 'wan6', l3_device: 'wan', 'ipv6-address': [ { address: '2001:db8:ffff::2', mask: 64 } ] }
			] };
		if (obj == 'dhcp' && method == 'ipv6leases')
			return json(fs.readfile(F + 'ipv6leases.json'));
		return null;
	}
};
let uloop = {
	timer: (ms, cb) => { let tm = { ms, cb }; tm.set = (x) => { tm.ms = x; }; tm.cancel = () => { tm.ms = null; }; push(timers, tm); return tm; },
	process: (cmd, args, env, cb) => { push(procs, { cmd, args, cb }); return { pid: () => 1 }; },
	handle: () => ({ delete: () => null }),
	ULOOP_READ: 1
};
let configs = {
	vantage_addons: {
		common: { '.type': 'common', viewer_ttl: '60', low_power: '0' },
		sync: { '.type': 'sync', enabled: '0' },
		flows: { '.type': 'flows', enabled: '1', dns_source: 'none', events: '1', tile: '1', logo_colour: 'brand' },
		geo: { '.type': 'geo', db_path: fs.getcwd() + '/' + F + 'geo.vgeo', home_cc: 'IN' }
	},
	firewall: {
		lanz: { '.type': 'zone', name: 'lan', network: [ 'lan' ] },
		wanz: { '.type': 'zone', name: 'wan', network: [ 'wan', 'wan6' ], masq: '1' }
	},
	dhcp: {
		d: { '.type': 'dnsmasq', '.name': 'd', leasefile: fs.getcwd() + '/' + F + 'dhcp.leases', logqueries: '0' },
		h: { '.type': 'host', mac: '00:00:5e:00:53:02', name: 'printer-static' }
	},
	vantage: { c1: { '.type': 'client', mac: '00:00:5e:00:53:01', name: 'Living room TV' } },
	network: { lan: { '.type': 'interface', ipaddr: '192.0.2.1/24' } },
	vantage_theme: {}
};
let commits = uci_stub.state.commits;
uci_stub.state.configs = configs;
function cursor() {
	return uci_stub.cursor();
}
let rtnl = {
	const: { AF_INET: 2, AF_INET6: 10, RTM_GETNEIGH: 30, NLM_F_DUMP: 768 },
	request: (cmd, flags, msg) => filter(json(fs.readfile(F + 'neigh.json')), (n) => n.family == msg.family)
};

let ct_file = T + '/nf_conntrack';
fs.writefile(ct_file, fs.readfile(F + 'nf_conntrack'));
fs.mkdir(T + '/addons.d');
fs.writefile(T + '/addons.d/luci-app-vantage-flows', '');

let P = {
	...PATHS,
	run: T + '/netd',
	sync_run: T + '/sync',
	etc: T + '/etc',
	mods: FLOWS_MOD,
	addons: T + '/addons.d',
	oui: F + 'oui.tsv',
	conntrack_table: ct_file,
	conntrack: T + '/no-conntrack',
	initd: T + '/init.d/'
};

let netd = start({ ubus, uloop, uci: cursor, rtnl, socket: null, paths: P, now: () => now_s });
t.ok(published['luci.vantage.flows'] != null, 'luci.vantage.flows published');
t.ok(published['vantage.tile.apps'] != null, 'vantage.tile.apps published');

function call(obj, m, args) {
	let deferred = false, reply = null;
	let req = { args: args ?? {}, defer: () => { deferred = true; }, reply: (x) => { reply = x; } };
	let r = published[obj][m].call(req);
	return deferred ? { deferred: true, get: () => reply } : r;
}

// First baseline read
let st0 = call('luci.vantage.flows', 'status');
t.eq(st0.v, 1, 'status has v: 1');
t.eq(st0.events, 'missing', 'missing conntrack binary -> events=missing');
t.eq(st0.geo.state, 'ok', 'geo DB loaded from fixture');

let rd1 = ct.read_table(netd.st.sampler, () => null, now_ms);
// Read real table via netd's sampler
function step_table(text, dt_ms) {
	now_ms += dt_ms;
	now_s += int(dt_ms / 1000);
	let l = split(trim(text), '\n'), i = 0;
	let r = ct.read_table(netd.st.sampler, () => (i < length(l)) ? l[i++] : null, now_ms);
	if (length(r.batch))
		netd.st.mods.flows._on_batch(r.batch);
	return r;
}

let base_ct = fs.readfile(F + 'nf_conntrack');
// Re-create clean sampler read by running step_table directly on a fresh sampler? Wait: netd already created sampler with baseline=true
step_table(base_ct, 0);
let devs1 = call('luci.vantage.flows', 'devices');
t.eq(devs1.v, 1, 'devices v: 1');
t.eq(devs1.total, 3, 'exactly 3 LAN devices from nf_conntrack fixture');
t.eq(type(devs1.idle), 'array', 'devices lists the known devices without connections apart (idle)');
let in_list = {};
for (let d in devs1.devices) in_list[d.mac] = true;
t.ok(length(filter(devs1.idle, (d) => in_list[d.mac] || d.flows != 0 || length(d.apps) != 0)) == 0, 'idle: none listed twice, no connections, no apps');
let live1 = call('luci.vantage.flows', 'live', { open_only: true });
t.eq(live1.v, 1, 'live v: 1');
t.eq(length(filter(live1.rows, (r) => r.dir == 'in')), 1, 'inbound port forward dir=in');
let fwd = filter(live1.rows, (r) => r.dir == 'in')[0];
t.eq([ fwd.mac, fwd.rip, fwd.rport, fwd.lport ], [ '00:00:5e:00:53:02', '203.0.113.50', 60000, 443 ], 'port forward endpoints');

// Criterion 3: 3 s later, +60000 bytes sent (+480000 / 3 = 160000 bit/s raw; smoothed = 80000 bit/s)
let ct2 = replace(base_ct, 'packets=1210 bytes=1512000', 'packets=1300 bytes=1572000');
ct2 = replace(ct2, 'packets=1103 bytes=221000', 'packets=1190 bytes=230000');
step_table(ct2, 3000);
let d_phone = call('luci.vantage.flows', 'device', { mac: '02:00:5e:00:53:03' });
t.eq(d_phone.v, 1, 'device v: 1');
let call_flow = filter(d_phone.flows, (f) => f.rport == 3478)[0];
t.eq(call_flow.sent, 80000, 'smoothed sent rate exact within 1%');
t.eq(call_flow.recv, 12000, 'smoothed recv rate exact within 1%');

// Criterion 4: NEW + DESTROY event adds closed flow and counts bytes
let ev_lines = split(trim(fs.readfile(F + 'conntrack-events')), '\n');
ct.event(netd.st.sampler, ev_lines[0], now_ms + 500);
let evd = ct.event(netd.st.sampler, ev_lines[1], now_ms + 1500);
netd.st.mods.flows._on_batch([ evd ]);
let live_closed = call('luci.vantage.flows', 'live', { open_only: false });
t.ok(length(filter(live_closed.rows, (r) => !r.open && r.recv_total == 30000)) == 1, 'DESTROY event closed flow counted');

// Criterion 12 & 14: set_dns writes secret 0600, never exposed in answers; https refused
t.eq(call('luci.vantage.flows', 'set_dns', { source: 'adguard', url: 'https://192.0.2.11:3000' }).error, 'https_unsupported', 'https refused');
t.eq(call('luci.vantage.flows', 'set_dns', { source: 'adguard', url: 'http://192.0.2.11:3000', user: 'ag', password: 'SuperSecretPassword' }).ok, true, 'set_dns ok');
let secret_mode = fs.stat(T + '/etc/adguard.secret').mode & 0777;
t.eq(secret_mode, 0600, 'adguard.secret mode 0600');
let all_out = sprintf('%J', [ call('luci.vantage.flows', 'status'), call('luci.vantage.flows', 'devices'), call('luci.vantage.flows', 'live'), call('luci.vantage.flows', 'lookups', { mac: '00:00:5e:00:53:01' }) ]);
t.ok(index(all_out, 'SuperSecretPassword') < 0, 'password never in ubus output');
t.eq(call('luci.vantage.flows', 'lookups', { mac: 'bad' }).error, 'invalid', 'lookups validates mac');

// ---- 3. Pure module unit tests for Call detection (criterion 9) & QUIC YouTube (criterion 10) ----
let mod_req = require('vantage.addons.mod.flows');
let fake_flows = {}, fake_closed = [], fake_dns_map = {}, fake_geo = geoip.open(F + 'geo.vgeo');
let m_now_s = 1797502000, m_now_ms = 5000000;
let batch_cb = null;
let mock_ctx = {
	now: () => m_now_s,
	budget: { now_ms: () => m_now_ms, cost: () => ({ cpu_pct: 0.2, rss_kb: 10240 }) },
	config: (sec) => (sec == 'flows' ? { enabled: '1', dns_source: 'adguard', table_view: '3', tile: '1' } : { home_cc: 'IN' }),
	viewer: () => null,
	uci: cursor,
	ubus: ubus,
	paths: { apps: APPS_PATH, etc: T + '/etc2', geo_db: F + 'geo.vgeo', nf_acct: T + '/no', nf_count: T + '/no', nf_max: T + '/no' },
	identity: {
		device: (mac) => (mac == '02:00:5e:00:53:0a'
			? { mac, name: 'Phone', src: 'alias', ip4: [ '192.0.2.40' ], ip6: [], net: 'lan', attach: { kind: 'wifi', band: '5g', signal: -60 } }
			: { mac, name: 'TV', src: 'alias', ip4: [ '192.0.2.21' ], ip6: [], net: 'lan' }),
		name: (mac) => [ mac == '02:00:5e:00:53:0a' ? 'Phone' : 'TV', 'alias' ],
		by_ip: (ip) => (ip == '192.0.2.1' ? 'router' : null),
		list: () => ({ devices: [
			{ mac: '02:00:5e:00:53:0a', name: 'Phone', src: 'alias', ip4: [ '192.0.2.40' ], ip6: [], net: 'lan', attach: { kind: 'wifi', band: '5g', signal: -60 } },
			{ mac: '00:00:5e:00:53:01', name: 'TV', src: 'alias', ip4: [ '192.0.2.21' ], ip6: [], net: 'lan' }
		], total: 2 })
	},
	dns: {
		want: () => null,
		lookup: (dip, rip) => fake_dns_map[rip] ?? null,
		touch: () => null,
		status: () => ({ source: 'adguard', state: 'ok', names: 2, gap: false })
	},
	geoip: {
		lookup: (ip) => geoip.lookup(fake_geo, ip),
		status: () => ({ state: 'ok', built: 1796083200 })
	},
	sampler: {
		want: (fn) => { batch_cb = fn; },
		flows: () => fake_flows,
		closed: () => fake_closed,
		status: () => ({ lines: 2, kept: 2, offload: 0, hw_offload: 0, partial: false, events: 'on', job: { every_ms: 3000, last_ms: 5 } }),
		focus: () => false
	}
};

let inst = mod_req.init(mock_ctx);

// Criterion 9: UDP 3478 call (1.4 Mbit/s sent = 175000 B/s, 200 kbit/s recv = 25000 B/s) for 30 s, remote 198.51.100.40 (ASN 64500 access)
let k_call = '0|udp|192.0.2.40|198.51.100.40|40001|3478';
fake_flows[k_call] = {
	key: k_call, mac: '02:00:5e:00:53:0a', dev: '192.0.2.40', remote: '198.51.100.40',
	proto: 'udp', rport: 3478, lport: 40001, dir: 'out', egress: 'wan',
	first: m_now_ms, last: m_now_ms, o: [ 0, 0, 0, 0 ], rs: 1400000, rr: 200000
};

// Criterion 10: QUIC YouTube (udp/443, 8 Mbit/s down = 1000000 B/s, 150 kbit/s up = 18750 B/s)
let k_yt = '0|udp|192.0.2.21|203.0.113.10|51000|443';
fake_dns_map['203.0.113.10'] = { name: 'rr2---sn-x.googlevideo.com', chain: [], own: true };
fake_flows[k_yt] = {
	key: k_yt, mac: '00:00:5e:00:53:01', dev: '192.0.2.21', remote: '203.0.113.10',
	proto: 'udp', rport: 443, lport: 51000, dir: 'out', egress: 'wan',
	first: m_now_ms, last: m_now_ms, o: [ 0, 0, 0, 0 ], rs: 150000, rr: 8000000
};

// Step 15 x 2 s = 30 s
for (let step = 0; step < 15; step++) {
	m_now_ms += 2000;
	m_now_s += 2;
	fake_flows[k_call].last = m_now_ms;
	fake_flows[k_call].o[0] += 350000; fake_flows[k_call].o[1] += 50000;
	fake_flows[k_call].o[2] += 350; fake_flows[k_call].o[3] += 250;
	fake_flows[k_yt].last = m_now_ms;
	fake_flows[k_yt].o[0] += 37500; fake_flows[k_yt].o[1] += 2000000;
	fake_flows[k_yt].o[2] += 250; fake_flows[k_yt].o[3] += 1600;
	batch_cb([
		{ key: k_call, mac: '02:00:5e:00:53:0a', dev: '192.0.2.40', remote: '198.51.100.40', rport: 3478, proto: 'udp', dir: 'out', egress: 'wan', d_sent: 350000, d_recv: 50000, d_ps: 350, d_pr: 250, dt_ms: 2000 },
		{ key: k_yt, mac: '00:00:5e:00:53:01', dev: '192.0.2.21', remote: '203.0.113.10', rport: 443, proto: 'udp', dir: 'out', egress: 'wan', d_sent: 37500, d_recv: 2000000, d_ps: 250, d_pr: 1600, dt_ms: 2000 }
	]);
}

let res_phone = inst.objects['luci.vantage.flows'].device.call({ args: { mac: '02:00:5e:00:53:0a' } });
t.eq(res_phone.device.activity.kind, 'call', 'phone activity is call');
t.eq(res_phone.call.video, true, 'call is video (>= 250 kbit/s for >= 10 s)');
t.eq(res_phone.call.legs[0].path, 'direct', 'access ASN leg path is direct');
t.ok(index(res_phone.call.hints, 'asym_low_recv') >= 0, 'asym_low_recv hint set');
t.ok(length(res_phone.call.series) >= 10, 'call 2 s series populated');

let res_tv = inst.objects['luci.vantage.flows'].device.call({ args: { mac: '00:00:5e:00:53:01' } });
t.eq([ res_tv.device.activity.kind, res_tv.device.activity.app ], [ 'stream', 'youtube' ], 'QUIC YouTube is stream');
t.eq(res_tv.call, null, 'QUIC YouTube is never a call');

let tile = inst.objects['vantage.tile.apps'].status.call({ args: {} });
t.eq([ tile.v, tile.title, tile.items[0].value ], [ 1, 'Using now', 1 ], 'provider tile reports 1 active call');

// Call ends after 10 s grace, stays in ended_call for 60 s
fake_flows[k_call].rs = 0; fake_flows[k_call].rr = 0;
m_now_ms += 12000; m_now_s += 12;
batch_cb([ { key: k_yt, mac: '00:00:5e:00:53:01', dev: '192.0.2.21', remote: '203.0.113.10', rport: 443, proto: 'udp', dir: 'out', egress: 'wan', d_sent: 37500, d_recv: 2000000, d_ps: 250, d_pr: 1600, dt_ms: 2000 } ]);
let res_ended = inst.objects['luci.vantage.flows'].device.call({ args: { mac: '02:00:5e:00:53:0a' } });
t.ok(res_ended.call != null && res_ended.call.ended != null, 'ended call kept for 60 s');
t.ok(res_ended.device.activity.kind != 'call', 'activity no longer call once ended');

// Lookups API returns client-attributed lookups (section 9.1)
let lk_tv = inst.objects['luci.vantage.flows'].lookups.call({ args: { mac: '00:00:5e:00:53:01' } });
t.eq(lk_tv.v, 1, 'lookups v: 1');
t.ok(lk_tv.total >= 1 && lk_tv.rows[0].name == 'rr2---sn-x.googlevideo.com', 'client lookup recorded');

// Steady game flow (section 8.2): UDP, 8-800 kbit/s, >= 10 pkt/s both ways, >= 20 s
let k_game = '0|udp|192.0.2.40|203.0.113.77|55000|27015';
delete fake_flows[k_call];
fake_flows[k_game] = {
	key: k_game, mac: '02:00:5e:00:53:0a', dev: '192.0.2.40', remote: '203.0.113.77',
	proto: 'udp', rport: 27015, lport: 55000, dir: 'out', egress: 'wan',
	first: m_now_ms, last: m_now_ms, o: [ 0, 0, 0, 0 ], rs: 120000, rr: 160000
};
for (let gstep = 0; gstep < 11; gstep++) {
	m_now_ms += 2000; m_now_s += 2;
	fake_flows[k_game].last = m_now_ms;
	batch_cb([ { key: k_game, mac: '02:00:5e:00:53:0a', dev: '192.0.2.40', remote: '203.0.113.77', rport: 27015, proto: 'udp', dir: 'out', egress: 'wan', d_sent: 30000, d_recv: 40000, d_ps: 40, d_pr: 45, dt_ms: 2000 } ]);
}
let res_game = inst.objects['luci.vantage.flows'].device.call({ args: { mac: '02:00:5e:00:53:0a' } });
t.eq([ res_game.device.activity.kind, res_game.device.activity.app ], [ 'game', 'steam' ], 'steady game flow detected');

// P2P shape (section 8.4): > 30 distinct high-port peers with >= 1 Mbit/s total
delete fake_flows[k_game];
let p2p_batch = [];
for (let pi = 1; pi <= 32; pi++) {
	let rip = '203.0.113.' + (100 + pi);
	let pk = '0|udp|192.0.2.40|' + rip + '|51413|' + (12000 + pi);
	fake_flows[pk] = {
		key: pk, mac: '02:00:5e:00:53:0a', dev: '192.0.2.40', remote: rip,
		proto: 'udp', rport: 12000 + pi, lport: 51413, dir: 'out', egress: 'wan',
		first: m_now_ms, last: m_now_ms, o: [ 40000, 40000, 40, 40 ], rs: 20000, rr: 20000
	};
	push(p2p_batch, { key: pk, mac: '02:00:5e:00:53:0a', dev: '192.0.2.40', remote: rip, rport: 12000 + pi, proto: 'udp', dir: 'out', egress: 'wan', d_sent: 5000, d_recv: 5000, d_ps: 5, d_pr: 5, dt_ms: 2000 });
}
m_now_ms += 2000; m_now_s += 2;
batch_cb(p2p_batch);
let res_p2p = inst.objects['luci.vantage.flows'].device.call({ args: { mac: '02:00:5e:00:53:0a' } });
t.eq(res_p2p.device.activity.kind, 'p2p', 'p2p shape detected (>30 high-port peers >= 1 Mbit/s)');

// Criterion 6: AdGuard 401 and 3 MiB response checks in dnsnames + set_dnsmasq_log
t.eq(dn.http_response('HTTP/1.0 401 Unauthorized\r\n\r\n{}').status, 401, 'AdGuard 401 parsed');
let big_body = 'x';
for (let bi = 0; bi < 22; bi++)
	big_body += big_body;
t.eq(dn.http_response('HTTP/1.0 200 OK\r\n\r\n' + big_body).error, 'too_large', 'AdGuard >2 MiB rejected');

// set_dnsmasq_log updates dhcp config
t.eq(call('luci.vantage.flows', 'set_dnsmasq_log', { on: true }).ok, true, 'set_dnsmasq_log on');
t.eq(configs.dhcp.d.logqueries, '1', 'dhcp logqueries set to 1');
t.ok(index(commits, 'dhcp') >= 0, 'dhcp committed');

// "Only open": what a page shows and has closed since is named, in the same
// second as the last answer too
{
	let live = (since) => inst.objects['luci.vantage.flows'].live.call({ args: { since, limit: 500, open_only: true } });
	m_now_ms += 5000; m_now_s += 5;
	let l1 = live(0), f = fake_flows[k_yt];
	t.ok(f != null && length(l1.rows) > 1, 'open connections listed');
	t.eq(l1.gone, [], 'a full answer names none');
	delete fake_flows[k_yt];
	push(fake_closed, f);
	batch_cb([ { ...f, closed: true, d_sent: 0, d_recv: 0, d_ps: 0, d_pr: 0, dt_ms: 2000 } ]);
	let l2 = live(l1.cursor);
	t.eq(length(l2.gone), 1, 'the closed one is named');
	t.ok(index(map(l1.rows, (r) => r.k), l2.gone[0]) >= 0, 'by the key the page knows');
	t.ok(index(map(l2.rows, (r) => r.k), l2.gone[0]) < 0, 'and not listed');
	// gone by a table read, its end event lost: no batch tells of it
	m_now_ms += 60000; m_now_s += 60;
	let k2 = keys(fake_flows)[0], f2 = fake_flows[k2];
	let l3 = live(l2.cursor);
	delete fake_flows[k2];
	push(fake_closed, { ...f2, closed: m_now_ms });
	m_now_ms += 2000; m_now_s += 2;
	t.eq(length(live(l3.cursor).gone), 1, 'named without an end event');
}

// Cleanup
inst.stop();
geoip.close(fake_geo);
t.done();
