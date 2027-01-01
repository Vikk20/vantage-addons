// luci-app-vantage-wifi: core state, sampling, channel map, walk test & RPC
// handlers, hosted inside vantage-netd via mod/wifi.uc.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as v from 'vantage.addons.validate';
import * as ring from 'vantage.addons.ring';
import * as budget from 'vantage.addons.budget';
import * as nl from 'vantage.addons.wifi.nl';
import * as aps_ad from 'vantage.addons.wifi.aps';
import * as walk from 'vantage.addons.wifi.walk';
import * as apscan from 'vantage.addons.wifi.apscan';

export const PATHS = {
	run: '/var/run/vantage-wifi',
	rooms: '/var/run/vantage-wifi/rooms.json',
	net: '/sys/class/net'
};

const STA_HIST_MAX = 128;
const BANDS = [ '2g', '5g', '6g' ];
const BAND_ORDER = { '2g': 0, '5g': 1, '6g': 2 };
const SESSION = { ubus_rpc_session: '' };
const MAX_RADIOS = 64;
const MAX_STATIONS = 512;
const SCAN_RATE_S = 60;
const MAX_NEIGHBOURS = 128;
const NEIGHBOUR_KEEP_S = 86400;
const WIN_S = 60;
const LIVE_S = 60;

// Standard 2.4 GHz (ch 1, 6, 11) and 5 GHz non-DFS 80 MHz channel blocks
const BEST_2G = [ 1, 6, 11 ];
const BLOCKS_5G_NODFS = [ [ 36, 48 ], [ 149, 161 ] ];

function load_cfg(ctx) {
	let c = ctx.config ? (ctx.config('wifi') ?? {}) : {};
	return {
		enabled: c.enabled != '0',
		idle_every: v.int_in(c.idle_every ?? '60', 10, 3600) ?? 60,
		view_every: v.int_in(c.view_every ?? '10', 3, 600) ?? 10,
		weak_dbm: v.int_in(c.weak_dbm ?? '-72', -100, -30) ?? -72,
		retries_warn: v.int_in(c.retries_warn ?? '15', 1, 90) ?? 15,
		walk_n_local: v.int_in(c.walk_n_local ?? '10', 3, 30) ?? 10,
		walk_n_ap: v.int_in(c.walk_n_ap ?? '6', 3, 30) ?? 6,
		walk_excellent: v.int_in(c.walk_excellent ?? '-55', -90, -20) ?? -55,
		walk_good: v.int_in(c.walk_good ?? '-67', -95, -25) ?? -67,
		walk_fair: v.int_in(c.walk_fair ?? '-75', -100, -30) ?? -75,
		use_aps: c.use_aps != '0'
	};
}

function band_median(sigs) {
	if (!length(sigs))
		return null;
	let s = sort(slice(sigs), (a, b) => a - b);
	let n = length(s), m = int(n / 2);
	return (n % 2 == 1) ? s[m] : (s[m - 1] + s[m]) / 2.0;
}

function verdict_of(dbm, cfg) {
	return walk.verdict(dbm, cfg);
}

function fold_hour(b, s) {
	b ??= { n: 0, sig_sum: 0, sig_n: 0, rate_sum: 0, rate_n: 0, ret_sum: 0, ret_n: 0 };
	b.n++;
	if (s.signal != null) { b.sig_sum += s.signal; b.sig_n++; }
	if (s.tx_rate != null) { b.rate_sum += s.tx_rate; b.rate_n++; }
	if (s.retries_pct != null) { b.ret_sum += s.retries_pct; b.ret_n++; }
	return b;
}

function fold_day(b, s) {
	b ??= { n: 0, sig_sum: 0, sig_n: 0 };
	b.n++;
	if (s.signal != null) { b.sig_sum += s.signal; b.sig_n++; }
	return b;
}

function overlap(a_from, a_to, b_from, b_to) {
	if (a_from == null || a_to == null || b_from == null || b_to == null)
		return false;
	return a_from <= b_to && b_from <= a_to;
}

// Pure channel hint engine
export function compute_hints(band, channels, own, neighbours) {
	let hints = [];
	let enabled_ch = {};
	for (let ch in channels)
		if (ch.enabled)
			enabled_ch[ch.ch] = ch;

	// Co-channel own radios (exact same primary channel)
	let by_pri = {};
	for (let o in own) {
		if (o.primary != null)
			push(by_pri[o.primary] ??= [], o.host);
	}
	for (let ch_str, hosts in by_pri) {
		if (length(hosts) >= 2) {
			let uniq = [], seen = {};
			for (let h in hosts) if (!seen[h]) { seen[h] = true; push(uniq, h); }
			if (length(uniq) >= 2)
				push(hints, { kind: 'cochannel', args: { ch: int(ch_str), hosts: uniq } });
		}
	}

	// Overlapping own radios with different primary channels
	for (let i = 0; i < length(own); i++) {
		for (let j = i + 1; j < length(own); j++) {
			let a = own[i], b = own[j];
			if (a.primary == b.primary)
				continue;
			if (overlap(a.from, a.to, b.from, b.to)) {
				let from = (a.from < b.from) ? a.from : b.from;
				let to = (a.to > b.to) ? a.to : b.to;
				push(hints, { kind: 'overlap', args: { band, from, to, hosts: [ a.host, b.host ] } });
			}
		}
	}

	// a channel our other radios do not use: moving there would only crowd it
	let free = (me, from, to) => {
		for (let o in own)
			if (o != me && overlap(o.from ?? o.primary, o.to ?? o.primary, from, to))
				return false;
		return true;
	};

	// Crowded channel hints
	if (band == '2g' && length(own) > 0) {
		let counts = {};
		for (let c in BEST_2G)
			counts[c] = 0;
		for (let nb in neighbours) {
			for (let c in BEST_2G) {
				if (overlap(nb.from ?? nb.ch, nb.to ?? nb.ch, c - 2, c + 2))
					counts[c]++;
			}
		}
		for (let o in own) {
			let cur_cnt = 0;
			for (let nb in neighbours)
				if (overlap(nb.from ?? nb.ch, nb.to ?? nb.ch, o.from ?? o.primary, o.to ?? o.primary))
					cur_cnt++;
			let min_cnt = null, better = [];
			for (let c in BEST_2G) {
				if ((!enabled_ch[c] && length(channels) > 0) || !free(o, c - 2, c + 2))
					continue;
				if (min_cnt == null || counts[c] < min_cnt)
					min_cnt = counts[c];
			}
			if (min_cnt != null && cur_cnt >= 2 && min_cnt < cur_cnt) {
				for (let c in BEST_2G)
					if ((enabled_ch[c] || !length(channels)) && counts[c] == min_cnt && c != o.primary && free(o, c - 2, c + 2))
						push(better, c);
				if (length(better))
					push(hints, { kind: 'crowded', args: { ch: o.primary, count: cur_cnt, better } });
			}
		}
	}
	else if (band == '5g' && length(own) > 0) {
		let blocks = [];
		for (let blk in BLOCKS_5G_NODFS) {
			if (length(channels) && (!enabled_ch[blk[0]] || enabled_ch[blk[0]].dfs))
				continue;
			let cnt = 0;
			for (let nb in neighbours)
				if (overlap(nb.from ?? nb.ch, nb.to ?? nb.ch, blk[0], blk[1]))
					cnt++;
			push(blocks, { ch: blk[0], from: blk[0], to: blk[1], cnt });
		}
		if (length(blocks) >= 2) {
			for (let o in own) {
				let best = null;
				for (let b in blocks)
					if (free(o, b.from, b.to) && (!best || b.cnt < best.cnt))
						best = b;
				if (!best)
					continue;
				let cur_cnt = 0;
				for (let nb in neighbours)
					if (overlap(nb.from ?? nb.ch, nb.to ?? nb.ch, o.from ?? o.primary, o.to ?? o.primary))
						cur_cnt++;
				if (cur_cnt >= 2 && best.cnt < cur_cnt && !overlap(o.from ?? o.primary, o.to ?? o.primary, best.from, best.to))
					push(hints, { kind: 'crowded', args: { ch: o.primary, count: cur_cnt, better: [ best.ch ] } });
			}
		}
	}

	return hints;
}

export function create(ctx, deps) {
	const P = deps?.paths ?? PATHS;
	const nl80211 = deps?.nl80211;
	const now = ctx.now ?? (() => time());
	const cfg = load_cfg(ctx);

	let st = {
		at: 0,
		nl_ok: !!nl80211,
		survey_ok: false,
		aps_state: 'none',
		wireless: {},
		ifaces: [],
		wiphy: {},
		local_radios: [],
		local_stations: [],
		ap_radios: [],
		ap_stations: [],
		ap_byte_state: {},
		ap_ids: {},        // neighbour ids of our own access points
		// per-station rolling snapshots & history rings
		sta_win: {},       // mac -> [ { t, tx_packets, tx_retries, tx_failed, tx_duration, rx_duration, rx_bytes, tx_bytes } ]
		sta_hist: {},      // mac -> { live: [[t, sig]], hour: ring(60,60), day: ring(300,288), last: station }
		survey_prev: {},   // ifname -> prev survey
		iface_stats: {},   // ifname -> { t, rx, tx }
		radio_hist: {},    // radio_id -> ring(60, 60)
		// scan cache
		neighbours: { '2g': [], '5g': [], '6g': [] },
		heard: { '2g': {}, '5g': {}, '6g': {} },   // id -> neighbour, seen_at
		scan_at: { '2g': null, '5g': null, '6g': null },
		scan_req_at: {},   // radio_id -> unix s
		// rooms + walk
		rooms: walk.load_rooms(P.rooms),
		walk: walk.create_walk(),
		// sampling jobs
		sample_job: budget.job('wifi_sample', cfg.idle_every * 1000, cfg.view_every * 1000),
		sample_timer: null,
		scan_timer: null,
		wiphy_timer: null,
		walk_timer: null,
		scan_run: null,          // all-AP scan of the room test
		scan_room: null,
		scan_step: null,
		scan_id: now() % 100000000,
		aps_timer: null,
		last_aps_at: 0
	};

	// Merge restored wifi-rooms blob if local store is empty or older
	function restore_rooms(raw) {
		let norm = walk.normalize_store(raw);
		if (!norm)
			return;
		if (!length(st.rooms.rooms) || norm.seq > st.rooms.seq) {
			st.rooms = norm;
			walk.save_rooms(P.run, P.rooms, st.rooms);
		}
	}

	let init_inbox = ctx.sync?.inbox ? ctx.sync.inbox('wifi-rooms') : null;
	if (init_inbox)
		restore_rooms(init_inbox);

	function persist_rooms() {
		walk.save_rooms(P.run, P.rooms, st.rooms);
		if (ctx.sync?.outbox) {
			ctx.sync.outbox('wifi-rooms', st.rooms);
			ctx.sync.push_now?.('wifi-rooms');
		}
	}

	ctx.sync?.on_pulled?.('wifi-rooms', () => {
		let raw = ctx.sync.inbox('wifi-rooms');
		if (raw)
			restore_rooms(raw);
	});

	function read_sys_stat(ifname, field) {
		return nl.parse_counter_file(fs.readfile(P.net + '/' + ifname + '/statistics/' + field, 64));
	}

	function nl_req(cmd, flags, msg) {
		if (!nl80211)
			return null;
		try {
			return nl80211.request(cmd, flags, msg);
		}
		catch (e) {
			return null;
		}
	}

	function refresh_wiphy_and_ifaces() {
		st.wireless = nl.reduce_wireless(ctx.ubus?.call?.('network.wireless', 'status'));
		if (!nl80211) {
			st.nl_ok = false;
			return;
		}
		let C = nl80211.const ?? {};
		let if_res = nl_req(C.NL80211_CMD_GET_INTERFACE, C.NLM_F_DUMP ?? 0x300, null);
		if (if_res != null) {
			st.nl_ok = true;
			st.ifaces = nl.parse_interfaces(if_res, C);
		}
		let w_res = nl_req(C.NL80211_CMD_GET_WIPHY, C.NLM_F_DUMP ?? 0x300, { split_wiphy_dump: true });
		if (w_res != null)
			st.wiphy = nl.parse_wiphy(w_res);
	}

	// a radio came up (5 GHz waits for radar first), a channel or a name changed
	function ifaces_moved() {
		let C = nl80211?.const ?? {};
		let res = nl_req(C.NL80211_CMD_GET_INTERFACE, C.NLM_F_DUMP ?? 0x300, null);
		if (res == null)
			return false;
		let sig = (l) => join('\n', sort(map(l, (i) => i.ifname + '|' + i.freq + '|' + i.ssid)));
		return sig(nl.parse_interfaces(res, C)) != sig(st.ifaces);
	}

	function build_local_map() {
		// Map ifname -> { radio_name, cfg_radio, cfg_iface }
		let by_if = {};
		for (let rname, r in st.wireless) {
			for (let iface in r.ifaces) {
				if (iface.ifname && (iface.mode == null || iface.mode == 'ap'))
					by_if[iface.ifname] = { radio_name: rname, radio: r, iface };
			}
		}
		return by_if;
	}

	function update_station_history(sta, t) {
		let h = st.sta_hist[sta.mac];
		if (!h) {
			// phones change their random address: forget the longest gone
			let macs = keys(st.sta_hist);
			if (length(macs) >= STA_HIST_MAX) {
				let old = null;
				for (let m in macs)
					if (old == null || st.sta_hist[m].seen < st.sta_hist[old].seen)
						old = m;
				delete st.sta_hist[old];
			}
			h = st.sta_hist[sta.mac] = {
				live: [],
				hour: ring.create(60, 60),
				day: ring.create(300, 288),
				last: sta
			};
		}
		h.last = sta;
		h.seen = t;
		h.read_at = t - (sta.age ?? 0);
		if (sta.signal_avg != null || sta.signal != null) {
			let sig = sta.signal_avg ?? sta.signal;
			push(h.live, [ t, sig ]);
			while (length(h.live) > 0 && t - h.live[0][0] > LIVE_S)
				shift(h.live);
			ring.add(h.hour, t, { signal: sig, tx_rate: sta.tx_rate, retries_pct: sta.retries_pct }, fold_hour);
			ring.add(h.day, t, { signal: sig }, fold_day);
		}
	}

	function enrich_identity(mac) {
		let d = ctx.identity?.device ? ctx.identity.device(mac) : null;
		if (d)
			return { name: d.name, src: d.src, vendor: d.vendor, icon: d.icon };
		let nm = ctx.identity?.name ? ctx.identity.name(mac) : null;
		if (nm)
			return { name: nm[0], src: nm[1] };
		return { name: 'Device ' + substr(mac, 12), src: 'vendor' };
	}

	// devices that left (phones change their address): their window after it
	// has passed, their history after the day it covers
	function forget_gone(t) {
		for (let mac in keys(st.sta_win)) {
			let win = st.sta_win[mac];
			if (!length(win) || t - win[length(win) - 1].t > max(WIN_S, 2 * cfg.idle_every))
				delete st.sta_win[mac];
		}
		for (let mac in keys(st.sta_hist))
			if (t - st.sta_hist[mac].seen > 86400)
				delete st.sta_hist[mac];
	}

	function sample_local() {
		let t = now();
		st.at = t;
		forget_gone(t);
		if (!length(st.ifaces) || ifaces_moved())
			refresh_wiphy_and_ifaces();
		if (!nl80211) {
			st.local_radios = [];
			st.local_stations = [];
			return;
		}
		let C = nl80211.const ?? {};
		let if_map = build_local_map();
		let radio_groups = {}, radio_order = [];
		let local_stas = [];

		for (let iface in st.ifaces) {
			let meta = if_map[iface.ifname];
			let rname = meta?.radio_name ?? ('phy' + (iface.wiphy ?? 0));
			let rkey = 'router:' + rname;
			let rg = radio_groups[rkey];
			if (!rg) {
				let band = iface.band ?? meta?.radio?.band ?? '5g';
				let width = iface.width ?? nl.width_from_htmode(meta?.radio?.htmode) ?? 20;
				let span = nl.chan_span(iface.channel, iface.center_freq1, width, band);
				rg = radio_groups[rkey] = {
					id: rkey,
					host: 'router',
					band,
					ssids: [],
					channel: iface.channel,
					freq: iface.freq,
					from: span.from,
					to: span.to,
					width,
					txpower: iface.txpower ?? meta?.radio?.txpower ?? null,
					noise: null,
					busy_pct: null,
					tx_pct: null,
					clients: 0,
					signal_median: null,
					weak: 0,
					retries_over: 0,
					rate: null,
					source: 'local',
					wiphy: iface.wiphy,
					_ifaces: [],
					_sigs: []
				};
				push(radio_order, rkey);
			}
			push(rg._ifaces, iface.ifname);
			let ssid = iface.ssid ?? meta?.iface?.ssid;
			if (ssid && index(rg.ssids, ssid) < 0)
				push(rg.ssids, ssid);

			// Interface rx/tx bytes
			let rx_b = read_sys_stat(iface.ifname, 'rx_bytes');
			let tx_b = read_sys_stat(iface.ifname, 'tx_bytes');
			let prev_if = st.iface_stats[iface.ifname];
			st.iface_stats[iface.ifname] = { t, rx: rx_b, tx: tx_b };
			if (prev_if && t > prev_if.t) {
				let dt = t - prev_if.t;
				let r_rx = (rx_b != null && prev_if.rx != null && rx_b >= prev_if.rx) ? int((rx_b - prev_if.rx) * 8 / dt) : null;
				let r_tx = (tx_b != null && prev_if.tx != null && tx_b >= prev_if.tx) ? int((tx_b - prev_if.tx) * 8 / dt) : null;
				if (r_rx != null || r_tx != null) {
					rg.rate ??= { rx: 0, tx: 0 };
					if (r_rx != null) rg.rate.rx += r_rx;
					if (r_tx != null) rg.rate.tx += r_tx;
				}
			}

			// Survey per interface (take first valid per radio)
			let sv_res = nl_req(C.NL80211_CMD_GET_SURVEY, C.NLM_F_DUMP ?? 0x300, { dev: iface.ifname });
			let sv = nl.parse_survey(sv_res);
			if (sv) {
				st.survey_ok = true;
				if (sv.noise != null && rg.noise == null)
					rg.noise = sv.noise;
				let prev_sv = st.survey_prev[iface.ifname];
				st.survey_prev[iface.ifname] = sv;
				if (prev_sv && rg.busy_pct == null) {
					let d = nl.survey_deltas(prev_sv, sv);
					rg.busy_pct = d.busy_pct;
					rg.tx_pct = d.tx_pct;
				}
			}

			// Stations dump per AP interface
			let sta_res = nl_req(C.NL80211_CMD_GET_STATION, C.NLM_F_DUMP ?? 0x300, { dev: iface.ifname });
			let parsed = nl.parse_stations(sta_res);
			for (let s in parsed) {
				let snap = {
					t,
					rx_bytes: s.rx_bytes, tx_bytes: s.tx_bytes,
					tx_packets: s.tx_packets, tx_retries: s.tx_retries, tx_failed: s.tx_failed,
					tx_duration: s.tx_duration, rx_duration: s.rx_duration
				};
				let win = (st.sta_win[s.mac] ??= []);
				// Reset window if tx_packets went backwards (station rejoined / counter reset)
				if (length(win) > 0 && s.tx_packets != null && win[length(win) - 1].tx_packets != null &&
				    s.tx_packets < win[length(win) - 1].tx_packets) {
					win = st.sta_win[s.mac] = [];
				}
				let prev_s = length(win) ? win[length(win) - 1] : null;
				let win_base = length(win) ? win[0] : null;
				push(win, snap);
				while (length(win) > 1 && t - win[0].t > WIN_S)
					shift(win);
				if (length(win) > 64)
					shift(win);

				let deltas = nl.station_deltas(win_base, prev_s, snap);
				let sig = s.signal_avg ?? s.signal;
				let id = enrich_identity(s.mac);

				let row = {
					mac: s.mac,
					name: id.name,
					src: id.src,
					vendor: id.vendor,
					icon: id.icon,
					host: 'router',
					radio: rkey,
					ifname: iface.ifname,
					channel: iface.channel,
					band: rg.band,
					ssid: ssid ?? rg.ssids[0] ?? null,
					signal: s.signal,
					signal_avg: s.signal_avg,
					noise: rg.noise,
					tx_rate: s.tx_rate,
					rx_rate: s.rx_rate,
					mcs: s.mcs,
					nss: s.nss,
					width: s.width,
					gen: s.gen,
					retries_pct: deltas.retries_pct,
					failed_pct: deltas.failed_pct,
					airtime_pct: deltas.airtime_pct,
					inactive_ms: s.inactive_ms,
					connected_s: s.connected_s,
					rate: deltas.rate,
					verdict: verdict_of(sig, cfg),
					source: 'local'
				};

				rg.clients++;
				if (sig != null) {
					push(rg._sigs, sig);
					if (sig < cfg.weak_dbm)
						rg.weak++;
				}
				if (deltas.retries_pct != null && deltas.retries_pct > cfg.retries_warn)
					rg.retries_over++;

				update_station_history(row, t);
				push(local_stas, row);
			}
		}

		let radios_out = [];
		for (let rkey in radio_order) {
			let rg = radio_groups[rkey];
			rg.signal_median = band_median(rg._sigs);
			delete rg._sigs;
			let rh = (st.radio_hist[rkey] ??= ring.create(60, 60));
			ring.add(rh, t, { busy_pct: rg.busy_pct, clients: rg.clients, signal_median: rg.signal_median });
			push(radios_out, rg);
		}
		sort(radios_out, (a, b) => (BAND_ORDER[a.band] ?? 9) - (BAND_ORDER[b.band] ?? 9));
		st.local_radios = radios_out;
		st.local_stations = local_stas;
	}

	function sample_aps() {
		if (!cfg.use_aps) {
			st.aps_state = 'none';
			st.ap_radios = [];
			st.ap_stations = [];
			return;
		}
		let t = now();
		let rep = ctx.ubus?.call?.('vantage.collector', 'report');
		if (type(rep) != 'object' || type(rep.aps) != 'array') {
			st.aps_state = (rep == null) ? 'none' : 'error';
			st.ap_radios = [];
			st.ap_stations = [];
			return;
		}
		st.aps_state = 'ok';
		st.last_aps_at = t;
		let res = aps_ad.adapt(rep, st.ap_byte_state, t, cfg);
		st.ap_byte_state = res.next_state;
		st.ap_radios = res.radios;
		for (let s in res.stations) {
			let id = enrich_identity(s.mac);
			s.name = id.name;
			s.src = id.src;
			if (id.vendor) s.vendor = id.vendor;
			if (id.icon) s.icon = id.icon;
			// the collector repeats an access point's last report until the next
			let h = st.sta_hist[s.mac];
			if (h?.last?.source != 'ap' || h.last.host != s.host || t - (s.age ?? 0) > h.read_at + 1)
				update_station_history(s, t);
		}
		st.ap_stations = res.stations;
		st.ap_ids = {};
		for (let b in aps_ad.bssids(rep))
			if (b.freq)
				st.ap_ids[nl.hash_id(b.bssid + '|' + b.freq)] = true;
	}

	function sample_scan() {
		if (!nl80211)
			return;
		let C = nl80211.const ?? {};
		let own_bssids = {};
		for (let i in st.ifaces)
			if (i.bssid)
				own_bssids[i.bssid] = true;

		let asked_wiphy = {};
		let t = now();

		for (let i in st.ifaces) {
			if (!i.band || asked_wiphy[i.wiphy + ':' + i.band])
				continue;
			asked_wiphy[i.wiphy + ':' + i.band] = true;
			let res = nl_req(C.NL80211_CMD_GET_SCAN, C.NLM_F_DUMP ?? 0x300, { dev: i.ifname });
			if (res == null)
				continue;
			// the kernel forgets what it has not heard for 30 s, and an access
			// point only listens elsewhere when asked to: kept here
			for (let nb in nl.parse_scan(res, own_bssids, MAX_NEIGHBOURS).neighbours)
				st.heard[nb.band][nb.id] = { ...nb, seen_at: t - nb.seen_s };
		}

		for (let b in BANDS) {
			let arr = filter(values(st.heard[b]), (x) => t - x.seen_at < NEIGHBOUR_KEEP_S);
			sort(arr, (a, c) => (c.signal - a.signal) || ((a.id < c.id) ? -1 : 1));
			if (length(arr) > MAX_NEIGHBOURS)
				arr = slice(arr, 0, MAX_NEIGHBOURS);
			st.heard[b] = {};
			for (let x in arr)
				st.heard[b][x.id] = x;
			st.neighbours[b] = arr;
		}
	}

	function all_radios() {
		let out = [];
		for (let r in st.local_radios) {
			if (length(out) >= MAX_RADIOS)
				break;
			let copy = { ...r };
			delete copy.wiphy;
			delete copy._ifaces;
			push(out, copy);
		}
		for (let r in st.ap_radios) {
			if (length(out) >= MAX_RADIOS)
				break;
			push(out, r);
		}
		return out;
	}

	// A device that left without a word stays listed where it was for a
	// while: it is where it connected last
	function later(a, b) {
		return b == null || (a.connected_s ?? 1e9) < (b.connected_s ?? 1e9);
	}

	function all_stations(band, host) {
		let combined = [], at = {};
		for (let l in [ st.local_stations, st.ap_stations ])
			for (let s in l) {
				if (at[s.mac] == null) {
					at[s.mac] = length(combined);
					push(combined, s);
				}
				else if (later(s, combined[at[s.mac]]))
					combined[at[s.mac]] = s;
			}

		let filtered = [];
		for (let s in combined) {
			if (band && s.band != band)
				continue;
			if (host && s.host != host)
				continue;
			push(filtered, s);
		}
		return {
			stations: length(filtered) > MAX_STATIONS ? slice(filtered, 0, MAX_STATIONS) : filtered,
			total: length(filtered)
		};
	}

	function find_station_for_walk(mac) {
		let found = null;
		for (let l in [ st.local_stations, st.ap_stations ])
			for (let s in l)
				if (s.mac == mac && later(s, found))
					found = s;
		return found;
	}

	// the device on this router's own radios, asked of the kernel now
	function walk_local(mac) {
		if (!nl80211)
			return null;
		let C = nl80211.const ?? {}, best = null;
		let order = [ ...filter(st.ifaces, (i) => i.ifname == st.walk.ifname),
			...filter(st.ifaces, (i) => i.ifname != st.walk.ifname) ];
		for (let iface in order) {
			for (let s in nl.parse_stations(nl_req(C.NL80211_CMD_GET_STATION, C.NLM_F_DUMP ?? 0x300, { dev: iface.ifname }))) {
				if (s.mac != mac || !later(s, best))
					continue;
				best = {
					source: 'local',
					host: 'router',
					band: iface.band ?? st.walk.band,
					ifname: iface.ifname,
					channel: iface.channel ?? st.walk.channel,
					signal: s.signal_avg ?? s.signal,
					inactive_ms: s.inactive_ms,
					connected_s: s.connected_s,
					tx_rate: s.tx_rate,
					tx_packets: s.tx_packets,
					tx_retries: s.tx_retries
				};
			}
			// still where it was, and talking: no need to ask the others
			if (best && iface.ifname == st.walk.ifname && best.inactive_ms != null && best.inactive_ms <= 1000)
				break;
		}
		return best;
	}

	// the device in the access points' last reports
	function walk_ap(mac, t) {
		sample_aps();
		let best = null;
		for (let s in st.ap_stations)
			if (s.mac == mac && later(s, best))
				best = s;
		if (!best)
			return null;
		let r = filter(st.ap_radios, (x) => x.id == best.radio)[0];
		return {
			source: 'ap', host: best.host, band: best.band, channel: r?.channel ?? null, signal: best.signal,
			tx_rate: best.tx_rate, connected_s: best.connected_s,
			ap_sig: t - (best.age ?? 0)     // when it was measured
		};
	}

	function poll_walk_tick() {
		if (st.walk.state != 'measuring')
			return;
		let t = now(), obs = walk_local(st.walk.mac);
		// silent here for 5 s: it may have moved
		if (st.walk.source != 'local' || !obs || obs.inactive_ms == null || obs.inactive_ms > 5000) {
			let a = walk_ap(st.walk.mac, t);
			if (a && later(a, obs))
				obs = a;
		}

		let step_res = walk.step_walk(st.walk, obs, t);
		if (step_res.done) {
			walk.record_result(st.rooms, st.walk.room, st.walk.band, step_res.result);
			persist_rooms();
		}
		if (st.walk.state == 'measuring')
			st.walk_timer?.set(st.walk.source == 'local' ? 1000 : 10000);
	}

	// ---- all-AP scan (802.11k beacon requests through the roaming add-on) ---

	function scan_stop_timer() {
		st.scan_step?.cancel();
		st.scan_step = null;
	}

	function scan_cancel() {
		scan_stop_timer();
		st.scan_run = null;
		if (ctx.beacon)
			ctx.beacon.on_report = null;
	}

	function scan_ifaces() {
		let out = [];
		for (let i in st.ifaces)
			push(out, { host: 'router', band: i.band, channel: i.channel, bssid: i.bssid, ssid: i.ssid });
		let rep = cfg.use_aps ? ctx.ubus?.call?.('vantage.collector', 'report') : null;
		for (let a in aps_ad.bssids(rep))
			push(out, a);
		return out;
	}

	function scan_advance() {
		let s = st.scan_run;
		scan_stop_timer();
		let job = apscan.next(s, ++st.scan_id);
		if (job) {
			// the timer first: a local refusal answers inside request()
			st.scan_step = ctx.uloop.timer(apscan.REPLY_MS, () => {
				scan_stop_timer();
				apscan.timeout(s);
				scan_advance();
			});
			ctx.beacon.request(job);
			return;
		}
		if (ctx.beacon)
			ctx.beacon.on_report = null;
		if (s.state == 'done') {
			let cur = find_station_for_walk(s.mac);
			if (walk.record_scan(st.rooms, st.scan_room, {
				at: now(), aps: apscan.results(s), on: cur?.host, on_band: cur?.band
			}))
				persist_rooms();
		}
	}

	function scan_begin(mac, ssid, room) {
		scan_cancel();
		let all = scan_ifaces();
		// same network name, or any of ours heard on the phone's access point
		let names = [];
		for (let i in all)
			if (i.ssid && index(names, i.ssid) < 0)
				push(names, i.ssid);
		if (ssid && index(names, ssid) >= 0)
			names = [ ssid ];
		let s = st.scan_run = apscan.create(mac, apscan.targets_of(all, names));
		st.scan_room = room;
		if (!ctx.beacon?.request || !ctx.uloop?.timer) {
			s.state = 'unavailable';
			return;
		}
		ctx.beacon.on_report = (r) => {
			if (st.scan_run != s || !apscan.report(s, r))
				return;
			scan_stop_timer();
			st.scan_step = ctx.uloop.timer(apscan.GRACE_MS, () => {
				scan_stop_timer();
				scan_advance();
			});
		};
		scan_advance();
	}

	// A cancelled uloop timer is freed: set() on it crashes ucode, so each
	// measurement gets a timer of its own.
	function stop_walk_timer() {
		st.walk_timer?.cancel();
		st.walk_timer = null;
	}

	function start_walk_timer(ms) {
		stop_walk_timer();
		st.walk_timer = ctx.uloop?.timer ? ctx.uloop.timer(ms, poll_walk_tick) : null;
	}

	function sample_tick() {
		budget.run(st.sample_job, () => {
			sample_local();
			let viewing = ctx.viewing?.('wifi') && !ctx.low_power?.();
			if (viewing || st.walk.state == 'measuring')
				sample_aps();
		});
		let fast = ctx.viewing?.('wifi') && !ctx.low_power?.();
		st.sample_timer?.set(budget.every(st.sample_job, fast));
	}

	function scan_tick() {
		sample_scan();
		let fast = ctx.viewing?.('wifi') && !ctx.low_power?.();
		st.scan_timer?.set(fast ? 60000 : 600000);
	}

	function wiphy_tick() {
		refresh_wiphy_and_ifaces();
		st.wiphy_timer?.set(600000);
	}

	function kick_fast() {
		let t = now();
		if (cfg.use_aps && !ctx.low_power?.() && t - st.last_aps_at >= 10)
			sample_aps();
	}

	function station_detail(mac) {
		let m = v.mac(mac);
		if (!m)
			return { error: 'invalid' };
		let cur = find_station_for_walk(m);
		let h = st.sta_hist[m];
		if (!cur && !h)
			return { error: 'not_found' };

		let t = now(), gone = !cur;
		// If currently measuring this station locally, also do a fresh 1s sample on poll
		if (st.walk.state != 'measuring' && cur?.source == 'local' && nl80211 && cur.ifname) {
			let C = nl80211.const ?? {}, res = nl_req(C.NL80211_CMD_GET_STATION, C.NLM_F_DUMP ?? 0x300, { dev: cur.ifname });
			gone = (res != null);
			for (let s in nl.parse_stations(res)) {
				if (s.mac == m) {
					gone = false;
					cur.signal = s.signal;
					cur.signal_avg = s.signal_avg;
					cur.tx_rate = s.tx_rate ?? cur.tx_rate;
					cur.rx_rate = s.rx_rate ?? cur.rx_rate;
					cur.inactive_ms = s.inactive_ms;
					update_station_history(cur, t);
					break;
				}
			}
		}

		let sta = cur ?? h.last;
		let hour_raw = h ? ring.series(h.hour, t) : [];
		let day_raw = h ? ring.series(h.day, t) : [];
		let hour = [];
		for (let i = 0; i < length(hour_raw); i++) {
			let b = hour_raw[i];
			if (!b) continue;
			push(hour, [
				b.t,
				b.sig_n ? nl.round1(b.sig_sum / b.sig_n) : null,
				b.rate_n ? int(b.rate_sum / b.rate_n) : null,
				b.ret_n ? nl.round1(b.ret_sum / b.ret_n) : null
			]);
		}
		let day = [];
		for (let i = 0; i < length(day_raw); i++) {
			let b = day_raw[i];
			if (!b) continue;
			push(day, [ b.t, b.sig_n ? nl.round1(b.sig_sum / b.sig_n) : null ]);
		}
		return {
			v: 1,
			at: t,
			station: sta,
			gone,                            // not connected: the last that was read
			read_at: h?.read_at ?? t,
			live: h ? slice(h.live) : [],
			hour,
			day
		};
	}

	function channels_answer(band) {
		let b = v.oneof(band, BANDS);
		if (!b)
			return { error: 'invalid' };
		let t = now();
		let ch_map = {};
		for (let _wid, wbands in st.wiphy) {
			for (let c in wbands[b] ?? []) {
				let prev = ch_map[c.ch];
				ch_map[c.ch] = {
					ch: c.ch,
					freq: c.freq,
					dfs: !!(c.dfs || prev?.dfs),
					enabled: (prev ? (prev.enabled || c.enabled) : c.enabled)
				};
			}
		}
		let channels = values(ch_map);
		sort(channels, (a, c) => a.ch - c.ch);

		let own = [];
		for (let r in all_radios()) {
			if (r.band != b || r.channel == null)
				continue;
			push(own, {
				radio: r.id,
				host: r.host,
				primary: r.channel,
				from: r.from ?? r.channel,
				to: r.to ?? r.channel,
				width: r.width,
				source: r.source
			});
		}

		let neighbours = [];
		for (let nb in st.neighbours[b] ?? []) {
			if (st.ap_ids[nb.id])
				continue;
			let o = { ...nb, seen_s: max(0, t - nb.seen_at) };
			delete o.seen_at;
			push(neighbours, o);
		}
		let hints = compute_hints(b, channels, own, neighbours);
		return {
			v: 1,
			at: t,
			band: b,
			channels,
			own,
			neighbours,
			scan_at: st.scan_at[b],
			hints
		};
	}

	function first_2g_ssid() {
		let only2g = {};
		let other = {};
		for (let r in all_radios()) {
			for (let s in r.ssids ?? []) {
				if (r.band == '2g') only2g[s] = true;
				else other[s] = true;
			}
		}
		for (let s in sort(keys(only2g)))
			if (!other[s])
				return s;
		return null;
	}

	function rooms_answer() {
		let ssid2 = first_2g_ssid();
		let out = [];
		for (let rm in st.rooms.rooms) {
			push(out, {
				id: rm.id,
				name: rm.name,
				results: rm.results,
				...(rm.scan ? { scan: rm.scan } : {}),
				advice: walk.advice_for(rm, cfg, ssid2)
			});
		}
		let sy = ctx.sync?.status ? ctx.sync.status() : null;
		let wb = sy?.blobs?.['wifi-rooms'];
		let saved = {};
		if (wb?.pushed != null || sy?.last_ok != null)
			saved.last_ok = wb?.pushed ?? sy?.last_ok;
		if (wb?.error ?? sy?.error)
			saved.error = wb?.error ?? sy?.error;
		return {
			v: 1,
			rooms: out,
			summary: walk.rooms_summary(st.rooms.rooms, cfg),
			saved
		};
	}

	// Initial data pull + timers
	if (cfg.enabled) {
		refresh_wiphy_and_ifaces();
		sample_local();
		sample_scan();
		if (ctx.uloop?.timer) {
			st.sample_timer = ctx.uloop.timer(cfg.idle_every * 1000, sample_tick);
			st.scan_timer = ctx.uloop.timer(600000, scan_tick);
			st.wiphy_timer = ctx.uloop.timer(600000, wiphy_tick);
		}
	}

	let methods = {
		status: {
			call: (req) => {
				ctx.viewer?.('wifi');
				return {
					v: 1,
					sources: { nl80211: st.nl_ok, survey: st.survey_ok, aps: st.aps_state },
					every_ms: st.sample_job.every_ms,
					cost: budget.cost()
				};
			},
			args: SESSION
		},
		radios: {
			call: (req) => {
				ctx.viewer?.('wifi');
				kick_fast();
				return { v: 1, at: st.at || now(), radios: all_radios() };
			},
			args: SESSION
		},
		stations: {
			call: (req) => {
				ctx.viewer?.('wifi');
				kick_fast();
				let a = req?.args ?? {};
				let band = (a.band != null && a.band != '') ? v.oneof(a.band, BANDS) : null;
				if (a.band != null && a.band != '' && !band)
					return { error: 'invalid' };
				let host = (a.host != null && a.host != '') ? v.display(a.host) : null;
				if (a.host != null && a.host != '' && !host)
					return { error: 'invalid' };
				let res = all_stations(band, host);
				return { v: 1, at: st.at || now(), stations: res.stations, total: res.total };
			},
			args: { band: '', host: '', ...SESSION }
		},
		station: {
			call: (req) => {
				ctx.viewer?.('wifi');
				return station_detail(req?.args?.mac);
			},
			args: { mac: '', ...SESSION }
		},
		channels: {
			call: (req) => {
				ctx.viewer?.('wifi');
				kick_fast();
				return channels_answer(req?.args?.band);
			},
			args: { band: '', ...SESSION }
		},
		rooms: {
			call: (req) => {
				ctx.viewer?.('wifi');
				return rooms_answer();
			},
			args: SESSION
		},
		walk_status: {
			call: (req) => {
				ctx.viewer?.('wifi');
				let out = walk.walk_status(st.walk);
				if (st.scan_run)
					out.scan = apscan.progress(st.scan_run);
				return out;
			},
			args: SESSION
		},
		room_add: {
			call: (req) => {
				let r = walk.add_room(st.rooms, req?.args?.name);
				if (r.error)
					return r;
				persist_rooms();
				return r;
			},
			args: { name: '', ...SESSION }
		},
		room_rename: {
			call: (req) => {
				let r = walk.rename_room(st.rooms, req?.args?.id, req?.args?.name);
				if (r.error)
					return r;
				persist_rooms();
				return r;
			},
			args: { id: '', name: '', ...SESSION }
		},
		room_delete: {
			call: (req) => {
				let r = walk.delete_room(st.rooms, req?.args?.id);
				if (r.error)
					return r;
				persist_rooms();
				return r;
			},
			args: { id: '', ...SESSION }
		},
		result_delete: {
			call: (req) => {
				let r = walk.delete_result(st.rooms, req?.args?.id, req?.args?.band);
				if (r.error)
					return r;
				persist_rooms();
				return r;
			},
			args: { id: '', band: '', ...SESSION }
		},
		walk_start: {
			call: (req) => {
				let a = req?.args ?? {};
				let mac = v.mac(a.mac);
				let rid = v.ident(a.room);
				let n = (a.n != null && a.n !== 0) ? v.int_in(a.n, 3, 30) : null;
				if (!mac || !rid || (a.n != null && a.n !== 0 && n == null))
					return { error: 'invalid' };
				let found_room = false;
				for (let rm in st.rooms.rooms) if (rm.id == rid) { found_room = true; break; }
				if (!found_room)
					return { error: 'not_found' };
				if (st.walk.state == 'measuring')
					return { error: 'busy' };
				// Refresh local/AP stations before starting
				sample_local();
				if (cfg.use_aps)
					sample_aps();
				let sta = find_station_for_walk(mac);
				if (!sta)
					return { error: 'not_connected' };
				let target_n = n ?? ((sta.source == 'local') ? cfg.walk_n_local : cfg.walk_n_ap);
				let res = walk.start_walk(st.walk, {
					room: rid,
					mac,
					band: sta.band,
					host: sta.host,
					ifname: sta.ifname ?? null,
					channel: sta.channel ?? null,
					source: sta.source,
					n: target_n,
					now: now()
				});
				if (res.error)
					return res;
				start_walk_timer(sta.source == 'local' ? 1000 : 10000);
				scan_begin(mac, sta.ssid, rid);
				return { ok: true };
			},
			args: { mac: '', room: '', n: 0, ...SESSION }
		},
		walk_cancel: {
			call: (req) => {
				stop_walk_timer();
				scan_cancel();
				return walk.cancel_walk(st.walk);
			},
			args: SESSION
		},
		scan: {
			call: (req) => {
				let rid = (type(req?.args?.radio) == 'string') ? req.args.radio : null;
				if (!rid || substr(rid, 0, 7) != 'router:')
					return { error: 'invalid' };
				let target = null;
				for (let r in st.local_radios)
					if (r.id == rid) { target = r; break; }
				if (!target || !length(target._ifaces))
					return { error: 'not_found' };
				let t = now();
				if (st.scan_req_at[rid] != null && t - st.scan_req_at[rid] < SCAN_RATE_S)
					return { error: 'busy' };
				if (!nl80211)
					return { error: 'unavailable' };
				let C = nl80211.const ?? {};
				let ok = nl_req(C.NL80211_CMD_TRIGGER_SCAN, 0, {
					dev: target._ifaces[0],
					scan_flags: C.NL80211_SCAN_FLAG_AP ?? 4,     // refused on an access point without
					scan_ssids: [ '' ]
				});
				// false or, with the kernel's refusal, null
				if (!ok)
					return { error: 'unavailable' };
				st.scan_req_at[rid] = t;
				let collect = () => {
					sample_scan();
					st.scan_at[target.band] = now();
				};
				if (ctx.uloop?.timer) {
					let tm;     // kept by uloop until cancelled
					tm = ctx.uloop.timer(4000, () => { tm.cancel(); collect(); });
				}
				else
					collect();
				return { ok: true };
			},
			args: { radio: '', ...SESSION }
		}
	};

	return {
		st,
		cfg,
		sample_local,
		sample_aps,
		sample_scan,
		poll_walk_tick,
		methods,
		stop: () => {
			st.sample_timer?.cancel();
			st.scan_timer?.cancel();
			st.wiphy_timer?.cancel();
			stop_walk_timer();
			scan_cancel();
			walk.save_rooms(P.run, P.rooms, st.rooms);
			if (ctx.sync?.outbox)
				ctx.sync.outbox('wifi-rooms', st.rooms);
		}
	};
}
