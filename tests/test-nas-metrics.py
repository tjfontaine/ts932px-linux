#!/usr/bin/env python3
"""Unit tests for nas/rootfs/usr/local/sbin/ts-nas-metrics against JSON captured in the qemu rig
(tests/nas-qemu.sh; fake disk serials). Run: python3 tests/test-nas-metrics.py"""
import copy
import importlib.machinery
import importlib.util
import json
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(HERE, "fixtures", "nas")
_loader = importlib.machinery.SourceFileLoader(
    "ts_nas_metrics", os.path.join(HERE, "..", "nas", "rootfs", "usr", "local", "sbin", "ts-nas-metrics"))
_spec = importlib.util.spec_from_loader("ts_nas_metrics", _loader)
m = importlib.util.module_from_spec(_spec)
_loader.exec_module(m)


def load(name):
    with open(os.path.join(FIX, name)) as f:
        return json.load(f)


def samples(text):
    out = {}
    for ln in text.splitlines():
        if ln and not ln.startswith("#"):
            k, v = ln.rsplit(" ", 1)
            out[k] = float(v)
    return out


def families_contiguous(text):
    seen, last = set(), None
    for ln in text.splitlines():
        name = ln.split()[2] if ln.startswith("# ") else ln.split("{")[0].split(" ")[0]
        if name != last:
            if name in seen:
                return False
            seen.add(name)
            last = name
    return True


class ZfsMetrics(unittest.TestCase):
    def test_online_pool(self):
        t = m.zfs_metrics(load("zpool-status-online.json"), load("zfs-list.json"),
                          ["pool=tank state=imported how=cachefile health=ONLINE keys=ok"], ["tank"],
                          ["/x/keys/private.key.ESCROW-PENDING"], {"tank": {"capacity": "3"}})
        s = samples(t)
        self.assertTrue(families_contiguous(t))
        self.assertEqual(s['ts932px_zpool_expected{pool="tank"}'], 1)
        self.assertEqual(s['ts932px_zpool_imported{pool="tank"}'], 1)
        self.assertEqual(s['ts932px_zpool_health{pool="tank",state="ONLINE"}'], 1)
        self.assertEqual(s['ts932px_zpool_health{pool="tank",state="DEGRADED"}'], 0)
        self.assertEqual(s['ts932px_zpool_data_errors{pool="tank"}'], 0)
        self.assertEqual(s['ts932px_zpool_capacity_ratio{pool="tank"}'], 0.03)
        self.assertEqual(sum(v for k, v in s.items() if k.startswith("ts932px_zpool_vdev_leaf")), 5)
        self.assertEqual(s['ts932px_zfs_key_loaded{dataset="tank/private/shares/family"}'], 1)
        self.assertEqual(s['ts932px_zfs_key_escrow_pending{key="private.key"}'], 1)
        self.assertEqual(s['ts932px_zfs_quota_bytes{dataset="tank/media"}'], 4 << 40)
        self.assertNotIn('ts932px_zfs_key_loaded{dataset="tank/media"}', s)        # not encrypted
        self.assertNotIn('ts932px_zfs_mounted{dataset="tank/reserve"}', s)         # canmount=off

    def test_expected_but_missing(self):
        s = samples(m.zfs_metrics({"pools": {}}, None,
                                  ["pool=tank state=failed reason=not-found"], ["tank"], [], {}))
        self.assertEqual(s['ts932px_zpool_expected{pool="tank"}'], 1)
        self.assertEqual(s['ts932px_zpool_imported{pool="tank"}'], 0)
        self.assertEqual(s['ts932px_zpool_import_ok{pool="tank",how="",reason="not-found"}'], 0)

    def test_degraded_with_checksum_errors(self):
        st = copy.deepcopy(load("zpool-status-online.json"))
        p = st["pools"]["tank"]
        p["state"] = "DEGRADED"
        p["error_count"] = 2

        def leaves(v):
            for c in (v.get("vdevs") or {}).values():
                if c.get("vdevs"):
                    yield from leaves(c)
                else:
                    yield c
        first = next(leaves(p["vdevs"]["tank"]))
        first["state"] = "OFFLINE"
        first["checksum_errors"] = 7
        s = samples(m.zfs_metrics(st, None, [], ["tank"], [], {}))
        self.assertEqual(s['ts932px_zpool_health{pool="tank",state="DEGRADED"}'], 1)
        self.assertEqual(s['ts932px_zpool_data_errors{pool="tank"}'], 2)
        bad = [k for k, v in s.items() if "errors_total" in k and 'kind="checksum"' in k and v == 7]
        self.assertEqual(len(bad), 1)
        off = [k for k, v in s.items() if k.startswith("ts932px_zpool_vdev_online") and v == 0]
        self.assertEqual(len(off), 1)

    def test_scrub_and_resilver(self):
        for name in ("zpool-status-scrubbed.json", "zpool-status-resilvered.json"):
            path = os.path.join(FIX, name)
            if not os.path.exists(path):
                self.skipTest(name + " not captured")
            s = samples(m.zfs_metrics(load(name), None, [], ["tank"], [], {}))
            if "scrubbed" in name:
                self.assertGreater(s['ts932px_zpool_scrub_last_end_timestamp_seconds{pool="tank"}'], 0)
                self.assertIn('ts932px_zpool_scrub_last_errors{pool="tank"}', s)
            else:
                self.assertGreaterEqual(s['ts932px_zpool_resilver_last_seconds{pool="tank"}'], 0)


class SmartMetrics(unittest.TestCase):
    def test_qemu_hdd(self):
        j = load("smartctl-qemu-hdd.json")
        s = samples(m.smart_metrics([("ata-X_1", "sdc", j, 0), ("-", "sda", None, 2)]))
        self.assertEqual(s['ts932px_smart_passed{disk="ata-X_1",dev="sdc"}'], 1)
        self.assertEqual(s['ts932px_smart_readable{disk="-",dev="sda"}'], 0)
        self.assertEqual(s["ts932px_nas_disks_seen"], 2)

    def test_failing_disk(self):
        j = copy.deepcopy(load("smartctl-qemu-hdd.json"))
        j["smart_status"] = {"passed": False}
        j["ata_smart_attributes"] = {"table": [
            {"id": 5, "name": "Reallocated_Sector_Ct", "raw": {"value": 12}, "when_failed": ""},
            {"id": 197, "name": "Current_Pending_Sector", "raw": {"value": 3}, "when_failed": "now"}]}
        j["power_on_time"] = {"hours": 85000}
        j["ata_smart_self_test_log"] = {"standard": {"table": [
            {"type": {"string": "Extended offline"}, "status": {"passed": False}, "lifetime_hours": 84990}]}}
        s = samples(m.smart_metrics([("ata-X_1", "sdc", j, 8)]))
        self.assertEqual(s['ts932px_smart_passed{disk="ata-X_1",dev="sdc"}'], 0)
        self.assertEqual(s['ts932px_smart_reallocated_sectors{disk="ata-X_1",dev="sdc"}'], 12)
        self.assertEqual(s['ts932px_smart_pending_sectors{disk="ata-X_1",dev="sdc"}'], 3)
        self.assertEqual(s['ts932px_smart_attribute_failing{disk="ata-X_1",dev="sdc",attr="Current_Pending_Sector"}'], 1)
        self.assertEqual(s['ts932px_smart_selftest_last_passed{disk="ata-X_1",dev="sdc",type="Extended offline"}'], 0)
        self.assertEqual(s['ts932px_smart_selftest_last_age_hours{disk="ata-X_1",dev="sdc"}'], 10)
        self.assertEqual(s['ts932px_smart_power_on_hours{disk="ata-X_1",dev="sdc"}'], 85000)


    def test_ssd_wear_only_on_ssds(self):
        j = copy.deepcopy(load("smartctl-qemu-hdd.json"))
        j["ata_smart_attributes"] = {"table": [{"id": 202, "name": "Percent_Lifetime_Remain", "raw": {"value": 9}}]}
        j["rotation_rate"] = 0
        s = samples(m.smart_metrics([("ata-SSD_1", "sdf", j, 0)]))
        self.assertEqual(s['ts932px_smart_percent_lifetime_used{disk="ata-SSD_1",dev="sdf"}'], 9)
        j["rotation_rate"] = 7200
        s = samples(m.smart_metrics([("ata-HDD_1", "sda", j, 0)]))
        self.assertNotIn('ts932px_smart_percent_lifetime_used{disk="ata-HDD_1",dev="sda"}', s)


if __name__ == "__main__":
    unittest.main()
