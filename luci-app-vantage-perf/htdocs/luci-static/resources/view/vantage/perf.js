'use strict';
'require view';
'require rpc';
'require poll';
'require vantage.addons.kit as kit';
'require vantage.addons.nav as nav';
'require vantage.addons.acl as acl';
'require vantage.perfchart as perfchart';

/* Performance monitor (Status -> Performance): CPU and memory by service
   group, 1 h and 24 h charts with synchronized crosshair, peak moments,
   memory breakdown, low-memory warning and restarts (reusing upstream's
   luci.vantage crash when the login holds Vantage's grant). */

var callServices = rpc.declare({ object: 'luci.vantage.addons', method: 'services' });
var callServiceSet = rpc.declare({ object: 'luci.vantage.addons', method: 'service', params: [ 'name', 'on' ] });
var callSyncStatus = rpc.declare({ object: 'luci.vantage.sync', method: 'status' });
var callStatus = rpc.declare({ object: 'luci.vantage.perf', method: 'status' });
var callNow = rpc.declare({ object: 'luci.vantage.perf', method: 'now' });
var callHistory = rpc.declare({ object: 'luci.vantage.perf', method: 'history', params: [ 'range' ] });
var callPrograms = rpc.declare({ object: 'luci.vantage.perf', method: 'programs', params: [ 'group' ] });
var callBoots = rpc.declare({ object: 'luci.vantage.perf', method: 'boots' });
var callCrash = rpc.declare({ object: 'luci.vantage', method: 'crash' });

var GROUPS = [
	{ id: 'wifi', cls: 'vx-pchart-c1', name: function() { return _('Wi-Fi'); }, desc: function() { return _('Radios, joining, encryption and roaming'); } },
	{ id: 'dns', cls: 'vx-pchart-c2', name: function() { return _('Addresses and names'); }, desc: function() { return _('Hands out addresses and answers name lookups'); } },
	{ id: 'netctl', cls: 'vx-pchart-c3', name: function() { return _('Network control'); }, desc: function() { return _('Brings links up, keeps the internet connection, applies firewall changes'); } },
	{ id: 'vpn', cls: 'vx-pchart-c4', name: function() { return _('VPN and remote access'); }, desc: function() { return _('Tunnels such as WireGuard and Tailscale'); } },
	{ id: 'web', cls: 'vx-pchart-c5', name: function() { return _('Web interface'); }, desc: function() { return _('LuCI pages and the calls they make'); } },
	{ id: 'vantage', cls: 'vx-pchart-c6', name: function() { return _('Vantage add-ons'); }, desc: function() { return _('These add-ons and the access point collector'); } },
	{ id: 'system', cls: 'vx-pchart-c7', name: function() { return _('Router system'); }, desc: function() { return _('Service manager, messaging, logs, time, SSH'); } },
	{ id: 'other', cls: 'vx-pchart-c8', name: function() { return _('Other services'); }, desc: function() { return _('Everything else installed on the router'); } },
	{ id: 'kernel', cls: 'vx-pchart-c9', name: function() { return _('Packet work'); }, desc: function() { return _('The kernel moving packets and handling interrupts'); } },
	{ id: 'short', cls: 'vx-pchart-c10', name: function() { return _('Short-lived programs'); }, desc: function() { return _('Programs that started and ended between readings'); } }
];

var perfCssPromise = null;
function loadPerfCss() {
	if (perfCssPromise) return perfCssPromise;
	perfCssPromise = fetch(L.resource('vantage/addons/perf.css') + '?v=' + L.env.resource_version)
		.then(function(r) { return r.ok ? r.text() : ''; })
		.then(function(text) {
			if (!text || !('adoptedStyleSheets' in document) || typeof CSSStyleSheet !== 'function') return;
			var sheet = new CSSStyleSheet();
			sheet.replaceSync(text);
			document.adoptedStyleSheets = document.adoptedStyleSheets.concat([ sheet ]);
		}).catch(function() {});
	return perfCssPromise;
}

function groupMeta(id, label, idx) {
	for (var i = 0; i < GROUPS.length; i++) {
		if (GROUPS[i].id === id)
			return { id: id, name: label || GROUPS[i].name(), desc: GROUPS[i].desc(), cls: GROUPS[i].cls, order: i };
	}
	var c = 'vx-pchart-c' + (((idx != null ? idx : GROUPS.length) % 10) + 1);
	return { id: id, name: label || id, desc: '', cls: c, order: 100 + (idx || 0) };
}

function monitoringState(servicesReply) {
	var svc = servicesReply && servicesReply.services && servicesReply.services.perf;
	if (!svc) return { known: false, enabled: true, running: true, off: false };
	return {
		known: true,
		enabled: svc.enabled !== false,
		running: svc.running !== false,
		off: svc.enabled === false || svc.running === false
	};
}

function groupAvgInRange(history, gid) {
	var buckets = (history && history.buckets) || [], sum = 0, n = 0;
	for (var i = 0; i < buckets.length; i++) {
		var b = buckets[i];
		if (!b || !b.groups || !b.groups[gid]) continue;
		sum += +b.groups[gid][0] || 0;
		n++;
	}
	return n ? Math.round(sum / n * 10) / 10 : 0;
}

function peakBucketPct(history) {
	var buckets = (history && history.buckets) || [], best = 0;
	for (var i = 0; i < buckets.length; i++) {
		var b = buckets[i];
		if (b && b.total && +b.total[1] > best) best = +b.total[1];
	}
	return Math.round(best * 10) / 10;
}

function sortGroups(groups, avgMap, key) {
	return (groups || []).slice().sort(function(a, b) {
		if (key === 'mem') return (b.mem - a.mem) || (b.cpu - a.cpu);
		return (b.cpu - a.cpu) || ((avgMap[b.id] || 0) - (avgMap[a.id] || 0)) || (b.mem - a.mem);
	});
}

function cpuChartModel(history, nowGroups) {
	var buckets = (history && history.buckets) || [];
	var step = (history && history.step) || 60;
	var nowSec = Math.floor(Date.now() / 1000);
	var endT = Math.floor(nowSec / step) * step;
	var t = [];
	for (var i = 0; i < buckets.length; i++) {
		var b = buckets[i];
		t.push((b && b.t != null ? b.t : (endT - (buckets.length - 1 - i) * step)) * 1000);
	}

	var catalog = [], seen = {};
	(nowGroups || []).forEach(function(g, idx) {
		seen[g.id] = true;
		catalog.push(groupMeta(g.id, g.label, idx));
	});
	GROUPS.forEach(function(g) {
		if (!seen[g.id]) {
			seen[g.id] = true;
			catalog.push(groupMeta(g.id, null));
		}
	});
	catalog.sort(function(a, b) { return a.order - b.order; });

	var peak = 0;
	buckets.forEach(function(b) {
		if (b && b.total && +b.total[0] > peak) peak = +b.total[0];
	});

	var series = catalog.map(function(meta) {
		var vals = buckets.map(function(b) {
			if (!b) return null;
			var g = b.groups && b.groups[meta.id];
			return g ? +g[0] : 0;
		});
		return { id: meta.id, label: meta.name, cls: meta.cls, values: vals };
	});

	return { t: t, series: series, max: perfchart.nicePctMax(peak), gaps: (history && history.gaps) || [] };
}

function memChartModel(history, memTotal) {
	var buckets = (history && history.buckets) || [];
	var step = (history && history.step) || 60;
	var nowSec = Math.floor(Date.now() / 1000);
	var endT = Math.floor(nowSec / step) * step;
	var t = [], vals = [], maxV = memTotal || 0;
	for (var i = 0; i < buckets.length; i++) {
		var b = buckets[i];
		t.push((b && b.t != null ? b.t : (endT - (buckets.length - 1 - i) * step)) * 1000);
		vals.push(b ? b.mem_used : null);
		if (b && b.mem_used > maxV) maxV = b.mem_used;
	}
	return { t: t, values: vals, max: maxV || 1, refLine: memTotal || null, gaps: (history && history.gaps) || [] };
}

function memBreakdownModel(now) {
	if (!now || !now.mem || !(now.mem.total > 0)) return [];
	var m = now.mem, total = m.total;
	var services = 0;
	(now.groups || []).forEach(function(g) { services += g.mem || 0; });
	var shmem = m.shmem || 0;
	var kernel = m.kernel || 0;
	var reclaimable = Math.max(0, (m.cache || 0) - shmem) + (m.buffers || 0);
	var free = m.free || 0;
	var sum = services + shmem + kernel + reclaimable + free;
	var denom = sum > 0 ? sum : total;

	return [
		{ id: 'services', cls: 'vx-mem-services', label: _('Services'), bytes: services, pct: Math.round(services / denom * 1000) / 10, desc: _('Memory held by running services and programs') },
		{ id: 'shmem', cls: 'vx-mem-shmem', label: _('Files in RAM'), bytes: shmem, pct: Math.round(shmem / denom * 1000) / 10, desc: _('Temporary files in /tmp and shared memory') },
		{ id: 'kernel', cls: 'vx-mem-kernel', label: _('Kernel'), bytes: kernel, pct: Math.round(kernel / denom * 1000) / 10, desc: _('Kernel slab, stacks, page tables and driver allocations') },
		{ id: 'cache', cls: 'vx-mem-cache', label: _('Reclaimable cache'), bytes: reclaimable, pct: Math.round(reclaimable / denom * 1000) / 10, desc: _('Page cache and buffers the kernel can give back') },
		{ id: 'free', cls: 'vx-mem-free', label: _('Free'), bytes: free, pct: Math.round(free / denom * 1000) / 10, desc: _('Unused memory') }
	];
}

function crashKind(kind) {
	return {
		panic: _('Kernel panic'),
		oops: _('Kernel oops'),
		bug: _('Kernel bug'),
		watchdog: _('Watchdog')
	}[kind] || _('Kernel panic');
}

function crashText(c) {
	if (!c) return '';
	var where = c.fn ? c.fn + (c.module ? ' [' + c.module + ']' : '') : '';
	return where ? _('%s in %s').format(crashKind(c.kind), where) : crashKind(c.kind);
}

function crashMatch(boot, crashReply) {
	if (!boot || !crashReply || !Array.isArray(crashReply.crashes)) return null;
	var win = Math.max(boot.gap_s || 0, 3600) + 60;
	for (var i = 0; i < crashReply.crashes.length; i++) {
		var c = crashReply.crashes[i];
		if (!c || c.at == null) continue;
		if (c.at >= boot.at - win && c.at <= boot.at + 60) return c;
	}
	return null;
}

function syncBanner(sync) {
	if (!sync || typeof sync !== 'object') return null;
	var b = sync.blobs && (sync.blobs['perf-24h'] || sync.blobs['perf-boots']);
	if (sync.enabled && b && b.pending && sync.error)
		return { kind: 'warn', text: _('History from before the restart is not loaded yet (storage server not reachable).') };
	if (sync.enabled && sync.error && sync.last_ok != null)
		return { kind: 'err', text: _('Not saved off-router since %s.').format(kit.when(sync.last_ok)) };
	if (!sync.enabled)
		return { kind: 'info', text: _('Off-router storage is off: history is lost at restart.') };
	return null;
}

function fmtMb(bytes) {
	if (bytes == null || !isFinite(+bytes)) return kit.DASH;
	return _('%d MB').format(Math.round(+bytes / (1024 * 1024)));
}

function fmtBootTime(unix) {
	if (unix == null || !isFinite(+unix)) return kit.DASH;
	var d = new Date(unix * 1000);
	var p = function(n) { return (n < 10 ? '0' : '') + n; };
	return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
}

return view.extend({
	load: function() {
		return Promise.all([
			kit.css(),
			loadPerfCss(),
			acl.load(),
			L.resolveDefault(callServices(), null),
			L.resolveDefault(callSyncStatus(), null)
		]).then(function(r) {
			var services = r[3], sync = r[4];
			var mon = monitoringState(services);
			if (mon.off)
				return { mon: mon, sync: sync, status: null, now: null, history: null, boots: null, crash: null };
			var wantCrash = acl.can('luci.vantage', 'crash');
			return Promise.all([
				L.resolveDefault(callStatus(), null),
				L.resolveDefault(callNow(), null),
				L.resolveDefault(callHistory('1h'), null),
				L.resolveDefault(callBoots(), null),
				wantCrash ? L.resolveDefault(callCrash(), null) : Promise.resolve(null)
			]).then(function(d) {
				return { mon: mon, sync: sync, status: d[0], now: d[1], history: d[2], boots: d[3], crash: d[4] };
			});
		});
	},

	render: function(data) {
		var self = this;
		var state = {
			range: '1h',
			sortBy: 'cpu',
			expanded: null,
			progs: {},
			mon: data.mon,
			sync: data.sync,
			status: data.status,
			now: data.now,
			history: data.history,
			boots: data.boots,
			crash: data.crash,
			charts: null
		};

		var canSwitch = acl.can('luci.vantage.addons', 'service');
		var root = E('div', { 'class': 'vx-app vx-perf' }, [ nav.head('perf') ]);
		kit.applyPrivate(root);

		var syncSlot = E('div');
		var warnSlot = E('div');
		var monSlot = E('div');
		var headSlot = E('div');
		var chartsSlot = E('div');
		var svcSlot = E('div');
		var memSlot = E('div');
		var peakSlot = E('div');
		var bootSlot = E('div');

		function customLabels() {
			var map = {};
			((state.now && state.now.groups) || []).forEach(function(g) {
				if (g.label) map[g.id] = g.label;
			});
			return map;
		}

		function groupLabel(id) {
			return groupMeta(id, customLabels()[id]).name;
		}

		function switchMonitoring(on) {
			while (monSlot.firstChild) monSlot.removeChild(monSlot.firstChild);
			var failed = function() {
				monSlot.appendChild(kit.banner('err', _('The router could not switch monitoring.')));
			};
			return callServiceSet('perf', !!on).then(function(res) {
				if (!res || res.error) return failed();
				return self.load().then(function(next) {
					state.mon = next.mon;
					state.sync = next.sync;
					state.status = next.status;
					state.now = next.now;
					state.history = next.history;
					state.boots = next.boots;
					state.crash = next.crash;
					drawAll();
				});
			}, failed);
		}

		function loadRange(range) {
			state.range = range;
			return L.resolveDefault(callHistory(range), null).then(function(h) {
				/* another range was chosen meanwhile: its own answer draws */
				if (state.range !== range) return;
				/* no answer: not the other range under this one's name */
				state.history = h && !h.error ? h : null;
				drawHeader();
				drawCharts();
				drawServices();
				drawPeaks();
			});
		}

		function toggleGroup(gid) {
			if (state.expanded === gid) {
				state.expanded = null;
				drawServices();
				return;
			}
			state.expanded = gid;
			drawServices();
			if (gid === 'short') return;
			L.resolveDefault(callPrograms(gid), null).then(function(res) {
				if (res && !res.error) state.progs[gid] = res;
				if (state.expanded === gid) drawServices();
			});
		}

		function drawSync() {
			while (syncSlot.firstChild) syncSlot.removeChild(syncSlot.firstChild);
			var sb = syncBanner(state.sync);
			if (sb) syncSlot.appendChild(kit.banner(sb.kind, sb.text));
		}

		function drawWarn() {
			while (warnSlot.firstChild) warnSlot.removeChild(warnSlot.firstChild);
			var w = state.now && state.now.warn;
			if (!w || w.kind !== 'low_mem') return;
			var btn = E('button', {
				'type': 'button', 'class': 'vx-perf-warn-act',
				'click': function() {
					state.sortBy = 'mem';
					drawServices();
				}
			}, [ _('Show by memory') ]);
			warnSlot.appendChild(E('div', { 'class': 'vx-banner vx-banner-warn', 'role': 'status' }, [
				_('Memory is nearly full: %s available. %s holds the most (%s).').format(
					fmtMb(w.avail), groupLabel(w.group), fmtMb(w.group_mem)),
				btn
			]));
		}

		/* drawn again at every poll: what was opened stays open */
		var opened = {};
		function expander(id) {
			return {
				'class': 'vx-perf-exp', 'open': opened[id] ? '' : null,
				'toggle': function(ev) { opened[id] = !!ev.target.open; }
			};
		}

		function drawHeader() { kit.redraw(headSlot, paintHeader); }

		function paintHeader() {
			while (headSlot.firstChild) headSlot.removeChild(headSlot.firstChild);
			if (state.mon && state.mon.off) {
				var msgText = state.mon.enabled ? _('Monitoring is off (service is not running).') : _('Monitoring is off.');
				var children = [ E('p', {}, [ msgText ]) ];
				if (canSwitch) {
					children.push(E('div', { 'class': 'vx-actions' }, [
						E('button', {
							'type': 'button', 'class': 'btn cbi-button cbi-button-apply',
							'click': function() { switchMonitoring(true); }
						}, [ _('Turn monitoring on') ])
					]));
				}
				headSlot.appendChild(kit.card(_('Performance'), children));
				return;
			}

			var n = state.now, st = state.status;
			var btn1h = E('button', {
				'type': 'button', 'aria-pressed': state.range === '1h' ? 'true' : 'false',
				'click': function() { if (state.range !== '1h') loadRange('1h'); }
			}, [ _('Last hour') ]);
			var btn24h = E('button', {
				'type': 'button', 'aria-pressed': state.range === '24h' ? 'true' : 'false',
				'click': function() { if (state.range !== '24h') loadRange('24h'); }
			}, [ _('Last 24 hours') ]);
			var rangeBar = E('div', { 'class': 'vx-seg', 'role': 'group', 'aria-label': _('Time range') }, [ btn1h, btn24h ]);

			var monCtrl;
			if (canSwitch) {
				monCtrl = E('button', {
					'type': 'button', 'class': 'btn cbi-button',
					'click': function() { switchMonitoring(false); }
				}, [ _('Turn monitoring off') ]);
			}
			else {
				monCtrl = E('span', { 'class': 'vx-head-sub' }, [ _('Monitoring is on') ]);
			}

			var topRow = E('div', { 'class': 'vx-card-head' }, [
				E('h3', { 'class': 'vx-card-title' }, [ _('Overview') ]),
				rangeBar,
				E('div', { 'class': 'vx-perf-head-end' }, [ monCtrl ])
			]);
			if (!n || n.error) {
				headSlot.appendChild(kit.card(null, [ topRow, kit.empty(_('Waiting for the first reading.')) ]));
				return;
			}

			var cores = (n.cores && n.cores.length) || (st && st.cores) || 0;
			var load = n.load || [ 0, 0, 0 ];
			var peak = peakBucketPct(state.history);
			var cpuSub = _('%d cores · load %.2f / %.2f / %.2f · peak minute %s').format(
				cores, load[0], load[1], load[2], _('%s %%').format(peak));

			var coreBoxes = (n.cores || []).map(function(val, idx) {
				var histVals = ((state.history && state.history.buckets) || []).map(function(b) {
					return b && b.cores && b.cores[idx] != null ? b.cores[idx] : null;
				});
				var lastAvg = 0, cnt = 0;
				histVals.forEach(function(v) { if (v != null) { lastAvg += v; cnt++; } });
				return E('div', { 'class': 'vx-perf-core' }, [
					E('div', {}, [ _('Core %d').format(idx), ': ', E('strong', {}, [ _('%s %%').format(val) ]) ]),
					cnt ? E('div', { 'class': 'vx-perf-sub' }, [ _('Range avg %s %%').format(Math.round(lastAvg / cnt * 10) / 10) ]) : ''
				]);
			});
			var coreExp = E('details', expander('cores'), [
				E('summary', { 'data-key': 'exp-cores' }, [ _('Per core') ]),
				E('div', { 'class': 'vx-perf-cores' }, coreBoxes)
			]);

			var m = n.mem || {};
			var memBig = _('%s of %s').format(fmtMb(m.used), fmtMb(m.total));
			var memSub = _('%s available').format(fmtMb(m.avail));
			var kvs = [].concat(
				kit.kv(_('Free'), fmtMb(m.free)),
				kit.kv(_('Available'), fmtMb(m.avail)),
				kit.kv(_('Page cache'), fmtMb(m.cache)),
				kit.kv(_('Buffers'), fmtMb(m.buffers)),
				kit.kv(_('Files in RAM'), fmtMb(m.shmem)),
				kit.kv(_('Kernel slab'), fmtMb(m.slab))
			);
			if (m.swap_total > 0)
				kvs = kvs.concat(kit.kv(_('Swap'), _('%s of %s').format(fmtMb(m.swap_total - (m.swap_free || 0)), fmtMb(m.swap_total))));
			var memExp = E('details', expander('mem'), [
				E('summary', { 'data-key': 'exp-mem' }, [ _('More memory figures') ]),
				E('dl', { 'class': 'vx-kvs' }, kvs)
			]);

			var cols = [
				E('div', {}, [
					E('div', { 'class': 'vx-head-sub' }, [ _('Processor') ]),
					E('div', { 'class': 'vx-perf-big' }, [ _('%s %%').format(n.cpu) ]),
					E('div', { 'class': 'vx-perf-sub' }, [ cpuSub ]),
					coreExp
				]),
				E('div', {}, [
					E('div', { 'class': 'vx-head-sub' }, [ _('Memory used') ]),
					E('div', { 'class': 'vx-perf-big' }, [ memBig ]),
					E('div', { 'class': 'vx-perf-sub' }, [ memSub ]),
					memExp
				])
			];
			if (n.temp != null) {
				cols.push(E('div', {}, [
					E('div', { 'class': 'vx-head-sub' }, [ _('Temperature') ]),
					E('div', { 'class': 'vx-perf-big' }, [ _('%.1f °C').format(n.temp) ])
				]));
			}

			var footer = st && st.every_ms ? E('div', { 'class': 'vx-perf-sub' }, [
				_('Sampling every %d s').format(Math.round(st.every_ms / 1000))
			]) : '';

			headSlot.appendChild(kit.card(null, [
				topRow,
				E('div', { 'class': 'vx-perf-stats' }, cols),
				footer
			]));
		}

		function drawCharts() {
			while (chartsSlot.firstChild) chartsSlot.removeChild(chartsSlot.firstChild);
			if (state.mon && state.mon.off) return;
			var h = state.history;
			if (!h || !h.buckets || !h.buckets.length) {
				chartsSlot.appendChild(kit.card(_('History'), [ kit.empty(_('No history yet.')) ]));
				state.charts = null;
				return;
			}

			var cm = cpuChartModel(h, state.now && state.now.groups);
			var memTotal = (state.now && state.now.mem && state.now.mem.total) || (state.status && state.status.mem_total) || 0;
			var mm = memChartModel(h, memTotal);
			var xFmt = function(ms) { return kit.when(Math.round(ms / 1000)); };
			var gapFmt = function(g) {
				if (!g) return _('No reading');
				var f = xFmt(g.from), t = xFmt(g.to);
				return g.boot ? _('No readings %s to %s (router restarted)').format(f, t) : _('No readings %s to %s').format(f, t);
			};

			var pair = perfchart.pair({
				kind: 'stack',
				t: cm.t,
				series: cm.series,
				gaps: cm.gaps,
				min: 0,
				max: cm.max,
				pct: true,
				height: 160,
				xFmt: xFmt,
				yFmt: function(v) { return _('%s %%').format(Math.round(v * 10) / 10); },
				gapFmt: gapFmt,
				label: _('Processor use by service group')
			}, {
				kind: 'line',
				t: mm.t,
				series: [ { label: _('Memory used'), cls: 'vx-pchart-c1', values: mm.values } ],
				gaps: mm.gaps,
				min: 0,
				max: mm.max,
				refLine: mm.refLine,
				height: 160,
				xFmt: xFmt,
				yFmt: fmtMb,
				gapFmt: gapFmt,
				label: _('Memory used over time')
			});
			state.charts = pair;

			var legend = E('div', { 'class': 'vx-perf-legend' }, cm.series.map(function(s) {
				return E('span', { 'class': 'vx-perf-leg-item' }, [
					E('span', { 'class': 'vx-dot ' + s.cls, 'aria-hidden': 'true' }),
					E('span', {}, [ s.label ])
				]);
			}));
			var memLegendKids = [
				E('span', { 'class': 'vx-perf-leg-item' }, [
					E('span', { 'class': 'vx-dot vx-pchart-c1', 'aria-hidden': 'true' }),
					E('span', {}, [ _('Memory used') ])
				])
			];
			if (memTotal > 0) {
				memLegendKids.push(E('span', { 'class': 'vx-perf-leg-item vx-muted' }, [
					E('span', { 'class': 'vx-perf-leg-dash', 'aria-hidden': 'true' }),
					E('span', {}, [ fmtMb(memTotal) ])
				]));
			}

			chartsSlot.appendChild(E('div', { 'class': 'vx-grid' }, [
				kit.card(_('Processor use by group'), [ pair.first, legend ]),
				kit.card(_('Memory used'), [ pair.second, E('div', { 'class': 'vx-perf-legend' }, memLegendKids) ])
			]));
		}

		function drawServices() { kit.redraw(svcSlot, paintServices); }

		function paintServices() {
			while (svcSlot.firstChild) svcSlot.removeChild(svcSlot.firstChild);
			if (state.mon && state.mon.off) return;
			var n = state.now;
			if (!n || !n.groups) return;

			var avgMap = {};
			n.groups.forEach(function(g) { avgMap[g.id] = groupAvgInRange(state.history, g.id); });
			var rows = sortGroups(n.groups, avgMap, state.sortBy);
			var totalMem = (n.mem && n.mem.total) || 1;

			var sortBar = E('div', { 'class': 'vx-seg', 'role': 'group', 'aria-label': _('Sort services by') }, [
				E('button', {
					'type': 'button', 'aria-pressed': state.sortBy === 'cpu' ? 'true' : 'false',
					'click': function() { state.sortBy = 'cpu'; drawServices(); }
				}, [ _('Processor') ]),
				E('button', {
					'type': 'button', 'aria-pressed': state.sortBy === 'mem' ? 'true' : 'false',
					'click': function() { state.sortBy = 'mem'; drawServices(); }
				}, [ _('Memory') ])
			]);

			var bodyRows = [];
			rows.forEach(function(g) {
				var meta = groupMeta(g.id, g.label);
				var isOpen = state.expanded === g.id;
				var cpuPct = Math.min(100, Math.max(0, g.cpu || 0));
				var memPct = Math.min(100, Math.max(0, Math.round((g.mem || 0) / totalMem * 1000) / 10));

				var tr = E('tr', {
					'class': 'vx-perf-svc-row', 'aria-expanded': isOpen ? 'true' : 'false',
					'tabindex': '0', 'data-key': 'svc-' + g.id,
					'click': function() { toggleGroup(g.id); },
					'keydown': function(ev) {
						if (ev.target !== ev.currentTarget || (ev.key !== 'Enter' && ev.key !== ' ')) return;
						ev.preventDefault();
						toggleGroup(g.id);
					}
				}, [
					E('td', {}, [
						E('span', { 'class': 'vx-dot ' + meta.cls, 'aria-hidden': 'true' }),
						' ',
						E('strong', {}, [ meta.name ]),
						meta.desc ? E('span', { 'class': 'vx-perf-svc-desc' }, [ meta.desc ]) : ''
					]),
					E('td', { 'class': 'vx-num' }, [
						E('span', { 'class': 'vx-perf-metric' }, [
							E('span', { 'class': 'vx-perf-bar-bg ' + meta.cls, 'aria-hidden': 'true' }, [
								E('span', { 'class': 'vx-perf-bar-fill', 'style': 'width:' + Math.round(cpuPct) + '%' })
							]),
							E('span', {}, [ _('%s %%').format(g.cpu) ])
						])
					]),
					E('td', { 'class': 'vx-num' }, [ _('%s %%').format(avgMap[g.id] || 0) ]),
					E('td', { 'class': 'vx-num' }, [
						E('span', { 'class': 'vx-perf-metric' }, [
							E('span', { 'class': 'vx-perf-bar-bg ' + meta.cls, 'aria-hidden': 'true' }, [
								E('span', { 'class': 'vx-perf-bar-fill', 'style': 'width:' + Math.round(memPct) + '%' })
							]),
							E('span', {}, [ fmtMb(g.mem) ])
						])
					])
				]);
				bodyRows.push(tr);

				if (isOpen) {
					var detailNode;
					if (g.id === 'short') {
						detailNode = kit.empty(_('Short-lived programs exited between readings.'));
					}
					else if (!state.progs[g.id]) {
						detailNode = kit.empty(_('Loading programs...'));
					}
					else {
						var pr = state.progs[g.id], plist = pr.programs || [];
						if (!plist.length) {
							detailNode = kit.empty(_('No active programs in this group.'));
						}
						else {
							var pRows = plist.map(function(p) {
								return E('tr', {}, [
									E('td', { 'class': 'vx-mono' }, [ p.name ]),
									E('td', { 'class': 'vx-num' }, [ String(p.procs) ]),
									E('td', { 'class': 'vx-num' }, [ _('%s %%').format(p.cpu) ]),
									E('td', { 'class': 'vx-num' }, [ fmtMb(p.mem) ])
								]);
							});
							var extra = (pr.total > plist.length) ? E('div', { 'class': 'vx-perf-sub' }, [ _('+%d more').format(pr.total - plist.length) ]) : '';
							detailNode = E('div', {}, [
								E('table', { 'class': 'vx-perf-progs' }, [
									E('thead', {}, [ E('tr', {}, [
										E('th', {}, [ _('Program') ]),
										E('th', { 'class': 'vx-num' }, [ _('Processes') ]),
										E('th', { 'class': 'vx-num' }, [ _('Processor') ]),
										E('th', { 'class': 'vx-num' }, [ _('Memory') ])
									]) ]),
									E('tbody', {}, pRows)
								]),
								extra
							]);
						}
					}
					bodyRows.push(E('tr', { 'class': 'vx-perf-subrow' }, [
						E('td', { 'colspan': '4' }, [ detailNode ])
					]));
				}
			});

			svcSlot.appendChild(kit.card(null, [
				E('div', { 'class': 'vx-card-head' }, [
					E('h3', { 'class': 'vx-card-title' }, [ _('Services') ]),
					E('span', { 'class': 'vx-hint vx-perf-head-hint' }, [ _('Click a service group to see its programs.') ]),
					sortBar
				]),
				E('div', { 'class': 'vx-table-wrap' }, [
					E('table', { 'class': 'vx-table' }, [
						E('thead', {}, [ E('tr', {}, [
							E('th', {}, [ _('Service group') ]),
							E('th', { 'class': 'vx-num' }, [ _('Now') ]),
							E('th', { 'class': 'vx-num' }, [ _('Range avg') ]),
							E('th', { 'class': 'vx-num' }, [ _('Memory') ])
						]) ]),
						E('tbody', {}, bodyRows)
					])
				])
			]));
		}

		function drawMemory() {
			while (memSlot.firstChild) memSlot.removeChild(memSlot.firstChild);
			if (state.mon && state.mon.off) return;
			var segs = memBreakdownModel(state.now);
			if (!segs.length) return;

			var bar = E('div', { 'class': 'vx-perf-membar', 'role': 'img', 'aria-label': _('Memory breakdown') }, segs.map(function(s) {
				return E('div', {
					'class': 'vx-perf-memseg ' + s.cls,
					'style': 'width:' + Math.max(0, s.pct) + '%',
					'title': s.label + ': ' + fmtMb(s.bytes)
				});
			}));

			var kvs = [];
			segs.forEach(function(s) {
				var lbl = E('span', { 'class': 'vx-perf-mem-lbl' }, [
					E('span', { 'class': 'vx-dot ' + s.cls, 'aria-hidden': 'true' }),
					E('span', {}, [ s.label ])
				]);
				kvs = kvs.concat(kit.kv(lbl, E('span', {}, [
					E('strong', {}, [ fmtMb(s.bytes) ]),
					' · ',
					E('span', { 'class': 'vx-muted' }, [ s.desc ])
				])));
			});

			memSlot.appendChild(kit.card(_('Memory breakdown'), [ bar, E('dl', { 'class': 'vx-kvs' }, kvs) ]));
		}

		function drawPeaks() {
			while (peakSlot.firstChild) peakSlot.removeChild(peakSlot.firstChild);
			if (state.mon && state.mon.off) return;
			var list = (state.history && state.history.busiest) || [];
			if (!list.length) {
				peakSlot.appendChild(kit.card(_('Peak moments'), [ kit.empty(_('No peak moments recorded in this range.')) ]));
				return;
			}
			var items = list.map(function(m) {
				var txt = _('%s · %s · %s %% of the processor').format(kit.when(m.t), groupLabel(m.group), m.cpu);
				return E('li', {}, [
					E('button', {
						'type': 'button', 'class': 'vx-perf-peak-btn',
						'click': function() { if (state.charts) state.charts.focusTime(m.t); }
					}, [ txt ])
				]);
			});
			peakSlot.appendChild(kit.card(_('Peak moments'), [ E('ul', { 'class': 'vx-perf-list' }, items) ]));
		}

		function drawBoots() {
			while (bootSlot.firstChild) bootSlot.removeChild(bootSlot.firstChild);
			if (state.mon && state.mon.off) return;
			var kids = [];
			if (state.status && state.status.pstore === false)
				kids.push(kit.banner('info', _('Crash causes are not kept on this router (no pstore).')));

			var boots = (state.boots && state.boots.boots) || [];
			if (!boots.length) {
				kids.push(kit.empty(_('No restarts recorded yet.')));
			}
			else {
				var items = boots.map(function(b) {
					var c = crashMatch(b, state.crash);
					var cause = c ? _('Crash: %s').format(crashText(c)) :
						b.kind === 'clean' ? _('Clean restart') :
						b.kind === 'unclean' ? _('Power cut or hard reset') :
						_('Restart');
					var gap = b.gap_s > 0 ? _('off for %s').format(kit.duration(b.gap_s)) : _('downtime unknown');
					return E('li', {}, [
						E('strong', {}, [ fmtBootTime(b.at) ]),
						' · ', gap, ' · ', cause
					]);
				});
				kids.push(E('ul', { 'class': 'vx-perf-list' }, items));
			}
			bootSlot.appendChild(kit.card(_('Restarts'), kids));
		}

		function drawAll() {
			drawSync();
			drawWarn();
			drawHeader();
			drawCharts();
			drawServices();
			drawMemory();
			drawPeaks();
			drawBoots();
		}

		drawAll();

		var ticks = 0;
		poll.add(function() {
			ticks++;
			if (state.mon && state.mon.off) {
				return L.resolveDefault(callServices(), null).then(function(sv) {
					if (!sv) return;
					var next = monitoringState(sv);
					if (!next.off) {
						state.mon = next;
						return self.load().then(function(d) {
							state.sync = d.sync; state.status = d.status; state.now = d.now;
							state.history = d.history; state.boots = d.boots; state.crash = d.crash;
							drawAll();
						});
					}
				});
			}

			var jobs = [
				L.resolveDefault(callNow(), null),
				L.resolveDefault(callSyncStatus(), null)
			];
			var wantHist = (ticks % 6 === 0);
			/* what was asked for: range and open group may change before
			   the answers come */
			var range = state.range;
			var gid = state.expanded !== 'short' ? state.expanded : null;
			jobs.push(wantHist ? L.resolveDefault(callHistory(range), null) : null);
			jobs.push(gid ? L.resolveDefault(callPrograms(gid), null) : null);

			return Promise.all(jobs).then(function(r) {
				if (r[0] && !r[0].error) state.now = r[0];
				if (r[1]) state.sync = r[1];
				if (r[2] && !r[2].error && state.range === range) state.history = r[2];
				if (r[3] && !r[3].error) state.progs[gid] = r[3];
				drawSync();
				drawWarn();
				drawHeader();
				if (wantHist) {
					drawCharts();
					drawPeaks();
				}
				drawServices();
				drawMemory();
			});
		}, kit.pollSeconds(10));

		[
			E('h2', {}, [ _('Performance') ]),
			syncSlot,
			warnSlot,
			monSlot,
			headSlot,
			chartsSlot,
			svcSlot,
			memSlot,
			E('div', { 'class': 'vx-grid' }, [ peakSlot, bootSlot ])
		].forEach(function(n) { root.appendChild(n); });

		return root;
	},

	/* pure helpers exposed for unit tests */
	groupMeta: groupMeta,
	monitoringState: monitoringState,
	groupAvgInRange: groupAvgInRange,
	sortGroups: sortGroups,
	cpuChartModel: cpuChartModel,
	memChartModel: memChartModel,
	memBreakdownModel: memBreakdownModel,
	crashKind: crashKind,
	crashText: crashText,
	crashMatch: crashMatch,
	syncBanner: syncBanner,

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
