"""CSR validation, Device CA signing, certificate metadata, and CRL output."""

from __future__ import annotations

import hashlib
import os
import tempfile
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from .settings import Settings


def read_key_password(settings: Settings) -> bytes | None:
    try:
        value = settings.device_ca_key_password_file.read_bytes().strip()
    except OSError:
        return None
    return value or None


def load_device_ca(settings: Settings):
    ca_cert = x509.load_pem_x509_certificate(settings.device_ca_certificate.read_bytes())
    ca_key = serialization.load_pem_private_key(
        settings.device_ca_key.read_bytes(), password=read_key_password(settings)
    )
    if ca_cert.public_key().public_bytes(
        serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
    ) != ca_key.public_key().public_bytes(
        serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
    ):
        raise RuntimeError("Device CA certificate and key do not match")
    return ca_cert, ca_key


def certificate_fingerprint(path: Path) -> tuple[str, str]:
    cert = x509.load_pem_x509_certificate(path.read_bytes())
    raw = cert.fingerprint(hashes.SHA256()).hex().upper()
    return raw, ":".join(raw[i:i + 2] for i in range(0, 64, 2))


def validate_csr(csr_pem: bytes) -> x509.CertificateSigningRequest:
    if not csr_pem or len(csr_pem) > 32768:
        raise ValueError("CSR size is invalid")
    try:
        csr = x509.load_pem_x509_csr(csr_pem)
    except ValueError as exc:
        raise ValueError("CSR is not valid PEM PKCS#10") from exc
    if not csr.is_signature_valid:
        raise ValueError("CSR signature is invalid")
    key = csr.public_key()
    if isinstance(key, rsa.RSAPublicKey):
        if key.key_size < 3072:
            raise ValueError("RSA device keys must be at least 3072 bits")
    elif isinstance(key, ec.EllipticCurvePublicKey):
        if key.key_size < 256:
            raise ValueError("EC device keys must be at least 256 bits")
    else:
        raise ValueError("Only RSA and EC device keys are supported")
    return csr


def sign_device_csr(settings: Settings, csr_pem: bytes) -> dict[str, object]:
    csr = validate_csr(csr_pem)
    ca_cert, ca_key = load_device_ca(settings)
    now = datetime.now(timezone.utc)
    device_id = str(uuid.uuid4())
    subject = x509.Name([
        x509.NameAttribute(NameOID.ORGANIZATION_NAME, "COPS"),
        x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME, "Managed Devices"),
        x509.NameAttribute(NameOID.COMMON_NAME, device_id),
    ])
    serial_number = x509.random_serial_number()
    not_after = now + timedelta(days=settings.device_certificate_lifetime_days)
    key = csr.public_key()
    key_encipherment = isinstance(key, rsa.RSAPublicKey)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(ca_cert.subject)
        .public_key(key)
        .serial_number(serial_number)
        .not_valid_before(now - timedelta(minutes=5))
        .not_valid_after(not_after)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(x509.KeyUsage(
            digital_signature=True, content_commitment=False, key_encipherment=key_encipherment,
            data_encipherment=False, key_agreement=False, key_cert_sign=False,
            crl_sign=False, encipher_only=None, decipher_only=None), critical=True)
        .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CLIENT_AUTH]), critical=True)
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(key), critical=False)
        .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key()), critical=False)
        .add_extension(x509.SubjectAlternativeName([
            x509.UniformResourceIdentifier(f"urn:cops:device:{device_id}")
        ]), critical=False)
        .sign(ca_key, hashes.SHA256())
    )
    fingerprint = cert.fingerprint(hashes.SHA256()).hex().upper()
    return {
        "device_id": device_id,
        "serial": format(serial_number, "X"),
        "fingerprint": fingerprint,
        "subject_dn": cert.subject.rfc4514_string(),
        "issued_at": int(now.timestamp()),
        "expires_at": int(not_after.timestamp()),
        "certificate_pem": cert.public_bytes(serialization.Encoding.PEM).decode("ascii"),
        "device_ca_pem": ca_cert.public_bytes(serialization.Encoding.PEM).decode("ascii"),
    }


def generate_crl(settings: Settings, revoked_rows) -> Path:
    ca_cert, ca_key = load_device_ca(settings)
    now = datetime.now(timezone.utc)
    builder = x509.CertificateRevocationListBuilder().issuer_name(ca_cert.subject)
    builder = builder.last_update(now - timedelta(minutes=1)).next_update(now + timedelta(days=7))
    for row in revoked_rows:
        revoked_at = datetime.fromtimestamp(int(row["revoked_at"] or int(now.timestamp())), timezone.utc)
        revoked = (
            x509.RevokedCertificateBuilder()
            .serial_number(int(row["certificate_serial"], 16))
            .revocation_date(revoked_at)
            .add_extension(x509.CRLReason(x509.ReasonFlags.privilege_withdrawn), critical=False)
            .build()
        )
        builder = builder.add_revoked_certificate(revoked)
    crl = builder.sign(private_key=ca_key, algorithm=hashes.SHA256())
    settings.device_crl.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".device-ca.crl.", dir=str(settings.device_crl.parent))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(crl.public_bytes(serialization.Encoding.PEM))
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temporary, 0o644)
        os.replace(temporary, settings.device_crl)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return settings.device_crl
