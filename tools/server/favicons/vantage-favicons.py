#!/usr/bin/env python3
# Server-side favicon cache job for unknown domains (spec 01-flows section 7a,
# spec 06-server-sync). Reads router-pushed domain lists from vantage-sync,
# fetches favicons directly from each registrable domain with strict SSRF, size
# and timeout guards, caches at most once per 30 days, and publishes an index
# plus shared tar.gz bundle for routers to pull.
#
# Python 3.9+ standard library only (uses Pillow if importable for 32 px PNG
# conversion, otherwise keeps valid PNGs as-is and skips non-PNG formats).
# SPDX-License-Identifier: GPL-3.0-or-later

import argparse
from dataclasses import dataclass
import gzip
import hashlib
from html.parser import HTMLParser
import http.client
import io
import ipaddress
import json
import os
import re
import socket
import ssl
import struct
import sys
import tarfile
import time
from urllib.parse import urljoin, urlsplit
import zlib

try:
    from PIL import Image, ImageOps  # type: ignore
    HAS_PILLOW = True
except ImportError:
    Image = None  # type: ignore
    ImageOps = None  # type: ignore
    HAS_PILLOW = False


DEFAULT_SYNC_ROOT = os.environ.get('VANTAGE_SYNC_ROOT', '/var/lib/vantage-sync')
DEFAULT_BLOB_NAME = 'favicon-domains'
SHARED_BLOB_NAME = 'favicons'

TTL_SECONDS = 30 * 86400
MAX_ICON_BYTES = 64 * 1024
MAX_HTML_BYTES = 256 * 1024
MAX_BLOB_COMPRESSED_BYTES = 4 * 1024 * 1024
MAX_BLOB_JSON_BYTES = 4 * 1024 * 1024
MAX_DOMAINS_PER_ROUTER = 5000
MAX_FETCH_PER_RUN = 200
MAX_REDIRECTS = 3
CONNECT_TIMEOUT = 5.0
REQUEST_DEADLINE = 10.0
ICON_SIZE = 32
MAX_IMAGE_PIXELS = 4096 * 4096

ROUTER_ID_RE = re.compile(r'^[a-z0-9-]{1,32}$')
LABEL_RE = re.compile(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$')
TLD_RE = re.compile(r'^(?:[a-z]{2,63}|xn--[a-z0-9-]{1,59})$')
PNG_SIG = b'\x89PNG\r\n\x1a\n'

BLOCKED_TLDS = frozenset({
    'arpa', 'home', 'internal', 'invalid', 'lan', 'local', 'localhost', 'onion',
})

# Common two-level public suffixes so subdomains collapse to their registrable
# domain without external dependencies.
TWO_LEVEL_SUFFIXES = frozenset({
    'ac.in', 'ac.jp', 'ac.uk', 'co.id', 'co.il', 'co.in', 'co.jp', 'co.ke',
    'co.kr', 'co.nz', 'co.th', 'co.tz', 'co.uk', 'co.za', 'com.ar', 'com.au',
    'com.bd', 'com.br', 'com.cn', 'com.eg', 'com.es', 'com.fr', 'com.hk',
    'com.mx', 'com.my', 'com.ng', 'com.ph', 'com.pk', 'com.pl', 'com.sa',
    'com.sg', 'com.tr', 'com.tw', 'com.ua', 'com.vn', 'edu.au', 'go.jp',
    'gov.au', 'gov.cn', 'gov.in', 'gov.uk', 'me.uk', 'ne.jp', 'net.au',
    'net.br', 'net.cn', 'net.in', 'net.uk', 'or.jp', 'org.au', 'org.br',
    'org.cn', 'org.il', 'org.in', 'org.nz', 'org.tw', 'org.uk', 'res.in',
})


class FetchError(Exception):
    def __init__(self, reason, detail=''):
        super().__init__(detail or reason)
        self.reason = reason
        self.detail = detail


@dataclass
class FetcherConfig:
    scheme: str = 'https'
    port: int = 443
    allow_private_net: bool = False
    connect_timeout: float = CONNECT_TIMEOUT
    request_deadline: float = REQUEST_DEADLINE
    max_icon_bytes: int = MAX_ICON_BYTES
    max_html_bytes: int = MAX_HTML_BYTES
    max_redirects: int = MAX_REDIRECTS
    use_pillow: bool = HAS_PILLOW
    resolver: object = None
    ssl_context: object = None


def validate_domain(raw):
    """Validate and normalize a DNS hostname; returns None if invalid."""
    if not isinstance(raw, str):
        return None
    d = raw.strip().lower()
    if d.endswith('.'):
        d = d[:-1]
    if not d or len(d) > 253:
        return None
    try:
        ipaddress.ip_address(d.strip('[]'))
        return None
    except ValueError:
        pass
    labels = d.split('.')
    if len(labels) < 2:
        return None
    for label in labels:
        if not LABEL_RE.match(label):
            return None
    tld = labels[-1]
    if not TLD_RE.match(tld) or tld in BLOCKED_TLDS:
        return None
    return d


def registrable_domain(raw):
    """Extract the registrable domain (eTLD+1 approximation) from a valid host."""
    d = validate_domain(raw)
    if d is None:
        return None
    labels = d.split('.')
    if len(labels) >= 3 and '.'.join(labels[-2:]) in TWO_LEVEL_SUFFIXES:
        return '.'.join(labels[-3:])
    return '.'.join(labels[-2:])


def is_public_ip(ip):
    """Return True only if ip is globally routable and non-special."""
    if (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
        or not ip.is_global
    ):
        return False
    if isinstance(ip, ipaddress.IPv6Address):
        if ip.ipv4_mapped is not None and not is_public_ip(ip.ipv4_mapped):
            return False
        if ip.sixtofour is not None and not is_public_ip(ip.sixtofour):
            return False
        if ip.teredo is not None:
            if not is_public_ip(ip.teredo[0]) or not is_public_ip(ip.teredo[1]):
                return False
    return True


def resolve_and_pin(host, port, resolver=None, allow_private=False):
    """Resolve host once, verify every address is public, and return pinned list."""
    fn = resolver or socket.getaddrinfo
    try:
        infos = fn(host, port, socket.AF_UNSPEC, socket.SOCK_STREAM)
    except OSError as exc:
        raise FetchError('dns_error', str(exc)) from exc
    if not infos:
        raise FetchError('dns_error', 'no addresses')

    validated = []
    seen = set()
    for family, _, _, _, sockaddr in infos:
        if not sockaddr:
            continue
        ip_str = sockaddr[0]
        if '%' in ip_str:
            raise FetchError('ssrf_blocked', f'scoped address {ip_str}')
        try:
            ip = ipaddress.ip_address(ip_str)
        except ValueError as exc:
            raise FetchError('dns_error', str(exc)) from exc
        if not allow_private and not is_public_ip(ip):
            raise FetchError('ssrf_blocked', f'non-public address {ip}')
        key = (family, str(ip))
        if key not in seen:
            seen.add(key)
            validated.append(key)

    if not validated:
        raise FetchError('dns_error', 'no usable addresses')
    # Prefer IPv4 when both families exist, preserving order within family.
    v4 = [entry for entry in validated if entry[0] == socket.AF_INET]
    v6 = [entry for entry in validated if entry[0] != socket.AF_INET]
    return (v4 + v6)[0]


def _connect_pinned_socket(family, pinned_ip, port, timeout):
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        sock.settimeout(timeout)
        sock.connect((pinned_ip, port))
        return sock
    except BaseException:
        sock.close()
        raise


class PinnedHTTPConnection(http.client.HTTPConnection):
    def __init__(self, host, port, pinned_family, pinned_ip, timeout=CONNECT_TIMEOUT):
        super().__init__(host, port=port, timeout=timeout)
        self._pinned_family = pinned_family
        self._pinned_ip = pinned_ip

    def connect(self):
        self.sock = _connect_pinned_socket(
            self._pinned_family, self._pinned_ip, self.port, self.timeout
        )


class PinnedHTTPSConnection(http.client.HTTPSConnection):
    def __init__(
        self, host, port, pinned_family, pinned_ip, timeout=CONNECT_TIMEOUT, context=None
    ):
        super().__init__(host, port=port, timeout=timeout, context=context)
        self._pinned_family = pinned_family
        self._pinned_ip = pinned_ip

    def connect(self):
        raw_sock = _connect_pinned_socket(
            self._pinned_family, self._pinned_ip, self.port, self.timeout
        )
        try:
            self.sock = self._context.wrap_socket(raw_sock, server_hostname=self.host)
        except BaseException:
            raw_sock.close()
            raise


def _parse_size_hint(sizes_attr):
    if not sizes_attr:
        return (2, 0)
    best = None
    for tok in sizes_attr.lower().split():
        if tok == 'any':
            cand = (1, 0)
        elif 'x' in tok:
            parts = tok.split('x', 1)
            if parts[0].isdigit() and parts[1].isdigit():
                w, h = int(parts[0]), int(parts[1])
                if w == h == ICON_SIZE:
                    cand = (0, 0)
                elif min(w, h) >= ICON_SIZE:
                    cand = (0, min(w, h) - ICON_SIZE + 1)
                else:
                    cand = (0, 10000 + (ICON_SIZE - min(w, h)))
            else:
                continue
        else:
            continue
        if best is None or cand < best:
            best = cand
    return best if best is not None else (2, 0)


class IconLinkParser(HTMLParser):
    """Extract candidate icon hrefs from HTML <link> tags in priority order."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self._candidates = []
        self._skip_depth = 0

    def handle_starttag(self, tag, attrs):
        t = tag.lower()
        if t in ('script', 'style', 'template', 'svg'):
            self._skip_depth += 1
            return
        if self._skip_depth > 0 or t != 'link':
            return
        attr_map = {}
        for k, v in attrs:
            if k:
                attr_map[k.lower()] = v or ''
        rel_tokens = set(attr_map.get('rel', '').lower().split())
        href = attr_map.get('href', '').strip()
        if not href or not rel_tokens:
            return
        if 'icon' in rel_tokens:
            rel_rank = 0
        elif 'apple-touch-icon' in rel_tokens or 'apple-touch-icon-precomposed' in rel_tokens:
            rel_rank = 1
        else:
            return

        mime = attr_map.get('type', '').split(';', 1)[0].strip().lower()
        if mime in ('image/png', 'image/x-png'):
            type_rank = 0
        elif mime in ('image/x-icon', 'image/vnd.microsoft.icon', 'image/ico'):
            type_rank = 1
        elif not mime:
            type_rank = 2
        elif mime == 'image/svg+xml':
            type_rank = 4
        else:
            type_rank = 3

        size_rank = _parse_size_hint(attr_map.get('sizes', ''))
        self._candidates.append(((rel_rank, type_rank, size_rank, len(self._candidates)), href))

    def handle_endtag(self, tag):
        if tag.lower() in ('script', 'style', 'template', 'svg') and self._skip_depth > 0:
            self._skip_depth -= 1

    def links(self, base_url):
        ordered = [href for _, href in sorted(self._candidates, key=lambda item: item[0])]
        out = []
        seen = set()
        for href in ordered:
            abs_url = urljoin(base_url, href)
            if abs_url not in seen:
                seen.add(abs_url)
                out.append(abs_url)
        return out


def _validate_target_url(url, expected_reg_domain, cfg):
    parts = urlsplit(url)
    if parts.scheme.lower() != cfg.scheme:
        raise FetchError('invalid_scheme', parts.scheme)
    if parts.username or parts.password:
        raise FetchError('invalid_url', 'userinfo not allowed')
    host = validate_domain(parts.hostname or '')
    if host is None:
        raise FetchError('invalid_domain', parts.hostname or '')
    if registrable_domain(host) != expected_reg_domain:
        raise FetchError('third_party_blocked', host)
    port = parts.port
    if port is None:
        port = cfg.port
    elif port != cfg.port:
        raise FetchError('invalid_port', str(port))
    path = parts.path or '/'
    if parts.query:
        path = f'{path}?{parts.query}'
    return host, port, path


def _read_capped(resp, max_bytes, deadline, sock=None, stop_at_head_end=False):
    cl = resp.getheader('Content-Length')
    if cl is not None:
        try:
            cl_int = int(cl.strip())
        except ValueError:
            cl_int = -1
        if cl_int > max_bytes:
            raise FetchError('too_large', f'content-length {cl_int}')

    buf = bytearray()
    while True:
        remaining_time = deadline - time.monotonic()
        if remaining_time <= 0:
            raise FetchError('timeout', 'request deadline exceeded')
        if sock is not None:
            sock.settimeout(remaining_time)
        chunk = resp.read(min(8192, max_bytes - len(buf) + 1))
        if not chunk:
            break
        buf.extend(chunk)
        if len(buf) > max_bytes:
            raise FetchError('too_large', f'body exceeds {max_bytes}')
        if stop_at_head_end and b'</head>' in buf.lower():
            break
    return bytes(buf)


def fetch_url(url, expected_reg_domain, cfg, max_bytes, stop_at_head_end=False):
    """Fetch a single URL from expected_reg_domain with SSRF pinning, caps and timeouts."""
    deadline = time.monotonic() + cfg.request_deadline
    current_url = url
    ssl_ctx = cfg.ssl_context
    if cfg.scheme == 'https' and ssl_ctx is None:
        ssl_ctx = ssl.create_default_context()

    for _ in range(cfg.max_redirects + 1):
        host, port, path = _validate_target_url(current_url, expected_reg_domain, cfg)
        family, pinned_ip = resolve_and_pin(
            host, port, resolver=cfg.resolver, allow_private=cfg.allow_private_net
        )
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise FetchError('timeout', 'request deadline exceeded')
        timeout = min(cfg.connect_timeout, remaining)

        if cfg.scheme == 'https':
            conn = PinnedHTTPSConnection(
                host, port, family, pinned_ip, timeout=timeout, context=ssl_ctx
            )
        else:
            conn = PinnedHTTPConnection(host, port, family, pinned_ip, timeout=timeout)

        try:
            host_header = host if (
                (cfg.scheme == 'https' and port == 443) or (cfg.scheme == 'http' and port == 80)
            ) else f'{host}:{port}'
            conn.request(
                'GET',
                path,
                headers={
                    'Host': host_header,
                    'User-Agent': 'vantage-favicons/1',
                    'Accept': 'text/html,image/png,image/x-icon,image/*;q=0.8,*/*;q=0.1',
                    'Accept-Encoding': 'identity',
                    'Connection': 'close',
                },
            )
            resp = conn.getresponse()
            try:
                if resp.status in (301, 302, 303, 307, 308):
                    loc = resp.getheader('Location')
                    if not loc:
                        raise FetchError('http_error', f'redirect {resp.status} without location')
                    current_url = urljoin(current_url, loc.strip())
                    continue
                if resp.status != 200:
                    raise FetchError('http_error', f'status {resp.status}')
                body = _read_capped(
                    resp, max_bytes, deadline, sock=conn.sock, stop_at_head_end=stop_at_head_end
                )
                ctype = (resp.getheader('Content-Type') or '').split(';', 1)[0].strip().lower()
                return current_url, ctype, body
            finally:
                resp.close()
        except FetchError:
            raise
        except (TimeoutError, socket.timeout) as exc:
            raise FetchError('timeout', str(exc)) from exc
        except (OSError, http.client.HTTPException, ssl.SSLError) as exc:
            raise FetchError('network_error', str(exc)) from exc
        finally:
            conn.close()

    raise FetchError('too_many_redirects', 'redirect limit exceeded')


def _parse_png_dimensions(raw):
    if len(raw) < 24 or not raw.startswith(PNG_SIG) or raw[12:16] != b'IHDR':
        return None
    w, h = struct.unpack('>II', raw[16:24])
    if w < 1 or h < 1 or w > 4096 or h > 4096:
        return None
    return w, h


def process_icon_bytes(raw, use_pillow=HAS_PILLOW, max_bytes=MAX_ICON_BYTES):
    """Convert raw icon bytes to 32 px PNG with Pillow, or keep PNG as-is else skip."""
    if not raw or len(raw) > max_bytes:
        return None

    if use_pillow and Image is not None:
        old_max = Image.MAX_IMAGE_PIXELS
        Image.MAX_IMAGE_PIXELS = MAX_IMAGE_PIXELS
        try:
            with Image.open(io.BytesIO(raw)) as img:
                img.load()
                if img.width < 1 or img.height < 1:
                    return None
                rgba = img.convert('RGBA')
                resample = getattr(getattr(Image, 'Resampling', Image), 'LANCZOS')
                if rgba.size != (ICON_SIZE, ICON_SIZE):
                    rgba = rgba.resize((ICON_SIZE, ICON_SIZE), resample)
                out = io.BytesIO()
                rgba.save(out, format='PNG', optimize=True)
                png_bytes = out.getvalue()
        except Exception:
            return None
        finally:
            Image.MAX_IMAGE_PIXELS = old_max
        if not png_bytes or len(png_bytes) > max_bytes:
            return None
        return png_bytes, ICON_SIZE, ICON_SIZE

    dims = _parse_png_dimensions(raw)
    if dims is None:
        return None
    return raw, dims[0], dims[1]


def fetch_domain_icon(domain, cfg):
    """Fetch and normalize favicon for a validated registrable domain."""
    reg = registrable_domain(domain)
    if reg is None:
        raise FetchError('invalid_domain', domain)

    base = f'{cfg.scheme}://{reg}' if (
        (cfg.scheme == 'https' and cfg.port == 443) or (cfg.scheme == 'http' and cfg.port == 80)
    ) else f'{cfg.scheme}://{reg}:{cfg.port}'

    last_err = FetchError('not_found', 'no icon')
    try:
        _, _, body = fetch_url(f'{base}/favicon.ico', reg, cfg, cfg.max_icon_bytes)
        processed = process_icon_bytes(
            body, use_pillow=cfg.use_pillow, max_bytes=cfg.max_icon_bytes
        )
        if processed is not None:
            return processed
        last_err = FetchError('skipped_format', 'favicon.ico not convertible')
    except FetchError as exc:
        if exc.reason in ('ssrf_blocked', 'timeout'):
            raise
        last_err = exc

    try:
        final_url, ctype, html_bytes = fetch_url(
            f'{base}/', reg, cfg, cfg.max_html_bytes, stop_at_head_end=True
        )
    except FetchError as exc:
        if exc.reason in ('ssrf_blocked', 'timeout'):
            raise
        raise last_err if last_err.reason != 'not_found' else exc

    if ctype and 'html' not in ctype and 'xhtml' not in ctype:
        raise last_err

    parser = IconLinkParser()
    parser.feed(html_bytes.decode('utf-8', errors='replace'))
    parser.close()
    candidates = parser.links(final_url)
    if not candidates:
        raise last_err

    for icon_url in candidates[:5]:
        try:
            _, _, body = fetch_url(icon_url, reg, cfg, cfg.max_icon_bytes)
        except FetchError as exc:
            if exc.reason == 'ssrf_blocked':
                raise
            last_err = exc
            continue
        processed = process_icon_bytes(
            body, use_pillow=cfg.use_pillow, max_bytes=cfg.max_icon_bytes
        )
        if processed is not None:
            return processed
        last_err = FetchError('skipped_format', 'linked icon not convertible')

    raise last_err


def _decompress_capped(data, max_bytes):
    dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
    out = dec.decompress(data, max_bytes + 1)
    if len(out) > max_bytes or dec.unconsumed_tail:
        raise ValueError('decompressed blob exceeds cap')
    tail = dec.flush(max_bytes - len(out) + 1)
    out += tail
    if len(out) > max_bytes:
        raise ValueError('decompressed blob exceeds cap')
    return out


def _extract_domains_from_obj(obj):
    if isinstance(obj, dict):
        data = obj.get('data', obj.get('domains', []))
        if isinstance(data, dict):
            data = data.get('domains', [])
    elif isinstance(obj, list):
        data = obj
    else:
        return []
    if not isinstance(data, list):
        return []
    domains = []
    for item in data[:MAX_DOMAINS_PER_ROUTER]:
        reg = registrable_domain(item) if isinstance(item, str) else None
        if reg is not None:
            domains.append(reg)
    return domains


def collect_router_domains(sync_root, blob_name=DEFAULT_BLOB_NAME):
    """Read and validate domains pushed by routers to vantage-sync."""
    if not os.path.isdir(sync_root):
        return []
    domains = set()
    try:
        entries = sorted(os.scandir(sync_root), key=lambda e: e.name)
    except OSError:
        return []

    for entry in entries:
        if entry.name.startswith('_') or not ROUTER_ID_RE.match(entry.name):
            continue
        if not entry.is_dir(follow_symlinks=False):
            continue
        blob_path = os.path.join(entry.path, f'{blob_name}.gz')
        if not os.path.isfile(blob_path) or os.path.islink(blob_path):
            continue
        try:
            with open(blob_path, 'rb') as f:
                raw = f.read(MAX_BLOB_COMPRESSED_BYTES + 1)
            if len(raw) > MAX_BLOB_COMPRESSED_BYTES:
                continue
            payload = _decompress_capped(raw, MAX_BLOB_JSON_BYTES)
            obj = json.loads(payload.decode('utf-8'))
        except (OSError, ValueError, UnicodeDecodeError, zlib.error):
            continue
        for dom in _extract_domains_from_obj(obj):
            domains.add(dom)
    return sorted(domains)


def load_domains_file(path):
    """Load domains from a JSON list/object or newline-delimited text file."""
    with open(path, 'r', encoding='utf-8') as f:
        text = f.read(MAX_BLOB_JSON_BYTES)
    stripped = text.strip()
    if not stripped:
        return []
    if stripped.startswith('{') or stripped.startswith('['):
        obj = json.loads(stripped)
        return sorted(set(_extract_domains_from_obj(obj)))
    out = set()
    for line in text.splitlines():
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        reg = registrable_domain(line)
        if reg is not None:
            out.add(reg)
    return sorted(out)


def write_atomic(path, data, mode=0o644):
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, mode=0o755, exist_ok=True)
    tmp = f'{path}.tmp.{os.getpid()}'
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        view = memoryview(data)
        while view:
            n = os.write(fd, view)
            view = view[n:]
        os.fsync(fd)
    finally:
        os.close(fd)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def _deterministic_json(obj):
    return (json.dumps(obj, sort_keys=True, indent=2) + '\n').encode('utf-8')


def _build_tar_gz(files_map):
    """Build a deterministic gzipped tar archive from {arcname: bytes}."""
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode='wb', mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode='w') as tf:
            for name in sorted(files_map):
                data = files_map[name]
                ti = tarfile.TarInfo(name=name)
                ti.size = len(data)
                ti.mode = 0o644
                ti.mtime = 0
                ti.uid = 0
                ti.gid = 0
                ti.uname = ''
                ti.gname = ''
                tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def _load_state(path):
    try:
        with open(path, 'r', encoding='utf-8') as f:
            obj = json.load(f)
        if isinstance(obj, dict) and isinstance(obj.get('domains'), dict):
            return obj['domains']
    except (OSError, ValueError):
        pass
    return {}


def run_cache_job(
    out_dir,
    sync_root=DEFAULT_SYNC_ROOT,
    domains_file=None,
    extra_domains=None,
    cfg=None,
    now=None,
    ttl_seconds=TTL_SECONDS,
    max_fetch=MAX_FETCH_PER_RUN,
    publish_shared=True,
):
    """Run one favicon cache refresh pass and write deterministic outputs."""
    cfg = cfg or FetcherConfig()
    now_ts = int(time.time() if now is None else now)
    os.makedirs(out_dir, mode=0o755, exist_ok=True)

    state_path = os.path.join(out_dir, 'state.json')
    index_path = os.path.join(out_dir, 'index.json')
    state = _load_state(state_path)

    requested = set(collect_router_domains(sync_root))
    if domains_file:
        requested.update(load_domains_file(domains_file))
    if extra_domains:
        for d in extra_domains:
            reg = registrable_domain(d)
            if reg is not None:
                requested.add(reg)

    # Prune expired entries no longer requested by any router.
    for dom in list(state.keys()):
        if dom not in requested:
            entry = state[dom]
            checked_at = entry.get('checked_at', 0) if isinstance(entry, dict) else 0
            if now_ts - checked_at >= ttl_seconds:
                state.pop(dom, None)
                icon_file = os.path.join(out_dir, f'{dom}.png')
                if os.path.exists(icon_file):
                    os.unlink(icon_file)

    fetches = 0
    stats = {'total': len(requested), 'fetched': 0, 'cached': 0, 'ok': 0, 'errors': 0}

    for dom in sorted(requested):
        entry = state.get(dom)
        if isinstance(entry, dict):
            age = now_ts - int(entry.get('checked_at', 0))
            if age < ttl_seconds:
                stats['cached'] += 1
                continue

        if fetches >= max_fetch:
            continue
        fetches += 1
        stats['fetched'] += 1
        icon_file = os.path.join(out_dir, f'{dom}.png')

        try:
            png_bytes, width, height = fetch_domain_icon(dom, cfg)
            write_atomic(icon_file, png_bytes, mode=0o644)
            state[dom] = {
                'status': 'ok',
                'checked_at': now_ts,
                'fetched_at': now_ts,
                'sha256': hashlib.sha256(png_bytes).hexdigest(),
                'bytes': len(png_bytes),
                'width': width,
                'height': height,
            }
        except FetchError as exc:
            if os.path.exists(icon_file):
                os.unlink(icon_file)
            state[dom] = {
                'status': exc.reason,
                'checked_at': now_ts,
            }
            stats['errors'] += 1

    # Assemble deterministic index.json and bundle contents from valid cached icons.
    icons_index = {}
    tar_files = {}
    for dom in sorted(state.keys()):
        entry = state[dom]
        if not isinstance(entry, dict) or entry.get('status') != 'ok':
            continue
        fname = f'{dom}.png'
        icon_file = os.path.join(out_dir, fname)
        try:
            with open(icon_file, 'rb') as f:
                data = f.read(MAX_ICON_BYTES + 1)
        except OSError:
            continue
        if not data or len(data) > MAX_ICON_BYTES:
            continue
        sha = hashlib.sha256(data).hexdigest()
        icons_index[dom] = {
            'file': fname,
            'sha256': sha,
            'bytes': len(data),
            'width': int(entry.get('width', ICON_SIZE)),
            'height': int(entry.get('height', ICON_SIZE)),
            'fetched_at': int(entry.get('fetched_at', entry.get('checked_at', 0))),
        }
        tar_files[fname] = data

    stats['ok'] = len(icons_index)
    index_obj = {
        'v': 1,
        'ttl_days': ttl_seconds // 86400,
        'icons': icons_index,
    }
    index_bytes = _deterministic_json(index_obj)
    tar_files['index.json'] = index_bytes

    write_atomic(state_path, _deterministic_json({'v': 1, 'domains': state}), mode=0o600)
    _write_if_changed(index_path, index_bytes, mode=0o644)

    if publish_shared and sync_root:
        shared_dir = os.path.join(sync_root, '_shared')
        os.makedirs(shared_dir, mode=0o755, exist_ok=True)
        tar_bytes = _build_tar_gz(tar_files)
        tar_path = os.path.join(shared_dir, f'{SHARED_BLOB_NAME}.gz')
        manifest_path = os.path.join(shared_dir, f'{SHARED_BLOB_NAME}.json')
        manifest_obj = {
            'v': 1,
            'blob': SHARED_BLOB_NAME,
            'count': len(icons_index),
            'bytes': len(tar_bytes),
            'sha256': hashlib.sha256(tar_bytes).hexdigest(),
            'index_sha256': hashlib.sha256(index_bytes).hexdigest(),
        }
        _write_if_changed(tar_path, tar_bytes, mode=0o644)
        _write_if_changed(manifest_path, _deterministic_json(manifest_obj), mode=0o644)

    return stats


def _write_if_changed(path, data, mode=0o644):
    try:
        with open(path, 'rb') as f:
            if f.read() == data:
                return False
    except OSError:
        pass
    write_atomic(path, data, mode=mode)
    return True


def main(argv=None):
    p = argparse.ArgumentParser(description='Vantage server-side favicon cache job')
    p.add_argument('--sync-root', default=DEFAULT_SYNC_ROOT, help='vantage-sync data root')
    p.add_argument('--out-dir', default=None, help='cache & output directory (default: <sync-root>/_shared/favicons)')
    p.add_argument('--domains-file', default=None, help='optional extra domain list file')
    p.add_argument('--max-fetch', type=int, default=MAX_FETCH_PER_RUN, help='max domains fetched per run')
    p.add_argument('--no-publish', action='store_true', help='skip writing _shared/favicons.{gz,json}')
    args = p.parse_args(argv)

    out_dir = args.out_dir or os.path.join(args.sync_root, '_shared', SHARED_BLOB_NAME)
    stats = run_cache_job(
        out_dir=out_dir,
        sync_root=args.sync_root,
        domains_file=args.domains_file,
        max_fetch=args.max_fetch,
        publish_shared=not args.no_publish,
    )
    sys.stderr.write(
        'vantage-favicons total=%d cached=%d fetched=%d ok=%d errors=%d\n'
        % (stats['total'], stats['cached'], stats['fetched'], stats['ok'], stats['errors'])
    )
    return 0


if __name__ == '__main__':
    sys.exit(main())
