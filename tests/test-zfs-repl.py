#!/usr/bin/env python3
"""Unit tests for the pure parts of nas/rootfs/usr/local/sbin/ts-zfs-repl (retention, common
snapshot, target checks, parsing). Run: python3 tests/test-zfs-repl.py"""
import importlib.machinery
import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
_loader = importlib.machinery.SourceFileLoader(
    "ts_zfs_repl", os.path.join(HERE, "..", "nas", "rootfs", "usr", "local", "sbin", "ts-zfs-repl"))
_spec = importlib.util.spec_from_loader("ts_zfs_repl", _loader)
m = importlib.util.module_from_spec(_spec)
_loader.exec_module(m)

DAY = 86400
T0 = 1765584000  # 2025-12-13 00:00:00 UTC


def series(ds, start, n, step=900, guid0=1000):
    return [("%s@repl-%d" % (ds, i), start + i * step, str(guid0 + i)) for i in range(n)]


class Retention(unittest.TestCase):
    def test_target_keeps_newest_and_one_per_day(self):
        s = series("tank/r", T0, 4 * 96)            # 4 days every 15 min
        now = s[-1][1]
        gone = set(m.target_prune(s, now, keep=96, days=14))
        kept = [x for x in s if x[0] not in gone]
        self.assertEqual(len(kept), 96 + 3)       # newest day full, plus the first of 3 older days
        self.assertIn(s[-1][0], [k[0] for k in kept])
        self.assertIn(s[0][0], [k[0] for k in kept])

    def test_target_daily_window(self):
        s = series("tank/r", T0, 20, step=DAY)      # one a day for 20 days
        gone = set(m.target_prune(s, s[-1][1], keep=2, days=14))
        self.assertEqual(len(s) - len(gone), 15)  # 14-day window holds 15 day-stamps incl. today (inclusive edge)

    def test_target_never_drops_newest(self):
        s = series("tank/r", T0, 3)
        self.assertEqual(m.target_prune(s, T0 + 100 * DAY, keep=0, days=0), [s[0][0], s[1][0]])

    def test_source_keeps_common_and_newer(self):
        s = series("db/x", T0, 10)
        common = s[6]
        gone = m.source_prune(s, common, keep=4)
        self.assertEqual(gone, [x[0] for x in s[:3]])   # 3,4,5,6 kept; 7-9 (newer than common) kept

    def test_source_without_common(self):
        self.assertEqual(m.source_prune(series("db/x", T0, 5), None), [])


class Common(unittest.TestCase):
    def test_newest_common_by_guid(self):
        src = series("db/x", T0, 6)
        tgt = [("tank/r@" + n.split("@")[1], c, g) for n, c, g in src[:4]]
        self.assertEqual(m.newest_common(src, tgt), src[3])

    def test_no_common(self):
        self.assertIsNone(m.newest_common(series("db/x", T0, 3), series("tank/r", T0, 3, guid0=9000)))


class Checks(unittest.TestCase):
    def test_overlap(self):
        self.assertIsNotNone(m.check_target("db/a", "db/a"))
        self.assertIsNotNone(m.check_target("db/a", "db/a/b"))
        self.assertIsNotNone(m.check_target("db/a/b", "db/a"))
        self.assertIsNotNone(m.check_target("db/a", "tank"))
        self.assertIsNone(m.check_target("db/private/immich/postgres", "tank/private/replica/immich-postgres"))

    def test_parse(self):
        self.assertEqual(m.parse_props("db/a\ttank/r\nx\t-\n"), [("db/a", "tank/r")])
        txt = "db/a@repl-1\t100\t7\ndb/a@auto_hourly-1\t101\t8\n"
        self.assertEqual(m.parse_snaps(txt), [("db/a@repl-1", 100, "7")])


if __name__ == "__main__":
    unittest.main()
