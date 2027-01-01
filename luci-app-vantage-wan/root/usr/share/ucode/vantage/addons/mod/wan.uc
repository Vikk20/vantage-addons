// luci-app-vantage-wan: vantage-netd module (spec 07-patches.md 2.3).
// Publishes vantage.tile.wan (provider tile) and luci.vantage.wan (status,
// refresh, set). On a router, reads network.interface.<iface> status and
// pushes blob 'wan' through ctx.sync when changed; on an AP, reads blob
// 'wan' from ctx.sync.inbox('wan') and refreshes on vantage.sync.pulled.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as v from 'vantage.addons.validate';
import * as wan from 'vantage.addons.wan';

const CONFIG = 'vantage_addons';
const SESSION = { ubus_rpc_session: '' };
const IDLE_MS = 60000;
const FAST_MS = 15000;
const AP_PULL_S = 1800;       // an access point asks for the router's blob again

function init(ctx) {
	let now = ctx.now;
	let cfg = { enabled: true, mode: 'auto', iface4: 'wan', iface6: 'wan6' };
	let st = {
		role: 'router', v4: null, v6: null, up4: null, up6: null,
		at: null, source: null, error: null, sync_enabled: false
	};
	let last_pushed = { v4: null, v6: null, sent: false };
	let pulled_at = now();
	let timer = null;

	function load_cfg() {
		let c = ctx.config('wan');
		cfg = {
			enabled: c.enabled != '0',
			mode: wan.valid_mode(c.mode) ?? 'auto',
			iface4: wan.valid_iface(c.iface4) ?? 'wan',
			iface6: wan.valid_iface(c.iface6) ?? 'wan6'
		};
	}

	function sync_push(data) {
		if (ctx.sync.outbox('wan', data))
			ctx.sync.push_now('wan');
	}

	function sync_pull() {
		pulled_at = now();
		ctx.sync.pull_now('wan');
	}

	function sync_snapshot() {
		return ctx.sync.status();
	}

	function refresh_state(force_sync) {
		let ss = sync_snapshot();
		let sync_enabled = ss ? !!ss.enabled : false;
		if (!cfg.enabled) {
			st = { role: st.role, v4: null, v6: null, up4: null, up6: null, at: now(), source: null, error: null, sync_enabled };
			return;
		}

		let s4 = (cfg.mode == 'ap') ? null : ctx.ubus.call('network.interface.' + cfg.iface4, 'status');
		let s6 = (cfg.mode == 'ap') ? null : ctx.ubus.call('network.interface.' + cfg.iface6, 'status');
		// netifd names the dynamic DHCPv6 interface of a PPPoE/DHCP wan "<wan>_6"
		if (s6 == null && cfg.mode != 'ap')
			s6 = ctx.ubus.call('network.interface.' + cfg.iface4 + '_6', 'status');
		let role = wan.detect_role(cfg.mode, s4, s6);

		if (role == 'router') {
			let v4 = wan.pick_v4(s4);
			let v6 = wan.pick_v6(s6, s4);
			let t = now();
			st = {
				role: 'router',
				v4,
				v6,
				up4: type(s4) == 'object' ? (s4.up === true) : null,
				up6: type(s6) == 'object' ? (s6.up === true) : null,
				at: t,
				source: null,
				error: null,
				sync_enabled
			};
			if (force_sync || !last_pushed.sent || v4 != last_pushed.v4 || v6 != last_pushed.v6) {
				last_pushed = { v4, v6, sent: true };
				sync_push(wan.make_blob(st));
			}
			return;
		}

		if (sync_enabled && (force_sync || now() - pulled_at >= AP_PULL_S))
			sync_pull();

		let raw = ctx.sync.inbox('wan');
		let parsed = wan.parse_blob(raw);
		let err = ss?.blobs?.wan?.error ?? ss?.error ?? null;
		st = {
			role: 'ap',
			v4: parsed?.v4 ?? null,
			v6: parsed?.v6 ?? null,
			up4: null,
			up6: null,
			at: parsed?.at ?? null,
			source: parsed?.source ?? null,
			error: err,
			sync_enabled
		};
	}

	function tick() {
		refresh_state(false);
		let fast = ctx.viewing('wan') && !ctx.low_power();
		timer.set(fast ? FAST_MS : IDLE_MS);
	}

	load_cfg();
	refresh_state(false);
	// on a router what it pulls is its own copy of before the boot, and sync
	// does not send what was written ahead of the pull: write it again
	ctx.sync.on_pulled('wan', () => {
		last_pushed.sent = false;
		refresh_state(false);
	});
	timer = ctx.uloop.timer(IDLE_MS, tick);

	return {
		objects: {
			'vantage.tile.wan': {
				status: {
					call: (req) => {
						ctx.viewer('wan');
						return wan.build_tile(st, cfg);
					},
					args: SESSION
				}
			},
			'luci.vantage.wan': {
				status: {
					call: (req) => {
						ctx.viewer('wan');
						return wan.build_status(st, cfg, sync_snapshot());
					},
					args: SESSION
				},
				refresh: {
					call: (req) => {
						ctx.viewer('wan');
						load_cfg();
						refresh_state(true);
						return { ok: true, ...wan.build_status(st, cfg, sync_snapshot()) };
					},
					args: SESSION
				},
				set: {
					call: (req) => {
						let a = req.args ?? {};
						let enabled = v.bool(a.enabled);
						let mode = wan.valid_mode(a.mode);
						let iface4 = wan.valid_iface(a.iface4);
						let iface6 = wan.valid_iface(a.iface6);
						if (enabled == null || !mode || !iface4 || !iface6)
							return { error: 'invalid' };
						let c = ctx.uci();
						c.load(CONFIG);
						if (c.get(CONFIG, 'wan') == null)
							c.set(CONFIG, 'wan', 'wan');
						c.set(CONFIG, 'wan', 'enabled', enabled ? '1' : '0');
						c.set(CONFIG, 'wan', 'mode', mode);
						c.set(CONFIG, 'wan', 'iface4', iface4);
						c.set(CONFIG, 'wan', 'iface6', iface6);
						c.commit(CONFIG);
						load_cfg();
						refresh_state(true);
						return { ok: true, ...wan.build_status(st, cfg, sync_snapshot()) };
					},
					args: { enabled: false, mode: '', iface4: '', iface6: '', ...SESSION }
				}
			}
		}
	};
}

return { init };
