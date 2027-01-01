'use strict';
'require view';
'require rpc';
'require poll';
'require dom';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.addons.table as tbl';
'require vantage.addons.globe as globe';

/* Data map (admin/status/vantage_geo): orthographic globe and per-country,
   network (ASN), owner and destination traffic totals (spec 02-geo.md). */

var callStatus = rpc.declare({ object: 'luci.vantage.geo', method: 'status' });
var callSummary = rpc.declare({ object: 'luci.vantage.geo', method: 'summary', params: [ 'period', 'mac', 'dir' ] });
var callDests = rpc.declare({ object: 'luci.vantage.geo', method: 'destinations', params: [ 'period', 'mac' ] });
var callSetHome = rpc.declare({ object: 'luci.vantage.geo', method: 'set_home', params: [ 'cc', 'asn', 'lat', 'lon' ] });
var callDbFetch = rpc.declare({ object: 'luci.vantage.geo', method: 'db_fetch' });
var callSyncStatus = rpc.declare({ object: 'luci.vantage.sync', method: 'status' });

var PERIODS = [ 'live', 'today', 'yesterday', '7d', '30d' ];
var DIRS = [ 'both', 'recv', 'sent' ];
var geoCssPromise = null;

function loadGeoCss() {
	if (geoCssPromise) return geoCssPromise;
	geoCssPromise = fetch(L.resource('vantage/addons/geo.css') + '?v=' + L.env.resource_version)
		.then(function(r) { return r.ok ? r.text() : ''; })
		.then(function(text) {
			if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
			var sheet = new CSSStyleSheet();
			sheet.replaceSync(text);
			document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
		}).catch(function() {});
	return geoCssPromise;
}

var regionNames = null;
function countryName(cc) {
	if (!cc) return _('Location unknown');
	var code = String(cc).toUpperCase();
	if (!regionNames && typeof Intl !== 'undefined' && typeof Intl.DisplayNames === 'function') {
		try {
			var lang = (typeof L !== 'undefined' && L.env && L.env.lang) ? L.env.lang : 'en';
			regionNames = new Intl.DisplayNames([ lang, 'en' ], { type: 'region' });
		} catch (e) { regionNames = null; }
	}
	if (regionNames) {
		try {
			var n = regionNames.of(code);
			if (n && n !== code) return n;
		} catch (e) {}
	}
	return code;
}

function fmtShare(s) {
	var pct = (s == null || !isFinite(+s)) ? 0 : Math.round(+s * 100);
	return _('%d %%').format(pct);
}

function parseHashState() {
	var p = kit.hashParams();
	return {
		period: PERIODS.indexOf(p.p) >= 0 ? p.p : 'today',
		mac: kit.normMac(p.mac) || '',
		cc: (p.cc && /^[A-Za-z]{2}$/.test(p.cc)) ? p.cc.toUpperCase() : '',
		dir: DIRS.indexOf(p.dir) >= 0 ? p.dir : 'both'
	};
}

function writeHashState(st) {
	if (typeof history === 'undefined' || typeof history.replaceState !== 'function') return;
	var parts = [ 'p=' + encodeURIComponent(st.period) ];
	if (st.mac) parts.push('mac=' + encodeURIComponent(st.mac));
	if (st.cc) parts.push('cc=' + encodeURIComponent(st.cc));
	if (st.dir && st.dir !== 'both') parts.push('dir=' + encodeURIComponent(st.dir));
	var next = '#' + parts.join('&');
	if (typeof location === 'undefined' || location.hash !== next)
		history.replaceState(null, '', next);
}

function daysBetweenDates(first, last) {
	if (!first || !last) return 1;
	var a = Date.parse(first + 'T00:00:00Z'), b = Date.parse(last + 'T00:00:00Z');
	if (!isFinite(a) || !isFinite(b)) return 30;
	return Math.max(1, Math.floor((b - a) / 86400000) + 1);
}

function periodEnabled(period, days) {
	if (period === 'live' || period === 'today') return true;
	if (!days || !days.first) return false;
	var span = daysBetweenDates(days.first, days.last || days.first);
	if (period === 'yesterday') return span >= 2;
	if (period === '7d') return span >= 2;
	if (period === '30d') return span >= 8;
	return true;
}

function dbStateText(db) {
	if (!db || db.state === 'missing') return { kind: 'warn', text: _('Location data missing') };
	if (db.state === 'bad') return { kind: 'err', text: _('Location data damaged') };
	var label = db.month ? _('Location data from %s').format(db.month) : _('Location data ready');
	return { kind: db.state === 'old' ? 'warn' : 'ok', text: label };
}

function syncText(sync) {
	if (!sync || sync.enabled === false) return null;
	if (sync.error && sync.last_ok) return { kind: 'warn', text: _('Not saved off-router since %s').format(kit.when(sync.last_ok)) };
	if (sync.last_ok) return { kind: 'ok', text: _('Saved off-router %s').format(kit.when(sync.last_ok)) };
	return null;
}

function makeBar(pct) {
	var fill = E('div', { 'class': 'vx-geo-fill' });
	fill.style.width = Math.max(0, Math.min(100, pct)) + '%';
	return E('div', { 'class': 'vx-geo-track' }, [ fill ]);
}

function attributionNode() {
	return E('p', { 'class': 'vx-geo-attrib' }, [
		E('a', { 'href': 'https://db-ip.com', 'target': '_blank', 'rel': 'noopener' }, [ _('IP geolocation by DB-IP') ]),
		' · ',
		_('ASN data: iptoasn.com'),
		' · ',
		_('Land: Natural Earth')
	]);
}

function groupAsnByRelation(asns, home) {
	var groups = {
		isp: { label: _('Inside home ISP'), bytes: 0, share: 0 },
		domestic: { label: _('Rest of home country'), bytes: 0, share: 0 },
		abroad: { label: _('Abroad'), bytes: 0, share: 0 }
	};
	for (var i = 0; i < asns.length; i++) {
		var a = asns[i];
		var k = (home && home.asn && a.asn === home.asn) ? 'isp'
			: (home && home.cc && a.cc === home.cc) ? 'domestic' : 'abroad';
		groups[k].bytes += a.bytes || 0;
		groups[k].share += a.share || 0;
	}
	return [ groups.isp, groups.domestic, groups.abroad ];
}

return view.extend({
	title: _('Data map'),

	countryName: countryName,
	parseHashState: parseHashState,
	periodEnabled: periodEnabled,
	dbStateText: dbStateText,
	groupAsnByRelation: groupAsnByRelation,

	load: function() {
		var st = parseHashState();
		return Promise.all([
			acl.load(),
			kit.css(),
			loadGeoCss(),
			L.resolveDefault(callStatus(), null),
			L.resolveDefault(callSummary(st.period, st.mac, st.dir), null),
			(st.period === 'live' || st.period === 'today')
				? L.resolveDefault(callDests(st.period, st.mac), null)
				: Promise.resolve(null),
			L.resolveDefault(callSyncStatus(), null)
		]);
	},

	render: function(loaded) {
		var status = loaded[3];
		var summary = loaded[4];
		var dests = loaded[5];
		var sync = loaded[6];
		var canAdmin = acl.can('luci.vantage.geo', 'set_home') && acl.can('luci.vantage.geo', 'db_fetch');

		var state = parseHashState();
		var asnMode = 'network';
		var showAllCountries = false;
		var fetching = false;

		var root = E('div', { 'class': 'vx-app vx-geo' }, [ nav.head('geo') ]);
		kit.applyPrivate(root);

		if (!status || status.error) {
			root.appendChild(kit.card(_('Data map'), [ kit.banner('warn', _('Map service is not running.')) ]));
			return root;
		}

		var headMeta = E('div', { 'class': 'vx-geo-meta' });
		var periodSeg = E('div', { 'class': 'vx-geo-seg', 'role': 'group', 'aria-label': _('Period') });
		var devSel = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Device') });
		var dirSel = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Direction') }, [
			E('option', { 'value': 'both' }, [ _('Both') ]),
			E('option', { 'value': 'recv' }, [ _('Received') ]),
			E('option', { 'value': 'sent' }, [ _('Sent') ])
		]);
		dirSel.value = state.dir;

		var bannerSlot = E('div');
		var headlineSlot = E('div');
		var asnSlot = E('div');
		var globeCardSlot = E('div');
		var farSlot = E('div', { 'class': 'vx-geo-far' });
		var countriesSlot = E('div');
		var ownersSlot = E('div');
		var destsSlot = E('div');
		var mainGrid = E('div', { 'class': 'vx-geo-main' }, [
			E('div', { 'class': 'vx-geo-col' }, [ headlineSlot, asnSlot ]),
			E('div', { 'class': 'vx-geo-col' }, [ globeCardSlot ]),
			E('div', { 'class': 'vx-geo-col' }, [ countriesSlot ])
		]);

		function hasTraffic() {
			var total = (summary && Array.isArray(summary.total)) ? summary.total : [ 0, 0 ];
			var countries = (summary && Array.isArray(summary.countries)) ? summary.countries : [];
			var asns = (summary && Array.isArray(summary.asns)) ? summary.asns : [];
			var owners = (summary && Array.isArray(summary.owners)) ? summary.owners : [];
			var drows = (dests && Array.isArray(dests.rows)) ? dests.rows : [];
			return total[0] > 0 || total[1] > 0 || countries.length > 0 || asns.length > 0 || owners.length > 0 || drows.length > 0;
		}

		var canvas = E('canvas', { 'class': 'vx-geo-canvas' });
		var g = globe.create(canvas, {
			reducedMotion: function() { return kit.reducedMotion() || kit.lowPower(); },
			label: function(a) { return countryName(a.cc) + ' ' + fmtShare(a.share); },
			ariaLabel: function(n) { return _('Globe: arcs from home to %d countries').format(n); },
			onFar: function(list) {
				if (!list || !list.length) {
					dom.content(farSlot, []);
					return;
				}
				dom.content(farSlot, [
					E('span', { 'class': 'vx-muted' }, [ _('On the far side:') ])
				].concat(list.map(function(cc) {
					return E('button', {
						'type': 'button',
						'class': 'vx-tag',
						'click': function() { toggleCountry(cc); }
					}, [ cc ]);
				})));
			}
		});

		var autoChk = E('input', { 'type': 'checkbox' });
		autoChk.addEventListener('change', function() { g.setAutoRotate(autoChk.checked); });
		var autoWrap = E('label', { 'class': 'vx-geo-meta' }, [ autoChk, E('span', {}, [ _('Auto-rotate') ]) ]);

		var periodLabels = {
			live: _('Live'),
			today: _('Today'),
			yesterday: _('Yesterday'),
			'7d': _('7 days'),
			'30d': _('30 days')
		};

		var periodBtns = {};
		PERIODS.forEach(function(p) {
			var btn = E('button', { 'type': 'button', 'aria-pressed': String(state.period === p) }, [ periodLabels[p] ]);
			btn.addEventListener('click', function() {
				if (state.period === p) return;
				state.period = p;
				writeHashState(state);
				refreshData();
			});
			periodBtns[p] = btn;
			periodSeg.appendChild(btn);
		});

		devSel.addEventListener('change', function() {
			state.mac = devSel.value;
			writeHashState(state);
			refreshData();
		});
		dirSel.addEventListener('change', function() {
			state.dir = dirSel.value;
			writeHashState(state);
			refreshData();
		});

		function toggleCountry(cc) {
			state.cc = (state.cc === cc) ? '' : cc;
			writeHashState(state);
			if (state.cc) {
				var pt = globe.point(state.cc);
				if (pt) g.rotateTo(pt[0], pt[1], true);
			} else if (status.home && status.home.cc) {
				var hp = homeCoords();
				if (hp) g.rotateTo(hp[0], hp[1], true);
			}
			paintAll();
		}
		g.onSelect(function(cc) { toggleCountry(cc); });

		function homeCoords() {
			var h = (status && status.home) || {};
			if (h.lat != null && h.lon != null && isFinite(h.lat) && isFinite(h.lon))
				return [ h.lat, h.lon ];
			return h.cc ? globe.point(h.cc) : null;
		}

		var devKey = null;
		var devNames = {};

		function paintToolbar() {
			var db = dbStateText(status.db);
			var sn = syncText(sync);
			var pillCls = db.kind === 'ok' ? 'is-ok' : db.kind === 'err' ? 'is-err' : 'is-warn';
			var items = [
				E('span', { 'class': 'vx-pill ' + pillCls }, [
					E('span', { 'class': 'vx-dot ' + pillCls, 'aria-hidden': 'true' }),
					db.text
				])
			];
			if (status.zeroed) items.push(E('span', { 'class': 'vx-pill is-warn' }, [
				E('span', { 'class': 'vx-dot is-warn', 'aria-hidden': 'true' }),
				_('Totals too low: another program resets the connection counters (nlbwmon?)')
			]));
			if (sn) items.push(E('span', { 'class': 'vx-muted' }, [ sn.text ]));
			dom.content(headMeta, items);

			PERIODS.forEach(function(p) {
				var ok = periodEnabled(p, status.days);
				periodBtns[p].disabled = !ok;
				periodBtns[p].setAttribute('aria-pressed', String(state.period === p));
				if (!ok && status.days && status.days.first)
					periodBtns[p].setAttribute('title', _('Kept since %s').format(status.days.first));
				else
					periodBtns[p].removeAttribute('title');
			});

			var devs = (summary && Array.isArray(summary.devices)) ? summary.devices : [];
			/* the chosen device stays in the list while it has no traffic */
			if (state.mac && !devs.some(function(d) { return d.mac === state.mac; }))
				devs = devs.concat([ { mac: state.mac, name: devNames[state.mac] } ]);
			/* rebuilt only when it changed: a rebuild closes an open list */
			var key = JSON.stringify(devs.map(function(d) { return [ d.mac, d.name ]; }));
			if (key !== devKey) {
				devKey = key;
				var opts = [ E('option', { 'value': '' }, [ _('All devices') ]) ];
				devs.forEach(function(d) {
					if (d.name) devNames[d.mac] = d.name;
					opts.push(E('option', { 'value': d.mac }, [ d.name || d.mac ]));
				});
				dom.content(devSel, opts);
			}
			devSel.value = state.mac;
		}

		function paintBanners() {
			var list = [];
			var db = status.db || {};
			if (!db.state || db.state === 'missing' || db.state === 'bad') {
				var msg = db.state === 'bad'
					? _('The location data file is damaged.')
					: _('Location data is not on the router yet. It is fetched from your off-router storage at start; admins can fetch it now.');
				var children = [ E('span', {}, [ msg ]) ];
				if (canAdmin && db.source !== 'flash') {
					var btn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action' }, [ fetching ? _('Fetching…') : _('Fetch now') ]);
					btn.disabled = fetching;
					btn.addEventListener('click', function() {
						fetching = true;
						paintBanners();
						L.resolveDefault(callDbFetch(), null).then(function() {
							setTimeout(refreshStatusOnly, 1500);
						});
					});
					children.push(btn);
				}
				list.push(E('div', { 'class': 'vx-banner vx-banner-warn' }, children));
			}
			dom.content(bannerSlot, list);
		}

		function paintHeadline() {
			var h = status.home || {};
			var total = (summary && Array.isArray(summary.total)) ? summary.total : [ 0, 0 ];
			var kids = [];
			if (!h.cc) {
				kids.push(E('p', { 'class': 'vx-muted' }, [
					canAdmin ? _('Where is home?') : _('Set home to see what stays in the country')
				]));
				if (canAdmin) {
					var codes = Object.keys((globe.data && globe.data.cc) || {}).sort();
					var pick = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Home country') },
						[ E('option', { 'value': '' }, [ _('Choose country…') ]) ].concat(codes.map(function(cc) {
							return E('option', { 'value': cc }, [ cc + ' · ' + countryName(cc) ]);
						}))
					);
					var saveBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action' }, [ _('Save') ]);
					saveBtn.addEventListener('click', function() {
						if (!pick.value) return;
						/* without a place: the page puts it at the country's own
						   point (a whole number would be refused as a place) */
						L.resolveDefault(callSetHome(pick.value), null).then(function() {
							refreshData();
						});
					});
					kids.push(E('div', { 'class': 'vx-geo-home-pick' }, [ pick, saveBtn ]));
				}
			} else {
				var pct = summary && summary.home_share != null ? Math.round(summary.home_share * 100) : 0;
				kids.push(E('div', { 'class': 'vx-geo-big' }, [ _('%d %%').format(pct) ]));
				kids.push(E('p', {}, [ _('to servers in %s').format(countryName(h.cc)) ]));
			}

			var dl = E('dl', { 'class': 'vx-kvs' });
			kit.kv(_('Traffic'), _('%s received · %s sent').format(kit.bytes(total[1] || 0), kit.bytes(total[0] || 0))).forEach(function(n) { dl.appendChild(n); });
			kit.kv(_('Countries'), kit.count((summary && summary.countries ? summary.countries.length : 0))).forEach(function(n) { dl.appendChild(n); });
			var cdnRow = kit.kv(
				E('span', { 'title': _('Content networks often serve files locally even when registered abroad') }, [ _('Content networks') ]),
				fmtShare(summary ? summary.cdn_share : 0)
			);
			cdnRow.forEach(function(n) { dl.appendChild(n); });
			kit.kv(_('Location unknown'), fmtShare(summary ? summary.unplaced_share : 0)).forEach(function(n) { dl.appendChild(n); });
			kids.push(dl);
			if (!hasTraffic()) {
				kids.push(E('div', { 'class': 'vx-geo-empty-note' }, [
					kit.empty(_('No internet traffic in this period.'))
				]));
			}

			dom.content(headlineSlot, [ kit.card(_('Overview'), kids) ]);
		}

		function paintGlobe() {
			var hp = homeCoords();
			var list = (summary && Array.isArray(summary.countries)) ? summary.countries : [];
			var cdnByCc = {};
			if (summary && Array.isArray(summary.owners)) {
				/* dashed when majority of traffic to a country is CDN? Spec marks cdn owners dashed */
			}
			var arcs = list.map(function(c) {
				var pt = (c.lat != null && c.lon != null) ? [ c.lat, c.lon ] : globe.point(c.cc);
				return {
					cc: c.cc,
					lat: pt ? pt[0] : null,
					lon: pt ? pt[1] : null,
					share: c.share || 0,
					dashed: !!cdnByCc[c.cc],
					selected: state.cc === c.cc
				};
			});
			g.setData({ home: hp, arcs: arcs });
			g.drawNow();

			var hideAuto = kit.reducedMotion() || kit.lowPower();
			autoWrap.style.display = hideAuto ? 'none' : '';
			dom.content(globeCardSlot, [
				kit.card(_('Destinations'), [
					E('div', { 'class': 'vx-geo-globe-wrap' }, [
						farSlot,
						canvas,
						E('div', { 'class': 'vx-geo-meta' }, [
							E('span', {}, [ _('line width = share of data') ]),
							autoWrap
						]),
						attributionNode()
					])
				])
			]);
		}

		function paintCountries() {
			if (!hasTraffic()) {
				dom.content(countriesSlot, []);
				return;
			}
			var list = (summary && Array.isArray(summary.countries)) ? summary.countries : [];
			if (!list.length && !(summary && summary.unplaced_share > 0)) {
				dom.content(countriesSlot, [ kit.card(_('Countries'), [ kit.empty(_('No internet traffic in this period.')) ]) ]);
				return;
			}
			var lim = showAllCountries ? list.length : 40;
			var rows = [];
			list.slice(0, lim).forEach(function(c) {
				var bytesSum = (c.bytes ? (c.bytes[0] + c.bytes[1]) : 0);
				var chips = (c.apps || []).slice(0, 3).map(function(a) {
					return E('span', { 'class': 'vx-tag' }, [ a ]);
				});
				var btn = E('button', {
					'type': 'button',
					'class': 'vx-geo-row-btn',
					'aria-pressed': String(state.cc === c.cc),
					'title': kit.bytes(bytesSum),
					'click': function() { toggleCountry(c.cc); }
				}, [
					E('span', { 'class': 'vx-geo-lbl' }, [
						E('span', { 'class': 'vx-geo-cc' }, [ c.cc ]),
						E('span', {}, [ countryName(c.cc) ])
					].concat(chips)),
					makeBar(Math.round((c.share || 0) * 100)),
					E('span', { 'class': 'vx-geo-pct' }, [ fmtShare(c.share) ])
				]);
				rows.push(btn);
			});
			if (summary && summary.unplaced_share > 0) {
				var ub = summary.unplaced ? (summary.unplaced[0] + summary.unplaced[1]) : 0;
				rows.push(E('div', { 'class': 'vx-geo-row', 'title': kit.bytes(ub) }, [
					E('span', { 'class': 'vx-geo-lbl' }, [ _('Location unknown') ]),
					makeBar(Math.round(summary.unplaced_share * 100)),
					E('span', { 'class': 'vx-geo-pct' }, [ fmtShare(summary.unplaced_share) ])
				]));
			}
			if (list.length > 40 && !showAllCountries) {
				rows.push(E('button', {
					'type': 'button',
					'class': 'btn cbi-button',
					'click': function() { showAllCountries = true; paintCountries(); }
				}, [ _('+ %d more').format(list.length - 40) ]));
			}
			dom.content(countriesSlot, [
				kit.card(_('Countries'), [ E('div', { 'class': 'vx-geo-rows' }, rows) ])
			]);
		}

		// "Everyone else" is the listed rest only; traffic with no known
		// network (no IP database then, private ranges) gets its own row.
		// Older daemons send neither share: the rest is then all of it.
		function restRows(rows, rest, none, more, shown) {
			if (rest == null) {
				if (!more)
					return;
				rest = Math.max(0, 1 - shown);
				none = 0;
			}
			if (rest > 0.0005 || (more && rest > 0))
				rows.push(E('div', { 'class': 'vx-geo-row' }, [
					E('span', { 'class': 'vx-muted' }, [ _('Everyone else') ]),
					makeBar(Math.round(rest * 100)),
					E('span', { 'class': 'vx-geo-pct' }, [ fmtShare(rest) ])
				]));
			if (none > 0.0005)
				rows.push(E('div', { 'class': 'vx-geo-row' }, [
					E('span', { 'class': 'vx-muted' }, [ _('Network unknown') ]),
					makeBar(Math.round(none * 100)),
					E('span', { 'class': 'vx-geo-pct' }, [ fmtShare(none) ])
				]));
		}

		function paintAsns() {
			/* stored days keep no networks per device */
			if (!hasTraffic() || (state.mac && state.period !== 'live')) {
				dom.content(asnSlot, []);
				return;
			}
			var asns = (summary && Array.isArray(summary.asns)) ? summary.asns : [];
			if (state.cc)
				asns = asns.filter(function(a) { return a.cc === state.cc; });
			var hasHomeAsn = !!(status.home && status.home.asn);
			var toggle = '';
			if (hasHomeAsn) {
				var bNet = E('button', { 'type': 'button', 'aria-pressed': String(asnMode === 'network') }, [ _('Network') ]);
				var bRel = E('button', { 'type': 'button', 'aria-pressed': String(asnMode === 'relation') }, [ _('Home ISP / Abroad') ]);
				bNet.addEventListener('click', function() { asnMode = 'network'; paintAsns(); });
				bRel.addEventListener('click', function() { asnMode = 'relation'; paintAsns(); });
				toggle = E('div', { 'class': 'vx-geo-seg vx-geo-head-toggle' }, [ bNet, bRel ]);
			}
			var rows = [];
			if (hasHomeAsn && asnMode === 'relation') {
				groupAsnByRelation(asns, status.home).forEach(function(gr) {
					rows.push(E('div', { 'class': 'vx-geo-row', 'title': kit.bytes(gr.bytes) }, [
						E('span', { 'class': 'vx-geo-lbl' }, [ gr.label ]),
						makeBar(Math.round(gr.share * 100)),
						E('span', { 'class': 'vx-geo-pct' }, [ fmtShare(gr.share) ])
					]));
				});
			} else {
				var top = asns.slice(0, 12);
				var shownShare = 0;
				top.forEach(function(a) {
					shownShare += a.share || 0;
					rows.push(E('div', { 'class': 'vx-geo-row', 'title': kit.bytes(a.bytes || 0) }, [
						E('span', { 'class': 'vx-geo-lbl' }, [
							E('span', {}, [ a.name || ('AS' + a.asn) ]),
							E('span', { 'class': 'vx-geo-cc' }, [ 'AS' + a.asn ]),
							a.cc ? E('span', { 'class': 'vx-muted' }, [ a.cc ]) : ''
						]),
						makeBar(Math.round((a.share || 0) * 100)),
						E('span', { 'class': 'vx-geo-pct' }, [ fmtShare(a.share) ])
					]));
				});
				if (!state.cc)
					restRows(rows, summary && summary.asn_rest_share, summary && summary.asn_none_share, asns.length > 12, shownShare);
				else if (asns.length > 12) {
					var restCc = Math.max(0, asns.reduce(function(a, x) { return a + (x.share || 0); }, 0) - shownShare);
					restRows(rows, restCc, 0, true, shownShare);
				}
			}
			dom.content(asnSlot, [
				kit.card(null, [
					E('div', { 'class': 'vx-card-head' }, [
						E('h3', { 'class': 'vx-card-title' }, [ _('By network') ]),
						toggle
					]),
					rows.length ? E('div', { 'class': 'vx-geo-rows' }, rows) : kit.empty(state.cc ? _('None of the largest networks is in this country.') : _('No internet traffic in this period.'))
				])
			]);
		}

		function paintOwners() {
			if (!hasTraffic()) {
				dom.content(ownersSlot, []);
				return;
			}
			var list = (summary && Array.isArray(summary.owners)) ? summary.owners : [];
			var rows = [];
			var shown = 0;
			list.slice(0, 12).forEach(function(o) {
				shown += o.share || 0;
				var tags = [];
				if (o.flags & 1) tags.push(E('span', { 'class': 'vx-tag' }, [ _('cdn') ]));
				if (o.flags & 2) tags.push(E('span', { 'class': 'vx-tag' }, [ _('access') ]));
				rows.push(E('div', { 'class': 'vx-geo-row', 'title': kit.bytes(o.bytes || 0) }, [
					E('span', { 'class': 'vx-geo-lbl' }, [ E('span', {}, [ o.name || o.id ]) ].concat(tags)),
					makeBar(Math.round((o.share || 0) * 100)),
					E('span', { 'class': 'vx-geo-pct' }, [ fmtShare(o.share) ])
				]));
			});
			restRows(rows, summary && summary.owner_rest_share, summary && summary.owner_none_share, list.length > 12, shown);
			dom.content(ownersSlot, [
				kit.card(_('Owners'), [
					rows.length ? E('div', { 'class': 'vx-geo-rows' }, rows) : kit.empty(_('No internet traffic in this period.'))
				])
			]);
		}

		/* one table per kind of figures, so a refresh keeps the sorting */
		var destTables = {};

		function paintDests() {
			if (!hasTraffic() || (state.period !== 'live' && state.period !== 'today')) {
				dom.content(destsSlot, []);
				return;
			}
			var rows = (dests && Array.isArray(dests.rows)) ? dests.rows : [];
			if (state.cc)
				rows = rows.filter(function(r) { return r.cc === state.cc; });
			if (!rows.length) {
				dom.content(destsSlot, [ kit.card(_('Busiest destinations'), [ kit.empty(_('No destinations in this period.')) ]) ]);
				return;
			}
			var isLive = state.period === 'live';
			var dt = destTables[isLive] = destTables[isLive] || tbl.create({
				columns: [
					{ key: 'dest', label: _('Destination'), render: function(r) { return kit.sens(r.host || r.ip); } },
					{ key: 'app', label: _('App'), render: function(r) { return r.app || ''; } },
					{ key: 'cc', label: _('Country'), render: function(r) { return r.cc ? countryName(r.cc) : ''; } },
					{ key: 'owner', label: _('Owner'), render: function(r) { return r.owner || ''; } },
					{ key: 'asn', label: _('Network'), render: function(r) { return r.asn_name || (r.asn ? 'AS' + r.asn : ''); } },
					{ key: 'recv', label: isLive ? _('Recv rate') : _('Received'), num: true, render: function(r) { return isLive ? kit.bits((r.rate ? r.rate[1] : 0) * 8) : kit.bytes(r.recv); } },
					{ key: 'sent', label: isLive ? _('Sent rate') : _('Sent'), num: true, render: function(r) { return isLive ? kit.bits((r.rate ? r.rate[0] : 0) * 8) : kit.bytes(r.sent); } },
					{
						key: 'devs', label: _('Devices'), num: true,
						render: function(r) {
							var ms = r.macs || [];
							if (ms.length === 1)
								return E('a', { 'href': L.url('admin/status/vantage_device') + '#mac=' + encodeURIComponent(ms[0]) }, [ kit.count(1) ]);
							return E('span', { 'title': ms.join(', ') }, [ kit.count(ms.length) ]);
						}
					}
				],
				empty: _('No destinations in this period.')
			});
			dt.update(rows);
			dom.content(destsSlot, [ kit.card(_('Busiest destinations'), [ dt.el ]) ]);
		}

		function paintAll() {
			if (mainGrid && mainGrid.classList)
				mainGrid.classList.toggle('is-empty', !hasTraffic());
			paintToolbar();
			paintBanners();
			paintHeadline();
			paintGlobe();
			paintCountries();
			paintAsns();
			paintOwners();
			paintDests();
		}

		function refreshStatusOnly() {
			L.resolveDefault(callStatus(), null).then(function(s) {
				/* it may have failed: it can be asked for again */
				fetching = false;
				if (s && !s.error) status = s;
				paintAll();
			});
		}

		var refreshed = Date.now();

		function refreshData() {
			var key = [ state.period, state.mac, state.dir ].join('|');
			refreshed = Date.now();
			return Promise.all([
				L.resolveDefault(callStatus(), null),
				L.resolveDefault(callSummary(state.period, state.mac, state.dir), null),
				(state.period === 'live' || state.period === 'today')
					? L.resolveDefault(callDests(state.period, state.mac), null)
					: Promise.resolve(null),
				L.resolveDefault(callSyncStatus(), null)
			]).then(function(res) {
				/* something else was chosen meanwhile: its own answer draws */
				if (key !== [ state.period, state.mac, state.dir ].join('|')) return;
				if (res[0] && !res[0].error) status = res[0];
				if (res[1] && !res[1].error) summary = res[1];
				if (res[2] && !res[2].error) dests = res[2];
				if (res[3]) sync = res[3];
				if (status.db && status.db.state === 'ok') fetching = false;
				paintAll();
			});
		}

		paintAll();

		/* live figures every few seconds; a longer period costs the router
		   far more to add up and hardly changes */
		poll.add(function() {
			if (state.period !== 'live' && Date.now() - refreshed < kit.pollSeconds(30) * 1000 - 500)
				return Promise.resolve();
			return refreshData();
		}, kit.pollSeconds(3));

		root.appendChild(E('h2', {}, [ _('Data map') ]));
		root.appendChild(E('div', { 'class': 'vx-geo-bar' }, [
			E('div', { 'class': 'vx-geo-controls' }, [ periodSeg, devSel, dirSel ]),
			headMeta
		]));
		root.appendChild(bannerSlot);
		root.appendChild(mainGrid);
		root.appendChild(E('div', { 'class': 'vx-geo-bottom' }, [ ownersSlot, destsSlot ]));

		return root;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
