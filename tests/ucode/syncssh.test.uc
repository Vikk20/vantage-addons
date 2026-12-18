'use strict';
import * as t from 't';
import * as fs from 'fs';
import { main } from 'vantage.addons.syncssh';

const T = getenv('VX_TMP'), HERE = fs.getcwd() + '/tests/ucode/fake/';
const P = { etc: T + '/etc', run: T + '/run', sh: '/bin/sh', dbclient: HERE + 'dbclient', dropbearkey: HERE + 'dropbearkey',
	gzip: '/usr/bin/gzip', sha256sum: '/usr/bin/sha256sum' };
const S = [ '192.0.2.11', '22', 'vantage-sync', 'r1' ];
function mode(m) { fs.writefile(T + '/mode', m); }
function run(verb, ...extra) { return main([ verb, ...S, ...extra ], P); }

t.eq(main([ 'put', '192.0.2.11;x', '22', 'vantage-sync', 'r1', 'perf-24h' ], P), { error: 'invalid' }, 'bad host');
t.eq(main([ 'put', ...S, '../x' ], P), { error: 'invalid' }, 'bad blob');
t.eq(main([ 'shell', ...S ], P), { error: 'invalid' }, 'unknown verb');
t.eq(run('ping'), { error: 'nokey' }, 'no key yet');

let k = run('keygen');
t.ok(k.ok && substr(k.pubkey, 0, 12) == 'ssh-ed25519 ', 'key made');
t.eq(fs.stat(P.etc + '/sync_ed25519').mode & 0777, 0600, 'key 0600');
t.eq(run('keygen').pubkey, k.pubkey, 'not overwritten');
t.eq(run('ping'), { error: 'nokey' }, 'no pinned host key yet');

let pr = run('probe');
t.ok(pr.ok && substr(pr.fingerprint, 0, 7) == 'SHA256:', 'probe gives a fingerprint');
t.eq(run('trust', 'SHA256:wrong'), { error: 'invalid' }, 'trust needs the probed fingerprint');
t.eq(run('trust', pr.fingerprint).ok, true, 'trusted');
t.ok(index(fs.readfile(P.etc + '/known_hosts'), '192.0.2.11 ssh-ed25519 ') == 0, 'known_hosts written');

let p = run('ping');
t.eq([ p.ok, p.server, p.version ], [ true, 'vantage-sync', 1 ], 'ping');

// round trip through the real receiver
fs.writefile(P.run + '/out/perf-24h.json', '{"rings":[1,2,3]}\n');
let put = run('put', 'perf-24h');
t.eq([ put.ok, put.gen ], [ true, 1 ], 'put');
t.ok(fs.access(T + '/server/r1/perf-24h.gz'), 'stored on the server');
fs.unlink(P.run + '/in/perf-24h.json');
let got = run('get', 'perf-24h');
t.eq(got.ok, true, 'get');
let env = json(fs.readfile(P.run + '/in/perf-24h.json'));
t.eq([ env.v, env.blob, env.router, env.data ], [ 1, 'perf-24h', 'r1', { rings: [ 1, 2, 3 ] } ], 'envelope in the inbox');
t.eq(fs.stat(P.run + '/in/perf-24h.json').mode & 0777, 0600, 'inbox file 0600');
t.eq(run('get', 'wifi-rooms'), { error: 'missing' }, 'missing on the server');
t.eq(length(run('stat').blobs), 1, 'stat');

fs.writefile(P.run + '/out/sqm-tests.json', '{not json');
t.eq(run('put', 'sqm-tests'), { error: 'bad' }, 'producer wrote junk');

// host key changed: strict, nothing sent
mode('mismatch');
fs.writefile(P.run + '/out/roam-log.json', '{}');
t.eq(run('put', 'roam-log'), { error: 'hostkey' }, 'host key mismatch');
t.ok(!fs.access(T + '/server/r1/roam-log.gz'), 'no data sent');
mode('down');
t.eq(run('ping'), { error: 'connect' }, 'server down');
mode('up');

// a server answer that does not belong to this router is refused
fs.mkdir(T + '/server/r1');
system([ '/bin/sh', '-c', 'printf %s "$1" | gzip -c > "$2"', 'sh', '{"v":1,"blob":"wifi-rooms","router":"r2","at":1,"data":{}}', T + '/server/r1/wifi-rooms.gz' ]);
t.eq(run('get', 'wifi-rooms'), { error: 'bad' }, 'envelope of another router refused');
t.ok(!fs.access(P.run + '/in/wifi-rooms.json'), 'not in the inbox');

// no key material in any answer
t.ok(index(sprintf('%J', [ k, pr, p, put, got ]), 'private') < 0, 'private key never answered');
t.done();
