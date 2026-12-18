'use strict';
/* vantage.tile.roam rpcd stand-in for dev/replay/server.js */

exports.OBJECT = 'vantage.tile.roam';
exports.POLICY = { status: {} };

exports.call = function(store, method) {
	if (method !== 'status') return { result: [ 3 ] };
	return {
		result: [ 0, {
			v: 1,
			title: 'Roaming',
			icon: 'wifi',
			every: 15,
			page: 'admin/insights/roaming',
			state: 'warn',
			note: '1 device ping-ponging',
			items: [
				{ label: 'Moves today', value: 18 },
				{ label: 'Nudges today', value: 3 },
				{
					label: 'Ping-pong',
					rows: [
						[ 'client-02', 'router \u21c4 ap-upstairs \u00b7 4 moves' ]
					],
					total: 1
				}
			]
		} ]
	};
};
