'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as dn from 'vantage.addons.dnsnames';

const ROUTER = { '192.0.2.1': true };
let is_router = (ip) => !!ROUTER[ip];

t.eq(dn.rfc3339('2026-12-17T10:00:01Z'), 1797501601000, 'rfc3339 utc');
t.eq(dn.rfc3339('2026-12-17T15:30:01.250+05:30'), 1797501601250, 'rfc3339 offset and fraction');
t.eq(dn.rfc3339('1970-01-01T00:00:00Z'), 0, 'epoch');
t.eq(dn.rfc3339('nope'), null, 'bad time');

t.eq(dn.parse_url('http://192.0.2.11:3000'), { host: '192.0.2.11', port: 3000, path: '' }, 'url');
t.eq(dn.parse_url('http://[2001:db8::11]:3000/adguard/'), { host: '2001:db8::11', port: 3000, path: '/adguard' }, 'url v6 path');
t.eq(dn.parse_url('https://192.0.2.11'), { error: 'https_unsupported' }, 'https');
t.eq(dn.parse_url('http://192.0.2.11/a b'), null, 'space in path');
t.eq(dn.parse_url('http://x;y'), null, 'bad host');

let rq = dn.adguard_request('http://192.0.2.11:3000', 'admin', 'secret');
t.eq(rq.request, 'GET /control/querylog?limit=300 HTTP/1.0\r\nHost: 192.0.2.11:3000\r\nAccept: application/json\r\nAuthorization: Basic YWRtaW46c2VjcmV0\r\nConnection: close\r\n\r\n', 'request');
t.eq(dn.adguard_request('http://192.0.2.11', 'a\r\nX: y', 'p').error, 'invalid', 'header injection refused');
t.eq(dn.http_response('HTTP/1.1 401 Unauthorized\r\nX: y\r\n\r\n{}').status, 401, 'status');
t.eq(dn.http_response('garbage').error, 'not_json', 'not http');

let c = dn.create();
let res = dn.adguard_items(c, json(fs.readfile('tests/fixtures/adguard-querylog.json')), null, is_router);
t.eq([ res.added, res.items, res.gap ], [ 2, 5, false ], 'two answers kept, bad items skipped');
let now = 1797501700;
t.eq(dn.lookup(c, '192.0.2.30', '198.51.100.7', now), { name: 'www.example.com', chain: [ 'cdn.example.net' ], own: false }, 'network-wide (router asked)');
t.eq(dn.lookup(c, '192.0.2.21', '2001:db8:ffff::1', now).own, true, 'client-specific');
t.eq(dn.lookup(c, '192.0.2.21', '198.51.100.66', now), null, 'bad name not stored');
let again = dn.adguard_items(c, json(fs.readfile('tests/fixtures/adguard-querylog.json')), res.cursor, is_router);
t.eq(again.added, 0, 'cursor skips what was seen');
t.eq(dn.lookup(c, null, '198.51.100.7', now + 3600), null, 'expired after 15 min');
dn.touch(c, '198.51.100.7', now + 600);
t.ok(dn.lookup(c, null, '198.51.100.7', now + 2000) != null, 'kept while a flow is open');
t.eq(dn.adguard_items(c, { nope: 1 }).error, 'not_json', 'no data array');

// a short page is enough while few rows are new; a full one is told
t.eq([ dn.adguard_rows(null), dn.adguard_rows(0), dn.adguard_rows(40), dn.adguard_rows(300) ], [ 300, 50, 120, 300 ], 'rows to ask for next');
t.ok(index(dn.adguard_request('http://192.0.2.11', null, null, 50).request, 'limit=50 ') > 0, 'rows asked for');
function page(from, count) {
	let data = [];
	for (let i = 0; i < count; i++)
		push(data, { time: sprintf('2026-12-17T10:%02d:%02dZ', int((from - i) / 60), (from - i) % 60), client: '192.0.2.21',
			question: { name: 'h' + (from - i) + '.example.com' }, answer: [ { type: 'A', value: '198.51.100.' + ((from - i) % 250), ttl: 60 } ] });
	return { data };
}
let pc = dn.create(), p1 = dn.adguard_items(pc, page(500, 300), null, is_router);
t.eq([ p1.fresh, p1.full, p1.gap ], [ 300, false, false ], 'first page: nothing is missing');
let p2 = dn.adguard_items(pc, page(507, 50), p1.cursor, is_router);
t.eq([ p2.fresh, p2.added, p2.full, p2.gap ], [ 7, 7, false, false ], 'only the new rows');
let p3 = dn.adguard_items(pc, page(600, 50), p2.cursor, is_router);
t.eq([ p3.full, p3.gap ], [ true, false ], 'a short page full of new rows: ask for more');
let p4 = dn.adguard_items(pc, page(600, 300), p2.cursor, is_router);
t.eq([ p4.fresh, p4.full, p4.gap ], [ 93, false, false ], 'the long one reaches what is known');
t.ok(dn.adguard_items(pc, page(1200, 300), p4.cursor, is_router).gap, 'more than the longest page: a gap');

// LRU: the oldest go first
let small = dn.create(10);
for (let i = 0; i < 12; i++)
	dn.add(small, { ip: '198.51.100.' + i, name: 'n' + i + '.example', at: 100 });
t.ok(dn.size(small) <= 10, 'capped');
t.eq(dn.lookup(small, null, '198.51.100.0', 100), null, 'oldest evicted');
t.ok(dn.lookup(small, null, '198.51.100.11', 100) != null, 'newest kept');

let d = dn.create(), st = dn.dnsmasq_state(), n = 0;
for (let line in split(trim(fs.readfile('tests/fixtures/dnsmasq.log')), '\n'))
	n += dn.dnsmasq_line(d, st, line, 2000, is_router);
t.eq(n, 4, 'four address answers');
t.eq(dn.lookup(d, '192.0.2.21', '198.51.100.7', 2000), { name: 'www.example.com', chain: [ 'edge.example.net', 'media.example.net' ], own: true }, 'CNAME chain to the name asked');
t.eq(dn.lookup(d, '192.0.2.22', '2001:db8:ffff::2', 2000).own, true, 'cached answer, client');
t.eq(dn.lookup(d, '192.0.2.23', '203.0.113.80', 2000).name, 'chat.example.com', 'log-queries=extra format');
t.eq(dn.lookup(d, '192.0.2.1', '198.51.100.99', 2000).own, false, 'router query is network-wide');
// a shared address: each device's own lookup, and the newest one for others
{
	let cn = dn.create();
	dn.add(cn, { ip: '203.0.113.5', name: 'a.example', client: '192.0.2.5', at: 1000, ttl: 300 });
	dn.add(cn, { ip: '203.0.113.5', name: 'b.example', client: '192.0.2.6', at: 1010, ttl: 300 });
	t.eq(dn.lookup(cn, '192.0.2.5', '203.0.113.5', 1020).name, 'a.example', 'its own lookup');
	t.eq(dn.lookup(cn, '192.0.2.7', '203.0.113.5', 1020).name, 'b.example', 'the newest for another device');
}

t.done();
