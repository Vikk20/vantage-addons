// luci-app-vantage-wifi: adapter for `ubus call vantage.collector report`
// (luci-app-vantage-aps). The only module that knows the collector report's
// field names; normalises both real AP reports and replay stand-in data.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as v from 'vantage.addons.validate';
import * as nl from 'vantage.addons.wifi.nl';

function num_or_null(x) {
	return (type(x) == 'int' || type(x) == 'double') ? x : null;
}

function verdict_of(dbm, cfg) {
	if (type(dbm) != 'int' && type(dbm) != 'double')
		return null;
	if (dbm >= (cfg?.walk_excellent ?? -55)) return 'excellent';
	if (dbm >= (cfg?.walk_good ?? -67)) return 'good';
	if (dbm >= (cfg?.walk_fair ?? -75)) return 'fair';
	return 'poor';
}

function phy_gen(p) {
	if (type(p) != 'object')
		return null;
	if (p.eht) return 7;
	if (p.he) return 6;
	if (p.vht) return 5;
	if (p.ht) return 4;
	return null;
}

function ap_state_of(ap) {
	let s = ap?.state;
	if (s == 'ok' || s == 'offline' || s == 'error' || s == 'waiting')
		return s;
	return ap?.report ? 'ok' : 'offline';
}

// Convert vantage.collector report into { radios, stations, next_state }
export function adapt(raw, state, now, cfg) {
	let radios = [], stations = [], next_state = {};
	let weak_dbm = cfg?.weak_dbm ?? -72;
	let retries_warn = cfg?.retries_warn ?? 15;
	let aps = (type(raw?.aps) == 'array') ? raw.aps : [];

	for (let ai = 0; ai < length(aps); ai++) {
		let ap = aps[ai];
		if (type(ap) != 'object')
			continue;
		let host = v.display(ap.name) ?? ('ap-' + ai);
		let ap_state = ap_state_of(ap);
		let age = (type(ap.age) == 'int' && ap.age >= 0) ? ap.age : null;
		let rep = (ap_state == 'ok' && type(ap.report) == 'object') ? ap.report : null;

		if (!rep) {
			push(radios, {
				id: 'ap:' + ai + ':radio0',
				host,
				band: null,
				ssids: [],
				channel: null,
				freq: null,
				from: null,
				to: null,
				width: null,
				txpower: null,
				noise: null,
				busy_pct: null,
				tx_pct: null,
				clients: 0,
				signal_median: null,
				weak: 0,
				retries_over: 0,
				rate: null,
				source: 'ap',
				ap_state,
				age
			});
			continue;
		}

		// Group SSIDs by radio (band + channel/freq)
		let if_to_radio = {}, rlist = [], r_by_key = {};
		let ssids = (type(rep.ssids) == 'array') ? rep.ssids : [];
		for (let s in ssids) {
			if (type(s) != 'object' || type(s.ifname) != 'string')
				continue;
			let freq = (type(s.freq) == 'int') ? s.freq : null;
			let band = (s.band == '2g' || s.band == '5g' || s.band == '6g') ? s.band : nl.freq_to_band(freq);
			let ch = (type(s.channel) == 'int') ? s.channel : nl.freq_to_chan(freq);
			let key = (band ?? 'x') + ':' + (ch ?? freq ?? s.ifname);
			let r = r_by_key[key];
			if (!r) {
				let r_idx = length(rlist);
				let width = (type(s.width) == 'int') ? s.width : nl.width_from_htmode(s.htmode);
				let span = nl.chan_span(ch, null, width, band);
				r = {
					id: 'ap:' + ai + ':radio' + r_idx,
					host,
					band,
					ssids: [],
					channel: ch,
					freq,
					from: span.from,
					to: span.to,
					width,
					txpower: num_or_null(s.txpower),
					noise: num_or_null(s.noise),
					busy_pct: num_or_null(s.busy),
					tx_pct: null,
					clients: 0,
					signal_median: null,
					weak: 0,
					retries_over: 0,
					rate: null,
					source: 'ap',
					ap_state,
					age,
					_sigs: []
				};
				r_by_key[key] = r;
				push(rlist, r);
			}
			let sname = (type(s.ssid) == 'string') ? v.display(s.ssid) : null;
			if (sname && index(r.ssids, sname) < 0)
				push(r.ssids, sname);
			if_to_radio[s.ifname] = { radio: r, ssid: sname };
		}

		// Map stations onto their radio
		let stas = (type(rep.stations) == 'array') ? rep.stations : [];
		for (let st in stas) {
			let mac = v.mac(st?.mac);
			if (!mac)
				continue;
			let mapped = (type(st.ifname) == 'string') ? if_to_radio[st.ifname] : null;
			let r = mapped?.radio ?? rlist[0];
			if (!r)
				continue;
			let sig = (type(st.signal) == 'int' && st.signal < 0) ? st.signal : null;
			let tx_rate = num_or_null(st.tx_rate ?? st.txRate);
			let rx_rate = num_or_null(st.rx_rate ?? st.rxRate);
			let tx_phy = st.tx_phy ?? st.txPhy ?? null;
			let rx_phy = st.rx_phy ?? st.rxPhy ?? null;

			let rate = null;
			if (st.rx != null || st.tx != null) {
				rate = { rx: num_or_null(st.rx), tx: num_or_null(st.tx) };
			}
			else if (st.rx_bytes != null || st.tx_bytes != null) {
				let sk = (ap.id ?? host) + '|' + mac;
				let prev = state?.[sk];
				let rb = num_or_null(st.rx_bytes), tb = num_or_null(st.tx_bytes);
				next_state[sk] = { t: now, rx_bytes: rb, tx_bytes: tb };
				if (prev && now > prev.t) {
					let dt = now - prev.t;
					let drx = (rb != null && prev.rx_bytes != null && rb >= prev.rx_bytes) ? int((rb - prev.rx_bytes) * 8 / dt) : null;
					let dtx = (tb != null && prev.tx_bytes != null && tb >= prev.tx_bytes) ? int((tb - prev.tx_bytes) * 8 / dt) : null;
					if (drx != null || dtx != null)
						rate = { rx: drx, tx: dtx };
				}
			}

			let ret = num_or_null(st.retries);
			let fail = num_or_null(st.failed);
			let pk = num_or_null(st.txPackets), re = num_or_null(st.txRetries), fa = num_or_null(st.txFailed);
			if (ret == null && pk != null) {
				// counters since it connected: over 50 packets and more, as for
				// this router's own devices
				let ck = 'tx|' + (ap.id ?? host) + '|' + mac, b = state?.[ck];
				let part = (x, y) => (x != null && y != null && x >= y) ? nl.round1(min(x - y, pk - b.pk) * 100.0 / (pk - b.pk)) : null;
				if (!b || pk < b.pk || now - b.t > 300)
					next_state[ck] = { t: now, pk, re, fa };
				else if (pk - b.pk < 50) {
					next_state[ck] = b;
					ret = b.ret;
					fail = b.fail;
				}
				else {
					ret = part(re, b.re);
					fail = part(fa, b.fa);
					next_state[ck] = { t: now, pk, re, fa, ret, fail };
				}
			}
			r.clients++;
			if (sig != null) {
				push(r._sigs, sig);
				if (sig < weak_dbm)
					r.weak++;
			}
			if (ret != null && ret > retries_warn)
				r.retries_over++;

			if (rate) {
				r.rate ??= { rx: 0, tx: 0 };
				if (rate.rx != null) r.rate.rx += rate.rx;
				if (rate.tx != null) r.rate.tx += rate.tx;
			}

			push(stations, {
				mac,
				host,
				radio: r.id,
				band: r.band,
				ssid: mapped?.ssid ?? r.ssids[0] ?? null,
				signal: sig,
				signal_avg: sig,
				noise: r.noise,
				tx_rate,
				rx_rate,
				mcs: num_or_null(tx_phy?.mcs ?? rx_phy?.mcs),
				nss: num_or_null(tx_phy?.nss ?? rx_phy?.nss),
				width: num_or_null(tx_phy?.mhz ?? rx_phy?.mhz),
				gen: phy_gen(tx_phy) ?? phy_gen(rx_phy),
				retries_pct: ret,
				failed_pct: fail,
				airtime_pct: num_or_null(st.airtime),
				inactive_ms: null,
				connected_s: num_or_null(st.connected),
				rate,
				verdict: verdict_of(sig, cfg),
				source: 'ap',
				age
			});
		}

		for (let r in rlist) {
			if (length(r._sigs)) {
				sort(r._sigs, (a, b) => a - b);
				let n = length(r._sigs), mid = int(n / 2);
				r.signal_median = (n % 2 == 1) ? r._sigs[mid] : ((r._sigs[mid - 1] + r._sigs[mid]) / 2.0);
			}
			delete r._sigs;
			push(radios, r);
		}
	}

	return { radios, stations, next_state };
}

// [ { host, band, channel, bssid, ssid } ] of every reporting access point
export function bssids(raw) {
	let out = [];
	let aps = (type(raw?.aps) == 'array') ? raw.aps : [];
	for (let ai = 0; ai < length(aps); ai++) {
		let ap = aps[ai];
		if (type(ap?.report) != 'object' || ap_state_of(ap) != 'ok' || type(ap.report.ssids) != 'array')
			continue;
		for (let s in ap.report.ssids) {
			let bssid = v.mac(s?.bssid);
			if (!bssid || type(s.ssid) != 'string')
				continue;
			let freq = (type(s.freq) == 'int') ? s.freq : null;
			push(out, {
				host: v.display(ap.name) ?? ('ap-' + ai),
				band: (index([ '2g', '5g', '6g' ], s.band) >= 0) ? s.band : nl.freq_to_band(freq),
				channel: (type(s.channel) == 'int') ? s.channel : nl.freq_to_chan(freq),
				bssid, ssid: s.ssid, freq
			});
		}
	}
	return out;
}
