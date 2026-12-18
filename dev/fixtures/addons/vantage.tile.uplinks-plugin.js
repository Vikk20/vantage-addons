'use strict';
/* Replay stand-in for `vantage.tile.uplinks` (root/usr/share/rpcd/ucode/vantage.tile.uplinks
   + vantage.addons.linkpool_tile). Reads the replay store's linkpool state and
   produces the exact provider tile contract v1 payload. */

const linkpool = require('./linkpool-plugin');

const OBJECT = 'vantage.tile.uplinks';
const METHOD_NOT_FOUND = 6;
const EVERY = 10;
const PAGE = 'admin/insights/uplinks';
const MAX_ROWS = 8;
const MAX_TEXT = 48;
const TILE_NUM_MAX = 1e15;

const HEALTH_TEXT = {
	healthy: 'healthy',
	degraded: 'slow',
	'no-internet': 'no internet',
	checking: 'checking',
	down: 'down'
};

function clip(s, maxLen) {
	const t = String(s == null ? '' : s).trim();
	if (!t) return null;
	return t.length > maxLen ? t.slice(0, maxLen) : t;
}

function pctInt(v) {
	if (typeof v !== 'number' || !isFinite(v) || v < 0) return 0;
	if (v > 100) return 100;
	return Math.trunc(v + 0.5);
}

function noteFor(st) {
	if (!st.enabled) return 'Load balancing off';
	if (st.balance === 'auto') return 'Load balancing on · main + overflow';
	if (st.balance === 'dest') return 'Load balancing on · per site';
	if (st.balance === 'conn') return 'Load balancing on · per connection';
	if (st.balance === 'host') return 'Load balancing on · per device';
	return 'Load balancing on';
}

function shareOf(l, st) {
	if (!st.enabled) return (l.main || l.primary) ? 'primary' : 'standby';
	if (st.balance === 'auto') {
		if (l.role === 'primary' || l.primary) return st.busy ? 'primary · busy' : 'primary';
		if (l.role === 'standby' || !l.active) return 'standby';
		return `${pctInt(l.weight4 != null ? l.weight4 : l.weight)} %`;
	}
	if (l.role === 'standby' || !l.active) return 'standby';
	const w4 = pctInt(l.weight4 != null ? l.weight4 : l.weight);
	const w6 = pctInt(l.weight6 != null ? l.weight6 : l.weight);
	if (l.up4 && l.up6 && w4 !== w6) return `v4 ${w4}% · v6 ${w6}%`;
	return `${w4} %`;
}

function tile(st) {
	if (!st || typeof st !== 'object' || !Array.isArray(st.links)) {
		return {
			v: 1, title: 'Uplinks', icon: 'globe', state: 'off',
			note: 'linkpool is not running', every: EVERY, page: PAGE, items: []
		};
	}
	if (!st.links.length) {
		return {
			v: 1, title: 'Uplinks', icon: 'globe', state: 'off',
			note: 'No uplinks configured', every: EVERY, page: PAGE, items: []
		};
	}

	let bad = false;
	const rows = [];
	for (const l of st.links) {
		if (!l || typeof l !== 'object') continue;
		if (l.state === 'degraded' || l.state === 'no-internet' || l.state === 'down' || l.healthy === false)
			bad = true;
		if (rows.length < MAX_ROWS) {
			const name = clip(l.label, MAX_TEXT) || clip(l.name, MAX_TEXT) || clip(l.iface4, MAX_TEXT) || clip(l.iface6, MAX_TEXT) || '?';
			const health = HEALTH_TEXT[l.state] || clip(l.state, MAX_TEXT) || 'unknown';
			rows.push([ name, shareOf(l, st), health ]);
		}
	}

	let total = 0;
	if (typeof st.rx_bps === 'number' && typeof st.tx_bps === 'number') {
		total = Math.max(0, st.rx_bps) + Math.max(0, st.tx_bps);
	} else {
		for (const l of st.links) {
			if (l && typeof l.rx_bps === 'number' && l.rx_bps > 0) total += l.rx_bps;
			if (l && typeof l.tx_bps === 'number' && l.tx_bps > 0) total += l.tx_bps;
		}
	}
	if (!isFinite(total) || total < 0 || total >= TILE_NUM_MAX) total = 0;

	const items = [ { label: 'Combined rate', value: Math.trunc(total + 0.5), unit: 'bit/s', trend: true } ];
	if (rows.length) items.push({ label: 'Lines', rows, total: st.links.length });

	return {
		v: 1,
		title: 'Uplinks',
		icon: 'globe',
		state: bad ? 'warn' : (st.enabled ? 'ok' : 'off'),
		note: noteFor(st),
		every: EVERY,
		page: PAGE,
		items
	};
}

function call(store, method) {
	if (method !== 'status') return { result: [ METHOD_NOT_FOUND ] };
	const r = linkpool.call(store, 'status', {});
	const st = r && r.result && r.result[0] === 0 ? r.result[1] : null;
	return { result: [ 0, tile(st) ] };
}

module.exports = { OBJECT, tile, call };
