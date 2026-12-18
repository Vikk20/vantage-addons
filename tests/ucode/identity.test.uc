'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as id from 'vantage.addons.identity';

const F = 'tests/fixtures/';
let leases = id.parse_leases(fs.readfile(F + 'dhcp.leases'));
t.eq(length(leases), 3, 'three good leases');
t.eq(leases[1], { mac: '00:00:5e:00:53:02', ip4: '192.0.2.22', host: null }, 'no hostname');

let l6 = id.parse_leases6(json(fs.readfile(F + 'ipv6leases.json')));
t.eq(l6[0].mac, '00:00:5e:00:53:01', 'DUID-LLT');
t.eq(l6[1].mac, '00:00:5e:00:53:02', 'DUID-LL');
t.eq(l6[2].mac, null, 'DUID-EN has no MAC');

let lan = { 'br-lan': 'lan', 'br-guest': 'guest' };
let neigh = id.parse_neigh(json(fs.readfile(F + 'neigh.json')), lan);
t.eq(length(neigh), 6, 'failed and WAN neighbours left out');

let vend = (m) => (substr(m, 0, 8) == '00:00:5e') ? 'Example Corp' : null;
let tb = id.create({ vendor: vend });
id.update(tb, {
	router: [ '192.0.2.1', '2001:db8::1' ],
	leases, leases6: l6, neigh,
	aliases: [ { mac: '00:00:5E:00:53:01', name: 'Living room TV', icon: 'tv' }, { mac: '00:00:5e:00:53:77', name: 'Nobody' } ],
	hosts: [ { mac: '00:00:5e:00:53:02 00:00:5e:00:53:99', name: 'printer-static' } ],
	mdns: json(fs.readfile(F + 'umdns.json')),
	stations: [ { mac: '02:00:5e:00:53:03', radio: 'radio1', band: '5g', signal: -60 } ],
	aps: json(fs.readfile(F + 'aps-report.json'))
}, 1000);

let d1 = id.device(tb, '00:00:5e:00:53:01');
t.eq([ d1.name, d1.src, d1.icon ], [ 'Living room TV', 'alias', 'tv' ], 'alias wins');
t.eq(d1.ip4, [ '192.0.2.21' ], 'v4');
t.eq(d1.ip6, [ '2001:db8::21' ], 'v6 from DUID');
t.eq(d1.net, 'lan', 'network');
let d2 = id.device(tb, '00:00:5e:00:53:02');
t.eq([ d2.name, d2.src ], [ 'printer-static', 'dhcp-static' ], 'static host over lease and mDNS');
let d3 = id.device(tb, '02:00:5e:00:53:03');
t.eq([ d3.name, d3.src ], [ 'client-03', 'dhcp' ], 'lease hostname');
t.eq(d3.attach, { kind: 'wifi', radio: 'radio1', band: '5g', signal: -60 }, 'local station');
let d30 = id.device(tb, '00:00:5e:00:53:30');
t.eq([ d30.name, d30.src ], [ 'client-30', 'mdns' ], 'uncontested mDNS');
let ap = id.device(tb, '02:00:5e:20:00:01');
t.eq([ ap.name, ap.src ], [ 'Private address 00:01', 'private' ], 'private address');
t.eq(ap.attach, { kind: 'ap', ap: 'ap-hall', ssid: 'Harbor-5G', band: '5g', signal: -52 }, 'paired AP station');
t.eq(id.device(tb, '00:00:5e:00:53:77'), null, 'an alias alone lists nothing');

t.eq(id.by_ip(tb, '192.0.2.21'), '00:00:5e:00:53:01', 'by ip');
t.eq(id.by_ip(tb, '2001:db8::23'), '02:00:5e:00:53:03', 'by ip v6');
t.eq(id.by_ip(tb, '192.0.2.1'), 'router', 'router address');
t.eq(id.by_ip(tb, '192.0.2.40'), null, 'two MACs one IPv4: neither');
t.eq(id.status(tb).conflicts, [ { ip: '192.0.2.40', macs: [ '00:00:5e:00:53:40', '00:00:5e:00:53:41' ] } ], 'conflict listed');
let v40 = id.device(tb, '00:00:5e:00:53:40');
t.eq([ v40.name, v40.src ], [ 'Example Corp 53:40', 'vendor' ], 'vendor name');

// a MAC taking an address another one had 30 s ago: neither, for 60 s
id.update(tb, { neigh: [ { mac: '00:00:5e:00:53:50', ip: '192.0.2.21', v6: false, net: 'lan' } ] }, 1030);
t.eq(id.by_ip(tb, '192.0.2.21'), null, 'claimed again within 60 s');
id.update(tb, { neigh: [ { mac: '00:00:5e:00:53:50', ip: '192.0.2.21', v6: false, net: 'lan' } ] }, 1100);
t.eq(id.by_ip(tb, '192.0.2.21'), '00:00:5e:00:53:50', 'settles after 60 s');
t.eq(id.device(tb, '00:00:5e:00:53:01').ip4, [], 'old owner loses it');

// forgotten a day after last seen
id.update(tb, { leases: [] }, 1000 + 86401);
t.eq(id.device(tb, '00:00:5e:00:53:01'), null, 'gone after 24 h');
t.eq(id.device(tb, 'router').name, 'This router', 'router pseudo-device');
t.eq(id.list(tb).total, 1, 'list');
t.done();
