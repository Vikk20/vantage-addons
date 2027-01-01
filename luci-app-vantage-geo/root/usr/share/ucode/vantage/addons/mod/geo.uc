// luci-app-vantage-geo: vantage-netd module (spec 02-geo.md).
// Publishes luci.vantage.geo and shares ctx.geoip with other modules.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as geoip from 'vantage.addons.geoip';
import * as geo from 'vantage.addons.geo';
import * as v from 'vantage.addons.validate';

const CONFIG = 'vantage_addons';
const SESSION = { ubus_rpc_session: '' };
const GEO_DIR = '/var/run/vantage-geo';
const GEO_FILE = GEO_DIR + '/geo.vgeo';
const GEO_TMP = GEO_DIR + '/geo.vgeo.tmp';
const GEO_META = GEO_DIR + '/geo.json';
const OLD_DAYS = 35;
const CRC_FAST_MAX = 1024 * 1024;
const SAVE_EVERY_S = 900;
const FETCH_RETRY_MAX_S = 900;

const DEFAULT_PATHS = {
	dir: GEO_DIR,
	db: GEO_FILE,
	tmp: GEO_TMP,
	meta: GEO_META,
	gzip: '/bin/gzip',
	sh: '/bin/sh'
};

function init(ctx) {
	const P = ctx.paths?.geo ?? DEFAULT_PATHS;
	let now = ctx.now ?? (() => time());
	let uci_cursor = ctx.uci ?? (() => require('uci').cursor());

	let st = geo.create_state();
	let db = null;
	let db_state = { state: 'missing', built: null, month: null, size: null, source: 'server' };
	let home = { cc: null, asn: null, lat: null, lon: null, from: 'none' };
	let fetch_busy = false;
	let last_save = 0;
	let last_check_date = null;
	let restored = false;

	function cfg() {
		return ctx.config?.('geo') ?? {};
	}

	function db_path_and_source() {
		let c = cfg();
		if (type(c.db_path) == 'string' && length(c.db_path))
			return [ c.db_path, 'flash' ];
		return [ P.db, 'server' ];
	}

	function close_db() {
		if (db) {
			geoip.close(db);
			db = null;
		}
	}

	function update_db_age() {
		if (db && db_state.built) {
			let age_days = (now() - db_state.built) / 86400;
			db_state.state = (age_days > OLD_DAYS) ? 'old' : 'ok';
		}
	}

	function open_db() {
		close_db();
		let ps = db_path_and_source();
		let path = ps[0], source = ps[1];
		let fst = fs.stat(path);
		if (!fst || fst.type != 'file') {
			db_state = { state: 'missing', built: null, month: null, size: null, source };
			return false;
		}
		if (fst.size > 16 * 1024 * 1024) {
			db_state = { state: 'bad', built: null, month: null, size: fst.size, source };
			return false;
		}
		if (fst.size <= CRC_FAST_MAX && !geo.verify_vgeo_crc(path)) {
			db_state = { state: 'bad', built: null, month: null, size: fst.size, source };
			return false;
		}
		let g = geoip.open(path);
		if (g.error) {
			db_state = { state: (g.error == 'missing') ? 'missing' : 'bad', built: null, month: null, size: fst.size, source };
			return false;
		}
		db = g;
		let inf = geoip.info(g);
		db_state = { state: 'ok', built: inf.built, month: inf.month, size: fst.size, source };
		update_db_age();
		return true;
	}

	function lookup_ip(ip) {
		return db ? geoip.lookup(db, ip) : null;
	}

	function status_for_other() {
		update_db_age();
		return { state: db_state.state, built: db_state.built };
	}

	function refresh_home() {
		let c = cfg();
		let cc = (type(c.home_cc) == 'string' && match(c.home_cc, /^[A-Z]{2}$/)) ? c.home_cc : null;
		let asn = v.int_in(c.home_asn, 1, 4294967295);
		let lat = (type(c.home_lat) == 'string' && length(c.home_lat)) ? +c.home_lat : null;
		let lon = (type(c.home_lon) == 'string' && length(c.home_lon)) ? +c.home_lon : null;
		let from = cc ? 'config' : 'none';

		if (!cc) {
			let wan_ip = null;
			let w = ctx.ubus?.call?.('network.interface.wan', 'status');
			for (let a in w?.['ipv4-address'] ?? []) {
				if (geo.is_public_v4(a.address)) {
					wan_ip = a.address;
					break;
				}
			}
			if (!wan_ip) {
				let dump = ctx.ubus?.call?.('network.interface', 'dump');
				for (let it in dump?.interface ?? []) {
					if (substr(it.interface ?? '', 0, 3) != 'wan')
						continue;
					for (let a in it['ipv4-address'] ?? []) {
						if (geo.is_public_v4(a.address)) {
							wan_ip = a.address;
							break;
						}
					}
					if (wan_ip) break;
				}
			}
			if (wan_ip) {
				let r = lookup_ip(wan_ip);
				if (r?.cc) {
					cc = r.cc;
					asn ??= r.asn;
					from = 'wan';
				}
			}
		}

		/* behind carrier-grade NAT the WAN has no public IPv4: the
		   line's delegated IPv6 prefix (global unicast) names the country */
		if (!cc) {
			let dump = ctx.ubus?.call?.('network.interface', 'dump');
			for (let it in dump?.interface ?? []) {
				if (substr(it.interface ?? '', 0, 3) != 'wan')
					continue;
				for (let a in [ ...(it['ipv6-prefix'] ?? []), ...(it['ipv6-address'] ?? []) ]) {
					let ip = a.address ?? '';
					if (!match(ip, /^[23][0-9a-fA-F]{3}:/))
						continue;
					let r = lookup_ip(ip);
					if (r?.cc) {
						cc = r.cc;
						asn ??= r.asn;
						from = 'wan';
						break;
					}
				}
				if (cc) break;
			}
		}

		home = { cc, asn, lat, lon, from };
	}

	function save_days(force) {
		if (!st.dirty)
			return;
		if (!force && !restored && ctx.sync?.status?.()?.blobs?.['geo-days']?.pending)
			return;
		let max_d = v.int_in(cfg().days ?? '30', 7, 35) ?? 30;
		geo.compact_days(st, max_d, geo.DAYS_CAP);
		if (ctx.sync?.outbox?.('geo-days', geo.export_days(st))) {
			st.dirty = false;
			last_save = now();
		}
	}

	// the server's days, once pulled (or, after a restart in the same boot,
	// our own later copy of them, which already holds them)
	function restore_days() {
		if (restored)
			return;
		let env = ctx.sync?.latest ? ctx.sync.latest('geo-days') : ctx.sync?.inbox?.('geo-days');
		if (env) {
			geo.merge_inbox(st, env, now());
			restored = true;
			// days kept while the database was missing (a boot before its fetch)
			if (db)
				geo.replace_unplaced(st, lookup_ip);
			// out at once: the copy written before the pull lacks the history
			st.dirty = true;
			save_days(true);
			ctx.sync?.push_now?.('geo-days');
		}
	}

	function current_manifest_sha() {
		let m = null;
		try { m = json(fs.readfile(P.meta, 65536)); } catch (e) { m = null; }
		return (type(m) == 'object') ? m.gz_sha256 : null;
	}

	// the database lives in /tmp: after a boot fetch it as soon as the
	// server answers, retrying 30 s, 1, 2, 4, 8 min, then every 15 min
	let retry_timer = null, retry_s = 0, retry_fetch = null;

	function fetch_done(ok) {
		fetch_busy = false;
		if (ok || db) {
			retry_s = 0;
			retry_timer?.cancel?.();
			retry_timer = null;
		}
		else
			retry_fetch();
	}

	function fetch_db(force) {
		if (fetch_busy)
			return { ok: true, started: false };
		if (db_path_and_source()[1] == 'flash')
			return { ok: true, started: false };
		if (!ctx.sync?.run)
			return { ok: false, started: false };
		fetch_busy = true;
		ctx.sync.run('manifest', null, (mr) => {
			if (!mr?.ok || type(mr.manifest) != 'object') {
				fetch_done(false);
				return;
			}
			let man = mr.manifest;
			if (!force && db && man.gz_sha256 && man.gz_sha256 === current_manifest_sha()) {
				fetch_done(false);
				return;
			}
			ctx.sync.run('get', 'geo-db', (gr) => {
				if (!gr?.ok || !gr.path) {
					fetch_done(false);
					return;
				}
				if ((man.gz_size != null && gr.size !== man.gz_size) ||
				    (man.gz_sha256 != null && gr.sha256 !== man.gz_sha256)) {
					fs.unlink(gr.path);
					fetch_done(false);
					return;
				}
				fs.mkdir(P.dir, 0700);
				let rc = system([ P.sh, '-c', 'exec "$1" -dc <"$2" >"$3"', 'sh', P.gzip, gr.path, P.tmp ], 30000);
				fs.unlink(gr.path);
				let stmp = fs.stat(P.tmp);
				if (rc != 0 || !stmp || stmp.size > 16 * 1024 * 1024 ||
				    (stmp.size <= CRC_FAST_MAX && !geo.verify_vgeo_crc(P.tmp))) {
					fs.unlink(P.tmp);
					fetch_done(false);
					return;
				}
				let g = geoip.open(P.tmp);
				if (g.error) {
					fs.unlink(P.tmp);
					fetch_done(false);
					return;
				}
				geoip.close(g);
				fs.rename(P.tmp, P.db);
				fs.writefile(P.meta, sprintf('%J', man));
				open_db();
				refresh_home();
				ctx.sync?.notify_pulled?.('geo-db');
				if (geo.replace_unplaced(st, lookup_ip) > 0)
					save_days(true);
				fetch_done(true);
			});
		});
		return { ok: true, started: true };
	}

	retry_fetch = function() {
		retry_timer?.cancel?.();
		retry_timer = null;
		if (db || !ctx.uloop?.timer || db_path_and_source()[1] == 'flash')
			return;
		retry_s = retry_s ? retry_s * 2 : 30;
		if (retry_s > FETCH_RETRY_MAX_S)
			retry_s = FETCH_RETRY_MAX_S;
		retry_timer = ctx.uloop.timer(retry_s * 1000, () => {
			retry_timer?.cancel?.();
			retry_timer = null;
			if (db)
				return;
			if (!fetch_db(false)?.started)
				retry_fetch();
		});
	};

	function maybe_daily_fetch() {
		let t = now();
		let lt = localtime(t);
		if (!lt)
			return;
		let dt = geo.local_date(t);
		if (lt.hour == 5 && last_check_date != dt) {
			last_check_date = dt;
			update_db_age();
			if (db_state.state == 'missing' || db_state.state == 'old')
				fetch_db(false);
		}
	}

	function on_batch(batch) {
		let t = now();
		let items = [];
		for (let f in batch ?? []) {
			if (!f.remote || (f.d_sent <= 0 && f.d_recv <= 0))
				continue;
			let info = lookup_ip(f.remote);
			let fc = ctx.flows_classify?.(f.key);
			let dns = fc?.host ? null : ctx.dns?.lookup?.(f.dev, f.remote, t);
			push(items, {
				mac: f.mac,
				remote: f.remote,
				host: fc?.host ?? dns?.name ?? null,
				app: fc?.app ?? null,
				cc: info?.cc ?? null,
				asn: info?.asn ?? null,
				asn_name: info?.asn_name ?? null,
				cc_reg: info?.cc ?? null,
				owner: info?.owner ?? null,
				owner_name: info?.owner_name ?? null,
				flags: info?.flags ?? 0,
				sent: f.d_sent,
				recv: f.d_recv,
				dt_ms: f.dt_ms
			});
		}
		geo.record_batch(st, t, items);
		geo.live_prune(st, t);
		if (t - last_save >= SAVE_EVERY_S)
			save_days();
		maybe_daily_fetch();
	}

	function api_status() {
		ctx.viewer?.('geo');
		update_db_age();
		refresh_home();
		let ss = ctx.sync?.status?.() ?? {};
		return {
			v: 1,
			db: db_state,
			home,
			days: geo.days_bounds(st),
			zeroed: !!ctx.sampler?.status?.()?.zeroed,
			sync: {
				last_ok: ss.last_ok ?? null,
				last_err: ss.last_err ?? null,
				error: ss.error ?? null
			}
		};
	}

	function api_set_home(args) {
		let upd = geo.validate_home(args ?? {});
		if (upd.error)
			return upd;
		let c = uci_cursor();
		c.load(CONFIG);
		if (c.get(CONFIG, 'geo') == null)
			c.set(CONFIG, 'geo', 'geo');
		if (exists(upd, 'cc')) c.set(CONFIG, 'geo', 'home_cc', upd.cc);
		if (exists(upd, 'asn')) c.set(CONFIG, 'geo', 'home_asn', upd.asn);
		if (exists(upd, 'lat')) c.set(CONFIG, 'geo', 'home_lat', upd.lat);
		if (exists(upd, 'lon')) c.set(CONFIG, 'geo', 'home_lon', upd.lon);
		c.commit(CONFIG);
		refresh_home();
		return { ok: true, home };
	}

	open_db();
	refresh_home();
	restore_days();
	ctx.sync?.on_pulled?.('geo-days', () => { restore_days(); });
	ctx.geoip = { lookup: lookup_ip, status: status_for_other };
	ctx.sampler?.want?.(on_batch);

	if (ctx.uloop?.timer && ctx.sync?.status?.()?.enabled && db_state.state == 'missing')
		ctx.uloop.timer(2000, () => {
			if (!db && !fetch_db(false)?.started)
				retry_fetch();
		});

	let objects = {
		'luci.vantage.geo': {
			status: { call: (req) => api_status(), args: SESSION },
			summary: {
				call: (req) => {
					ctx.viewer?.('geo');
					refresh_home();
					return geo.build_summary(st, req.args, now(), home.cc, (m) => ctx.identity?.name?.(m) ?? m);
				},
				args: { period: '', mac: '', dir: '', ...SESSION }
			},
			destinations: {
				call: (req) => {
					ctx.viewer?.('geo');
					return geo.build_destinations(st, req.args, now());
				},
				args: { period: '', mac: '', ...SESSION }
			},
			device: {
				call: (req) => geo.build_device(st, req.args?.mac, now()),
				args: { mac: '', ...SESSION }
			},
			set_home: {
				call: (req) => api_set_home(req.args),
				args: { cc: '', asn: 0, lat: 0.0, lon: 0.0, ...SESSION }
			},
			db_fetch: {
				call: (req) => fetch_db(true),
				args: SESSION
			}
		}
	};

	return {
		objects,
		stop: () => {
			retry_timer?.cancel?.();
			save_days();
			close_db();
		},
		_on_batch: on_batch,
		_state: () => st,
		_reopen: open_db
	};
}

return { init };
