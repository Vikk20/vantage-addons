'use strict';
/* Replay stand-in for luci.vantage.wifi.
   Uses documentation addresses and synthetic radio/station/channel/room data. */

exports.OBJECT = 'luci.vantage.wifi';
exports.POLICY = {
	status: {},
	radios: {},
	stations: { band: 'string', host: 'string' },
	station: { mac: 'string' },
	channels: { band: 'string' },
	rooms: {},
	walk_status: {},
	room_add: { name: 'string' },
	room_rename: { id: 'string', name: 'string' },
	room_delete: { id: 'string' },
	result_delete: { id: 'string', band: 'string' },
	walk_start: { mac: 'string', room: 'string', n: 'number' },
	walk_cancel: {},
	scan: { radio: 'string' }
};

var states = new WeakMap();

function getState(store) {
	var s = states.get(store);
	if (s) return s;
	var now = Math.floor(Date.now() / 1000);
	s = {
		seq: 3,
		scanAt: { '2g': now - 1800, '5g': now - 1800, '6g': null },
		lastScanReq: {},
		rooms: [
			{
				id: 'room-1', name: 'Living room',
				results: {
					'5g': { median: -54, min: -57, max: -51, n: 10, rate_median: 866700, retries_pct: 4.2, channel: 36, host: 'router', at: now - 3600 },
					'2g': { median: -48, min: -50, max: -46, n: 10, rate_median: 144400, retries_pct: 2.1, channel: 6, host: 'router', at: now - 3500 }
				},
				advice: { kind: 'fast_5g', args: {} }
			},
			{
				id: 'room-2', name: 'Study',
				results: {
					'5g': { median: -71, min: -74, max: -69, n: 10, rate_median: 286800, retries_pct: 9.0, channel: 36, host: 'router', at: now - 3400, prev: { median: -77, at: now - 86400 } },
					'2g': { median: -62, min: -64, max: -59, n: 10, rate_median: 130000, retries_pct: 5.5, channel: 6, host: 'router', at: now - 3300 }
				},
				advice: { kind: 'use_2g', args: { dbm5: -71, dbm2: -62, ssid_2g: 'Harbor-2G' } }
			},
			{
				id: 'room-3', name: 'Attic',
				results: {},
				advice: { kind: 'unmeasured', args: {} }
			}
		],
		walk: { state: 'idle', n: 10, got: 0, readings: [] }
	};
	states.set(store, s);
	return s;
}

function makeRadios() {
	return [
		{
			id: 'router:radio0', host: 'router', band: '2g', ssids: [ 'Harbor', 'Harbor-2G' ],
			channel: 6, freq: 2437, from: 6, to: 6, width: 20, txpower: 20, noise: -94,
			busy_pct: 28.4, tx_pct: 11.2, clients: 2, signal_median: -67, weak: 0, retries_over: 0,
			rate: { rx: 420000, tx: 1850000 }, source: 'local'
		},
		{
			id: 'router:radio1', host: 'router', band: '5g', ssids: [ 'Harbor' ],
			channel: 36, freq: 5180, from: 36, to: 48, width: 80, txpower: 23, noise: -96,
			busy_pct: 19.5, tx_pct: 8.6, clients: 2, signal_median: -59.5, weak: 0, retries_over: 1,
			rate: { rx: 4500000, tx: 38000000 }, source: 'local'
		},
		{
			id: 'ap:0:radio0', host: 'ap-hall', band: '2g', ssids: [ 'Harbor' ],
			channel: 6, freq: 2437, from: 6, to: 6, width: null, txpower: null, noise: null,
			busy_pct: null, tx_pct: null, clients: 1, signal_median: -58, weak: 0, retries_over: 0,
			rate: { rx: 2000, tx: 6000 }, source: 'ap', ap_state: 'ok', age: 4
		},
		{
			id: 'ap:0:radio1', host: 'ap-hall', band: '5g', ssids: [ 'Harbor-5G' ],
			channel: 149, freq: 5745, from: 149, to: 149, width: null, txpower: null, noise: null,
			busy_pct: null, tx_pct: null, clients: 2, signal_median: -62.5, weak: 1, retries_over: 0,
			rate: { rx: 2580000, tx: 44200000 }, source: 'ap', ap_state: 'ok', age: 4
		},
		{
			id: 'ap:1:radio0', host: 'ap-loft', band: null, ssids: [],
			channel: null, freq: null, from: null, to: null, width: null, txpower: null, noise: null,
			busy_pct: null, tx_pct: null, clients: 0, signal_median: null, weak: 0, retries_over: 0,
			rate: null, source: 'ap', ap_state: 'offline', age: 360
		}
	];
}

function makeStations() {
	return [
		{
			mac: '00:00:5e:00:53:01', name: 'Living room TV', src: 'alias', host: 'router', radio: 'router:radio1',
			band: '5g', ssid: 'Harbor', signal: -54, signal_avg: -55, noise: -96,
			tx_rate: 866700, rx_rate: 702000, mcs: 9, nss: 2, width: 80, gen: 5,
			retries_pct: 3.1, failed_pct: 0.2, airtime_pct: 12.4, inactive_ms: 120, connected_s: 14200,
			rate: { rx: 1200000, tx: 24000000 }, verdict: 'excellent', source: 'local'
		},
		{
			mac: '02:00:5e:00:53:0a', name: 'Pixel Phone', src: 'dhcp', host: 'router', radio: 'router:radio1',
			band: '5g', ssid: 'Harbor', signal: -64, signal_avg: -64, noise: -96,
			tx_rate: 1200900, rx_rate: 1080600, mcs: 11, nss: 2, width: 80, gen: 6,
			retries_pct: 18.4, failed_pct: 1.1, airtime_pct: 7.8, inactive_ms: 250, connected_s: 5400,
			rate: { rx: 3300000, tx: 14000000 }, verdict: 'good', source: 'local'
		},
		{
			mac: '00:00:5e:00:53:03', name: 'Printer', src: 'mdns', host: 'router', radio: 'router:radio0',
			band: '2g', ssid: 'Harbor-2G', signal: -63, signal_avg: -63, noise: -94,
			tx_rate: 144400, rx_rate: 130000, mcs: 7, nss: 2, width: 20, gen: 4,
			retries_pct: 6.0, failed_pct: 0.0, airtime_pct: 2.2, inactive_ms: 400, connected_s: 86400,
			rate: { rx: 120000, tx: 450000 }, verdict: 'good', source: 'local'
		},
		{
			mac: '02:00:5e:00:53:0b', name: 'Doorbell', src: 'vendor', host: 'router', radio: 'router:radio0',
			band: '2g', ssid: 'Harbor', signal: -71, signal_avg: -71, noise: -94,
			tx_rate: 72200, rx_rate: 65000, mcs: 7, nss: 1, width: 20, gen: 4,
			retries_pct: 11.2, failed_pct: 0.5, airtime_pct: 4.0, inactive_ms: 800, connected_s: 43200,
			rate: { rx: 300000, tx: 1400000 }, verdict: 'fair', source: 'local'
		},
		{
			mac: '02:00:5e:20:00:01', name: 'hall-laptop', src: 'dhcp', host: 'ap-hall', radio: 'ap:0:radio1',
			band: '5g', ssid: 'Harbor-5G', signal: -52, signal_avg: -52, noise: null,
			tx_rate: 1080600, rx_rate: 1200950, mcs: null, nss: null, width: null, gen: null,
			retries_pct: null, failed_pct: null, airtime_pct: null, inactive_ms: null, connected_s: 7200,
			rate: { rx: 2400000, tx: 38000000 }, verdict: 'excellent', source: 'ap', age: 4
		},
		{
			mac: '02:00:5e:20:00:04', name: 'Private address 00:04', src: 'private', host: 'ap-hall', radio: 'ap:0:radio1',
			band: '5g', ssid: 'Harbor-5G', signal: -73, signal_avg: -73, noise: null,
			tx_rate: 173300, rx_rate: 144400, mcs: null, nss: null, width: null, gen: null,
			retries_pct: null, failed_pct: null, airtime_pct: null, inactive_ms: null, connected_s: 1200,
			rate: { rx: 9000, tx: 22000 }, verdict: 'fair', source: 'ap', age: 4
		}
	];
}

function makeChannels(band, scanAt) {
	if (band === '2g') {
		var ch2 = [];
		for (var c = 1; c <= 13; c++) ch2.push({ ch: c, freq: 2407 + c * 5, dfs: false, enabled: true });
		return {
			v: 1, at: Math.floor(Date.now() / 1000), band: '2g',
			channels: ch2,
			own: [
				{ radio: 'router:radio0', host: 'router', primary: 6, from: 6, to: 6, width: 20, source: 'local' },
				{ radio: 'ap:0:radio0', host: 'ap-hall', primary: 6, from: 6, to: 6, width: null, source: 'ap' }
			],
			neighbours: [
				{ id: 'n-112233445566', ssid: 'Neighbour-North', band: '2g', ch: 6, from: 6, to: 6, width: 20, signal: -61, seen_s: 18 },
				{ id: 'n-223344556677', ssid: '', band: '2g', ch: 6, from: 6, to: 6, width: 20, signal: -74, seen_s: 24 },
				{ id: 'n-334455667788', ssid: 'Cafe-Guest', band: '2g', ch: 1, from: 1, to: 1, width: 20, signal: -79, seen_s: 31 }
			],
			scan_at: scanAt['2g'],
			hints: [
				{ kind: 'cochannel', args: { ch: 6, hosts: [ 'router', 'ap-hall' ] } },
				{ kind: 'crowded', args: { ch: 6, count: 2, better: [ 11 ] } }
			]
		};
	}
	return {
		v: 1, at: Math.floor(Date.now() / 1000), band: band,
		channels: [
			{ ch: 36, freq: 5180, dfs: false, enabled: true },
			{ ch: 40, freq: 5200, dfs: false, enabled: true },
			{ ch: 44, freq: 5220, dfs: false, enabled: true },
			{ ch: 48, freq: 5240, dfs: false, enabled: true },
			{ ch: 52, freq: 5260, dfs: true, enabled: true },
			{ ch: 100, freq: 5500, dfs: true, enabled: true },
			{ ch: 149, freq: 5745, dfs: false, enabled: true },
			{ ch: 153, freq: 5765, dfs: false, enabled: true },
			{ ch: 157, freq: 5785, dfs: false, enabled: true },
			{ ch: 161, freq: 5805, dfs: false, enabled: true }
		],
		own: [
			{ radio: 'router:radio1', host: 'router', primary: 36, from: 36, to: 48, width: 80, source: 'local' },
			{ radio: 'ap:0:radio1', host: 'ap-hall', primary: 149, from: 149, to: 149, width: null, source: 'ap' }
		],
		neighbours: [
			{ id: 'n-445566778899', ssid: 'OakNet-5G', band: '5g', ch: 36, from: 36, to: 48, width: 80, signal: -68, seen_s: 12 }
		],
		scan_at: scanAt[band] || null,
		hints: []
	};
}

exports.call = function(store, method, args) {
	var s = getState(store);
	var a = args || {};
	var now = Math.floor(Date.now() / 1000);
	var ok = function(v) { return { result: [ 0, v ] }; };

	switch (method) {
	case 'status':
		return ok({ v: 1, sources: { nl80211: true, survey: true, aps: 'ok' }, every_ms: 10000, cost: { cpu_pct: 0.2, rss_kb: 4200 } });
	case 'radios':
		return ok({ v: 1, at: now, radios: makeRadios() });
	case 'stations': {
		var list = makeStations().filter(function(st) {
			if (a.band && st.band !== a.band) return false;
			if (a.host && st.host !== a.host) return false;
			return true;
		});
		return ok({ v: 1, at: now, stations: list, total: list.length });
	}
	case 'station': {
		var mac = String(a.mac || '').toLowerCase();
		if (!/^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/.test(mac)) return ok({ error: 'invalid' });
		var st = makeStations().find(function(x) { return x.mac === mac; });
		if (!st) return ok({ error: 'not_found' });
		var baseSig = st.signal_avg != null ? st.signal_avg : st.signal;
		var live = [], hour = [], day = [];
		for (var i = 10; i >= 0; i--) live.push([ now - i, baseSig + (i % 3) - 1 ]);
		for (var j = 59; j >= 0; j--) hour.push([ now - j * 60, baseSig + ((j % 5) - 2), st.tx_rate, st.retries_pct ]);
		for (var k = 287; k >= 0; k--) day.push([ now - k * 300, baseSig + ((k % 4) - 2) ]);
		return ok({ v: 1, at: now, station: st, live: live, hour: hour, day: day });
	}
	case 'channels': {
		var b = a.band || '5g';
		if ([ '2g', '5g', '6g' ].indexOf(b) < 0) return ok({ error: 'invalid' });
		return ok(makeChannels(b, s.scanAt));
	}
	case 'rooms': {
		var good5 = s.rooms.filter(function(r) { return r.results['5g'] && r.results['5g'].median >= -67; }).length;
		var good2 = s.rooms.filter(function(r) { return r.results['2g'] && r.results['2g'].median >= -67; }).length;
		var meas = s.rooms.filter(function(r) { return Object.keys(r.results).length > 0; }).length;
		return ok({ v: 1, rooms: s.rooms, summary: { good5: good5, good2: good2, measured: meas, total: s.rooms.length }, saved: { last_ok: now - 120 } });
	}
	case 'walk_status':
		return ok(Object.assign({ v: 1 }, s.walk));
	case 'room_add': {
		var nm = String(a.name || '').trim();
		if (!nm || nm.length > 32) return ok({ error: 'invalid' });
		if (s.rooms.length >= 24) return ok({ error: 'too_large' });
		var id = 'room-' + (++s.seq);
		s.rooms.push({ id: id, name: nm, results: {}, advice: { kind: 'unmeasured', args: {} } });
		return ok({ id: id });
	}
	case 'room_rename': {
		var rm = s.rooms.find(function(r) { return r.id === a.id; });
		var nnm = String(a.name || '').trim();
		if (!nnm || nnm.length > 32) return ok({ error: 'invalid' });
		if (!rm) return ok({ error: 'not_found' });
		rm.name = nnm;
		return ok({ ok: true });
	}
	case 'room_delete': {
		var idx = s.rooms.findIndex(function(r) { return r.id === a.id; });
		if (idx < 0) return ok({ error: 'not_found' });
		s.rooms.splice(idx, 1);
		return ok({ ok: true });
	}
	case 'result_delete': {
		var rr = s.rooms.find(function(r) { return r.id === a.id; });
		if (!rr || !rr.results[a.band]) return ok({ error: 'not_found' });
		delete rr.results[a.band];
		return ok({ ok: true });
	}
	case 'walk_start': {
		var wmac = String(a.mac || '').toLowerCase();
		var wst = makeStations().find(function(x) { return x.mac === wmac; });
		var wrm = s.rooms.find(function(r) { return r.id === a.room; });
		if (!wst) return ok({ error: 'not_connected' });
		if (!wrm) return ok({ error: 'not_found' });
		s.walk = { state: 'done', room: wrm.id, mac: wmac, band: wst.band, host: wst.host, n: 10, got: 10, readings: [ [ now, wst.signal ] ] };
		return ok({ ok: true });
	}
	case 'walk_cancel':
		s.walk = { state: 'idle', n: 0, got: 0, readings: [] };
		return ok({ ok: true });
	case 'scan': {
		var rid = String(a.radio || '');
		if (rid.indexOf('router:') !== 0) return ok({ error: 'invalid' });
		if (s.lastScanReq[rid] && now - s.lastScanReq[rid] < 60) return ok({ error: 'busy' });
		s.lastScanReq[rid] = now;
		s.scanAt['2g'] = now;
		s.scanAt['5g'] = now;
		return ok({ ok: true });
	}
	}
	return { result: [ 3 ] };
};
