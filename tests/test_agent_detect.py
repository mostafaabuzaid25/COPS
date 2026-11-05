#!/usr/bin/env python3
"""Hardware profile detection tests — injected facts, never live probes.

detect_hardware_profile accepts a pre-seeded ``facts`` dict so the whole
classification matrix is exercised without touching /sys, lspci, or any
collector binary.  These rules decide every unconfigured node's profile —
they must be deterministic and vendor-accurate.

Run: python3 tests/test_agent_detect.py
"""

import os
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import profile_detect as pd  # noqa: E402

EMPTY = {"virt": {}, "hypervisor": {}, "block": {},
         "gpu": {"count": 0}, "slurm": {}, "xcat": {},
         "disk_bays": {}}

NOMARK = os.path.join(tempfile.mkdtemp(prefix="cops-det-"), "absent.mark")


def detect(**facts):
    f = dict(EMPTY)
    f.update(facts)
    return pd.detect_hardware_profile(facts=f, environ={}, marker=NOMARK)


class GpuClassificationTests(unittest.TestCase):
    def test_compute_gpu_classifies_gpu_high(self):
        rep = detect(gpu={"count": 1, "models": ["Tesla P100"],
                          "evidence_sources": ["sysfs_pci"]})
        self.assertEqual(rep["detected_profile"], "gpu")
        self.assertEqual(rep["confidence"], "high")

    def test_display_only_device_never_classifies(self):
        # The Matrox/ASPEED regression (detector schema v2): console/
        # management graphics must never count as a compute GPU — they
        # stay in display_devices inventory as evidence.
        rep = detect(gpu={"count": 0,
                          "display_devices": [
                              {"vendor_name": "ASPEED",
                               "compute_gpu": False},
                              {"vendor_name": "Matrox",
                               "compute_gpu": False}]})
        self.assertNotEqual(rep["detected_profile"], "gpu")
        self.assertEqual(
            len(rep["evidence"].get("display_devices") or []), 2)

    def test_gpu_probe_failure_drops_confidence(self):
        # Every GPU provider failed — absence of evidence is NOT a
        # negative result.  Detection stays honest (cpu via slurmd) but
        # confidence drops to low so a persisted gpu survives.
        rep = detect(gpu={"count": 0, "probe_failed": True,
                          "probe_failures": ["lspci", "nvidia_smi"]},
                     slurm={"slurmd_present": True})
        self.assertEqual(rep["detected_profile"], "cpu")
        self.assertEqual(rep["confidence"], "low")
        self.assertTrue(rep["evidence"].get("gpu_probe_failed"))

    def test_pci_inventory_unavailable_is_evidence(self):
        rep = detect(gpu={"count": 0,
                          "gpu_pci_inventory_unavailable": True})
        self.assertTrue(rep["gpu"].get("pci_inventory_unavailable"))


class SlurmClassificationTests(unittest.TestCase):
    def test_slurmctld_classifies_cluster_head(self):
        rep = detect(slurm={"slurmctld_active": True})
        self.assertEqual(rep["detected_profile"], "cluster-head")
        self.assertEqual(rep["confidence"], "high")

    def test_standby_head_package_shape(self):
        # slurmctld installed + slurm.conf + no worker daemon = a
        # standby head, even while the daemon is stopped.
        rep = detect(slurm={"slurmctld_present": True,
                            "slurm_conf": True,
                            "slurmd_present": False})
        self.assertEqual(rep["detected_profile"], "cluster-head")

    def test_slurmd_classifies_cpu_medium(self):
        rep = detect(slurm={"slurmd_present": True})
        self.assertEqual(rep["detected_profile"], "cpu")
        self.assertEqual(rep["confidence"], "medium")

    def test_client_only_classifies_cluster_login(self):
        # slurm.conf + submit clients with NO Slurm daemon = a
        # login/submit node — absence of daemons is the signal.
        rep = detect(slurm={"slurm_conf": True, "slurm_client": True,
                            "slurmd_present": False,
                            "slurmctld_present": False})
        self.assertEqual(rep["detected_profile"], "cluster-login")
        self.assertEqual(rep["confidence"], "high")


class StorageClassificationTests(unittest.TestCase):
    def test_bay_occupancy_above_threshold_classifies(self):
        rep = detect(disk_bays={"total_bays": 24, "occupied_bays": 20,
                                "occupancy_pct": 83.0, "source": "sysfs"})
        self.assertEqual(rep["detected_profile"], "storage")
        self.assertEqual(rep["confidence"], "high")

    def test_capacity_alone_never_classifies(self):
        # Raw capacity is telemetry — a 500TB node with no known bays
        # is not a storage profile.
        rep = detect(block={"physical_disk_count": 40,
                            "total_raw_capacity_tb": 500.0},
                     disk_bays={"total_bays": 0})
        self.assertNotEqual(rep["detected_profile"], "storage")

    def test_unknown_bay_count_never_classifies(self):
        rep = detect(disk_bays={"total_bays": 0, "occupancy_pct": 99.0})
        self.assertNotEqual(rep["detected_profile"], "storage")

    def test_partial_bay_facts_never_crash(self):
        # A provider that reports total+occupancy but omits
        # occupied_bays must not crash the whole detection (regression:
        # direct key access used to KeyError and kill the report).
        rep = detect(disk_bays={"total_bays": 10,
                                "occupancy_pct": 90.0})
        self.assertEqual(rep["detected_profile"], "storage")


class PrecedenceTests(unittest.TestCase):
    def test_head_beats_gpu_and_cpu(self):
        # A controller that also runs slurmd and carries a GPU keeps
        # the head role — PRECEDENCE puts cluster-head last.
        rep = detect(slurm={"slurmctld_active": True,
                            "slurmd_present": True},
                     gpu={"count": 2, "evidence_sources": ["pci"]})
        self.assertEqual(rep["detected_profile"], "cluster-head")

    def test_gpu_beats_cpu(self):
        rep = detect(slurm={"slurmd_present": True},
                     gpu={"count": 1, "evidence_sources": ["pci"]})
        self.assertEqual(rep["detected_profile"], "gpu")

    def test_unresolved_floor_is_auto_low(self):
        rep = detect()
        self.assertEqual(rep["detected_profile"], "auto")
        self.assertEqual(rep["confidence"], "low")

    def test_machine_mark_classifies(self):
        mark = os.path.join(tempfile.mkdtemp(prefix="cops-det-"),
                            "profile")
        with open(mark, "w") as f:
            f.write("management\n")
        rep = pd.detect_hardware_profile(
            facts=dict(EMPTY), environ={}, marker=mark)
        self.assertEqual(rep["detected_profile"], "management")
        self.assertEqual(rep["operational_role"], "management")


class PciGateTests(unittest.TestCase):
    """Vendor×class gate shared by every PCI enumerator — the accuracy
    boundary that keeps workstation graphics out of the gpu role."""

    def test_nvidia_amd_any_gpu_class(self):
        self.assertTrue(pd._pci_is_compute("0x03", "0x10de"))
        self.assertTrue(pd._pci_is_compute("0x12", "0x10de"))
        self.assertTrue(pd._pci_is_compute("0x03", "0x1002"))

    def test_intel_accelerator_class_only(self):
        # Data-center Intel accelerators present as 0x12 — counted.
        self.assertTrue(pd._pci_is_compute("0x12", "0x8086"))
        # Integrated Intel VGA is 0x03 — never a compute GPU.
        self.assertFalse(pd._pci_is_compute("0x03", "0x8086"))

    def test_unknown_vendors_never_compute(self):
        self.assertFalse(pd._pci_is_compute("0x12", "0x102b"))  # Matrox
        self.assertFalse(pd._pci_is_compute("0x12", "0x1a03"))  # ASPEED
        self.assertFalse(pd._pci_is_compute("0x03", "0x1234"))

    def test_lspci_text_intel_requires_accel_string(self):
        self.assertTrue(pd._lspci_compute_vendor(
            "processing accelerators: intel corporation"))
        self.assertTrue(pd._lspci_compute_vendor(
            "3d controller: intel corporation"))
        self.assertFalse(pd._lspci_compute_vendor(
            "vga compatible controller: intel corporation"))

    def test_lspci_text_display_vendors_refused(self):
        self.assertFalse(pd._lspci_compute_vendor(
            "vga compatible controller: aspeed technology"))
        self.assertFalse(pd._lspci_compute_vendor(
            "3d controller: matrox electronics"))


class SysfsEnumerationTests(unittest.TestCase):
    """Real _gpu_sysfs enumeration against a fixture PCI tree."""

    def _pci_tree(self, devs):
        root = tempfile.mkdtemp(prefix="cops-pci-")
        base = os.path.join(root, "sys/bus/pci/devices")
        os.makedirs(base)
        for slot, cls, vendor in devs:
            d = os.path.join(base, slot)
            os.makedirs(d)
            for k, v in (("class", cls), ("vendor", vendor),
                         ("device", "0x0001"),
                         ("subsystem_vendor", "0x0000"),
                         ("subsystem_device", "0x0000")):
                with open(os.path.join(d, k), "w") as f:
                    f.write(v + "\n")
        return root

    def test_intel_accelerator_counted_vga_ignored(self):
        root = self._pci_tree([
            ("0000:65:00.0", "0x120000", "0x8086"),  # DC GPU
            ("0000:00:02.0", "0x030000", "0x8086"),  # integrated VGA
            ("0000:00:1f.0", "0x060100", "0x8086"),  # chipset, off-class
        ])
        devices, displays = {}, []
        rep = pd._gpu_sysfs(root, devices, displays)
        self.assertEqual(rep["found"], 1)
        self.assertIn("0000:65:00.0", devices)
        self.assertEqual(len(displays), 1)
        self.assertFalse(displays[0]["compute_gpu"])

    def test_matrox_lands_in_display_inventory(self):
        root = self._pci_tree([
            ("0000:03:00.0", "0x030000", "0x102b")])
        devices, displays = {}, []
        rep = pd._gpu_sysfs(root, devices, displays)
        self.assertEqual(rep["found"], 0)
        self.assertEqual(displays[0]["vendor_name"], "Matrox")


class EvidenceAccuracyTests(unittest.TestCase):
    def test_storage_probe_unknown_flagged(self):
        rep = detect(disk_bays={"total_bays": 0,
                                "occupancy_unknown": True})
        self.assertTrue(rep["evidence"].get("storage_probe_unknown"))

    def test_known_empty_bays_not_flagged_unknown(self):
        rep = detect(disk_bays={"total_bays": 12, "occupied_bays": 0,
                                "occupancy_pct": 0.0})
        self.assertFalse(rep["evidence"].get("storage_probe_unknown"))


class ReportContractTests(unittest.TestCase):
    def test_report_exposes_dimensions_separately(self):
        rep = detect(gpu={"count": 1, "evidence_sources": ["pci"]})
        for key in ("detected_profile", "confidence", "evidence",
                    "candidates", "gpu", "detector_schema"):
            self.assertIn(key, rep)

    def test_virt_is_evidence_never_classification(self):
        rep = detect(virt={"dmi": "kvm guest"},
                     hypervisor={"vms": ["a", "b"]})
        self.assertNotIn(rep["detected_profile"],
                         ("vm-guest", "hypervisor"))
        self.assertIn("virtualization", rep["evidence"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
