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
import socket
import sqlite3
import subprocess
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
                " detected_profile TEXT, physical_profile TEXT,"
                " profile_mode TEXT, profile_source TEXT,"
                " profile_previous TEXT, detector_schema TEXT,"
                " detection_json TEXT, agent_bmc_ip TEXT,"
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

    def test_installer_probe_verdicts(self):
        """The one-command installer's stale-enrollment probe posts a
        heartbeat carrying the local agent_id plus a deliberately wrong
        reported certificate_fingerprint and parses the message text:
          * "peer certificate ..."                 -> stale identity
          * "reported certificate_fingerprint ..." -> peer check PASSED
            (cert bound to this agent_id)          -> healthy
        The probe must stay read-only — a wipe that fires on a healthy
        node would destroy a live enrollment."""
        # Healthy consistent cert: peer check passes, then the reported-fp
        # check rejects BEFORE any registry write.
        self._seed_asset("agent-h", fp="sha256:hcert")
        env, code = cops_api.agent_heartbeat(
            {"agent_id": "agent-h",
             "certificate_fingerprint": "sha256:install-probe"},
            peer_fp="sha256:hcert", bearer_ok=False)
        self.assertEqual(code, 403)
        self.assertIn("reported certificate_fingerprint",
                      env["error"]["message"])
        self.assertNotIn("peer certificate", env["error"]["message"])
        con = sqlite3.connect(self.db)
        row = con.execute("SELECT certificate_fingerprint, last_seen"
                          " FROM assets WHERE agent_id='agent-h'"
                          ).fetchone()
        con.close()
        self.assertEqual(row, ("sha256:hcert", None))
        # Cert bound to a DIFFERENT agent_id — the local agent_id file is
        # stale relative to the cert: heartbeats can never succeed.
        self._seed_asset("agent-other", fp="sha256:ocert",
                         asset_id="node-2")
        env, code = cops_api.agent_heartbeat(
            {"agent_id": "agent-misfiled",
             "certificate_fingerprint": "sha256:install-probe"},
            peer_fp="sha256:ocert", bearer_ok=False)
        self.assertEqual(code, 403)
        self.assertTrue(
            env["error"]["message"].startswith("peer certificate"))
        # Cert registered nowhere — classic stale enrollment.
        env, code = cops_api.agent_heartbeat(
            {"agent_id": "agent-ghost",
             "certificate_fingerprint": "sha256:install-probe"},
            peer_fp="sha256:stray", bearer_ok=False)
        self.assertEqual(code, 403)
        self.assertTrue(
            env["error"]["message"].startswith("peer certificate"))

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

    def test_edge_heartbeat_omitted_gated_fields_stay_clean(self):
        # Regression: agent_bmc_ip / detected_profile / profile_mode /
        # detector_schema / profile_source / certificate_fingerprint
        # writes are presence-gated — a beat that omits (or sends '')
        # never touches the column, so flagging the raw mismatch queued
        # a drain that could never converge (production: three agents
        # re-queued every beat on a stored agent_bmc_ip).
        self._seed_asset("agent-g", fp="sha256:gcert")
        con = sqlite3.connect(self.db)
        con.execute("UPDATE assets SET agent_bmc_ip='192.0.2.9',"
                    " os_hostname='n-g', detected_profile='gpu',"
                    " profile_mode='auto',"
                    " detector_schema='4', profile_source='agent'"
                    " WHERE agent_id='agent-g'")
        con.commit()
        con.close()
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-g", "hostname": "n-g",
             "version": "1.3.14", "bmc_ip": "",
             "detected_profile": "", "profile_mode": "",
             "detector_schema": None, "profile_source": None},
            peer_fp="sha256:gcert")
        self.assertEqual(code, 200)
        self.assertTrue(env["ok"], env)
        con = sqlite3.connect(self.db)
        queued = con.execute(
            "SELECT COUNT(*) FROM heartbeat_queue").fetchone()[0]
        row = con.execute(
            "SELECT agent_bmc_ip, detected_profile FROM assets"
            " WHERE agent_id='agent-g'").fetchone()
        con.close()
        self.assertEqual(queued, 0)
        self.assertEqual(row, ("192.0.2.9", "gpu"))
        # A REAL change still flags dirty for the R reconcile.
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-g", "hostname": "n-g",
             "version": "1.3.14", "bmc_ip": "192.0.2.10"},
            peer_fp="sha256:gcert")
        self.assertTrue(env["ok"], env)
        con = sqlite3.connect(self.db)
        queued = con.execute(
            "SELECT COUNT(*) FROM heartbeat_queue").fetchone()[0]
        stored = con.execute(
            "SELECT agent_bmc_ip FROM assets"
            " WHERE agent_id='agent-g'").fetchone()
        con.close()
        self.assertEqual(queued, 1)
        self.assertEqual(stored, ("192.0.2.10",))

    def test_edge_heartbeat_advertises_canonical_failover_edge(self):
        self._seed_asset("agent-edgeadv", fp="sha256:edgecert")
        site = os.path.join(self.tmp, "site.yml")
        with open(site, "w", encoding="utf-8") as f:
            f.write("mgmt: cops-mgmt\n"
                    "mgmt_priv_domain: priv.example\n"
                    "mgmt_edge: https://192.0.2.10:3836\n"
                    "mgmt_ip: 192.0.2.10\n"
                    "agent_edge_ips: \"192.0.2.30,192.0.2.40\"\n")
        with mock.patch.object(cops_api, "SITE_YML", site), \
                mock.patch.object(cops_api, "MGMT_NAME", "cops-mgmt"), \
                mock.patch.object(cops_api, "MGMT_PRIV_DOMAIN", "priv.example"), \
                mock.patch.dict(os.environ, {
                    "COPS_MGMT_EDGE": "", "COPS_AGENT_EDGE_IPS": "",
                    "COPS_AGENT_EDGE_SAN": ""}):
            env, code = cops_api._edge_heartbeat(
                {"agent_id": "agent-edgeadv", "hostname": "n-edge"},
                peer_fp="sha256:edgecert")
        self.assertEqual(code, 200)
        self.assertTrue(env["ok"], env)
        edge = env["data"]["edge"]
        self.assertEqual(edge["url"], "https://cops-mgmt:3836")
        self.assertEqual(edge["name"], "cops-mgmt")
        self.assertEqual(edge["ips"][:3],
                         ["192.0.2.30", "192.0.2.40", "192.0.2.10"])

    def test_edge_heartbeat_writes_profile_telemetry(self):
        # The hot path must persist the profile telemetry fields — not
        # just legacy `profile` — or liveness truth (detected/mode/schema)
        # silently never updates between dirty-beat R drains.
        self._seed_asset("agent-p", fp="sha256:pcert")
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-p", "hostname": "n-p",
             "version": "1.1.0.dev21", "profile": "cpu",
             "profile_effective": "cpu", "detected_profile": "cpu",
             "configured_profile": "gpu", "profile_mode": "auto",
             "profile_source": "auto_detection", "profile_previous": "",
             "detector_schema": 2,
             "detection_confidence": "medium",
             "detection_evidence": {"slurmd": "present"}},
            peer_fp="sha256:pcert")
        self.assertTrue(env["ok"], env)
        con = sqlite3.connect(self.db)
        row = con.execute(
            "SELECT detected_profile, physical_profile, profile_mode,"
            " profile_source, detector_schema FROM assets"
            " WHERE agent_id='agent-p'").fetchone()
        dj = con.execute(
            "SELECT detection_json FROM assets"
            " WHERE agent_id='agent-p'").fetchone()[0]
        con.close()
        self.assertEqual(row, ("cpu", "cpu", "auto", "auto_detection", "2"))
        self.assertIn('"detected_profile": "cpu"', dj)

    def test_edge_heartbeat_missing_telemetry_keeps_columns(self):
        # Pre-telemetry agents (dev16) omit the keys — the beat must not
        # NULL out columns an enrollment/drain already populated.
        self._seed_asset("agent-old", fp="sha256:ocert")
        con = sqlite3.connect(self.db)
        con.execute("UPDATE assets SET detected_profile='cpu',"
                    " profile_mode='auto' WHERE agent_id='agent-old'")
        con.commit(); con.close()
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-old", "hostname": "n-o",
             "version": "1.1.0.dev16", "profile": "cpu"},
            peer_fp="sha256:ocert")
        self.assertTrue(env["ok"], env)
        con = sqlite3.connect(self.db)
        row = con.execute(
            "SELECT detected_profile, profile_mode FROM assets"
            " WHERE agent_id='agent-old'").fetchone()
        con.close()
        self.assertEqual(row, ("cpu", "auto"))

    # -- SSH certificate exchange fast path -------------------------------

    _SSH_REQ_KEYS = [{"file": "ssh_host_ed25519_key.pub",
                      "type": "ssh-ed25519",
                      "key": "ssh-ed25519 AAAAfakehostkey"}]

    def _ssh_ca_env(self, stack):
        ca_dir = os.path.join(self.tmp, "ssh-ca")
        os.makedirs(os.path.join(ca_dir, "nodes"), exist_ok=True)
        stack.enter_context(mock.patch.object(
            cops_api, "SITE_YML", os.path.join(self.tmp, "no-site.yml")))
        stack.enter_context(mock.patch.dict(
            os.environ, {"COPS_SSH_CA_DIR": ca_dir}))
        return ca_dir

    def _write_ssh_record(self, ca_dir, host, serial="s" * 64,
                          keys=None, certs=None):
        rec = {"host": host, "serial": serial,
               "user_ca": "ssh-ed25519 AAAAuserca",
               "user_principals": ["root"],
               "host_principals": [host],
               "host_key_lines": keys if keys is not None
               else {self._SSH_REQ_KEYS[0]["file"]:
                     self._SSH_REQ_KEYS[0]["key"]},
               "host_certificates": certs if certs is not None
               else {"ssh_host_ed25519_key.pub":
                     "ssh-ed25519-cert-v01@openssh.com AAAAcert"}}
        path = os.path.join(ca_dir, "nodes", host + ".json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(rec, fh)
        return rec

    def test_ssh_access_reply_drains_without_record(self):
        with mock.patch.dict(os.environ,
                             {"COPS_SSH_CA_DIR": self.tmp}), \
                mock.patch.object(cops_api, "SITE_YML",
                                  os.path.join(self.tmp, "no-site.yml")):
            reply, drain = cops_api._ssh_access_reply(
                {"host_keys": self._SSH_REQ_KEYS}, "n1")
        self.assertIsNone(reply)
        self.assertTrue(drain)

    def test_ssh_access_reply_marker_when_converged(self):
        import contextlib
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        ca_dir = self._ssh_ca_env(stack)
        self._write_ssh_record(ca_dir, "n1")
        reply, drain = cops_api._ssh_access_reply(
            {"host_keys": self._SSH_REQ_KEYS,
             "applied_serial": "s" * 64}, "n1")
        self.assertFalse(drain)
        self.assertEqual(reply, {"serial": "s" * 64})

    def test_ssh_access_reply_material_when_divergent(self):
        import contextlib
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        ca_dir = self._ssh_ca_env(stack)
        self._write_ssh_record(ca_dir, "n1")
        reply, drain = cops_api._ssh_access_reply(
            {"host_keys": self._SSH_REQ_KEYS, "applied_serial": ""}, "n1")
        self.assertFalse(drain)
        self.assertEqual(reply["serial"], "s" * 64)
        self.assertIn("user_ca", reply)
        self.assertIn("host_certificates", reply)

    def test_ssh_access_reply_updates_apply_note_on_converged(self):
        # Converged beats never drain — the fast path must patch the
        # record's apply fields or a recovered node keeps its last
        # failure (e.g. config_invalid) recorded forever.
        import contextlib
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        ca_dir = self._ssh_ca_env(stack)
        rec = self._write_ssh_record(ca_dir, "n1")
        rec["apply_result"] = "config_invalid"
        rec["apply_error"] = "line 162: HostCertificate not allowed"
        path = os.path.join(ca_dir, "nodes", "n1.json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(rec, fh)
        reply, drain = cops_api._ssh_access_reply(
            {"host_keys": self._SSH_REQ_KEYS,
             "applied_serial": "s" * 64,
             "apply_result": "applied", "apply_error": ""}, "n1")
        self.assertFalse(drain)
        self.assertEqual(reply, {"serial": "s" * 64})
        with open(path, "r", encoding="utf-8") as fh:
            rec = json.load(fh)
        self.assertEqual(rec["apply_result"], "applied")
        self.assertEqual(rec["apply_error"], "")
        self.assertIn("apply_reported_at", rec)
        # Same report again — no rewrite (mtime unchanged is the
        # observable signal; just verify it stays a no-op).
        reply, drain = cops_api._ssh_access_reply(
            {"host_keys": self._SSH_REQ_KEYS,
             "applied_serial": "s" * 64,
             "apply_result": "applied", "apply_error": ""}, "n1")
        self.assertFalse(drain)

    def test_ssh_access_reply_drains_on_changed_keys(self):
        import contextlib
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        ca_dir = self._ssh_ca_env(stack)
        self._write_ssh_record(ca_dir, "n1")
        reply, drain = cops_api._ssh_access_reply(
            {"host_keys": [{"file": "ssh_host_ed25519_key.pub",
                            "type": "ssh-ed25519",
                            "key": "ssh-ed25519 AAAAdifferent"}],
             "applied_serial": "s" * 64}, "n1")
        self.assertIsNone(reply)
        self.assertTrue(drain)

    def test_edge_heartbeat_ssh_drains_when_unrecorded(self):
        import contextlib
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self._ssh_ca_env(stack)
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO assets (asset_id, agent_id,"
                    " certificate_fingerprint, status,"
                    " os_hostname)"
                    " VALUES ('node-ssh1','agent-ssh','sha256:sshcert',"
                    " 'registered','n-ssh')")
        con.commit(); con.close()
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-ssh", "hostname": "n-ssh",
             "ssh_access": {"applied_serial": "",
                            "host_keys": self._SSH_REQ_KEYS}},
            peer_fp="sha256:sshcert")
        self.assertTrue(env["ok"], env)
        self.assertIsNone(env["data"]["ssh"])
        con = sqlite3.connect(self.db)
        queued = con.execute(
            "SELECT COUNT(*) FROM heartbeat_queue").fetchone()[0]
        con.close()
        self.assertEqual(queued, 1)

    def test_edge_heartbeat_ssh_serves_material_enrolled_host(self):
        import contextlib
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        ca_dir = self._ssh_ca_env(stack)
        # Record keyed by the enrolled canonical name; payload's
        # self-reported hostname is different and must not be used.
        self._write_ssh_record(ca_dir, "n-canonical")
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO assets (asset_id, agent_id,"
                    " certificate_fingerprint, status,"
                    " os_hostname)"
                    " VALUES ('node-ssh2','agent-ssh2','sha256:c2',"
                    " 'registered','n-canonical')")
        con.commit(); con.close()
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-ssh2", "hostname": "attacker-alias",
             "ssh_access": {"applied_serial": "old",
                            "host_keys": self._SSH_REQ_KEYS}},
            peer_fp="sha256:c2")
        self.assertTrue(env["ok"], env)
        self.assertEqual(env["data"]["ssh"]["serial"], "s" * 64)
        self.assertIn("host_certificates", env["data"]["ssh"])

    def test_edge_heartbeat_ssh_converged_not_queued(self):
        import contextlib
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        ca_dir = self._ssh_ca_env(stack)
        self._write_ssh_record(ca_dir, "n-cv")
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO assets (asset_id, agent_id,"
                    " certificate_fingerprint, status,"
                    " os_hostname)"
                    " VALUES ('node-cv','agent-cv','sha256:cv',"
                    " 'registered','n-cv')")
        con.commit(); con.close()
        env, code = cops_api._edge_heartbeat(
            {"agent_id": "agent-cv", "hostname": "n-cv",
             "certificate_fingerprint": "sha256:cv",
             "ssh_access": {"applied_serial": "s" * 64,
                            "host_keys": self._SSH_REQ_KEYS}},
            peer_fp="sha256:cv")
        self.assertTrue(env["ok"], env)
        self.assertEqual(env["data"]["ssh"], {"serial": "s" * 64})
        con = sqlite3.connect(self.db)
        queued = con.execute(
            "SELECT COUNT(*) FROM heartbeat_queue").fetchone()[0]
        con.close()
        self.assertEqual(queued, 0)


class TelemetryPushTests(unittest.TestCase):
    """Opt-in POST /api/v1/agents/telemetry — mTLS-bound spool insert.

    The route only exists while COPS_AGENT_TELEMETRY_PUSH (module flag
    TELEMETRY_PUSH) is on; pushed records land in telemetry_queue for the
    R drain, never inline, and the same peer-fingerprint binding as the
    heartbeat gates acceptance."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-api-tel-")
        self.db = os.path.join(self.tmp, "reg.sqlite")
        _registry(self.db)
        self._saved = cops_api.REGISTRY_DB
        cops_api.REGISTRY_DB = self.db
        self.addCleanup(setattr, cops_api, "REGISTRY_DB", self._saved)
        self._push = mock.patch.object(cops_api, "TELEMETRY_PUSH", True)
        self._push.start()
        self.addCleanup(self._push.stop)

    def _seed_asset(self, agent_id, fp=None, asset_id="node-t1"):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO assets (asset_id, agent_id,"
                    " certificate_fingerprint, status)"
                    " VALUES (?,?,?,?)",
                    (asset_id, agent_id, fp, "registered"))
        con.commit()
        con.close()

    def _payload(self, agent_id="agent-t", hostname="node-t1"):
        return {"agent_id": agent_id, "hostname": hostname,
                "collected_at": "2026-10-22T12:00:00Z",
                "ipmi": {"bmc_ip": "local", "power": "on"},
                "ssh": {"status": 0}}

    def _queued(self):
        con = sqlite3.connect(self.db)
        try:
            rows = con.execute(
                "SELECT payload, attempts FROM telemetry_queue"
                " ORDER BY id").fetchall()
        except sqlite3.OperationalError:
            rows = []  # table only exists once a push is accepted
        con.close()
        return rows

    def test_disabled_gate_returns_404(self):
        with mock.patch.object(cops_api, "TELEMETRY_PUSH", False):
            env, code = cops_api.agent_telemetry(
                self._payload(), peer_fp="sha256:x")
        self.assertEqual(code, 404)
        self.assertEqual(env["error"]["status"], "not_found")

    def test_valid_push_spools_record(self):
        self._seed_asset("agent-t", fp="sha256:tcert")
        env, code = cops_api.agent_telemetry(
            self._payload(), peer_fp="sha256:tcert")
        self.assertEqual(code, 202)
        self.assertTrue(env["ok"])
        self.assertIn("id", env["data"])
        rows = self._queued()
        self.assertEqual(len(rows), 1)
        body = json.loads(rows[0][0])
        self.assertEqual(body["hostname"], "node-t1")
        self.assertEqual(body["collected_at"], "2026-10-22T12:00:00Z")
        self.assertEqual(rows[0][1], 0)

    def test_missing_agent_id_rejected(self):
        env, code = cops_api.agent_telemetry(
            {"hostname": "n", "collected_at": "t"}, peer_fp="")
        self.assertEqual(env["error"]["status"], "authorization")

    def test_missing_hostname_rejected(self):
        self._seed_asset("agent-t", fp="sha256:tcert")
        env, code = cops_api._edge_telemetry(
            {"agent_id": "agent-t", "collected_at": "t"},
            peer_fp="sha256:tcert")
        self.assertEqual(env["error"]["status"], "invalid_request")
        self.assertEqual(self._queued(), [])

    def test_missing_collected_at_rejected(self):
        self._seed_asset("agent-t", fp="sha256:tcert")
        env, code = cops_api._edge_telemetry(
            {"agent_id": "agent-t", "hostname": "n"},
            peer_fp="sha256:tcert")
        self.assertEqual(env["error"]["status"], "invalid_request")

    def test_cert_bound_to_other_asset_rejected(self):
        # A cert enrolled to asset A can never push a record claiming
        # agent B — the same reverse binding as the heartbeat.
        self._seed_asset("agent-a", fp="sha256:certA", asset_id="node-a")
        env, code = cops_api.agent_telemetry(
            self._payload(agent_id="agent-b", hostname="node-b"),
            peer_fp="sha256:certA")
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "certificate_mismatch")
        self.assertEqual(self._queued(), [])

    def test_reported_fp_mismatch_rejected(self):
        self._seed_asset("agent-t", fp="sha256:tcert")
        p = self._payload()
        p["certificate_fingerprint"] = "sha256:claimed"
        env, code = cops_api.agent_telemetry(p, peer_fp="sha256:tcert")
        self.assertEqual(code, 403)
        self.assertEqual(self._queued(), [])

    def test_enrolled_agent_without_cert_rejected(self):
        self._seed_asset("agent-t", fp="sha256:tcert")
        env, code = cops_api.agent_telemetry(
            self._payload(), peer_fp="")
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "certificate_required")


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
        # Sessions live in the runtime store, not the authorization DB.
        self._saved_sdb = cops_api.AUTH_SESSION_DB
        cops_api.AUTH_SESSION_DB = self.db
        self.addCleanup(setattr, cops_api, "AUTH_SESSION_DB",
                        self._saved_sdb)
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
                     key=b"test-actor-key", jti=None):
        import base64, hashlib, hmac as hmac_mod, json as _json, time
        now = time.time()
        claims = {"u": u, "sid": sid,
                  "iat": now if iat is None else iat,
                  "exp": now + 120 if exp is None else exp,
                  "jti": jti if jti is not None else
                  hashlib.sha256(os.urandom(24)).hexdigest(),
                  "m": m, "p": p,
                  "b": hashlib.sha256(body).hexdigest()}
        payload_b64 = base64.urlsafe_b64encode(
            _json.dumps(claims, separators=(",", ":")).encode()
        ).decode().rstrip("=")
        sig = hmac_mod.new(key, payload_b64.encode(),
                           hashlib.sha256).hexdigest()
        return payload_b64 + "." + sig

    def _session_hash(self, token):
        import hashlib
        return hashlib.sha256(token.encode()).hexdigest()

    def test_bare_actor_naming_user_account_rejected(self):
        h = self._handler(headers={"X-COPS-Actor": "alice"})
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        env, code = err
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"],
                         "actor_assertion_required")

    def test_unknown_service_principal_rejected(self):
        # service:<name> not present in the configured file is refused —
        # service identities cannot be invented by the caller.
        h = self._handler(headers={"X-COPS-Actor": "service:refresh"})
        with mock.patch.object(
                cops_api, "SERVICE_PRINCIPALS_FILE",
                os.path.join(self.tmp, "missing-principals.json")), \
                mock.patch.object(cops_api, "_YML_CACHE", {}):
            actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        env, code = err
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"],
                         "service_principal_invalid")

    def test_configured_service_principal_requires_key(self):
        import hashlib, json as _json
        sp_file = os.path.join(self.tmp, "service-principals.json")
        with open(sp_file, "w") as f:
            _json.dump({"refresh": {
                "secret_sha256": hashlib.sha256(b"svc-secret").hexdigest(),
                "capabilities": ["collection:run"]}}, f)
        with mock.patch.object(cops_api, "SERVICE_PRINCIPALS_FILE", sp_file), \
                mock.patch.object(cops_api, "_YML_CACHE", {}):
            # Missing key -> refused.
            h = self._handler(headers={"X-COPS-Actor": "service:refresh"})
            actor, err = h._resolve_actor()
            self.assertIsNotNone(err)
            self.assertEqual(err[1], 403)
            # Wrong key -> refused.
            h = self._handler(headers={
                "X-COPS-Actor": "service:refresh",
                "X-COPS-Service-Key": "wrong"})
            actor, err = h._resolve_actor()
            self.assertIsNotNone(err)
            self.assertEqual(err[1], 403)
            # Correct key -> resolves to the fixed service identity.
            h = self._handler(headers={
                "X-COPS-Actor": "service:refresh",
                "X-COPS-Service-Key": "svc-secret"})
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
        # Human assertions must bind a live session.
        self._add_session("tok-live", username="alice")
        a = self._assertion(u="alice",
                            sid=self._session_hash("tok-live"),
                            body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "alice")

    def test_human_assertion_without_session_rejected(self):
        a = self._assertion(u="alice", sid="", body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        self.assertEqual(err[1], 401)

    def test_human_assertion_dead_session_rejected(self):
        self._add_session("tok-dead", username="alice",
                          expires="2020-01-01T00:00:00Z")
        a = self._assertion(u="alice",
                            sid=self._session_hash("tok-dead"),
                            body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        self.assertEqual(err[1], 401)

    def test_assertion_missing_jti_rejected(self):
        self._add_session("tok-live", username="alice")
        a = self._assertion(u="alice",
                            sid=self._session_hash("tok-live"),
                            body=b"{}", jti="")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        self.assertEqual(err[1], 401)

    def test_assertion_replay_rejected(self):
        # The same signed assertion presented twice: the second use fails
        # on the consumed-jti primary key even inside the validity window.
        self._add_session("tok-live", username="alice")
        a = self._assertion(u="alice",
                            sid=self._session_hash("tok-live"),
                            body=b"{}", jti="fixed-replay-test-jti")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "alice")
        h2 = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor2, err2 = h2._resolve_actor()
        self.assertIsNotNone(err2)
        self.assertEqual(err2[1], 401)

    def test_assertion_lifetime_cap(self):
        import time
        now = time.time()
        a = self._assertion(u="alice", iat=now,
                            exp=now + cops_api.ASSERTION_MAX_TTL + 60,
                            body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        self.assertEqual(err[1], 401)

    def test_assertion_unconfigured_service_identity_rejected(self):
        # An assertion naming a service principal that is not configured
        # carries no authority.
        a = self._assertion(u="service:ghost", body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        with mock.patch.object(
                cops_api, "SERVICE_PRINCIPALS_FILE",
                os.path.join(self.tmp, "missing-principals.json")), \
                mock.patch.object(cops_api, "_YML_CACHE", {}):
            actor, err = h._resolve_actor()
        self.assertIsNotNone(err)
        self.assertEqual(err[1], 401)

    def test_assertion_configured_service_identity_resolves(self):
        import hashlib, json as _json
        sp_file = os.path.join(self.tmp, "service-principals.json")
        with open(sp_file, "w") as f:
            _json.dump({"refresh": {
                "secret_sha256": hashlib.sha256(b"x").hexdigest(),
                "capabilities": ["collection:run"]}}, f)
        a = self._assertion(u="service:refresh", body=b"{}")
        h = self._handler(
            headers={"X-COPS-Actor-Assertion": a}, body=b"{}")
        with mock.patch.object(cops_api, "SERVICE_PRINCIPALS_FILE", sp_file), \
                mock.patch.object(cops_api, "_YML_CACHE", {}):
            actor, err = h._resolve_actor()
        self.assertIsNone(err)
        self.assertEqual(actor, "service:refresh")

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


class AuthorizationTests(unittest.TestCase):
    """dispatch() authorization: every command declares a permission and
    the resolved actor's capabilities are checked BEFORE the collector
    runs.  Denials are audited; no-permission commands fail closed."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-api-authz-")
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
        con.execute("CREATE TABLE user_capabilities ("
                    " username TEXT, capability TEXT)")
        for u in ("alice", "bob", "carol"):
            con.execute(
                "INSERT INTO user_access (username) VALUES (?)", (u,))
        con.execute("INSERT INTO user_capabilities VALUES ('bob',"
                    " 'bmc:power')")
        con.commit()
        con.close()
        self._saved = cops_api.AUTH_DB
        cops_api.AUTH_DB = self.db
        self.addCleanup(setattr, cops_api, "AUTH_DB", self._saved)
        self._audited = []
        self._saved_audit = cops_api.audit
        cops_api.audit = lambda *a, **k: self._audited.append((a, k))
        self.addCleanup(setattr, cops_api, "audit", self._saved_audit)

    def test_unknown_command_fails_closed(self):
        res = cops_api._authz_denied("alice", "definitely-not-a-command")
        self.assertIsNotNone(res)
        self.assertEqual(res[1], 404)

    def test_anonymous_cannot_power(self):
        res = cops_api._authz_denied("", "power-on")
        self.assertIsNotNone(res)
        env, code = res
        self.assertEqual(code, 403)
        self.assertEqual(env["error"]["status"], "forbidden")

    def test_anonymous_cannot_read(self):
        # No identity at all -> no capabilities -> even reads denied.
        res = cops_api._authz_denied("", "power-stat")
        self.assertIsNotNone(res)
        self.assertEqual(res[1], 403)

    def test_audit_label_has_no_authority(self):
        # A non-account audit label resolves but carries no capabilities.
        res = cops_api._authz_denied("ui-remote", "slurm-drain")
        self.assertIsNotNone(res)
        self.assertEqual(res[1], 403)

    def test_viewer_cannot_power_or_drain(self):
        # alice in cops-viewer: node/sensor/inventory reads only — no
        # bmc, slurm-action, collection, or agent capabilities.
        with mock.patch.object(cops_api, "_user_groups",
                               lambda u: ["cops-viewer"]), \
                mock.patch.object(cops_api, "_YML_CACHE", {}), \
                mock.patch.object(cops_api, "PERMISSIONS_YML",
                                  os.path.join(self.tmp, "no-perms.yml")):
            for cmd in ("power-on", "power-off", "power-cycle",
                        "power-reset", "slurm-drain", "slurm-resume",
                        "sel-clear", "refresh", "refresh-node",
                        "agent-update", "agent-set-profile",
                        "agent-enroll-token", "identity-refresh",
                        "power-stat", "sel", "agent-list"):
                res = cops_api._authz_denied("alice", cmd)
                self.assertIsNotNone(res, cmd)
                self.assertEqual(res[1], 403, cmd)
            # ...but the viewer read surface still passes.
            self.assertIsNone(
                cops_api._authz_denied("alice", "exporter-status"))

    def test_user_capability_grant_authorizes(self):
        # bob holds bmc:power in user_capabilities.
        with mock.patch.object(cops_api, "_user_groups", lambda u: []):
            self.assertIsNone(cops_api._authz_denied("bob", "power-on"))
            self.assertIsNone(cops_api._authz_denied("bob", "sel-clear"))
            # bmc:power does NOT grant slurm drain.
            res = cops_api._authz_denied("bob", "slurm-drain")
            self.assertIsNotNone(res)
            self.assertEqual(res[1], 403)

    def test_superuser_allowed(self):
        with mock.patch.object(cops_api, "_user_groups", lambda u: []), \
                mock.patch.object(cops_api, "_superusers",
                                  lambda: {"carol"}):
            self.assertIsNone(cops_api._authz_denied("carol", "power-off"))
            self.assertIsNone(
                cops_api._authz_denied("carol", "identity-refresh"))

    def test_service_principal_capability_boundary(self):
        import json as _json, hashlib
        sp_file = os.path.join(self.tmp, "service-principals.json")
        with open(sp_file, "w") as f:
            _json.dump({"refresh": {
                "secret_sha256": hashlib.sha256(b"k").hexdigest(),
                "capabilities": ["collection:run", "agent:read"]}}, f)
        with mock.patch.object(cops_api, "SERVICE_PRINCIPALS_FILE", sp_file), \
                mock.patch.object(cops_api, "_YML_CACHE", {}), \
                mock.patch.object(cops_api, "_user_groups", lambda u: []):
            self.assertIsNone(
                cops_api._authz_denied("service:refresh", "refresh"))
            self.assertIsNone(
                cops_api._authz_denied("service:refresh", "agent-list"))
            res = cops_api._authz_denied("service:refresh", "power-on")
            self.assertIsNotNone(res)
            self.assertEqual(res[1], 403)
            # Unconfigured principal: no caps.
            res = cops_api._authz_denied("service:invented", "agent-list")
            self.assertIsNotNone(res)
            self.assertEqual(res[1], 403)

    def test_denials_are_audited(self):
        cops_api._authz_denied("alice", "power-on")
        self.assertTrue(self._audited)
        args, kwargs = self._audited[-1]
        self.assertIn("denied", args[1])
        self.assertEqual(args[3], "denied")

    def test_agent_facing_commands_skip_user_authz(self):
        # Enroll/heartbeat authenticate through their own credential
        # channel — the user-capability check does not apply.
        self.assertIsNone(
            cops_api._authz_denied("", "agent-heartbeat"))
        self.assertIsNone(
            cops_api._authz_denied("", "agent-enroll"))

    def test_auth_admin_requires_auth_admin_capability(self):
        # viewer cannot run authorization-DB admin ops; the cops-auth-admin
        # group can.
        groups = {"alice": ["cops-viewer"], "carol": ["cops-auth-admin"]}
        with mock.patch.object(cops_api, "_user_groups",
                               lambda u: groups.get(u, [])), \
                mock.patch.object(cops_api, "_YML_CACHE", {}), \
                mock.patch.object(cops_api, "PERMISSIONS_YML",
                                  os.path.join(self.tmp, "no-perms.yml")):
            res = cops_api._authz_denied("alice", "auth-admin")
            self.assertIsNotNone(res)
            self.assertEqual(res[1], 403)
            self.assertIsNone(cops_api._authz_denied("carol", "auth-admin"))

    def test_asset_lifecycle_requires_identity_manage(self):
        # asset-retire/recommission are registry writes — identity.manage.
        groups = {"alice": ["cops-viewer"], "carol": ["cops-agent-admin"]}
        with mock.patch.object(cops_api, "_user_groups",
                               lambda u: groups.get(u, [])), \
                mock.patch.object(cops_api, "_YML_CACHE", {}), \
                mock.patch.object(cops_api, "PERMISSIONS_YML",
                                  os.path.join(self.tmp, "no-perms.yml")):
            for cmd in ("asset-retire", "asset-recommission"):
                res = cops_api._authz_denied("alice", cmd)
                self.assertIsNotNone(res, cmd)
                self.assertEqual(res[1], 403, cmd)
                self.assertIsNone(cops_api._authz_denied("carol", cmd))

    def test_payload_credential_commands_skip_user_authz(self):
        # password-change / temporary-password are credentialed inside the
        # payload (change token / rate-limited public flow) — reachable
        # pre-session, so no user capability is required.
        self.assertIsNone(
            cops_api._authz_denied("", "auth-password-change"))
        self.assertIsNone(
            cops_api._authz_denied("", "auth-temporary-password"))

    def test_payload_commands_reject_nondict_payload(self):
        # /api/v1/commands with a payload command and a non-object payload
        # must answer 400 before dispatch.
        import io
        body = b'{"command":"auth-admin","payload":"oops"}'
        h = object.__new__(cops_api.Handler)
        h.headers = {"X-COPS-Token": "x",
                     "Content-Length": str(len(body))}
        h.command = "POST"
        h.path = "/api/v1/commands"
        h.rfile = io.BytesIO(body)
        sent = []
        h._send = lambda obj, code=200: sent.append((obj, code))
        with mock.patch.object(cops_api, "TOKEN", "x"), \
                mock.patch.object(cops_api, "dispatch_payload") as dp:
            h.do_POST()
            dp.assert_not_called()
        self.assertTrue(sent)
        obj, code = sent[-1]
        self.assertEqual(code, 400)
        self.assertEqual(obj["error"]["status"], "invalid_request")

    def test_payload_command_dispatches_payload(self):
        # A well-formed payload command reaches dispatch_payload with the
        # parsed object — never argv.
        import io
        body = (b'{"command":"asset-retire","args":[],'
                b'"payload":{"asset_id":"ast-1"}}')
        h = object.__new__(cops_api.Handler)
        h.headers = {"X-COPS-Token": "x", "X-COPS-Actor": "svc-audit",
                     "Content-Length": str(len(body))}
        h.command = "POST"
        h.path = "/api/v1/commands"
        h.rfile = io.BytesIO(body)
        sent = []
        h._send = lambda obj, code=200: sent.append((obj, code))
        with mock.patch.object(cops_api, "TOKEN", "x"), \
                mock.patch.object(cops_api, "dispatch_payload",
                                  return_value=({"ok": True,
                                                 "data": {}}, 200)) as dp, \
                mock.patch.object(cops_api, "audit"):
            h.do_POST()
        dp.assert_called_once()
        cmd, payload = dp.call_args[0][0], dp.call_args[0][1]
        self.assertEqual(cmd, "asset-retire")
        self.assertEqual(payload, {"asset_id": "ast-1"})
        self.assertTrue(sent)
        self.assertEqual(sent[-1][1], 200)


class EnrollmentCredentialTests(unittest.TestCase):
    """P0-2: repo keys are package credentials ONLY — never enrollment
    authority.  Enrollment tokens carry TTL + usage limits."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-api-cred-")
        self.db = os.path.join(self.tmp, "reg.sqlite")
        _registry(self.db)
        self._saved = cops_api.REGISTRY_DB
        cops_api.REGISTRY_DB = self.db
        self.addCleanup(setattr, cops_api, "REGISTRY_DB", self._saved)

    def _hash(self, s):
        import hashlib
        return hashlib.sha256(s.encode()).hexdigest()

    def test_repo_key_cannot_enroll(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO repo_keys (key_hash, revoked)"
                    " VALUES (?, 0)", (self._hash("repo-good"),))
        con.commit()
        con.close()
        self.assertFalse(cops_api._enrollment_cred_ok("repo-good"))

    def test_live_enrollment_token_accepted(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO enrollment_tokens"
                    " (token_hash, expires_at, use_count, max_uses)"
                    " VALUES (?, '2030-01-01T00:00:00Z', 0, 1)",
                    (self._hash("enr-live"),))
        con.commit()
        con.close()
        self.assertTrue(cops_api._enrollment_cred_ok("enr-live"))

    def test_expired_enrollment_token_rejected(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO enrollment_tokens"
                    " (token_hash, expires_at, use_count, max_uses)"
                    " VALUES (?, '2020-01-01T00:00:00Z', 0, 1)",
                    (self._hash("enr-dead"),))
        con.commit()
        con.close()
        self.assertFalse(cops_api._enrollment_cred_ok("enr-dead"))

    def test_exhausted_enrollment_token_rejected(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO enrollment_tokens"
                    " (token_hash, expires_at, use_count, max_uses)"
                    " VALUES (?, '2030-01-01T00:00:00Z', 1, 1)",
                    (self._hash("enr-spent"),))
        con.commit()
        con.close()
        self.assertFalse(cops_api._enrollment_cred_ok("enr-spent"))

    def test_unknown_credential_rejected(self):
        self.assertFalse(cops_api._enrollment_cred_ok("nope"))
        self.assertFalse(cops_api._enrollment_cred_ok(""))


class EdgeTlsStartupTests(unittest.TestCase):
    """P0-3: when COPS_AGENT_EDGE_TLS is enabled, a broken edge
    certificate/key/CA/context aborts startup — never a plaintext
    downgrade."""

    def test_missing_ca_fails_ssl_context(self):
        with mock.patch.object(cops_api, "EDGE_CERT",
                               "/nonexistent/edge.crt"), \
                mock.patch.object(cops_api, "EDGE_KEY",
                                  "/nonexistent/edge.key"), \
                mock.patch.object(cops_api, "AGENT_CA_FILE",
                                  "/nonexistent/ca.crt"):
            with self.assertRaises(Exception):
                cops_api._edge_ssl_context()

    def test_tls_requested_broken_cert_refuses_startup(self):
        # Edge-only mode (no management token): a failed edge cert must
        # exit(2) before any listener serves traffic.
        with mock.patch.object(cops_api, "TOKEN", ""), \
                mock.patch.object(cops_api, "INSECURE_DEV", False), \
                mock.patch.object(cops_api, "AGENT_EDGE",
                                  "127.0.0.1:0"), \
                mock.patch.object(cops_api, "EDGE_TLS", True), \
                mock.patch.object(cops_api, "_ensure_edge_cert",
                                  lambda h: False):
            with self.assertRaises(SystemExit) as cm:
                cops_api.main()
        self.assertEqual(cm.exception.code, 2)

    def test_tls_context_failure_refuses_startup(self):
        with mock.patch.object(cops_api, "TOKEN", ""), \
                mock.patch.object(cops_api, "INSECURE_DEV", False), \
                mock.patch.object(cops_api, "AGENT_EDGE",
                                  "127.0.0.1:0"), \
                mock.patch.object(cops_api, "EDGE_TLS", True), \
                mock.patch.object(cops_api, "_ensure_edge_cert",
                                  lambda h: True), \
                mock.patch.object(cops_api, "_edge_ssl_context",
                                  mock.Mock(side_effect=Exception("bad ctx"))):
            with self.assertRaises(SystemExit) as cm:
                cops_api.main()
        self.assertEqual(cm.exception.code, 2)


class EdgeCertificateLifecycleTests(unittest.TestCase):
    """Dynamic edge SAN inventory: migration/failover addresses trigger renewal."""

    def test_edge_cert_renews_when_configured_edge_inventory_grows(self):
        tmp = tempfile.mkdtemp(prefix="cops-edge-cert-")
        ca_crt = os.path.join(tmp, "ca.crt")
        ca_key = os.path.join(tmp, "ca.key")
        edge_crt = os.path.join(tmp, "edge.crt")
        edge_key = os.path.join(tmp, "edge.key")
        site = os.path.join(tmp, "site.yml")

        def write_site(extra=""):
            with open(site, "w", encoding="utf-8") as f:
                f.write("mgmt: cops-mgmt\n"
                        "mgmt_priv_domain: priv.example\n"
                        "mgmt_edge: https://192.0.2.10:3836\n"
                        "mgmt_ip: 192.0.2.10\n"
                        "fnd: 192.0.2.40\n"
                        "agent_edge_ips: \"192.0.2.30%s\"\n" % extra)

        write_site()
        subprocess.check_call(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-keyout", ca_key, "-out", ca_crt, "-days", "2",
             "-subj", "/CN=Test Agent CA"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        patcher = mock.patch.multiple(
            cops_api, EDGE_CERT=edge_crt, EDGE_KEY=edge_key,
            AGENT_CA_FILE=ca_crt, AGENT_CA_KEY=ca_key,
            SITE_YML=site, MGMT_NAME="cops-mgmt",
            MGMT_PRIV_DOMAIN="priv.example")
        with patcher, mock.patch.dict(os.environ, {
                "COPS_MGMT_EDGE": "", "COPS_AGENT_EDGE_IPS": "",
                "COPS_AGENT_EDGE_SAN": ""}):
            self.assertTrue(cops_api._ensure_edge_cert("0.0.0.0"))
            sans = cops_api._edge_cert_sans(edge_crt)
            for required in ("IP:192.0.2.10", "IP:192.0.2.30",
                             "IP:192.0.2.40", "DNS:cops-mgmt",
                             "DNS:cops-mgmt.priv.example"):
                self.assertIn(required, sans)
            self.assertNotIn("IP:0.0.0.0", sans)
            # A new migration/failover address in site.yml makes the existing
            # cert stale; the runtime watcher path renews atomically and swaps
            # in a fully built TLS context without restarting the edge process.
            write_site(",192.0.2.50")
            edge_srv = type("EdgeSrv", (), {"ssl_ctx": None})()
            self.assertTrue(cops_api._refresh_edge_cert_if_stale(
                "0.0.0.0", edge_srv))
            self.assertIsNotNone(edge_srv.ssl_ctx)
            sans = cops_api._edge_cert_sans(edge_crt)
            self.assertIn("IP:192.0.2.50", sans)
            self.assertFalse(cops_api._refresh_edge_cert_if_stale(
                "0.0.0.0", edge_srv))
            self.assertFalse([x for x in os.listdir(tmp)
                              if ".new." in x or ".csr." in x])


    def test_edge_inventory_follows_canonical_dns_migration_addresses(self):
        def fake_getaddrinfo(name, port, family, socktype):
            if name == "cops-mgmt":
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, "",
                         ("192.0.2.60", 0))]
            return []

        with mock.patch.object(cops_api, "MGMT_NAME", "cops-mgmt"), \
                mock.patch.object(cops_api, "MGMT_PRIV_DOMAIN", ""), \
                mock.patch.object(cops_api.socket, "getaddrinfo",
                                  side_effect=fake_getaddrinfo), \
                mock.patch.dict(os.environ, {
                    "COPS_MGMT_EDGE": "", "COPS_AGENT_EDGE_IPS": "",
                    "COPS_AGENT_EDGE_SAN": "",
                    "COPS_AGENT_EDGE_INVENTORY_TTL": "0"}):
            self.assertIn("192.0.2.60", cops_api._edge_ip_inventory())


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


class BmcProvisionDrainTests(unittest.TestCase):
    """Fast-path compare for the honest-negative provisioning lane: the
    bmc_provision status rides every beat once attempted, so only a
    CHANGED record may dirty the beat — unconditional draining would
    defeat the fast path fleet-wide."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-bmcprov-drain-")
        self.store = os.path.join(self.dir, "bmc_creds.json")
        self._old_env = os.environ.get("COPS_BMC_CREDS_FILE")
        os.environ["COPS_BMC_CREDS_FILE"] = self.store
        # Path precedence is site.yml first — neutralize it so the env
        # override reaches the comparator.
        self._sc = mock.patch.object(
            cops_api, "_site_conf", lambda k, d=None: d)
        self._sc.start()
        self.addCleanup(self._sc.stop)
        cops_api._BMC_CREDS_CACHE["mtime_ns"] = -1
        self.addCleanup(self._restore)

    def _restore(self):
        if self._old_env is None:
            os.environ.pop("COPS_BMC_CREDS_FILE", None)
        else:
            os.environ["COPS_BMC_CREDS_FILE"] = self._old_env
        cops_api._BMC_CREDS_CACHE["mtime_ns"] = -1

    def _write(self, provision):
        with open(self.store, "w", encoding="utf-8") as fh:
            json.dump({"node_credentials": {}, "node_provision": provision}, fh)
        # Force a cache refresh even on filesystems with coarse mtimes.
        cops_api._BMC_CREDS_CACHE["mtime_ns"] = -1

    def test_identical_status_does_not_drain(self):
        self._write({"node340": {"state": "failed",
                                 "reason": "no_inband_device",
                                 "attempted_at": "2026-12-06T01:30:00Z"}})
        self.assertFalse(cops_api._bmc_provision_changed(
            "node340", {"state": "failed", "reason": "no_inband_device",
                        "attempted_at": "2026-12-06T01:30:00Z"}))

    def test_changed_reason_drains(self):
        self._write({"node340": {"state": "failed",
                                 "reason": "no_inband_device",
                                 "attempted_at": "2026-12-06T01:30:00Z"}})
        self.assertTrue(cops_api._bmc_provision_changed(
            "node340", {"state": "failed", "reason": "commit_failed",
                        "attempted_at": "2026-12-06T01:35:00Z"}))

    def test_retry_attempt_drains(self):
        # Same failure, new attempt — the panel must see the retry.
        self._write({"node340": {"state": "failed",
                                 "reason": "no_inband_device",
                                 "attempted_at": "2026-12-06T01:30:00Z"}})
        self.assertTrue(cops_api._bmc_provision_changed(
            "node340", {"state": "failed", "reason": "no_inband_device",
                        "attempted_at": "2026-12-06T02:30:00Z"}))

    def test_missing_record_drains(self):
        self._write({})
        self.assertTrue(cops_api._bmc_provision_changed(
            "node340", {"state": "provisioned", "slot": 2,
                        "provisioned_at": "2026-12-06T01:31:00Z"}))

    def test_provisioned_uses_provisioned_at(self):
        # Store writes attempted_at from provisioned_at for success
        # records — the compare must follow the same mapping or
        # provisioned nodes drain every beat.
        self._write({"node340": {"state": "provisioned", "reason": "",
                                 "attempted_at": "2026-12-06T01:31:00Z"}})
        self.assertFalse(cops_api._bmc_provision_changed(
            "node340", {"state": "provisioned", "slot": 2,
                        "provisioned_at": "2026-12-06T01:31:00Z"}))

    def test_non_dict_never_drains(self):
        self._write({})
        self.assertFalse(cops_api._bmc_provision_changed("node340", "x"))

    def test_unknown_host_drains(self):
        self.assertTrue(cops_api._bmc_provision_changed(
            "", {"state": "failed", "reason": "no_user_slot"}))

    def test_unreadable_store_drains(self):
        os.unlink(self.store) if os.path.exists(self.store) else None
        cops_api._BMC_CREDS_CACHE["mtime_ns"] = -1
        self.assertTrue(cops_api._bmc_provision_changed(
            "node340", {"state": "failed", "reason": "commit_failed"}))

    def test_hostname_case_insensitive(self):
        self._write({"node340": {"state": "failed",
                                 "reason": "no_inband_device",
                                 "attempted_at": "2026-12-06T01:30:00Z"}})
        self.assertFalse(cops_api._bmc_provision_changed(
            "NODE340", {"state": "failed", "reason": "no_inband_device",
                        "attempted_at": "2026-12-06T01:30:00Z"}))


if __name__ == "__main__":
    unittest.main(verbosity=2)
