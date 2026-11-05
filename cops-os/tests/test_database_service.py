"""Process-isolation fixtures, NOT evidence of an LXC installation."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
from urllib.error import HTTPError
from urllib.request import Request, urlopen

SOURCE = Path(__file__).resolve().parents[1] / "database"
sys.path.insert(0, str(SOURCE))
from client import Client
from restore import restore


class DatabaseLifecycleTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cops-db-fixture-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.runtime = self.root / "runtime"
        self.runtime.mkdir()
        self.data = self.root / "persistent"
        self.data.mkdir()
        self.db = self.data / "registry.sqlite"
        connection = sqlite3.connect(self.db)
        connection.executescript("PRAGMA journal_mode=WAL; CREATE TABLE facts(id INTEGER PRIMARY KEY, value TEXT); INSERT INTO facts VALUES(1,'preserved');")
        connection.close()
        self.token = secrets.token_hex(32)
        self.token_file = self.root / "token"
        self.token_file.write_text(self.token)
        self.token_file.chmod(0o600)
        self.config = self.root / "databases.json"
        self.config.write_text(json.dumps({"registry": str(self.db)}))
        self.backups = self.root / "backups"
        self.start()

    def start(self):
        self.process = subprocess.Popen([sys.executable, str(SOURCE / "service.py"),
            "--databases", str(self.config), "--backups", str(self.backups),
            "--token-file", str(self.token_file)], cwd=self.runtime,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.stop)
        line = self.process.stdout.readline()
        if not line:
            self.fail(self.process.stderr.read())
        self.endpoint = "http://127.0.0.1:" + str(json.loads(line)["port"])
        self.client = Client(self.endpoint, self.token)

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(timeout=5)
        for stream in (self.process.stdout, self.process.stderr):
            if stream and not stream.closed:
                stream.close()

    def test_authentication_and_typed_boundary(self):
        self.assertFalse(self.client.health()["application_sql_access"])
        self.assertEqual(self.client.integrity("registry"), {"integrity": "ok"})
        with self.assertRaises(HTTPError) as caught:
            Client(self.endpoint, "incorrect").health()
        self.assertEqual(caught.exception.code, 401)
        for path in ("/v1/sql", "/v1/databases/missing/backups", "/v1/databases/../backups"):
            with self.assertRaises(HTTPError) as caught:
                urlopen(Request(self.endpoint + path, headers={"Authorization": "Bearer " + self.token}))
            self.assertEqual(caught.exception.code, 404)
        with self.assertRaises(ValueError):
            self.client.backup("../registry")
        with self.assertRaises(ValueError):
            Client("http://192.0.2.1:8080", self.token)

    def test_online_backup_and_replacement_restore(self):
        stop = threading.Event()
        errors = []

        def writer():
            connection = sqlite3.connect(self.db, timeout=2)
            try:
                while not stop.is_set():
                    with connection:
                        connection.execute("INSERT INTO facts(value) VALUES('left')")
                        connection.execute("INSERT INTO facts(value) VALUES('right')")
            except Exception as error:
                errors.append(error)
            finally:
                connection.close()

        thread = threading.Thread(target=writer)
        thread.start()
        try:
            result = self.client.backup("registry")
        finally:
            stop.set()
            thread.join(timeout=5)
        self.assertFalse(thread.is_alive())
        self.assertEqual(errors, [])
        source = self.backups / result["backup_id"]
        self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(), result["sha256"])
        self.assertEqual(source.stat().st_mode & 0o777, 0o600)
        replacement = self.root / "replacement.sqlite"
        restore(source, replacement, result["sha256"])
        connection = sqlite3.connect(replacement)
        try:
            self.assertEqual(connection.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertEqual(connection.execute("SELECT value FROM facts WHERE id=1").fetchone()[0], "preserved")
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM facts WHERE value='left'").fetchone(),
                             connection.execute("SELECT COUNT(*) FROM facts WHERE value='right'").fetchone())
        finally:
            connection.close()
        with self.assertRaises(FileExistsError):
            restore(source, replacement, result["sha256"])
        with self.assertRaises(ValueError):
            restore(source, self.root / "bad.sqlite", "0" * 64)
        self.assertFalse((self.root / "bad.sqlite").exists())

    def test_process_runtime_replacement_preserves_persistent_data(self):
        self.stop()
        shutil.rmtree(self.runtime)
        self.runtime.mkdir()
        self.start()
        self.assertEqual(self.client.integrity("registry"), {"integrity": "ok"})
        connection = sqlite3.connect(self.db)
        try:
            self.assertEqual(connection.execute("SELECT value FROM facts").fetchall(), [("preserved",)])
        finally:
            connection.close()

    def test_invalid_runtime_security_configuration_fails_closed(self):
        base = [sys.executable, str(SOURCE / "service.py"),
                "--databases", str(self.config), "--backups", str(self.backups),
                "--token-file", str(self.token_file)]
        insecure = subprocess.run(base + ["--bind", "0.0.0.0"], capture_output=True, text=True, timeout=5)
        self.assertNotEqual(insecure.returncode, 0)
        self.assertIn("require --cert and --key", insecure.stderr)
        self.token_file.chmod(0o644)
        public = subprocess.run(base, capture_output=True, text=True, timeout=5)
        self.assertNotEqual(public.returncode, 0)
        self.assertIn("only to its owner", public.stderr)

    def test_corrupt_database_reports_failure_without_leaking_path(self):
        self.stop()
        self.db.write_bytes(b"not a SQLite database")
        self.start()
        with self.assertRaises(HTTPError) as caught:
            self.client.integrity("registry")
        self.assertEqual(caught.exception.code, 503)
        response = caught.exception.read().decode()
        self.assertEqual(json.loads(response), {"error": "database_operation_failed"})
        self.assertNotIn(str(self.root), response)
        self.assertEqual(list(self.backups.iterdir()), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
