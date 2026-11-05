import fcntl
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("orchestrator", Path(__file__).resolve().parents[1] / "firstboot/orchestrator.py")
module = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(module)


class FirstbootTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.calls = []
        self.callbacks = {step: lambda key: self.calls.append(key) or True for step in module.STEPS}

    def controller(self, **kwargs):
        return module.Controller(self.temp.name, self.callbacks, **kwargs)

    def test_reload_does_not_reprovision(self):
        self.assertEqual(self.controller().run()["state"], "READY")
        self.assertEqual(len(self.calls), len(module.STEPS))
        self.controller().run()
        self.assertEqual(len(self.calls), len(module.STEPS))
        self.assertEqual(os.stat(Path(self.temp.name) / "state.json").st_mode & 0o777, 0o600)

    def test_setup_is_explicit_and_resumes_without_repeating_prior_steps(self):
        self.callbacks["READY"] = lambda key: False
        first = self.controller().run()
        self.assertEqual(first["state"], "SETUP_REQUIRED")
        self.assertNotIn("READY", first["completed"])
        count = len(self.calls)
        for _ in range(7):
            waiting = self.controller().run()
            self.assertEqual(waiting["state"], "SETUP_REQUIRED")
            self.assertEqual(waiting["attempts"]["READY"], 0)
        self.callbacks["READY"] = lambda key: True
        self.assertEqual(self.controller().run()["state"], "READY")
        self.assertEqual(len(self.calls), count)

    def test_failure_never_replays_without_reconciliation(self):
        def fail(key):
            self.calls.append(key)
            raise RuntimeError("secret must not enter journal")
        self.callbacks["DATABASE_READY"] = fail
        with self.assertRaises(module.RecoveryRequired):
            self.controller().run()
        count = len(self.calls)
        with self.assertRaises(module.RecoveryRequired):
            self.controller().run()
        self.assertEqual(len(self.calls), count)
        journal = (Path(self.temp.name) / "state.json").read_text()
        self.assertNotIn("secret", journal)
        reconciled = []
        result = self.controller().run(reconcile=lambda step, key: reconciled.append((step, key)) or True)
        self.assertEqual(result["state"], "READY")
        self.assertEqual(reconciled[0][0], "DATABASE_READY")
        self.assertEqual(sum(key.endswith(":DATABASE_READY") for key in self.calls), 1)

    def test_retry_budget_survives_reload(self):
        self.callbacks["HOST_READY"] = lambda key: False
        self.controller(max_attempts=2).run()
        self.controller(max_attempts=2).run()
        with self.assertRaises(module.RecoveryRequired):
            self.controller(max_attempts=2).run()

    def test_abrupt_process_exit_requires_reconciliation(self):
        script = """
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('controller', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
callbacks = {step: lambda key: True for step in module.STEPS}
callbacks['STORAGE_READY'] = lambda key: os._exit(19)
module.Controller(sys.argv[2], callbacks).run()
"""
        result = subprocess.run([sys.executable, "-c", script, SPEC.origin, self.temp.name], timeout=10)
        self.assertEqual(result.returncode, 19)
        journal = json.loads((Path(self.temp.name) / "state.json").read_text())
        self.assertEqual(journal["inflight"], "STORAGE_READY")
        self.assertEqual(journal["completed"], ["HOST_READY", "NETWORK_READY"])
        with self.assertRaises(module.RecoveryRequired):
            self.controller().run()
        self.assertEqual(self.calls, [])
        self.assertEqual(self.controller().run(reconcile=lambda step, key: True)["state"], "READY")

    def test_corruption_does_not_reset_installation(self):
        path = Path(self.temp.name) / "state.json"
        path.write_text("{broken")
        path.chmod(0o600)
        with self.assertRaises(module.RecoveryRequired):
            self.controller().run()
        self.assertEqual(path.read_text(), "{broken")
        self.assertEqual(self.calls, [])

    def test_inconsistent_state_and_invalid_installation_are_rejected(self):
        self.controller().run()
        path = Path(self.temp.name) / "state.json"
        valid = json.loads(path.read_text())
        invalid = dict(valid, completed=[], attempts={}, state="READY")
        path.write_text(json.dumps(invalid))
        with self.assertRaises(module.RecoveryRequired):
            self.controller().run()
        for identity in ("g" * 32, "A" * 32, "a" * 31, "../" + "a" * 29):
            path.write_text(json.dumps(dict(valid, installation=identity)))
            with self.assertRaises(module.RecoveryRequired):
                self.controller().run()

    def test_lock_excludes_second_controller(self):
        lock = os.open(Path(self.temp.name) / "controller.lock", os.O_CREAT | os.O_RDWR, 0o600)
        self.addCleanup(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with self.assertRaises(BlockingIOError):
            self.controller().run()
        self.assertEqual(self.calls, [])

    def test_requires_complete_callbacks_and_private_directory(self):
        with self.assertRaises(ValueError):
            module.Controller(self.temp.name, {})
        os.chmod(self.temp.name, 0o755)
        with self.assertRaises(ValueError):
            self.controller()


if __name__ == "__main__":
    unittest.main()
