#!/usr/bin/env python3
"""Authenticated, typed SQLite lifecycle API. Does not implement COPS SQL access.

Run with explicit paths; defaults never resolve to production state. Non-loopback
listeners require TLS. Every configured database must already exist.
"""
import argparse
from contextlib import closing
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import ssl
import stat
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import quote
import uuid


NAME = re.compile(r"[a-z][a-z0-9-]{0,62}\Z")
TLS_HANDSHAKE_TIMEOUT = 3


def readonly(path):
    return sqlite3.connect("file:" + quote(str(path), safe="/") + "?mode=ro", uri=True, timeout=2)


def integrity(connection):
    deadline = time.monotonic() + 10
    connection.set_progress_handler(lambda: time.monotonic() > deadline, 1000)
    try:
        return connection.execute("PRAGMA quick_check").fetchall() == [("ok",)]
    finally:
        connection.set_progress_handler(None, 0)


def backup(source, directory):
    """Online SQLite snapshot, integrity checked then atomically published."""
    usage = shutil.disk_usage(directory)
    wal = Path(str(source) + "-wal")
    estimate = source.stat().st_size + (wal.stat().st_size if wal.exists() else 0)
    if usage.used + estimate > usage.total * 0.60:
        raise OSError("backup would exceed filesystem quota")
    descriptor, temporary = tempfile.mkstemp(prefix=".backup-", dir=directory)
    os.close(descriptor)
    temporary = Path(temporary)
    destination = directory / (uuid.uuid4().hex + ".sqlite")
    try:
        deadline = time.monotonic() + 15

        def progress(status, remaining, total):
            if time.monotonic() > deadline:
                raise TimeoutError("backup deadline exceeded")

        with closing(readonly(source)) as reader, closing(sqlite3.connect(temporary)) as writer:
            reader.backup(writer, pages=128, progress=progress, sleep=0.01)
            if not integrity(writer):
                raise sqlite3.DatabaseError("backup integrity check failed")
        with temporary.open("rb") as stream:
            hasher = hashlib.sha256()
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                hasher.update(chunk)
            digest = hasher.hexdigest()
            os.fsync(stream.fileno())
        os.replace(temporary, destination)
        directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
        return {"backup_id": destination.name, "sha256": digest,
                "bytes": destination.stat().st_size}
    finally:
        temporary.unlink(missing_ok=True)


class DatabaseHTTPServer(HTTPServer):
    """Perform TLS handshakes only after applying an accepted-socket deadline."""
    tls_context = None

    def get_request(self):
        connection, address = super().get_request()
        if self.tls_context is None:
            return connection, address
        connection.settimeout(TLS_HANDSHAKE_TIMEOUT)
        try:
            secured = self.tls_context.wrap_socket(connection, server_side=True,
                                                   do_handshake_on_connect=False)
            try:
                secured.do_handshake()
            except BaseException:
                secured.close()
                raise
            return secured, address
        except BaseException:
            connection.close()
            raise


class Handler(BaseHTTPRequestHandler):
    server_version = "COPS-Database-Lifecycle/0.1"

    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def response(self, status, data):
        body = json.dumps(data, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def dispatch(self):
        supplied = self.headers.get("Authorization", "")
        if not hmac.compare_digest(supplied, "Bearer " + self.server.token):
            return self.response(401, {"error": "unauthorized"})
        if self.headers.get("Transfer-Encoding") or self.headers.get("Content-Length", "0") != "0":
            return self.response(400, {"error": "body_not_allowed"})
        if self.command == "GET" and self.path == "/v1/health":
            return self.response(200, {"service": "database-lifecycle", "status": "ready",
                                       "application_sql_access": False})
        match = re.fullmatch(r"/v1/databases/([a-z][a-z0-9-]{0,62})/(integrity|backups)", self.path)
        if not match or match[1] not in self.server.databases:
            return self.response(404, {"error": "not_found"})
        name, operation = match.groups()
        if (operation == "integrity" and self.command != "GET") or (operation == "backups" and self.command != "POST"):
            return self.response(405, {"error": "method_not_allowed"})
        try:
            source = self.server.databases[name]
            if operation == "integrity":
                connection = readonly(source)
                try:
                    healthy = integrity(connection)
                finally:
                    connection.close()
                return self.response(200 if healthy else 503, {"integrity": "ok" if healthy else "failed"})
            result = backup(source, self.server.backups)
            return self.response(201, result)
        except (sqlite3.Error, OSError, TimeoutError):
            # Filesystem paths and SQL details are deliberately excluded.
            return self.response(503, {"error": "database_operation_failed"})

    do_GET = dispatch
    do_POST = dispatch


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--databases", type=Path, required=True, help="JSON object: logical name -> absolute SQLite path")
    parser.add_argument("--backups", type=Path, required=True)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--cert", type=Path)
    parser.add_argument("--key", type=Path)
    args = parser.parse_args()
    if args.bind != "127.0.0.1" and not (args.cert and args.key):
        parser.error("non-loopback listeners require --cert and --key")
    mode = args.token_file.stat().st_mode
    if not stat.S_ISREG(mode) or stat.S_IMODE(mode) & 0o077:
        parser.error("token file must be a regular file accessible only to its owner")
    token = args.token_file.read_text().strip()
    if not re.fullmatch(r"[a-f0-9]{64}", token):
        parser.error("token must be 64 lowercase hexadecimal characters")
    databases = json.loads(args.databases.read_text())
    if not isinstance(databases, dict) or not databases:
        parser.error("database map must be a nonempty object")
    for name, path in databases.items():
        if not NAME.fullmatch(name) or not isinstance(path, str) or not Path(path).is_absolute() or not Path(path).is_file():
            parser.error("database map requires valid names and existing absolute file paths")
    args.backups.mkdir(mode=0o700, parents=True, exist_ok=True)
    if stat.S_IMODE(args.backups.stat().st_mode) & 0o077:
        parser.error("backup directory must be accessible only to its owner")
    server = DatabaseHTTPServer((args.bind, args.port), Handler)
    server.token = token
    server.databases = {name: Path(path) for name, path in databases.items()}
    server.backups = args.backups
    if args.cert and args.key:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(args.cert, args.key)
        server.tls_context = context
    print(json.dumps({"port": server.server_port}), flush=True)
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
