'use strict';
'require baseclass';

/*
 * Renders the local-patch overlay drift banner when `luci.vantage.addons
 * services` reports `overlay.state === 'overwritten'`.
 */
return baseclass.extend({
	isOverwritten: function(services) {
		return !!(services && services.overlay && services.overlay.state === 'overwritten');
	},

	bannerText: function(overlay) {
		var ver = (overlay && typeof overlay.version === 'string' && overlay.version) ? overlay.version : '';
		return _('Your local Vantage patches were replaced by Vantage %s. Re-apply them with the overlay script.').format(ver);
	},

	render: function(services) {
		if (!this.isOverwritten(services))
			return null;
		return E('div', { 'class': 'vx-banner vx-banner-warn', 'role': 'status' }, [
			E('span', {}, [ this.bannerText(services.overlay) ])
		]);
	}
});
