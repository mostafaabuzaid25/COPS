#!/usr/bin/env python3
"""Bundled-lldpd ensure tests — lanes: system wins, vendored stage/spawn,
dead-daemon respawn, unavailable.  Nothing real is spawned or staged:
every filesystem/process seam is a module function under mock.patch.

Run: python3 tests/test_agent_lldpd_ensure.py
"""

import os
import sys
import tempfile
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import lldpd_ensure as le  # noqa: E402


class EnsureTests(unittest.TestCase):

    def setUp(self):
        self._saved_path = os.environ.get("PATH", "")
        self.state = tempfile.mkdtemp(prefix="cops-lldp-state-")
        self.stage = le._stage_dir(self.state)

    def tearDown(self):
        os.environ["PATH"] = self._saved_path

    def test_system_daemon_wins(self):
        """An answering operator-owned client → 'system', nothing staged."""
        with mock.patch.object(le, "_client",
                               return_value="/usr/sbin/lldpcli"), \
             mock.patch.object(le, "_query_ok", return_value=True) as q, \
             mock.patch.object(le, "_stage") as st, \
             mock.patch.object(le, "_spawn") as sp:
            self.assertEqual(le.ensure(self.state), "system")
            q.assert_called_once()
            st.assert_not_called()
            sp.assert_not_called()

    def test_vendored_running_detected(self):
        """Staged client answering → 'running' (ours, not 'system')."""
        staged_cli = os.path.join(self.stage, "lldpcli")
        with mock.patch.object(le, "_client", return_value=staged_cli), \
             mock.patch.object(le, "_query_ok", return_value=True), \
             mock.patch.object(le, "_spawn") as sp:
            self.assertEqual(le.ensure(self.state), "running")
            sp.assert_not_called()

    def test_stage_and_spawn_when_nothing_present(self):
        """No client, no daemon → stage binaries, prepend PATH, spawn."""
        spawned = []
        with mock.patch.object(le, "_client", return_value=""), \
             mock.patch.object(le, "_query_ok", return_value=False), \
             mock.patch.object(le, "_lldpd_alive", side_effect=[False, True]), \
             mock.patch.object(le, "_spawn",
                               side_effect=lambda s, sd=None:
                                   spawned.append(s)) as sp:
            with mock.patch.object(le, "_VENDOR", tempfile.mkdtemp()):
                # fake vendor payload
                for b in le._BINARIES:
                    with open(os.path.join(le._VENDOR, b), "w") as f:
                        f.write("bin\n")
                self.assertEqual(le.ensure(self.state), "spawned")
        self.assertEqual(spawned, [self.stage])
        # staged binaries exist, executable, and the stage dir leads PATH
        for b in le._BINARIES:
            p = os.path.join(self.stage, b)
            self.assertTrue(os.path.isfile(p))
            self.assertTrue(os.stat(p).st_mode & 0o111)
        self.assertEqual(os.environ["PATH"].split(":")[0], self.stage)

    def test_dead_vendored_daemon_respawns(self):
        """Staged client exists, daemon dead, query fails → respawn."""
        with mock.patch.object(le, "_client", return_value=""), \
             mock.patch.object(le, "_query_ok", return_value=False), \
             mock.patch.object(le, "_lldpd_alive", side_effect=[False, True]), \
             mock.patch.object(le, "_spawn") as sp:
            with mock.patch.object(le, "_VENDOR", tempfile.mkdtemp()):
                for b in le._BINARIES:
                    with open(os.path.join(le._VENDOR, b), "w") as f:
                        f.write("bin\n")
                self.assertEqual(le.ensure(self.state), "spawned")
                sp.assert_called_once_with(self.stage, self.state)

    def test_unavailable_without_client_or_vendor(self):
        """No client anywhere + no vendored payload → 'unavailable'."""
        with mock.patch.object(le, "_client", return_value=""), \
             mock.patch.object(le, "_query_ok", return_value=False), \
             mock.patch.object(le, "_lldpd_alive", return_value=False), \
             mock.patch.object(le, "_vendor_dir", return_value=""), \
             mock.patch.object(le, "_spawn") as sp:
            self.assertEqual(le.ensure(self.state), "unavailable")
            sp.assert_not_called()

    def test_surviving_daemon_still_primes_path(self):
        """Daemon outlives the agent process (detached): the alive
        early-return must still leave the staged dir on PATH or the
        probe's `command -v lldpcli` resolves nothing — the exact
        blind-probe state observed on 1.3.8 nodes post-restart."""
        self.assertNotIn(self.stage, os.environ["PATH"].split(":"))
        with mock.patch.object(le, "_client", return_value=""), \
             mock.patch.object(le, "_query_ok", return_value=False), \
             mock.patch.object(le, "_lldpd_alive", return_value=True), \
             mock.patch.object(le, "_spawn") as sp:
            # staged lldpd file present -> lane 'running'
            os.makedirs(self.stage, exist_ok=True)
            open(os.path.join(self.stage, "lldpd"), "w").close()
            self.assertEqual(le.ensure(self.state), "running")
            sp.assert_not_called()
        self.assertEqual(os.environ["PATH"].split(":")[0], self.stage)

    def test_never_raises(self):
        """ensure() degrades to 'unavailable' on any internal failure."""
        with mock.patch.object(le, "_client",
                               side_effect=RuntimeError("boom")):
            self.assertEqual(le.ensure(self.state), "unavailable")


if __name__ == "__main__":
    unittest.main(verbosity=2)
