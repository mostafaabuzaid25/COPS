import copy
import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location("container_plan", Path(__file__).resolve().parents[1] / "containers/plan.py")
plan = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(plan)


def config(ai=False):
    names = [row[0] for row in plan.SERVICES if row[0] != "ai" or ai]
    return {"storage": "local-lvm", "backend_bridge": "vmbr1", "application_bridge": "vmbr0",
            "ai": ai, "images": {name: {"version": "1.0.0", "sha256": "a" * 64} for name in names}}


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
