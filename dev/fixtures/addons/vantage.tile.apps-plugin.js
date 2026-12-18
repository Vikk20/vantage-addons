'use strict';
/* Replay stand-in for vantage.tile.apps (dev/replay/server.js). */

exports.OBJECT = 'vantage.tile.apps';
exports.POLICY = { status: {} };

exports.call = function(store, method) {
	if (method !== 'status') return { result: [ 3 ] };
	return {
		result: [ 0, {
			v: 1,
			title: 'Using now',
			icon: 'pulse',
			every: 10,
			page: 'admin/insights/connections',
			state: 'ok',
			note: '3 devices active',
			items: [
				{ label: 'Calls', value: 1 },
				{ label: 'Internet now', value: 10210000, unit: 'bit/s' },
				{
					label: 'Devices',
					rows: [
						[ 'Living room TV', 'Watching YouTube' ],
						[ 'Private address 53:0a', 'On a WhatsApp video call' ],
						[ 'nas', 'Active right now' ]
					],
					total: 3
				}
			]
		} ]
	};
};
