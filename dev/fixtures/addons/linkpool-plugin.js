'use strict';
/* Replay stand-in for the `linkpool` ubus object (status, set, reload, kick),
   used offline by dev/replay/server.js --fixtures dev/fixtures/addons.
   Documentation addresses only (RFC 5737, RFC 3849, RFC 7042). */

const OBJECT = 'linkpool';
const METHOD_NOT_FOUND = 6;
const INVALID_ARGUMENT = 2;

const MAC_RE = /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/;
const MODES = [ 'auto', 'dest', 'conn', 'host' ];
const SCOPES = [ 'lan', 'hosts' ];

function clone(v) {
	return JSON.parse(JSON.stringify(v));
}

function initialState() {
	return {
		enabled: true,
		scope: 'lan',
		hosts: [ '00:00:5e:00:53:01' ],
		balance: 'auto',
		weight_mode: 'auto',
		interval: 10,
		bulk_conns: 4,
		spill_idle: false,
		overflow_at: 80,
		exclude_host: [],
		exclude_dest: [],
		exclude_domain: [],
		bulk_domain: [ 'googleapis.com', 'cloudfront.net' ],
		learned_upload: 1,
		lan_devices: [ 'br-lan' ],
		lan_ipv6: [],
		events: [
			{ t: 1734456000, msg: 'tether up (198.51.100.14 / 2001:db8:2::14, MTU 1400)' },
			{ t: 1734456120, msg: 'wan overflow active (download 84%)' }
		],
		warnings: [],
		links: [
			{
				name: 'wan',
				label: 'Fiber WAN',
				main: true,
				index: 0,
				mark: null,
				table: 'main',
				iface4: 'wan',
				iface6: 'wan_6',
				device: 'eth1',
				up: true,
				up4: true,
				up6: true,
				addr4: '203.0.113.2',
				addr6: '2001:db8:1::2',
				gw4: '203.0.113.1',
				gw6: '2001:db8:1::1',
				healthy: true,
				active: true,
				role: 'primary',
				primary: true,
				active4: true,
				active6: true,
				role4: 'primary',
				role6: 'primary',
				primary4: true,
				primary6: true,
				state: 'healthy',
				health4: { state: 'healthy', rtt: 9, base_rtt: 8, loss: 0, degraded: false, factor: 1 },
				health6: { state: 'healthy', rtt: 11, base_rtt: 10, loss: 0, degraded: false, factor: 1 },
				weight: 60,
				weight4: 60,
				weight6: 60,
				weight_up4: 55,
				weight_up6: 55,
				capacity: 100,
				capacity_up: 25,
				capacity_est: 96,
				capacity_up_est: 24,
				rx_bps: 38400000,
				tx_bps: 4200000,
				rx_bytes: 1284000000,
				tx_bytes: 215000000,
				flows: 28,
				mtu4: 1492,
				mtu6: 1492,
				since: 1734452400,
				stats: 'ethtool eth1'
			},
			{
				name: 'tether',
				label: 'USB Tether',
				main: false,
				index: 1,
				mark: '0x01000000',
				table: '200',
				iface4: 'tether',
				iface6: 'tether6',
				device: 'usb0',
				up: true,
				up4: true,
				up6: true,
				addr4: '198.51.100.14',
				addr6: '2001:db8:2::14',
				gw4: '198.51.100.1',
				gw6: '2001:db8:2::1',
				healthy: true,
				active: true,
				role: 'overflow',
				primary: false,
				active4: true,
				active6: true,
				role4: 'overflow',
				role6: 'overflow',
				primary4: false,
				primary6: false,
				state: 'healthy',
				health4: { state: 'healthy', rtt: 26, base_rtt: 24, loss: 0, degraded: false, factor: 1 },
				health6: { state: 'healthy', rtt: 29, base_rtt: 26, loss: 0, degraded: false, factor: 1 },
				weight: 40,
				weight4: 40,
				weight6: 40,
				weight_up4: 45,
				weight_up6: 45,
				capacity: 60,
				capacity_up: 20,
				capacity_est: 64,
				capacity_up_est: 18,
				rx_bps: 22100000,
				tx_bps: 1800000,
				rx_bytes: 540000000,
				tx_bytes: 82000000,
				flows: 14,
				mtu4: 1400,
				mtu6: 1400,
				since: 1734456000,
				stats: 'netdev'
			}
		]
	};
}

function recompute(s) {
	s.links.forEach(function(l) {
		if (!s.enabled) {
			l.active = !!l.main;
			l.primary = !!l.main;
			l.role = l.main ? 'primary' : 'standby';
			return;
		}
		l.active = !!l.healthy;
		if (s.balance === 'auto') {
			l.primary = !!l.main;
			l.role = l.main ? 'primary' : (l.active ? 'overflow' : 'standby');
		} else {
			l.primary = false;
			l.role = l.active ? 'balanced' : 'standby';
		}
	});
}

function status(s) {
	recompute(s);
	let rx = 0, tx = 0, flows = 0, activeExtra = false;
	for (const l of s.links) {
		rx += l.rx_bps || 0;
		tx += l.tx_bps || 0;
		flows += l.flows || 0;
		if (!l.main && l.active) activeExtra = true;
	}
	const primary = s.links.find(l => l.primary);
	return Object.assign(clone(s), {
		primary: primary ? primary.name : null,
		primary4: primary ? primary.name : null,
		primary6: primary ? primary.name : null,
		busy: s.enabled && s.balance === 'auto',
		busy_dn: s.enabled && s.balance === 'auto',
		busy_up: false,
		primary_util: 84,
		primary_util_dn: 84,
		primary_util_up: 18,
		active: activeExtra,
		rx_bps: rx,
		tx_bps: tx,
		flows_total: flows
	});
}

function setCfg(s, args) {
	const a = (args && typeof args === 'object') ? args : {};
	if (a.enabled != null)
		s.enabled = (a.enabled === true || a.enabled === 1 || a.enabled === '1');
	if (a.spill_idle != null)
		s.spill_idle = (a.spill_idle === true || a.spill_idle === 1 || a.spill_idle === '1');
	if (a.scope != null) {
		if (!SCOPES.includes(a.scope)) return { ok: false, error: 'scope must be lan or hosts' };
		s.scope = a.scope;
	}
	if (a.balance != null) {
		if (!MODES.includes(a.balance)) return { ok: false, error: 'balance must be auto, dest, conn or host' };
		s.balance = a.balance;
	}
	if (a.weight_mode != null) {
		if (a.weight_mode !== 'auto' && a.weight_mode !== 'fixed')
			return { ok: false, error: 'weight_mode must be auto or fixed' };
		s.weight_mode = a.weight_mode;
	}
	for (const k of [ 'hosts', 'exclude_host' ]) {
		if (a[k] == null) continue;
		if (!Array.isArray(a[k])) return { ok: false, error: k + ' must be an array' };
		const list = [];
		for (const item of a[k]) {
			const m = String(item).trim().toLowerCase();
			if (!MAC_RE.test(m)) return { ok: false, error: 'not a MAC address: ' + m };
			if (!list.includes(m)) list.push(m);
		}
		s[k === 'hosts' ? 'hosts' : k] = list;
	}
	return { ok: true, status: status(s) };
}

function stateOf(store) {
	if (!store || typeof store !== 'object') return initialState();
	if (!store._linkpool) store._linkpool = initialState();
	return store._linkpool;
}

function call(store, method, args) {
	const s = stateOf(store);
	switch (method) {
	case 'status': return { result: [ 0, status(s) ] };
	case 'reload': return { result: [ 0, { ok: true } ] };
	case 'kick': return { result: [ 0, { ok: true } ] };
	case 'set':
		if (args != null && typeof args !== 'object') return { result: [ INVALID_ARGUMENT ] };
		return { result: [ 0, setCfg(s, args) ] };
	default:
		return { result: [ METHOD_NOT_FOUND ] };
	}
}

module.exports = { OBJECT, initialState, status, setCfg, call };
