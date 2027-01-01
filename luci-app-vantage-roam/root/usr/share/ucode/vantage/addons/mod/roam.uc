// luci-app-vantage-roam: vantage-netd module (spec 09-roam.md).
// Runs on both router (merger, 7-day ring, sync persistence, SSH ingest
// pairing) and APs (hostapd ubus + logread agent pushing over dbclient).
// Loaded by netd via require(), so ends with `return { init };`.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as uci from 'uci';
import * as socket from 'socket';
import * as v from 'vantage.addons.validate';
import * as roam from 'vantage.addons.roam';

const PATHS = {
	etc: '/etc/vantage-addons',
	run: '/var/run/vantage-roam',
	auth: '/etc/dropbear/authorized_keys',
	host_key: '/etc/dropbear/dropbear_ed25519_host_key',
	sh: '/bin/sh',
	logread: '/sbin/logread',
	dbclient: '/usr/bin/dbclient',
	dropbearkey: '/usr/bin/dropbearkey'
};

const CONFIG = 'vantage_addons';
const SESSION = { ubus_rpc_session: '' };
const SYNC_SAVE_S = 1800;
const SIG_POLL_S = 30;
const USTEER_SURE_MS = 60000;
const USTEER_POLL_S = 30;

function init(ctx) {
	const P = ctx.paths ?? PATHS;
	const ubus = ctx.ubus, uloop = ctx.uloop;
	const uci_cursor = ctx.uci ?? (() => uci.cursor());
	const sock_mod = ctx.socket ?? socket;
	let log = ctx.log ?? ((m) => warn('vantage-roam: ' + m + '\n'));

	function now_ms() {
		if (ctx.now_ms)
			return ctx.now_ms();
		if (ctx.now)
			return ctx.now() * 1000;
		let clk = clock(false);
		return clk ? (clk[0] * 1000 + int(clk[1] / 1000000)) : (time() * 1000);
	}

	function default_unit() {
		let h = trim(fs.readfile('/proc/sys/kernel/hostname', 256) ?? '');
		let out = '';
		for (let i = 0; i < length(h) && length(out) < 32; i++) {
			let ch = substr(h, i, 1);
			out += match(ch, /^[A-Za-z0-9._-]$/) ? ch : '-';
		}
		out = replace(out, /^[^A-Za-z0-9]+/, '');
		return roam.valid_unit(out) ?? 'router';
	}

	let cfg = {
		enabled: true, role: 'auto', unit: default_unit(),
		keep_days: roam.KEEP_DAYS, max_events: roam.MAX_EVENTS,
		pingpong_n: roam.PINGPONG_N, pingpong_window: 120, pingpong_clear: 600,
		usteer_poll: USTEER_POLL_S
	};

	function load_cfg() {
		let c = ctx.config ? (ctx.config('roam') ?? {}) : {};
		cfg = {
			enabled: c.enabled != '0',
			role: v.oneof(c.role ?? 'auto', [ 'auto', 'router', 'ap' ]) ?? 'auto',
			unit: roam.valid_unit(c.unit ?? '') ?? default_unit(),
			keep_days: v.int_in(c.keep_days ?? '7', 1, 30) ?? roam.KEEP_DAYS,
			max_events: v.int_in(c.max_events ?? '20000', 100, 20000) ?? roam.MAX_EVENTS,
			pingpong_n: v.int_in(c.pingpong_n ?? '3', 2, 20) ?? roam.PINGPONG_N,
			pingpong_window: v.int_in(c.pingpong_window ?? '120', 10, 1800) ?? 120,
			pingpong_clear: v.int_in(c.pingpong_clear ?? '600', 60, 7200) ?? 600,
			usteer_poll: v.int_in(c.usteer_poll ?? '30', 0, 300) ?? USTEER_POLL_S
		};
	}

	function read_peer() {
		let raw = fs.readfile(P.etc + '/roam.peer', 4096);
		if (!raw)
			return null;
		let o = null;
		try { o = json(raw); } catch (e) { o = null; }
		if (type(o) != 'object')
			return null;
		let addr = v.host(o.addr), port = v.int_in(o.port, 1, 65535), hk = roam.valid_key(o.host_key);
		return (addr && port != null && hk) ? { addr, port, host_key: hk } : null;
	}

	function effective_role() {
		if (cfg.role != 'auto')
			return cfg.role;
		return read_peer() ? 'ap' : 'router';
	}

	load_cfg();

	let eng = roam.engine_create({
		keep_days: cfg.keep_days,
		max_events: cfg.max_events,
		pingpong_n: cfg.pingpong_n,
		pingpong_window_ms: cfg.pingpong_window * 1000,
		pingpong_clear_ms: cfg.pingpong_clear * 1000
	});
	let ag = roam.agent_create(cfg.unit);

	let iface_map = {};      // ifname -> { bssid, ssid, band, ch, freq }
	let last_sig = {};       // mac -> { signal, t_ms, iface }
	let ubus_types_seen = {};
	let sub_obj = null;
	let sub_ifaces = {};

	let log_proc = null;
	let log_retry = null;
	let log_backoff = 0;

	let ssh_proc = null;
	let ssh_wr = null;
	let ssh_h = null;
	let ssh_retry = null;
	let ssh_backoff = 0;
	let ssh_up_at = 0;
	let ssh_state = 'not_paired';

	let sig_timer = null;
	let usteer_timer = null;
	let usteer_seen = null;     // mac -> radio, of the last look; null: none yet
	let sync_timer = null;
	let stopped = false;

	let sync_job = ctx.budget?.job ? ctx.budget.job('roam', 30000, 10000) : null;

	// ---- station & interface cache ----------------------------------------

	function refresh_ifaces_and_signals(target_if) {
		let t = now_ms();
		for (let obj in ubus?.list?.() ?? []) {
			if (substr(obj, 0, 8) != 'hostapd.')
				continue;
			let ifn = roam.valid_iface(substr(obj, 8));
			if (!ifn || (target_if && ifn != target_if))
				continue;
			let st = ubus.call(obj, 'get_status');
			let cl = ubus.call(obj, 'get_clients');
			let freq = (type(cl?.freq) == 'int' && cl.freq > 0) ? cl.freq : (type(st?.freq) == 'int' ? st.freq : 0);
			let ch = v.int_in(st?.channel, 1, 255) ?? roam.chan_of_freq(freq);
			let band = roam.band_of_freq(freq);
			let bssid = roam.valid_mac(st?.bssid);
			let ssid = (type(st?.ssid) == 'string') ? v.display(st.ssid) : null;
			let cur = iface_map[ifn] ?? {};
			iface_map[ifn] = {
				bssid: bssid ?? cur.bssid,
				ssid: ssid ?? cur.ssid,
				band: band ?? cur.band,
				ch: ch ?? cur.ch,
				freq: freq || cur.freq
			};
			if (type(cl?.clients) == 'object') {
				for (let mac_raw, c in cl.clients) {
					let mac = roam.valid_mac(mac_raw);
					let sig = v.int_in(c?.signal, -120, -1);
					if (mac && sig != null)
						last_sig[mac] = { signal: sig, t_ms: t, iface: ifn };
				}
			}
		}
		for (let mac in keys(last_sig))
			if (t - last_sig[mac].t_ms > roam.SIGNAL_CACHE_MS)
				delete last_sig[mac];
	}

	function cached_signal(mac, t_ms) {
		let s = last_sig[mac];
		if (!s)
			return null;
		if (t_ms - s.t_ms > roam.SIGNAL_CACHE_MS)
			return null;
		return s.signal;
	}

	// ---- event delivery (router local vs AP -> SSH) -----------------------

	function ssh_close_pipe() {
		ssh_h?.delete();
		ssh_h = null;
		ssh_wr?.close();
		ssh_wr = null;
	}

	function ssh_stop() {
		ssh_close_pipe();
		if (ssh_proc) {
			system([ '/bin/kill', '' + ssh_proc.pid() ]);
			ssh_proc = null;
		}
	}

	function ssh_write_line(ev) {
		if (!ssh_wr)
			return false;
		let line = sprintf('%J\n', ev);
		let n = ssh_wr.send(line);
		return (n != null && n == length(line));
	}

	// ---- beacon requests (Wi-Fi room test) ----------------------------------

	let beacon_pend = {};   // mac -> { id, until }
	let beacon = { on_report: null };

	function beacon_answer(rep) {
		if (effective_role() == 'ap' && ssh_wr)
			ssh_write_line({ kind: 'beacon', ...rep });
		beacon.on_report?.(rep);
	}

	// Asks the phone if it is on this unit. Returns false when it is not.
	function beacon_local(job) {
		for (let obj in ubus?.list?.() ?? []) {
			if (substr(obj, 0, 8) != 'hostapd.')
				continue;
			let c = null;
			for (let m, info in ubus.call(obj, 'get_clients')?.clients ?? {})
				if (roam.valid_mac(m) == job.mac)
					c = info;
			if (!c)
				continue;
			// RM Enabled Capabilities, first byte, bit 5: active beacon measurement
			if (!((c.rrm?.[0] ?? 0) & 0x20)) {
				beacon_answer({ id: job.id, mac: job.mac, err: 'unsupported' });
				return true;
			}
			beacon_pend[job.mac] = { id: job.id, until: now_ms() + 5000 };
			ubus.call(obj, 'rrm_beacon_req', {
				addr: job.mac, op_class: job.op, channel: job.ch, duration: 50, mode: 1,
				bssid: 'ff:ff:ff:ff:ff:ff', ssid: job.ssid
			});
			if (ubus.error?.()) {
				delete beacon_pend[job.mac];
				beacon_answer({ id: job.id, mac: job.mac, err: 'failed' });
			}
			return true;
		}
		return false;
	}

	function beacon_notify(msg) {
		let mac = roam.valid_mac(msg?.address), p = mac ? beacon_pend[mac] : null;
		if (!p)
			return;
		if (now_ms() > p.until) {
			delete beacon_pend[mac];
			return;
		}
		let rep = roam.valid_beacon_rep({ id: p.id, mac, bssid: msg.bssid, rcpi: msg.rcpi, mode: msg['rep-mode'] });
		if (rep)
			beacon_answer(rep);
	}

	// For the Wi-Fi add-on: this unit first, else every paired AP is asked and
	// the one the phone is on answers.
	beacon.request = (raw) => {
		let job = roam.valid_beacon_req(raw);
		if (!job)
			return false;
		if (!beacon_local(job) && effective_role() == 'router')
			ubus?.event?.('vantage.roam.down', job);
		return true;
	};
	ctx.beacon = beacon;

	function ssh_read_lines(sock) {
		let buf = '';
		return () => {
			let chunk = sock.recv(4096, sock_mod.MSG_DONTWAIT);
			if (chunk == null || chunk == '') {
				// closed: the process callback does the rest
				ssh_h?.delete();
				ssh_h = null;
				return;
			}
			let lines = split(buf + chunk, '\n');
			buf = pop(lines);
			if (length(buf) > 1024)
				buf = '';
			for (let line in lines) {
				let o = null;
				try { o = json(line); } catch (e) { o = null; }
				let job = (type(o) == 'object') ? roam.valid_beacon_req(o) : null;
				if (job)
					beacon_local(job);
			}
		};
	}

	function ssh_start() {
		if (stopped || !cfg.enabled || effective_role() != 'ap') {
			ssh_state = read_peer() ? 'off' : 'not_paired';
			return;
		}
		let peer = read_peer();
		if (!peer || !fs.access(P.etc + '/roam_ed25519') || !fs.access(P.etc + '/roam_known_hosts')) {
			ssh_state = 'not_paired';
			return;
		}
		if (ssh_proc)
			return;
		if (!fs.access(P.dbclient, 'x') || !sock_mod?.pair) {
			ssh_state = 'unavailable';
			return;
		}
		let home = P.run + '/ssh-home';
		fs.mkdir(P.run, 0700);
		fs.mkdir(home, 0700);
		fs.mkdir(home + '/.ssh', 0700);
		let kh = fs.readfile(P.etc + '/roam_known_hosts', 65536);
		if (!kh || !roam.write_file_safe(home + '/.ssh/known_hosts', kh)) {
			ssh_state = 'error';
			return;
		}
		let pair = sock_mod.pair(sock_mod.SOCK_STREAM);
		if (!pair) {
			ssh_state = 'unavailable';
			return;
		}
		let rd = pair[0], wr = pair[1];
		let started_at = now_ms();
		let argv = [
			'-c', 'HOME="$1"; export HOME; exec <&"$2" >&"$2"; shift 2; exec "$@"', 'sh',
			home, '' + rd.fileno(),
			P.dbclient, '-i', P.etc + '/roam_ed25519', '-p', '' + peer.port,
			'-T', '-o', 'BatchMode=yes', '-o', 'PasswordAuthentication=no',
			'-o', 'StrictHostKeyChecking=yes', 'root@' + peer.addr
		];
		let proc = uloop.process(P.sh, argv, {}, (code) => {
			ssh_close_pipe();
			ssh_proc = null;
			if (stopped)
				return;
			ssh_state = 'reconnecting';
			if (now_ms() - started_at >= 30000)
				ssh_backoff = 0;
			ssh_backoff = ssh_backoff ? ssh_backoff * 2 : 5;
			if (ssh_backoff > 300)
				ssh_backoff = 300;
			if (!ssh_retry)
				ssh_retry = uloop.timer(ssh_backoff * 1000, () => { ssh_retry?.cancel(); ssh_retry = null; ssh_start(); });
		});
		rd.close();
		if (!proc) {
			wr.close();
			ssh_state = 'reconnecting';
			return;
		}
		ssh_proc = proc;
		ssh_wr = wr;
		ssh_h = uloop.handle ? uloop.handle(wr, ssh_read_lines(wr), uloop.ULOOP_READ) : null;
		ssh_up_at = started_at;
		ssh_state = 'streaming';
		// Flush queued offline events with late: true
		for (let qev in roam.agent_queue_drain(ag)) {
			if (!ssh_write_line(qev)) {
				roam.agent_queue_push(ag, qev);
				break;
			}
		}
	}

	function emit_agent_event(raw) {
		if (!cfg.enabled)
			return null;
		let res = roam.agent_push(ag, raw);
		if (!res.emit)
			return null;
		let ev = res.emit;
		if (effective_role() == 'router') {
			return roam.engine_ingest(eng, ev, now_ms());
		}
		if (ssh_wr && ssh_write_line(ev))
			return ev;
		roam.agent_queue_push(ag, ev);
		if (!ssh_proc && !ssh_retry)
			ssh_start();
		return ev;
	}

	// ---- hostapd ubus + logread sources -----------------------------------

	function handle_hostapd_notify(ifname, msg_type, msg) {
		ubus_types_seen[msg_type] = (ubus_types_seen[msg_type] ?? 0) + 1;
		let kind = null, auth = null, by = null, reason = null;
		if (msg_type == 'assoc') kind = 'join';
		else if (msg_type == 'auth') kind = 'auth';
		else if (msg_type == 'disassoc') { kind = 'leave'; by = 'sta'; }
		else if (msg_type == 'deauth') { kind = 'leave'; by = 'ap'; }
		else return;

		let mac = roam.valid_mac(msg?.address ?? msg?.mac ?? msg?.addr);
		if (!mac)
			return;
		let t = now_ms();
		if (kind == 'join')
			refresh_ifaces_and_signals(ifname);
		let info = iface_map[ifname] ?? {};
		let sig = v.int_in(msg?.signal, -120, -1) ?? cached_signal(mac, t);
		if (msg?.reason != null)
			reason = v.int_in(msg.reason, 0, 65535);
		if (msg?.auth_alg == 'ft' || msg?.ft === true)
			auth = 'ft';

		let ev = {
			t, unit: cfg.unit, mac, kind, iface: ifname,
			...(info.bssid ? { bssid: info.bssid } : {}),
			...(info.ssid ? { ssid: info.ssid } : {}),
			...(info.band ? { band: info.band } : {}),
			...(info.ch != null ? { ch: info.ch } : {}),
			...(sig != null ? { signal: sig } : {}),
			...(auth ? { auth } : {}),
			...(reason != null ? { reason } : {}),
			...(by ? { by } : {}),
			src: 'ubus'
		};
		emit_agent_event(ev);
	}

	function subscribe_hostapd() {
		if (type(ubus?.subscriber) != 'function')
			return;
		if (!sub_obj) {
			sub_obj = ubus.subscriber((req) => {
				// a notification names its object only by id (req.info.object.id), so
				// `ifn` stays null and events come from the log; a beacon report
				// needs no interface name
				if (req?.type == 'beacon-report') {
					try { beacon_notify(req.data ?? {}); } catch (e) {}
					return 0;
				}
				let path = req?.object ?? '';
				let ifn = (substr(path, 0, 8) == 'hostapd.') ? roam.valid_iface(substr(path, 8)) : null;
				// Always answer 0: with usteer's notify_response on, hostapd waits for
				// every subscriber and rejects the probe/auth/assoc on any non-zero
				// answer, so an observer must never veto (it locked clients out).
				if (ifn && req?.type)
					try { handle_hostapd_notify(ifn, req.type, req.data ?? {}); } catch (e) {}
				return 0;
			});
		}
		if (!sub_obj)
			return;
		for (let obj in ubus.list() ?? []) {
			if (substr(obj, 0, 8) == 'hostapd.' && !sub_ifaces[obj]) {
				sub_ifaces[obj] = true;
				try { sub_obj.subscribe(obj); } catch (e) {}
			}
		}
	}

	function log_stop() {
		if (!log_proc)
			return;
		log_proc.h?.delete();
		log_proc.rd?.close();
		if (log_proc.proc)
			system([ '/bin/kill', '' + log_proc.proc.pid() ]);
		log_proc = null;
	}

	function log_start() {
		if (stopped || !cfg.enabled || log_proc)
			return;
		if (!fs.access(P.logread, 'x') || !sock_mod?.pair || !uloop?.process || !uloop?.handle)
			return;
		let pair = sock_mod.pair(sock_mod.SOCK_STREAM);
		if (!pair)
			return;
		let rd = pair[0], wr = pair[1], buf = '';
		let proc = uloop.process(P.sh, [ '-c', 'exec >&"$1"; exec "$2" -f -e hostapd 2>/dev/null', 'sh', '' + wr.fileno(), P.logread ], {}, (code) => {
			log_stop();
			if (stopped)
				return;
			log_backoff = log_backoff ? log_backoff * 2 : 5;
			if (log_backoff > 300)
				log_backoff = 300;
			if (!log_retry)
				log_retry = uloop.timer(log_backoff * 1000, () => { log_retry?.cancel(); log_retry = null; log_start(); });
		});
		wr.close();
		if (!proc) {
			rd.close();
			return;
		}
		let h = uloop.handle(rd, () => {
			let chunk = rd.recv(65536, sock_mod.MSG_DONTWAIT);
			if (chunk == null || chunk == '') {
				// closed: stop watching, the process callback restarts it
				if (chunk == '' && log_proc) {
					log_proc.h?.delete();
					log_proc.h = null;
				}
				return;
			}
			buf += chunk;
			let lines = split(buf, '\n');
			buf = pop(lines);
			let t = now_ms();
			for (let line in lines) {
				let ev = roam.parse_hostapd_line(line, t, cfg.unit, iface_map);
				if (!ev)
					continue;
				if (ev.kind == 'join')
					refresh_ifaces_and_signals(ev.iface);
				if (ev.signal == null)
					ev.signal = cached_signal(ev.mac, t);
				emit_agent_event(ev);
			}
		}, uloop.ULOOP_READ);
		log_proc = { proc, rd, h };
		log_backoff = 0;
	}

	// ---- usteer cross-check (router) --------------------------------------

	function usteer_check() {
		if (!cfg.enabled || effective_role() != 'router')
			return;
		let cl = ubus?.call?.('usteer', 'get_clients');
		if (type(cl) != 'object')
			return;
		let t = now_ms(), seen = {}, first = !usteer_seen;
		for (let mac_raw, nodes in cl) {
			let mac = roam.valid_mac(mac_raw);
			if (!mac || type(nodes) != 'object')
				continue;
			let sta = eng.sta[mac], cur = sta?.attach, left = sta?.pending_leave, here = [];
			for (let node_key, st in nodes)
				if (type(st) == 'object' && st.connected === true)
					push(here, node_key);
			// two nodes claim it: one still holds an entry the device left
			if (length(here) != 1 || substr(here[0], 0, 8) != 'hostapd.')
				continue;
			let ifn = roam.valid_iface(substr(here[0], 8)), st = nodes[here[0]];
			if (!ifn)
				continue;
			let info = iface_map[ifn] ?? {};
			let band = info.band ?? roam.band_of_freq(st.freq);
			if (cur && cur.unit == cfg.unit && (!band || !cur.band || cur.band == band))
				continue;
			let ev = {
				t, unit: cfg.unit, mac, kind: 'join', iface: ifn,
				...(info.bssid ? { bssid: info.bssid } : {}),
				...(info.ssid ? { ssid: info.ssid } : {}),
				...(band ? { band } : {}),
				...(info.ch != null ? { ch: info.ch } : {}),
				...(v.int_in(st.signal, -120, -1) != null ? { signal: st.signal } : {}),
				src: 'usteer'
			};
			if (first) {
				roam.engine_seed(eng, ev);
				continue;
			}
			// the log has its say first: an entry outlives the device by 30 s
			// and more, so only what holds for two looks a minute after counts
			seen[mac] = ifn;
			if (usteer_seen[mac] != ifn || (cur && t - cur.joined_at < USTEER_SURE_MS) ||
			    (left && t - left.left_at < USTEER_SURE_MS))
				continue;
			emit_agent_event(ev);
		}
		usteer_seen = seen;
	}

	// ---- pairing helpers --------------------------------------------------

	function dropbear_pubkey(key_path) {
		if (!fs.access(key_path))
			return null;
		let p = fs.popen(P.dropbearkey + ' -y -f ' + key_path + ' 2>/dev/null', 'r');
		if (!p)
			return null;
		let out = p.read('all') ?? '';
		p.close();
		for (let line in split(out, '\n')) {
			if (substr(line, 0, 12) == 'ssh-ed25519 ') {
				let f = split(trim(line), ' ');
				return roam.valid_key(f[1] ?? '');
			}
		}
		return null;
	}

	function router_lan_addr() {
		let dump = ubus?.call?.('network.interface', 'dump');
		for (let i in dump?.interface ?? []) {
			if (i.interface == 'lan' && type(i['ipv4-address']) == 'array' && length(i['ipv4-address']) > 0) {
				let ip = v.ipv4(i['ipv4-address'][0]?.address);
				if (ip)
					return ip;
			}
		}
		let c = uci_cursor();
		c.load('network');
		let a = c.get('network', 'lan', 'ipaddr');
		if (type(a) == 'array')
			a = a[0];
		return v.ipv4(split(a ?? '', '/')[0]);
	}

	function router_ssh_port() {
		let c = uci_cursor();
		c.load('dropbear');
		let port = null;
		c.foreach('dropbear', 'dropbear', (s) => {
			if (port == null && (s.Interface == null || s.Interface == 'lan'))
				port = v.int_in(s.Port ?? '22', 1, 65535);
		});
		return port ?? 22;
	}

	function paired_aps() {
		let text = roam.read_authorized_keys(P.auth);
		if (text == null)
			return { unread: true, aps: [] };
		let out = [];
		for (let line in split(text, '\n')) {
			let p = roam.parse_auth_line(line);
			if (p)
				push(out, p.name);
		}
		return { unread: false, aps: out };
	}

	function pair_code() {
		let key = P.etc + '/roam_ed25519';
		fs.mkdir(P.etc, 0700);
		fs.chmod(P.etc, 0700);
		if (!fs.access(key)) {
			let rc = system([ P.sh, '-c', 'exec "$@" >/dev/null 2>&1', 'sh', P.dropbearkey, '-t', 'ed25519', '-f', key ], 10000);
			if (rc != 0)
				return { error: 'unavailable' };
			fs.chmod(key, 0600);
		}
		let pub = dropbear_pubkey(key);
		if (!pub)
			return { error: 'unavailable' };
		let code = roam.make_ap_code(pub, cfg.unit);
		return code ? { ok: true, code, name: cfg.unit } : { error: 'invalid' };
	}

	function pair_add(args) {
		let parsed = roam.parse_ap_code(args?.code);
		if (!parsed)
			return { error: 'invalid' };
		let cur = roam.read_authorized_keys(P.auth);
		if (cur == null)
			return { error: 'unavailable' };
		let next = roam.safe_add_auth_line(cur, parsed.key, parsed.name);
		if (next.error)
			return { error: next.error };
		let hk = dropbear_pubkey(P.host_key);
		let addr = router_lan_addr();
		let port = router_ssh_port();
		if (!hk || !addr)
			return { error: 'unavailable' };
		let reply = roam.make_router_reply(hk, addr, port);
		if (!reply)
			return { error: 'unavailable' };
		if (next.changed) {
			fs.mkdir(replace(P.auth, /\/[^\/]+$/, ''), 0700);
			if (!roam.write_file_safe(P.auth, next.text))
				return { error: 'unavailable' };
		}
		eng.agents[parsed.name] ??= { state: 'reconnecting', last_event: 0, events: 0, seen_types: {} };
		return { ok: true, reply, code: reply, ap: parsed.name };
	}

	function pair_finish(args) {
		let parsed = roam.parse_router_reply(args?.code);
		if (!parsed)
			return { error: 'invalid' };
		fs.mkdir(P.etc, 0700);
		fs.chmod(P.etc, 0700);
		let kh = parsed.addr + ' ssh-ed25519 ' + parsed.host_key + '\n';
		if (parsed.port != 22)
			kh += '[' + parsed.addr + ']:' + parsed.port + ' ssh-ed25519 ' + parsed.host_key + '\n';
		if (!roam.write_file_safe(P.etc + '/roam_known_hosts', kh))
			return { error: 'unavailable' };
		if (!roam.write_file_safe(P.etc + '/roam.peer', sprintf('%J\n', parsed)))
			return { error: 'unavailable' };
		ssh_stop();
		ssh_start();
		return { ok: true, peer: { addr: parsed.addr, port: parsed.port } };
	}

	function pair_remove(args) {
		let name = args?.name;
		if (name == '_peer') {
			ssh_stop();
			fs.unlink(P.etc + '/roam.peer');
			fs.unlink(P.etc + '/roam_known_hosts');
			ssh_state = 'not_paired';
			return { ok: true };
		}
		if (!roam.valid_unit(name))
			return { error: 'invalid' };
		let cur = roam.read_authorized_keys(P.auth);
		if (cur == null)
			return { error: 'unavailable' };
		let next = roam.safe_remove_auth_line(cur, name);
		if (next.error)
			return { error: next.error };
		if (!roam.write_file_safe(P.auth, next.text))
			return { error: 'unavailable' };
		delete eng.agents[name];
		return { ok: true };
	}

	// ---- sync persistence -------------------------------------------------

	function sync_save(force) {
		if (!ctx.sync?.outbox || effective_role() != 'router')
			return;
		if (!force && !eng.dirty)
			return;
		let sst = ctx.sync.status ? ctx.sync.status() : null;
		if (sst?.blobs?.['roam-log']?.pending)
			return;
		if (ctx.sync.outbox('roam-log', roam.export_blob(eng, now_ms()))) {
			eng.dirty = false;
			if (force)
				ctx.sync.push_now?.('roam-log');
		}
	}

	function sync_restore() {
		// after a restart in the same boot the outbox copy is newer than the
		// pulled one (latest picks it): the boot-time pull alone loses days
		let raw = ctx.sync?.latest ? ctx.sync.latest('roam-log') : (ctx.sync?.inbox ? ctx.sync.inbox('roam-log') : null);
		if (raw)
			roam.restore_blob(eng, raw, now_ms());
	}

	// ---- status & name helper ---------------------------------------------

	function name_fn(mac) {
		return ctx.identity?.name ? ctx.identity.name(mac) : null;
	}

	// which APs stream right now: a live roam-ingest <AP> process each (the
	// connected/disconnected calls are lost when netd restarts mid-session)
	function live_ingest_units() {
		let live = {};
		for (let pid in fs.lsdir('/proc') ?? []) {
			if (!match(pid, /^[0-9]+$/))
				continue;
			let cl = fs.readfile('/proc/' + pid + '/cmdline', 512);
			if (!cl || index(cl, 'roam-ingest') < 0)
				continue;
			let parts = split(cl, '\u0000');
			while (length(parts) && parts[-1] == '')
				pop(parts);
			let u = roam.valid_unit(parts[-1]);
			if (u)
				live[u] = true;
		}
		return live;
	}

	function agents_status() {
		let role = effective_role();
		let live = (role == 'router') ? live_ingest_units() : {};
		let paired = (role == 'router') ? paired_aps() : { unread: false, aps: [] };
		let seen = {};
		let out = [];

		// Own unit first
		let self_ag = eng.agents[cfg.unit];
		seen[cfg.unit] = true;
		push(out, {
			unit: cfg.unit,
			self: true,
			role,
			state: (role == 'router') ? 'local' : ssh_state,
			last_event: self_ag?.last_event ?? 0,
			events: self_ag?.events ?? 0,
			seen_types: (role == 'router') ? (self_ag?.seen_types ?? ag.seen_types) : ag.seen_types
		});

		for (let ap_name in paired.aps) {
			seen[ap_name] = true;
			let a = eng.agents[ap_name];
			push(out, {
				unit: ap_name,
				self: false,
				paired: true,
				state: live[ap_name] ? 'streaming' : 'reconnecting',
				last_event: a?.last_event ?? 0,
				events: a?.events ?? 0,
				seen_types: a?.seen_types ?? {}
			});
		}

		for (let u in sort(keys(eng.agents))) {
			if (seen[u])
				continue;
			let a = eng.agents[u];
			push(out, {
				unit: u,
				self: false,
				paired: false,
				state: a.state ?? 'local',
				last_event: a.last_event ?? 0,
				events: a.events ?? 0,
				seen_types: a.seen_types ?? {}
			});
		}
		return { list: out, unread: paired.unread };
	}

	function status_answer() {
		let t = now_ms(), ag_st = agents_status();
		let sum = roam.build_summary(eng, 'today', t, name_fn);
		let peer = read_peer();
		return {
			v: 1,
			at: int(t / 1000),
			role: effective_role(),
			unit: cfg.unit,
			enabled: cfg.enabled,
			peer: peer ? { addr: peer.addr, port: peer.port } : null,
			agents: ag_st.list,
			agents_unread: ag_st.unread,
			types_seen: ubus_types_seen,
			counts: {
				events: length(eng.events),
				today_moves: sum.moves,
				today_joins: sum.joins,
				today_leaves: sum.leaves,
				today_nudges: sum.nudges,
				pingpong_now: sum.pingpong_now,
				ap_queue: length(ag.queue)
			},
			sync: ctx.sync?.status ? ctx.sync.status() : null,
			cost: sync_job ? ctx.budget.report(sync_job) : null
		};
	}

	// ---- ubus object methods ----------------------------------------------

	let roam_methods = {
		status: {
			call: (req) => { ctx.viewer?.('roam'); return status_answer(); },
			args: SESSION
		},
		summary: {
			call: (req) => {
				ctx.viewer?.('roam');
				return roam.build_summary(eng, req.args?.period, now_ms(), name_fn);
			},
			args: { period: '', ...SESSION }
		},
		events: {
			call: (req) => {
				ctx.viewer?.('roam');
				// ms times come as strings: ubus (ucode) takes no 64-bit integers
				let q = { ...(req.args ?? {}) };
				for (let k in [ 'since', 'before' ])
					q[k] = (type(q[k]) == 'string' && match(q[k], /^[0-9]{1,15}$/)) ? int(q[k])
						: (type(q[k]) == 'int') ? q[k] : null;
				return roam.query_events(eng, q, now_ms(), name_fn);
			},
			args: { mac: '', unit: '', kind: '', since: '', before: '', limit: 0, pingpong_only: false, ...SESSION }
		},
		device: {
			call: (req) => {
				ctx.viewer?.('roam');
				return roam.build_device(eng, req.args?.mac, now_ms());
			},
			args: { mac: '', ...SESSION }
		},
		pair_code: {
			call: (req) => pair_code(),
			args: SESSION
		},
		pair_add: {
			call: (req) => pair_add(req.args),
			args: { code: '', ...SESSION }
		},
		pair_finish: {
			call: (req) => pair_finish(req.args),
			args: { code: '', ...SESSION }
		},
		pair_remove: {
			call: (req) => pair_remove(req.args),
			args: { name: '', ...SESSION }
		}
	};

	let tile_methods = {
		status: {
			call: (req) => roam.build_tile(eng, now_ms(), name_fn, effective_role()),
			args: SESSION
		}
	};

	let roamd_methods = {
		beacon: {
			call: (req) => {
				let rep = roam.valid_beacon_rep(req.args?.err ? { ...req.args, rcpi: null } : { ...(req.args ?? {}), err: null });
				if (!rep)
					return { error: 'invalid' };
				beacon.on_report?.(rep);
				return { ok: true };
			},
			args: { id: 0, mac: '', bssid: '', rcpi: 0, mode: 0, err: '' }
		},
		ingest: {
			call: (req) => {
				let a = { ...(req.args ?? {}) };
				if (a.ts != null) {
					a.t = (type(a.ts) == 'string' && match(a.ts, /^[0-9]{1,15}$/)) ? int(a.ts) : null;
					delete a.ts;
				}
				if (a._state && roam.valid_unit(a.unit)) {
					let ag_rec = (eng.agents[a.unit] ??= { state: 'reconnecting', last_event: 0, events: 0, seen_types: {} });
					// an AP may hold an old session while its new one starts: count them
					let n = (ag_rec.conns ?? 0) + ((a._state == 'connected') ? 1 : -1);
					ag_rec.conns = (n > 0) ? n : 0;
					ag_rec.state = ag_rec.conns ? 'streaming' : 'reconnecting';
					return { ok: true };
				}
				let res = roam.engine_ingest(eng, a, now_ms());
				if (!res && !roam.validate_ingest(a, null))
					return { error: 'invalid' };
				return { ok: true };
			},
			args: {
				_state: '', unit: '', ts: '', mac: '', kind: '', iface: '', bssid: '',
				ssid: '', band: '', ch: 0, signal: 0, auth: '', reason: 0, by: '',
				btm_status: 0, target: '', cands: [], src: '', late: false
			}
		}
	};

	let roamagent_methods = {
		btm: {
			call: (req) => {
				let a = req.args ?? {};
				let mac = roam.valid_mac(a.mac);
				if (!mac)
					return { error: 'invalid' };
				let iface = a.iface ? roam.valid_iface(replace(a.iface, /^hostapd\./, '')) : null;
				let t = now_ms();
				if (iface)
					refresh_ifaces_and_signals(iface);
				let info = iface ? (iface_map[iface] ?? {}) : {};
				let sig = v.int_in(a.signal, -120, -1) ?? cached_signal(mac, t);
				let cands = [];
				if (type(a.cands) == 'array') {
					for (let c in a.cands) {
						let cm = roam.valid_mac(c);
						if (cm && length(cands) < 16)
							push(cands, cm);
					}
				}
				let ev = {
					t, unit: cfg.unit, mac, kind: 'btm_req', src: 'nudge',
					...(iface ? { iface } : {}),
					...(info.bssid ? { bssid: info.bssid } : {}),
					...(info.ssid ? { ssid: info.ssid } : {}),
					...(info.band ? { band: info.band } : {}),
					...(info.ch != null ? { ch: info.ch } : {}),
					...(sig != null ? { signal: sig } : {}),
					cands
				};
				emit_agent_event(ev);
				return { ok: true };
			},
			args: { mac: '', iface: '', signal: 0, cands: [] }
		}
	};

	// ---- start ------------------------------------------------------------

	refresh_ifaces_and_signals(null);
	subscribe_hostapd();
	if (type(ubus?.listener) == 'function') {
		try {
			ubus.listener('ubus.object.add', (ev, msg) => {
				if (type(msg?.path) == 'string' && substr(msg.path, 0, 8) == 'hostapd.') {
					refresh_ifaces_and_signals(substr(msg.path, 8));
					subscribe_hostapd();
				}
			});
		} catch (e) {}
	}

	sync_restore();
	ctx.sync?.on_pulled?.('roam-log', () => sync_restore());

	log_start();
	if (effective_role() == 'ap')
		ssh_start();

	if (cfg.enabled && cfg.usteer_poll > 0)
		usteer_check();

	if (uloop?.timer) {
		sig_timer = uloop.timer(SIG_POLL_S * 1000, () => {
			if (!stopped && cfg.enabled)
				refresh_ifaces_and_signals(null);
			sig_timer?.set(SIG_POLL_S * 1000);
		});
		if (cfg.usteer_poll > 0) {
			usteer_timer = uloop.timer(cfg.usteer_poll * 1000, () => {
				if (!stopped && cfg.enabled)
					usteer_check();
				usteer_timer?.set(cfg.usteer_poll * 1000);
			});
		}
		sync_timer = uloop.timer(SYNC_SAVE_S * 1000, () => {
			if (!stopped)
				sync_save(false);
			sync_timer?.set(SYNC_SAVE_S * 1000);
		});
	}

	function stop() {
		stopped = true;
		log_retry?.cancel();
		ssh_retry?.cancel();
		sig_timer?.cancel();
		usteer_timer?.cancel();
		sync_timer?.cancel();
		log_stop();
		ssh_stop();
		sync_save(false);
	}

	return {
		objects: {
			'luci.vantage.roam': roam_methods,
			'vantage.tile.roam': tile_methods,
			'vantage.roamd': roamd_methods,
			'vantage.roamagent': roamagent_methods
		},
		stop,
		// exposed for unit tests
		_eng: eng,
		_ag: ag,
		_handle_hostapd_notify: handle_hostapd_notify
	};
}

return { init };
