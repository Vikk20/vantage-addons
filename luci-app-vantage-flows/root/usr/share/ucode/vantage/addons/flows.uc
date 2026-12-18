// luci-app-vantage-flows: pure classification, call detection,
// activity sentence and API shaping logic (spec 01-flows.md).
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';

const STUN_PORTS = { '3478': 1, '3479': 1, '3480': 1, '3481': 1, '5349': 1 };

function parse_port_spec(spec) {
	let sl = index(spec, '/');
	if (sl <= 0)
		return null;
	let proto = substr(spec, 0, sl), rest = substr(spec, sl + 1);
	let dash = index(rest, '-');
	let lo = int(dash >= 0 ? substr(rest, 0, dash) : rest);
	let hi = int(dash >= 0 ? substr(rest, dash + 1) : rest);
	if (lo < 1 || hi < lo || hi > 65535)
		return null;
	return { proto, lo, hi };
}

export function build_catalogue(obj) {
	let cat = {
		by_id: {},
		dom: {},
		media: {},
		owner_unique: {},
		owner_cands: {},
		ports: { tcp: [], udp: [] }
	};
	for (let a in obj?.apps ?? []) {
		if (type(a) != 'object' || !a.id)
			continue;
		let entry = {
			id: a.id,
			name: a.name ?? a.id,
			cat: a.cat ?? 'web',
			dom: a.dom ?? [],
			media: a.media ?? [],
			owners: a.owners ?? [],
			owner_unique: !!a.owner_unique,
			ports: a.ports ?? [],
			call: !!a.call
		};
		cat.by_id[entry.id] = entry;
		for (let d in entry.dom)
			cat.dom[lc(d)] = entry;
		for (let m in entry.media)
			cat.media[lc(m)] = entry;
		for (let o in entry.owners) {
			if (entry.owner_unique)
				cat.owner_unique[o] = entry;
			push(cat.owner_cands[o] ??= [], entry.id);
		}
		for (let ps in entry.ports) {
			let p = parse_port_spec(ps);
			if (p && cat.ports[p.proto])
				push(cat.ports[p.proto], [ p.lo, p.hi, entry ]);
		}
	}
	return cat;
}

export function load_catalogue(path) {
	let raw = fs.readfile(path, 512 * 1024);
	if (!raw)
		return build_catalogue({ apps: [] });
	let obj = null;
	try { obj = json(raw); } catch (e) { obj = null; }
	return build_catalogue(obj);
}

// Longest label-boundary suffix match against a suffix->app map
export function match_domain(map, host) {
	if (type(host) != 'string' || !length(host))
		return null;
	let h = lc(host);
	if (substr(h, -1) == '.')
		h = substr(h, 0, -1);
	let hit = map[h];
	if (hit)
		return hit;
	// split, not a start offset to index: the router's ucode ignores a
	// third argument to index(), which made this loop never end
	let labels = split(h, '.');
	for (let i = 1; i < length(labels); i++) {
		hit = map[join('.', slice(labels, i))];
		if (hit)
			return hit;
	}
	return null;
}

export function match_port(cat, proto, rport) {
	if (!rport || !cat.ports[proto])
		return null;
	for (let r in cat.ports[proto])
		if (rport >= r[0] && rport <= r[1])
			return r[2];
	return null;
}

export function is_stun_port(rport) {
	if (rport == null)
		return false;
	return !!STUN_PORTS['' + rport] || (rport >= 19302 && rport <= 19309);
}

function is_tailscale_cgnat(ip) {
	if (type(ip) != 'string' || index(ip, ':') >= 0)
		return false;
	let a = iptoarr(ip);
	return a && length(a) == 4 && a[0] == 100 && a[1] >= 64 && a[1] <= 127;
}

// Classify a flow per spec 01-flows section 6.3
export function classify_flow(cat, host_info, geo, proto, rport, egress, rip) {
	let matched = null, conf = null, media = false, cand = null;

	if (host_info?.name) {
		matched = match_domain(cat.dom, host_info.name);
		if (match_domain(cat.media, host_info.name))
			media = true;
		for (let cn in host_info.chain ?? []) {
			if (!matched)
				matched = match_domain(cat.dom, cn);
			if (!media && match_domain(cat.media, cn))
				media = true;
		}
		if (matched)
			conf = 'name';
	}

	if (!matched && geo?.owner) {
		let u = cat.owner_unique[geo.owner];
		if (u) {
			matched = u;
			conf = 'owner';
		}
		else if (cat.owner_cands[geo.owner]) {
			let cands = cat.owner_cands[geo.owner];
			let own_app = cat.by_id[geo.owner];
			return {
				app: geo.owner,
				app_name: own_app?.name ?? geo.owner_name ?? geo.owner,
				cat: own_app?.cat ?? 'web',
				conf: 'owner',
				media: false,
				call: false,
				cand: cands
			};
		}
	}

	if (!matched && egress == 'tailscale0') {
		let ts = cat.by_id.tailscale;
		if (ts) {
			matched = ts;
			conf = is_tailscale_cgnat(rip) ? 'owner' : 'port';
		}
	}

	if (!matched) {
		let p = match_port(cat, proto, rport);
		if (p) {
			matched = p;
			conf = 'port';
		}
	}

	if (!matched)
		return { app: null, app_name: null, cat: null, conf: null, media, call: false, cand: null };

	return {
		app: matched.id,
		app_name: matched.name,
		cat: matched.cat,
		conf,
		media,
		call: matched.call,
		cand
	};
}

// Deterministic 12-hex opaque flow key id
export function flow_id(key) {
	let h1 = 0x811c9dc5, h2 = 0x9e3779b1;
	for (let i = 0; i < length(key); i++) {
		let c = ord(key, i);
		h1 = ((h1 ^ c) * 0x01000193) & 0xffffffff;
		h2 = ((h2 + c + (h2 << 6) + (h2 >> 2)) ^ (c << (i & 7))) & 0xffffffff;
	}
	return sprintf('%08x%04x', h1, h2 & 0xffff);
}

const CONF_ORDER = { name: 4, owner: 3, port: 2, shape: 1 };

export function lower_conf(a, b) {
	if (!a) return b;
	if (!b) return a;
	return ((CONF_ORDER[a] ?? 0) <= (CONF_ORDER[b] ?? 0)) ? a : b;
}

export function leg_path(app_obj, geo) {
	if (app_obj && geo?.owner && index(app_obj.owners, geo.owner) >= 0)
		return 'relay';
	if (!app_obj && ((geo?.flags ?? 0) & (1 | 4)))
		return 'relay';
	if ((geo?.flags ?? 0) & 2)
		return 'direct';
	return 'server';
}

// Section 8.1: call leg criteria over the last 10 s
export function eval_call_leg(f, fst, mono_now, cat) {
	let cls = fst.cls;
	let app_obj = cls?.app ? cat.by_id[cls.app] : null;
	let is_udp = (f.proto == 'udp');
	let is_tls_call = (f.proto == 'tcp' && f.rport == 443 && app_obj?.call && cls.conf == 'name');
	if (!is_udp && !is_tls_call)
		return false;

	if (mono_now - f.first < 8000)
		return false;

	let sent = int(f.rs ?? 0), recv = int(f.rr ?? 0);
	if (sent < 12000 || recv < 12000)
		return false;

	let hi = (sent > recv) ? sent : recv, lo = (sent < recv) ? sent : recv;
	if (hi > 10000000 || (lo * 1.0 / hi) < 0.04)
		return false;

	let hist = fst.samples ?? [];
	let n = length(hist);
	if (n < 4)
		return false;
	let start = (n > 5) ? n - 5 : 0;
	let moving = 0;
	for (let i = start; i < n; i++) {
		let s = hist[i];
		if ((s.d_sent > 0 || s.d_ps > 0) && (s.d_recv > 0 || s.d_pr > 0))
			moving++;
	}
	if (moving < 4)
		return false;

	// Average packet size over recent 10 s window (fallback to flow totals)
	let bs = 0, br = 0, ps = 0, pr = 0;
	let win_cut = mono_now - 12000;
	for (let i = 0; i < n; i++) {
		let s = hist[i];
		if (s.t_ms >= win_cut) {
			bs += s.d_sent; br += s.d_recv;
			ps += s.d_ps; pr += s.d_pr;
		}
	}
	if (ps <= 0 || pr <= 0) {
		bs = f.o?.[0] ?? 0; br = f.o?.[1] ?? 0;
		ps = f.o?.[2] ?? 0; pr = f.o?.[3] ?? 0;
	}
	if (ps <= 0 || pr <= 0)
		return false;
	let avgs = bs * 1.0 / ps, avgr = br * 1.0 / pr;
	if (avgs < 60 || avgs > 1300 || avgr < 60 || avgr > 1300)
		return false;

	let geo = fst.geo;
	let has_call_app = !!(app_obj?.call);
	let has_stun = is_udp && is_stun_port(f.rport);
	let has_access = !!((geo?.flags ?? 0) & 2);
	if (!has_call_app && !has_stun && !has_access)
		return false;

	return true;
}

// Section 8.2: steady game flow
export function eval_game_flow(f, fst, mono_now, cat) {
	if (f.proto != 'udp')
		return false;
	let app_obj = fst.cls?.app ? cat.by_id[fst.cls.app] : null;
	if (!app_obj || app_obj.cat != 'game')
		return false;
	let sent = f.rs ?? 0, recv = f.rr ?? 0;
	if (sent < 8000 || sent > 800000 || recv < 8000 || recv > 800000) {
		fst.game_since = null;
		return false;
	}
	// Check packet rate >= 10/s both ways in recent sample(s)
	let hist = fst.samples ?? [], bs_t = 0, ps = 0, pr = 0;
	let cut = mono_now - 10000;
	for (let s in hist) {
		if (s.t_ms >= cut && s.dt_ms > 0) {
			bs_t += s.dt_ms;
			ps += s.d_ps;
			pr += s.d_pr;
		}
	}
	if (bs_t <= 0 || (ps * 1000.0 / bs_t) < 10 || (pr * 1000.0 / bs_t) < 10) {
		fst.game_since = null;
		return false;
	}
	fst.game_since ??= mono_now;
	return (mono_now - fst.game_since) >= 20000;
}

// Section 8.4: peer-to-peer shape
export function eval_p2p(dst, dev_flows, now_s, total_bps, cat) {
	for (let x in dev_flows)
		if (x.fst.cls?.app == 'bittorrent')
			return true;
	let cnt = 0;
	let cut = now_s - 60;
	for (let ip, at in dst.p2p_remotes ?? {}) {
		if (at >= cut)
			cnt++;
		else
			delete dst.p2p_remotes[ip];
	}
	return cnt > 30 && total_bps >= 1000000;
}

// Section 7: activity sentence
export function compute_activity(dst, dev_flows, active_call, now_s, mono_now, cat) {
	// 1. Call
	if (active_call) {
		let cconf = active_call.conf ?? (active_call.app ? 'name' : 'shape');
		return {
			kind: 'call',
			app: active_call.app,
			app_name: active_call.app ? (cat.by_id[active_call.app]?.name ?? active_call.app) : null,
			video: !!active_call.video,
			conf: cconf
		};
	}

	// Aggregate open flows by app
	let by_app = {}, total_up = 0, total_down = 0;
	for (let x in dev_flows) {
		let f = x.f, fst = x.fst, cls = fst.cls;
		let up = f.rs ?? 0, down = f.rr ?? 0;
		total_up += up;
		total_down += down;
		if (!cls?.app)
			continue;
		let a = by_app[cls.app];
		if (!a) {
			a = by_app[cls.app] = {
				id: cls.app,
				name: cls.app_name,
				cat: cls.cat,
				up: 0,
				down: 0,
				conf: cls.conf,
				has_media: false,
				open_ms: 0,
				recent_bytes: 0,
				steady_game: false
			};
		}
		a.up += up;
		a.down += down;
		a.conf = lower_conf(a.conf, cls.conf);
		if (cls.media)
			a.has_media = true;
		let age = mono_now - f.first;
		if (age > a.open_ms)
			a.open_ms = age;
		a.recent_bytes += (fst.recent_bytes ?? 0);
		if (fst.steady_game)
			a.steady_game = true;
	}

	let apps = sort(values(by_app), (a, b) => (b.up + b.down) - (a.up + a.down) || b.recent_bytes - a.recent_bytes);

	// 2. Stream: video app >= 1 Mbit/s received for >= 20 s, with open media flow if app defines media suffixes
	let stream_cand = null;
	for (let a in apps) {
		if (a.cat != 'video' || a.down < 1000000)
			continue;
		let app_def = cat.by_id[a.id];
		if (app_def && length(app_def.media) && !a.has_media)
			continue;
		stream_cand = a.id;
		if (dst.stream_app != a.id) {
			dst.stream_app = a.id;
			dst.stream_since = mono_now;
		}
		if (mono_now - (dst.stream_since ?? mono_now) >= 20000)
			return { kind: 'stream', app: a.id, app_name: a.name, conf: a.conf };
		break;
	}
	if (!stream_cand) {
		dst.stream_app = null;
		dst.stream_since = null;
	}

	// 3. Download: >= 8 Mbit/s received for >= 10 s, top app in store, game, cloud, p2p
	let top = apps[0];
	if (top && top.down >= 8000000 && index([ 'store', 'game', 'cloud', 'p2p' ], top.cat) >= 0) {
		if (dst.dl_app != top.id) {
			dst.dl_app = top.id;
			dst.dl_since = mono_now;
		}
		if (mono_now - (dst.dl_since ?? mono_now) >= 10000)
			return { kind: 'download', app: top.id, app_name: top.name, conf: top.conf };
	}
	else {
		dst.dl_app = null;
		dst.dl_since = null;
	}

	// 4. Upload: >= 4 Mbit/s sent for >= 10 s, top app in cloud, work, p2p
	if (top && top.up >= 4000000 && index([ 'cloud', 'work', 'p2p' ], top.cat) >= 0) {
		if (dst.ul_app != top.id) {
			dst.ul_app = top.id;
			dst.ul_since = mono_now;
		}
		if (mono_now - (dst.ul_since ?? mono_now) >= 10000)
			return { kind: 'upload', app: top.id, app_name: top.name, conf: top.conf };
	}
	else {
		dst.ul_app = null;
		dst.ul_since = null;
	}

	// 5. Game: game app with steady UDP flow
	for (let a in apps) {
		if (a.cat == 'game' && a.steady_game)
			return { kind: 'game', app: a.id, app_name: a.name, conf: a.conf };
	}

	// 6. Music: music app >= 64 kbit/s received
	for (let a in apps) {
		if (a.cat == 'music' && a.down >= 64000)
			return { kind: 'music', app: a.id, app_name: a.name, conf: a.conf };
	}

	// 7. P2P shape
	if (eval_p2p(dst, dev_flows, now_s, total_up + total_down, cat))
		return { kind: 'p2p', app: 'bittorrent', app_name: 'BitTorrent', conf: 'shape' };

	// Track quiet duration
	if (total_up < 8000 && total_down < 8000) {
		dst.quiet_since ??= mono_now;
	}
	else {
		dst.quiet_since = null;
	}

	// 8. Browse: any app with traffic in the last 60 s
	let best_recent = null;
	for (let aid, rec in dst.recent_apps ?? {}) {
		if (now_s - rec.last > 60) {
			delete dst.recent_apps[aid];
			continue;
		}
		if (!best_recent || rec.bytes > best_recent.bytes)
			best_recent = { id: aid, name: rec.name, bytes: rec.bytes, conf: rec.conf };
	}
	if (best_recent && !(total_up < 8000 && total_down < 8000 && (mono_now - (dst.quiet_since ?? mono_now)) >= 60000))
		return { kind: 'browse', app: best_recent.id, app_name: best_recent.name, conf: best_recent.conf };

	// 9. Quiet
	if (total_up < 8000 && total_down < 8000)
		return { kind: 'quiet', conf: 'name' };

	return { kind: 'browse', app: null, app_name: null, conf: 'shape' };
}

export function english_sentence(act) {
	if (!act)
		return 'Quiet right now';
	let app = act.app_name ?? act.app;
	let k = act.kind;
	if (k == 'call') {
		if (!app)
			return 'On a call (app not recognised)';
		return act.video ? sprintf('On a %s video call', app) : sprintf('On a %s call', app);
	}
	if (k == 'stream' && app)
		return 'Watching ' + app;
	if (k == 'download' && app)
		return 'Downloading from ' + app;
	if (k == 'upload' && app)
		return 'Uploading to ' + app;
	if (k == 'game' && app)
		return 'Playing ' + app;
	if (k == 'music' && app)
		return 'Listening to ' + app;
	if (k == 'p2p')
		return 'Sharing files peer to peer';
	if (k == 'browse')
		return app ? ('Using ' + app) : 'Active right now';
	return 'Quiet right now';
}

export function build_tile(devices_list, status_obj) {
	let active = 0, calls = 0, total_bps = 0, rows = [];
	for (let d in devices_list) {
		if ((d.up + d.down) >= 8000 || d.flows > 0)
			active++;
		if (d.call && !d.call.ended)
			calls++;
		total_bps += (d.up ?? 0) + (d.down ?? 0);
		if (length(rows) < 3 && (d.flows > 0 || (d.up + d.down) >= 8000 || (d.call && !d.call.ended)))
			push(rows, [ d.name, english_sentence(d.activity) ]);
	}
	let warn = !status_obj?.acct || status_obj?.offload == 'hw' || status_obj?.dns?.state == 'error';
	return {
		v: 1,
		title: 'Using now',
		icon: 'pulse',
		every: 10,
		page: 'admin/insights/connections',
		state: warn ? 'warn' : 'ok',
		note: active == 1 ? '1 device active' : sprintf('%d devices active', active),
		items: [
			{ label: 'Calls', value: calls },
			{ label: 'Internet now', value: total_bps, unit: 'bit/s' },
			{ label: 'Devices', rows, total: length(devices_list) }
		]
	};
}

export function mono_to_unix(t_ms, mono_now, now_s) {
	if (t_ms == null)
		return now_s;
	let diff = mono_now - t_ms;
	if (diff < 0)
		diff = 0;
	return now_s - int(diff / 1000);
}

export function format_flow(f, fst, dev_name, now_s, mono_now, is_open) {
	let cls = fst.cls ?? {};
	let geo = fst.geo ?? {};
	let out = {
		k: (fst.k ??= flow_id(f.key)),
		mac: f.mac,
		name: dev_name,
		proto: f.proto,
		dir: f.dir,
		rip: f.remote,
		rport: f.rport,
		lport: f.lport,
		host: fst.host_name ?? null,
		app: cls.app ?? null,
		app_name: cls.app_name ?? null,
		conf: cls.conf ?? null,
		owner: geo.owner ?? null,
		owner_name: geo.owner_name ?? null,
		owner_flags: geo.flags ?? 0,
		asn: geo.asn ?? null,
		asn_name: geo.asn_name ?? null,
		cc: geo.cc ?? null,
		egress: f.egress ?? null,
		state: f.state ?? null,
		first: mono_to_unix(f.first, mono_now, now_s),
		last: mono_to_unix(f.last, mono_now, now_s),
		open: !!is_open,
		sent: is_open ? int(f.rs ?? 0) : 0,
		recv: is_open ? int(f.rr ?? 0) : 0,
		sent_total: f.o?.[0] ?? 0,
		recv_total: f.o?.[1] ?? 0,
		pk_sent: f.o?.[2] ?? 0,
		pk_recv: f.o?.[3] ?? 0
	};
	return out;
}
