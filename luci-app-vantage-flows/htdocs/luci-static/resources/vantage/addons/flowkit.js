'use strict';
'require baseclass';
'require vantage.addons.kit as kit';

/* Shared browser helpers for luci-app-vantage-flows: Simple Icons shard
   loader with DecompressionStream('gzip'), 3:1 WCAG brand colour contrast
   check, app chips, activity sentences and call diagnostics. */

var SVGNS = 'http://www.w3.org/2000/svg';
var HEX_RE = /^[0-9A-Fa-f]{6}$/;
var PATH_RE = /^[MmLlHhVvCcSsQqTtAaZz0-9.,eE+\- ]+$/;

var flowCssPromise = null;
var mapPromise = null;
var shardCache = {};

function css() {
	if (flowCssPromise) return flowCssPromise;
	if (typeof fetch !== 'function') return Promise.resolve();
	flowCssPromise = fetch(L.resource('vantage/addons/flows.css') + '?v=' + L.env.resource_version)
		.then(function(r) { return r.ok ? r.text() : ''; })
		.then(function(text) {
			if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
			var sheet = new CSSStyleSheet();
			sheet.replaceSync(text);
			document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
		}).catch(function() {});
	return flowCssPromise;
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

function srgbChan(c) {
	var v = c / 255;
	return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
}

function luminance(rgb) {
	return 0.2126 * srgbChan(rgb[0]) + 0.7152 * srgbChan(rgb[1]) + 0.0722 * srgbChan(rgb[2]);
}

function hexToRgb(hex) {
	if (!HEX_RE.test(String(hex || ''))) return null;
	return [
		parseInt(hex.substring(0, 2), 16),
		parseInt(hex.substring(2, 4), 16),
		parseInt(hex.substring(4, 6), 16)
	];
}

function parseRgb(str) {
	if (!str) return null;
	var m = /rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)/.exec(str);
	if (m) return [ +m[1], +m[2], +m[3] ];
	if (str.charAt(0) === '#') {
		var h = str.substring(1);
		if (h.length === 3) h = h[0] + h[0] + h[1] + h[1] + h[2] + h[2];
		return hexToRgb(h);
	}
	return null;
}

function contrastRatio(rgb1, rgb2) {
	var l1 = luminance(rgb1), l2 = luminance(rgb2);
	var hi = Math.max(l1, l2), lo = Math.min(l1, l2);
	return (hi + 0.05) / (lo + 0.05);
}

function cardBackgroundRgb(el) {
	if (typeof getComputedStyle === 'function' && el) {
		var cur = el;
		while (cur && cur.nodeType === 1) {
			var cs = getComputedStyle(cur);
			var bg = cs && cs.backgroundColor;
			if (bg && bg !== 'transparent' && bg !== 'rgba(0, 0, 0, 0)') {
				var parsed = parseRgb(bg);
				if (parsed) return parsed;
			}
			cur = cur.parentNode;
		}
	}
	return [ 255, 255, 255 ];
}

/* Returns null if brand colour meets >= 3:1 against card background, else
   'dark' or 'light' neutral pill variant so the brand colour stays legible. */
function contrastMode(brandHex, cardBgRgb) {
	var fg = hexToRgb(brandHex);
	if (!fg) return null;
	var bg = cardBgRgb || [ 255, 255, 255 ];
	if (contrastRatio(fg, bg) >= 3.0) return null;
	return luminance(fg) > 0.35 ? 'dark' : 'light';
}

function loadMap() {
	if (mapPromise) return mapPromise;
	if (typeof fetch !== 'function') return Promise.resolve(null);
	mapPromise = fetch(L.resource('vantage-addons/icons/map.json') + '?v=' + L.env.resource_version)
		.then(function(r) { return r.ok ? r.json() : null; })
		.catch(function() { return null; })
		.then(function(m) { if (!m) mapPromise = null; return m; });
	return mapPromise;
}

function resolveSlug(map, appId, host) {
	if (!map || typeof map !== 'object') return null;
	if (appId && map.app && map.app[appId]) return map.app[appId];
	if (host && map.dom) {
		var h = String(host).toLowerCase().replace(/\.$/, '');
		while (h) {
			if (map.dom[h]) return map.dom[h];
			var dot = h.indexOf('.');
			if (dot < 0) break;
			h = h.substring(dot + 1);
		}
	}
	return null;
}

function inflateGzipJson(resp) {
	if (!resp || !resp.ok || !resp.body || typeof DecompressionStream !== 'function')
		return Promise.resolve(null);
	try {
		var ds = new DecompressionStream('gzip');
		return new globalThis.Response(resp.body.pipeThrough(ds)).json().catch(function() { return null; });
	} catch (e) {
		return Promise.resolve(null);
	}
}

function loadShard(letter) {
	var ch = /^[a-z]$/.test(letter) ? letter : '0';
	if (shardCache[ch]) return shardCache[ch];
	if (typeof fetch !== 'function') return Promise.resolve(null);
	shardCache[ch] = fetch(L.resource('vantage-addons/icons/' + ch + '.json.gz') + '?v=' + L.env.resource_version)
		.then(inflateGzipJson)
		.catch(function() { return null; })
		.then(function(j) { if (!j) delete shardCache[ch]; return j; });
	return shardCache[ch];
}

function lookupIcon(appId, host) {
	return loadMap().then(function(map) {
		var slug = resolveSlug(map, appId, host);
		if (!slug) return null;
		return loadShard(slug.charAt(0)).then(function(shard) {
			var entry = shard && shard[slug];
			if (!Array.isArray(entry) || entry.length < 2) return null;
			return { slug: slug, hex: String(entry[0] || ''), path: String(entry[1] || '') };
		});
	});
}

function initials(name) {
	var s = String(name || '?').trim();
	var parts = s.split(/\s+/).filter(Boolean);
	if (parts.length >= 2)
		return (parts[0].charAt(0) + parts[1].charAt(0)).toUpperCase();
	return s.substring(0, 2).toUpperCase() || '?';
}

function hashCls(id) {
	var s = String(id || 'other'), h = 0;
	for (var i = 0; i < s.length; i++)
		h = (h * 31 + s.charCodeAt(i)) | 0;
	return 'vx-chart-' + ((Math.abs(h) % 5) + 1);
}

function buildLogoSvg(hex, pathD, mono) {
	if (!PATH_RE.test(pathD)) return null;
	var svg = document.createElementNS(SVGNS, 'svg');
	svg.setAttribute('class', 'vx-app-svg');
	svg.setAttribute('viewBox', '0 0 24 24');
	svg.setAttribute('aria-hidden', 'true');
	var p = document.createElementNS(SVGNS, 'path');
	p.setAttribute('d', pathD);
	p.setAttribute('fill', mono || !HEX_RE.test(hex) ? 'currentColor' : ('#' + hex));
	svg.appendChild(p);
	return svg;
}

function appChip(app, opts) {
	var o = opts || {};
	var name = (app && (app.name || app.app_name || app.id)) || _('Other');
	var id = (app && app.id) || name;
	var iconBox = E('span', { 'class': 'vx-app-icon' }, [
		E('span', { 'class': 'vx-app-init ' + hashCls(id) }, [ initials(name) ])
	]);
	var kids = [ iconBox, E('span', { 'class': 'vx-app-name' }, [ name ]) ];
	if (o.rate != null && o.rate > 0)
		kids.push(E('span', { 'class': 'vx-app-rate' }, [ kit.bits(o.rate) ]));

	var chip = E('span', { 'class': 'vx-app-chip' }, kids);
	if (app && app.cand && app.cand.length)
		chip.setAttribute('title', _('Could be: %s').format(app.cand.join(', ')));

	if (app && (app.id || o.host)) {
		lookupIcon(app.id, o.host).then(function(ico) {
			if (!ico) return;
			var mono = o.colourMode === 'mono' || !HEX_RE.test(ico.hex);
			/* brand colour: the logo in white (or ink, on a light brand) on
			   a tile of the brand's colour, as app stores draw them */
			var rgb = mono ? null : hexToRgb(ico.hex);
			var ink = rgb && luminance(rgb) > 0.6 ? '111111' : 'ffffff';
			var svg = buildLogoSvg(ink, ico.path, mono);
			if (!svg) return;
			while (iconBox.firstChild) iconBox.removeChild(iconBox.firstChild);
			iconBox.appendChild(svg);
			if (!mono) {
				iconBox.classList.add('vx-app-icon-brand');
				iconBox.setAttribute('style', 'background:#' + ico.hex);
			}
		});
	}
	return chip;
}

function activityText(act) {
	if (!act) return _('Quiet right now');
	var app = act.app_name || act.app;
	switch (act.kind) {
	case 'call':
		if (!app) return _('On a call (app not recognised)');
		return act.video ? _('On a %s video call').format(app) : _('On a %s call').format(app);
	case 'stream':
		return app ? _('Watching %s').format(app) : _('Streaming video');
	case 'download':
		return app ? _('Downloading from %s').format(app) : _('Downloading');
	case 'upload':
		return app ? _('Uploading to %s').format(app) : _('Uploading');
	case 'game':
		return app ? _('Playing %s').format(app) : _('Playing a game');
	case 'music':
		return app ? _('Listening to %s').format(app) : _('Listening to music');
	case 'p2p':
		return _('Sharing files peer to peer');
	case 'browse':
		return app ? _('Using %s').format(app) : _('Active right now');
	default:
		return _('Quiet right now');
	}
}

function countryName(cc) {
	if (!cc) return '';
	try {
		if (typeof Intl !== 'undefined' && typeof Intl.DisplayNames === 'function') {
			var lang = (typeof document !== 'undefined' && document.documentElement && document.documentElement.lang) || 'en';
			return new Intl.DisplayNames([ lang ], { type: 'region' }).of(cc) || cc;
		}
	} catch (e) {}
	return cc;
}

function callPathText(leg) {
	if (!leg) return '';
	if (leg.path === 'relay')
		return _("Through %s's relay in %s").format(leg.owner || _('provider'), countryName(leg.cc) || leg.cc || '?');
	if (leg.path === 'direct')
		return _("Direct to the other person's network: %s (%s)").format(
			leg.asn_name || (leg.asn ? 'AS' + leg.asn : _('unknown')), leg.cc || '?');
	return _('Through a server of %s').format(leg.owner || leg.asn_name || _('provider'));
}

function callHintText(hint, call, device) {
	if (hint === 'asym_low_recv')
		return _("You receive much less than you send. The other side's upload, or their phone's data-saving setting, is likely limiting the video you see. Your own connection is carrying your video fine.");
	if (hint === 'asym_low_sent')
		return _("You send much less than you receive. Your upload or this device's link may be limiting the video the other side sees.");
	if (hint === 'weak_wifi') {
		var sig = device && device.attach && device.attach.signal != null ? kit.dbm(device.attach.signal) : _('weak');
		return _("This device's Wi-Fi link is weak (%s). Weak links lower call quality both ways.").format(sig);
	}
	if (hint === 'via_vpn') {
		var eg = (call && call.legs && call.legs[0] && call.legs[0].egress) || 'VPN';
		return _('This call goes out through %s, which adds distance and can lower quality.').format(eg);
	}
	if (hint === 'relay_far') {
		var rcc = '';
		if (call && call.legs) {
			for (var i = 0; i < call.legs.length; i++)
				if (call.legs[i].path === 'relay' && call.legs[i].cc) { rcc = call.legs[i].cc; break; }
		}
		return _('The call is relayed in %s; a far relay adds delay.').format(countryName(rcc) || rcc || '?');
	}
	return '';
}

function dnsErrorText(err) {
	var map = {
		'connect': _('could not connect to AdGuard Home'),
		'timeout': _('AdGuard Home timed out'),
		'http_401': _('AdGuard Home said 401 (wrong user or password)'),
		'http_403': _('AdGuard Home said 403 (forbidden)'),
		'too_large': _('AdGuard Home answer was larger than 2 MiB'),
		'not_json': _('AdGuard Home answer was not valid JSON'),
		'https_unsupported': _('https:// URLs are not supported; use http:// on your LAN'),
		'invalid': _('invalid settings'),
		'off': _('name source is turned off'),
		'unavailable': _('source unavailable')
	};
	return map[err] || String(err || _('unknown error'));
}

function coverageBanner(st) {
	if (!st) return null;
	if (st.acct === false)
		return { kind: 'warn', text: _('Byte counting is off on this router (nf_conntrack_acct). Rates cannot be shown.') };
	if (st.offload === 'hw')
		return { kind: 'warn', text: _('Hardware offload is on: traffic it carries is not counted.') };
	if (st.dns && st.dns.source === 'none')
		return { kind: 'info', text: _('No name source: apps are recognised by network owner and port only. Set one up under Settings.') };
	if (st.dns && st.dns.state === 'error')
		return { kind: 'err', text: _('Name source not answering since %s: %s.').format(
			st.dns.last_at ? kit.clock(st.dns.last_at) : _('start'), dnsErrorText(st.dns.error)) };
	if (st.table && st.table.view_ms && st.table.every_ms > 2 * st.table.view_ms)
		return { kind: 'info', text: _('The connection table is large; readings every %d s.').format(Math.round(st.table.every_ms / 1000)) };
	return null;
}

function attachShort(a) {
	if (!a || typeof a !== 'object') return null;
	var band = { '2g': _('2.4 GHz'), '5g': _('5 GHz'), '6g': _('6 GHz') }[a.band] || '';
	if (a.kind === 'ap')
		return band && a.ap ? _('%s · %s').format(band, a.ap) : (a.ap || band || _('Wi-Fi'));
	if (a.kind === 'wifi')
		return band ? _('%s · This router').format(band) : _('Wi-Fi');
	if (a.kind === 'wired')
		return _('Wired');
	return null;
}

function howText(f) {
	if (!f || !f.conf) return _('unrecognised');
	if (f.conf === 'name' && f.host) return _('from the name %s').format(f.host);
	if (f.conf === 'owner' && f.owner_name) return _('from the network owner %s').format(f.owner_name);
	if (f.conf === 'port' && f.rport != null) return _('from the port %d/%s').format(f.rport, f.proto);
	if (f.conf === 'shape') return _('from traffic shape');
	return f.conf;
}

function avgPktSize(bytes, pkts) {
	if (!pkts || pkts <= 0) return kit.DASH;
	return _('%d B').format(Math.round(bytes / pkts));
}

function flowDetailNode(f) {
	var kvs = [];
	var localSide = f.lport != null ? ':' + f.lport : '';
	var remoteSide = (f.rip || '?') + (f.rport != null ? ':' + f.rport : '');
	var stateVal = f.state || (f.proto === 'udp' && f.open ? _('assured') : null);
	var geoParts = [
		f.cc ? (countryName(f.cc) || f.cc) : null,
		f.asn ? ('AS' + f.asn + (f.asn_name ? ' ' + f.asn_name : '')) : null,
		f.owner_name || null
	].filter(Boolean);
	var pktSizes = [];
	if (f.pk_sent > 0) pktSizes.push(_('%s sent').format(avgPktSize(f.sent_total || 0, f.pk_sent)));
	if (f.pk_recv > 0) pktSizes.push(_('%s received').format(avgPktSize(f.recv_total || 0, f.pk_recv)));

	kvs = kvs.concat(
		kit.kv(_('Local endpoint'), E('span', { 'class': 'vx-mono vx-sens' }, [ (f.mac || '') + localSide ])),
		kit.kv(_('Remote endpoint'), E('span', { 'class': 'vx-mono vx-sens' }, [ remoteSide ])),
		f.egress ? kit.kv(_('Egress'), f.egress) : [],
		kit.kv(_('Direction'), f.dir === 'in' ? _('Inbound (port forward)') : _('Outbound')),
		stateVal ? kit.kv(_('State'), stateVal) : [],
		kit.kv(_('Packets'), _('%s sent · %s received').format(kit.count(f.pk_sent || 0), kit.count(f.pk_recv || 0))),
		pktSizes.length ? kit.kv(_('Average packet size'), pktSizes.join(' · ')) : [],
		f.first != null ? kit.kv(_('First seen'), kit.clock(f.first)) : [],
		f.last != null ? kit.kv(_('Last seen'), kit.clock(f.last)) : [],
		kit.kv(_('App'), (f.app_name || f.app || _('Other')) + ' (' + howText(f) + ')'),
		geoParts.length ? kit.kv(_('GeoIP'), geoParts.join(' · ')) : []
	);
	return E('dl', { 'class': 'vx-kvs vx-flows-detail' }, kvs);
}

return baseclass.extend({
	css: css,
	labels: labels,
	hexToRgb: hexToRgb,
	contrastRatio: contrastRatio,
	contrastMode: contrastMode,
	resolveSlug: resolveSlug,
	initials: initials,
	appChip: appChip,
	activityText: activityText,
	countryName: countryName,
	callPathText: callPathText,
	callHintText: callHintText,
	dnsErrorText: dnsErrorText,
	coverageBanner: coverageBanner,
	attachShort: attachShort,
	howText: howText,
	flowDetailNode: flowDetailNode,
	resetCache: function() { mapPromise = null; shardCache = {}; }
});
