'use strict';
/* Replay stand-in for vantage-netd's luci.vantage.sync (Off-router
   storage). The replay has no SSH, so the steps are simulated in memory
   for the session: a made-up key, a fixed host key fingerprint, a test
   that answers as an empty receiver. Restart the replay to reset it.
   Replies as netd.uc:
     status      {} -> { v: 1, enabled, blobs, host, port, user, router_id, interval, key, trusted, configured, last_ok?, error? }
     sync_setup  { host, port, user, router_id } -> { ok, line, router_id } | { error: invalid }
     sync_key / replace_key {} -> { ok, line } | { error: nokey }
     sync_probe  {} -> { ok, fingerprint, type } | { error: invalid }
     sync_trust  { fingerprint } -> { ok } | { error: invalid }
     sync_test   {} -> { ok, server, version, blobs, bytes } | { error }
     sync_now / pull_now {} -> { ok }
     set         { enabled, interval (minutes 15-120) } -> { ok } | { error: invalid } */

const FP = 'SHA256:2Hq0bJbVnYpW1oSPu4Ua1BvE1cNfJm3mH0r8U0bEo2M';
const KEY = 'AAAAC3NzaC1lZDI1NTE5AAAAIGdlbW9rZXlmb3J0aGVyZXBsYXlvbmx5bm90cmVhbA';
const IDENT = /^[a-z0-9-]{1,32}$/;
const HOST = /^[A-Za-z0-9.:-]{1,253}$/;

const states = new WeakMap();
function state(store) {
	let s = states.get(store);
	if (!s) {
		s = { enabled: false, host: null, port: 22, user: 'vantage-sync', router_id: 'router', interval: 1800, key: false, trusted: false,
		      blobs: { 'perf-24h': {}, 'perf-boots': {}, 'geo-days': {} } };
		states.set(store, s);
	}
	return s;
}

function line(s) {
	return `restrict,from="192.0.2.1",command="/usr/local/lib/vantage-sync/vantage-sync-recv ${s.router_id}" ssh-ed25519 ${KEY} vantage-${s.router_id}`;
}

const now = () => Math.floor(Date.now() / 1000);

module.exports = {
	OBJECT: 'luci.vantage.sync',
	POLICY: {
		status: {}, sync_key: {}, replace_key: {}, sync_probe: {}, sync_test: {}, pull_now: {},
		sync_setup: { host: 'string', port: 'number', user: 'string', router_id: 'string' },
		sync_trust: { fingerprint: 'string' },
		sync_now: { blob: 'string' },
		set: { enabled: 'boolean', interval: 'number' }
	},
	call(store, method, args) {
		const s = state(store), a = args || {};
		const ok = (v) => ({ result: [ 0, v ] });
		switch (method) {
		case 'status':
			return ok(Object.assign({ v: 1, configured: s.host != null }, s));
		case 'sync_setup': {
			const id = a.router_id ? String(a.router_id) : s.router_id;
			const port = a.port == null ? 22 : +a.port;
			if (!HOST.test(String(a.host || '')) || !(port >= 1 && port <= 65535) || !IDENT.test(id) || !/^[a-z_][a-z0-9_-]{0,31}$/.test(String(a.user || '')))
				return ok({ error: 'invalid' });
			Object.assign(s, { host: String(a.host), port, user: String(a.user), router_id: id, key: true });
			return ok({ ok: true, line: line(s), router_id: id });
		}
		case 'sync_key':
		case 'replace_key':
			return ok(s.key ? { ok: true, line: line(s) } : { error: 'nokey' });
		case 'sync_probe':
			return ok(s.host ? { ok: true, fingerprint: FP, type: 'ssh-ed25519' } : { error: 'invalid' });
		case 'sync_trust':
			if (a.fingerprint !== FP) return ok({ error: 'invalid' });
			s.trusted = true;
			return ok({ ok: true });
		case 'sync_test':
			if (!s.host) return ok({ error: 'invalid' });
			return ok(s.trusted ? { ok: true, server: 'vantage-sync', version: 1, blobs: 0, bytes: 0 } : { error: 'nokey' });
		case 'sync_now':
			if (s.enabled && s.trusted) {
				for (const b of Object.values(s.blobs)) { b.pushed = now(); b.size = 2048; }
				s.last_ok = now();
			}
			return ok({ ok: true });
		case 'pull_now':
			return ok({ ok: true });
		case 'set': {
			const mins = a.interval == null ? s.interval / 60 : +a.interval;
			if (typeof a.enabled !== 'boolean' || !(mins >= 15 && mins <= 120)) return ok({ error: 'invalid' });
			s.enabled = a.enabled;
			s.interval = Math.round(mins) * 60;
			return ok({ ok: true });
		}
		}
		return { result: [ 3 ] };
	}
};
