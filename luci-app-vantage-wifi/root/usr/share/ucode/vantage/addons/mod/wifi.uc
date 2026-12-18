// luci-app-vantage-wifi: vantage-netd module.
// Publishes `luci.vantage.wifi` using ucode-mod-nl80211 (for local radios,
// stations, survey and scan results) and `vantage.collector report` (for
// paired access points). Loaded by vantage-netd via require().
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as nl80211 from 'nl80211';
import * as core from 'vantage.addons.wifi.core';

function init(ctx) {
	let inst = core.create(ctx, { nl80211 });
	return {
		objects: {
			'luci.vantage.wifi': inst.methods
		},
		stop: inst.stop
	};
}

return { init };
