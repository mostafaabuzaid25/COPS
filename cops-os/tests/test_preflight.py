import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("preflight", Path(__file__).resolve().parents[1] / "scripts/preflight.py")
preflight = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(preflight)


class PreflightTests(unittest.TestCase):
    def test_evidence_is_not_inferred_from_tools(self):
        with tempfile.TemporaryDirectory() as temp:
            value = preflight.report(temp)
            self.assertEqual(value["alpha_readiness"], "BLOCKED")
            self.assertTrue(all(v is False for v in value["evidence"].values()))
            self.assertIn("no pinned Proxmox base ISO supplied", value["blockers"])
            self.assertIn("cops-os/scripts/preflight.py", value["source"]["files_sha256"])

    def test_base_digest_validation(self):
        with tempfile.TemporaryDirectory() as temp:
            iso = Path(temp) / "fixture.iso"
            iso.write_bytes(b"fixture only, not a bootable ISO")
            value = preflight.report(temp, iso, "0" * 64)
            self.assertIn("base ISO digest absent or mismatched", value["blockers"])
            value = preflight.report(temp, iso, preflight.digest(iso))
            self.assertNotIn("base ISO digest absent or mismatched", value["blockers"])
            self.assertFalse(value["evidence"]["boot_verified"])

    def test_distribution_qemu_location_is_recognized(self):
        with patch.object(preflight.shutil, "which", return_value=None), \
             patch.object(preflight.Path, "is_file", return_value=True), \
             patch.object(preflight.os, "access", return_value=True):
            tools = preflight.find_tools()
            self.assertEqual(tools["qemu-system-x86_64"], "/usr/libexec/qemu-kvm")

    def test_workspace_must_exist(self):
        with self.assertRaises(OSError):
            preflight.report("/nonexistent-cops-os-workspace")


if __name__ == "__main__":
    unittest.main()
