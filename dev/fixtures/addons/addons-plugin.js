'use strict';
/* Replay stand-in for vantage-netd's luci.vantage.addons (the add-ons'
   shared object): a fixed set of devices with documentation addresses,
   so the device page (admin/status/vantage_device#mac=...) renders
   without a router. Same replies as netd.uc:
     device  { mac } -> { v: 1, device } | { error: invalid|not_found }
   (mac "router": this router) */

const NOW = () => Math.floor(Date.now() / 1000);

const DEVICES = [
	{ mac: '00:00:5e:00:53:01', name: 'Living room TV', src: 'alias', ip4: [ '192.0.2.21' ], ip6: [ '2001:db8::21' ], net: 'lan',
	  attach: { kind: 'ap', ap: 'ap-hall', ssid: 'Harbor', band: '5g', signal: -54 } },
	{ mac: '00:00:5e:00:53:02', name: 'nas', src: 'dhcp-static', ip4: [ '192.0.2.11' ], ip6: [], net: 'lan', attach: { kind: 'wired' } },
	{ mac: '02:00:5e:00:53:0a', name: 'Private address 53:0a', src: 'private', ip4: [ '192.0.2.40' ], ip6: [], net: 'lan',
	  attach: { kind: 'wifi', band: '2g', signal: -71 } },
	{ mac: '00:00:5e:00:53:03', name: 'Printer', src: 'mdns', ip4: [ '192.0.2.30' ], ip6: [], net: 'iot', attach: { kind: 'wifi', band: '2g', signal: -63 } }
];

const MAC = /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/;

module.exports = {
	OBJECT: 'luci.vantage.addons',
	POLICY: { device: { mac: 'string' } },
	call(store, method, args) {
		if (method !== 'device') return { result: [ 3 ] };
		const mac = String((args && args.mac) || '').toLowerCase();
		if (mac === 'router')
			return { result: [ 0, { v: 1, device: { mac: 'router', name: 'This router', src: 'router', ip4: [ '192.0.2.1' ], ip6: [ '2001:db8::1' ] } } ] };
		if (!MAC.test(mac)) return { result: [ 0, { error: 'invalid' } ] };
		const d = DEVICES.find(x => x.mac === mac);
		return { result: [ 0, d ? { v: 1, device: Object.assign({ seen: NOW() - 20 }, d) } : { error: 'not_found' } ] };
	}
};
