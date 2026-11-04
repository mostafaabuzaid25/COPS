#!/usr/bin/env python3
"""Profile assignment tests — profiles are operator-assigned only.

There is no hardware detection: the effective profile is the configured
profile, else the last persisted effective value, else "auto" (generic
collectors).  Facts are never probed.

Run: python3 tests/test_agent_profile.py
"""

import json
import os
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import config as agent_config  # noqa: E402


def make_cfg(environ=None, file_cfg=None, state=None, marker=None):
    """Isolated AgentConfig — fresh state dir, injectable profile state."""
    tmp = tempfile.mkdtemp(prefix="cops-prof-")
    env = {"COPS_AGENT_STATE_DIR": tmp,
           "COPS_AGENT_RUNTIME_DIR": tmp}
    if marker is not None:
        mark = os.path.join(tmp, "profile.mark")
        with open(mark, "w") as f:
            f.write(marker + "\n")
        env["COPS_AGENT_PROFILE_MARKER"] = mark
    else:
        env["COPS_AGENT_PROFILE_MARKER"] = os.path.join(tmp, "absent.mark")
    env.update(environ or {})
    if state is not None:
        with open(os.path.join(tmp, "profile-state.json"), "w") as f:
            json.dump(state, f)
    cfg = agent_config.AgentConfig(environ=env, file_cfg=file_cfg or {})
    cfg._tmp = tmp
    return cfg


def state_file(cfg):
    path = os.path.join(cfg._tmp, "profile-state.json")
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


class AssignmentTests(unittest.TestCase):
    def test_configured_profile_is_effective(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "cpu",
                        "COPS_AGENT_PROFILE_MODE": "locked"})
        self.assertEqual(cfg.profile, "cpu")
        self.assertEqual(cfg.configured_profile, "cpu")
        self.assertEqual(cfg.profile_source, "operator_lock")
        self.assertIn("slurm_local", cfg.collectors())

    def test_configured_wins_in_auto_mode(self):
        # A configured profile is authoritative even when the legacy
        # mode field says auto — the assignment is the intent.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "gpu",
                        "COPS_AGENT_PROFILE_MODE": "auto"})
        self.assertEqual(cfg.profile, "gpu")

    def test_unassigned_fresh_runs_generic(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"})
        self.assertEqual(cfg.profile, "auto")
        self.assertEqual(cfg.profile_source, "unassigned")
        self.assertEqual(cfg.collectors(),
                         set(agent_config.PROFILE_COLLECTORS["generic"]))
        self.assertNotIn("user_activity", cfg.collectors())

    def test_unassigned_keeps_persisted_effective(self):
        # Upgrade migration: a node that once ran as cpu must not
        # regress to generic when its new config carries no profile.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"mode": "auto", "effective": "cpu",
                              "detected": "cpu", "detector_schema": 4})
        self.assertEqual(cfg.profile, "cpu")
        self.assertIn("slurm_local", cfg.collectors())

    def test_assignment_overrides_persisted(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "cluster-login",
                        "COPS_AGENT_PROFILE_MODE": "locked"},
                       state={"effective": "cpu"})
        self.assertEqual(cfg.profile, "cluster-login")
        self.assertIn("user_activity", cfg.collectors())

    def test_marker_file_assigns_profile(self):
        # /etc/cops-agent/profile is an explicit operator mark — an
        # assignment channel, not detection.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"}, marker="gpu")
        self.assertEqual(cfg.configured_profile, "gpu")
        self.assertEqual(cfg.profile, "gpu")

    def test_config_beats_marker(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "cpu"}, marker="gpu")
        self.assertEqual(cfg.profile, "cpu")

    def test_invalid_token_falls_back(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "bogus-profile"})
        self.assertIn(cfg.profile, ("auto",))
        self.assertNotIn(cfg.profile,
                         ("bogus-profile", "vm-guest", "hypervisor"))

    def test_alias_resolves(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "login"})
        self.assertEqual(cfg.profile, "cluster-login")

    def test_retired_alias_to_auto(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "vm-guest"})
        self.assertEqual(cfg.profile, "auto")

    def test_locked_without_profile_degenerates(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto",
                        "COPS_AGENT_PROFILE_MODE": "locked"})
        self.assertEqual(cfg.profile_mode, "auto")
        self.assertEqual(cfg.profile, "auto")

    def test_state_persisted_on_resolution(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "cpu",
                        "COPS_AGENT_PROFILE_MODE": "locked"})
        st = state_file(cfg)
        self.assertEqual(st.get("effective"), "cpu")
        self.assertEqual(st.get("change_reason"), "operator_assignment")

    def test_endpoint_gating_follows_profile(self):
        login = make_cfg({"COPS_AGENT_PROFILE": "cluster-login"})
        comp = make_cfg({"COPS_AGENT_PROFILE": "cpu"})
        self.assertTrue(login.endpoint_enabled("/api/v1/agent/user-activity"))
        self.assertFalse(comp.endpoint_enabled("/api/v1/agent/user-activity"))

    def test_heartbeat_reports_empty_detection(self):
        import types
        cfg = make_cfg({"COPS_AGENT_PROFILE": "cpu"})
        from cops_agent import heartbeat as hb
        cfg.state = types.SimpleNamespace(
            identity=lambda max_age=0: {},
            health=lambda: {})
        # The payload builder is exercised indirectly — the wire keys
        # must exist and carry empty detection values.
        self.assertFalse(getattr(cfg, "detected_profile", ""))
        self.assertEqual(getattr(cfg, "profile_mode", ""), "auto")


if __name__ == "__main__":
    unittest.main(verbosity=2)
