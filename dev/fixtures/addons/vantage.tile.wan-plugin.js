'use strict';
/* Replay stand-in for vantage.tile.wan (Router WAN provider tile):
   answers status per docs/TILES.md using documentation addresses. */

module.exports = {
	OBJECT: 'vantage.tile.wan',
	POLICY: { status: {} },
	call(store, method) {
		if (method !== 'status') return { result: [ 3 ] };
		return {
			result: [ 0, {
				v: 1,
				title: 'Router WAN',
				icon: 'globe',
				state: 'ok',
				note: 'From router via sync',
				every: 60,
				page: 'admin/insights/wan',
				items: [
					{
						label: 'Router WAN',
						rows: [
							[ '203.0.113.2', 'IPv4' ],
							[ '2001:db8::2', 'IPv6' ]
						]
					}
				]
			} ]
		};
	}
};
