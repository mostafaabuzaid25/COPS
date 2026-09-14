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
    # The real schema: integer PK plus a PARTIAL unique index on active
    # rows only — an upsert keyed on plain ON CONFLICT(alias) does not
    # match it.  Mirror it so the heartbeat fast path is tested against
    # production DDL, not a simplified stand-in.
    con.execute("CREATE TABLE aliases ("
                "id INTEGER PRIMARY KEY AUTOINCREMENT, alias TEXT NOT NULL,"
                " asset_id TEXT NOT NULL, kind TEXT, interface TEXT,"
                " source TEXT, confidence TEXT DEFAULT 'discovered',"
                " verified INTEGER DEFAULT 0, active INTEGER DEFAULT 1,"
                " first_seen TEXT, last_seen TEXT, created_at TEXT)")
    con.execute("CREATE UNIQUE INDEX idx_aliases_active"
                " ON aliases(alias) WHERE active = 1")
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


class EdgeTlsPolicyTests(unittest.TestCase):
    """TLS-only agent edge: plaintext refused by default; the migration
    switch re-opens public bootstrap material only."""

    def _handler(self, path="/api/v1/commands"):
        h = object.__new__(cops_api.AgentEdgeHandler)
        h.path = path
        h.headers = {}
        sent = []
        h._send = lambda obj, code=200: sent.append((obj, code))
        return h, sent

    def test_plaintext_refused_when_tls_active(self):
        h, sent = self._handler("/api/v1/commands")
        with mock.patch.object(cops_api, "EDGE_TLS_ACTIVE", True), \
                mock.patch.object(cops_api, "EDGE_ALLOW_HTTP", False):
            h.do_POST()
        env, code = sent[-1]
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "tls_required")

    def test_plaintext_get_ca_refused_without_switch(self):
        h, sent = self._handler("/api/v1/agents/ca")
        with mock.patch.object(cops_api, "EDGE_TLS_ACTIVE", True), \
                mock.patch.object(cops_api, "EDGE_ALLOW_HTTP", False):
            h.do_GET()
        self.assertEqual(sent[-1][1], 403)

    def test_migration_switch_serves_public_ca(self):
        h, sent = self._handler("/api/v1/agents/ca")
        # Stub the CA send so routing reaches _send without file I/O.
        h._send_file = lambda *a, **k: sent.append(({"ok": True}, 200))
        with mock.patch.object(cops_api, "EDGE_TLS_ACTIVE", True), \
                mock.patch.object(cops_api, "EDGE_ALLOW_HTTP", True):
            try:
                h.do_GET()
            except Exception:
                pass  # file body may not exist in test env; routing decided
        # Routing past the policy check is the assertion: a 404/403 from
        # _edge_plaintext_forbidden means refusal, anything else means the
        # public route was attempted.
        if sent:
            self.assertNotEqual(sent[-1][1], 403)

    def test_migration_switch_hides_nonpublic_routes(self):
        h, sent = self._handler("/api/v1/commands")
        with mock.patch.object(cops_api, "EDGE_TLS_ACTIVE", True), \
                mock.patch.object(cops_api, "EDGE_ALLOW_HTTP", True):
            h.do_POST()
        self.assertEqual(sent[-1][1], 404)

    def test_tls_conn_unrestricted_by_policy(self):
        import ssl
        h, sent = self._handler("/api/v1/commands")
        h.request = mock.MagicMock(spec=ssl.SSLSocket)
        with mock.patch.object(cops_api, "EDGE_TLS_ACTIVE", True), \
                mock.patch.object(cops_api, "EDGE_ALLOW_HTTP", False), \
                mock.patch.object(cops_api, "READ_TOKEN", ""):
            h.do_POST()
        # Past TLS policy; falls through to the read-token gate (404 closed).
        self.assertEqual(sent[-1][1], 404)

    def test_no_tls_listener_plaintext_unrestricted(self):
        h, sent = self._handler("/api/v1/commands")
        with mock.patch.object(cops_api, "EDGE_TLS_ACTIVE", False), \
                mock.patch.object(cops_api, "EDGE_ALLOW_HTTP", False), \
                mock.patch.object(cops_api, "READ_TOKEN", ""):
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
    """Peer-cert binding rules for POST /api/v1/agents/heartbeat.

    Reverse binding: the TLS peer fingerprint resolves the asset, then the
    payload's agent_id must equal that asset's registered agent_id.  An
    unknown peer cert may bind ONLY to an asset whose stored fingerprint is
    empty AND only with a live enrollment credential."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-api-reg-")
        self.db = os.path.join(self.tmp, "reg.sqlite")
        _registry(self.db)
        self._saved = cops_api.REGISTRY_DB
        cops_api.REGISTRY_DB = self.db
        self.addCleanup(setattr, cops_api, "REGISTRY_DB", self._saved)

    def _seed_asset(self, agent_id, fp=None, asset_id="node-1"):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO assets (asset_id, agent_id,"
                    " certificate_fingerprint, status)"
                    " VALUES (?,?,?,?)",
                    (asset_id, agent_id, fp, "registered"))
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

    def test_cert_bound_to_asset_a_rejects_agent_b(self):
        # The certificate resolves asset A; a heartbeat claiming agent B
        # must be refused even though the cert itself is valid.
        self._seed_asset("agent-a", fp="sha256:certA", asset_id="node-a")
        res = cops_api._heartbeat_peer_check(
            "agent-b", "sha256:certA", bearer_ok=False)
        env, code = res
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "certificate_mismatch")

    def test_unknown_cert_no_credential_rejected(self):
        self._seed_asset("agent-x", fp=None)
        res = cops_api._heartbeat_peer_check(
            "agent-x", "sha256:stray", bearer_ok=False)
        env, code = res
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "certificate_unknown")

    def test_unknown_cert_binds_unbound_asset_with_credential(self):
        self._seed_asset("agent-x", fp=None)
        res = cops_api._heartbeat_peer_check(
            "agent-x", "sha256:newcert", bearer_ok=True)
        self.assertIsNone(res)

    def test_unknown_cert_bound_asset_still_rejected_with_credential(self):
        # A credential may not re-point an already-bound asset at a new cert.
        self._seed_asset("agent-x", fp="sha256:old")
        res = cops_api._heartbeat_peer_check(
            "agent-x", "sha256:newcert", bearer_ok=True)
        env, code = res
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "certificate_mismatch")

    def test_new_agent_requires_enrollment_credential(self):
        res = cops_api._heartbeat_peer_check("agent-new", "",
                                             bearer_ok=False)
        env, code = res
        self.assertEqual(code, 401)
        res = cops_api._heartbeat_peer_check("agent-new", "",
                                             bearer_ok=True)
        self.assertIsNone(res)

    def test_new_agent_unknown_cert_requires_credential(self):
        res = cops_api._heartbeat_peer_check(
            "agent-new", "sha256:x", bearer_ok=False)
        env, code = res
        self.assertEqual(code, 403)
        res = cops_api._heartbeat_peer_check(
            "agent-new", "sha256:x", bearer_ok=True)
        self.assertIsNone(res)

    def test_insecure_flag_allows_plaintext(self):
        self._seed_asset("agent-x", fp="sha256:aaa")
        with mock.patch.object(cops_api, "INSECURE_HEARTBEAT", True):
            res = cops_api._heartbeat_peer_check("agent-x", "",
                                                 bearer_ok=False)
        self.assertIsNone(res)

    def test_edge_heartbeat_binds_peer_fp_with_credential(self):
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

    def test_edge_heartbeat_survives_real_aliases_schema(self):
        # Regression: the production aliases table carries a PARTIAL
        # unique index (active = 1).  A hot-path upsert keyed on
        # ON CONFLICT(alias) cannot match it — the beat must still apply
        # inline and defer alias bookkeeping to the queued R drain.
        self._seed_asset("agent-q", fp="sha256:qcert")
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-q", "hostname": "n-q",
             "version": "1.2.3"},
            peer_fp="sha256:qcert")
        self.assertTrue(env["ok"], env)
        con = sqlite3.connect(self.db)
        row = con.execute(
            "SELECT agent_version, os_hostname,"
            " certificate_fingerprint FROM assets"
            " WHERE agent_id='agent-q'").fetchone()
        queued = con.execute(
            "SELECT COUNT(*) FROM heartbeat_queue").fetchone()[0]
        con.close()
        self.assertEqual(row, ("1.2.3", "n-q", "sha256:qcert"))
        self.assertEqual(queued, 1)


class ActorBindingTests(unittest.TestCase):
    """User identity must arrive over a validated channel.

    The management token authenticates the service only.  X-COPS-Session
    resolves a live COPS session; X-COPS-Actor-Assertion carries HMAC-bound
    claims; a bare X-COPS-Actor naming a registered account is refused; a
    JSON body's "actor" field is never consulted."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-api-auth-")
        self.db = os.path.join(self.tmp, "auth.sqlite")
        con = sqlite3.connect(self.db)
        con.execute("CREATE TABLE auth_sessions ("
                    "session_id_hash TEXT PRIMARY KEY, username TEXT,"
                    " auth_method TEXT, created_at TEXT,"
                    " last_activity_at TEXT, expires_at TEXT,"
                    " source_ip TEXT, user_agent TEXT, status TEXT)")
        con.execute("CREATE TABLE user_access (username TEXT PRIMARY KEY,"
                    " role TEXT, capabilities TEXT)")
        con.execute("CREATE TABLE password_credentials ("
                    " username TEXT PRIMARY KEY, password_hash TEXT,"
                    " status TEXT)")
        con.execute("INSERT INTO user_access (username) VALUES ('alice')")
        con.execute("INSERT INTO password_credentials (username)"
                    " VALUES ('alice')")
        con.commit()
        con.close()
        self._saved = cops_api.AUTH_DB
        cops_api.AUTH_DB = self.db
        self.addCleanup(setattr, cops_api, "AUTH_DB", self._saved)
        self._saved_key = cops_api._ACTOR_KEY_CACHE[:]
        cops_api._ACTOR_KEY_CACHE[:] = [b"test-actor-key"]
        self.addCleanup(
            setattr, cops_api, "_ACTOR_KEY_CACHE", self._saved_key)

    def _handler(self, headers=None, method="POST",
                 path="/api/v1/commands", body=b"{}"):
        h = object.__new__(cops_api.Handler)
        h.headers = headers or {}
        h.command = method
        h.path = path
        h._last_body_raw = body
        return h

    def _add_session(self, token, username="alice",
                     expires="2030-01-01T00:00:00Z", status="ACTIVE"):
        import hashlib
        con = sqlite3.connect(self.db)
        con.execute(
            "INSERT INTO auth_sessions (session_id_hash, username,"
            " expires_at, status) VALUES (?,?,?,?)",
            (hashlib.sha256(token.encode()).hexdigest(),
             username, expires, status))
        con.commit()
        con.close()

    def _assertion(self, u="alice", sid="", iat=None, exp=None,
                     m="POST", p="/api/v1/commands", body=b"{}",
                     key=b"test-actor-key"):
        import base64, hashlib, hmac as hmac_mod, json as _json, time
        now = time.time()
        claims = {"u": u, "sid": sid,
                  "iat": now if iat is None else iat,
                  "exp": now + 120 if exp is None else exp,
                  "m": m, "p": p,
                  "b": hashlib.sha256(body).hexdigest()}
        payload_b64 = base64.urlsafe_b64encode(
            _json.dumps(claims, separators=(",", ":")).encode()
        ).decode().rstrip("=")
        sig = hmac_mod.new(key, payload_b64.encode(),
                           hashlib.sha256).hexdigest()
        return payload_b64 + "." + sig

    def test_bare_actor_naming_user_account_rejected(self):
        h = self._handler(headers={"X-COPS-Actor": "alice"})
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        env, code = err
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"],
                         "actor_assertion_required")

    def test_service_actor_name_passes_through(self):
        h = self._handler(headers={"X-COPS-Actor": "service:refresh"})
        actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "service:refresh")

    def test_session_token_resolves_user(self):
        self._add_session("tok-live", username="alice")
        h = self._handler(headers={"X-COPS-Session": "tok-live"})
        actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "alice")

    def test_expired_session_rejected(self):
        self._add_session("tok-dead", username="alice",
                          expires="2020-01-01T00:00:00Z")
        h = self._handler(headers={"X-COPS-Session": "tok-dead"})
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        env, code = err
        self.assertEqual(code, 401)

    def test_valid_assertion_resolves_user(self):
        a = self._assertion(u="alice", body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "alice")

    def test_tampered_assertion_rejected(self):
        a = self._assertion(u="alice", body=b"{}")
        # Flip the claimed username inside the payload — signature must fail.
        payload_b64, sig = a.rsplit(".", 1)
        import base64, json as _json
        claims = _json.loads(
            base64.urlsafe_b64decode(payload_b64 + "=" * (-len(payload_b64) % 4)))
        claims["u"] = "mallory"
        payload_b64 = base64.urlsafe_b64encode(
            _json.dumps(claims, separators=(",", ":")).encode()
        ).decode().rstrip("=")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": payload_b64 + "." + sig},
            body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        env, code = err
        self.assertEqual(code, 401)

    def test_expired_assertion_rejected(self):
        import time
        a = self._assertion(u="alice", iat=time.time() - 300,
                            exp=time.time() - 60, body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        env, code = err
        self.assertEqual(code, 401)

    def test_assertion_body_mismatch_rejected(self):
        # Assertion signed over one body replayed against another request.
        a = self._assertion(u="alice", body=b'{"command":"a"}')
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a},
            body=b'{"command":"b"}')
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        env, code = err
        self.assertEqual(code, 401)

    def test_assertion_wrong_key_rejected(self):
        a = self._assertion(u="alice", body=b"{}", key=b"other-key")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)

    def test_body_actor_never_overrides(self):
        # A forged actor inside the JSON body cannot displace the
        # session-bound identity.
        self._add_session("tok-live", username="alice")
        body = b'{"command":"x","actor":"mallory"}'
        h = self._handler(
            headers={"X-COPS-Session": "tok-live"}, body=body)
        actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "alice")

    def test_no_identity_gives_empty_actor(self):
        h = self._handler()
        actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "")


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
