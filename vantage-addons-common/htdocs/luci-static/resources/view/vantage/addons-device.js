'use strict';
'require view';
'require rpc';
'require poll';
'require vantage.addons.kit as kit';
'require vantage.addons.acl as acl';
'require vantage.addons.devicon as devicon';

/* The device page (admin/status/vantage_device#mac=<mac>): one page per
   device that the add-ons compose. The header comes from vantage-netd's
   identity table; each add-on's section is a panel module
   (vantage/addons/panel/<id>.js), asked for only when the login's ACL
   grants something of the add-on's object, and left out without a word
   when it does not load.

   Panel contract (baseclass):
     order: number, title(): text,
     load(ctx) -> Promise of data,  render(data, ctx) -> node,
     poll: seconds (0: drawn once)
   ctx = { mac, device, kit, acl } */

var callDevice = rpc.declare({ object: 'luci.vantage.addons', method: 'device', params: [ 'mac' ] });

/* every panel an add-on may ship, with the object its ACL is read for */
var PANELS = [
	{ id: 'flows', object: 'luci.vantage.flows' },
	{ id: 'wifi', object: 'luci.vantage.wifi' },
	{ id: 'roam', object: 'luci.vantage.roam' },
	{ id: 'geo', object: 'luci.vantage.geo' },
	{ id: 'vpn', object: 'luci.vantage.vpn' },
	{ id: 'linkpool', object: 'linkpool' },
	{ id: 'actions', object: 'luci.vantage.actions' }
];

function labels() {
	return {
		tags: {
			'alias': _('Alias'),
			'dhcp-static': _('Static lease'),
			'dhcp': _('DHCP'),
			'mdns': _('mDNS'),
			'vendor': _('Vendor'),
			'private': _('Private address'),
			'router': _('Router')
		},
		names: { 'private': _('Private address %s'), 'router': _('This router') }
	};
}

/* where it is attached, in words */
function attachText(a) {
	if (!a || typeof a !== 'object') return null;
	var band = { '2g': _('2.4 GHz'), '5g': _('5 GHz'), '6g': _('6 GHz') }[a.band] || '';
	if (a.kind === 'ap')
		return band ? _('Wi-Fi %s on %s (%s)').format(a.ssid || '?', a.ap || '?', band) : _('Wi-Fi %s on %s').format(a.ssid || '?', a.ap || '?');
	if (a.kind === 'wifi')
		return band ? _('Wi-Fi on this router (%s)').format(band) : _('Wi-Fi on this router');
	if (a.kind === 'wired')
		return _('Wired');
	return null;
}

/* the header's rows: pure, for the tests */
function headerRows(d) {
	var rows = [];
	rows.push([ _('MAC address'), d.mac === 'router' ? null : kit.mac(d.mac), true ]);
	rows.push([ _('IPv4'), (d.ip4 || []).join(', ') || null, true ]);
	rows.push([ _('IPv6'), (d.ip6 || []).join(', ') || null, true ]);
	rows.push([ _('Network'), d.net || null, false ]);
	var at = attachText(d.attach);
	rows.push([ _('Attached'), at, true ]);
	if (d.attach && d.attach.signal != null)
		rows.push([ _('Signal'), kit.dbm(d.attach.signal), false ]);
	if (d.seen != null)
		rows.push([ _('Last seen'), kit.ago(d.seen), false ]);
	return rows;
}

return view.extend({
	title: _('Device'),
	panels: null,

	load: function() {
		var mac = kit.normMac(kit.hashParams().mac);
		return Promise.all([
			acl.load(),
			kit.css(),
			mac ? L.resolveDefault(callDevice(mac), null) : Promise.resolve(null),
			mac
		]);
	},

	header: function(d) {
		var lb = labels();
		var dl = E('dl', { 'class': 'vx-kvs' });
		headerRows(d).forEach(function(r) {
			if (r[1] == null) return;
			kit.kv(r[0], r[2] ? kit.sens(r[1]) : r[1]).forEach(function(n) { dl.appendChild(n); });
		});
		return kit.card(null, [
			E('div', { 'class': 'vx-head' }, [
				E('div', { 'class': 'vx-device-title' }, [
					devicon.el({ mac: d.mac, name: d.name, vendor: d.vendor, icon: d.icon }, false),
					E('h2', {}, [ kit.deviceLink(d, lb, { nolink: true }) ])
				]),
				d.mac !== 'router' ? E('a', { 'class': 'btn cbi-button', 'href': kit.drawerUrl(d.mac) }, [ _('Open on the dashboard') ]) : ''
			]),
			dl
		]);
	},

	/* panels this login may see, loaded in order; one that fails is left out */
	loadPanels: function(ctx) {
		var want = PANELS.filter(function(p) { return acl.any(p.object); });
		return Promise.all(want.map(function(p) {
			return L.require('vantage.addons.panel.' + p.id).then(function(mod) {
				return { id: p.id, mod: mod };
			}, function() { return null; });
		})).then(function(list) {
			return list.filter(Boolean).sort(function(a, b) { return (a.mod.order || 0) - (b.mod.order || 0); });
		});
	},

	mountPanel: function(p, ctx) {
		var slot = E('div', { 'class': 'vx-panel', 'data-panel': p.id });
		var section = kit.card(p.mod.title ? p.mod.title() : null, [ slot ], 'vx-panel-' + p.id);
		var paint = function() {
			return Promise.resolve(p.mod.load(ctx)).then(function(data) {
				var node = p.mod.render(data, ctx);
				kit.redraw(slot, function() {
					while (slot.firstChild) slot.removeChild(slot.firstChild);
					if (node) slot.appendChild(node);
				});
				section.removeAttribute('hidden');
			}).catch(function() {
				/* one missed answer: what it says is a poll old; the next
				   one may come */
				if (!slot.firstChild) section.setAttribute('hidden', 'hidden');
			});
		};
		paint();
		if (p.mod.poll > 0)
			poll.add(paint, kit.pollSeconds(p.mod.poll));
		return section;
	},

	render: function(data) {
		var self = this, mac = data[3], res = data[2];
		var root = E('div', { 'class': 'vx-app vx-device' });
		kit.applyPrivate(root);

		window.addEventListener('hashchange', function() { window.location.reload(); });

		if (!mac) {
			root.appendChild(kit.banner('warn', _('No device given. Open this page from a device name on an add-on page.')));
			return root;
		}
		if (!res || res.error || !res.device) {
			root.appendChild(kit.banner(res && res.error === 'not_found' ? 'info' : 'warn',
				res && res.error === 'not_found' ? _('This device is not known to the router right now.') : _('The device list is not available (is vantage-netd running?).')));
			return root;
		}

		var d = res.device, ctx = { mac: mac, device: d, kit: kit, acl: acl };
		var head = this.header(d);
		root.appendChild(head);
		var grid = E('div', { 'class': 'vx-grid' });
		root.appendChild(grid);

		poll.add(function() {
			return L.resolveDefault(callDevice(mac), null).then(function(r) {
				if (!r || !r.device) return;
				ctx.device = r.device;
				var fresh = self.header(r.device);
				root.replaceChild(fresh, head);
				head = fresh;
			});
		}, kit.pollSeconds(30));

		this.loadPanels(ctx).then(function(list) {
			if (!list.length)
				grid.appendChild(kit.card(null, [ kit.empty(_('No add-on shows anything about this device to this login.')) ]));
			list.forEach(function(p) { grid.appendChild(self.mountPanel(p, ctx)); });
		});

		return root;
	},

	/* for the tests */
	headerRows: headerRows,
	attachText: attachText,

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
