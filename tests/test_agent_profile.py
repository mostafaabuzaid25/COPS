#!/usr/bin/env python3
"""Deterministic profile-detection tests — spec assertions 8-15.

Facts are injected synthetically — no live probes run.
Run: python3 tests/test_agent_profile.py
"""

import json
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
        "disk_bays": {"total_bays": 0, "occupied_bays": 0,
                      "empty_bays": 0, "occupancy_ratio": 0.0,
                      "occupancy_pct": 0.0, "source": "none",
                      "confidence": "none", "slots": []},
        "gpu": {"gpu_devices": [], "count": 0, "nvidia_smi_present": False},
        "slurm": {"slurmctld_active": False, "slurmctld_present": False,
                  "slurmd_present": False, "slurm_client": False,
                  "slurm_conf": False},
        "xcat": {"xcatd_present": False, "xcatd_active": False},
    }
    base.update(over)
    return base


def bays(total, occupied, source="sysfs_enclosure"):
    return {"total_bays": total, "occupied_bays": occupied,
            "empty_bays": max(0, total - occupied),
            "occupancy_ratio": (occupied / float(total)) if total else 0.0,
            "occupancy_pct": round(occupied * 100.0 / total, 2) if total
            else 0.0,
            "source": source, "confidence": "high", "slots": []}


class TestStorageDetection(unittest.TestCase):
    """8. >70% bay occupancy -> storage; 9-10 dedup/exclusion."""

    def test_storage_over_threshold(self):
        # 8: 10/12 bays occupied = 83.33% > 70% -> storage
        f = facts(block={"physical_disk_count": 10,
                         "total_raw_capacity_tb": 86.4, "disks": []},
                  disk_bays=bays(12, 10))
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "storage")
        self.assertEqual(r["confidence"], "high")
        self.assertEqual(
            r["evidence"]["storage_bay_occupancy_pct_threshold"], 70.0)
        sf = r["candidates"]["storage"]["facts"]
        self.assertEqual(sf["occupied_bays"], 10)
        self.assertEqual(sf["total_bays"], 12)
        self.assertEqual(r["candidates"]["storage"]["source"],
                         "disk_bay_occupancy")

    def test_exactly_70pct_not_storage(self):
        # Part I.2: 7/10 bays = exactly 70% — STRICTLY greater required.
        f = facts(disk_bays=bays(10, 7))
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertNotEqual(r["detected_profile"], "storage")
        self.assertNotIn("storage", r["candidates"])

    def test_80pct_is_storage(self):
        # Part I.3: 8/10 bays = 80% -> storage.
        f = facts(disk_bays=bays(10, 8))
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "storage")

    def test_unknown_total_bays_not_storage(self):
        # Part I.4: occupied known but total unknown — the ratio can
        # never classify (C3).
        f = facts(disk_bays={"total_bays": 0, "occupied_bays": 9,
                             "empty_bays": 0, "occupancy_ratio": 0.0,
                             "occupancy_pct": 0.0,
                             "source": "occupancy_unknown",
                             "confidence": "low", "slots": []})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertNotEqual(r["detected_profile"], "storage")

    def test_huge_capacity_few_bays_not_storage(self):
        # Part I.5: 200 TB raw across 4/12 bays = 33% — capacity alone
        # NEVER classifies storage (C4).
        f = facts(block={"physical_disk_count": 4,
                         "total_raw_capacity_tb": 200.0, "disks": []},
                  disk_bays=bays(12, 4))
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertNotEqual(r["detected_profile"], "storage")
        # capacity remains evidence, not classifier
        self.assertEqual(r["evidence"]["disk_bays"]["occupied_bays"], 4)

    def test_capacity_alone_no_bays_not_storage(self):
        # Legacy rule removed: 86 TB with no bay evidence at all is not
        # storage — raw capacity is telemetry only.
        f = facts(block={"physical_disk_count": 12,
                         "total_raw_capacity_tb": 86.4, "disks": []})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertNotEqual(r["detected_profile"], "storage")

    def test_min_tb_env_no_longer_classifies(self):
        # C6: COPS_STORAGE_PROFILE_MIN_TB is deprecated — it must have
        # no classification effect even when set low.
        f = facts(block={"physical_disk_count": 2,
                         "total_raw_capacity_tb": 8.0, "disks": []})
        r = pd.detect_hardware_profile(
            facts=f, environ={"COPS_STORAGE_PROFILE_MIN_TB": "5"},
            marker="/nonexistent")
        self.assertNotEqual(r["detected_profile"], "storage")

    def test_storage_threshold_configurable(self):
        # C6: COPS_STORAGE_BAY_OCCUPANCY_PCT lowers the bar — 60% > 50%.
        f = facts(disk_bays=bays(10, 6))
        r = pd.detect_hardware_profile(
            facts=f, environ={"COPS_STORAGE_BAY_OCCUPANCY_PCT": "50"},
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
        # systemd-detect-virt says kvm — a guest mark is pipeline-B
        # evidence, never a profile; with no operational evidence the
        # node stays unresolved ("auto").
        f = facts(virt={"systemd_detect_virt": "kvm", "dmi_product": "",
                        "dmi_vendor": "", "hypervisor_flag": True,
                        "cpuinfo_hypervisor_flag": True})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "auto")
        self.assertTrue(r["evidence"]["virtualization"]["is_guest"])

    def test_vm_guest_dmi_only(self):
        f = facts(virt={"systemd_detect_virt": "",
                        "dmi_product": "virtualbox",
                        "dmi_vendor": "", "hypervisor_flag": False,
                        "cpuinfo_hypervisor_flag": False})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "auto")
        self.assertTrue(r["evidence"]["virtualization"]["is_guest"])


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
        self.assertEqual(r["detected_profile"], "auto")
        self.assertTrue(r["evidence"]["virtualization"]["is_guest"])


class TestOverrideAndEvidence(unittest.TestCase):
    """13-15: configured>detected; no hostname regex; evidence stored."""

    def _agent_config(self, env):
        from cops_agent import config
        env = dict(env)
        env["COPS_AGENT_RUNTIME_DIR"] = tempfile.mkdtemp()
        # Hermetic: the host's real /etc/cops-agent/agent.yml must never
        # leak into tests (a locked profile_mode on this machine would
        # break auto-mode assertions).
        env["COPS_AGENT_CONFIG"] = os.path.join(
            env["COPS_AGENT_RUNTIME_DIR"], "agent.yml")
        saved = os.environ.copy()
        os.environ.update(env)
        try:
            return config.AgentConfig()
        finally:
            os.environ.clear()
            os.environ.update(saved)

    def test_configured_profile_wins(self):
        # 13 / Part I.9: an EXPLICIT lock keeps the configured profile
        # authoritative; detection still reports hardware underneath.
        cfg = self._agent_config(
            {"COPS_AGENT_PROFILE": "management",
             "COPS_AGENT_PROFILE_MODE": "locked"})
        self.assertEqual(cfg.profile, "management")
        self.assertEqual(cfg.configured_profile, "management")
        self.assertEqual(cfg.profile_mode, "locked")
        self.assertEqual(cfg.profile_source, "operator_lock")

    def test_legacy_profile_without_lock_is_auto(self):
        # B2: a bare COPS_AGENT_PROFILE with no profile_mode is NOT a
        # lock — the value migrates to previous_configured_profile and
        # AUTO detection becomes authoritative.
        cfg = self._agent_config({"COPS_AGENT_PROFILE": "management"})
        self.assertEqual(cfg.profile_mode, "auto")
        self.assertEqual(cfg.profile, cfg.detected_profile)
        self.assertNotEqual(cfg.profile, "management")
        self.assertEqual(cfg.profile_source, "auto_detection")

    def test_auto_reconciles_on_detection_change(self):
        # B4/Part I.10-11: in auto mode a changed detection updates the
        # effective profile via refresh_profile() — no restart, no
        # operator action.  High-confidence evidence applies immediately.
        cfg = self._agent_config({})
        self.assertEqual(cfg.profile_mode, "auto")
        old = cfg.profile
        f = facts(gpu={"gpu_devices": [{"pci": "z", "class": "0x030200",
                                        "vendor": "0x10de"}],
                       "count": 1, "nvidia_smi_present": False})
        cfg.refresh_profile(facts=f)
        self.assertEqual(cfg.detected_profile, "gpu")
        self.assertEqual(cfg.profile, "gpu")
        if old != "gpu":
            self.assertEqual(cfg.profile_previous, old)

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
        # Detector v3: a VERIFIED compute accelerator outranks bay
        # occupancy — a GPU server full of NVMe is gpu, not storage.
        f = facts(block={"physical_disk_count": 10,
                         "total_raw_capacity_tb": 86.4, "disks": []},
                  disk_bays=bays(12, 10),
                  gpu={"gpu_devices": [{"pci": "x", "class": "0x030200",
                                        "vendor": "0x10de"}],
                       "count": 1, "nvidia_smi_present": False})
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertIn("evidence", r)
        self.assertIn("candidates", r)
        self.assertIn("storage", r["candidates"])
        self.assertIn("gpu", r["candidates"])
        self.assertEqual(r["detected_profile"], "gpu")

    def test_machine_mark_login(self):
        f = facts()
        marker = tempfile.mktemp(prefix="cops-profile-")
        with open(marker, "w") as fh:
            fh.write("cluster-login\n")
        r = pd.detect_hardware_profile(facts=f, environ={}, marker=marker)
        self.assertEqual(r["detected_profile"], "cluster-login")
        self.assertEqual(r["operational_role"], "cluster-login")

    def test_virt_guest_does_not_beat_storage(self):
        # A big VM is still a storage server — guest evidence rides
        # pipeline B and never competes with the operational role.
        f = facts(virt={"systemd_detect_virt": "kvm", "dmi_product": "",
                        "dmi_vendor": "", "hypervisor_flag": True,
                        "cpuinfo_hypervisor_flag": False},
                  block={"physical_disk_count": 20,
                         "total_raw_capacity_tb": 200.0, "disks": []},
                  disk_bays=bays(24, 20))
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        # Virt guest status never competes — the storage rule still
        # classifies the node's operational role.
        self.assertEqual(r["detected_profile"], "storage")
        self.assertIn("storage", r["candidates"])
        self.assertTrue(r["evidence"]["virtualization"]["is_guest"])


class TestSlurmRoleDetection(unittest.TestCase):
    """Head/login/management role signals — all package/process facts,
    never a hostname pattern."""

    def _detect(self, f):
        return pd.detect_hardware_profile(
            facts=f, environ={}, marker="/nonexistent")

    def test_active_slurmctld_is_cluster_head(self):
        f = facts(slurm={"slurmctld_active": True, "slurmd_present": True,
                         "slurm_conf": True})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "cluster-head")
        self.assertEqual(r["confidence"], "high")

    def test_standby_controller_package_is_cluster_head(self):
        # slurm-slurmctld installed + slurm.conf + NO slurmd = a head node
        # whose daemon is down (standby/failover) — still cluster-head.
        f = facts(slurm={"slurmctld_active": False,
                         "slurmctld_present": True,
                         "slurmd_present": False, "slurm_conf": True})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "cluster-head")

    def test_controller_package_with_slurmd_is_cpu(self):
        # Both daemon packages installed, controller not running — the
        # worker shape wins; a standby claim needs slurmd ABSENT.
        f = facts(slurm={"slurmctld_active": False,
                         "slurmctld_present": True,
                         "slurmd_present": True, "slurm_conf": True})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "cpu")

    def test_client_only_is_cluster_login(self):
        # slurm.conf + submission clients, no daemon anywhere — the
        # login/submit node shape.
        f = facts(slurm={"slurmctld_active": False,
                         "slurmctld_present": False,
                         "slurmd_present": False, "slurm_client": True,
                         "slurm_conf": True})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "cluster-login")

    def test_clients_without_conf_is_generic(self):
        # Client binaries alone (no slurm.conf) prove nothing — a node
        # can carry tools without belonging to the scheduler.
        f = facts(slurm={"slurmctld_active": False,
                         "slurmd_present": False, "slurm_client": True,
                         "slurm_conf": False})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "auto")

    def test_conf_only_without_clients_is_cpu(self):
        # Legacy behaviour kept: slurm.conf with no client/daemon facts
        # still lands on cpu, not cluster-login.
        f = facts(slurm={"slurmctld_active": False,
                         "slurmd_present": False, "slurm_client": False,
                         "slurm_conf": True})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "cpu")

    def test_xcatd_active_is_management(self):
        f = facts(xcat={"xcatd_present": True, "xcatd_active": True})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "management")
        self.assertEqual(r["candidates"]["management"]["source"], "xcatd")

    def test_installed_xcatd_inactive_not_management(self):
        # xcat installed but the daemon is down proves nothing.
        f = facts(xcat={"xcatd_present": True, "xcatd_active": False})
        r = self._detect(f)
        self.assertNotEqual(r["detected_profile"], "management")

    def test_xcatd_beats_cpu_worker(self):
        # xCAT head that also carries slurmd: management outranks cpu.
        f = facts(slurm={"slurmctld_active": False,
                         "slurmd_present": True, "slurm_conf": True},
                  xcat={"xcatd_present": True, "xcatd_active": True})
        r = self._detect(f)
        self.assertEqual(r["detected_profile"], "management")


class TestBmcGraphicsNotGpu(unittest.TestCase):
    """Part J (req 30-32): Matrox/ASPEED server-console VGA is display
    inventory, NEVER a compute GPU.  node401t class: a CPU worker with
    only onboard Matrox video must detect cpu, not gpu."""

    def _sysfs(self, devices):
        """Fixture /sys/bus/pci/devices tree: [(slot, class, vendor)]."""
        root = tempfile.mkdtemp(prefix="pci-")
        for slot, cls, vendor in devices:
            d = os.path.join(root, "sys/bus/pci/devices", slot)
            os.makedirs(d)
            with open(os.path.join(d, "class"), "w") as fh:
                fh.write(cls + "\n")
            with open(os.path.join(d, "vendor"), "w") as fh:
                fh.write(vendor + "\n")
        return root

    def _no_lspci(self):
        """Stub _run so the lspci fallback is inert in sysfs tests."""
        self._orig_run = pd._run
        pd._run = lambda argv, timeout=5: (127, "not found")

    def tearDown(self):
        if getattr(self, "_orig_run", None):
            pd._run = self._orig_run
            self._orig_run = None

    def _cpu_worker(self, gpu_fact):
        return facts(
            gpu=gpu_fact,
            slurm={"slurmctld_active": False, "slurmd_present": True,
                   "slurm_conf": True},
            disk_bays=bays(10, 5))       # 50% — not storage

    def test_matrox_vga_is_cpu_not_gpu(self):
        # req 30: Matrox G200-class VGA (0x102b, display class) + slurmd
        # -> detected cpu; the gpu candidate MUST NOT exist.
        self._no_lspci()
        root = self._sysfs([("0000:03:00.0", "0x030000", "0x102b")])
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 0)
        self.assertEqual(len(g["display_devices"]), 1)
        dd = g["display_devices"][0]
        self.assertEqual(dd["vendor_name"], "Matrox")
        self.assertFalse(dd["compute_gpu"])
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "cpu")
        self.assertNotIn("gpu", r["candidates"])
        self.assertEqual(r["detector_schema"], 4)
        ev_dd = r["evidence"]["display_devices"][0]
        self.assertEqual(ev_dd["vendor_name"], "Matrox")
        self.assertEqual(ev_dd["purpose"], "server_console_graphics")
        self.assertFalse(ev_dd["compute_gpu"])

    def test_aspeed_vga_is_cpu_not_gpu(self):
        # req 31: ASPEED BMC graphics (0x1a03) — same refusal.
        self._no_lspci()
        root = self._sysfs([("0000:07:00.0", "0x030000", "0x1a03")])
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 0)
        self.assertEqual(g["display_devices"][0]["vendor_name"], "ASPEED")
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "cpu")
        self.assertNotIn("gpu", r["candidates"])

    def test_nvidia_pci_still_gpu(self):
        # req 32: driver-independent detection — NVIDIA PCI device with
        # no driver/nvidia-smi still classifies as a compute GPU.
        self._no_lspci()
        root = self._sysfs([("0000:65:00.0", "0x030200", "0x10de")])
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 1)
        self.assertTrue(g["gpu_devices"][0]["compute_gpu"])
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")

    def test_amd_accelerator_still_gpu(self):
        self._no_lspci()
        root = self._sysfs([("0000:83:00.0", "0x030000", "0x1002")])
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 1)
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")

    def test_unknown_display_vendor_not_gpu(self):
        # A display-class device from an unrecognized vendor is display
        # inventory — PCI class 0x03 alone never classifies.
        self._no_lspci()
        root = self._sysfs([("0000:04:00.0", "0x030000", "0x1a2b")])
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 0)
        self.assertEqual(g["display_devices"][0]["purpose"],
                         "display_controller")
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertNotIn("gpu", r["candidates"])

    def test_unknown_accelerator_vendor_not_gpu(self):
        # PCI class 0x12 (processing accelerator) with unknown vendor:
        # compute capability unknown — not classified, not a display.
        self._no_lspci()
        root = self._sysfs([("0000:09:00.0", "0x120000", "0xbeef")])
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 0)
        self.assertEqual(g["display_devices"], [])

    def _lspci_only(self, output):
        """Empty sysfs + stubbed lspci output — exercises the fallback."""
        root = tempfile.mkdtemp(prefix="pci-empty-")
        os.makedirs(os.path.join(root, "sys/bus/pci/devices"))
        self._orig_run = pd._run
        pd._run = lambda argv, timeout=5: (0, output)
        return root

    def test_lspci_matrox_vga_refused(self):
        root = self._lspci_only(
            "03:00.0 VGA compatible controller: Matrox Electronics "
            "Systems Ltd. MGA G200eW WPCM450 (rev 0a)\n")
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 0)
        self.assertEqual(len(g["display_devices"]), 1)
        self.assertEqual(g["display_devices"][0]["vendor_name"], "Matrox")
        self.assertFalse(g["display_devices"][0]["compute_gpu"])

    def test_lspci_aspeed_vga_refused(self):
        root = self._lspci_only(
            "07:00.0 VGA compatible controller: ASPEED Technology, Inc. "
            "ASPEED Graphics Family (rev 41)\n")
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 0)
        self.assertEqual(g["display_devices"][0]["vendor_name"], "ASPEED")

    def test_lspci_generic_3d_controller_refused(self):
        # "3D controller" alone is NOT compute evidence — the vendor
        # must be a known accelerator maker.
        root = self._lspci_only(
            "65:00.0 3D controller: Mystery Corp Device 9000\n")
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 0)
        self.assertEqual(g["display_devices"], [])

    def test_lspci_nvidia_3d_accepted(self):
        root = self._lspci_only(
            "65:00.0 3D controller: NVIDIA Corporation GA100 "
            "[A100 PCIe 80GB] (rev a1)\n")
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 1)
        self.assertTrue(g["gpu_devices"][0]["compute_gpu"])

    def test_lspci_amd_accelerator_accepted(self):
        root = self._lspci_only(
            "83:00.0 Display controller: Advanced Micro Devices, Inc. "
            "[AMD/ATI] MI210 (rev 01)\n")
        g = pd.gpu_facts(sys_root=root)
        self.assertEqual(g["count"], 1)


class TestGpuEvidenceV3(unittest.TestCase):
    """Detector v3: multi-provider GPU evidence — H100/H200/DGX/HGX must
    resolve gpu from hardware facts alone; probe failure != cpu."""

    def _sysfs(self, devices, dmi=None):
        """Fixture sysroot: [(slot, class, vendor)] + optional DMI."""
        root = tempfile.mkdtemp(prefix="pci-v3-")
        for slot, cls, vendor in devices:
            d = os.path.join(root, "sys/bus/pci/devices", slot)
            os.makedirs(d)
            for fname, val in (("class", cls), ("vendor", vendor)):
                with open(os.path.join(d, fname), "w") as fh:
                    fh.write(val + "\n")
        if dmi:
            ddir = os.path.join(root, "sys/class/dmi/id")
            os.makedirs(ddir)
            for fname, val in dmi.items():
                with open(os.path.join(ddir, fname), "w") as fh:
                    fh.write(val + "\n")
        return root

    def _runner(self, outputs):
        """outputs: {argv-tuple-prefix-string: (rc, stdout)} — first
        matching prefix wins; default is command-not-found."""
        def run(argv, timeout=5):
            key = " ".join(argv)
            for prefix, res in outputs.items():
                if key.startswith(prefix):
                    return res
            return 127, ""
        return run

    def _dead(self):
        """Every external probe fails."""
        return self._runner({})

    def _cpu_worker(self, gpu_fact):
        return facts(
            gpu=gpu_fact,
            slurm={"slurmctld_active": False, "slurmd_present": True,
                   "slurm_conf": True},
            disk_bays=bays(10, 5))

    def _detect(self, root, run=None):
        f = self._cpu_worker(pd.gpu_facts(
            sys_root=root, runner=run or self._dead()))
        return pd.detect_hardware_profile(facts=f, environ={},
                                          marker="/nonexistent")

    def test_h200_sysfs(self):
        # H200 SXM: NVIDIA 0x10de, 3D-controller class 0x030200.
        root = self._sysfs([("0000:65:00.0", "0x030200", "0x10de")])
        r = self._detect(root)
        self.assertEqual(r["detected_profile"], "gpu")
        self.assertEqual(r["gpu"]["count"], 1)
        self.assertIn("sysfs_pci", r["gpu"]["sources"])
        self.assertEqual(r["winning_rule"], "gpu")

    def test_h100_sysfs(self):
        # H100: same class/vendor — model string never needed.
        root = self._sysfs([("0000:4d:00.0", "0x030200", "0x10de")])
        r = self._detect(root)
        self.assertEqual(r["detected_profile"], "gpu")
        self.assertEqual(r["gpu"]["count"], 1)

    def test_dgx_h200_platform(self):
        # DGX H200: 8 NVIDIA GPUs + DMI platform + high NVMe occupancy
        # + slurmd -> gpu, never cpu/storage.
        devs = [("0000:%02x:00.0" % (0x20 + i), "0x030200", "0x10de")
                for i in range(8)]
        devs.append(("0000:18:00.0", "0x030000", "0x1a03"))  # ASPEED BMC
        root = self._sysfs(devs, dmi={"sys_vendor": "NVIDIA",
                                      "product_name": "DGX H200",
                                      "product_version": ""})
        f = facts(
            gpu=pd.gpu_facts(sys_root=root, runner=self._dead()),
            slurm={"slurmctld_active": False, "slurmd_present": True,
                   "slurm_conf": True},
            disk_bays=bays(10, 8))   # 80% occupied — storage candidate
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")
        self.assertEqual(r["gpu"]["count"], 8)
        self.assertTrue(r["gpu"]["gpu_platform"])
        self.assertEqual(r["gpu"]["platform_model"], "DGX H200")
        self.assertIn("storage", r["candidates"])  # evidence kept
        self.assertFalse(r["gpu"]["pci_inventory_unavailable"])

    def test_dgx_h100_platform(self):
        devs = [("0000:%02x:00.0" % (0x30 + i), "0x030200", "0x10de")
                for i in range(8)]
        root = self._sysfs(devs, dmi={"sys_vendor": "NVIDIA",
                                      "product_name": "DGX H100",
                                      "product_version": ""})
        r = self._detect(root)
        self.assertEqual(r["detected_profile"], "gpu")
        self.assertEqual(r["gpu"]["count"], 8)
        self.assertTrue(r["gpu"]["gpu_platform"])

    def test_dgx_platform_only_no_pci(self):
        # DGX DMI but PCI enumeration produced nothing: still gpu via
        # platform evidence, and the missing inventory is REPORTED.
        root = self._sysfs([], dmi={"sys_vendor": "NVIDIA",
                                    "product_name": "DGX H200",
                                    "product_version": ""})
        r = self._detect(root)
        self.assertEqual(r["detected_profile"], "gpu")
        self.assertTrue(r["gpu"]["gpu_platform"])
        self.assertTrue(r["gpu"]["pci_inventory_unavailable"])

    def test_nvidia_smi_only(self):
        # The reported defect: sysfs unreadable + lspci unavailable,
        # but nvidia-smi enumerates two H200s -> gpu.
        root = tempfile.mkdtemp(prefix="pci-none-")
        # no sys/bus/pci/devices at all -> sysfs probe fails
        run = self._runner({
            "nvidia-smi -L": (0,
                "GPU 0: NVIDIA H200 141GB (UUID: GPU-aaaa)\n"
                "GPU 1: NVIDIA H200 141GB (UUID: GPU-bbbb)\n"),
            "nvidia-smi --query-gpu": (0,
                "0, NVIDIA H200 141GB, 00000000:65:00.0, GPU-aaaa\n"
                "1, NVIDIA H200 141GB, 00000000:9b:00.0, GPU-bbbb\n")})
        g = pd.gpu_facts(sys_root=root, runner=run)
        self.assertEqual(g["count"], 2)
        self.assertIn("nvidia_smi", g["evidence_sources"])
        self.assertEqual(g["models"], ["NVIDIA H200 141GB"])
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")

    def test_sysfs_broken_driver_still_gpu(self):
        # PCI hardware present, nvidia-smi errors: driver health never
        # demotes physical hardware.
        root = self._sysfs([("0000:65:00.0", "0x030200", "0x10de")])
        run = self._runner({"nvidia-smi": (9, "NVIDIA-SMI has failed")})
        g = pd.gpu_facts(sys_root=root, runner=run)
        self.assertEqual(g["count"], 1)
        self.assertFalse(g["sources"]["nvidia_smi"]["ok"])
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")

    def test_no_driver_no_smi_still_gpu(self):
        root = self._sysfs([("0000:65:00.0", "0x030200", "0x10de")])
        r = self._detect(root)
        self.assertEqual(r["detected_profile"], "gpu")

    def test_lspci_numeric_fallback(self):
        # sysfs empty but `lspci -Dn` enumerates: 0302 + 10de -> gpu
        # without any product-name recognition.
        root = self._sysfs([])
        run = self._runner({
            "lspci -Dn": (0, '0000:65:00.0 "0302" "10de" "2330"\n')})
        g = pd.gpu_facts(sys_root=root, runner=run)
        self.assertEqual(g["count"], 1)
        self.assertIn("lspci_numeric", g["evidence_sources"])
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")

    def test_dedup_across_providers(self):
        # One H200 seen via sysfs + lspci -Dn + nvidia-smi + /proc =
        # ONE GPU, not four.
        root = self._sysfs([("0000:65:00.0", "0x030200", "0x10de")])
        proc = os.path.join(root, "proc/driver/nvidia/gpus",
                            "0000:65:00.0")
        os.makedirs(proc)
        with open(os.path.join(proc, "information"), "w") as fh:
            fh.write("Model: NVIDIA H200 141GB\n")
        run = self._runner({
            "lspci -Dn": (0, '0000:65:00.0 "0302" "10de" "2330"\n'),
            "nvidia-smi -L": (0,
                "GPU 0: NVIDIA H200 141GB (UUID: GPU-aaaa)\n"),
            "nvidia-smi --query-gpu": (0,
                "0, NVIDIA H200 141GB, 00000000:65:00.0, GPU-aaaa\n")})
        g = pd.gpu_facts(sys_root=root, runner=run)
        self.assertEqual(g["count"], 1)
        d = g["gpu_devices"][0]
        self.assertIn("lspci_numeric", d.get("also_via", []))
        self.assertIn("nvidia_smi", d.get("also_via", []))
        self.assertIn("nvidia_proc", d.get("also_via", []))
        self.assertEqual(sorted(g["evidence_sources"]),
                         ["lspci_numeric", "nvidia_proc", "nvidia_smi",
                          "sysfs_pci"])

    def test_norm_pci_bus_forms(self):
        self.assertEqual(pd.norm_pci_bus("0000:65:00.0"), "0000:65:00.0")
        self.assertEqual(pd.norm_pci_bus("65:00.0"), "0000:65:00.0")
        self.assertEqual(pd.norm_pci_bus("00000000:65:00.0"),
                         "0000:65:00.0")
        self.assertEqual(pd.norm_pci_bus(""), "")
        self.assertEqual(pd.norm_pci_bus("not-pci"), "")

    def test_nvidia_nvswitch_not_gpu(self):
        # NVIDIA vendor alone is NOT evidence: bridge/NVSwitch/network
        # class devices never classify gpu.
        root = self._sysfs([
            ("0000:05:00.0", "0x068000", "0x10de"),  # NVSwitch bridge
            ("0000:06:00.0", "0x020700", "0x10de"),  # NIC
            ("0000:07:00.0", "0x060400", "0x10de"),  # PCIe bridge
        ])
        g = pd.gpu_facts(sys_root=root, runner=self._dead())
        self.assertEqual(g["count"], 0)
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertNotIn("gpu", r["candidates"])
        self.assertEqual(r["detected_profile"], "cpu")

    def test_gpu_beats_storage(self):
        # 8x H200 + 80% bay occupancy + slurmd -> gpu, not storage.
        devs = [("0000:%02x:00.0" % (0x40 + i), "0x030200", "0x10de")
                for i in range(8)]
        root = self._sysfs(devs)
        f = facts(
            gpu=pd.gpu_facts(sys_root=root, runner=self._dead()),
            slurm={"slurmctld_active": False, "slurmd_present": True,
                   "slurm_conf": True},
            disk_bays=bays(10, 8))
        r = pd.detect_hardware_profile(facts=f, environ={},
                                       marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "gpu")

    def test_probe_failure_not_cpu_demotion(self):
        # All GPU providers failed -> cpu result is LOW confidence, so
        # hysteresis keeps a known-gpu node gpu for 3 matching cycles.
        g = {"gpu_devices": [], "count": 0, "display_devices": [],
             "models": [], "sources": {"sysfs": {"ok": False}},
             "evidence_sources": [], "probe_failed": True,
             "probe_failures": ["sysfs"], "nvidia_smi_present": False}
        r = pd.detect_hardware_profile(
            facts=self._cpu_worker(g), environ={}, marker="/nonexistent")
        self.assertEqual(r["detected_profile"], "cpu")
        self.assertEqual(r["confidence"], "low")
        self.assertTrue(r["evidence"]["gpu_probe_failed"])

    def test_transient_failure_keeps_gpu(self):
        # Cycle 1 gpu, cycle 2 all-probe-fail cpu(low) — hysteresis
        # refuses the demotion; cycle 3+ clean zero-GPU scans demote
        # only after PROFILE_HYSTERESIS_COUNT consecutive matches.
        from cops_agent import config
        env = {"COPS_AGENT_RUNTIME_DIR": tempfile.mkdtemp()}
        env["COPS_AGENT_CONFIG"] = os.path.join(
            env["COPS_AGENT_RUNTIME_DIR"], "agent.yml")
        saved = os.environ.copy()
        os.environ.update(env)
        try:
            cfg = config.AgentConfig()
        finally:
            os.environ.clear()
            os.environ.update(saved)
        good = facts(gpu={"gpu_devices": [{"pci": "x",
                                           "class": "0x030200",
                                           "vendor": "0x10de"}],
                          "count": 1, "nvidia_smi_present": False},
                     slurm={"slurmctld_active": False,
                            "slurmd_present": True, "slurm_conf": True})
        cfg.refresh_profile(facts=good)
        self.assertEqual(cfg.profile, "gpu")
        broken = facts(gpu={"gpu_devices": [], "count": 0,
                            "display_devices": [], "models": [],
                            "sources": {}, "evidence_sources": [],
                            "probe_failed": True,
                            "probe_failures": ["sysfs"],
                            "nvidia_smi_present": False},
                       slurm={"slurmctld_active": False,
                              "slurmd_present": True,
                              "slurm_conf": True})
        for _ in range(2):  # transient failures never demote
            cfg.refresh_profile(facts=broken)
            self.assertEqual(cfg.profile, "gpu")
        clean = facts(slurm={"slurmctld_active": False,
                             "slurmd_present": True,
                             "slurm_conf": True})
        for _ in range(cfg.PROFILE_HYSTERESIS_COUNT):
            cfg.refresh_profile(facts=clean)
        self.assertEqual(cfg.profile, "cpu")

    def test_schema_v3_invalidates_v2_state(self):
        # Persisted v2 detected/effective values are dropped on startup;
        # live detection re-runs — stale cpu on an H200 cannot survive.
        from cops_agent import config
        state_dir = tempfile.mkdtemp()
        with open(os.path.join(state_dir, "profile-state.json"),
                  "w") as fh:
            json.dump({"detector_schema": 2, "detected": "cpu",
                       "effective": "cpu", "previous": "generic",
                       "previous_configured_profile": "management"}, fh)
        env = {"COPS_AGENT_RUNTIME_DIR": tempfile.mkdtemp(),
               "COPS_AGENT_STATE_DIR": state_dir}
        env["COPS_AGENT_CONFIG"] = os.path.join(
            env["COPS_AGENT_RUNTIME_DIR"], "agent.yml")
        saved = os.environ.copy()
        os.environ.update(env)
        try:
            cfg = config.AgentConfig()
        finally:
            os.environ.clear()
            os.environ.update(saved)
        self.assertEqual(cfg.detector_schema, 4)
        st = cfg._load_profile_state()
        self.assertEqual(st.get("schema_reset_reason"),
                         "detector_v4_profile_virt_separation")
        # v2's persisted "detected"/"effective" were discarded; the
        # values now present come from the fresh v3 detection cycle.
        self.assertEqual(st["detected"], cfg.detected_profile)
        self.assertEqual(st["effective"], cfg.profile)
        # identity/history survives the invalidation
        self.assertEqual(st.get("previous_configured_profile"),
                         "management")


if __name__ == "__main__":
    unittest.main(verbosity=2)
