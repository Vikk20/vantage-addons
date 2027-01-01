// Unit tests for luci-app-vantage-actions (actions.uc):
// validation, block/unblock/nft/conntrack, capture worker (16 MiB cap,
// stop, discard, expiry, rate limit, busy), and DHCP name management.
'use strict';

import * as fs from 'fs';
import * as t from 't';
import * as act from 'vantage.actions';

const TMP = getenv('VX_TMP');
if (!TMP || !length(TMP)) {
	warn('VX_TMP must be set\n');
	exit(2);
}

// ---- mock UCI & ubus builders ---------------------------------------------

function make_uci(store) {
	return () => {
		let staged = {};
		let committed = null;
		return {
			committed_configs: store.commits,
			load: (cfg) => {
				if (!exists(store.data, cfg))
					store.data[cfg] = {};
				staged = json(sprintf('%J', store.data[cfg]));
				committed = cfg;
				return true;
			},
			get_all: (cfg, sec) => {
				let d = staged[sec];
				return d ? json(sprintf('%J', d)) : null;
			},
			get: (cfg, sec, opt) => staged[sec]?.[opt],
			set: (cfg, sec, opt_or_type, val) => {
				if (val === null) {
					if (!exists(staged, sec))
						staged[sec] = { '.name': sec, '.type': opt_or_type };
					else
						staged[sec]['.type'] = opt_or_type;
				} else {
					if (!exists(staged, sec))
						staged[sec] = { '.name': sec, '.type': '' };
					staged[sec][opt_or_type] = val;
				}
				return true;
			},
			delete: (cfg, sec, opt) => {
				if (!exists(staged, sec))
					return true;
				if (opt == null)
					delete staged[sec];
				else
					delete staged[sec][opt];
				return true;
			},
			foreach: (cfg, stype, cb) => {
				for (let k in sort(keys(staged))) {
					let s = staged[k];
					if (s['.type'] == stype) {
						s['.name'] ??= k;
						if (cb(s) === false)
							break;
					}
				}
			},
			commit: (cfg) => {
				store.data[cfg] = json(sprintf('%J', staged));
				push(store.commits, cfg);
				return true;
			}
		};
	};
}

function make_ubus(answers) {
	return {
		calls: [],
		call: function(obj, method, args) {
			push(this.calls, [ obj, method, args ]);
			let key = obj + ' ' + method;
			if (type(answers[key]) == 'function')
				return answers[key](args);
			return answers[key] ?? null;
		}
	};
}

// Create fake executables and fixture dirs inside TMP
let bin_dir = TMP + '/bin';
let cap_dir = TMP + '/cap';
let sys_net = TMP + '/sys_net';
let etc_vantage = TMP + '/etc_vantage';
let proc_dir = TMP + '/proc';
fs.mkdir(bin_dir, 0755);
fs.mkdir(cap_dir, 0700);
fs.mkdir(sys_net, 0755);
fs.mkdir(sys_net + '/eth0', 0755);
fs.mkdir(sys_net + '/br-lan', 0755);
fs.mkdir(etc_vantage, 0755);
fs.mkdir(proc_dir, 0755);

fs.writefile(sys_net + '/eth0/address', '00:00:5e:00:53:fe\n');
fs.writefile(sys_net + '/br-lan/address', '00:00:5e:00:53:fd\n');
fs.writefile(etc_vantage + '/aps.json', sprintf('%J\n', [
	{ id: 'ap1', name: 'ap-hall', addr: '192.0.2.2', mac: '00:00:5e:00:53:ff' }
]));

let leases_file = TMP + '/dhcp.leases';
fs.writefile(leases_file,
	'1700000000 00:00:5e:00:53:01 192.0.2.21 client-01 *\n' +
	'1700000000 00:00:5e:00:53:04 192.0.2.24 laptop-04 *\n'
);

// Executable stubs for nft, conntrack, tcpdump, start-stop-daemon, dnsmasq, vantage-block
let fake_nft = bin_dir + '/nft';
let fake_ct = bin_dir + '/conntrack';
let fake_tcpdump = bin_dir + '/tcpdump';
let fake_ssd = bin_dir + '/start-stop-daemon';
let fake_dnsmasq = bin_dir + '/dnsmasq';
let fake_vblock = bin_dir + '/vantage-block';
for (let p in [ fake_nft, fake_ct, fake_tcpdump, fake_ssd, fake_dnsmasq, fake_vblock ]) {
	fs.writefile(p, '#!/bin/sh\nexit 0\n');
	fs.chmod(p, 0755);
}

function base_paths() {
	return {
		nft: fake_nft,
		conntrack: fake_ct,
		tcpdump: fake_tcpdump,
		sh: '/bin/sh',
		kill: '/bin/kill',
		start_stop_daemon: fake_ssd,
		worker: '/usr/libexec/vantage-actions/capture',
		block_apply: '/usr/libexec/vantage-actions/block-apply',
		initd_block: fake_vblock,
		initd_dnsmasq: fake_dnsmasq,
		cap_dir: cap_dir,
		sys_net: sys_net,
		aps_json: etc_vantage + '/aps.json',
		dhcp_leases: leases_file,
		urandom: '/dev/urandom',
		proc: proc_dir
	};
}

// ---- 1. Validation tests --------------------------------------------------

t.eq(act.validate_note(null), '', 'null note -> empty');
t.eq(act.validate_note(''), '', 'empty note -> empty');
t.eq(act.validate_note('  Homework   time '), 'Homework time', 'note trims and collapses spaces');
t.eq(act.validate_note('ok\x07bad'), null, 'note rejects control char');
t.eq(act.validate_note('ok\nbad'), null, 'note rejects newline');
t.eq(act.validate_note('ok\u202ebad'), null, 'note rejects bidi override');
t.eq(act.validate_note('\xff\xfe'), null, 'note rejects invalid UTF-8');
function rep(s, n) { let o = ''; for (let i = 0; i < n; i++) o += s; return o; }
t.eq(act.validate_note(rep('a', 64)), rep('a', 64), 'note allows 64 ASCII chars');
t.eq(act.validate_note(rep('a', 65)), null, 'note rejects 65 ASCII chars');
t.eq(length(act.validate_note(rep('é', 64))), 128, 'note allows 64 multi-byte code points');

t.eq(act.validate_ifname('br-lan'), 'br-lan', 'ifname br-lan');
t.eq(act.validate_ifname('eth0.10'), 'eth0.10', 'ifname eth0.10');
t.eq(act.validate_ifname('..'), null, 'ifname rejects ..');
t.eq(act.validate_ifname('eth0;rm'), null, 'ifname rejects semicolon');
t.eq(act.validate_ifname('toolonginterfacename'), null, 'ifname rejects >15 chars');

t.eq(act.validate_cap_id('0123456789abcdef'), '0123456789abcdef', 'cap id ok');
t.eq(act.validate_cap_id('0123456789abcdeF'), null, 'cap id rejects uppercase');
t.eq(act.validate_cap_id('../0123456789abc'), null, 'cap id rejects traversal');

t.eq(act.validate_unicast_mac('00:00:5E:00:53:01'), '00:00:5e:00:53:01', 'unicast MAC normalized');
t.eq(act.validate_unicast_mac('01:00:5e:90:10:01'), null, 'multicast MAC rejected');
t.eq(act.validate_unicast_mac('ff:ff:ff:ff:ff:ff'), null, 'broadcast MAC rejected');
t.eq(act.validate_unicast_mac('00:00:00:00:00:00'), null, 'zero MAC rejected');

t.ok(act.ipv4_in_cidr('192.0.2.23', '192.0.2.1', 24), '192.0.2.23 in 192.0.2.1/24');
t.ok(!act.ipv4_in_cidr('192.0.2.1', '192.0.2.1', 24), 'router IP rejected');
t.ok(!act.ipv4_in_cidr('192.0.2.0', '192.0.2.1', 24), 'network address rejected');
t.ok(!act.ipv4_in_cidr('192.0.2.255', '192.0.2.1', 24), 'broadcast address rejected');
t.ok(!act.ipv4_in_cidr('198.51.100.5', '192.0.2.1', 24), 'other subnet rejected');

// ---- 2. Block / Unblock / nft script fuzzing / Conntrack ------------------

let nft_out = act.generate_nft_script(
	[
		'00:00:5E:00:53:01',
		'00:00:5e:00:53:01',
		'00:00:5e:00:53:02 }; add rule inet x y drop',
		'01:00:5e:90:10:01',
		'ff:ff:ff:ff:ff:ff',
		'00:00:5e:00:53:03\n}'
	],
	[ 'pppoe-wan', 'eth1;id', 'wg0"bad', 'eth0\n' ]
);
t.ok(index(nft_out, '00:00:5e:00:53:01') >= 0, 'valid MAC emitted');
t.ok(index(nft_out, '00:00:5e:00:53:02') < 0, 'fuzzed MAC with braces rejected');
t.ok(index(nft_out, '00:00:5e:00:53:03') < 0, 'fuzzed MAC with newline rejected');
t.ok(index(nft_out, '"pppoe-wan"') >= 0, 'valid wan_if emitted');
t.ok(index(nft_out, 'eth1') < 0 && index(nft_out, 'wg0') < 0 && index(nft_out, 'eth0') < 0, 'fuzzed wan_ifs rejected');
t.ok(index(nft_out, 'allow4') < 0, 'no allow set without allow rules');

let nft_allow = act.generate_nft_script([ '00:00:5e:00:53:01' ], [ 'pppoe-wan' ], {
	rules: [
		{ mac: '00:00:5e:00:53:01', proto: 'tcp', port: 443 },
		{ mac: '00:00:5e:00:53:01', proto: 'tcp', port: '1 accept' },
		{ mac: 'ff:ff:ff:ff:ff:ff', proto: 'tcp', port: 22 },
		{ mac: '00:00:5e:00:53:01', proto: 'udp', port: 70000 }
	],
	ips: [ '192.0.2.7', '192.0.2.8 }; drop' ]
});
let allow_line = 'ether saddr 00:00:5e:00:53:01 ip daddr @allow4 tcp dport 443 counter accept';
t.ok(index(nft_allow, allow_line) >= 0, 'allow rule emitted');
t.ok(index(nft_allow, allow_line) < index(nft_allow, 'reject with'), 'allow rule comes before the reject');
t.eq(length(split(nft_allow, 'counter accept')), 2, 'fuzzed allow rules rejected');
t.ok(index(nft_allow, 'elements = { 192.0.2.7 }') >= 0, 'only valid allow addresses emitted');

let store1 = {
	commits: [],
	data: {
		vantage_addons: {
			actions: { '.type': 'actions', '.name': 'actions', flush_conntrack: '1', capture_max_mb: '16', capture_per_hour: '6', capture_keep_min: '10' },
			bad_mac: { '.type': 'block', '.name': 'bad_mac', mac: '00:00:5e:00:53:05 }; drop', note: 'x', since: '100' },
			bad_note: { '.type': 'block', '.name': 'bad_note', mac: '00:00:5e:00:53:06', note: 'bad\nline', since: '100' }
		},
		firewall: {
			z_wan: { '.type': 'zone', '.name': 'z_wan', masq: '1', network: 'wan wgz' },
			z_lan: { '.type': 'zone', '.name': 'z_lan', masq: '0', network: 'lan' }
		},
		dhcp: {
			dnsmasq0: { '.type': 'dnsmasq', '.name': 'dnsmasq0', leasefile: leases_file },
			lan: { '.type': 'dhcp', '.name': 'lan', interface: 'lan' }
		},
		network: {
			lan: { '.type': 'interface', '.name': 'lan', ipaddr: '192.0.2.1/24' }
		}
	}
};

let sys_calls = [];
let ubus1 = make_ubus({
	'network.interface.wan status': { l3_device: 'pppoe-wan' },
	'network.interface.wgz status': { device: 'wg0' },
	'network.interface.lan status': { l3_device: 'br-lan', 'ipv4-address': [ { address: '192.0.2.1', mask: 24 } ] },
	'vantage.netd device': (a) => a.mac == '00:00:5e:00:53:01'
		? { v: 1, device: { mac: '00:00:5e:00:53:01', net: 'lan', ip4: [ '192.0.2.21' ], ip6: [ '2001:db8::21' ] } }
		: { error: 'not_found' }
});

let dir_uid = fs.lstat(cap_dir).uid;
let api = act.create({
	paths: base_paths(),
	uci: make_uci(store1),
	ubus: ubus1,
	now: () => 1700000100,
	uid: dir_uid,
	system: (argv, to) => {
		push(sys_calls, argv);
		return 0;
	}
});

t.eq(act.collect_wan_ifs({ paths: base_paths(), uci: make_uci(store1), ubus: ubus1 }), [ 'pppoe-wan', 'wg0' ], 'wan_ifs from masq zones only');
{
	// WAN not up yet, as at boot: the name its tunnel will get is in the set
	let ifs = act.collect_wan_ifs({ paths: base_paths(), uci: make_uci(store1),
		ubus: make_ubus({ 'network.interface.wan status': { up: false, proto: 'pppoe', device: 'eth9' } }) });
	t.ok(index(ifs, 'pppoe-wan') >= 0, 'pppoe-wan while it is down: ' + join(',', ifs));
}
t.eq(act.collect_blocked_uci({ paths: base_paths(), uci: make_uci(store1) }), [ { sec: 'bad_note', mac: '00:00:5e:00:53:06', note: '', since: 100 } ], 'a bad MAC is ignored; a bad note is dropped, its device stays blocked');

// Refuses router MAC, AP MAC, multicast, broadcast
t.eq(api.block({ mac: '00:00:5e:00:53:fe' }), { error: 'invalid' }, 'router MAC refused');
t.eq(api.block({ mac: '00:00:5e:00:53:ff' }), { error: 'invalid' }, 'paired AP MAC refused');
t.eq(api.block({ mac: '01:00:5e:90:10:02' }), { error: 'invalid' }, 'multicast MAC refused');
t.eq(api.block({ mac: 'ff:ff:ff:ff:ff:ff' }), { error: 'invalid' }, 'broadcast MAC refused');
t.eq(api.block({ mac: '00:00:5e:00:53:01', note: rep('x', 65) }), { error: 'invalid' }, 'note >64 rejected');

// Block valid device: adds 1 uci section, 1 nft element, flushes conntrack for v4 & v6
sys_calls = [];
t.eq(api.block({ mac: '00:00:5E:00:53:01', note: 'Homework' }), { ok: true }, 'block succeeds');
let b_secs = filter(keys(store1.data.vantage_addons), (k) => store1.data.vantage_addons[k]['.type'] == 'block' && store1.data.vantage_addons[k].mac == '00:00:5e:00:53:01');
t.eq(length(b_secs), 1, 'exactly one uci block section');
t.eq(store1.data.vantage_addons[b_secs[0]].note, 'Homework', 'note saved');
t.ok(index(join(' ', sys_calls[1]), fake_nft + ' add element inet vantage_block macs { 00:00:5e:00:53:01 }') >= 0, 'nft add element called');
t.ok(index(join(' ', sys_calls[2]), fake_ct + ' -D -s 192.0.2.21') >= 0, 'conntrack -D v4');
t.ok(index(join(' ', sys_calls[3]), fake_ct + ' -D -s 2001:db8::21') >= 0 || index(join(' ', sys_calls[4]), fake_ct + ' -D -s 2001:db8::21') >= 0, 'conntrack -D v6');
t.eq(length(filter(sys_calls, (a) => index(join(' ', a), fake_ct + ' -D -r ') >= 0)), 2, 'conntrack -D of what was opened to the device');

// Second block of same MAC is idempotent
t.eq(api.block({ mac: '00:00:5e:00:53:01', note: 'Homework' }), { ok: true }, 'second block idempotent');
b_secs = filter(keys(store1.data.vantage_addons), (k) => store1.data.vantage_addons[k]['.type'] == 'block' && store1.data.vantage_addons[k].mac == '00:00:5e:00:53:01');
t.eq(length(b_secs), 1, 'still one uci block section');

// Unblock removes section and nft element
sys_calls = [];
t.eq(api.unblock({ mac: '00:00:5e:00:53:01' }), { ok: true }, 'unblock succeeds');
b_secs = filter(keys(store1.data.vantage_addons), (k) => store1.data.vantage_addons[k]['.type'] == 'block' && store1.data.vantage_addons[k].mac == '00:00:5e:00:53:01');
t.eq(length(b_secs), 0, 'uci block section removed');
t.ok(index(join(' ', sys_calls[1]), fake_nft + ' delete element inet vantage_block macs { 00:00:5e:00:53:01 }') >= 0, 'nft delete element called');

// nft counter JSON parsing
t.eq(act.parse_nft_counters(sprintf('%J', {
	nftables: [ { set: { elem: [ { elem: { val: '00:00:5e:00:53:01', counter: { packets: 42, bytes: 3840 } } } ] } } ]
})), { '00:00:5e:00:53:01': 42 }, 'parse_nft_counters');

// Reapply runs /etc/init.d/vantage-block restart
sys_calls = [];
t.eq(api.reapply(), { ok: true, table: 'ok' }, 'reapply ok');
t.ok(index(join(' ', sys_calls[0]), fake_vblock + ' restart') >= 0, 'reapply runs init script restart');

// Cap at 256 blocked devices
for (let i = 0; i < 256; i++) {
	let hex = sprintf('02:00:5e:01:%02x:%02x', int(i / 256), i % 256);
	store1.data.vantage_addons['blk_' + i] = { '.type': 'block', '.name': 'blk_' + i, mac: hex, note: '', since: '100' };
}
t.eq(api.block({ mac: '00:00:5e:00:53:22' }), { error: 'too_large' }, 'cap 256 enforced');

// ---- 3. Capture: validation, rate limit, concurrency, 16 MiB worker -------

t.eq(api.capture_start({ mac: '00:00:5e:00:53:01', seconds: 15 }), { error: 'invalid' }, 'seconds=15 rejected');
t.eq(api.capture_start({ mac: 'ff:ff:ff:ff:ff:ff', seconds: 30 }), { error: 'invalid' }, 'broadcast rejected');
t.eq(api.capture_start({ mac: '00:00:5e:00:53:99', seconds: 30 }), { error: 'not_found' }, 'unknown device rejected');
t.eq(api.capture_status({ id: '../secret' }), { error: 'invalid' }, 'invalid capture id rejected');

// Rate limit: 6 per hour allowed, 7th refused
let cap_now = 1700001000;
let cap_sys = [];
let cap_api = act.create({
	paths: base_paths(),
	uci: make_uci(store1),
	ubus: ubus1,
	now: () => cap_now,
	uid: dir_uid,
	system: (argv) => { push(cap_sys, argv); return 0; }
});

let cap_ids = [];
for (let i = 0; i < 6; i++) {
	let r = cap_api.capture_start({ mac: '00:00:5e:00:53:01', seconds: 30 });
	t.ok(act.validate_cap_id(r.id) != null, 'capture ' + (i + 1) + ' started');
	push(cap_ids, r.id);
	// Mark previous finished so busy doesn't block rate test
	let st = json(fs.readfile(cap_dir + '/' + r.id + '.state'));
	st.state = 'done';
	fs.writefile(cap_dir + '/' + r.id + '.state', sprintf('%J\n', st));
}
t.eq(cap_api.capture_start({ mac: '00:00:5e:00:53:01', seconds: 30 }), { error: 'rate' }, '7th capture in hour refused');

// Busy when a capture is actively running
let last_id = cap_ids[5];
fs.writefile(cap_dir + '/' + last_id + '.state', sprintf('%J\n', { state: 'running', bytes: 0, left_s: 20, started_at: cap_now }));
cap_now += 10; // still within 30s duration
t.eq(cap_api.capture_start({ mac: '00:00:5e:00:53:01', seconds: 30 }), { error: 'busy' }, 'busy while capture running');
t.eq(cap_api.capture_discard({ id: last_id }), { ok: true }, 'discard cleans active');

// Check pinned start-stop-daemon command line from last capture_start
let ssd_cmd = cap_sys[length(cap_sys) - 1];
t.eq(slice(ssd_cmd, 4), [ fake_ssd, '-b', '-S', '-x', '/usr/libexec/vantage-actions/capture', '--', last_id ], 'start-stop-daemon pinned argv');

// Real capture_worker test with a fast-writing fake tcpdump hitting 16 MiB
let fake_fast_td = bin_dir + '/tcpdump-fast';
let td_argv_log = TMP + '/td.argv';
fs.writefile(fake_fast_td,
	'#!/bin/sh\n' +
	'printf "%s\\n" "$@" > "' + td_argv_log + '"\n' +
	'out=""\n' +
	'while [ "$#" -gt 0 ]; do\n' +
	'  if [ "$1" = "-w" ]; then out="$2"; shift 2; continue; fi\n' +
	'  shift\n' +
	'done\n' +
	'exec python3 -c "\n' +
	'import signal, struct, sys, time\n' +
	'stop = False\n' +
	'def h(*a):\n' +
	'    global stop\n' +
	'    stop = True\n' +
	'signal.signal(signal.SIGTERM, h)\n' +
	'hdr = struct.pack(\x27<IHHIIII\x27, 0xa1b2c3d4, 2, 4, 0, 0, 65535, 1)\n' +
	'pkt = struct.pack(\x27<IIII\x27, 1700000000, 0, 1008, 1008) + (b\x27A\x27 * 1008)\n' +
	'batch = pkt * 64\n' +
	'with open(sys.argv[1], \x27wb\x27, buffering=0) as f:\n' +
	'    f.write(hdr)\n' +
	'    while not stop:\n' +
	'        f.write(batch)\n' +
	'        if f.tell() >= 18 * 1024 * 1024:\n' +
	'            time.sleep(0.02)\n' +
	'" "$out"\n'
);
fs.chmod(fake_fast_td, 0755);

// Tiny uloop harness around real child PID + /bin/kill so worker executes end-to-end
function make_uloop() {
	let timers = [], procs = [], running = true;
	return {
		init: () => true,
		end: () => { running = false; },
		timer: (ms, cb) => {
			let obj = { ms, cb, active: true, cancel: function() { this.active = false; }, set: function(n) { this.ms = n; this.active = true; } };
			push(timers, obj);
			return obj;
		},
		process: (cmd, argv, env, on_exit) => {
			let sh_args = [];
			for (let a in argv)
				push(sh_args, "'" + replace(a, "'", "'\\''") + "'");
			let p = fs.popen("'" + replace(cmd, "'", "'\\''") + "' " + join(' ', sh_args) + ' </dev/null >/dev/null 2>&1 & echo $!', 'r');
			if (!p)
				return null;
			let pid = int(trim(p.read('all') ?? '0'));
			p.close();
			if (pid <= 1)
				return null;
			let pr = { pid: () => pid, on_exit, exited: false };
			push(procs, pr);
			return pr;
		},
		run: () => {
			let ticks = 0;
			while (running && ticks < 200) {
				sleep(40);
				ticks++;
				for (let pr in procs) {
					if (!pr.exited) {
						let st = fs.readfile('/proc/' + pr.pid() + '/stat', 256);
						let dead = !st || match(st, /\) [ZX] /) != null;
						if (dead) {
							pr.exited = true;
							pr.on_exit(0);
						}
					}
				}
				for (let tm in timers) {
					if (tm.active) {
						tm.active = false;
						tm.cb();
					}
				}
			}
		}
	};
}

let w_paths = base_paths();
w_paths.tcpdump = fake_fast_td;
let w_id = '0123456789abcdef';
fs.writefile(cap_dir + '/' + w_id + '.req', sprintf('%J\n', {
	id: w_id,
	mac: '00:00:5e:00:53:01',
	bridge: 'br-lan',
	seconds: 30,
	max_bytes: 16 * 1024 * 1024,
	keep_s: 1,
	started_at: 1700005000
}));
fs.chmod(cap_dir + '/' + w_id + '.req', 0600);

let w_rc = act.capture_worker(w_id, {
	paths: w_paths,
	uloop: make_uloop(),
	uci: make_uci(store1),
	uid: dir_uid,
	poll_ms: 40,
	keep_poll_ms: 40
});
t.eq(w_rc, 0, 'capture_worker exited 0');
let td_argv = split(trim(fs.readfile(td_argv_log)), '\n');
t.eq(td_argv, [ '-i', 'br-lan', '-U', '-s', '0', '-w', cap_dir + '/' + w_id + '.pcap', '-c', '200000', 'ether', 'host', '00:00:5e:00:53:01' ], 'tcpdump argv exact');
// After keep_s=1s elapsed, worker should have unlinked the pcap and state
t.ok(!fs.access(cap_dir + '/' + w_id + '.pcap'), 'pcap unlinked after keep time');

// Verify stopped_cap state when keep_s hasn't expired (by calling capture_status before keep cleanup)
let w_id2 = 'fedcba9876543210';
fs.writefile(cap_dir + '/' + w_id2 + '.req', sprintf('%J\n', {
	id: w_id2,
	mac: '00:00:5e:00:53:01',
	bridge: 'br-lan',
	seconds: 30,
	max_bytes: 16 * 1024 * 1024,
	keep_s: 600,
	started_at: 1700005000
}));
let ul2 = make_uloop();
let cur_now = 1700005000;
let obs_state = null;
// End loop right after state becomes stopped_cap so we can inspect .state and pcap before keep_s
let orig_end = ul2.end;
let ul2_wrap = {
	...ul2,
	timer: (ms, cb) => ul2.timer(ms, () => {
		let s = fs.readfile(cap_dir + '/' + w_id2 + '.state');
		if (s && index(s, 'stopped_cap') >= 0) {
			obs_state = json(s);
			ul2.end();
			return;
		}
		cb();
	})
};
act.capture_worker(w_id2, {
	paths: w_paths,
	uloop: ul2_wrap,
	uci: make_uci(store1),
	uid: dir_uid,
	now: () => cur_now,
	poll_ms: 40,
	keep_poll_ms: 40
});
t.eq(obs_state?.state, 'stopped_cap', 'worker stopped at 16 MiB cap');
t.ok(obs_state?.bytes >= 16 * 1024 * 1024, 'bytes >= 16 MiB');
t.ok(obs_state?.packets > 1000, 'packets counted from pcap');
t.eq(fs.lstat(cap_dir + '/' + w_id2 + '.pcap').mode & 0777, 0600, 'pcap mode is 0600');
t.eq(cap_api.capture_discard({ id: w_id2 }), { ok: true }, 'capture_discard succeeds');
t.ok(!fs.access(cap_dir + '/' + w_id2 + '.pcap'), 'pcap gone after capture_discard');

// ---- 4. DHCP name ---------------------------------------------------------

store1.data.dhcp.h_unowned = { '.type': 'host', '.name': 'h_unowned', mac: '00:00:5e:00:53:02', name: 'nas', ip: '192.0.2.11' };

t.eq(api.dhcp_name_get({ mac: '00:00:5e:00:53:01' }), { ours: true }, 'no section -> ours: true');
t.eq(api.dhcp_name_get({ mac: '00:00:5e:00:53:02' }), { ours: false, name: 'nas', ip: '192.0.2.11' }, 'unowned host -> ours: false');
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:02', name: 'newname' }), { error: 'not_ours' }, 'never edits unowned host');
t.eq(api.dhcp_name_clear({ mac: '00:00:5e:00:53:02' }), { error: 'not_ours' }, 'never deletes unowned host');

t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: '-bad' }), { error: 'invalid' }, 'invalid DNS label rejected');
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: 'nas' }), { error: 'taken' }, 'name used by host section -> taken');
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: 'laptop-04' }), { error: 'taken' }, 'name used by another lease -> taken');
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: 'tv-room', ip: '198.51.100.5' }), { error: 'invalid' }, 'IP outside subnet rejected');
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: 'tv-room', ip: '192.0.2.11' }), { error: 'taken' }, 'IP used by another static host -> taken');

sys_calls = [];
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: 'tv-room', ip: '192.0.2.21' }), { ok: true }, 'dhcp_name_set succeeds');
t.eq(length(sys_calls), 1, 'dnsmasq reload invoked once');
t.ok(index(join(' ', sys_calls[0]), fake_dnsmasq + ' reload') >= 0, 'dnsmasq reload argv');
t.eq(api.dhcp_name_get({ mac: '00:00:5e:00:53:01' }), { ours: true, name: 'tv-room', ip: '192.0.2.21' }, 'dhcp_name_get reflects saved values');

sys_calls = [];
t.eq(api.dhcp_name_clear({ mac: '00:00:5e:00:53:01' }), { ok: true }, 'dhcp_name_clear succeeds');
t.eq(length(sys_calls), 1, 'dnsmasq reload invoked once on clear');
t.eq(api.dhcp_name_get({ mac: '00:00:5e:00:53:01' }), { ours: true }, 'section deleted');

// Clearing when no section exists does not reload dnsmasq
sys_calls = [];
t.eq(api.dhcp_name_clear({ mac: '00:00:5e:00:53:01' }), { ok: true }, 'dhcp_name_clear idempotent');
t.eq(length(sys_calls), 0, 'no dnsmasq reload when nothing deleted');

// Unowned host section with array mac or space-separated mac
store1.data.dhcp.h_arr = { '.type': 'host', '.name': 'h_arr', mac: [ '00:00:5e:00:53:10', '00:00:5e:00:53:11' ], name: 'multi' };
t.eq(api.dhcp_name_get({ mac: '00:00:5e:00:53:11' }), { ours: false, name: 'multi' }, 'array mac unowned');
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:11', name: 'x' }), { error: 'not_ours' }, 'refuses editing array mac host');

// Setting name without IP deletes previous IP
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: 'tv-room', ip: '192.0.2.21' }), { ok: true }, 'set with ip');
t.eq(api.dhcp_name_set({ mac: '00:00:5e:00:53:01', name: 'tv-room' }), { ok: true }, 'set without ip clears ip');
t.eq(api.dhcp_name_get({ mac: '00:00:5e:00:53:01' }), { ours: true, name: 'tv-room' }, 'ip cleared');

// caps() and no_tcpdump check
let c_res = api.caps();
t.eq(c_res, { v: 1, nft: true, conntrack: true, tcpdump: true, table: 'ok' }, 'caps ok');
let no_td_paths = base_paths();
no_td_paths.tcpdump = bin_dir + '/missing-tcpdump';
let no_td_api = act.create({ paths: no_td_paths, uci: make_uci(store1), ubus: ubus1, uid: dir_uid, system: () => 0 });
t.eq(no_td_api.caps().tcpdump, false, 'caps reports tcpdump false when missing');
t.eq(no_td_api.capture_start({ mac: '00:00:5e:00:53:01', seconds: 30 }), { error: 'no_tcpdump' }, 'capture_start reports no_tcpdump');

// flush_conntrack = '0' skips conntrack
store1.data.vantage_addons.actions.flush_conntrack = '0';
sys_calls = [];
t.eq(api.block({ mac: '00:00:5e:00:53:23', note: '' }), { error: 'too_large' }, 'still at 256 cap');
// Clear the 256 synthetic entries to test flush_conntrack=0 and blocked()
for (let i = 0; i < 256; i++)
	delete store1.data.vantage_addons['blk_' + i];
sys_calls = [];
t.eq(api.block({ mac: '00:00:5e:00:53:23', note: 'NoFlush' }), { ok: true }, 'block with flush_conntrack=0');
t.eq(length(filter(sys_calls, (a) => index(join(' ', a), fake_ct) >= 0)), 0, 'conntrack not called when disabled');
t.eq(api.blocked().total, 2, 'blocked() returns both rows');

// block_apply start and stop
let apply_cmds = [];
t.ok(act.block_apply('stop', { paths: base_paths(), uci: make_uci(store1), ubus: ubus1, system: (a) => { push(apply_cmds, a); return 0; } }), 'block_apply stop');
t.ok(index(join(' ', apply_cmds[0]), 'delete table inet vantage_block') >= 0, 'stop deletes nft table');
t.ok(act.block_apply('start', { paths: base_paths(), uci: make_uci(store1), ubus: ubus1, system: () => 0 }), 'block_apply start');

// capture_worker stopped by capture_stop (.stop file)
let w_id3 = '1122334455667788';
let slow_td = bin_dir + '/tcpdump-slow';
fs.writefile(slow_td, '#!/bin/sh\ntrap "exit 0" TERM INT\nsleep 5\n');
fs.chmod(slow_td, 0755);
let s_paths = base_paths();
s_paths.tcpdump = slow_td;
fs.writefile(cap_dir + '/' + w_id3 + '.req', sprintf('%J\n', {
	id: w_id3, mac: '00:00:5e:00:53:01', bridge: 'br-lan', seconds: 30, max_bytes: 16 * 1024 * 1024, keep_s: 60, started_at: 1700005000
}));
fs.writefile(cap_dir + '/' + w_id3 + '.stop', '1\n');
let ul3 = make_uloop();
let ul3_wrap = {
	...ul3,
	timer: (ms, cb) => ul3.timer(ms, () => {
		let s = fs.readfile(cap_dir + '/' + w_id3 + '.state');
		if (s && index(s, '"done"') >= 0) { ul3.end(); return; }
		cb();
	})
};
act.capture_worker(w_id3, { paths: s_paths, uloop: ul3_wrap, uci: make_uci(store1), uid: dir_uid, poll_ms: 40, keep_poll_ms: 40 });
let st3 = json(fs.readfile(cap_dir + '/' + w_id3 + '.state'));
t.eq(st3.state, 'done', 'capture_stop yields state done');
api.capture_discard({ id: w_id3 });

t.done();
