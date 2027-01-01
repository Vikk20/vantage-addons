// vantage-addons-common: device identity. A MAC-keyed table of the
// devices this router knows of, with their addresses, a name and where
// the name came from, the network and where they are attached. Pure
// except for optional seek-based OUI table lookup (oui_open/oui_lookup).
// SPDX-License-Identifier: GPL-3.0-or-later
//
//   let o = oui_open(path) -> reader | { error }
//   oui_lookup(o, mac) -> 'Example Corp' | null
//   oui_close(o)
//   let t = create({ oui?: path | reader | false, vendor?: fn(mac) -> 'Example Corp' | null });
//   update(t, src, now)            src: see below, any member may be missing
//   device(t, mac) -> answer | null
//   list(t[, limit]) -> { devices: [ answer ], total }
//   by_ip(t, ip) -> mac | 'router' | null
//   status(t) -> { devices, conflicts: [ { ip, macs } ] }
//
// src = {
//   leases:   parse_leases(text of /tmp/dhcp.leases)
//   leases6:  parse_leases6(ubus dhcp ipv6leases)
//   neigh:    parse_neigh(rtnl neighbour dump, { dev: net } of LAN devices)
//   aliases:  [ { mac, name, icon } ]          uci vantage, client sections
//   hosts:    [ { mac: [..] | 'a b', name, ip } ] uci dhcp, host sections
//   mdns:     ubus umdns hosts answer { 'name.local': { ipv4, ipv6 } }
//   stations: [ { mac, radio, ifname, band, signal } ]   this router's APs
//   aps:      ubus vantage.collector report answer
//   router:   [ address, ... ]                 the router's own
// }

'use strict';

import * as fs from 'fs';
import { unpack } from 'struct';
import * as v from 'vantage.addons.validate';

export const DEFAULT_OUI = '/usr/share/vantage-addons/oui.bin';
const OUI_MAX_SIZE = 4 * 1024 * 1024;
const KEEP_S = 86400;        // a device stays listed this long after a source last named it
const OLD_IP_S = 3600;       // an address no source has named for this long is not shown
const ATTACH_S = 120;        // where a device is attached, without news of it
const NUD_REACHABLE = 0x02;
const CLAIM_S = 60;          // two MACs claiming one IPv4 within this: neither
const NUD_OK = 0x02 | 0x04 | 0x08 | 0x10 | 0x80;   // reachable, stale, delay, probe, permanent
const LIST_MAX = 512;

function rd(fh, off, n) {
	if (!fh.seek(off, 0))
		return null;
	let d = fh.read(n);
	return (d != null && length(d) == n) ? d : null;
}

function bsearch_rec(fh, off, count, rec_size, fmt, key_fn, target) {
	let lo = 0, hi = count - 1;
	while (lo <= hi) {
		let m = (lo + hi) >> 1;
		let data = rd(fh, off + m * rec_size, rec_size);
		if (!data)
			return null;
		let u = unpack(fmt, data);
		if (!u)
			return null;
		let k = key_fn(u);
		if (k == target)
			return u[length(u) - 1];
		if (k < target)
			lo = m + 1;
		else
			hi = m - 1;
	}
	return null;
}

function decode_str(o, id) {
	let blk = id >> 4, slot = id & 15;
	if (blk >= o.n_blk)
		return null;
	let hdr = rd(o.fh, o.off_blk + blk * 3, 6);
	if (!hdr)
		return null;
	let u = unpack('>HBHB', hdr);
	if (!u)
		return null;
	let s_off = (u[0] << 8) | u[1], e_off = (u[2] << 8) | u[3];
	if (e_off < s_off || e_off - s_off > 4096 || o.off_str + e_off > o.size)
		return null;
	let buf = rd(o.fh, o.off_str + s_off, e_off - s_off);
	if (!buf)
		return null;
	let pos = 0, blen = length(buf), cur = '';
	for (let i = 0; i <= slot; i++) {
		if (pos >= blen)
			return null;
		let lcp = ord(buf, pos);
		pos++;
		if (lcp > length(cur))
			return null;
		// no start offset to index: the router's ucode ignores it
		let nul = index(substr(buf, pos), '\0');
		if (nul < 0)
			return null;
		nul += pos;
		cur = substr(cur, 0, lcp) + substr(buf, pos, nul - pos);
		pos = nul + 1;
	}
	let out = '', n = length(cur), run = 0;
	for (let i = 0; i < n; i++) {
		let c = ord(cur, i);
		if (c >= 1 && c <= length(o.toks)) {
			if (i > run)
				out += substr(cur, run, i - run);
			out += o.toks[c - 1];
			run = i + 1;
		}
	}
	if (run < n)
		out += substr(cur, run);
	return length(out) ? out : null;
}

export function oui_open(path) {
	let p = path ?? DEFAULT_OUI;
	let st = fs.stat(p);
	if (!st || st.type != 'file')
		return { error: 'missing' };
	if (st.size < 36 || st.size > OUI_MAX_SIZE)
		return { error: 'bad' };
	let fh = fs.open(p, 'r');
	if (!fh)
		return { error: 'missing' };
	let h = rd(fh, 0, 36);
	let u = h ? unpack('>4sHHIIIHBBIII', h) : null;
	if (!u || u[0] != 'VOUI' || u[1] != 1) {
		fh.close();
		return { error: 'bad' };
	}
	let n_mal = u[3], n_mam = u[4], n_mas = u[5], n_blk = u[6], n_tok = u[7];
	let off_tok = u[9], off_blk = u[10], off_str = u[11];
	let off_mal = 36, off_mam = off_mal + n_mal * 5, off_mas = off_mam + n_mam * 6;
	if (n_tok > 31 || off_mas + n_mas * 7 > off_tok || off_tok > off_blk ||
	    off_blk + (n_blk + 1) * 3 > off_str || off_str > st.size) {
		fh.close();
		return { error: 'bad' };
	}
	let toks = [];
	if (n_tok > 0) {
		let tb = rd(fh, off_tok, off_blk - off_tok);
		if (!tb) {
			fh.close();
			return { error: 'bad' };
		}
		let pos = 0, tlen = length(tb);
		for (let i = 0; i < n_tok; i++) {
			if (pos >= tlen) {
				fh.close();
				return { error: 'bad' };
			}
			let l = ord(tb, pos);
			pos++;
			if (pos + l > tlen) {
				fh.close();
				return { error: 'bad' };
			}
			push(toks, substr(tb, pos, l));
			pos += l;
		}
	}
	return {
		fh, size: st.size,
		n_mal, n_mam, n_mas, n_blk,
		off_mal, off_mam, off_mas, off_blk, off_str,
		toks
	};
}

export function oui_close(o) {
	o?.fh?.close();
	if (o)
		o.fh = null;
}

export function oui_lookup(o, mac) {
	if (!o || o.error || !o.fh)
		return null;
	let m = v.mac(mac);
	if (!m || v.mac_local(m) || v.mac_multicast(m))
		return null;
	let b0 = hex(substr(m, 0, 2)), b1 = hex(substr(m, 3, 2)), b2 = hex(substr(m, 6, 2)),
		b3 = hex(substr(m, 9, 2)), b4 = hex(substr(m, 12, 2));
	let sid = null;
	if (o.n_mas > 0)
		sid = bsearch_rec(o.fh, o.off_mas, o.n_mas, 7, '>IBH',
			(u) => (u[0] << 4) | u[1],
			(((b0 << 24) | (b1 << 16) | (b2 << 8) | b3) << 4) | (b4 >> 4));
	if (sid == null && o.n_mam > 0)
		sid = bsearch_rec(o.fh, o.off_mam, o.n_mam, 6, '>IH',
			(u) => u[0],
			(b0 << 20) | (b1 << 12) | (b2 << 4) | (b3 >> 4));
	if (sid == null && o.n_mal > 0)
		sid = bsearch_rec(o.fh, o.off_mal, o.n_mal, 5, '>HBH',
			(u) => (u[0] << 8) | u[1],
			(b0 << 16) | (b1 << 8) | b2);
	return (sid != null) ? decode_str(o, sid) : null;
}

export function create(opts) {
	let oui_obj = (type(opts?.oui) == 'object') ? opts.oui : null;
	let oui_path = (opts?.vendor != null || opts?.oui === false || oui_obj != null)
		? null
		: (opts?.oui ?? DEFAULT_OUI);
	return {
		vendor: opts?.vendor ?? null,
		oui: oui_obj,
		oui_path,
		oui_tried: oui_obj != null,
		oui_owned: false,
		dev: {},            // mac -> record
		ip4: {},            // ip -> { mac, at }
		ip6: {},            // ip -> { mac, at }
		conflict: {},       // ip -> { macs, until }
		router: {},         // own addresses
		at: 0
	};
}

export function close(t) {
	if (t?.oui_owned) {
		oui_close(t.oui);
		t.oui = null;
	}
}

// /tmp/dhcp.leases: "<expiry> <mac> <ip> <hostname|*> <client id|*>"
export function parse_leases(text) {
	let out = [];
	for (let line in split(text ?? '', '\n')) {
		let f = split(line, ' ');
		if (length(f) < 4)
			continue;
		let mac = v.mac(f[1]), ip = v.ipv4(f[2]);
		if (!mac || !ip)
			continue;
		push(out, { mac, ip4: ip, host: (f[3] != '*') ? v.display(f[3]) : null });
	}
	return out;
}

// a MAC from a DUID-LLT (1) or DUID-LL (3) of hardware type Ethernet
export function duid_mac(duid) {
	if (type(duid) != 'string')
		return null;
	let d = lc(duid), h = null;
	if (substr(d, 0, 8) == '00010001' && length(d) == 28)
		h = substr(d, 16);
	else if (substr(d, 0, 8) == '00030001' && length(d) == 20)
		h = substr(d, 8);
	return h ? v.mac(h) : null;
}

// odhcpd's ubus dhcp ipv6leases: { device: { <dev>: { leases: [ ... ] } } }
export function parse_leases6(o) {
	let out = [];
	for (let dev, d in o?.device ?? {}) {
		for (let l in d?.leases ?? []) {
			let mac = duid_mac(l?.duid), ips = [];
			for (let a in l?.['ipv6-addr'] ?? []) {
				let ip = v.ipv6(a?.address);
				if (ip)
					push(ips, ip);
			}
			if (!length(ips))
				continue;
			push(out, { mac, ip6: ips, host: (type(l.hostname) == 'string' && length(l.hostname)) ? v.display(l.hostname) : null });
		}
	}
	return out;
}

// rtnl RTM_GETNEIGH dump -> [ { mac, ip, v6, net } ], LAN devices only
export function parse_neigh(dump, lan) {
	let out = [];
	for (let n in dump ?? []) {
		if (!(n?.state & NUD_OK) || !exists(lan ?? {}, n.dev))
			continue;
		let mac = v.mac(n.lladdr);
		if (!mac || mac == '00:00:00:00:00:00' || v.mac_multicast(mac))
			continue;
		let ip = v.ip(n.dst);
		if (!ip)
			continue;
		// how long ago the device itself was last heard; an entry stays listed
		// for hours after that
		let age = (!(n.state & NUD_REACHABLE) && type(n.cacheinfo?.confirmed) == 'int') ? int(n.cacheinfo.confirmed / 100) : 0;
		push(out, { mac, ip, v6: index(ip, ':') >= 0, net: lan[n.dev], ...(age > 0 ? { age } : {}) });
	}
	return out;
}

function rec(t, mac, now) {
	let d = t.dev[mac];
	if (!d)
		d = t.dev[mac] = { mac, ip4: {}, ip6: {}, seen: null, first: now };
	d.listed = now;
	return d;
}

function claim(t, ip, mac, now) {
	if (index(ip, ':') >= 0) {
		t.ip6[ip] = { mac, at: now };
		return;
	}
	let c = t.ip4[ip];
	if (c && c.mac != mac && now - c.at < CLAIM_S) {
		t.conflict[ip] = { macs: sort([ c.mac, mac ]), until: now + CLAIM_S };
	}
	t.ip4[ip] = { mac, at: now };
}

function strip_local(n) {
	return (substr(n, -6) == '.local') ? substr(n, 0, -6) : n;
}

function short_mac(mac) {
	return substr(mac, 12);
}

function vendor_of(t, mac) {
	if (v.mac_local(mac) || v.mac_multicast(mac))
		return null;
	if (t.vendor)
		return t.vendor(mac);
	if (!t.oui_tried && t.oui_path) {
		t.oui_tried = true;
		let o = oui_open(t.oui_path);
		if (!o.error) {
			t.oui = o;
			t.oui_owned = true;
		}
	}
	return t.oui ? oui_lookup(t.oui, mac) : null;
}

// name order: alias, static DHCP host, DHCP lease, mDNS (uncontested),
// vendor, private address
function name_of(t, d) {
	if (d.alias)
		return [ d.alias, 'alias' ];
	if (d.static_name)
		return [ d.static_name, 'dhcp-static' ];
	if (d.host)
		return [ d.host, 'dhcp' ];
	if (d.mdns)
		return [ d.mdns, 'mdns' ];
	if (v.mac_local(d.mac))
		return [ 'Private address ' + short_mac(d.mac), 'private' ];
	let vend = vendor_of(t, d.mac);
	if (vend)
		return [ vend + ' ' + short_mac(d.mac), 'vendor' ];
	return [ 'Device ' + short_mac(d.mac), 'vendor' ];
}

export function by_ip(t, ip) {
	if (t.router[ip])
		return 'router';
	if (index(ip, ':') >= 0)
		return t.ip6[ip]?.mac;
	if (t.conflict[ip])
		return null;
	return t.ip4[ip]?.mac;
}

export function update(t, src, now) {
	t.at = now;

	if (src.router != null) {
		t.router = {};
		for (let a in src.router) {
			let ip = v.ip(a);
			if (ip)
				t.router[ip] = true;
		}
	}

	// a lease lists a device, it does not say the device is there: it outlives
	// the device by hours
	if (src.leases != null) {
		for (let d in values(t.dev))
			d.host = null;
		for (let l in src.leases) {
			let d = rec(t, l.mac, now);
			d.host = l.host;
			claim(t, l.ip4, l.mac, now);
			d.ip4[l.ip4] = now;
		}
	}

	for (let l in src.leases6 ?? []) {
		if (!l.mac)
			continue;
		let d = rec(t, l.mac, now);
		if (l.host && !d.host)
			d.host = l.host;
		for (let ip in l.ip6) {
			claim(t, ip, l.mac, now);
			d.ip6[ip] = now;
		}
	}

	// two MACs answering for one IPv4 in the same dump: neither
	if (src.neigh != null) {
		let seen4 = {};
		for (let n in src.neigh) {
			if (!n.v6) {
				if (seen4[n.ip] && seen4[n.ip] != n.mac)
					t.conflict[n.ip] = { macs: sort([ seen4[n.ip], n.mac ]), until: now + CLAIM_S };
				seen4[n.ip] = n.mac;
			}
		}
		for (let n in src.neigh) {
			let d = rec(t, n.mac, now);
			d.seen = max(d.seen ?? 0, now - (n.age ?? 0));
			d.net = n.net ?? d.net;
			claim(t, n.ip, n.mac, now);
			(n.v6 ? d.ip6 : d.ip4)[n.ip] = now;
		}
	}

	if (src.aliases != null) {
		for (let d in values(t.dev)) {
			d.alias = null;
			d.icon = null;
		}
		for (let a in src.aliases) {
			let mac = v.mac(a?.mac), nm = v.display(a?.name);
			if (!mac || (!nm && !a.icon))
				continue;
			let d = t.dev[mac];
			if (!d)
				continue;          // names alone do not list a device
			d.alias = nm;
			d.icon = (type(a.icon) == 'string' && v.label(a.icon)) ? a.icon : null;
		}
	}

	if (src.hosts != null) {
		for (let d in values(t.dev))
			d.static_name = null;
		for (let h in src.hosts) {
			let nm = v.display(h?.name);
			if (!nm)
				continue;
			let macs = (type(h.mac) == 'array') ? h.mac : split(h.mac ?? '', ' ');
			for (let m in macs) {
				let mac = v.mac(m);
				if (mac && t.dev[mac])
					t.dev[mac].static_name = nm;
			}
		}
	}

	if (src.mdns != null) {
		// nm -> macs, mac -> names, through the addresses each nm has
		let names = {}, per = {};
		for (let host, h in src.mdns) {
			let nm = v.display(strip_local(host));
			if (!nm)
				continue;
			for (let a in [ h?.ipv4, h?.ipv6 ]) {
				for (let ip in (type(a) == 'array') ? a : [ a ]) {
					let mac = by_ip(t, ip);
					if (!mac || mac == 'router')
						continue;
					(names[nm] ??= {})[mac] = true;
					(per[mac] ??= {})[nm] = true;
				}
			}
		}
		for (let d in values(t.dev)) {
			d.mdns = null;
			let mine = keys(per[d.mac] ?? {});
			if (length(mine) == 1 && length(keys(names[mine[0]])) == 1)
				d.mdns = mine[0];
		}
	}

	if (src.stations != null || src.aps != null) {
		for (let d in values(t.dev))
			if (d.attach && ((src.stations != null && d.attach.kind == 'wifi') || (src.aps != null && d.attach.kind == 'ap')))
				d.attach = null;
	}

	for (let s in src.stations ?? []) {
		let mac = v.mac(s?.mac);
		if (!mac)
			continue;
		let d = rec(t, mac, now);
		d.seen = now;
		d.attach = { kind: 'wifi', radio: s.radio, band: s.band, signal: s.signal };
		d.attach_at = now;
	}

	for (let a in src.aps?.aps ?? []) {
		let r = a?.report, nm = v.display(a?.name);
		if (type(r) != 'object' || !nm)
			continue;
		let ssids = {};
		for (let s in r.ssids ?? [])
			if (type(s?.ifname) == 'string')
				ssids[s.ifname] = s;
		for (let s in r.stations ?? []) {
			let mac = v.mac(s?.mac);
			if (!mac)
				continue;
			let d = rec(t, mac, now), ss = ssids[s.ifname];
			d.seen = now;
			d.attach_at = now;
			d.attach = {
				kind: 'ap', ap: nm,
				ssid: (type(ss?.ssid) == 'string') ? v.display(ss.ssid) : null,
				band: ss?.band, signal: (type(s.signal) == 'int') ? s.signal : null
			};
		}
	}

	// forget what nobody has listed for a day, and stale claims
	for (let mac, d in t.dev)
		if (now - d.listed > KEEP_S)
			delete t.dev[mac];
	for (let ip, c in t.ip4)
		if (now - c.at > KEEP_S || !t.dev[c.mac])
			delete t.ip4[ip];
	for (let ip, c in t.ip6)
		if (now - c.at > KEEP_S || !t.dev[c.mac])
			delete t.ip6[ip];
	for (let ip, c in t.conflict)
		if (now >= c.until)
			delete t.conflict[ip];
	for (let d in values(t.dev)) {
		for (let ip in keys(d.ip4))
			if (t.ip4[ip]?.mac != d.mac)
				delete d.ip4[ip];
		for (let ip in keys(d.ip6))
			if (t.ip6[ip]?.mac != d.mac)
				delete d.ip6[ip];
		let n = name_of(t, d);
		d.name = n[0];
		d.src = n[1];
	}
}

// the newest claim first: a lease that moved leaves its old address behind
// for a day, which is no address of the device an hour later
function addresses4(d) {
	let newest = 0;
	for (let ip, at in d.ip4)
		newest = max(newest, at);
	return sort(filter(keys(d.ip4), (ip) => newest - d.ip4[ip] < OLD_IP_S),
		(a, b) => (d.ip4[b] - d.ip4[a]) || ((a < b) ? -1 : 1));
}

function answer(t, d) {
	let a = {
		mac: d.mac, name: d.name, src: d.src,
		ip4: addresses4(d), ip6: sort(keys(d.ip6)),
		seen: d.seen
	};
	if (d.icon)
		a.icon = d.icon;
	let vd = vendor_of(t, d.mac);
	if (vd)
		a.vendor = vd;
	if (d.net)
		a.net = d.net;
	// reports of the access points come only while someone looks
	if (d.attach && t.at - d.attach_at <= ATTACH_S)
		a.attach = d.attach;
	return a;
}

export function device(t, mac) {
	if (mac == 'router')
		return { mac: 'router', name: 'This router', src: 'router', ip4: sort(filter(keys(t.router), (a) => index(a, ':') < 0)), ip6: sort(filter(keys(t.router), (a) => index(a, ':') >= 0)) };
	let m = v.mac(mac), d = m ? t.dev[m] : null;
	return d ? answer(t, d) : null;
}

export function name(t, mac) {
	if (mac == 'router')
		return [ 'This router', 'router' ];
	let d = t.dev[mac];
	return d ? [ d.name, d.src ] : null;
}

export function list(t, limit) {
	let all = sort(values(t.dev), (a, b) => (b.seen ?? 0) - (a.seen ?? 0) || ((a.mac < b.mac) ? -1 : 1));
	let out = [];
	for (let i = 0; i < length(all) && i < (limit ?? LIST_MAX); i++)
		push(out, answer(t, all[i]));
	return { devices: out, total: length(all) };
}

export function status(t) {
	let c = [];
	for (let ip, x in t.conflict)
		push(c, { ip, macs: x.macs });
	return { devices: length(t.dev), conflicts: c };
}
