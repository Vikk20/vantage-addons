'use strict';
'require baseclass';
'require vantage.kit as vkit';

/* A device's picture: its maker's logo on a tile of the maker's colour
   (Simple Icons, from vantage-addons-icons when installed), else the
   dashboard's own device icon (the one picked in Customize, or the
   generic one) on the dashboard's per-device tint. */

var SVGNS = 'http://www.w3.org/2000/svg';
var HEX_RE = /^[0-9A-Fa-f]{6}$/;
var PATH_RE = /^[MmLlHhVvCcSsQqTtAaZz0-9eE.,\s+-]+$/;
var shards = {};

/* maker names as the OUI registry writes them -> Simple Icons slugs */
var ALIAS = {
	'raspberrypi': 'raspberrypi', 'tplink': 'tplink', 'lgelectronics': 'lg', 'lg': 'lg',
	'guangdongoppo': 'oppo', 'oppo': 'oppo', 'vivomobile': 'vivo', 'vivo': 'vivo',
	'oneplus': 'oneplus', 'sonyinteractive': 'playstation', 'hp': 'hp', 'hewlettpackard': 'hp',
	'hewlett': 'hp', 'asustek': 'asus', 'microstar': 'msi', 'hmdglobal': 'nokia',
	'beijingxiaomi': 'xiaomi', 'xiaomi': 'xiaomi', 'huaweidevice': 'huawei', 'honordevice': 'honor'
};

function inflate(resp) {
	if (!resp || !resp.ok || !resp.body || typeof DecompressionStream !== 'function')
		return Promise.resolve(null);
	try {
		/* luci.js declares its own Response: the browser's is on globalThis */
		return new globalThis.Response(resp.body.pipeThrough(new DecompressionStream('gzip'))).json()
			.catch(function() { return null; });
	} catch (e) { return Promise.resolve(null); }
}

function shard(ch) {
	ch = /^[a-z]$/.test(ch) ? ch : '0';
	if (!shards[ch]) {
		if (typeof fetch !== 'function') return Promise.resolve(null);
		shards[ch] = fetch(L.resource('vantage-addons/icons/' + ch + '.json.gz') + '?v=' + L.env.resource_version)
			.then(inflate).catch(function() { return null; })
			.then(function(j) { if (!j) delete shards[ch]; return j; });
	}
	return shards[ch];
}

/* candidate slugs for a maker name, most specific first */
function slugs(vendor) {
	var words = String(vendor || '').toLowerCase().replace(/[^a-z0-9 ]+/g, ' ')
		.split(/\s+/).filter(function(w) { return w && !/^(inc|ltd|co|corp|corporation|limited|technology|technologies|electronics|mobile|communication|communications|device|devices|gmbh|ag|sa|llc|company|international|group|the)$/.test(w); });
	var out = [];
	var two = words.slice(0, 2).join(''), one = words[0] || '';
	[ ALIAS[two], ALIAS[one], two, one ].forEach(function(s) { if (s && out.indexOf(s) < 0) out.push(s); });
	return out;
}

function brand(vendor) {
	var c = slugs(vendor);
	var next = function(i) {
		if (i >= c.length) return Promise.resolve(null);
		return shard(c[i].charAt(0)).then(function(sh) {
			var e = sh && sh[c[i]];
			return (Array.isArray(e) && HEX_RE.test(e[0]) && PATH_RE.test(e[1])) ? { hex: e[0], path: e[1] } : next(i + 1);
		});
	};
	return next(0);
}

function logo(b) {
	var rgb = [ 0, 2, 4 ].map(function(i) { return parseInt(b.hex.substr(i, 2), 16) / 255; })
		.map(function(c) { return c <= .03928 ? c / 12.92 : Math.pow((c + .055) / 1.055, 2.4); });
	var light = (.2126 * rgb[0] + .7152 * rgb[1] + .0722 * rgb[2]) > .6;
	var svg = document.createElementNS(SVGNS, 'svg');
	svg.setAttribute('viewBox', '0 0 24 24');
	svg.setAttribute('aria-hidden', 'true');
	var p = document.createElementNS(SVGNS, 'path');
	p.setAttribute('d', b.path);
	p.setAttribute('fill', light ? '#111' : '#fff');
	svg.appendChild(p);
	return svg;
}

return baseclass.extend({
	slugs: slugs,

	/* dev: { mac, name, vendor, icon } -> a span that becomes the logo
	   once the maker's icon is in */
	el: function(dev, small) {
		var d = dev || {};
		/* the dashboard's own avatar: same icon, same per-device tint */
		var box = vkit.avatar({ mac: d.mac || d.name, icon: d.icon, offline: d.offline }, small);
		box.setAttribute('aria-hidden', 'true');
		/* a picked icon (Customize) says what the device is: keep it */
		if (d.vendor && !d.icon)
			brand(d.vendor).then(function(b) {
				if (!b) return;
				box.classList.add('vx-av-brand');
				box.style.background = '#' + b.hex;
				box.setAttribute('title', d.vendor);
				while (box.firstChild) box.removeChild(box.firstChild);
				box.appendChild(logo(b));
			});
		return box;
	}
});
