'use strict';
/* the shared browser modules: kit, acl, chart, table */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs'), path = require('path');
const { load, DOM, flush } = require('./luci-stub');

const kit = load('vantage.addons.kit');
const acl = load('vantage.addons.acl');
const chart = load('vantage.addons.chart');
const table = load('vantage.addons.table');

test('kit: a time of another day carries its date', () => {
	const now = new Date(2027, 0, 2, 12, 0).getTime();
	const at = (d, h) => new Date(2027, 0, d, h, 5).getTime() / 1000;
	assert.equal(kit.when(at(2, 9), now), kit.clock(at(2, 9)));
	assert.match(kit.when(at(1, 9), now), /\b1\b/);
	assert.notEqual(kit.when(at(1, 9), now), kit.clock(at(1, 9)));
	assert.equal(kit.when(null), kit.clock(null));
});

test('kit: hash parameters, MACs, links', () => {
	assert.deepStrictEqual(kit.hashParams('#mac=00%3A00%3A5e%3A00%3A53%3A01&x=1'), { mac: '00:00:5e:00:53:01', x: '1' });
	assert.deepStrictEqual(kit.hashParams('#bad=%E0%A4%A'), {});
	assert.strictEqual(kit.normMac('00:00:5E:00:53:01'), '00:00:5e:00:53:01');
	assert.strictEqual(kit.normMac('00:00:5e:00:53'), null);
	assert.strictEqual(kit.deviceUrl('00:00:5e:00:53:01'), '/cgi-bin/luci/admin/status/vantage_device#mac=00%3A00%3A5e%3A00%3A53%3A01');
	assert.strictEqual(kit.drawerUrl('00:00:5e:00:53:01'), '/cgi-bin/luci/admin/dashboard#client=00%3A00%3A5e%3A00%3A53%3A01');
});

test('kit: names, tags and covered values', () => {
	const lb = { tags: { alias: 'Alias', private: 'Private address' }, names: { private: 'Private address %s', router: 'This router' } };
	assert.strictEqual(kit.displayName({ mac: '02:00:5e:00:53:0a', name: 'Private address 53:0a', src: 'private' }, lb.names), 'Private address 53:0a');
	assert.strictEqual(kit.displayName({ mac: 'router', src: 'router' }, lb.names), 'This router');
	assert.strictEqual(kit.displayName(null), '—');
	const link = kit.deviceLink({ mac: '00:00:5e:00:53:01', name: 'TV <b>', src: 'alias' }, lb);
	const a = link.querySelector('a');
	assert.strictEqual(a.getAttribute('href'), '/cgi-bin/luci/admin/status/vantage_device#mac=00%3A00%3A5e%3A00%3A53%3A01');
	assert.strictEqual(a.textContent, 'TV <b>', 'names stay text');
	assert.ok(a.querySelector('.vx-sens'), 'the name is covered for screenshots');
	assert.strictEqual(link.querySelector('.vx-tag').textContent, 'Alias');
	assert.strictEqual(kit.deviceLink({ mac: 'nope', name: 'x' }, lb).querySelector('a'), null, 'no link without a MAC');
	assert.strictEqual(kit.srcTag('dhcp', lb.tags), '', 'no tag without a label');
});

test('kit: screenshot mode and Low-power router follow the dashboard', () => {
	const el = E('div', { 'class': 'vx-app' });
	kit.applyPrivate(el);
	assert.ok(!el.classList.contains('vx-private'));
	window.localStorage.setItem('vantage.private.v1', '1');
	kit.applyPrivate(el);
	assert.ok(el.classList.contains('vx-private'));
	window.localStorage.removeItem('vantage.private.v1');
	assert.strictEqual(kit.pollSeconds(3), 3);
	DOM.html.setAttribute('data-vt-power', 'low');
	assert.strictEqual(kit.pollSeconds(3), 30);
	assert.strictEqual(kit.pollSeconds(60), 60);
	DOM.html.removeAttribute('data-vt-power');
	assert.deepStrictEqual(kit.table([]), {});
	assert.deepStrictEqual(kit.table(0), {});
	assert.strictEqual(kit.table('x'), null);
});

test('acl: one session read, methods and wildcards', async () => {
	const rpc = require('./luci-stub').rpc;
	rpc.answers['session access'] = { ubus: { 'luci.vantage.flows': [ 'status', 'device' ], 'luci.vantage.wifi': [ '*' ] } };
	await acl.load();
	await acl.load();
	assert.strictEqual(rpc.calls.filter(c => c.object === 'session').length, 1, 'read once');
	assert.ok(acl.can('luci.vantage.flows', 'device'));
	assert.ok(!acl.can('luci.vantage.flows', 'set_dns'));
	assert.ok(acl.can('luci.vantage.wifi', 'scan'));
	assert.ok(acl.any('luci.vantage.flows'));
	assert.ok(!acl.any('luci.vantage.geo'));
	acl.use({ ubus: { '*': [ '*' ] } });
	assert.ok(acl.can('anything', 'at_all'), 'root holds all');
	acl.use(null);
	assert.ok(!acl.can('luci.vantage.flows', 'status'));
});

test('chart: geometry, stacking and gaps', () => {
	const m = chart.model({ kind: 'line', t: [ 0, 10, 20, 30 ], series: [ { values: [ 0, 5, null, 10 ] } ] }, 300, 100);
	assert.strictEqual(m.hi, 10);
	assert.deepStrictEqual(m.gaps, [ [ 100, 300 ] ], 'a null is a shaded gap to the next sample');
	assert.strictEqual(m.paths[0].d, 'M0 100 L100 50 M300 0', 'the line breaks at the gap');
	const s = chart.model({ kind: 'stack', t: [ 0, 10 ], series: [ { values: [ 1, 2 ] }, { values: [ 3, 3 ] } ] }, 100, 100);
	assert.strictEqual(s.hi, 5, 'top is the largest sum, rounded');
	assert.ok(/Z$/.test(s.paths[1].d), 'areas close');
	const g = chart.model({ kind: 'line', t: [ 0, 10, 100 ], gapMs: 30, series: [ { values: [ 1, 1, 1 ] } ] }, 100, 10);
	assert.deepStrictEqual(g.gaps, [ [ 10, 100 ] ], 'a long hole in time is a gap');
	assert.strictEqual(chart.niceMax(730), 1000);
	assert.strictEqual(chart.niceMax(0), 1);
	assert.strictEqual(chart.nearest([ 0, 10, 20 ], 0.6), 1);
	const el = chart.render({ kind: 'area', t: [ 0, 1 ], series: [ { values: [ 1, 2 ], label: 'Up' } ], yFmt: v => v + ' x', label: 'Traffic' });
	assert.strictEqual(el.querySelector('svg').getAttribute('aria-label'), 'Traffic');
	el.querySelector('svg').dispatch('mousemove', { clientX: 590 });
	assert.ok(/Up: 2 x/.test(el.querySelector('.vx-chart-tip').textContent), 'crosshair text');
});

test('table: search, sort, stable order, windows', () => {
	const cols = [ { key: 'name', label: 'Name' }, { key: 'rate', label: 'Rate', num: true } ];
	const rows = [ { name: 'b', rate: 2 }, { name: 'a', rate: null }, { name: 'c', rate: 2 }, { name: 'B2', rate: 9 } ];
	const by = (st) => table.view(rows, cols, st, r => r.name).map(r => r.name);
	assert.deepStrictEqual(by({ key: 'name' }), [ 'a', 'b', 'B2', 'c' ]);
	assert.deepStrictEqual(by({ key: 'rate', desc: true }), [ 'B2', 'b', 'c', 'a' ], 'equal keep order, null last');
	assert.deepStrictEqual(by({ key: 'rate', desc: false }), [ 'b', 'c', 'B2', 'a' ], 'null last ascending too');
	assert.deepStrictEqual(by({ q: 'B' }), [ 'b', 'B2' ]);
	assert.deepStrictEqual(table.windowOf(100, 0, 600, 36), { from: 0, to: 100 });
	const w = table.windowOf(10000, 36000, 720, 36);
	assert.ok(w.from === 980 && w.to === 1040, JSON.stringify(w));
	const t = table.create({ columns: cols, search: r => r.name, placeholder: 'Search', empty: 'None', sort: { key: 'name' } });
	t.update(rows);
	assert.strictEqual(t.el.querySelectorAll('tr').length, 5);
	t.el.querySelector('th').querySelector('button').click();
	assert.strictEqual(t.state.desc, true, 'second click on the sorted column reverses');
	const big = [];
	for (let i = 0; i < 1000; i++) big.push({ name: 'n' + i, rate: i });
	t.update(big);
	assert.ok(t.el.querySelectorAll('tr').length < 120, 'only a window is drawn');
	t.update([]);
	assert.strictEqual(t.el.querySelector('td').textContent, 'None');
});

test('the daemons keep a stop that comes while they start', () => {
	const dirs = fs.readdirSync(path.join(__dirname, '..')).filter(d => /vantage/.test(d) && fs.existsSync(path.join(__dirname, '..', d, 'root/usr/libexec/vantage-addons')));
	let n = 0;
	for (const d of dirs) {
		const dir = path.join(__dirname, '..', d, 'root/usr/libexec/vantage-addons');
		for (const f of fs.readdirSync(dir)) {
			const src = fs.readFileSync(path.join(dir, f), 'utf8');
			if (!/^uloop\.run\(\);/m.test(src))
				continue;
			n++;
			assert.match(src, /^uloop\.init\(\);\n(\/\/.*\n)*let stop_on = .*SIGTERM.*uloop\.end/m, f);
		}
	}
	assert.ok(n >= 5);
});
