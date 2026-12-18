'use strict';
/* Replay stand-in for luci.vantage.geo (documentation addresses only). */

const NOW = 1797501700;

function ensure(store) {
	if (!store.geo) {
		store.geo = {
			home: { cc: 'IN', asn: 64500, lat: 20, lon: 78, from: 'wan' },
			db: { state: 'ok', built: NOW - 86400, month: '2026-12', size: 8421000, source: 'server' }
		};
	}
	return store.geo;
}

const DATA = {
	countries: [
		{ cc: 'IN', lat: 20, lon: 78, bytes: [ 1200000000, 12800000000 ], share: 0.70, apps: [ 'youtube', 'whatsapp' ] },
		{ cc: 'SG', lat: 1.3, lon: 103.8, bytes: [ 180000000, 3200000000 ], share: 0.17, apps: [ 'netflix' ] },
		{ cc: 'US', lat: 39, lon: -98, bytes: [ 120000000, 1800000000 ], share: 0.10, apps: [ 'steam' ] },
		{ cc: 'DE', lat: 51, lon: 10, bytes: [ 40000000, 460000000 ], share: 0.025, apps: [] }
	],
	asns: [
		{ asn: 64500, name: 'Example Mobile ISP', cc: 'IN', flags: 2, bytes: 9800000000, share: 0.49 },
		{ asn: 64501, name: 'Example Cloud', cc: 'SG', flags: 4, bytes: 3380000000, share: 0.17 },
		{ asn: 64502, name: 'Example Edge CDN', cc: 'US', flags: 1, bytes: 1920000000, share: 0.10 }
	],
	owners: [
		{ id: 'google', name: 'Google', flags: 1, bytes: 8100000000, share: 0.405 },
		{ id: 'cloudflare', name: 'Cloudflare', flags: 1, bytes: 2400000000, share: 0.12 },
		{ id: 'as64500', name: 'Example Mobile ISP', flags: 2, bytes: 9800000000, share: 0.49 }
	],
	devices: [
		{ mac: '00:00:5e:00:53:01', name: 'Living room TV', bytes: 14000000000 },
		{ mac: '02:00:5e:00:53:0a', name: 'Phone', bytes: 5800000000 }
	],
	dests: [
		{ host: 'cdn.example.net', ip: '198.51.100.12', app: 'youtube', cc: 'IN', owner: 'Google', asn: 64500, asn_name: 'Example Mobile ISP', sent: 120000000, recv: 8400000000, rate: [ 2000, 140000 ], macs: [ '00:00:5e:00:53:01' ] },
		{ host: 'api.example.org', ip: '203.0.113.44', app: 'whatsapp', cc: 'SG', owner: 'Example Cloud', asn: 64501, asn_name: 'Example Cloud', sent: 45000000, recv: 920000000, rate: [ 750, 15000 ], macs: [ '02:00:5e:00:53:0a' ] }
	]
};

module.exports = {
	object: 'luci.vantage.geo',
	OBJECT: 'luci.vantage.geo',
	call(store, method, args) {
		const st = ensure(store);
		if (method === 'status') {
			return {
				result: [ 0, {
					v: 1, db: st.db, home: st.home,
					days: { first: '2026-12-01', last: '2026-12-17' },
					sync: { last_ok: NOW - 600, last_err: null, error: null }
				} ]
			};
		}
		if (method === 'summary') {
			const mac = args && args.mac;
			const scale = mac ? 0.4 : 1;
			return {
				result: [ 0, {
					v: 1, at: NOW, period: (args && args.period) || 'today',
					total: [ Math.round(1540000000 * scale), Math.round(18260000000 * scale) ],
					unplaced: [ 10000000, 90000000 ],
					home_share: st.home.cc ? 0.70 : null,
					cdn_share: 0.525,
					unplaced_share: 0.005,
					countries: DATA.countries,
					asns: DATA.asns,
					owners: DATA.owners,
					devices: DATA.devices
				} ]
			};
		}
		if (method === 'destinations') {
			return { result: [ 0, { v: 1, at: NOW, rows: DATA.dests, total: DATA.dests.length } ] };
		}
		if (method === 'device') {
			return {
				result: [ 0, {
					v: 1,
					today: [
						{ cc: 'IN', bytes: 8500000000, share: 0.72 },
						{ cc: 'SG', bytes: 2100000000, share: 0.18 },
						{ cc: 'US', bytes: 1180000000, share: 0.10 }
					]
				} ]
			};
		}
		if (method === 'set_home') {
			if (args && args.cc !== undefined) st.home.cc = args.cc || null;
			if (args && args.asn !== undefined) st.home.asn = args.asn || null;
			if (args && args.lat !== undefined) st.home.lat = args.lat;
			if (args && args.lon !== undefined) st.home.lon = args.lon;
			st.home.from = st.home.cc ? 'config' : 'none';
			return { result: [ 0, { ok: true, home: st.home } ] };
		}
		if (method === 'db_fetch') {
			return { result: [ 0, { ok: true, started: true } ] };
		}
		return { result: [ 0, { error: 'not_found' } ] };
	}
};
