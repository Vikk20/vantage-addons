// luci-app-vantage-sqm: detached latency-under-load worker.
// Started by vantage-sqmd via /sbin/start-stop-daemon -b -S -x
// /usr/libexec/vantage-addons/sqm-test -- <id>.
// Reads /var/run/vantage-sqm/<id>.req, runs idle / download / upload
// phases (each 10 s ping -c 50 -i 0.2 -W 1), cleans up the 16 MiB RAM
// upload file and any hung fetches, and stops at 60 s total.
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';
import * as sqm from 'vantage.sqm';

export const PATHS = {
	run: '/var/run/vantage-sqm',
	sh: '/bin/sh',
	ping: '/bin/ping',
	uclient_fetch: '/bin/uclient-fetch',
	curl: '/usr/bin/curl',
	tc: '/usr/sbin/tc',
	tc_alt: '/sbin/tc',
	kill: '/bin/kill'
};

export const DEADLINE_MS = 60000;
export const PHASE_TIMEOUT_MS = 15000;
export const UPLOAD_BYTES = 16 * 1024 * 1024;
export const DOWN_STREAMS = 3;
export const UP_STREAMS = 2;

function now_ms() {
	let t = clock(true);
	return t[0] * 1000 + int(t[1] / 1000000);
}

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

function tc_bin(P) {
	if (P.tc && fs.access(P.tc, 'x'))
		return P.tc;
	if (P.tc_alt && fs.access(P.tc_alt, 'x'))
		return P.tc_alt;
	return null;
}

function read_qdisc(P, iface, id) {
	let bin = tc_bin(P);
	if (!bin || !sqm.valid_iface(iface))
		return null;
	let out = P.run + '/' + id + '.tc';
	fs.unlink(out);
	let rc = system([ P.sh, '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', out, bin, '-s', '-j', 'qdisc', 'show', 'dev', iface ], 2000);
	let txt = fs.readfile(out, 262144) ?? '';
	fs.unlink(out);
	let q = (rc == 0) ? sqm.parse_tc_json(txt) : null;
	if (q)
		return q;
	rc = system([ P.sh, '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', out, bin, '-s', 'qdisc', 'show', 'dev', iface ], 2000);
	txt = fs.readfile(out, 262144) ?? '';
	fs.unlink(out);
	return (rc == 0) ? sqm.parse_tc_text(txt) : null;
}

function write_upload_file(path, total_bytes) {
	let f = fs.open(path, 'w', 0600);
	if (!f)
		return false;
	fs.chmod(path, 0600);
	let chunk = '';
	for (let i = 0; i < 1024; i++)
		chunk += '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
	// chunk is 64 KiB
	let left = total_bytes;
	while (left > 0) {
		let n = (left >= length(chunk)) ? f.write(chunk) : f.write(substr(chunk, 0, left));
		if (n == null || n <= 0) {
			f.close();
			fs.unlink(path);
			return false;
		}
		left -= n;
	}
	f.close();
	return true;
}

export function run_worker(argv, P, uloop, opts) {
	P ??= PATHS;
	opts ??= {};
	let id = sqm.valid_test_id(argv?.[0]);
	if (!id)
		return 2;

	fs.mkdir(P.run, 0700);
	fs.chmod(P.run, 0700);

	let lock = fs.open(P.run + '/test.lock', 'a', 0600);
	if (!lock || lock.lock('xn') !== true) {
		lock?.close();
		return 1;
	}
	fs.chmod(P.run + '/test.lock', 0600);

	let req_path = P.run + '/' + id + '.req';
	let state_path = P.run + '/' + id + '.state';
	let ping_out = P.run + '/' + id + '.ping';
	let upload_file = P.run + '/upload.bin';

	let req = null;
	try { req = json(fs.readfile(req_path, 32768)); } catch (e) { req = null; }
	if (type(req) != 'object' || req.id != id) {
		lock.close();
		return 2;
	}

	let target = sqm.valid_target(req.target);
	let down_url = sqm.valid_url(req.down_url ?? '');
	let up_url = sqm.valid_url(req.up_url ?? '');
	let iface = req.iface ? sqm.valid_iface(req.iface) : null;
	let ifb = req.ifb ? sqm.valid_iface(req.ifb) : null;

	if (!target || length(target) == 0 || down_url == null || up_url == null) {
		atomic(state_path, sprintf('%J\n', { v: 1, id, state: 'error', phase: 'error', error: 'invalid', elapsed_s: 0 }));
		lock.close();
		return 1;
	}

	if (!fs.access(P.curl, 'x'))
		P = { ...P, curl: null };
	let ping_link = fs.readlink(P.ping);
	let argvs = sqm.test_argvs(P, target, down_url, up_url, upload_file,
		type(ping_link) == 'string' && index(ping_link, 'busybox') >= 0);
	let t_start = now_ms();
	let deadline = t_start + (opts.deadline_ms ?? DEADLINE_MS);
	let phase_ms = opts.phase_timeout_ms ?? PHASE_TIMEOUT_MS;
	let up_bytes = opts.upload_bytes ?? UPLOAD_BYTES;

	let st = {
		v: 1,
		id,
		state: 'running',
		phase: 'idle',
		started_at: req.at ?? time(),
		elapsed_s: 0,
		phases: {},
		finished: false,
		procs: [],
		phase_tm: null,
		total_tm: null
	};

	function save_state(extra) {
		let obj = {
			v: 1,
			id,
			state: st.state,
			phase: st.phase,
			started_at: st.started_at,
			elapsed_s: int((now_ms() - t_start) / 1000),
			...(extra ?? {})
		};
		atomic(state_path, sprintf('%J\n', obj));
	}

	function kill_procs(force) {
		for (let p in st.procs) {
			if (p.done)
				continue;
			let pid = p.proc?.pid?.();
			if (pid != null && pid > 0) {
				system([ P.kill, '' + pid ], 500);
				if (force)
					system([ P.kill, '-9', '' + pid ], 500);
			}
		}
		st.procs = [];
	}

	function cleanup_files() {
		fs.unlink(upload_file);
		fs.unlink(ping_out);
	}

	function abort_test(err) {
		if (st.finished)
			return;
		st.finished = true;
		st.phase_tm?.cancel();
		st.total_tm?.cancel();
		kill_procs(true);
		cleanup_files();
		st.state = 'error';
		st.phase = 'error';
		save_state({ error: err });
		uloop.end();
	}

	function snap_dirs() {
		return {
			at_ms: now_ms(),
			down: ifb ? read_qdisc(P, ifb, id) : null,
			up: iface ? read_qdisc(P, iface, id) : null
		};
	}

	function delta_stats(before, after, dir_key) {
		let b = before?.[dir_key], a = after?.[dir_key];
		let dt = (after.at_ms - before.at_ms) / 1000.0;
		if (!b || !a || dt <= 0)
			return { rate_bps: 0, drops: 0, marks: 0 };
		let db = (a.bytes >= b.bytes) ? (a.bytes - b.bytes) : 0;
		let dd = (a.drops >= b.drops) ? (a.drops - b.drops) : 0;
		let dm = (a.marks >= b.marks) ? (a.marks - b.marks) : 0;
		return {
			rate_bps: int(db * 8 / dt),
			drops: dd,
			marks: dm
		};
	}

	function finish_all() {
		if (st.finished)
			return;
		st.finished = true;
		st.phase_tm?.cancel();
		st.total_tm?.cancel();
		kill_procs(true);
		cleanup_files();

		let sc = sqm.score_test(st.phases.idle, st.phases.download, st.phases.upload, req.thresholds);
		let result = {
			id,
			at: st.started_at,
			target,
			mode: (down_url || up_url) ? 'load' : 'current_traffic',
			idle: st.phases.idle,
			...(st.phases.download ? { down: st.phases.download } : {}),
			...(st.phases.upload ? { up: st.phases.upload } : {}),
			added_ms: sc.added_ms,
			down_added_ms: sc.down_added_ms,
			up_added_ms: sc.up_added_ms,
			grade: sc.grade,
			settings: req.settings ?? {}
		};
		st.state = 'done';
		st.phase = 'done';
		save_state({ result });
		uloop.end();
	}

	let start_phase;

	function complete_phase(phase, before, timed_out, load) {
		if (st.finished || st.phase != phase)
			return;
		st.phase_tm?.cancel();
		st.phase_tm = null;
		// every transfer failed (address, name, refused): an idle line was
		// measured, not a loaded one
		let no_load = load.n > 0 && load.failed >= load.n;
		kill_procs(timed_out);
		if (phase == 'upload')
			fs.unlink(upload_file);

		let after = snap_dirs();
		let ptxt = fs.readfile(ping_out, 65536) ?? '';
		fs.unlink(ping_out);
		let parsed = sqm.parse_ping(ptxt);
		if (timed_out && !length(parsed.rtts))
			return abort_test('timeout');
		if (!length(parsed.rtts))
			return abort_test('unreachable');

		if (no_load)
			return abort_test('no_load');

		let dd = delta_stats(before, after, 'down');
		let du = delta_stats(before, after, 'up');

		if (phase == 'idle') {
			let down_conf = (req.settings?.download ?? 0) * 1000;
			let up_conf = (req.settings?.upload ?? 0) * 1000;
			if ((down_conf > 0 && dd.rate_bps > down_conf * sqm.TEST_BUSY_PCT) ||
			    (up_conf > 0 && du.rate_bps > up_conf * sqm.TEST_BUSY_PCT))
				return abort_test('busy');
			st.phases.idle = {
				median_ms: parsed.median_ms,
				p90_ms: parsed.p90_ms,
				loss_pct: parsed.loss_pct,
				rate_down_bps: dd.rate_bps,
				rate_up_bps: du.rate_bps,
				drops: dd.drops + du.drops,
				marks: dd.marks + du.marks
			};
			if (down_url)
				return start_phase('download');
			if (up_url)
				return start_phase('upload');
			return finish_all();
		}

		if (phase == 'download') {
			st.phases.download = {
				median_ms: parsed.median_ms,
				p90_ms: parsed.p90_ms,
				loss_pct: parsed.loss_pct,
				rate_bps: dd.rate_bps,
				drops: dd.drops,
				marks: dd.marks
			};
			if (up_url)
				return start_phase('upload');
			return finish_all();
		}

		if (phase == 'upload') {
			st.phases.upload = {
				median_ms: parsed.median_ms,
				p90_ms: parsed.p90_ms,
				loss_pct: parsed.loss_pct,
				rate_bps: du.rate_bps,
				drops: du.drops,
				marks: du.marks
			};
			return finish_all();
		}
	}

	start_phase = function(phase) {
		if (st.finished)
			return;
		let left = deadline - now_ms();
		if (left < 1500)
			return abort_test('timeout');

		st.phase = phase;
		save_state();

		if (phase == 'upload') {
			if (!write_upload_file(upload_file, up_bytes))
				return abort_test('local');
		}

		let before = snap_dirs();
		st.procs = [];
		let load = { n: 0, failed: 0 };
		// 28: curl's own time limit, after a transfer that ran
		let ended = (entry, code) => {
			entry.done = true;
			if (code != 0 && code != 28)
				load.failed++;
		};

		if (phase == 'download' && argvs.down) {
			for (let i = 0; i < DOWN_STREAMS; i++) {
				let entry = { done: false, proc: null };
				entry.proc = uloop.process(argvs.down[0], slice(argvs.down, 1), {}, (code) => ended(entry, code));
				if (entry.proc) {
					push(st.procs, entry);
					load.n++;
				}
			}
		}
		else if (phase == 'upload' && argvs.up) {
			for (let i = 0; i < UP_STREAMS; i++) {
				let entry = { done: false, proc: null };
				entry.proc = uloop.process(argvs.up[0], slice(argvs.up, 1), {}, (code) => ended(entry, code));
				if (entry.proc) {
					push(st.procs, entry);
					load.n++;
				}
			}
		}

		fs.unlink(ping_out);
		let ping_entry = { done: false, proc: null };
		let ping_cmd = [ '-c', 'o="$1"; shift; exec "$@" >"$o" 2>/dev/null </dev/null', 'sh', ping_out ];
		for (let a in argvs.ping)
			push(ping_cmd, a);

		let p_timeout = (left < phase_ms) ? left : phase_ms;
		st.phase_tm = uloop.timer(p_timeout, () => complete_phase(phase, before, true, load));

		ping_entry.proc = uloop.process(P.sh, ping_cmd, {}, (code) => {
			ping_entry.done = true;
			complete_phase(phase, before, false, load);
		});
		if (!ping_entry.proc)
			return abort_test('launch_failed');
		push(st.procs, ping_entry);
	};

	uloop.init();
	st.total_tm = uloop.timer(deadline - now_ms(), () => abort_test('timeout'));
	start_phase('idle');
	uloop.run();

	kill_procs(true);
	cleanup_files();
	lock.close();
	return (st.state == 'done') ? 0 : 1;
}
