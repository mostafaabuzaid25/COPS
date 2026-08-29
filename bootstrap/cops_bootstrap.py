#!/usr/bin/env python3
"""Limited HTTP certificate onboarding service for COPS.

This service intentionally knows nothing about COPS operational data or user
credentials.  It performs one read-only Linux identity lookup, serves the
public root CA and installation guidance, and records short-lived enrollment
state.  The opaque enrollment token is stored only as a SHA-256 digest.
"""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import html
import ipaddress
import json
import logging
import os
import re
import secrets
import sqlite3
import ssl
import subprocess
import time
import uuid
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Iterator
from urllib.parse import parse_qs, quote

from fastapi import FastAPI, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, PlainTextResponse, RedirectResponse, Response


LOG = logging.getLogger("cops-bootstrap")
USERNAME_RE = re.compile(r"^[a-z_][a-z0-9_.-]{0,30}[a-z0-9_$]$|^[a-z_]$")
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{40,64}$")
TRANSITION_TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{40,64}$")
DEVICE_TRUST_RE = re.compile(r"^[A-Za-z0-9_-]{40,64}$")
STATE_ORDER = {
    "NEW": 0,
    "USER_VERIFIED": 1,
    "CA_DOWNLOADED": 2,
    "CA_INSTALLED": 3,
    "TLS_VERIFIED": 4,
    "DEVICE_VERIFIED": 4,
    "AUTH_REQUIRED": 5,
    "AUTHENTICATED": 6,
}
OS_OPTIONS = {
    "windows": "Windows",
    "macos": "macOS",
    "rhel": "RHEL / Rocky / AlmaLinux",
    "ubuntu": "Ubuntu / Debian",
    "linux": "Other Linux",
    "ios": "iOS / iPadOS",
    "android": "Android",
}
BROWSER_OPTIONS = {
    "edge": "Microsoft Edge",
    "chrome": "Google Chrome",
    "firefox": "Mozilla Firefox",
    "safari": "Safari",
    "other": "Other browser",
}


@dataclass(frozen=True)
class Settings:
    hostname: str
    database: Path
    ca_certificate: Path
    proxy_secret_file: Path
    token_ttl_seconds: int
    getent_path: str
    brand_name: str

    @classmethod
    def from_env(cls) -> "Settings":
        hostname = os.getenv("COPS_TLS_HOSTNAME", "cops.case.edu").strip().lower()
        if not re.fullmatch(r"[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?", hostname):
            raise RuntimeError("COPS_TLS_HOSTNAME is invalid")
        ttl = int(os.getenv("COPS_ENROLLMENT_TTL_SECONDS", "900"))
        if ttl < 300 or ttl > 3600:
            raise RuntimeError("COPS_ENROLLMENT_TTL_SECONDS must be 300..3600")
        return cls(
            hostname=hostname,
            database=Path(os.getenv("COPS_ENROLLMENT_DB", "/var/lib/cops-bootstrap/enrollment.sqlite")),
            ca_certificate=Path(os.getenv("COPS_PUBLIC_CA_CERT", "/var/lib/cops-pki/public/cops-root-ca.crt")),
            proxy_secret_file=Path(os.getenv("COPS_BOOTSTRAP_PROXY_SECRET_FILE", "/etc/cops/bootstrap-proxy.secret")),
            token_ttl_seconds=ttl,
            getent_path=os.getenv("COPS_GETENT_PATH", "/usr/bin/getent"),
            brand_name=os.getenv("COPS_BOOTSTRAP_BRAND", "COPS Secure Access"),
        )


class EnrollmentStore:
    def __init__(self, settings: Settings):
        self.settings = settings
        self.settings.database.parent.mkdir(parents=True, exist_ok=True)
        self.init_schema()

    @contextmanager
    def connect(self) -> Iterator[sqlite3.Connection]:
        con = sqlite3.connect(str(self.settings.database), timeout=5)
        con.row_factory = sqlite3.Row
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA busy_timeout=5000")
        try:
            yield con
            con.commit()
        finally:
            con.close()

    def init_schema(self) -> None:
        with self.connect() as con:
            con.executescript(
                """
                CREATE TABLE IF NOT EXISTS enrollments (
                  enrollment_id TEXT PRIMARY KEY,
                  token_hash TEXT NOT NULL UNIQUE,
                  username TEXT NOT NULL,
                  created_at INTEGER NOT NULL,
                  expires_at INTEGER NOT NULL,
                  detected_os TEXT NOT NULL,
                  detected_browser TEXT NOT NULL,
                  ca_downloaded_at INTEGER,
                  tls_verified_at INTEGER,
                  authenticated_at INTEGER,
                  source_ip TEXT,
                  status TEXT NOT NULL,
                  last_seen_at INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_enrollments_expiry
                  ON enrollments(expires_at, status);
                CREATE TABLE IF NOT EXISTS enrollment_events (
                  event_id INTEGER PRIMARY KEY AUTOINCREMENT,
                  enrollment_id TEXT,
                  username TEXT,
                  event_type TEXT NOT NULL,
                  event_at INTEGER NOT NULL,
                  source_ip TEXT,
                  detail TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_enrollment_events_time
                  ON enrollment_events(event_at DESC);
                CREATE TABLE IF NOT EXISTS rate_limit_attempts (
                  attempt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                  key_hash TEXT NOT NULL,
                  event_type TEXT NOT NULL,
                  attempted_at INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_rate_limit_window
                  ON rate_limit_attempts(event_type, key_hash, attempted_at);

                -- One-time browser handoff tokens.  Never logged, single-use,
                -- short-lived.  Consumption creates a device_trust record.
                CREATE TABLE IF NOT EXISTS transitions (
                  transition_id TEXT PRIMARY KEY,
                  token_hash TEXT NOT NULL UNIQUE,
                  enrollment_id TEXT NOT NULL,
                  username TEXT NOT NULL,
                  created_at INTEGER NOT NULL,
                  expires_at INTEGER NOT NULL,
                  consumed_at INTEGER,
                  consumed_by_ip TEXT,
                  source_ip TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_transitions_token
                  ON transitions(token_hash);
                CREATE INDEX IF NOT EXISTS idx_transitions_expiry
                  ON transitions(expires_at);

                -- Long-lived device trust tokens (HttpOnly Secure cookies).
                CREATE TABLE IF NOT EXISTS device_trust (
                  trust_id TEXT PRIMARY KEY,
                  token_hash TEXT NOT NULL UNIQUE,
                  enrollment_id TEXT,
                  username TEXT,
                  created_at INTEGER NOT NULL,
                  expires_at INTEGER NOT NULL,
                  last_seen_at INTEGER NOT NULL,
                  source_ip TEXT,
                  status TEXT NOT NULL DEFAULT 'ACTIVE',
                  revoked_at INTEGER
                );
                CREATE INDEX IF NOT EXISTS idx_device_trust_token
                  ON device_trust(token_hash);
                CREATE INDEX IF NOT EXISTS idx_device_trust_user
                  ON device_trust(username, status);
                """
            )
            # Safe migrations for existing enrollment tables.
            for column, coltype in [
                ("installer_downloaded_at", "INTEGER"),
                ("device_verified_at", "INTEGER"),
                ("completed_at", "INTEGER"),
                ("revoked_at", "INTEGER"),
                ("failure_count", "INTEGER NOT NULL DEFAULT 0"),
            ]:
                try:
                    con.execute(f"ALTER TABLE enrollments ADD COLUMN {column} {coltype}")
                except sqlite3.OperationalError:
                    pass

    @staticmethod
    def token_hash(token: str) -> str:
        return hashlib.sha256(token.encode("ascii", "strict")).hexdigest()

    def event(self, event_type: str, source_ip: str = "", enrollment_id: str | None = None,
              username: str | None = None, detail: str = "") -> None:
        # Details are fixed server-generated labels only. Tokens and credentials
        # must never be passed here.
        with self.connect() as con:
            con.execute(
                "INSERT INTO enrollment_events "
                "(enrollment_id, username, event_type, event_at, source_ip, detail) "
                "VALUES (?, ?, ?, ?, ?, ?)",
                (enrollment_id, username, event_type, int(time.time()), source_ip[:64], detail[:160]),
            )
        LOG.info("security_event=%s enrollment_id=%s username=%s source_ip=%s detail=%s",
                 event_type, enrollment_id or "-", username or "-", source_ip or "-", detail or "-")

    def rate_allowed(self, event_type: str, key: str, limit: int, window_seconds: int) -> bool:
        now = int(time.time())
        key_hash = hashlib.sha256(key.encode("utf-8", "replace")).hexdigest()
        with self.connect() as con:
            con.execute("DELETE FROM rate_limit_attempts WHERE attempted_at < ?", (now - 86400,))
            count = con.execute(
                "SELECT COUNT(*) FROM rate_limit_attempts "
                "WHERE event_type=? AND key_hash=? AND attempted_at>=?",
                (event_type, key_hash, now - window_seconds),
            ).fetchone()[0]
            if count >= limit:
                return False
            con.execute(
                "INSERT INTO rate_limit_attempts (key_hash, event_type, attempted_at) VALUES (?, ?, ?)",
                (key_hash, event_type, now),
            )
        return True

    def create(self, username: str, detected_os: str, detected_browser: str, source_ip: str) -> tuple[str, sqlite3.Row]:
        token = secrets.token_urlsafe(32)
        enrollment_id = str(uuid.uuid4())
        now = int(time.time())
        with self.connect() as con:
            con.execute(
                "INSERT INTO enrollments "
                "(enrollment_id, token_hash, username, created_at, expires_at, "
                "detected_os, detected_browser, source_ip, status, last_seen_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'USER_VERIFIED', ?)",
                (enrollment_id, self.token_hash(token), username, now,
                 now + self.settings.token_ttl_seconds, detected_os, detected_browser,
                 source_ip[:64], now),
            )
            row = con.execute("SELECT * FROM enrollments WHERE enrollment_id=?", (enrollment_id,)).fetchone()
        self.event("enrollment_created", source_ip, enrollment_id, username)
        return token, row

    def get(self, token: str, source_ip: str = "", log_failure: bool = True) -> sqlite3.Row | None:
        if not isinstance(token, str) or not TOKEN_RE.fullmatch(token):
            if log_failure:
                self.event("invalid_token", source_ip, detail="format")
            return None
        now = int(time.time())
        expired_event: tuple[str, str] | None = None
        with self.connect() as con:
            row = con.execute(
                "SELECT * FROM enrollments WHERE token_hash=?",
                (self.token_hash(token),),
            ).fetchone()
            if row is None:
                if log_failure:
                    self.event("invalid_token", source_ip, detail="not_found")
                return None
            if int(row["expires_at"]) < now and row["status"] != "AUTHENTICATED":
                con.execute(
                    "UPDATE enrollments SET status='EXPIRED', last_seen_at=? WHERE enrollment_id=?",
                    (now, row["enrollment_id"]),
                )
                expired_event = (row["enrollment_id"], row["username"])
            else:
                con.execute("UPDATE enrollments SET last_seen_at=? WHERE enrollment_id=?", (now, row["enrollment_id"]))
        if expired_event is not None:
            if log_failure:
                self.event("expired_token", source_ip, expired_event[0], expired_event[1])
            return None
        return row

    def update_preferences(self, token: str, selected_os: str, browser: str, source_ip: str) -> sqlite3.Row | None:
        row = self.get(token, source_ip)
        if row is None:
            return None
        if selected_os not in OS_OPTIONS or browser not in BROWSER_OPTIONS:
            return row
        with self.connect() as con:
            con.execute(
                "UPDATE enrollments SET detected_os=?, detected_browser=?, last_seen_at=? WHERE enrollment_id=?",
                (selected_os, browser, int(time.time()), row["enrollment_id"]),
            )
        return self.get(token, source_ip, log_failure=False)

    def advance(self, token: str, target: str, source_ip: str) -> sqlite3.Row | None:
        row = self.get(token, source_ip)
        if row is None or target not in STATE_ORDER:
            return None
        current = row["status"]
        if current not in STATE_ORDER:
            return None
        now = int(time.time())
        next_status = target if STATE_ORDER[target] > STATE_ORDER[current] else current
        assignments = ["status=?", "last_seen_at=?"]
        params: list[object] = [next_status, now]
        if target == "CA_DOWNLOADED" and row["ca_downloaded_at"] is None:
            assignments.append("ca_downloaded_at=?")
            params.append(now)
        if target == "INSTALLER_DOWNLOADED" and row["installer_downloaded_at"] is None:
            assignments.append("installer_downloaded_at=?")
            params.append(now)
        if target in ("TLS_VERIFIED", "DEVICE_VERIFIED") and row["tls_verified_at"] is None:
            assignments.append("tls_verified_at=?")
            params.append(now)
            assignments.append("device_verified_at=?")
            params.append(now)
        if target == "AUTHENTICATED" and row["authenticated_at"] is None:
            assignments.append("authenticated_at=?")
            params.append(now)
            assignments.append("completed_at=?")
            params.append(now)
        params.append(row["enrollment_id"])
        with self.connect() as con:
            con.execute(
                f"UPDATE enrollments SET {', '.join(assignments)} WHERE enrollment_id=?",
                params,
            )
        self.event(target.lower(), source_ip, row["enrollment_id"], row["username"])
        return self.get(token, source_ip, log_failure=False)

    def advance_by_id(self, enrollment_id: str, target: str, source_ip: str) -> sqlite3.Row | None:
        """Advance an enrollment by its internal ID (used after transition-token consumption)."""
        if target not in STATE_ORDER:
            return None
        with self.connect() as con:
            row = con.execute("SELECT * FROM enrollments WHERE enrollment_id=?", (enrollment_id,)).fetchone()
        if row is None:
            return None
        current = row["status"]
        if current not in STATE_ORDER:
            return None
        now = int(time.time())
        next_status = target if STATE_ORDER[target] > STATE_ORDER[current] else current
        assignments = ["status=?", "last_seen_at=?"]
        params: list[object] = [next_status, now]
        if target == "CA_DOWNLOADED" and row["ca_downloaded_at"] is None:
            assignments.append("ca_downloaded_at=?")
            params.append(now)
        if target == "INSTALLER_DOWNLOADED" and row["installer_downloaded_at"] is None:
            assignments.append("installer_downloaded_at=?")
            params.append(now)
        if target in ("TLS_VERIFIED", "DEVICE_VERIFIED") and row["tls_verified_at"] is None:
            assignments.append("tls_verified_at=?")
            params.append(now)
            assignments.append("device_verified_at=?")
            params.append(now)
        if target == "AUTHENTICATED" and row["authenticated_at"] is None:
            assignments.append("authenticated_at=?")
            params.append(now)
            assignments.append("completed_at=?")
            params.append(now)
        params.append(enrollment_id)
        with self.connect() as con:
            con.execute(
                f"UPDATE enrollments SET {', '.join(assignments)} WHERE enrollment_id=?",
                params,
            )
            row = con.execute("SELECT * FROM enrollments WHERE enrollment_id=?", (enrollment_id,)).fetchone()
        self.event(target.lower(), source_ip, enrollment_id, row["username"] if row else None)
        return row

    def summary(self) -> dict[str, object]:
        now = int(time.time())
        with self.connect() as con:
            con.execute(
                "UPDATE enrollments SET status='EXPIRED' "
                "WHERE expires_at < ? AND status NOT IN ('EXPIRED','AUTHENTICATED')",
                (now,),
            )
            rows = con.execute(
                "SELECT status, COUNT(*) AS total FROM enrollments GROUP BY status"
            ).fetchall()
            recent = con.execute(
                "SELECT event_type, COUNT(*) AS total FROM enrollment_events "
                "WHERE event_at >= ? GROUP BY event_type",
                (now - 86400,),
            ).fetchall()
        by_status = {row["status"]: row["total"] for row in rows}
        by_event = {row["event_type"]: row["total"] for row in recent}
        pending = sum(v for k, v in by_status.items() if k in {"USER_VERIFIED", "CA_DOWNLOADED", "TLS_VERIFIED", "AUTH_REQUIRED"})
        verified = sum(v for k, v in by_status.items() if k in {"TLS_VERIFIED", "DEVICE_VERIFIED", "AUTH_REQUIRED", "AUTHENTICATED"})
        return {"total": sum(by_status.values()), "verified": verified, "pending": pending,
                "states": by_status, "events_24h": by_event}

    def create_transition_token(self, enrollment_id: str, username: str, source_ip: str,
                                ttl_seconds: int = 300) -> str:
        """Create a one-time, short-lived browser handoff token."""
        token = secrets.token_urlsafe(32)
        token_hash = self.token_hash(token)
        transition_id = str(uuid.uuid4())
        now = int(time.time())
        with self.connect() as con:
            con.execute(
                "INSERT INTO transitions (transition_id, token_hash, enrollment_id, username, "
                "created_at, expires_at, source_ip) VALUES (?, ?, ?, ?, ?, ?, ?)",
                (transition_id, token_hash, enrollment_id, username, now, now + ttl_seconds, source_ip[:64]),
            )
        self.event("transition_token_created", source_ip, enrollment_id, username)
        return token

    def consume_transition_token(self, token: str, source_ip: str) -> sqlite3.Row | None:
        """Validate and consume a transition token, returning the enrollment row."""
        if not isinstance(token, str) or not TRANSITION_TOKEN_RE.fullmatch(token):
            self.event("transition_token_invalid", source_ip, detail="format")
            return None
        now = int(time.time())
        with self.connect() as con:
            row = con.execute(
                "SELECT * FROM transitions WHERE token_hash=?",
                (self.token_hash(token),),
            ).fetchone()
            if row is None:
                self.event("transition_token_invalid", source_ip, detail="not_found")
                return None
            if row["consumed_at"] is not None:
                self.event("transition_token_invalid", source_ip, row["enrollment_id"], row["username"], "already_consumed")
                return None
            if int(row["expires_at"]) < now:
                self.event("transition_token_invalid", source_ip, row["enrollment_id"], row["username"], "expired")
                return None
            con.execute(
                "UPDATE transitions SET consumed_at=?, consumed_by_ip=? WHERE transition_id=?",
                (now, source_ip[:64], row["transition_id"]),
            )
        self.event("transition_token_consumed", source_ip, row["enrollment_id"], row["username"])
        return row

    def create_device_trust(self, enrollment_id: str, username: str, source_ip: str,
                            ttl_days: int = 90) -> str:
        """Create a long-lived device trust cookie token."""
        token = secrets.token_urlsafe(32)
        token_hash = self.token_hash(token)
        trust_id = str(uuid.uuid4())
        now = int(time.time())
        expires = now + ttl_days * 86400
        with self.connect() as con:
            con.execute(
                "INSERT INTO device_trust (trust_id, token_hash, enrollment_id, username, "
                "created_at, expires_at, last_seen_at, source_ip, status) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'ACTIVE')",
                (trust_id, token_hash, enrollment_id, username, now, expires, now, source_ip[:64]),
            )
        self.event("device_trust_created", source_ip, enrollment_id, username)
        return token

    def verify_device_trust(self, token: str, source_ip: str = "") -> sqlite3.Row | None:
        if not isinstance(token, str) or not DEVICE_TRUST_RE.fullmatch(token):
            return None
        now = int(time.time())
        with self.connect() as con:
            row = con.execute(
                "SELECT * FROM device_trust WHERE token_hash=? AND status='ACTIVE'",
                (self.token_hash(token),),
            ).fetchone()
            if row is None:
                return None
            if int(row["expires_at"]) < now:
                con.execute(
                    "UPDATE device_trust SET status='EXPIRED' WHERE trust_id=?",
                    (row["trust_id"],),
                )
                return None
            con.execute(
                "UPDATE device_trust SET last_seen_at=? WHERE trust_id=?",
                (now, row["trust_id"]),
            )
        return row

    def list_device_trust(self, limit: int = 1000) -> list[sqlite3.Row]:
        with self.connect() as con:
            return con.execute(
                "SELECT trust_id, username, created_at, expires_at, last_seen_at, "
                "source_ip, status FROM device_trust ORDER BY last_seen_at DESC LIMIT ?",
                (limit,),
            ).fetchall()

    def revoke_device_trust(self, trust_id: str) -> bool:
        with self.connect() as con:
            cur = con.execute(
                "UPDATE device_trust SET status='REVOKED', revoked_at=? WHERE trust_id=? AND status='ACTIVE'",
                (int(time.time()), trust_id),
            )
            return cur.rowcount == 1

    def list_enrollments(self, limit: int = 1000) -> list[sqlite3.Row]:
        with self.connect() as con:
            return con.execute(
                "SELECT enrollment_id, username, status, detected_os, detected_browser, "
                "created_at, expires_at, ca_downloaded_at, tls_verified_at, authenticated_at "
                "FROM enrollments ORDER BY created_at DESC LIMIT ?",
                (limit,),
            ).fetchall()

    def revoke_enrollment(self, enrollment_id: str) -> bool:
        now = int(time.time())
        with self.connect() as con:
            cur = con.execute(
                "UPDATE enrollments SET status='REVOKED', revoked_at=? "
                "WHERE enrollment_id=? AND status NOT IN ('REVOKED','AUTHENTICATED')",
                (now, enrollment_id),
            )
            return cur.rowcount == 1


def public_ca_fingerprint(path: Path) -> tuple[str, str]:
    pem = path.read_text(encoding="ascii")
    der = ssl.PEM_cert_to_DER_cert(pem)
    raw = hashlib.sha256(der).hexdigest().upper()
    return raw, ":".join(raw[i:i + 2] for i in range(0, len(raw), 2))


def detect_platform(user_agent: str) -> tuple[str, str]:
    ua = (user_agent or "").lower()
    if "iphone" in ua or "ipad" in ua:
        selected_os = "ios"
    elif "android" in ua:
        selected_os = "android"
    elif "windows" in ua:
        selected_os = "windows"
    elif "macintosh" in ua or "mac os" in ua:
        selected_os = "macos"
    elif "ubuntu" in ua or "debian" in ua:
        selected_os = "ubuntu"
    elif "fedora" in ua or "rhel" in ua or "rocky" in ua or "almalinux" in ua:
        selected_os = "rhel"
    else:
        selected_os = "linux"

    if "edg/" in ua or "edge/" in ua:
        browser = "edge"
    elif "firefox/" in ua or "fxios/" in ua:
        browser = "firefox"
    elif "chrome/" in ua or "crios/" in ua:
        browser = "chrome"
    elif "safari/" in ua:
        browser = "safari"
    else:
        browser = "other"
    return selected_os, browser


def _is_loopback(host: str) -> bool:
    """Return True if the supplied host string is a loopback address or localhost."""
    if not host:
        return False
    if host in {"127.0.0.1", "::1", "::ffff:127.0.0.1", "localhost", "localhost.localdomain"}:
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return host in {"localhost", "localhost.localdomain"}


def safe_source_ip(request: Request, settings: Settings) -> str:
    """Return the most trustworthy source IP for the request.

    Only trust X-Forwarded-For when the request comes from a trusted loopback
    proxy that supplied the shared secret and the expected hostname.  Without
    those guarantees, fall back to the TCP peer so local clients cannot spoof
    arbitrary source addresses for rate limiting or audit logs.
    """
    peer = request.client.host if request.client else ""
    forwarded = request.headers.get("x-forwarded-for", "").split(",", 1)[0].strip()
    if _is_loopback(peer) and trusted_proxy(request, settings) and forwarded:
        try:
            return str(ipaddress.ip_address(forwarded))
        except ValueError:
            pass
    return peer[:64] if peer else ""


def read_proxy_secret(settings: Settings) -> str:
    try:
        # Only the first line is the secret; ignore trailing whitespace/newlines.
        value = settings.proxy_secret_file.read_text(encoding="utf-8").splitlines()[0].strip()
    except OSError:
        return ""
    if len(value) < 32:
        return ""
    # Reject obvious placeholders and file-path-like values; a real shared
    # secret should be a high-entropy string without paths or newlines.
    if "CHANGE-ME" in value.upper() or value.lower() in {"default", "", "password", "secret"}:
        return ""
    if "/" in value or "\\" in value:
        return ""
    return value


def trusted_proxy(request: Request, settings: Settings) -> bool:
    """Verify the request came from the trusted nginx reverse proxy.

    This checks the shared secret and the forwarded host.  It does not require
    HTTPS because the same nginx vhost also proxies the intentional HTTP setup
    flow.  Use trusted_https_proxy when the endpoint must be HTTPS.
    """
    peer = request.client.host if request.client else ""
    expected = read_proxy_secret(settings)
    supplied = request.headers.get("x-cops-proxy-secret", "")
    forwarded_host = request.headers.get("x-forwarded-host", request.headers.get("host", "")).split(":", 1)[0].lower()
    return (
        _is_loopback(peer)
        and bool(expected)
        and hmac.compare_digest(expected, supplied)
        and forwarded_host == settings.hostname
    )


def trusted_https_proxy(request: Request, settings: Settings) -> bool:
    return trusted_proxy(request, settings) and request.headers.get("x-forwarded-proto", "").lower() == "https"


def validate_username_syntax(value: str) -> str | None:
    username = (value or "").strip().lower()
    if len(username) > 32 or not USERNAME_RE.fullmatch(username):
        return None
    return username


def linux_user_exists(settings: Settings, username: str) -> bool:
    if validate_username_syntax(username) != username:
        return False
    try:
        result = subprocess.run(
            [settings.getent_path, "passwd", username],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
            check=False,
            shell=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0 and bool(result.stdout.strip())


def options_html(options: dict[str, str], selected: str) -> str:
    return "".join(
        f'<option value="{html.escape(key)}"{" selected" if key == selected else ""}>{html.escape(label)}</option>'
        for key, label in options.items()
    )


def tutorial_html(selected_os: str, browser: str) -> str:
    cert = "cops-root-ca.crt"
    if selected_os == "windows":
        steps = [
            "Download the public COPS root CA and verify the displayed SHA-256 fingerprint.",
            "Open the certificate, choose Install Certificate, select Local Machine, and approve the Windows administrator prompt.",
            "Choose Place all certificates in the following store, then select Trusted Root Certification Authorities.",
            "Finish the wizard, close every browser window, and reopen the browser before testing.",
        ]
        code = "Optional: run Install-COPS-CA.ps1 from an Administrator PowerShell after reviewing it."
    elif selected_os == "macos":
        steps = [
            "Download the public COPS root CA and verify its SHA-256 fingerprint.",
            "Open Keychain Access and import the certificate into the System keychain.",
            "Open the imported COPS Root CA, expand Trust, and explicitly set Secure Sockets Layer to Always Trust.",
            "Approve the macOS administrator prompt, then fully restart the browser.",
        ]
        code = f"sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain {cert}"
    elif selected_os == "rhel":
        steps = [
            "Download the public COPS root CA and verify its SHA-256 fingerprint.",
            "Copy it into the system trust anchors and update the trust database.",
            "Fully restart the browser, then use Test Secure Connection.",
        ]
        code = f"sudo cp {cert} /etc/pki/ca-trust/source/anchors/{cert}\nsudo update-ca-trust"
    elif selected_os == "ubuntu":
        steps = [
            "Download the public COPS root CA and verify its SHA-256 fingerprint.",
            "Copy it into the local CA directory and update the trust database.",
            "Fully restart the browser, then use Test Secure Connection.",
        ]
        code = f"sudo cp {cert} /usr/local/share/ca-certificates/{cert}\nsudo update-ca-certificates"
    elif selected_os == "ios":
        steps = [
            "Download the certificate and allow the configuration profile download.",
            "Open Settings > General > VPN & Device Management and install the downloaded profile.",
            "Then open Settings > General > About > Certificate Trust Settings and enable full trust for the COPS Root CA.",
        ]
        code = "No automatic installer is provided for iOS/iPadOS."
    elif selected_os == "android":
        steps = [
            "Download the public CA, then open the device security settings for certificate installation.",
            "Install it as a CA certificate only after confirming the fingerprint with your administrator.",
            "Managed devices may prohibit user-installed CAs; contact the institutional support team in that case.",
        ]
        code = "Android menu names vary by vendor and managed-device policy."
    else:
        steps = [
            "Download the public COPS root CA and verify its SHA-256 fingerprint.",
            "Install it using your distribution's documented system trust-store procedure.",
            "Fully restart the browser, then use Test Secure Connection.",
        ]
        code = "Review install-cops-ca.sh before running it; the script supports common Linux trust stores."

    if browser == "firefox":
        steps.append(
            "Firefox may use its own CA store. If system trust is not enabled, open Settings > Privacy & Security > Certificates > View Certificates > Authorities, import the CA, and trust it for websites."
        )
    elif selected_os == "windows" and browser in {"edge", "chrome"}:
        steps.append("Edge and Chrome use the Windows certificate store; restart all browser processes after installation.")
    elif selected_os == "macos" and browser in {"safari", "chrome"}:
        steps.append("Safari and Chrome use the macOS Keychain trust decision; restart all browser processes after installation.")
    items = "".join(f"<li>{html.escape(step)}</li>" for step in steps)
    return f"<ol class=\"steps\">{items}</ol><pre><code>{html.escape(code)}</code></pre>"


def page(settings: Settings, title: str, content: str, status_code: int = 200) -> HTMLResponse:
    document = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(title)} · COPS</title><link rel="stylesheet" href="/setup/assets/bootstrap.css"></head>
<body><main class="shell"><header class="brand"><span class="mark" aria-hidden="true"><i></i><i></i></span><span><b>COPS</b><small>Cluster Operations Platform &amp; Services</small></span></header>
{content}<footer>Secure access onboarding · No passwords or authenticator codes are accepted here.</footer></main></body></html>"""
    return HTMLResponse(document, status_code=status_code)


def invalid_enrollment_page(settings: Settings) -> HTMLResponse:
    return page(settings, "Enrollment unavailable", """
<section class="card"><span class="eyebrow">Secure onboarding</span><h1>Enrollment link unavailable</h1>
<p>This enrollment link is invalid or expired. Start a new secure-access setup session.</p>
<a class="button primary" href="/setup">Start again</a></section>""", 404)


def enrollment_page(settings: Settings, row: sqlite3.Row, token: str, fingerprint: str) -> HTMLResponse:
    selected_os = row["detected_os"] if row["detected_os"] in OS_OPTIONS else "linux"
    browser = row["detected_browser"] if row["detected_browser"] in BROWSER_OPTIONS else "other"
    state_label = {
        "USER_VERIFIED": "Not configured",
        "CA_DOWNLOADED": "Certificate downloaded — secure verification pending",
        "TLS_VERIFIED": "Secure connection verified",
        "AUTH_REQUIRED": "Secure connection verified — authentication required",
        "AUTHENTICATED": "Secure connection and authentication completed",
    }.get(row["status"], "Secure verification pending")
    encoded = quote(token, safe="")
    content = f"""
<section class="card hero"><span class="eyebrow">Certificate enrollment</span><h1>COPS Secure Access Setup</h1>
<p>Install and trust the institutional COPS Root CA before opening the application. Never bypass a browser certificate warning.</p>
<div class="status"><span class="dot"></span><span><b>{html.escape(state_label)}</b><small>Enrollment expires automatically after 15 minutes.</small></span></div></section>
<section class="grid two"><article class="card"><span class="step">1</span><h2>Verified Linux account</h2>
<dl><div><dt>Username</dt><dd>{html.escape(row['username'])}</dd></div><div><dt>Authentication</dt><dd>Still required on HTTPS</dd></div></dl></article>
<article class="card"><span class="step">2</span><h2>Your device</h2>
<form method="post" action="/setup/preferences"><input type="hidden" name="token" value="{html.escape(token)}">
<label>Operating system<select name="selected_os">{options_html(OS_OPTIONS, selected_os)}</select></label>
<label>Browser<select name="browser">{options_html(BROWSER_OPTIONS, browser)}</select></label>
<button type="submit" class="button secondary">Update tutorial</button></form></article></section>
<section class="card"><span class="step">3</span><h2>Download and verify the public CA</h2>
<div class="actions"><a class="button primary" href="/ca/cops-root-ca.crt?token={encoded}">Download COPS Root CA</a>
<a class="button secondary" href="/ca/Install-COPS-CA.ps1?token={encoded}">Windows helper</a>
<a class="button secondary" href="/ca/install-cops-ca.sh?token={encoded}">macOS/Linux helper</a></div>
<p class="label">Expected root CA SHA-256 fingerprint</p><code class="fingerprint">{html.escape(fingerprint)}</code>
<p class="hint">Confirm this value with your COPS administrator over an established channel before trusting the CA. The optional installer verifies this exact fingerprint before installation, requests explicit administrator approval, and then reports enrollment through trusted HTTPS.</p></section>
<section class="card"><span class="step">4</span><h2>{html.escape(OS_OPTIONS[selected_os])} · {html.escape(BROWSER_OPTIONS[browser])}</h2>
{tutorial_html(selected_os, browser)}</section>
<section class="card callout"><span class="step">5</span><h2>Test the secure connection</h2>
<p>The installer performs this HTTPS verification automatically. Use this browser test after a manual installation or for Firefox with a separate CA store. If HTTPS still shows a warning, stop and correct the CA installation.</p>
<a class="button success" href="https://{html.escape(settings.hostname)}/security-check?token={encoded}">Test Secure Connection</a></section>"""
    return page(settings, "Secure Access Setup", content)


def powershell_helper(fingerprint_raw: str, token: str, hostname: str) -> str:
    return f'''# COPS public root CA installer helper. Review before use.
param([string]$CertificatePath = ".\\cops-root-ca.crt")
$ErrorActionPreference = "Stop"
$Expected = "{fingerprint_raw}"
$EnrollmentToken = "{token}"
$VerifyUri = "https://{hostname}/api/enrollment/verify"
if (-not (Test-Path -LiteralPath $CertificatePath -PathType Leaf)) {{ throw "Certificate file not found." }}
$FullPath = (Resolve-Path -LiteralPath $CertificatePath).Path
$Cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($FullPath)
$Sha = [System.Security.Cryptography.SHA256]::Create()
$Actual = (($Sha.ComputeHash($Cert.RawData) | ForEach-Object {{ $_.ToString("X2") }}) -join "")
if ($Actual -ne $Expected) {{ throw "SHA-256 fingerprint mismatch. Nothing was installed." }}
$Principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {{
  throw "Open PowerShell with Run as Administrator, review this script, and run it again."
}}
Write-Host "Verified COPS Root CA SHA-256: $Actual"
$Approval = Read-Host "Install this CA into Local Computer Trusted Root Certification Authorities? Type INSTALL"
if ($Approval -cne "INSTALL") {{ Write-Host "Cancelled. Nothing was installed."; exit 1 }}
Import-Certificate -FilePath $FullPath -CertStoreLocation Cert:\\LocalMachine\\Root | Out-Null
Write-Host "COPS Root CA installed. Verifying the enrollment over trusted HTTPS..."
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Result = Invoke-RestMethod -Method Post -Uri $VerifyUri -Body @{{ "enrollment_token" = $EnrollmentToken }} -ContentType "application/x-www-form-urlencoded"
if (-not $Result.verified) {{ throw "Secure enrollment verification did not complete." }}
$CompleteUrl = $Result.complete_url
Write-Host "Device enrollment verified. COPS authentication is now available over HTTPS."
Write-Host "Opening COPS..."
Start-Process $CompleteUrl
'''


def shell_helper(fingerprint_raw: str, token: str, hostname: str) -> str:
    return f'''#!/bin/sh
# COPS public root CA installer helper. Review before use.
set -eu
cert="${{1:-./cops-root-ca.crt}}"
expected="{fingerprint_raw}"
enrollment_token="{token}"
verify_url="https://{hostname}/api/enrollment/verify"
[ -f "$cert" ] || {{ echo "Certificate file not found." >&2; exit 1; }}
actual=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 | sed 's/^.*=//;s/://g' | tr '[:lower:]' '[:upper:]')
[ "$actual" = "$expected" ] || {{ echo "SHA-256 fingerprint mismatch. Nothing was installed." >&2; exit 1; }}
printf 'Verified COPS Root CA SHA-256: %s\\n' "$actual"
printf 'Install this CA into the system trust store? Type INSTALL: '
read approval
[ "$approval" = "INSTALL" ] || {{ echo "Cancelled. Nothing was installed."; exit 1; }}
case "$(uname -s)" in
  Darwin)
    sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$cert" ;;
  Linux)
    if command -v update-ca-trust >/dev/null 2>&1; then
      sudo cp "$cert" /etc/pki/ca-trust/source/anchors/cops-root-ca.crt
      sudo update-ca-trust
    elif command -v update-ca-certificates >/dev/null 2>&1; then
      sudo cp "$cert" /usr/local/share/ca-certificates/cops-root-ca.crt
      sudo update-ca-certificates
    else
      echo "Unsupported trust store. Follow your distribution documentation." >&2; exit 1
    fi ;;
  *) echo "Unsupported operating system." >&2; exit 1 ;;
esac
echo "COPS Root CA installed. Verifying the enrollment over trusted HTTPS..."
verify_response=$(curl --fail --silent --show-error -X POST -d "enrollment_token=$enrollment_token" "$verify_url")
complete_url=$(printf '%s' "$verify_response" | python3 -c "import sys,json; print(json.load(sys.stdin)['complete_url'])" 2>/dev/null || \
  printf '%s' "$verify_response" | sed -n 's/.*"complete_url":"\\([^"]*\\)".*/\\1/p')
if [ -z "$complete_url" ]; then
  echo "Secure enrollment verification did not complete." >&2
  exit 1
fi
echo "Device enrollment verified. COPS authentication is now available over HTTPS."
echo "Close and restart all browser windows. Then open:"
echo "$complete_url"
case "$(uname -s)" in
  Darwin) open "$complete_url" ;;
  Linux)  xdg-open "$complete_url" 2>/dev/null || true ;;
esac
echo "Firefox may require a separate import under Certificates > Authorities."
'''


def create_app(settings: Settings | None = None) -> FastAPI:
    settings = settings or Settings.from_env()
    store = EnrollmentStore(settings)
    app = FastAPI(title="COPS Certificate Onboarding", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.settings = settings
    app.state.store = store

    @app.middleware("http")
    async def security_headers(request: Request, call_next):
        response = await call_next(request)
        response.headers["Cache-Control"] = "no-store, max-age=0"
        response.headers["Pragma"] = "no-cache"
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["Permissions-Policy"] = "camera=(), microphone=(), geolocation=(), payment=()"
        response.headers["Content-Security-Policy"] = (
            "default-src 'none'; style-src 'self'; img-src 'self'; "
            "form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
        )
        return response

    @app.get("/healthz")
    async def healthz(request: Request):
        if not request.client or request.client.host not in {"127.0.0.1", "::1"}:
            return Response(status_code=404)
        return PlainTextResponse("ok\n")

    @app.get("/setup/assets/bootstrap.css")
    async def stylesheet():
        css = Path(__file__).with_name("static").joinpath("bootstrap.css")
        return FileResponse(css, media_type="text/css; charset=utf-8")

    @app.get("/")
    async def landing():
        return page(settings, "Secure Access", f"""
<section class="card hero"><span class="eyebrow">Protected service</span><h1>COPS Secure Access</h1>
<p>COPS authentication and operations are available only through the trusted HTTPS connection.</p>
<div class="actions"><a class="button primary" href="https://{html.escape(settings.hostname)}/">Open Secure COPS</a>
<a class="button secondary" href="/setup">Configure Secure Access</a></div>
<aside class="warning"><b>Do not bypass certificate warnings.</b> First-time devices must install the public COPS Root CA.</aside></section>""")

    @app.get("/setup")
    async def setup_page():
        return page(settings, "Secure Access Setup", """
<section class="card hero"><span class="eyebrow">First-time device setup</span><h1>COPS Secure Access Setup</h1>
<p>Validate your Linux account to receive device-specific instructions for trusting the public COPS Root CA.</p>
<aside class="warning"><b>Security notice:</b> This page never asks for a Linux password, authenticator code, or COPS session. Never enter those values on HTTP.</aside>
<form method="post" action="/setup/validate" class="start-form"><label>Linux Username<input name="username" inputmode="text" autocomplete="username" maxlength="32" required placeholder="e.g. mxa1026"></label>
<button class="button primary" type="submit">Continue</button></form></section>""")

    @app.post("/setup/validate")
    async def validate(request: Request):
        source_ip = safe_source_ip(request, settings)
        started = time.monotonic()
        body = await request.body()
        fields = parse_qs(body.decode("utf-8", "replace"), keep_blank_values=True)
        username = validate_username_syntax(fields.get("username", [""])[0])
        ip_allowed = store.rate_allowed("username_ip", source_ip, 8, 600)
        user_key = username or "invalid"
        user_allowed = store.rate_allowed("username_value", user_key, 4, 600)
        valid = bool(username and ip_allowed and user_allowed and linux_user_exists(settings, username))
        await asyncio.sleep(max(0.0, 0.35 - (time.monotonic() - started)))
        if not valid:
            store.event("invalid_username_attempt", source_ip, username=username, detail="generic_rejection")
            message = "Unable to validate that account. Check the username or wait before trying again."
            return page(settings, "Account not validated", f"""
<section class="card"><span class="eyebrow">Account validation</span><h1>Unable to continue</h1>
<p>{html.escape(message)}</p><a class="button secondary" href="/setup">Try again</a></section>""", 400 if ip_allowed and user_allowed else 429)
        detected_os, browser = detect_platform(request.headers.get("user-agent", ""))
        token, row = store.create(username, detected_os, browser, source_ip)
        try:
            _, fingerprint = public_ca_fingerprint(settings.ca_certificate)
        except (OSError, ValueError):
            store.event("ca_unavailable", source_ip, row["enrollment_id"], username)
            return page(settings, "Service unavailable", """
<section class="card"><h1>Certificate service temporarily unavailable</h1><p>Contact the COPS administrator. No credentials were accepted or stored.</p></section>""", 503)
        return enrollment_page(settings, row, token, fingerprint)

    @app.get("/setup/enrollment")
    async def enrollment(request: Request, token: str = ""):
        source_ip = safe_source_ip(request, settings)
        row = store.get(token, source_ip)
        if row is None:
            return invalid_enrollment_page(settings)
        try:
            _, fingerprint = public_ca_fingerprint(settings.ca_certificate)
        except (OSError, ValueError):
            return page(settings, "Service unavailable", "<section class=\"card\"><h1>Certificate service temporarily unavailable</h1></section>", 503)
        return enrollment_page(settings, row, token, fingerprint)

    @app.post("/setup/preferences")
    async def preferences(request: Request):
        source_ip = safe_source_ip(request, settings)
        body = await request.body()
        fields = parse_qs(body.decode("utf-8", "replace"), keep_blank_values=True)
        token = fields.get("token", [""])[0]
        selected_os = fields.get("selected_os", [""])[0]
        browser = fields.get("browser", [""])[0]
        row = store.update_preferences(token, selected_os, browser, source_ip)
        if row is None:
            return invalid_enrollment_page(settings)
        return RedirectResponse(f"/setup/enrollment?token={quote(token, safe='')}", status_code=303)

    def track_ca_download(token: str, request: Request) -> None:
        if token:
            store.advance(token, "CA_DOWNLOADED", safe_source_ip(request, settings))

    def track_installer_download(token: str, request: Request) -> None:
        if token:
            store.advance(token, "INSTALLER_DOWNLOADED", safe_source_ip(request, settings))

    @app.get("/ca/cops-root-ca.crt")
    async def download_ca(request: Request, token: str = ""):
        if not settings.ca_certificate.is_file():
            return Response(status_code=503)
        track_ca_download(token, request)
        return FileResponse(
            settings.ca_certificate,
            media_type="application/x-x509-ca-cert",
            filename="cops-root-ca.crt",
        )

    @app.get("/ca/Install-COPS-CA.ps1")
    async def download_ps1(request: Request, token: str = ""):
        if not settings.ca_certificate.is_file():
            return Response(status_code=503)
        row = store.get(token, safe_source_ip(request, settings))
        if row is None:
            return invalid_enrollment_page(settings)
        track_installer_download(token, request)
        raw, _ = public_ca_fingerprint(settings.ca_certificate)
        response = PlainTextResponse(powershell_helper(raw, token, settings.hostname), media_type="text/plain; charset=utf-8")
        response.headers["Content-Disposition"] = 'attachment; filename="Install-COPS-CA.ps1"'
        return response

    @app.get("/ca/install-cops-ca.sh")
    async def download_sh(request: Request, token: str = ""):
        if not settings.ca_certificate.is_file():
            return Response(status_code=503)
        row = store.get(token, safe_source_ip(request, settings))
        if row is None:
            return invalid_enrollment_page(settings)
        track_installer_download(token, request)
        raw, _ = public_ca_fingerprint(settings.ca_certificate)
        response = PlainTextResponse(shell_helper(raw, token, settings.hostname), media_type="text/plain; charset=utf-8")
        response.headers["Content-Disposition"] = 'attachment; filename="install-cops-ca.sh"'
        return response

    async def validate_secure_enrollment_request(request: Request, token: str):
        source_ip = safe_source_ip(request, settings)
        if not store.rate_allowed("security_check_ip", source_ip, 12, 300):
            store.event("tls_verification_failed", source_ip, detail="rate_limited")
            return None, None, page(settings, "Verification unavailable", "<section class=\"card\"><h1>Too many verification attempts</h1><p>Wait a few minutes and try again.</p></section>", 429)
        if not trusted_https_proxy(request, settings):
            store.event("tls_verification_failed", source_ip, detail="untrusted_proxy_context")
            return None, None, page(settings, "HTTPS required", """
<section class="card"><h1>Secure connection required</h1><p>This verification endpoint is available only through the trusted HTTPS proxy.</p></section>""", 403)
        row = store.get(token, source_ip)
        if row is None:
            return None, None, invalid_enrollment_page(settings)
        # The enrollment token may only be used for the initial HTTPS proof.
        # Once it has reached TLS/DEVICE_VERIFIED it is consumed and a
        # one-time transition token is issued; the installer cannot reuse it.
        if row["status"] not in ("USER_VERIFIED", "CA_DOWNLOADED", "INSTALLER_DOWNLOADED", "CA_INSTALLED"):
            store.event("tls_verification_failed", source_ip, row["enrollment_id"], row["username"], "already_verified_or_invalid_state")
            return None, None, page(settings, "Enrollment already verified", """
<section class="card"><h1>Enrollment already verified</h1>
<p>This enrollment token has already been used. If you did not complete the browser handoff, start a new secure-access setup.</p>
<a class="button secondary" href="/setup">Start again</a></section>""", 403)
        if not store.rate_allowed("security_check_token", row["enrollment_id"], 8, 300):
            store.event("tls_verification_failed", source_ip, row["enrollment_id"], row["username"], "rate_limited")
            return None, None, page(settings, "Verification unavailable", "<section class=\"card\"><h1>Too many verification attempts</h1></section>", 429)
        row = store.advance(token, "TLS_VERIFIED", source_ip)
        if row is None:
            return None, None, invalid_enrollment_page(settings)
        # Create a one-time transition token for browser handoff.
        transition = store.create_transition_token(row["enrollment_id"], row["username"], source_ip)
        return row, transition, None

    @app.post("/api/enrollment/verify")
    async def api_enrollment_verify(request: Request, enrollment_token: str = ""):
        # Body may be form or JSON.  FastAPI query default supports form when declared.
        # We also read the body manually to support JSON.
        body = b""
        try:
            body = await request.body()
        except Exception:
            pass
        fields = parse_qs(body.decode("utf-8", "replace"), keep_blank_values=True)
        token = fields.get("enrollment_token", [""])[0]
        if not token:
            try:
                data = json.loads(body.decode("utf-8", "replace"))
                token = str(data.get("enrollment_token", ""))
            except (ValueError, TypeError):
                pass
        row, transition, error = await validate_secure_enrollment_request(request, token)
        if error is not None:
            return JSONResponse({"verified": False, "error": "secure verification failed"},
                                status_code=error.status_code)
        encoded = quote(transition, safe="")
        complete_url = f"https://{settings.hostname}/enrollment/complete?t={encoded}"
        return JSONResponse({"verified": True,
                             "complete_url": complete_url,
                             "transition_token": transition,
                             "transition_expires": int(time.time()) + 300})

    @app.get("/security-check/api")
    async def security_check_api(request: Request, token: str = ""):
        row, transition, error = await validate_secure_enrollment_request(request, token)
        if error is not None:
            # Installers receive no account detail on failure.
            return JSONResponse({"verified": False, "error": "secure verification failed"},
                                status_code=error.status_code)
        encoded = quote(transition, safe="")
        complete_url = f"https://{settings.hostname}/enrollment/complete?t={encoded}"
        return JSONResponse({"verified": True,
                             "complete_url": complete_url,
                             "transition_token": transition,
                             "transition_expires": int(time.time()) + 300})

    @app.get("/security-check")
    async def security_check(request: Request, token: str = ""):
        row, transition, error = await validate_secure_enrollment_request(request, token)
        if error is not None:
            return error
        encoded = quote(transition, safe="")
        return page(settings, "Secure connection established", f"""
<section class="card success-card"><span class="eyebrow">Verification complete</span><h1>Secure Connection Established</h1>
<dl><div><dt>Certificate</dt><dd>Accepted by this browser connection</dd></div><div><dt>Host</dt><dd>{html.escape(settings.hostname)}</dd></div>
<div><dt>Connection</dt><dd>HTTPS</dd></div><div><dt>Username</dt><dd>{html.escape(row['username'])}</dd></div></dl>
<p>Certificate setup is not authentication. Your normal Linux username, TOTP, access policy, and authorization checks remain required.</p>
<a class="button success" href="https://{html.escape(settings.hostname)}/enrollment/complete?t={html.escape(encoded)}">Continue to COPS Login</a></section>""")

    @app.get("/enrollment/complete")
    async def enrollment_complete(request: Request, t: str = ""):
        source_ip = safe_source_ip(request, settings)
        if not trusted_https_proxy(request, settings):
            return page(settings, "HTTPS required", """
<section class="card"><h1>Secure connection required</h1><p>This handoff is only available through the trusted HTTPS proxy.</p></section>""", 403)
        row = store.consume_transition_token(t, source_ip)
        if row is None:
            return invalid_enrollment_page(settings)
        device_token = store.create_device_trust(row["enrollment_id"], row["username"], source_ip)
        store.advance_by_id(row["enrollment_id"], "AUTH_REQUIRED", source_ip)
        response = RedirectResponse(f"https://{settings.hostname}/", status_code=303)
        max_age = 90 * 86400
        response.set_cookie(
            "cops_device_trust",
            device_token,
            max_age=max_age,
            path="/",
            domain=settings.hostname,
            secure=True,
            httponly=True,
            samesite="lax",
        )
        return response

    def internal_authorized(request: Request) -> bool:
        peer = request.client.host if request.client else ""
        expected = read_proxy_secret(settings)
        supplied = request.headers.get("x-cops-internal-secret", "")
        return _is_loopback(peer) and bool(expected) and hmac.compare_digest(expected, supplied)

    @app.get("/internal/status")
    async def internal_status(request: Request):
        if not internal_authorized(request):
            return Response(status_code=404)
        raw, formatted = public_ca_fingerprint(settings.ca_certificate)
        return JSONResponse({"hostname": settings.hostname, "ca_sha256": raw,
                             "ca_sha256_formatted": formatted, "enrollments": store.summary()})

    @app.get("/internal/resolve")
    async def internal_resolve(request: Request, token: str = ""):
        if not internal_authorized(request):
            return Response(status_code=404)
        row = store.get(token, "127.0.0.1", log_failure=False)
        if row is None or row["status"] not in {"TLS_VERIFIED", "AUTH_REQUIRED"}:
            return JSONResponse({"verified": False}, status_code=404)
        row = store.advance(token, "AUTH_REQUIRED", "127.0.0.1")
        return JSONResponse({"verified": True, "username": row["username"], "expires_at": row["expires_at"]})

    return app


app = create_app()
