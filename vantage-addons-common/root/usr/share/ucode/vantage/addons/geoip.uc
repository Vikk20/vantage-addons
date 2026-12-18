// vantage-addons-common: reader for the GeoIP file (VGEO version 1,
// spec 02-geo section 4.2). The file stays on disk (RAM-backed /var/run);
// only the header, the country codes and an index of every 256th range
// start are held in memory. A lookup reads one block of ranges.
// SPDX-License-Identifier: GPL-3.0-or-later
//
//   let g = open(path) -> reader | { error }
//   lookup(g, ip) -> { cc, asn, asn_name, owner, owner_name, flags } (fields null when unknown)
//   info(g) -> { built, month, n4, n6, nasn }
//   close(g)
//
// Owner strings are "<id>\t<display name>"; ASN and owner
// flags: bit0 cdn, bit1 access, bit2 cloud, bit3 mobile.

'use strict';

import * as fs from 'fs';
import { unpack } from 'struct';

const MAX_SIZE = 16 * 1024 * 1024;
const BLOCK = 256;
const LRU = 8192;
const HDR = '>4sHHI8sIIIHHIIIIIII';

function rd(g, off, n) {
	if (!g.fh.seek(off, 0))
		return null;
	let d = g.fh.read(n);
	return (d != null && length(d) == n) ? d : null;
}

export function open(path) {
	let st = fs.stat(path);
	if (!st || st.type != 'file')
		return { error: 'missing' };
	if (st.size > MAX_SIZE)
		return { error: 'too_large' };
	let fh = fs.open(path, 'r');
	if (!fh)
		return { error: 'missing' };
	let g = { fh, size: st.size, cache: {}, n: 0, str: {}, asn: {}, own: {} };
	let h = rd(g, 0, 64);
	let u = h ? unpack(HDR, h) : null;
	if (!u || u[0] != 'VGEO' || u[1] != 1) {
		fh.close();
		return { error: 'bad' };
	}
	g.flags = u[2]; g.built = u[3]; g.month = split(u[4], '\0')[0];
	g.n4 = u[5]; g.n6 = u[6]; g.nasn = u[7]; g.ncc = u[8]; g.nown = u[9];
	g.off_cc = u[10]; g.off_asn = u[11]; g.off_own = u[12]; g.off_str = u[13];
	g.off_v4 = u[14]; g.off_v6 = u[15];

	if (g.off_v4 + g.n4 * 8 > st.size || g.off_v6 + g.n6 * 12 > st.size ||
	    g.off_asn + g.nasn * 12 > st.size || g.off_own + g.nown * 8 > st.size || g.off_cc + g.ncc * 2 > st.size) {
		fh.close();
		return { error: 'bad' };
	}

	let cc = rd(g, g.off_cc, g.ncc * 2) ?? '';
	g.cc = [];
	for (let i = 0; i < g.ncc; i++)
		push(g.cc, substr(cc, i * 2, 2));

	// every BLOCK-th start: IPv4 as one u32, IPv6 as [ hi32, lo32 ]
	g.idx4 = [];
	for (let i = 0; i < g.n4; i += BLOCK)
		push(g.idx4, unpack('>I', rd(g, g.off_v4 + i * 8, 4))[0]);
	g.idx6 = [];
	for (let i = 0; i < g.n6; i += BLOCK)
		push(g.idx6, unpack('>II', rd(g, g.off_v6 + i * 12, 8)));
	return g;
}

export function close(g) {
	g?.fh?.close();
}

export function info(g) {
	return { built: g.built, month: g.month, n4: g.n4, n6: g.n6, nasn: g.nasn };
}

function string(g, off) {
	let s = g.str[off];
	if (s == null) {
		let d = rd(g, g.off_str + off, 65) ?? (g.fh.seek(g.off_str + off, 0) ? g.fh.read(65) : '') ?? '';
		s = g.str[off] = split(d, '\0')[0];
	}
	return s;
}

function asn_rec(g, i) {
	if (i >= g.nasn)
		return null;
	let a = g.asn[i];
	if (a == null) {
		let u = unpack('>IHBBI', rd(g, g.off_asn + i * 12, 12) ?? '');
		a = g.asn[i] = u ? { asn: u[0], owner: u[1], flags: u[2], cc: u[3], name: u[4] } : false;
	}
	return a || null;
}

function owner_rec(g, i) {
	if (i >= g.nown)
		return null;
	let o = g.own[i];
	if (o == null) {
		let u = unpack('>IHH', rd(g, g.off_own + i * 8, 8) ?? '');
		if (u) {
			let s = string(g, u[0]), t = index(s, '\t');
			o = { id: (t >= 0) ? substr(s, 0, t) : lc(s), name: (t >= 0) ? substr(s, t + 1) : s, flags: u[1] };
		}
		g.own[i] = o ?? false;
	}
	return o || null;
}

function cmp6(a, b) {
	return (a[0] != b[0]) ? ((a[0] < b[0]) ? -1 : 1) : ((a[1] < b[1]) ? -1 : (a[1] > b[1]) ? 1 : 0);
}

// index of the last index entry <= key
function bsearch(list, key, cmp) {
	let lo = 0, hi = length(list) - 1, r = -1;
	while (lo <= hi) {
		let m = (lo + hi) >> 1;
		if (cmp(list[m], key) <= 0) {
			r = m;
			lo = m + 1;
		}
		else
			hi = m - 1;
	}
	return r;
}

function num(a, b) {
	return (a < b) ? -1 : (a > b) ? 1 : 0;
}

function find(g, v6, key) {
	let idx = v6 ? g.idx6 : g.idx4, n = v6 ? g.n6 : g.n4, size = v6 ? 12 : 8;
	let b = bsearch(idx, key, v6 ? cmp6 : num);
	if (b < 0)
		return null;
	let first = b * BLOCK, count = n - first;
	if (count > BLOCK)
		count = BLOCK;
	let data = rd(g, (v6 ? g.off_v6 : g.off_v4) + first * size, count * size);
	if (!data)
		return null;
	let lo = 0, hi = count - 1, r = 0;
	while (lo <= hi) {
		let m = (lo + hi) >> 1, c;
		if (v6)
			c = cmp6(unpack('>II', data, m * 12), key);
		else
			c = num(unpack('>I', data, m * 8)[0], key);
		if (c <= 0) {
			r = m;
			lo = m + 1;
		}
		else
			hi = m - 1;
	}
	let u = unpack(v6 ? '>BBH' : '>BBH', data, r * size + (v6 ? 8 : 4));
	return [ u[0], (u[1] << 16) | u[2] ];
}

function result(g, hit) {
	let out = { cc: null, asn: null, asn_name: null, owner: null, owner_name: null, flags: 0 };
	if (!hit)
		return out;
	if (hit[0] != 255 && hit[0] < length(g.cc))
		out.cc = g.cc[hit[0]];
	if (hit[1] != 0xffffff) {
		let a = asn_rec(g, hit[1]);
		if (a) {
			out.asn = a.asn;
			out.asn_name = string(g, a.name);
			out.flags = a.flags;
			if (a.owner != 0xffff) {
				let o = owner_rec(g, a.owner);
				if (o) {
					out.owner = o.id;
					out.owner_name = o.name;
					out.flags |= o.flags;
				}
			}
		}
	}
	return out;
}

export function lookup(g, ip) {
	let r = g.cache[ip];
	if (r != null) {
		// keep it young: insertion order is the eviction order
		delete g.cache[ip];
		g.cache[ip] = r;
		return r;
	}
	let a = iptoarr(ip);
	if (!a)
		return null;
	let hit;
	if (length(a) == 4)
		hit = find(g, false, (a[0] << 24) | (a[1] << 16) | (a[2] << 8) | a[3]);
	else
		hit = find(g, true, [ (a[0] << 24) | (a[1] << 16) | (a[2] << 8) | a[3], (a[4] << 24) | (a[5] << 16) | (a[6] << 8) | a[7] ]);
	r = result(g, hit);
	if (g.n >= LRU) {
		let k = keys(g.cache);
		for (let i = 0; i < 1024; i++)
			delete g.cache[k[i]];
		g.n -= 1024;
	}
	g.cache[ip] = r;
	g.n++;
	return r;
}
