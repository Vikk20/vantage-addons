// luci-app-vantage-wifi: pure nl80211, wireless config, IE and delta helpers.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as v from 'vantage.addons.validate';

const IFTYPE_AP = 3;
const MAX_NEIGHBOURS = 128;

// Standard 5 GHz 80 MHz and 160 MHz channel blocks when center_freq1 is absent
const BLOCKS_80 = [ [36, 48], [52, 64], [100, 112], [116, 128], [132, 144], [149, 161], [165, 177] ];
const BLOCKS_160 = [ [36, 64], [100, 128], [149, 177] ];

export function round1(x) {
	return (x == null) ? null : int(x * 10 + (x >= 0 ? 0.5 : -0.5)) / 10.0;
}

export function freq_to_band(freq) {
	if (type(freq) != 'int' || freq <= 0)
		return null;
	if (freq >= 5925)
		return '6g';
	if (freq >= 4900)
		return '5g';
	if (freq >= 2400 && freq <= 2500)
		return '2g';
	return null;
}

export function freq_to_chan(freq) {
	if (type(freq) != 'int' || freq <= 0)
		return null;
	if (freq == 2484)
		return 14;
	if (freq >= 2412 && freq <= 2472)
		return 1 + int((freq - 2412) / 5);
	if (freq >= 5160 && freq <= 5885)
		return int((freq - 5000) / 5);
	if (freq >= 5955 && freq <= 7115)
		return int((freq - 5950) / 5);
	if (freq == 5935)
		return 2;
	return null;
}

export function width_from_htmode(htmode) {
	if (type(htmode) != 'string')
		return null;
	let m = match(htmode, /(320|160|80|40|20)/);
	return m ? int(m[1]) : null;
}

export function width_from_nl(w, C) {
	if (type(w) != 'int')
		return null;
	if (C) {
		if (w === C.NL80211_CHAN_WIDTH_20_NOHT || w === C.NL80211_CHAN_WIDTH_20) return 20;
		if (w === C.NL80211_CHAN_WIDTH_40) return 40;
		if (w === C.NL80211_CHAN_WIDTH_80 || w === C.NL80211_CHAN_WIDTH_80P80) return 80;
		if (w === C.NL80211_CHAN_WIDTH_160) return 160;
		if (C.NL80211_CHAN_WIDTH_320 != null && w === C.NL80211_CHAN_WIDTH_320) return 320;
	}
	// kernel enum nl80211_chan_width ABI fallbacks
	if (w == 0 || w == 1) return 20;
	if (w == 2) return 40;
	if (w == 3 || w == 4) return 80;
	if (w == 5) return 160;
	if (w == 10) return 320;
	return null;
}

export function chan_span(primary, center_freq1, width, band) {
	if (type(primary) != 'int')
		return { from: null, to: null };
	let w = (type(width) == 'int' && width >= 20) ? width : 20;
	if (w <= 20)
		return { from: primary, to: primary };
	let cch = freq_to_chan(center_freq1);
	if (cch != null) {
		let k = int(w / 20);
		let half = 2 * (k - 1);
		return { from: cch - half, to: cch + half };
	}
	if (band == '5g') {
		let blocks = (w == 160) ? BLOCKS_160 : (w == 80) ? BLOCKS_80 : null;
		if (blocks) {
			for (let b in blocks)
				if (primary >= b[0] && primary <= b[1])
					return { from: b[0], to: b[1] };
		}
	}
	return { from: primary, to: primary };
}

// Keep only safe, non-secret fields from `network.wireless status`
export function reduce_wireless(raw) {
	if (type(raw) != 'object')
		return {};
	let out = {};
	for (let rname, r in raw) {
		if (type(r) != 'object' || !match(rname, /^[A-Za-z0-9_.-]{1,64}$/))
			continue;
		let c = (type(r.config) == 'object') ? r.config : {};
		let ifaces = [];
		for (let i in (type(r.interfaces) == 'array') ? r.interfaces : []) {
			if (type(i) != 'object')
				continue;
			let ic = (type(i.config) == 'object') ? i.config : {};
			let ifn = (type(i.ifname) == 'string' && length(i.ifname) <= 32) ? i.ifname : null;
			let mode = (type(ic.mode) == 'string' && length(ic.mode) <= 16) ? ic.mode : null;
			let ssid = (type(ic.ssid) == 'string') ? v.display(ic.ssid) : null;
			push(ifaces, { ifname: ifn, mode, ssid });
		}
		out[rname] = {
			band: (type(c.band) == 'string') ? c.band : null,
			channel: (type(c.channel) == 'int' || type(c.channel) == 'string') ? c.channel : null,
			htmode: (type(c.htmode) == 'string' && length(c.htmode) <= 16) ? c.htmode : null,
			txpower: (type(c.txpower) == 'int') ? c.txpower : (type(c.txpower) == 'string' ? v.int_in(c.txpower, 0, 40) : null),
			ifaces
		};
	}
	return out;
}

export function parse_interfaces(res, C) {
	let list = (type(res) == 'array') ? res : ((type(res) == 'object') ? [ res ] : []);
	let ap_type = C?.NL80211_IFTYPE_AP ?? IFTYPE_AP;
	let out = [];
	for (let m in list) {
		if (type(m) != 'object' || m.iftype !== ap_type || type(m.ifname) != 'string')
			continue;
		let freq = (type(m.wiphy_freq) == 'int') ? m.wiphy_freq : null;
		let band = freq_to_band(freq);
		let ch = freq_to_chan(freq);
		let width = width_from_nl(m.channel_width, C);
		let span = chan_span(ch, m.center_freq1, width, band);
		let txp = (type(m.wiphy_tx_power_level) == 'int') ? int(m.wiphy_tx_power_level / 100) : null;
		push(out, {
			ifname: m.ifname,
			wiphy: (type(m.wiphy) == 'int') ? m.wiphy : null,
			bssid: v.mac(m.mac),
			ssid: (type(m.ssid) == 'string') ? v.display(m.ssid) : null,
			freq,
			channel: ch,
			band,
			width,
			center_freq1: (type(m.center_freq1) == 'int') ? m.center_freq1 : null,
			from: span.from,
			to: span.to,
			txpower: txp
		});
	}
	return out;
}

export function parse_wiphy(res) {
	let list = (type(res) == 'array') ? res : ((type(res) == 'object') ? [ res ] : []);
	let by_wiphy = {};
	for (let w in list) {
		if (type(w) != 'object' || type(w.wiphy) != 'int')
			continue;
		let target = (by_wiphy[w.wiphy] ??= { '2g': {}, '5g': {}, '6g': {} });
		let bands = (type(w.wiphy_bands) == 'array' || type(w.wiphy_bands) == 'object') ? w.wiphy_bands : [];
		for (let _k, b in bands) {
			if (type(b) != 'object' || type(b.freqs) != 'array')
				continue;
			for (let f in b.freqs) {
				let freq = f?.freq;
				let band = freq_to_band(freq);
				let ch = freq_to_chan(freq);
				if (!band || ch == null)
					continue;
				let prev = target[band][ch];
				target[band][ch] = {
					ch,
					freq,
					dfs: !!(f.radar || prev?.dfs),
					enabled: (f.disabled === true) ? false : (prev ? prev.enabled : true)
				};
			}
		}
	}
	let out = {};
	for (let wid, bands in by_wiphy) {
		out[wid] = {};
		for (let b, map in bands) {
			let arr = values(map);
			sort(arr, (a, c) => a.ch - c.ch);
			out[wid][b] = arr;
		}
	}
	return out;
}

function rate_width(r) {
	if (r['320_mhz_width'] || r.width_320 || r.width == 320) return 320;
	if (r['160_mhz_width'] || r.width_160 || r.width == 160) return 160;
	if (r['80p80_mhz_width'] || r.width_80p80) return 160;
	if (r['80_mhz_width'] || r.width_80 || r.width == 80) return 80;
	if (r['40_mhz_width'] || r.width_40 || r.width == 40) return 40;
	if (type(r.width) == 'int') return r.width;
	return 20;
}

export function parse_bitrate(r) {
	if (type(r) != 'object')
		return { rate: null, mcs: null, nss: null, width: null, gen: null };
	let raw = r.bitrate32 ?? r.bitrate;
	let rate = (type(raw) == 'int' && raw > 0) ? raw * 100 : null;
	let gen = null, mcs = null, nss = null;
	if (r.eht_mcs != null) {
		gen = 7; mcs = r.eht_mcs; nss = r.eht_nss;
	}
	else if (r.he_mcs != null) {
		gen = 6; mcs = r.he_mcs; nss = r.he_nss;
	}
	else if (r.vht_mcs != null) {
		gen = 5; mcs = r.vht_mcs; nss = r.vht_nss;
	}
	else if (r.mcs != null) {
		gen = 4; mcs = r.mcs; nss = int(r.mcs / 8) + 1;
	}
	return {
		rate,
		mcs: (type(mcs) == 'int') ? mcs : null,
		nss: (type(nss) == 'int') ? nss : null,
		width: rate != null ? rate_width(r) : null,
		gen
	};
}

export function parse_stations(res) {
	let list = (type(res) == 'array') ? res : ((type(res) == 'object') ? [ res ] : []);
	let out = [];
	for (let m in list) {
		let mac = v.mac(m?.mac);
		let s = (type(m?.sta_info) == 'object') ? m.sta_info : null;
		if (!mac || !s)
			continue;
		let tx = parse_bitrate(s.tx_bitrate);
		let rx = parse_bitrate(s.rx_bitrate);
		let sig = (type(s.signal) == 'int' && s.signal < 0) ? s.signal : null;
		let sig_avg = (type(s.signal_avg) == 'int' && s.signal_avg < 0) ? s.signal_avg : null;
		push(out, {
			mac,
			signal: sig,
			signal_avg: sig_avg ?? sig,
			inactive_ms: (type(s.inactive_time) == 'int' && s.inactive_time >= 0) ? s.inactive_time : null,
			connected_s: (type(s.connected_time) == 'int' && s.connected_time >= 0) ? s.connected_time : null,
			rx_bytes: s.rx_bytes64 ?? s.rx_bytes ?? null,
			tx_bytes: s.tx_bytes64 ?? s.tx_bytes ?? null,
			rx_packets: (type(s.rx_packets) == 'int' && s.rx_packets >= 0) ? s.rx_packets : null,
			tx_packets: (type(s.tx_packets) == 'int' && s.tx_packets >= 0) ? s.tx_packets : null,
			tx_retries: (type(s.tx_retries) == 'int' && s.tx_retries >= 0) ? s.tx_retries : null,
			tx_failed: (type(s.tx_failed) == 'int' && s.tx_failed >= 0) ? s.tx_failed : null,
			tx_rate: tx.rate,
			rx_rate: rx.rate,
			mcs: tx.mcs ?? rx.mcs,
			nss: tx.nss ?? rx.nss,
			width: tx.width ?? rx.width,
			gen: tx.gen ?? rx.gen,
			tx_duration: (type(s.tx_duration) == 'int' && s.tx_duration >= 0) ? s.tx_duration : null,
			rx_duration: (type(s.rx_duration) == 'int' && s.rx_duration >= 0) ? s.rx_duration : null
		});
	}
	return out;
}

export function parse_survey(res) {
	let list = (type(res) == 'array') ? res : ((type(res) == 'object') ? [ res ] : []);
	let cur = null;
	for (let m in list) {
		let s = (type(m?.survey_info) == 'object') ? m.survey_info : null;
		if (!s || !s.in_use)
			continue;
		let busy = s.time_busy ?? s.busy;       // ucode's name for it
		cur = {
			freq: (type(s.frequency) == 'int') ? s.frequency : null,
			noise: (type(s.noise) == 'int' && s.noise != 0) ? s.noise : null,
			time: (type(s.time) == 'int' && s.time >= 0) ? s.time : null,
			time_busy: (type(busy) == 'int' && busy >= 0) ? busy : null,
			time_tx: (type(s.time_tx) == 'int' && s.time_tx >= 0) ? s.time_tx : null,
			time_rx: (type(s.time_rx) == 'int' && s.time_rx >= 0) ? s.time_rx : null
		};
		break;
	}
	return cur;
}

export function survey_deltas(prev, cur) {
	if (!prev || !cur || prev.time == null || cur.time == null)
		return { busy_pct: null, tx_pct: null };
	let dt = cur.time - prev.time;
	if (dt <= 0)
		return { busy_pct: null, tx_pct: null };
	let busy_pct = null, tx_pct = null;
	if (prev.time_busy != null && cur.time_busy != null && cur.time_busy >= prev.time_busy) {
		let b = cur.time_busy - prev.time_busy;
		busy_pct = round1((b > dt ? dt : b) * 100.0 / dt);
	}
	if (prev.time_tx != null && cur.time_tx != null && cur.time_tx >= prev.time_tx) {
		let t = cur.time_tx - prev.time_tx;
		tx_pct = round1((t > dt ? dt : t) * 100.0 / dt);
	}
	return { busy_pct, tx_pct };
}

export function station_deltas(win_base, prev, cur) {
	let retries_pct = null, failed_pct = null, airtime_pct = null, rate = null;

	// Windowed deltas (up to 60 s) for retries, failed, airtime
	if (win_base && cur) {
		if (win_base.tx_packets != null && cur.tx_packets != null && cur.tx_packets >= win_base.tx_packets) {
			let dp = cur.tx_packets - win_base.tx_packets;
			if (dp >= 50) {
				if (win_base.tx_retries != null && cur.tx_retries != null && cur.tx_retries >= win_base.tx_retries)
					retries_pct = round1((cur.tx_retries - win_base.tx_retries) * 100.0 / dp);
				if (win_base.tx_failed != null && cur.tx_failed != null && cur.tx_failed >= win_base.tx_failed)
					failed_pct = round1((cur.tx_failed - win_base.tx_failed) * 100.0 / dp);
			}
		}
		let dt_s = (win_base.t != null && cur.t != null) ? (cur.t - win_base.t) : 0;
		if (dt_s > 0 && win_base.tx_duration != null && cur.tx_duration != null &&
		    win_base.rx_duration != null && cur.rx_duration != null &&
		    cur.tx_duration >= win_base.tx_duration && cur.rx_duration >= win_base.rx_duration) {
			let dur_us = (cur.tx_duration - win_base.tx_duration) + (cur.rx_duration - win_base.rx_duration);
			let pct = dur_us / (dt_s * 10000.0); // (dur_us / (dt_ms * 1000)) * 100
			if (pct > 100) pct = 100.0;
			airtime_pct = round1(pct);
		}
	}

	// Instantaneous byte delta over immediate previous sample
	if (prev && cur && prev.t != null && cur.t != null && cur.t > prev.t) {
		let dt = cur.t - prev.t;
		let rx = (prev.rx_bytes != null && cur.rx_bytes != null && cur.rx_bytes >= prev.rx_bytes)
			? int((cur.rx_bytes - prev.rx_bytes) * 8 / dt) : null;
		let tx = (prev.tx_bytes != null && cur.tx_bytes != null && cur.tx_bytes >= prev.tx_bytes)
			? int((cur.tx_bytes - prev.tx_bytes) * 8 / dt) : null;
		if (rx != null || tx != null)
			rate = { rx, tx };
	}

	return { retries_pct, failed_pct, airtime_pct, rate };
}

// Non-reversible 48-bit hash for neighbour BSSID keying
export function hash_id(s) {
	let h1 = 0x811c9dc5, h2 = 0x9e3779b9;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		h1 = ((h1 ^ c) * 0x01000193) & 0xffffffff;
		h2 = ((h2 + c) * 0x85ebca6b) & 0xffffffff;
	}
	return sprintf('n-%08x%04x', h1, h2 & 0xffff);
}

function decode_ies(raw) {
	if (type(raw) == 'array')
		return raw;
	if (type(raw) != 'string')
		return [];
	let out = [], i = 0, n = length(raw);
	while (i + 2 <= n) {
		let id = ord(raw, i), len = ord(raw, i + 1);
		if (i + 2 + len > n)
			break;
		push(out, { type: id, data: substr(raw, i + 2, len) });
		i += 2 + len;
	}
	return out;
}

function parse_ie_list(ies, ch, band) {
	let ssid = '', width = 20, center_ch = null;
	let ht_sec = 0;

	for (let ie in ies) {
		let id = ie?.type, d = ie?.data;
		if (type(d) != 'string')
			continue;
		if (id == 0) {
			ssid = length(d) ? (v.display(d) ?? '') : '';
		}
		else if (id == 61 && length(d) >= 2) {
			ht_sec = ord(d, 1) & 0x03;
			if (ht_sec == 1 || ht_sec == 3)
				width = 40;
		}
		else if (id == 192 && length(d) >= 3) {
			let cw = ord(d, 0), s0 = ord(d, 1), s1 = ord(d, 2);
			if (cw == 1) {
				if (s1 > 0 && abs(s1 - s0) == 8) {
					width = 160;
					center_ch = s1;
				}
				else {
					width = 80;
					center_ch = s0;
				}
			}
			else if (cw == 2) {
				width = 160;
				center_ch = s0;
			}
		}
		else if (id == 255 && length(d) >= 1 && ord(d, 0) == 36 && length(d) >= 7) {
			// HE Operation: 6 GHz info flag at bit 17 (byte 3 bit 1)
			let params = ord(d, 1) | (ord(d, 2) << 8) | (ord(d, 3) << 16);
			if ((params & 0x20000) && length(d) >= 11) {
				let ctrl = ord(d, 7) & 0x03;
				let c0 = ord(d, 8), c1 = ord(d, 9);
				let w = (ctrl == 3) ? 160 : (ctrl == 2) ? 80 : (ctrl == 1) ? 40 : 20;
				if (w > width) {
					width = w;
					center_ch = c1 > 0 && w == 160 ? c1 : c0;
				}
			}
		}
	}

	let from = ch, to = ch;
	if (width == 40 && ch != null) {
		if (center_ch != null) {
			from = center_ch - 2;
			to = center_ch + 2;
		}
		else if (ht_sec == 1) {
			from = ch;
			to = ch + 4;
		}
		else if (ht_sec == 3) {
			from = ch - 4;
			to = ch;
		}
	}
	else if (width >= 80 && ch != null) {
		let k = int(width / 20), half = 2 * (k - 1);
		if (center_ch != null) {
			from = center_ch - half;
			to = center_ch + half;
		}
		else {
			let sp = chan_span(ch, null, width, band);
			from = sp.from;
			to = sp.to;
		}
	}
	return { ssid, width, from, to };
}

// Parse NL80211_CMD_GET_SCAN dump into anonymized neighbour list (no BSSIDs)
export function parse_scan(res, own_bssids, max_n) {
	let list = (type(res) == 'array') ? res : ((type(res) == 'object') ? [ res ] : []);
	let cap = max_n ?? MAX_NEIGHBOURS;
	let by_id = {}, min_seen = null;

	for (let m in list) {
		let b = (type(m?.bss) == 'object') ? m.bss : (type(m) == 'object' && m.frequency != null ? m : null);
		if (!b)
			continue;
		let bssid = v.mac(b.bssid);
		if (bssid && own_bssids?.[bssid])
			continue;
		let freq = (type(b.frequency) == 'int') ? b.frequency : null;
		let band = freq_to_band(freq), ch = freq_to_chan(freq);
		if (!band || ch == null)
			continue;
		let sig = (type(b.signal_mbm) == 'int') ? int(b.signal_mbm / 100) : ((type(b.signal) == 'int') ? b.signal : null);
		if (sig == null)
			continue;
		let seen_s = (type(b.seen_ms_ago) == 'int' && b.seen_ms_ago >= 0) ? int(b.seen_ms_ago / 1000) : 0;
		if (min_seen == null || seen_s < min_seen)
			min_seen = seen_s;

		let ies = decode_ies(b.ies ?? b.information_elements);
		let info = parse_ie_list(ies, ch, band);
		let id = hash_id((bssid ?? info.ssid) + '|' + freq);
		let prev = by_id[id];
		if (!prev || sig > prev.signal) {
			by_id[id] = {
				id,
				ssid: info.ssid,
				band,
				ch,
				from: info.from,
				to: info.to,
				width: info.width,
				signal: sig,
				seen_s
			};
		}
	}

	let out = values(by_id);
	sort(out, (a, b) => (b.signal - a.signal) || ((a.id < b.id) ? -1 : 1));
	if (length(out) > cap)
		out = slice(out, 0, cap);
	return { neighbours: out, min_seen_s: min_seen };
}

export function parse_counter_file(text) {
	if (type(text) != 'string')
		return null;
	let s = trim(text);
	return match(s, /^[0-9]+$/) ? int(s) : null;
}
