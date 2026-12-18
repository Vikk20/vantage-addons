// stand-ins for vantage-vpnd's surroundings: uci cursors over a table,
// a ubus that records, a LocalAPI answering from fixtures
'use strict';

import * as fs from 'fs';
import { PATHS } from 'vantage.addons.vpn.daemon';

export const DIR = 'dev/fixtures/addons/vpn/';

export function fixture(name) {
	return fs.readfile(DIR + name);
}

export function state() {
	return json(fixture('state.json'));
}

// uci: db = { config: { section: { '.type': t, option: value } } }
export function uci(db, log) {
	return () => ({
		load: (c) => exists(db, c),
		get: (c, s, o) => (o == null) ? db[c]?.[s]?.['.type'] : db[c]?.[s]?.[o],
		get_all: (c, s) => db[c]?.[s],
		set: (c, s, o, val) => {
			if (!db[c]?.[s])
				return false;
			db[c][s][o] = val;
			push(log, [ 'set', c, s, o, val ]);
			return true;
		},
		delete: (c, s, o) => {
			if (db[c]?.[s])
				delete db[c][s][o];
			push(log, [ 'delete', c, s, o ]);
			return true;
		},
		commit: (c) => { push(log, [ 'commit', c ]); return true; },
		foreach: (c, t, cb) => {
			for (let name, s in db[c] ?? {})
				if (s['.type'] == t)
					cb({ ...s, '.name': name });
			return true;
		}
	});
}

// ubus: handlers { 'object method': (args) => answer }
export function ubus(handlers, log) {
	let pub = {};
	return {
		published: pub,
		publish: (name, methods) => { pub[name] = methods; return true; },
		call: (o, mth, args) => {
			push(log, [ o, mth, args ]);
			let h = handlers[o + ' ' + mth];
			return h ? h(args) : null;
		}
	};
}

// the D of daemon.start() over the fixtures; o: { admin, ts: false, ... }
export function env(o) {
	let s = state(), log = { uci: [], ubus: [], proc: [], api: [], later: [] };
	let ts_status = json(fixture('ts-status.json')), ts_prefs = json(fixture('ts-prefs.json'));
	let iface = exists(o ?? {}, 'iface') ? o.iface : s.iface;
	let D = {
		paths: { ...PATHS, geo: [ 'tests/fixtures/geo.vgeo' ] },
		now: () => s.now,
		log: (m) => push(log.later, m),
		uci: uci(s.uci, log.uci),
		ubus: ubus({
			'network.interface.wg0 status': () => iface,
			'network.interface.wg0 up': () => null,
			'network.interface.wg0 down': () => null,
			'session access': (a) => ({ access: !!o?.admin && a.object == 'luci.vantage.vpn' && a['function'] == 'ts_up' })
		}, log.ubus),
		popen_read: (cmd) => { push(log.proc, cmd); return fixture('wg-dump.txt'); },
		process: (argv, cb) => { push(log.proc, argv); log.cb = cb; return true; },
		readfile: (p) => (p == '/tmp/dhcp.leases') ? s.leases : (p == '/sys/class/net/wg0/mtu') ? s.mtu : null,
		exists: (p) => (p == '/var/run/tailscale/tailscaled.sock') ? (o?.ts ?? true) : (p == 'tests/fixtures/geo.vgeo'),
		neigh: () => s.neigh,
		later: (ms, fn) => push(log.later, ms),
		localapi: (name, body) => {
			push(log.api, [ name, body ]);
			if (o?.api_down)
				return { error: 'unavailable' };
			if (name == 'status')
				return { code: 200, json: o?.ts_status ?? ts_status };
			if (name == 'prefs')
				return { code: 200, json: ts_prefs };
			return { code: 200, json: {} };
		}
	};
	return { D, log, s };
}
