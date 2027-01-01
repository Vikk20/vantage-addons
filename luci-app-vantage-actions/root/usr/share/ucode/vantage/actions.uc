// luci-app-vantage-actions: router-side logic for block, packet capture,
// and static DHCP names. Purely driven by validated arguments and fixed-argv
// process execution; browser input never reaches a shell.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fsmod from 'fs';
import * as v from 'vantage.addons.validate';

export const PATHS = {
	nft: '/usr/sbin/nft',
	conntrack: '/usr/sbin/conntrack',
	tcpdump: '/usr/sbin/tcpdump',
	sh: '/bin/sh',
	kill: '/bin/kill',
	start_stop_daemon: '/sbin/start-stop-daemon',
	worker: '/usr/libexec/vantage-actions/capture',
	block_apply: '/usr/libexec/vantage-actions/block-apply',
	initd_block: '/etc/init.d/vantage-block',
	initd_dnsmasq: '/etc/init.d/dnsmasq',
	cap_dir: '/var/run/vantage-capture',
	sys_net: '/sys/class/net',
	aps_json: '/etc/vantage/aps.json',
	dhcp_leases: '/tmp/dhcp.leases',
	urandom: '/dev/urandom',
	proc: '/proc'
};

const CONFIG = 'vantage_addons';
const DHCP_CONFIG = 'dhcp';
const MAX_BLOCKED = 256;
const NOTE_MAX = 64;
const NOTE_MAX_BYTES = 256;
const DEFAULT_CAP_MB = 16;
const DEFAULT_PER_HOUR = 6;
const DEFAULT_KEEP_MIN = 10;
const TCPDUMP_MAX_PACKETS = '200000';

// Constant shell wrappers: arguments are passed via positional parameters,
// never interpolated into a command string.
const RUN_QUIET_SH = 'exec "$@" >/dev/null 2>&1';
const LAUNCH_DETACHED_SH = 'exec "$@" </dev/null >/dev/null 2>&1';

// ---- validation helpers ---------------------------------------------------

function decode_utf8(s) {
	let out = [], n = length(s), i = 0;

	while (i < n) {
		let b = ord(s, i), cp, need;

		if (b < 0x80) { cp = b; need = 0; }
		else if (b >= 0xc2 && b <= 0xdf) { cp = b & 0x1f; need = 1; }
		else if (b >= 0xe0 && b <= 0xef) { cp = b & 0x0f; need = 2; }
		else if (b >= 0xf0 && b <= 0xf4) { cp = b & 0x07; need = 3; }
		else return null;

		if (i + need >= n)
			return null;

		for (let k = 1; k <= need; k++) {
			let c = ord(s, i + k);
			if (c == null || (c & 0xc0) != 0x80)
				return null;
			cp = (cp << 6) | (c & 0x3f);
		}

		if ((need == 2 && cp < 0x800) || (need == 3 && (cp < 0x10000 || cp > 0x10ffff)) || (cp >= 0xd800 && cp <= 0xdfff))
			return null;

		push(out, [ cp, i, need + 1 ]);
		i += need + 1;
	}

	return out;
}

function forbidden_cp(cp) {
	return cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f) ||
		cp == 0xad || cp == 0x34f || cp == 0x61c || cp == 0x115f || cp == 0x1160 ||
		cp == 0x17b4 || cp == 0x17b5 || cp == 0x180e || (cp >= 0x200b && cp <= 0x200f) ||
		(cp >= 0x2028 && cp <= 0x202e) || (cp >= 0x2060 && cp <= 0x206f) || cp == 0x3164 ||
		(cp >= 0xfe00 && cp <= 0xfe0f) || cp == 0xfeff || cp == 0xffa0 || (cp >= 0xfff9 && cp <= 0xfffb) ||
		(cp >= 0xe0000 && cp <= 0xe007f);
}

function is_space_cp(cp) {
	return cp == 0x20 || cp == 0xa0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200a) ||
		cp == 0x202f || cp == 0x205f || cp == 0x3000;
}

// Optional block note: well-formed UTF-8, up to 64 code points, spaces collapsed,
// no control/bidi/invisible characters. null/'' -> ''. Invalid -> null.
export function validate_note(s) {
	if (s == null || s == '')
		return '';
	if (type(s) != 'string' || length(s) > NOTE_MAX_BYTES)
		return null;

	let cps = decode_utf8(s);
	if (cps == null)
		return null;

	let out = '', count = 0, pending = false;
	for (let c in cps) {
		if (is_space_cp(c[0])) {
			pending = true;
			continue;
		}
		if (forbidden_cp(c[0]))
			return null;
		if (pending && count) {
			out += ' ';
			count++;
		}
		pending = false;
		out += substr(s, c[1], c[2]);
		count++;
	}

	if (count > NOTE_MAX)
		return null;
	return out;
}

// Network / bridge interface name: [A-Za-z0-9._-]{1,15}, never '.' or '..'
export function validate_ifname(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 15)
		return null;
	if (s == '.' || s == '..')
		return null;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		let ok = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) ||
			(c >= 48 && c <= 57) || c == 46 || c == 95 || c == 45;
		if (!ok)
			return null;
	}
	return s;
}

// UCI netifd interface name: [A-Za-z0-9_-]{1,32}
export function validate_netname(s) {
	if (type(s) != 'string' || length(s) < 1 || length(s) > 32)
		return null;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		let ok = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) ||
			(c >= 48 && c <= 57) || c == 95 || c == 45;
		if (!ok)
			return null;
	}
	return s;
}

// Capture id: 16 lowercase hex chars
export function validate_cap_id(s) {
	if (type(s) != 'string' || length(s) != 16)
		return null;
	for (let i = 0; i < 16; i++) {
		let c = ord(s, i);
		if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 102)))
			return null;
	}
	return s;
}

export function validate_unicast_mac(s) {
	let m = v.mac(s);
	if (!m || m == '00:00:00:00:00:00' || v.mac_multicast(m))
		return null;
	return m;
}

function ip4_to_int(s) {
	let a = iptoarr(s);
	if (!a || length(a) != 4)
		return null;
	return ((a[0] * 256 + a[1]) * 256 + a[2]) * 256 + a[3];
}

function mask_bits_to_int(bits) {
	if (type(bits) != 'int' || bits < 0 || bits > 32)
		return null;
	if (bits == 0)
		return 0;
	let host = 32 - bits;
	let step = 1;
	for (let i = 0; i < host; i++)
		step *= 2;
	return 4294967296 - step;
}

export function ipv4_in_cidr(ip_str, net_ip_str, prefix_bits) {
	let ip_n = ip4_to_int(ip_str);
	let net_n = ip4_to_int(net_ip_str);
	let mask_n = mask_bits_to_int(prefix_bits);
	if (ip_n == null || net_n == null || mask_n == null || prefix_bits <= 0)
		return false;
	if (ip_n == net_n)
		return false;
	let base = int(net_n / (4294967296 - mask_n)) * (4294967296 - mask_n);
	let size = 4294967296 - mask_n;
	if (ip_n < base || ip_n >= base + size)
		return false;
	if (prefix_bits < 31 && (ip_n == base || ip_n == base + size - 1))
		return false;
	return true;
}

// ---- shared low-level helpers --------------------------------------------

function mk_deps(D) {
	D = D ?? {};
	return {
		P: D.paths ?? PATHS,
		fs: D.fs ?? fsmod,
		uci: D.uci,
		ubus: D.ubus,
		uloop: D.uloop,
		sys: D.system ?? system,
		now: D.now ?? (() => time()),
		now_ms: D.now_ms ?? (() => {
			let c = clock(true);
			return c[0] * 1000 + int(c[1] / 1000000);
		}),
		sleep: D.sleep ?? sleep,
		uid: D.uid ?? 0
	};
}

function run_quiet(d, argv, timeout_ms) {
	let cmd = [ d.P.sh, '-c', RUN_QUIET_SH, 'sh' ];
	for (let a in argv)
		push(cmd, a);
	return d.sys(cmd, timeout_ms ?? 5000);
}

function atomic_write(d, path, text, mode) {
	let tmp = path + '.new';
	let f = d.fs.open(tmp, 'w', mode ?? 0600);
	if (!f)
		return false;
	let n = f.write(text);
	f.close();
	if (n != length(text)) {
		d.fs.unlink(tmp);
		return false;
	}
	d.fs.chmod(tmp, mode ?? 0600);
	if (d.fs.rename(tmp, path) !== true) {
		d.fs.unlink(tmp);
		return false;
	}
	return true;
}

function read_json_file(d, path, max_bytes) {
	let txt = d.fs.readfile(path, max_bytes ?? 65536);
	if (type(txt) != 'string')
		return null;
	try {
		return json(txt);
	} catch (e) {
		return null;
	}
}

function read_actions_cfg(d) {
	let c = d.uci();
	c.load(CONFIG);
	let s = c.get_all(CONFIG, 'actions') ?? {};
	return {
		capture_max_mb: v.int_in(s.capture_max_mb ?? DEFAULT_CAP_MB, 1, 32) ?? DEFAULT_CAP_MB,
		capture_per_hour: v.int_in(s.capture_per_hour ?? DEFAULT_PER_HOUR, 1, 60) ?? DEFAULT_PER_HOUR,
		capture_keep_min: v.int_in(s.capture_keep_min ?? DEFAULT_KEEP_MIN, 1, 60) ?? DEFAULT_KEEP_MIN,
		flush_conntrack: v.bool(s.flush_conntrack ?? '1') ?? true
	};
}

function router_macs(d) {
	let out = {};
	let entries = d.fs.lsdir(d.P.sys_net) ?? [];
	for (let name in entries) {
		if (!validate_ifname(name))
			continue;
		let raw = d.fs.readfile(d.P.sys_net + '/' + name + '/address', 64);
		if (type(raw) != 'string')
			continue;
		let m = v.mac(trim(raw));
		if (m && m != '00:00:00:00:00:00')
			out[m] = true;
	}
	return out;
}

function ap_macs(d) {
	let out = {};
	let data = read_json_file(d, d.P.aps_json, 131072);
	let list = (type(data) == 'array') ? data : ((type(data?.aps) == 'array') ? data.aps : []);
	for (let entry in list) {
		let m = v.mac(entry?.mac);
		if (m)
			out[m] = true;
	}
	return out;
}

function is_blockable_mac(d, raw) {
	let m = validate_unicast_mac(raw);
	if (!m)
		return null;
	if (exists(router_macs(d), m) || exists(ap_macs(d), m))
		return null;
	return m;
}

function lookup_device(d, mac) {
	if (!d.ubus)
		return null;
	let res = d.ubus.call('vantage.netd', 'device', { mac });
	if (type(res?.device) == 'object')
		return res.device;
	res = d.ubus.call('luci.vantage.addons', 'device', { mac });
	if (type(res?.device) == 'object')
		return res.device;
	return null;
}

function lease_file_path(d, dhcp_uci) {
	let f = null;
	dhcp_uci.foreach(DHCP_CONFIG, 'dnsmasq', (s) => {
		if (f == null && type(s.leasefile) == 'string' && length(s.leasefile))
			f = s.leasefile;
	});
	return f ?? d.P.dhcp_leases;
}

function split_words(val) {
	let out = [];
	if (type(val) == 'array') {
		for (let item in val) {
			if (type(item) == 'string')
				for (let w in split(trim(item), /\s+/))
					if (length(w))
						push(out, w);
		}
	} else if (type(val) == 'string') {
		for (let w in split(trim(val), /\s+/))
			if (length(w))
				push(out, w);
	}
	return out;
}

// ---- block / nftables -----------------------------------------------------

export function collect_wan_ifs(D) {
	let d = (D?.fs && D?.P) ? D : mk_deps(D);
	let c = d.uci();
	c.load('firewall');
	let nets = {}, devs = {};
	c.foreach('firewall', 'zone', (s) => {
		if (s.masq != '1' && s.masq !== true && s.masq !== 1)
			return;
		for (let n in split_words(s.network)) {
			let vn = validate_netname(n);
			if (vn)
				nets[vn] = true;
		}
		for (let dev in split_words(s.device)) {
			let vd = validate_ifname(dev);
			if (vd)
				devs[vd] = true;
		}
	});
	if (d.ubus) {
		for (let n in sort(keys(nets))) {
			let st = d.ubus.call('network.interface.' + n, 'status');
			// a tunnel over the port is known by netifd only while it is up:
			// its name is, so the block waits for it rather than follows it
			let tun = (index([ 'pppoe', 'pptp', 'l2tp' ], st?.proto) >= 0)
				? validate_ifname(st.proto + '-' + n) : null;
			if (tun)
				devs[tun] = true;
			let dev = validate_ifname(st?.l3_device ?? st?.device);
			if (dev)
				devs[dev] = true;
		}
	}
	return sort(keys(devs));
}

// "tcp/443" -> { proto, port }
function parse_allow_port(raw) {
	let m = match('' + (raw ?? ''), /^(tcp|udp)\/([0-9]{1,5})$/);
	let port = m ? v.int_in(m[2], 1, 65535) : null;
	return port ? { proto: m[1], port } : null;
}

export function collect_blocked_uci(D) {
	let d = (D?.fs && D?.P) ? D : mk_deps(D);
	let c = d.uci();
	c.load(CONFIG);
	let seen = {}, rows = [];
	c.foreach(CONFIG, 'block', (s) => {
		if (length(rows) >= MAX_BLOCKED)
			return;
		let m = is_blockable_mac(d, s.mac);
		if (!m || exists(seen, m))
			return;
		// a note we would not accept must not leave the device unblocked
		let note = validate_note(s.note ?? '') ?? '';
		let since = v.int_in(s.since ?? 0, 0, 2147483647) ?? 0;
		seen[m] = true;
		let row = { sec: s['.name'], mac: m, note, since };
		let allow = [];
		for (let raw in split_words(s.allow_port)) {
			let a = parse_allow_port(raw);
			if (a && length(allow) < 8)
				push(allow, a);
		}
		if (length(allow))
			row.allow = allow;
		push(rows, row);
	});
	return rows;
}

// allow (optional): { rules: [ { mac, proto, port } ], ips: [ ipv4 ] }. These
// devices may still reach the addresses in set allow4 on the given ports; dnsmasq
// fills the set (config ipset in /etc/config/dhcp), ips carries it over a rebuild.
export function generate_nft_script(macs, wan_ifs, allow) {
	let valid_macs = [], seen_m = {};
	for (let raw in (macs ?? [])) {
		let m = validate_unicast_mac(raw);
		if (!m || exists(seen_m, m))
			continue;
		seen_m[m] = true;
		push(valid_macs, m);
		if (length(valid_macs) >= MAX_BLOCKED)
			break;
	}

	let valid_wans = [], seen_w = {};
	for (let raw in (wan_ifs ?? [])) {
		let w = validate_ifname(raw);
		if (!w || exists(seen_w, w))
			continue;
		seen_w[w] = true;
		push(valid_wans, '"' + w + '"');
	}

	let allow_rules = '';
	for (let a in (allow?.rules ?? [])) {
		let m = validate_unicast_mac(a?.mac), p = parse_allow_port(a?.proto + '/' + a?.port);
		if (m && p)
			allow_rules += '\t\toifname @wan_ifs ether saddr ' + m + ' ip daddr @allow4 ' +
				p.proto + ' dport ' + p.port + ' counter accept\n';
	}
	let allow_ips = {};
	for (let raw in (allow?.ips ?? [])) {
		let ip = v.ipv4(raw);
		if (ip && length(allow_ips) < 512)
			allow_ips[ip] = true;
	}

	let out = 'table inet vantage_block\n';
	out += 'delete table inet vantage_block\n';
	out += 'table inet vantage_block {\n';
	out += '\tset macs {\n';
	out += '\t\ttype ether_addr\n';
	out += '\t\tcounter\n';
	if (length(valid_macs))
		out += '\t\telements = { ' + join(', ', valid_macs) + ' }\n';
	out += '\t}\n';
	out += '\tset wan_ifs {\n';
	out += '\t\ttype ifname\n';
	if (length(valid_wans))
		out += '\t\telements = { ' + join(', ', valid_wans) + ' }\n';
	out += '\t}\n';
	if (length(allow_rules)) {
		out += '\tset allow4 {\n\t\ttype ipv4_addr\n\t\tsize 1024\n';
		if (length(allow_ips))
			out += '\t\telements = { ' + join(', ', keys(allow_ips)) + ' }\n';
		out += '\t}\n';
	}
	out += '\tchain block_out {\n';
	out += '\t\ttype filter hook forward priority filter - 5; policy accept;\n';
	out += allow_rules;
	out += '\t\toifname @wan_ifs ether saddr @macs counter reject with icmpx admin-prohibited\n';
	out += '\t}\n';
	out += '}\n';
	return out;
}

export function parse_nft_counters(text) {
	let hits = {};
	if (type(text) != 'string' || !length(text))
		return hits;
	let doc = null;
	try { doc = json(text); } catch (e) { return hits; }
	for (let item in (doc?.nftables ?? [])) {
		let elems = item?.set?.elem;
		if (type(elems) != 'array')
			continue;
		for (let el in elems) {
			let val = (type(el) == 'object') ? el.elem?.val : el;
			let mac = v.mac(val);
			if (!mac)
				continue;
			let pkts = el?.elem?.counter?.packets;
			if (type(pkts) == 'int' && pkts >= 0)
				hits[mac] = pkts;
		}
	}
	return hits;
}

function table_status(d) {
	if (!d.fs.access(d.P.nft, 'x'))
		return 'missing';
	let rc = run_quiet(d, [ d.P.nft, 'list', 'table', 'inet', 'vantage_block' ], 5000);
	return (rc == 0) ? 'ok' : 'missing';
}

// the strings of one of the table's sets; name: a constant
function current_set(d, name) {
	let p = d.fs.popen(d.P.nft + ' -j list set inet vantage_block ' + name + ' 2>/dev/null', 'r');
	if (!p)
		return [];
	let txt = p.read('all'), doc = null;
	p.close();
	try { doc = json(txt); } catch (e) { return []; }
	for (let item in (doc?.nftables ?? []))
		if (type(item?.set?.elem) == 'array')
			return filter(item.set.elem, (e) => type(e) == 'string');
	return [];
}

function current_allow_ips(d) {
	return current_set(d, 'allow4');
}

function current_wan_ifs(d) {
	return current_set(d, 'wan_ifs');
}

function device_ips(d, mac) {
	let seen = {}, out = [];
	let dev = lookup_device(d, mac);
	if (dev) {
		for (let a in (dev.ip4 ?? [])) {
			let ip = v.ipv4(a);
			if (ip && !exists(seen, ip)) { seen[ip] = true; push(out, ip); }
		}
		for (let a in (dev.ip6 ?? [])) {
			let ip = v.ipv6(a);
			if (ip && !exists(seen, ip)) { seen[ip] = true; push(out, ip); }
		}
	}
	let c = d.uci();
	c.load(DHCP_CONFIG);
	let lf = lease_file_path(d, c);
	let txt = d.fs.readfile(lf, 1048576);
	if (type(txt) == 'string') {
		for (let line in split(txt, '\n')) {
			let f = split(line, ' ');
			if (length(f) < 3)
				continue;
			if (v.mac(f[1]) == mac) {
				let ip = v.ipv4(f[2]);
				if (ip && !exists(seen, ip)) { seen[ip] = true; push(out, ip); }
			}
		}
	}
	return out;
}

function flush_conntrack(d, mac) {
	let cfg = read_actions_cfg(d);
	if (!cfg.flush_conntrack || !d.fs.access(d.P.conntrack, 'x'))
		return;
	// opened by the device, then those opened to it (a forwarded port): the
	// flow offload carries either past the block's chain until it ends
	for (let addr in device_ips(d, mac))
		for (let side in [ '-s', '-r' ])
			run_quiet(d, [ d.P.conntrack, '-D', side, addr ], 5000);
}

export function block_apply(action, D) {
	let d = mk_deps(D);
	if (!d.fs.access(d.P.nft, 'x'))
		return false;
	if (action == 'stop') {
		run_quiet(d, [ d.P.nft, 'delete', 'table', 'inet', 'vantage_block' ], 5000);
		return true;
	}
	let rows = collect_blocked_uci(d);
	let macs = map(rows, (r) => r.mac);
	let wans = collect_wan_ifs(d);
	let rules = [];
	for (let row in rows)
		for (let a in (row.allow ?? []))
			push(rules, { mac: row.mac, proto: a.proto, port: a.port });
	let had = current_wan_ifs(d);
	let script = generate_nft_script(macs, wans,
		length(rules) ? { rules, ips: current_allow_ips(d) } : null);
	let p = d.fs.popen(d.P.nft + ' -f - >/dev/null 2>&1', 'w');
	if (!p)
		return false;
	p.write(script);
	let rc = p.close();
	if (rc != 0)
		return false;
	// the block's chain never sees what is offloaded already: what blocked
	// devices opened while it was not there (boot), or did not name this WAN
	if (action == 'start' && length(filter(wans, (w) => index(had, w) < 0)))
		for (let m in macs)
			flush_conntrack(d, m);
	return true;
}

// ---- capture helpers ------------------------------------------------------

function cap_dir_ok(d) {
	let st = d.fs.lstat(d.P.cap_dir);
	if (!st) {
		d.fs.mkdir(d.P.cap_dir, 0700);
		st = d.fs.lstat(d.P.cap_dir);
	}
	return st?.type == 'directory' && st.uid === d.uid && !(st.mode & 0077);
}

function gen_cap_id(d) {
	let f = d.fs.open(d.P.urandom, 'r');
	if (!f)
		return null;
	let raw = f.read(8);
	f.close();
	if (type(raw) != 'string' || length(raw) != 8)
		return null;
	let out = '';
	for (let i = 0; i < 8; i++)
		out += sprintf('%02x', ord(raw, i));
	return out;
}

function pid_alive(d, pid) {
	if (type(pid) != 'int' || pid <= 1)
		return false;
	return d.fs.access(d.P.proc + '/' + pid) ? true : false;
}

function prune_old_captures(d, keep_id) {
	for (let name in (d.fs.lsdir(d.P.cap_dir) ?? [])) {
		let m = match(name, /^([a-f0-9]{16})\.(pcap|req|state|stop)$/);
		if (m && m[1] != keep_id)
			d.fs.unlink(d.P.cap_dir + '/' + name);
	}
}

export function count_pcap_packets(d, path) {
	let f = d.fs.open(path, 'r');
	if (!f)
		return null;
	let gh = f.read(24);
	if (type(gh) != 'string' || length(gh) < 24) {
		f.close();
		return null;
	}
	let b0 = ord(gh, 0), b1 = ord(gh, 1), b2 = ord(gh, 2), b3 = ord(gh, 3);
	let le = (b0 == 0xd4 && b1 == 0xc3 && (b2 == 0xb2 || b2 == 0x3c) && b3 == 0xa1);
	let be = (b0 == 0xa1 && (b1 == 0xb2 || b1 == 0x3c) && b2 == 0xc3 && b3 == 0xd4);
	if (!le && !be) {
		f.close();
		return null;
	}
	let count = 0;
	while (count < 250000) {
		let rh = f.read(16);
		if (type(rh) != 'string' || length(rh) < 16)
			break;
		let incl;
		if (le)
			incl = ord(rh, 8) + ord(rh, 9) * 256 + ord(rh, 10) * 65536 + ord(rh, 11) * 16777216;
		else
			incl = ord(rh, 11) + ord(rh, 10) * 256 + ord(rh, 9) * 65536 + ord(rh, 8) * 16777216;
		if (incl < 0 || incl > 262144)
			break;
		if (incl > 0 && f.seek(incl, 1) !== true)
			break;
		count++;
	}
	f.close();
	return count;
}

function tcpdump_bin(d) {
	if (d.fs.access(d.P.tcpdump, 'x'))
		return d.P.tcpdump;
	if (d.P.tcpdump == '/usr/sbin/tcpdump' && d.fs.access('/usr/bin/tcpdump', 'x'))
		return '/usr/bin/tcpdump';
	return null;
}

export function capture_worker(id, D) {
	let d = mk_deps(D);
	let vid = validate_cap_id(id);
	if (!vid || !cap_dir_ok(d))
		return 1;

	let req_path = d.P.cap_dir + '/' + vid + '.req';
	let state_path = d.P.cap_dir + '/' + vid + '.state';
	let stop_path = d.P.cap_dir + '/' + vid + '.stop';
	let pcap_path = d.P.cap_dir + '/' + vid + '.pcap';
	let active_path = d.P.cap_dir + '/active.json';

	let write_state = (obj) => atomic_write(d, state_path, sprintf('%J\n', obj), 0600);
	let write_active = (obj) => atomic_write(d, active_path, sprintf('%J\n', obj), 0600);

	let req = read_json_file(d, req_path, 4096);
	let mac = validate_unicast_mac(req?.mac);
	let bridge = validate_ifname(req?.bridge);
	let seconds = v.int_in(req?.seconds, 10, 60);
	let max_bytes = v.int_in(req?.max_bytes, 1024, 32 * 1024 * 1024);
	let keep_s = v.int_in(req?.keep_s, 1, 3600);
	if (!mac || !bridge || seconds == null || max_bytes == null || keep_s == null) {
		write_state({ state: 'error', bytes: 0, left_s: 0, error: 'invalid' });
		return 1;
	}

	let poll_ms = D?.poll_ms ?? 500;
	let keep_poll_ms = D?.keep_poll_ms ?? 5000;
	let start_ms = d.now_ms();
	let stop_reason = null;
	let exiting = false;
	let proc = null;
	let poll_timer = null;
	let keep_timer = null;
	let term_sent = false;

	let cleanup_all = () => {
		d.fs.unlink(pcap_path);
		d.fs.unlink(req_path);
		d.fs.unlink(stop_path);
		d.fs.unlink(state_path);
	};

	let send_term = (reason) => {
		if (!stop_reason)
			stop_reason = reason;
		if (!term_sent && proc) {
			term_sent = true;
			let pid = proc.pid();
			if (pid > 1)
				run_quiet(d, [ d.P.kill, '' + pid ], 2000);
		}
	};

	let on_exit = (code) => {
		if (exiting)
			return;
		exiting = true;
		if (poll_timer)
			poll_timer.cancel();

		if (stop_reason == 'discarded') {
			cleanup_all();
			d.uloop.end();
			return;
		}

		let st = d.fs.lstat(pcap_path);
		let bytes = st ? st.size : 0;
		if (st)
			d.fs.chmod(pcap_path, 0600);

		let state, err = null;
		if (stop_reason == 'stopped_cap' || bytes >= max_bytes)
			state = 'stopped_cap';
		else if (stop_reason == 'done' || code == 0)
			state = 'done';
		else {
			state = 'error';
			err = 'tcpdump_failed';
		}

		let packets = st ? count_pcap_packets(d, pcap_path) : null;
		let fin = { state, bytes, left_s: 0, finished_at: d.now() };
		if (packets != null)
			fin.packets = packets;
		if (err)
			fin.error = err;
		write_state(fin);
		write_active({ id: vid, state, finished_at: fin.finished_at });

		let fin_ms = d.now_ms();
		let keep_tick = () => {
			if (!d.fs.access(pcap_path) || !d.fs.access(req_path)) {
				cleanup_all();
				d.uloop.end();
				return;
			}
			if (d.now_ms() - fin_ms >= keep_s * 1000) {
				cleanup_all();
				d.uloop.end();
				return;
			}
			keep_timer.set(keep_poll_ms);
		};
		keep_timer = d.uloop.timer(keep_poll_ms, keep_tick);
	};

	let argv = [ '-i', bridge, '-U', '-s', '0', '-w', pcap_path, '-c', TCPDUMP_MAX_PACKETS, 'ether', 'host', mac ];
	d.uloop.init();
	let td = tcpdump_bin(d);
	proc = td ? d.uloop.process(td, argv, {}, on_exit) : null;
	if (!proc) {
		write_state({ state: 'error', bytes: 0, left_s: 0, error: 'no_tcpdump' });
		write_active({ id: vid, state: 'error', finished_at: d.now() });
		return 1;
	}

	write_state({ state: 'running', bytes: 0, left_s: seconds, pid: proc.pid(), started_at: req.started_at ?? d.now() });

	let tick = () => {
		if (exiting)
			return;
		let st = d.fs.lstat(pcap_path);
		let bytes = st ? st.size : 0;
		if (st)
			d.fs.chmod(pcap_path, 0600);

		let elapsed_ms = d.now_ms() - start_ms;
		let left_s = max(0, seconds - int(elapsed_ms / 1000));

		if (!d.fs.access(req_path))
			send_term('discarded');
		else if (bytes >= max_bytes)
			send_term('stopped_cap');
		else if (d.fs.access(stop_path))
			send_term('done');
		else if (elapsed_ms >= seconds * 1000)
			send_term('done');

		if (!exiting) {
			write_state({ state: 'running', bytes, left_s, pid: proc.pid(), started_at: req.started_at ?? d.now() });
			poll_timer.set(poll_ms);
		}
	};

	poll_timer = d.uloop.timer(poll_ms, tick);
	d.uloop.run();
	return 0;
}

// ---- DHCP name helpers ----------------------------------------------------

function macs_of_host(s) {
	let out = [];
	for (let w in split_words(s?.mac)) {
		let m = v.mac(w);
		if (m)
			push(out, m);
	}
	return out;
}

function find_host_sections(c, mac) {
	let matches = [];
	c.foreach(DHCP_CONFIG, 'host', (s) => {
		let list = macs_of_host(s);
		if (index(list, mac) >= 0)
			push(matches, { sec: s['.name'], macs: list, name: s.name, ip: s.ip, ours: s.vantage_addons == '1' && length(list) == 1 });
	});
	return matches;
}

function name_taken(d, c, mac, label) {
	let taken = false;
	c.foreach(DHCP_CONFIG, 'host', (s) => {
		let list = macs_of_host(s);
		if (index(list, mac) >= 0)
			return;
		if (type(s.name) == 'string' && lc(s.name) == label) {
			taken = true;
			return false;
		}
	});
	if (taken)
		return true;

	let lf = lease_file_path(d, c);
	let txt = d.fs.readfile(lf, 1048576);
	if (type(txt) == 'string') {
		for (let line in split(txt, '\n')) {
			let f = split(line, ' ');
			if (length(f) < 4 || f[3] == '*')
				continue;
			let lmac = v.mac(f[1]);
			if (lmac && lmac != mac && lc(f[3]) == label)
				return true;
		}
	}
	return false;
}

function ip_taken(c, mac, ipv4) {
	let taken = false;
	c.foreach(DHCP_CONFIG, 'host', (s) => {
		let list = macs_of_host(s);
		if (index(list, mac) >= 0)
			return;
		if (v.ipv4(s.ip) == ipv4) {
			taken = true;
			return false;
		}
	});
	return taken;
}

function dhcp_enabled_nets(c) {
	let nets = {};
	c.foreach(DHCP_CONFIG, 'dhcp', (s) => {
		if (s.ignore == '1')
			return;
		let iface = validate_netname(s.interface ?? s['.name']);
		if (iface)
			nets[iface] = true;
	});
	return nets;
}

function ip_in_device_dhcp_subnet(d, dhcp_uci, mac, ipv4) {
	let nets = dhcp_enabled_nets(dhcp_uci);
	if (!length(keys(nets)))
		return false;

	let dev = lookup_device(d, mac);
	let target_nets = [];
	if (dev?.net) {
		let vn = validate_netname(dev.net);
		if (!vn || !exists(nets, vn))
			return false;
		push(target_nets, vn);
	} else {
		target_nets = sort(keys(nets));
	}

	if (d.ubus) {
		for (let n in target_nets) {
			let st = d.ubus.call('network.interface.' + n, 'status');
			for (let addr in (st?.['ipv4-address'] ?? [])) {
				if (ipv4_in_cidr(ipv4, addr?.address, addr?.mask))
					return true;
			}
		}
	}

	// Fallback to uci network.<net> ipaddr/netmask if ubus status had none
	let nc = d.uci();
	nc.load('network');
	for (let n in target_nets) {
		let s = nc.get_all('network', n);
		if (!s)
			continue;
		let ipaddr = type(s.ipaddr) == 'array' ? s.ipaddr[0] : s.ipaddr;
		if (type(ipaddr) != 'string')
			continue;
		let parts = split(ipaddr, '/');
		let base = v.ipv4(parts[0]);
		let bits = null;
		if (length(parts) == 2)
			bits = v.int_in(parts[1], 1, 32);
		else if (type(s.netmask) == 'string') {
			let m = ip4_to_int(s.netmask);
			if (m != null) {
				let b = 0;
				for (let bit = 31; bit >= 0; bit--) {
					if ((m & (1 << bit)) != 0)
						b++;
					else
						break;
				}
				bits = b;
			}
		}
		if (base && bits != null && ipv4_in_cidr(ipv4, base, bits))
			return true;
	}
	return false;
}

// ---- rpcd plugin methods --------------------------------------------------

export function create(D) {
	let d = mk_deps(D);

	function caps() {
		return {
			v: 1,
			nft: d.fs.access(d.P.nft, 'x') ? true : false,
			conntrack: d.fs.access(d.P.conntrack, 'x') ? true : false,
			tcpdump: tcpdump_bin(d) ? true : false,
			table: table_status(d)
		};
	}

	function blocked() {
		let uci_rows = collect_blocked_uci(d);
		let hits = {};
		if (d.fs.access(d.P.nft, 'x')) {
			let p = d.fs.popen(d.P.nft + ' -j list set inet vantage_block macs 2>/dev/null', 'r');
			if (p) {
				let txt = p.read('all');
				p.close();
				hits = parse_nft_counters(txt);
			}
		}
		let rows = [];
		for (let r in uci_rows) {
			let row = { mac: r.mac, note: r.note, since: r.since };
			if (exists(hits, r.mac))
				row.hits = hits[r.mac];
			push(rows, row);
		}
		return { v: 1, rows, total: length(rows) };
	}

	function block(args) {
		let mac = is_blockable_mac(d, args?.mac);
		let note = validate_note(args?.note ?? '');
		if (!mac || note == null)
			return { error: 'invalid' };
		if (!d.fs.access(d.P.nft, 'x'))
			return { error: 'unavailable' };

		let c = d.uci();
		c.load(CONFIG);
		let existing = null, count = 0;
		c.foreach(CONFIG, 'block', (s) => {
			count++;
			if (v.mac(s.mac) == mac && existing == null)
				existing = s['.name'];
		});

		let sec = existing ?? ('block_' + replace(mac, ':', ''));
		if (!existing) {
			if (count >= MAX_BLOCKED)
				return { error: 'too_large' };
			c.set(CONFIG, sec, 'block');
			c.set(CONFIG, sec, 'mac', mac);
			c.set(CONFIG, sec, 'since', '' + d.now());
			c.set(CONFIG, sec, 'note', note);
		} else if (args?.note != null) {
			c.set(CONFIG, sec, 'note', note);
		}
		if (c.commit(CONFIG) === false)
			return { error: 'unavailable' };

		let tbl = table_status(d);
		if (tbl == 'missing') {
			if (!block_apply('start', d))
				return { error: 'unavailable' };
		} else {
			let rc = run_quiet(d, [ d.P.nft, 'add', 'element', 'inet', 'vantage_block', 'macs', '{', mac, '}' ], 5000);
			if (rc != 0)
				return { error: 'unavailable' };
		}

		flush_conntrack(d, mac);
		return { ok: true };
	}

	function unblock(args) {
		let mac = validate_unicast_mac(args?.mac);
		if (!mac)
			return { error: 'invalid' };

		let c = d.uci();
		c.load(CONFIG);
		let del_secs = [];
		c.foreach(CONFIG, 'block', (s) => {
			if (v.mac(s.mac) == mac)
				push(del_secs, s['.name']);
		});
		if (length(del_secs)) {
			for (let sec in del_secs)
				c.delete(CONFIG, sec);
			if (c.commit(CONFIG) === false)
				return { error: 'unavailable' };
		}

		if (d.fs.access(d.P.nft, 'x') && table_status(d) == 'ok')
			run_quiet(d, [ d.P.nft, 'delete', 'element', 'inet', 'vantage_block', 'macs', '{', mac, '}' ], 5000);

		return { ok: true };
	}

	function reapply() {
		run_quiet(d, [ d.P.initd_block, 'restart' ], 15000);
		let tbl = table_status(d);
		return { ok: (tbl == 'ok'), table: tbl };
	}

	function capture_start(args) {
		let mac = validate_unicast_mac(args?.mac);
		let seconds = v.int_in(args?.seconds ?? 30, 10, 60);
		if (!mac || seconds == null || index([ 10, 30, 60 ], seconds) < 0)
			return { error: 'invalid' };

		if (!tcpdump_bin(d))
			return { error: 'no_tcpdump' };

		let dev = lookup_device(d, mac);
		let net = validate_netname(dev?.net);
		if (!net || !d.ubus)
			return { error: 'not_found' };
		let iface_st = d.ubus.call('network.interface.' + net, 'status');
		let bridge = validate_ifname(iface_st?.l3_device ?? iface_st?.device);
		if (!bridge)
			return { error: 'not_found' };

		if (!cap_dir_ok(d))
			return { error: 'unavailable' };

		let lock = d.fs.open(d.P.cap_dir + '/lock', 'a', 0600);
		if (!lock || lock.lock('xn') !== true) {
			if (lock)
				lock.close();
			return { error: 'busy' };
		}

		let now = d.now();
		let active = read_json_file(d, d.P.cap_dir + '/active.json', 4096);
		if (active?.id && validate_cap_id(active.id)) {
			let cur = read_json_file(d, d.P.cap_dir + '/' + active.id + '.state', 4096);
			if (cur?.state == 'running' && (pid_alive(d, cur.pid) || (now - (cur.started_at ?? 0) < (active.seconds ?? 60) + 5))) {
				lock.close();
				return { error: 'busy' };
			}
		}

		let cfg = read_actions_cfg(d);
		let rate_path = d.P.cap_dir + '/rate.json';
		let rate_raw = read_json_file(d, rate_path, 16384);
		let recent = [];
		if (type(rate_raw) == 'array') {
			for (let ts in rate_raw) {
				if (type(ts) == 'int' && ts > now - 3600 && ts <= now)
					push(recent, ts);
			}
		}
		if (length(recent) >= cfg.capture_per_hour) {
			lock.close();
			return { error: 'rate' };
		}

		let id = gen_cap_id(d);
		if (!id) {
			lock.close();
			return { error: 'unavailable' };
		}

		prune_old_captures(d, id);

		let req = {
			id,
			mac,
			bridge,
			seconds,
			max_bytes: cfg.capture_max_mb * 1024 * 1024,
			keep_s: cfg.capture_keep_min * 60,
			started_at: now
		};
		if (!atomic_write(d, d.P.cap_dir + '/' + id + '.req', sprintf('%J\n', req), 0600) ||
			!atomic_write(d, d.P.cap_dir + '/' + id + '.state', sprintf('%J\n', { state: 'running', bytes: 0, left_s: seconds, started_at: now }), 0600) ||
			!atomic_write(d, d.P.cap_dir + '/active.json', sprintf('%J\n', { id, started_at: now, seconds }), 0600)) {
			lock.close();
			return { error: 'unavailable' };
		}

		push(recent, now);
		atomic_write(d, rate_path, sprintf('%J\n', recent), 0600);
		lock.close();

		let rc = d.sys([ d.P.sh, '-c', LAUNCH_DETACHED_SH, 'sh', d.P.start_stop_daemon, '-b', '-S', '-x', d.P.worker, '--', id ], 5000);
		if (rc !== 0) {
			atomic_write(d, d.P.cap_dir + '/' + id + '.state', sprintf('%J\n', { state: 'error', bytes: 0, left_s: 0, error: 'launch_failed' }), 0600);
			return { error: 'unavailable' };
		}

		return { id };
	}

	function capture_status(args) {
		let id = validate_cap_id(args?.id);
		if (!id)
			return { error: 'invalid' };
		let st = read_json_file(d, d.P.cap_dir + '/' + id + '.state', 4096);
		if (type(st) != 'object' || type(st.state) != 'string')
			return { error: 'not_found' };

		let out = {
			state: st.state,
			bytes: (type(st.bytes) == 'int' && st.bytes >= 0) ? st.bytes : 0,
			left_s: (type(st.left_s) == 'int' && st.left_s >= 0) ? st.left_s : 0
		};
		if (st.state == 'running') {
			let fst = d.fs.lstat(d.P.cap_dir + '/' + id + '.pcap');
			if (fst && fst.size >= 0)
				out.bytes = fst.size;
		}
		if (type(st.packets) == 'int' && st.packets >= 0)
			out.packets = st.packets;
		if (type(st.error) == 'string')
			out.error = st.error;
		return out;
	}

	function capture_stop(args) {
		let id = validate_cap_id(args?.id);
		if (!id)
			return { error: 'invalid' };
		let state_path = d.P.cap_dir + '/' + id + '.state';
		let st = read_json_file(d, state_path, 4096);
		if (type(st) != 'object')
			return { error: 'not_found' };
		atomic_write(d, d.P.cap_dir + '/' + id + '.stop', '1\n', 0600);
		return { ok: true };
	}

	function capture_discard(args) {
		let id = validate_cap_id(args?.id);
		if (!id)
			return { error: 'invalid' };
		d.fs.unlink(d.P.cap_dir + '/' + id + '.pcap');
		d.fs.unlink(d.P.cap_dir + '/' + id + '.req');
		d.fs.unlink(d.P.cap_dir + '/' + id + '.stop');
		d.fs.unlink(d.P.cap_dir + '/' + id + '.state');
		let active = read_json_file(d, d.P.cap_dir + '/active.json', 4096);
		if (active?.id == id)
			d.fs.unlink(d.P.cap_dir + '/active.json');
		return { ok: true };
	}

	function dhcp_name_get(args) {
		let mac = validate_unicast_mac(args?.mac);
		if (!mac)
			return { error: 'invalid' };
		let c = d.uci();
		c.load(DHCP_CONFIG);
		let matches = find_host_sections(c, mac);
		if (!length(matches))
			return { ours: true };
		let all_ours = true;
		for (let m in matches)
			if (!m.ours)
				all_ours = false;
		let first = matches[0];
		let out = { ours: all_ours };
		if (type(first.name) == 'string' && length(first.name))
			out.name = first.name;
		if (type(first.ip) == 'string' && length(first.ip))
			out.ip = first.ip;
		return out;
	}

	function dhcp_name_set(args) {
		let mac = validate_unicast_mac(args?.mac);
		let label = v.label(args?.name);
		let raw_ip = args?.ip;
		let has_ip = (raw_ip != null && raw_ip != '');
		let ipv4 = has_ip ? v.ipv4(raw_ip) : null;
		if (!mac || !label || (has_ip && !ipv4))
			return { error: 'invalid' };

		let c = d.uci();
		c.load(DHCP_CONFIG);
		let matches = find_host_sections(c, mac);
		for (let m in matches)
			if (!m.ours)
				return { error: 'not_ours' };

		if (name_taken(d, c, mac, label))
			return { error: 'taken' };

		if (ipv4) {
			if (ip_taken(c, mac, ipv4))
				return { error: 'taken' };
			if (!ip_in_device_dhcp_subnet(d, c, mac, ipv4))
				return { error: 'invalid' };
		}

		let sec = length(matches) ? matches[0].sec : ('vantage_' + replace(mac, ':', ''));
		if (!length(matches))
			c.set(DHCP_CONFIG, sec, 'host');
		c.set(DHCP_CONFIG, sec, 'vantage_addons', '1');
		c.set(DHCP_CONFIG, sec, 'mac', mac);
		c.set(DHCP_CONFIG, sec, 'name', label);
		if (ipv4)
			c.set(DHCP_CONFIG, sec, 'ip', ipv4);
		else
			c.delete(DHCP_CONFIG, sec, 'ip');

		if (c.commit(DHCP_CONFIG) === false)
			return { error: 'unavailable' };

		run_quiet(d, [ d.P.initd_dnsmasq, 'reload' ], 15000);
		return { ok: true };
	}

	function dhcp_name_clear(args) {
		let mac = validate_unicast_mac(args?.mac);
		if (!mac)
			return { error: 'invalid' };

		let c = d.uci();
		c.load(DHCP_CONFIG);
		let matches = find_host_sections(c, mac);
		for (let m in matches)
			if (!m.ours)
				return { error: 'not_ours' };
		if (!length(matches))
			return { ok: true };

		for (let m in matches)
			c.delete(DHCP_CONFIG, m.sec);
		if (c.commit(DHCP_CONFIG) === false)
			return { error: 'unavailable' };

		run_quiet(d, [ d.P.initd_dnsmasq, 'reload' ], 15000);
		return { ok: true };
	}

	return {
		caps,
		blocked,
		block,
		unblock,
		reapply,
		capture_start,
		capture_status,
		capture_stop,
		capture_discard,
		dhcp_name_get,
		dhcp_name_set,
		dhcp_name_clear
	};
}
