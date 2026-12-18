'use strict';
/* Replay stand-in for luci.vantage.actions (luci-app-vantage-actions):
   simulates blocked MACs, short packet captures, and static DHCP names
   in memory for the replay session using documentation addresses only. */

const MAC_RE = /^([0-9a-f]{2}([:-])[0-9a-f]{2}\2(?:[0-9a-f]{2}\2){3}[0-9a-f]{2}|[0-9a-f]{4}\.[0-9a-f]{4}\.[0-9a-f]{4}|[0-9a-f]{12})$/i;
const LABEL_RE = /^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/;
const IPV4_RE = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
const CAP_ID_RE = /^[a-f0-9]{16}$/;

const ROUTER_MACS = new Set([ '00:00:5e:00:53:fe' ]);
const AP_MACS = new Set([ '00:00:5e:00:53:ff' ]);

const now = () => Math.floor(Date.now() / 1000);

function normMac(raw) {
	if (typeof raw !== 'string' || !MAC_RE.test(raw)) return null;
	const hex = raw.toLowerCase().replace(/[^0-9a-f]/g, '');
	if (hex.length !== 12 || hex === '000000000000') return null;
	if ((parseInt(hex.slice(0, 2), 16) & 1) === 1) return null;
	return hex.match(/.{2}/g).join(':');
}

function validIpv4(raw) {
	const m = IPV4_RE.exec(String(raw || ''));
	if (!m) return null;
	const o = [ +m[1], +m[2], +m[3], +m[4] ];
	if (o.some(x => x > 255)) return null;
	if (o[0] === 192 && o[1] === 0 && o[2] === 2 && o[3] > 1 && o[3] < 255) return m[0];
	return null;
}

const states = new WeakMap();
function getState(store) {
	let s = states.get(store);
	if (!s) {
		s = {
			table: 'ok',
			blocked: new Map([
				[ '00:00:5e:00:53:03', { mac: '00:00:5e:00:53:03', note: 'Bedtime pause', since: now() - 1800, hits: 14 } ]
			]),
			captures: new Map(),
			capSeq: 0,
			dhcp: new Map([
				[ '00:00:5e:00:53:02', { name: 'nas', ip: '192.0.2.11', ours: false } ]
			])
		};
		states.set(store, s);
	}
	return s;
}

module.exports = {
	OBJECT: 'luci.vantage.actions',
	POLICY: {
		caps: {},
		blocked: {},
		block: { mac: 'string', note: 'string' },
		unblock: { mac: 'string' },
		reapply: {},
		capture_start: { mac: 'string', seconds: 'number' },
		capture_status: { id: 'string' },
		capture_stop: { id: 'string' },
		capture_discard: { id: 'string' },
		dhcp_name_get: { mac: 'string' },
		dhcp_name_set: { mac: 'string', name: 'string', ip: 'string' },
		dhcp_name_clear: { mac: 'string' }
	},
	call(store, method, args) {
		const s = getState(store), a = args || {};
		const ok = (v) => ({ result: [ 0, v ] });

		switch (method) {
		case 'caps':
			return ok({ v: 1, nft: true, conntrack: true, tcpdump: true, table: s.table });
		case 'blocked': {
			const rows = Array.from(s.blocked.values());
			return ok({ v: 1, rows, total: rows.length });
		}
		case 'block': {
			const mac = normMac(a.mac);
			const note = a.note == null ? '' : String(a.note);
			if (!mac || ROUTER_MACS.has(mac) || AP_MACS.has(mac) || note.length > 64)
				return ok({ error: 'invalid' });
			if (!s.blocked.has(mac) && s.blocked.size >= 256)
				return ok({ error: 'too_large' });
			const prev = s.blocked.get(mac);
			s.blocked.set(mac, { mac, note, since: prev ? prev.since : now(), hits: prev ? prev.hits : 0 });
			return ok({ ok: true });
		}
		case 'unblock': {
			const mac = normMac(a.mac);
			if (!mac) return ok({ error: 'invalid' });
			s.blocked.delete(mac);
			return ok({ ok: true });
		}
		case 'reapply':
			s.table = 'ok';
			return ok({ ok: true, table: 'ok' });
		case 'capture_start': {
			const mac = normMac(a.mac);
			const secs = +a.seconds;
			if (!mac || ![ 10, 30, 60 ].includes(secs)) return ok({ error: 'invalid' });
			const id = (++s.capSeq).toString(16).padStart(16, '0');
			s.captures.set(id, { id, mac, seconds: secs, started: now(), stopped: false });
			return ok({ id });
		}
		case 'capture_status': {
			if (typeof a.id !== 'string' || !CAP_ID_RE.test(a.id)) return ok({ error: 'invalid' });
			const c = s.captures.get(a.id);
			if (!c) return ok({ error: 'not_found' });
			const elapsed = Math.max(0, now() - c.started);
			if (c.stopped || elapsed >= c.seconds)
				return ok({ state: 'done', bytes: 4820, packets: 37, left_s: 0 });
			return ok({ state: 'running', bytes: 512 + elapsed * 128, left_s: c.seconds - elapsed });
		}
		case 'capture_stop': {
			if (typeof a.id !== 'string' || !CAP_ID_RE.test(a.id)) return ok({ error: 'invalid' });
			const c = s.captures.get(a.id);
			if (!c) return ok({ error: 'not_found' });
			c.stopped = true;
			return ok({ ok: true });
		}
		case 'capture_discard':
			if (typeof a.id !== 'string' || !CAP_ID_RE.test(a.id)) return ok({ error: 'invalid' });
			s.captures.delete(a.id);
			return ok({ ok: true });
		case 'dhcp_name_get': {
			const mac = normMac(a.mac);
			if (!mac) return ok({ error: 'invalid' });
			const entry = s.dhcp.get(mac);
			return ok(entry ? Object.assign({}, entry) : { ours: true });
		}
		case 'dhcp_name_set': {
			const mac = normMac(a.mac);
			const name = typeof a.name === 'string' ? a.name.toLowerCase() : '';
			const hasIp = a.ip != null && a.ip !== '';
			const ip = hasIp ? validIpv4(a.ip) : null;
			if (!mac || !LABEL_RE.test(name) || (hasIp && !ip)) return ok({ error: 'invalid' });
			const cur = s.dhcp.get(mac);
			if (cur && !cur.ours) return ok({ error: 'not_ours' });
			for (const [ k, v ] of s.dhcp.entries()) {
				if (k !== mac && (v.name === name || (ip && v.ip === ip)))
					return ok({ error: 'taken' });
			}
			s.dhcp.set(mac, Object.assign({ name, ours: true }, ip ? { ip } : {}));
			return ok({ ok: true });
		}
		case 'dhcp_name_clear': {
			const mac = normMac(a.mac);
			if (!mac) return ok({ error: 'invalid' });
			const cur = s.dhcp.get(mac);
			if (cur && !cur.ours) return ok({ error: 'not_ours' });
			s.dhcp.delete(mac);
			return ok({ ok: true });
		}
		}
		return { result: [ 3 ] };
	}
};
