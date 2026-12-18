// a module as vantage-netd loads them (tests only): loaded with require(),
// so it returns its interface instead of exporting it
'use strict';

import { mac } from 'vantage.addons.validate';

function init(ctx) {
	let batches = [], stopped = 0;
	ctx.sampler.want((b) => push(batches, b));
	return {
		stop: () => { stopped++; },
		objects: {
			'luci.vantage.demo': {
				status: { call: (req) => { ctx.viewer('flows'); return { v: 1, batches: length(batches), stopped, name: ctx.identity.name(mac('00:00:5E:00:53:01')) }; } }
			}
		}
	};
}

return { init };
