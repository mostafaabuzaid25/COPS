import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location("adapter", Path(__file__).resolve().parents[1] / "integration/proxmox/adapter.py")
adapter = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(adapter)


class AdapterTests(unittest.TestCase):
    def setUp(self):
        self.calls, self.events = [], []
        self.allowed = True
        self.client = adapter.ProxmoxAdapter(
            "https://fixture.invalid:8006", "reader@pve!cops", "fixture-secret",
            lambda actor, cap: self.allowed and actor == "reader" and cap == "appliance.proxmox.read",
            self.events.append, ["fixture-node"],
            transport=lambda path: self.calls.append(path) or {"fixture": True})

    def test_typed_routes_and_audit(self):
        for op in self.client.OPERATIONS:
            kwargs = {"node": "fixture-node"} if "{node}" in self.client.OPERATIONS[op] else {}
            if op == "task_status":
                kwargs["task"] = "UPID:fixture-node:0001:0002:0003:backup:100:root@pam:"
            self.assertEqual(self.client.read(op, "reader", **kwargs), {"fixture": True})
        self.assertEqual(len(self.calls), 10)
        self.assertTrue(all(event["outcome"] == "success" for event in self.events))
        self.assertNotIn("fixture-secret", str(self.events))

    def test_live_authorization_revocation(self):
        self.client.read("nodes", "reader")
        self.allowed = False
        with self.assertRaisesRegex(adapter.AdapterError, "forbidden"):
            self.client.read("nodes", "reader")
        self.assertEqual(len(self.calls), 1)

    def test_targets_and_operations_fail_closed(self):
        for operation, kwargs in [("delete", {}), ("node_status", {"node": "other"}),
                                  ("node_status", {"node": "../fixture-node"}),
                                  ("nodes", {"node": "fixture-node"}),
                                  ("nodes", {"task": "unexpected"}),
                                  ("task_status", {"node": "fixture-node", "task": "UPID:other:1"})]:
            with self.assertRaises(adapter.AdapterError):
                self.client.read(operation, "reader", **kwargs)
        self.assertEqual(self.calls, [])

    def test_configuration_rejects_insecure_origins(self):
        for endpoint in ["http://fixture.invalid", "https://user:pass@fixture.invalid", "https://fixture.invalid/api", "https://fixture.invalid/?x=1"]:
            with self.assertRaises(ValueError):
                adapter.ProxmoxAdapter(endpoint, "r@pve!r", "secret", lambda *a: True, lambda x: None, ["fixture-node"])

    def test_redirects_are_not_followed(self):
        self.assertIsNone(adapter.NoRedirect().redirect_request(None, None, 302, "", {}, "https://other.invalid"))


if __name__ == "__main__":
    unittest.main()
