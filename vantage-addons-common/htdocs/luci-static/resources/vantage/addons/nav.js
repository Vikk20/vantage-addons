'use strict';
'require baseclass';
'require ui';

/* The add-on pages as one family: a coloured icon per page, the page
   header (icon, title, one line of what it is) and a strip of the other
   installed add-on pages under it, so nothing hides three menus deep.
   Only pages present in the session's menu are shown (an add-on not
   installed, or not allowed by ACL, has no menu node). */

var SVGNS = 'http://www.w3.org/2000/svg';

/* 24px stroke icons: constant [tag, attrs] lists, built with
   createElementNS (no markup parsing) */
var ICONS = {
	hub: [ [ 'rect', { x: '3.5', y: '3.5', width: '7', height: '7', rx: '2' } ], [ 'rect', { x: '13.5', y: '3.5', width: '7', height: '7', rx: '2' } ], [ 'rect', { x: '3.5', y: '13.5', width: '7', height: '7', rx: '2' } ], [ 'rect', { x: '13.5', y: '13.5', width: '7', height: '7', rx: '2' } ] ],
	flows: [ [ 'path', { d: 'M4 7h13l-3-3M20 17H7l3 3' } ] ],
	geo: [ [ 'circle', { cx: '12', cy: '12', r: '8.5' } ], [ 'path', { d: 'M3.5 12h17M12 3.5c2.5 2.6 3.6 5.4 3.6 8.5s-1.1 5.9-3.6 8.5c-2.5-2.6-3.6-5.4-3.6-8.5S9.5 6.1 12 3.5z' } ] ],
	perf: [ [ 'path', { d: 'M4.5 16.5a8 8 0 1 1 15 0' } ], [ 'path', { d: 'm12 13 3.5-4.5' } ], [ 'circle', { cx: '12', cy: '13.5', r: '1.4' } ] ],
	wifi: [ [ 'path', { d: 'M2.5 9a14 14 0 0 1 19 0M5.5 12.5a9.5 9.5 0 0 1 13 0M8.5 16a5 5 0 0 1 7 0' } ], [ 'circle', { cx: '12', cy: '19', r: '1' } ] ],
	roam: [ [ 'circle', { cx: '6', cy: '6', r: '2.5' } ], [ 'circle', { cx: '18', cy: '18', r: '2.5' } ], [ 'path', { d: 'M8.5 6H15a3 3 0 0 1 0 6H9a3 3 0 0 0 0 6h6.5' } ] ],
	linkpool: [ [ 'path', { d: 'M4 19V9M10 19V5M16 19v-7M4 9l6-4 6 7 4-3' } ] ],
	sqm: [ [ 'path', { d: 'M3 12h4l2-5 3 10 2-5h7' } ], [ 'path', { d: 'M3 19h18' } ] ],
	vpn: [ [ 'path', { d: 'M12 3 5 6v5c0 4.5 3 8.2 7 10 4-1.8 7-5.5 7-10V6z' } ], [ 'rect', { x: '9', y: '10.5', width: '6', height: '5', rx: '1' } ], [ 'path', { d: 'M10.5 10.5V9a1.5 1.5 0 0 1 3 0v1.5' } ] ],
	blocked: [ [ 'circle', { cx: '12', cy: '12', r: '8.5' } ], [ 'path', { d: 'm6 6 12 12' } ] ],
	wan: [ [ 'circle', { cx: '12', cy: '12', r: '8.5' } ], [ 'path', { d: 'M12 3.5v17M3.5 12h17' } ] ],
	sync: [ [ 'path', { d: 'M7 18a4.5 4.5 0 0 1-.6-9A6 6 0 0 1 18 9.5a4 4 0 0 1-.5 8.5z' } ], [ 'path', { d: 'M12 11v5M9.8 13.2 12 11l2.2 2.2' } ] ],
	device: [ [ 'rect', { x: '6.5', y: '2.5', width: '11', height: '19', rx: '2.5' } ], [ 'path', { d: 'M10.5 18.5h3' } ] ]
};

/* id -> menu path, colour, title and one line (titles translated here,
   the pages pass nothing) */
var PAGES = [
	{ id: 'hub', path: 'admin/insights/overview', hue: '#a3e635', title: _('Overview'), sub: _('Everything the add-ons see, at a glance') },
	{ id: 'flows', path: 'admin/insights/connections', hue: '#38bdf8', title: _('Connections'), sub: _('Who is talking to what, right now') },
	{ id: 'geo', path: 'admin/insights/map', hue: '#2dd4bf', title: _('Data map'), sub: _('Where your traffic goes in the world') },
	{ id: 'perf', path: 'admin/insights/performance', hue: '#a78bfa', title: _('Performance'), sub: _('Processor, memory and the services using them') },
	{ id: 'wifi', path: 'admin/insights/wifi', hue: '#4ade80', title: _('Wi-Fi health'), sub: _('Radios, signal and channels on every unit') },
	{ id: 'roam', path: 'admin/insights/roaming', hue: '#fbbf24', title: _('Roaming'), sub: _('Devices moving between access points') },
	{ id: 'linkpool', path: 'admin/insights/uplinks', hue: '#fb923c', title: _('Uplinks'), sub: _('Internet lines, health and load balancing') },
	{ id: 'sqm', path: 'admin/insights/sqm', hue: '#f472b6', title: _('Queue (SQM)'), sub: _('Bufferbloat control and latency under load') },
	{ id: 'vpn', path: 'admin/insights/vpn', hue: '#818cf8', title: _('VPN'), sub: _('Private tunnels and the devices that use them') },
	{ id: 'blocked', path: 'admin/insights/blocked', hue: '#f87171', title: _('Blocked devices'), sub: _('Devices kept off the internet') },
	{ id: 'wan', path: 'admin/insights/wan', hue: '#22d3ee', title: _('Router WAN'), sub: _('The main router\'s internet addresses') },
	{ id: 'sync', path: 'admin/insights/storage', hue: '#94a3b8', title: _('Off-router storage'), sub: _('History kept on your server, not on flash') }
];

function byId(id) {
	for (var i = 0; i < PAGES.length; i++)
		if (PAGES[i].id === id) return PAGES[i];
	return null;
}

function svgIcon(name, size) {
	var s = document.createElementNS(SVGNS, 'svg');
	s.setAttribute('viewBox', '0 0 24 24');
	s.setAttribute('width', size || 20);
	s.setAttribute('height', size || 20);
	s.setAttribute('fill', 'none');
	s.setAttribute('stroke', 'currentColor');
	s.setAttribute('stroke-width', '1.8');
	s.setAttribute('stroke-linecap', 'round');
	s.setAttribute('stroke-linejoin', 'round');
	s.setAttribute('aria-hidden', 'true');
	(ICONS[name] || ICONS.hub).forEach(function(p) {
		var el = document.createElementNS(SVGNS, p[0]);
		for (var k in p[1]) el.setAttribute(k, p[1][k]);
		s.appendChild(el);
	});
	return s;
}

/* a page's coloured icon tile */
function badge(id, size) {
	var p = byId(id) || PAGES[0];
	var b = E('span', { 'class': 'vx-badge vx-badge-' + (size || 'md') }, [ svgIcon(p.id, size === 'lg' ? 24 : (size === 'sm' ? 15 : 20)) ]);
	b.setAttribute('style', '--vx-hue:' + p.hue);
	return b;
}

var menuPromise = null;
function installed() {
	if (!menuPromise)
		menuPromise = Promise.resolve(ui && ui.menu && typeof ui.menu.load === 'function' ? ui.menu.load() : null).catch(function() { return null; }).then(function(tree) {
			var have = {};
			var node = tree && tree.children && tree.children.admin && tree.children.admin.children && tree.children.admin.children.insights;
			var kids = node && node.children || {};
			PAGES.forEach(function(p) {
				var leaf = p.path.split('/').pop();
				if (kids[leaf]) have[p.id] = true;
			});
			return have;
		});
	return menuPromise;
}

function strip(current) {
	var nav = E('nav', { 'class': 'vx-nav', 'aria-label': _('Insights') });
	installed().then(function(have) {
		PAGES.forEach(function(p) {
			if (!have[p.id] || p.id === 'sync' || p.id === 'wan') return;
			var a = E('a', {
				'class': 'vx-nav-item' + (p.id === current ? ' is-on' : ''),
				'href': L.url(p.path),
				'title': p.sub
			}, [ badge(p.id, 'sm'), E('span', {}, [ p.title ]) ]);
			if (p.id === current) a.setAttribute('aria-current', 'page');
			nav.appendChild(a);
		});
	});
	return nav;
}

return baseclass.extend({
	PAGES: PAGES,
	byId: byId,
	icon: svgIcon,
	badge: badge,
	installed: installed,
	strip: strip,

	/* the page's header: coloured icon, title, one line, the page's own
	   controls on the right (actions: node or array), then the strip */
	head: function(id, actions, sub) {
		var p = byId(id) || PAGES[0];
		var right = actions == null ? [] : (Array.isArray(actions) ? actions : [ actions ]);
		return E('header', { 'class': 'vx-pagehead' }, [
			E('div', { 'class': 'vx-pagehead-row' }, [
				badge(p.id, 'lg'),
				E('div', { 'class': 'vx-pagehead-text' }, [
					E('div', { 'class': 'vx-pagehead-title', 'role': 'heading', 'aria-level': '2' }, [ p.title ]),
					E('div', { 'class': 'vx-pagehead-sub' }, [ sub || p.sub ])
				]),
				E('div', { 'class': 'vx-pagehead-act' }, right)
			]),
			strip(p.id)
		]);
	}
});
