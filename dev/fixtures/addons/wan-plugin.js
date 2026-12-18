'use strict';
/* Replay stand-in for vantage-netd's luci.vantage.wan (Router WAN):
   answers status, refresh and set with documentation addresses. */

const STATE = new WeakMap();

function getState(store) {
	let s = STATE.get(store);
	if (!s) {
		s = {
			enabled: true,
			mode: 'auto',
			role: 'router',
			iface4: 'wan',
			iface6: 'wan6',
			v4: '203.0.113.2',
			v6: '2001:db8::2',
			up4: true,
			up6: true,
			at: Math.floor(Date.now() / 1000) - 12,
			source: null,
			error: null
		};
		STATE.set(store, s);
	}
	return s;
}

const IFACE = /^[A-Za-z0-9_.-]{1,32}$/;
const MODES = new Set([ 'auto', 'router', 'ap' ]);

function answer(s) {
	return {
		v: 1,
		enabled: s.enabled,
		mode: s.mode,
		role: s.role,
		iface4: s.iface4,
		iface6: s.iface6,
		v4: s.enabled ? s.v4 : null,
		v6: s.enabled ? s.v6 : null,
		up4: s.role === 'router' ? s.up4 : null,
		up6: s.role === 'router' ? s.up6 : null,
		at: s.at,
		source: s.role === 'ap' ? 'router' : null,
		error: s.error,
		sync: {
			enabled: true,
			pushed: s.role === 'router' ? s.at : null,
			pulled: s.role === 'ap' ? s.at : null,
			error: null
		}
	};
}

module.exports = {
	OBJECT: 'luci.vantage.wan',
	POLICY: {
		status: {},
		refresh: {},
		set: { enabled: 'boolean', mode: 'string', iface4: 'string', iface6: 'string' }
	},
	call(store, method, args) {
		const s = getState(store), a = args || {};
		const ok = (v) => ({ result: [ 0, v ] });
		switch (method) {
		case 'status':
			return ok(answer(s));
		case 'refresh':
			s.at = Math.floor(Date.now() / 1000);
			return ok(Object.assign({ ok: true }, answer(s)));
		case 'set':
			if (typeof a.enabled !== 'boolean' || !MODES.has(a.mode) ||
				!IFACE.test(String(a.iface4 || '')) || a.iface4 === '.' || a.iface4 === '..' ||
				!IFACE.test(String(a.iface6 || '')) || a.iface6 === '.' || a.iface6 === '..')
				return ok({ error: 'invalid' });
			s.enabled = a.enabled;
			s.mode = a.mode;
			s.role = a.mode === 'ap' ? 'ap' : 'router';
			s.iface4 = a.iface4;
			s.iface6 = a.iface6;
			s.at = Math.floor(Date.now() / 1000);
			return ok(Object.assign({ ok: true }, answer(s)));
		}
		return { result: [ 3 ] };
	}
};
