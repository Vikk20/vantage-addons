'use strict';

import * as t from 't';
import { tile } from 'vantage.addons.linkpool_tile';

// 1. linkpool down / missing
let down = tile(null);
t.eq(down.v, 1, 'down: version 1');
t.eq(down.title, 'Uplinks', 'down: title');
t.eq(down.icon, 'globe', 'down: icon');
t.eq(down.state, 'off', 'down: state off');
t.eq(down.note, 'linkpool is not running', 'down: note');
t.eq(down.page, 'admin/insights/uplinks', 'down: page');
t.eq(down.every, 10, 'down: every');
t.eq(down.items, [], 'down: no items');

// 2. empty links
let empty = tile({ enabled: true, balance: 'auto', links: [] });
t.eq(empty.state, 'off', 'empty: state off');
t.eq(empty.note, 'No uplinks configured', 'empty: note');
t.eq(empty.items, [], 'empty: no items');

// 3. healthy auto mode (main + overflow, busy)
let autoSt = {
	enabled: true,
	balance: 'auto',
	busy: true,
	rx_bps: 38400000,
	tx_bps: 4200000,
	links: [
		{ name: 'wan', label: 'Fiber WAN', main: true, active: true, primary: true, healthy: true, role: 'primary', state: 'healthy', weight4: 60, weight6: 60, up4: true, up6: true },
		{ name: 'tether', label: 'USB Tether', main: false, active: true, primary: false, healthy: true, role: 'overflow', state: 'healthy', weight4: 40, weight6: 40, up4: true, up6: true }
	]
};
let rAuto = tile(autoSt);
t.eq(rAuto.state, 'ok', 'auto: ok');
t.eq(rAuto.note, 'Load balancing on · main + overflow', 'auto: note');
t.eq(rAuto.items[0].label, 'Combined rate', 'auto: item 0 label');
t.eq(rAuto.items[0].value, 42600000, 'auto: combined rate');
t.eq(rAuto.items[0].unit, 'bit/s', 'auto: unit bit/s');
t.eq(rAuto.items[0].trend, true, 'auto: trend enabled');
t.eq(rAuto.items[1].rows, [
	[ 'Fiber WAN', 'primary · busy', 'healthy' ],
	[ 'USB Tether', '40 %', 'healthy' ]
], 'auto: rows');
t.eq(rAuto.items[1].total, 2, 'auto: total');

// 4. conn mode with split v4/v6 weights
let connSt = {
	enabled: true,
	balance: 'conn',
	rx_bps: 10000000,
	tx_bps: 2000000,
	links: [
		{ name: 'wan', label: 'Fiber WAN', main: true, active: true, primary: false, healthy: true, role: 'balanced', state: 'healthy', weight4: 70, weight6: 50, up4: true, up6: true },
		{ name: 'tether', label: 'USB Tether', main: false, active: true, primary: false, healthy: true, role: 'balanced', state: 'healthy', weight4: 30, weight6: 50, up4: true, up6: true }
	]
};
let rConn = tile(connSt);
t.eq(rConn.note, 'Load balancing on · per connection', 'conn: note');
t.eq(rConn.items[1].rows, [
	[ 'Fiber WAN', 'v4 70% · v6 50%', 'healthy' ],
	[ 'USB Tether', 'v4 30% · v6 50%', 'healthy' ]
], 'conn: split weights');

// 5. unhealthy line triggers warn
let badSt = {
	enabled: true,
	balance: 'dest',
	links: [
		{ name: 'wan', label: 'Fiber WAN', main: true, active: true, healthy: true, role: 'balanced', state: 'healthy', weight4: 100, rx_bps: 500000, tx_bps: 100000 },
		{ name: 'tether', label: 'USB Tether', main: false, active: false, healthy: false, role: 'standby', state: 'no-internet', weight4: 0, rx_bps: 0, tx_bps: 0 }
	]
};
let rBad = tile(badSt);
t.eq(rBad.state, 'warn', 'unhealthy: state warn');
t.eq(rBad.note, 'Load balancing on · per site', 'dest: note');
t.eq(rBad.items[0].value, 600000, 'fallback rx+tx sum from links');
t.eq(rBad.items[1].rows[1], [ 'USB Tether', 'standby', 'no internet' ], 'no-internet row');

// 6. disabled state
let offSt = {
	enabled: false,
	balance: 'host',
	rx_bps: 1000,
	tx_bps: 500,
	links: [
		{ name: 'wan', main: true, healthy: true, state: 'healthy' },
		{ name: 'tether', main: false, healthy: true, state: 'healthy' }
	]
};
let rOff = tile(offSt);
t.eq(rOff.state, 'off', 'disabled: state off');
t.eq(rOff.note, 'Load balancing off', 'disabled: note');
t.eq(rOff.items[1].rows, [
	[ 'wan', 'primary', 'healthy' ],
	[ 'tether', 'standby', 'healthy' ]
], 'disabled: rows');

// 7. host mode note & 8-row cap
let many = [];
for (let i = 0; i < 10; i++) {
	push(many, { name: 'link' + i, main: i == 0, active: true, healthy: true, role: 'balanced', state: 'healthy', weight4: 10, rx_bps: 100, tx_bps: 50 });
}
let rMany = tile({ enabled: true, balance: 'host', links: many });
t.eq(rMany.note, 'Load balancing on · per device', 'host: note');
t.eq(length(rMany.items[1].rows), 8, 'rows capped at 8');
t.eq(rMany.items[1].total, 10, 'total preserves full count');

t.done();
