#!/usr/bin/env python3
"""Profile resolution tests — configured wins, then detection, then
persisted, then "auto" (generic collectors).

The hardware detector is stubbed in every fixture — real probes are
host-dependent and must never decide a test's result.

Run: python3 tests/test_agent_profile.py
"""

import json
import os
import sys
import tempfile
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import config as agent_config  # noqa: E402


def make_cfg(environ=None, file_cfg=None, state=None, marker=None,
             detected=None, detect_error=None):
    """Isolated AgentConfig — fresh state dir, injectable profile state.

    The hardware detector is always stubbed: real probes are slow and
    host-dependent, and a test must not flip result based on what
    machine it runs on.  ``detected`` supplies the report's
    detected_profile; ``detect_error`` simulates a missing/broken
    detector module.
    """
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
    if detect_error is not None:
        det_patch = mock.patch(
            "cops_agent.profile_detect.profile_report",
            side_effect=detect_error)
    else:
        det_patch = mock.patch(
            "cops_agent.profile_detect.profile_report",
            return_value={"detected_profile": detected or "auto",
                          "confidence": "low",
                          "detector_schema": 1,
                          "evidence": {}, "gpu": {}})
    with det_patch:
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

    def test_configured_profile_reports_locked(self):
        # A configured profile is a lock even when the mode field
        # says auto — the wire must not report "auto" while the
        # assignment wins.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "cpu"})
        self.assertFalse(getattr(cfg, "detected_profile", ""))
        self.assertEqual(getattr(cfg, "profile_mode", ""), "locked")


class DetectionTests(unittest.TestCase):
    def test_detected_profile_wins_in_auto_mode(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"}, detected="gpu")
        self.assertEqual(cfg.profile, "gpu")
        self.assertEqual(cfg.detected_profile, "gpu")
        self.assertEqual(cfg.profile_source, "auto_detection")
        self.assertEqual(state_file(cfg).get("detected"), "gpu")

    def test_detected_wins_over_persisted(self):
        # Hardware changed since the persisted resolution — live
        # detection is authoritative over the stale record.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "cpu", "detected": "cpu"},
                       detected="storage")
        self.assertEqual(cfg.profile, "storage")
        self.assertEqual(cfg.detected_profile, "storage")

    def test_inconclusive_detection_keeps_persisted(self):
        # All probes returned "auto" — the persisted effective value
        # protects a previously-classified node from a transient
        # detection miss.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "cpu"}, detected="auto")
        self.assertEqual(cfg.profile, "cpu")

    def test_detector_failure_keeps_persisted(self):
        # A missing/broken detector module degrades to the persisted
        # effective profile — never crashes the config load.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "gpu"},
                       detect_error=RuntimeError("module missing"))
        self.assertEqual(cfg.profile, "gpu")

    def test_configured_profile_skips_detection(self):
        # Operator intent short-circuits — the detector must not run.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "cpu"}, detected="gpu")
        self.assertEqual(cfg.profile, "cpu")
        self.assertEqual(cfg.profile_source, "operator_lock")


if __name__ == "__main__":
    unittest.main(verbosity=2)
