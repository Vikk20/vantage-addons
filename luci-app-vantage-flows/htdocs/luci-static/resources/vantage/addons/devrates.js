'use strict';
'require baseclass';
'require rpc';

/* Each device's whole traffic now, from the byte counters the Vantage
   dashboard rates its clients by, never from connection tracking:
   - a station of this router's Wi-Fi: iwinfo assoclist bytes of the
     access-point interfaces luci.vantage wireless lists ('wifi');
   - a station of a paired access point: the rate its report carries
     (vantage.collector report, rated there between two reports) ('ap');
   - a wired host a paired access point has alone on a port: that port's
     rate as the access point reports it ('ap-port');
   - a wired host alone on a port of this router (luci.vantage wired):
     the switch chip's counters for the port (luci.vantage.ports), else
     the kernel's (network.device status) ('port').
   Why: with flow offload, conntrack stops counting a connection once it
   is offloaded, and traffic inside the network is never in conntrack, so
   its sums show near nothing for most devices. Counters count both.
   rx is what the device sent (up), tx what it was sent (down), as the
   dashboard reads them. A source the login's ACL lacks is not asked; a
   device none of them counts keeps the conntrack sum (merge). */

var callWireless = rpc.declare({ object: 'luci.vantage', method: 'wireless', expect: { '': {} } });
var callAssoc = rpc.declare({ object: 'iwinfo', method: 'assoclist', params: [ 'device' ], expect: { results: [] } });
var callCollector = rpc.declare({ object: 'vantage.collector', method: 'report', expect: { '': {} }, nobatch: true });
var callWired = rpc.declare({ object: 'luci.vantage', method: 'wired', expect: { '': {} } });
var callPorts = rpc.declare({ object: 'luci.vantage.ports', method: 'counters', expect: { '': {} }, nobatch: true });
var callDevs = rpc.declare({ object: 'network.device', method: 'status', expect: { '': {} } });

var MAC_RE = /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/;
var IF_RE = /^[A-Za-z0-9_.@-]{1,32}$/;
/* past this no rate is physical (as the dashboard's MAX_BPS) */
var MAX_BPS = 400e9;
/* a step this long is no "now": the tab was hidden or a poll hung */
var MAX_STEP_MS = 75000;     /* two polls of a low-power router (30 s), and then some */
/* an access point's report older than this is not current */
var AP_MAX_AGE_S = 30;
/* the Wi-Fi interface list changes rarely: read again after this */
var WIFI_EVERY_MS = 60000;
var MAX_IFS = 16;

function finite(v) { return typeof v === 'number' && isFinite(v); }
function obj(v) { return v && typeof v === 'object' && !Array.isArray(v) ? v : {}; }
function arr(v) { return Array.isArray(v) ? v : []; }
function normMac(v) {
	var m = typeof v === 'string' ? v.toLowerCase() : '';
	return MAC_RE.test(m) && m !== '00:00:00:00:00:00' ? m : null;
}

/* luci.vantage wireless -> this router's access-point interfaces (not
   mesh, not client mode: their peers are no devices of the network) */
function apIfnames(reply) {
	var out = [];
	Object.keys(obj(reply)).forEach(function(radio) {
		arr(obj(reply[radio]).interfaces).forEach(function(i) {
			i = obj(i);
			var mode = obj(i.config).mode;
			if (typeof i.ifname === 'string' && IF_RE.test(i.ifname) && (mode == null || mode === 'ap') && out.indexOf(i.ifname) < 0)
				out.push(i.ifname);
		});
	});
	return out.slice(0, MAX_IFS);
}

/* iwinfo assoclist results of one interface -> { mac: { rx, tx, src } } */
function stationCounters(ifname, results) {
	var out = Object.create(null);
	arr(results).forEach(function(s) {
		s = obj(s);
		var mac = normMac(s.mac), rx = obj(s.rx).bytes, tx = obj(s.tx).bytes;
		if (mac && !out[mac] && finite(rx) && finite(tx) && rx >= 0 && tx >= 0)
			out[mac] = { rx: rx, tx: tx, src: 'wifi ' + ifname };
	});
	return out;
}

/* vantage.collector report -> what the paired access points count:
   { sta: { mac: { up, down } }, wired: { mac: { up, down } }, own: { mac },
   known: { mac } }. Only access points in state ok with a fresh report;
   a station or host with no rate (null: no sample yet) is left out */
function apRates(reply) {
	var sta = Object.create(null), wired = Object.create(null), own = Object.create(null), known = Object.create(null);
	function bps(v) { return finite(v) && v >= 0 && v <= MAX_BPS; }
	arr(obj(reply).aps).forEach(function(a) {
		a = obj(a);
		var rep = obj(a.report);
		[ rep.mac ].concat(arr(rep.macs)).forEach(function(m) { m = normMac(m); if (m) own[m] = true; });
		var fresh = a.state === 'ok' && !(finite(a.age) && a.age > AP_MAX_AGE_S);
		arr(rep.stations).forEach(function(s) {
			s = obj(s);
			var mac = normMac(s.mac);
			if (!mac) return;
			known[mac] = true;
			if (fresh && bps(s.rx) && bps(s.tx) && !sta[mac])
				sta[mac] = { up: s.rx, down: s.tx };
		});
		arr(rep.wired).forEach(function(w) {
			w = obj(w);
			var mac = normMac(w.mac);
			if (!mac) return;
			known[mac] = true;
			if (fresh && bps(w.rx) && bps(w.tx) && !wired[mac])
				wired[mac] = { up: w.rx, down: w.tx };
		});
	});
	return { sta: sta, wired: wired, own: own, known: known };
}

/* luci.vantage wired -> { port: mac } for the ports of this router a host
   has to itself, so the port's traffic is that host's. Not where the host
   is a paired access point (its port carries all its clients) or one an
   access point reports (it is counted there) */
function lonePorts(reply, ap) {
	var per = Object.create(null), out = Object.create(null);
	arr(obj(reply).hosts).forEach(function(h) {
		h = obj(h);
		var mac = normMac(h.mac);
		if (!mac || typeof h.port !== 'string' || !IF_RE.test(h.port)) return;
		var l = per[h.port] || (per[h.port] = []);
		if (l.indexOf(mac) < 0) l.push(mac);
	});
	Object.keys(per).forEach(function(p) {
		var m = per[p].length === 1 ? per[p][0] : null;
		if (m && !(ap && (ap.own[m] || ap.known[m])))
			out[p] = m;
	});
	return out;
}

/* one port's counters: the switch chip's where it has them, else the
   kernel's; src tells the two apart, so no rate mixes them */
function portCounter(port, chip, devs) {
	var c = obj(obj(obj(chip).ports)[port]);
	if (obj(chip).state === 'ok' && finite(c.rx_bytes) && finite(c.tx_bytes))
		return { rx: c.rx_bytes, tx: c.tx_bytes, at: finite(c.at) ? c.at : null, src: 'chip ' + port };
	var s = obj(obj(obj(devs)[port]).statistics);
	if (finite(s.rx_bytes) && finite(s.tx_bytes))
		return { rx: s.rx_bytes, tx: s.tx_bytes, at: null, src: 'dev ' + port };
	return null;
}

/* rate between two samples { rx, tx, at, src } in bit/s as { up, down };
   null for none (first, same moment, source changed, counter back, gap) */
function step(prev, cur) {
	if (!prev || !cur || prev.src !== cur.src || !finite(prev.at) || !finite(cur.at)) return null;
	var ms = cur.at - prev.at;
	if (!(ms >= 1000) || ms > MAX_STEP_MS) return null;
	var up = (cur.rx - prev.rx) * 8000 / ms, down = (cur.tx - prev.tx) * 8000 / ms;
	if (!(up >= 0 && down >= 0 && up <= MAX_BPS && down <= MAX_BPS)) return null;
	return { up: up, down: down };
}

/* a sampler keeps the last counters between polls: create() one a page */
function create(can) {
	var allowed = typeof can === 'function' ? can : function() { return false; };
	var st = { ifs: null, ifsAt: 0, prev: Object.create(null), rates: Object.create(null), at: 0, busy: null };

	function wifiIfs(now) {
		if (!allowed('luci.vantage', 'wireless') || !allowed('iwinfo', 'assoclist')) return Promise.resolve([]);
		if (st.ifs && now - st.ifsAt < WIFI_EVERY_MS) return Promise.resolve(st.ifs);
		return L.resolveDefault(callWireless(), null).then(function(w) {
			if (w) { st.ifs = apIfnames(w); st.ifsAt = now; }
			return st.ifs || [];
		});
	}

	/* -> Promise of { mac: { up, down, src } }, bit/s. A call sooner than
	   a second after the last one answers the last rates */
	function sample(nowMs) {
		var now = finite(nowMs) ? nowMs : Date.now();
		if (st.busy) return st.busy;
		if (now - st.at < 1000) return Promise.resolve(st.rates);
		var canAp = allowed('vantage.collector', 'report'), canWired = allowed('luci.vantage', 'wired');
		st.busy = Promise.all([
			wifiIfs(now).then(function(ifs) {
				return Promise.all(ifs.map(function(n) {
					return L.resolveDefault(callAssoc(n), null).then(function(r) { return [ n, r ]; });
				}));
			}),
			canAp ? L.resolveDefault(callCollector(), null) : Promise.resolve(null),
			canWired ? L.resolveDefault(callWired(), null) : Promise.resolve(null)
		]).then(function(r) {
			var ap = apRates(r[1]), lone = r[2] ? lonePorts(r[2], ap) : Object.create(null);
			var ports = Object.keys(lone);
			/* port counters only when a host has a port to itself: the
			   chip's mean an ethtool run a port, not worth it otherwise */
			var more = ports.length ? Promise.all([
				allowed('luci.vantage.ports', 'counters') ? L.resolveDefault(callPorts(), null) : Promise.resolve(null),
				allowed('network.device', 'status') ? L.resolveDefault(callDevs(), null) : Promise.resolve(null)
			]) : Promise.resolve([ null, null ]);
			return more.then(function(pc) {
				var cur = Object.create(null), rates = Object.create(null);
				r[0].forEach(function(x) {
					var sc = x[1] ? stationCounters(x[0], x[1]) : {};
					/* a MAC on two interfaces at once: the first listed */
					Object.keys(sc).forEach(function(m) { if (!cur[m]) cur[m] = sc[m]; });
				});
				Object.keys(cur).forEach(function(m) { cur[m].at = now; cur[m].kind = 'wifi'; });
				ports.forEach(function(p) {
					var c = portCounter(p, pc[0], pc[1]), m = lone[p];
					if (!c || cur[m]) return;
					/* the chip's own clock where it gives one (ms, monotonic) */
					c.at = finite(c.at) ? c.at : now;
					c.kind = 'port';
					cur[m] = c;
				});
				Object.keys(cur).forEach(function(m) {
					var v = step(st.prev[m], cur[m]);
					if (v) rates[m] = { up: v.up, down: v.down, src: cur[m].kind };
				});
				/* a paired access point's count for those this router does not */
				Object.keys(ap.sta).forEach(function(m) { if (!cur[m]) rates[m] = { up: ap.sta[m].up, down: ap.sta[m].down, src: 'ap' }; });
				Object.keys(ap.wired).forEach(function(m) { if (!cur[m] && !rates[m]) rates[m] = { up: ap.wired[m].up, down: ap.wired[m].down, src: 'ap-port' }; });
				st.prev = cur;
				st.rates = rates;
				st.at = now;
				return rates;
			});
		}).then(function(v) { st.busy = null; return v; }, function() { st.busy = null; return st.rates; });
		return st.busy;
	}

	return { sample: sample, last: function() { return st.rates; } };
}

/* device records (luci.vantage.flows devices) with up/down from the
   counters where a source counts the device; the conntrack sums stay as
   flowUp/flowDown (the internet connections the apps are split from) */
function merge(devices, rates) {
	return arr(devices).map(function(d) {
		var r = d && rates ? rates[normMac(d.mac)] : null;
		if (!r) return d;
		return Object.assign({}, d, { up: r.up, down: r.down, flowUp: d.up || 0, flowDown: d.down || 0, rateSrc: r.src });
	});
}

return baseclass.extend({
	create: create,
	merge: merge,
	/* pure helpers for tests */
	apIfnames: apIfnames,
	stationCounters: stationCounters,
	apRates: apRates,
	lonePorts: lonePorts,
	portCounter: portCounter,
	step: step
});
