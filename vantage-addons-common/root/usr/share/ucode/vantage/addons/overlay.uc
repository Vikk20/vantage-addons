// vantage-addons-common: local-patch overlay drift check (spec 07 §5.2).
// Compares /etc/vantage-overlay/manifest sha256 hashes against files on
// disk at daemon start and every 6 h. Pure apart from io, so tests can
// inject a fixture reader, hasher, version probe, logger and clock:
//
//   let st = create(io);
//     io = { read_manifest() -> string|null,
//            hash_files(paths) -> { path: sha256|null },
//            installed_version() -> string|null,
//            log(msg),
//            now() -> int }
//   check(st)          -> { state: 'none'|'ok'|'overwritten', version?, files }
//   service_status(st) -> the `overlay` field for `luci.vantage.addons services`
//   due(st, now)       -> bool (true at start or >= 6 h since last check)
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

import * as fs from 'fs';

export const MANIFEST_PATH = '/etc/vantage-overlay/manifest';
export const CHECK_INTERVAL_S = 6 * 3600;

const PATH_RE = /^\/(www|usr\/share)\/[A-Za-z0-9._\/-]+$/;
const HASH_RE = /^[0-9a-f]{64}$/;
const VER_RE = /^[0-9A-Za-z._+-]{1,48}$/;

function safe_path(p) {
	if (type(p) != 'string' || !match(p, PATH_RE))
		return false;
	return !match(p, /(^|\/)\.\.($|\/)/);
}

// Parse "<path> <sha256> <version>" lines, ignoring blank lines and '#'.
export function parse_manifest(text) {
	if (type(text) != 'string')
		return [];
	let out = [];
	for (let raw in split(text, '\n')) {
		let line = trim(raw);
		if (!line || substr(line, 0, 1) == '#')
			continue;
		let parts = split(line, /[ \t]+/);
		if (length(parts) < 3)
			continue;
		let p = parts[0], h = lc(parts[1]), v = parts[2];
		if (!safe_path(p) || !match(h, HASH_RE) || !match(v, VER_RE))
			continue;
		push(out, { path: p, sha256: h, version: v });
	}
	return out;
}

// Extract clean version (e.g. "1.3.9") from `apk info -v luci-app-vantage`.
export function parse_apk_version(out) {
	if (type(out) != 'string')
		return null;
	for (let raw in split(out, '\n')) {
		let line = trim(raw);
		let m = match(line, /^luci-app-vantage-([0-9]+\.[0-9]+[^\s]*)$/);
		if (m) {
			let v = replace(m[1], /-r[0-9]+$/, '');
			if (match(v, VER_RE))
				return v;
		}
	}
	return null;
}

export function create(io) {
	return {
		io,
		last_result: null,
		last_sig: null,
		checked_at: null
	};
}

export function due(st, now) {
	return st.checked_at == null || (now - st.checked_at) >= CHECK_INTERVAL_S;
}

export function check(st) {
	let now = st.io.now ? st.io.now() : time();
	let text = st.io.read_manifest();
	let entries = parse_manifest(text);

	if (!length(entries)) {
		let res = { state: 'none', files: 0 };
		st.last_sig = null;
		st.last_result = res;
		st.checked_at = now;
		return res;
	}

	let paths = map(entries, (e) => e.path);
	let hashes = st.io.hash_files(paths) ?? {};
	let changed = [];
	for (let e in entries) {
		let got = hashes[e.path];
		if (type(got) != 'string' || lc(got) !== e.sha256)
			push(changed, e.path);
	}

	let res;
	if (length(changed) > 0) {
		let installed = st.io.installed_version ? st.io.installed_version() : null;
		let ver = installed ?? entries[0].version;
		res = { state: 'overwritten', version: ver, files: length(changed) };
		let sig = sprintf('%s:%s', ver, join(',', changed));
		if (sig !== st.last_sig) {
			st.last_sig = sig;
			if (st.io.log)
				st.io.log(sprintf('local Vantage patches replaced by Vantage %s (%d file(s))', ver, length(changed)));
		}
	}
	else {
		res = { state: 'ok', version: entries[0].version, files: length(entries) };
		st.last_sig = null;
	}

	st.checked_at = now;
	st.last_result = res;
	return res;
}

export function service_status(st) {
	return st.last_result ?? { state: 'none', files: 0 };
}

function sh_quote(s) {
	return "'" + replace(s, "'", "'\\''") + "'";
}

export function sys_io(opts) {
	let manifest_path = opts?.manifest_path ?? MANIFEST_PATH;
	let root = opts?.root ?? '';
	let sha256_bin = opts?.sha256sum ?? '/usr/bin/sha256sum';
	let apk_bin = opts?.apk ?? '/usr/bin/apk';
	let logger_bin = opts?.logger ?? '/usr/bin/logger';

	return {
		read_manifest: () => fs.readfile(manifest_path, 65536),
		hash_files: (paths) => {
			let out = {}, full_to_rel = {}, args = [];
			for (let p in paths) {
				if (!safe_path(p))
					continue;
				let full = root + p;
				let st = fs.stat(full);
				if (!st || st.type != 'file') {
					out[p] = null;
					continue;
				}
				full_to_rel[full] = p;
				push(args, sh_quote(full));
			}
			if (!length(args))
				return out;
			let cmd = sh_quote(sha256_bin) + ' ' + join(' ', args);
			let pipe = fs.popen(cmd, 'r');
			if (!pipe)
				return out;
			let text = pipe.read('all');
			pipe.close();
			for (let line in split(text ?? '', '\n')) {
				let m = match(line, /^([0-9a-fA-F]{64})[ \t]+(.+)$/);
				if (!m)
					continue;
				let rel = full_to_rel[m[2]];
				if (rel)
					out[rel] = lc(m[1]);
			}
			return out;
		},
		installed_version: () => {
			if (!fs.access(apk_bin))
				return null;
			let pipe = fs.popen(sh_quote(apk_bin) + ' info -v luci-app-vantage 2>/dev/null', 'r');
			if (!pipe)
				return null;
			let text = pipe.read('all');
			pipe.close();
			return parse_apk_version(text);
		},
		log: (msg) => {
			if (fs.access(logger_bin))
				system([ logger_bin, '-t', 'vantage-overlay', msg ]);
		},
		now: () => time()
	};
}
