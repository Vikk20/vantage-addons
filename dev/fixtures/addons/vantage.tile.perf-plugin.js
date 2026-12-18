'use strict';
/* vantage.tile.perf rpcd stand-in for dev/replay/server.js */

exports.OBJECT = 'vantage.tile.perf';
exports.POLICY = { status: {} };

exports.call = function(store, method) {
	if (method !== 'status') return { result: [ 3 ] };
	return {
		result: [ 0, {
			v: 1,
			title: 'Performance',
			icon: 'cpu',
			every: 30,
			page: 'admin/insights/performance',
			state: 'ok',
			note: 'Busiest: Wi-Fi',
			items: [
				{ label: 'Processor', value: 12.6, unit: '%', max: 100, trend: true },
				{ label: 'Memory available', value: 214 * 1024 * 1024, unit: 'B' },
				{ label: 'Top services', rows: [
					[ 'Wi-Fi', '3.4 %' ],
					[ 'Addresses and names', '2.1 %' ],
					[ 'Packet work', '1.8 %' ]
				] }
			]
		} ]
	};
};
