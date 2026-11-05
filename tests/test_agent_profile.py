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
             detected=None, detect_error=None, confidence="low"):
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
                          "confidence": confidence,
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
                       detected="storage", confidence="high")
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

    def test_low_confidence_never_demotes_persisted(self):
        # GPU probe outage on a known-gpu node: detector returns cpu at
        # low confidence — persisted role holds, detected still recorded.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "gpu"},
                       detected="cpu", confidence="low")
        self.assertEqual(cfg.profile, "gpu")
        self.assertEqual(cfg.detected_profile, "cpu")

    def test_medium_confidence_overrides_persisted(self):
        # Real hardware change: gpu removed, slurmd now the only signal
        # — medium confidence legitimately reclassifies.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "gpu"},
                       detected="cpu", confidence="medium")
        self.assertEqual(cfg.profile, "cpu")

    def test_low_confidence_applies_on_fresh_node(self):
        # No persisted role yet — a low-confidence detection still
        # beats the unassigned generic floor.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       detected="cpu", confidence="low")
        self.assertEqual(cfg.profile, "cpu")


class RefreshProfileTests(unittest.TestCase):
    """Periodic re-detection (heartbeat cadence) — facts injected over a
    full EMPTY collector set so no live probes can run."""

    _EMPTY = {"virt": {}, "hypervisor": {}, "block": {},
              "gpu": {"count": 0}, "slurm": {}, "xcat": {},
              "disk_bays": {}}
    FACTS_CPU = dict(_EMPTY, slurm={"slurmd_present": True})
    FACTS_GPU = dict(_EMPTY, gpu={"count": 1, "evidence_sources": ["pci"]})

    def test_high_confidence_change_applies_immediately(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "cpu"})
        self.assertTrue(cfg.refresh_profile(facts=self.FACTS_GPU))
        self.assertEqual(cfg.profile, "gpu")
        self.assertEqual(cfg.profile_previous, "cpu")

    def test_medium_confidence_needs_hysteresis(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "storage"})
        # cpu via slurmd = medium — 3 consecutive matching detections.
        self.assertFalse(cfg.refresh_profile(facts=self.FACTS_CPU))
        self.assertEqual(cfg.profile, "storage")
        self.assertFalse(cfg.refresh_profile(facts=self.FACTS_CPU))
        self.assertTrue(cfg.refresh_profile(facts=self.FACTS_CPU))
        self.assertEqual(cfg.profile, "cpu")

    def test_hysteresis_resets_on_changing_detection(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "storage"})
        cfg.refresh_profile(facts=self.FACTS_CPU)
        cfg.refresh_profile(facts=self.FACTS_CPU)
        # Candidate flips to storage — cpu count restarts.
        cfg.refresh_profile(facts=dict(self._EMPTY, disk_bays={
            "total_bays": 10, "occupied_bays": 9,
            "occupancy_pct": 90.0}))
        # ...which equals current, so no pending candidate remains.
        self.assertFalse(cfg.refresh_profile(facts=self.FACTS_CPU))
        self.assertFalse(cfg.refresh_profile(facts=self.FACTS_CPU))
        self.assertTrue(cfg.refresh_profile(facts=self.FACTS_CPU))
        self.assertEqual(cfg.profile, "cpu")

    def test_low_confidence_never_demotes_midrun(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"},
                       state={"effective": "gpu"})
        # gpu probe failed -> cpu at low confidence; stays gpu forever.
        facts = dict(self._EMPTY,
                    gpu={"count": 0, "probe_failed": True},
                    slurm={"slurmd_present": True})
        for _ in range(5):
            self.assertFalse(cfg.refresh_profile(facts=facts))
        self.assertEqual(cfg.profile, "gpu")
        self.assertEqual(cfg.detected_profile, "cpu")

    def test_locked_profile_never_flips(self):
        cfg = make_cfg({"COPS_AGENT_PROFILE": "storage",
                        "COPS_AGENT_PROFILE_MODE": "locked"})
        self.assertFalse(cfg.refresh_profile(facts=self.FACTS_GPU))
        self.assertEqual(cfg.profile, "storage")
        # Detection still ran and reported.
        self.assertEqual(cfg.detected_profile, "gpu")

    def test_hardware_added_midrun_detected(self):
        # The headline case: node started unclassified; a GPU lands —
        # next beat reclassifies and the caller reconfigures collectors.
        cfg = make_cfg({"COPS_AGENT_PROFILE": "auto"})
        self.assertEqual(cfg.profile, "auto")
        self.assertTrue(cfg.refresh_profile(facts=self.FACTS_GPU))
        self.assertEqual(cfg.profile, "gpu")


if __name__ == "__main__":
    unittest.main(verbosity=2)
