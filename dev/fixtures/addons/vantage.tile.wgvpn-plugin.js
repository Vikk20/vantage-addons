'use strict';
/* Replay stand-in for vantage.tile.wgvpn (reads dev/fixtures/addons/vpn/answers.json). */

const fs = require('fs');
const path = require('path');

const ANSWERS = JSON.parse(fs.readFileSync(path.join(__dirname, 'vpn/answers.json'), 'utf8'));

module.exports = {
	object: 'vantage.tile.wgvpn',
	OBJECT: 'vantage.tile.wgvpn',
	call(store, method) {
		if (method === 'status')
			return { result: [ 0, JSON.parse(JSON.stringify(ANSWERS.tile)) ] };
		return { result: [ 0, { error: 'not_found' } ] };
	}
};
