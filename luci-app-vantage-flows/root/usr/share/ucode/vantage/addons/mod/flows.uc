// luci-app-vantage-flows: vantage-netd module (spec 01-flows.md).
// Publishes luci.vantage.flows and (when flows.tile=1) vantage.tile.apps.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as socket from 'socket';
import * as v from 'vantage.addons.validate';
import * as dn from 'vantage.addons.dnsnames';
import * as geoip from 'vantage.addons.geoip';
import * as fl from 'vantage.addons.flows';

const CONFIG = 'vantage_addons';
const SESSION = { ubus_rpc_session: '' };
const CLASSIFY_MS = 300;
const MAX_DEVICES = 128;
const MAX_DEVICE_FLOWS = 300;
const MAX_LIVE = 500;
const MAX_LOOKUPS = 200;
const LOOKUP_TTL_S = 1800;
const UNCONNECTED_TTL_S = 300;

const DEFAULT_PATHS = {
	apps: '/usr/share/vantage-addons/apps.json',
	etc: '/etc/vantage-addons',
	geo_db: '/var/run/vantage-geo/geo.vgeo',
	nf_acct: '/proc/sys/net/netfilter/nf_conntrack_acct',
	nf_count: '/proc/sys/net/netfilter/nf_conntrack_count',
	nf_max: '/proc/sys/net/netfilter/nf_conntrack_max',
	logread: '/sbin/logread',
	initd_dnsmasq: '/etc/init.d/dnsmasq'
};

function init(ctx) {
	const P = ctx.paths ?? {
		...DEFAULT_PATHS,
		apps: fs.access(DEFAULT_PATHS.apps) ? DEFAULT_PATHS.apps : 'luci-app-vantage-flows/root/usr/share/vantage-addons/apps.json',
		etc: getenv('VX_ETC') || DEFAULT_PATHS.etc
	};
	let now = ctx.now ?? (() => time());
	let mono = ctx.budget?.now_ms ?? (() => now() * 1000);
	let uci_cursor = ctx.uci ?? (() => require('uci').cursor());
	let cat = fl.load_catalogue(P.apps);

	let cfg = {
		enabled: true,
		dns_source: 'none',
		adguard_url: '',
		adguard_user: '',
		adguard_poll: 10,
		table_view: 3,
		max_entries: 20000,
		keep_s: 1800,
		tile: true,
		logo_colour: 'brand'
	};

	let geo_fh = null;
	let geo_state = { state: 'missing', built: null };
	let wan_info = { wans: { wan: true, wan6: true }, home_cc: null, checked_at: 0 };

	let fst_map = {};     // flow key -> { k, cls, geo, host_name, samples, game_since, steady_game, changed_at }
	let dev_st = {};      // mac -> per-device activity, call and lookup state
	let last_focus = {};  // mac -> mono_ms
	let last_prune = 0;
	let classify = { at: 0, full: false };   // this round of first lookups

	function read_int_file(path) {
		let s = fs.readfile(path, 64);
		return (s != null) ? int(trim(s)) : null;
	}

	function load_cfg() {
		let c = ctx.config('flows') ?? {};
		cfg = {
			enabled: c.enabled != '0',
			dns_source: v.oneof(c.dns_source ?? 'none', [ 'adguard', 'dnsmasq', 'none' ]) ?? 'none',
			adguard_url: c.adguard_url ?? '',
			adguard_user: c.adguard_user ?? '',
			adguard_poll: v.int_in(c.adguard_poll ?? '10', 3, 600) ?? 10,
			table_view: v.int_in(c.table_view ?? '3', 1, 600) ?? 3,
			max_entries: v.int_in(c.max_entries ?? '20000', 100, 200000) ?? 20000,
			keep_s: (v.int_in(c.keep_minutes ?? '30', 1, 240) ?? 30) * 60,
			tile: c.tile != '0',
			logo_colour: v.oneof(c.logo_colour ?? 'brand', [ 'brand', 'mono' ]) ?? 'brand'
		};
		ctx.dns?.want?.({
			source: cfg.dns_source,
			url: cfg.adguard_url,
			user: cfg.adguard_user,
			poll: cfg.adguard_poll
		});
	}

	function open_geo() {
		if (ctx.geoip?.lookup)
			return;
		if (geo_fh) {
			geoip.close(geo_fh);
			geo_fh = null;
		}
		let gc = ctx.config('geo') ?? {};
		let dbp = (type(gc.db_path) == 'string' && length(gc.db_path)) ? gc.db_path : P.geo_db;
		let g = geoip.open(dbp);
		if (g.error) {
			geo_state = { state: (g.error == 'missing') ? 'missing' : 'bad', built: null };
			return;
		}
		geo_fh = g;
		let inf = geoip.info(g);
		let old = inf.built && (now() - inf.built > 45 * 86400);
		geo_state = { state: old ? 'old' : 'ok', built: inf.built };
	}

	function geo_lookup(ip) {
		if (ctx.geoip?.lookup) {
			if (geo_fh) {
				geoip.close(geo_fh);
				geo_fh = null;
			}
			return ctx.geoip.lookup(ip);
		}
		return geo_fh ? geoip.lookup(geo_fh, ip) : null;
	}

	function geo_status() {
		if (ctx.geoip?.status)
			return ctx.geoip.status();
		if (geo_fh && geo_state.built) {
			let old = (now() - geo_state.built > 45 * 86400);
			geo_state.state = old ? 'old' : 'ok';
		}
		return geo_state;
	}

	function is_public_v4(ip) {
		let a = iptoarr(ip);
		if (!a || length(a) != 4)
			return false;
		if (a[0] == 10 || a[0] == 127 || a[0] == 0 || a[0] >= 224)
			return false;
		if (a[0] == 172 && a[1] >= 16 && a[1] <= 31)
			return false;
		if (a[0] == 192 && a[1] == 168)
			return false;
		if (a[0] == 100 && a[1] >= 64 && a[1] <= 127)
			return false;
		if (a[0] == 169 && a[1] == 254)
			return false;
		return true;
	}

	function refresh_wan_info() {
		let t = now();
		if (t - wan_info.checked_at < 60 && wan_info.checked_at > 0)
			return;
		wan_info.checked_at = t;
		let wans = {}, wan_ip = null;
		let c = uci_cursor();
		if (c) {
			c.load('firewall');
			c.foreach('firewall', 'zone', (z) => {
				if (z.masq != '1')
					return;
				let nets = (type(z.network) == 'array') ? z.network : split(z.network ?? '', ' ');
				for (let n in nets)
					if (length(n))
						wans[n] = true;
			});
		}
		if (!length(keys(wans)))
			wans = { wan: true, wan6: true };
		let dump = ctx.ubus?.call?.('network.interface', 'dump');
		for (let it in dump?.interface ?? []) {
			if (!wans[it.interface])
				continue;
			for (let a in it['ipv4-address'] ?? []) {
				if (!wan_ip && is_public_v4(a.address))
					wan_ip = a.address;
			}
		}
		let gc = ctx.config('geo') ?? {};
		let hcc = (type(gc.home_cc) == 'string' && length(gc.home_cc) == 2) ? uc(gc.home_cc) : null;
		if (!hcc && wan_ip)
			hcc = geo_lookup(wan_ip)?.cc ?? null;
		wan_info.wans = wans;
		wan_info.home_cc = hcc;
	}

	function get_dev_st(mac) {
		let d = dev_st[mac];
		if (!d)
			d = dev_st[mac] = {
				stream_app: null, stream_since: null,
				dl_app: null, dl_since: null,
				ul_app: null, ul_since: null,
				quiet_since: null,
				p2p_remotes: {},
				recent_apps: {},
				call: null,
				call_last_leg_ms: 0,
				ended_call: null,
				lookups: {},
				last_dns_at: 0
			};
		return d;
	}

	function record_lookup(dst, name, app_id, t_s) {
		let l = dst.lookups[name], added = !l;
		if (!l)
			l = dst.lookups[name] = { name, app: app_id ?? null, count: 0, last: t_s };
		l.count++;
		l.last = t_s;
		if (app_id)
			l.app = app_id;
		dst.last_dns_at = t_s;
		// counted only for a new name: this runs for every open flow
		if (added && length(keys(dst.lookups)) > MAX_LOOKUPS) {
			let oldest_k = null, oldest_t = t_s + 1;
			for (let k, x in dst.lookups)
				if (x.last < oldest_t) {
					oldest_t = x.last;
					oldest_k = k;
				}
			if (oldest_k)
				delete dst.lookups[oldest_k];
		}
	}

	function ensure_flow_state(f, t_s, dev_ip) {
		let fst = fst_map[f.key];
		if (!fst) {
			// a burst of new connections is looked up over several rounds,
			// CLASSIFY_MS each; until its turn a flow counts without an app
			let t = mono();
			if (t < classify.at || t - classify.at >= 1000)
				classify = { at: t, full: false };
			let late = classify.full || (classify.full = (t - classify.at > CLASSIFY_MS));
			fst = {
				k: null,       // made when first shown
				cls: null,
				geo: null,
				host_name: null,
				samples: [],
				game_since: null,
				steady_game: false,
				changed_at: t_s
			};
			if (late)
				return fst;
			fst_map[f.key] = fst;
		}
		let dns_info = ctx.dns?.lookup ? ctx.dns.lookup(dev_ip ?? f.dev, f.remote, t_s) : null;
		let hname = dns_info?.name ?? null;
		if (hname)
			ctx.dns?.touch?.(f.remote, t_s);
		if (!fst.geo)
			fst.geo = geo_lookup(f.remote);
		if (!fst.cls || hname != fst.host_name) {
			fst.host_name = hname;
			fst.cls = fl.classify_flow(cat, dns_info, fst.geo, f.proto, f.rport, f.egress, f.remote);
		}
		if (dns_info?.own && f.mac)
			record_lookup(get_dev_st(f.mac), hname, fst.cls?.app, t_s);
		return fst;
	}

	function update_call_for_device(mac, dev_flows, t_s, m_now) {
		let dst = get_dev_st(mac);
		let legs = [], sum_sent = 0, sum_recv = 0;
		let best_app = null, best_rank = 0;

		for (let x in dev_flows) {
			let f = x.f, fst = x.fst;
			if (!fl.eval_call_leg(f, fst, m_now, cat))
				continue;
			let cls = fst.cls ?? {}, geo = fst.geo ?? {};
			let app_obj = cls.app ? cat.by_id[cls.app] : null;
			let sent = int(f.rs ?? 0), recv = int(f.rr ?? 0);
			sum_sent += sent;
			sum_recv += recv;

			// TCP 443 fallback lowers confidence to owner
			let leg_conf = (f.proto == 'tcp' && f.rport == 443) ? 'owner' : (cls.conf ?? 'shape');
			if (app_obj?.call) {
				let r = (leg_conf == 'name') ? 4 : (leg_conf == 'owner') ? 3 : 2;
				if (r > best_rank) {
					best_rank = r;
					best_app = { id: app_obj.id, conf: leg_conf };
				}
			}

			push(legs, {
				key: f.key,
				remote: f.remote,
				rport: f.rport,
				path: fl.leg_path(app_obj, geo),
				owner: geo.owner_name ?? geo.owner ?? null,
				asn: geo.asn ?? null,
				asn_name: geo.asn_name ?? null,
				cc: geo.cc ?? null,
				egress: f.egress ?? null,
				sent,
				recv
			});
		}

		if (length(legs)) {
			let c = dst.call;
			if (!c) {
				c = dst.call = {
					app: best_app?.id ?? null,
					conf: best_app?.conf ?? 'shape',
					video: false,
					since: t_s,
					since_ms: m_now,
					video_since_ms: null,
					asym_recv_since_ms: null,
					sent: sum_sent,
					recv: sum_recv,
					legs,
					hints: [],
					series: []
				};
			}
			else {
				if (best_app && (!c.app || best_rank > 2)) {
					c.app = best_app.id;
					c.conf = best_app.conf;
				}
				c.sent = sum_sent;
				c.recv = sum_recv;
				c.legs = legs;
			}
			dst.call_last_leg_ms = m_now;
			dst.ended_call = null;

			let peak = (sum_sent > sum_recv) ? sum_sent : sum_recv;
			if (peak >= 250000) {
				c.video_since_ms ??= m_now;
				if (m_now - c.video_since_ms >= 10000)
					c.video = true;
			}
			else {
				c.video_since_ms = null;
			}

			if (sum_recv < 600000 && sum_sent >= 3 * sum_recv)
				c.asym_recv_since_ms ??= m_now;
			else
				c.asym_recv_since_ms = null;

			// Hints (section 8.3)
			let hints = [];
			if (c.video && c.asym_recv_since_ms != null && (m_now - c.asym_recv_since_ms >= 20000))
				push(hints, 'asym_low_recv');
			if (c.video && sum_sent < 600000 && sum_recv >= 3 * sum_sent)
				push(hints, 'asym_low_sent');
			let dev_id = ctx.identity?.device?.(mac);
			if (dev_id?.attach?.signal != null && dev_id.attach.signal < -72)
				push(hints, 'weak_wifi');
			let via_vpn = false, relay_far = false;
			for (let l in legs) {
				if (l.egress && !wan_info.wans[l.egress])
					via_vpn = true;
				if (l.path == 'relay' && l.cc && wan_info.home_cc && l.cc != wan_info.home_cc)
					relay_far = true;
			}
			if (via_vpn)
				push(hints, 'via_vpn');
			if (relay_far)
				push(hints, 'relay_far');
			c.hints = hints;

			// 2 s series over last 120 s
			let step_t = int(t_s / 2) * 2;
			let slen = length(c.series);
			if (slen && c.series[slen - 1][0] == step_t) {
				c.series[slen - 1] = [ step_t, sum_sent, sum_recv ];
			}
			else {
				push(c.series, [ step_t, sum_sent, sum_recv ]);
				if (length(c.series) > 60)
					c.series = slice(c.series, length(c.series) - 60);
			}
		}
		else if (dst.call) {
			if (m_now - dst.call_last_leg_ms < 10000) {
				dst.call.sent = 0;
				dst.call.recv = 0;
				let step_t = int(t_s / 2) * 2;
				let slen = length(dst.call.series);
				if (!slen || dst.call.series[slen - 1][0] != step_t) {
					push(dst.call.series, [ step_t, 0, 0 ]);
					if (length(dst.call.series) > 60)
						dst.call.series = slice(dst.call.series, length(dst.call.series) - 60);
				}
			}
			else {
				dst.ended_call = {
					app: dst.call.app,
					video: dst.call.video,
					since: dst.call.since,
					ended: t_s,
					sent: dst.call.sent,
					recv: dst.call.recv,
					legs: dst.call.legs,
					hints: dst.call.hints,
					series: dst.call.series
				};
				dst.call = null;
			}
		}
		else if (dst.ended_call && (t_s - dst.ended_call.ended > 60)) {
			dst.ended_call = null;
		}
	}

	function export_call(c) {
		if (!c)
			return null;
		let out = {
			app: c.app,
			app_name: c.app ? (cat.by_id[c.app]?.name ?? c.app) : null,
			video: !!c.video,
			since: c.since,
			sent: c.sent,
			recv: c.recv,
			legs: c.legs,
			hints: c.hints,
			series: c.series
		};
		if (c.ended != null)
			out.ended = c.ended;
		return out;
	}

	function prune_state(t_s) {
		if (t_s - last_prune < 30)
			return;
		last_prune = t_s;
		let flows_tbl = ctx.sampler?.flows?.() ?? {};
		let keep = {};
		for (let k in keys(flows_tbl))
			keep[k] = true;
		for (let f in ctx.sampler?.closed?.() ?? []) {
			keep[f.key] = true;
			// rates are of open flows: a closed one's samples are only weight
			let fst = fst_map[f.key];
			if (fst && length(fst.samples))
				fst.samples = [];
		}
		// here too: the activity sentence looks at them only when no other
		// activity comes first, and a torrent client adds thousands an hour
		for (let m, dst in dev_st)
			for (let ip, at in dst.p2p_remotes)
				if (t_s - at >= 60)
					delete dst.p2p_remotes[ip];
		for (let k in keys(fst_map))
			if (!keep[k])
				delete fst_map[k];
		if (length(keys(dev_st)) > 512) {
			let devs = ctx.identity?.list?.(512)?.devices ?? [];
			let valid = {};
			for (let d in devs)
				valid[d.mac] = true;
			for (let m in keys(dev_st))
				if (!valid[m] && !dev_st[m].call && !dev_st[m].ended_call)
					delete dev_st[m];
		}
	}

	function on_batch(batch) {
		let t_s = now(), m_now = mono();
		refresh_wan_info();
		let flows_tbl = ctx.sampler?.flows?.() ?? {};
		let by_mac = {}, moved = false;

		for (let b in batch) {
			moved ||= !b.closed;
			let f = flows_tbl[b.key];
			let fst = fst_map[b.key];
			if (f) {
				fst = ensure_flow_state(f, t_s, b.dev);
				fst.changed_at = t_s;
				if (!b.closed) {
					push(fst.samples, {
						t_ms: m_now,
						dt_ms: b.dt_ms ?? 0,
						d_sent: b.d_sent ?? 0,
						d_recv: b.d_recv ?? 0,
						d_ps: b.d_ps ?? 0,
						d_pr: b.d_pr ?? 0
					});
					if (length(fst.samples) > 8)
						fst.samples = slice(fst.samples, length(fst.samples) - 8);
					fst.steady_game = fl.eval_game_flow(f, fst, m_now, cat);
				}
			}
			else if (fst) {
				fst.changed_at = t_s;
			}
			if (b.mac) {
				let dst = get_dev_st(b.mac);
				if ((b.proto == 'udp' || b.proto == 'tcp') && b.rport >= 1024 && b.rport != 443)
					dst.p2p_remotes[b.remote] = t_s;
				let bytes = (b.d_sent ?? 0) + (b.d_recv ?? 0);
				if (bytes > 0 && fst?.cls?.app) {
					let ra = dst.recent_apps[fst.cls.app];
					if (!ra || t_s - ra.first > 60)
						dst.recent_apps[fst.cls.app] = { name: fst.cls.app_name, bytes, first: t_s, last: t_s, conf: fst.cls.conf };
					else {
						ra.bytes += bytes;
						ra.last = t_s;
						ra.conf = fl.lower_conf(ra.conf, fst.cls.conf);
					}
				}
			}
		}

		// only closed connections: no rate changed, so no activity did; the
		// walk over the whole table waits for the next read of it
		if (!moved && length(batch))
			return prune_state(t_s);

		for (let k, f in flows_tbl) {
			if (f.mac)
				push(by_mac[f.mac] ??= [], { f, fst: ensure_flow_state(f, t_s, f.dev) });
		}
		for (let mac, dst in dev_st) {
			if (dst.call || dst.ended_call || by_mac[mac])
				update_call_for_device(mac, by_mac[mac] ?? [], t_s, m_now);
			fl.compute_activity(dst, by_mac[mac] ?? [], dst.call, t_s, m_now, cat);
		}

		prune_state(t_s);
	}

	// Every page, tab and tile asks each few seconds, and an answer walks the
	// whole table: one answer serves everyone for 1 s, or 10 times what it cost.
	let answers = {};
	function shared(key, fn) {
		let t = mono(), a = answers[key];
		if (a && t >= a.at && t < a.until)
			return a.res;
		let res = fn(), end = mono(), keep = (end - t) * 10;
		for (let k in keys(answers))
			if (answers[k].until <= end)
				delete answers[k];
		answers[key] = { at: t, until: end + ((keep < 1000) ? 1000 : (keep > 15000) ? 15000 : keep), res };
		return res;
	}

	function build_device_record(mac, dev_info, dev_flows, t_s, m_now) {
		let dst = get_dev_st(mac);
		let up = 0, down = 0, by_app = {};
		for (let x in dev_flows) {
			let f = x.f, fst = x.fst;
			let fs = int(f.rs ?? 0), fr = int(f.rr ?? 0);
			up += fs;
			down += fr;
			let cls = fst.cls;
			if (cls?.app) {
				let a = by_app[cls.app];
				if (!a) {
					a = by_app[cls.app] = {
						id: cls.app,
						name: cls.app_name,
						cat: cls.cat,
						up: 0,
						down: 0,
						flows: 0,
						conf: cls.conf
					};
					if (cls.cand)
						a.cand = cls.cand;
				}
				a.up += fs;
				a.down += fr;
				a.flows++;
				a.conf = fl.lower_conf(a.conf, cls.conf);
			}
		}
		let apps = sort(values(by_app), (a, b) => (b.up + b.down) - (a.up + a.down) || b.flows - a.flows);
		let act = fl.compute_activity(dst, dev_flows, dst.call, t_s, m_now, cat);
		let call = dst.call ?? dst.ended_call;
		let d = {
			mac,
			name: dev_info?.name ?? mac,
			src: dev_info?.src ?? 'vendor',
			ip4: dev_info?.ip4 ?? [],
			ip6: dev_info?.ip6 ?? [],
			net: dev_info?.net ?? null,
			up,
			down,
			flows: length(dev_flows),
			apps,
			activity: act,
			call: export_call(call)
		};
		if (dev_info?.attach)
			d.attach = dev_info.attach;
		return d;
	}

	function all_devices(t_s, m_now) {
		let flows_tbl = ctx.sampler?.flows?.() ?? {};
		let by_mac = {};
		for (let k, f in flows_tbl) {
			if (f.mac)
				push(by_mac[f.mac] ??= [], { f, fst: ensure_flow_state(f, t_s, f.dev) });
		}
		let out = [];
		let seen = {};
		for (let id_dev in ctx.identity?.list?.(512)?.devices ?? []) {
			seen[id_dev.mac] = true;
			let df = by_mac[id_dev.mac] ?? [];
			if (!length(df) && !dev_st[id_dev.mac]?.call)
				continue;
			push(out, build_device_record(id_dev.mac, id_dev, df, t_s, m_now));
		}
		if (by_mac.router && !seen.router) {
			let rinfo = ctx.identity?.device?.('router') ?? { mac: 'router', name: 'This router', src: 'router', ip4: [], ip6: [] };
			push(out, build_device_record('router', rinfo, by_mac.router, t_s, m_now));
		}
		return sort(out, (a, b) => (b.up + b.down) - (a.up + a.down) || ((a.name < b.name) ? -1 : (a.name > b.name) ? 1 : 0));
	}

	function offload_mode(s_stat) {
		let c = uci_cursor();
		let hw = false, sw = false;
		if (c) {
			c.load('firewall');
			c.foreach('firewall', 'defaults', (d) => {
				if (d.flow_offloading_hw == '1') hw = true;
				if (d.flow_offloading == '1') sw = true;
			});
		}
		if (hw || (s_stat?.hw_offload ?? 0) > 0)
			return 'hw';
		if (sw || (s_stat?.offload ?? 0) > 0)
			return 'sw';
		return 'none';
	}

	function dns_status() {
		let ds = ctx.dns?.status?.() ?? { source: 'none', state: 'off', names: 0, gap: false };
		let state = ds.state ?? 'off';
		if (state == 'starting')
			state = (ds.source && ds.source != 'none') ? 'ok' : 'off';
		let out = {
			source: ds.source ?? 'none',
			state,
			names: ds.names ?? 0,
			gap: !!ds.gap
		};
		if (ds.error)
			out.error = ds.error;
		if (ds.last_at != null)
			out.last_at = ds.last_at;
		return out;
	}

	function count_no_dns_devices(t_s) {
		if (cfg.dns_source == 'none')
			return 0;
		let flows_tbl = ctx.sampler?.flows?.() ?? {};
		let active = {};
		for (let k, f in flows_tbl)
			if (f.mac && f.mac != 'router')
				active[f.mac] = true;
		let n = 0;
		for (let mac in keys(active)) {
			let dst = dev_st[mac];
			if (!dst || t_s - (dst.last_dns_at ?? 0) > LOOKUP_TTL_S)
				n++;
		}
		return n;
	}

	function dnsmasq_log_enabled() {
		let c = uci_cursor();
		if (!c)
			return false;
		c.load('dhcp');
		let on = false;
		c.foreach('dhcp', 'dnsmasq', (d) => {
			if (d.logqueries == '1')
				on = true;
		});
		return on;
	}

	function build_status() {
		let t_s = now();
		let s_stat = ctx.sampler?.status?.() ?? {};
		let acct_val = read_int_file(P.nf_acct);
		let acct = (acct_val == null) ? true : (acct_val == 1);
		let cnt = read_int_file(P.nf_count) ?? length(keys(ctx.sampler?.flows?.() ?? {}));
		let maxc = read_int_file(P.nf_max) ?? cfg.max_entries;
		let ds = dns_status();
		let gs = geo_status();
		let cost = ctx.budget?.cost?.() ?? { cpu_pct: null, rss_kb: 0 };
		return {
			v: 1,
			acct,
			zeroed: !!s_stat.zeroed,
			offload: offload_mode(s_stat),
			events: s_stat.events ?? 'off',
			table: {
				count: cnt,
				max: maxc,
				every_ms: s_stat.job?.every_ms ?? (cfg.table_view * 1000),
				last_ms: s_stat.job?.last_ms ?? 0,
				view_ms: cfg.table_view * 1000,
				partial: !!s_stat.partial
			},
			dns: ds,
			geo: gs,
			cost,
			no_dns_devices: count_no_dns_devices(t_s),
			adguard_url: cfg.adguard_url,
			adguard_user: cfg.adguard_user,
			adguard_poll: cfg.adguard_poll,
			has_password: !!fs.access(P.etc + '/adguard.secret'),
			dnsmasq_log: dnsmasq_log_enabled(),
			logo_colour: cfg.logo_colour,
			home_cc: wan_info.home_cc
		};
	}

	function dev_name_of(mac) {
		if (!mac)
			return null;
		let n = ctx.identity?.name?.(mac);
		return n ? n[0] : mac;
	}

	// The known devices with no connection open: the page rates every
	// device by the dashboard's counters (Wi-Fi stations, switch ports),
	// and one busy inside the network, or whose connections the flow
	// offload took past conntrack's counters, has traffic there all the
	// same. Light records (no activity state is kept for them); the tile
	// and total still count only devices with connections
	function idle_devices(list) {
		let have = {}, out = [];
		for (let d in list)
			have[d.mac] = true;
		for (let id_dev in ctx.identity?.list?.(MAX_DEVICES)?.devices ?? []) {
			if (have[id_dev.mac] || length(list) + length(out) >= MAX_DEVICES)
				continue;
			let d = {
				mac: id_dev.mac, name: id_dev.name ?? id_dev.mac, src: id_dev.src ?? 'vendor',
				ip4: id_dev.ip4 ?? [], ip6: id_dev.ip6 ?? [], net: id_dev.net ?? null,
				up: 0, down: 0, flows: 0, apps: [], activity: { kind: 'quiet', conf: 'name' }
			};
			if (id_dev.attach)
				d.attach = id_dev.attach;
			push(out, d);
		}
		return out;
	}

	function api_devices() {
		ctx.viewer?.('flows');
		let t_s = now(), m_now = mono();
		let list = all_devices(t_s, m_now);
		let total = length(list);
		if (total > MAX_DEVICES)
			list = slice(list, 0, MAX_DEVICES);
		return { v: 1, at: t_s, devices: list, total, idle: idle_devices(list) };
	}

	function api_device(mac) {
		ctx.viewer?.('flows');
		if (mac != 'router') {
			mac = v.mac(mac);
			if (!mac)
				return { error: 'invalid' };
		}
		let dev_info = ctx.identity?.device?.(mac);
		let t_s = now(), m_now = mono();
		if (dev_info && mac != 'router' && (m_now - (last_focus[mac] ?? 0)) >= 2000) {
			last_focus[mac] = m_now;
			let ips = [ ...(dev_info.ip4 ?? []), ...(dev_info.ip6 ?? []) ];
			if (length(ips))
				ctx.sampler?.focus?.(ips);
		}
		let flows_tbl = ctx.sampler?.flows?.() ?? {};
		let dev_flows = [];
		for (let k, f in flows_tbl) {
			if (f.mac != mac)
				continue;
			let fst = ensure_flow_state(f, t_s, f.dev);
			push(dev_flows, { f, fst });
		}
		if (!dev_info && !length(dev_flows))
			return { error: 'not_found' };

		let sorted = map(dev_flows, (x) => [ int(x.f.rs ?? 0) + int(x.f.rr ?? 0), x.f.last, x ]);
		sorted = sort(sorted, (a, b) => (b[0] - a[0]) || (b[1] - a[1]));
		let total = length(sorted);
		if (total > MAX_DEVICE_FLOWS)
			sorted = slice(sorted, 0, MAX_DEVICE_FLOWS);
		sorted = map(sorted, (x) => fl.format_flow(x[2].f, x[2].fst, dev_info?.name ?? mac, t_s, m_now, true));

		let dev_rec = build_device_record(mac, dev_info, dev_flows, t_s, m_now);
		let dst = get_dev_st(mac);
		let lookups_ok = (cfg.dns_source != 'none');
		let unconn = [];
		if (lookups_ok) {
			let open_hosts = {};
			for (let x in dev_flows)
				if (x.fst.host_name)
					open_hosts[x.fst.host_name] = true;
			for (let nm, l in dst.lookups) {
				if (t_s - l.last <= UNCONNECTED_TTL_S && !open_hosts[nm])
					push(unconn, { name: l.name, app: l.app, count: l.count, last: l.last });
			}
			if (ctx.dns?.client_lookups) {
				let ips = [ ...(dev_info?.ip4 ?? []), ...(dev_info?.ip6 ?? []) ];
				for (let l in ctx.dns.client_lookups(ips, UNCONNECTED_TTL_S) ?? []) {
					if (!open_hosts[l.name] && !dst.lookups[l.name]) {
						let mapp = fl.match_domain(cat.dom, l.name);
						push(unconn, { name: l.name, app: mapp?.id ?? null, count: 1, last: l.at });
					}
				}
			}
			unconn = sort(unconn, (a, b) => b.last - a.last);
			if (length(unconn) > 20)
				unconn = slice(unconn, 0, 20);
		}
		return {
			v: 1,
			at: t_s,
			device: dev_rec,
			flows: sorted,
			total,
			call: dev_rec.call,
			lookups_ok,
			unconnected_lookups: unconn
		};
	}

	function api_live(args) {
		ctx.viewer?.('flows');
		let a = args ?? {};
		let since = (a.since != null && a.since != '' && a.since != 0) ? v.int_in(a.since, 0, 2147483647) : 0;
		let limit = (a.limit != null && a.limit != 0) ? v.int_in(a.limit, 1, MAX_LIVE) : 200;
		let proto = (a.proto != null && a.proto != '') ? v.oneof(a.proto, [ 'tcp', 'udp', 'other' ]) : '';
		let mac = (a.mac != null && a.mac != '') ? ((a.mac == 'router') ? 'router' : v.mac(a.mac)) : '';
		let open_only = (a.open_only != null) ? v.bool(a.open_only) : true;
		if (since == null || limit == null || proto == null || mac == null || open_only == null)
			return { error: 'invalid' };

		let t_s = now(), m_now = mono();
		let rows = [];      // [ flow, state, open ]: only those shown are formatted
		let flows_tbl = ctx.sampler?.flows?.() ?? {};
		for (let k, f in flows_tbl) {
			if (mac != '' && f.mac != mac) continue;
			if (proto == 'tcp' && f.proto != 'tcp') continue;
			if (proto == 'udp' && f.proto != 'udp') continue;
			if (proto == 'other' && (f.proto == 'tcp' || f.proto == 'udp')) continue;
			let fst = ensure_flow_state(f, t_s, f.dev);
			let first_s = fl.mono_to_unix(f.first, m_now, t_s);
			// "<": more may have changed in the second of the last answer
			if (since > 0 && first_s < since && (fst.changed_at ?? 0) < since)
				continue;
			push(rows, [ f, fst, true ]);
		}
		// the rows a page shows that closed since its last call
		let gone = [];
		if (open_only && since > 0)
			for (let f in ctx.sampler?.closed?.() ?? []) {
				let fst = fst_map[f.key];
				// by its own time too: one that a table read found gone has no
				// last change when the kernel's end event was lost
				let at = max(fst?.changed_at ?? 0, (f.closed != null) ? fl.mono_to_unix(f.closed, m_now, t_s) + 1 : 0);
				if (fst?.k && at >= since && !flows_tbl[f.key])
					push(gone, fst.k);
			}
		if (!open_only) {
			for (let f in ctx.sampler?.closed?.() ?? []) {
				if (mac != '' && f.mac != mac) continue;
				if (proto == 'tcp' && f.proto != 'tcp') continue;
				if (proto == 'udp' && f.proto != 'udp') continue;
				if (proto == 'other' && (f.proto == 'tcp' || f.proto == 'udp')) continue;
				let fst = ensure_flow_state(f, t_s, f.dev);
				let first_s = fl.mono_to_unix(f.first, m_now, t_s);
				if (since > 0 && first_s < since && (fst.changed_at ?? 0) < since)
					continue;
				push(rows, [ f, fst, false ]);
			}
		}

		rows = sort(rows, (x, y) => (y[0].first - x[0].first) || (y[0].last - x[0].last));
		let total = length(rows);
		if (total > limit)
			rows = slice(rows, 0, limit);
		rows = map(rows, (r) => fl.format_flow(r[0], r[1], dev_name_of(r[0].mac), t_s, m_now, r[2]));
		return { v: 1, at: t_s, cursor: t_s, rows, total, gone };
	}

	function api_lookups(mac) {
		ctx.viewer?.('flows');
		if (mac != 'router') {
			mac = v.mac(mac);
			if (!mac)
				return { error: 'invalid' };
		}
		let t_s = now();
		if (cfg.dns_source == 'none')
			return { v: 1, at: t_s, rows: [], total: 0, reason: 'no_client_source' };
		let dst = get_dev_st(mac);
		let rows = [];
		for (let nm, l in dst.lookups) {
			if (t_s - l.last > LOOKUP_TTL_S) {
				delete dst.lookups[nm];
				continue;
			}
			push(rows, { name: l.name, app: l.app, count: l.count, last: l.last });
		}
		if (ctx.dns?.client_lookups) {
			let dev_info = ctx.identity?.device?.(mac);
			let ips = [ ...(dev_info?.ip4 ?? []), ...(dev_info?.ip6 ?? []) ];
			for (let l in ctx.dns.client_lookups(ips, LOOKUP_TTL_S) ?? []) {
				if (!dst.lookups[l.name]) {
					let mapp = fl.match_domain(cat.dom, l.name);
					push(rows, { name: l.name, app: mapp?.id ?? null, count: 1, last: l.at });
				}
			}
		}
		rows = sort(rows, (a, b) => b.last - a.last);
		let total = length(rows);
		if (total > MAX_LOOKUPS)
			rows = slice(rows, 0, MAX_LOOKUPS);
		return { v: 1, at: t_s, rows, total };
	}

	function printable_ok(s, lo, hi) {
		if (type(s) != 'string' || length(s) < lo || length(s) > hi)
			return false;
		for (let i = 0; i < length(s); i++) {
			let c = ord(s, i);
			if (c < 32 || c == 127)
				return false;
		}
		return true;
	}

	function api_set_dns(a) {
		let source = v.oneof(a?.source, [ 'adguard', 'dnsmasq', 'none' ]);
		if (!source)
			return { error: 'invalid' };
		let url = cfg.adguard_url, user = cfg.adguard_user;

		if (source == 'adguard') {
			let parsed = dn.parse_url(a.url ?? '');
			if (parsed?.error)
				return { error: parsed.error };
			if (!parsed)
				return { error: 'invalid' };
			url = a.url;
			if (substr(url, -1) == '/')
				url = substr(url, 0, -1);
			user = a.user ?? '';
			if (length(user) && (!printable_ok(user, 1, 64) || index(user, ':') >= 0))
				return { error: 'invalid' };
			if (a.password != null && length(a.password)) {
				if (!printable_ok(a.password, 1, 128))
					return { error: 'invalid' };
				fs.mkdir(P.etc, 0700);
				fs.chmod(P.etc, 0700);
				let tmp = P.etc + '/adguard.secret.tmp';
				if (fs.writefile(tmp, a.password) == null)
					return { error: 'unavailable' };
				fs.chmod(tmp, 0600);
				if (!fs.rename(tmp, P.etc + '/adguard.secret')) {
					fs.unlink(tmp);
					return { error: 'unavailable' };
				}
			}
		}

		let c = uci_cursor();
		c.load(CONFIG);
		if (c.get(CONFIG, 'flows') == null)
			c.set(CONFIG, 'flows', 'flows');
		c.set(CONFIG, 'flows', 'dns_source', source);
		if (source == 'adguard') {
			c.set(CONFIG, 'flows', 'adguard_url', url);
			c.set(CONFIG, 'flows', 'adguard_user', user);
		}
		c.commit(CONFIG);
		load_cfg();
		return { ok: true };
	}

	function evaluate_adguard_test(obj) {
		if (type(obj) != 'object' || type(obj.data) != 'array')
			return { ok: false, error: 'not_json', items: 0, newest_age_s: null, client_share: 0 };
		let items = length(obj.data), newest_t = null, non_router = 0, valid = 0;
		for (let it in obj.data) {
			if (type(it) != 'object')
				continue;
			let t = dn.rfc3339(it.time);
			if (t != null && (newest_t == null || t > newest_t))
				newest_t = t;
			let cip = v.ip(it.client);
			if (cip) {
				valid++;
				if (ctx.identity?.by_ip?.(cip) != 'router')
					non_router++;
			}
		}
		let age = (newest_t != null) ? (now() - int(newest_t / 1000)) : null;
		if (age != null && age < 0)
			age = 0;
		let share = valid ? int(non_router * 100 / valid + 0.5) : 0;
		return { ok: true, items, newest_age_s: age, client_share: share };
	}

	function api_test_dns(req) {
		if (cfg.dns_source == 'none')
			return { ok: false, error: 'off', items: 0, newest_age_s: null, client_share: 0 };

		if (cfg.dns_source == 'dnsmasq') {
			let p = fs.popen(P.logread + ' -e dnsmasq -l 400', 'r');
			if (!p)
				return { ok: false, error: 'unavailable', items: 0, newest_age_s: null, client_share: 0 };
			let text = p.read('all') ?? '';
			p.close();
			let items = 0, non_router = 0;
			for (let line in split(text, '\n')) {
				let pos = index(line, 'dnsmasq[');
				if (pos < 0) continue;
				let q = index(substr(line, pos), ']: ');
				if (q < 0) continue;
				q += pos;
				let f = split(substr(line, q + 3), ' ');
				if (length(f) > 3 && ord(f[0], 0) >= 48 && ord(f[0], 0) <= 57 && index(f[1], '/') > 0)
					f = slice(f, 2);
				if (substr(f[0], 0, 6) == 'query[' && f[2] == 'from') {
					let cip = v.ip(f[3]);
					if (cip) {
						items++;
						if (ctx.identity?.by_ip?.(cip) != 'router')
							non_router++;
					}
				}
			}
			let share = items ? int(non_router * 100 / items + 0.5) : 0;
			return { ok: true, items, newest_age_s: items ? 0 : null, client_share: share };
		}

		// AdGuard Home
		let secret = trim(fs.readfile(P.etc + '/adguard.secret', 256) ?? '');
		let rq = dn.adguard_request(cfg.adguard_url, cfg.adguard_user, secret);
		if (rq.error)
			return { ok: false, error: rq.error, items: 0, newest_age_s: null, client_share: 0 };

		if (ctx.dns?.test)
			return evaluate_adguard_test(ctx.dns.test(rq));

		let sock_mod = ctx.socket ?? socket;
		let sock = sock_mod?.connect?.(rq.host, rq.port, null, 50);
		if (!sock)
			return { ok: false, error: 'connect', items: 0, newest_age_s: null, client_share: 0 };

		req.defer();
		sock.send(rq.request);
		let buf = '', fin = false, h = null, tm = null;
		let finish = (res) => {
			if (fin) return;
			fin = true;
			h?.delete();
			tm?.cancel();
			sock.close();
			req.reply(res);
		};
		tm = ctx.uloop.timer(2000, () => finish({ ok: false, error: 'timeout', items: 0, newest_age_s: null, client_share: 0 }));
		h = ctx.uloop.handle(sock, () => {
			let chunk = sock.recv(65536);
			if (chunk == null || chunk == '') {
				let r = dn.http_response(buf);
				if (r.error)
					return finish({ ok: false, error: r.error, items: 0, newest_age_s: null, client_share: 0 });
				if (r.status != 200)
					return finish({ ok: false, error: 'http_' + r.status, items: 0, newest_age_s: null, client_share: 0 });
				let o = null;
				try { o = json(r.body); } catch (e) { o = null; }
				return finish(o ? evaluate_adguard_test(o) : { ok: false, error: 'not_json', items: 0, newest_age_s: null, client_share: 0 });
			}
			buf += chunk;
			if (length(buf) > 2 * 1024 * 1024 + 16384)
				finish({ ok: false, error: 'too_large', items: 0, newest_age_s: null, client_share: 0 });
		}, ctx.uloop.ULOOP_READ);
	}

	function api_set_dnsmasq_log(a) {
		let on = v.bool(a?.on);
		if (on == null)
			return { error: 'invalid' };
		let c = uci_cursor();
		c.load('dhcp');
		let target = null;
		c.foreach('dhcp', 'dnsmasq', (d) => { target ??= d['.name']; });
		if (!target)
			return { error: 'not_found' };
		c.set('dhcp', target, 'logqueries', on ? '1' : '0');
		c.commit('dhcp');
		system([ P.initd_dnsmasq, 'restart' ], 15000);
		return { ok: true };
	}

	load_cfg();
	open_geo();
	refresh_wan_info();
	ctx.sync?.on_pulled?.('geo-db', () => { open_geo(); refresh_wan_info(); });
	ctx.flows_classify = (key) => {
		let fst = fst_map[key];
		return fst ? { host: fst.host_name, app: fst.cls?.app } : null;
	};
	ctx.sampler?.want?.(on_batch);

	let objects = {
		'luci.vantage.flows': {
			status: { call: (req) => { ctx.viewer?.('flows'); return build_status(); }, args: SESSION },
			devices: { call: (req) => { ctx.viewer?.('flows'); return shared('devices', api_devices); }, args: SESSION },
			device: { call: (req) => { ctx.viewer?.('flows'); return shared('device ' + req.args?.mac, () => api_device(req.args?.mac)); }, args: { mac: '', ...SESSION } },
			live: {
				call: (req) => {
					ctx.viewer?.('flows');
					let a = req.args ?? {};
					return shared(sprintf('live %J', [ a.since, a.limit, a.proto, a.mac, a.open_only ]), () => api_live(a));
				},
				args: { since: 0, limit: 0, proto: '', mac: '', open_only: true, ...SESSION }
			},
			lookups: { call: (req) => api_lookups(req.args?.mac), args: { mac: '', ...SESSION } },
			set_dns: {
				call: (req) => api_set_dns(req.args),
				args: { source: '', url: '', user: '', password: '', ...SESSION }
			},
			test_dns: { call: (req) => api_test_dns(req), args: SESSION },
			set_dnsmasq_log: {
				call: (req) => api_set_dnsmasq_log(req.args),
				args: { on: false, ...SESSION }
			}
		}
	};
	if (cfg.tile) {
		objects['vantage.tile.apps'] = {
			status: {
				call: (req) => {
					ctx.viewer?.('flows');
					return shared('tile', () => fl.build_tile(all_devices(now(), mono()), build_status()));
				},
				args: SESSION
			}
		};
	}

	return {
		objects,
		stop: () => {
			if (geo_fh) {
				geoip.close(geo_fh);
				geo_fh = null;
			}
		},
		// exposed for unit tests
		_on_batch: on_batch,
		_dev_st: () => dev_st
	};
}

return { init };
