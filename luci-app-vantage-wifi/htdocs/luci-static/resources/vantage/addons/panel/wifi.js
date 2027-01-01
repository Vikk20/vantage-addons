'use strict';
'require baseclass';
'require rpc';
'require vantage.addons.chart as chart';

/* Device page Wi-Fi panel.
   Loaded by vantage/addons-device.js when ACL grants luci.vantage.wifi.
   Hidden for wired devices (rejects in load()). */

var callStation = rpc.declare({ object: 'luci.vantage.wifi', method: 'station', params: [ 'mac' ] });

function bandLabel(b) {
	return { '2g': _('2.4 GHz'), '5g': _('5 GHz'), '6g': _('6 GHz') }[b] || (b || '—');
}

function verdictWord(v) {
	return {
		excellent: _('Excellent'),
		good: _('Good'),
		fair: _('Fair'),
		poor: _('Weak')
	}[v] || '—';
}

function formatMode(s) {
	var parts = [];
	if (s.gen) parts.push(_('Wi-Fi %d').format(s.gen));
	if (s.width) parts.push(_('%d MHz').format(s.width));
	if (s.nss) parts.push('%dx%d'.format(s.nss, s.nss));
	return parts.length ? parts.join(' · ') : '—';
}

return baseclass.extend({
	order: 20,
	poll: 10,

	title: function() { return _('Wi-Fi'); },

	load: function(ctx) {
		var a = ctx.device && ctx.device.attach;
		if (!a || (a.kind !== 'wifi' && a.kind !== 'ap'))
			return Promise.reject(new Error('wired'));
		return L.resolveDefault(callStation(ctx.mac), null).then(function(res) {
			if (!res || res.error || !res.station)
				return Promise.reject(new Error('no station'));
			return res;
		});
	},

	render: function(data, ctx) {
		var kit = ctx.kit;
		var s = data.station;
		var sig = s.signal_avg != null ? s.signal_avg : s.signal;
		var hostTxt = s.host === 'router' ? _('This router') : (s.host || kit.DASH);
		var fmtPhy = function(k) {
			if (k == null || k <= 0) return kit.DASH;
			return (kit.fmt && kit.fmt.phyRate) ? kit.fmt.phyRate(k) : kit.bits(k * 1000);
		};
		var linkTxt = (s.tx_rate != null || s.rx_rate != null)
			? (fmtPhy(s.tx_rate) + ' / ' + fmtPhy(s.rx_rate))
			: kit.DASH;

		var dl = E('dl', { 'class': 'vx-kvs' });
		[
			[ _('Signal'), sig != null ? (kit.dbm(sig) + ' · ' + verdictWord(s.verdict)) : kit.DASH, false ],
			[ _('Band'), bandLabel(s.band), false ],
			[ _('Host'), hostTxt, true ],
			[ _('Link rate'), linkTxt, false ],
			[ _('Mode'), formatMode(s), false ],
			[ _('Retries'), s.retries_pct != null ? kit.pct(s.retries_pct, 1) : kit.DASH, false ],
			[ _('Airtime'), s.airtime_pct != null ? kit.pct(s.airtime_pct, 1) : kit.DASH, false ]
		].forEach(function(r) {
			kit.kv(r[0], r[2] ? kit.sens(r[1]) : r[1]).forEach(function(n) { dl.appendChild(n); });
		});

		var kids = [ dl ];
		if (data.gone)
			kids.unshift(E('p', { 'class': 'vx-muted' }, [ _('Not on Wi-Fi now. Last reading: %s').format(kit.when(data.read_at)) ]));
		var hour = Array.isArray(data.hour) ? data.hour : [];
		var day = Array.isArray(data.day) ? data.day : [];
		var charts = [];

		if (hour.length >= 2) {
			var ht = hour.map(function(p) { return p[0] * 1000; });
			charts.push(E('div', {}, [
				E('div', { 'class': 'vx-wifi-cap' }, [ _('Signal (1 h)') ]),
				chart.render({
					kind: 'line',
					t: ht,
					series: [ { values: hour.map(function(p) { return p[1]; }), label: _('Signal'), cls: 1 } ],
					min: -90,
					max: -30,
					height: 110,
					gapMs: 120000,
					yFmt: function(v) { return kit.dbm(Math.round(v)); },
					xFmt: function(ms) { return kit.clock(ms / 1000); },
					label: _('1-hour Wi-Fi signal chart')
				})
			]));

			var hasRate = hour.some(function(p) { return p[2] != null; });
			if (hasRate) {
				charts.push(E('div', {}, [
					E('div', { 'class': 'vx-wifi-cap' }, [ _('Link rate (1 h)') ]),
					chart.render({
						kind: 'line',
						t: ht,
						series: [ { values: hour.map(function(p) { return p[2]; }), label: _('Link rate'), cls: 2 } ],
						min: 0,
						height: 110,
						gapMs: 120000,
						yFmt: function(v) { return fmtPhy(v); },
						xFmt: function(ms) { return kit.clock(ms / 1000); },
						label: _('1-hour Wi-Fi link rate chart')
					})
				]));
			}
		}

		if (day.length >= 2) {
			charts.push(E('div', {}, [
				E('div', { 'class': 'vx-wifi-cap' }, [ _('Signal (24 h)') ]),
				chart.render({
					kind: 'line',
					t: day.map(function(p) { return p[0] * 1000; }),
					series: [ { values: day.map(function(p) { return p[1]; }), label: _('Signal'), cls: 3 } ],
					min: -90,
					max: -30,
					height: 110,
					gapMs: 600000,
					yFmt: function(v) { return kit.dbm(Math.round(v)); },
					xFmt: function(ms) { return kit.clock(ms / 1000); },
					label: _('24-hour Wi-Fi signal chart')
				})
			]));
		}

		if (charts.length)
			kids.push(E('div', { 'class': 'vx-wifi-panel-charts' }, charts));

		return E('div', { 'class': 'vx-wifi-panel' }, kids);
	}
});
