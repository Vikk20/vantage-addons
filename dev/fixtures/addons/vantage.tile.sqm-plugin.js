'use strict';
/* Replay stand-in for vantage.tile.sqm */
const fs = require('fs');
const path = require('path');

const OBJECT = 'vantage.tile.sqm';
const DATA = JSON.parse(fs.readFileSync(path.join(__dirname, 'sqm-data.json'), 'utf8'));
let drops = DATA.now.dirs.down.drops + DATA.now.dirs.up.drops;
let marks = DATA.now.dirs.down.marks + DATA.now.dirs.up.marks;

function call(store, method, args) {
	if (method !== 'status') return { result: [ 3 ] };
	drops += 1;
	marks += 2;
	return {
		result: [ 0, {
			v: 1,
			title: 'Queue (SQM)',
			icon: 'pulse',
			every: 5,
			page: 'admin/insights/sqm',
			state: 'ok',
			note: 'cake · diffserv4',
			items: [
				{ label: 'Download', value: DATA.now.dirs.down.rate, unit: 'bit/s', max: DATA.now.dirs.down.conf_rate, trend: true },
				{ label: 'Upload', value: DATA.now.dirs.up.rate, unit: 'bit/s', max: DATA.now.dirs.up.conf_rate, trend: true },
				{ label: 'Delay', value: 4.0, unit: 'ms', level: 'ok' },
				{ label: 'Drops', value: drops, rate: true },
				{ label: 'ECN marks', value: marks, rate: true },
				{ label: 'Last test', text: 'A · +4 ms · 14 Dec' }
			]
		} ]
	};
}

module.exports = { OBJECT, call };
