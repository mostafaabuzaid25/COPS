#!/usr/bin/env python3
"""Security and state-machine tests for certificate onboarding."""

from __future__ import annotations

import re
import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from fastapi.testclient import TestClient

from bootstrap.cops_bootstrap import Settings, create_app


class BootstrapTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="cops-bootstrap-test-")
        root = Path(self.tmp.name)
        self.ca = root / "cops-root-ca.crt"
        self.ca_key = root / "test-only-ca.key"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-keyout", str(self.ca_key), "-out", str(self.ca), "-days", "1",
             "-subj", "/CN=COPS Test Root CA"],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.secret = root / "proxy.secret"
        self.secret.write_text("a" * 64 + "\n", encoding="ascii")
        self.settings = Settings(
            hostname="cops.case.edu",
            database=root / "enrollment.sqlite",
            ca_certificate=self.ca,
            proxy_secret_file=self.secret,
            token_ttl_seconds=900,
            getent_path="/usr/bin/getent",
            brand_name="COPS Secure Access",
        )
        self.app = create_app(self.settings)
        self.client = TestClient(self.app, client=("127.0.0.1", 55000))

    def tearDown(self) -> None:
        self.client.close()
        self.tmp.cleanup()

    def create_enrollment(self) -> str:
        with mock.patch("bootstrap.cops_bootstrap.linux_user_exists", return_value=True):
            response = self.client.post(
                "/setup/validate",
                content="username=testuser",
                headers={"content-type": "application/x-www-form-urlencoded",
                         "user-agent": "Mozilla/5.0 (Windows NT 10.0) Edg/120"},
            )
        self.assertEqual(response.status_code, 200)
        match = re.search(r'name="token" value="([A-Za-z0-9_-]+)"', response.text)
        self.assertIsNotNone(match)
        return match.group(1)

    def row(self):
        con = sqlite3.connect(self.settings.database)
        con.row_factory = sqlite3.Row
        try:
            return con.execute("SELECT * FROM enrollments ORDER BY created_at DESC LIMIT 1").fetchone()
        finally:
            con.close()

    def test_http_pages_never_render_login_credentials(self):
        for path in ("/", "/setup"):
            response = self.client.get(path)
            self.assertEqual(response.status_code, 200)
            body = response.text.lower()
            self.assertNotIn('<label>authenticator code', body)
            self.assertNotIn('type="password"', body)
            self.assertNotIn("cops_login_", body)
            self.assertEqual(response.headers["x-frame-options"], "DENY")
            self.assertIn("default-src 'none'", response.headers["content-security-policy"])

    def test_malicious_username_is_rejected_without_process_execution(self):
        attacks = ["root;id", "$(id)", "../root", "a|cat", "a b", "-root"]
        with mock.patch("bootstrap.cops_bootstrap.subprocess.run") as process:
            for attack in attacks:
                response = self.client.post("/setup/validate", content=f"username={attack}")
                self.assertIn(response.status_code, (400, 429))
            process.assert_not_called()

    def test_unknown_username_has_generic_error(self):
        with mock.patch("bootstrap.cops_bootstrap.linux_user_exists", return_value=False):
            response = self.client.post("/setup/validate", content="username=nosuchperson")
        self.assertEqual(response.status_code, 400)
        self.assertIn("Unable to validate that account", response.text)
        self.assertNotIn("does not exist", response.text)

    def test_token_is_opaque_hashed_and_cannot_authenticate(self):
        token = self.create_enrollment()
        row = self.row()
        self.assertEqual(row["status"], "USER_VERIFIED")
        self.assertNotEqual(row["token_hash"], token)
        self.assertNotIn(token.encode("ascii"), self.settings.database.read_bytes())
        response = self.client.get(
            f"/internal/resolve?token={token}",
            headers={"x-cops-internal-secret": "a" * 64},
        )
        self.assertEqual(response.status_code, 404)
        self.assertFalse(response.json()["verified"])

    def test_ca_download_does_not_verify_tls(self):
        token = self.create_enrollment()
        response = self.client.get(f"/ca/cops-root-ca.crt?token={token}")
        self.assertEqual(response.status_code, 200)
        row = self.row()
        self.assertEqual(row["status"], "CA_DOWNLOADED")
        self.assertIsNotNone(row["ca_downloaded_at"])
        self.assertIsNone(row["tls_verified_at"])

    def test_security_check_requires_trusted_https_proxy(self):
        token = self.create_enrollment()
        response = self.client.get(f"/security-check?token={token}")
        self.assertEqual(response.status_code, 403)
        self.assertEqual(self.row()["status"], "USER_VERIFIED")
        response = self.client.get(
            f"/security-check?token={token}",
            headers={
                "x-cops-proxy-secret": "a" * 64,
                "x-forwarded-proto": "https",
                "x-forwarded-host": "cops.case.edu",
            },
        )
        self.assertEqual(response.status_code, 200)
        self.assertIn("Secure Connection Established", response.text)
        self.assertEqual(self.row()["status"], "TLS_VERIFIED")

    def test_verified_token_only_prefills_then_requires_authentication(self):
        token = self.create_enrollment()
        self.client.get(
            f"/security-check?token={token}",
            headers={"x-cops-proxy-secret": "a" * 64,
                     "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu"},
        )
        response = self.client.get(
            f"/internal/resolve?token={token}",
            headers={"x-cops-internal-secret": "a" * 64},
        )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["username"], "testuser")
        self.assertEqual(self.row()["status"], "AUTH_REQUIRED")
        self.assertIsNone(self.row()["authenticated_at"])

    def test_expired_and_invalid_tokens_are_rejected(self):
        token = self.create_enrollment()
        con = sqlite3.connect(self.settings.database)
        con.execute("UPDATE enrollments SET expires_at=?", (int(time.time()) - 1,))
        con.commit()
        con.close()
        self.assertEqual(self.client.get(f"/setup/enrollment?token={token}").status_code, 404)
        self.assertEqual(self.client.get("/setup/enrollment?token=" + "Z" * 43).status_code, 404)

    def test_private_and_repository_paths_are_not_served(self):
        for path in ("/.env", "/.git/config", "/config/site.yml", "/cops.case.edu.key", "/var/log/messages"):
            self.assertEqual(self.client.get(path).status_code, 404)

    def test_platform_tutorials_and_helper_fingerprint_render(self):
        token = self.create_enrollment()
        for selected_os in ("windows", "macos", "rhel", "ubuntu", "ios", "android"):
            response = self.client.post(
                "/setup/preferences",
                content=f"token={token}&selected_os={selected_os}&browser=firefox",
                follow_redirects=True,
            )
            self.assertEqual(response.status_code, 200)
            self.assertIn("Firefox may use its own CA store", response.text)
        for path in ("Install-COPS-CA.ps1", "install-cops-ca.sh"):
            response = self.client.get(f"/ca/{path}?token={token}")
            self.assertEqual(response.status_code, 200)
            self.assertIn("fingerprint mismatch", response.text.lower())
            self.assertIn("INSTALL", response.text)
            self.assertIn("/api/enrollment/verify", response.text)
            self.assertIn("enrollment_token", response.text)
            self.assertIn("complete_url", response.text.lower())
            self.assertNotIn("--insecure", response.text)
            self.assertNotIn("curl -k ", response.text)
            self.assertNotIn("wget --no-check-certificate", response.text)
            self.assertNotIn("SkipCertificateCheck", response.text)
            self.assertNotIn(" -SkipCertificateCheck", response.text)

    def test_installer_api_requires_https_and_marks_only_tls_verified(self):
        token = self.create_enrollment()
        denied = self.client.post(f"/api/enrollment/verify", data={"enrollment_token": token})
        self.assertEqual(denied.status_code, 403)
        allowed = self.client.post(
            f"/api/enrollment/verify",
            data={"enrollment_token": token},
            headers={"x-cops-proxy-secret": "a" * 64,
                     "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu"},
        )
        self.assertEqual(allowed.status_code, 200)
        body = allowed.json()
        self.assertTrue(body["verified"])
        self.assertIn("complete_url", body)
        self.assertIn("transition_token", body)
        self.assertIn("/enrollment/complete?t=", body["complete_url"])
        self.assertEqual(self.row()["status"], "TLS_VERIFIED")
        self.assertIsNone(self.row()["authenticated_at"])

    def test_post_enrollment_verify_only_creates_one_time_transition_token(self):
        token = self.create_enrollment()
        response = self.client.post(
            "/api/enrollment/verify",
            data={"enrollment_token": token},
            headers={"x-cops-proxy-secret": "a" * 64,
                     "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu"},
        )
        self.assertEqual(response.status_code, 200)
        transition = response.json()["transition_token"]
        # Reusing the same transition token must fail (one-time).
        complete = self.client.get(
            f"/enrollment/complete?t={transition}",
            headers={"x-cops-proxy-secret": "a" * 64,
                     "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu"},
            follow_redirects=False,
        )
        self.assertEqual(complete.status_code, 303)
        self.assertEqual(complete.headers["location"], "https://cops.case.edu/")
        self.assertIn("cops_device_trust", complete.headers.get("set-cookie", ""))
        # Reuse of the transition token is rejected.
        replay = self.client.get(
            f"/enrollment/complete?t={transition}",
            headers={"x-cops-proxy-secret": "a" * 64,
                     "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu"},
        )
        self.assertEqual(replay.status_code, 404)
        # The original enrollment token cannot be used again for verification.
        replay_verify = self.client.post(
            "/api/enrollment/verify",
            data={"enrollment_token": token},
            headers={"x-cops-proxy-secret": "a" * 64,
                     "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu"},
        )
        self.assertEqual(replay_verify.status_code, 403)

    def test_complete_endpoint_requires_https_and_valid_transition_token(self):
        self.create_enrollment()
        no_proxy = self.client.get("/enrollment/complete?t=notavalidtoken")
        self.assertEqual(no_proxy.status_code, 403)
        bad = self.client.get(
            "/enrollment/complete?t=notavalidtoken",
            headers={"x-cops-proxy-secret": "a" * 64,
                     "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu"},
        )
        self.assertEqual(bad.status_code, 404)

    def test_source_ip_spoofing_requires_proxy_secret(self):
        """X-Forwarded-For must not be trusted unless the proxy secret is valid."""
        with mock.patch("bootstrap.cops_bootstrap.linux_user_exists", return_value=True):
            # Without the proxy secret, a forged X-Forwarded-For is ignored.
            self.client.post(
                "/setup/validate",
                content="username=testspoof",
                headers={"x-forwarded-for": "8.8.8.8"},
            )
            row = self.row()
            self.assertEqual(row["source_ip"], "127.0.0.1")

            # With a valid proxy secret, the forwarded address is accepted.
            self.client.post(
                "/setup/validate",
                content="username=testtrusted",
                headers={"x-cops-proxy-secret": "a" * 64,
                         "x-forwarded-for": "9.9.9.9",
                         "x-forwarded-host": "cops.case.edu"},
            )
            con = sqlite3.connect(self.settings.database)
            con.row_factory = sqlite3.Row
            try:
                trusted = con.execute(
                    "SELECT * FROM enrollments WHERE username=?",
                    ("testtrusted",)
                ).fetchone()
            finally:
                con.close()
            self.assertIsNotNone(trusted)
            self.assertEqual(trusted["source_ip"], "9.9.9.9")

    def test_internal_endpoints_reject_non_loopback(self):
        """Internal endpoints must be reachable only from loopback."""
        external = TestClient(self.app, client=("10.0.0.1", 12345))
        self.create_enrollment()
        response = external.get(
            "/internal/status",
            headers={"x-cops-internal-secret": "a" * 64},
        )
        self.assertEqual(response.status_code, 404)

    def test_placeholder_proxy_secret_is_rejected(self):
        """Obvious placeholder proxy secrets must not be accepted as valid."""
        placeholder = self.settings.proxy_secret_file.parent / "placeholder.secret"
        placeholder.write_text("CHANGE-ME-IN-/etc/nginx/cops-proxy-secret", encoding="ascii")
        bad_settings = Settings(
            hostname="cops.case.edu",
            database=self.settings.database,
            ca_certificate=self.settings.ca_certificate,
            proxy_secret_file=placeholder,
            token_ttl_seconds=900,
            getent_path="/usr/bin/getent",
            brand_name="COPS Secure Access",
        )
        bad_app = create_app(bad_settings)
        bad_client = TestClient(bad_app, client=("127.0.0.1", 55000))
        response = bad_client.get(
            "/internal/status",
            headers={"x-cops-internal-secret": "CHANGE-ME-IN-/etc/nginx/cops-proxy-secret"},
        )
        self.assertEqual(response.status_code, 404)


if __name__ == "__main__":
    unittest.main(verbosity=2)
