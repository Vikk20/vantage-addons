'use strict';
import * as t from 't';
import * as b from 'vantage.addons.budget';

let j = b.job('table', 60000, 3000);
b.took(j, 10);
t.eq(b.every(j, false), 60000, 'idle: configured wins');
t.eq(b.every(j, true), 3000, 'viewing: configured wins');
b.took(j, 400);
t.eq(b.every(j, true), 400 * 16, 'viewing: stretched to about 6 %');
t.eq(b.every(j, false), 60000, 'idle 400 ms * 100 = 40 s < 60 s');
b.took(j, 1000);
t.eq(b.every(j, false), 100000, 'idle stretched to 1 %');
b.skip(j);
let r = b.report(j);
t.eq(r.skipped, 1, 'skipped');
t.eq(r.last_ms, 1000, 'last');
t.ok(r.avg_ms > 10 && r.avg_ms < 1000, 'average');
let x = b.run(j, (a, c) => a + c, 2, 3);
t.eq(x, 5, 'run returns the result');

let stat1 = '1234 (vantage netd) S 1 1234 1234 0 -1 4194560 100 0 0 0 100 50 0 0 20 0 1 0 100 1000 200';
let stat2 = '1234 (vantage netd) S 1 1234 1234 0 -1 4194560 100 0 0 0 103 50 0 0 20 0 1 0 100 1000 200';
let status = 'Name:\tnetd\nVmPeak:\t 9000 kB\nVmRSS:\t    5120 kB\n';
b.reset_cost();
t.eq(b.cost(stat1, status, 0, 100), { cpu_pct: null, rss_kb: 5120 }, 'first cost has no share');
t.eq(b.cost(stat2, status, 1000, 100), { cpu_pct: 3.0, rss_kb: 5120 }, '3 ticks in 1 s = 3 %');
t.done();
