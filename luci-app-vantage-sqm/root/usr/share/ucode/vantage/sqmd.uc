// luci-app-vantage-sqm: the vantage-sqmd service. Polls cake/tc qdiscs
// (2 s when viewed, 10 s idle), maintains 10m and 24h RAM history, detects
// spikes and saturation, publishes luci.vantage.sqm and vantage.tile.sqm,
// and coordinates the detached latency-under-load worker.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as v from 'vantage.addons.validate';
import * as budget from 'vantage.addons.budget';
import * as sqm from 'vantage.sqm';

export const PATHS = {
	run: '/var/run/vantage-sqm',
	sync_run: '/var/run/vantage-sync',
	sh: '/bin/sh',
	tc: '/usr/sbin/tc',
	tc_alt: '/sbin/tc',
	start_stop_daemon: '/sbin/start-stop-daemon',
	worker: '/usr/libexec/vantage-addons/sqm-test',
	sqm_run: '/usr/lib/sqm/run.sh',
	urandom: '/dev/urandom'
};

const CONFIG = 'vantage_addons';
const IDLE_MS = 10000;
const VIEW_MS = 2000;
const VIEWER_TTL_S = 60;
const TEST_POLL_MS = 1000;
const TEST_HARD_S = 65;
const SESSION = { ubus_rpc_session: '' };

function atomic(path, text) {
	let tmp = path + '.tmp';
	if (fs.writefile(tmp, text) == null) {
		fs.unlink(tmp);
		return false;
	}
	fs.chmod(tmp, 0600);
	if (fs.rename(tmp, path) !== true) {
		fs.unlink(tmp);
		return false;
	}
	return true;
}

function gen_id(P) {
	let f = fs.open(P.urandom, 'r');
	let raw = f ? f.read(8) : null;
	f?.close();
	if (type(raw) == 'string' && length(raw) == 8) {
		let out = '';
		for (let i = 0; i < 8; i++)
			out += sprintf('%02x', ord(raw, i));
		return out;
	}
	return sprintf('%08x%08x', time(), budget.now_ms() & 0xffffffff);
}

export function start(D) {
	const P = D.paths ?? PATHS;
	const ubus = D.ubus, uloop = D.uloop;
	let log = D.log ?? ((m) => warn('vantage-sqmd: ' + m + '\n'));
	let now = D.now ?? (() => time());
	let now_ms = D.now_ms ?? (() => budget.now_ms());

	fs.mkdir(P.run, 0700);
	fs.chmod(P.run, 0700);

	let st = {
		cfg: null,
		queues: [],
		active_q: null,
		tracker: sqm.create_tracker(),
		job: budget.job('sqm', IDLE_MS, VIEW_MS),
		timer: null,
		viewed_at: null,
		viewer_ttl: VIEWER_TTL_S,
		low_power_mode: 'auto',
		tc_json_ok: true,
		tests: [],
		last_test_started: null,
		active_test: null,
		test_timer: null,
		inbox_mtime: null
	};

	function tc_bin() {
		if (P.tc && fs.access(P.tc, 'x'))
			return P.tc;
		if (P.tc_alt && fs.access(P.tc_alt, 'x'))
			return P.tc_alt;
		return null;
	}

	function is_sqm_installed() {
		return !!fs.access(P.sqm_run);
	}

	function load_cfg() {
		let c = D.uci();
		c.load(CONFIG);
		let co = c.get_all(CONFIG, 'common') ?? {};
		st.viewer_ttl = v.int_in(co.viewer_ttl ?? '60', 10, 3600) ?? VIEWER_TTL_S;
		st.low_power_mode = v.oneof(co.low_power ?? 'auto', [ 'auto', '0', '1' ]) ?? 'auto';
		st.cfg = sqm.read_cfg(c);
		st.queues = sqm.read_queues(c);
		st.active_q = sqm.active_queue(st.queues);
	}

	function low_power() {
		if (st.low_power_mode != 'auto')
			return st.low_power_mode == '1';
		let c = D.uci();
		c.load('vantage_theme');
		return (c.get('vantage_theme', 'main', 'low_power') ?? c.get('vantage_theme', 'theme', 'low_power')) == '1';
	}

	function touch_viewer() {
		st.viewed_at = now();
	}

	function viewing() {
		return st.viewed_at != null && (now() - st.viewed_at) < st.viewer_ttl;
	}

	function read_tc_dev(iface) {
		if (D.read_tc)
			return D.read_tc(iface);
		let bin = tc_bin();
		if (!bin || !sqm.valid_iface(iface))
			return null;
		let out = P.run + '/tc.out';
		fs.unlink(out);
		if (st.tc_json_ok) {
			let rc = system([ P.sh, '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', out, bin, '-s', '-j', 'qdisc', 'show', 'dev', iface ], 2000);
			let txt = fs.readfile(out, 262144) ?? '';
			fs.unlink(out);
			if (rc == 0 && length(trim(txt))) {
				let parsed = sqm.parse_tc_json(txt);
				if (parsed)
					return parsed;
			}
			// Try text fallback to detect tc without -j support
			let rc2 = system([ P.sh, '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', out, bin, '-s', 'qdisc', 'show', 'dev', iface ], 2000);
			let txt2 = fs.readfile(out, 262144) ?? '';
			fs.unlink(out);
			if (rc2 == 0) {
				let parsed2 = sqm.parse_tc_text(txt2);
				if (parsed2) {
					st.tc_json_ok = false;
					return parsed2;
				}
			}
			return null;
		}
		let rc = system([ P.sh, '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', out, bin, '-s', 'qdisc', 'show', 'dev', iface ], 2000);
		let txt = fs.readfile(out, 262144) ?? '';
		fs.unlink(out);
		return (rc == 0) ? sqm.parse_tc_text(txt) : null;
	}

	function sample_once() {
		let q = st.active_q;
		let q_down = (q && q.ifb) ? read_tc_dev(q.ifb) : null;
		let q_up = (q && q.iface) ? read_tc_dev(q.iface) : null;
		return sqm.step(st.tracker, q_down, q_up, q, st.cfg, now_ms(), now());
	}

	function tick() {
		// the shaper's settings change under a running service
		load_cfg();
		budget.run(st.job, sample_once);
		st.timer?.set(budget.every(st.job, viewing() && !low_power()));
	}

	// ---- test persistence & sync -----------------------------------------

	function save_tests_local() {
		atomic(P.run + '/tests.json', sprintf('%J\n', { v: 1, tests: st.tests }));
	}

	function write_sync_outbox() {
		let dir = P.sync_run + '/out';
		fs.mkdir(P.sync_run, 0700);
		fs.chmod(P.sync_run, 0700);
		fs.mkdir(dir, 0700);
		fs.chmod(dir, 0700);
		if (atomic(dir + '/sqm-tests.json', sprintf('%J', { v: 1, tests: st.tests })))
			ubus.call('vantage.netd', 'sync_now', { blob: 'sqm-tests' });
	}

	function check_sync_inbox() {
		let p = P.sync_run + '/in/sqm-tests.json';
		let s = fs.stat(p);
		if (!s || s.mtime == st.inbox_mtime)
			return;
		st.inbox_mtime = s.mtime;
		let obj = null;
		try { obj = json(fs.readfile(p, 1048576)); } catch (e) { obj = null; }
		if (type(obj) != 'object')
			return;
		let before_len = length(st.tests);
		let merged = sqm.merge_tests(st.tests, obj);
		if (length(merged) != before_len || (length(merged) && merged[0]?.id != st.tests[0]?.id)) {
			st.tests = merged;
			save_tests_local();
		}
	}

	function load_tests_local() {
		let obj = null;
		try { obj = json(fs.readfile(P.run + '/tests.json', 1048576)); } catch (e) { obj = null; }
		if (type(obj) == 'object' && type(obj.tests) == 'array')
			st.tests = sqm.merge_tests(obj.tests, null);
		check_sync_inbox();
	}

	function record_test_result(res) {
		st.tests = sqm.merge_tests([ res ], { tests: st.tests });
		save_tests_local();
		write_sync_outbox();
	}

	function read_state_file(id) {
		let obj = null;
		try { obj = json(fs.readfile(P.run + '/' + id + '.state', 65536)); } catch (e) { obj = null; }
		return (type(obj) == 'object') ? obj : null;
	}

	function check_active_test() {
		if (!st.active_test)
			return;
		let id = st.active_test.id;
		let s = read_state_file(id);
		if (s && s.state == 'done' && type(s.result) == 'object') {
			record_test_result(s.result);
			st.active_test = null;
			st.test_timer?.cancel();
			st.test_timer = null;
			return;
		}
		if (s && s.state == 'error') {
			st.active_test = null;
			st.test_timer?.cancel();
			st.test_timer = null;
			return;
		}
		if (now() - st.active_test.started_at > TEST_HARD_S) {
			fs.unlink(P.run + '/upload.bin');
			atomic(P.run + '/' + id + '.state', sprintf('%J\n', { v: 1, id, state: 'error', phase: 'error', error: 'timeout', elapsed_s: TEST_HARD_S }));
			st.active_test = null;
			st.test_timer?.cancel();
			st.test_timer = null;
			return;
		}
		st.test_timer?.set(TEST_POLL_MS);
	}

	// ---- ubus methods ----------------------------------------------------

	function status_answer() {
		touch_viewer();
		load_cfg();
		return {
			v: 1,
			sqm_installed: is_sqm_installed(),
			queues: st.queues,
			every_ms: st.job.every_ms,
			config: {
				target: st.cfg.test_target,
				down_url: st.cfg.test_down_url,
				up_url: st.cfg.test_up_url,
				warn_drops: st.cfg.warn_drops,
				warn_delay_ms: st.cfg.warn_delay_ms,
				thresholds: st.cfg.thresholds
			},
			cost: budget.report(st.job)
		};
	}

	function now_answer() {
		touch_viewer();
		if (!st.tracker.last_now)
			sample_once();
		return st.tracker.last_now;
	}

	function tests_answer() {
		touch_viewer();
		check_sync_inbox();
		check_active_test();
		let next_at = (st.last_test_started != null) ? (st.last_test_started + sqm.TEST_RATE_LIMIT_S) : null;
		if (next_at != null && next_at <= now())
			next_at = null;
		return {
			v: 1,
			tests: st.tests,
			total: length(st.tests),
			active: st.active_test ? (read_state_file(st.active_test.id) ?? st.active_test) : null,
			next_allowed_at: next_at
		};
	}

	function test_start_answer() {
		load_cfg();
		check_active_test();
		if (st.active_test)
			return { error: 'busy' };

		let t = now();
		if (st.last_test_started != null && (t - st.last_test_started) < sqm.TEST_RATE_LIMIT_S)
			return { error: 'rate', retry_after: sqm.TEST_RATE_LIMIT_S - (t - st.last_test_started) };

		// Refuse with busy if WAN already carries > 20% of configured shaper rate
		let cur = sample_once();
		if (cur?.enabled && cur.dirs) {
			let d = cur.dirs.down, u = cur.dirs.up;
			if ((d.conf_rate > 0 && d.rate > d.conf_rate * sqm.TEST_BUSY_PCT) ||
			    (u.conf_rate > 0 && u.rate > u.conf_rate * sqm.TEST_BUSY_PCT))
				return { error: 'busy' };
		}

		let target = st.cfg.test_target;
		if (!target || !length(target)) {
			let dump = ubus.call('network.interface', 'dump');
			target = sqm.resolve_wan_gateway(dump, st.active_q?.iface);
		}
		if (!target || !length(target))
			return { error: 'no_target' };

		let id = gen_id(P);
		let q = st.active_q;
		let req = {
			id,
			at: t,
			target,
			down_url: st.cfg.test_down_url,
			up_url: st.cfg.test_up_url,
			iface: q?.iface ?? null,
			ifb: q?.ifb ?? null,
			settings: q ? {
				download: q.down_kbit,
				upload: q.up_kbit,
				overhead: q.overhead,
				linklayer: q.linklayer,
				script: q.script
			} : {},
			thresholds: st.cfg.thresholds
		};

		// the files of the tests before: their results are in tests.json
		for (let f in fs.lsdir(P.run) ?? [])
			if (match(f, /\.(req|state)$/))
				fs.unlink(P.run + '/' + f);
		if (!atomic(P.run + '/' + id + '.req', sprintf('%J\n', req)))
			return { error: 'unavailable' };
		atomic(P.run + '/' + id + '.state', sprintf('%J\n', { v: 1, id, state: 'running', phase: 'idle', started_at: t, elapsed_s: 0 }));

		let rc = D.launch_worker ? D.launch_worker(id) : system([ P.start_stop_daemon, '-b', '-S', '-x', P.worker, '--', id ], 5000);
		if (rc != 0)
			return { error: 'unavailable' };

		st.last_test_started = t;
		st.active_test = { id, state: 'running', phase: 'idle', started_at: t, elapsed_s: 0 };
		st.test_timer?.cancel();
		st.test_timer = uloop.timer(TEST_POLL_MS, check_active_test);
		return { id };
	}

	function test_status_answer(id) {
		if (!sqm.valid_test_id(id))
			return { error: 'invalid' };
		check_active_test();
		let s = read_state_file(id);
		return s ?? { error: 'not_found' };
	}

	function set_test_answer(args) {
		if (type(args) != 'object')
			return { error: 'invalid' };
		let target = exists(args, 'target') ? sqm.valid_target(args.target) : null;
		let down_url = exists(args, 'down_url') ? sqm.valid_url(args.down_url) : null;
		let up_url = exists(args, 'up_url') ? sqm.valid_url(args.up_url) : null;

		if ((exists(args, 'target') && target == null) ||
		    (exists(args, 'down_url') && down_url == null) ||
		    (exists(args, 'up_url') && up_url == null))
			return { error: 'invalid' };

		let c = D.uci();
		c.load(CONFIG);
		if (c.get(CONFIG, 'sqm') == null)
			c.set(CONFIG, 'sqm', 'sqm');
		if (exists(args, 'target'))
			c.set(CONFIG, 'sqm', 'test_target', target);
		if (exists(args, 'down_url'))
			c.set(CONFIG, 'sqm', 'test_down_url', down_url);
		if (exists(args, 'up_url'))
			c.set(CONFIG, 'sqm', 'test_up_url', up_url);
		c.commit(CONFIG);
		load_cfg();
		return {
			ok: true,
			config: {
				target: st.cfg.test_target,
				down_url: st.cfg.test_down_url,
				up_url: st.cfg.test_up_url,
				warn_drops: st.cfg.warn_drops,
				warn_delay_ms: st.cfg.warn_delay_ms,
				thresholds: st.cfg.thresholds
			}
		};
	}

	function tile_answer() {
		touch_viewer();
		check_sync_inbox();
		if (!st.tracker.last_now)
			sample_once();
		return sqm.tile(st.tracker.last_now, st.tests[0] ?? null);
	}

	let sqm_methods = {
		status: { call: (req) => status_answer(), args: SESSION },
		now: { call: (req) => now_answer(), args: SESSION },
		history: {
			call: (req) => {
				touch_viewer();
				return sqm.history_answer(st.tracker, req.args?.range, now());
			},
			args: { range: '', ...SESSION }
		},
		tests: { call: (req) => tests_answer(), args: SESSION },
		test_start: { call: (req) => test_start_answer(), args: SESSION },
		test_status: { call: (req) => test_status_answer(req.args?.id), args: { id: '', ...SESSION } },
		set_test: {
			call: (req) => set_test_answer(req.args),
			args: { target: '', down_url: '', up_url: '', ...SESSION }
		}
	};

	let tile_methods = {
		status: { call: (req) => tile_answer(), args: SESSION }
	};

	load_cfg();
	load_tests_local();
	sample_once();

	if (!ubus.publish('luci.vantage.sqm', sqm_methods))
		log('could not publish luci.vantage.sqm');
	if (!ubus.publish('vantage.tile.sqm', tile_methods))
		log('could not publish vantage.tile.sqm');

	if (ubus.listener) {
		ubus.listener('vantage.sync.pulled', (ev, msg) => {
			if (msg?.blob == 'sqm-tests')
				check_sync_inbox();
		});
	}

	st.timer = uloop.timer(IDLE_MS, tick);

	return {
		st,
		tick,
		check_active_test,
		methods: { sqm: sqm_methods, tile: tile_methods }
	};
}
