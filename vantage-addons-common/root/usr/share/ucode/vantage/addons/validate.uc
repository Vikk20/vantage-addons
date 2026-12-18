// vantage-addons-common: shared validators. Every value a browser or a
// file hands to an add-on goes through one of these before it is used or
// answered; each returns the normalised value or null.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

const HEX = '0123456789abcdef';
const DISPLAY_MAX = 48;          // code points, as the dashboard's alias
const DISPLAY_MAX_BYTES = 256;

function is_hex(s) {
	for (let i = 0; i < length(s); i++)
		if (index(HEX, substr(s, i, 1)) < 0)
			return false;
	return true;
}

// colons, dashes, Cisco dots or 12 bare hex digits -> lower case
// with colons
export function mac(s) {
	if (type(s) != 'string' || length(s) > 17)
		return null;

	let h = lc(s);
	if (length(h) == 17) {
		let sep = substr(h, 2, 1);
		if (sep != ':' && sep != '-')
			return null;
		h = join('', split(h, sep));
	}
	else if (length(h) == 14)
		h = join('', split(h, '.'));

	if (length(h) != 12 || !is_hex(h))
		return null;

	let out = [];
	for (let i = 0; i < 12; i += 2)
		push(out, substr(h, i, 2));
	return join(':', out);
}

// locally administered (randomised "private" addresses among them)
export function mac_local(m) {
	return (hex(substr(m, 0, 2)) & 2) == 2;
}

export function mac_multicast(m) {
	return (hex(substr(m, 0, 2)) & 1) == 1;
}

export function ipv4(s) {
	if (type(s) != 'string' || length(s) > 15 || index(s, ':') >= 0)
		return null;
	let a = iptoarr(s);
	return (a && length(a) == 4) ? arrtoip(a) : null;
}

export function ipv6(s) {
	if (type(s) != 'string' || length(s) > 45 || index(s, ':') < 0)
		return null;
	let a = iptoarr(s);
	return (a && length(a) == 16) ? arrtoip(a) : null;
}

export function ip(s) {
	return ipv4(s) ?? ipv6(s);
}

// one DNS label of a hostname (RFC 1123)
export function label(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 63)
		return null;
	let l = lc(s);
	for (let i = 0; i < length(l); i++) {
		let c = ord(l, i);
		let ok = (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || (c == 45 && i > 0 && i < length(l) - 1);
		if (!ok)
			return null;
	}
	return l;
}

// a DNS name as resolvers log it: LDH plus '_', labels 1-63, at most 253
// bytes, lower case, no trailing dot
export function dnsname(s) {
	if (type(s) != 'string')
		return null;
	let n = lc(s);
	if (substr(n, -1) == '.')
		n = substr(n, 0, -1);
	if (length(n) < 1 || length(n) > 253)
		return null;
	for (let l in split(n, '.')) {
		if (length(l) < 1 || length(l) > 63)
			return null;
		for (let i = 0; i < length(l); i++) {
			let c = ord(l, i);
			if (!((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 45 || c == 95))
				return null;
		}
	}
	return n;
}

// a server address for the sync: IPv4, [IPv6] (brackets kept off) or a
// DNS name
export function host(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 255)
		return null;
	if (substr(s, 0, 1) == '[' && substr(s, -1) == ']')
		return ipv6(substr(s, 1, -1));
	return ipv4(s) ?? ipv6(s) ?? dnsname(s);
}

// [a-z0-9-]{1,32}: router ids and blob names
export function ident(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 32)
		return null;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (!((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 45))
			return null;
	}
	return s;
}

// a UNIX user name for the sync account
export function user(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 32)
		return null;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (!((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 45 || c == 95 || (c == 46 && i > 0)))
			return null;
	}
	return (ord(s, 0) == 45) ? null : s;
}

// integers given as numbers or decimal strings, within [lo, hi]
export function int_in(v, lo, hi) {
	if (type(v) == 'string' && length(v) > 0 && length(v) <= 12) {
		for (let i = 0; i < length(v); i++) {
			let c = ord(v, i);
			if (!((c >= 48 && c <= 57) || (c == 45 && i == 0)))
				return null;
		}
		v = int(v);
	}
	if (type(v) == 'double' && v == int(v))
		v = int(v);
	if (type(v) != 'int' || v < lo || v > hi)
		return null;
	return v;
}

export function bool(v) {
	if (v === true || v === 1 || v === '1' || v === 'true')
		return true;
	if (v === false || v === 0 || v === '0' || v === 'false')
		return false;
	return null;
}

export function oneof(v, list) {
	return (type(v) == 'string' && index(list, v) >= 0) ? v : null;
}

// UTF-8 -> code points; null when not well formed
function decode(s) {
	let out = [], n = length(s), i = 0;

	while (i < n) {
		let b = ord(s, i), cp, need;

		if (b < 0x80) { cp = b; need = 0; }
		else if (b >= 0xc2 && b <= 0xdf) { cp = b & 0x1f; need = 1; }
		else if (b >= 0xe0 && b <= 0xef) { cp = b & 0x0f; need = 2; }
		else if (b >= 0xf0 && b <= 0xf4) { cp = b & 0x07; need = 3; }
		else return null;

		if (i + need >= n)
			return null;

		for (let k = 1; k <= need; k++) {
			let c = ord(s, i + k);
			if (c == null || (c & 0xc0) != 0x80)
				return null;
			cp = (cp << 6) | (c & 0x3f);
		}

		if ((need == 2 && cp < 0x800) || (need == 3 && (cp < 0x10000 || cp > 0x10ffff)) || (cp >= 0xd800 && cp <= 0xdfff))
			return null;

		push(out, [ cp, i, need + 1 ]);
		i += need + 1;
	}

	return out;
}

// control, bidi, invisible and format characters
function forbidden(cp) {
	return cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f) ||
		cp == 0xad || cp == 0x34f || cp == 0x61c || cp == 0x115f || cp == 0x1160 ||
		cp == 0x17b4 || cp == 0x17b5 || cp == 0x180e || (cp >= 0x200b && cp <= 0x200f) ||
		(cp >= 0x2028 && cp <= 0x202e) || (cp >= 0x2060 && cp <= 0x206f) || cp == 0x3164 ||
		(cp >= 0xfe00 && cp <= 0xfe0f) || cp == 0xfeff || cp == 0xffa0 || (cp >= 0xfff9 && cp <= 0xfffb) ||
		(cp >= 0xe0000 && cp <= 0xe007f);
}

function is_space(cp) {
	return cp == 0x20 || cp == 0xa0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200a) ||
		cp == 0x202f || cp == 0x205f || cp == 0x3000;
}

// display text (device and AP names): well-formed UTF-8, at most 48 code
// points after spaces are collapsed and trimmed, nothing invisible.
// Empty -> null.
export function display(s) {
	if (type(s) != 'string' || length(s) > DISPLAY_MAX_BYTES)
		return null;

	let cps = decode(s);
	if (cps == null)
		return null;

	let out = '', count = 0, pending = false;
	for (let c in cps) {
		if (is_space(c[0])) {
			pending = true;
			continue;
		}
		if (forbidden(c[0]))
			return null;
		if (pending && count) {
			out += ' ';
			count++;
		}
		pending = false;
		out += substr(s, c[1], c[2]);
		count++;
	}

	return (count == 0 || count > DISPLAY_MAX) ? null : out;
}
