// vantage.addons.vpn.model over small inputs
'use strict';

import { eq, ok, done } from 't';
import * as m from 'vantage.addons.vpn.model';

// configuration: nothing a shell reads reaches the wg command line
eq(m.config({ interface: 'wg0;reboot', policy: 'a b', label: 'x‮y' }), { iface: 'wg0', policy: 'vpn', local: null, label: 'VPN', lan_dev: 'br-lan' }, 'bad config falls back');
eq(m.config({ interface: 'wgz', policy: 'wgvpn', local_policy: 'wglocal', label: 'Exit', lan_device: 'br-lan' }).iface, 'wgz', 'config kept');
eq(m.valid_ifname('$(x)'), null, 'ifname with shell characters');
eq(m.valid_ifname('abcdefghijklmnop'), null, 'ifname over 15');

// wg dump
eq(m.parse_wg_dump(''), null, 'empty dump');
eq(m.parse_wg_dump('a\tb\t51820\toff\n').peers, [], 'no peers');
let d = m.parse_wg_dump('k\tp\t1\toff\nK\t(none)\t[2001:db8::9]:51820\t(none)\t0\t1\t2\toff\n');
eq([ d.peer.endpoint, d.peer.allowed, d.peer.keepalive, d.peer.handshake ], [ '[2001:db8::9]:51820', '', 0, 0 ], 'peer fields');
eq(m.endpoint_host('[2001:db8::9]:51820'), '2001:db8::9', 'v6 endpoint');
eq(m.endpoint_host('203.0.113.9:51820'), '203.0.113.9', 'v4 endpoint');
eq(m.endpoint_host(''), '', 'no endpoint');

eq(m.wg_state(false, 5, 10), 'down', 'down');
eq(m.wg_state(true, 0, 10), 'connecting', 'connecting');
eq(m.wg_state(true, 1000, 1180), 'connected', 'connected at 180 s');
eq(m.wg_state(true, 1000, 1181), 'stale', 'stale after 180 s');

// pbr src_addr
eq(m.split_src('00:00:5E:00:53:01 192.0.2.9 00:00:5e:00:53:01 !foo'), { macs: [ '00:00:5e:00:53:01' ], other: [ '192.0.2.9', '!foo' ] }, 'split src');
eq(m.split_src([ '00:00:5e:00:53:02', '198.51.100.0/24' ]), { macs: [ '00:00:5e:00:53:02' ], other: [ '198.51.100.0/24' ] }, 'split list');
eq(m.new_src('192.0.2.9 00:00:5e:00:53:01', [ '00:00:5e:00:53:02' ]), '192.0.2.9 00:00:5e:00:53:02', 'new src keeps others');
eq(m.new_src([ '00:00:5e:00:53:01' ], [ '00:00:5e:00:53:03' ]), [ '00:00:5e:00:53:03' ], 'list stays a list');
eq(m.new_src('00:00:5e:00:53:01', []), '', 'emptied');

eq(m.clean_macs([ '00-00-5E-00-53-01', '00:00:5e:00:53:01' ]), { macs: [ '00:00:5e:00:53:01' ] }, 'macs normalised and deduplicated');
eq(m.clean_macs('00:00:5e:00:53:01 00:00:5e:00:53:02'), { macs: [ '00:00:5e:00:53:01', '00:00:5e:00:53:02' ] }, 'macs as words');
eq(m.clean_macs([ '00:00:5e:00:53:01; reboot' ]), { error: 'invalid' }, 'injection refused');
eq(m.clean_macs([ '01:00:5e:90:10:fb' ]), { error: 'invalid' }, 'multicast refused');
eq(m.clean_macs([ 5 ]), { error: 'invalid' }, 'number refused');
eq(m.clean_macs({}), { error: 'invalid' }, 'object refused');
let many = [];
for (let i = 0; i < 65; i++)
	push(many, sprintf('02:00:5e:00:53:%02x', i));
eq(m.clean_macs(many), { error: 'too_large' }, 'over 64');
eq(m.clean_macs([]), { macs: [] }, 'none');

// leases and names
let l = m.parse_leases('1 00:00:5e:00:53:01 192.0.2.21 client-01 *\nbad line\n1 zz 192.0.2.1 x *\n1 00:00:5e:00:53:02 192.0.2.22 * *\n');
eq(l, { '00:00:5e:00:53:01': { ip: '192.0.2.21', name: 'client-01' }, '00:00:5e:00:53:02': { ip: '192.0.2.22', name: null } }, 'leases');
let n = m.name_map(l, [ { mac: [ '00:00:5e:00:53:02', '00:00:5e:00:53:03' ], name: 'server-01' } ], [ { mac: '00:00:5e:00:53:01', name: 'TV' }, { mac: '00:00:5e:00:53:04', name: '\u0007' } ]);
eq(n, { '00:00:5e:00:53:01': { name: 'TV', src: 'alias' }, '00:00:5e:00:53:02': { name: 'server-01', src: 'dhcp-static' }, '00:00:5e:00:53:03': { name: 'server-01', src: 'dhcp-static' } }, 'name order and bad names left out');

// neighbours: same MAC twice keeps the lower address
eq(m.online_hosts([
	{ family: 2, dev: 'br-lan', state: 2, dst: '192.0.2.30', lladdr: '00:00:5e:00:53:01' },
	{ family: 2, dev: 'br-lan', state: 2, dst: '192.0.2.3', lladdr: '00:00:5e:00:53:01' },
	{ family: 10, dev: 'br-lan', state: 2, dst: '2001:db8::3', lladdr: '00:00:5e:00:53:02' },
	{ family: 2, dev: 'br-lan', state: 4, dst: '192.0.2.4', lladdr: '00:00:5e:00:53:04' },
	{ family: 2, dev: 'br-lan', state: 128, dst: '192.0.2.5', lladdr: '00:00:5e:00:53:05' }
], 'br-lan'), [ { mac: '00:00:5e:00:53:01', ip: '192.0.2.3' }, { mac: '00:00:5e:00:53:05', ip: '192.0.2.5' } ], 'online hosts');
eq(m.online_hosts(null, 'br-lan'), [], 'no dump');

// tile states
let base = { cfg: m.config({ label: 'Exit' }), ifst: { up: true }, wg: { peer: { handshake: 100, rx: 1, tx: 2 } }, pbr: { on: true, macs: [] } };
eq(m.tile({ ...base, err: 'missing' }, 120).state, 'err', 'missing interface');
eq(m.tile({ ...base, ifst: { up: false }, wg: null }, 120).state, 'off', 'down');
eq(m.tile({ ...base, wg: { peer: { handshake: 0 } } }, 120).state, 'warn', 'connecting');
let stale = m.tile(base, 1000);
eq([ stale.state, stale.items[1] ], [ 'warn', { label: 'Last handshake', value: 900, unit: 's', level: 'warn' } ], 'stale');
eq(m.tile({ ...base, pbr: { on: false, macs: [ '00:00:5e:00:53:01' ] } }, 120).note, 'Policy routing (pbr) is off', 'pbr off');
eq(m.tile({ ...base, busy: true }, 120).note, 'Applying routing', 'busy');
let big = [];
for (let i = 0; i < 12; i++)
	push(big, sprintf('02:00:5e:00:53:%02x', i));
let t = m.tile({ ...base, pbr: { on: true, macs: big } }, 120);
eq([ length(t.items[4].rows), t.items[4].total ], [ 8, 12 ], 'rows capped, total kept');
ok(length(t.items) <= 8, 'at most 8 items');
for (let it in t.items)
	ok(length(it.label) <= 32, 'label length ' + it.label);
ok(length(t.title) <= 32 && length(t.note) <= 64, 'title and note lengths');

// Tailscale
eq(m.valid_prefix('192.0.2.0/24'), '192.0.2.0/24', 'v4 prefix');
eq(m.valid_prefix('2001:DB8::/32'), '2001:db8::/32', 'v6 prefix canonical');
eq(m.valid_prefix('192.0.2.0/33'), null, 'v4 /33');
eq(m.valid_prefix('2001:db8::/129'), null, 'v6 /129');
eq(m.valid_prefix('192.0.2.0'), null, 'no length');
eq(m.valid_prefix('192.0.2.0/24;x'), null, 'junk');
eq(m.safe_auth_url('https://login.example.com/a/0123'), 'https://login.example.com/a/0123', 'auth url');
eq(m.safe_auth_url('javascript:alert(1)'), '', 'not https');
eq(m.safe_auth_url('https://x.example/"><b>'), '', 'odd characters');

let status = { Peer: {
	a: { ID: 'nA', HostName: 'a', ExitNodeOption: true },
	b: { ID: 'nB', HostName: 'b', ExitNodeOption: false },
	c: { ID: 'nC', HostName: 'c', ExitNodeOption: true, ShareeNode: true }
} };
let prefs = { AdvertiseRoutes: [ '192.0.2.0/24', '0.0.0.0/0', '::/0' ] };
eq(m.ts_patch({ acceptDns: false, shieldsUp: true }, status, prefs).patch, { CorpDNS: false, CorpDNSSet: true, ShieldsUp: true, ShieldsUpSet: true }, 'flags');
eq(m.ts_patch({ acceptDns: 'yes' }, status, prefs), { error: 'invalid', field: 'acceptDns' }, 'flag type');
eq(m.ts_patch({ advertiseRoutes: '198.51.100.0/24, 192.0.2.0/24' }, status, prefs).patch,
	{ AdvertiseRoutes: [ '198.51.100.0/24', '192.0.2.0/24', '0.0.0.0/0', '::/0' ], AdvertiseRoutesSet: true }, 'routes keep the exit offer');
eq(m.ts_patch({ advertiseExitNode: false }, status, prefs).patch, { AdvertiseRoutes: [ '192.0.2.0/24' ], AdvertiseRoutesSet: true }, 'stop offering exit');
eq(m.ts_patch({ advertiseRoutes: [ '0.0.0.0/0' ] }, status, prefs), { error: 'invalid', field: 'advertiseRoutes' }, 'exit route as a route');
eq(m.ts_patch({ advertiseRoutes: 'x' }, status, prefs), { error: 'invalid', field: 'advertiseRoutes' }, 'bad route');
eq(m.ts_patch({ exitNode: 'nA' }, status, prefs).patch, { ExitNodeID: 'nA', ExitNodeIDSet: true, ExitNodeIP: '', ExitNodeIPSet: true }, 'exit node');
eq(m.ts_patch({ exitNode: 'nB' }, status, prefs), { error: 'invalid', field: 'exitNode' }, 'not offering');
eq(m.ts_patch({ exitNode: 'nC' }, status, prefs), { error: 'invalid', field: 'exitNode' }, 'shared-in node');
eq(m.ts_patch({ exitNode: '' }, status, prefs).patch.ExitNodeID, '', 'exit node off');
eq(m.ts_patch({ hostname: 'router-1' }, status, prefs).patch, { Hostname: 'router-1', HostnameSet: true }, 'hostname');
eq(m.ts_patch({ hostname: '-x' }, status, prefs), { error: 'invalid', field: 'hostname' }, 'hostname leading hyphen');
eq(m.ts_patch({ hostname: 'a b' }, status, prefs), { error: 'invalid', field: 'hostname' }, 'hostname space');
eq(m.ts_patch({}, status, prefs).patch, {}, 'nothing');
eq(m.ts_patch('x', status, prefs), { error: 'invalid', field: 'prefs' }, 'not an object');

eq(m.ts_full(null, null, { installed: false }), { v: 1, installed: false }, 'not installed');
eq(m.ts_full(null, null, { installed: true, error: 'busy' }), { v: 1, installed: true, ok: false, error: 'busy' }, 'no answer');
eq(m.ts_full({ BackendState: '<b>', Version: '1.2.3-x' }, null, { installed: true }).state, 'Unknown', 'odd state');

eq(m.parse_http('HTTP/1.0 200 OK\r\nA: b\r\n\r\n{}'), { code: 200, body: '{}' }, 'http');
eq(m.parse_http('garbage'), null, 'not http');

done();
