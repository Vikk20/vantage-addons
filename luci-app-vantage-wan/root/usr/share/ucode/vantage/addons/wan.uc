// luci-app-vantage-wan: WAN address extraction, sync blob shaping and
// provider tile builder (spec 07-patches.md section 2.3). Pure apart
// from nothing: no ubus, uci or file I/O here, so tests run it directly
// against recorded-shape fixtures.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as v from 'vantage.addons.validate';

const EVERY_S = 60;
const MODES = [ 'auto', 'router', 'ap' ];

function _(s) {
	return s;
}

function is_iface_char(c) {
	return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 95 || c == 45 || c == 46;
}

export function valid_iface(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 32 || s == '.' || s == '..')
		return null;
	for (let i = 0; i < length(s); i++)
		if (!is_iface_char(ord(s, i)))
			return null;
	return s;
}

export function valid_mode(m) {
	return v.oneof(m, MODES);
}

function is_unusable_v6(a) {
	// :: (unspecified), ::1 (loopback)
	let nz = 0;
	for (let i = 0; i < 15; i++)
		if (a[i] != 0) {
			nz = 1;
			break;
		}
	if (!nz && (a[15] == 0 || a[15] == 1))
		return true;
	// ff00::/8 multicast, fe80::/10 link-local
	if (a[0] == 0xff || (a[0] == 0xfe && (a[1] & 0xc0) == 0x80))
		return true;
	return false;
}

export function valid_wan_v6(s) {
	let ip = v.ipv6(s);
	if (!ip)
		return null;
	let a = iptoarr(ip);
	if (!a || length(a) != 16 || is_unusable_v6(a))
		return null;
	return ip;
}

function is_global_v6(ip) {
	let a = iptoarr(ip);
	return a && length(a) == 16 && (a[0] & 0xe0) == 0x20;
}

export function pick_v4(status) {
	if (type(status) != 'object' || status.up !== true)
		return null;
	for (let e in (type(status['ipv4-address']) == 'array') ? status['ipv4-address'] : []) {
		let ip = v.ipv4(e?.address);
		if (ip)
			return ip;
	}
	return null;
}

export function pick_v6(status, fallback) {
	let ula = null;
	for (let src in [ status, fallback ]) {
		if (type(src) != 'object' || src.up !== true)
			continue;
		for (let e in (type(src['ipv6-address']) == 'array') ? src['ipv6-address'] : []) {
			let ip = valid_wan_v6(e?.address);
			if (!ip)
				continue;
			if (is_global_v6(ip))
				return ip;
			ula ??= ip;
		}
	}
	return ula;
}

export function detect_role(mode, s4, s6) {
	if (mode == 'router' || mode == 'ap')
		return mode;
	return (type(s4) == 'object' || type(s6) == 'object') ? 'router' : 'ap';
}

export function make_blob(st) {
	return {
		v: 1,
		v4: v.ipv4(st?.v4),
		v6: valid_wan_v6(st?.v6),
		at: (type(st?.at) == 'int' && st.at >= 0) ? st.at : null
	};
}

export function parse_blob(raw) {
	if (type(raw) != 'object')
		return null;
	let p = raw;
	let source = null;
	if (type(raw.data) == 'object') {
		if (raw.v != null && raw.v != 1)
			return null;
		if (raw.blob != null && raw.blob != 'wan')
			return null;
		p = raw.data;
		source = (type(raw.router) == 'string') ? v.ident(raw.router) : null;
	}
	let at = (type(p.at) == 'int' && p.at >= 0) ? p.at : ((type(raw.at) == 'int' && raw.at >= 0) ? raw.at : null);
	return {
		v4: v.ipv4(p.v4),
		v6: valid_wan_v6(p.v6),
		at,
		source
	};
}

export function build_tile(st, cfg) {
	let head = {
		v: 1,
		title: _('Router WAN'),
		icon: 'globe',
		every: EVERY_S,
		page: 'admin/insights/wan'
	};
	if (cfg && cfg.enabled === false)
		return { ...head, state: 'off', note: _('Disabled'), items: [] };

	let rows = [];
	if (st?.v4)
		push(rows, [ st.v4, 'IPv4' ]);
	if (st?.v6)
		push(rows, [ st.v6, 'IPv6' ]);

	if (!length(rows)) {
		let note = _('No WAN address');
		if (st?.role == 'ap') {
			if (st.sync_enabled === false)
				note = _('Off-router storage is off');
			else if (st.error)
				note = _('Storage server not reachable');
			else
				note = _('Waiting for router WAN addresses');
		}
		return { ...head, state: 'off', note, items: [] };
	}

	let state = (st?.role == 'ap' && st?.error) ? 'warn' : 'ok';
	let note = (st?.role == 'ap')
		? (st?.error ? _('Sync delayed; showing last known') : _('From router via sync'))
		: _('This router');

	return {
		...head,
		state,
		note,
		items: [ { label: _('Router WAN'), rows } ]
	};
}

export function build_status(st, cfg, sync_st) {
	let b = sync_st?.blobs?.wan;
	return {
		v: 1,
		enabled: cfg ? !!cfg.enabled : true,
		mode: cfg?.mode ?? 'auto',
		role: st?.role ?? 'router',
		iface4: cfg?.iface4 ?? 'wan',
		iface6: cfg?.iface6 ?? 'wan6',
		v4: st?.v4 ?? null,
		v6: st?.v6 ?? null,
		up4: st?.up4 ?? null,
		up6: st?.up6 ?? null,
		at: st?.at ?? null,
		source: st?.source ?? null,
		error: st?.error ?? null,
		sync: sync_st ? {
			enabled: !!sync_st.enabled,
			pushed: b?.pushed ?? null,
			pulled: b?.pulled ?? null,
			error: b?.error ?? sync_st.error ?? null
		} : null
	};
}
