'use strict';
'require baseclass';
'require rpc';
'require dom';

/* Device page panel (vantage/addons/panel/actions.js): per-device controls
   for blocking internet, recording a bounded RAM-only packet capture, and
   renaming (Vantage alias and/or static DHCP name). Each control renders only
   when its ACL method is granted and its capability is present. */

var callCaps = rpc.declare({ object: 'luci.vantage.actions', method: 'caps' });
var callBlocked = rpc.declare({ object: 'luci.vantage.actions', method: 'blocked' });
var callBlock = rpc.declare({ object: 'luci.vantage.actions', method: 'block', params: [ 'mac', 'note' ] });
var callUnblock = rpc.declare({ object: 'luci.vantage.actions', method: 'unblock', params: [ 'mac' ] });
var callCaptureStart = rpc.declare({ object: 'luci.vantage.actions', method: 'capture_start', params: [ 'mac', 'seconds' ] });
var callCaptureStatus = rpc.declare({ object: 'luci.vantage.actions', method: 'capture_status', params: [ 'id' ] });
var callCaptureStop = rpc.declare({ object: 'luci.vantage.actions', method: 'capture_stop', params: [ 'id' ] });
var callCaptureDiscard = rpc.declare({ object: 'luci.vantage.actions', method: 'capture_discard', params: [ 'id' ] });
var callDhcpGet = rpc.declare({ object: 'luci.vantage.actions', method: 'dhcp_name_get', params: [ 'mac' ] });
var callDhcpSet = rpc.declare({ object: 'luci.vantage.actions', method: 'dhcp_name_set', params: [ 'mac', 'name', 'ip' ] });
var callDhcpClear = rpc.declare({ object: 'luci.vantage.actions', method: 'dhcp_name_clear', params: [ 'mac' ] });
var callSetAlias = rpc.declare({ object: 'luci.vantage', method: 'set_alias', params: [ 'mac', 'name', 'icon' ] });

var ICONS = [ 'phone', 'laptop', 'tablet', 'desktop', 'tv', 'speaker', 'printer', 'camera', 'console', 'watch', 'iot', 'router', 'device' ];
var RE_LABEL = /^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/;
var RE_IPV4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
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

function isPrivateMac(mac) {
	if (typeof mac !== 'string' || mac.length < 2) return false;
	var first = parseInt(mac.substring(0, 2), 16);
	return isFinite(first) && (first & 2) === 2;
}

function validateDhcpLabel(s) {
	var v = String(s == null ? '' : s).trim();
	return RE_LABEL.test(v) ? v : null;
}

function validateIpv4(s) {
	var m = RE_IPV4.exec(String(s == null ? '' : s).trim());
	if (!m) return null;
	for (var i = 1; i <= 4; i++) {
		var n = parseInt(m[i], 10);
		if (n < 0 || n > 255) return null;
	}
	return m[0];
}

function pad2(n) {
	return (n < 10 ? '0' : '') + n;
}

function captureFilename(name, nowDate) {
	var clean = String(name || 'device').replace(/[^A-Za-z0-9._-]+/g, '-').replace(/^-+|-+$/g, '');
	if (!clean) clean = 'device';
	var d = nowDate || new Date();
	var stamp = d.getFullYear() + pad2(d.getMonth() + 1) + pad2(d.getDate()) + '-' + pad2(d.getHours()) + pad2(d.getMinutes());
	return clean + '-' + stamp + '.pcap';
}

function cgiDownloadUrl(env) {
	var e = env || (typeof L !== 'undefined' && L.env) || {};
	var base = typeof e.cgi_base === 'string' && /^\/[A-Za-z0-9/_-]*$/.test(e.cgi_base) ? e.cgi_base : '/cgi-bin';
	return base.replace(/\/+$/, '') + '/cgi-download';
}

function buildDownloadFields(id, filename, env) {
	var e = env || (typeof L !== 'undefined' && L.env) || {};
	return {
		action: cgiDownloadUrl(e),
		sessionid: e.sessionid || '',
		path: '/var/run/vantage-capture/' + id + '.pcap',
		filename: filename,
		mimetype: 'application/vnd.tcpdump.pcap'
	};
}

function errorMessage(code) {
	switch (code) {
	case 'busy': return _('Another packet capture is already running on the router.');
	case 'rate': return _('Capture rate limit reached. Try again later.');
	case 'no_tcpdump': return _('Install tcpdump-mini to capture traffic.');
	case 'not_found': return _('This device or its network interface is not available.');
	case 'taken': return _('That name or IP address is already used by another device.');
	case 'not_ours': return _('This name is set in DHCP and DNS settings.');
	case 'too_large': return _('The maximum number of blocked devices has been reached.');
	case 'unavailable': return _('Action failed on the router.');
	default: return _('Invalid value.');
	}
}

function deviceLabel(ctx) {
	var d = ctx.device;
	if (!d) return ctx.mac;
	return ctx.kit.displayName(d, {
		'private': _('Private address %s'),
		'router': _('This router')
	});
}

function permissions(acl) {
	return {
		caps: acl.can('luci.vantage.actions', 'caps'),
		block: acl.can('luci.vantage.actions', 'blocked') && acl.can('luci.vantage.actions', 'block') && acl.can('luci.vantage.actions', 'unblock'),
		capture: acl.can('luci.vantage.actions', 'capture_start') && acl.can('luci.vantage.actions', 'capture_status') &&
			acl.can('luci.vantage.actions', 'capture_stop') && acl.can('luci.vantage.actions', 'capture_discard'),
		dhcp: acl.can('luci.vantage.actions', 'dhcp_name_get') && acl.can('luci.vantage.actions', 'dhcp_name_set') &&
			acl.can('luci.vantage.actions', 'dhcp_name_clear'),
		alias: acl.can('luci.vantage', 'set_alias')
	};
}

return baseclass.extend({
	order: 40,
	poll: 0,
	title: function() { return _('Controls'); },

	isPrivateMac: isPrivateMac,
	validateDhcpLabel: validateDhcpLabel,
	captureFilename: captureFilename,
	buildDownloadFields: buildDownloadFields,
	errorMessage: errorMessage,
	permissions: permissions,

	load: function(ctx) {
		if (!ctx || !ctx.mac || ctx.mac === 'router' || !ctx.acl)
			return Promise.resolve(null);
		var p = permissions(ctx.acl);
		if (!p.caps && !p.alias)
			return Promise.resolve(null);
		return Promise.all([
			loadCss(),
			p.caps ? L.resolveDefault(callCaps(), null) : Promise.resolve(null),
			p.block ? L.resolveDefault(callBlocked(), null) : Promise.resolve(null),
			p.dhcp ? L.resolveDefault(callDhcpGet(ctx.mac), null) : Promise.resolve(null)
		]).then(function(res) {
			return {
				perm: p,
				caps: res[1],
				blocked: res[2],
				dhcp: res[3]
			};
		});
	},

	render: function(data, ctx) {
		if (!data || !ctx || ctx.mac === 'router')
			return null;

		var self = this;
		var state = {
			caps: data.caps,
			blocked: data.blocked,
			dhcp: data.dhcp,
			perm: data.perm,
			capTimer: null,
			capId: null,
			capSeconds: 30
		};

		var root = E('div', { 'class': 'vx-actions-panel' });
		var statusBox = E('div');
		var msgBox = E('div');
		var row = E('div', { 'class': 'vx-actions' });
		var dialogSlot = E('div');
		/* of its own: a running capture is drawn again every second */
		var capSlot = E('div');
		root.appendChild(statusBox);
		root.appendChild(row);
		root.appendChild(msgBox);
		root.appendChild(dialogSlot);
		root.appendChild(capSlot);

		function clearNode(n) {
			while (n.firstChild) n.removeChild(n.firstChild);
		}

		function showMsg(kind, text) {
			clearNode(msgBox);
			if (text) msgBox.appendChild(ctx.kit.banner(kind, text));
		}

		function stopCapPoll() {
			if (state.capTimer) {
				clearInterval(state.capTimer);
				state.capTimer = null;
			}
		}

		function findBlockedRow() {
			var rows = state.blocked && Array.isArray(state.blocked.rows) ? state.blocked.rows : [];
			for (var i = 0; i < rows.length; i++) {
				if (rows[i] && rows[i].mac === ctx.mac) return rows[i];
			}
			return null;
		}

		function refreshState() {
			var p = state.perm;
			return Promise.all([
				p.caps ? L.resolveDefault(callCaps(), state.caps) : Promise.resolve(state.caps),
				p.block ? L.resolveDefault(callBlocked(), state.blocked) : Promise.resolve(state.blocked),
				p.dhcp ? L.resolveDefault(callDhcpGet(ctx.mac), state.dhcp) : Promise.resolve(state.dhcp)
			]).then(function(r) {
				state.caps = r[0];
				state.blocked = r[1];
				state.dhcp = r[2];
				paintControls();
			});
		}

		function openBlockDialog() {
			clearNode(dialogSlot);
			showMsg(null, null);
			var devName = deviceLabel(ctx);
			var noteInput = E('input', {
				'type': 'text',
				'class': 'cbi-input-text vx-sens',
				'maxlength': '64',
				'placeholder': _('Optional note (up to 64 characters)'),
				'aria-label': _('Optional note')
			});
			var errLine = E('div');
			var blockBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-negative vx-btn-danger' }, [ _('Block') ]);
			var cancelBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Cancel') ]);

			cancelBtn.addEventListener('click', function() { clearNode(dialogSlot); });
			blockBtn.addEventListener('click', function() {
				blockBtn.disabled = true;
				clearNode(errLine);
				L.resolveDefault(callBlock(ctx.mac, noteInput.value || ''), { error: 'unavailable' }).then(function(res) {
					blockBtn.disabled = false;
					if (!res || res.error || !res.ok) {
						errLine.appendChild(ctx.kit.banner('err', errorMessage(res && res.error)));
						return;
					}
					clearNode(dialogSlot);
					showMsg('ok', _('Internet access blocked.'));
					refreshState();
				});
			});

			var kids = [
				E('p', {}, [ _('Block internet for %s? It stays on your network but cannot reach the internet until you unblock it.').format(devName) ])
			];
			if (isPrivateMac(ctx.mac))
				kids.push(E('p', { 'class': 'vx-muted' }, [ _('This device uses a private address; if it changes the address, the block no longer applies.') ]));
			if (ctx.device && ctx.device.attach && ctx.device.attach.kind === 'ap')
				kids.push(E('p', { 'class': 'vx-muted' }, [ _('It stays connected to %s; only its internet is blocked (the router does the blocking).').format(ctx.device.attach.ap || '?') ]));
			kids.push(noteInput, errLine, E('div', { 'class': 'vx-actions' }, [ blockBtn, cancelBtn ]));

			dialogSlot.appendChild(E('div', { 'class': 'vx-dialog', 'role': 'dialog', 'aria-label': _('Block internet') }, kids));
		}

		function triggerDownload(id) {
			var fname = captureFilename(deviceLabel(ctx));
			var fields = buildDownloadFields(id, fname);
			var form = E('form', {
				'method': 'POST',
				'action': /* dom-safe: validated same-origin cgi_base + /cgi-download */ cgiDownloadUrl(),
				'hidden': 'hidden'
			}, [
				E('input', { 'type': 'hidden', 'name': 'sessionid', 'value': fields.sessionid }),
				E('input', { 'type': 'hidden', 'name': 'path', 'value': fields.path }),
				E('input', { 'type': 'hidden', 'name': 'filename', 'value': fields.filename }),
				E('input', { 'type': 'hidden', 'name': 'mimetype', 'value': fields.mimetype })
			]);
			capSlot.appendChild(form);
			if (typeof form.submit === 'function')
				form.submit();
			setTimeout(function() {
				L.resolveDefault(callCaptureDiscard(id), null).then(function() {
					state.capId = null;
					clearNode(capSlot);
					showMsg('info', _('Capture download started; temporary file removed from the router.'));
				});
			}, 5000);
		}

		function paintCaptureStatus(id, st) {
			clearNode(capSlot);
			if (!st || st.error && st.state !== 'error') {
				stopCapPoll();
				capSlot.appendChild(E('div', { 'class': 'vx-dialog' }, [
					ctx.kit.banner('err', errorMessage(st && st.error)),
					E('div', { 'class': 'vx-actions' }, [
						E('button', { 'type': 'button', 'class': 'btn cbi-button', 'click': function() { clearNode(capSlot); } }, [ _('Close') ])
					])
				]));
				return;
			}
			if (st.state === 'running') {
				var pct = state.capSeconds > 0 ? Math.min(100, Math.max(0, Math.round(((state.capSeconds - (st.left_s || 0)) / state.capSeconds) * 100))) : 0;
				var stopBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-negative vx-btn-danger' }, [ _('Stop now') ]);
				stopBtn.addEventListener('click', function() {
					stopBtn.disabled = true;
					L.resolveDefault(callCaptureStop(id), null);
				});
				var fill = E('div', { 'class': 'vx-progress-fill' });
				fill.style.width = pct + '%';
				capSlot.appendChild(E('div', { 'class': 'vx-dialog', 'role': 'status' }, [
					E('p', {}, [ _('%d s remaining').format(st.left_s || 0) + ' · ' + ctx.kit.bytes(st.bytes || 0) ]),
					E('div', { 'class': 'vx-progress' }, [ fill ]),
					E('div', { 'class': 'vx-actions' }, [ stopBtn ])
				]));
				return;
			}
			stopCapPoll();
			if (st.state === 'error') {
				var closeErrBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Discard') ]);
				closeErrBtn.addEventListener('click', function() {
					L.resolveDefault(callCaptureDiscard(id), null).then(function() {
						state.capId = null;
						clearNode(capSlot);
					});
				});
				capSlot.appendChild(E('div', { 'class': 'vx-dialog' }, [
					ctx.kit.banner('err', errorMessage(st.error)),
					E('div', { 'class': 'vx-actions' }, [ closeErrBtn ])
				]));
				return;
			}
			var dlBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action' }, [ _('Download') ]);
			var discardBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Discard') ]);
			dlBtn.addEventListener('click', function() {
				dlBtn.disabled = true;
				triggerDownload(id);
			});
			discardBtn.addEventListener('click', function() {
				discardBtn.disabled = true;
				L.resolveDefault(callCaptureDiscard(id), null).then(function() {
					state.capId = null;
					clearNode(capSlot);
				});
			});
			var summary = ctx.kit.bytes(st.bytes || 0);
			if (st.packets != null)
				summary += ' · ' + _('%s packets').format(ctx.kit.count(st.packets));
			var kids = [];
			if (st.state === 'stopped_cap')
				kids.push(ctx.kit.banner('warn', _('Stopped early at the %s size limit.').format(ctx.kit.bytes(st.bytes || 0))));
			kids.push(E('p', {}, [ _('Capture ready: %s').format(summary) ]));
			kids.push(E('div', { 'class': 'vx-actions' }, [ dlBtn, discardBtn ]));
			capSlot.appendChild(E('div', { 'class': 'vx-dialog', 'role': 'dialog', 'aria-label': _('Packet capture') }, kids));
		}

		function openCaptureDialog() {
			clearNode(dialogSlot);
			showMsg(null, null);
			var durSelect = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Capture duration') }, [
				E('option', { 'value': '10' }, [ _('10 seconds') ]),
				E('option', { 'value': '30', 'selected': 'selected' }, [ _('30 seconds') ]),
				E('option', { 'value': '60' }, [ _('60 seconds') ])
			]);
			durSelect.value = '30';
			var errLine = E('div');
			var startBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action' }, [ _('Start') ]);
			var cancelBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Cancel') ]);

			cancelBtn.addEventListener('click', function() { clearNode(dialogSlot); });
			startBtn.addEventListener('click', function() {
				var secs = parseInt(durSelect.value, 10) || 30;
				state.capSeconds = secs;
				startBtn.disabled = true;
				clearNode(errLine);
				L.resolveDefault(callCaptureStart(ctx.mac, secs), { error: 'unavailable' }).then(function(res) {
					startBtn.disabled = false;
					if (!res || res.error || !res.id) {
						errLine.appendChild(ctx.kit.banner('err', errorMessage(res && res.error)));
						return;
					}
					state.capId = res.id;
					clearNode(dialogSlot);
					paintCaptureStatus(res.id, { state: 'running', bytes: 0, left_s: secs });
					stopCapPoll();
					state.capTimer = setInterval(function() {
						L.resolveDefault(callCaptureStatus(res.id), null).then(function(st) {
							if (st) paintCaptureStatus(res.id, st);
						});
					}, 1000);
				});
			});

			var kids = [
				E('p', {}, [ _('Captures everything this device sends and receives through the router, including contents of unencrypted traffic.') ])
			];
			if (ctx.device && ctx.device.attach && ctx.device.attach.kind === 'ap')
				kids.push(E('p', { 'class': 'vx-muted' }, [ _('Traffic between two devices behind the same access point does not pass through this router and is not captured.') ]));
			kids.push(
				E('div', { 'class': 'vx-field-row' }, [
					E('label', {}, [ _('Duration') ]),
					durSelect
				]),
				errLine,
				E('div', { 'class': 'vx-actions' }, [ startBtn, cancelBtn ])
			);
			dialogSlot.appendChild(E('div', { 'class': 'vx-dialog', 'role': 'dialog', 'aria-label': _('Record 30 s of traffic') }, kids));
		}

		function openRenameDialog() {
			clearNode(dialogSlot);
			showMsg(null, null);
			var p = state.perm;
			var activeTab = p.alias ? 'alias' : 'dhcp';
			var body = E('div');
			var tabBtns = {};

			function buildAliasBody() {
				clearNode(body);
				var chosenIcon = (ctx.device && ctx.device.icon) || '';
				var curAlias = (ctx.device && ctx.device.src === 'alias' && ctx.device.name) ? ctx.device.name : '';
				var nameIn = E('input', {
					'type': 'text',
					'class': 'cbi-input-text vx-sens',
					'value': curAlias,
					'maxlength': '96',
					'placeholder': _('Vantage name (leave empty to clear)'),
					'aria-label': _('Vantage name')
				});
				nameIn.value = curAlias;
				var iconButtons = [];
				var iconGrid = E('div', { 'class': 'vx-icon-grid', 'role': 'group', 'aria-label': _('Device icon') }, ICONS.map(function(ic) {
					var b = E('button', {
						'type': 'button',
						'class': 'btn cbi-button vx-icon-pick',
						'aria-pressed': String(chosenIcon === ic)
					}, [ ic ]);
					b.addEventListener('click', function() {
						chosenIcon = chosenIcon === ic ? '' : ic;
						iconButtons.forEach(function(btn) {
							btn.setAttribute('aria-pressed', String(btn.textContent === chosenIcon));
						});
					});
					iconButtons.push(b);
					return b;
				}));
				var errLine = E('div');
				var saveBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action' }, [ _('Save') ]);
				var cancelBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Cancel') ]);
				cancelBtn.addEventListener('click', function() { clearNode(dialogSlot); });
				saveBtn.addEventListener('click', function() {
					saveBtn.disabled = true;
					clearNode(errLine);
					L.resolveDefault(callSetAlias(ctx.mac, nameIn.value, chosenIcon), { ok: false }).then(function(res) {
						saveBtn.disabled = false;
						if (!res || !res.ok) {
							errLine.appendChild(ctx.kit.banner('err', _('Could not save Vantage name.')));
							return;
						}
						if (ctx.device) {
							var saved = nameIn.value.trim();
							if (saved) ctx.device.name = saved;
							ctx.device.src = saved ? 'alias' : null;
							ctx.device.icon = chosenIcon || null;
						}
						clearNode(dialogSlot);
						showMsg('ok', _('Vantage name updated.'));
					});
				});
				body.appendChild(E('div', { 'class': 'vx-form' }, [
					E('label', {}, [ _('Name') ]), nameIn,
					E('label', {}, [ _('Icon') ]), iconGrid
				]));
				body.appendChild(errLine);
				body.appendChild(E('div', { 'class': 'vx-actions' }, [ saveBtn, cancelBtn ]));
			}

			function buildDhcpBody() {
				clearNode(body);
				var dhcp = state.dhcp || { ours: true };
				if (dhcp.ours === false) {
					var roClose = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Close') ]);
					roClose.addEventListener('click', function() { clearNode(dialogSlot); });
					body.appendChild(E('p', {}, [ dhcp.name ? dhcp.name + (dhcp.ip ? ' (' + dhcp.ip + ')' : '') : _('Managed entry') ]));
					body.appendChild(ctx.kit.banner('info', _('This name is set in DHCP and DNS settings.')));
					body.appendChild(E('div', { 'class': 'vx-actions' }, [ roClose ]));
					return;
				}
				var labelIn = E('input', {
					'type': 'text',
					'class': 'cbi-input-text vx-sens',
					'value': dhcp.name || '',
					'maxlength': '63',
					'placeholder': 'client-01',
					'aria-label': _('DHCP hostname')
				});
				labelIn.value = dhcp.name || '';
				var suggestedIp = dhcp.ip || (ctx.device && ctx.device.ip4 && ctx.device.ip4[0]) || '';
				var fixChk = E('input', { 'type': 'checkbox', 'aria-label': _('Also fix its address') });
				if (dhcp.ip) fixChk.checked = true;
				var ipIn = E('input', {
					'type': 'text',
					'class': 'cbi-input-text vx-sens',
					'value': suggestedIp,
					'placeholder': '192.0.2.23',
					'aria-label': _('Fixed IPv4 address')
				});
				ipIn.value = suggestedIp;
				var errLine = E('div');
				var saveBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action' }, [ _('Save') ]);
				var clearBtn = dhcp.name ? E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Clear') ]) : '';
				var cancelBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Cancel') ]);
				cancelBtn.addEventListener('click', function() { clearNode(dialogSlot); });
				saveBtn.addEventListener('click', function() {
					clearNode(errLine);
					var lbl = validateDhcpLabel(labelIn.value);
					if (!lbl) {
						errLine.appendChild(ctx.kit.banner('err', _('Enter a valid hostname label (letters, digits, hyphens).')));
						return;
					}
					var ipVal = '';
					if (fixChk.checked) {
						ipVal = validateIpv4(ipIn.value);
						if (!ipVal) {
							errLine.appendChild(ctx.kit.banner('err', _('Enter a valid IPv4 address.')));
							return;
						}
					}
					saveBtn.disabled = true;
					L.resolveDefault(callDhcpSet(ctx.mac, lbl, ipVal), { error: 'unavailable' }).then(function(res) {
						saveBtn.disabled = false;
						if (!res || res.error || !res.ok) {
							errLine.appendChild(ctx.kit.banner('err', errorMessage(res && res.error)));
							return;
						}
						clearNode(dialogSlot);
						showMsg('ok', _('DHCP name updated.'));
						refreshState();
					});
				});
				if (clearBtn) {
					clearBtn.addEventListener('click', function() {
						clearBtn.disabled = true;
						clearNode(errLine);
						L.resolveDefault(callDhcpClear(ctx.mac), { error: 'unavailable' }).then(function(res) {
							clearBtn.disabled = false;
							if (!res || res.error || !res.ok) {
								errLine.appendChild(ctx.kit.banner('err', errorMessage(res && res.error)));
								return;
							}
							clearNode(dialogSlot);
							showMsg('ok', _('DHCP name removed.'));
							refreshState();
						});
					});
				}
				var fixLabel = suggestedIp ? _('Also fix its address to %s').format(suggestedIp) : _('Also fix its IPv4 address');
				body.appendChild(E('div', { 'class': 'vx-form' }, [
					E('label', {}, [ _('DHCP name') ]), labelIn,
					E('label', {}, [ fixChk, ' ', fixLabel ]), ipIn
				]));
				body.appendChild(errLine);
				body.appendChild(E('div', { 'class': 'vx-actions' }, [ saveBtn, clearBtn, cancelBtn ]));
			}

			function switchTab(which) {
				activeTab = which;
				if (tabBtns.alias) tabBtns.alias.setAttribute('aria-selected', String(which === 'alias'));
				if (tabBtns.dhcp) tabBtns.dhcp.setAttribute('aria-selected', String(which === 'dhcp'));
				if (which === 'alias') buildAliasBody();
				else buildDhcpBody();
			}

			var tabBar = E('div', { 'class': 'vx-tabs', 'role': 'tablist' });
			if (p.alias) {
				tabBtns.alias = E('button', { 'type': 'button', 'class': 'btn cbi-button vx-tab', 'role': 'tab', 'aria-selected': 'false' }, [ _('Vantage name') ]);
				tabBtns.alias.addEventListener('click', function() { switchTab('alias'); });
				tabBar.appendChild(tabBtns.alias);
			}
			if (p.dhcp) {
				tabBtns.dhcp = E('button', { 'type': 'button', 'class': 'btn cbi-button vx-tab', 'role': 'tab', 'aria-selected': 'false' }, [ _('DHCP name') ]);
				tabBtns.dhcp.addEventListener('click', function() { switchTab('dhcp'); });
				tabBar.appendChild(tabBtns.dhcp);
			}
			dialogSlot.appendChild(E('div', { 'class': 'vx-dialog', 'role': 'dialog', 'aria-label': _('Rename') }, [ tabBar, body ]));
			switchTab(activeTab);
		}

		function paintControls() {
			clearNode(statusBox);
			clearNode(row);
			var p = state.perm, c = state.caps || {};
			var bRow = p.block ? findBlockedRow() : null;

			if (p.block && c.nft) {
				if (bRow) {
					var sinceText = _('Internet blocked since %s').format(ctx.kit.when(bRow.since));
					statusBox.appendChild(ctx.kit.banner('warn', bRow.note ? sinceText + ' — ' + bRow.note : sinceText));
					var unblockBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Unblock') ]);
					unblockBtn.addEventListener('click', function() {
						unblockBtn.disabled = true;
						showMsg(null, null);
						L.resolveDefault(callUnblock(ctx.mac), { error: 'unavailable' }).then(function(res) {
							unblockBtn.disabled = false;
							if (!res || res.error || !res.ok) {
								showMsg('err', errorMessage(res && res.error));
								return;
							}
							showMsg('ok', _('Internet access unblocked.'));
							refreshState();
						});
					});
					row.appendChild(unblockBtn);
				} else {
					var blockBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-negative vx-btn-danger' }, [ _('Block internet') ]);
					blockBtn.addEventListener('click', openBlockDialog);
					row.appendChild(blockBtn);
				}
			}

			if (p.capture) {
				if (c.tcpdump) {
					var capBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Record 30 s of traffic') ]);
					capBtn.addEventListener('click', openCaptureDialog);
					row.appendChild(capBtn);
				} else {
					row.appendChild(E('span', { 'class': 'vx-muted' }, [ _('Install tcpdump-mini to capture traffic.') ]));
				}
			}

			if (p.alias || p.dhcp) {
				var renBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Rename') ]);
				renBtn.addEventListener('click', openRenameDialog);
				row.appendChild(renBtn);
			}
		}

		paintControls();
		if (!row.childNodes.length && !statusBox.childNodes.length)
			return null;
		return root;
	}
});
