'use strict';
'require view';
'require rpc';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.addons.table as tbl';
'require vantage.addons.devicon as devicon';

/* Network -> Blocked devices (admin/network/vantage_blocked): lists devices
   blocked by inet vantage_block, lets admins unblock a row, block a known
   device or arbitrary MAC with confirmation, and re-apply missing rules. */

var callCaps = rpc.declare({ object: 'luci.vantage.actions', method: 'caps' });
var callBlocked = rpc.declare({ object: 'luci.vantage.actions', method: 'blocked' });
var callBlock = rpc.declare({ object: 'luci.vantage.actions', method: 'block', params: [ 'mac', 'note' ] });
var callUnblock = rpc.declare({ object: 'luci.vantage.actions', method: 'unblock', params: [ 'mac' ] });
var callReapply = rpc.declare({ object: 'luci.vantage.actions', method: 'reapply' });
var callDevices = rpc.declare({ object: 'luci.vantage.addons', method: 'devices' });

var cssPromise = null;

function loadCss() {
	if (cssPromise) return cssPromise;
	cssPromise = fetch(L.resource('vantage/addons/actions.css') + '?v=' + L.env.resource_version)
		.then(function(r) { return r.ok ? r.text() : ''; })
		.then(function(text) {
			if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
			var sheet = new CSSStyleSheet();
			sheet.replaceSync(text);
			document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
		}).catch(function() {});
	return cssPromise;
}

function deviceMap(devicesRes) {
	var map = {};
	var list = devicesRes && Array.isArray(devicesRes.devices) ? devicesRes.devices : [];
	list.forEach(function(d) {
		var m = d && kit.normMac(d.mac);
		if (m && m !== 'router') map[m] = d;
	});
	return map;
}

function mergeRows(blockedRes, devicesRes) {
	var dmap = deviceMap(devicesRes);
	var rows = blockedRes && Array.isArray(blockedRes.rows) ? blockedRes.rows : [];
	return rows.map(function(r) {
		var mac = kit.normMac(r.mac) || r.mac;
		var dev = dmap[mac] || { mac: mac, name: kit.mac(mac), src: null };
		return {
			mac: mac,
			note: r.note || '',
			since: r.since || 0,
			hits: r.hits,
			device: dev,
			seen: dev.seen != null ? dev.seen : null
		};
	});
}

function pickableDevices(blockedRes, devicesRes) {
	var blocked = {};
	(blockedRes && Array.isArray(blockedRes.rows) ? blockedRes.rows : []).forEach(function(r) {
		var m = kit.normMac(r.mac);
		if (m) blocked[m] = true;
	});
	var list = devicesRes && Array.isArray(devicesRes.devices) ? devicesRes.devices : [];
	return list.filter(function(d) {
		var m = d && kit.normMac(d.mac);
		return m && m !== 'router' && !blocked[m];
	});
}

function statusInfo(caps) {
	if (!caps || caps.error)
		return { kind: 'err', text: _('The blocking service does not answer.'), missing: true, silent: true };
	if (caps && caps.table === 'ok')
		return { kind: 'ok', text: _('Rules active'), missing: false };
	return { kind: 'warn', text: _('Rules missing: the firewall table was not found; press Re-apply'), missing: true };
}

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

function errorText(code) {
	if (code === 'too_large') return _('The maximum number of blocked devices has been reached.');
	if (code === 'unavailable') return _('Could not update the firewall table.');
	return _('Enter a valid device MAC address (router and access point addresses cannot be blocked).');
}

return view.extend({
	title: _('Blocked devices'),
	mergeRows: mergeRows,
	pickableDevices: pickableDevices,
	statusInfo: statusInfo,

	load: function() {
		return Promise.all([
			kit.css(),
			loadCss(),
			acl.load(),
			L.resolveDefault(callCaps(), null),
			L.resolveDefault(callBlocked(), null),
			L.resolveDefault(callDevices(), null)
		]);
	},

	render: function(loaded) {
		var state = {
			caps: loaded[3],
			blocked: loaded[4],
			devices: loaded[5]
		};
		var canBlock = acl.can('luci.vantage.actions', 'block');
		var canUnblock = acl.can('luci.vantage.actions', 'unblock');
		var canReapply = acl.can('luci.vantage.actions', 'reapply');
		var lb = labels();

		var root = E('div', { 'class': 'vx-app vx-blocked' }, [ nav.head('blocked') ]);
		kit.applyPrivate(root);

		var statusBox = E('div');
		var statusPillSlot = E('span');
		var msgBox = E('div');
		var pickerSlot = E('div');
		var tableSlot = E('div');

		function clearNode(n) {
			while (n.firstChild) n.removeChild(n.firstChild);
		}

		function showMsg(kind, text) {
			clearNode(msgBox);
			if (text) msgBox.appendChild(kit.banner(kind, text));
		}

		function reloadData() {
			return Promise.all([
				L.resolveDefault(callCaps(), state.caps),
				L.resolveDefault(callBlocked(), state.blocked),
				L.resolveDefault(callDevices(), state.devices)
			]).then(function(r) {
				state.caps = r[0];
				state.blocked = r[1];
				state.devices = r[2];
				paint();
			});
		}

		var tableView = tbl.create({
			columns: [
				{
					key: 'name',
					label: _('Device'),
					sort: function(r) { return kit.displayName(r.device, lb.names); },
					render: function(r) {
						return E('span', { 'class': 'vx-devcell' }, [
							devicon.el({ mac: r.device.mac, name: r.device.name, vendor: r.device.vendor, icon: r.device.icon }, true),
							kit.deviceLink(r.device, lb)
						]);
					}
				},
				{
					key: 'mac',
					label: _('MAC address'),
					render: function(r) { return E('span', { 'class': 'vx-mono' }, [ kit.sens(kit.mac(r.mac)) ]); }
				},
				{
					key: 'note',
					label: _('Note'),
					render: function(r) { return r.note ? kit.sens(r.note) : ''; }
				},
				{
					key: 'since',
					label: _('Blocked since'),
					num: true,
					render: function(r) { return r.since ? kit.when(r.since) : ''; }
				},
				{
					key: 'seen',
					label: _('Last seen'),
					num: true,
					render: function(r) { return r.seen != null ? kit.ago(r.seen) : ''; }
				},
				{
					key: 'action',
					label: _('Action'),
					cls: 'vx-num',
					sort: false,
					render: function(r) {
						if (!canUnblock) return '';
						var btn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Unblock') ]);
						btn.addEventListener('click', function() {
							btn.disabled = true;
							showMsg(null, null);
							L.resolveDefault(callUnblock(r.mac), { error: 'unavailable' }).then(function(res) {
								btn.disabled = false;
								if (!res || res.error || !res.ok) {
									showMsg('err', errorText(res && res.error));
									return;
								}
								showMsg('ok', _('Device unblocked.'));
								reloadData();
							});
						});
						return btn;
					}
				}
			],
			search: function(r) {
				return [ kit.displayName(r.device, lb.names), r.mac, r.note ].join(' ');
			},
			placeholder: _('Filter devices'),
			empty: _('No device is blocked.'),
			sort: { key: 'since', desc: true }
		});
		tableSlot.appendChild(tableView.el);

		function openPicker() {
			clearNode(pickerSlot);
			showMsg(null, null);
			var choices = pickableDevices(state.blocked, state.devices);
			var select = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Known device') }, [
				E('option', { 'value': '' }, [ _('Enter MAC address manually') ])
			].concat(choices.map(function(d) {
				var name = kit.displayName(d, lb.names);
				return E('option', { 'value': kit.normMac(d.mac) }, [ name + ' (' + kit.mac(d.mac) + ')' ]);
			})));
			var macIn = E('input', {
				'type': 'text',
				'class': 'cbi-input-text vx-sens',
				'placeholder': '00:00:5E:00:53:01',
				'aria-label': _('MAC address')
			});
			var updateConfirm = function() {
				confirmText.textContent = _('Block internet for %s? It stays on your network but cannot reach the internet until you unblock it.').format(macIn.value.trim() || _('this device'));
			};
			select.addEventListener('change', function() {
				if (select.value) {
					macIn.value = select.value;
					updateConfirm();
				}
			});
			var noteIn = E('input', {
				'type': 'text',
				'class': 'cbi-input-text vx-sens',
				'maxlength': '64',
				'placeholder': _('Optional note (up to 64 characters)'),
				'aria-label': _('Optional note')
			});
			var errLine = E('div');
			var confirmText = E('p', {}, [ _('Block internet for %s? It stays on your network but cannot reach the internet until you unblock it.').format(_('this device')) ]);
			macIn.addEventListener('input', updateConfirm);
			var blockBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-negative' }, [ _('Block') ]);
			var cancelBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Cancel') ]);
			cancelBtn.addEventListener('click', function() { clearNode(pickerSlot); });
			blockBtn.addEventListener('click', function() {
				clearNode(errLine);
				var mac = String(macIn.value || '').trim();
				if (!mac) {
					errLine.appendChild(kit.banner('err', _('Enter a MAC address or pick a known device.')));
					return;
				}
				blockBtn.disabled = true;
				L.resolveDefault(callBlock(mac, noteIn.value || ''), { error: 'unavailable' }).then(function(res) {
					blockBtn.disabled = false;
					if (!res || res.error || !res.ok) {
						errLine.appendChild(kit.banner('err', errorText(res && res.error)));
						return;
					}
					clearNode(pickerSlot);
					showMsg('ok', _('Device blocked.'));
					reloadData();
				});
			});

			pickerSlot.appendChild(E('div', { 'class': 'vx-dialog', 'role': 'dialog', 'aria-label': _('Block a device') }, [
				E('div', { 'class': 'vx-form' }, [
					E('label', {}, [ _('Known device') ]), select,
					E('label', {}, [ _('MAC address') ]), macIn,
					E('label', {}, [ _('Note') ]), noteIn
				]),
				confirmText,
				errLine,
				E('div', { 'class': 'vx-actions' }, [ blockBtn, cancelBtn ])
			]));
		}

		function paint() {
			clearNode(statusBox);
			clearNode(statusPillSlot);
			var st = statusInfo(state.caps);
			if (!st.missing) {
				statusPillSlot.appendChild(E('span', { 'class': 'vx-pill is-ok' }, [
					E('span', { 'class': 'vx-dot is-ok', 'aria-hidden': 'true' }),
					st.text
				]));
			}
			else {
				var row = E('div', { 'class': 'vx-status-row' }, [
					kit.banner(st.kind, st.text)
				]);
				if (canReapply && !st.silent) {
					var reapplyBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Re-apply') ]);
					reapplyBtn.addEventListener('click', function() {
						reapplyBtn.disabled = true;
						showMsg(null, null);
						L.resolveDefault(callReapply(), { ok: false }).then(function(res) {
							reapplyBtn.disabled = false;
							if (!res || !res.ok)
								showMsg('err', _('Could not re-apply firewall rules.'));
							else
								showMsg('ok', _('Firewall rules applied.'));
							reloadData();
						});
					});
					row.appendChild(reapplyBtn);
				}
				statusBox.appendChild(row);
			}
			/* no answer is not an empty list */
			tableSlot.hidden = !state.blocked || !Array.isArray(state.blocked.rows);
			tableView.update(mergeRows(state.blocked, state.devices));
		}

		var headActions = [];
		if (canBlock) {
			var addBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-negative' }, [ _('Block a device...') ]);
			addBtn.addEventListener('click', openPicker);
			headActions.push(addBtn);
		}

		root.appendChild(kit.card(null, [
			E('div', { 'class': 'vx-card-head' }, [
				E('h3', { 'class': 'vx-card-title' }, [ _('Block list') ]),
				statusPillSlot,
				E('div', { 'class': 'vx-blocked-head-actions' }, headActions)
			]),
			statusBox,
			msgBox,
			pickerSlot,
			tableSlot
		]));

		paint();
		return root;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
