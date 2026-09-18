#!/usr/bin/env python3
"""Served-installer sync tests — /cops-agent.sh must never serve a stale
artifact (spec B4/E3).  A REAL bin/cops-api edge listener is spawned on
127.0.0.1 with a temporary COPS_AGENT_REPO_DIR and fixture site.yml:

    publish via bin/cops-repo-publish --installer-only
        -> GET /cops-agent.sh = 200, stamped, parseable shell
    tamper / delete / unstamped the published file
        -> GET = 503 installer_out_of_sync (fail closed)
    missing artifact at startup
        -> the edge republishes itself before first serve
    Host: mgmt-name vs Host: IP render equivalently

Run: python3 tests/test-installer-publish.py
"""

import hashlib
import http.client
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
API = os.path.join(REPO, "bin", "cops-api")
PUBLISH = os.path.join(REPO, "bin", "cops-repo-publish")
SRC = os.path.join(REPO, "packaging", "agent-repo", "install.sh")

SITE_YML = """\
mgmt: edge-fixture
mgmt_priv_domain: priv.test
mgmt_interfaces: "eno1"
mgmt_cidrs: "192.0.2.0/24"
"""


def _free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def _src_sha():
    with open(SRC, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def _bash_parses(body):
    p = subprocess.run(["bash", "-n"], input=body.encode("utf-8"),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return p.returncode == 0


def _http_get(port, path, host=None):
    con = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    hdrs = {"Host": host} if host else {}
    con.request("GET", path, headers=hdrs)
    res = con.getresponse()
    body = res.read().decode("utf-8", "replace")
    con.close()
    return res.status, body


class EdgeFixture:
    """A real cops-api subprocess — edge-only is impossible when a token
    file exists on the host, so the management listener is pinned to a
    second free loopback port (never the real :8000)."""

    def __init__(self, repo_dir):
        self.repo_dir = repo_dir
        self.port = _free_port()
        self.api_port = _free_port()
        env = dict(os.environ)
        env.update({
            "COPS_BASE": REPO,
            "COPS_AGENT_REPO_DIR": repo_dir,
            "COPS_AGENT_EDGE": "127.0.0.1:%d" % self.port,
            "COPS_AGENT_EDGE_TLS": "0",
            "COPS_SITE_YML": os.path.join(repo_dir, "site.yml"),
            "COPS_API_ADDRESS": "127.0.0.1",
            "COPS_API_PORT": str(self.api_port),
        })
        with open(env["COPS_SITE_YML"], "w") as f:
            f.write(SITE_YML)
        self.proc = subprocess.Popen(
            [sys.executable, API], env=env,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            universal_newlines=True)

    def wait_ready(self, timeout=15):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(
                    "cops-api exited %s:\n%s"
                    % (self.proc.returncode, self.proc.stdout.read()))
            try:
                s = socket.create_connection(("127.0.0.1", self.port), 1)
                s.close()
                return
            except OSError:
                time.sleep(0.2)
        raise RuntimeError("edge did not bind within %ss" % timeout)

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()


class TestPublishStamp(unittest.TestCase):
    """cops-repo-publish --installer-only embeds the build identity."""

    def test_installer_stamped_and_parseable(self):
        d = tempfile.mkdtemp(prefix="pub-")
        try:
            p = subprocess.run(
                [sys.executable, PUBLISH, "--installer-only", "--dir", d],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                universal_newlines=True)
            self.assertEqual(p.returncode, 0, p.stderr)
            pub = os.path.join(d, "files", "install.sh")
            self.assertTrue(os.path.isfile(pub))
            self.assertTrue(os.access(pub, os.X_OK))
            with open(pub) as f:
                body = f.read()
            self.assertIn('COPS_INSTALLER_SHA256="%s"' % _src_sha(), body)
            self.assertNotIn("__COPS_INSTALLER_", body)
            self.assertTrue(_bash_parses(body))
        finally:
            shutil.rmtree(d, ignore_errors=True)


class TestServedInstaller(unittest.TestCase):
    """GET /cops-agent.sh through a real edge — the served artifact."""

    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp(prefix="edge-pub-")
        p = subprocess.run(
            [sys.executable, PUBLISH, "--installer-only",
             "--dir", cls.dir],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            universal_newlines=True)
        if p.returncode != 0:
            raise RuntimeError("publish failed: %s" % p.stderr)
        cls.edge = EdgeFixture(cls.dir)
        cls.edge.wait_ready()

    @classmethod
    def tearDownClass(cls):
        cls.edge.stop()
        shutil.rmtree(cls.dir, ignore_errors=True)

    def _get(self, host=None):
        return _http_get(self.edge.port, "/cops-agent.sh", host=host)

    def test_served_is_stamped_build(self):
        status, body = self._get()
        self.assertEqual(status, 200, body[:300])
        self.assertIn('COPS_INSTALLER_SHA256="%s"' % _src_sha(), body)
        self.assertIn('log "installer build ', body)
        # Every placeholder must be rendered — nothing __COPS_* remains.
        self.assertNotIn("__COPS_", body)
        self.assertNotIn("__DEFAULT_SERVER__", body)
        # Served body is parseable bash — no template fragment leaks.
        self.assertTrue(_bash_parses(body))

    def test_served_one_command_contract(self):
        _s, body = self._get()
        # The credential-free path is the primary mode and carries its
        # typed failure taxonomy — never the manual repo-key fallthrough
        # on the curl|bash path.
        self.assertIn("MODE=one_command", body)
        self.assertIn("bootstrap_begin_failed", body)
        self.assertIn("bootstrap_network_denied", body)
        self.assertIn("bootstrap_credentials_unavailable", body)
        # The served script may DESCRIBE the old bug in comments, but the
        # served artifact itself is the current build — verified by the
        # stamp match above.

    def test_host_header_variants_render_equivalently(self):
        port = self.edge.port
        _s1, by_name = self._get(host="fixture-mgmt:%d" % port)
        _s2, by_ip = self._get(host="192.0.2.10:%d" % port)
        self.assertIn('SERVER="${COPS_SERVER:-http://fixture-mgmt:%d}"'
                      % port, by_name)
        self.assertIn('SERVER="${COPS_SERVER:-http://192.0.2.10:%d}"'
                      % port, by_ip)
        # Same build, same parseability — only the fetch-host default
        # differs.
        for b in (by_name, by_ip):
            self.assertIn('COPS_INSTALLER_SHA256="%s"' % _src_sha(), b)
            self.assertTrue(_bash_parses(b))

    def test_unstamped_artifact_refused(self):
        pub = os.path.join(self.dir, "files", "install.sh")
        with open(pub) as f:
            good = f.read()
        try:
            # A hand-placed copy of the raw source (the old deployment
            # model) carries no stamp — refuse it.
            shutil.copyfile(SRC, pub)
            status, body = self._get()
            self.assertEqual(status, 503)
            self.assertIn("installer_out_of_sync", body)
            # A stamped-but-wrong-source artifact is refused too.
            with open(pub, "w") as f:
                f.write(good.replace(_src_sha(),
                                     hashlib.sha256(b"old").hexdigest()))
            status, body = self._get()
            self.assertEqual(status, 503)
            self.assertIn("installer_out_of_sync", body)
        finally:
            with open(pub, "w") as f:
                f.write(good)
        status, _b = self._get()
        self.assertEqual(status, 200)


class TestStartupSelfHeal(unittest.TestCase):
    """B6: an edge that starts with no published installer republishes
    itself — the endpoint never 404s after a code-only deploy."""

    def test_missing_artifact_republished_at_startup(self):
        d = tempfile.mkdtemp(prefix="edge-empty-")
        edge = EdgeFixture(d)
        try:
            edge.wait_ready()
            status, body = _http_get(edge.port, "/cops-agent.sh")
            self.assertEqual(status, 200, body[:300])
            self.assertIn('COPS_INSTALLER_SHA256="%s"' % _src_sha(), body)
        finally:
            edge.stop()
            shutil.rmtree(d, ignore_errors=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
