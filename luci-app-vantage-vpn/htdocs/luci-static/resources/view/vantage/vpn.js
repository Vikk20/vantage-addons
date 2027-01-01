'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
'require dom';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.addons.vpnmodel as model';
'require vantage.addons.devicon as devicon';

/* VPN (admin/vpn/vantage_vpn): the WireGuard tunnel with the LAN devices
   routed through it (a pbr policy keyed on MAC), and Tailscale. Answers
   come from vantage-vpnd (luci.vantage.vpn); controls are drawn only
   where the login's ACL grants the write method. The Tailscale tab shows
   only where tailscaled's socket exists. */

var OBJ = 'luci.vantage.vpn';
var callWgGet = rpc.declare({ object: 'luci.vantage.vpn', method: 'wg_get' });
var callWgHosts = rpc.declare({ object: 'luci.vantage.vpn', method: 'wg_hosts' });
var callTsGet = rpc.declare({ object: 'luci.vantage.vpn', method: 'ts_get' });
var callWgUp = rpc.declare({ object: 'luci.vantage.vpn', method: 'wg_up' });
var callWgDown = rpc.declare({ object: 'luci.vantage.vpn', method: 'wg_down' });
var callWgSet = rpc.declare({ object: 'luci.vantage.vpn', method: 'wg_set', params: [ 'macs' ] });
var callTsUp = rpc.declare({ object: 'luci.vantage.vpn', method: 'ts_up' });
var callTsDown = rpc.declare({ object: 'luci.vantage.vpn', method: 'ts_down' });
var callTsSet = rpc.declare({ object: 'luci.vantage.vpn', method: 'ts_set', params: [ 'prefs' ] });

function wgStateText(s) {
	return ({
		connected: _('Connected'), connecting: _('Waiting for a handshake'), stale: _('No handshake for over 3 minutes'),
		down: _('Down'), missing: _('The tunnel\'s interface is missing')
	})[s] || _('Unknown');
}

function errorText(r) {
	var e = r && r.error;
	return ({
		invalid: _('The value was refused.'),
		busy: _('Routing is being applied. Try again in a few seconds.'),
		not_found: _('The pbr policy or the interface named in /etc/config/vantage-wgvpn does not exist.'),
		unavailable: _('The service did not answer.'),
		too_large: _('Too many entries.')
	})[e] || _('Failed.');
}

function fieldText(f) {
	return ({
		advertiseRoutes: _('Advertised routes'), exitNode: _('Use exit node'), hostname: _('Hostname')
	})[f] || '';
}

function dot(kind) {
	return E('span', { 'class': 'vx-dot is-' + kind, 'aria-hidden': 'true' });
}

function nameLabels() {
	return { tags: { 'alias': _('Alias'), 'dhcp-static': _('Static lease'), 'dhcp': _('DHCP') } };
}

function notify(r, okText) {
	if (!r || r.error)
		ui.addNotification(null, E('p', {}, [ errorText(r) + (r && r.field ? ' ' + _('Field: %s').format(fieldText(r.field)) : '') ]), 'danger');
	else if (okText)
		ui.addNotification(null, E('p', {}, [ okText ]), 'info');
	return r;
}

return view.extend({
	load: function() {
		return Promise.all([
			acl.load(),
			L.resolveDefault(callWgGet(), null),
			L.resolveDefault(callWgHosts(), null),
			L.resolveDefault(callTsGet(), null),
			kit.css()
		]);
	},

	can: function(method) {
		return acl.can(OBJ, method);
	},

	render: function(data) {
		var self = this;
		this.wg = data[1];
		this.hosts = data[2];
		this.ts = data[3];
		this.tab = 'wg';

		this.wgEl = E('div', { 'class': 'vx-vpn-wg' });
		this.tsEl = E('div', { 'class': 'vx-vpn-ts' });
		this.tabsEl = E('div', { 'class': 'vx-tabs', 'role': 'tablist' });
		this.root = E('div', { 'class': 'vx-app vx-vpn' }, [
			nav.head('vpn', this.tabsEl),
			this.wgEl, this.tsEl
		]);
		kit.applyPrivate(this.root);
		this.draw();

		/* #add (the dashboard's WireGuard tile): open the device picker */
		if (typeof location !== 'undefined' && location.hash === '#add' && this.can('wg_set') && this.wg && this.wg.v === 1 && this.wg.pbr && this.wg.pbr.found) {
			try { history.replaceState(null, '', location.pathname); } catch (e) {}
			window.setTimeout(function() { self.picker(self.wg); }, 0);
		}

		poll.add(function() {
			return Promise.all([
				L.resolveDefault(callWgGet(), null),
				L.resolveDefault(callWgHosts(), null),
				self.tab === 'ts' ? L.resolveDefault(callTsGet(), null) : Promise.resolve(self.ts)
			]).then(function(d) {
				self.wg = d[0];
				self.hosts = d[1];
				self.ts = d[2];
				self.draw(true);
			});
		}, kit.pollSeconds(10));

		return this.root;
	},

	/* polled: unsaved settings of the Tailscale form stay as they are */
	draw: function(polled) {
		var self = this, hasTs = !!(this.ts && this.ts.installed);
		if (!hasTs) this.tab = 'wg';
		var tab = function(id, label) {
			return E('button', {
				'type': 'button', 'class': 'vx-seg-btn' + (self.tab === id ? ' is-on' : ''),
				'role': 'tab', 'aria-selected': String(self.tab === id),
				'click': function() {
					self.tab = id;
					if (id === 'ts')
						return L.resolveDefault(callTsGet(), null).then(function(t) { self.ts = t; self.draw(); });
					self.draw();
				}
			}, [ label ]);
		};
		this.tabsEl.className = 'vx-seg';
		dom.content(this.tabsEl, hasTs ? [ tab('wg', _('WireGuard')), tab('ts', _('Tailscale')) ] : []);
		this.wgEl.hidden = this.tab !== 'wg';
		this.tsEl.hidden = this.tab !== 'ts';
		dom.content(this.wgEl, this.renderWg());
		if (polled && this.tab === 'ts' && hasTs && this.ts.ok && this.tsEdited) return;
		this.tsEdited = false;
		dom.content(this.tsEl, hasTs && this.tab === 'ts' ? this.renderTs() : []);
	},

	/* ---- WireGuard ---------------------------------------------------- */

	renderWg: function() {
		var self = this, d = this.wg;
		if (!d || d.v !== 1)
			return [ kit.card(_('WireGuard'), [ kit.banner('warn', _('The vantage-vpnd service does not answer.')) ]) ];

		var a = model.splitAddrs(d.addresses);
		var routing = d.busy ? _('Applying…') : !d.pbr.found ? _('pbr policy %s is missing').format(d.pbr.policy)
			: d.pbr.on ? _('pbr on') : _('pbr off');
		var dk = model.wgDot(d.state);
		var stateCls = dk === 'ok' ? 'is-ok' : dk === 'warn' ? 'is-warn' : dk === 'err' ? 'is-err' : '';

		var head = E('div', { 'class': 'vx-card-head' }, [
			nav.badge('vpn', 'md'),
			E('div', { 'class': 'vx-row-main' }, [
				E('h3', { 'class': 'vx-card-title' }, [ d.label || _('WireGuard') ]),
				E('span', { 'class': 'vx-row-sub' }, [ _('WireGuard · %s').format(d.iface) ])
			]),
			E('span', { 'class': 'vx-pill ' + stateCls }, [ E('span', { 'class': 'vx-dot ' + stateCls }), wgStateText(d.state) ]),
			this.can('wg_up') ? this.wgToggle(d) : ''
		]);

		var line = E('div', { 'class': 'vx-statusline vx-vpn-line' }, [
			d.up && d.handshake ? _('Last contact %s').format(kit.ago(d.handshake)) : _('No contact yet'),
			E('span', { 'class': 'vx-muted' }, [ '·' ]),
			_('%s down, %s up').format(kit.bytes(d.rx), kit.bytes(d.tx)),
			d.country ? E('span', { 'class': 'vx-muted' }, [ '·' ]) : '',
			d.country ? E('span', {}, [ _('Exit in %s').format(d.country) ]) : ''
		]);

		var statList = [
			this.stat(_('Uptime'), d.up && d.uptime ? kit.duration(d.uptime) : _('Down'))
		];
		if (a.v4.length) statList.push(this.stat(_('Tunnel IPv4'), kit.sens(a.v4.join(', '))));
		if (a.v6.length) statList.push(this.stat(_('Tunnel IPv6'), kit.sens(a.v6.join(', '))));
		statList.push(this.stat(_('Routing'), routing));
		var stats = E('div', { 'class': 'vx-stats' }, statList);

		var detailItems = [];
		if (d.endpoint) detailItems.push(this.kvi(_('Server'), kit.sens(d.endpoint)));
		if (d.port) detailItems.push(this.kvi(_('Listen port'), String(d.port)));
		if (d.mtu) detailItems.push(this.kvi(_('MTU'), String(d.mtu)));
		detailItems.push(this.kvi(_('Keepalive'), d.keepalive ? _('%d s').format(d.keepalive) : _('Off')));
		if (d.allowed) detailItems.push(this.kvi(_('Allowed IPs'), String(d.allowed).split(',').join(', ')));

		var more = detailItems.length ? E('details', {
			'class': 'vx-more', 'open': this.moreOpen ? '' : null,
			'toggle': function(ev) { self.moreOpen = !!ev.target.open; }
		}, [
			E('summary', {}, [ _('Details') ]),
			E('dl', { 'class': 'vx-kvgrid' }, detailItems)
		]) : '';

		return [ E('section', { 'class': 'vx-card vx-vpn-card' }, [
			head,
			E('div', { 'class': 'vx-split' }, [
				E('div', { 'class': 'vx-split-main' }, [ line, stats, more ]),
				E('div', { 'class': 'vx-split-side' }, this.renderRouted(d))
			])
		]) ];
	},

	stat: function(label, value) {
		return E('div', { 'class': 'vx-stat' }, [
			E('div', { 'class': 'vx-stat-label' }, [ label ]),
			E('div', { 'class': 'vx-stat-value' }, [ value ])
		]);
	},

	kvi: function(label, value) {
		return E('div', {}, [ E('dt', {}, [ label ]), E('dd', {}, [ value == null ? kit.DASH : value ]) ]);
	},

	wgToggle: function(d) {
		var self = this;
		var sw = E('input', {
			'type': 'checkbox', 'class': 'vx-switch', 'role': 'switch', 'checked': d.up ? '' : null,
			'aria-label': d.up ? _('Turn off') : _('Turn on'), 'title': d.up ? _('Turn off') : _('Turn on'),
			'change': function(ev) {
				ev.target.disabled = true;
				var p = !d.up
					? callWgUp().then(function(r) { notify(r); return self.refreshWg(1500); })
					: self.confirm(_('Turn the tunnel off?'),
						_('Devices sent through it lose that route until it is on again.'), _('Turn off'))
						.then(function(yes) {
							if (yes) return callWgDown().then(function(r) { notify(r); return self.refreshWg(1500); });
							self.draw();
						});
				return p;
			}
		});
		return sw;
	},

	confirm: function(title, text, yes) {
		return new Promise(function(resolve) {
			ui.showModal(E('span', {}, [ title ]), [
				E('p', {}, [ text ]),
				E('div', { 'class': 'right' }, [
					E('button', { 'type': 'button', 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); resolve(false); } }, [ _('Cancel') ]),
					' ',
					E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-negative', 'click': function() { ui.hideModal(); resolve(true); } }, [ yes ])
				])
			]);
		});
	},

	refreshWg: function(delay) {
		var self = this;
		return new Promise(function(r) { setTimeout(r, delay || 0); }).then(function() {
			return Promise.all([ L.resolveDefault(callWgGet(), null), L.resolveDefault(callWgHosts(), null) ]);
		}).then(function(d) {
			self.wg = d[0];
			self.hosts = d[1];
			self.draw();
		});
	},

	/* change: the list of now -> the new one; the whole list is written, so
	   never from the one a dialog was opened with */
	setMacs: function(change) {
		var self = this;
		return callWgGet().then(function(cur) {
			if (!cur || cur.v !== 1 || !Array.isArray(cur.macs)) return { error: 'unavailable' };
			var macs = change(cur.macs);
			return macs ? callWgSet(macs) : { error: 'too_large' };
		}).then(function(r) {
			notify(r, _('Saved. Routing is being applied (a few seconds).'));
			return self.refreshWg(0);
		});
	},

	renderRouted: function(d) {
		var self = this, admin = this.can('wg_set');
		var rows = model.routedRows(this.hosts && this.hosts.hosts);
		var list = rows.length ? E('div', { 'class': 'vx-rows' }, rows.map(function(h) {
			return E('div', { 'class': 'vx-row' }, [
				self.avatar(h),
				E('div', { 'class': 'vx-row-main' }, [
					E('span', { 'class': 'vx-row-name' }, [ kit.deviceLink({ mac: h.mac, name: h.name || h.mac, src: h.src }, nameLabels(), { notag: true }) ]),
					E('span', { 'class': 'vx-row-sub' }, [ kit.sens(h.ip || h.mac) ])
				]),
				h.online ? '' : E('span', { 'class': 'vx-pill' }, [ _('Offline') ]),
				admin ? E('button', {
					'type': 'button', 'class': 'vx-linkbtn',
					'aria-label': _('Stop sending %s through the tunnel').format(h.name || h.mac),
					'click': ui.createHandlerFn(self, function() { return self.setMacs(function(m) { return model.toggled(m, h.mac, false); }); })
				}, [ _('Remove') ]) : ''
			]);
		})) : E('div', { 'class': 'vx-emptybox' }, [
			E('p', { 'class': 'vx-empty' }, [ _('No device uses the tunnel yet.') ]),
			E('p', { 'class': 'vx-muted' }, [ _('Only devices added here go through it (by MAC, IPv4 and IPv6). Everything else uses the normal connection.') ])
		]);

		var out = [
			E('div', { 'class': 'vx-card-head vx-side-head' }, [
				E('h4', { 'class': 'vx-card-title' }, [ _('Devices'), E('span', { 'class': 'vx-card-sub' }, [ String(rows.length) ]) ]),
				admin ? E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action', 'disabled': (d.busy || !d.pbr.found) ? '' : null,
					'click': function() { self.picker(d); } }, [ _('Add devices') ]) : ''
			]),
			list
		];
		if (d.pbr.found && !d.pbr.on && d.macs.length)
			out.splice(1, 0, kit.banner('warn', _('Policy routing (pbr) is off: these devices use the normal connection.')));
		return out;
	},

	avatar: function(h) {
		return devicon.el({ mac: h.mac, name: h.name, vendor: h.vendor, icon: h.icon, offline: h.online === false }, true);
	},

	/* online LAN devices not yet routed, checked ones added on Apply */
	picker: function(d) {
		var self = this, chosen = {};
		var rows = model.pickRows(this.hosts && this.hosts.hosts, d.macs);
		var items = rows.map(function(h) {
			var it = E('label', { 'class': 'vx-pick-item' }, [
				E('input', { 'type': 'checkbox', 'change': function(ev) { chosen[h.mac] = ev.target.checked; } }),
				self.avatar(h),
				E('span', { 'class': 'vx-pick-name' }, [ kit.sens(h.name || h.mac) ]),
				E('span', { 'class': 'vx-pick-sub' }, [ kit.sens(h.ip) ])
			]);
			it.dataset.q = String((h.name || '') + ' ' + (h.ip || '') + ' ' + h.mac).toLowerCase();
			return it;
		});
		var search = E('input', { 'type': 'search', 'class': 'cbi-input-text', 'placeholder': _('Search name, IP or MAC'),
			'input': function(ev) {
				var q = ev.target.value.trim().toLowerCase();
				items.forEach(function(it) { it.hidden = q && it.dataset.q.indexOf(q) < 0; });
			} });
		var footer = E('div', { 'class': 'vx-actions', 'style': 'justify-content:flex-end' }, [
			E('button', { 'type': 'button', 'class': 'btn cbi-button', 'click': ui.hideModal }, [ _('Cancel') ]),
			rows.length ? E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action', 'click': function() {
				var pick = Object.keys(chosen).filter(function(m) { return chosen[m]; });
				ui.hideModal();
				if (pick.length) return self.setMacs(function(m) { return model.added(m, pick); });
			} }, [ _('Add') ]) : ''
		]);
		var body = E('div', { 'class': 'vx-app vx-pick' }, rows.length
			? [ search, E('div', { 'class': 'vx-pick-list' }, items), footer ]
			: [ E('p', { 'class': 'vx-empty' }, [ _('No devices online.') ]), footer ]);
		kit.applyPrivate(body);

		ui.showModal(_('Send devices through the tunnel'), [ body ]);
		if (rows.length) search.focus();
	},

	/* ---- Tailscale ---------------------------------------------------- */

	renderTs: function() {
		var self = this, t = this.ts;
		if (!t || !t.ok)
			return [ kit.card(_('Tailscale'), [ kit.banner('warn', _('tailscaled does not answer.')), this.can('ts_up') ? this.tsButtons(t) : '' ]) ];

		var p = t.prefs || {};
		var using = (t.peers || []).filter(function(x) { return x.exitNode; })[0];
		var out = [];
		var tsItems = [];
		if (t.tailnet) tsItems.push(this.kvi(_('Tailnet'), kit.sens(t.tailnet)));
		if (t.dnsName) tsItems.push(this.kvi(_('MagicDNS name'), kit.sens(t.dnsName)));
		if (t.ip4) tsItems.push(this.kvi(_('IPv4'), kit.sens(t.ip4)));
		if (t.ip6) tsItems.push(this.kvi(_('IPv6'), kit.sens(t.ip6)));
		tsItems.push(this.kvi(_('Exit node'), using ? kit.sens(_('Using %s').format(using.name)) : p.advertiseExitNode ? _('Offered') : _('Off')));
		tsItems.push(this.kvi(_('Advertised routes'), (p.advertiseRoutes || []).length ? kit.sens(p.advertiseRoutes.join(', ')) : _('None')));
		if (t.relay) tsItems.push(this.kvi(_('Home DERP region'), t.relay));
		if (p.netfilter === 'off' || p.netfilter === 'on' || p.netfilter === 'nodivert')
			tsItems.push(this.kvi(_('Firewall rules (netfilter)'), p.netfilter === 'off' ? _('Off') : p.netfilter === 'on' ? _('On') : _('No divert')));
		if (t.version) tsItems.push(this.kvi(_('Version'), t.version));
		var dl = E('dl', { 'class': 'vx-kvgrid' }, tsItems);
		var hasAuth = typeof t.authURL === 'string' && t.authURL.indexOf('https://') === 0;
		var tk = model.tsDot(t.state);
		out.push(E('section', { 'class': 'vx-card' }, [
			E('div', { 'class': 'vx-card-head' }, [
				nav.badge('vpn', 'md'),
				E('div', { 'class': 'vx-row-main' }, [
					E('h3', { 'class': 'vx-card-title' }, [ _('Tailscale') ]),
					t.dnsName || t.tailnet ? E('span', { 'class': 'vx-row-sub' }, [ kit.sens(t.dnsName || t.tailnet) ]) : ''
				]),
				E('span', { 'class': 'vx-pill is-' + tk }, [ E('span', { 'class': 'vx-dot is-' + tk }), t.state ]),
				this.can('ts_up') ? this.tsButtons(t) : ''
			]),
			hasAuth ? E('div', { 'class': 'vx-banner vx-banner-info', 'role': 'status' }, [ _('Log in to finish: '),
				/* dom-safe: admin-only https:// Tailscale login URL validated by vpnd */
				E('a', { 'href': 'https://' + t.authURL.substring(8), 'target': '_blank', 'rel': 'noopener noreferrer' }, [ _('open the login page') ]) ]) : '',
			t.needsLogin && !t.authURL ? kit.banner('warn', _('Tailscale needs a login.')) : ''
		].concat((t.health || []).map(function(h) { return kit.banner('warn', h); }), [ dl ])));

		out.push(kit.card(_('Peers'), [ this.renderPeers(t) ]));
		if (this.can('ts_set') && t.prefsOk)
			out.push(kit.card(_('Settings'), this.renderTsForm(t)));
		return out;
	},

	tsButtons: function(t) {
		var self = this, running = t && t.state === 'Running';
		return E('input', {
			'type': 'checkbox', 'class': 'vx-switch', 'role': 'switch', 'checked': running ? '' : null,
			'aria-label': running ? _('Down') : _('Up'), 'title': running ? _('Turn Tailscale off') : _('Turn Tailscale on'),
			'change': function(ev) {
				ev.target.disabled = true;
				return (running ? callTsDown() : callTsUp()).then(function(r) { notify(r); return L.resolveDefault(callTsGet(), null); })
					.then(function(x) { self.ts = x; self.draw(); });
			}
		});
	},

	renderPeers: function(t) {
		var peers = t.peers || [];
		if (!peers.length)
			return kit.empty(_('No peers.'));
		var linkText = function(p) {
			var l = model.peerLink(p);
			return l.kind === 'offline' ? _('Offline') : l.kind === 'direct' ? _('Direct %s').format(l.detail)
				: l.kind === 'relay' ? _('Relay %s').format(l.detail) : _('Online');
		};
		var traffic = peers.some(function(p) { return (p.rx || 0) + (p.tx || 0) > 0; });
		var heads = [
			{ label: _('Name') },
			{ label: _('Address') },
			{ label: _('OS') },
			{ label: _('Connection') }
		].concat(traffic ? [ { label: _('Received'), num: true }, { label: _('Sent'), num: true } ] : []);
		var table = E('table', { 'class': 'vx-table' }, [
			E('thead', {}, [
				E('tr', {}, heads.map(function(h) {
					return E('th', { 'class': h.num ? 'vx-num' : '' }, [ h.label ]);
				}))
			]),
			E('tbody', {}, peers.map(function(p) {
				var note = p.exitNode ? _('exit node in use') : p.exitNodeOption ? _('offers exit node') : '';
				return E('tr', {}, [
					E('td', {}, [
						E('span', { 'class': 'vx-statusline' }, [
							dot(p.online ? 'ok' : 'off'),
							kit.sens(p.name || p.dnsName || p.id),
							note ? E('span', { 'class': 'vx-tag vx-tag-alias' }, [ note ]) : ''
						])
					]),
					E('td', { 'class': 'vx-mono' }, [ p.ip ? kit.sens(p.ip) : '' ]),
					E('td', {}, [ p.os || '' ]),
					E('td', {}, [ kit.sens(linkText(p)) ]),
					traffic ? E('td', { 'class': 'vx-num' }, [ kit.bytes(p.rx) ]) : '',
					traffic ? E('td', { 'class': 'vx-num' }, [ kit.bytes(p.tx) ]) : ''
				]);
			}))
		]);
		return E('div', {}, [
			E('div', { 'class': 'vx-table-wrap' }, [ table ]),
			t.total > peers.length ? E('p', { 'class': 'vx-hint' }, [ _('+%d more').format(t.total - peers.length) ]) : ''
		]);
	},

	renderTsForm: function(t) {
		var self = this, p = t.prefs, el = {};
		var check = function(id, on, label, hint) {
			el[id] = E('input', { 'type': 'checkbox', 'class': 'vx-switch', 'id': 'vx-ts-' + id, 'checked': on ? '' : null });
			return [
				E('label', { 'for': 'vx-ts-' + id }, [ label ]),
				E('div', {}, [ el[id], hint ? E('div', { 'class': 'vx-hint' }, [ hint ]) : '' ])
			];
		};
		var text = function(id, value, label, hint) {
			el[id] = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'id': 'vx-ts-' + id, 'value': value || '' });
			return [
				E('label', { 'for': 'vx-ts-' + id }, [ label ]),
				E('div', {}, [ el[id], hint ? E('div', { 'class': 'vx-hint' }, [ hint ]) : '' ])
			];
		};
		el.exitNode = E('select', { 'class': 'cbi-input-select', 'id': 'vx-ts-exitNode' },
			[ E('option', { 'value': '' }, [ _('None') ]) ].concat(model.exitOptions(t.peers).map(function(x) {
				return E('option', { 'value': x.id, 'selected': x.id === p.exitNode ? '' : null }, [ x.name || x.dnsName || x.id ]);
			})));

		var save = function() {
			var routes = model.parseRoutes(el.advertiseRoutes.value);
			var host = el.hostname.value.trim();
			if (routes.error)
				return notify({ error: 'invalid', field: 'advertiseRoutes' });
			if (!model.validHostname(host))
				return notify({ error: 'invalid', field: 'hostname' });
			var prefs = model.changedPrefs(p, {
				acceptDns: el.acceptDns.checked, acceptRoutes: el.acceptRoutes.checked,
				advertiseExitNode: el.advertiseExitNode.checked, advertiseRoutes: routes.list,
				exitNode: el.exitNode.value, exitNodeAllowLan: el.exitNodeAllowLan.checked,
				shieldsUp: el.shieldsUp.checked, hostname: host
			});
			if (!Object.keys(prefs).length)
				return Promise.resolve();
			return callTsSet(prefs).then(function(r) {
				notify(r, _('Saved.'));
				return L.resolveDefault(callTsGet(), null);
			}).then(function(x) { self.ts = x; self.draw(); });
		};

		var rows = [].concat(
			check('acceptDns', p.acceptDns, _('Accept DNS')),
			check('acceptRoutes', p.acceptRoutes, _('Accept routes')),
			check('advertiseExitNode', p.advertiseExitNode, _('Offer as exit node')),
			text('advertiseRoutes', (p.advertiseRoutes || []).join(', '), _('Advertised routes'), _('Prefixes, separated by commas')),
			[
				E('label', { 'for': 'vx-ts-exitNode' }, [ _('Use exit node') ]),
				E('div', {}, [ el.exitNode, E('div', { 'class': 'vx-hint' }, [ _('Sends this router\'s own internet traffic through that peer.') ]) ])
			],
			check('exitNodeAllowLan', p.exitNodeAllowLan, _('LAN access through the exit node')),
			check('shieldsUp', p.shieldsUp, _('Shields up'), _('Refuse incoming connections from the tailnet.')),
			text('hostname', p.hostname, _('Hostname'), _('Empty: the system host name'))
		);

		return [
			E('div', {
				'class': 'vx-form',
				'input': function() { self.tsEdited = true; },
				'change': function() { self.tsEdited = true; }
			}, rows),
			E('div', { 'class': 'vx-actions' }, [
				E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action', 'click': ui.createHandlerFn(this, save) }, [ _('Save') ])
			])
		];
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
