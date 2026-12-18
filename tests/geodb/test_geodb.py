#!/usr/bin/env python3
"""Integration and edge-case tests for VGEO builder and readers."""

import gzip
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
GEO_BUILD_DIR = os.path.join(ROOT, "tools", "geo-build")
FIXTURES_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")

if GEO_BUILD_DIR not in sys.path:
    sys.path.insert(0, GEO_BUILD_DIR)

import build as geo_build  # noqa: E402
import reader as geo_reader  # noqa: E402


def find_ucode():
    env_u = os.environ.get("UCODE")
    if env_u and os.path.isfile(env_u):
        return env_u
    local = os.path.join(ROOT, "dev", ".tools", "bin", "ucode")
    return local if os.path.isfile(local) else None


class GeoDBTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmpdir = tempfile.mkdtemp(prefix="vantage-geodb-test-")
        cls.out_vgeo = os.path.join(cls.tmpdir, "geo.vgeo")
        cls.country_csv = os.path.join(FIXTURES_DIR, "country.csv")
        cls.asn_tsv = os.path.join(FIXTURES_DIR, "asn.tsv")
        cls.owners_tsv = os.path.join(FIXTURES_DIR, "owners.tsv")

        res = subprocess.run(
            [
                sys.executable,
                os.path.join(GEO_BUILD_DIR, "build.py"),
                "--country-csv",
                cls.country_csv,
                "--asn-tsv",
                cls.asn_tsv,
                "--owners",
                cls.owners_tsv,
                "--out",
                cls.out_vgeo,
                "--month",
                "2026-12",
                "--built",
                "1796083200",
                "--check",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        cls.cli_manifest = json.loads(res.stdout)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmpdir, ignore_errors=True)

    def test_outputs_and_manifest(self):
        gz_path = self.out_vgeo + ".gz"
        json_path = self.out_vgeo + ".json"
        self.assertTrue(os.path.isfile(self.out_vgeo))
        self.assertTrue(os.path.isfile(gz_path))
        self.assertTrue(os.path.isfile(json_path))

        with io.open(json_path, "r", encoding="utf-8") as fh:
            manifest = json.load(fh)
        self.assertEqual(manifest, self.cli_manifest)
        self.assertEqual(manifest["v"], 1)
        self.assertEqual(manifest["built"], 1796083200)
        self.assertEqual(manifest["month"], "2026-12")
        self.assertEqual(manifest["heuristic_access"], 2)  # AS64500 and AS64503

        with io.open(self.out_vgeo, "rb") as fh:
            raw = fh.read()
        with gzip.open(gz_path, "rb") as fh:
            unpacked = fh.read()
        self.assertEqual(raw, unpacked)
        self.assertEqual(manifest["size"], len(raw))
        self.assertEqual(manifest["sha256"], hashlib.sha256(raw).hexdigest())

    def test_v4_edges_misses_and_overlaps(self):
        g = geo_reader.open_db(self.out_vgeo)
        self.assertFalse(isinstance(g, dict), g)
        try:
            cases = [
                # Misses outside ranges
                ("0.0.0.0", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("192.0.1.255", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                # 192.0.2.0/24: US base, JP overlap on .64-.127, AS64500 on .0-.127, AS0 on .128-.255
                ("192.0.2.0", {"cc": "US", "asn": 64500, "asn_name": "Example Broadband Corp", "owner": None, "owner_name": None, "flags": 2}),
                ("192.0.2.63", {"cc": "US", "asn": 64500, "asn_name": "Example Broadband Corp", "owner": None, "owner_name": None, "flags": 2}),
                ("192.0.2.64", {"cc": "JP", "asn": 64500, "asn_name": "Example Broadband Corp", "owner": None, "owner_name": None, "flags": 2}),
                ("192.0.2.127", {"cc": "JP", "asn": 64500, "asn_name": "Example Broadband Corp", "owner": None, "owner_name": None, "flags": 2}),
                ("192.0.2.128", {"cc": "US", "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("192.0.2.255", {"cc": "US", "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("192.0.3.0", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                # 198.51.100.0/24: merged IN halves, AS64501 excluded from access heuristic due to Cloud/Hosting
                ("198.51.100.0", {"cc": "IN", "asn": 64501, "asn_name": "Example Cloud Broadband Hosting", "owner": None, "owner_name": None, "flags": 0}),
                ("198.51.100.128", {"cc": "IN", "asn": 64501, "asn_name": "Example Cloud Broadband Hosting", "owner": None, "owner_name": None, "flags": 0}),
                ("198.51.100.255", {"cc": "IN", "asn": 64501, "asn_name": "Example Cloud Broadband Hosting", "owner": None, "owner_name": None, "flags": 0}),
                # 203.0.113.0/24: SG + owner excdn (cdn flag=1), with ZZ country hole at .200-.207
                ("203.0.113.199", {"cc": "SG", "asn": 64502, "asn_name": "Example CDN Network", "owner": "excdn", "owner_name": "Example CDN", "flags": 1}),
                ("203.0.113.200", {"cc": None, "asn": 64502, "asn_name": "Example CDN Network", "owner": "excdn", "owner_name": "Example CDN", "flags": 1}),
                ("203.0.113.207", {"cc": None, "asn": 64502, "asn_name": "Example CDN Network", "owner": "excdn", "owner_name": "Example CDN", "flags": 1}),
                ("203.0.113.208", {"cc": "SG", "asn": 64502, "asn_name": "Example CDN Network", "owner": "excdn", "owner_name": "Example CDN", "flags": 1}),
                ("203.0.113.255", {"cc": "SG", "asn": 64502, "asn_name": "Example CDN Network", "owner": "excdn", "owner_name": "Example CDN", "flags": 1}),
                ("203.0.114.0", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("255.255.255.255", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("not-an-ip", None),
                ("", None),
            ]
            for ip, expected in cases:
                with self.subTest(ip=ip):
                    self.assertEqual(g.lookup(ip), expected)
        finally:
            g.close()

    def test_v6_edges_misses_split64_and_utf8(self):
        g = geo_reader.open_db(self.out_vgeo)
        self.assertFalse(isinstance(g, dict), g)
        try:
            cases = [
                ("::", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("2001:db7" + ":ffff::1", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("2001:db8::", {"cc": "DE", "asn": 64502, "asn_name": "Example CDN Network", "owner": "excdn", "owner_name": "Example CDN", "flags": 1}),
                ("2001:db8:0:1:ffff:ffff:ffff:ffff", {"cc": "DE", "asn": 64502, "asn_name": "Example CDN Network", "owner": "excdn", "owner_name": "Example CDN", "flags": 1}),
                # Overlap FR at 2001:db8:0:2::/64 (no ASN)
                ("2001:db8:0:2::1", {"cc": "FR", "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                # Split /64 at 2001:db8:0:3::/64: lower AU wins entire /64; 0:4::/64 gets GB
                ("2001:db8:0:3::1", {"cc": "AU", "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("2001:db8:0:3:8000::1", {"cc": "AU", "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("2001:db8:0:4::1", {"cc": "GB", "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                # UTF-8 64-byte boundary truncation + access heuristic
                (
                    "2001:db8:0:5::1",
                    {
                        "cc": "DE",
                        "asn": 64503,
                        "asn_name": "Example Very Long Telecom Network Description Boundary Test Caf",
                        "owner": None,
                        "owner_name": None,
                        "flags": 2,
                    },
                ),
                ("2001:db8:0:6::1", {"cc": "DE", "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("2001:db8:1::1", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
                ("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", {"cc": None, "asn": None, "asn_name": None, "owner": None, "owner_name": None, "flags": 0}),
            ]
            for ip, expected in cases:
                with self.subTest(ip=ip):
                    got = g.lookup(ip)
                    self.assertEqual(got, expected)
                    if got and got["asn_name"] is not None:
                        self.assertLessEqual(len(got["asn_name"].encode("utf-8")), 64)
        finally:
            g.close()

    def test_gzip_inputs_and_determinism(self):
        with tempfile.TemporaryDirectory(prefix="vantage-geodb-det-") as d:
            csv_gz = os.path.join(d, "country.csv.gz")
            tsv_gz = os.path.join(d, "asn.tsv.gz")
            with io.open(self.country_csv, "rb") as src, gzip.open(csv_gz, "wb") as dst:
                dst.write(src.read())
            with io.open(self.asn_tsv, "rb") as src, gzip.open(tsv_gz, "wb") as dst:
                dst.write(src.read())

            out2 = os.path.join(d, "geo.vgeo")
            geo_build.build_vgeo(
                csv_gz,
                tsv_gz,
                self.owners_tsv,
                out2,
                month="2026-12",
                built=1796083200,
                check=True,
            )

            for ext in ("", ".gz"):
                with io.open(self.out_vgeo + ext, "rb") as f1, io.open(out2 + ext, "rb") as f2:
                    self.assertEqual(f1.read(), f2.read(), f"non-deterministic output for {ext or '.vgeo'}")

            out3 = os.path.join(d, "geo3.vgeo")
            geo_build.build_vgeo(
                self.country_csv,
                self.asn_tsv,
                self.owners_tsv,
                out3,
                month="2026-12",
                built=1796083200,
                check=True,
            )
            for ext in ("", ".gz", ".json"):
                with io.open(self.out_vgeo + ext, "rb") as f1, io.open(out3 + ext, "rb") as f2:
                    self.assertEqual(f1.read(), f2.read(), f"non-deterministic output for {ext or '.vgeo'}")

    def test_bad_and_oversized_files_rejected(self):
        with tempfile.TemporaryDirectory(prefix="vantage-geodb-bad-") as d:
            missing = os.path.join(d, "missing.vgeo")
            self.assertEqual(geo_reader.open_db(missing), {"error": "missing"})

            with io.open(self.out_vgeo, "rb") as fh:
                good = bytearray(fh.read())

            # Bad magic
            bad_magic = bytearray(good)
            bad_magic[0:4] = b"NOPE"
            p_magic = os.path.join(d, "badmagic.vgeo")
            with io.open(p_magic, "wb") as fh:
                fh.write(bad_magic)
            self.assertEqual(geo_reader.open_db(p_magic), {"error": "bad"})

            # Bad CRC (flip a byte in body)
            bad_crc = bytearray(good)
            bad_crc[-1] ^= 0xFF
            p_crc = os.path.join(d, "badcrc.vgeo")
            with io.open(p_crc, "wb") as fh:
                fh.write(bad_crc)
            self.assertEqual(geo_reader.open_db(p_crc), {"error": "bad"})

            # Truncated header
            p_short = os.path.join(d, "short.vgeo")
            with io.open(p_short, "wb") as fh:
                fh.write(good[:32])
            self.assertEqual(geo_reader.open_db(p_short), {"error": "bad"})

            # Oversized (> 16 MiB)
            p_big = os.path.join(d, "big.vgeo")
            with io.open(p_big, "wb") as fh:
                fh.truncate(geo_reader.MAX_SIZE + 1)
            self.assertEqual(geo_reader.open_db(p_big), {"error": "too_large"})

    def test_ucode_reader_parity(self):
        ucode_bin = find_ucode()
        if not ucode_bin:
            self.skipTest("no host ucode (dev/tools/build-ucode.sh or $UCODE)")

        ips = [
            "0.0.0.0",
            "192.0.2.0",
            "192.0.2.64",
            "192.0.2.128",
            "198.51.100.42",
            "203.0.113.199",
            "203.0.113.200",
            "203.0.113.255",
            "255.255.255.255",
            "::",
            "2001:db8::",
            "2001:db8:0:2::1",
            "2001:db8:0:3:8000::1",
            "2001:db8:0:4::1",
            "2001:db8:0:5::1",
            "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "nope",
        ]
        script = (
            "import * as geo from 'vantage.addons.geoip';"
            f"let g = geo.open({json.dumps(self.out_vgeo)});"
            "if (g.error) exit(2);"
            f"let ips = {json.dumps(ips)};"
            "let out = {};"
            "for (let ip in ips) out[ip] = geo.lookup(g, ip);"
            "geo.close(g);"
            "print(out, '\\n');"
        )
        ucode_lib = os.path.join(ROOT, "vantage-addons-common", "root", "usr", "share", "ucode")
        proc = subprocess.run(
            [ucode_bin, "-S", "-L", ucode_lib, "-e", script],
            capture_output=True,
            text=True,
            check=True,
        )
        uc_out = json.loads(proc.stdout)
        g = geo_reader.open_db(self.out_vgeo)
        try:
            for ip in ips:
                self.assertEqual(uc_out[ip], g.lookup(ip), f"ucode/python mismatch for {ip}")
        finally:
            g.close()


if __name__ == "__main__":
    unittest.main()
