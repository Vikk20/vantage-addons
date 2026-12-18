// luci-app-vantage-wifi: asks one phone, over 802.11k beacon requests, how
// well it hears every access point of ours from where it lies. Pure state
// machine: one request at a time (phones refuse parallel ones), repeated,
// since a phone often reports only the strongest network of a channel.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as v from 'vantage.addons.validate';

export const REPLY_MS = 3000;     // no answer to one request
export const GRACE_MS = 400;      // further reports to the same request
export const WANT = 2;            // readings per access point
export const MAX_TRIES = 4;       // requests per channel
export const MAX_FAILS = 3;       // in a row, from the start: give up
export const MAX_TARGETS = 32;

// global operating class (IEEE 802.11 Annex E), 20 MHz primary channel
export function op_class(band, ch) {
	if (band == '2g')
		return (ch >= 1 && ch <= 13) ? 81 : null;
	if (band == '5g')
		return (ch >= 36 && ch <= 48) ? 115 : (ch >= 52 && ch <= 64) ? 118
			: (ch >= 100 && ch <= 144) ? 121 : (ch >= 149 && ch <= 161) ? 124
			: (ch >= 165 && ch <= 177) ? 125 : null;
	if (band == '6g')
		return (ch >= 1 && ch <= 233) ? 131 : null;
	return null;
}

export function rcpi_dbm(rcpi) {
	return (type(rcpi) == 'int' && rcpi >= 1 && rcpi <= 220) ? rcpi / 2.0 - 110 : null;
}

// ifaces: [ { host, band, channel, bssid, ssid } ], only those with a network in `ssids`
export function targets_of(ifaces, ssids) {
	let out = [], seen = {};
	for (let i in ifaces) {
		let bssid = v.mac(i.bssid), op = op_class(i.band, i.channel);
		if (!bssid || op == null || !i.ssid || seen[bssid] || length(out) >= MAX_TARGETS)
			continue;
		if (ssids && index(ssids, i.ssid) < 0)
			continue;
		seen[bssid] = true;
		push(out, { host: i.host, band: i.band, ch: i.channel, op, bssid, ssid: i.ssid, vals: [] });
	}
	return out;
}

export function create(mac, targets) {
	let chans = [], by = {};
	for (let t in targets) {
		let k = t.op + ':' + t.ch + ':' + t.ssid;
		if (!by[k]) {
			by[k] = { op: t.op, ch: t.ch, ssid: t.ssid, tries: 0, targets: [] };
			push(chans, by[k]);
		}
		push(by[k].targets, t);
	}
	return { state: length(chans) ? 'running' : 'unavailable', mac, targets, chans, cur: null, id: 0, fails: 0, heard: 0, error: null };
}

function wanted(c) {
	if (c.tries >= MAX_TRIES)
		return false;
	for (let t in c.targets)
		if (length(t.vals) < WANT)
			return true;
	return false;
}

// The next request to send, or null when finished. Fewest tries first.
export function next(s, id) {
	if (s.state != 'running')
		return null;
	let best = null;
	for (let c in s.chans)
		if (wanted(c) && (!best || c.tries < best.tries))
			best = c;
	if (!best) {
		s.state = s.heard ? 'done' : 'no_answer';
		s.cur = null;
		return null;
	}
	best.tries++;
	s.cur = best;
	s.id = id;
	return { id, mac: s.mac, op: best.op, ch: best.ch, ssid: best.ssid };
}

// One report. Returns true when the next request may follow after GRACE_MS.
export function report(s, r) {
	if (s.state != 'running' || !s.cur || r?.id != s.id || v.mac(r?.mac) != s.mac)
		return false;
	if (r.err == 'unsupported') {
		s.state = 'unsupported';
		return true;
	}
	let dbm = r.mode ? null : rcpi_dbm(r.rcpi), bssid = v.mac(r.bssid);
	if (dbm == null || !bssid) {
		if (++s.fails >= MAX_FAILS && !s.heard)
			s.state = 'no_answer';
		return true;
	}
	s.fails = 0;
	for (let t in s.targets) {
		if (t.bssid == bssid) {
			push(t.vals, dbm);
			s.heard++;
			break;
		}
	}
	return true;
}

export function timeout(s) {
	if (s.state == 'running' && ++s.fails >= MAX_FAILS && !s.heard)
		s.state = 'no_answer';
}

export function progress(s) {
	let left = 0, total = 0;
	for (let c in s.chans) {
		total += WANT;
		if (wanted(c))
			left += (c.tries < WANT) ? WANT - c.tries : 1;
	}
	return { state: s.state, got: total - left, total };
}

// [ { host, band, ch, dbm, n } ]; dbm null: the phone never reported it
export function results(s) {
	return map(s.targets, (t) => {
		let vals = sort(slice(t.vals), (a, b) => a - b), n = length(vals), m = int(n / 2);
		return {
			host: t.host, band: t.band, ch: t.ch, n,
			dbm: n ? ((n % 2) ? vals[m] : (vals[m - 1] + vals[m]) / 2.0) : null
		};
	});
}
