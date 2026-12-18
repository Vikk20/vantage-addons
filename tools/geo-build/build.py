#!/usr/bin/env python3
"""Offline VGEO v1 GeoIP database builder (Python 3.9+ stdlib only)."""

import argparse
from datetime import datetime, timezone
import gzip
import hashlib
import heapq
import io
import json
import os
import random
import re
import socket
import struct
import sys
import tempfile
import time
import urllib.request
import zlib

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import reader as vgeo_reader  # noqa: E402

MAX_SIZE = 16 * 1024 * 1024
V4_LIMIT = 1 << 32
V6_LIMIT = 1 << 128
NO_CC = 255
NO_ASN = 0xFFFFFF
NO_OWNER = 0xFFFF

FLAG_NAMES = {
    "cdn": 1,
    "access": 2,
    "cloud": 4,
    "mobile": 8,
}

HANDLE_RE = re.compile(r"^([A-Z0-9][A-Z0-9_-]*)(?:\s+-\s+|\s+)(.+)$")
ACCESS_RE = re.compile(r"(?:broadband|telecom|mobile|cable|dsl|fiber|fibre|wireless|cellular)", re.IGNORECASE)
ACCESS_EXCL_RE = re.compile(r"(?:cloud|hosting|data ?center|cdn)", re.IGNORECASE)
MONTH_RE = re.compile(r"^\d{4}-\d{2}$")
MONTH_IN_NAME_RE = re.compile(r"(\d{4}-\d{2})")


def clean_asn_name(raw, asn):
    """Clean iptoasn AS description and cap at 64 UTF-8 bytes."""
    s = " ".join((raw or "").split())
    m = HANDLE_RE.match(s)
    if m:
        tok, rest = m.group(1), m.group(2).strip()
        if (
            any("A" <= ch <= "Z" for ch in tok)
            and len(rest) > 3
            and ("-" in tok or len(tok) >= 3 or " - " in s[: len(tok) + 4])
        ):
            s = rest
    s = " ".join(s.split())
    if not s or s.lower() == "none":
        s = f"AS{asn}"
    b = s.encode("utf-8")
    if len(b) > 64:
        s = b[:64].decode("utf-8", "ignore")
    return s


def truncate_utf8(s, max_bytes=64):
    """Truncate string on a valid UTF-8 boundary within max_bytes."""
    b = s.encode("utf-8")
    if len(b) <= max_bytes:
        return b
    return b[:max_bytes].decode("utf-8", "ignore").encode("utf-8")


def norm_cc(raw):
    """Normalize a 2-letter country code; return None for unknown/ZZ."""
    cc = (raw or "").strip().upper()
    if len(cc) == 2 and cc.isascii() and cc.isalpha() and cc != "ZZ":
        return cc
    return None


def parse_ip(s):
    """Parse IPv4 or IPv6 address string -> (is_v6, int_val)."""
    s = s.strip()
    if ":" not in s:
        try:
            raw = socket.inet_pton(socket.AF_INET, s)
            return False, int.from_bytes(raw, "big")
        except OSError:
            pass
    try:
        raw = socket.inet_pton(socket.AF_INET6, s)
        return True, int.from_bytes(raw, "big")
    except OSError as exc:
        raise ValueError(f"invalid IP address: {s!r}") from exc


def parse_cidr(s):
    """Parse IPv4/IPv6 CIDR string -> (is_v6, start_int, end_incl_int)."""
    addr_str, prefix_str = s.strip().split("/", 1)
    v6, addr = parse_ip(addr_str)
    prefix = int(prefix_str)
    bits = 128 if v6 else 32
    if prefix < 0 or prefix > bits:
        raise ValueError(f"invalid prefix length: {s!r}")
    mask = ((1 << bits) - 1) ^ ((1 << (bits - prefix)) - 1) if prefix < bits else ((1 << bits) - 1)
    start = addr & mask
    end = start | ((1 << (bits - prefix)) - 1)
    return v6, start, end


def open_text_auto(path):
    """Open plain or gzip-compressed UTF-8 text file based on magic bytes."""
    with io.open(path, "rb") as probe:
        magic = probe.read(2)
    if magic == b"\x1f\x8b":
        return gzip.open(path, "rt", encoding="utf-8", errors="replace", newline="")
    return io.open(path, "rt", encoding="utf-8", errors="replace", newline="")


def parse_owners(path):
    """Parse owners.tsv -> (owners_list, asn_to_owner_idx)."""
    owners = []
    asn_map = {}
    if not path:
        return owners, asn_map
    entries = []
    with io.open(path, "rt", encoding="utf-8", errors="replace") as fh:
        for lineno, line in enumerate(fh, 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3:
                raise ValueError(f"{path}:{lineno}: expected at least 3 tab-separated columns")
            oid = parts[0].strip()
            dname = parts[1].strip()
            flags_str = parts[2].strip()
            flags = 0
            if flags_str and flags_str != "-":
                for tok in flags_str.split(","):
                    tok = tok.strip().lower()
                    if not tok or tok == "-":
                        continue
                    if tok in FLAG_NAMES:
                        flags |= FLAG_NAMES[tok]
                    elif tok.isdigit():
                        flags |= int(tok)
                    else:
                        raise ValueError(f"{path}:{lineno}: unknown owner flag {tok!r}")
            asns = []
            if len(parts) >= 4 and parts[3].strip():
                for a in parts[3].split(","):
                    a = a.strip()
                    if a:
                        asns.append(int(a))
            entries.append((oid, dname, flags, asns))

    entries.sort(key=lambda e: e[0])
    for idx, (oid, dname, flags, asns) in enumerate(entries):
        owners.append((oid, dname, flags))
        for asn in asns:
            asn_map[asn] = idx
    return owners, asn_map


def parse_country_csv(path):
    """Parse DB-IP country CSV -> (v4_intervals, v6_intervals, cc_set)."""
    import csv

    v4 = []
    v6 = []
    ccs = set()
    with open_text_auto(path) as fh:
        reader = csv.reader(fh)
        for row in reader:
            if not row or row[0].lstrip().startswith("#"):
                continue
            if len(row) == 2 and "/" in row[0]:
                is_v6, s, e = parse_cidr(row[0])
                cc = norm_cc(row[1])
            elif len(row) >= 3:
                is_v6, s = parse_ip(row[0])
                is_v6_e, e = parse_ip(row[1])
                if is_v6 != is_v6_e or s > e:
                    continue
                cc = norm_cc(row[2])
            else:
                continue
            if cc is not None:
                ccs.add(cc)
            val = cc if cc is not None else NO_CC
            item = (s, e + 1, val)
            if is_v6:
                v6.append(item)
            else:
                v4.append(item)
    return v4, v6, ccs


def parse_asn_tsv(path):
    """Parse iptoasn TSV -> (v4_intervals, v6_intervals, asn_meta, reg_ccs)."""
    v4 = []
    v6 = []
    asn_meta = {}
    reg_ccs = set()
    with open_text_auto(path) as fh:
        for line in fh:
            line = line.rstrip("\r\n")
            if not line or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) == 2 and "/" in parts[0]:
                is_v6, s, e = parse_cidr(parts[0])
                asn = int(parts[1])
                reg_cc = None
                desc = ""
            elif len(parts) >= 3:
                is_v6, s = parse_ip(parts[0])
                is_v6_e, e = parse_ip(parts[1])
                if is_v6 != is_v6_e or s > e:
                    continue
                asn = int(parts[2])
                reg_cc = norm_cc(parts[3]) if len(parts) >= 4 else None
                desc = parts[4] if len(parts) >= 5 else ""
            else:
                continue
            if asn <= 0 or asn > 0xFFFFFFFF:
                continue
            if reg_cc is not None:
                reg_ccs.add(reg_cc)
            if asn not in asn_meta:
                asn_meta[asn] = (reg_cc, clean_asn_name(desc, asn))
            else:
                prev_cc, prev_name = asn_meta[asn]
                if prev_cc is None and reg_cc is not None:
                    asn_meta[asn] = (reg_cc, prev_name)
            item = (s, e + 1, asn)
            if is_v6:
                v6.append(item)
            else:
                v4.append(item)
    return v4, v6, asn_meta, reg_ccs


def flatten_intervals(intervals, sentinel_none):
    """Resolve overlaps (most-specific-wins, later on tie) into sorted disjoint intervals."""
    if not intervals:
        return []

    # Fast check: already sorted and disjoint?
    disjoint = True
    prev_e = -1
    for s, e, _ in intervals:
        if s < prev_e:
            disjoint = False
            break
        prev_e = e

    if disjoint:
        out = []
        for s, e, val in intervals:
            if val == sentinel_none:
                continue
            if out and out[-1][1] == s and out[-1][2] == val:
                out[-1] = (out[-1][0], e, val)
            else:
                out.append((s, e, val))
        return out

    # Event-sweep with min-heap keyed by (span, -input_idx)
    events = []
    for idx, (s, e, val) in enumerate(intervals):
        events.append((s, 1, e - s, -idx, e, val))
        events.append((e, 0, 0, 0, 0, 0))
    events.sort(key=lambda x: x[0])

    heap = []
    out = []
    n_ev = len(events)
    i = 0
    pos = events[0][0]
    while i < n_ev:
        while i < n_ev and events[i][0] == pos:
            _, kind, span, neg_idx, end, val = events[i]
            if kind == 1:
                heapq.heappush(heap, (span, neg_idx, end, val))
            i += 1
        while heap and heap[0][2] <= pos:
            heapq.heappop(heap)
        if i >= n_ev:
            break
        nxt = events[i][0]
        if heap and nxt > pos:
            val = heap[0][3]
            if val != sentinel_none:
                if out and out[-1][1] == pos and out[-1][2] == val:
                    out[-1] = (out[-1][0], nxt, val)
                else:
                    out.append((pos, nxt, val))
        pos = nxt
    return out


def sweep_merge(cc_list, asn_list, limit):
    """Merge disjoint sorted cc and asn intervals over [0, limit)."""
    out = []
    pos = 0
    i = 0
    j = 0
    nc = len(cc_list)
    na = len(asn_list)
    while pos < limit:
        while i < nc and cc_list[i][1] <= pos:
            i += 1
        while j < na and asn_list[j][1] <= pos:
            j += 1
        c_cur = cc_list[i] if (i < nc and cc_list[i][0] <= pos) else None
        a_cur = asn_list[j] if (j < na and asn_list[j][0] <= pos) else None
        next_c = c_cur[1] if c_cur is not None else (cc_list[i][0] if i < nc else limit)
        next_a = a_cur[1] if a_cur is not None else (asn_list[j][0] if j < na else limit)
        nxt = next_c if next_c < next_a else next_a
        cc_val = c_cur[2] if c_cur is not None else NO_CC
        asn_val = a_cur[2] if a_cur is not None else NO_ASN
        if out and out[-1][2] == cc_val and out[-1][3] == asn_val:
            out[-1] = (out[-1][0], nxt, cc_val, asn_val)
        else:
            out.append((pos, nxt, cc_val, asn_val))
        pos = nxt
    return out


def truncate_v6_to_64(merged128):
    """Truncate contiguous 128-bit intervals to /64 starts; lower range wins splits."""
    out = []
    cur64 = 0
    for s128, e128, cc_val, asn_val in merged128:
        e64_excl = ((e128 - 1) >> 64) + 1
        if e64_excl <= cur64:
            continue
        start64 = s128 >> 64
        if start64 < cur64:
            start64 = cur64
        if out and out[-1][1] == cc_val and out[-1][2] == asn_val:
            pass
        else:
            out.append((start64, cc_val, asn_val))
        cur64 = e64_excl
    return out


def fetch_sources(month, tmpdir):
    """Download DB-IP Lite country CSV and iptoasn TSV with 120s timeout and gzip check."""
    urls = [
        ("dbip", f"https://download.db-ip.com/free/dbip-country-lite-{month}.csv.gz"),
        ("asn", "https://iptoasn.com/data/ip2asn-combined.tsv.gz"),
    ]
    paths = {}
    source_meta = []
    for key, url in urls:
        fname = os.path.basename(url)
        dst = os.path.join(tmpdir, fname)
        req = urllib.request.Request(url, headers={"User-Agent": "vantage-geo-build/1.0"})
        with urllib.request.urlopen(req, timeout=120) as resp, io.open(dst, "wb") as out:
            while True:
                chunk = resp.read(65536)
                if not chunk:
                    break
                out.write(chunk)
        # Verify gzip integrity by reading entire decompressed stream
        with gzip.open(dst, "rb") as gz:
            while gz.read(65536):
                pass
        paths[key] = dst
        source_meta.append({"name": key, "url": url})
    return paths["dbip"], paths["asn"], source_meta


def sha256_file(path):
    h = hashlib.sha256()
    with io.open(path, "rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def self_check_db(vgeo_path, v4_entries, v6_entries, asn_list, asn_meta, owners, cc_list, seed=0x5647454F):
    """Open output with reader.py and verify 1,000 random + edge addresses."""
    g = vgeo_reader.open_db(vgeo_path, verify_crc=True)
    if isinstance(g, dict):
        raise RuntimeError(f"reader failed to open {vgeo_path}: {g}")
    try:
        rng = random.Random(seed)
        # Build lookup helpers for expected records
        def expected_for(cc_idx, asn_idx):
            cc = cc_list[cc_idx] if cc_idx != NO_CC else None
            if asn_idx == NO_ASN:
                return {"cc": cc, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}
            asn, owner_idx, a_flags, _, _ = asn_list[asn_idx]
            _, asn_name = asn_meta[asn]
            owner = None
            owner_name = None
            flags = a_flags
            if owner_idx != NO_OWNER:
                oid, oname, oflags = owners[owner_idx]
                owner, owner_name = oid, oname
                flags |= oflags
            return {
                "cc": cc,
                "asn": asn,
                "asn_name": asn_name,
                "owner": owner,
                "owner_name": owner_name,
                "flags": flags,
            }

        # Sample up to 1,000 addresses (mix of IPv4 and IPv6 edges + random)
        from bisect import bisect_right

        starts4 = [r[0] for r in v4_entries]
        starts6 = [r[0] for r in v6_entries]

        n_v4_samples = 700 if v6_entries else 1000
        n_v6_samples = 300 if v6_entries else 0

        # Include first/last edges of some ranges plus random 32-bit values
        v4_ips = [0, 0xFFFFFFFF]
        if v4_entries:
            for _ in range(min(200, len(v4_entries))):
                idx = rng.randrange(len(v4_entries))
                v4_ips.append(v4_entries[idx][0])
                nxt = v4_entries[idx + 1][0] if idx + 1 < len(v4_entries) else V4_LIMIT
                v4_ips.append(nxt - 1)
        while len(v4_ips) < n_v4_samples:
            v4_ips.append(rng.randrange(V4_LIMIT))
        v4_ips = v4_ips[:n_v4_samples]

        for ip_int in v4_ips:
            ip_str = socket.inet_ntop(socket.AF_INET, ip_int.to_bytes(4, "big"))
            idx = bisect_right(starts4, ip_int) - 1
            _, _, cc_idx, asn_idx = v4_entries[idx]
            exp = expected_for(cc_idx, asn_idx)
            got = g.lookup(ip_str)
            if got != exp:
                raise AssertionError(f"v4 mismatch at {ip_str}: got {got}, expected {exp}")

        if v6_entries:
            v6_addrs = [0, (1 << 128) - 1]
            for _ in range(min(100, len(v6_entries))):
                idx = rng.randrange(len(v6_entries))
                s64 = v6_entries[idx][0]
                v6_addrs.append(s64 << 64)
                nxt64 = v6_entries[idx + 1][0] if idx + 1 < len(v6_entries) else (1 << 64)
                v6_addrs.append(((nxt64 - 1) << 64) | rng.getrandbits(64))
            while len(v6_addrs) < n_v6_samples:
                v6_addrs.append(rng.getrandbits(128))
            v6_addrs = v6_addrs[:n_v6_samples]

            for ip_int in v6_addrs:
                ip_str = socket.inet_ntop(socket.AF_INET6, ip_int.to_bytes(16, "big"))
                idx = bisect_right(starts6, ip_int >> 64) - 1
                _, cc_idx, asn_idx = v6_entries[idx]
                exp = expected_for(cc_idx, asn_idx)
                got = g.lookup(ip_str)
                if got != exp:
                    raise AssertionError(f"v6 mismatch at {ip_str}: got {got}, expected {exp}")
    finally:
        g.close()


def build_vgeo(
    dbip_path,
    asn_path,
    owners_path,
    out_path,
    month,
    built,
    check=False,
    sources=None,
):
    """Build VGEO v1 database, gzipped copy, and JSON manifest."""
    if not MONTH_RE.match(month):
        raise ValueError(f"invalid --month {month!r}; expected YYYY-MM")

    owners, asn_to_owner = parse_owners(owners_path)
    cc_v4_raw, cc_v6_raw, ccs_data = parse_country_csv(dbip_path)
    asn_v4_raw, asn_v6_raw, asn_meta, ccs_asn = parse_asn_tsv(asn_path)

    all_ccs = sorted(ccs_data | ccs_asn)
    if len(all_ccs) > 255:
        raise ValueError(f"too many country codes ({len(all_ccs)} > 255)")
    cc_to_idx = {cc: i for i, cc in enumerate(all_ccs)}

    # Remap country codes to u8 indices and flatten overlaps per source
    cc_v4_indexed = [(s, e, cc_to_idx[v] if v != NO_CC else NO_CC) for s, e, v in cc_v4_raw]
    cc_v6_indexed = [(s, e, cc_to_idx[v] if v != NO_CC else NO_CC) for s, e, v in cc_v6_raw]
    cc_v4 = flatten_intervals(cc_v4_indexed, NO_CC)
    cc_v6 = flatten_intervals(cc_v6_indexed, NO_CC)

    # Sort ASNs and assign indices
    sorted_asns = sorted(asn_meta.keys())
    if len(sorted_asns) >= 0xFFFFFF:
        raise ValueError(f"too many ASNs ({len(sorted_asns)} >= 0xFFFFFF)")
    asn_to_idx = {asn: i for i, asn in enumerate(sorted_asns)}

    asn_v4 = flatten_intervals([(s, e, asn_to_idx[a]) for s, e, a in asn_v4_raw], NO_ASN)
    asn_v6 = flatten_intervals([(s, e, asn_to_idx[a]) for s, e, a in asn_v6_raw], NO_ASN)

    # Build string pool (deduplicated) + owner & ASN tables
    pool_parts = []
    pool_map = {}
    pool_len = 0

    def intern(text):
        nonlocal pool_len
        raw = truncate_utf8(text, 64) + b"\x00"
        off = pool_map.get(raw)
        if off is None:
            off = pool_len
            pool_map[raw] = off
            pool_parts.append(raw)
            pool_len += len(raw)
        return off

    own_records = []
    for oid, dname, flags in owners:
        # Owner string format: "<id>\t<display name>" (<= 64 bytes before NUL)
        name_off = intern(f"{oid}\t{dname}")
        own_records.append((name_off, flags))

    asn_records = []
    heuristic_access = 0
    for asn in sorted_asns:
        reg_cc, name = asn_meta[asn]
        reg_cc_idx = cc_to_idx[reg_cc] if reg_cc is not None else NO_CC
        owner_idx = asn_to_owner.get(asn, NO_OWNER)
        flags = 0
        if owner_idx != NO_OWNER:
            flags = owners[owner_idx][2]
        else:
            if ACCESS_RE.search(name) and not ACCESS_EXCL_RE.search(name):
                flags |= FLAG_NAMES["access"]
                heuristic_access += 1
        name_off = intern(name)
        asn_records.append((asn, owner_idx, flags, reg_cc_idx, name_off))

    # Sweep and merge IPv4 and IPv6
    v4_merged = sweep_merge(cc_v4, asn_v4, V4_LIMIT)
    v6_merged_128 = sweep_merge(cc_v6, asn_v6, V6_LIMIT)
    # Only emit IPv6 ranges if there were IPv6 source entries; otherwise keep empty or full ::/0?
    # Spec 4.2: "IPv6 ranges: n6 x 12 bytes, sorted by start, covering ::/0 at /64 granularity"
    # Always covering ::/0 (even 1 gap entry if empty) or flags bit0 = 1 when n6 > 0:
    has_v6_sources = bool(cc_v6 or asn_v6)
    v6_entries = truncate_v6_to_64(v6_merged_128) if has_v6_sources else []

    # Encode body sections
    cc_bytes = "".join(all_ccs).encode("ascii")

    asn_buf = bytearray(len(asn_records) * 12)
    for i, (asn, owner_idx, flags, reg_cc_idx, name_off) in enumerate(asn_records):
        vgeo_reader.ASN_REC.pack_into(asn_buf, i * 12, asn, owner_idx, flags, reg_cc_idx, name_off)

    own_buf = bytearray(len(own_records) * 8)
    for i, (name_off, flags) in enumerate(own_records):
        vgeo_reader.OWN_REC.pack_into(own_buf, i * 8, name_off, flags, 0)

    pool_bytes = b"".join(pool_parts)

    v4_buf = bytearray(len(v4_merged) * 8)
    v4_pack = struct.Struct(">II").pack_into
    for i, (start, _, cc_idx, asn_idx) in enumerate(v4_merged):
        v4_pack(v4_buf, i * 8, start, (cc_idx << 24) | asn_idx)

    v6_buf = bytearray(len(v6_entries) * 12)
    v6_pack = struct.Struct(">QI").pack_into
    for i, (start64, cc_idx, asn_idx) in enumerate(v6_entries):
        v6_pack(v6_buf, i * 12, start64, (cc_idx << 24) | asn_idx)

    off_cc = 64
    off_asn = off_cc + len(cc_bytes)
    off_own = off_asn + len(asn_buf)
    off_str = off_own + len(own_buf)
    off_v4 = off_str + len(pool_bytes)
    off_v6 = off_v4 + len(v4_buf)
    total_size = off_v6 + len(v6_buf)

    if total_size > MAX_SIZE:
        raise ValueError(f"database size {total_size} exceeds 16 MiB budget ({MAX_SIZE} bytes)")

    body_crc = 0
    for part in (cc_bytes, asn_buf, own_buf, pool_bytes, v4_buf, v6_buf):
        body_crc = zlib.crc32(part, body_crc)
    body_crc &= 0xFFFFFFFF

    flags_hdr = 1 if v6_entries else 0
    month_bytes = month.encode("ascii")[:7].ljust(8, b"\x00")
    hdr_bytes = vgeo_reader.HDR_STRUCT.pack(
        b"VGEO",
        1,
        flags_hdr,
        built & 0xFFFFFFFF,
        month_bytes,
        len(v4_merged),
        len(v6_entries),
        len(asn_records),
        len(all_ccs),
        len(own_records),
        off_cc,
        off_asn,
        off_own,
        off_str,
        off_v4,
        off_v6,
        body_crc,
    )

    out_dir = os.path.dirname(os.path.abspath(out_path))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    tmp_vgeo = out_path + ".tmp"
    with io.open(tmp_vgeo, "wb") as fh:
        fh.write(hdr_bytes)
        fh.write(cc_bytes)
        fh.write(asn_buf)
        fh.write(own_buf)
        fh.write(pool_bytes)
        fh.write(v4_buf)
        fh.write(v6_buf)
    os.replace(tmp_vgeo, out_path)

    # Self-check before finalizing .gz and manifest
    self_check_db(out_path, v4_merged, v6_entries, asn_records, asn_meta, owners, all_ccs)

    gz_path = out_path + ".gz"
    tmp_gz = gz_path + ".tmp"
    with io.open(out_path, "rb") as src, io.open(tmp_gz, "wb") as raw_out:
        with gzip.GzipFile(filename="", mode="wb", compresslevel=9, fileobj=raw_out, mtime=0) as gz:
            while True:
                chunk = src.read(65536)
                if not chunk:
                    break
                gz.write(chunk)
    os.replace(tmp_gz, gz_path)

    if check:
        if os.path.getsize(out_path) > MAX_SIZE:
            raise ValueError(f"{out_path} exceeds {MAX_SIZE} bytes")
        with gzip.open(gz_path, "rb") as gz:
            while gz.read(65536):
                pass

    manifest = {
        "v": 1,
        "built": built,
        "month": month,
        "sha256": sha256_file(out_path),
        "size": os.path.getsize(out_path),
        "gz_sha256": sha256_file(gz_path),
        "gz_size": os.path.getsize(gz_path),
        "n4": len(v4_merged),
        "n6": len(v6_entries),
        "nasn": len(asn_records),
        "ncc": len(all_ccs),
        "nown": len(own_records),
        "heuristic_access": heuristic_access,
        "sources": sources if sources is not None else [
            {"name": "dbip-country-lite", "file": os.path.basename(dbip_path)},
            {"name": "ip2asn-combined", "file": os.path.basename(asn_path)},
        ],
    }
    if owners_path:
        manifest["sources"].append({"name": "owners", "file": os.path.basename(owners_path)})

    json_path = out_path + ".json"
    tmp_json = json_path + ".tmp"
    with io.open(tmp_json, "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=2, sort_keys=True)
        fh.write("\n")
    os.replace(tmp_json, json_path)

    return manifest


def infer_month(dbip_path, explicit_month):
    if explicit_month:
        return explicit_month
    if dbip_path:
        m = MONTH_IN_NAME_RE.search(os.path.basename(dbip_path))
        if m:
            return m.group(1)
    return datetime.now(timezone.utc).strftime("%Y-%m")


def main(argv=None):
    default_owners = os.path.join(SCRIPT_DIR, "owners.tsv")
    p = argparse.ArgumentParser(description="Build VGEO v1 GeoIP database")
    p.add_argument("--dbip", "--country-csv", dest="dbip", help="DB-IP Lite country CSV (.csv or .csv.gz)")
    p.add_argument("--asn", "--asn-tsv", dest="asn", help="iptoasn TSV (.tsv or .tsv.gz)")
    p.add_argument(
        "--owners",
        default=default_owners if os.path.isfile(default_owners) else "",
        help="owners.tsv path (empty to disable)",
    )
    p.add_argument("--out", required=True, help="Output .vgeo path (also writes .gz and .json)")
    p.add_argument("--fetch", action="store_true", help="Download DB-IP Lite and iptoasn sources")
    p.add_argument("--month", default="", help="DB-IP month YYYY-MM")
    p.add_argument("--built", type=int, default=None, help="Build UNIX timestamp (default: SOURCE_DATE_EPOCH or now)")
    p.add_argument("--check", action="store_true", help="Verify <= 16 MiB budget, gzip, and 1000-IP self-check")
    args = p.parse_args(argv)

    month = infer_month(args.dbip, args.month)
    if args.built is not None:
        built = args.built
    elif "SOURCE_DATE_EPOCH" in os.environ:
        built = int(os.environ["SOURCE_DATE_EPOCH"])
    else:
        built = int(time.time())

    owners_path = args.owners if args.owners else None

    if args.fetch:
        with tempfile.TemporaryDirectory(prefix="vantage-geo-fetch-") as tmpdir:
            dbip_path, asn_path, sources = fetch_sources(month, tmpdir)
            manifest = build_vgeo(
                dbip_path, asn_path, owners_path, args.out, month, built, check=args.check, sources=sources
            )
    else:
        if not args.dbip or not args.asn:
            p.error("either --fetch or both --dbip/--country-csv and --asn/--asn-tsv are required")
        manifest = build_vgeo(args.dbip, args.asn, owners_path, args.out, month, built, check=args.check)

    print(json.dumps(manifest))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
