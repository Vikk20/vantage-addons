'use strict';
/* luci-app-vantage-perf rpcd stand-in for dev/replay/server.js */

exports.OBJECT = 'luci.vantage.perf';
exports.POLICY = {
	status: {},
	now: {},
	history: { range: 'string' },
	programs: { group: 'string' },
	boots: {}
};

var MB = 1024 * 1024;
var TOTAL_MEM = 477 * MB;

function baseAt() {
	return Math.floor(Date.now() / 1000);
}

function makeGroups() {
	return [
		{ id: 'wifi', cpu: 3.4, mem: 18 * MB },
		{ id: 'dns', cpu: 2.1, mem: 36 * MB },
		{ id: 'netctl', cpu: 1.2, mem: 14 * MB },
		{ id: 'vpn', cpu: 0.8, mem: 28 * MB },
		{ id: 'web', cpu: 1.1, mem: 22 * MB },
		{ id: 'vantage', cpu: 0.9, mem: 16 * MB },
		{ id: 'system', cpu: 0.7, mem: 19 * MB },
		{ id: 'other', cpu: 0.4, mem: 11 * MB },
		{ id: 'kernel', cpu: 1.8, mem: 0 },
		{ id: 'short', cpu: 0.2, mem: 0 }
	];
}

function makeHistory(range, now) {
	var is1h = range !== '24h';
	var step = is1h ? 60 : 300;
	var count = is1h ? 60 : 288;
	var end = Math.floor(now / step) * step;
	var buckets = [];
	var gapFromIdx = is1h ? 18 : 90;
	var gapToIdx = is1h ? 22 : 97;

	for (var i = 0; i < count; i++) {
		var t = end - (count - 1 - i) * step;
		if (i > gapFromIdx && i < gapToIdx) {
			buckets.push(null);
			continue;
		}
		var wave = Math.round((10 + 6 * Math.sin(i / 5)) * 10) / 10;
		var peak = (i === (is1h ? 40 : 200)) ? 31.2 : Math.round((wave + 4.5) * 10) / 10;
		buckets.push({
			t: t,
			n: is1h ? 6 : 30,
			total: [ wave, peak ],
			groups: {
				wifi: [ 3.2, 5.4, 18 * MB ],
				dns: [ i === (is1h ? 40 : 200) ? 14.5 : 2.1, i === (is1h ? 40 : 200) ? 19.8 : 4.0, 36 * MB ],
				netctl: [ 1.1, 2.2, 14 * MB ],
				vpn: [ 0.8, 1.4, 28 * MB ],
				web: [ 1.0, 2.5, 22 * MB ],
				vantage: [ 0.9, 1.8, 16 * MB ],
				system: [ 0.7, 1.2, 19 * MB ],
				other: [ 0.4, 0.9, 11 * MB ],
				kernel: [ 1.8, 3.0, 0 ],
				short: [ 0.2, 0.8, 0 ]
			},
			mem_used: 263 * MB + (i % 7) * MB,
			mem_avail: 214 * MB - (i % 7) * MB,
			load1: 0.42,
			temp: 52.4,
			cores: [ 12.1, 13.0, 11.4, 13.9 ]
		});
	}

	var gapFrom = end - (count - 1 - gapFromIdx) * step;
	var gapTo = end - (count - 1 - gapToIdx) * step;
	var bootAt = gapTo - 30;
	return {
		v: 1,
		range: is1h ? '1h' : '24h',
		step: step,
		buckets: buckets,
		busiest: [
			{ t: end - (count - 1 - (is1h ? 40 : 200)) * step, cpu: 31.2, group: 'dns', group_cpu: 19.8 },
			{ t: end - (count - 1 - (is1h ? 10 : 40)) * step, cpu: 20.5, group: 'wifi', group_cpu: 6.8 }
		],
		gaps: [ { from: gapFrom, to: gapTo, boot: { at: bootAt, gap_s: gapTo - gapFrom, kind: 'clean' } } ]
	};
}

var PROGRAMS = {
	wifi: [ { name: 'wpad', procs: 1, cpu: 2.1, mem: 12 * MB }, { name: 'mt76-tx', procs: 2, cpu: 1.3, mem: 0 } ],
	dns: [ { name: 'dnsmasq', procs: 1, cpu: 1.5, mem: 24 * MB }, { name: 'odhcpd', procs: 1, cpu: 0.6, mem: 12 * MB } ],
	netctl: [ { name: 'netifd', procs: 1, cpu: 0.8, mem: 9 * MB }, { name: 'firewall', procs: 1, cpu: 0.4, mem: 5 * MB } ],
	vpn: [ { name: 'tailscaled', procs: 1, cpu: 0.8, mem: 28 * MB } ],
	web: [ { name: 'uhttpd', procs: 1, cpu: 0.6, mem: 12 * MB }, { name: 'rpcd', procs: 1, cpu: 0.5, mem: 10 * MB } ],
	vantage: [ { name: 'vantage-netd', procs: 1, cpu: 0.6, mem: 10 * MB }, { name: 'vantage-perfd', procs: 1, cpu: 0.3, mem: 6 * MB } ],
	system: [ { name: 'procd', procs: 1, cpu: 0.3, mem: 8 * MB }, { name: 'dropbear', procs: 1, cpu: 0.2, mem: 6 * MB }, { name: 'logd', procs: 1, cpu: 0.2, mem: 5 * MB } ],
	other: [ { name: 'urngd', procs: 1, cpu: 0.4, mem: 11 * MB } ],
	kernel: [ { name: 'ksoftirqd/0', procs: 4, cpu: 1.8, mem: 0 } ],
	short: []
};

exports.call = function(store, method, args) {
	var now = baseAt();
	if (method === 'status') {
		return {
			result: [ 0, {
				v: 1,
				every_ms: 10000,
				pstore: false,
				cores: 4,
				mem_total: TOTAL_MEM,
				sync: { last_ok: now - 300 },
				cost: { cpu_pct: 0.4, rss_kb: 4800 }
			} ]
		};
	}
	if (method === 'now') {
		return {
			result: [ 0, {
				v: 1,
				at: now,
				cpu: 12.6,
				cores: [ 12.0, 13.4, 11.2, 13.8 ],
				load: [ 0.42, 0.51, 0.48 ],
				mem: {
					total: TOTAL_MEM,
					used: 263 * MB,
					avail: 214 * MB,
					free: 110 * MB,
					cache: 92 * MB,
					buffers: 24 * MB,
					shmem: 12 * MB,
					slab: 38 * MB,
					kernel: 87 * MB
				},
				temp: 52.4,
				groups: makeGroups()
			} ]
		};
	}
	if (method === 'history') {
		var range = (args && args.range) || '1h';
		if (range !== '1h' && range !== '24h') return { result: [ 0, { error: 'invalid' } ] };
		return { result: [ 0, makeHistory(range, now) ] };
	}
	if (method === 'programs') {
		var grp = args && args.group;
		if (!grp || !(grp in PROGRAMS)) return { result: [ 0, { error: 'invalid' } ] };
		var list = PROGRAMS[grp];
		return { result: [ 0, { v: 1, at: now, programs: list, total: list.length } ] };
	}
	if (method === 'boots') {
		return {
			result: [ 0, {
				v: 1,
				boots: [
					{ at: now - 2300, gap_s: 240, kind: 'clean' },
					{ at: now - 72000, gap_s: 1800, kind: 'unclean' }
				]
			} ]
		};
	}
	return { result: [ 3 ] };
};
