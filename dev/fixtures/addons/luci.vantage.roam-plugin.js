'use strict';
/* luci-app-vantage-roam rpcd stand-in for dev/replay/server.js */

exports.OBJECT = 'luci.vantage.roam';
exports.POLICY = {
	status: {},
	summary: { period: 'string' },
	events: {
		mac: 'string',
		unit: 'string',
		kind: 'string',
		since: 'number',
		before: 'number',
		limit: 'number',
		pingpong_only: 'boolean'
	},
	device: { mac: 'string' },
	pair_code: {},
	pair_add: { code: 'string' },
	pair_finish: { code: 'string' },
	pair_remove: { name: 'string' }
};

var MAC1 = '00:00:5e:00:53:01';
var MAC2 = '00:00:5e:00:53:02';
var BSSID_R5 = '02:00:5e:00:53:10';
var BSSID_AP5 = '02:00:5e:00:53:20';
var KEY_AP = 'AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB';
var KEY_ROUTER = 'AAAAC3NzaC1lZDI1NTE5AAAAICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg';

function makeEvents(nowMs) {
	return [
		{
			id: 'ap-upstairs:' + (nowMs - 40000) + ':' + MAC1 + ':move',
			t: nowMs - 40000,
			unit: 'ap-upstairs',
			mac: MAC1,
			name: 'client-01',
			name_src: 'alias',
			kind: 'move',
			from: { unit: 'router', band: '5g', ch: 149, bssid: BSSID_R5, signal: -84 },
			to: { unit: 'ap-upstairs', band: '5g', ch: 149, bssid: BSSID_AP5, signal: -58 },
			auth: 'ft',
			gap_ms: 38,
			after_nudge: true,
			btm_status: 0,
			src: 'ubus'
		},
		{
			id: 'router:' + (nowMs - 45000) + ':' + MAC1 + ':btm_req',
			t: nowMs - 45000,
			unit: 'router',
			mac: MAC1,
			name: 'client-01',
			name_src: 'alias',
			kind: 'btm_req',
			band: '5g',
			ch: 149,
			signal: -87,
			btm_status: 0,
			cands: [ BSSID_AP5 ],
			src: 'nudge'
		},
		{
			id: 'ap-upstairs:' + (nowMs - 120000) + ':' + MAC2 + ':pingpong',
			t: nowMs - 120000,
			unit: 'ap-upstairs',
			mac: MAC2,
			name: 'client-02',
			name_src: 'dhcp',
			kind: 'pingpong',
			units: [ 'router', 'ap-upstairs' ],
			moves: 4,
			since: nowMs - 200000,
			after_nudge: true,
			src: 'ubus'
		},
		{
			id: 'ap-upstairs:' + (nowMs - 300000) + ':' + MAC2 + ':leave',
			t: nowMs - 300000,
			unit: 'ap-upstairs',
			mac: MAC2,
			name: 'client-02',
			name_src: 'dhcp',
			kind: 'leave',
			band: '5g',
			ch: 149,
			signal: -79,
			reason: 4,
			by: 'ap',
			src: 'log'
		}
	];
}

function initStore(store) {
	if (!store.roam) {
		store.roam = {
			agents: [
				{ unit: 'router', self: true, role: 'router', state: 'local', last_event: 0, events: 42, seen_types: { assoc: 14, disassoc: 8 } },
				{ unit: 'ap-upstairs', self: false, paired: true, state: 'streaming', last_event: 0, events: 29, seen_types: { 'ubus:join': 12, 'log:leave': 6 } }
			],
			peer: null
		};
	}
	return store.roam;
}

exports.call = function(store, method, args) {
	var st = initStore(store);
	var nowMs = Date.now();
	var nowSec = Math.floor(nowMs / 1000);
	var evs = makeEvents(nowMs);

	if (method === 'status') {
		return {
			result: [ 0, {
				v: 1, at: nowSec, role: 'router', unit: 'router', enabled: true,
				peer: st.peer,
				agents: st.agents,
				types_seen: { assoc: 14, disassoc: 8, deauth: 2 },
				counts: { events: evs.length, today_moves: 18, today_joins: 6, today_leaves: 4, today_nudges: 3, pingpong_now: 1, ap_queue: 0 },
				sync: { v: 1, enabled: true, last_ok: nowSec - 120, blobs: { 'roam-log': { pushed: nowSec - 120 } } }
			} ]
		};
	}

	if (method === 'summary') {
		var period = (args && args.period) || 'today';
		return {
			result: [ 0, {
				v: 1, at: nowSec, period: period,
				moves: period === '1h' ? 5 : 18,
				joins: 6, leaves: 4, nudges: 3, btm_accepted: 2, btm_declined: 1,
				pingpong_now: 1,
				units: [
					{ unit: 'router', in: 8, out: 10, nudges: 2 },
					{ unit: 'ap-upstairs', in: 10, out: 8, nudges: 1 }
				],
				top_movers: [
					{ mac: MAC2, name: 'client-02', src: 'dhcp', moves: 7, unit_a: 'router', unit_b: 'ap-upstairs', equal_signal: true, sig_a: -63, sig_b: -65 },
					{ mac: MAC1, name: 'client-01', src: 'alias', moves: 3, unit_a: 'router', unit_b: 'ap-upstairs', equal_signal: false, sig_a: -84, sig_b: -58 }
				],
				pingpong: [
					{ mac: MAC2, name: 'client-02', src: 'dhcp', units: [ 'router', 'ap-upstairs' ], moves: 4, since: nowMs - 200000, after_nudge: true }
				]
			} ]
		};
	}

	if (method === 'events') {
		var out = evs.filter(function(e) {
			if (args && args.mac && e.mac !== String(args.mac).toLowerCase()) return false;
			if (args && args.unit && e.unit !== args.unit && (!e.from || e.from.unit !== args.unit) && (!e.to || e.to.unit !== args.unit)) return false;
			if (args && args.kind && e.kind !== args.kind) return false;
			if (args && args.pingpong_only && e.mac !== MAC2 && e.kind !== 'pingpong') return false;
			return true;
		});
		return { result: [ 0, { v: 1, at: nowSec, events: out, total: out.length, has_more: false } ] };
	}

	if (method === 'device') {
		var mac = String((args && args.mac) || '').toLowerCase();
		if (!/^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/.test(mac))
			return { result: [ 0, { error: 'invalid' } ] };
		var fromMs = nowMs - 86400 * 1000;
		return {
			result: [ 0, {
				v: 1, at: nowSec, mac: mac,
				window_ms: 86400000, from_ms: fromMs, to_ms: nowMs,
				pingpong: mac === MAC2 ? { active: true, units: [ 'router', 'ap-upstairs' ], moves: 4, since: nowMs - 200000, after_nudge: true } : null,
				lanes: [
					{ id: 'router \u00b7 5g', unit: 'router', band: '5g', spans: [ { from: nowMs - 3600000, to: nowMs - 40000, ch: 149, signal: -70 } ] },
					{ id: 'ap-upstairs \u00b7 5g', unit: 'ap-upstairs', band: '5g', spans: [ { from: nowMs - 40000, to: nowMs, ch: 149, signal: -58 } ] }
				],
				connectors: [
					{ t: nowMs - 40000, from_lane: 'router \u00b7 5g', to_lane: 'ap-upstairs \u00b7 5g', auth: 'ft', gap_ms: 38, after_nudge: true, btm_status: 0 }
				],
				nudges: [
					{ t: nowMs - 45000, lane: 'router \u00b7 5g', signal: -87, btm_status: 0, cands: [ BSSID_AP5 ] }
				],
				events: evs.filter(function(e) { return e.mac === mac; })
			} ]
		};
	}

	if (method === 'pair_code') {
		return { result: [ 0, { ok: true, code: 'vantage-roam 1 ssh-ed25519 ' + KEY_AP + ' ap-hall', name: 'ap-hall' } ] };
	}

	if (method === 'pair_add') {
		var f = String((args && args.code) || '').trim().split(/\s+/);
		if (f.length !== 5 || f[0] !== 'vantage-roam') return { result: [ 0, { error: 'invalid' } ] };
		if (!st.agents.some(function(a) { return a.unit === f[4]; }))
			st.agents.push({ unit: f[4], self: false, paired: true, state: 'reconnecting', last_event: 0, events: 0, seen_types: {} });
		var reply = 'vantage-roam-router 1 ssh-ed25519 ' + KEY_ROUTER + ' 192.0.2.1 22';
		return { result: [ 0, { ok: true, reply: reply, code: reply, ap: f[4] } ] };
	}

	if (method === 'pair_finish') {
		var rf = String((args && args.code) || '').trim().split(/\s+/);
		if (rf.length !== 6 || rf[0] !== 'vantage-roam-router') return { result: [ 0, { error: 'invalid' } ] };
		st.peer = { addr: rf[4], port: +rf[5] };
		return { result: [ 0, { ok: true, peer: st.peer } ] };
	}

	if (method === 'pair_remove') {
		var name = args && args.name;
		if (!name) return { result: [ 0, { error: 'invalid' } ] };
		st.agents = st.agents.filter(function(a) { return a.unit !== name; });
		return { result: [ 0, { ok: true } ] };
	}

	return { result: [ 3 ] };
};
