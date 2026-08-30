#!/usr/bin/env python3
"""One-time, fail-safe initialization of separate COPS Server and Device PKI."""

from __future__ import annotations

import argparse
import os
import secrets
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from .pki import generate_crl
from .settings import Settings
from .storage import DeviceStore


def write_new(path: Path, value: bytes, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(value)
            handle.flush()
            os.fsync(handle.fileno())
    except Exception:
        try:
            path.unlink()
        except OSError:
            pass
        raise


def name(common_name: str, unit: str) -> x509.Name:
    return x509.Name([
        x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Case Western Reserve University"),
        x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME, unit),
        x509.NameAttribute(NameOID.COMMON_NAME, common_name),
    ])


def create_ca(common_name: str, unit: str, password: bytes):
    now = datetime.now(timezone.utc)
    key = rsa.generate_private_key(public_exponent=65537, key_size=4096)
    subject = name(common_name, unit)
    cert = (
        x509.CertificateBuilder().subject_name(subject).issuer_name(subject)
        .public_key(key.public_key()).serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(minutes=5)).not_valid_after(now + timedelta(days=3650))
        .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
        .add_extension(x509.KeyUsage(digital_signature=False, content_commitment=False,
            key_encipherment=False, data_encipherment=False, key_agreement=False,
            key_cert_sign=True, crl_sign=True, encipher_only=None, decipher_only=None), critical=True)
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False)
        .sign(key, hashes.SHA256())
    )
    key_pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                serialization.BestAvailableEncryption(password))
    return key, cert, key_pem


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Initialize COPS PKI without overwriting existing material")
    parser.add_argument("--initialize", action="store_true", required=True)
    args = parser.parse_args(argv)
    settings = Settings.from_env()
    server_cert = Path(os.getenv("SERVER_CERT", f"/var/lib/cops-pki/server/{settings.hostname}.crt"))
    server_key = Path(os.getenv("SERVER_KEY", f"/var/lib/cops-pki/server/{settings.hostname}.key"))
    server_ca_key = Path(os.getenv("SERVER_CA_KEY", "/var/lib/cops-pki/private/cops-server-root-ca.key"))
    server_ca_password = Path(os.getenv("SERVER_CA_KEY_PASSWORD_FILE", "/etc/cops/server-ca-passphrase"))
    targets = [settings.server_ca_certificate, server_ca_key, server_ca_password,
               server_cert, server_key, settings.device_ca_certificate,
               settings.device_ca_key, settings.device_ca_key_password_file]
    existing = [str(path) for path in targets if path.exists()]
    if existing:
        print("Refusing to overwrite existing PKI material:\n" + "\n".join(existing), file=sys.stderr)
        return 2

    server_password = secrets.token_urlsafe(48).encode("ascii")
    device_password = secrets.token_urlsafe(48).encode("ascii")
    server_ca_private, server_ca, server_ca_pem = create_ca(
        "COPS Server Root CA", "RCCI Server PKI", server_password)
    device_ca_private, device_ca, device_ca_pem = create_ca(
        "COPS Device CA", "RCCI Device PKI", device_password)
    now = datetime.now(timezone.utc)
    leaf_key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    leaf = (
        x509.CertificateBuilder().subject_name(name(settings.hostname, "RCCI COPS"))
        .issuer_name(server_ca.subject).public_key(leaf_key.public_key())
        .serial_number(x509.random_serial_number()).not_valid_before(now - timedelta(minutes=5))
        .not_valid_after(now + timedelta(days=397))
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(x509.SubjectAlternativeName([x509.DNSName(settings.hostname)]), critical=False)
        .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=True)
        .add_extension(x509.KeyUsage(digital_signature=True, content_commitment=False,
            key_encipherment=True, data_encipherment=False, key_agreement=False,
            key_cert_sign=False, crl_sign=False, encipher_only=None, decipher_only=None), critical=True)
        .sign(server_ca_private, hashes.SHA256())
    )

    write_new(server_ca_password, server_password + b"\n", 0o600)
    write_new(settings.device_ca_key_password_file, device_password + b"\n", 0o600)
    write_new(server_ca_key, server_ca_pem, 0o600)
    write_new(settings.device_ca_key, device_ca_pem, 0o600)
    write_new(settings.server_ca_certificate, server_ca.public_bytes(serialization.Encoding.PEM), 0o644)
    write_new(settings.device_ca_certificate, device_ca.public_bytes(serialization.Encoding.PEM), 0o644)
    write_new(server_key, leaf_key.private_bytes(serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8, serialization.NoEncryption()), 0o600)
    write_new(server_cert, leaf.public_bytes(serialization.Encoding.PEM) +
              server_ca.public_bytes(serialization.Encoding.PEM), 0o644)
    store = DeviceStore(settings.database, settings.token_ttl_seconds)
    generate_crl(settings, store.revoked_devices())
    print("COPS Server CA, server certificate, Device CA, and empty CRL initialized.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
