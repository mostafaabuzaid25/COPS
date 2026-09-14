#!/usr/bin/env python3
"""cops-api security boundary tests.

Covers the Phase-1 hardening contract:
  * management API fails closed without a token
  * agent-edge read commands require the read token
  * ?key= query credentials are not honored for the pip index
  * oversized bodies answer 413 and close the connection
  * heartbeats are bound to the TLS peer certificate fingerprint

Run: python3 tests/test_cops_api.py
No service is started; handlers are exercised with stubbed sockets.
"""

import importlib.machinery
import importlib.util
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

spec = importlib.util.spec_from_loader(
    "cops_api",
    importlib.machinery.SourceFileLoader(
        "cops_api", os.path.join(REPO, "bin", "cops-api")))
cops_api = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cops_api)


def _registry(path):
    """Create a minimal registry sqlite with assets/enrollment/repo tables."""
    con = sqlite3.connect(path)
    con.execute("CREATE TABLE assets ("
                "asset_id TEXT PRIMARY KEY, agent_id TEXT,"
                " certificate_fingerprint TEXT, status TEXT,"
                " last_seen TEXT, updated_at TEXT, created_at TEXT,"
                " os_hostname TEXT, fqdn TEXT, profile TEXT,"
                " machine_id_hash TEXT, product_uuid TEXT, serial TEXT,"
                " agent_version TEXT, api_version TEXT, schema_version TEXT,"
                " installed_version TEXT, capabilities_json TEXT,"
                " health_json TEXT, agent_uptime_s TEXT, virt_json TEXT,"
                " routes_json TEXT, desired_version TEXT,"
                " update_channel TEXT, update_policy TEXT)")
    con.execute("CREATE TABLE aliases ("
                "alias TEXT PRIMARY KEY, asset_id TEXT, source TEXT,"
                " confidence TEXT, created_at TEXT)")
    con.execute("CREATE TABLE enrollment_tokens ("
                "token_hash TEXT PRIMARY KEY, profile TEXT,"
                " created_by TEXT, created_at TEXT, expires_at TEXT,"
                " used_at TEXT, asset_id TEXT, note TEXT,"
                " max_uses INTEGER DEFAULT 1, use_count INTEGER DEFAULT 0)")
    con.execute("CREATE TABLE repo_keys ("
                "key_hash TEXT PRIMARY KEY, note TEXT, created_at TEXT,"
                " expires_at TEXT, revoked INTEGER DEFAULT 0)")
    con.commit()
    con.close()


class TokenGateTests(unittest.TestCase):
    """Management listener must fail closed without a configured token."""

    def test_no_token_denies(self):
        with mock.patch.object(cops_api, "TOKEN", ""), \
                mock.patch.object(cops_api, "INSECURE_DEV", False):
            h = object.__new__(cops_api.Handler)
            self.assertFalse(h._authorized())

    def test_no_token_dev_flag_allows(self):
        with mock.patch.object(cops_api, "TOKEN", ""), \
                mock.patch.object(cops_api, "INSECURE_DEV", True):
            h = object.__new__(cops_api.Handler)
            self.assertTrue(h._authorized())

    def test_token_match_required(self):
        with mock.patch.object(cops_api, "TOKEN", "sekrit"), \
                mock.patch.object(cops_api, "INSECURE_DEV", False):
            h = object.__new__(cops_api.Handler)
            h.headers = {"X-COPS-Token": "wrong"}
            self.assertFalse(h._authorized())
            h.headers = {"X-COPS-Token": "sekrit"}
            self.assertTrue(h._authorized())


class RepoKeyTests(unittest.TestCase):
    """?key= must not authenticate; only Basic/Bearer credentials."""

    def _handler(self, authz="", path="/pypi/simple/"):
        h = object.__new__(cops_api.AgentEdgeHandler)
        h.headers = {"Authorization": authz} if authz else {}
        h.path = path
        return h

    def test_query_key_not_honored(self):
        h = self._handler(path="/pypi/simple/?key=goodkey")
        self.assertEqual(h._edge_repo_key(), "")

    def test_bearer_honored(self):
        h = self._handler(authz="Bearer goodkey")
        self.assertEqual(h._edge_repo_key(), "goodkey")

    def test_basic_password_honored(self):
        import base64
        raw = base64.b64encode(b"cops:goodkey").decode()
        h = self._handler(authz="Basic " + raw)
        self.assertEqual(h._edge_repo_key(), "goodkey")


class EdgeReadAuthTests(unittest.TestCase):
    """Edge /api/v1/commands requires the read token; closed without one."""

    def test_commands_rejected_without_read_token(self):
        h = object.__new__(cops_api.AgentEdgeHandler)
        h.path = "/api/v1/commands"
        h.headers = {}
        sent = []
        h._send = lambda obj, code=200: sent.append((obj, code))
        with mock.patch.object(cops_api, "READ_TOKEN", ""):
            h.do_POST()
        self.assertEqual(sent[-1][1], 404)

    def test_commands_rejected_wrong_read_token(self):
        h = object.__new__(cops_api.AgentEdgeHandler)
        h.path = "/api/v1/commands"
        h.headers = {"X-COPS-Read-Token": "bogus"}
        sent = []
        h._send = lambda obj, code=200: sent.append((obj, code))
        with mock.patch.object(cops_api, "READ_TOKEN", "real"):
            h.do_POST()
        self.assertEqual(sent[-1][1], 404)


class BodyCapTests(unittest.TestCase):
    """_read_body raises BodyTooLarge over the cap; handler answers 413."""

    def test_oversized_body_raises_and_closes(self):
        h = object.__new__(cops_api.Handler)
        h.headers = {"Content-Length": str(2 << 20)}
        h.close_connection = False
        with self.assertRaises(cops_api.BodyTooLarge):
            h._read_body()
        self.assertTrue(h.close_connection)


class HeartbeatBindingTests(unittest.TestCase):
    """Peer-cert binding rules for POST /api/v1/agents/heartbeat."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-api-reg-")
        self.db = os.path.join(self.tmp, "reg.sqlite")
        _registry(self.db)
        self._saved = cops_api.REGISTRY_DB
        cops_api.REGISTRY_DB = self.db
        self.addCleanup(setattr, cops_api, "REGISTRY_DB", self._saved)

    def _seed_asset(self, agent_id, fp=None):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO assets (asset_id, agent_id,"
                    " certificate_fingerprint, status)"
                    " VALUES (?,?,?,?)",
                    ("node-1", agent_id, fp, "registered"))
        con.commit()
        con.close()

    def test_enrolled_agent_without_cert_rejected(self):
        self._seed_asset("agent-x", fp="sha256:aaa")
        res = cops_api._heartbeat_peer_check("agent-x", "", bearer_ok=True)
        self.assertIsNotNone(res)
        env, code = res
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "certificate_required")

    def test_enrolled_agent_cert_mismatch_rejected(self):
        self._seed_asset("agent-x", fp="sha256:aaa")
        res = cops_api._heartbeat_peer_check(
            "agent-x", "sha256:bbb", bearer_ok=False)
        env, code = res
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "certificate_mismatch")

    def test_enrolled_agent_cert_match_allowed(self):
        self._seed_asset("agent-x", fp="sha256:aaa")
        res = cops_api._heartbeat_peer_check(
            "agent-x", "sha256:aaa", bearer_ok=False)
        self.assertIsNone(res)

    def test_new_agent_requires_enrollment_credential(self):
        res = cops_api._heartbeat_peer_check("agent-new", "",
                                             bearer_ok=False)
        env, code = res
        self.assertEqual(code, 401)
        res = cops_api._heartbeat_peer_check("agent-new", "",
                                             bearer_ok=True)
        self.assertIsNone(res)

    def test_insecure_flag_allows_plaintext(self):
        self._seed_asset("agent-x", fp="sha256:aaa")
        with mock.patch.object(cops_api, "INSECURE_HEARTBEAT", True):
            res = cops_api._heartbeat_peer_check("agent-x", "",
                                                 bearer_ok=False)
        self.assertIsNone(res)

    def test_edge_heartbeat_tofu_binds_peer_fp(self):
        self._seed_asset("agent-y", fp=None)
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-y", "hostname": "n1"},
            peer_fp="sha256:newcert")
        self.assertTrue(env["ok"])
        con = sqlite3.connect(self.db)
        fp = con.execute("SELECT certificate_fingerprint FROM assets"
                         " WHERE agent_id='agent-y'").fetchone()[0]
        con.close()
        self.assertEqual(fp, "sha256:newcert")

    def test_edge_heartbeat_reported_fp_mismatch_rejected(self):
        self._seed_asset("agent-z", fp=None)
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-z",
             "certificate_fingerprint": "sha256:claimed"},
            peer_fp="sha256:actual")
        self.assertEqual(code, 403)


class UpdaterRoleTests(unittest.TestCase):
    """cops-updater peer role classification (issuer CN + fp pin)."""

    def test_management_role_by_issuer_cn(self):
        h = object.__new__(cops_api.Handler)  # placeholder object shape
        import hashlib
        der = b"fake-der"
        cert = {"issuer": ((("commonName", "COPS Management CA"),),)}
        h._peer_cert = cert
        h._peer_cert_der = der
        h.server = type("S", (), {"_local_cert_fp": "sha256:x"})()
        from cops_updater import server as us
        self.assertEqual(us._peer_role(h), "management")

    def test_self_role_by_fingerprint(self):
        import hashlib
        der = b"local-der"
        fp = "sha256:" + hashlib.sha256(der).hexdigest()
        cert = {"issuer": ((("commonName", "COPS Agent CA"),),)}
        h = object.__new__(cops_api.Handler)
        h._peer_cert = cert
        h._peer_cert_der = der
        h.server = type("S", (), {"_local_cert_fp": fp})()
        from cops_updater import server as us
        self.assertEqual(us._peer_role(h), "self")

    def test_other_agent_cert_denied(self):
        der = b"other-der"
        cert = {"issuer": ((("commonName", "COPS Agent CA"),),)}
        h = object.__new__(cops_api.Handler)
        h._peer_cert = cert
        h._peer_cert_der = der
        h.server = type("S", (), {"_local_cert_fp": "sha256:local"})()
        from cops_updater import server as us
        with mock.patch.object(us, "LEGACY_PEER_CA", False):
            self.assertEqual(us._peer_role(h), "")

    def test_legacy_flag_permits_agent_ca(self):
        der = b"other-der"
        cert = {"issuer": ((("commonName", "COPS Agent CA"),),)}
        h = object.__new__(cops_api.Handler)
        h._peer_cert = cert
        h._peer_cert_der = der
        h.server = type("S", (), {"_local_cert_fp": "sha256:local"})()
        from cops_updater import server as us
        with mock.patch.object(us, "LEGACY_PEER_CA", True):
            self.assertEqual(us._peer_role(h), "management")


if __name__ == "__main__":
    unittest.main(verbosity=2)
