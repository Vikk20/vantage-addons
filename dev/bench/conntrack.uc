// Host benchmark of the conntrack sampler (spec 01 section 4.5): synthetic
// tables of 2,000 / 20,000 / 131,072 entries (documentation addresses,
// every one LAN to internet, so every line is parsed), read twice: the
// baseline, then a read where a tenth of the entries moved.
//   dev/.tools/bin/ucode -L $PWD/vantage-addons-common/root/usr/share/ucode \
//       dev/bench/conntrack.uc [sizes...]
// Targets on the router (4x Cortex-A53 class): 2,000 entries <= 60 ms,
// 20,000 <= 600 ms.
'use strict';
import * as ct from 'vantage.addons.conntrack';

function ms() { let t = clock(true); return t[0] * 1000 + t[1] / 1e6; }
function classify(a) {
	if (a == '203.0.113.254') return 'r';
	return (substr(a, 0, 8) == '192.0.2.') ? 'l' : 'i';
}
function table(n, moved) {
	let out = [];
	for (let i = 0; i < n; i++) {
		let k = (i % 10 == 0) ? moved : 0;
		push(out, sprintf('ipv4     2 tcp      6 7440 ESTABLISHED src=192.0.2.%d dst=203.0.113.%d sport=%d dport=443 packets=%d bytes=%d src=203.0.113.%d dst=203.0.113.254 sport=443 dport=%d packets=%d bytes=%d [ASSURED] mark=0 zone=0 use=2',
			i % 250, 1 + i % 250, 1024 + int(i / 250), 10 + k, 1000 + k * 100, 1 + i % 250, 1024 + int(i / 250), 20 + k, 9000 + k * 1000));
	}
	return out;
}
let sizes = length(ARGV) ? map(ARGV, (a) => +a) : [ 2000, 20000, 131072 ];
for (let n in sizes) {
	let s = ct.create({ classify, mac_of: (a) => '00:00:5e:00:53:01', egress_of: () => 'wan' });
	let res = [];
	for (let pass = 0; pass < 2; pass++) {
		let l = table(n, pass), i = 0, next = () => (i < n) ? l[i++] : null;
		let t0 = ms();
		let r = ct.read_table(s, next, 1000 * (pass + 1), { max_entries: 200000, budget_ms: 1e9 });
		push(res, sprintf('%s %.0f ms (%.1f us/line, %d in batch)', pass ? 'delta' : 'baseline', ms() - t0, (ms() - t0) * 1000 / n, length(r.batch)));
	}
	printf('%6d entries: %s\n', n, join('; ', res));
}
