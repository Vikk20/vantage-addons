'use strict';
'require baseclass';
'require rpc';

/* Device page panel (vantage/addons/panel/geo.js): today's top 5
   destination countries with share bars and a link to Data map. */

var callDevice = rpc.declare({ object: 'luci.vantage.geo', method: 'device', params: [ 'mac' ] });

var regionNames = null;
function countryName(cc) {
	if (!cc) return _('Location unknown');
	var code = String(cc).toUpperCase();
	if (!regionNames && typeof Intl !== 'undefined' && typeof Intl.DisplayNames === 'function') {
		try {
			var lang = (typeof L !== 'undefined' && L.env && L.env.lang) ? L.env.lang : 'en';
			regionNames = new Intl.DisplayNames([ lang, 'en' ], { type: 'region' });
		} catch (e) { regionNames = null; }
	}
	if (regionNames) {
		try {
			var n = regionNames.of(code);
			if (n && n !== code) return n;
		} catch (e) {}
	}
	return code;
}

return baseclass.extend({
	order: 40,
	poll: 30,

	title: function() {
		return _('Where data goes today');
	},

	load: function(ctx) {
		return L.resolveDefault(callDevice(ctx.mac), null).then(function(r) {
			if (!r || r.error) return Promise.reject(new Error('unavailable'));
			return r;
		});
	},

	render: function(data, ctx) {
		var kit = ctx.kit;
		var list = (data && Array.isArray(data.today)) ? data.today : [];
		if (!list.length)
			return E('div', { 'class': 'vx-geo-panel' }, [
				kit.empty(_('No traffic by country recorded today.')),
				E('div', { 'class': 'vx-actions' }, [ E('a', { 'class': 'btn cbi-button', 'href': L.url('admin/insights/map') + '#p=today&mac=' + encodeURIComponent(ctx.mac) }, [ _('Open in Data map') ]) ])
			]);

		var rows = list.slice(0, 5).map(function(c) {
			var fill = E('div', { 'class': 'vx-geo-fill' });
			fill.style.width = Math.max(0, Math.min(100, Math.round((c.share || 0) * 100))) + '%';
			return E('div', { 'class': 'vx-geo-row', 'title': kit.bytes(c.bytes || 0) }, [
				E('span', { 'class': 'vx-geo-lbl' }, [
					E('span', { 'class': 'vx-geo-cc' }, [ c.cc ]),
					E('span', {}, [ countryName(c.cc) ])
				]),
				E('div', { 'class': 'vx-geo-track' }, [ fill ]),
				E('span', { 'class': 'vx-geo-pct' }, [ _('%d %%').format(Math.round((c.share || 0) * 100)) ])
			]);
		});

		return E('div', { 'class': 'vx-geo-panel' }, [
			E('div', { 'class': 'vx-geo-rows' }, rows),
			E('div', { 'class': 'vx-actions' }, [
				E('a', { 'class': 'btn cbi-button', 'href': L.url('admin/insights/map') + '#p=today&mac=' + encodeURIComponent(ctx.mac) }, [ _('Open in Data map') ])
			])
		]);
	}
});
