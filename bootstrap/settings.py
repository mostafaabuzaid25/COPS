"""Validated runtime configuration for the HTTPS-only mTLS enrollment service."""

from __future__ import annotations

import os
import re
from dataclasses import dataclass
from pathlib import Path


HOST_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$")


@dataclass(frozen=True)
class Settings:
    hostname: str
    enrollment_hostname: str
    database: Path
    server_ca_certificate: Path
    device_ca_certificate: Path
    device_ca_key: Path
    device_ca_key_password_file: Path
    device_crl: Path
    proxy_secret_file: Path
    authorization_helper: Path
    token_ttl_seconds: int
    device_certificate_lifetime_days: int
    mtls_mode: str

    @classmethod
    def from_env(cls) -> "Settings":
        hostname = os.getenv("COPS_HOSTNAME", os.getenv("COPS_TLS_HOSTNAME", "cops.example.edu")).strip().lower()
        enrollment_hostname = os.getenv("COPS_ENROLLMENT_HOSTNAME", hostname).strip().lower()
        if not HOST_RE.fullmatch(hostname) or not HOST_RE.fullmatch(enrollment_hostname):
            raise RuntimeError("COPS hostname configuration is invalid")
        ttl = int(os.getenv("ENROLLMENT_TOKEN_LIFETIME", os.getenv("COPS_ENROLLMENT_TTL_SECONDS", "900")))
        lifetime = int(os.getenv("DEVICE_CERT_LIFETIME", "90"))
        mode = os.getenv("MTLS_MODE", "audit").strip().lower()
        if ttl < 300 or ttl > 3600:
            raise RuntimeError("ENROLLMENT_TOKEN_LIFETIME must be 300..3600 seconds")
        if lifetime < 1 or lifetime > 397:
            raise RuntimeError("DEVICE_CERT_LIFETIME must be 1..397 days")
        if mode not in {"disabled", "audit", "optional", "enforced"}:
            raise RuntimeError("MTLS_MODE must be disabled, audit, optional, or enforced")
        return cls(
            hostname=hostname,
            enrollment_hostname=enrollment_hostname,
            database=Path(os.getenv("DEVICE_REGISTRY", "/var/lib/cops-device-enrollment/devices.sqlite")),
            server_ca_certificate=Path(os.getenv("SERVER_CA_CERT", "/var/lib/cops-pki/public/cops-server-root-ca.crt")),
            device_ca_certificate=Path(os.getenv("DEVICE_CA_CERT", "/var/lib/cops-pki/public/cops-device-ca.crt")),
            device_ca_key=Path(os.getenv("DEVICE_CA_KEY", "/var/lib/cops-pki/private/cops-device-ca.key")),
            device_ca_key_password_file=Path(os.getenv("DEVICE_CA_KEY_PASSWORD_FILE", "/etc/cops/device-ca-passphrase")),
            device_crl=Path(os.getenv("DEVICE_CRL", "/var/lib/cops-pki/public/cops-device-ca.crl")),
            proxy_secret_file=Path(os.getenv("COPS_PROXY_SECRET_FILE", os.getenv("COPS_BOOTSTRAP_PROXY_SECRET_FILE", "/etc/cops/proxy.secret"))),
            authorization_helper=Path(os.getenv("COPS_DEVICE_AUTH_HELPER", "/opt/COPS/bin/cops-device-authorize")),
            token_ttl_seconds=ttl,
            device_certificate_lifetime_days=lifetime,
            mtls_mode=mode,
        )
