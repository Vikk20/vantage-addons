'use strict';
/* Replay stand-in for luci.vantage.vpn (reads dev/fixtures/addons/vpn/answers.json). */

const fs = require('fs');
const path = require('path');

const ANSWERS = JSON.parse(fs.readFileSync(path.join(__dirname, 'vpn/answers.json'), 'utf8'));

function state(store) {
	if (!store.vpn) {
		store.vpn = {
			wg: JSON.parse(JSON.stringify(ANSWERS.wg_get)),
			hosts: JSON.parse(JSON.stringify(ANSWERS.wg_hosts)),
			ts: JSON.parse(JSON.stringify(ANSWERS.ts_get_admin))
		};
	}
	return store.vpn;
}

module.exports = {
	object: 'luci.vantage.vpn',
	OBJECT: 'luci.vantage.vpn',
	call(store, method, args) {
		const st = state(store);
		if (method === 'wg_get') return { result: [ 0, st.wg ] };
		if (method === 'wg_hosts') return { result: [ 0, st.hosts ] };
		if (method === 'ts_get') return { result: [ 0, st.ts ] };
		if (method === 'wg_up') {
			st.wg.up = true;
			st.wg.state = 'connected';
			return { result: [ 0, { ok: true } ] };
		}
		if (method === 'wg_down') {
			st.wg.up = false;
			st.wg.state = 'down';
			return { result: [ 0, { ok: true } ] };
		}
		if (method === 'wg_set') {
			const macs = Array.isArray(args && args.macs) ? args.macs.map(m => String(m).toLowerCase()) : [];
			st.wg.macs = macs;
			st.wg.pbr.enabled = macs.length > 0;
			const set = new Set(macs);
			st.hosts.hosts.forEach(h => { h.via = set.has(h.mac); });
			return { result: [ 0, { ok: true, macs } ] };
		}
		if (method === 'ts_up') {
			st.ts.state = 'Running';
			return { result: [ 0, { ok: true } ] };
		}
		if (method === 'ts_down') {
			st.ts.state = 'Stopped';
			return { result: [ 0, { ok: true } ] };
		}
		if (method === 'ts_set') {
			const p = (args && args.prefs) || {};
			Object.assign(st.ts.prefs, p);
			return { result: [ 0, { ok: true } ] };
		}
		return { result: [ 0, { error: 'not_found' } ] };
	}
};
