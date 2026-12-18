#!/usr/bin/env python3
"""Reference VGEO v1 reader (Python 3 stdlib only, mirrors geoip.uc)."""

from bisect import bisect_right
from collections import OrderedDict
import io
import os
import socket
import struct
import sys
import zlib

MAX_SIZE = 16 * 1024 * 1024
BLOCK = 256
LRU_CAP = 8192
LRU_EVICT = 1024
HDR_STRUCT = struct.Struct(">4sHHI8sIIIHHIIIIIII")
U32_STRUCT = struct.Struct(">I")
U64_STRUCT = struct.Struct(">Q")
V4_REC = struct.Struct(">IBBH")
V6_REC = struct.Struct(">QBBH")
ASN_REC = struct.Struct(">IHBBI")
OWN_REC = struct.Struct(">IHH")


class GeoReader:
    """Reader for VGEO v1 files using block index + lazy table decoding + LRU."""

    def __init__(self, fh, size, header, cc_list, idx4, idx6):
        self.fh = fh
        self.size = size
        self.flags = header[2]
        self.built = header[3]
        self.month = header[4].split(b"\x00", 1)[0].decode("ascii", "replace")
        self.n4 = header[5]
        self.n6 = header[6]
        self.nasn = header[7]
        self.ncc = header[8]
        self.nown = header[9]
        self.off_cc = header[10]
        self.off_asn = header[11]
        self.off_own = header[12]
        self.off_str = header[13]
        self.off_v4 = header[14]
        self.off_v6 = header[15]
        self.crc32 = header[16]
        self.cc = cc_list
        self.idx4 = idx4
        self.idx6 = idx6
        self._str = {}
        self._asn = {}
        self._own = {}
        self._cache = OrderedDict()

    def _read_at(self, off, length):
        if off < 0 or off + length > self.size:
            return None
        self.fh.seek(off)
        data = self.fh.read(length)
        return data if len(data) == length else None

    def _string(self, off):
        s = self._str.get(off)
        if s is not None:
            return s
        pos = self.off_str + off
        if pos < self.off_str or pos >= self.size:
            return ""
        self.fh.seek(pos)
        raw = self.fh.read(min(65, self.size - pos))
        s = raw.split(b"\x00", 1)[0].decode("utf-8", "replace")
        self._str[off] = s
        return s

    def _asn_rec(self, idx):
        if idx >= self.nasn:
            return None
        rec = self._asn.get(idx)
        if rec is None:
            raw = self._read_at(self.off_asn + idx * 12, 12)
            if raw is None:
                self._asn[idx] = False
                return None
            asn, owner, flags, cc_idx, name_off = ASN_REC.unpack(raw)
            rec = (asn, owner, flags, cc_idx, name_off)
            self._asn[idx] = rec
        return rec if rec is not False else None

    def _own_rec(self, idx):
        if idx >= self.nown:
            return None
        rec = self._own.get(idx)
        if rec is None:
            raw = self._read_at(self.off_own + idx * 8, 8)
            if raw is None:
                self._own[idx] = False
                return None
            name_off, flags, _ = OWN_REC.unpack(raw)
            s = self._string(name_off)
            if "\t" in s:
                oid, oname = s.split("\t", 1)
            else:
                oid, oname = s.lower(), s
            rec = (oid, oname, flags)
            self._own[idx] = rec
        return rec if rec is not False else None

    def _find(self, v6, key):
        idx = self.idx6 if v6 else self.idx4
        n = self.n6 if v6 else self.n4
        if not idx or n == 0:
            return None
        b = bisect_right(idx, key) - 1
        if b < 0:
            return None
        first = b * BLOCK
        count = min(BLOCK, n - first)
        rec_size = 12 if v6 else 8
        base_off = self.off_v6 if v6 else self.off_v4
        data = self._read_at(base_off + first * rec_size, count * rec_size)
        if data is None:
            return None
        unpack_key = U64_STRUCT.unpack_from if v6 else U32_STRUCT.unpack_from
        lo, hi, r = 0, count - 1, 0
        while lo <= hi:
            m = (lo + hi) >> 1
            val = unpack_key(data, m * rec_size)[0]
            if val <= key:
                r = m
                lo = m + 1
            else:
                hi = m - 1
        unpack_rec = V6_REC.unpack_from if v6 else V4_REC.unpack_from
        _, cc_idx, asn_hi, asn_lo = unpack_rec(data, r * rec_size)
        return cc_idx, (asn_hi << 16) | asn_lo

    def _result(self, hit):
        out = {
            "cc": None,
            "asn": None,
            "asn_name": None,
            "owner": None,
            "owner_name": None,
            "flags": 0,
        }
        if hit is None:
            return out
        cc_idx, asn_idx = hit
        if cc_idx != 255 and cc_idx < len(self.cc):
            out["cc"] = self.cc[cc_idx]
        if asn_idx != 0xFFFFFF:
            a = self._asn_rec(asn_idx)
            if a is not None:
                asn, owner_idx, flags, _, name_off = a
                out["asn"] = asn
                out["asn_name"] = self._string(name_off)
                out["flags"] = flags
                if owner_idx != 0xFFFF:
                    o = self._own_rec(owner_idx)
                    if o is not None:
                        out["owner"] = o[0]
                        out["owner_name"] = o[1]
                        out["flags"] |= o[2]
        return out

    def lookup(self, ip):
        """Look up an IPv4 or IPv6 address string."""
        cached = self._cache.get(ip)
        if cached is not None:
            self._cache.move_to_end(ip)
            return cached
        v6 = False
        try:
            raw = socket.inet_pton(socket.AF_INET, ip)
            key = U32_STRUCT.unpack(raw)[0]
        except OSError:
            try:
                raw = socket.inet_pton(socket.AF_INET6, ip)
                key = U64_STRUCT.unpack_from(raw, 0)[0]
                v6 = True
            except OSError:
                return None
        hit = self._find(v6, key)
        res = self._result(hit)
        if len(self._cache) >= LRU_CAP:
            for _ in range(LRU_EVICT):
                self._cache.popitem(last=False)
        self._cache[ip] = res
        return res

    def info(self):
        return {
            "built": self.built,
            "month": self.month,
            "n4": self.n4,
            "n6": self.n6,
            "nasn": self.nasn,
        }

    def close(self):
        if self.fh is not None:
            self.fh.close()
            self.fh = None


def open_db(path, verify_crc=True):
    """Open a VGEO v1 database file; returns GeoReader or {'error': ...}."""
    try:
        st = os.stat(path)
    except OSError:
        return {"error": "missing"}
    if not os.path.isfile(path):
        return {"error": "missing"}
    if st.st_size > MAX_SIZE:
        return {"error": "too_large"}
    if st.st_size < 64:
        return {"error": "bad"}
    try:
        fh = io.open(path, "rb")
    except OSError:
        return {"error": "missing"}

    hdr_bytes = fh.read(64)
    if len(hdr_bytes) != 64:
        fh.close()
        return {"error": "bad"}
    hdr = HDR_STRUCT.unpack(hdr_bytes)
    magic, version = hdr[0], hdr[1]
    if magic != b"VGEO" or version != 1:
        fh.close()
        return {"error": "bad"}

    _, _, _, _, _, n4, n6, nasn, ncc, nown, off_cc, off_asn, off_own, off_str, off_v4, off_v6, crc_expected = hdr
    size = st.st_size
    if (
        off_cc < 64
        or off_asn < 64
        or off_own < 64
        or off_str < 64
        or off_v4 < 64
        or off_v6 < 64
        or off_cc + ncc * 2 > size
        or off_asn + nasn * 12 > size
        or off_own + nown * 8 > size
        or off_str > size
        or off_v4 + n4 * 8 > size
        or off_v6 + n6 * 12 > size
    ):
        fh.close()
        return {"error": "bad"}

    if verify_crc:
        crc = 0
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            crc = zlib.crc32(chunk, crc)
        if (crc & 0xFFFFFFFF) != crc_expected:
            fh.close()
            return {"error": "bad"}

    fh.seek(off_cc)
    cc_raw = fh.read(ncc * 2)
    if len(cc_raw) != ncc * 2:
        fh.close()
        return {"error": "bad"}
    cc_list = [cc_raw[i * 2 : i * 2 + 2].decode("ascii", "replace") for i in range(ncc)]

    idx4 = []
    for i in range(0, n4, BLOCK):
        fh.seek(off_v4 + i * 8)
        raw = fh.read(4)
        if len(raw) != 4:
            fh.close()
            return {"error": "bad"}
        idx4.append(U32_STRUCT.unpack(raw)[0])

    idx6 = []
    for i in range(0, n6, BLOCK):
        fh.seek(off_v6 + i * 12)
        raw = fh.read(8)
        if len(raw) != 8:
            fh.close()
            return {"error": "bad"}
        idx6.append(U64_STRUCT.unpack(raw)[0])

    return GeoReader(fh, size, hdr, cc_list, idx4, idx6)


open = open_db


def lookup(reader, ip):
    return reader.lookup(ip)


def info(reader):
    return reader.info()


def close(reader):
    reader.close()


def main(argv):
    if len(argv) < 3:
        sys.stderr.write("usage: reader.py <geo.vgeo> <ip> [<ip>...]\n")
        return 2
    g = open_db(argv[1])
    if isinstance(g, dict):
        sys.stderr.write(f"error: {g['error']}\n")
        return 1
    try:
        for ip in argv[2:]:
            print(ip, g.lookup(ip))
    finally:
        g.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
