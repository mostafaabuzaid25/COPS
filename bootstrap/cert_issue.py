"""Issue a per-user COPS device certificate and stage it for download."""

from __future__ import annotations

import argparse
import json
import os
import secrets
import sqlite3
import sys
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID, ExtendedKeyUsageOID

from .pki import load_device_ca
from .settings import Settings


def make_install_code() -> str:
    return secrets.token_hex(4).upper()


def issue_cert(settings: Settings, username: str, install_code: str) -> tuple[str, str]:
    ca_cert, ca_key = load_device_ca(settings)
    now = datetime.now(timezone.utc)
    not_after = now + timedelta(days=settings.device_certificate_lifetime_days)

    private_key = ec.generate_private_key(ec.SECP256R1())

    csr = (
        x509.CertificateSigningRequestBuilder()
        .subject_name(
            x509.Name(
                [
                    x509.NameAttribute(NameOID.ORGANIZATION_NAME, "COPS"),
                    x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME, "Managed Devices"),
                    x509.NameAttribute(NameOID.COMMON_NAME, install_code),
                ]
            )
        )
        .sign(private_key, hashes.SHA256())
    )

    cert = (
        x509.CertificateBuilder()
        .subject_name(csr.subject)
        .issuer_name(ca_cert.subject)
        .public_key(csr.public_key())
        .serial_number(int(install_code, 16))
        .not_valid_before(now - timedelta(minutes=5))
        .not_valid_after(not_after)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=False,
                crl_sign=False,
                encipher_only=None,
                decipher_only=None,
            ),
            critical=True,
        )
        .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CLIENT_AUTH]), critical=True)
        .add_extension(x509.SubjectAlternativeName([x509.UniformResourceIdentifier(f"urn:cops:user:{username}")]), critical=False)
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(csr.public_key()), critical=False)
        .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key()), critical=False)
        .sign(ca_key, hashes.SHA256())
    )

    cert_pem = cert.public_bytes(serialization.Encoding.PEM).decode("ascii")
    key_pem = private_key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    ).decode("ascii")
    ca_pem = ca_cert.public_bytes(serialization.Encoding.PEM).decode("ascii")

    return cert_pem, key_pem, ca_pem, cert


def register_and_stage(settings: Settings, username: str, download_code: str) -> dict:
    install_code = make_install_code()
    cert_pem, key_pem, ca_pem, cert = issue_cert(settings, username, install_code)

    device_id = str(uuid.uuid4())
    issued_at = int(datetime.now(timezone.utc).timestamp())
    expires_at = issued_at + (settings.device_certificate_lifetime_days * 86400)
    fingerprint = cert.fingerprint(hashes.SHA256()).hex().upper()
    subject_dn = cert.subject.rfc4514_string()

    # Stage bundle for download
    app_dir = Path(os.getcwd())
    download_dir = app_dir / "www" / "cert-downloads"
    download_dir.mkdir(parents=True, exist_ok=True)
    bundle_path = download_dir / f"{download_code}.cert"
    bundle_path.write_text(f"{cert_pem}\n{key_pem}\n{ca_pem}", encoding="ascii")
    os.chmod(bundle_path, 0o644)

    # Register in the device database as PENDING
    db_path = settings.database
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(db_path)
    try:
        conn.execute(
            "INSERT OR REPLACE INTO devices "
            "(device_id, certificate_serial, certificate_fingerprint, associated_username, "
            "subject_dn, issued_at, expires_at, last_seen, status, revoked_at, revocation_reason, disabled_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, NULL, 'PENDING', NULL, NULL, NULL)",
            (device_id, install_code, fingerprint, username, subject_dn, issued_at, expires_at),
        )
        conn.commit()
    finally:
        conn.close()

    return {
        "device_id": device_id,
        "download_code": download_code,
        "install_code": install_code,
        "fingerprint": fingerprint,
        "subject_dn": subject_dn,
        "issued_at": issued_at,
        "expires_at": expires_at,
        "bundle_path": str(bundle_path),
        "username": username,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Issue a per-user COPS device certificate")
    parser.add_argument("username")
    parser.add_argument("download_code")
    args = parser.parse_args()

    try:
        settings = Settings.from_env()
        result = register_and_stage(settings, args.username, args.download_code)
        json.dump(result, sys.stdout)
        sys.stdout.write("\n")
        return 0
    except Exception as exc:
        error = {"error": f"Certificate issue failed: {exc}"}
        json.dump(error, sys.stderr)
        sys.stderr.write("\n")
        return 1


if __name__ == "__main__":
    sys.exit(main())
