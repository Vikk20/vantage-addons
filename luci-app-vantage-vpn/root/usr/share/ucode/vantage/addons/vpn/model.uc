// luci-app-vantage-vpn: the pure part of vantage-vpnd. Parses what the
// service reads (wg's dump, pbr's policy, the bridge's neighbours, the
// DHCP leases, tailscaled's status and prefs) and makes every answer of
// luci.vantage.vpn and vantage.tile.wgvpn from it. No I/O here: the
// service (vantage.addons.vpn.daemon) reads and writes; the tests feed
// this module fixtures.
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Words for the tile are English, marked with _ for LuCI's scanner (the
// dashboard looks them up in this package's catalogue). Data is never
// marked.

'use strict';

import * as v from 'vantage.addons.validate';

export const STALE_S = 180;          // no handshake for this long: stale
export const ONLINE_S = 600;         // a STALE neighbour confirmed within this long counts as online
export const MAX_MACS = 64;          // devices a policy may route
export const MAX_HOSTS = 256;        // rows of wg_hosts
export const MAX_PEERS = 128;        // tailnet peers answered
export const MAX_ROUTES = 32;        // advertised routes accepted
export const MAX_HEALTH = 8;         // tailscaled warnings answered
export const TILE_ROWS = 8;          // rows the dashboard shows
export const EVERY = 10;             // s, the tile's every
export const PAGE = 'admin/insights/vpn';

const RE_IFNAME = /^[A-Za-z0-9_.-]{1,15}$/;
const RE_SECTION = /^[A-Za-z0-9_]{1,64}$/;
const RE_HOSTNAME = /^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)?$/;
const RE_NODEID = /^[A-Za-z0-9_-]{1,64}$/;
const RE_PREFIX = /^([0-9A-Fa-f.:]{2,45})\/([0-9]{1,3})$/;
const RE_AUTHURL = /^https:\/\/[A-Za-z0-9.-]{1,253}(\/[A-Za-z0-9._~\/?=&%:+-]*)?$/;
const RE_HTTP = /^HTTP\/1\.[01] ([0-9]{3})[ \r]/;
const RE_REGION = /^[A-Za-z0-9-]{1,16}$/;
const RE_CC = /^[A-Z]{2}$/;

// neighbour states (linux/neighbour.h)
const NUD_REACHABLE = 0x02, NUD_STALE = 0x04, NUD_DELAY = 0x08, NUD_PROBE = 0x10, NUD_PERMANENT = 0x80;
const AF_INET = 2;

const NETFILTER = { '0': 'off', '1': 'nodivert', '2': 'on' };

function _(s) {
	return s;
}

// ------------------------------------------------------------ small helpers

function str(x) {
	return (type(x) == 'string') ? x : '';
}

function num(x) {
	return (type(x) == 'int' || type(x) == 'double') ? x : 0;
}

// a text from another program, kept to printable bytes and a length
function plain(s, max) {
	s = str(s);
	let out = '';
	for (let i = 0; i < length(s) && length(out) < max; i++) {
		let c = ord(s, i);
		if (c >= 32 && c != 127)
			out += chr(c);
	}
	return out;
}

// a name another device chose: one display text or nothing
function name_of(s) {
	return (type(s) == 'string' && length(s)) ? v.display(s) : null;
}

export function valid_ifname(s) {
	return (type(s) == 'string' && match(s, RE_IFNAME)) ? s : null;
}

export function valid_section(s) {
	return (type(s) == 'string' && match(s, RE_SECTION)) ? s : null;
}

// a whitespace-separated option or a uci list -> its words
export function words(x) {
	if (type(x) == 'array')
		x = join(' ', map(x, (e) => '' + e));
	return filter(split(trim(str(x)), /[ \t\n]+/), (w) => length(w));
}

function ip_key(ip) {
	let a = iptoarr(ip ?? '');
	if (!a)
		return 1e15;
	let n = 0;
	for (let b in a)
		n = n * 256 + b;
	return (length(a) == 4) ? n : 1e12 + (a[14] * 256 + a[15]);
}

// ------------------------------------------------------------ configuration

// /etc/config/vantage-wgvpn main: the values or their defaults
export function config(raw) {
	raw = (type(raw) == 'object') ? raw : {};
	return {
		iface: valid_ifname(raw.interface) ?? 'wg0',
		policy: valid_section(raw.policy) ?? 'vpn',
		local: valid_section(raw.local_policy),
		label: name_of(raw.label) ?? 'VPN',
		lan_dev: valid_ifname(raw.lan_device) ?? 'br-lan'
	};
}

// ------------------------------------------------------------ WireGuard

// `wg show <iface> dump`: the interface's line (private key, public key,
// port, fwmark: only the port is kept) and one line per peer
export function parse_wg_dump(text) {
	let lines = filter(split(str(text), '\n'), (l) => length(trim(l)));
	if (!length(lines))
		return null;
	let me = split(lines[0], '\t');
	if (length(me) < 3)
		return null;
	let peers = [];
	for (let i = 1; i < length(lines) && length(peers) < 16; i++) {
		let f = split(lines[i], '\t');
		if (length(f) < 8)
			continue;
		push(peers, {
			key: plain(f[0], 64),
			endpoint: (f[2] == '(none)') ? '' : plain(f[2], 64),
			allowed: (f[3] == '(none)') ? '' : plain(f[3], 512),
			handshake: +f[4] || 0,
			rx: +f[5] || 0,
			tx: +f[6] || 0,
			keepalive: (f[7] == 'off') ? 0 : (+f[7] || 0)
		});
	}
	return { port: +me[2] || 0, peers, peer: peers[0] };
}

// "203.0.113.9:51820" / "[2001:db8::9]:51820" -> the address
export function endpoint_host(ep) {
	ep = str(ep);
	if (substr(ep, 0, 1) == '[') {
		let e = index(ep, ']');
		return (e > 1) ? substr(ep, 1, e - 1) : '';
	}
	let c = rindex(ep, ':');
	return (c > 0) ? substr(ep, 0, c) : ep;
}

// down | connecting (up, no handshake yet) | connected | stale
export function wg_state(up, handshake, now) {
	if (!up)
		return 'down';
	if (!handshake)
		return 'connecting';
	return (now - handshake <= STALE_S) ? 'connected' : 'stale';
}

// pbr's src_addr -> { macs, other } (other: anything not a MAC, kept as it is)
export function split_src(x) {
	let macs = [], other = [], seen = {};
	for (let w in words(x)) {
		let m = v.mac(w);
		if (m && length(w) == 17) {
			if (!seen[m]) {
				seen[m] = true;
				push(macs, m);
			}
		}
		else
			push(other, w);
	}
	return { macs, other };
}

// wg_set's macs -> { macs } | { error }
export function clean_macs(x) {
	if (type(x) == 'string')
		x = words(x);
	if (type(x) != 'array')
		return { error: 'invalid' };
	if (length(x) > MAX_MACS)
		return { error: 'too_large' };
	let out = [], seen = {};
	for (let e in x) {
		let m = v.mac(e);
		if (!m || v.mac_multicast(m) || m == '00:00:00:00:00:00')
			return { error: 'invalid' };
		if (!seen[m]) {
			seen[m] = true;
			push(out, m);
		}
	}
	return { macs: out };
}

// the policy's new src_addr: what was not a MAC stays, then the MACs, in
// the option's own shape (a list stays a list)
export function new_src(cur, macs) {
	let all = [ ...split_src(cur).other, ...macs ];
	if (type(cur) == 'array')
		return all;
	return join(' ', all);
}

// /tmp/dhcp.leases -> { mac: { ip, name } }
export function parse_leases(text) {
	let out = {};
	for (let l in split(str(text), '\n')) {
		let f = split(trim(l), /[ \t]+/);
		if (length(f) < 4)
			continue;
		let mac = v.mac(f[1]), ip = v.ipv4(f[2]);
		if (!mac || !ip)
			continue;
		out[mac] = { ip, name: (f[3] == '*') ? null : name_of(f[3]) };
	}
	return out;
}

// names by MAC: the dashboard's aliases, then static DHCP hosts, then leases
// statics/aliases: [ { mac (a word, words or list), name } ]
export function name_map(leases, statics, aliases) {
	let out = {};
	for (let mac, l in leases ?? {})
		if (l.name)
			out[mac] = { name: l.name, src: 'dhcp' };
	for (let src in [ [ statics, 'dhcp-static' ], [ aliases, 'alias' ] ])
		for (let e in src[0] ?? []) {
			let n = name_of(e?.name);
			if (!n)
				continue;
			for (let w in words(e.mac)) {
				let m = v.mac(w);
				if (m)
					out[m] = { name: n, src: src[1] };
			}
		}
	return out;
}

// rtnl neighbour dump -> [ { mac, ip } ] online on dev (IPv4, one a MAC)
export function online_hosts(dump, dev) {
	let out = [], seen = {};
	for (let n in (type(dump) == 'array') ? dump : []) {
		if (type(n) != 'object' || n.dev != dev || (n.family != null && n.family != AF_INET))
			continue;
		let s = +n.state || 0;
		let conf = n.cacheinfo?.confirmed;
		let on = (s & (NUD_REACHABLE | NUD_DELAY | NUD_PROBE | NUD_PERMANENT)) ||
			((s & NUD_STALE) && type(conf) == 'int' && conf / 100 <= ONLINE_S);
		if (!on)
			continue;
		let mac = v.mac(n.lladdr), ip = v.ipv4(n.dst);
		if (!mac || !ip || mac == '00:00:00:00:00:00' || v.mac_multicast(mac))
			continue;
		if (seen[mac]) {
			if (ip_key(ip) < ip_key(seen[mac].ip))
				seen[mac].ip = ip;
			continue;
		}
		seen[mac] = { mac, ip };
		push(out, seen[mac]);
	}
	return out;
}

// the page's device list: online LAN devices and the routed ones (online
// or not), routed first, then by address
export function host_rows(online, macs, names, leases) {
	let rows = [], seen = {}, via = {};
	for (let m in macs ?? [])
		via[m] = true;
	for (let h in online ?? []) {
		seen[h.mac] = true;
		push(rows, { mac: h.mac, ip: h.ip, online: true, via: !!via[h.mac] });
	}
	for (let m in macs ?? [])
		if (!seen[m]) {
			seen[m] = true;
			push(rows, { mac: m, ip: leases?.[m]?.ip ?? '', online: false, via: true });
		}
	for (let r in rows) {
		let n = names?.[r.mac];
		r.name = n?.name ?? '';
		r.src = n?.src ?? '';
	}
	sort(rows, (a, b) => (b.via - a.via) || (b.online - a.online) || (ip_key(a.ip) - ip_key(b.ip)) ||
		((a.mac < b.mac) ? -1 : (a.mac > b.mac) ? 1 : 0));
	let total = length(rows);
	return { v: 1, hosts: slice(rows, 0, MAX_HOSTS), total };
}

// the tunnel's addresses from netifd's interface status
function tun_addrs(ifst) {
	let out = [];
	for (let k in [ 'ipv4-address', 'ipv6-address' ])
		for (let a in (type(ifst?.[k]) == 'array') ? ifst[k] : [])
			if (type(a?.address) == 'string')
				push(out, a.address + ((type(a.mask) == 'int') ? '/' + a.mask : ''));
	return out;
}

// s: { cfg, ifst, wg, pbr: { on, policy, local, macs }, busy, err, cc }
export function wg_full(s, now) {
	let p = s.wg?.peer, up = !!s.ifst?.up;
	return {
		v: 1,
		at: now,
		error: s.err ?? null,
		label: s.cfg.label,
		iface: s.cfg.iface,
		state: s.err ? 'missing' : wg_state(up, p?.handshake, now),
		up,
		uptime: num(s.ifst?.uptime),
		addresses: tun_addrs(s.ifst),
		port: s.wg?.port ?? 0,
		mtu: s.mtu ?? 0,
		endpoint: p?.endpoint ?? '',
		country: s.cc ?? '',
		allowed: p?.allowed ?? '',
		keepalive: p?.keepalive ?? 0,
		peerKey: p?.key ?? '',
		handshake: p?.handshake ?? 0,
		rx: p?.rx ?? 0,
		tx: p?.tx ?? 0,
		pbr: {
			on: !!s.pbr?.on,
			policy: s.cfg.policy,
			found: !!s.pbr?.found,
			enabled: !!s.pbr?.enabled
		},
		busy: !!s.busy,
		macs: s.pbr?.macs ?? []
	};
}

// vantage.tile.wgvpn status (docs/TILES.md, v 1)
export function tile(s, now, names, leases) {
	let base = { v: 1, title: _('WireGuard VPN'), icon: 'lock', every: EVERY, page: PAGE };
	if (s.err)
		return { ...base, state: 'err', note: _('The tunnel\'s interface is missing'), items: [] };

	let p = s.wg?.peer, up = !!s.ifst?.up;
	let st = wg_state(up, p?.handshake, now);
	let macs = s.pbr?.macs ?? [];
	let state = 'ok', note = _('Connected');

	if (st == 'down') {
		state = 'off';
		note = _('Tunnel is down');
	}
	else if (st == 'connecting') {
		state = 'warn';
		note = _('Waiting for a handshake');
	}
	else if (st == 'stale') {
		state = 'warn';
		note = _('No handshake for over 3 minutes');
	}
	else if (s.busy)
		note = _('Applying routing');
	else if (length(macs) && !s.pbr?.on) {
		state = 'warn';
		note = _('Policy routing (pbr) is off');
	}

	let items = [ { label: _('Exit'), text: s.cfg.label } ];
	if (s.cc && match(s.cc, RE_CC))
		push(items, { label: _('Server country'), text: s.cc });
	if (p?.handshake)
		push(items, { label: _('Last handshake'), value: max(0, now - p.handshake), unit: 's', ...((st == 'stale') ? { level: 'warn' } : {}) });
	if (up) {
		push(items, { label: _('Received'), value: p?.rx ?? 0, unit: 'B', rate: true, trend: true });
		push(items, { label: _('Sent'), value: p?.tx ?? 0, unit: 'B', rate: true });
	}
	if (length(macs)) {
		let rows = [];
		for (let m in slice(macs, 0, TILE_ROWS))
			push(rows, [ names?.[m]?.name ?? m, leases?.[m]?.ip ?? m ]);
		push(items, { label: _('Devices via VPN'), rows, total: length(macs) });
	}
	else
		push(items, { label: _('Devices via VPN'), value: 0 });

	return { ...base, state, note, items };
}

// ------------------------------------------------------------ Tailscale

function ts_ips(list) {
	let v4 = '', v6 = '';
	for (let ip in (type(list) == 'array') ? slice(list, 0, 8) : []) {
		if (!v4 && v.ipv4(ip))
			v4 = v.ipv4(ip);
		else if (!v6 && v.ipv6(ip))
			v6 = v.ipv6(ip);
	}
	return [ v4, v6 ];
}

function is_exit_route(r) {
	return r == '0.0.0.0/0' || r == '::/0';
}

// a prefix in canonical form, or null
export function valid_prefix(s) {
	let m = (type(s) == 'string') ? match(s, RE_PREFIX) : null;
	if (!m)
		return null;
	let a = iptoarr(m[1]), bits = +m[2];
	if (!a || bits > length(a) * 8 || (length(a) == 4 && index(m[1], ':') >= 0))
		return null;
	return arrtoip(a) + '/' + bits;
}

export function adv_routes(prefs) {
	let out = [];
	for (let r in (type(prefs?.AdvertiseRoutes) == 'array') ? prefs.AdvertiseRoutes : [])
		if (type(r) == 'string' && !is_exit_route(r) && length(out) < MAX_ROUTES)
			push(out, plain(r, 64));
	return out;
}

export function offers_exit(prefs) {
	for (let r in (type(prefs?.AdvertiseRoutes) == 'array') ? prefs.AdvertiseRoutes : [])
		if (is_exit_route(r))
			return true;
	return false;
}

function dns_short(s) {
	return plain(rtrim(str(s), '.'), 253);
}

// tailscaled's peers, without nodes shared in from outside the tailnet
export function ts_peers(status) {
	let out = [];
	for (let k, p in (type(status?.Peer) == 'object') ? status.Peer : {}) {
		if (type(p) != 'object' || p.ShareeNode)
			continue;
		let ip = ts_ips(p.TailscaleIPs);
		push(out, {
			id: (type(p.ID) == 'string' && match(p.ID, RE_NODEID)) ? p.ID : '',
			name: name_of(p.HostName) ?? '',
			dnsName: dns_short(p.DNSName),
			ip: ip[0],
			ip6: ip[1],
			os: plain(p.OS, 16),
			online: !!p.Online,
			active: !!p.Active,
			exitNode: !!p.ExitNode,
			exitNodeOption: !!p.ExitNodeOption,
			curAddr: plain(p.CurAddr, 64),
			relay: (type(p.Relay) == 'string' && match(p.Relay, RE_REGION)) ? p.Relay : '',
			rx: num(p.RxBytes),
			tx: num(p.TxBytes),
			lastSeen: plain(p.LastSeen, 40)
		});
	}
	sort(out, (a, b) => (b.active - a.active) || (b.online - a.online) ||
		((a.name < b.name) ? -1 : (a.name > b.name) ? 1 : 0));
	return out;
}

export function safe_auth_url(u) {
	return (type(u) == 'string' && length(u) <= 768 && match(u, RE_AUTHURL)) ? u : '';
}

// ts_get: o = { installed, error, admin, at }
export function ts_full(status, prefs, o) {
	if (!o.installed)
		return { v: 1, installed: false };
	if (type(status) != 'object')
		return { v: 1, installed: true, ok: false, error: o.error ?? 'unavailable' };

	let ip = ts_ips(status.Self?.TailscaleIPs);
	let peers = ts_peers(status);
	let health = [];
	for (let h in (type(status.Health) == 'array') ? slice(status.Health, 0, MAX_HEALTH) : [])
		push(health, plain(h, 300));
	let state = (type(status.BackendState) == 'string' && match(status.BackendState, /^[A-Za-z]{1,32}$/)) ? status.BackendState : 'Unknown';

	let out = {
		v: 1,
		installed: true,
		ok: true,
		at: o.at,
		state,
		needsLogin: state == 'NeedsLogin',
		version: plain(split(str(status.Version), '-')[0], 32),
		ip4: ip[0],
		ip6: ip[1],
		dnsName: dns_short(status.Self?.DNSName),
		tailnet: plain(status.CurrentTailnet?.Name, 64),
		relay: (type(status.Self?.Relay) == 'string' && match(status.Self.Relay, RE_REGION)) ? status.Self.Relay : '',
		health,
		peers: slice(peers, 0, MAX_PEERS),
		total: length(peers),
		prefsOk: type(prefs) == 'object',
		prefs: {
			acceptDns: !!prefs?.CorpDNS,
			acceptRoutes: !!prefs?.RouteAll,
			advertiseExitNode: offers_exit(prefs),
			advertiseRoutes: adv_routes(prefs),
			exitNode: (type(prefs?.ExitNodeID) == 'string' && match(prefs.ExitNodeID, RE_NODEID)) ? prefs.ExitNodeID : '',
			exitNodeAllowLan: !!prefs?.ExitNodeAllowLANAccess,
			shieldsUp: !!prefs?.ShieldsUp,
			hostname: (type(prefs?.Hostname) == 'string' && match(prefs.Hostname, RE_HOSTNAME)) ? prefs.Hostname : '',
			netfilter: NETFILTER['' + prefs?.NetfilterMode] ?? ''
		}
	};
	// the login link lets whoever opens it put this router in their
	// tailnet: only for a login that may start Tailscale
	if (o.admin)
		out.authURL = safe_auth_url(status.AuthURL);
	return out;
}

// ts_set's prefs -> { patch } (a MaskedPrefs body) | { error, field }
export function ts_patch(a, status, prefs) {
	if (type(a) != 'object')
		return { error: 'invalid', field: 'prefs' };
	let mp = {};
	let bad = (f) => ({ error: 'invalid', field: f });

	for (let f in [ [ 'acceptDns', 'CorpDNS' ], [ 'acceptRoutes', 'RouteAll' ],
			[ 'exitNodeAllowLan', 'ExitNodeAllowLANAccess' ], [ 'shieldsUp', 'ShieldsUp' ] ]) {
		if (a[f[0]] == null)
			continue;
		if (type(a[f[0]]) != 'bool')
			return bad(f[0]);
		mp[f[1]] = a[f[0]];
		mp[f[1] + 'Set'] = true;
	}

	if (a.advertiseRoutes != null || a.advertiseExitNode != null) {
		let list;
		if (a.advertiseRoutes == null)
			list = adv_routes(prefs);
		else {
			let raw = a.advertiseRoutes;
			if (type(raw) == 'string')
				raw = filter(split(raw, /[ ,\t\n]+/), (x) => length(x));
			if (type(raw) != 'array' || length(raw) > MAX_ROUTES)
				return bad('advertiseRoutes');
			list = [];
			for (let r in raw) {
				let p = valid_prefix(r);
				if (!p || is_exit_route(p))
					return bad('advertiseRoutes');
				if (index(list, p) < 0)
					push(list, p);
			}
		}
		if (a.advertiseExitNode != null && type(a.advertiseExitNode) != 'bool')
			return bad('advertiseExitNode');
		let exit = (a.advertiseExitNode != null) ? a.advertiseExitNode : offers_exit(prefs);
		if (exit)
			push(list, '0.0.0.0/0', '::/0');
		mp.AdvertiseRoutes = list;
		mp.AdvertiseRoutesSet = true;
	}

	if (a.exitNode != null) {
		if (type(a.exitNode) != 'string')
			return bad('exitNode');
		if (a.exitNode != '') {
			let found = false;
			for (let p in ts_peers(status))
				if (p.id != '' && p.id == a.exitNode && p.exitNodeOption)
					found = true;
			if (!found)
				return bad('exitNode');
		}
		mp.ExitNodeID = a.exitNode;
		mp.ExitNodeIDSet = true;
		mp.ExitNodeIP = '';
		mp.ExitNodeIPSet = true;
	}

	if (a.hostname != null) {
		if (type(a.hostname) != 'string' || !match(a.hostname, RE_HOSTNAME))
			return bad('hostname');
		mp.Hostname = a.hostname;
		mp.HostnameSet = true;
	}

	return { patch: mp };
}

// an HTTP/1.0 answer -> { code, body } | null
export function parse_http(raw) {
	raw = str(raw);
	let sep = index(raw, '\r\n\r\n');
	let m = match(substr(raw, 0, 64), RE_HTTP);
	if (sep < 0 || sep > 8192 || !m)
		return null;
	return { code: +m[1], body: substr(raw, sep + 4) };
}
