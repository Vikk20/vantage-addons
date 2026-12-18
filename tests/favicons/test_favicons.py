#!/usr/bin/env python3
# Unit and local-HTTP-server tests for tools/server/favicons/vantage-favicons.py.
# All network tests run exclusively against an in-process 127.0.0.1 HTTP server.
# SPDX-License-Identifier: GPL-3.0-or-later

import gzip
import hashlib
import http.server
import importlib.util
import io
import json
import os
import socket
import struct
import tarfile
import tempfile
import threading
import time
import unittest
import zlib


REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
SCRIPT_PATH = os.path.join(REPO_ROOT, 'tools', 'server', 'favicons', 'vantage-favicons.py')


def load_module():
    spec = importlib.util.spec_from_file_location('vantage_favicons', SCRIPT_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


fav = load_module()


def make_png(width=16, height=16, color=(10, 120, 220, 255), extra_idat=b''):
    """Build a minimal valid RGBA PNG using Python stdlib only."""
    def chunk(tag, data):
        body = tag + data
        return struct.pack('>I', len(data)) + body + struct.pack('>I', zlib.crc32(body) & 0xffffffff)

    row = b'\x00' + bytes(color) * width
    raw_pixels = row * height
    ihdr = struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0)
    idat = zlib.compress(raw_pixels) + extra_idat
    return fav.PNG_SIG + chunk(b'IHDR', ihdr) + chunk(b'IDAT', idat) + chunk(b'IEND', b'')


def make_ico_bmp(width=16, height=16):
    """Build a minimal valid 32-bit BMP-encoded ICO file (non-PNG payload)."""
    # BITMAPINFOHEADER (40 bytes): height doubled for XOR+AND masks
    bih = struct.pack('<IIIHHIIIIII', 40, width, height * 2, 1, 32, 0, width * height * 4, 0, 0, 0, 0)
    xor_mask = b'\x20\x80\xff\xff' * (width * height)
    and_row_bytes = ((width + 31) // 32) * 4
    and_mask = b'\x00' * (and_row_bytes * height)
    bmp_data = bih + xor_mask + and_mask
    icon_dir = struct.pack('<HHH', 0, 1, 1)
    dir_entry = struct.pack('<BBBBHHII', width, height, 0, 0, 1, 32, len(bmp_data), 6 + 16)
    return icon_dir + dir_entry + bmp_data


class LocalSiteServer:
    """Thread-safe local HTTP server dispatching by Host header + path."""

    def __init__(self, handler_fn):
        self.handler_fn = handler_fn
        self.requests = []
        self._lock = threading.Lock()
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                host = (self.headers.get('Host') or '').split(':', 1)[0].lower()
                with parent._lock:
                    parent.requests.append((host, self.path))
                status, headers, body = parent.handler_fn(host, self.path, self)
                if status is None:
                    return
                self.send_response(status)
                for k, v in headers.items():
                    self.send_header(k, v)
                if 'Content-Length' not in headers and body is not None:
                    self.send_header('Content-Length', str(len(body)))
                self.send_header('Connection', 'close')
                self.end_headers()
                if body:
                    self.wfile.write(body)

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.port = self.server.server_port
        self._thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self._thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self._thread.join(timeout=2)


class DomainValidationTests(unittest.TestCase):
    def test_valid_and_registrable(self):
        self.assertEqual(fav.validate_domain('Example.COM.'), 'example.com')
        self.assertEqual(fav.registrable_domain('api.sub.example.com'), 'example.com')
        self.assertEqual(fav.registrable_domain('cdn.shop.co.uk'), 'shop.co.uk')
        self.assertEqual(fav.registrable_domain('xn--bcher-kva.example'), 'xn--bcher-kva.example')

    def test_reject_invalid_domains(self):
        bad = [
            '',
            'localhost',
            'foo.localhost',
            'printer.local',
            'nas.lan',
            'router.internal',
            '127.0.0.1',
            '[::1]',
            '::1',
            '192' + '.168.1.1',
            'foo.123',
            '-bad.com',
            'bad-.com',
            'a..b.com',
            'has_underscore.com',
            'evil.com/path',
            'evil.com:8080',
            'a' * 64 + '.com',
            'a.' * 127 + 'com',
        ]
        for item in bad:
            self.assertIsNone(fav.validate_domain(item), item)
            self.assertIsNone(fav.registrable_domain(item), item)


class SSRFGuardTests(unittest.TestCase):
    def test_refuses_private_loopback_linklocal_cgnat_multicast(self):
        blocked = [
            '127.0.0.1',
            '127.255.0.1',
            '10' + '.0.0.1',
            '172' + '.16.0.1',
            '172' + '.31.255.254',
            '192' + '.168.1.1',
            '169' + '.254.169.254',
            '100' + '.64.0.1',
            '0.0.0.0',
            '224.0.0.1',
            '::1',
            'fc00' + '::1',
            'fd12' + ':3456::1',
            'fe80::1',
            '::ffff:127.0.0.1',
            '::ffff:10' + '.0.0.5',
            'fe80::1%eth0',
        ]
        for addr in blocked:
            fam = socket.AF_INET6 if ':' in addr else socket.AF_INET

            def resolver(_h, _p, _f, _t, a=addr, f=fam):
                return [(f, socket.SOCK_STREAM, 6, '', (a, 443))]

            with self.assertRaises(fav.FetchError, msg=addr) as ctx:
                fav.resolve_and_pin('example.com', 443, resolver=resolver, allow_private=False)
            self.assertEqual(ctx.exception.reason, 'ssrf_blocked', addr)

    def test_refuses_when_any_address_in_answer_is_private(self):
        def mixed_resolver(_h, _p, _f, _t):
            return [
                (socket.AF_INET, socket.SOCK_STREAM, 6, '', ('93.184.216.34', 443)),
                (socket.AF_INET, socket.SOCK_STREAM, 6, '', ('192' + '.168.1.10', 443)),
            ]

        with self.assertRaises(fav.FetchError) as ctx:
            fav.resolve_and_pin('example.com', 443, resolver=mixed_resolver, allow_private=False)
        self.assertEqual(ctx.exception.reason, 'ssrf_blocked')

    def test_accepts_public_and_pins_single_resolution(self):
        calls = []

        def pub_resolver(host, port, _f, _t):
            calls.append((host, port))
            return [
                (socket.AF_INET6, socket.SOCK_STREAM, 6, '', ('2606' + ':2800:220:1:248:1893:25c8:1946', port, 0, 0)),
                (socket.AF_INET, socket.SOCK_STREAM, 6, '', ('93.184.216.34', port)),
            ]

        fam, ip = fav.resolve_and_pin('example.com', 443, resolver=pub_resolver, allow_private=False)
        self.assertEqual((fam, ip), (socket.AF_INET, '93.184.216.34'))
        self.assertEqual(len(calls), 1)

    def test_fetch_resolves_once_and_pins_ip_on_socket(self):
        png = make_png(32, 32)
        srv = LocalSiteServer(lambda h, p, _req: (200, {'Content-Type': 'image/png'}, png))
        try:
            resolve_calls = []

            def spy_resolver(host, port, _f, _t):
                resolve_calls.append(host)
                if len(resolve_calls) > 1:
                    raise AssertionError('getaddrinfo called more than once for single request')
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', port))]

            cfg = fav.FetcherConfig(
                scheme='http', port=srv.port, allow_private_net=True, resolver=spy_resolver, use_pillow=False
            )
            url, _, body = fav.fetch_url(
                f'http://example.com:{srv.port}/favicon.ico', 'example.com', cfg, fav.MAX_ICON_BYTES
            )
            self.assertEqual(url, f'http://example.com:{srv.port}/favicon.ico')
            self.assertEqual(body, png)
            self.assertEqual(resolve_calls, ['example.com'])
        finally:
            srv.close()

    def test_blocks_cross_domain_redirect_and_third_party_favicon_service(self):
        png = make_png(32, 32)

        def handler(host, path, _req):
            if host == 'victim.com' and path == '/favicon.ico':
                return 302, {'Location': f'http://thirdparty.org:{srv.port}/s2/favicons'}, b''
            if host == 'victim.com' and path == '/':
                html = (
                    f'<html><head>'
                    f'<link rel="icon" href="https://www.google.com/s2/favicons?domain=victim.com">'
                    f'<link rel="icon" href="http://evil.net:{srv.port}/steal.png">'
                    f'</head><body></body></html>'
                ).encode()
                return 200, {'Content-Type': 'text/html'}, html
            return 200, {'Content-Type': 'image/png'}, png

        srv = LocalSiteServer(handler)
        try:
            cfg = fav.FetcherConfig(
                scheme='http',
                port=srv.port,
                allow_private_net=True,
                resolver=lambda h, p, _f, _t: [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', p))],
                use_pillow=False,
            )
            with self.assertRaises(fav.FetchError) as ctx:
                fav.fetch_domain_icon('victim.com', cfg)
            self.assertEqual(ctx.exception.reason, 'third_party_blocked')
            # Ensure thirdparty.org / evil.net were never requested.
            requested_hosts = {h for h, _ in srv.requests}
            self.assertEqual(requested_hosts, {'victim.com'})
        finally:
            srv.close()

    def test_default_config_blocks_loopback_end_to_end(self):
        srv = LocalSiteServer(lambda h, p, _req: (200, {'Content-Type': 'image/png'}, make_png()))
        try:
            cfg = fav.FetcherConfig(
                scheme='http',
                port=srv.port,
                allow_private_net=False,
                resolver=lambda h, p, _f, _t: [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', p))],
            )
            with self.assertRaises(fav.FetchError) as ctx:
                fav.fetch_domain_icon('example.com', cfg)
            self.assertEqual(ctx.exception.reason, 'ssrf_blocked')
            self.assertEqual(srv.requests, [])
        finally:
            srv.close()


class CapsAndTimeoutsTests(unittest.TestCase):
    def _cfg(self, srv, **kw):
        return fav.FetcherConfig(
            scheme='http',
            port=srv.port,
            allow_private_net=True,
            resolver=lambda h, p, _f, _t: [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', p))],
            **kw,
        )

    def test_rejects_oversize_content_length_and_streaming_body(self):
        big_png = make_png(32, 32, extra_idat=b'A' * (65 * 1024))
        exact_64k = make_png(32, 32)
        self.assertLess(len(exact_64k), 64 * 1024)

        def handler(host, path, req):
            if path == '/cl-big':
                return 200, {'Content-Type': 'image/png', 'Content-Length': str(64 * 1024 + 1)}, b''
            if path == '/stream-big':
                req.send_response(200)
                req.send_header('Content-Type', 'image/png')
                req.send_header('Connection', 'close')
                req.end_headers()
                req.wfile.write(big_png)
                return None, None, None
            if path == '/exact-64k':
                pad = (64 * 1024) - len(exact_64k)
                return 200, {'Content-Type': 'image/png'}, exact_64k + (b'\x00' * pad)
            return 404, {}, b''

        srv = LocalSiteServer(handler)
        try:
            cfg = self._cfg(srv, use_pillow=False)
            with self.assertRaises(fav.FetchError) as ctx1:
                fav.fetch_url(f'http://cap.com:{srv.port}/cl-big', 'cap.com', cfg, fav.MAX_ICON_BYTES)
            self.assertEqual(ctx1.exception.reason, 'too_large')

            with self.assertRaises(fav.FetchError) as ctx2:
                fav.fetch_url(f'http://cap.com:{srv.port}/stream-big', 'cap.com', cfg, fav.MAX_ICON_BYTES)
            self.assertEqual(ctx2.exception.reason, 'too_large')

            _, _, body = fav.fetch_url(
                f'http://cap.com:{srv.port}/exact-64k', 'cap.com', cfg, fav.MAX_ICON_BYTES
            )
            self.assertEqual(len(body), 64 * 1024)
        finally:
            srv.close()

    def test_enforces_strict_request_timeout(self):
        release = threading.Event()

        def handler(_host, _path, req):
            req.send_response(200)
            req.send_header('Content-Type', 'image/png')
            req.send_header('Content-Length', '100')
            req.end_headers()
            req.wfile.write(b'\x89PNG')
            req.wfile.flush()
            release.wait(timeout=2.0)
            return None, None, None

        srv = LocalSiteServer(handler)
        try:
            cfg = self._cfg(srv, connect_timeout=0.15, request_deadline=0.25, use_pillow=False)
            start = time.monotonic()
            with self.assertRaises(fav.FetchError) as ctx:
                fav.fetch_domain_icon('slow.com', cfg)
            elapsed = time.monotonic() - start
            self.assertEqual(ctx.exception.reason, 'timeout')
            self.assertLess(elapsed, 1.5)
        finally:
            release.set()
            srv.close()

    def test_redirect_limit(self):
        srv = LocalSiteServer(lambda h, p, _r: (302, {'Location': '/loop'}, b''))
        try:
            cfg = self._cfg(srv, max_redirects=2, use_pillow=False)
            with self.assertRaises(fav.FetchError) as ctx:
                fav.fetch_url(f'http://loop.com:{srv.port}/loop', 'loop.com', cfg, fav.MAX_ICON_BYTES)
            self.assertEqual(ctx.exception.reason, 'too_many_redirects')
        finally:
            srv.close()


class LinkTagParsingAndFormatTests(unittest.TestCase):
    def test_link_parser_priority_and_html_fallbacks(self):
        html = """<!doctype html>
        <html>
        <head>
          <script>/* <link rel="icon" href="/ignored-in-script.png"> */</script>
          <link rel="stylesheet" href="/app.css">
          <link rel="apple-touch-icon" sizes="180x180" href="/apple.png">
          <link rel="icon" type="image/svg+xml" href="/vector.svg">
          <link rel="shortcut icon" type="image/png" sizes="64x64" href="/big.png">
          <LINK REL="ICON" TYPE="image/png" SIZES="32x32" HREF="/exact32.png?v=1">
        </head>
        <body></body>
        </html>"""
        parser = fav.IconLinkParser()
        parser.feed(html)
        parser.close()
        links = parser.links('https://example.com/home')
        self.assertEqual(links[0], 'https://example.com/exact32.png?v=1')
        self.assertEqual(links[1], 'https://example.com/big.png')
        self.assertEqual(links[2], 'https://example.com/vector.svg')
        self.assertEqual(links[3], 'https://example.com/apple.png')
        self.assertNotIn('https://example.com/ignored-in-script.png', links)
        self.assertNotIn('https://example.com/app.css', links)

    def test_fallback_to_link_tag_skipping_third_party_link(self):
        png = make_png(24, 24)

        def handler(host, path, _req):
            if host == 'links.com' and path == '/favicon.ico':
                return 404, {}, b'missing'
            if host == 'links.com' and path == '/':
                return 301, {'Location': f'http://www.links.com:{srv.port}/'}, b''
            if host == 'www.links.com' and path == '/':
                body = (
                    f'<html><head>'
                    f'<link rel="icon" type="image/png" sizes="32x32" href="http://cdn.other.org:{srv.port}/ext.png">'
                    f'<link rel="shortcut icon" type="image/png" href="assets/brand.png">'
                    f'</head><body>body</body></html>'
                ).encode()
                return 200, {'Content-Type': 'text/html'}, body
            if host == 'www.links.com' and path == '/assets/brand.png':
                return 200, {'Content-Type': 'image/png'}, png
            return 404, {}, b''

        srv = LocalSiteServer(handler)
        try:
            cfg = fav.FetcherConfig(
                scheme='http',
                port=srv.port,
                allow_private_net=True,
                resolver=lambda h, p, _f, _t: [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', p))],
                use_pillow=False,
            )
            out_bytes, w, h = fav.fetch_domain_icon('sub.links.com', cfg)
            self.assertEqual((out_bytes, w, h), (png, 24, 24))
            self.assertNotIn('cdn.other.org', {h for h, _ in srv.requests})
        finally:
            srv.close()

    def test_pillow_converts_ico_and_fallback_skips_non_png(self):
        ico = make_ico_bmp(16, 16)
        png16 = make_png(16, 16)

        # Fallback without Pillow: PNG kept as-is, ICO skipped.
        self.assertEqual(fav.process_icon_bytes(png16, use_pillow=False), (png16, 16, 16))
        self.assertIsNone(fav.process_icon_bytes(ico, use_pillow=False))
        self.assertIsNone(fav.process_icon_bytes(b'<html>not an icon</html>', use_pillow=False))

        if fav.HAS_PILLOW:
            converted_ico = fav.process_icon_bytes(ico, use_pillow=True)
            self.assertIsNotNone(converted_ico)
            data, w, h = converted_ico
            self.assertEqual((w, h), (32, 32))
            self.assertEqual(fav._parse_png_dimensions(data), (32, 32))

            converted_png = fav.process_icon_bytes(png16, use_pillow=True)
            self.assertIsNotNone(converted_png)
            self.assertEqual(converted_png[1:], (32, 32))


class CacheExpiryAndSyncIntegrationTests(unittest.TestCase):
    def _write_router_blob(self, sync_root, router_id, domains):
        rdir = os.path.join(sync_root, router_id)
        os.makedirs(rdir, exist_ok=True)
        payload = json.dumps({
            'v': 1,
            'blob': 'favicon-domains',
            'router': router_id,
            'at': 1700000000,
            'data': domains,
        }).encode('utf-8')
        with open(os.path.join(rdir, 'favicon-domains.gz'), 'wb') as f:
            f.write(gzip.compress(payload))

    def test_30_day_cache_expiry_and_deterministic_sync_bundle(self):
        png_v1 = make_png(32, 32, color=(1, 2, 3, 255))
        png_v2 = make_png(32, 32, color=(9, 8, 7, 255))
        state = {'ver': 1, 'hits': {}}

        def handler(host, path, _req):
            state['hits'][host] = state['hits'].get(host, 0) + 1
            if host == 'alpha.com' and path == '/favicon.ico':
                return 200, {'Content-Type': 'image/png'}, png_v1 if state['ver'] == 1 else png_v2
            return 404, {}, b''

        srv = LocalSiteServer(handler)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                sync_root = os.path.join(tmp, 'sync')
                out_dir = os.path.join(sync_root, '_shared', 'favicons')
                self._write_router_blob(sync_root, 'router-a', ['sub.alpha.com', 'missing.org', '127.0.0.1'])

                # Invalid directory / gzip bomb must be ignored cleanly.
                bad_dir = os.path.join(sync_root, 'router-bad')
                os.makedirs(bad_dir)
                with open(os.path.join(bad_dir, 'favicon-domains.gz'), 'wb') as f:
                    f.write(b'not-gzip')

                cfg = fav.FetcherConfig(
                    scheme='http',
                    port=srv.port,
                    allow_private_net=True,
                    resolver=lambda h, p, _f, _t: [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', p))],
                    use_pillow=False,
                )

                t0 = 1700000000
                st1 = fav.run_cache_job(out_dir, sync_root=sync_root, cfg=cfg, now=t0)
                self.assertEqual(st1, {'total': 2, 'fetched': 2, 'cached': 0, 'ok': 1, 'errors': 1})
                self.assertEqual(state['hits'].get('alpha.com'), 1)
                self.assertEqual(state['hits'].get('missing.org'), 2)  # /favicon.ico + /

                with open(os.path.join(out_dir, 'index.json'), 'rb') as f:
                    idx_bytes_1 = f.read()
                with open(os.path.join(sync_root, '_shared', 'favicons.gz'), 'rb') as f:
                    tar_bytes_1 = f.read()
                with open(os.path.join(sync_root, '_shared', 'favicons.json'), 'rb') as f:
                    man_bytes_1 = f.read()

                # Verify deterministic bundle contents and manifest.
                man = json.loads(man_bytes_1)
                self.assertEqual(man['v'], 1)
                self.assertEqual(man['blob'], 'favicons')
                self.assertEqual(man['count'], 1)
                self.assertEqual(man['sha256'], hashlib.sha256(tar_bytes_1).hexdigest())
                with tarfile.open(fileobj=io.BytesIO(tar_bytes_1), mode='r:gz') as tf:
                    names = tf.getnames()
                    self.assertEqual(names, ['alpha.com.png', 'index.json'])
                    self.assertEqual(tf.extractfile('alpha.com.png').read(), png_v1)
                    self.assertEqual(tf.extractfile('index.json').read(), idx_bytes_1)

                # Within 30 days (day 29): neither ok nor 404 domain is re-fetched; outputs byte-identical.
                state['ver'] = 2
                st2 = fav.run_cache_job(out_dir, sync_root=sync_root, cfg=cfg, now=t0 + 29 * 86400)
                self.assertEqual(st2, {'total': 2, 'fetched': 0, 'cached': 2, 'ok': 1, 'errors': 0})
                self.assertEqual(state['hits'].get('alpha.com'), 1)
                self.assertEqual(state['hits'].get('missing.org'), 2)
                with open(os.path.join(out_dir, 'index.json'), 'rb') as f:
                    self.assertEqual(f.read(), idx_bytes_1)
                with open(os.path.join(sync_root, '_shared', 'favicons.gz'), 'rb') as f:
                    self.assertEqual(f.read(), tar_bytes_1)

                # At day 30: cache expired -> re-fetches alpha.com and updates icon to png_v2.
                st3 = fav.run_cache_job(out_dir, sync_root=sync_root, cfg=cfg, now=t0 + 30 * 86400)
                self.assertEqual(st3, {'total': 2, 'fetched': 2, 'cached': 0, 'ok': 1, 'errors': 1})
                self.assertEqual(state['hits'].get('alpha.com'), 2)
                with open(os.path.join(out_dir, 'alpha.com.png'), 'rb') as f:
                    self.assertEqual(f.read(), png_v2)

                # Also verify deterministic output if run again immediately with same state.
                with open(os.path.join(out_dir, 'index.json'), 'rb') as f:
                    idx_bytes_2 = f.read()
                with open(os.path.join(sync_root, '_shared', 'favicons.gz'), 'rb') as f:
                    tar_bytes_2 = f.read()
                fav.run_cache_job(out_dir, sync_root=sync_root, cfg=cfg, now=t0 + 30 * 86400 + 60)
                with open(os.path.join(out_dir, 'index.json'), 'rb') as f:
                    self.assertEqual(f.read(), idx_bytes_2)
                with open(os.path.join(sync_root, '_shared', 'favicons.gz'), 'rb') as f:
                    self.assertEqual(f.read(), tar_bytes_2)
        finally:
            srv.close()

    def test_gzip_bomb_rejected_and_cli_domains_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            sync_root = os.path.join(tmp, 'sync')
            rdir = os.path.join(sync_root, 'r1')
            os.makedirs(rdir)
            bomb = gzip.compress(b'A' * (fav.MAX_BLOB_JSON_BYTES + 1024))
            with open(os.path.join(rdir, 'favicon-domains.gz'), 'wb') as f:
                f.write(bomb)
            self.assertEqual(fav.collect_router_domains(sync_root), [])

            domains_txt = os.path.join(tmp, 'domains.txt')
            with open(domains_txt, 'w', encoding='utf-8') as f:
                f.write('# comment\nsub.example.com\n127.0.0.1\n')
            self.assertEqual(fav.load_domains_file(domains_txt), ['example.com'])

            out_dir = os.path.join(tmp, 'out')
            rc = fav.main(['--sync-root', sync_root, '--out-dir', out_dir, '--no-publish'])
            self.assertEqual(rc, 0)
            self.assertTrue(os.path.isfile(os.path.join(out_dir, 'index.json')))
            self.assertFalse(os.path.exists(os.path.join(sync_root, '_shared', 'favicons.gz')))


if __name__ == '__main__':
    unittest.main()
