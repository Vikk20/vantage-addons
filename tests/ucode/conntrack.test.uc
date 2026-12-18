'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as ct from 'vantage.addons.conntrack';

const LAN = { '192.0.2.21': 'a', '192.0.2.22': 'b', '192.0.2.23': 'c', '2001:db8::23': 'c' };
const MAC = { a: '00:00:5e:00:53:01', b: '00:00:5e:00:53:02', c: '02:00:5e:00:53:03' };
function classify(a) {
	if (a == '192.0.2.1' || a == '203.0.113.2') return 'r';
	if (LAN[a]) return 'l';
	if (substr(a, 0, 8) == '192.0.2.') return 'l';
	return 'i';
}
function lines(text) {
	let l = split(trim(text), '\n'), i = 0;
	return () => (i < length(l)) ? l[i++] : null;
}
let text = fs.readfile('tests/fixtures/nf_conntrack');
let s = ct.create({ classify, mac_of: (a) => MAC[LAN[a]], egress_of: (d, v6) => (d == '203.0.113.2') ? 'wan' : (v6 ? 'wan6' : null) });

let p = ct.parse(split(trim(text), '\n')[0]);
t.eq([ p.proto, p.orig.src, p.orig.dport, p.orig.bytes, p.reply.dst, p.reply.bytes, p.flags.ASSURED ],
	[ 'udp', '192.0.2.23', '3478', '1512000', '203.0.113.2', '221000', true ], 'parse');
t.eq(ct.parse(split(trim(text), '\n')[1]).state, 'ESTABLISHED', 'tcp state');

let r1 = ct.read_table(s, lines(text), 1000000);
t.eq(r1.batch, [], 'first read sets baselines only');
t.eq(r1.kept, 5, 'LAN-internet (4) and port forward (1) kept; LAN-LAN, DNS to router, router own skipped');
t.eq(length(keys(ct.flows(s))), 5, 'five flows');
t.ok(ct.stats(s).offload == 1, 'offload flag counted');

// 3 s later: the call has moved, the https flow too; the icmp flow gone
let text2 = replace(text, 'packets=1210 bytes=1512000', 'packets=1300 bytes=1572000');
text2 = replace(text2, 'packets=1103 bytes=221000', 'packets=1190 bytes=230000');
text2 = replace(text2, /^.*icmp.*\n/m, '');
let r2 = ct.read_table(s, lines(text2), 1003000);
let call = filter(r2.batch, (b) => b.rport == 3478)[0];
t.eq([ call.mac, call.remote, call.dir, call.egress, call.d_sent, call.d_recv, call.dt_ms ],
	[ '02:00:5e:00:53:03', '198.51.100.40', 'out', 'wan', 60000, 9000, 3000 ], 'call delta');
t.eq(length(filter(r2.batch, (b) => b.dir == 'in')), 0, 'an idle entry is not in the batch');
let fwd = filter(values(ct.flows(s)), (b) => b.dir == 'in')[0];
t.eq([ fwd.mac, fwd.remote, fwd.rport, fwd.lport ], [ '00:00:5e:00:53:02', '203.0.113.50', 60000, 443 ], 'port forward: device is the reply source');
t.eq(length(ct.closed(s)), 1, 'icmp flow closed after a full pass without it');
let e = ct.flows(s)[call.key];
t.eq(int(e.rs), 80000, 'smoothed rate: 0.5 * 160 kbit/s');

// a counter going back: the entry was replaced, new counters are the delta
let text3 = replace(text2, 'packets=20 bytes=4000', 'packets=2 bytes=100');
let r3 = ct.read_table(s, lines(text3), 1006000);
let https = filter(r3.batch, (b) => b.rport == 443 && b.mac == '00:00:5e:00:53:01')[0];
t.eq(https.d_sent, 100, 'replaced entry');

// partial reads resume where they stopped
let s2 = ct.create({ classify, mac_of: (a) => MAC[LAN[a]] });
let r = ct.read_table(s2, lines(text), 0, { max_entries: 3 });
t.ok(r.partial, 'partial');
r = ct.read_table(s2, lines(text), 1000, { max_entries: 3 });
t.ok(r.partial, 'still partial');
r = ct.read_table(s2, lines(text), 2000, { max_entries: 3 });
t.ok(!r.partial, 'pass complete');
t.eq(length(keys(ct.flows(s2))), 5, 'every entry seen across partial reads');
t.eq(length(ct.closed(s2)), 0, 'nothing closed by partial reads');

// events: NEW then DESTROY counts a short connection exactly
let ev = split(trim(fs.readfile('tests/fixtures/conntrack-events')), '\n');
t.eq(ct.event(s, ev[0], 1007000), null, 'NEW creates, emits nothing');
let d = ct.event(s, ev[1], 1008000);
t.eq([ d.closed, d.d_sent, d.d_recv, d.remote ], [ true, 2000, 30000, '198.51.100.60' ], 'DESTROY: final counters');
t.eq(ct.event(s, ev[2], 1009000), null, 'DNS to the router ignored');

// router's own only with include_router
let s3 = ct.create({ classify, mac_of: (a) => MAC[LAN[a]], include_router: true });
ct.read_table(s3, lines(text), 0);
t.eq(length(filter(values(ct.flows(s3)), (f) => f.mac == 'router')), 1, 'router flow kept when asked');
// a churning table larger than one read, events off: passes end and what
// has gone is let go, so the entries kept stay near the table's size
{
	let sc = ct.create({ classify: (a) => (a == '192.0.2.1') ? 'r' : (substr(a, 0, 8) == '192.0.2.') ? 'l' : 'i', mac_of: () => '00:00:5e:00:53:01', egress_of: () => 'wan' });
	let line = (i) => sprintf('ipv4     2 tcp      6 60 ESTABLISHED src=192.0.2.9 dst=198.51.%d.%d sport=%d dport=6881 packets=1 bytes=100 src=198.51.%d.%d dst=203.0.113.2 sport=6881 dport=%d packets=1 bytes=100 [ASSURED] mark=0 zone=0 use=2',
		100 + int(i / 250) % 100, 1 + i % 250, 1024 + i % 60000, 100 + int(i / 250) % 100, 1 + i % 250, 1024 + i % 60000);
	let lo = 0, size = 2000, most = 0, at = 1000, passes = 0;
	for (let round = 0; round < 12; round++) {
		let i = lo, end = lo + size, resumed = false, r = null;
		while (!r || r.partial) {
			r = ct.read_table(sc, () => (i < end) ? line(i++) : null, at += 1000, { max_entries: 512, resumed });
			resumed = true;
		}
		passes = sc.pass;
		lo += 1000;      // half of them replaced
		let n = length(keys(ct.flows(sc)));
		t.eq(n, sc.ne, 'entry count in step');
		if (n > most) most = n;
	}
	t.eq(passes, 12, 'every pass ends');
	t.ok(most <= size * 2, 'gone entries are let go: ' + most);
	t.ok(length(ct.closed(sc)) <= 2500, 'closed ones are bounded');
	// the second read fills the places that the first one's gone entries held
	for (let round = 0; round < 2; round++) {
		let i = 0;
		ct.read_table(sc, () => (i < 9000) ? line(i++) : null, at += 1000, { max_entries: 99999 });
	}
	t.eq([ sc.nd['00:00:5e:00:53:01'], sc.stats.full ], [ 6000, true ], 'one device is capped');
}

t.done();
