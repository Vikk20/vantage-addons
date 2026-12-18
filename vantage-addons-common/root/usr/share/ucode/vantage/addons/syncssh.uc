// vantage-addons-common: one transfer of the off-router sync (spec 06
// section 3.2), run by /usr/libexec/vantage-addons/sync-ssh as its own
// process so the daemon never waits on the network. The only code that
// starts dbclient.
// SPDX-License-Identifier: GPL-3.0-or-later
//
//   sync-ssh <verb> <host> <port> <user> <router id> [<blob> | <fingerprint>]
//
// verbs: ping, stat, put <blob>, get <blob>, manifest (geo-db), probe,
// trust <SHA256:...>, keygen, rekey, pubkey. Every argument is checked
// here again (the daemon checks them too); none reaches a shell word:
// programs are started with an argument vector, and the one sh used for
// redirections and limits gets the paths as "$@".
//
// Prints one JSON object on stdout: { ok: true, ... } or { error: code };
// exit status 0 or 1.

'use strict';

import * as fs from 'fs';
import * as v from 'vantage.addons.validate';

export const PATHS = {
	etc: '/etc/vantage-addons',
	run: '/var/run/vantage-sync',
	sh: '/bin/sh',
	dbclient: '/usr/bin/dbclient',
	dropbearkey: '/usr/bin/dropbearkey',
	gzip: '/bin/gzip',
	sha256sum: '/usr/bin/sha256sum'
};

// blobs one router publishes for the others to read (the server names the
// publisher: vantage-sync.conf 'publish'), so their envelope carries
// another router's id (07-patches 2.3)
const FOREIGN = { wan: true };
const VERBS = { ping: 0, stat: 0, put: 1, get: 1, manifest: 0, probe: 0, trust: 1, keygen: 0, rekey: 0, pubkey: 0 };
const TIMEOUT_MS = 20000;
const GEO_TIMEOUT_MS = 120000;
const CAP = 4 * 1024 * 1024;
const GEO_CAP = 16 * 1024 * 1024;
const RAW_CAP = 16 * 1024 * 1024;

// remote exit status -> code (server/vantage-sync/vantage-sync-recv)
const REMOTE = { '2': 'bad', '3': 'quota', '4': 'denied', '5': 'missing', '64': 'usage' };

// sh only applies limits and redirections; the program and its
// arguments come after "--" as "$@"
const RUN_SH = 'ulimit -c 0; ulimit -f "$1"; HOME="$2"; export HOME; i="$3"; o="$4"; e="$5"; shift 5; exec "$@" <"$i" >"$o" 2>"$e"';

function mkdirs(P) {
	fs.mkdir(P.run, 0700);
	fs.chmod(P.run, 0700);
	for (let d in [ 'home', 'home/.ssh', 'tx', 'rx', 'in', 'out', 'probe', 'probe/.ssh' ])
		fs.mkdir(P.run + '/' + d, 0700);
}

function atomic(path, data, mode) {
	let tmp = path + '.tmp';
	let f = fs.open(tmp, 'w', mode ?? 0600);
	if (!f)
		return false;
	f.write(data);
	f.close();
	fs.chmod(tmp, mode ?? 0600);
	return fs.rename(tmp, path);
}

function size_of(path) {
	return fs.stat(path)?.size;
}

function sha256(P, path) {
	let p = fs.popen(P.sha256sum + ' ' + path, 'r');
	if (!p)
		return null;
	let out = p.read('all');
	p.close();
	let h = split(trim(out ?? ''), ' ')[0];
	return (length(h) == 64) ? h : null;
}

// dbclient with the pinned key and host key; stdin, stdout, stderr files
function ssh(P, a, cmd, o) {
	let home = o?.home ?? (P.run + '/home');
	let argv = [ P.sh, '-c', RUN_SH, 'sh', '' + int(((o?.cap ?? CAP) + 511) / 512 + 1), home,
		o?.stdin ?? '/dev/null', o?.out ?? (P.run + '/rx/out'), P.run + '/rx/err',
		P.dbclient, '-T', '-o', 'BatchMode=yes', '-o', 'PasswordAuthentication=no' ];
	if (o?.accept)
		push(argv, '-y');
	else
		push(argv, '-o', 'StrictHostKeyChecking=yes');
	if (fs.access(P.etc + '/sync_ed25519'))
		push(argv, '-i', P.etc + '/sync_ed25519');
	push(argv, '-p', '' + a.port, '-I', '' + int((o?.timeout ?? TIMEOUT_MS) / 1000), a.user + '@' + a.host, cmd);

	let rc = system(argv, o?.timeout ?? TIMEOUT_MS);
	if (rc == 0)
		return null;
	if (rc < 0)
		return (rc == -25) ? 'too_large' : 'timeout';
	if (REMOTE['' + rc])
		return REMOTE['' + rc];
	let err = lc(fs.readfile(P.run + '/rx/err', 4096) ?? '');
	if (index(err, 'host key mismatch') >= 0 || index(err, 'not in the trusted hosts') >= 0)
		return 'hostkey';
	if (index(err, 'no auth methods') >= 0 || index(err, 'permission denied') >= 0)
		return 'denied';
	return 'connect';
}

// the pinned host key goes where dbclient looks for it ($HOME/.ssh)
function pin(P) {
	let k = fs.readfile(P.etc + '/known_hosts', 65536);
	if (!k)
		return false;
	let cur = fs.readfile(P.run + '/home/.ssh/known_hosts', 65536);
	return (cur === k) || atomic(P.run + '/home/.ssh/known_hosts', k);
}

function pubkey(P) {
	let p = fs.popen(P.dropbearkey + ' -y -f ' + P.etc + '/sync_ed25519 2>/dev/null', 'r');
	if (!p)
		return null;
	let out = p.read('all') ?? '';
	p.close();
	for (let line in split(out, '\n'))
		if (substr(line, 0, 12) == 'ssh-ed25519 ')
			return join(' ', slice(split(trim(line), ' '), 0, 2));
	return null;
}

// "SHA256:" + base64 (no padding) of the key blob's SHA-256
function fingerprint(P, b64) {
	let raw = b64dec(b64);
	if (raw == null || length(raw) < 16)
		return null;
	let tmp = P.run + '/probe/blob';
	if (!atomic(tmp, raw))
		return null;
	let h = sha256(P, tmp);
	fs.unlink(tmp);
	if (!h)
		return null;
	return 'SHA256:' + replace(b64enc(hexdec(h)), /=+$/, '');
}

function probed(P) {
	let k = fs.readfile(P.run + '/probe/.ssh/known_hosts', 65536) ?? '';
	for (let line in split(k, '\n')) {
		let f = split(trim(line), ' ');
		if (length(f) >= 3 && (f[1] == 'ssh-ed25519' || f[1] == 'ecdsa-sha2-nistp256' || f[1] == 'ssh-rsa'))
			return [ f[1], f[2] ];
	}
	return null;
}

function envelope(P, a, blob) {
	let src = P.run + '/out/' + blob + '.json';
	let st = fs.stat(src);
	if (!st)
		return { error: 'missing' };
	if (st.size > RAW_CAP)
		return { error: 'too_large' };
	let data = fs.readfile(src, RAW_CAP);
	let parsed = null;
	try { parsed = json(data); } catch (e) { parsed = null; }
	if (parsed == null)
		return { error: 'bad' };
	let body = sprintf('{"v":1,"blob":%J,"router":%J,"at":%d,"data":', blob, a.id, time()) + trim(data) + '}';
	if (!atomic(P.run + '/tx/' + blob + '.json', body))
		return { error: 'local' };
	let rc = system([ P.sh, '-c', 'exec "$1" -n -c <"$2" >"$3"', 'sh', P.gzip, P.run + '/tx/' + blob + '.json', P.run + '/tx/' + blob + '.gz' ]);
	fs.unlink(P.run + '/tx/' + blob + '.json');
	if (rc != 0)
		return { error: 'local' };
	return { path: P.run + '/tx/' + blob + '.gz' };
}

function check_in(P, a, blob, gz) {
	let raw = P.run + '/rx/' + blob + '.json';
	let rc = system([ P.sh, '-c', 'ulimit -f "$4"; exec "$1" -d -c <"$2" >"$3"', 'sh', P.gzip, gz, raw, '' + int(RAW_CAP / 512) ]);
	fs.unlink(gz);
	if (rc != 0) {
		fs.unlink(raw);
		return 'bad';
	}
	let text = fs.readfile(raw, RAW_CAP), o = null;
	fs.unlink(raw);
	try { o = json(text); } catch (e) { o = null; }
	if (type(o) != 'object' || o.v != 1 || o.blob != blob || (o.router != a.id && !FOREIGN[blob]) || !v.ident(o.router) || !exists(o, 'data'))
		return 'bad';
	return atomic(P.run + '/in/' + blob + '.json', text) ? null : 'local';
}

function args(argv) {
	let verb = argv[0];
	if (!exists(VERBS, verb))
		return null;
	let a = {
		verb,
		host: v.host(argv[1]),
		port: v.int_in(argv[2], 1, 65535),
		user: v.user(argv[3]),
		id: v.ident(argv[4])
	};
	if (VERBS[verb] && length(argv) != 6)
		return null;
	if (!VERBS[verb] && length(argv) != 5)
		return null;
	if (verb == 'trust') {
		a.fp = (type(argv[5]) == 'string' && length(argv[5]) <= 64 && substr(argv[5], 0, 7) == 'SHA256:') ? argv[5] : null;
		if (!a.fp)
			return null;
	}
	else if (VERBS[verb]) {
		a.blob = v.ident(argv[5]);
		if (!a.blob)
			return null;
	}
	// keys and the host key need no server; the rest needs all of it
	if (verb != 'keygen' && verb != 'rekey' && verb != 'pubkey' && (!a.host || a.port == null || !a.user || !a.id))
		return null;
	return a;
}

export function main(argv, P) {
	P ??= PATHS;
	let a = args(argv);
	if (!a)
		return { error: 'invalid' };
	mkdirs(P);

	if (a.verb == 'keygen' || a.verb == 'rekey') {
		let key = P.etc + '/sync_ed25519';
		fs.mkdir(P.etc, 0700);
		fs.chmod(P.etc, 0700);
		if (a.verb == 'rekey')
			fs.unlink(key);
		if (!fs.access(key)) {
			let rc = system([ P.sh, '-c', 'exec "$@" >/dev/null 2>&1', 'sh', P.dropbearkey, '-t', 'ed25519', '-f', key ], 10000);
			if (rc != 0)
				return { error: 'local' };
			fs.chmod(key, 0600);
		}
		let pub = pubkey(P);
		return pub ? { ok: true, pubkey: pub } : { error: 'local' };
	}

	if (a.verb == 'pubkey') {
		let pub = fs.access(P.etc + '/sync_ed25519') ? pubkey(P) : null;
		return pub ? { ok: true, pubkey: pub } : { error: 'nokey' };
	}

	if (a.verb == 'probe') {
		fs.unlink(P.run + '/probe/.ssh/known_hosts');
		let err = ssh(P, a, 'v1 ping ' + a.id, { home: P.run + '/probe', accept: true });
		let k = probed(P);
		if (!k)
			return { error: err ?? 'connect' };
		let fp = fingerprint(P, k[1]);
		if (!fp)
			return { error: 'local' };
		atomic(P.run + '/probe/key', k[0] + ' ' + k[1] + '\n');
		return { ok: true, fingerprint: fp, type: k[0], auth: (err == null) };
	}

	if (a.verb == 'trust') {
		let k = split(trim(fs.readfile(P.run + '/probe/key', 8192) ?? ''), ' ');
		if (length(k) != 2 || fingerprint(P, k[1]) !== a.fp)
			return { error: 'invalid' };
		let line = a.host + ' ' + k[0] + ' ' + k[1] + '\n';
		if (a.port != 22)
			line += '[' + a.host + ']:' + a.port + ' ' + k[0] + ' ' + k[1] + '\n';
		fs.mkdir(P.etc, 0700);
		if (!atomic(P.etc + '/known_hosts', line))
			return { error: 'local' };
		pin(P);
		return { ok: true, fingerprint: a.fp };
	}

	if (!fs.access(P.etc + '/sync_ed25519') || !pin(P))
		return { error: 'nokey' };

	if (a.verb == 'ping' || a.verb == 'stat') {
		let out = P.run + '/rx/' + a.verb;
		let err = ssh(P, a, 'v1 ' + a.verb + ' ' + a.id, { out, cap: 65536 });
		let text = fs.readfile(out, 65536) ?? '';
		fs.unlink(out);
		if (err)
			return { error: err };
		if (a.verb == 'ping') {
			let f = split(trim(text), ' ');
			if (f[0] != 'vantage-sync')
				return { error: 'bad' };
			return { ok: true, server: 'vantage-sync', version: int(f[1]), blobs: int(f[2] ?? 0), bytes: int(f[3] ?? 0) };
		}
		let rows = [];
		for (let line in split(trim(text), '\n')) {
			let f = split(line, ' ');
			if (length(f) == 5 && v.ident(f[0]))
				push(rows, { blob: f[0], size: int(f[1]), sha256: f[2], mtime: int(f[3]), gen: int(f[4]) });
		}
		return { ok: true, blobs: rows };
	}

	if (a.verb == 'put') {
		if (a.blob == 'geo-db')
			return { error: 'invalid' };
		let e = envelope(P, a, a.blob);
		if (e.error)
			return e;
		let size = size_of(e.path), hash = sha256(P, e.path);
		if (size == null || !hash) {
			fs.unlink(e.path);
			return { error: 'local' };
		}
		if (size > CAP) {
			fs.unlink(e.path);
			return { error: 'too_large' };
		}
		let out = P.run + '/rx/put';
		let err = ssh(P, a, sprintf('v1 put %s %s %d %s', a.id, a.blob, size, hash), { stdin: e.path, out, cap: 4096 });
		let text = trim(fs.readfile(out, 4096) ?? '');
		fs.unlink(out);
		fs.unlink(e.path);
		if (err)
			return { error: err };
		let f = split(text, ' ');
		if (f[0] != 'ok')
			return { error: 'bad' };
		return { ok: true, gen: int(f[1] ?? 0), size };
	}

	if (a.verb == 'get') {
		let geo = (a.blob == 'geo-db');
		let gz = P.run + '/rx/' + a.blob + '.gz';
		let err = ssh(P, a, 'v1 get ' + a.id + ' ' + a.blob, { out: gz, cap: geo ? GEO_CAP : CAP, timeout: geo ? GEO_TIMEOUT_MS : TIMEOUT_MS });
		if (err) {
			fs.unlink(gz);
			return { error: err };
		}
		// the GeoIP file is checked by its reader against the manifest
		if (geo)
			return { ok: true, path: gz, size: size_of(gz), sha256: sha256(P, gz) };
		let bad = check_in(P, a, a.blob, gz);
		return bad ? { error: bad } : { ok: true, path: P.run + '/in/' + a.blob + '.json' };
	}

	if (a.verb == 'manifest') {
		let out = P.run + '/rx/geo-db.json';
		let err = ssh(P, a, 'v1 manifest ' + a.id + ' geo-db', { out, cap: 65536 });
		if (err) {
			fs.unlink(out);
			return { error: err };
		}
		let m = null;
		try { m = json(fs.readfile(out, 65536)); } catch (e) { m = null; }
		fs.unlink(out);
		return (type(m) == 'object') ? { ok: true, manifest: m } : { error: 'bad' };
	}

	return { error: 'invalid' };
}
