'use strict';
'require baseclass';
'require rpc';
'require ui';
'require vantage.addons.vpnmodel as model';

/* Device page panel (vantage-addons-device): "Send through VPN" for one
   device: Off or the WireGuard tunnel. The select is drawn only where the
   login may call wg_set; otherwise the choice is shown as text. */

var callWgGet = rpc.declare({ object: 'luci.vantage.vpn', method: 'wg_get' });
var callWgSet = rpc.declare({ object: 'luci.vantage.vpn', method: 'wg_set', params: [ 'macs' ] });

return baseclass.extend({
	order: 60,
	poll: 0,

	title: function() {
		return _('VPN');
	},

	load: function(ctx) {
		return L.resolveDefault(callWgGet(), null);
	},

	render: function(wg, ctx) {
		var kit = ctx.kit, mac = model.normMac(ctx.mac);
		if (!wg || wg.v !== 1 || !mac)
			return kit.empty(_('The VPN service does not answer.'));

		var choice = model.deviceChoice(wg, mac);
		var tunnel = _('WireGuard tunnel (%s)').format(wg.label);
		var label = E('label', { 'for': 'vx-vpn-dev' }, [ _('Send through VPN') ]);

		if (!(ctx.acl && ctx.acl.can('luci.vantage.vpn', 'wg_set')))
			return E('div', { 'class': 'vx-vpn-panel' }, [ label, ': ', choice === 'wg' ? tunnel : _('Off') ]);

		var status = E('span', { 'class': 'vx-hint', 'role': 'status' });
		var sel = E('select', {
			'id': 'vx-vpn-dev', 'class': 'cbi-input-select', 'disabled': (wg.busy || !wg.pbr.found) ? '' : null,
			'change': function(ev) {
				var on = ev.target.value === 'wg';
				ev.target.disabled = true;
				status.textContent = _('Applying…');
				/* the whole list is written: from the one of now, not of when
				   this page was opened */
				return callWgGet().then(function(cur) {
					if (!cur || cur.v !== 1 || !Array.isArray(cur.macs)) return null;
					var macs = model.toggled(cur.macs, mac, on);
					return macs ? callWgSet(macs) : null;
				}).then(function(r) {
					if (!r || r.error) {
						ev.target.value = choice;
						status.textContent = _('Could not change the routing.');
					}
					else {
						wg.macs = r.macs;
						choice = ev.target.value;
						status.textContent = _('Saved. Routing is being applied (a few seconds).');
					}
				}).catch(function() {
					ev.target.value = choice;
					status.textContent = _('Could not change the routing.');
				}).then(function() { ev.target.disabled = false; });
			}
		}, [
			E('option', { 'value': 'off', 'selected': choice === 'off' ? '' : null }, [ _('Off') ]),
			E('option', { 'value': 'wg', 'selected': choice === 'wg' ? '' : null }, [ tunnel ])
		]);
		return E('div', { 'class': 'vx-vpn-panel' }, [ label, ' ', sel, ' ', status ]);
	}
});
