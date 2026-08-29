#!/usr/bin/env python3
"""Security tests for HTTPS-only COPS mTLS enrollment and device registry."""

from __future__ import annotations

import sqlite3
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
from fastapi.testclient import TestClient

from bootstrap.cops_bootstrap import create_app
from bootstrap.pki import generate_crl
from bootstrap.settings import Settings


def make_ca(common_name: str, key_path: Path, cert_path: Path, password: bytes | None = None):
    key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    now = datetime.now(timezone.utc)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common_name)])
    cert = (
        x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
        .serial_number(x509.random_serial_number()).not_valid_before(now - timedelta(minutes=1))
        .not_valid_after(now + timedelta(days=30))
        .add_extension(x509.BasicConstraints(ca=True, path_length=1), critical=True)
        .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
        .sign(key, hashes.SHA256())
    )
    encryption = serialization.BestAvailableEncryption(password) if password else serialization.NoEncryption()
    key_path.write_bytes(key.private_bytes(serialization.Encoding.PEM,
                                           serialization.PrivateFormat.PKCS8, encryption))
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    return key, cert


def make_csr(bits: int = 3072):
    key = rsa.generate_private_key(public_exponent=65537, key_size=bits)
    csr = (
        x509.CertificateSigningRequestBuilder()
        .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Local Test Device")]))
        .sign(key, hashes.SHA256())
    )
    return key, csr.public_bytes(serialization.Encoding.PEM)


class BootstrapTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="cops-mtls-test-")
        root = Path(self.tmp.name)
        self.password = b"test-device-ca-password"
        self.server_key, self.server_ca = make_ca(
            "COPS Test Server Root", root / "server-ca.key", root / "server-ca.crt")
        self.device_key, self.device_ca = make_ca(
            "COPS Test Device CA", root / "device-ca.key", root / "device-ca.crt", self.password)
        (root / "device-ca-password").write_bytes(self.password + b"\n")
        (root / "proxy.secret").write_text("p" * 64 + "\n", encoding="ascii")
        helper = root / "authorize"
        helper.write_text("#!/bin/sh\nexit 1\n", encoding="ascii")
        helper.chmod(0o700)
        self.settings = Settings(
            hostname="cops.case.edu", enrollment_hostname="cops.case.edu",
            database=root / "devices.sqlite",
            server_ca_certificate=root / "server-ca.crt",
            device_ca_certificate=root / "device-ca.crt",
            device_ca_key=root / "device-ca.key",
            device_ca_key_password_file=root / "device-ca-password",
            device_crl=root / "device-ca.crl",
            proxy_secret_file=root / "proxy.secret", authorization_helper=helper,
            token_ttl_seconds=900, device_certificate_lifetime_days=30, mtls_mode="audit")
        self.app = create_app(self.settings)
        self.client = TestClient(self.app, base_url="https://cops.case.edu",
                                 client=("127.0.0.1", 55000))
        self.proxy_headers = {
            "x-cops-proxy-secret": "p" * 64,
            "x-forwarded-proto": "https", "x-forwarded-host": "cops.case.edu",
            "x-forwarded-for": "192.0.2.55",
        }

    def tearDown(self) -> None:
        self.client.close()
        self.tmp.cleanup()

    def request_authorization(self) -> str:
        with mock.patch("bootstrap.cops_bootstrap.run_authorization_helper", return_value=True):
            response = self.client.post(
                "/enroll/authorize", headers=self.proxy_headers,
                content="username=testuser&code=AAAAAAAA-BBBBBBBB-CCCCCCCC-DDDDDDDD&selected_os=windows&browser=edge")
        self.assertEqual(response.status_code, 200)
        token = self.client.cookies.get("cops_device_enrollment")
        self.assertRegex(token, r"^[A-Za-z0-9_-]{40,64}$")
        self.assertNotIn(token, response.text)
        return token

    def issue(self, token: str, bits: int = 3072):
        key, csr = make_csr(bits)
        headers = dict(self.proxy_headers)
        headers.update({"authorization": f"Bearer {token}", "content-type": "application/pkcs10"})
        return key, self.client.post("/enroll/api/issue", headers=headers, content=csr)

    def test_enrollment_is_https_proxy_only_and_has_no_login_fields(self):
        forged = self.client.get(
            "/enroll", headers={"x-cops-client-verify": "SUCCESS", "x-cops-client-serial": "A1"})
        self.assertEqual(forged.status_code, 404)
        page = self.client.get("/enroll", headers=self.proxy_headers)
        self.assertEqual(page.status_code, 200)
        body = page.text.lower()
        self.assertNotIn('type="password"', body)
        self.assertNotIn("cops_login_", body)
        self.assertIn("mutual tls", body)
        self.assertEqual(page.headers["x-frame-options"], "DENY")

    def test_username_request_is_generic_and_shell_safe(self):
        attacks = ["root;id", "$(id)", "../root", "a|cat", "a b", "-root"]
        with mock.patch("bootstrap.cops_bootstrap.run_authorization_helper") as helper:
            for value in attacks:
                response = self.client.post(
                    "/enroll/request", headers=self.proxy_headers,
                    content=f"username={value}&selected_os=linux&browser=firefox")
                self.assertEqual(response.status_code, 200)
                self.assertIn("Enter the one-time code", response.text)
            helper.assert_not_called()

    def test_authorization_token_is_hashed_httponly_and_single_use(self):
        token = self.request_authorization()
        self.assertNotIn(token.encode("ascii"), self.settings.database.read_bytes())
        cookie = next(cookie for cookie in self.client.cookies.jar if cookie.name == "cops_device_enrollment")
        self.assertTrue(cookie.secure)
        key, issued = self.issue(token)
        self.assertEqual(issued.status_code, 200)
        reused_key, reused = self.issue(token)
        self.assertEqual(reused.status_code, 403)
        con = sqlite3.connect(self.settings.database)
        status = con.execute("SELECT status FROM enrollment_authorizations").fetchone()[0]
        con.close()
        self.assertEqual(status, "USED")

    def test_expired_authorization_is_rejected(self):
        token = self.request_authorization()
        con = sqlite3.connect(self.settings.database)
        con.execute("UPDATE enrollment_authorizations SET expires_at=?", (int(time.time()) - 1,))
        con.commit(); con.close()
        key, response = self.issue(token)
        self.assertEqual(response.status_code, 403)

    def test_csr_signing_uses_local_public_key_and_client_auth_only(self):
        token = self.request_authorization()
        local_key, response = self.issue(token)
        self.assertEqual(response.status_code, 200)
        data = response.json()
        cert = x509.load_pem_x509_certificate(data["certificate_pem"].encode("ascii"))
        self.device_ca.public_key().verify(
            cert.signature, cert.tbs_certificate_bytes, padding.PKCS1v15(), cert.signature_hash_algorithm)
        self.assertEqual(
            cert.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo),
            local_key.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo))
        eku = cert.extensions.get_extension_for_class(x509.ExtendedKeyUsage).value
        self.assertEqual(list(eku), [ExtendedKeyUsageOID.CLIENT_AUTH])
        self.assertFalse(cert.extensions.get_extension_for_class(x509.BasicConstraints).value.ca)
        self.assertNotIn("PRIVATE KEY", response.text)
        self.assertNotIn("PRIVATE KEY", self.settings.database.read_text(encoding="latin1"))

    def test_weak_or_malformed_csr_is_rejected_and_consumes_authorization(self):
        token = self.request_authorization()
        key, response = self.issue(token, bits=2048)
        self.assertEqual(response.status_code, 400)
        key2, retry = self.issue(token)
        self.assertEqual(retry.status_code, 403)

    def test_valid_mtls_device_verifies_but_does_not_create_user_session(self):
        token = self.request_authorization()
        key, issued = self.issue(token)
        serial = issued.json()["certificate_serial"]
        headers = dict(self.proxy_headers)
        headers.update({"x-cops-client-verify": "SUCCESS", "x-cops-client-serial": serial})
        verified = self.client.post("/enroll/api/verify", headers=headers)
        self.assertEqual(verified.status_code, 200)
        self.assertTrue(verified.json()["verified"])
        con = sqlite3.connect(self.settings.database)
        row = con.execute("SELECT status,last_seen,associated_username FROM devices").fetchone()
        tables = {item[0] for item in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        con.close()
        self.assertEqual(row[0], "ACTIVE")
        self.assertIsNotNone(row[1])
        self.assertEqual(row[2], "testuser")
        self.assertNotIn("auth_sessions", tables)

    def test_missing_unknown_expired_disabled_and_revoked_device_are_blocked(self):
        self.assertEqual(self.client.post("/enroll/api/verify", headers=self.proxy_headers).status_code, 403)
        unknown = dict(self.proxy_headers)
        unknown.update({"x-cops-client-verify": "SUCCESS", "x-cops-client-serial": "ABCDEF"})
        self.assertEqual(self.client.post("/enroll/api/verify", headers=unknown).status_code, 403)
        for state in ("DISABLED", "REVOKED"):
            token = self.request_authorization(); key, issued = self.issue(token)
            self.app.state.store.set_device_status(issued.json()["device_id"], state, "test-admin", "unit test")
            headers = dict(self.proxy_headers)
            headers.update({"x-cops-client-verify": "SUCCESS",
                            "x-cops-client-serial": issued.json()["certificate_serial"]})
            self.assertEqual(self.client.post("/enroll/api/verify", headers=headers).status_code, 403)
        token = self.request_authorization(); key, issued = self.issue(token)
        serial = issued.json()["certificate_serial"]
        con = sqlite3.connect(self.settings.database)
        con.execute("UPDATE devices SET expires_at=? WHERE certificate_serial=?", (int(time.time()) - 1, serial))
        con.commit(); con.close()
        headers = dict(self.proxy_headers)
        headers.update({"x-cops-client-verify": "SUCCESS", "x-cops-client-serial": serial})
        self.assertEqual(self.client.post("/enroll/api/verify", headers=headers).status_code, 403)

    def test_packages_generate_keys_locally_and_never_disable_tls(self):
        self.request_authorization()
        for path in ("/enroll/package/windows.ps1", "/enroll/package/unix.sh"):
            response = self.client.get(path, headers=self.proxy_headers)
            self.assertEqual(response.status_code, 200)
            self.assertIn("/enroll/api/issue", response.text)
            self.assertIn("/enroll/api/verify", response.text)
            self.assertNotIn("--insecure", response.text)
            self.assertNotIn("curl -k", response.text)
            self.assertNotIn("curl --insecure", response.text)
            self.assertNotIn("PRIVATE KEY-----", response.text)
        self.assertIn("Exportable=FALSE", self.client.get(
            "/enroll/package/windows.ps1", headers=self.proxy_headers).text)
        self.assertIn("openssl genpkey", self.client.get(
            "/enroll/package/unix.sh", headers=self.proxy_headers).text)

    def test_only_public_ca_material_is_downloadable(self):
        for path in ("/ca/server-root-ca.crt", "/ca/device-ca.crt"):
            response = self.client.get(path, headers=self.proxy_headers)
            self.assertEqual(response.status_code, 200)
            self.assertIn("BEGIN CERTIFICATE", response.text)
            self.assertNotIn("PRIVATE KEY", response.text)
        for path in ("/ca/device-ca.key", "/.env", "/.git/config", "/config/site.yml"):
            self.assertEqual(self.client.get(path, headers=self.proxy_headers).status_code, 404)

    def test_revocation_generates_real_crl_and_is_irreversible(self):
        token = self.request_authorization(); key, issued = self.issue(token)
        device_id = issued.json()["device_id"]
        serial = int(issued.json()["certificate_serial"], 16)
        self.app.state.store.set_device_status(device_id, "REVOKED", "test-admin", "lost device")
        generate_crl(self.settings, self.app.state.store.revoked_devices())
        crl = x509.load_pem_x509_crl(self.settings.device_crl.read_bytes())
        self.assertIn(serial, [entry.serial_number for entry in crl])
        with self.assertRaises(ValueError):
            self.app.state.store.set_device_status(device_id, "ACTIVE", "test-admin", "unsafe restore")

    def test_nginx_template_redirects_http_and_overwrites_mtls_headers(self):
        nginx = (Path(__file__).parents[2] / "deploy/nginx/cops-ssl.conf").read_text(encoding="utf-8")
        self.assertRegex(nginx, r"listen 80;[\s\S]+return 308 https://\$host\$request_uri;")
        self.assertIn("ssl_verify_client optional;", nginx)
        self.assertIn("ssl_client_certificate", nginx)
        self.assertIn("ssl_crl", nginx)
        for header in ("X-COPS-Client-Verify", "X-COPS-Client-DN", "X-COPS-Client-Serial"):
            self.assertIn(f"proxy_set_header {header}", nginx)
        self.assertNotIn("listen 3838", nginx)
        service = (Path(__file__).parents[2] / "deploy/systemd/cops-hpc-ops-shiny.service").read_text(encoding="utf-8")
        self.assertIn("COPS_SHINY_HOST", service)


if __name__ == "__main__":
    unittest.main(verbosity=2)
