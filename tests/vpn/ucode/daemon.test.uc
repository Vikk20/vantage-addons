// vantage.addons.vpn.daemon with stand-ins: writes only in the write
// methods, exactly the pbr fields and the LocalAPI requests named
'use strict';

import { eq, ok, done } from 't';
import * as fake from 'fake';
import { start } from 'vantage.addons.vpn.daemon';

const REQ = { args: { ubus_rpc_session: '0123' } };

function boot(o) {
	let e = fake.env(o);
	let d = start(e.D);
	return { ...e, d, vpn: d.objects['luci.vantage.vpn'], tile: d.objects['vantage.tile.wgvpn'] };
}

function writes(log) {
	return filter(log, (x) => x[0] != 'get');
}

// published names: ours only, never upstream's Tailscale tile
{
	let b = boot();
	eq(sort(keys(b.d.objects)), [ 'luci.vantage.vpn', 'vantage.tile.wgvpn' ], 'objects');
	eq(sort(keys(b.vpn)), [ 'ts_down', 'ts_get', 'ts_set', 'ts_up', 'wg_down', 'wg_get', 'wg_hosts', 'wg_set', 'wg_up' ], 'methods');
	eq(sort(keys(b.D.ubus.published)), [ 'luci.vantage.vpn', 'vantage.tile.wgvpn' ], 'published');
}

// reads change nothing and start nothing but wg's dump
{
	let b = boot({ admin: true });
	b.vpn.wg_get.call(REQ);
	b.vpn.wg_hosts.call(REQ);
	b.vpn.ts_get.call(REQ);
	b.tile.status.call(REQ);
	eq(b.log.uci, [], 'no uci writes on reads');
	eq(b.log.proc, [ '/usr/bin/wg show wg0 dump 2>/dev/null' ], 'one wg dump (fresh for 5 s)');
	eq(map(b.log.api, (x) => x[0]), [ 'status', 'prefs' ], 'LocalAPI reads only');
	eq(filter(b.log.ubus, (x) => x[1] in [ 'up', 'down' ]), [], 'no interface calls');
}

// read-only login: no login link
{
	let b = boot({ admin: false });
	ok(!exists(b.vpn.ts_get.call(REQ), 'authURL'), 'no authURL without the write grant');
	let a = boot({ admin: true });
	eq(a.vpn.ts_get.call(REQ).authURL, 'https://login.example.com/a/0123abcd', 'authURL with it');
	ok(!exists(a.vpn.ts_get.call({ args: {} }), 'authURL'), 'no session, no link');
}

// wg_set
{
	let b = boot();
	let r = b.vpn.wg_set.call({ args: { macs: [ '00:00:5E:00:53:02', '00:00:5e:00:53:01' ], ubus_rpc_session: 'x' } });
	eq(r, { ok: true, macs: [ '00:00:5e:00:53:02', '00:00:5e:00:53:01' ] }, 'set answer');
	eq(writes(b.log.uci), [
		[ 'set', 'pbr', 'vpn', 'src_addr', '192.0.2.99 00:00:5e:00:53:02 00:00:5e:00:53:01' ],
		[ 'set', 'pbr', 'vpn', 'enabled', '1' ],
		[ 'set', 'pbr', 'vpnlocal', 'enabled', '1' ],
		[ 'commit', 'pbr' ]
	], 'pbr written, other entries kept');
	eq(b.log.proc, [ [ '/etc/init.d/pbr', 'reload' ] ], 'pbr reloaded by argv');
	eq(b.vpn.wg_set.call({ args: { macs: [] } }), { error: 'busy' }, 'busy while pbr reloads');
	ok(b.vpn.wg_get.call(REQ).busy, 'busy shown');
	b.log.cb(0);
	eq(b.vpn.wg_set.call({ args: { macs: [] } }), { ok: true, macs: [] }, 'emptied');
	eq(slice(writes(b.log.uci), 4), [
		[ 'set', 'pbr', 'vpn', 'src_addr', '192.0.2.99' ],
		[ 'set', 'pbr', 'vpn', 'enabled', '0' ],
		[ 'set', 'pbr', 'vpnlocal', 'enabled', '0' ],
		[ 'commit', 'pbr' ]
	], 'policies off when empty');
}
{
	let b = boot();
	for (let bad in [ [ '00:00:5e:00:53:01 ; reboot' ], 'x', [ '01:00:5e:90:10:01' ], null, { a: 1 } ])
		ok(b.vpn.wg_set.call({ args: { macs: bad } }).error == 'invalid', 'refused ' + sprintf('%J', bad));
	eq(b.log.uci, [], 'nothing written for refused input');
	eq(b.log.proc, [], 'nothing started for refused input');
	b.s.uci.pbr.vpn['.type'] = 'rule';
	eq(b.vpn.wg_set.call({ args: { macs: [] } }), { error: 'not_found' }, 'policy missing');
}

// wg_up / wg_down through netifd
{
	let b = boot();
	eq(b.vpn.wg_down.call(REQ), { ok: true }, 'down');
	eq(filter(b.log.ubus, (x) => x[1] == 'down'), [ [ 'network.interface.wg0', 'down', null ] ], 'netifd down');
	let m = boot({ iface: null });
	eq(m.vpn.wg_up.call(REQ), { error: 'not_found' }, 'no interface');
	eq(m.tile.status.call(REQ).state, 'err', 'tile: no interface');
}

// Tailscale writes
{
	let b = boot();
	eq(b.vpn.ts_set.call({ args: { prefs: { acceptRoutes: true, exitNode: 'nExit1CNTRL', hostname: 'router-2' } } }), { ok: true }, 'ts_set');
	let p = filter(b.log.api, (x) => x[0] == 'patch');
	eq(p, [ [ 'patch', { RouteAll: true, RouteAllSet: true, ExitNodeID: 'nExit1CNTRL', ExitNodeIDSet: true, ExitNodeIP: '', ExitNodeIPSet: true, Hostname: 'router-2', HostnameSet: true } ] ], 'one PATCH, validated fields only');
	eq(b.vpn.ts_set.call({ args: { prefs: { exitNode: 'nShared3CNTRL' } } }), { error: 'invalid', field: 'exitNode' }, 'shared-in exit node refused');
	eq(b.vpn.ts_set.call({ args: { prefs: { hostname: 'a;b' } } }), { error: 'invalid', field: 'hostname' }, 'hostname refused');
	eq(length(filter(b.log.api, (x) => x[0] == 'patch')), 1, 'no PATCH for refused input');
	eq(b.vpn.ts_down.call(REQ), { ok: true }, 'down');
	eq(b.log.api[length(b.log.api) - 1], [ 'patch', { WantRunning: false, WantRunningSet: true } ], 'down is WantRunning false');
}
{
	let st = json(fake.fixture('ts-status.json'));
	st.BackendState = 'NeedsLogin';
	let b = boot({ ts_status: st });
	eq(b.vpn.ts_up.call(REQ), { ok: true }, 'up');
	eq(map(b.log.api, (x) => x[0]), [ 'patch', 'status', 'prefs', 'login' ], 'up then interactive login');
	ok(b.vpn.ts_get.call(REQ).needsLogin, 'needs login shown');
}
{
	let b = boot({ ts: false });
	eq(b.vpn.ts_get.call(REQ), { v: 1, installed: false }, 'no tailscaled socket');
	eq(b.vpn.ts_up.call(REQ), { error: 'unavailable' }, 'up without tailscaled');
	eq(b.log.api, [], 'socket not asked');
	let d = boot({ api_down: true });
	eq(d.vpn.ts_get.call(REQ), { v: 1, installed: true, ok: false, error: 'unavailable' }, 'tailscaled not answering');
	eq(d.vpn.ts_set.call({ args: { prefs: { shieldsUp: true } } }), { error: 'unavailable' }, 'set without an answer');
}

// the LocalAPI request on the wire: HTTP/1.0, tailscale's Host, no Origin
{
	let rec = { sent: [] };
	let chunks = [ 'HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{"Back', 'endState":"Stopped"}' ];
	let sock = { AF_UNIX: 1, SOCK_STREAM: 1, SOL_SOCKET: 1, SO_SNDTIMEO: 21, SO_RCVTIMEO: 20,
		create: () => ({
			setopt: () => true,
			connect: (p) => { rec.path = p; return true; },
			send: (t) => { push(rec.sent, t); return length(t); },
			recv: () => shift(chunks) ?? '',
			close: () => null
		}) };
	let e = fake.env();
	delete e.D.localapi;
	e.D.socket = sock;
	let d = start(e.D);
	eq(d.objects['luci.vantage.vpn'].ts_down.call(REQ), { ok: true }, 'down over the socket');
	eq(rec.path, '/var/run/tailscale/tailscaled.sock', 'socket path');
	eq(rec.sent, [ 'PATCH /localapi/v0/prefs HTTP/1.0\r\nHost: local-tailscaled.sock\r\nContent-Type: application/json\r\nContent-Length: 48\r\n\r\n{ "WantRunning": false, "WantRunningSet": true }' ], 'request text');
}

done();
