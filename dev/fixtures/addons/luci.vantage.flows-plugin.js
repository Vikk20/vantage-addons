'use strict';
/* Replay stand-in for luci.vantage.flows (dev/replay/server.js).
   Documentation addresses only (192.0.2.0/24, 198.51.100.0/24,
   203.0.113.0/24, 2001:db8::/32, MACs 00:00:5E:00:53:xx, 02:00:5E:xx:xx:xx). */

exports.OBJECT = 'luci.vantage.flows';
exports.POLICY = {
	status: {},
	devices: {},
	device: { mac: 'string' },
	live: { since: 'number', limit: 'number', proto: 'string', mac: 'string', open_only: 'boolean' },
	lookups: { mac: 'string' },
	set_dns: { source: 'string', url: 'string', user: 'string', password: 'string' },
	test_dns: {},
	set_dnsmasq_log: { on: 'boolean' }
};

function nowS() { return Math.floor(Date.now() / 1000); }

function makeCallSeries(now) {
	const out = [];
	for (let i = 29; i >= 0; i--) {
		const t = (Math.floor(now / 2) * 2) - i * 2;
		out.push([ t, 1380000 + (i % 4) * 30000, 195000 + (i % 3) * 15000 ]);
	}
	return out;
}

/* known devices with no connection open (devices idle): MACs of the
   replay's own stations, so the page's counter rates (devrates.js: this
   router's iwinfo, the paired access point's report) land on them */
function fixtureIdle() {
	const one = (mac, name, attach) => ({
		mac, name, src: 'alias', ip4: [], ip6: [], net: 'lan', up: 0, down: 0, flows: 0, apps: [],
		activity: { kind: 'quiet', conf: 'name' }, attach
	});
	return [
		one('00:00:5e:00:53:10', 'Bedroom TV', { kind: 'wifi', band: '5g', signal: -75 }),
		one('00:00:5e:00:53:19', 'Speaker', { kind: 'wifi', band: '2g', signal: -80 }),
		one('02:00:5e:20:00:01', 'Laptop', { kind: 'ap', ssid: 'Harbor-5G', ap: 'ap-hall', band: '5g', signal: -52 }),
		one('02:00:5e:20:00:04', 'Doorbell', { kind: 'ap', ssid: 'Harbor-5G', ap: 'ap-hall', band: '5g', signal: -73 })
	];
}

function fixtureFlows(now) {
	return [
		{
			k: 'a1b2c3d40001',
			mac: '02:00:5e:00:53:0a',
			name: 'Private address 53:0a',
			proto: 'udp',
			dir: 'out',
			rip: '198.51.100.40',
			rport: 3478,
			lport: 40001,
			host: 'media-bom.whatsapp.net',
			app: 'whatsapp',
			app_name: 'WhatsApp',
			conf: 'name',
			owner: 'example',
			owner_name: 'Example Mobile ISP',
			owner_flags: 2,
			asn: 64500,
			asn_name: 'Example Mobile ISP',
			cc: 'IN',
			egress: 'wan',
			state: null,
			first: now - 45,
			last: now - 1,
			open: true,
			sent: 1400000,
			recv: 200000,
			sent_total: 7875000,
			recv_total: 1125000,
			pk_sent: 7200,
			pk_recv: 2400
		},
		{
			k: 'a1b2c3d40002',
			mac: '00:00:5e:00:53:01',
			name: 'Living room TV',
			proto: 'udp',
			dir: 'out',
			rip: '203.0.113.10',
			rport: 443,
			lport: 51200,
			host: 'rr2---sn-x.googlevideo.com',
			app: 'youtube',
			app_name: 'YouTube',
			conf: 'name',
			owner: 'google',
			owner_name: 'Google',
			owner_flags: 0,
			asn: 15169,
			asn_name: 'Google LLC',
			cc: 'SG',
			egress: 'wan',
			state: null,
			first: now - 180,
			last: now - 1,
			open: true,
			sent: 150000,
			recv: 8400000,
			sent_total: 3375000,
			recv_total: 189000000,
			pk_sent: 3100,
			pk_recv: 145000
		},
		{
			k: 'a1b2c3d40003',
			mac: '00:00:5e:00:53:02',
			name: 'nas',
			proto: 'tcp',
			dir: 'in',
			rip: '203.0.113.50',
			rport: 60000,
			lport: 443,
			host: null,
			app: null,
			app_name: null,
			conf: null,
			owner: 'example',
			owner_name: 'Example Cloud',
			owner_flags: 4,
			asn: 64501,
			asn_name: 'Example Cloud',
			cc: 'SG',
			egress: 'wan',
			state: 'ESTABLISHED',
			first: now - 600,
			last: now - 2,
			open: true,
			sent: 48000,
			recv: 12000,
			sent_total: 3600000,
			recv_total: 900000,
			pk_sent: 3000,
			pk_recv: 1200
		}
	];
}

function fixtureDevices(now) {
	const call = {
		app: 'whatsapp',
		app_name: 'WhatsApp',
		video: true,
		since: now - 45,
		sent: 1400000,
		recv: 200000,
		legs: [
			{
				key: '0|udp|192.0.2.40|198.51.100.40|40001|3478',
				remote: '198.51.100.40',
				rport: 3478,
				path: 'direct',
				owner: 'Example Mobile ISP',
				asn: 64500,
				asn_name: 'Example Mobile ISP',
				cc: 'IN',
				egress: 'wan',
				sent: 1400000,
				recv: 200000
			}
		],
		hints: [ 'asym_low_recv' ],
		series: makeCallSeries(now)
	};
	return [
		{
			mac: '00:00:5e:00:53:01',
			name: 'Living room TV',
			src: 'alias',
			ip4: [ '192.0.2.21' ],
			ip6: [ '2001:db8::21' ],
			net: 'lan',
			attach: { kind: 'ap', ap: 'ap-hall', ssid: 'Harbor', band: '5g', signal: -54 },
			up: 150000,
			down: 8400000,
			flows: 1,
			apps: [
				{ id: 'youtube', name: 'YouTube', cat: 'video', up: 150000, down: 8400000, flows: 1, conf: 'name' }
			],
			activity: { kind: 'stream', app: 'youtube', app_name: 'YouTube', conf: 'name' },
			call: null
		},
		{
			mac: '02:00:5e:00:53:0a',
			name: 'Private address 53:0a',
			src: 'private',
			ip4: [ '192.0.2.40' ],
			ip6: [],
			net: 'lan',
			attach: { kind: 'wifi', band: '2g', signal: -71 },
			up: 1400000,
			down: 200000,
			flows: 1,
			apps: [
				{ id: 'whatsapp', name: 'WhatsApp', cat: 'call', up: 1400000, down: 200000, flows: 1, conf: 'name' }
			],
			activity: { kind: 'call', app: 'whatsapp', app_name: 'WhatsApp', video: true, conf: 'name' },
			call
		},
		{
			mac: '00:00:5e:00:53:02',
			name: 'nas',
			src: 'dhcp-static',
			ip4: [ '192.0.2.11' ],
			ip6: [],
			net: 'lan',
			attach: { kind: 'wired' },
			up: 48000,
			down: 12000,
			flows: 1,
			apps: [],
			activity: { kind: 'browse', app: null, app_name: null, conf: 'shape' },
			call: null
		}
	];
}

function getState(store) {
	if (!store.flowsCfg) {
		store.flowsCfg = {
			source: 'adguard',
			adguard_url: 'http://192.0.2.11:3000',
			adguard_user: 'admin',
			has_password: true,
			dnsmasq_log: false
		};
	}
	return store.flowsCfg;
}

exports.call = function(store, method, args) {
	const now = nowS();
	const cfg = getState(store);

	if (method === 'status') {
		return {
			result: [ 0, {
				v: 1,
				acct: true,
				offload: 'none',
				events: 'on',
				table: { count: 412, max: 131072, every_ms: 3000, last_ms: 14, view_ms: 3000, partial: false },
				dns: {
					source: cfg.source,
					state: cfg.source === 'none' ? 'off' : 'ok',
					last_at: now - 3,
					names: 184,
					gap: false
				},
				geo: { state: 'ok', built: now - 86400 },
				cost: { cpu_pct: 0.4, rss_kb: 11200 },
				no_dns_devices: 0,
				adguard_url: cfg.adguard_url,
				adguard_user: cfg.adguard_user,
				adguard_poll: 10,
				has_password: cfg.has_password,
				dnsmasq_log: cfg.dnsmasq_log,
				logo_colour: 'brand',
				home_cc: 'IN'
			} ]
		};
	}
	if (method === 'devices') {
		const devs = fixtureDevices(now);
		return { result: [ 0, { v: 1, at: now, devices: devs, total: devs.length, idle: fixtureIdle() } ] };
	}
	if (method === 'device') {
		const mac = String((args && args.mac) || '').toLowerCase();
		const devs = fixtureDevices(now);
		const d = devs.find(x => x.mac === mac);
		if (!d) return { result: [ 0, { error: 'not_found' } ] };
		const fls = fixtureFlows(now).filter(f => f.mac === mac);
		return {
			result: [ 0, {
				v: 1,
				at: now,
				device: d,
				flows: fls,
				total: fls.length,
				call: d.call,
				lookups_ok: cfg.source !== 'none',
				unconnected_lookups: []
			} ]
		};
	}
	if (method === 'live') {
		const since = (args && args.since) || 0;
		let rows = fixtureFlows(now);
		if (args && args.proto === 'tcp') rows = rows.filter(r => r.proto === 'tcp');
		if (args && args.proto === 'udp') rows = rows.filter(r => r.proto === 'udp');
		if (args && args.mac) rows = rows.filter(r => r.mac === args.mac);
		if (since > 0) rows = rows.filter(r => r.first > since || r.last > since);
		return { result: [ 0, { v: 1, at: now, cursor: now, rows, total: rows.length } ] };
	}
	if (method === 'lookups') {
		if (cfg.source === 'none')
			return { result: [ 0, { v: 1, at: now, rows: [], total: 0, reason: 'no_client_source' } ] };
		const mac = String((args && args.mac) || '').toLowerCase();
		const rows = mac === '00:00:5e:00:53:01'
			? [ { name: 'rr2---sn-x.googlevideo.com', app: 'youtube', count: 4, last: now - 12 } ]
			: mac === '02:00:5e:00:53:0a'
				? [ { name: 'media-bom.whatsapp.net', app: 'whatsapp', count: 2, last: now - 15 } ]
				: [];
		return { result: [ 0, { v: 1, at: now, rows, total: rows.length } ] };
	}
	if (method === 'set_dns') {
		const src = args && args.source;
		if (![ 'adguard', 'dnsmasq', 'none' ].includes(src))
			return { result: [ 0, { error: 'invalid' } ] };
		if (src === 'adguard') {
			const url = String((args && args.url) || '');
			if (url.startsWith('https://')) return { result: [ 0, { error: 'https_unsupported' } ] };
			if (!/^http:\/\/[^/\s]+/.test(url)) return { result: [ 0, { error: 'invalid' } ] };
			cfg.adguard_url = url;
			cfg.adguard_user = String((args && args.user) || '');
			if (args && args.password) cfg.has_password = true;
		}
		cfg.source = src;
		return { result: [ 0, { ok: true } ] };
	}
	if (method === 'test_dns') {
		if (cfg.source === 'none')
			return { result: [ 0, { ok: false, error: 'off', items: 0, newest_age_s: null, client_share: 0 } ] };
		return { result: [ 0, { ok: true, items: 214, newest_age_s: 3, client_share: 61 } ] };
	}
	if (method === 'set_dnsmasq_log') {
		cfg.dnsmasq_log = !!(args && args.on);
		return { result: [ 0, { ok: true } ] };
	}
	return { result: [ 3 ] };
};
