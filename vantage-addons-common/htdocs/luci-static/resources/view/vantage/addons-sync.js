'use strict';
'require view';
'require rpc';
'require poll';
'require vantage.addons.acl as acl';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';

/* Off-router storage (System -> Off-router storage): the add-ons keep
   history that should outlive a restart on a LAN server, over SSH with a
   key that can only store and fetch those blobs (vantage-sync). Steps:
   server, key, host key, test, switch on. Nothing here reaches a command
   line: every value goes to vantage-netd, which checks it again. */

var callStatus = rpc.declare({ object: 'luci.vantage.sync', method: 'status' });
var callSetup = rpc.declare({ object: 'luci.vantage.sync', method: 'sync_setup', params: [ 'host', 'port', 'user', 'router_id' ] });
var callKey = rpc.declare({ object: 'luci.vantage.sync', method: 'sync_key' });
var callReplaceKey = rpc.declare({ object: 'luci.vantage.sync', method: 'replace_key' });
var callProbe = rpc.declare({ object: 'luci.vantage.sync', method: 'sync_probe' });
var callTrust = rpc.declare({ object: 'luci.vantage.sync', method: 'sync_trust', params: [ 'fingerprint' ] });
var callTest = rpc.declare({ object: 'luci.vantage.sync', method: 'sync_test' });
var callNow = rpc.declare({ object: 'luci.vantage.sync', method: 'sync_now', params: [ 'blob' ] });
var callPull = rpc.declare({ object: 'luci.vantage.sync', method: 'pull_now' });
var callSet = rpc.declare({ object: 'luci.vantage.sync', method: 'set', params: [ 'enabled', 'interval' ] });

var INTERVALS = [ 15, 30, 60, 120 ];

function errorText(code) {
	switch (code) {
	case 'connect': return _('The storage server is not reachable.');
	case 'timeout': return _('The storage server did not answer in time.');
	case 'hostkey': return _('The storage server\'s key changed. Check it and trust it again.');
	case 'denied': return _('The server refused this router\'s key or id. Check the line in authorized_keys.');
	case 'quota': return _('The server\'s quota for this router is full.');
	case 'bad': return _('The data did not arrive intact.');
	case 'missing': return _('Nothing stored on the server yet.');
	case 'nokey': return _('Create the key and trust the server first.');
	case 'invalid': return _('Check the values entered.');
	case 'too_large': return _('Too large to store.');
	case 'usage': return _('The server does not understand this router (old receiver?).');
	default: return _('Something went wrong (%s).').format(code || '?');
	}
}

/* the one line at the top: pure, for the tests */
function statusLine(s) {
	if (!s || typeof s !== 'object')
		return { kind: 'warn', text: _('The storage service is not running (vantage-netd).') };
	if (!s.enabled)
		return { kind: 'warn', text: _('Off-router storage is off: history is lost at restart.') };
	var pending = Object.keys(s.blobs || {}).filter(function(b) { return s.blobs[b] && s.blobs[b].pending; });
	if (pending.length && s.error)
		return { kind: 'warn', text: _('History from before the restart is not loaded yet (storage server not reachable).') };
	if (s.error && s.last_ok != null)
		return { kind: 'err', text: _('Not saved off-router since %s.').format(kit.when(s.last_ok)) + ' ' + errorText(s.error) };
	if (s.error)
		return { kind: 'err', text: errorText(s.error) };
	if (s.last_ok != null)
		return { kind: 'ok', text: _('Saved off-router, last at %s.').format(kit.when(s.last_ok)) };
	return { kind: 'info', text: _('Waiting for the first transfer.') };
}

return view.extend({
	load: function() {
		var self = this;
		return Promise.all([ kit.css(), L.resolveDefault(callStatus(), null), acl.load() ]).then(function(r) {
			self.canWrite = acl.can('luci.vantage.sync', 'set');
			return r[1];
		});
	},

	field: function(label, input) {
		return [ E('label', {}, [ label ]), input ];
	},

	notify: function(slot, kind, text) {
		while (slot.firstChild) slot.removeChild(slot.firstChild);
		if (text) slot.appendChild(kit.banner(kind, text));
	},

	/* a button that waits for its call and says how it went */
	act: function(label, fn, cls) {
		var self = this;
		if (this.canWrite === false) return '';
		var btn = E('button', { 'type': 'button', 'class': 'btn cbi-button' + (cls ? ' ' + cls : '') }, [ label ]);
		btn.addEventListener('click', function() {
			btn.disabled = true;
			Promise.resolve(fn()).catch(function() {
				self.notify(self.msg, 'err', _('The router refused or did not answer.'));
			}).then(function() { btn.disabled = false; });
		});
		return btn;
	},

	blobRows: function(s) {
		var names = {
			'geo-days': _('Data map, daily totals'),
			'perf-24h': _('Performance, 24 hours'),
			'perf-boots': _('Performance, restarts'),
			'wifi-rooms': _('Wi-Fi walk test rooms'),
			'sqm-tests': _('SQM latency tests'),
			'roam-log': _('Roam log')
		};
		return Object.keys(s.blobs || {}).sort().map(function(b) {
			var x = s.blobs[b] || {};
			return E('tr', {}, [
				E('td', {}, [ names[b] || b ]),
				E('td', {}, [ x.pushed != null ? kit.ago(x.pushed) : '' ]),
				E('td', {}, [ x.pulled != null ? kit.ago(x.pulled) : (x.pending ? E('span', { 'class': 'vx-pill is-warn' }, [ _('waiting') ]) : '') ]),
				E('td', { 'class': 'vx-num' }, [ x.size != null ? kit.bytes(x.size) : '' ]),
				E('td', {}, [ x.error ? E('span', { 'class': 'vx-pill is-err' }, [ errorText(x.error) ]) : '' ])
			]);
		});
	},

	render: function(s) {
		var self = this;
		s = s || {};
		var top = E('div'), msg = E('div'), keySlot = E('div'), fpSlot = E('div'), testSlot = E('div');
		this.msg = msg;
		var root = E('div', { 'class': 'vx-app vx-sync' }, [ nav.head('sync') ]);
		kit.applyPrivate(root);

		var line = statusLine(s.v ? s : null);
		top.appendChild(kit.banner(line.kind, line.text));

		var host = E('input', { 'type': 'text', 'class': 'cbi-input-text vx-sens', 'value': s.host || '', 'placeholder': '192.0.2.11', 'aria-label': _('Server') });
		var port = E('input', { 'type': 'number', 'class': 'cbi-input-text', 'min': '1', 'max': '65535', 'value': String(s.port || 22), 'aria-label': _('Port') });
		var user = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'value': s.user || 'vantage-sync', 'aria-label': _('User') });
		var rid = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'value': s.router_id || '', 'aria-label': _('Router id') });

		var showLine = function(res) {
			if (!res || res.error) return self.notify(keySlot, 'err', errorText(res && res.error));
			while (keySlot.firstChild) keySlot.removeChild(keySlot.firstChild);
			keySlot.appendChild(E('p', {}, [ _('Append this line to /var/lib/vantage-sync/.ssh/authorized_keys on the server (after running install.sh there, see server/vantage-sync/README.md):') ]));
			keySlot.appendChild(E('code', { 'class': 'vx-code vx-sens' }, [ res.line ]));
		};

		var server = kit.card(_('Server'), [
			E('div', { 'class': 'vx-form' }, [].concat(
				this.field(_('Server'), host), this.field(_('Port'), port),
				this.field(_('User'), user), this.field(_('Router id'), rid))),
			E('div', { 'class': 'vx-actions' }, [
				this.act(s.key ? _('Save') : _('Save and create key'), function() {
					return callSetup(host.value.trim(), +port.value, user.value.trim(), rid.value.trim()).then(showLine, function() { showLine(null); });
				}, 'cbi-button-action'),
				s.key ? this.act(_('Show key line'), function() { return callKey().then(showLine); }) : '',
				s.key ? this.act(_('Replace key'), function() {
					if (!window.confirm(_('Replace the key? The server must get the new line before storage works again.'))) return;
					return callReplaceKey().then(showLine);
				}, 'cbi-button-negative') : ''
			]),
			keySlot
		]);

		var trustPill = E('span', { 'class': 'vx-pill ' + (s.trusted ? 'is-ok' : 'is-warn') }, [
			E('span', { 'class': 'vx-dot ' + (s.trusted ? 'is-ok' : 'is-warn'), 'aria-hidden': 'true' }),
			s.trusted ? _('Trusted') : _('Not trusted')
		]);
		var trustDesc = E('p', {}, [ s.trusted ? _('A host key is trusted; every connection checks it.') : _('Connect once to read the server\'s host key, compare it, then trust it.') ]);
		var setTrusted = function(ok) {
			trustPill.className = 'vx-pill ' + (ok ? 'is-ok' : 'is-warn');
			trustPill.firstChild.className = 'vx-dot ' + (ok ? 'is-ok' : 'is-warn');
			trustPill.lastChild.nodeValue = ok ? _('Trusted') : _('Not trusted');
			trustDesc.textContent = ok ? _('A host key is trusted; every connection checks it.') : _('Connect once to read the server\'s host key, compare it, then trust it.');
		};

		var connect = kit.card(null, [
			E('div', { 'class': 'vx-card-head' }, [
				E('h3', { 'class': 'vx-card-title' }, [ _('Server\'s host key') ]),
				trustPill
			]),
			trustDesc,
			E('div', { 'class': 'vx-actions' }, [
				this.act(_('Connect'), function() {
					return callProbe().then(function(res) {
						if (!res || res.error) return self.notify(fpSlot, 'err', errorText(res && res.error));
						while (fpSlot.firstChild) fpSlot.removeChild(fpSlot.firstChild);
						fpSlot.appendChild(E('p', {}, [ _('The server shows this key. Compare it with the output of "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub" on the server:') ]));
						fpSlot.appendChild(E('code', { 'class': 'vx-code' }, [ res.fingerprint ]));
						fpSlot.appendChild(E('div', { 'class': 'vx-actions' }, [ self.act(_('Trust this server'), function() {
							return callTrust(res.fingerprint).then(function(r) {
								if (r && r.ok) setTrusted(true);
								self.notify(fpSlot, r && r.ok ? 'ok' : 'err', r && r.ok ? _('Trusted.') : errorText(r && r.error));
							});
						}, 'cbi-button-positive') ]));
					});
				}),
				this.act(_('Test'), function() {
					return callTest().then(function(r) {
						self.notify(testSlot, r && r.ok ? 'ok' : 'err', r && r.ok ? _('Connected: %d blobs stored, %s.').format(r.blobs || 0, kit.bytes(r.bytes || 0)) : errorText(r && r.error));
					});
				})
			]),
			fpSlot, testSlot
		]);

		var on = E('input', { 'type': 'checkbox', 'class': 'vx-switch', 'role': 'switch', 'checked': s.enabled ? 'checked' : null, 'aria-label': _('Keep history on the server') });
		var every = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Every') }, INTERVALS.map(function(m) {
			return E('option', { 'value': String(m), 'selected': Math.round((s.interval || 1800) / 60) === m ? 'selected' : null }, [ _('%d min').format(m) ]);
		}));
		var storePill = E('span', { 'class': 'vx-pill ' + (s.enabled ? 'is-ok' : '') }, [
			E('span', { 'class': 'vx-dot ' + (s.enabled ? 'is-ok' : ''), 'aria-hidden': 'true' }),
			s.enabled ? _('On') : _('Off')
		]);
		var setEnabledPill = function(val) {
			storePill.className = 'vx-pill ' + (val ? 'is-ok' : '');
			storePill.firstChild.className = 'vx-dot ' + (val ? 'is-ok' : '');
			storePill.lastChild.nodeValue = val ? _('On') : _('Off');
		};
		var started = function(r) {
			self.notify(msg, r && r.ok ? 'ok' : 'err', r && r.ok ? _('Started.') : errorText(r && r.error));
		};
		var switchCard = kit.card(null, [
			E('div', { 'class': 'vx-card-head' }, [
				E('h3', { 'class': 'vx-card-title' }, [ _('Storage') ]),
				storePill
			]),
			E('div', { 'class': 'vx-form' }, [].concat(
				this.field(_('Keep history on the server'), on),
				this.field(_('Save every'), every))),
			E('div', { 'class': 'vx-actions' }, [
				this.act(_('Apply'), function() {
					return callSet(on.checked, +every.value).then(function(r) {
						if (r && r.ok) setEnabledPill(on.checked);
						self.notify(msg, r && r.ok ? 'ok' : 'err', r && r.ok ? _('Saved.') : errorText(r && r.error));
					});
				}, 'cbi-button-apply'),
				this.act(_('Push now'), function() { return callNow('').then(started); }),
				this.act(_('Pull now'), function() { return callPull().then(started); })
			]),
			msg
		]);

		var body = E('tbody');
		var tableWrap = E('div', { 'class': 'vx-table-wrap' }, [
			E('table', { 'class': 'vx-table' }, [
				E('thead', {}, [ E('tr', {}, [ E('th', {}, [ _('Data') ]), E('th', {}, [ _('Saved') ]), E('th', {}, [ _('Loaded at start') ]), E('th', { 'class': 'vx-num' }, [ _('Size') ]), E('th', {}, [ _('Problem') ]) ]) ]),
				body
			])
		]);
		var emptyBlobs = kit.empty(_('No history blobs stored yet.'));
		var paintBlobs = function(src) {
			while (body.firstChild) body.removeChild(body.firstChild);
			var rows = self.blobRows(src || {});
			rows.forEach(function(r) { body.appendChild(r); });
			tableWrap.hidden = !rows.length;
			emptyBlobs.hidden = rows.length > 0;
		};
		var blobs = kit.card(_('What is stored'), [ tableWrap, emptyBlobs ]);
		paintBlobs(s);

		poll.add(function() {
			return L.resolveDefault(callStatus(), null).then(function(n) {
				var l = statusLine(n && n.v ? n : null);
				self.notify(top, l.kind, l.text);
				if (n && n.v) {
					setTrusted(!!n.trusted);
					setEnabledPill(!!n.enabled);
					paintBlobs(n);
				}
			});
		}, kit.pollSeconds(15));

		[ top, E('div', { 'class': 'vx-grid' }, [ server, connect, switchCard ]), blobs ].forEach(function(n) { root.appendChild(n); });
		return root;
	},

	/* for the tests */
	statusLine: statusLine,
	errorText: errorText,

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
