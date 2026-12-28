#!/usr/bin/env python3
# Unit tests of the receiver (spec 06 section 7.1):
#   python3 -m unittest server/vantage-sync/test_recv.py
import gzip
import hashlib
import importlib.machinery
import importlib.util
import io
import os
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))


def load():
    loader = importlib.machinery.SourceFileLoader('recv', os.path.join(HERE, 'vantage-sync-recv'))
    spec = importlib.util.spec_from_loader('recv', loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class Recv(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.r = load()
        self.r.ROOT = self.tmp.name
        self.r.CONF = os.path.join(self.tmp.name, 'none.conf')

    def tearDown(self):
        self.tmp.cleanup()

    def call(self, me, cmd, data=b''):
        out = io.BytesIO()
        rc = self.r.main(['recv', me], {'SSH_ORIGINAL_COMMAND': cmd}, io.BytesIO(data), out)
        return rc, out.getvalue()

    def put(self, me, blob, payload, router=None):
        gz = gzip.compress(payload)
        cmd = 'v1 put %s %s %d %s' % (router or me, blob, len(gz), hashlib.sha256(gz).hexdigest())
        return self.call(me, cmd, gz)

    def test_round_trip(self):
        rc, out = self.put('r1', 'perf-24h', b'{"v":1}')
        self.assertEqual((rc, out), (0, b'ok 1\n'))
        rc, out = self.call('r1', 'v1 get r1 perf-24h')
        self.assertEqual(rc, 0)
        self.assertEqual(gzip.decompress(out), b'{"v":1}')
        rc, out = self.call('r1', 'v1 ping r1')
        self.assertEqual(out.split()[:3], [b'vantage-sync', b'1', b'1'])
        rc, out = self.call('r1', 'v1 stat r1')
        self.assertTrue(out.startswith(b'perf-24h '))

    def test_wrong_id_denied(self):
        self.put('r1', 'perf-24h', b'{}')
        self.assertEqual(self.call('r2', 'v1 get r1 perf-24h')[0], 4)
        self.assertEqual(self.put('r2', 'perf-24h', b'{}', router='r1')[0], 4)

    def test_oversize_refused_before_reading(self):
        class Boom(io.BytesIO):
            def read(self, *a):
                raise AssertionError('stdin read')
        out = io.BytesIO()
        rc = self.r.main(['recv', 'r1'], {'SSH_ORIGINAL_COMMAND': 'v1 put r1 perf-24h %d %s' % (5 * 1024 * 1024, 'a' * 64)}, Boom(), out)
        self.assertEqual(rc, 3)

    def test_bad_hash(self):
        gz = gzip.compress(b'{}')
        rc, _ = self.call('r1', 'v1 put r1 perf-24h %d %s' % (len(gz), '0' * 64), gz)
        self.assertEqual(rc, 2)
        self.assertFalse(os.path.exists(os.path.join(self.tmp.name, 'r1', 'perf-24h.gz')))

    def test_not_gzip(self):
        raw = b'plain'
        rc, _ = self.call('r1', 'v1 put r1 perf-24h %d %s' % (len(raw), hashlib.sha256(raw).hexdigest()), raw)
        self.assertEqual(rc, 2)

    def test_short_stdin(self):
        gz = gzip.compress(b'{}')
        rc, _ = self.call('r1', 'v1 put r1 perf-24h %d %s' % (len(gz) + 5, hashlib.sha256(gz).hexdigest()), gz)
        self.assertEqual(rc, 2)

    def test_generations_rotate(self):
        for i in range(4):
            rc, out = self.put('r1', 'roam-log', b'{"n":%d}' % i)
            self.assertEqual(out, b'ok %d\n' % (i + 1))
        d = os.path.join(self.tmp.name, 'r1')
        self.assertEqual(gzip.decompress(open(os.path.join(d, 'roam-log.gz'), 'rb').read()), b'{"n":3}')
        self.assertEqual(gzip.decompress(open(os.path.join(d, 'roam-log.1.gz'), 'rb').read()), b'{"n":2}')
        self.assertEqual(gzip.decompress(open(os.path.join(d, 'roam-log.2.gz'), 'rb').read()), b'{"n":1}')
        self.assertFalse(os.path.exists(os.path.join(d, 'roam-log.3.gz')))

    def test_day_copies(self):
        d = os.path.join(self.tmp.name, 'r1')
        cur = os.path.join(d, 'geo-days.gz')
        now = time.time()
        for i in range(20, -1, -1):
            self.assertEqual(self.put('r1', 'geo-days', b'{"n":%d}' % i)[0], 0)
            os.utime(cur, (now - i * 86400, now - i * 86400))
        for i in range(5):      # a day of pushes without the history
            self.put('r1', 'geo-days', b'{"empty":%d}' % i)
        days = sorted(n for n in os.listdir(d) if '.d-' in n)
        self.assertEqual(len(days), self.r.KEEP_DAYS)
        self.assertEqual(gzip.decompress(open(os.path.join(d, days[-1]), 'rb').read()), b'{"n":1}')
        self.assertEqual(self.call('r1', 'v1 ping r1')[1].split()[2], b'1')

    def test_unknown_blob(self):
        self.assertEqual(self.put('r1', 'secrets', b'{}')[0], 4)
        self.assertEqual(self.call('r1', 'v1 get r1 secrets')[0], 4)
        self.assertEqual(self.put('r1', 'geo-db', b'{}')[0], 4)

    def test_missing(self):
        self.assertEqual(self.call('r1', 'v1 get r1 perf-24h')[0], 5)
        self.assertEqual(self.call('r1', 'v1 manifest r1 geo-db')[0], 5)

    def test_shared_geo_db(self):
        s = os.path.join(self.tmp.name, '_shared')
        os.makedirs(s)
        open(os.path.join(s, 'geo-db.gz'), 'wb').write(gzip.compress(b'VGEO'))
        open(os.path.join(s, 'geo-db.json'), 'wb').write(b'{"v":1}')
        rc, out = self.call('r1', 'v1 get r1 geo-db')
        self.assertEqual((rc, gzip.decompress(out)), (0, b'VGEO'))
        self.assertEqual(self.call('r1', 'v1 manifest r1 geo-db'), (0, b'{"v":1}'))

    def test_published_blob(self):
        # the router publishes 'wan'; another key reads it but cannot write it
        open(self.r.CONF, 'w').write('publish = wan:r1 geo-db:r1 bad\n')
        self.assertEqual(self.put('r1', 'wan', b'{"v4":"203.0.113.2"}')[0], 0)
        rc, out = self.call('ap1', 'v1 get ap1 wan')
        self.assertEqual((rc, gzip.decompress(out)), (0, b'{"v4":"203.0.113.2"}'))
        self.assertEqual(self.put('ap1', 'wan', b'{}')[0], 4)
        self.assertEqual(self.call('ap1', 'v1 get ap1 perf-24h')[0], 5)
        # without the line each key has its own
        os.unlink(self.r.CONF)
        self.assertEqual(self.call('ap1', 'v1 get ap1 wan')[0], 5)

    def test_traversal_impossible(self):
        for cmd in ('v1 get r1 ../r2/perf-24h', 'v1 get ../r1 perf-24h', 'v1 put r1 ../x 1 ' + 'a' * 64,
                    'v1 get r1 perf-24h extra', 'v2 ping r1', 'ping', '', 'v1 get r1 /etc/passwd'):
            rc, _ = self.call('r1', cmd)
            self.assertIn(rc, (4, 64), cmd)
        out = io.BytesIO()
        self.assertEqual(self.r.main(['recv', '../x'], {'SSH_ORIGINAL_COMMAND': 'v1 ping ../x'}, io.BytesIO(), out), 64)

    def test_quota(self):
        open(self.r.CONF, 'w').write('quota = 100\n')
        payload = os.urandom(300)
        self.assertEqual(self.put('r1', 'perf-24h', payload)[0], 3)


if __name__ == '__main__':
    unittest.main()
