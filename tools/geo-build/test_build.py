#!/usr/bin/env python3
"""Unit tests for tools/geo-build/build.py helpers and interval logic."""

import os
import sys
import tempfile
import unittest

THIS_DIR = os.path.dirname(os.path.abspath(__file__))
if THIS_DIR not in sys.path:
    sys.path.insert(0, THIS_DIR)

import build as geo_build  # noqa: E402


class BuildUnitTest(unittest.TestCase):
    def test_clean_asn_name(self):
        self.assertEqual(geo_build.clean_asn_name("EXAMPLE-AS Example Corp", 64500), "Example Corp")
        self.assertEqual(geo_build.clean_asn_name("CLOUDFLARENET - Cloudflare, Inc.", 13335), "Cloudflare, Inc.")
        self.assertEqual(geo_build.clean_asn_name("AS-1234-FOO   Example   ISP  ", 64501), "Example ISP")
        self.assertEqual(geo_build.clean_asn_name("RELIANCE", 4593), "RELIANCE")
        self.assertEqual(geo_build.clean_asn_name("None", 64502), "AS64502")
        self.assertEqual(geo_build.clean_asn_name("", 64503), "AS64503")
        # Short remainder (<= 3 chars) must not drop the handle
        self.assertEqual(geo_build.clean_asn_name("FOO-AS Bar", 64504), "FOO-AS Bar")

    def test_utf8_truncation(self):
        s = "A" * 63 + "é"  # 65 bytes
        out = geo_build.truncate_utf8(s, 64)
        self.assertEqual(out, b"A" * 63)
        self.assertLessEqual(len(out), 64)
        out.decode("utf-8")

    def test_flatten_intervals_overlap_and_merge(self):
        # Broader [0, 100) = 1, narrower [20, 40) = 2, equal-adj [100, 150) = 1
        raw = [(0, 100, 1), (20, 40, 2), (100, 150, 1)]
        flat = geo_build.flatten_intervals(raw, 255)
        self.assertEqual(flat, [(0, 20, 1), (20, 40, 2), (40, 150, 1)])

    def test_sweep_merge_and_v6_split64(self):
        cc = [(0, 1 << 64, 0), (1 << 64, 2 << 64, 1)]
        # Lower half of /64 #0 has asn 10; upper half + /64 #1 has asn 20
        asn = [(0, 1 << 63, 10), (1 << 63, 2 << 64, 20)]
        merged = geo_build.sweep_merge(cc, asn, 1 << 128)
        v6 = geo_build.truncate_v6_to_64(merged)
        # /64 #0 gets (0, 10), /64 #1 gets (1, 20), /64 #2.. gets gap (255, NO_ASN)
        self.assertEqual(v6[0], (0, 0, 10))
        self.assertEqual(v6[1], (1, 1, 20))
        self.assertEqual(v6[2], (2, 255, geo_build.NO_ASN))

    def test_oversized_refused(self):
        # Directly validate MAX_SIZE refusal check via tiny fixture + mocked size check or >255 CCs
        with tempfile.TemporaryDirectory() as d:
            csv_p = os.path.join(d, "cc.csv")
            tsv_p = os.path.join(d, "asn.tsv")
            # >255 country codes must fail cleanly
            lines = []
            idx = 0
            for a in range(16):
                for b in range(16):
                    cc = chr(65 + a) + chr(65 + b)
                    if cc == "ZZ":
                        continue
                    lines.append(f"192.0.2.{idx},192.0.2.{idx},{cc}\n")
                    idx += 1
                    if idx >= 256:
                        break
                if idx >= 256:
                    break
            with open(csv_p, "w", encoding="utf-8") as fh:
                fh.writelines(lines)
            with open(tsv_p, "w", encoding="utf-8") as fh:
                fh.write("")
            with self.assertRaises(ValueError):
                geo_build.build_vgeo(csv_p, tsv_p, None, os.path.join(d, "out.vgeo"), "2026-12", 1796083200)


if __name__ == "__main__":
    unittest.main()
