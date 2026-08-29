"""SQLite enrollment authorization and device registry.

Opaque authorization tokens are SHA-256 hashed at rest. Device private keys
are never accepted or stored.
"""

from __future__ import annotations

import hashlib
import logging
import secrets
import sqlite3
import time
import uuid
from contextlib import contextmanager
from pathlib import Path
from typing import Iterator


LOG = logging.getLogger("cops-device-enrollment")
ACTIVE_DEVICE_STATES = {"ACTIVE"}
ALL_DEVICE_STATES = {"ACTIVE", "REVOKED", "EXPIRED", "DISABLED"}


class DeviceStore:
    def __init__(self, database: Path, token_ttl_seconds: int = 900):
        self.database = Path(database)
        self.token_ttl_seconds = token_ttl_seconds
        self.database.parent.mkdir(parents=True, exist_ok=True)
        self.init_schema()

    @contextmanager
    def connect(self) -> Iterator[sqlite3.Connection]:
        con = sqlite3.connect(str(self.database), timeout=5)
        con.row_factory = sqlite3.Row
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA busy_timeout=5000")
        con.execute("PRAGMA foreign_keys=ON")
        try:
            yield con
            con.commit()
        finally:
            con.close()

    def init_schema(self) -> None:
        with self.connect() as con:
            con.executescript(
                """
                CREATE TABLE IF NOT EXISTS enrollment_authorizations (
                  enrollment_id TEXT PRIMARY KEY,
                  token_hash TEXT NOT NULL UNIQUE,
                  username TEXT NOT NULL,
                  created_at INTEGER NOT NULL,
                  expires_at INTEGER NOT NULL,
                  used_at INTEGER,
                  source_ip TEXT,
                  detected_os TEXT,
                  detected_browser TEXT,
                  status TEXT NOT NULL,
                  failure_reason TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_device_enrollment_expiry
                  ON enrollment_authorizations(expires_at, status);
                CREATE TABLE IF NOT EXISTS devices (
                  device_id TEXT PRIMARY KEY,
                  certificate_serial TEXT NOT NULL UNIQUE,
                  certificate_fingerprint TEXT NOT NULL UNIQUE,
                  associated_username TEXT NOT NULL,
                  subject_dn TEXT NOT NULL,
                  issued_at INTEGER NOT NULL,
                  expires_at INTEGER NOT NULL,
                  last_seen INTEGER,
                  status TEXT NOT NULL,
                  revoked_at INTEGER,
                  revocation_reason TEXT,
                  disabled_at INTEGER,
                  created_from_enrollment_id TEXT,
                  FOREIGN KEY(created_from_enrollment_id) REFERENCES enrollment_authorizations(enrollment_id)
                );
                CREATE INDEX IF NOT EXISTS idx_devices_status ON devices(status, expires_at);
                CREATE TABLE IF NOT EXISTS device_security_events (
                  event_id INTEGER PRIMARY KEY AUTOINCREMENT,
                  event_type TEXT NOT NULL,
                  event_at INTEGER NOT NULL,
                  enrollment_id TEXT,
                  device_id TEXT,
                  username TEXT,
                  certificate_serial TEXT,
                  source_ip TEXT,
                  detail TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_device_events_time
                  ON device_security_events(event_at DESC);
                CREATE TABLE IF NOT EXISTS device_rate_limits (
                  attempt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                  event_type TEXT NOT NULL,
                  key_hash TEXT NOT NULL,
                  attempted_at INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_device_rate_window
                  ON device_rate_limits(event_type, key_hash, attempted_at);
                """
            )

    @staticmethod
    def hash_token(token: str) -> str:
        return hashlib.sha256(token.encode("ascii", "strict")).hexdigest()

    def event(self, event_type: str, *, enrollment_id: str | None = None,
              device_id: str | None = None, username: str | None = None,
              serial: str | None = None, source_ip: str = "", detail: str = "") -> None:
        now = int(time.time())
        with self.connect() as con:
            con.execute(
                "INSERT INTO device_security_events "
                "(event_type,event_at,enrollment_id,device_id,username,certificate_serial,source_ip,detail) "
                "VALUES (?,?,?,?,?,?,?,?)",
                (event_type, now, enrollment_id, device_id, username, serial,
                 source_ip[:64], detail[:160]),
            )
        LOG.info("event=%s enrollment=%s device=%s username=%s serial=%s source_ip=%s detail=%s",
                 event_type, enrollment_id or "-", device_id or "-", username or "-",
                 serial or "-", source_ip or "-", detail or "-")

    def rate_allowed(self, event_type: str, key: str, limit: int, window_seconds: int) -> bool:
        now = int(time.time())
        key_hash = hashlib.sha256(key.encode("utf-8", "replace")).hexdigest()
        with self.connect() as con:
            con.execute("DELETE FROM device_rate_limits WHERE attempted_at < ?", (now - 86400,))
            count = con.execute(
                "SELECT COUNT(*) FROM device_rate_limits WHERE event_type=? AND key_hash=? AND attempted_at>=?",
                (event_type, key_hash, now - window_seconds),
            ).fetchone()[0]
            if count >= limit:
                return False
            con.execute(
                "INSERT INTO device_rate_limits (event_type,key_hash,attempted_at) VALUES (?,?,?)",
                (event_type, key_hash, now),
            )
        return True

    def create_authorization(self, username: str, source_ip: str,
                             detected_os: str, detected_browser: str) -> tuple[str, sqlite3.Row]:
        token = secrets.token_urlsafe(32)
        enrollment_id = str(uuid.uuid4())
        now = int(time.time())
        with self.connect() as con:
            con.execute(
                "INSERT INTO enrollment_authorizations "
                "(enrollment_id,token_hash,username,created_at,expires_at,source_ip,detected_os,detected_browser,status) "
                "VALUES (?,?,?,?,?,?,?,?, 'AUTHORIZED')",
                (enrollment_id, self.hash_token(token), username, now,
                 now + self.token_ttl_seconds, source_ip[:64], detected_os, detected_browser),
            )
            row = con.execute(
                "SELECT * FROM enrollment_authorizations WHERE enrollment_id=?", (enrollment_id,)
            ).fetchone()
        self.event("enrollment_authorized", enrollment_id=enrollment_id,
                   username=username, source_ip=source_ip)
        return token, row

    def get_authorization(self, token: str) -> sqlite3.Row | None:
        if not isinstance(token, str) or len(token) < 40 or len(token) > 64:
            return None
        try:
            token_hash = self.hash_token(token)
        except (UnicodeEncodeError, ValueError):
            return None
        now = int(time.time())
        with self.connect() as con:
            row = con.execute(
                "SELECT * FROM enrollment_authorizations WHERE token_hash=?", (token_hash,)
            ).fetchone()
            if row and row["expires_at"] < now and row["status"] in {"AUTHORIZED", "ISSUING"}:
                con.execute(
                    "UPDATE enrollment_authorizations SET status='EXPIRED' WHERE enrollment_id=?",
                    (row["enrollment_id"],),
                )
                return None
        return row

    def reserve_authorization(self, token: str) -> sqlite3.Row | None:
        if not isinstance(token, str) or len(token) < 40 or len(token) > 64:
            return None
        try:
            token_hash = self.hash_token(token)
        except (UnicodeEncodeError, ValueError):
            return None
        now = int(time.time())
        con = sqlite3.connect(str(self.database), timeout=5, isolation_level=None)
        con.row_factory = sqlite3.Row
        try:
            con.execute("PRAGMA busy_timeout=5000")
            con.execute("BEGIN IMMEDIATE")
            row = con.execute(
                "SELECT * FROM enrollment_authorizations WHERE token_hash=?", (token_hash,)
            ).fetchone()
            if row is None or row["status"] != "AUTHORIZED" or row["expires_at"] < now:
                if row is not None and row["expires_at"] < now and row["status"] == "AUTHORIZED":
                    con.execute("UPDATE enrollment_authorizations SET status='EXPIRED' WHERE enrollment_id=?",
                                (row["enrollment_id"],))
                con.commit()
                return None
            changed = con.execute(
                "UPDATE enrollment_authorizations SET status='ISSUING' "
                "WHERE enrollment_id=? AND status='AUTHORIZED'",
                (row["enrollment_id"],),
            ).rowcount
            con.commit()
            return row if changed == 1 else None
        except Exception:
            con.rollback()
            raise
        finally:
            con.close()

    def issuance_failed(self, enrollment_id: str, reason: str) -> None:
        with self.connect() as con:
            con.execute(
                "UPDATE enrollment_authorizations SET status='FAILED', failure_reason=? "
                "WHERE enrollment_id=? AND status='ISSUING'",
                (reason[:120], enrollment_id),
            )

    def complete_issuance(self, enrollment: sqlite3.Row, certificate: dict[str, object]) -> sqlite3.Row:
        now = int(time.time())
        with self.connect() as con:
            con.execute(
                "INSERT INTO devices "
                "(device_id,certificate_serial,certificate_fingerprint,associated_username,subject_dn," 
                "issued_at,expires_at,status,created_from_enrollment_id) VALUES (?,?,?,?,?,?,?,'ACTIVE',?)",
                (certificate["device_id"], certificate["serial"], certificate["fingerprint"],
                 enrollment["username"], certificate["subject_dn"], certificate["issued_at"],
                 certificate["expires_at"], enrollment["enrollment_id"]),
            )
            changed = con.execute(
                "UPDATE enrollment_authorizations SET status='USED', used_at=? "
                "WHERE enrollment_id=? AND status='ISSUING'",
                (now, enrollment["enrollment_id"]),
            ).rowcount
            if changed != 1:
                raise RuntimeError("authorization state changed during issuance")
            row = con.execute("SELECT * FROM devices WHERE device_id=?",
                              (certificate["device_id"],)).fetchone()
        self.event("certificate_issued", enrollment_id=enrollment["enrollment_id"],
                   device_id=certificate["device_id"], username=enrollment["username"],
                   serial=certificate["serial"])
        return row

    def device_by_serial(self, serial: str) -> sqlite3.Row | None:
        normalized = "".join(ch for ch in (serial or "").upper() if ch in "0123456789ABCDEF")
        if not normalized:
            return None
        now = int(time.time())
        with self.connect() as con:
            row = con.execute("SELECT * FROM devices WHERE certificate_serial=?", (normalized,)).fetchone()
            if row and row["expires_at"] < now and row["status"] == "ACTIVE":
                con.execute("UPDATE devices SET status='EXPIRED' WHERE device_id=?", (row["device_id"],))
                row = con.execute("SELECT * FROM devices WHERE device_id=?", (row["device_id"],)).fetchone()
        return row

    def mark_seen(self, serial: str, source_ip: str) -> sqlite3.Row | None:
        row = self.device_by_serial(serial)
        if row is None or row["status"] != "ACTIVE":
            return row
        now = int(time.time())
        with self.connect() as con:
            con.execute("UPDATE devices SET last_seen=? WHERE device_id=?", (now, row["device_id"]))
        self.event("certificate_used", device_id=row["device_id"], username=row["associated_username"],
                   serial=row["certificate_serial"], source_ip=source_ip)
        return self.device_by_serial(serial)

    def set_device_status(self, device_id: str, status: str, actor: str, reason: str) -> sqlite3.Row | None:
        if status not in ALL_DEVICE_STATES:
            raise ValueError("invalid device state")
        now = int(time.time())
        with self.connect() as con:
            row = con.execute("SELECT * FROM devices WHERE device_id=?", (device_id,)).fetchone()
            if row is None:
                return None
            if status == "REVOKED":
                con.execute("UPDATE devices SET status='REVOKED',revoked_at=?,revocation_reason=? WHERE device_id=?",
                            (now, reason[:160], device_id))
                event = "certificate_revoked"
            elif status == "DISABLED":
                con.execute("UPDATE devices SET status='DISABLED',disabled_at=?,revocation_reason=? WHERE device_id=?",
                            (now, reason[:160], device_id))
                event = "device_disabled"
            elif status == "ACTIVE":
                if row["expires_at"] < now or row["status"] == "REVOKED":
                    raise ValueError("expired or revoked devices cannot be enabled")
                con.execute("UPDATE devices SET status='ACTIVE',disabled_at=NULL,revocation_reason=NULL WHERE device_id=?",
                            (device_id,))
                event = "device_enabled"
            else:
                raise ValueError("EXPIRED is managed by certificate validity")
            updated = con.execute("SELECT * FROM devices WHERE device_id=?", (device_id,)).fetchone()
        self.event(event, device_id=device_id, username=row["associated_username"],
                   serial=row["certificate_serial"], detail=f"actor={actor}; reason={reason[:100]}")
        return updated

    def list_devices(self, limit: int = 500) -> list[sqlite3.Row]:
        now = int(time.time())
        with self.connect() as con:
            con.execute("UPDATE devices SET status='EXPIRED' WHERE expires_at<? AND status='ACTIVE'", (now,))
            return con.execute("SELECT * FROM devices ORDER BY issued_at DESC LIMIT ?", (int(limit),)).fetchall()

    def revoked_devices(self) -> list[sqlite3.Row]:
        with self.connect() as con:
            return con.execute("SELECT * FROM devices WHERE status='REVOKED' ORDER BY revoked_at").fetchall()

    def summary(self) -> dict[str, int]:
        rows = self.list_devices()
        result = {"total": len(rows), "active": 0, "revoked": 0, "expired": 0, "disabled": 0}
        for row in rows:
            key = row["status"].lower()
            if key in result:
                result[key] += 1
        return result

