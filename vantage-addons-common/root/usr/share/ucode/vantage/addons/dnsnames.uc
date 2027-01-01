// vantage-addons-common: remote address -> the DNS name a device looked
// up. A cache (LRU, at most 20,000 addresses) fed by one of two sources:
// AdGuard Home's query log over HTTP, or dnsmasq's query log through
// logread. The parsers here are pure; the daemon owns the socket and the
// child process and hands their bytes in.
// SPDX-License-Identifier: GPL-3.0-or-later
//
//   let c = create([max]);
//   add(c, { ip, name, chain, client, at, ttl })
//   lookup(c, device_ip, remote_ip, now) -> { name, chain } | null
//   touch(c, remote_ip, now)             a flow to it is open: keep it
//   prune(c, now)
//
//   adguard_request(url, user, password[, rows]) -> { host, port, request } | { error }
//   http_response(raw) -> { status, body } | { error }
//   adguard_items(c, obj, cursor, is_router) -> { added, cursor, gap } | { error }
//   dnsmasq_line(c, st, line, now, is_router)

'use strict';

import * as v from 'vantage.addons.validate';

const MAX = 20000;
const CLIENT_FRESH_S = 1800;   // a device's own lookup wins for this long
const MIN_KEEP_S = 900;        // entries live at least this long
const OPEN_KEEP_S = 1800;      // ... and this much past a flow seen open
const PENDING_S = 5;           // dnsmasq: a query waits this long for its reply
const MAX_CLIENTS = 16;        // per address
const PAGE = 300;              // rows of AdGuard's log read at most
const PAGE_MIN = 50;
const OLD_RUN = 20;            // that many known rows in a row: the rest is known too
const ANSWER_MAX = 2 * 1024 * 1024;

export function create(max) {
	return { max: max ?? MAX, byip: {}, n: 0, names: 0, gap: false };
}

function evict(c, k) {
	for (let ip in keys(c.byip)) {
		if (k-- <= 0)
			break;
		delete c.byip[ip];
		c.n--;
	}
}

// re-inserting moves a key to the end: insertion order is the LRU order
function put(c, ip, e) {
	if (exists(c.byip, ip))
		delete c.byip[ip];
	else
		c.n++;
	c.byip[ip] = e;
	if (c.n > c.max)
		evict(c, c.n - c.max + int(c.max / 10));
}


export function add(c, x) {
	let ip = x.ip, now = x.at, e = c.byip[ip];
	if (!e || e.name != x.name)
		e = { name: x.name, chain: x.chain ?? [], at: now, end: now + (x.ttl ?? 0), clients: e?.clients ?? {} };
	else {
		e.at = now;
		let end = now + (x.ttl ?? 0);
		if (end > e.end)
			e.end = end;
		if (x.chain && length(x.chain))
			e.chain = x.chain;
	}
	if (x.client) {
		delete e.clients[x.client];
		e.clients[x.client] = { at: now, name: e.name, chain: e.chain };
		let ks = keys(e.clients);
		if (length(ks) > MAX_CLIENTS)
			delete e.clients[ks[0]];
	}
	put(c, ip, e);
	c.names++;
	return e;
}

function alive(e, now) {
	let end = e.end;
	if (e.at + MIN_KEEP_S > end)
		end = e.at + MIN_KEEP_S;
	if (e.open && e.open + OPEN_KEEP_S > end)
		end = e.open + OPEN_KEEP_S;
	return now < end;
}

// a name this device looked up in the last 30 min wins; else the newest
// lookup of anyone's
export function lookup(c, device_ip, remote_ip, now) {
	let e = c.byip[remote_ip];
	if (!e || !alive(e, now))
		return null;
	let mine = device_ip ? e.clients[device_ip] : null;
	if (mine && now - mine.at < CLIENT_FRESH_S)
		return { name: mine.name, chain: mine.chain, own: true };
	return { name: e.name, chain: e.chain, own: false };
}

export function touch(c, ip, now) {
	let e = c.byip[ip];
	if (e)
		e.open = now;
}

export function prune(c, now) {
	for (let ip, e in c.byip)
		if (!alive(e, now)) {
			delete c.byip[ip];
			c.n--;
		}
}

export function size(c) {
	return c.n;
}

// ---- AdGuard Home ---------------------------------------------------

// http://host[:port][/path], host IPv4, [IPv6] or a DNS name
export function parse_url(url) {
	if (type(url) != 'string' || length(url) > 200)
		return null;
	if (substr(url, 0, 8) == 'https://')
		return { error: 'https_unsupported' };
	if (substr(url, 0, 7) != 'http://')
		return null;
	let rest = substr(url, 7), path = '', slash = index(rest, '/');
	if (slash >= 0) {
		path = substr(rest, slash);
		rest = substr(rest, 0, slash);
	}
	let host = rest, port = 80;
	if (substr(rest, 0, 1) == '[') {
		let e = index(rest, ']');
		if (e < 0)
			return null;
		host = substr(rest, 1, e - 1);
		let tail = substr(rest, e + 1);
		if (length(tail)) {
			if (substr(tail, 0, 1) != ':')
				return null;
			port = v.int_in(substr(tail, 1), 1, 65535);
		}
		host = v.ipv6(host);
	}
	else {
		let p = index(rest, ':');
		if (p >= 0) {
			port = v.int_in(substr(rest, p + 1), 1, 65535);
			host = substr(rest, 0, p);
		}
		host = v.ipv4(host) ?? v.dnsname(host);
	}
	if (!host || port == null)
		return null;
	for (let i = 0; i < length(path); i++) {
		let ch = ord(path, i);
		if (ch <= 32 || ch >= 127 || ch == 63 || ch == 35)
			return null;
	}
	if (substr(path, -1) == '/')
		path = substr(path, 0, -1);
	return { host, port, path };
}

function printable(s, max) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > max)
		return false;
	for (let i = 0; i < length(s); i++) {
		let ch = ord(s, i);
		if (ch < 32 || ch == 127)
			return false;
	}
	return true;
}

export function adguard_request(url, user, password, rows) {
	let u = parse_url(url);
	if (!u || u.error)
		return { error: u?.error ?? 'invalid' };
	let hdr = (index(u.host, ':') >= 0) ? '[' + u.host + ']' : u.host;
	if (u.port != 80)
		hdr += ':' + u.port;
	let req = 'GET ' + u.path + '/control/querylog?limit=' + (rows ?? PAGE) + ' HTTP/1.0\r\n' +
		'Host: ' + hdr + '\r\n' +
		'Accept: application/json\r\n';
	if (user != null && length(user)) {
		if (!printable(user, 64) || index(user, ':') >= 0 || !printable(password ?? 'x', 128))
			return { error: 'invalid' };
		req += 'Authorization: Basic ' + b64enc(user + ':' + (password ?? '')) + '\r\n';
	}
	req += 'Connection: close\r\n\r\n';
	return { host: u.host, port: u.port, request: req };
}

export function http_response(raw) {
	if (type(raw) != 'string' || substr(raw, 0, 5) != 'HTTP/')
		return { error: 'not_json' };
	if (length(raw) > ANSWER_MAX + 16384)
		return { error: 'too_large' };
	let eol = index(raw, '\r\n'), line = substr(raw, 0, eol), f = split(line, ' ');
	let status = int(f[1] ?? 0);
	let sep = index(raw, '\r\n\r\n');
	if (sep < 0)
		return { error: 'not_json' };
	return { status, body: substr(raw, sep + 4) };
}

// RFC 3339 ("2026-12-17T10:20:30.123456789+05:30") -> UNIX ms
export function rfc3339(s) {
	if (type(s) != 'string' || length(s) < 20 || length(s) > 40)
		return null;
	let y = int(substr(s, 0, 4)), mo = int(substr(s, 5, 2)), d = int(substr(s, 8, 2));
	let h = int(substr(s, 11, 2)), mi = int(substr(s, 14, 2)), se = int(substr(s, 17, 2));
	if (substr(s, 4, 1) != '-' || substr(s, 7, 1) != '-' || substr(s, 13, 1) != ':' || mo < 1 || mo > 12 || d < 1 || d > 31)
		return null;
	let i = 19, frac = 0;
	if (substr(s, i, 1) == '.') {
		let j = i + 1, digits = '';
		while (j < length(s) && ord(s, j) >= 48 && ord(s, j) <= 57) {
			digits += substr(s, j, 1);
			j++;
		}
		frac = int(substr(digits + '000', 0, 3));
		i = j;
	}
	let off = 0, z = substr(s, i, 1);
	if (z == '+' || z == '-') {
		off = int(substr(s, i + 1, 2)) * 60 + int(substr(s, i + 4, 2));
		if (z == '-')
			off = -off;
	}
	else if (z != 'Z' && z != 'z')
		return null;
	// days from civil (proleptic Gregorian)
	let yy = (mo <= 2) ? y - 1 : y;
	let era = int((yy >= 0 ? yy : yy - 399) / 400);
	let yoe = yy - era * 400;
	let doy = int((153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5) + d - 1;
	let doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy;
	let days = era * 146097 + doe - 719468;
	return ((days * 86400 + h * 3600 + mi * 60 + se - off * 60) * 1000) + frac;
}

// rows to ask for next: most polls find a handful of new ones, and reading
// 300 known ones again each time was most of the service's work
export function adguard_rows(fresh) {
	let n = (fresh ?? PAGE) * 3;
	return (n < PAGE_MIN) ? PAGE_MIN : (n > PAGE) ? PAGE : n;
}

// one page of /control/querylog, the newest row first.
// cursor = { t: ms, seen: { 'name client': true } }
export function adguard_items(c, obj, cursor, is_router) {
	if (type(obj) != 'object' || type(obj.data) != 'array')
		return { error: 'not_json' };
	cursor ??= { t: 0, seen: {} };
	let added = 0, fresh = 0, old = 0, newest = cursor.t, newest_seen = {}, total = length(obj.data), todo = [];

	for (let it in obj.data) {
		if (type(it) != 'object')
			continue;
		let t = rfc3339(it.time);
		let q = it.question, name = v.dnsname(q?.name), client = v.ip(it.client);
		if (t == null || !name || !client)
			continue;
		let tag = name + ' ' + client;
		if (t < cursor.t || (t == cursor.t && cursor.seen[tag])) {
			if (++old >= OLD_RUN)
				break;
			continue;
		}
		old = 0;
		fresh++;
		if (t > newest) {
			newest = t;
			newest_seen = {};
		}
		if (t == newest)
			newest_seen[tag] = true;

		let chain = [], addrs = [];
		for (let a in it.answer ?? []) {
			if (type(a) != 'object')
				continue;
			if (a.type == 'A' || a.type == 'AAAA') {
				let ip = v.ip(a.value);
				if (ip)
					push(addrs, [ ip, (type(a.ttl) == 'int') ? a.ttl : 0 ]);
			}
			else if (a.type == 'CNAME') {
				let cn = v.dnsname(a.value);
				if (cn && length(chain) < 8)
					push(chain, cn);
			}
		}
		let own = is_router(client) ? null : client, at = int(t / 1000);
		for (let a in addrs) {
			push(todo, { ip: a[0], name, chain, client: own, at, ttl: a[1] });
			added++;
		}
	}
	// the page is newest first: the newest lookup must be the last one in
	for (let x in reverse(todo))
		add(c, x);

	if (newest == cursor.t)
		for (let k in keys(cursor.seen))
			newest_seen[k] = true;

	// a full page of new items: some may have been missed in between
	let full = (cursor.t > 0 && fresh >= total), gap = (full && total >= PAGE);
	c.gap = gap;
	return { added, items: total, fresh, full, gap, cursor: { t: newest, seen: newest_seen } };
}

// ---- dnsmasq log ----------------------------------------------------

export function dnsmasq_state() {
	return { pending: {}, cname: null };
}

// "... dnsmasq[1234]: query[A] example.com from 192.0.2.23"
// "... dnsmasq[1234]: reply example.com is 198.51.100.7"
// "... dnsmasq[1234]: reply www.example.com is <CNAME>"
// "... dnsmasq[1234]: cached example.com is 198.51.100.7"
// With log-queries=extra a serial and client/port come first.
export function dnsmasq_line(c, st, line, now, is_router) {
	let p = index(line, 'dnsmasq[');
	if (p < 0)
		return 0;
	let rest = substr(line, p + 8), q = index(rest, ']: ');
	if (q < 0)
		return 0;
	let f = split(substr(rest, q + 3), ' ');
	// extra format: "<serial> <client>/<port> verb ..."
	if (length(f) > 3 && ord(f[0], 0) >= 48 && ord(f[0], 0) <= 57 && index(f[1], '/') > 0) {
		f = slice(f, 2);
	}
	let verb = f[0];

	if (substr(verb, 0, 6) == 'query[') {
		let qt = substr(verb, 6, -1);
		if ((qt != 'A' && qt != 'AAAA') || f[2] != 'from')
			return 0;
		let name = v.dnsname(f[1]), client = v.ip(f[3]);
		if (name && client) {
			st.pending[name] = { client, at: now, root: name };
			if (length(keys(st.pending)) > 512)
				for (let k, x in st.pending)
					if (now - x.at > PENDING_S)
						delete st.pending[k];
		}
		return 0;
	}

	if ((verb != 'reply' && verb != 'cached') || f[2] != 'is' || length(f) < 4)
		return 0;

	let name = v.dnsname(f[1]);
	if (!name)
		return 0;
	let pq = st.pending[name];
	if (pq && now - pq.at > PENDING_S)
		pq = null;

	if (f[3] == '<CNAME>') {
		// this name points on; the next reply lines are the target's
		let root = pq ?? ((st.cname && now - st.cname.at <= PENDING_S) ? st.cname : null);
		st.cname = { client: root?.client, at: now, root: root?.root ?? name, chain: [ ...(root?.chain ?? []) ] };
		if (root?.root && root.root != name)
			push(st.cname.chain, name);
		return 0;
	}

	let ip = v.ip(f[3]);
	if (!ip)
		return 0;

	let root = name, chain = [], client = pq?.client;
	if (!pq && st.cname && now - st.cname.at <= PENDING_S) {
		root = st.cname.root;
		chain = [ ...st.cname.chain, name ];
		client = st.cname.client;
	}
	if (length(chain) > 8)
		chain = slice(chain, 0, 8);
	add(c, { ip, name: root, chain, client: (client && !is_router(client)) ? client : null, at: now, ttl: 0 });
	return 1;
}
