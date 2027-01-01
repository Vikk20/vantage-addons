// vantage-addons-common: the vantage-netd service. Keeps the device
// identity table, the DNS name cache and the connection sampler for the
// add-on modules it loads (/usr/share/ucode/vantage/addons/mod/*.uc), and
// runs the off-router sync. /usr/libexec/vantage-addons/netd calls
// start() with the real ubus, uloop, uci and rtnl; the tests call it with
// stand-ins.
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Published objects:
//   luci.vantage.addons  services, service, device, devices   (browser, ACL groups)
//   luci.vantage.sync    status and the setup/admin methods   (browser, ACL groups)
//   vantage.netd         status, devices, device, sync_now, flush (internal: no group grants it)
//   + what each loaded module publishes (luci.vantage.flows, luci.vantage.geo)
//
// Programs started (pinned in tests/acl-policy.test.js):
//   /usr/libexec/vantage-addons/sync-ssh (the only one that starts dbclient,
//     dropbearkey, gzip and sha256sum), /usr/sbin/conntrack -E and -L,
//   /sbin/logread, /etc/init.d/vantage-perfd|vantage-wifid start|stop.

'use strict';

import * as fs from 'fs';
import * as v from 'vantage.addons.validate';
import * as identity from 'vantage.addons.identity';
import * as budget from 'vantage.addons.budget';
import * as syncs from 'vantage.addons.sync';
import * as ct from 'vantage.addons.conntrack';
import * as dn from 'vantage.addons.dnsnames';

export const PATHS = {
	run: '/var/run/vantage-netd',
	sync_run: '/var/run/vantage-sync',
	etc: '/etc/vantage-addons',
	mods: '/usr/share/ucode/vantage/addons/mod',
	addons: '/usr/share/vantage-addons/addons.d',
	oui: identity.DEFAULT_OUI,
	conntrack_table: '/proc/net/nf_conntrack',
	conntrack: '/usr/sbin/conntrack',
	logread: '/sbin/logread',
	sh: '/bin/sh',
	sync_ssh: '/usr/libexec/vantage-addons/sync-ssh',
	initd: '/etc/init.d/'
};

const CONFIG = 'vantage_addons';
const ID_FAST_S = 10;
const ID_IDLE_S = 60;
const SYNC_TICK_S = 60;
const FLUSH_BUDGET_MS = 10000;
const LEASES_MAX = 1024 * 1024;
const SERVICES = [ 'perf', 'wifi' ];          // daemons switched from here (04-perf 7.2)
const MAX_DEVICES = 512;
const EV_PENDING_MAX = 5000;
const EV_BUSY_PCT = 15;       // of one core: more and the table reads alone must do
const FOCUS_LINES = 1000;

export function start(D) {
	const P = D.paths ?? PATHS;
	const ubus = D.ubus, uloop = D.uloop;
	let log = D.log ?? ((m) => warn('vantage-netd: ' + m + '\n'));
	let now = D.now ?? (() => time());

	let st = {
		cfg: null, viewed: {}, mods: {}, objects: {}, net: null,
		id_job: budget.job('identity', ID_IDLE_S * 1000, ID_FAST_S * 1000),
		ct_job: null, sampler: null, ct_timer: null, ct_wants: [], ev_pending: [], ev_flush: null, ct_fh: null, deliver_ms: 0, focus_next: 0,
		dns: null, dns_cfg: null, dns_timer: null, dns_state: { state: 'off' },
		events: 'off', ev: null
	};

	fs.mkdir(P.run, 0700);
	fs.chmod(P.run, 0700);

	// ---- configuration --------------------------------------------------

	function default_id() {
		let h = lc(trim(fs.readfile('/proc/sys/kernel/hostname', 256) ?? ''));
		let out = '';
		for (let i = 0; i < length(h) && length(out) < 32; i++) {
			let ch = substr(h, i, 1);
			out += (v.ident(ch) ? ch : '-');
		}
		return v.ident(out) ?? 'router';
	}

	function load_cfg() {
		let c = D.uci();
		c.load(CONFIG);
		let sy = c.get_all(CONFIG, 'sync') ?? {}, co = c.get_all(CONFIG, 'common') ?? {};
		st.cfg = {
			viewer_ttl: v.int_in(co.viewer_ttl ?? '60', 10, 3600) ?? 60,
			low_power: v.oneof(co.low_power ?? 'auto', [ 'auto', '0', '1' ]) ?? 'auto',
			sync: {
				enabled: sy.enabled == '1',
				host: v.host(sy.host ?? ''),
				port: v.int_in(sy.port ?? '22', 1, 65535) ?? 22,
				user: v.user(sy.user ?? 'vantage-sync') ?? 'vantage-sync',
				router_id: v.ident(sy.router_id ?? '') ?? default_id(),
				interval: v.int_in(sy.interval ?? '1800', 900, 7200) ?? 1800
			}
		};
		return c;
	}


	// Vantage's Low-power router option, unless ours says otherwise
	function low_power() {
		if (st.cfg.low_power != 'auto')
			return st.cfg.low_power == '1';
		let c = D.uci();
		c.load('vantage_theme');
		return (c.get('vantage_theme', 'main', 'low_power') ?? c.get('vantage_theme', 'theme', 'low_power')) == '1';
	}

	// a viewer: a call to a read method within viewer_ttl seconds
	function viewing(kind) {
		let t = now(), ttl = st.cfg.viewer_ttl;
		if (kind != null)
			return st.viewed[kind] != null && t - st.viewed[kind] < ttl;
		for (let k, at in st.viewed)
			if (t - at < ttl)
				return true;
		return false;
	}

	function viewer(kind) {
		let was = (kind == 'flows' || kind == 'geo') && viewing(kind);
		// the first look after a while: who is where is up to a minute old,
		// and what the access points know much older
		if (!viewing())
			st.id_timer?.set?.(50);
		st.viewed[kind ?? 'any'] = now();
		if ((kind == 'flows' || kind == 'geo') && !was && st.ct_timer)
			st.ct_timer.set(50);
	}

	// ---- identity ------------------------------------------------------

	let ids = null;

	function by_ip(ip) {
		return identity.by_ip(ids, ip);
	}

	ids = identity.create({ oui: P.oui });

	// ---- network: LAN devices, the router's addresses, egress ----------

	function v4int(a) {
		return (a[0] << 24) | (a[1] << 16) | (a[2] << 8) | a[3];
	}

	function net_scan() {
		let dump = ubus.call('network.interface', 'dump') ?? {};
		let c = D.uci();
		c.load('firewall');
		let lan_nets = {}, wan_nets = {};
		c.foreach('firewall', 'zone', (z) => {
			let nets = (type(z.network) == 'array') ? z.network : split(z.network ?? '', ' ');
			for (let n in nets)
				if (length(n))
					((z.masq == '1') ? wan_nets : lan_nets)[n] = true;
		});
		let n = { lan: {}, router: [], sub4: [], sub6: [], egress: {}, wan6: null };
		for (let i in dump.interface ?? []) {
			let name = i.interface, dev = i.l3_device ?? i.device;
			for (let a in i['ipv4-address'] ?? []) {
				push(n.router, a.address);
				if (wan_nets[name])
					n.egress[a.address] = name;
				if (lan_nets[name]) {
					let arr = iptoarr(a.address);
					if (arr && a.mask >= 0 && a.mask <= 32) {
						let m = a.mask ? (0xffffffff << (32 - a.mask)) & 0xffffffff : 0;
						push(n.sub4, [ v4int(arr) & m, m ]);
					}
				}
			}
			for (let a in i['ipv6-address'] ?? []) {
				push(n.router, a.address);
				if (wan_nets[name] && !n.wan6)
					n.wan6 = name;
			}
			for (let p in i['ipv6-prefix-assignment'] ?? []) {
				if (p['local-address']?.address)
					push(n.router, p['local-address'].address);
				if (lan_nets[name])
					push(n.sub6, [ iptoarr(p.address), p.mask ]);
			}
			if (lan_nets[name] && dev)
				n.lan[dev] = name;
		}
		st.net = n;
		return n;
	}

	function in6(a, p) {
		let pre = p[0], bits = p[1];
		if (!pre)
			return false;
		for (let i = 0; i < 16 && bits > 0; i++, bits -= 8) {
			let m = (bits >= 8) ? 0xff : (0xff << (8 - bits)) & 0xff;
			if ((a[i] & m) != (pre[i] & m))
				return false;
		}
		return true;
	}

	// 'l' LAN, 'r' router, 'i' internet, 'x' neither (loopback, link-local, multicast...)
	function classify(addr) {
		let id = by_ip(addr);
		if (id == 'router')
			return 'r';
		if (id)
			return 'l';
		let a = iptoarr(addr);
		if (!a)
			return 'x';
		if (length(a) == 4) {
			if (a[0] == 0 || a[0] == 127 || (a[0] == 169 && a[1] == 254) || a[0] >= 224)
				return 'x';
			let x = v4int(a);
			for (let s in st.net?.sub4 ?? [])
				if ((x & s[1]) == s[0])
					return 'l';
			return 'i';
		}
		if (a[0] == 0xff || (a[0] == 0xfe && (a[1] & 0xc0) == 0x80) || addr == '::' || addr == '::1')
			return 'x';
		for (let p in st.net?.sub6 ?? [])
			if (in6(a, p))
				return 'l';
		// unique local addresses are never the internet
		return ((a[0] & 0xfe) == 0xfc) ? 'x' : 'i';
	}

	function lease_file() {
		let c = D.uci();
		c.load('dhcp');
		let f = null;
		c.foreach('dhcp', 'dnsmasq', (s) => { f ??= s.leasefile; });
		return f ?? '/tmp/dhcp.leases';
	}

	function stations() {
		let out = [];
		for (let obj in ubus.list() ?? []) {
			if (substr(obj, 0, 8) != 'hostapd.')
				continue;
			let ifname = substr(obj, 8), cl = ubus.call(obj, 'get_clients');
			if (type(cl?.clients) != 'object')
				continue;
			let freq = cl.freq ?? 0;
			let band = (freq >= 5925) ? '6g' : (freq >= 4900) ? '5g' : (freq > 0) ? '2g' : null;
			for (let mac, c in cl.clients)
				push(out, { mac, ifname, band, signal: (type(c?.signal) == 'int') ? c.signal : null });
		}
		return out;
	}

	function refresh_identity() {
		let t = now(), net = net_scan(), src = { router: net.router };
		let lf = lease_file(), s = fs.stat(lf);
		if (s && s.type == 'file' && s.size <= LEASES_MAX)
			src.leases = identity.parse_leases(fs.readfile(lf, LEASES_MAX));
		src.leases6 = identity.parse_leases6(ubus.call('dhcp', 'ipv6leases'));
		let neigh = [];
		for (let family in [ D.rtnl.const.AF_INET, D.rtnl.const.AF_INET6 ])
			for (let e in D.rtnl.request(D.rtnl.const.RTM_GETNEIGH, D.rtnl.const.NLM_F_DUMP, { family }) ?? [])
				push(neigh, e);
		src.neigh = identity.parse_neigh(neigh, net.lan);
		let c = D.uci();
		c.load('vantage');
		src.aliases = [];
		c.foreach('vantage', 'client', (x) => push(src.aliases, { mac: x.mac, name: x.name, icon: x.icon }));
		c.load('dhcp');
		src.hosts = [];
		c.foreach('dhcp', 'host', (x) => push(src.hosts, { mac: x.mac, name: x.name, ip: x.ip }));
		src.mdns = ubus.call('umdns', 'hosts');
		src.stations = stations();
		// each call keeps the collector fetching for 60 s: only while someone looks
		if (viewing())
			src.aps = ubus.call('vantage.collector', 'report');
		identity.update(ids, src, t);
		if (st.sampler)
			ct.reclassify(st.sampler);
	}

	function id_tick() {
		budget.run(st.id_job, refresh_identity);
		st.id_timer.set(budget.every(st.id_job, viewing() && !low_power()));
	}

	// ---- DNS names -------------------------------------------------------

	let names = dn.create();

	function is_router(ip) {
		return by_ip(ip) == 'router';
	}

	function dns_poll_adguard(done) {
		let cfg = st.dns_cfg;
		let secret = trim(fs.readfile(P.etc + '/adguard.secret', 256) ?? '');
		let rq = dn.adguard_request(cfg.url, cfg.user, secret, st.dns_state.rows);
		if (rq.error)
			return done({ error: rq.error });
		let sock = D.socket?.connect(rq.host, rq.port, null, 50);
		if (!sock)
			return done({ error: 'connect' });
		sock.send(rq.request);
		let buf = '', fin = false, h, tm;
		let finish = (res) => {
			if (fin)
				return;
			fin = true;
			h?.delete();
			tm?.cancel();
			sock.close();
			done(res);
		};
		tm = uloop.timer(2000, () => finish({ error: 'timeout' }));
		h = uloop.handle(sock, () => {
			let chunk = sock.recv(65536);
			if (chunk == null || chunk == '') {
				let r = dn.http_response(buf);
				if (r.error)
					return finish(r);
				if (r.status != 200)
					return finish({ error: 'http_' + r.status });
				let o = null;
				try { o = json(r.body); } catch (e) { o = null; }
				return finish(o ? { ok: true, obj: o } : { error: 'not_json' });
			}
			buf += chunk;
			if (length(buf) > 2 * 1024 * 1024 + 16384)
				finish({ error: 'too_large' });
		}, uloop.ULOOP_READ);
	}

	// dnsmasq: the newest lines of the log ring, polled like AdGuard
	// (no long-lived logread -f child)
	function dns_poll_dnsmasq(done) {
		let p = fs.popen(P.logread + ' -e dnsmasq -l 400', 'r');
		if (!p)
			return done({ error: 'unavailable' });
		let text = p.read('all') ?? '';
		p.close();
		let lines = split(text, '\n'), s = st.dns_state, t = now(), n = 0, seen = s.seen ?? {}, next = {};
		s.dm ??= dn.dnsmasq_state();
		for (let line in lines) {
			if (!length(line))
				continue;
			next[line] = true;
			if (seen[line])
				continue;
			n += dn.dnsmasq_line(names, s.dm, line, t, is_router);
		}
		s.seen = next;
		done({ ok: true, items: n });
	}

	// uloop keeps a fired timer, and all its callback holds, until cancel():
	// one left alone per poll grew the service by some 10 MB a day.
	function dns_tick() {
		st.dns_timer?.cancel();
		st.dns_timer = null;
		if (!st.dns_cfg || st.dns_cfg.source == 'none')
			return;
		let s = st.dns_state;
		let poll = (st.dns_cfg.source == 'adguard') ? dns_poll_adguard : dns_poll_dnsmasq;
		// new settings or poll_now() while an answer is awaited: that answer
		// is dropped, or each would arm a timer and two polls run from then on
		let turn = st.dns_turn = (st.dns_turn ?? 0) + 1;
		poll((res) => {
			if (turn != st.dns_turn)
				return;
			let t = now(), again = false;
			if (res.ok && res.obj) {
				let r = dn.adguard_items(names, res.obj, s.cursor, is_router);
				if (r.error)
					res = r;
				else if (r.full && s.rows != null && r.items >= s.rows) {
					// more new rows than asked for: at once again, all of them
					s.rows = null;
					again = true;
				}
				else {
					s.cursor = r.cursor;
					s.items = r.items;
					s.rows = dn.adguard_rows(r.fresh);
				}
			}
			if (res.error) {
				s.state = 'error';
				s.error = res.error;
				s.backoff = s.backoff ? s.backoff * 2 : 10;
				if (s.backoff > 300)
					s.backoff = 300;
			}
			else {
				s.state = 'ok';
				s.error = null;
				s.last_at = t;
				s.backoff = 0;
			}
			dn.prune(names, t);
			let every = s.backoff || (viewing() && !low_power() ? 3 : (st.dns_cfg.poll ?? 10));
			if (st.dns_cfg)
				st.dns_timer = uloop.timer(again ? 10 : every * 1000, dns_tick);
		});
	}

	// ---- connection sampler -----------------------------------------------

	function egress_of(dst, v6) {
		return st.net?.egress[dst] ?? (v6 ? st.net?.wan6 : null);
	}

	function ct_cfg() {
		let c = D.uci();
		c.load(CONFIG);
		let f = c.get_all(CONFIG, 'flows') ?? {};
		return {
			idle: (v.int_in(f.table_idle ?? '60', 5, 3600) ?? 60) * 1000,
			view: (v.int_in(f.table_view ?? '3', 1, 600) ?? 3) * 1000,
			max_entries: v.int_in(f.max_entries ?? '20000', 100, 200000) ?? 20000,
			budget_ms: v.int_in(f.read_budget_ms ?? '400', 20, 5000) ?? 400,
			events: f.events != '0',
			keep_s: (v.int_in(f.keep_minutes ?? '30', 1, 240) ?? 30) * 60,
			include_router: f.include_router == '1'
		};
	}

	function ct_read() {
		// a partial read keeps the file open and goes on from there: from the
		// start again, a long table would use up every read's time on the way
		let resumed = st.ct_fh != null, fh = st.ct_fh ?? fs.open(P.conntrack_table, 'r');
		if (!fh)
			return null;
		let cfg = st.ct_cfg;
		let res = ct.read_table(st.sampler, () => fh.read('line'), budget.now_ms(),
			{ max_entries: cfg.max_entries, budget_ms: cfg.budget_ms, clock: budget.now_ms, resumed });
		st.ct_fh = res.partial ? fh : null;
		if (!res.partial)
			fh.close();
		return res;
	}

	function deliver(batch) {
		if (!length(batch))
			return;
		let t0 = budget.now_ms();
		for (let w in st.ct_wants)
			try { w(batch); } catch (e) { log('module batch: ' + e); }
		st.deliver_ms = budget.now_ms() - t0;
	}

	// Closed connections wait for each other: the modules look at the whole
	// table per batch, so one batch per event pins a core while a torrent
	// opens and closes thousands. At most 5 % of the time, 1 to 30 s apart.
	function take_pending() {
		let p = st.ev_pending;
		st.ev_pending = [];
		st.ev_flush?.cancel();
		st.ev_flush = null;
		return p;
	}

	function deliver_later(items) {
		for (let i in items)
			push(st.ev_pending, i);
		if (length(st.ev_pending) >= EV_PENDING_MAX)
			return deliver(take_pending());
		if (st.ev_flush || !length(st.ev_pending))
			return;
		let ms = int(st.deliver_ms * 20);
		// take_pending() cancels the timer: a fired one is kept until then
		st.ev_flush = uloop.timer((ms < 1000) ? 1000 : (ms > 30000) ? 30000 : ms, () => deliver(take_pending()));
	}

	function ct_tick() {
		// the modules' work counts too: the next read waits for what both
		// cost. A long table's reads hand theirs over like the events, so
		// that the modules' walks do not hold up the rest of the pass.
		let resumed = st.ct_fh != null;
		budget.run(st.ct_job, () => {
			let res = ct_read();
			if (!res)
				return;
			if (res.partial || resumed)
				return deliver_later(res.batch);
			let batch = take_pending();
			for (let b in res.batch)
				push(batch, b);
			deliver(batch);
		});
		let fast = (viewing('flows') || viewing('geo')) && !low_power();
		let ms = budget.every(st.ct_job, fast);
		// the rest of a partial read sooner (5 % of the time), so that a pass
		// ends and what has gone is let go
		if (st.ct_fh) {
			let rest = int(st.ct_job.last_ms * 20);
			ms = (rest < 1000) ? 1000 : (rest < ms) ? rest : ms;
			st.ct_job.every_ms = ms;
		}
		st.ct_timer.set(ms);
	}

	function events_stop() {
		if (!st.ev)
			return;
		st.ev.h?.delete();
		st.ev.rd?.close();
		if (st.ev.proc)
			// -9: conntrack waits for a full pipe and never acts on a TERM
			system([ '/bin/kill', '-9', '' + st.ev.proc.pid() ]);
		st.ev = null;
		if (st.events == 'on')
			st.events = 'off';
	}

	// conntrack -E through a socket pair: lines without stdio buffering
	function events_start() {
		if (st.ev || !st.ct_cfg.events)
			return;
		if (!fs.access(P.conntrack, 'x') || !D.socket?.pair) {
			st.events = 'missing';
			return;
		}
		let pair = D.socket.pair(D.socket.SOCK_STREAM);
		if (!pair) {
			st.events = 'missing';
			return;
		}
		let rd = pair[0], wr = pair[1], buf = '', busy = 0, win = now();
		let proc = uloop.process(P.sh, [ '-c', 'exec >&"$1"; exec "$2" -E -e NEW,DESTROY -o timestamp 2>/dev/null', 'sh', '' + wr.fileno(), P.conntrack ], {}, (code) => {
			if (st.ev)
				st.ev.proc = null;
			events_stop();
			st.ev_backoff = st.ev_backoff ? st.ev_backoff * 2 : 5;
			if (st.ev_backoff > 300)
				st.ev_backoff = 300;
			if (st.events != 'flood')
				st.ev_retry = uloop.timer(st.ev_backoff * 1000, () => { st.ev_retry?.cancel(); st.ev_retry = null; events_start(); });
		});
		wr.close();
		let h = uloop.handle(rd, () => {
			let chunk = rd.recv(65536, D.socket.MSG_DONTWAIT);
			if (chunk == null || chunk == '') {
				// closed: readable for ever, so stop watching; the process
				// callback starts the next one
				if (chunk == '' && st.ev) {
					st.ev.h?.delete();
					st.ev.h = null;
				}
				return;
			}
			buf += chunk;
			let lines = split(buf, '\n');
			buf = pop(lines);
			let t = budget.now_ms(), batch = [];
			for (let l in lines) {
				let b = ct.event(st.sampler, l, t);
				if (b)
					push(batch, b);
			}
			deliver_later(batch);
			// flood guard: by what the events cost here, over 5 s
			busy += budget.now_ms() - t;
			let s = now();
			if (s - win >= 5) {
				if (busy / (s - win) > EV_BUSY_PCT * 10) {
					st.events = 'flood';
					events_stop();
					st.ev_retry = uloop.timer(600000, () => { st.ev_retry?.cancel(); st.ev_retry = null; st.events = 'off'; events_start(); });
				}
				busy = 0;
				win = s;
			}
		}, uloop.ULOOP_READ);
		st.ev = { proc, rd, h };
		st.events = 'on';
	}


	function sampler_on() {
		if (st.sampler)
			return;
		st.ct_cfg = ct_cfg();
		st.sampler = ct.create({ classify, mac_of: by_ip, egress_of, include_router: st.ct_cfg.include_router, keep_s: st.ct_cfg.keep_s });
		st.ct_job = budget.job('table', st.ct_cfg.idle, st.ct_cfg.view);
		st.ct_timer = uloop.timer(1000, ct_tick);
		events_start();
	}

	// focused reads of one device (conntrack -L -s / -d its addresses)
	function focus(ips) {
		if (!st.sampler || !fs.access(P.conntrack, 'x'))
			return false;
		// a torrent client's thousands of lines take seconds: at most a
		// tenth of the time, and no more than FOCUS_LINES of them
		let t0 = budget.now_ms();
		if (t0 < st.focus_next)
			return false;
		let lines = [];
		for (let i = 0; i < length(ips) && i < 4; i++) {
			let ip = v.ip(ips[i]);
			if (!ip)
				continue;
			for (let opt in [ '-s', '-d' ]) {
				let p = fs.popen(P.conntrack + ' -L -o extended ' + opt + ' ' + ip + ' 2>/dev/null', 'r');
				if (!p)
					continue;
				for (let l = p.read('line'); l != null && length(l) && length(lines) < FOCUS_LINES; l = p.read('line'))
					push(lines, l);
				p.close();
			}
		}
		deliver(ct.read_lines(st.sampler, lines, budget.now_ms()));
		let end = budget.now_ms();
		st.focus_next = end + (end - t0) * 10;
		return true;
	}

	// Helpers of a netd that died without stopping them (a crash, kill -9)
	// live on under init: end those with exactly our command lines.
	function kill_orphans() {
		let ours = {
			[P.conntrack + ' -E -e NEW,DESTROY -o timestamp']: true,
			[P.logread + ' -f -e hostapd']: true
		};
		for (let pid in fs.lsdir('/proc') ?? []) {
			if (!match(pid, /^[0-9]+$/))
				continue;
			let cl = fs.readfile('/proc/' + pid + '/cmdline', 512);
			if (!cl || !ours[trim(join(' ', split(cl, '\u0000')))])
				continue;
			if (match(fs.readfile('/proc/' + pid + '/status', 4096) ?? '', /\nPPid:\t1\n/))
				system([ '/bin/kill', '-9', pid ]);
		}
	}

	// ---- sync ----------------------------------------------------------

	function sync_args(verb, extra) {
		let s = st.cfg.sync;
		let a = [ verb, s.host ?? '', '' + s.port, s.user, s.router_id ];
		if (extra != null)
			push(a, extra);
		return a;
	}

	// sync-ssh as a child; its one JSON line lands in a file of ours
	let sync_seq = 0;
	function sync_run(verb, extra, done) {
		let out = P.run + '/sync-' + (++sync_seq % 8) + '.json';
		let p = uloop.process(P.sh, [ '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', out, P.sync_ssh, ...sync_args(verb, extra) ], {}, (code) => {
			let res = null;
			try { res = json(fs.readfile(out, 65536)); } catch (e) { res = null; }
			fs.unlink(out);
			done((type(res) == 'object') ? res : { error: 'local' });
		});
		if (!p)
			done({ error: 'local' });
	}

	// the same, waiting (final push at stop only)
	function sync_run_now(verb, extra, ms) {
		let out = P.run + '/sync-final.json';
		system([ P.sh, '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', out, P.sync_ssh, ...sync_args(verb, extra) ], ms);
		let res = null;
		try { res = json(fs.readfile(out, 65536)); } catch (e) { res = null; }
		fs.unlink(out);
		return res;
	}

	let pulled_cbs = {};
	let sync = syncs.create({ enabled: false }, {
		now,
		// a version stamp of the outbox copy: mtime plus inode, as every
		// write is a rename, so two writes in one second still differ
		mtime: (b) => {
			let x = fs.stat(P.sync_run + '/out/' + b + '.json');
			return x ? sprintf('%d.%d', x.mtime, x.inode) : null;
		},
		run: (verb, blob, done) => sync_run(verb, blob, done),
		pulled: (b) => {
			ubus.event?.('vantage.sync.pulled', { blob: b });
			for (let cb in pulled_cbs[b] ?? [])
				try { cb(b); } catch (e) { log('pulled ' + b + ': ' + e); }
		},
		save: (state) => {
			let tmp = P.sync_run + '/state.json.tmp';
			if (fs.writefile(tmp, sprintf('%J', state)) != null) {
				fs.chmod(tmp, 0600);
				fs.rename(tmp, P.sync_run + '/state.json');
			}
		}
	});

	function sync_configure() {
		let s = st.cfg.sync;
		syncs.configure(sync, { enabled: s.enabled && s.host != null, interval: s.interval });
	}

	function sync_tick() {
		syncs.tick(sync);
		st.sync_timer.set(SYNC_TICK_S * 1000);
	}

	// ---- modules -------------------------------------------------------

	function inbox(blob) {
		if (!v.ident(blob))
			return null;
		let o = null;
		try { o = json(fs.readfile(P.sync_run + '/in/' + blob + '.json', 16 * 1024 * 1024)); } catch (e) { o = null; }
		return (type(o) == 'object') ? o : null;
	}

	// what to restore a module from: the pulled copy, or, after a restart in
	// the same boot, our own outbox copy if it was written after that pull
	// (it holds the pulled data merged with what came since)
	function latest(blob) {
		let o = inbox(blob);
		if (!o) {
			// the server had none at boot (a new setup): ours is all there is,
			// and starting empty would send an empty one over it
			if (sync?.b?.[blob]?.pull != 'done')
				return null;
			try { o = json(fs.readfile(P.sync_run + '/out/' + blob + '.json', 16 * 1024 * 1024)); } catch (e) { o = null; }
			return (type(o) == 'object') ? o : null;
		}
		let si = fs.stat(P.sync_run + '/in/' + blob + '.json'), so = fs.stat(P.sync_run + '/out/' + blob + '.json');
		if (si && so && so.mtime > si.mtime) {
			let x = null;
			try { x = json(fs.readfile(P.sync_run + '/out/' + blob + '.json', 16 * 1024 * 1024)); } catch (e) { x = null; }
			if (type(x) == 'object')
				return x;
		}
		return o;
	}

	function outbox(blob, data) {
		if (!v.ident(blob))
			return false;
		let dir = P.sync_run + '/out', tmp = dir + '/' + blob + '.json.tmp';
		fs.mkdir(P.sync_run, 0700);
		fs.mkdir(dir, 0700);
		if (fs.writefile(tmp, sprintf('%J', data)) == null)
			return false;
		fs.chmod(tmp, 0600);
		return fs.rename(tmp, dir + '/' + blob + '.json');
	}

	let ctx = {
		version: 1,
		ubus, uloop, log, now,
		// a fresh uci cursor, for a module's admin methods (commit on a user's action only)
		uci: D.uci,
		config: (section) => { let c = D.uci(); c.load(CONFIG); return c.get_all(CONFIG, section) ?? {}; },
		viewer, viewing, low_power,
		identity: {
			device: (mac) => identity.device(ids, mac),
			name: (mac) => identity.name(ids, mac),
			by_ip,
			list: (limit) => identity.list(ids, limit)
		},
		dns: {
			want: (cfg) => {
				st.dns_cfg = cfg;
				st.dns_turn = (st.dns_turn ?? 0) + 1;
				st.dns_state = { state: (cfg?.source && cfg.source != 'none') ? 'starting' : 'off' };
				st.dns_timer?.cancel();
				st.dns_timer = null;
				if (cfg?.source && cfg.source != 'none')
					st.dns_timer = uloop.timer(100, dns_tick);
			},
			lookup: (dev_ip, ip, t) => dn.lookup(names, dev_ip, ip, t ?? now()),
			touch: (ip, t) => dn.touch(names, ip, t ?? now()),
			status: () => ({ source: st.dns_cfg?.source ?? 'none', names: dn.size(names), gap: names.gap, ...st.dns_state, seen: null, dm: null, cursor: null, rows: null, backoff: null }),
			poll_now: (done) => { st.dns_timer?.cancel(); st.dns_timer = null; dns_tick(); done?.(st.dns_state); }
		},
		sampler: {
			want: (fn) => { push(st.ct_wants, fn); sampler_on(); },
			flows: () => st.sampler ? ct.flows(st.sampler) : {},
			closed: () => st.sampler ? ct.closed(st.sampler) : [],
			status: () => st.sampler ? { ...ct.stats(st.sampler), zeroed: ct.zeroed(st.sampler, budget.now_ms()), events: st.events, job: budget.report(st.ct_job) } : null,
			focus
		},
		sync: {
			push_now: (blob) => { syncs.push_now(sync, blob); syncs.tick(sync); },
			pull_now: (blob) => { if (v.ident(blob)) { syncs.pull_now(sync, blob); syncs.tick(sync); } },
			inbox, outbox, latest,
			on_pulled: (blob, fn) => push(pulled_cbs[blob] ??= [], fn),
			notify_pulled: (blob) => {
				ubus.event?.('vantage.sync.pulled', { blob });
				for (let cb in pulled_cbs[blob] ?? [])
					try { cb(blob); } catch (e) { log('pulled ' + blob + ': ' + e); }
			},
			run: (verb, extra, done) => {
				if (!st.cfg.sync.host)
					return done({ error: 'invalid' });
				sync_run(verb, extra, done);
			},
			status: () => syncs.status(sync)
		},
		geoip: null,
		budget
	};

	function publish(name, methods) {
		let o = ubus.publish(name, methods);
		if (o)
			st.objects[name] = o;
		return o;
	}

	function load_modules() {
		for (let f in sort(fs.lsdir(P.mods) ?? [])) {
			if (substr(f, -3) != '.uc')
				continue;
			let name = substr(f, 0, -3);
			if (!v.ident(name))
				continue;
			let c = ctx.config(name);
			if (c.enabled == '0')
				continue;
			try {
				let m = require('vantage.addons.mod.' + name);
				let inst = m?.init?.(ctx);
				if (type(inst) != 'object')
					continue;
				st.mods[name] = inst;
				for (let obj, methods in inst.objects ?? {})
					if (!publish(obj, methods))
						log('could not publish ' + obj);
			}
			catch (e) {
				log('module ' + name + ': ' + e);
			}
		}
	}


	// ---- methods -----------------------------------------------------------

	const SESSION = { ubus_rpc_session: '' };

	function installed() {
		let out = {};
		for (let f in fs.lsdir(P.addons) ?? [])
			if (v.ident(f))
				out[f] = true;
		return out;
	}

	function service_state(name) {
		let init = P.initd + 'vantage-' + name + 'd';
		let has = fs.access(init);
		let c = D.uci();
		c.load(CONFIG);
		let run = has ? ubus.call('service', 'list', { name: 'vantage-' + name + 'd' }) : null;
		return {
			installed: !!has,
			enabled: has ? (c.get(CONFIG, name, 'enabled') != '0') : false,
			running: !!(run?.['vantage-' + name + 'd']?.instances && length(keys(run['vantage-' + name + 'd'].instances)))
		};
	}

	function services() {
		let out = { netd: { installed: true, enabled: true, running: true } };
		for (let n in SERVICES)
			out[n] = service_state(n);
		return { v: 1, services: out, addons: sort(keys(installed())), modules: sort(keys(st.mods)) };
	}

	function device_answer(mac) {
		if (mac != 'router' && !v.mac(mac))
			return { error: 'invalid' };
		let d = identity.device(ids, mac);
		return d ? { v: 1, at: now(), device: d } : { error: 'not_found' };
	}

	function devices_answer() {
		let l = identity.list(ids, MAX_DEVICES);
		return { v: 1, at: now(), devices: l.devices, total: l.total };
	}

	function status_answer() {
		return {
			v: 1, at: now(),
			identity: { ...identity.status(ids), job: budget.report(st.id_job) },
			sampler: ctx.sampler.status(),
			dns: st.dns_cfg ? ctx.dns.status() : null,
			modules: sort(keys(st.mods)),
			cost: budget.cost()
		};
	}

	let addons_methods = {
		services: { call: (req) => services(), args: SESSION },
		service: {
			call: (req) => {
				let name = v.oneof(req.args?.name, SERVICES), on = v.bool(req.args?.on);
				if (!name || on == null)
					return { error: 'invalid' };
				let s = service_state(name);
				if (!s.installed)
					return { error: 'not_found' };
				let c = D.uci();
				c.load(CONFIG);
				if (c.get(CONFIG, name) == null)
					c.set(CONFIG, name, name);
				c.set(CONFIG, name, 'enabled', on ? '1' : '0');
				c.commit(CONFIG);
				system([ P.initd + 'vantage-' + name + 'd', on ? 'start' : 'stop' ], 15000);
				return { ok: true, ...service_state(name) };
			},
			args: { name: '', on: false, ...SESSION }
		},
		device: { call: (req) => { viewer('device'); return device_answer(req.args?.mac); }, args: { mac: '', ...SESSION } },
		devices: { call: (req) => { viewer('device'); return devices_answer(); }, args: SESSION }
	};

	// ---- sync methods (browser) -----------------------------------------------

	function lan_address() {
		let c = D.uci();
		c.load('network');
		let a = c.get('network', 'lan', 'ipaddr');
		if (type(a) == 'array')
			a = a[0];
		return v.ipv4(split(a ?? '', '/')[0]);
	}

	function key_line(pub) {
		let s = st.cfg.sync, from = lan_address();
		return sprintf('restrict,%scommand="/usr/local/lib/vantage-sync/vantage-sync-recv %s" %s vantage-%s',
			from ? 'from="' + from + '",' : '', s.router_id, pub, s.router_id);
	}

	// a deferred answer from sync-ssh
	function deferred(req, verb, extra, shape) {
		req.defer();
		sync_run(verb, extra, (res) => req.reply(shape ? shape(res) : res));
	}

	function sync_status() {
		let s = syncs.status(sync);
		s.configured = st.cfg.sync.host != null;
		s.host = st.cfg.sync.host;
		s.port = st.cfg.sync.port;
		s.user = st.cfg.sync.user;
		s.router_id = st.cfg.sync.router_id;
		s.interval = st.cfg.sync.interval;
		s.key = fs.access(P.etc + '/sync_ed25519') ? true : false;
		s.trusted = fs.access(P.etc + '/known_hosts') ? true : false;
		return s;
	}

	let sync_methods = {
		status: { call: (req) => sync_status(), args: SESSION },
		sync_setup: {
			call: (req) => {
				let a = req.args ?? {};
				let host = v.host(a.host), port = v.int_in(a.port ?? 22, 1, 65535), user = v.user(a.user ?? 'vantage-sync');
				let id = (a.router_id == null || a.router_id == '') ? default_id() : v.ident(a.router_id);
				if (!host || port == null || !user || !id)
					return { error: 'invalid' };
				let c = D.uci();
				c.load(CONFIG);
				if (c.get(CONFIG, 'sync') == null)
					c.set(CONFIG, 'sync', 'sync');
				c.set(CONFIG, 'sync', 'host', host);
				c.set(CONFIG, 'sync', 'port', '' + port);
				c.set(CONFIG, 'sync', 'user', user);
				c.set(CONFIG, 'sync', 'router_id', id);
				c.commit(CONFIG);
				load_cfg();
				sync_configure();
				deferred(req, 'keygen', null, (res) => res.ok ? { ok: true, line: key_line(res.pubkey), router_id: id } : res);
			},
			args: { host: '', port: 0, user: '', router_id: '', ...SESSION }
		},
		replace_key: {
			call: (req) => deferred(req, 'rekey', null, (res) => res.ok ? { ok: true, line: key_line(res.pubkey) } : res),
			args: SESSION
		},
		sync_key: {
			call: (req) => deferred(req, 'pubkey', null, (res) => res.ok ? { ok: true, line: key_line(res.pubkey) } : res),
			args: SESSION
		},
		sync_probe: {
			call: (req) => st.cfg.sync.host ? deferred(req, 'probe', null, (res) => res.ok ? { ok: true, fingerprint: res.fingerprint, type: res.type } : res) : { error: 'invalid' },
			args: SESSION
		},
		sync_trust: {
			call: (req) => {
				let fp = req.args?.fingerprint;
				if (type(fp) != 'string' || length(fp) > 64 || substr(fp, 0, 7) != 'SHA256:')
					return { error: 'invalid' };
				deferred(req, 'trust', fp);
			},
			args: { fingerprint: '', ...SESSION }
		},
		sync_test: {
			call: (req) => st.cfg.sync.host ? deferred(req, 'ping') : { error: 'invalid' },
			args: SESSION
		},
		sync_now: {
			call: (req) => {
				let b = req.args?.blob;
				if (b != null && b != '' && !v.ident(b))
					return { error: 'invalid' };
				syncs.push_now(sync, (b == '' ? null : b));
				syncs.tick(sync);
				return { ok: true };
			},
			args: { blob: '', ...SESSION }
		},
		pull_now: {
			call: (req) => { syncs.pull_now(sync); syncs.tick(sync); return { ok: true }; },
			args: SESSION
		},
		set: {
			call: (req) => {
				let a = req.args ?? {}, on = v.bool(a.enabled), mins = (a.interval != null) ? v.int_in(a.interval, 15, 120) : null;
				if (on == null || (a.interval != null && mins == null))
					return { error: 'invalid' };
				let c = D.uci();
				c.load(CONFIG);
				if (c.get(CONFIG, 'sync') == null)
					c.set(CONFIG, 'sync', 'sync');
				c.set(CONFIG, 'sync', 'enabled', on ? '1' : '0');
				if (mins != null)
					c.set(CONFIG, 'sync', 'interval', '' + (mins * 60));
				c.commit(CONFIG);
				load_cfg();
				sync_configure();
				syncs.tick(sync);
				return { ok: true };
			},
			args: { enabled: false, interval: 0, ...SESSION }
		}
	};

	// internal: daemons of the add-ons, init scripts (no ACL group grants it)
	let internal_methods = {
		status: { call: (req) => status_answer() },
		devices: { call: (req) => devices_answer() },
		device: { call: (req) => device_answer(req.args?.mac), args: { mac: '' } },
		sync_now: {
			call: (req) => {
				let b = req.args?.blob;
				if (b != null && !v.ident(b))
					return { error: 'invalid' };
				syncs.push_now(sync, b);
				syncs.tick(sync);
				return { ok: true };
			},
			args: { blob: '' }
		},
		// at stop: push what is owed, waiting, within FLUSH_BUDGET_MS in all.
		// With blobs: only those, and the modules keep running (perfd's
		// clean stop, which runs before ours at shutdown). A transfer
		// tick() has under way does not hold this up: it may be killed
		// with us a moment later.
		flush: {
			call: (req) => {
				let t0 = budget.now_ms(), done = [];
				let only = (type(req.args?.blobs) == 'array') ? filter(req.args.blobs, (b) => v.ident(b)) : null;
				// modules write their blobs to the outbox first (mod stop())
				if (only == null)
					for (let n, m in st.mods) {
						try { m.stop?.(); }
						catch (e) { log('module ' + n + ' stop: ' + e); }
					}
				if (!sync.cfg.enabled || !st.cfg.sync.host)
					return { ok: true, pushed: done };
				for (let b in syncs.owed(sync)) {
					if (only != null && index(only, b) < 0)
						continue;
					let left = FLUSH_BUDGET_MS - (budget.now_ms() - t0);
					if (left < 1000)
						break;
					let m = sync.io.mtime(b);
					let r = sync_run_now('put', b, left);
					if (r?.ok) {
						syncs.pushed(sync, b, m, r);
						push(done, b);
					}
				}
				return { ok: true, pushed: done };
			},
			args: { blobs: [] }
		}
	};

	// ---- start ---------------------------------------------------------------

	load_cfg();
	fs.mkdir(P.sync_run, 0700);
	fs.chmod(P.sync_run, 0700);
	for (let d in [ 'out', 'in' ])
		fs.mkdir(P.sync_run + '/' + d, 0700);
	// a restart within the same boot (an upgrade) keeps what was pulled
	let restored = null;
	try { restored = json(fs.readfile(P.sync_run + '/state.json', 1048576)); } catch (e) { restored = null; }
	if (type(restored) == 'object')
		syncs.restore(sync, restored);
	sync_configure();

	refresh_identity();
	publish('luci.vantage.addons', addons_methods);
	publish('luci.vantage.sync', sync_methods);
	publish('vantage.netd', internal_methods);
	load_modules();

	st.id_timer = uloop.timer(ID_FAST_S * 1000, id_tick);
	if (type(restored) == 'object')
		sync.booted = true;
	else
		syncs.boot(sync);
	st.sync_timer = uloop.timer(5000, sync_tick);

	// after uloop.run() ends (SIGTERM): uloop ignores SIGPIPE, so an
	// orphaned conntrack -E would outlive us, writing to a closed socket
	// procd restarts the service on a package upgrade with a bare SIGTERM
	// (no stop_service, so no flush): stop the modules here too, or their
	// helpers (logread -f, dbclient streams) outlive us and pile up
	function shutdown() {
		events_stop();
		deliver(take_pending());
		st.ct_fh?.close();
		st.ct_fh = null;
		for (let n, m in st.mods) {
			try { m.stop?.(); }
			catch (e) { log('module ' + n + ' stop: ' + e); }
		}
	}

	// shutdown for the service; the rest for the tests
	return { st, ids, names, sync, ctx, classify, shutdown, kill_orphans, _deliver_later: deliver_later, methods: { addons: addons_methods, sync: sync_methods, internal: internal_methods } };
}
