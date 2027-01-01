'use strict';

import * as t from 't';
import { provider } from 'vantage.addons.linkpool_tile';

let none = { v: 1, title: 'Linkpool', every: 10, uplinks: [] };
t.eq(provider(null), none, 'linkpool not running: a valid, empty answer');
t.eq(provider({ enabled: true, links: 'x' }), none, 'bad links: empty');

let wan = { name: 'wan', iface4: 'wan', iface6: 'wan_6', main: true, active: true, active4: true, active6: true, role: 'primary', state: 'healthy', weight4: 60, weight6: 100 };
let phone = { name: 'tether', iface4: 'tether', iface6: 'tether6', main: false, active: true, active4: true, active6: false, role: 'overflow', state: 'degraded', weight4: 40, weight6: 0 };
t.eq(provider({ enabled: true, balance: 'auto', links: [ wan, phone ] }).uplinks, [
	{ interface: 'wan', role: 'primary', share4: 60, share6: 100, health: 'ok' },
	{ interface: 'tether', role: 'overflow', share4: 40, health: 'warn', note: 'Slow or losing packets' }
], 'main + overflow: roles and shares, a family not in use left out');

let down = { ...phone, active: false, active4: false, role: 'standby', state: 'down', weight4: 0 };
t.eq(provider({ enabled: true, balance: 'auto', links: [ down ] }).uplinks, [
	{ interface: 'tether', role: 'standby', health: 'err', note: 'Line is down' }
], 'standby: no share');

t.eq(provider({ enabled: true, balance: 'conn', links: [ { ...wan, role: 'balanced' } ] }).uplinks[0],
	{ interface: 'wan', share4: 60, share6: 100, health: 'ok' }, 'balanced: a share, no role');

t.eq(provider({ enabled: false, links: [ wan, phone ] }).uplinks, [
	{ interface: 'wan', role: 'primary', health: 'ok' },
	{ interface: 'tether', role: 'standby', health: 'warn', note: 'Slow or losing packets' }
], 'balancing off: no shares');

t.eq(map(provider({ enabled: true, links: [ wan, wan, { ...wan, iface4: 'bad name' }, { ...wan, iface4: null }, null, { ...wan, iface4: 'a-name-of-more-than-fifteen' } ] }).uplinks, (u) => u.interface),
	[ 'wan', 'wan_6' ], 'repeated and invalid interfaces left out');
