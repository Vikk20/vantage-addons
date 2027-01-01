// luci-app-vantage-vpn: the vantage-vpnd service. /usr/libexec/vantage-
// addons/vpnd calls start() with the real ubus, uloop, uci, rtnl and
// socket; the tests call it with stand-ins.
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Published objects (rpcd checks the caller's ACL against these names):
//   luci.vantage.vpn     read:  wg_get, wg_hosts, ts_get
//                        write: wg_up, wg_down, wg_set { macs },
//                               ts_up, ts_down, ts_set { prefs }
//   vantage.tile.wgvpn   status (the dashboard's provider tile)
//
// Nothing runs on a timer. A read finds the state at most FRESH_S old or
// reads it first: no viewer, no work. Writes happen only in the write
// methods: the pbr config (one policy's src_addr and enabled, the local
// policy's enabled) and tailscaled's prefs, both validated first.
//
// Programs started (pinned in tests/vpn/policy.test.js):
//   /usr/bin/wg show <iface> dump    through popen; <iface> from uci,
//                                    [A-Za-z0-9_.-]{1,15} (no character a
//                                    shell reads), never from a caller
//   /etc/init.d/pbr reload           an argument vector (uloop.process),
//                                    after wg_set only
// tailscaled is asked over its socket with four constant requests
// (REQ); a caller's values reach it only inside ts_set's validated JSON.

'use strict';

import * as fs from 'fs';
import * as m from 'vantage.addons.vpn.model';
import * as geoip from 'vantage.addons.geoip';

export const PATHS = {
	config: 'vantage-wgvpn',
	wg: '/usr/bin/wg',
	pbr: '/etc/init.d/pbr',
	sock: '/var/run/tailscale/tailscaled.sock',
	leases: '/tmp/dhcp.leases',
	sysnet: '/sys/class/net/',
	geo: [ '/var/run/vantage-geo/geo.vgeo', '/usr/share/vantage-addons/geo.vgeo' ]
};

export const REQ = {
	status: [ 'GET', '/localapi/v0/status' ],
	prefs: [ 'GET', '/localapi/v0/prefs' ],
	patch: [ 'PATCH', '/localapi/v0/prefs' ],
	login: [ 'POST', '/localapi/v0/login-interactive' ]
};

const FRESH_S = 5;               // a reading younger than this is handed out as it is
const TS_FRESH_S = 5;
const BUDGET_MS = 1500;          // one LocalAPI request, all of it
const MAX_REPLY = 2097152;       // bytes of a LocalAPI answer
const MAX_LEASES = 1048576;
const MAX_DUMP = 65536;
const GEO_RETRY_S = 60;

function now_ms() {
	let t = clock(true);
	return t[0] * 1000 + int(t[1] / 1000000);
}

// one LocalAPI request over tailscaled's socket -> { code, json } | { error }
function socket_localapi(sockmod, path, req, body) {
	let t0 = now_ms(), s = sockmod.create(sockmod.AF_UNIX, sockmod.SOCK_STREAM);
	let left = () => BUDGET_MS - (now_ms() - t0);
	let wait = (ms) => {
		let tv = { sec: int(ms / 1000), usec: (ms % 1000) * 1000 };
		return s.setopt(sockmod.SOL_SOCKET, sockmod.SO_SNDTIMEO, tv) === true &&
			s.setopt(sockmod.SOL_SOCKET, sockmod.SO_RCVTIMEO, tv) === true;
	};
	if (!s)
		return { error: 'unavailable' };
	let fail = (e) => { s.close(); return { error: e }; };
	if (!wait(BUDGET_MS) || s.connect(path) !== true)
		return fail('unavailable');

	let data = (body != null) ? sprintf('%J', body) : '';
	let text = req[0] + ' ' + req[1] + ' HTTP/1.0\r\nHost: local-tailscaled.sock\r\n';
	if (body != null)
		text += 'Content-Type: application/json\r\nContent-Length: ' + length(data) + '\r\n';
	text += '\r\n' + data;
	if (s.send(text) !== length(text))
		return fail('unavailable');

	let buf = '';
	for (;;) {
		let ms = left(), part = (ms > 0 && wait(ms)) ? s.recv(65536) : null;
		if (part == null)
			return fail('busy');
		if (part === '')
			break;
		buf += part;
		if (length(buf) > MAX_REPLY)
			return fail('too_large');
	}
	s.close();

	let r = m.parse_http(buf);
	if (!r)
		return { error: 'unavailable' };
	let j = null;
	try { j = json(r.body); } catch (e) { }
	return { code: r.code, json: j };
}

export function start(D) {
	const P = D.paths ?? PATHS;
	const ubus = D.ubus;
	let now = D.now ?? (() => time());
	let log = D.log ?? ((s) => warn('vantage-vpnd: ' + s + '\n'));

	let popen_read = D.popen_read ?? function(cmd, max) {
		let p = fs.popen(cmd, 'r');
		if (!p)
			return null;
		let out = p.read(max);
		p.close();
		return out;
	};
	let process = D.process ?? function(argv, cb) {
		return D.uloop.process(argv[0], slice(argv, 1), {}, cb);
	};
	let readfile = D.readfile ?? ((path, max) => fs.readfile(path, max));
	let exists = D.exists ?? ((path) => fs.stat(path) != null);
	let localapi = D.localapi ?? ((name, body) => socket_localapi(D.socket, P.sock, REQ[name], body));
	let neigh = D.neigh ?? function() {
		let r = D.rtnl;
		return r.request(r.const.RTM_GETNEIGH, r.const.NLM_F_DUMP, { family: r.const.AF_INET }) ?? [];
	};
	let later = D.later ?? ((ms, fn) => { let tm; tm = D.uloop.timer(ms, () => { tm.cancel(); fn(); }); });

	let st = {
		cfg: m.config(null), ifst: null, wg: null, mtu: 0, err: 'not read yet', at: null,
		pbr: { on: false, found: false, enabled: false, macs: [], local: false },
		busy: false, cc: null, cc_ip: null, geo_at: null,
		leases: {}, names: {},
		ts: { at: null, status: null, prefs: null, error: null }
	};

	// ---- reading ------------------------------------------------------

	function load_cfg() {
		let c = D.uci();
		c.load(P.config);
		st.cfg = m.config(c.get_all(P.config, 'main'));
	}

	function read_pbr() {
		let c = D.uci();
		c.load('pbr');
		let found = c.get('pbr', st.cfg.policy) == 'policy';
		st.pbr = {
			on: c.get('pbr', 'config', 'enabled') == '1',
			found,
			enabled: found && c.get('pbr', st.cfg.policy, 'enabled') != '0',
			macs: found ? m.split_src(c.get('pbr', st.cfg.policy, 'src_addr')).macs : []
		};
	}

	function read_names() {
		st.leases = m.parse_leases(readfile(P.leases, MAX_LEASES));
		let c = D.uci(), statics = [], aliases = [];
		c.load('dhcp');
		c.foreach('dhcp', 'host', (s) => { push(statics, { mac: s.mac, name: s.name }); });
		if (c.load('vantage'))
			c.foreach('vantage', 'client', (s) => { push(aliases, { mac: s.mac, name: s.name }); });
		st.names = m.name_map(st.leases, statics, aliases);
	}

	function country(host) {
		if (!host || !iptoarr(host))
			return null;
		if (host == st.cc_ip && (st.cc != null || now() - st.geo_at < GEO_RETRY_S))
			return st.cc;
		st.cc_ip = host;
		st.geo_at = now();
		let r = null;
		for (let p in P.geo) {
			let g = exists(p) ? geoip.open(p) : null;
			if (!g || g.error)
				continue;
			try { r = geoip.lookup(g, host); } catch (e) { }
			// closed at once: an open one would hold 13 MB of RAM after the
			// database was replaced by a newer
			geoip.close(g);
			break;
		}
		st.cc = r?.cc ?? null;
		return st.cc;
	}

	function refresh() {
		load_cfg();
		let iface = st.cfg.iface;
		st.ifst = ubus.call('network.interface.' + iface, 'status');
		st.err = (type(st.ifst) == 'object') ? null : 'missing';
		st.wg = null;
		if (st.ifst?.up)
			st.wg = m.parse_wg_dump(popen_read(P.wg + ' show ' + iface + ' dump 2>/dev/null', MAX_DUMP));
		st.mtu = +trim(readfile(P.sysnet + iface + '/mtu', 16) ?? '0') || 0;
		read_pbr();
		read_names();
		st.cc = country(m.endpoint_host(st.wg?.peer?.endpoint));
		st.at = now();
	}

	function fresh() {
		if (st.at == null || now() - st.at >= FRESH_S)
			refresh();
	}

	function ts_installed() {
		return exists(P.sock);
	}

	function ts_read() {
		let a = localapi('status');
		if (a.code == 200 && type(a.json) == 'object') {
			let b = localapi('prefs');
			st.ts = { at: now(), status: a.json, prefs: (b.code == 200 && type(b.json) == 'object') ? b.json : null, error: null };
		}
		else
			st.ts = { at: now(), status: null, prefs: null, error: a.error ?? 'unavailable' };
	}

	function ts_fresh() {
		if (st.ts.at == null || now() - st.ts.at >= TS_FRESH_S)
			ts_read();
	}

	// may the caller's session start Tailscale? (its login link)
	function admin(sid) {
		if (type(sid) != 'string' || !length(sid))
			return false;
		let r = ubus.call('session', 'access', { ubus_rpc_session: sid, scope: 'ubus', object: 'luci.vantage.vpn', 'function': 'ts_up' });
		return r?.access === true;
	}

	// ---- methods ------------------------------------------------------

	function wg_get() {
		fresh();
		return m.wg_full(st, now());
	}

	function wg_hosts() {
		fresh();
		let dump = null;
		try { dump = neigh(); } catch (e) { }
		return m.host_rows(m.online_hosts(dump, st.cfg.lan_dev), st.pbr.macs, st.names, st.leases);
	}

	function tile() {
		fresh();
		return m.tile(st, now(), st.names, st.leases);
	}

	function wg_ifcall(what) {
		load_cfg();
		if (type(ubus.call('network.interface.' + st.cfg.iface, 'status')) != 'object')
			return { error: 'not_found' };
		ubus.call('network.interface.' + st.cfg.iface, what);
		st.at = null;
		later(1500, () => { st.at = null; });
		return { ok: true };
	}

	function wg_set(args) {
		if (st.busy)
			return { error: 'busy' };
		let r = m.clean_macs(args?.macs);
		if (r.error)
			return { error: r.error };
		load_cfg();
		let c = D.uci(), pol = st.cfg.policy, loc = st.cfg.local;
		c.load('pbr');
		if (c.get('pbr', pol) != 'policy')
			return { error: 'not_found' };
		let src = m.new_src(c.get('pbr', pol, 'src_addr'), r.macs);
		// addresses and subnets set by hand stay, and with them the switch
		let on = length(r.macs) ? '1' : (length(src) ? null : '0');
		if (length(src))
			c.set('pbr', pol, 'src_addr', src);
		else
			c.delete('pbr', pol, 'src_addr');
		if (on != null)
			c.set('pbr', pol, 'enabled', on);
		if (on != null && loc && c.get('pbr', loc) == 'policy')
			c.set('pbr', loc, 'enabled', on);
		if (!c.commit('pbr'))
			return { error: 'unavailable' };

		st.busy = true;
		st.at = null;
		let ok = process([ P.pbr, 'reload' ], () => {
			st.busy = false;
			st.at = null;
		});
		if (!ok) {
			st.busy = false;
			log('could not start pbr reload');
		}
		return { ok: true, macs: r.macs };
	}

	function ts_get(req) {
		if (!ts_installed())
			return m.ts_full(null, null, { installed: false });
		ts_fresh();
		return m.ts_full(st.ts.status, st.ts.prefs, {
			installed: true, error: st.ts.error, at: st.ts.at,
			admin: admin(req?.args?.ubus_rpc_session)
		});
	}

	function patch(mp) {
		let r = localapi('patch', mp);
		st.ts.at = null;
		return (r.code == 200) ? { ok: true } : { error: r.error ?? 'unavailable' };
	}

	function ts_up() {
		if (!ts_installed())
			return { error: 'unavailable' };
		let r = patch({ WantRunning: true, WantRunningSet: true });
		if (r.error)
			return r;
		ts_read();
		if (st.ts.status?.BackendState == 'NeedsLogin') {
			let l = localapi('login');
			st.ts.at = null;
			if (l.code != 200 && l.code != 204)
				return { error: l.error ?? 'unavailable' };
		}
		return { ok: true };
	}

	function ts_down() {
		if (!ts_installed())
			return { error: 'unavailable' };
		return patch({ WantRunning: false, WantRunningSet: true });
	}

	function ts_set(args) {
		if (!ts_installed())
			return { error: 'unavailable' };
		ts_read();
		// routes and the exit-node offer are one list in the prefs: without
		// the old one, setting either would drop the other
		if (!st.ts.status || !st.ts.prefs)
			return { error: 'unavailable' };
		let r = m.ts_patch(args?.prefs, st.ts.status, st.ts.prefs);
		if (r.error)
			return r;
		if (!length(r.patch))
			return { ok: true };
		return patch(r.patch);
	}

	// ---- publishing ---------------------------------------------------

	// rpcd adds the caller's session to a browser's request; ucode turns
	// away a request with a field the method does not name
	const S = { ubus_rpc_session: '' };

	let objects = {
		'luci.vantage.vpn': {
			wg_get: { call: () => wg_get(), args: S },
			wg_hosts: { call: () => wg_hosts(), args: S },
			ts_get: { call: (req) => ts_get(req), args: S },
			wg_up: { call: () => wg_ifcall('up'), args: S },
			wg_down: { call: () => wg_ifcall('down'), args: S },
			wg_set: { call: (req) => wg_set(req?.args), args: { ...S, macs: [] } },
			ts_up: { call: () => ts_up(), args: S },
			ts_down: { call: () => ts_down(), args: S },
			ts_set: { call: (req) => ts_set(req?.args), args: { ...S, prefs: {} } }
		},
		'vantage.tile.wgvpn': {
			status: { call: () => tile(), args: S }
		}
	};

	for (let name, methods in objects)
		if (!ubus.publish(name, methods))
			log('could not publish ' + name);

	return { objects, state: st };
}
