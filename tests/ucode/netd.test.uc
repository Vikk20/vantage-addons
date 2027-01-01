'use strict';
import * as t from 't';
import * as fs from 'fs';
import { start, PATHS } from 'vantage.addons.netd';

const T = getenv('VX_TMP'), F = 'tests/fixtures/';
const MODS = fs.getcwd() + '/tests/ucode/stubs/vantage/addons/mod';

// ---- stand-ins -------------------------------------------------------------
let published = {}, events = [], procs = [], timers = [];
let ubus = {
	publish: (name, m) => { published[name] = m; return { name }; },
	list: () => [ 'network.interface', 'hostapd.phy1-ap0', 'dhcp' ],
	event: (n, d) => push(events, [ n, d ]),
	call: (obj, method, args) => {
		if (obj == 'network.interface' && method == 'dump')
			return { interface: [
				{ interface: 'lan', l3_device: 'br-lan', 'ipv4-address': [ { address: '192.0.2.1', mask: 24 } ], 'ipv6-address': [],
				  'ipv6-prefix-assignment': [ { address: '2001:db8::', mask: 64, 'local-address': { address: '2001:db8::1', mask: 64 } } ] },
				{ interface: 'wan', l3_device: 'wan', 'ipv4-address': [ { address: '203.0.113.2', mask: 24 } ] },
				{ interface: 'wan6', l3_device: 'wan', 'ipv6-address': [ { address: '2001:db8:ffff::2', mask: 64 } ] }
			] };
		if (obj == 'dhcp' && method == 'ipv6leases')
			return json(fs.readfile(F + 'ipv6leases.json'));
		if (obj == 'hostapd.phy1-ap0' && method == 'get_clients')
			return { freq: 5180, clients: { '02:00:5e:00:53:03': { signal: -61 } } };
		if (obj == 'service')
			return {};
		return null;
	}
};
function timer(ms, cb) {
	let tm = { ms, cb };
	tm.set = (x) => { tm.ms = x; };
	tm.cancel = () => { tm.ms = null; };
	push(timers, tm);
	return tm;
}
let uloop = { timer, process: (cmd, args, env, cb) => { push(procs, { cmd, args, cb }); return { pid: () => 1 }; },
	handle: () => ({ delete: () => null }), ULOOP_READ: 1 };
let configs = {
	vantage_addons: { common: { '.type': 'common', viewer_ttl: '60', low_power: 'auto' }, sync: { '.type': 'sync', enabled: '0', port: '22', user: 'vantage-sync', router_id: 'r1', interval: '1800' }, demo: { '.type': 'demo' }, broken: { '.type': 'broken' } },
	firewall: { lanz: { '.type': 'zone', name: 'lan', network: [ 'lan' ] }, wanz: { '.type': 'zone', name: 'wan', network: [ 'wan', 'wan6' ], masq: '1' } },
	dhcp: { d: { '.type': 'dnsmasq', leasefile: fs.getcwd() + '/' + F + 'dhcp.leases' }, h: { '.type': 'host', mac: '00:00:5e:00:53:02', name: 'printer-static' } },
	vantage: { c1: { '.type': 'client', mac: '00:00:5e:00:53:01', name: 'Living room TV' } },
	network: { lan: { '.type': 'interface', ipaddr: '192.0.2.1/24' } },
	vantage_theme: {}
};
let commits = [];
function cursor() {
	return {
		load: () => true,
		get: (c, s, o) => (o == null) ? configs[c]?.[s]?.['.type'] : configs[c]?.[s]?.[o],
		get_all: (c, s) => configs[c]?.[s],
		set: (c, s, o, val) => { configs[c] ??= {}; if (val == null) configs[c][s] = { '.type': o }; else configs[c][s][o] = val; return true; },
		commit: (c) => push(commits, c),
		foreach: (c, typ, cb) => { for (let n, sec in configs[c] ?? {}) if (sec['.type'] == typ) cb(sec); }
	};
}
let rtnl = { const: { AF_INET: 2, AF_INET6: 10, RTM_GETNEIGH: 30, NLM_F_DUMP: 768 },
	request: (cmd, flags, msg) => filter(json(fs.readfile(F + 'neigh.json')), (n) => n.family == msg.family) };

let P = { ...PATHS, run: T + '/netd', sync_run: T + '/sync', etc: T + '/etc', mods: MODS, addons: T + '/addons.d', oui: F + 'oui.bin', initd: T + '/init.d/' };
fs.mkdir(P.addons);
fs.writefile(P.addons + '/luci-app-vantage-demo', '');
let logs = [];
let n = start({ ubus, uloop, uci: cursor, rtnl, socket: null, paths: P, now: () => 1000, log: (m) => push(logs, m) });

// ---- objects and modules ------------------------------------------------------
t.ok(published['luci.vantage.addons'] && published['luci.vantage.sync'] && published['vantage.netd'], 'own objects published');
t.ok(published['luci.vantage.demo'], 'module object published: ' + join(' / ', logs));
t.ok(length(filter(logs, (l) => index(l, 'broken') >= 0)) == 1, 'a broken module is logged and left out');
t.eq(published['luci.vantage.demo'].status.call({ args: {} }).name, [ 'Living room TV', 'alias' ], 'module sees identity');

function call(obj, m, args) {
	let deferred = false, reply = null;
	let req = { args: args ?? {}, defer: () => { deferred = true; }, reply: (x) => { reply = x; } };
	let r = published[obj][m].call(req);
	return deferred ? { deferred: true, get: () => reply } : r;
}

let d = call('luci.vantage.addons', 'device', { mac: '00:00:5E:00:53:01' });
t.eq([ d.device.name, d.device.net, d.device.ip4 ], [ 'Living room TV', 'lan', [ '192.0.2.21' ] ], 'device');
t.eq(call('luci.vantage.addons', 'device', { mac: 'x' }), { error: 'invalid' }, 'device invalid');
t.eq(call('luci.vantage.addons', 'device', { mac: '00:00:5e:00:53:99' }), { error: 'not_found' }, 'device not found');
t.eq(call('luci.vantage.addons', 'device', { mac: '02:00:5e:00:53:03' }).device.attach, { kind: 'wifi', radio: null, band: '5g', signal: -61 }, 'hostapd station');
t.ok(call('luci.vantage.addons', 'devices').total >= 5, 'devices');
let sv = call('luci.vantage.addons', 'services');
t.eq([ sv.addons, sv.modules, sv.services.perf.installed ], [ [ 'luci-app-vantage-demo' ], [ 'demo' ], false ], 'services');
t.eq(call('luci.vantage.addons', 'service', { name: 'perf', on: true }), { error: 'not_found' }, 'service not installed');
t.eq(call('luci.vantage.addons', 'service', { name: 'netd', on: false }), { error: 'invalid' }, 'service name checked');

// ---- address classes ------------------------------------------------------------
t.eq(map([ '192.0.2.1', '192.0.2.21', '192.0.2.77', '198.51.100.7', '2001:db8::5', '2001:db8:ffff::9', 'fe80::1', '127.0.0.1', 'fd00::', '224.0.0.1' ], n.classify),
	[ 'r', 'l', 'l', 'i', 'l', 'i', 'x', 'x', 'x', 'x' ], 'classify');
t.ok(n.st.sampler != null, 'sampler on: a module wants it');

// ---- sync methods ---------------------------------------------------------------
let s = call('luci.vantage.sync', 'status');
t.eq([ s.enabled, s.configured, s.key, s.trusted, s.router_id ], [ false, false, false, false, 'r1' ], 'sync status');
t.eq(call('luci.vantage.sync', 'sync_setup', { host: '192.0.2.11; reboot' }), { error: 'invalid' }, 'setup checks the host');
t.eq(call('luci.vantage.sync', 'sync_probe'), { error: 'invalid' }, 'probe needs a server');
let r = call('luci.vantage.sync', 'sync_setup', { host: '192.0.2.11', port: 22, user: 'vantage-sync', router_id: 'r1' });
t.ok(r.deferred, 'setup answers later');
t.eq(configs.vantage_addons.sync.host, '192.0.2.11', 'uci written');
let pr = pop(procs);
t.eq(slice(pr.args, 4), [ P.sync_ssh, 'keygen', '192.0.2.11', '22', 'vantage-sync', 'r1' ], 'sync-ssh argv');
fs.writefile(pr.args[3], '{"ok":true,"pubkey":"ssh-ed25519 AAAAC3Nz"}');
pr.cb(0);
t.eq(r.get(), { ok: true, line: 'restrict,from="192.0.2.1",command="/usr/local/lib/vantage-sync/vantage-sync-recv r1" ssh-ed25519 AAAAC3Nz vantage-r1', router_id: 'r1' }, 'authorized_keys line');
t.eq(call('luci.vantage.sync', 'sync_trust', { fingerprint: 'nope' }), { error: 'invalid' }, 'trust checks the form');
t.eq(call('luci.vantage.sync', 'set', { enabled: 'maybe' }), { error: 'invalid' }, 'set checks');
t.eq(call('luci.vantage.sync', 'set', { enabled: true, interval: 5 }), { error: 'invalid' }, 'interval 15-120 min');
t.eq(call('luci.vantage.sync', 'set', { enabled: true, interval: 30 }), { ok: true }, 'set');
t.eq(configs.vantage_addons.sync.interval, '1800', 'minutes to seconds');
// enabling pulls first: a get went out
let g = pop(procs);
t.eq(slice(g.args, 5, 7), [ 'get', '192.0.2.11' ], 'pull started after enabling');
t.eq(call('luci.vantage.sync', 'sync_now', { blob: '../x' }), { error: 'invalid' }, 'sync_now checks the blob');

// nothing secret in any answer
let all = sprintf('%J', [ s, call('luci.vantage.sync', 'status'), call('vantage.netd', 'status') ]);
t.ok(index(all, 'PRIVATE') < 0 && index(all, 'adguard.secret') < 0, 'no key material');

// stop: modules write their blobs first
call('luci.vantage.sync', 'set', { enabled: false });
t.eq(call('vantage.netd', 'flush').ok, true, 'flush answers');
t.eq(published['luci.vantage.demo'].status.call({ args: {} }).stopped, 1, 'module stop() called on flush');
// closed connections: one delivery for many events, not one each
let got_batches = [];
push(n.st.ct_wants, (b) => push(got_batches, length(b)));
for (let i = 0; i < 50; i++)
	n._deliver_later([ { key: 'k' + i, closed: true } ]);
t.eq(got_batches, [], 'close events wait');
t.ok(n.st.ev_flush != null && length(n.st.ev_pending) == 50, 'one flush timer holds them');
// uloop keeps a fired timer and its callback until cancel()
let fl = n.st.ev_flush;
fl.cb();
t.ok(fl.ms == null && n.st.ev_flush == null, 'a fired flush timer is cancelled');
t.eq(got_batches, [ 50 ], 'delivered together');
n._deliver_later([ { key: 'last', closed: true } ]);
n.shutdown();
t.eq(got_batches, [ 50, 1 ], 'delivered together, also at shutdown');


// ---- AdGuard polls: one at a time, for good ------------------------------------
{
	let socks = [], tms = [], rows = 300;
	let body = () => { let d = []; for (let i = 0; i < rows; i++) push(d, { time: sprintf('2026-12-17T10:%02d:%02dZ', 50 - int(i / 60), 59 - i % 60), client: '192.0.2.21', question: { name: 'a.example.com' }, answer: [] }); return sprintf('HTTP/1.0 200 OK\r\n\r\n%J', { data: d }); };
	let sock_mod = { connect: () => { let k = { left: null, req: '' }; k.send = (r) => { k.req = r; }; k.close = () => null; k.recv = () => { let x = k.left ?? body(); k.left = ''; return x; }; push(socks, k); return k; } };
	let ul = { ...uloop, timer: (ms, cb) => { let x = timer(ms, cb); push(tms, x); return x; }, handle: (k, cb) => { k.cb = cb; return { delete: () => null }; } };
	let m = start({ ubus, uloop: ul, uci: cursor, rtnl, socket: sock_mod, paths: P, now: () => 1000, log: () => null });
	let polls = () => filter(tms, (x) => x.ms != null && x === m.st.dns_timer);
	let cfg = { source: 'adguard', url: 'http://192.0.2.11', user: '', poll: 10 };
	let answer = (k) => { k.cb(); k.cb(); };
	m.ctx.dns.want(cfg);
	let first = m.st.dns_timer;
	first.cb();
	t.ok(first.ms == null, 'a fired poll timer is cancelled');
	t.ok(index(socks[0].req, 'limit=300 ') > 0, 'the first poll asks for the longest page');
	// settings saved while that answer is awaited
	m.ctx.dns.want(cfg);
	let second = m.st.dns_timer;
	answer(socks[0]);
	t.ok(m.st.dns_timer === second, 'the answer to the old settings arms nothing');
	second.cb();
	answer(socks[1]);
	t.eq(length(polls()), 1, 'one poll timer');
	t.eq(m.st.dns_timer.ms, 10000, 'the next poll in 10 s');
	m.st.dns_timer.cb();
	answer(socks[2]);
	m.st.dns_timer.cb();
	t.ok(index(socks[3].req, 'limit=50 ') > 0, 'nothing new: a short page');
	t.eq(m.ctx.dns.status().rows, null, 'internals stay inside');
}

t.done();
