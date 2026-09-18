#!/usr/bin/env python3
"""Deterministic profile-detection tests — spec assertions 8-15.

Facts are injected synthetically — no live probes run.
Run: python3 tests/test_agent_profile.py
"""

import os
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import profile_detect as pd  # noqa: E402


def facts(**over):
    base = {
        "virt": {"systemd_detect_virt": "none", "dmi_product": "",
                 "dmi_vendor": "", "hypervisor_flag": False,
                 "cpuinfo_hypervisor_flag": False},
        "hypervisor": {"libvirtd_active": False, "virtqemud_active": False,
                       "virsh_present": False, "libvirt_dir": False,
                       "vm_definitions": 0},
        "block": {"physical_disk_count": 0, "total_raw_capacity_tb": 0.0,
                  "disks": []},
        "gpu": {"gpu_devices": [], "count": 0, "nvidia_smi_present": False},
        "slurm": {"slurmctld_active": False, "slurmd_present": False,
                  "slurm_conf": False},
    }
    base.update(over)
    return base


class TestStorageDetection(unittest.TestCase):
    """8. >threshold local capacity -> storage; 9-10 dedup/exclusion."""

    def test_storage_over_threshold(self):
        # 8: 12 x 7.2TB = 86.4TB raw -> storage (default 15TB min)
        f = facts(block={"physical_disk_count": 12,
                         "total_raw_capacity_tb": 86.4,
                         "disks": []})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "storage")
        self.assertEqual(r["confidence"], "high")
        self.assertEqual(r["evidence"]["storage_min_tb"], 15.0)
        self.assertEqual(
            r["candidates"]["storage"]["facts"]["physical_disk_count"], 12)

    def test_storage_below_threshold_falls_to_generic(self):
        f = facts(block={"physical_disk_count": 2,
                         "total_raw_capacity_tb": 4.0, "disks": []})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "generic")

    def test_storage_threshold_configurable(self):
        f = facts(block={"physical_disk_count": 2,
                         "total_raw_capacity_tb": 8.0, "disks": []})
        r = pd.detect_hardware_profile(
            facts=f, environ={"COPS_STORAGE_PROFILE_MIN_TB": "5"},
            marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "storage")

    def test_partitions_not_double_counted(self):
        # 9: a synthetic /sys/block tree — partitions live under their
        # parent dir, never at top level; loop/dm/sr filtered.
        root = tempfile.mkdtemp(prefix="sysfs-")
        block = os.path.join(root, "sys/block")
        for name, sectors in (("sda", 1000), ("sda1", 0),
                              ("loop0", 5000), ("dm-0", 9000),
                              ("sr0", 3000), ("nvme0n1", 2000),
                              ("nvme0n1p1", 0)):
            d = os.path.join(block, name)
            os.makedirs(d)
            with open(os.path.join(d, "size"), "w") as fh:
                fh.write(str(sectors))
        bf = pd.block_facts(sys_root=root)
        names = {d["device"] for d in bf["disks"]}
        self.assertEqual(names, {"sda", "nvme0n1"})
        self.assertEqual(bf["physical_disk_count"], 2)
        self.assertEqual(bf["total_raw_capacity_tb"],
                         round((1000 + 2000) * 512 / 1e12, 1))

    def test_network_fs_not_counted(self):
        # 10: NFS/Ceph are mounts, not /sys/block devices — the block
        # sweep never sees them; rbd/nbd devices are excluded outright.
        root = tempfile.mkdtemp(prefix="sysfs-")
        block = os.path.join(root, "sys/block")
        for name, sectors in (("sda", 1000), ("rbd0", 99999),
                              ("nbd0", 99999), ("drbd0", 99999)):
            d = os.path.join(block, name)
            os.makedirs(d)
            with open(os.path.join(d, "size"), "w") as fh:
                fh.write(str(sectors))
        bf = pd.block_facts(sys_root=root)
        names = {d["device"] for d in bf["disks"]}
        self.assertNotIn("rbd0", names)
        self.assertNotIn("nbd0", names)
        self.assertNotIn("drbd0", names)
        self.assertEqual(bf["physical_disk_count"], 1)


class TestGpuVmDetection(unittest.TestCase):
    """11-12: PCI GPU without driver; VM guest marks."""

    def test_gpu_pci_no_driver(self):
        # 11: NVIDIA PCI hardware present; no nvidia-smi, no driver.
        f = facts(gpu={"gpu_devices": [{"pci": "0000:65:00.0",
                                        "class": "0x030200",
                                        "vendor": "0x10de"}],
                       "count": 1, "nvidia_smi_present": False})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")
        self.assertEqual(r["candidates"]["gpu"]["source"], "pci")

    def test_gpu_sysfs_scan(self):
        root = tempfile.mkdtemp(prefix="sysfs-")
        dev = os.path.join(root, "sys/bus/pci/devices/0000:65:00.0")
        os.makedirs(dev)
        with open(os.path.join(dev, "class"), "w") as fh:
            fh.write("0x030200")
        with open(os.path.join(dev, "vendor"), "w") as fh:
            fh.write("0x10de")
        gf = pd.gpu_facts(sys_root=root)
        self.assertEqual(gf["count"], 1)
        self.assertEqual(gf["gpu_devices"][0]["vendor"], "0x10de")

    def test_vm_guest_detection(self):
        # 12: systemd-detect-virt says kvm -> vm-guest.
        f = facts(virt={"systemd_detect_virt": "kvm", "dmi_product": "",
                        "dmi_vendor": "", "hypervisor_flag": True,
                        "cpuinfo_hypervisor_flag": True})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "vm-guest")

    def test_vm_guest_dmi_only(self):
        f = facts(virt={"systemd_detect_virt": "", 
                        "dmi_product": "virtualbox",
                        "dmi_vendor": "", "hypervisor_flag": False,
                        "cpuinfo_hypervisor_flag": False})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "vm-guest")


class TestVirtFacts(unittest.TestCase):
    """virt_facts sysfs probing — /sys/hypervisor exists as an EMPTY
    kset on Xen-aware bare-metal kernels; only populated attributes
    (type/uuid/version files) mark a real guest."""

    @staticmethod
    def _runner(argv, timeout=5):
        return 1, "none\n"          # systemd-detect-virt: bare metal

    def _sysroot(self, populate_hv):
        root = tempfile.mkdtemp(prefix="pd-sysroot-")
        os.makedirs(os.path.join(root, "sys/class/dmi/id"))
        os.makedirs(os.path.join(root, "sys/hypervisor"))
        os.makedirs(os.path.join(root, "proc"))
        if populate_hv:
            for attr in ("type", "uuid", "version"):
                with open(os.path.join(root, "sys/hypervisor", attr),
                          "w") as fh:
                    fh.write("xen\n")
        return root

    def test_empty_hypervisor_kset_is_bare_metal(self):
        # Regression: physical PowerEdge nodes reported vm-guest because
        # the kernel leaves an empty /sys/hypervisor directory behind.
        root = self._sysroot(populate_hv=False)
        ev = pd.virt_facts(sys_root=root, runner=self._runner)
        self.assertFalse(ev["hypervisor_flag"])
        f = facts(virt=ev)
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertNotEqual(r["detected_profile"], "vm-guest")

    def test_populated_hypervisor_attrs_mark_guest(self):
        root = self._sysroot(populate_hv=True)
        ev = pd.virt_facts(sys_root=root, runner=self._runner)
        self.assertTrue(ev["hypervisor_flag"])
        f = facts(virt=ev)
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "vm-guest")


class TestOverrideAndEvidence(unittest.TestCase):
    """13-15: configured>detected; no hostname regex; evidence stored."""

    def test_configured_profile_wins(self):
        # 13: AgentConfig keeps explicit profile authoritative.
        from cops_agent import config
        env = {"COPS_AGENT_PROFILE": "management",
               "COPS_AGENT_RUNTIME_DIR": tempfile.mkdtemp()}
        saved = os.environ.copy()
        os.environ.update(env)
        try:
            cfg = config.AgentConfig()
        finally:
            os.environ.clear()
            os.environ.update(saved)
        self.assertEqual(cfg.profile, "management")
        self.assertEqual(cfg.configured_profile, "management")

    def test_no_hostname_in_detection(self):
        # 14: the detector must never read a hostname — scan the module
        # source for hostname/uname-derived profile inference.  (Prose
        # mentions of "hostname" in the docstring are expected; calls are
        # not.)
        import inspect
        src = inspect.getsource(pd)
        for bad in ("gethostname", "uname(", "platform.node",
                    "/proc/sys/kernel/hostname", "nodename"):
            self.assertNotIn(bad, src,
                             "hostname-derived inference present: %s" % bad)

    def test_evidence_recorded(self):
        # 15: detection evidence + candidates persist in the report.
        f = facts(block={"physical_disk_count": 12,
                         "total_raw_capacity_tb": 86.4, "disks": []},
                  gpu={"gpu_devices": [{"pci": "x", "class": "0x030200",
                                        "vendor": "0x10de"}],
                       "count": 1, "nvidia_smi_present": False})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertIn("evidence", r)
        self.assertIn("candidates", r)
        # Both storage and gpu fired; storage wins by precedence.
        self.assertIn("storage", r["candidates"])
        self.assertIn("gpu", r["candidates"])
        self.assertEqual(r["detected_profile"], "storage")

    def test_machine_mark_login(self):
        f = facts()
        marker = tempfile.mktemp(prefix="cops-profile-")
        with open(marker, "w") as fh:
            fh.write("cluster-login\n")
        r = pd.detect_hardware_profile(facts=f, environ={}, marker=marker)
        self.assertEqual(r["detected_profile"], "cluster-login")
        self.assertEqual(r["operational_role"], "cluster-login")

    def test_vm_beats_storage(self):
        # precedence: vm-guest > storage — a big VM stays vm-guest.
        f = facts(virt={"systemd_detect_virt": "kvm", "dmi_product": "",
                        "dmi_vendor": "", "hypervisor_flag": True,
                        "cpuinfo_hypervisor_flag": False},
                  block={"physical_disk_count": 20,
                         "total_raw_capacity_tb": 200.0, "disks": []})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "vm-guest")
        self.assertIn("storage", r["candidates"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
