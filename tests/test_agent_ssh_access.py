#!/usr/bin/env python3
"""Agent SSH certificate-exchange tests — mocked filesystem/sshd.

Run: python3 tests/test_agent_ssh_access.py
Covers the contract the management ssh_ca_service depends on: host
PUBLIC keys only leave the node (private material is never read), the
apply path is mTLS-gated, sshd config installs via Include-aware
drop-in or a marked managed block, a rejected `sshd -t` rolls back, and
the applied serial self-heals when managed files disappear.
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

from cops_agent import ssh_access  # noqa: E402


ED25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyMaterial1234567890"
RSA = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDFakeRsaMaterial0000000000"
CERT = ("ssh-ed25519-cert-v01@openssh.com "
        "AAAAInNzaC1lZDI1NTE5LWNlcnQtdjAxQG9wZW5zc2guY29tFakeCertBlob")
SERIAL = "a" * 64
USER_CA = ED25519


class _Cfg(object):
    def __init__(self, state_dir, mtls=True):
        self.state_dir = state_dir
        self._mtls = mtls

    def has_mtls(self):
        return self._mtls


def _mk_keys(ssh_dir, names=("ssh_host_ed25519_key.pub",
                             "ssh_host_rsa_key.pub")):
    os.makedirs(ssh_dir, exist_ok=True)
    bodies = {"ssh_host_ed25519_key.pub": ED25519,
              "ssh_host_rsa_key.pub": RSA}
    for n in names:
        with open(os.path.join(ssh_dir, n), "w") as fh:
            fh.write(bodies.get(n, ED25519) + "\n")


def _material(serial=SERIAL, user_ca=USER_CA, certs=None):
    return {"serial": serial, "user_ca": user_ca,
            "principals": ["root"],
            "host_certificates": certs
            if certs is not None else {"ssh_host_ed25519_key.pub": CERT}}


class SshAccessTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-sshacc-")
        self.cfg = _Cfg(self.dir)
        self.ssh_dir = os.path.join(self.dir, "ssh")
        self.sshd_config = os.path.join(self.ssh_dir, "sshd_config")
        self.dropin_dir = os.path.join(self.ssh_dir, "sshd_config.d")
        self.agent_dir = os.path.join(self.dir, "agent-ssh")
        _mk_keys(self.ssh_dir)
        with open(self.sshd_config, "w") as fh:
            fh.write("Include /etc/ssh/sshd_config.d/*.conf\n"
                     "PasswordAuthentication no\n")
        self.calls = []
        patchers = [
            patch.object(ssh_access, "SSH_DIR", self.ssh_dir),
            patch.object(ssh_access, "SSHD_CONFIG", self.sshd_config),
            patch.object(ssh_access, "DROPIN_DIR", self.dropin_dir),
            patch.object(ssh_access, "AGENT_SSH_DIR", self.agent_dir),
            patch.object(ssh_access, "have", self._have),
            patch.object(ssh_access, "run", self._fake_run),
        ]
        for p in patchers:
            p.start()
        self.addCleanup(patch.stopall)

    def _have(self, name):
        return name in ("sshd", "systemctl")

    def _fake_run(self, argv, timeout=0, **_kw):
        self.calls.append(list(argv))
        if argv[:1] == ["sshd"] and "-t" in argv:
            return 0, "", ""
        if argv[:2] == ["systemctl", "is-active"]:
            return 1, "inactive", ""
        return 0, "", ""

    # -- request block --------------------------------------------------

    def test_host_public_keys_reports_pub_lines_only(self):
        keys = ssh_access.host_public_keys(self.ssh_dir)
        self.assertEqual([k["file"] for k in keys],
                         ["ssh_host_ed25519_key.pub",
                          "ssh_host_rsa_key.pub"])
        self.assertEqual(keys[0]["key"].split()[0], "ssh-ed25519")
        # File basename only — no paths or private material.
        self.assertNotIn("/", keys[0]["file"])

    def test_host_public_keys_skips_garbage(self):
        with open(os.path.join(self.ssh_dir, "ssh_host_evil_key.pub"),
                  "w") as fh:
            fh.write("ssh-ed25519 !!!notbase64!!!\n")
        keys = ssh_access.host_public_keys(self.ssh_dir)
        self.assertEqual(len(keys), 2)

    def test_request_none_without_sshd(self):
        with patch.object(ssh_access, "have", lambda n: False), \
                patch.object(ssh_access, "SSHD_CONFIG",
                             os.path.join(self.dir, "nope")):
            self.assertIsNone(ssh_access.request(self.cfg))

    def test_request_carries_keys_and_serial(self):
        req = ssh_access.request(self.cfg)
        self.assertEqual(req["applied_serial"], "")
        self.assertEqual(len(req["host_keys"]), 2)

    # -- apply: gating ---------------------------------------------------

    def test_apply_requires_mtls(self):
        cfg = _Cfg(self.dir, mtls=False)
        self.assertFalse(ssh_access.apply_reply(cfg, _material()))
        self.assertFalse(os.path.exists(self.agent_dir))

    def test_apply_rejects_bad_serial(self):
        self.assertFalse(ssh_access.apply_reply(
            self.cfg, _material(serial="not-hex!!")))
        self.assertFalse(os.path.exists(self.agent_dir))

    def test_apply_rejects_bad_cert_name(self):
        self.assertFalse(ssh_access.apply_reply(
            self.cfg, _material(certs={"../../etc/x.pub": CERT})))

    def test_apply_rejects_noncert_blob(self):
        self.assertFalse(ssh_access.apply_reply(
            self.cfg, _material(
                certs={"ssh_host_ed25519_key.pub": ED25519})))

    # -- apply: install path ---------------------------------------------

    def _dropin(self):
        return os.path.join(self.dropin_dir, ssh_access.DROPIN_NAME)

    def test_apply_installs_ca_certs_and_dropin(self):
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        ca = os.path.join(self.agent_dir, ssh_access.USER_CA_NAME)
        cert = os.path.join(
            self.agent_dir, "ssh_host_ed25519_key-cert.pub")
        self.assertTrue(os.path.isfile(ca))
        self.assertTrue(os.path.isfile(cert))
        with open(ca) as fh:
            self.assertEqual(fh.read().strip(), USER_CA)
        dropin = self._dropin()
        with open(dropin) as fh:
            body = fh.read()
        self.assertIn("TrustedUserCAKeys %s" % ca, body)
        self.assertIn("HostCertificate %s" % cert, body)
        # sshd -t validation ran before the state write.
        self.assertIn(["sshd", "-t"], self.calls)
        with open(os.path.join(self.dir, ssh_access.STATE_FILE)) as fh:
            st = json.load(fh)
        self.assertEqual(st["applied_serial"], SERIAL)
        self.assertEqual(st["result"], "applied")
        self.assertIn(ca, st["files"])

    def test_apply_uses_marked_block_without_include(self):
        with open(self.sshd_config, "w") as fh:
            fh.write("PasswordAuthentication no\n")
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        with open(self.sshd_config) as fh:
            body = fh.read()
        self.assertIn(ssh_access.MARK_BEGIN, body)
        self.assertIn("TrustedUserCAKeys", body)
        self.assertFalse(os.path.exists(self._dropin()))

    def test_apply_inserts_block_before_match(self):
        # A trailing Match section scopes everything below it — global
        # directives appended at EOF land inside the block and sshd -t
        # rejects them.  The managed block must end the global section.
        with open(self.sshd_config, "w") as fh:
            fh.write("PasswordAuthentication no\n"
                     "\nMatch Group ops\n"
                     "    PasswordAuthentication yes\n")
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        with open(self.sshd_config) as fh:
            body = fh.read()
        self.assertLess(body.index(ssh_access.MARK_BEGIN),
                        body.index("Match Group ops"))
        self.assertIn("TrustedUserCAKeys", body)

    def test_apply_match_scoped_include_uses_marked_block(self):
        # Include is legal inside a Match block, and a drop-in read
        # there is match-scoped — HostCertificate is rejected.  An
        # Include seen only after a Match must NOT count as covering
        # the drop-in dir; the managed block goes before the Match.
        with open(self.sshd_config, "w") as fh:
            fh.write("PasswordAuthentication no\n"
                     "\nMatch Group ops\n"
                     "    Include /etc/ssh/sshd_config.d/*.conf\n"
                     "    PasswordAuthentication yes\n")
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        with open(self.sshd_config) as fh:
            body = fh.read()
        self.assertLess(body.index(ssh_access.MARK_BEGIN),
                        body.index("Match Group ops"))
        self.assertIn("TrustedUserCAKeys", body)
        self.assertFalse(os.path.exists(self._dropin()))

    def test_apply_same_serial_is_noop(self):
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        calls = len(self.calls)
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        self.assertEqual(len(self.calls), calls)

    def test_apply_failed_validation_rolls_back(self):
        def bad_run(argv, timeout=0, **kw):
            if argv[:1] == ["sshd"] and "-t" in argv:
                return 1, "", "bad directive"
            return self._fake_run(argv, timeout, **kw)
        with patch.object(ssh_access, "run", side_effect=bad_run):
            self.assertFalse(ssh_access.apply_reply(self.cfg, _material()))
        self.assertFalse(os.path.exists(self._dropin()))
        with open(os.path.join(self.dir, ssh_access.STATE_FILE)) as fh:
            st = json.load(fh)
        self.assertEqual(st["result"], "config_invalid")
        self.assertEqual(ssh_access.applied_serial(self.cfg), "")

    def test_applied_serial_self_heals_on_missing_files(self):
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        self.assertEqual(ssh_access.applied_serial(self.cfg), SERIAL)
        os.unlink(self._dropin())
        self.assertEqual(ssh_access.applied_serial(self.cfg), "")

    def test_state_file_is_0600(self):
        self.assertTrue(ssh_access.apply_reply(self.cfg, _material()))
        mode = stat.S_IMODE(os.stat(os.path.join(
            self.dir, ssh_access.STATE_FILE)).st_mode)
        self.assertEqual(mode, 0o600)


if __name__ == "__main__":
    unittest.main()
