'use strict';
'require baseclass';
'require rpc';

/* Device page panel (vantage/addons/panel/linkpool.js): shows whether this
   device is included in linkpool balancing and which uplink line(s) its
   active connections use right now (from `luci.vantage.flows device`
   egress when the flows add-on is installed). */

var callLinkpool = rpc.declare({ object: 'linkpool', method: 'status', expect: { '': {} }, reject: true });
var callFlowsDevice = rpc.declare({ object: 'luci.vantage.flows', method: 'device', params: [ 'mac' ], expect: { '': {} }, reject: true });

var lpCssPromise = null;

function loadLinkpoolCss() {
	if (lpCssPromise) return lpCssPromise;
	if (typeof fetch !== 'function') return Promise.resolve();
	lpCssPromise = fetch(L.resource('vantage/addons/linkpool.css') + '?v=' + L.env.resource_version).then(function(r) {
		return r.ok ? r.text() : '';
	}).then(function(text) {
		if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
		var sheet = new CSSStyleSheet();
		sheet.replaceSync(text);
		document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
	}).catch(function() {});
	return lpCssPromise;
}

function matchLink(egress, links) {
	if (!egress || !Array.isArray(links)) return null;
	for (var i = 0; i < links.length; i++) {
		var l = links[i];
		if (!l) continue;
		if (l.iface4 === egress || l.iface6 === egress || l.device === egress)
			return l;
	}
	return null;
}

function devicePolicy(mac, lp) {
	if (!lp || !Array.isArray(lp.links)) return null;
	if (!lp.enabled)
		return { kind: 'off', text: _('Load balancing is off (using main WAN).') };
	if (Array.isArray(lp.exclude_host) && lp.exclude_host.indexOf(mac) >= 0)
		return { kind: 'excluded', text: _('Excluded from load balancing (always main WAN).') };
	if (lp.scope === 'hosts' && (!Array.isArray(lp.hosts) || lp.hosts.indexOf(mac) < 0))
		return { kind: 'unselected', text: _('Not in chosen devices (main WAN only).') };
	return { kind: 'balanced', text: _('Eligible for load balancing.') };
}

/* Group active connections by egress interface and correlate with linkpool links */
function summarizeDevice(mac, lp, fl) {
	var policy = devicePolicy(mac, lp);
	var flowsOk = !!(fl && !fl.error && Array.isArray(fl.flows));
	if (!flowsOk) {
		return { policy: policy, flowsOk: false, lines: [], totalOpen: 0 };
	}

	var links = (lp && Array.isArray(lp.links)) ? lp.links : [];
	var byEgress = Object.create(null);
	var totalOpen = 0;

	fl.flows.forEach(function(f) {
		if (!f || f.open === false) return;
		var eg = f.egress || 'unknown';
		totalOpen++;
		if (!byEgress[eg]) {
			var link = matchLink(eg, links);
			byEgress[eg] = {
				egress: eg,
				label: link ? (link.label || link.name || eg) : (f.egress || _('Line not known')),
				role: link ? link.role : null,
				main: link ? !!link.main : false,
				flows: 0,
				down: 0,
				up: 0
			};
		}
		var g = byEgress[eg];
		g.flows++;
		g.down += typeof f.recv === 'number' && isFinite(f.recv) ? f.recv : 0;
		g.up += typeof f.sent === 'number' && isFinite(f.sent) ? f.sent : 0;
	});

	var lines = Object.keys(byEgress).map(function(k) { return byEgress[k]; }).sort(function(a, b) {
		return (b.flows - a.flows) || ((b.down + b.up) - (a.down + a.up)) || (a.label < b.label ? -1 : a.label > b.label ? 1 : 0);
	});

	return { policy: policy, flowsOk: true, lines: lines, totalOpen: totalOpen };
}

return baseclass.extend({
	order: 45,
	poll: 5,

	title: function() {
		return _('Uplinks');
	},

	load: function(ctx) {
		var canLp = ctx && ctx.acl && ctx.acl.can('linkpool', 'status');
		var canFlows = ctx && ctx.acl && ctx.acl.can('luci.vantage.flows', 'device');
		if (!canLp && !canFlows)
			return Promise.reject(new Error('denied'));
		return Promise.all([
			loadLinkpoolCss(),
			canLp ? L.resolveDefault(callLinkpool(), null) : Promise.resolve(null),
			canFlows ? L.resolveDefault(callFlowsDevice(ctx.mac), null) : Promise.resolve(null),
			canLp,
			canFlows
		]).then(function(r) {
			return { lp: r[1], fl: r[2], canLp: r[3], canFlows: r[4] };
		});
	},

	render: function(data, ctx) {
		var kit = ctx.kit;
		var m = summarizeDevice(ctx.mac, data && data.lp, data && data.fl);
		var parts = [];

		if (m.policy) {
			parts.push(E('p', { 'class': 'vx-muted' }, [ m.policy.text ]));
		} else if (data && data.canLp) {
			parts.push(E('p', { 'class': 'vx-muted' }, [ _('linkpool status is not available.') ]));
		}

		if (!data || !data.canFlows || !m.flowsOk) {
			parts.push(kit.empty(_('Per-connection uplink breakdown requires Connections (luci-app-vantage-flows).')));
		} else if (!m.lines.length) {
			parts.push(kit.empty(_('No active connections on any uplink right now.')));
		} else {
			parts.push(E('ul', { 'class': 'vx-lp-panel-lines' }, m.lines.map(function(ln) {
				var nameText = ln.label === ln.egress ? ln.label : _('%s (%s)').format(ln.label, ln.egress);
				var metaText = _('%d flows · ↓ %s · ↑ %s').format(ln.flows, kit.bits(ln.down), kit.bits(ln.up));
				var left = [ E('strong', {}, [ nameText ]) ];
				if (ln.role)
					left.push(E('span', { 'class': 'vx-tag' }, [ ln.role ]));
				return E('li', { 'class': 'vx-lp-panel-row' }, [
					E('span', {}, left),
					E('span', { 'class': 'vx-muted' }, [ metaText ])
				]);
			})));
		}

		if (data && data.canLp) {
			parts.push(E('div', { 'class': 'vx-actions' }, [
				E('a', { 'class': 'btn cbi-button', 'href': L.url('admin/insights/uplinks') }, [ _('Open Uplinks') ])
			]));
		}

		return E('div', {}, parts);
	},

	summarizeDevice: summarizeDevice,
	devicePolicy: devicePolicy
});
