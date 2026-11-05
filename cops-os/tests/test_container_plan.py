import copy
import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location("container_plan", Path(__file__).resolve().parents[1] / "containers/plan.py")
plan = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(plan)


def config(ai=False):
    ai_cfg = ai if isinstance(ai, dict) else ({"enabled": True} if ai else False)
    names = [row[0] for row in plan.SERVICES
             if row[0] != "ai" or (isinstance(ai_cfg, dict) and ai_cfg.get("enabled", True))]
    return {"storage": "local-lvm", "backend_bridge": "vmbr1", "application_bridge": "vmbr0",
            "ai": ai_cfg, "images": {name: {"version": "1.0.0", "sha256": "a" * 64} for name in names}}


class ContainerPlanTests(unittest.TestCase):
    def test_mandatory_topology_and_persistence(self):
        value = plan.build_plan(config())
        self.assertFalse(value["deployed"])
        services = {item["service"]: item for item in value["services"]}
        self.assertEqual(set(services), {"core", "database", "telemetry", "workers", "gateway"})
        self.assertEqual(services["database"]["network"]["bridges"], ["vmbr1"])
        self.assertEqual(services["database"]["mounts"][0]["path"], "/var/lib/cops-data")
        self.assertEqual(services["gateway"]["network"]["bridges"], ["vmbr1", "vmbr0"])
        for service in services.values():
            self.assertTrue(service["unprivileged"])
            self.assertTrue(service["network"]["firewall"])
            self.assertEqual(service["health"]["status"], "not-probed")
            self.assertTrue(service["mounts"][0]["preserve_on_replace"])
            self.assertTrue(service["mounts"][0]["backup"])
            self.assertNotIn("host_path", service["mounts"][0])

    def test_conflicts_are_deterministic_and_unique(self):
        existing = [100, 101, 110, 120, 130, 150]
        value = plan.build_plan(config(), existing)
        ids = [item["ctid"] for item in value["services"]]
        self.assertEqual(ids, [102, 111, 121, 131, 151])
        self.assertEqual(len(ids), len(set(ids)))
        self.assertFalse(set(ids) & set(existing))
        self.assertEqual(value, plan.build_plan(config(), reversed(existing)))

    def test_ai_is_optional_and_configuration_is_not_modified(self):
        original = config(True)
        before = copy.deepcopy(original)
        value = plan.build_plan(original)
        self.assertIn("ai", [item["service"] for item in value["services"]])
        self.assertEqual(original, before)
        value["services"][0]["image"]["version"] = "2.0.0"
        self.assertEqual(original, before)

    def test_ai_container_contract(self):
        value = plan.build_plan(config(True))
        ai = next(item for item in value["services"] if item["service"] == "ai")
        self.assertEqual(ai["ctid"], 140)
        self.assertTrue(ai["unprivileged"])
        self.assertEqual([m["path"] for m in ai["mounts"]],
                         ["/var/lib/cops-ai/models", "/var/lib/cops-ai/cache",
                          "/var/lib/cops-ai/index"])
        self.assertEqual(ai["network"]["bridges"], ["vmbr1"])
        self.assertEqual(value["network_policy"]["ai_clients"], ["core"])
        self.assertFalse(value["network_policy"]["ai_public_listener"])
        self.assertEqual(ai["ai"]["mode"], "local-fast")
        self.assertEqual(ai["ai"]["context_source"], "core-api")
        self.assertFalse(ai["ai"]["public_listener"])
        gpu = ai["gpu"]
        self.assertTrue(gpu["required"])
        self.assertFalse(gpu["privileged"])
        self.assertEqual(gpu["driver"], "host-kernel")
        self.assertEqual(gpu["userspace"], "container")
        self.assertEqual(gpu["compute_device_pattern"], "/dev/nvidia[0-9]+")
        self.assertIsNone(gpu["approved_devices"])

    def test_ai_explicit_ctid_and_modes(self):
        value = plan.build_plan(config({"enabled": True, "ctid": 201,
                                        "mode": "remote",
                                        "gpu": {"required": False}}))
        ai = next(item for item in value["services"] if item["service"] == "ai")
        self.assertEqual(ai["ctid"], 201)
        self.assertEqual(ai["preferred_ctid"], 201)
        self.assertEqual(ai["ai"]["mode"], "remote")
        self.assertFalse(ai["gpu"]["required"])
        with self.assertRaises(ValueError):
            plan.build_plan(config({"enabled": True, "ctid": 100}), [100])
        with self.assertRaises(ValueError):
            plan.build_plan(config({"enabled": True, "mode": "cpu",
                                    "gpu": {"required": True}}))
        with self.assertRaises(ValueError):
            plan.build_plan(config({"enabled": True, "mode": "turbo"}))
        with self.assertRaises(ValueError):
            plan.build_plan(config({"enabled": True,
                                    "gpu": {"devices": ["/dev/sda"]}}))
        disabled = plan.build_plan(config({"enabled": False}))
        self.assertNotIn("ai", [item["service"] for item in disabled["services"]])
        self.assertNotIn("ai_clients", disabled["network_policy"])

    def test_rejects_unsafe_configuration(self):
        variants = [{"storage": "../../etc"}, {"application_bridge": "vmbr1"},
                    {"ai": "false"}, {"privileged": True}, {"images": {}},
                    {"resources": {"core": {"cores": True}}},
                    {"resources": {"core": {"memory_mib": -1}}},
                    {"persistent_gib": {"database": 0}},
                    {"resources": {"ai": {"cores": 2}}},
                    {"resources": {"core": {"host_devices": ["/dev/sda"]}}}]
        for variant in variants:
            with self.subTest(variant=variant), self.assertRaises(ValueError):
                plan.build_plan(dict(config(), **variant))
        for existing in ([True], [-1], ["100"]):
            with self.assertRaises(ValueError):
                plan.build_plan(config(), existing)

    def test_image_pin_required(self):
        for image in ({"version": "latest", "sha256": "a" * 64},
                      {"version": "1.0.0", "sha256": "bad"},
                      {"version": "1.0.0", "sha256": "a" * 64, "url": "http://untrusted"}):
            value = config()
            value["images"]["database"] = image
            with self.assertRaises(ValueError):
                plan.build_plan(value)


if __name__ == "__main__":
    unittest.main()
