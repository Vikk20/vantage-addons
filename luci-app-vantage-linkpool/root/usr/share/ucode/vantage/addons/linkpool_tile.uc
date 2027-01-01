// luci-app-vantage-linkpool: maps `linkpool status` to the Vantage dashboard's
// provider tile format (docs/TILES.md, contract v1). Pure ucode module so
// tests can run it without ubus.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

const EVERY = 10;
const PAGE = 'admin/insights/uplinks';
const MAX_ROWS = 8;
const MAX_TEXT = 48;
const TILE_NUM_MAX = 1000000000000000.0;

const HEALTH_TEXT = {
	healthy: 'healthy',
	degraded: 'slow',
	'no-internet': 'no internet',
	checking: 'checking',
	down: 'down'
};

function _(s) {
	return s;
}

function num(v) {
	let t = type(v);
	if (t != 'int' && t != 'double')
		return null;
	if (v != v)
		return null;
	return v;
}

function pct_int(v) {
	let n = num(v);
	if (n == null || n < 0)
		return 0;
	if (n > 100)
		return 100;
	return int(n + 0.5);
}

function clip(s, max_len) {
	let t = trim('' + (s ?? ''));
	if (!length(t))
		return null;
	return length(t) > max_len ? substr(t, 0, max_len) : t;
}

function note_for(st) {
	if (!st.enabled)
		return _('Load balancing off');
	if (st.balance == 'auto')
		return _('Load balancing on · main + overflow');
	if (st.balance == 'dest')
		return _('Load balancing on · per site');
	if (st.balance == 'conn')
		return _('Load balancing on · per connection');
	if (st.balance == 'host')
		return _('Load balancing on · per device');
	return _('Load balancing on');
}

function is_unhealthy(l) {
	if (type(l) != 'object')
		return false;
	if (l.state == 'degraded' || l.state == 'no-internet' || l.state == 'down')
		return true;
	return l.healthy === false;
}

function line_name(l) {
	return clip(l.label, MAX_TEXT) ??
		clip(l.name, MAX_TEXT) ??
		clip(l.iface4, MAX_TEXT) ??
		clip(l.iface6, MAX_TEXT) ??
		'?';
}

function share_of(l, st) {
	if (!st.enabled)
		return (l.main || l.primary) ? 'primary' : 'standby';

	if (st.balance == 'auto') {
		if (l.role == 'primary' || l.primary)
			return st.busy ? 'primary · busy' : 'primary';
		if (l.role == 'standby' || !l.active)
			return 'standby';
		return sprintf('%d %%', pct_int(l.weight4 ?? l.weight));
	}

	if (l.role == 'standby' || !l.active)
		return 'standby';

	let w4 = pct_int(l.weight4 ?? l.weight);
	let w6 = pct_int(l.weight6 ?? l.weight);
	if (l.up4 && l.up6 && w4 != w6)
		return sprintf('v4 %d%% · v6 %d%%', w4, w6);

	return sprintf('%d %%', w4);
}

function health_of(l) {
	let s = HEALTH_TEXT[l.state] ?? clip(l.state, MAX_TEXT) ?? 'unknown';
	return clip(s, MAX_TEXT) ?? 'unknown';
}

function combined_bps(st) {
	let rx = num(st.rx_bps);
	let tx = num(st.tx_bps);
	let total = 0;

	if (rx != null && tx != null) {
		total = (rx > 0 ? rx : 0) + (tx > 0 ? tx : 0);
	} else {
		for (let l in st.links) {
			if (type(l) != 'object')
				continue;
			let lrx = num(l.rx_bps);
			let ltx = num(l.tx_bps);
			if (lrx != null && lrx > 0)
				total += lrx;
			if (ltx != null && ltx > 0)
				total += ltx;
		}
	}

	if (total < 0 || total >= TILE_NUM_MAX)
		return 0;
	return int(total + 0.5);
}

export function tile(st) {
	if (type(st) != 'object' || type(st.links) != 'array') {
		return {
			v: 1,
			title: _('Uplinks'),
			icon: 'globe',
			state: 'off',
			note: _('linkpool is not running'),
			every: EVERY,
			page: PAGE,
			items: []
		};
	}

	if (!length(st.links)) {
		return {
			v: 1,
			title: _('Uplinks'),
			icon: 'globe',
			state: 'off',
			note: _('No uplinks configured'),
			every: EVERY,
			page: PAGE,
			items: []
		};
	}

	let bad = false;
	let rows = [];
	for (let l in st.links) {
		if (type(l) != 'object')
			continue;
		if (is_unhealthy(l))
			bad = true;
		if (length(rows) < MAX_ROWS)
			push(rows, [ line_name(l), share_of(l, st), health_of(l) ]);
	}

	let items = [
		{ label: _('Combined rate'), value: combined_bps(st), unit: 'bit/s', trend: true }
	];

	if (length(rows))
		push(items, { label: _('Lines'), rows, total: length(st.links) });

	return {
		v: 1,
		title: _('Uplinks'),
		icon: 'globe',
		state: bad ? 'warn' : (st.enabled ? 'ok' : 'off'),
		note: note_for(st),
		every: EVERY,
		page: PAGE,
		items
	};
}

/* ------------------------------------------------------------- uplinks */

// linkpool's state on the dashboard's own WAN lines (docs/TILES.md,
// "Uplink providers"): the role and the share of new connections of each
// line. One bad or repeated interface makes the dashboard drop the whole
// answer, so such a line is left out here.

const UPLINKS_MAX = 16;
const ROLES = { primary: true, overflow: true, standby: true };
const UPLINK_HEALTH = {
	healthy: [ 'ok' ],
	degraded: [ 'warn', _('Slow or losing packets') ],
	checking: [ 'warn', _('Checking the line') ],
	'no-internet': [ 'err', _('No internet on this line') ],
	down: [ 'err', _('Line is down') ]
};

function uplink_of(l, st) {
	let u = { interface: l.iface4 ?? l.iface6 };
	let standby = st.enabled ? (l.role == 'standby' || !l.active) : !l.main;
	let role = standby ? 'standby' : (st.enabled ? l.role : 'primary');
	let h = UPLINK_HEALTH[l.state];

	// 'balanced' lines have a share and no role
	if (ROLES[role])
		u.role = role;
	if (st.enabled && !standby) {
		if (l.active4 ?? l.up4)
			u.share4 = pct_int(l.weight4 ?? l.weight);
		if (l.active6 ?? l.up6)
			u.share6 = pct_int(l.weight6 ?? l.weight);
	}
	if (h) {
		u.health = h[0];
		if (h[1])
			u.note = h[1];
	}
	return u;
}

export function provider(st) {
	let out = [], seen = {};
	if (type(st) == 'object' && type(st.links) == 'array') {
		for (let l in st.links) {
			if (type(l) != 'object' || length(out) >= UPLINKS_MAX)
				continue;
			let u = uplink_of(l, st);
			if (type(u.interface) != 'string' || !match(u.interface, /^[A-Za-z0-9_.-]{1,15}$/) || seen[u.interface])
				continue;
			seen[u.interface] = true;
			push(out, u);
		}
	}
	return { v: 1, title: 'Linkpool', every: EVERY, uplinks: out };
}
