import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "firstboot"))
import importlib.util
spec = importlib.util.spec_from_file_location(
    "cops_firstboot",
    Path(__file__).resolve().parent.parent / "firstboot" / "cops-firstboot.py",
)
fb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fb)


SVC = {
    "ctid": 150, "service": "gateway", "resources": {"cores": 1, "memory_mib": 384},
    "rootfs": {"size_gib": 8, "storage": "local-lvm"},
    "mounts": [{"slot": "mp0", "path": "/var/lib/cops/certificates"}],
    "network": {"bridges": ["vmbr2", "vmbr1"]}, "unprivileged": True,
}


class NetArgs(unittest.TestCase):
    def test_deterministic_bridge_order_and_ips(self):
        args = fb.net_args(SVC)
        self.assertEqual(args[0], "--net0")
        self.assertIn("bridge=vmbr1", args[1])          # sorted: vmbr1 first
        self.assertIn("ip=10.77.10.150/24", args[1])
        self.assertIn("gw=10.77.10.1", args[1])         # provisioning path
        self.assertEqual(args[2], "--net1")
        self.assertIn("bridge=vmbr2", args[3])
        self.assertIn("ip=10.77.20.150/24", args[3])
        self.assertNotIn("gw=", args[3])                # one default route

    def test_unknown_bridge_falls_back_to_dhcp(self):
        svc = {**SVC, "network": {"bridges": ["vmbr9"]}}
        args = fb.net_args(svc)
        self.assertIn("ip=dhcp", args[1])


class WriteState(unittest.TestCase):
    def test_round_trip(self):
        with tempfile.TemporaryDirectory() as td:
            fb.STATE_PATH = Path(td) / "state.json"
            fb.write_state([{"ctid": 100, "status": "running", "optional": False}], "READY")
            s = json.loads(fb.STATE_PATH.read_text())
            self.assertEqual(s["state"], "READY")
            self.assertEqual(s["services"][0]["ctid"], 100)
            self.assertEqual(s["kind"], "cops-os-firstboot-state")


if __name__ == "__main__":
    unittest.main()
