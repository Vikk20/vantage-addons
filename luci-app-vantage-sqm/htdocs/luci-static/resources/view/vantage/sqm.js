'use strict';
'require view';
'require rpc';
'require poll';
'require dom';
'require ui';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.chart as chart';
'require vantage.addons.acl as acl';

/* Queue (SQM) page (admin/network/vantage_sqm): live shaper rates, drops,
   ECN marks, backlog, per-tin delay table, 10m/24h charts, admin-only
   latency-under-load test with saved comparisons. Pure model helpers are
   attached to the returned view for unit testing. */

var callStatus = rpc.declare({ object: 'luci.vantage.sqm', method: 'status' });
var callNow = rpc.declare({ object: 'luci.vantage.sqm', method: 'now' });
var callHistory = rpc.declare({ object: 'luci.vantage.sqm', method: 'history', params: [ 'range' ] });
var callTests = rpc.declare({ object: 'luci.vantage.sqm', method: 'tests' });
var callTestStart = rpc.declare({ object: 'luci.vantage.sqm', method: 'test_start' });
var callTestStatus = rpc.declare({ object: 'luci.vantage.sqm', method: 'test_status', params: [ 'id' ] });
var callSetTest = rpc.declare({ object: 'luci.vantage.sqm', method: 'set_test', params: [ 'target', 'down_url', 'up_url' ] });
var callSyncStatus = rpc.declare({ object: 'luci.vantage.sync', method: 'status' });

var cssPromise = null;
function loadSqmCss() {
	if (cssPromise) return cssPromise;
	cssPromise = fetch(L.resource('vantage/addons/sqm.css') + '?v=' + L.env.resource_version)
		.then(function(r) { return r.ok ? r.text() : ''; })
		.then(function(text) {
			if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
			var sheet = new CSSStyleSheet();
			sheet.replaceSync(text);
			document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
		})
		.catch(function() {});
	return cssPromise;
}

function fmtMs(v) {
	if (v == null || !isFinite(+v)) return kit.DASH;
	var n = +v;
	return _('%s ms').format(n >= 100 ? n.toFixed(0) : n >= 10 ? n.toFixed(1) : n.toFixed(2).replace(/\.?0+$/, '') || '0');
}

function fmtRatePs(v) {
	if (v == null || !isFinite(+v)) return kit.DASH;
	return _('%s/s').format(String(Math.round(+v * 10) / 10));
}

function fmtSignedMs(v) {
	if (v == null || !isFinite(+v)) return kit.DASH;
	var n = Math.round(+v);
	return _('%s ms').format((n >= 0 ? '+' : '−') + Math.abs(n));
}

function hasMenuPath(tree, path) {
	var cur = tree, parts = String(path || '').split('/').filter(Boolean);
	for (var i = 0; i < parts.length; i++) {
		if (!cur || !cur.children || !cur.children[parts[i]]) return false;
		cur = cur.children[parts[i]];
	}
	return true;
}

function gradeTone(grade) {
	if (grade === 'A' || grade === 'B') return 'ok';
	if (grade === 'C') return 'warn';
	return 'err';
}

function errorText(code) {
	switch (code) {
	case 'busy': return _('Another test is running or the WAN already carries over 20% of the shaper rate.');
	case 'rate': return _('Wait 10 minutes between latency tests.');
	case 'no_target': return _('No test target is configured and no WAN gateway was found.');
	case 'timeout': return _('The test timed out before finishing.');
	case 'unreachable': return _('The test target did not reply to ping.');
	case 'no_load': return _('The download or upload of the test failed: check the test URLs.');
	case 'invalid': return _('Check the test target and URLs (http:// or https://, up to 300 characters).');
	default: return _('Latency test failed (%s).').format(code || '?');
	}
}

function syncNote(sync) {
	if (!sync || !sync.v) return null;
	if (!sync.enabled)
		return { kind: 'info', text: _('Off-router storage is off: saved test history stays in RAM until restart.') };
	var b = sync.blobs && sync.blobs['sqm-tests'];
	if (b && b.pending && sync.error)
		return { kind: 'warn', text: _('History from before the restart is not loaded yet (storage server not reachable).') };
	if (sync.error)
		return { kind: 'warn', text: _('Off-router storage error: %s').format(sync.error) };
	return null;
}

function statusBanners(st, now) {
	var out = [];
	if (st && st.sqm_installed === false)
		out.push({ kind: 'warn', text: _('SQM is not installed.') });
	else if (!now || !now.v)
		out.push({ kind: 'err', text: _('The SQM monitor does not answer.') });
	else if (!now.enabled)
		out.push({ kind: 'warn', text: _('SQM is off.') });

	if (now && now.warn) {
		var w = now.warn, a = w.args || {};
		var dirLabel = a.dir === 'up' ? _('Upload') : _('Download');
		if (w.kind === 'drops')
			out.push({ kind: 'warn', text: _('%s packet drops spiked (%s/s, limit %s/s).').format(dirLabel, String(a.value || 0), String(a.limit || 0)) });
		else if (w.kind === 'delay')
			out.push({ kind: 'warn', text: _('%s queue delay spiked on %s (%s ms, limit %s ms).').format(dirLabel, String(a.tin || ''), String(a.value || 0), String(a.limit || 0)) });
		else if (w.kind === 'backlog')
			out.push({ kind: 'warn', text: _('%s queue backlog exceeded half of memory limit.').format(dirLabel) });
	}

	if (now && now.dirs && ((now.dirs.down && now.dirs.down.saturated) || (now.dirs.up && now.dirs.up.saturated)))
		out.push({ kind: 'info', text: _('The shaper is full: the line may be faster than configured, or simply busy.') });

	return out;
}

function dirModel(d) {
	d = d || {};
	var rate = +d.rate || 0, conf = +d.conf_rate || 0;
	var pct = conf > 0 ? Math.min(100, Math.round(rate / conf * 100)) : 0;
	return {
		rate: rate,
		conf_rate: conf,
		pct: pct,
		saturated: !!d.saturated,
		drops: +d.drops || 0,
		drops_ps: +d.drops_ps || 0,
		marks: +d.marks || 0,
		marks_ps: +d.marks_ps || 0,
		backlog: +d.backlog || 0,
		mem_used: +d.mem_used || 0,
		mem_limit: +d.mem_limit || 0,
		cap_est: +d.cap_est || 0,
		is_cake: !!d.is_cake,
		tins: Array.isArray(d.tins) ? d.tins : []
	};
}

function tinLabel(name) {
	switch (name) {
	case 'Bulk': return _('Bulk');
	case 'Best effort': return _('Best effort');
	case 'Video': return _('Video');
	case 'Voice': return _('Voice');
	default: return String(name || '');
	}
}

function buildChartData(hist) {
	var pts = (hist && Array.isArray(hist.points)) ? hist.points : [];
	var t = [], dnRate = [], upRate = [], dnAvg = [], dnPeak = [], upAvg = [], upPeak = [];
	for (var i = 0; i < pts.length; i++) {
		var p = pts[i] || {};
		t.push((p.t || 0) * 1000);
		dnRate.push(p.down ? p.down.rate : null);
		upRate.push(p.up ? p.up.rate : null);
		dnAvg.push(p.down ? p.down.avg_ms : null);
		dnPeak.push(p.down ? p.down.peak_ms : null);
		upAvg.push(p.up ? p.up.avg_ms : null);
		upPeak.push(p.up ? p.up.peak_ms : null);
	}
	var gapMs = (hist && hist.range === '24h') ? 180000 : 30000;
	return {
		t: t,
		gapMs: gapMs,
		rateSeries: [
			{ label: _('Download'), values: dnRate, cls: 1 },
			{ label: _('Upload'), values: upRate, cls: 2 }
		],
		delaySeries: [
			{ label: _('Download avg'), values: dnAvg, cls: 1 },
			{ label: _('Download peak'), values: dnPeak, cls: 3 },
			{ label: _('Upload avg'), values: upAvg, cls: 2 },
			{ label: _('Upload peak'), values: upPeak, cls: 4 }
		]
	};
}

/* difference to the previous (older) test in newest-first list */
function comparePrevious(tests) {
	var list = Array.isArray(tests) ? tests : [];
	return list.map(function(cur, idx) {
		var prev = list[idx + 1];
		var diff = (prev && prev.added_ms != null && cur && cur.added_ms != null)
			? Math.round((cur.added_ms - prev.added_ms) * 10) / 10 : null;
		return { test: cur, diff_ms: diff };
	});
}

function testSettingsText(s) {
	if (!s) return kit.DASH;
	var parts = [];
	if (s.download || s.upload)
		parts.push(_('%s / %s kbit/s').format(String(s.download || 0), String(s.upload || 0)));
	if (s.overhead != null)
		parts.push(_('overhead %d').format(+s.overhead || 0));
	if (s.linklayer && s.linklayer !== 'none')
		parts.push(String(s.linklayer));
	if (s.script)
		parts.push(String(s.script));
	return parts.length ? parts.join(' · ') : kit.DASH;
}

function phaseLabel(phase) {
	switch (phase) {
	case 'idle': return _('Measuring idle latency...');
	case 'download': return _('Testing download under load...');
	case 'upload': return _('Testing upload under load...');
	case 'done': return _('Finished');
	case 'error': return _('Failed');
	default: return _('Running...');
	}
}

return view.extend({
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	load: function() {
		return Promise.all([
			kit.css(),
			loadSqmCss(),
			acl.load(),
			L.resolveDefault(callStatus(), null),
			L.resolveDefault(callNow(), null),
			L.resolveDefault(callHistory('10m'), null),
			L.resolveDefault(callTests(), null),
			L.resolveDefault(callSyncStatus(), null),
			ui && ui.menu && ui.menu.load ? L.resolveDefault(ui.menu.load(), null) : Promise.resolve(null)
		]);
	},

	dirCard: function(title, raw) {
		var m = dirModel(raw);
		var fillCls = 'vx-sqm-fill' + (m.saturated ? ' vx-sqm-fill-warn' : '');
		var fill = E('div', { 'class': fillCls });
		fill.style.width = m.pct + '%';

		var kvCell = function(label, val) {
			return E('div', {}, [ E('dt', {}, [ label ]), E('dd', {}, [ val ]) ]);
		};
		var kvItems = [
			kvCell(_('Drops'), _('%s (%s)').format(kit.count(m.drops), fmtRatePs(m.drops_ps))),
			kvCell(_('ECN marks'), _('%s (%s)').format(kit.count(m.marks), fmtRatePs(m.marks_ps))),
			kvCell(_('Backlog'), kit.bytes(m.backlog)),
			kvCell(_('Memory'), m.mem_limit ? _('%s / %s').format(kit.bytes(m.mem_used), kit.bytes(m.mem_limit)) : kit.bytes(m.mem_used))
		];
		if (m.cap_est)
			kvItems.push(kvCell(_('Capacity estimate'), kit.bits(m.cap_est)));
		var kvs = E('dl', { 'class': 'vx-kvgrid' }, kvItems);

		var tinSection;
		if (!m.is_cake) {
			tinSection = E('p', { 'class': 'vx-empty' }, [ _('Per-tin detail needs cake.') ]);
		}
		else if (!m.tins.length) {
			tinSection = E('p', { 'class': 'vx-empty' }, [ _('No tin counters yet.') ]);
		}
		else {
			tinSection = E('div', { 'class': 'vx-table-wrap vx-sqm-tins' }, [
				E('table', { 'class': 'vx-table' }, [
					E('thead', {}, [
						E('tr', {}, [
							E('th', {}, [ _('Tin') ]),
							E('th', { 'class': 'vx-num' }, [ _('Threshold') ]),
							E('th', { 'class': 'vx-num' }, [ _('Rate') ]),
							E('th', { 'class': 'vx-num' }, [ _('Avg delay') ]),
							E('th', { 'class': 'vx-num' }, [ _('Peak delay') ]),
							E('th', { 'class': 'vx-num' }, [ _('Base delay') ]),
							E('th', { 'class': 'vx-num' }, [ _('Drops') ]),
							E('th', { 'class': 'vx-num' }, [ _('Marks') ]),
							E('th', { 'class': 'vx-num' }, [ _('Flows') ])
						])
					]),
					E('tbody', {}, m.tins.map(function(t) {
						return E('tr', {}, [
							E('td', {}, [ tinLabel(t.name) ]),
							E('td', { 'class': 'vx-num' }, [ t.thr ? kit.bits(t.thr) : '' ]),
							E('td', { 'class': 'vx-num' }, [ kit.bits(t.rate) ]),
							E('td', { 'class': 'vx-num' }, [ fmtMs(t.avg_ms) ]),
							E('td', { 'class': 'vx-num' }, [ fmtMs(t.peak_ms) ]),
							E('td', { 'class': 'vx-num' }, [ fmtMs(t.base_ms) ]),
							E('td', { 'class': 'vx-num' }, [ kit.count(t.drops) ]),
							E('td', { 'class': 'vx-num' }, [ kit.count(t.marks) ]),
							E('td', { 'class': 'vx-num' }, [ String(t.sparse || 0) + ' / ' + String(t.bulk || 0) ])
						]);
					}))
				])
			]);
		}

		return kit.card(title, [
			E('div', { 'class': 'vx-sqm-meter' }, [
				E('div', { 'class': 'vx-sqm-meter-top' }, [
					E('span', { 'class': 'vx-sqm-rate' }, [ kit.bits(m.rate) ]),
					m.conf_rate ? E('span', { 'class': 'vx-head-sub' }, [ _('Shaper: %s (%d%%)').format(kit.bits(m.conf_rate), m.pct) ]) : ''
				]),
				E('div', { 'class': 'vx-sqm-bar', 'role': 'progressbar', 'aria-valuenow': String(m.pct), 'aria-valuemin': '0', 'aria-valuemax': '100', 'aria-label': title }, [ fill ])
			]),
			kvs,
			tinSection
		]);
	},

	renderCharts: function(slot, hist) {
		var data = buildChartData(hist);
		if (!data.t.length) {
			dom.content(slot, [ kit.empty(_('Collecting samples...')) ]);
			return;
		}
		var xFmt = function(ms) { return kit.when(Math.round(ms / 1000)); };
		var rateChart = chart.render({
			kind: 'line', t: data.t, series: data.rateSeries,
			height: 150, yFmt: function(v) { return kit.bits(v); }, xFmt: xFmt,
			gapMs: data.gapMs, label: _('SQM traffic rate history')
		});
		var delayChart = chart.render({
			kind: 'line', t: data.t, series: data.delaySeries,
			height: 150, yFmt: fmtMs, xFmt: xFmt,
			gapMs: data.gapMs, label: _('SQM queue delay history')
		});
		dom.content(slot, [
			E('div', { 'class': 'vx-sqm-charts' }, [
				E('div', {}, [
					E('p', { 'class': 'vx-sqm-chart-sub' }, [ _('Rate') ]),
					rateChart,
					E('div', { 'class': 'vx-sqm-legend' }, [
						E('span', {}, [ E('span', { 'class': 'vx-sqm-dot vx-sqm-dot-1' }), _('Download') ]),
						E('span', {}, [ E('span', { 'class': 'vx-sqm-dot vx-sqm-dot-2' }), _('Upload') ])
					])
				]),
				E('div', {}, [
					E('p', { 'class': 'vx-sqm-chart-sub' }, [ _('Delay') ]),
					delayChart,
					E('div', { 'class': 'vx-sqm-legend' }, [
						E('span', {}, [ E('span', { 'class': 'vx-sqm-dot vx-sqm-dot-1' }), _('Download avg') ]),
						E('span', {}, [ E('span', { 'class': 'vx-sqm-dot vx-sqm-dot-3' }), _('Download peak') ]),
						E('span', {}, [ E('span', { 'class': 'vx-sqm-dot vx-sqm-dot-2' }), _('Upload avg') ]),
						E('span', {}, [ E('span', { 'class': 'vx-sqm-dot vx-sqm-dot-4' }), _('Upload peak') ])
					])
				])
			])
		]);
	},

	renderLatestTest: function(slot, t) {
		if (!t) {
			dom.content(slot, []);
			return;
		}
		var tone = gradeTone(t.grade);
		var parts = [
			E('span', { 'class': 'vx-sqm-grade vx-sqm-grade-' + tone }, [ t.grade || '?' ]),
			' ',
			E('strong', {}, [ _('Idle %s').format(fmtMs(t.idle && t.idle.median_ms)) ])
		];
		if (t.down)
			parts.push(' · ', _('Download %s (%s)').format(fmtSignedMs(t.down_added_ms), kit.bits(t.down.rate_bps)));
		if (t.up)
			parts.push(' · ', _('Upload %s (%s)').format(fmtSignedMs(t.up_added_ms), kit.bits(t.up.rate_bps)));
		if (t.mode === 'current_traffic')
			parts.push(' · ', _('with current traffic only'));

		dom.content(slot, [ E('div', { 'class': 'vx-banner vx-banner-' + tone }, parts) ]);
	},

	renderTestsTable: function(slot, tests) {
		var rows = comparePrevious(tests);
		if (!rows.length) {
			dom.content(slot, [ kit.empty(_('No latency tests recorded yet.')) ]);
			return;
		}
		var hasUp = rows.some(function(r) { return r.test && r.test.up; });
		dom.content(slot, [
			E('div', { 'class': 'vx-table-wrap' }, [
				E('table', { 'class': 'vx-table' }, [
					E('thead', {}, [
						E('tr', {}, [
							E('th', {}, [ _('When') ]),
							E('th', {}, [ _('Grade') ]),
							E('th', { 'class': 'vx-num' }, [ _('Idle') ]),
							E('th', { 'class': 'vx-num' }, [ _('Download') ]),
							hasUp ? E('th', { 'class': 'vx-num' }, [ _('Upload') ]) : '',
							E('th', { 'class': 'vx-num' }, [ _('vs previous') ]),
							E('th', {}, [ _('Shaper settings') ])
						])
					]),
					E('tbody', {}, rows.map(function(row) {
						var t = row.test, diff = row.diff_ms;
						var diffNode = '';
						if (diff != null) {
							var dCls = diff < 0 ? 'vx-sqm-diff-better' : (diff > 0 ? 'vx-sqm-diff-worse' : '');
							diffNode = E('span', { 'class': dCls }, [ fmtSignedMs(diff) ]);
						}
						var when = t.at ? kit.ago(t.at) : kit.DASH;
						return E('tr', {}, [
							E('td', { 'class': 'vx-sqm-nowrap', 'title': t.at ? new Date(t.at * 1000).toLocaleString() : '' }, [ when ]),
							E('td', {}, [ E('span', { 'class': 'vx-sqm-grade vx-sqm-grade-' + gradeTone(t.grade) }, [ t.grade || '?' ]) ]),
							E('td', { 'class': 'vx-num vx-sqm-nowrap' }, [ fmtMs(t.idle && t.idle.median_ms) ]),
							E('td', { 'class': 'vx-num' }, [ t.down ? _('%s (%s)').format(fmtSignedMs(t.down_added_ms), kit.bits(t.down.rate_bps)) : '' ]),
							hasUp ? E('td', { 'class': 'vx-num' }, [ t.up ? _('%s (%s)').format(fmtSignedMs(t.up_added_ms), kit.bits(t.up.rate_bps)) : '' ]) : '',
							E('td', { 'class': 'vx-num vx-sqm-nowrap' }, [ diffNode ]),
							E('td', {}, [
								testSettingsText(t.settings),
								t.mode === 'current_traffic' ? E('span', { 'class': 'vx-tag' }, [ _('current traffic') ]) : ''
							])
						]);
					}))
				])
			])
		]);
	},

	render: function(loaded) {
		var self = this;
		var st = loaded[3] || {};
		var now = loaded[4] || {};
		var hist = loaded[5] || {};
		var testsData = loaded[6] || {};
		var sync = loaded[7] || null;
		var menuTree = loaded[8] || null;

		var canAdmin = acl.can('luci.vantage.sqm', 'test_start') && acl.can('luci.vantage.sqm', 'set_test');
		var q = Array.isArray(st.queues) ? st.queues.filter(function(x) { return x.enabled; })[0] : null;
		var subText = (now && now.enabled)
			? [ now.qdisc || (q && q.qdisc) || 'cake', now.diffserv || '', q && q.script ? q.script : '' ].filter(Boolean).join(' · ')
			: (st.sqm_installed === false ? _('SQM is not installed') : _('SQM is off'));

		var headActions = [];
		if (hasMenuPath(menuTree, 'admin/network/sqm'))
			headActions.push(E('a', { 'class': 'btn cbi-button', 'href': L.url('admin/network/sqm') }, [ _('SQM settings') ]));

		var root = E('div', { 'class': 'vx-app vx-sqm' }, [ nav.head('sqm', headActions, subText) ]);
		kit.applyPrivate(root);

		var banners = E('div');
		var dirsGrid = E('div', { 'class': 'vx-grid' });
		var chartSlot = E('div');
		var range = '10m';

		function paintBanners(s, n) {
			var list = statusBanners(s, n);
			var sn = syncNote(sync);
			if (sn) list.push(sn);
			dom.content(banners, list.map(function(b) { return kit.banner(b.kind, b.text); }));
		}

		function paintDirs(n) {
			if (!n || !n.enabled || !n.dirs) {
				dom.content(dirsGrid, []);
				return;
			}
			dom.content(dirsGrid, [
				self.dirCard(_('Download (ingress)'), n.dirs.down),
				self.dirCard(_('Upload (egress)'), n.dirs.up)
			]);
		}

		paintBanners(st, now);
		paintDirs(now);
		this.renderCharts(chartSlot, hist);

		var btn10m = E('button', { 'type': 'button', 'class': 'btn cbi-button vx-sqm-tab-on', 'aria-pressed': 'true' }, [ _('10 min') ]);
		var btn24h = E('button', { 'type': 'button', 'class': 'btn cbi-button', 'aria-pressed': 'false' }, [ _('24 h') ]);
		function setRange(next) {
			range = next;
			btn10m.classList.toggle('vx-sqm-tab-on', range === '10m');
			btn24h.classList.toggle('vx-sqm-tab-on', range === '24h');
			btn10m.setAttribute('aria-pressed', range === '10m' ? 'true' : 'false');
			btn24h.setAttribute('aria-pressed', range === '24h' ? 'true' : 'false');
			L.resolveDefault(callHistory(range), null).then(function(h) {
				if (range === next && h && !h.error) self.renderCharts(chartSlot, h);
			});
		}
		btn10m.addEventListener('click', function() { setRange('10m'); });
		btn24h.addEventListener('click', function() { setRange('24h'); });

		var chartCard = kit.card(null, [
			E('div', { 'class': 'vx-card-head' }, [
				E('h3', { 'class': 'vx-card-title' }, [ _('History') ]),
				E('div', { 'class': 'vx-sqm-tabs' }, [ btn10m, btn24h ])
			]),
			chartSlot
		]);

		/* Latency under load test card + past results */
		var latestSlot = E('div');
		var pastSlot = E('div');
		var testList = Array.isArray(testsData.tests) ? testsData.tests : [];
		if (testList.length)
			this.renderLatestTest(latestSlot, testList[0]);
		this.renderTestsTable(pastSlot, testList);

		var testCard = '';
		var activeId = testsData.active && testsData.active.id ? testsData.active.id : null;
		var testPollTimer = null;

		if (canAdmin) {
			var cfg = st.config || {};
			var targetIn = E('input', { 'type': 'text', 'class': 'cbi-input-text vx-sens', 'value': cfg.target || '', 'placeholder': _('WAN gateway (auto)'), 'aria-label': _('Ping target') });
			var downIn = E('input', { 'type': 'text', 'class': 'cbi-input-text vx-sens', 'value': cfg.down_url || '', 'placeholder': _('Empty = current traffic only'), 'aria-label': _('Download URL') });
			var upIn = E('input', { 'type': 'text', 'class': 'cbi-input-text vx-sens', 'value': cfg.up_url || '', 'placeholder': _('Empty = upload test disabled'), 'aria-label': _('Upload URL') });

			var testMsg = E('div');
			var progressSlot = E('div');
			var confirmBox = E('div', { 'class': 'vx-sqm-confirm', 'hidden': 'hidden' });
			var runBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action' }, [ _('Test latency under load') ]);
			var saveBtn = E('button', { 'type': 'button', 'class': 'btn cbi-button' }, [ _('Save test settings') ]);

			var showMsg = function(kind, text) {
				dom.content(testMsg, text ? [ kit.banner(kind, text) ] : []);
			};

			var pollActive = function(id) {
				activeId = id;
				runBtn.disabled = true;
				if (testPollTimer) { clearTimeout(testPollTimer); testPollTimer = null; }
				var tickTest = function() {
					L.resolveDefault(callTestStatus(activeId), null).then(function(ts) {
						if (!ts || ts.error) {
							activeId = null;
							runBtn.disabled = false;
							dom.content(progressSlot, []);
							showMsg('err', errorText(ts && ts.error));
							return;
						}
						if (ts.state === 'running') {
							dom.content(progressSlot, [ kit.banner('info', _('%s (%d s)').format(phaseLabel(ts.phase), ts.elapsed_s || 0)) ]);
							testPollTimer = setTimeout(tickTest, 1000);
							return;
						}
						activeId = null;
						runBtn.disabled = false;
						dom.content(progressSlot, []);
						if (ts.state === 'done' && ts.result) {
							self.renderLatestTest(latestSlot, ts.result);
							L.resolveDefault(callTests(), null).then(function(td) {
								if (td && Array.isArray(td.tests))
									self.renderTestsTable(pastSlot, td.tests);
							});
						}
						else {
							showMsg('err', errorText(ts.error));
						}
					});
				};
				tickTest();
			};

			if (activeId)
				pollActive(activeId);

			saveBtn.addEventListener('click', function() {
				saveBtn.disabled = true;
				L.resolveDefault(callSetTest(targetIn.value.trim(), downIn.value.trim(), upIn.value.trim()), null).then(function(r) {
					saveBtn.disabled = false;
					if (r && r.ok) showMsg('ok', _('Saved test settings.'));
					else showMsg('err', errorText(r && r.error));
				});
			});

			runBtn.addEventListener('click', function() {
				confirmBox.removeAttribute('hidden');
				dom.content(confirmBox, [
					E('p', {}, [ _('Uses the full line for about 30 seconds.') ]),
					E('div', { 'class': 'vx-actions' }, [
						E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-action', 'click': function() {
							confirmBox.setAttribute('hidden', 'hidden');
							showMsg(null, '');
							runBtn.disabled = true;
							L.resolveDefault(callTestStart(), null).then(function(r) {
								if (r && r.id) {
									pollActive(r.id);
								}
								else {
									runBtn.disabled = false;
									showMsg('err', errorText(r && r.error));
								}
							});
						} }, [ _('Start test') ]),
						E('button', { 'type': 'button', 'class': 'btn cbi-button', 'click': function() {
							confirmBox.setAttribute('hidden', 'hidden');
						} }, [ _('Cancel') ])
					])
				]);
			});

			testCard = kit.card(_('Latency under load'), [
				E('div', { 'class': 'vx-form' }, [
					E('label', {}, [ _('Target') ]), targetIn,
					E('label', {}, [ _('Download URL') ]), downIn,
					E('label', {}, [ _('Upload URL') ]), upIn
				]),
				E('div', { 'class': 'vx-actions' }, [ runBtn, saveBtn ]),
				confirmBox,
				progressSlot,
				testMsg,
				latestSlot
			]);
		}
		else {
			testCard = latestSlot.childNodes.length ? kit.card(_('Last test'), [ latestSlot ]) : '';
		}

		var historyTestsCard = kit.card(_('Past test results'), [ pastSlot ]);

		poll.add(function() {
			var asked = range;
			return Promise.all([
				L.resolveDefault(callNow(), null),
				L.resolveDefault(callHistory(asked), null)
			]).then(function(r) {
				/* no answer: what is on the page is not now */
				paintBanners(st, r[0]);
				paintDirs(r[0]);
				if (range === asked && r[1] && !r[1].error)
					self.renderCharts(chartSlot, r[1]);
			});
		}, kit.pollSeconds(2));

		[ banners, dirsGrid, chartCard, testCard, historyTestsCard ].forEach(function(n) {
			if (n) root.appendChild(n);
		});
		return root;
	},

	/* pure helpers exposed for unit tests */
	fmtMs: fmtMs,
	fmtSignedMs: fmtSignedMs,
	hasMenuPath: hasMenuPath,
	gradeTone: gradeTone,
	errorText: errorText,
	syncNote: syncNote,
	statusBanners: statusBanners,
	dirModel: dirModel,
	buildChartData: buildChartData,
	comparePrevious: comparePrevious,
	testSettingsText: testSettingsText,
	phaseLabel: phaseLabel
});
