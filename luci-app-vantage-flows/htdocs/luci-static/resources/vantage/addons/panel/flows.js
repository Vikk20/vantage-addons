'use strict';
'require baseclass';
'require rpc';
'require vantage.addons.chart as chart';
'require vantage.addons.flowkit as fk';
'require vantage.addons.devrates as devrates';

/* Device page panel (vantage/addons/panel/flows.js):
   Shows Using now summary + apps, Call diagnostics card (when in a call
   or within 60 s after ending), this device's Connections table, and
   recent Lookups (last 30 min) when a client-naming DNS source is active. */

var callDevice = rpc.declare({ object: 'luci.vantage.flows', method: 'device', params: [ 'mac' ], expect: { '': {} }, reject: true });
var callLookups = rpc.declare({ object: 'luci.vantage.flows', method: 'lookups', params: [ 'mac' ], expect: { '': {} }, reject: true });

/* this page's counters (devrates), kept from one poll to the next */
var sampler = null;

/* the device's traffic now: its counters' where a source counts it (the
   whole device), else its internet connections' (conntrack) */
function trafficLine(d, r, kit) {
	var src = {
		'wifi': _('whole device, this router\'s Wi-Fi counters'),
		'ap': _('whole device, as its access point counts it'),
		'ap-port': _('whole device, its port on an access point'),
		'port': _('whole device, its port on this router')
	};
	var down = r ? r.down : (d.down || 0), up = r ? r.up : (d.up || 0);
	var kids = [
		E('span', {}, [ _('Traffic now') + ': \u2193 ' + kit.bits(down) + ' · \u2191 ' + kit.bits(up) ]),
		E('span', { 'class': 'vx-muted' }, [ ' (' + (r && src[r.src] ? src[r.src] : _('internet connections only')) + ')' ])
	];
	return E('div', { 'class': 'vx-flows-traffic' }, kids);
}

function renderCallCard(call, device, kit) {
	var title = call.app_name || call.app
		? (call.video ? _('%s video call').format(call.app_name || call.app) : _('%s call').format(call.app_name || call.app))
		: _('Call, app not recognised');
	var kids = [];

	if (call.ended != null) {
		kids.push(kit.banner('info', _('Call ended %s, lasted %s').format(
			kit.clock(call.ended), kit.duration(Math.max(0, call.ended - (call.since || call.ended))))));
	}

	kids.push(E('div', { 'class': 'vx-call-split' }, [
		E('span', {}, [ _('You send %s').format(kit.bits(call.sent || 0)) ]),
		E('span', {}, [ _('You receive %s').format(kit.bits(call.recv || 0)) ])
	]));

	var legs = call.legs || [];
	if (legs.length) {
		kids.push(E('ul', { 'class': 'vx-call-paths' }, legs.map(function(l) {
			return E('li', {}, [ fk.callPathText(l) ]);
		})));
	}

	var series = call.series || [];
	if (series.length >= 2) {
		kids.push(chart.render({
			kind: 'line',
			t: series.map(function(p) { return p[0] * 1000; }),
			series: [
				{ label: _('Sent'), cls: 1, values: series.map(function(p) { return p[1]; }) },
				{ label: _('Received'), cls: 2, values: series.map(function(p) { return p[2]; }) }
			],
			height: 120,
			yFmt: kit.bits,
			xFmt: function(ms) { return kit.clock(Math.round(ms / 1000)); },
			gapMs: 8000,
			label: _('Call sent and received rates over the last 2 minutes')
		}));
	}

	var hints = call.hints || [];
	if (hints.length) {
		kids.push(E('div', { 'class': 'vx-call-hints' }, hints.map(function(h) {
			var txt = fk.callHintText(h, call, device);
			return txt ? kit.banner('warn', txt) : '';
		})));
	}

	kids.push(E('p', { 'class': 'vx-muted' }, [ _('Loss and delay cannot be measured from the router.') ]));
	return E('div', { 'class': 'vx-call-card' }, [
		E('h4', { 'class': 'vx-card-title' }, [ title ])
	].concat(kids));
}

return baseclass.extend({
	order: 10,
	poll: 2,
	expandedKey: null,

	title: function() {
		return _('Using now');
	},

	load: function(ctx) {
		var canLookups = ctx && ctx.acl && ctx.acl.can('luci.vantage.flows', 'lookups');
		if (!sampler)
			sampler = devrates.create(ctx && ctx.acl ? function(o, m) { return ctx.acl.can(o, m); } : null);
		return Promise.all([
			fk.css(),
			L.resolveDefault(callDevice(ctx.mac), null),
			canLookups ? L.resolveDefault(callLookups(ctx.mac), null) : Promise.resolve(null)
		]).then(function(r) {
			if (!r[1] || r[1].error) return Promise.reject(new Error('unavailable'));
			return sampler.sample().then(function(rates) {
				return { dev: r[1], lookups: r[2], rate: rates[String(ctx.mac || '').toLowerCase()] || null };
			});
		});
	},

	render: function(data, ctx) {
		var self = this;
		var kit = ctx.kit;
		var dv = data.dev, d = dv.device || {}, lk = data.lookups;
		var root = E('div', { 'class': 'vx-flows-panel' });

		// 1. Using now summary
		var act = d.activity || { kind: 'quiet', conf: 'name' };
		var rr = data.rate, busy = !!rr && (rr.up >= 8000 || rr.down >= 8000);
		/* quiet by its connections, busy by its counters */
		var sentKids = [ E('span', {}, [ act.kind === 'quiet' && busy
			? ((dv.flows || []).length ? _('Active right now') : _('Active on the local network'))
			: fk.activityText(act) ]) ];
		if (act.conf && act.conf !== 'name' && act.kind !== 'quiet')
			sentKids.push(E('span', { 'class': 'vx-tag' }, [ _('likely') ]));

		var summaryKids = [ E('div', { 'class': 'vx-flows-sentence' }, sentKids), trafficLine(d, data.rate, kit) ];
		var apps = d.apps || [];
		if (apps.length) {
			summaryKids.push(E('div', {}, apps.map(function(a) {
				return E('div', { 'class': 'vx-flows-app-row' }, [
					fk.appChip(a),
					E('span', { 'class': 'vx-muted' }, [
						'\u2193 ' + kit.bits(a.down || 0) + ' · \u2191 ' + kit.bits(a.up || 0) + ' · ' + N_(a.flows || 0, '%d flow', '%d flows').format(a.flows || 0)
					])
				]);
			})));
		}
		else {
			summaryKids.push(kit.empty(_('No active apps right now.')));
		}

		var unconn = dv.unconnected_lookups || [];
		if (dv.lookups_ok && unconn.length) {
			summaryKids.push(E('h4', {}, [ _('Names looked up without a connection') ]));
			summaryKids.push(E('div', { 'class': 'vx-flows-chips' }, unconn.slice(0, 12).map(function(u) {
				return E('span', { 'class': 'vx-tag vx-sens' }, [ u.name ]);
			})));
		}
		root.appendChild(E('div', { 'class': 'vx-flows-summary' }, summaryKids));

		// 2. Call card
		if (dv.call)
			root.appendChild(renderCallCard(dv.call, d, kit));

		// 3. Connections table
		var flows = dv.flows || [];
		if (!flows.length) {
			root.appendChild(E('div', { 'class': 'vx-flows-subsec' }, [
				E('h4', { 'class': 'vx-card-title' }, [ _('Connections') ]),
				kit.empty(_('No internet connections right now.'))
			]));
		}
		else {
			var tbody = E('tbody');
			flows.forEach(function(f) {
				var isOpen = self.expandedKey === f.k;
				var toggle = function() {
					self.expandedKey = isOpen ? null : f.k;
					var parent = root.parentNode;
					if (parent)
						kit.redraw(parent, function() { parent.replaceChild(self.render(data, ctx), root); });
				};
				var tr = E('tr', {
					'class': 'vx-flows-tr',
					'aria-expanded': isOpen ? 'true' : 'false',
					'tabindex': '0',
					'data-key': 'flow-' + f.k,
					'click': toggle,
					'keydown': function(ev) {
						if (ev.target !== ev.currentTarget || (ev.key !== 'Enter' && ev.key !== ' ')) return;
						ev.preventDefault();
						toggle();
					}
				}, [
					E('td', { 'class': 'vx-sens', 'title': f.rip || '' }, [ f.host || f.rip || '' ]),
					E('td', {}, [ f.app ? fk.appChip({ id: f.app, name: f.app_name || f.app }, { host: f.host }) : E('span', { 'class': 'vx-muted' }, [ _('Other') ]) ]),
					E('td', {}, [ (f.owner_name || f.cc) ? ((f.owner_name || '') + (f.cc ? (f.owner_name ? ' · ' : '') + f.cc : '')) : '' ]),
					E('td', { 'class': 'vx-mono' }, [ String(f.proto || '').toUpperCase() + (f.rport != null ? '/' + f.rport : '') ]),
					E('td', { 'class': 'vx-num' }, [ kit.bytes(f.sent_total || 0) ]),
					E('td', { 'class': 'vx-num' }, [ kit.bytes(f.recv_total || 0) ]),
					E('td', { 'class': 'vx-num' }, [ f.open ? ('\u2191 ' + kit.bits(f.sent || 0) + ' / \u2193 ' + kit.bits(f.recv || 0)) : '' ])
				]);
				tbody.appendChild(tr);
				if (isOpen) {
					tbody.appendChild(E('tr', {}, [
						E('td', { 'colspan': '7' }, [ fk.flowDetailNode(f) ])
					]));
				}
			});
			root.appendChild(E('div', { 'class': 'vx-flows-subsec' }, [
				E('h4', { 'class': 'vx-card-title' }, [ _('Connections') ]),
				E('div', { 'class': 'vx-table-wrap' }, [
					E('table', { 'class': 'vx-table' }, [
						E('thead', {}, [ E('tr', {}, [
							E('th', {}, [ _('Destination') ]),
							E('th', {}, [ _('App') ]),
							E('th', {}, [ _('Owner · Country') ]),
							E('th', {}, [ _('Proto / Port') ]),
							E('th', { 'class': 'vx-num' }, [ _('Sent') ]),
							E('th', { 'class': 'vx-num' }, [ _('Received') ]),
							E('th', { 'class': 'vx-num' }, [ _('Rate') ])
						]) ]),
						tbody
					])
				])
			]));
		}

		// 4. Lookups (only with client-naming source)
		if (dv.lookups_ok && lk && Array.isArray(lk.rows) && lk.rows.length) {
			root.appendChild(E('div', { 'class': 'vx-flows-subsec' }, [
				E('h4', { 'class': 'vx-card-title' }, [ _('Recent lookups (last 30 min)') ]),
				E('div', { 'class': 'vx-table-wrap' }, [
					E('table', { 'class': 'vx-table' }, [
						E('thead', {}, [ E('tr', {}, [
							E('th', {}, [ _('Name') ]),
							E('th', {}, [ _('App') ]),
							E('th', { 'class': 'vx-num' }, [ _('Count') ]),
							E('th', { 'class': 'vx-num' }, [ _('Last') ])
						]) ]),
						E('tbody', {}, lk.rows.slice(0, 200).map(function(row) {
							return E('tr', {}, [
								E('td', { 'class': 'vx-mono vx-sens' }, [ row.name ]),
								E('td', {}, [ row.app || '' ]),
								E('td', { 'class': 'vx-num' }, [ kit.count(row.count || 1) ]),
								E('td', { 'class': 'vx-num' }, [ kit.ago(row.last) ])
							]);
						}))
					])
				])
			]));
		}

		return root;
	},

	renderCallCard: renderCallCard,
	trafficLine: trafficLine
});
