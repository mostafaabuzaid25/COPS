#!/usr/bin/env python3
"""Agent in-band BMC account provisioning tests — mocked ipmi-config.

Run: python3 tests/test_agent_bmc_provision.py
Covers the contract the OOB credential lane depends on: the generated
password never reaches argv (0600 commit file), provisioning is
flock-serialized, only empty/`cops` slots are reused, the 16-char
password dodges firmware truncation caps, and the state file's
send-until-acked `reported` flag drives heartbeat re-transmission.
"""

import json
import os
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import bmc_provision  # noqa: E402


class _Cfg(object):
    def __init__(self, state_dir):
        self.state_dir = state_dir


def _checkout(username="", enable="No", password=None, priv=None):
    lines = ["Section User2"]
    lines.append("\tUsername\t\t%s" % username)
    lines.append("\tEnable_User\t\t%s" % enable)
    if password is not None:
        lines.append("\tPassword\t\t%s" % password)
    if priv is not None:
        lines.append("\tLan_Privilege_Limit\t%s" % priv)
    lines.append("EndSection")
    return "\n".join(lines)


class BmcProvisionTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-bmcprov-")
        self.cfg = _Cfg(self.dir)
        self.state = os.path.join(self.dir, bmc_provision.STATE_FILE)
        self.calls = []
        # Default world: in-band device present, ipmi-config installed.
        self.p_glob = patch.object(bmc_provision.glob, "glob",
                                 return_value=["/dev/ipmi0"])
        self.p_have = patch.object(bmc_provision, "have",
                                 return_value=True)
        self.p_run = patch.object(bmc_provision, "run",
                                side_effect=self._fake_run)
        # The KCS lane is a real-device boundary: default both entry
        # points to inert stubs so no unpatched provision() ever opens
        # /dev/ipmi0 from a test.  KCS-lane tests re-patch explicitly.
        self.p_kcsu = patch.object(bmc_provision, "_kcs_users",
                                 return_value=(None, "kcs unpatched"))
        self.p_kcsc = patch.object(bmc_provision, "_commit_kcs",
                                 return_value=(False, "kcs unpatched"))
        self.p_glob.start(); self.p_have.start(); self.p_run.start()
        self.p_kcsu.start(); self.p_kcsc.start()
        self.addCleanup(patch.stopall)

    # Scriptable ipmi-config double: --checkout emits `self.checkout`
    # (dict slot->text or single text), --commit records the filename.
    def _fake_run(self, argv, timeout=0, **_kw):
        self.calls.append(list(argv))
        if "--checkout" in argv:
            slot = [a.split("=", 1)[1] for a in argv
                    if a.startswith("--section=")][0]
            out = self.checkout.get(slot, _checkout())
            return 0, out, ""
        if "--commit" in argv:
            fname = [a.split("=", 1)[1] for a in argv
                     if a.startswith("--filename=")][0]
            with open(fname, "r", encoding="utf-8") as fh:
                self.commit_body = fh.read()
            return 0, "", ""
        return 0, "", ""

    def _good_world(self):
        # Every slot checkout reports an empty disabled user; post-commit
        # re-checkout reports the committed cops account.
        self.checkout = {}

    def _failure_record(self):
        with open(self.state, "r", encoding="utf-8") as fh:
            rec = json.load(fh)
        # Failure records are credential-less — no secret material may
        # ever ride a negative report.
        self.assertNotIn("password", rec)
        self.assertNotIn("username", rec)
        self.assertFalse(rec["provisioned"])
        self.assertTrue(rec["attempted_at"])
        return rec

    def test_no_inband_device_records_reason(self):
        bmc_provision.glob.glob.return_value = []
        self.assertIsNone(bmc_provision.provision(self.cfg))
        self.assertEqual(self._failure_record()["reason"],
                         "no_inband_device")

    def test_no_ipmi_config_records_reason(self):
        # Tools absent → the raw KCS device lane takes over; a host
        # whose /dev/ipmi* cannot be enumerated reports enumerate_failed
        # (ipmi_config_missing is retired — tools-absent is no longer
        # terminal when the kernel device is present).
        bmc_provision.have.return_value = False
        with patch.object(bmc_provision, "_kcs_users",
                          return_value=(None, "kcs open /dev/ipmi0: x")):
            self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "enumerate_failed")
        self.assertIn("kcs", rec["detail"])

    def test_full_slots_records_reason(self):
        self.checkout = {"User%d" % s: _checkout("operator%d" % s, "Yes")
                         for s in bmc_provision.USER_SLOTS}
        self.assertIsNone(bmc_provision.provision(self.cfg))
        self.assertEqual(self._failure_record()["reason"], "no_user_slot")

    def _provision_success(self):
        # Commit-aware double: the post-commit re-checkout echoes the
        # committed cops account (mirrors test_password_never_on_argv).
        self.checkout = {}
        def run_with_echo(argv, timeout=0, **kw):
            if "--commit" in argv:
                rc, out, err = self._fake_run(argv, timeout, **kw)
                pw = self._extracted_pw()
                self.checkout = {"User2": _checkout("cops", "Yes", pw)}
                return rc, out, err
            return self._fake_run(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_with_echo
        return bmc_provision.provision(self.cfg)

    def test_failure_record_keeps_restart_retry_alive(self):
        # has_account gates the service-start retry — a failure record
        # must NOT count as an account or transient causes never heal.
        bmc_provision.glob.glob.return_value = []
        bmc_provision.provision(self.cfg)
        self.assertFalse(bmc_provision.has_account(self.cfg))
        self.assertIsNone(bmc_provision.pending_account(self.cfg))
        # Retry with the device now present overwrites the failure.
        bmc_provision.glob.glob.return_value = ["/dev/ipmi0"]
        rec = self._provision_success()
        self.assertIsNotNone(rec)
        self.assertTrue(bmc_provision.has_account(self.cfg))

    def test_provision_status_shapes(self):
        # Never attempted -> None (panel counts silence as pending).
        self.assertIsNone(bmc_provision.provision_status(self.cfg))
        # Failed -> reason-coded negative, secret-free.
        bmc_provision.glob.glob.return_value = []
        bmc_provision.provision(self.cfg)
        st = bmc_provision.provision_status(self.cfg)
        self.assertEqual(st["state"], "failed")
        self.assertEqual(st["reason"], "no_inband_device")
        self.assertNotIn("password", json.dumps(st))
        # Provisioned -> success shape, still secret-free.
        bmc_provision.glob.glob.return_value = ["/dev/ipmi0"]
        self.assertIsNotNone(self._provision_success())
        st = bmc_provision.provision_status(self.cfg)
        self.assertEqual(st["state"], "provisioned")
        self.assertEqual(st["slot"], 2)
        self.assertNotIn("password", json.dumps(st))

    def test_sync_reported_ignores_failure_records(self):
        bmc_provision.glob.glob.return_value = []
        bmc_provision.provision(self.cfg)
        before = open(self.state).read()
        bmc_provision.sync_reported(self.cfg, True)
        self.assertEqual(open(self.state).read(), before)

    def test_readonly_run_staging_falls_back(self):
        # Production-verified (compt360): /run present but read-only —
        # EROFS must not kill provisioning; the commit file falls back
        # to the system temp.
        real_mkstemp = tempfile.mkstemp

        def ro_run(prefix=None, dir=None, **kw):
            if dir == "/run":
                raise OSError(30, "Read-only file system")
            return real_mkstemp(prefix=prefix, dir=dir)

        with patch("cops_agent.bmc_provision.tempfile.mkstemp", ro_run):
            rec = self._provision_success()
        self.assertIsNotNone(rec, "EROFS on /run must not fail provisioning")
        self.assertEqual(rec["username"], "cops")

    def test_commit_failure_detail_names_stderr(self):
        # Production-driven: compt360 failed commit_failed with no way
        # to tell firmware refusal from an unsupported key.  The stderr
        # tail + rc now rides the record.
        self._good_world()

        def failing(argv, timeout=0, **kw):
            if "--commit" in argv:
                return 2, "", "ipmi-config: unable to write user config"
            return self._fake_run(argv, timeout, **kw)
        bmc_provision.run.side_effect = failing
        self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "commit_failed")
        self.assertIn("rc=2", rec["detail"])
        self.assertIn("unable to write", rec["detail"])

    def test_commit_detail_never_carries_password(self):
        # Defensive scrub: even if stderr echoed the commit content the
        # password is masked before it can ride a heartbeat.
        self._good_world()
        seen = {}

        def leaking(argv, timeout=0, **kw):
            if "--commit" in argv:
                fname = [a for a in argv
                         if a.startswith("--filename=")][0]
                with open(fname[len("--filename="):], "r",
                          encoding="utf-8") as fh:
                    body = fh.read()
                pw = [ln.split()[-1] for ln in body.splitlines()
                      if "Password" in ln][0]
                seen["pw"] = pw
                return 2, "", "boom %s boom" % pw
            return self._fake_run(argv, timeout, **kw)
        bmc_provision.run.side_effect = leaking
        self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertIn("***", rec["detail"])
        self.assertNotIn(seen["pw"], rec["detail"])

    def test_weird_failures_record_provision_error(self):
        bmc_provision.run.side_effect = RuntimeError("boom")
        self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "provision_error")
        # The exception signature rides along — sanitized, capped,
        # secret-free — so the panel can tell a missing binary from a
        # broken library from a driver ioctl error.
        self.assertIn("RuntimeError", rec["detail"])
        self.assertIn("boom", rec["detail"])
        self.assertLessEqual(len(rec["detail"]), 120)
        st = bmc_provision.provision_status(self.cfg)
        self.assertEqual(st["detail"], rec["detail"])
        # Non-printable bytes never reach the record.
        bmc_provision.run.side_effect = RuntimeError("bad\x00\xff\x07bytes")
        bmc_provision.provision(self.cfg)
        st = bmc_provision.provision_status(self.cfg)
        self.assertNotIn("\x00", st["detail"])
        self.assertNotIn("\xff", st["detail"])

    def test_provisions_first_empty_slot_and_stores_record(self):
        self.checkout = {"User%d" % s: _checkout("named%d" % s)
                         for s in (2, 3)}
        # Post-commit checkout must echo Username + Enable_User.
        real_run = self._fake_run
        def run_with_echo(argv, timeout=0, **kw):
            if "--commit" in argv:
                rc, out, err = real_run(argv, timeout, **kw)
                self.checkout = {"User%d" % s: _checkout(
                    "cops", "Yes",
                    password=self._extracted_pw())
                    for s in bmc_provision.USER_SLOTS}
                return rc, out, err
            return real_run(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_with_echo
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["username"], "cops")
        self.assertEqual(rec["slot"], 4)  # 2,3 are named -> skipped
        self.assertEqual(len(rec["password"]), 16)
        self.assertFalse(rec["reported"])
        # State file landed 0600 with the same record.
        self.assertEqual(stat.S_IMODE(os.stat(self.state).st_mode), 0o600)
        with open(self.state, encoding="utf-8") as fh:
            stored = json.load(fh)
        self.assertEqual(stored["password"], rec["password"])

    def _extracted_pw(self):
        for line in getattr(self, "commit_body", "").splitlines():
            if line.strip().startswith("Password"):
                return line.split()[-1]
        return ""

    def test_password_never_on_argv(self):
        self.checkout = {}
        def run_with_echo(argv, timeout=0, **kw):
            if "--commit" in argv:
                rc, out, err = self._fake_run(argv, timeout, **kw)
                pw = self._extracted_pw()
                self.checkout = {"User2": _checkout("cops", "Yes", pw)}
                return rc, out, err
            return self._fake_run(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_with_echo
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        for argv in self.calls:
            self.assertNotIn(rec["password"], argv,
                             "password must not appear on argv")
            joined = " ".join(argv)
            self.assertNotIn(rec["password"], joined)
        # And it must have gone through the commit FILE.
        self.assertIn(rec["password"], self.commit_body)

    def test_reuses_existing_cops_slot(self):
        self.checkout = {"User2": _checkout("root", "Yes"),
                         "User5": _checkout("cops", "Yes")}
        def run_with_echo(argv, timeout=0, **kw):
            if "--commit" in argv:
                rc, out, err = self._fake_run(argv, timeout, **kw)
                self.checkout = {"User2": _checkout("root", "Yes"),
                                 "User5": _checkout("cops", "Yes",
                                                    self._extracted_pw())}
                return rc, out, err
            return self._fake_run(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_with_echo
        rec = bmc_provision.provision(self.cfg)
        self.assertEqual(rec["slot"], 5)

    def test_failed_verification_records_commit_failed(self):
        # Commit succeeds but the checkout still shows the old state.
        self.checkout = {}
        self.assertIsNone(bmc_provision.provision(self.cfg))
        self.assertEqual(self._failure_record()["reason"], "commit_failed")

    def test_masked_password_echo_is_not_a_failure(self):
        # Firmware that blanks/masks Password in checkout must still
        # verify — only a different PLAINTEXT echo means failure.
        for masked in ("", "*****", "********"):
            self.checkout = {}
            real = self._fake_run
            def run_masked(argv, timeout=0, _m=masked, **kw):
                if "--commit" in argv:
                    rc, out, err = real(argv, timeout, **kw)
                    self.checkout = {"User2": _checkout(
                        "cops", "Yes", _m if _m else None)}
                    return rc, out, err
                return real(argv, timeout, **kw)
            bmc_provision.run.side_effect = run_masked
            rec = bmc_provision.provision(self.cfg)
            self.assertIsNotNone(rec, "masked echo %r rejected" % masked)
            os.unlink(self.state)

    def test_plaintext_password_mismatch_is_a_failure(self):
        self.checkout = {}
        real = self._fake_run
        def run_bad(argv, timeout=0, **kw):
            if "--commit" in argv:
                rc, out, err = real(argv, timeout, **kw)
                self.checkout = {"User2": _checkout(
                    "cops", "Yes", "DIFFERENT-pw")}
                return rc, out, err
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_bad
        self.assertIsNone(bmc_provision.provision(self.cfg))

    def test_pending_and_reported_flag_roundtrip(self):
        with open(self.state, "w", encoding="utf-8") as fh:
            json.dump({"username": "cops", "password": "abc123",
                       "account_id": "id-abc", "reported": False}, fh)
        self.assertIsNotNone(bmc_provision.pending_account(self.cfg))
        # Credential-bound ack: matching account_id marks reported.
        bmc_provision.sync_reported(self.cfg, "id-abc")
        self.assertIsNone(bmc_provision.pending_account(self.cfg))
        # A stale/different id must NOT mark this credential reported:
        # the rotation-race can never forge a receipt.
        with open(self.state, "w", encoding="utf-8") as fh:
            json.dump({"username": "cops", "password": "NEWpw",
                       "account_id": "id-new", "reported": False}, fh)
        bmc_provision.sync_reported(self.cfg, "id-abc")
        self.assertIsNotNone(bmc_provision.pending_account(self.cfg))
        # Wiped-store signal ("") re-arms; legacy True still acks.
        bmc_provision.sync_reported(self.cfg, "")
        self.assertIsNotNone(bmc_provision.pending_account(self.cfg))
        bmc_provision.sync_reported(self.cfg, True)
        self.assertIsNone(bmc_provision.pending_account(self.cfg))
        self.assertEqual(stat.S_IMODE(os.stat(self.state).st_mode), 0o600)

    def test_has_account_gates_restart(self):
        # Service-start hook semantics: provision only when NO record
        # exists — an acked record must not rotate on restart.
        self.assertFalse(bmc_provision.has_account(self.cfg))
        with open(self.state, "w", encoding="utf-8") as fh:
            json.dump({"username": "cops", "password": "abc123",
                       "reported": True}, fh)
        self.assertTrue(bmc_provision.has_account(self.cfg))
        # corrupt file -> treated as no account -> provision retried
        with open(self.state, "w", encoding="utf-8") as fh:
            fh.write("{not json")
        self.assertFalse(bmc_provision.has_account(self.cfg))

    def test_nonzero_commit_rc_is_a_failure(self):
        self.checkout = {}
        real = self._fake_run
        def run_rc(argv, timeout=0, **kw):
            if "--commit" in argv:
                real(argv, timeout, **kw)
                return 1, "", "error: key not supported"
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_rc
        self.assertIsNone(bmc_provision.provision(self.cfg))

    def _idrac_world(self, enable_commit_rc=0, enable_commit_err=""):
        # Fleet-verified Dell iDRAC quirk (compt303, Dec 2026): the
        # bundled commit is rejected ONLY on Enable_User (rc=1
        # "Invalid/Unsupported Config") while every other key lands;
        # a standalone enable-only commit then succeeds.
        self.checkout = {}
        bodies = []
        real = self._fake_run
        def run_idrac(argv, timeout=0, **kw):
            if "--commit" in argv:
                real(argv, timeout, **kw)
                bodies.append(self.commit_body)
                if "Password" in self.commit_body:
                    # bundled commit: partial apply — user named but
                    # left disabled
                    self.checkout = {"User2": _checkout("cops", "No")}
                    return 1, "", ("ERROR: Failed to commit: "
                                   "User2:Enable_User: "
                                   "Invalid/Unsupported Config")
                self.checkout = {"User2": _checkout(
                    "cops", "Yes" if enable_commit_rc == 0 else "No")}
                return enable_commit_rc, "", enable_commit_err
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_idrac
        return bodies

    def test_bundled_enable_rejection_recovers_isolated(self):
        bodies = self._idrac_world()
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        commits = [c for c in self.calls if "--commit" in c]
        self.assertEqual(len(commits), 2)
        # The retry file carries ONLY the enable write — no password
        # re-commit, no batch keys.
        self.assertIn("Enable_User", bodies[1])
        self.assertNotIn("Password", bodies[1])
        self.assertNotIn("Username", bodies[1])

    def test_accepted_but_disabled_recovers_isolated(self):
        # rc=0 yet Enable_User stays No (compt254/266/273/276 class) —
        # the same isolated-enable fallback must fire.
        self.checkout = {}
        real = self._fake_run
        def run_lazy(argv, timeout=0, **kw):
            if "--commit" in argv:
                rc, out, err = real(argv, timeout, **kw)
                self.checkout = {"User2": _checkout(
                    "cops", "No" if "Password" in self.commit_body
                    else "Yes")}
                return rc, out, err
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_lazy
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        commits = [c for c in self.calls if "--commit" in c]
        self.assertEqual(len(commits), 2)

    def test_non_enable_rejection_skips_fallback(self):
        # A bundled rejection naming a DIFFERENT key is not the iDRAC
        # enable quirk — one commit, no fallback, original detail kept.
        self.checkout = {}
        real = self._fake_run
        def run_no(argv, timeout=0, **kw):
            if "--commit" in argv:
                real(argv, timeout, **kw)
                return 1, "", ("ERROR: Failed to commit: "
                               "User2:Username: Invalid/Unsupported Config")
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_no
        self.assertIsNone(bmc_provision.provision(self.cfg))
        commits = [c for c in self.calls if "--commit" in c]
        self.assertEqual(len(commits), 1)
        self.assertIn("rc=1", self._failure_record().get("detail", ""))

    def test_enable_fallback_failure_is_detailed(self):
        bodies = self._idrac_world(
            enable_commit_rc=1,
            enable_commit_err="ERROR: Failed to commit: User2:"
                              "Enable_User: Invalid/Unsupported Config")
        self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "commit_failed")
        self.assertIn("enable-phase rc=1", rec.get("detail", ""))
        commits = [c for c in self.calls if "--commit" in c]
        self.assertEqual(len(commits), 2)

    def test_non_admin_privilege_echo_is_a_failure(self):
        # A committed-but-Operator user would authenticate yet fail OOB
        # ops — the verify must catch it when the firmware echoes priv.
        self.checkout = {}
        real = self._fake_run
        def run_op(argv, timeout=0, **kw):
            if "--commit" in argv:
                rc, out, err = real(argv, timeout, **kw)
                self.checkout = {"User2": _checkout(
                    "cops", "Yes", priv="Operator")}
                return rc, out, err
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_op
        self.assertIsNone(bmc_provision.provision(self.cfg))

    def test_pending_none_without_state_file(self):
        self.assertIsNone(bmc_provision.pending_account(self.cfg))
        # corrupt state file -> None, never raises
        with open(self.state, "w", encoding="utf-8") as fh:
            fh.write("{not json")
        self.assertIsNone(bmc_provision.pending_account(self.cfg))

    def test_provision_never_raises_on_weird_failures(self):
        bmc_provision.run.side_effect = RuntimeError("boom")
        self.assertIsNone(bmc_provision.provision(self.cfg))

    # -- ipmitool fallback lane ------------------------------------------

    _IPMI_LIST_HEADER = ("ID  Name\t\tCallin  Link Auth\tIPMI Msg  "
                         "Channel Priv Limit\n")
    _IPMI_LIST_COPS = ("2    cops\t\tfalse   true    \ttrue       "
                       "ADMINISTRATOR\n")

    def _ipmitool_run(self, users_rows, calls, pw_seen, stateful=None):
        """run() double for the ipmitool lane: `user list` emits the
        given rows; `user set password` captures the argv password +
        byte-size selector;
        every other subcommand succeeds.  With ``stateful`` a named
        (slot, name) row replaces the emitted row for that slot after
        `user set name`/`user enable` — mirroring the post-commit
        re-list a real BMC shows."""
        real = self._fake_run
        committed = {}
        def run_it(argv, timeout=0, input_text=None, **kw):
            calls.append(list(argv))
            if argv[:3] == ["ipmitool", "user", "list"]:
                if stateful and stateful[0] in committed:
                    return 0, self._IPMI_LIST_HEADER + \
                        stateful[1], ""
                return 0, self._IPMI_LIST_HEADER + users_rows, ""
            if argv[:4] == ["ipmitool", "user", "set", "password"]:
                pw_seen["argv_pw"] = argv[5] if len(argv) > 5 else None
                pw_seen["size"] = argv[6] if len(argv) > 6 else None
                return 0, "", ""
            if argv[:4] == ["ipmitool", "user", "set", "name"] or \
                    argv[:3] == ["ipmitool", "user", "enable"]:
                if stateful:
                    committed[stateful[0]] = True
                return 0, "", ""
            if argv[:1] == ["ipmitool"]:
                return 0, "", ""
            return real(argv, timeout, **kw)
        return run_it

    def test_no_inband_device_modprobes_first(self):
        # Driver present-but-unloaded: glob empty, modprobe runs, then
        # the retry glob sees /dev/ipmi0 and provisioning proceeds.
        self.checkout = {}
        seen = {"n": 0}
        def glob_then_present(_pat):
            seen["n"] += 1
            return [] if seen["n"] == 1 else ["/dev/ipmi0"]
        bmc_provision.glob.glob.side_effect = glob_then_present
        mods = []
        real = self._fake_run
        def run_mod(argv, timeout=0, **kw):
            if argv[:1] == ["modprobe"]:
                mods.append(argv[1])
                return 0, "", ""
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_mod
        self.assertIsNone(bmc_provision.provision(self.cfg))
        self.assertIn("ipmi_devintf", mods)
        # After modprobe the in-band device appeared — the failure is
        # downstream (commit), not no_inband_device.
        self.assertNotEqual(self._failure_record()["reason"],
                            "no_inband_device")

    def test_ipmi_config_missing_uses_ipmitool(self):
        # freeipmi absent, ipmitool present: the fallback lane must
        # provision end-to-end — covers the ipmi_config_missing nodes.
        def have_which(cmd):
            return cmd == "ipmitool"
        bmc_provision.have.side_effect = have_which
        calls, pw_seen = [], {}
        bmc_provision.run.side_effect = self._ipmitool_run(
            "2    \t\tfalse   true    \ttrue       NO ACCESS\n",
            calls, pw_seen,
            stateful=(2, self._IPMI_LIST_COPS))
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["username"], "cops")
        self.assertEqual(rec["slot"], 2)
        # Password rode argv with the explicit 16-byte selector — the
        # stdin/interactive form emits the 20-byte packet that IPMI-1.5-
        # field firmwares reject ("Request data field length limit
        # exceeded"; fleet-verified on the rds* Supermicro units).
        self.assertEqual(pw_seen.get("argv_pw"), rec["password"])
        self.assertEqual(pw_seen.get("size"), "16")

    def test_ipmitool_commit_falls_back_on_config_reject(self):
        # Firmware rejects ipmi-config's Password key ("Invalid/
        # Unsupported Config" — the rds*/sdle* commit_failed class);
        # ipmitool then commits and verifies.
        self.checkout = {}
        real = self._fake_run
        calls, pw_seen = [], {}
        ipmitool_run = self._ipmitool_run(self._IPMI_LIST_COPS,
                                          calls, pw_seen)
        def run_both(argv, timeout=0, input_text=None, **kw):
            if "--commit" in argv:
                real(argv, timeout, **kw)
                return 1, "", ("ERROR: Failed to commit `User2:Password'"
                               ": Invalid/Unsupported Config")
            if argv[:1] == ["ipmitool"]:
                return ipmitool_run(argv, timeout,
                                    input_text=input_text, **kw)
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_both
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["slot"], 2)

    def test_ipmitool_absent_keeps_missing_reason(self):
        # Neither tool installed → the raw KCS lane now runs; a device
        # that cannot be enumerated reports enumerate_failed (the
        # ipmi_config_missing reason is retired — tools-absent is only
        # terminal when the kernel device itself fails).
        bmc_provision.have.return_value = False
        with patch.object(bmc_provision, "_kcs_users",
                          return_value=(None, "kcs enumerate: x")):
            self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "enumerate_failed")
        self.assertIn("kcs", rec["detail"])

    def test_ipmitool_commit_failure_is_commit_failed(self):
        # Regression for the sdle* fleet mislabel: ipmi-config absent,
        # user list enumerates EMPTY slots, the password write is
        # rejected by firmware — the failure is commit_failed, never
        # no_user_slot (the table was not full).
        bmc_provision.have.side_effect = lambda t: t == "ipmitool"
        rows = ("2    root            true    true       true      "
                " ADMINISTRATOR\n"
                "3                    true    false      false     "
                " NO ACCESS\n")
        def run_it(argv, timeout=0, **kw):
            if argv[:3] == ["ipmitool", "user", "list"]:
                return 0, self._IPMI_LIST_HEADER + rows, ""
            if argv[:4] == ["ipmitool", "user", "set", "password"]:
                return 1, "", "IPMI command failed: Unspecified error"
            if argv[:1] == ["ipmitool"]:
                return 0, "", ""
            return 0, "", ""
        bmc_provision.run.side_effect = run_it
        self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "commit_failed")
        self.assertIn("ipmitool", rec.get("detail", ""))

    def test_enumerate_failed_when_no_table_readable(self):
        # classt02 class: BMC rejects every in-band command — neither
        # lane can read a user table, so "no free slot" would be a lie.
        def run_dead(argv, timeout=0, **kw):
            if "--checkout" in argv:
                return 1, "", "Invalid data field in request"
            if argv[:3] == ["ipmitool", "user", "list"]:
                return 1, "", "Unable to send IPMI presence request"
            return 0, "", ""
        bmc_provision.run.side_effect = run_dead
        self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "enumerate_failed")

    def test_disabled_noaccess_stub_reclaimed_config(self):
        # A named slot that is disabled AND carries NO ACCESS cannot
        # authenticate over LAN — provisioning reclaims it.
        self.checkout = {"User2": _checkout("dormant", "No",
                                            priv="NO ACCESS")}
        real = self._fake_run
        def run_echo(argv, timeout=0, **kw):
            rc, out, err = real(argv, timeout, **kw)
            if "--commit" in argv:
                pw = self._extracted_pw()
                self.checkout["User2"] = _checkout(
                    "cops", "Yes", pw, priv="Administrator")
            return rc, out, err
        bmc_provision.run.side_effect = run_echo
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["slot"], 2)

    def test_privileged_disabled_slot_never_reclaimed(self):
        # A disabled account that still holds a privilege is operator
        # property — the full table reports honestly with occupants.
        self.checkout = {"User%d" % s: _checkout(
            "op%d" % s, "No", priv="ADMINISTRATOR")
            for s in bmc_provision.USER_SLOTS}
        self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "no_user_slot")
        self.assertIn("2:op2", rec.get("detail", ""))

    def test_named_noaccess_stub_reclaimed_ipmitool(self):
        # Same stub contract through the ipmitool lane: named +
        # NO ACCESS + ipmi-msg off is reclaimed; empty table rows
        # would mask the point, so every slot carries the stub.
        bmc_provision.have.side_effect = lambda t: t == "ipmitool"
        rows = ("2    root      \ttrue    true       true       "
                " ADMINISTRATOR\n" +
                "".join("%d   dormant%d  \ttrue    false      false      "
                        " NO ACCESS\n" % (s, s)
                        for s in range(3, 17)))
        calls, pw_seen = [], {}
        stateful = (3, "3    cops      \ttrue    true       true       "
                    "ADMINISTRATOR\n")
        bmc_provision.run.side_effect = self._ipmitool_run(
            rows, calls, pw_seen, stateful=stateful)
        rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["slot"], 3)

    # -- raw KCS device lane (tools absent) ----------------------------------

    def _kcs_world(self, users, commit=(True, "")):
        """Tools absent, KCS answers: users dict (or (None, err)) +
        _commit_kcs outcome."""
        bmc_provision.have.return_value = False
        return (patch.object(bmc_provision, "_kcs_users",
                             return_value=(users, "")),
                patch.object(bmc_provision, "_commit_kcs",
                             return_value=commit))

    def test_kcs_lane_provisions_when_tools_absent(self):
        users = {s: {"name": "", "ipmi": False, "priv": "NO ACCESS",
                     "callin": False} for s in bmc_provision.USER_SLOTS}
        pu, pc = self._kcs_world(users)
        with pu, pc as commit:
            rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["username"], "cops")
        self.assertEqual(rec["slot"], 2)
        commit.assert_called_once()

    def test_kcs_lane_reuses_existing_cops_slot(self):
        users = {5: {"name": "cops", "ipmi": True,
                     "priv": "ADMINISTRATOR", "callin": True}}
        pu, pc = self._kcs_world(users)
        with pu, pc as commit:
            rec = bmc_provision.provision(self.cfg)
        self.assertEqual(rec["slot"], 5)
        self.assertEqual(commit.call_args[0][0], 5)

    def test_kcs_lane_reclaims_no_access_stub(self):
        users = {s: {"name": "dormant%d" % s, "ipmi": False,
                     "priv": "NO ACCESS", "callin": False}
                 for s in bmc_provision.USER_SLOTS}
        pu, pc = self._kcs_world(users)
        with pu, pc:
            rec = bmc_provision.provision(self.cfg)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["slot"], 2)

    def test_kcs_lane_full_table_reports_occupants(self):
        users = {s: {"name": "ops%d" % s, "ipmi": True,
                     "priv": "ADMINISTRATOR", "callin": True}
                 for s in bmc_provision.USER_SLOTS}
        pu, pc = self._kcs_world(users)
        with pu, pc as commit:
            self.assertIsNone(bmc_provision.provision(self.cfg))
        commit.assert_not_called()
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "no_user_slot")
        self.assertIn("ops2", rec["detail"])

    def test_kcs_lane_commit_failure_is_honest(self):
        users = {2: {"name": "", "ipmi": False, "priv": "NO ACCESS",
                     "callin": False}}
        pu, pc = self._kcs_world(
            users, commit=(False, "kcs: set user password: cc=0xcc"))
        with pu, pc:
            self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "commit_failed")
        self.assertIn("cc=0xcc", rec["detail"])

    def test_kcs_fallback_heals_userspace_commit_failure(self):
        # ipmi-config commits fail -> KCS is the commit fallback: a
        # tool-level write rejection is not proof the BMC refuses
        # (fleet-verified on sdle3102t: ipmitool set-password fails
        # where raw KCS lands).
        self.checkout = {}
        real = self._fake_run
        def run_fail(argv, timeout=0, **kw):
            if "--commit" in argv:
                return 2, "", "rejected"
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_fail
        users = {s: {"name": "", "ipmi": False, "priv": "NO ACCESS",
                     "callin": False} for s in bmc_provision.USER_SLOTS}
        # slot already chosen by the ipmi-config table -> no KCS
        # re-enumerate needed; the raw lane only carries the write.
        with patch.object(bmc_provision, "_commit_kcs",
                          return_value=(True, "")) as kc:
            rec = bmc_provision.provision(self.cfg)
        kc.assert_called_once()
        self.assertIsNotNone(rec)
        self.assertEqual(rec["username"], "cops")
        self.assertEqual(rec["slot"], 2)

    def test_kcs_fallback_failure_reports_both_lanes(self):
        self.checkout = {}
        real = self._fake_run
        def run_fail(argv, timeout=0, **kw):
            if "--commit" in argv:
                return 2, "", "rejected"
            return real(argv, timeout, **kw)
        bmc_provision.run.side_effect = run_fail
        users = {s: {"name": "", "ipmi": False, "priv": "NO ACCESS",
                     "callin": False} for s in bmc_provision.USER_SLOTS}
        with patch.object(bmc_provision, "_commit_kcs",
                          return_value=(False, "kcs: cc=0xcc")):
            self.assertIsNone(bmc_provision.provision(self.cfg))
        rec = self._failure_record()
        self.assertEqual(rec["reason"], "commit_failed")
        self.assertIn("kcs", rec["detail"])


if __name__ == "__main__":
    unittest.main()
