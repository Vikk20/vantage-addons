'use strict';
'require baseclass';

/* The VPN page's and panel's model: pure functions over the answers of
   luci.vantage.vpn (no DOM, no RPC, no words: the view translates the
   keys these return). The rules for addresses, routes and host names
   mirror vantage-vpnd's (vantage.addons.vpn.model), which decides. */

var MAX_MACS = 64;
var MAX_ROUTES = 32;
var RE_MAC = /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/;
var RE_HOSTNAME = /^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)?$/;
var RE_V4 = /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;
var RE_V6 = /^[0-9A-Fa-f:.]{2,45}$/;

function ipKey(ip) {
	var p = String(ip || '').split('.');
	if (p.length !== 4) return Infinity;
	return p.reduce(function(a, b) { return a * 256 + (+b); }, 0);
}

function normMac(m) {
	var s = String(m == null ? '' : m).toLowerCase();
	return RE_MAC.test(s) ? s : null;
}

/* a dot's colour for the tunnel's state */
function wgDot(state) {
	return state === 'connected' ? 'ok' : state === 'down' ? 'off' : state === 'missing' ? 'err' : 'warn';
}

function tsDot(state) {
	return state === 'Running' ? 'ok' : (state === 'Stopped' || state === 'NoState' || state === 'Starting') ? 'off' : 'warn';
}

function splitAddrs(list) {
	var out = { v4: [], v6: [] };
	(Array.isArray(list) ? list : []).forEach(function(a) {
		(String(a).indexOf(':') >= 0 ? out.v6 : out.v4).push(String(a));
	});
	return out;
}

/* the routed devices (wg_hosts rows with via), as the daemon sorted them */
function routedRows(hosts) {
	return (Array.isArray(hosts) ? hosts : []).filter(function(h) { return h && h.via; });
}

/* the Add device picker: online devices not yet routed, by address; an
   empty list means "No devices online" (patch 0017's empty state) */
function pickRows(hosts, macs) {
	var sel = {};
	(macs || []).forEach(function(m) { sel[m] = true; });
	return (Array.isArray(hosts) ? hosts : []).filter(function(h) {
		return h && h.online && normMac(h.mac) && !sel[h.mac];
	}).sort(function(a, b) { return (ipKey(a.ip) - ipKey(b.ip)) || (a.mac < b.mac ? -1 : 1); });
}

/* the routed MAC list with mac switched on or off; null when the result
   would be refused (not a MAC, over the cap) */
function toggled(macs, mac, on) {
	var m = normMac(mac);
	if (!m) return null;
	var out = (macs || []).filter(function(x) { return x !== m; });
	if (on) out.push(m);
	return out.length > MAX_MACS ? null : out;
}

function added(macs, list) {
	var out = (macs || []).slice();
	(list || []).forEach(function(x) {
		var m = normMac(x);
		if (m && out.indexOf(m) < 0) out.push(m);
	});
	return out.length > MAX_MACS ? null : out;
}

function validPrefix(s) {
	s = String(s);
	var i = s.lastIndexOf('/');
	if (i <= 0) return false;
	var a = s.substring(0, i), n = s.substring(i + 1);
	if (!/^\d{1,3}$/.test(n)) return false;
	if (RE_V4.test(a)) return +n <= 32 && !(a === '0.0.0.0' && +n === 0);
	return a.indexOf(':') >= 0 && RE_V6.test(a) && +n <= 128 && !(a === '::' && +n === 0);
}

/* "a, b c" -> { list } | { error: 'invalid' | 'too_large', at } */
function parseRoutes(text) {
	var list = String(text || '').split(/[\s,]+/).filter(function(x) { return x.length; });
	if (list.length > MAX_ROUTES) return { error: 'too_large' };
	for (var i = 0; i < list.length; i++)
		if (!validPrefix(list[i])) return { error: 'invalid', at: list[i] };
	return { list: list };
}

function validHostname(s) {
	return RE_HOSTNAME.test(String(s == null ? '' : s));
}

function exitOptions(peers) {
	return (Array.isArray(peers) ? peers : []).filter(function(p) { return p && p.exitNodeOption && p.id; });
}

/* ts_set's prefs: only the fields that differ from cur (the answer's
   prefs); form: { acceptDns, acceptRoutes, advertiseExitNode,
   advertiseRoutes (list), exitNode, exitNodeAllowLan, shieldsUp, hostname } */
function changedPrefs(cur, form) {
	var out = {};
	cur = cur || {};
	[ 'acceptDns', 'acceptRoutes', 'advertiseExitNode', 'exitNodeAllowLan', 'shieldsUp' ].forEach(function(k) {
		if (typeof form[k] === 'boolean' && form[k] !== !!cur[k]) out[k] = form[k];
	});
	[ 'exitNode', 'hostname' ].forEach(function(k) {
		if (typeof form[k] === 'string' && form[k] !== (cur[k] || '')) out[k] = form[k];
	});
	if (Array.isArray(form.advertiseRoutes) && form.advertiseRoutes.join(',') !== (cur.advertiseRoutes || []).join(','))
		out.advertiseRoutes = form.advertiseRoutes;
	return out;
}

/* how a peer is reached: { kind: offline | direct | relay | online, detail } */
function peerLink(p) {
	if (!p || !p.online) return { kind: 'offline', detail: '' };
	if (p.curAddr) return { kind: 'direct', detail: p.curAddr };
	if (p.relay) return { kind: 'relay', detail: p.relay };
	return { kind: 'online', detail: '' };
}

/* the panel's choice for one device: 'wg' or 'off' */
function deviceChoice(wg, mac) {
	var m = normMac(mac);
	return (m && wg && Array.isArray(wg.macs) && wg.macs.indexOf(m) >= 0) ? 'wg' : 'off';
}

return baseclass.extend({
	MAX_MACS: MAX_MACS,
	ipKey: ipKey,
	normMac: normMac,
	wgDot: wgDot,
	tsDot: tsDot,
	splitAddrs: splitAddrs,
	routedRows: routedRows,
	pickRows: pickRows,
	toggled: toggled,
	added: added,
	validPrefix: validPrefix,
	parseRoutes: parseRoutes,
	validHostname: validHostname,
	exitOptions: exitOptions,
	changedPrefs: changedPrefs,
	peerLink: peerLink,
	deviceChoice: deviceChoice
});
