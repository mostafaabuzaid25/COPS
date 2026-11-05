"""Real TLS process fixtures; never open production state or create containers."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import select
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from urllib.error import HTTPError, URLError

SOURCE = Path(__file__).resolve().parents[1] / 'database'
sys.path.insert(0, str(SOURCE))
from client import Client
from restore import restore


@unittest.skipUnless(shutil.which('openssl'), 'openssl required for ephemeral TLS fixture')
class DatabaseTLSTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='cops-db-tls-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.cert, self.key = self.root / 'cert.pem', self.root / 'key.pem'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-days', '1', '-subj', '/CN=localhost',
                        '-addext', 'subjectAltName=DNS:localhost',
                        '-keyout', str(self.key), '-out', str(self.cert)],
                       check=True, capture_output=True, timeout=15)
        self.key.chmod(0o600)
        self.db = self.root / 'registry.sqlite'
        with sqlite3.connect(self.db) as connection:
            connection.execute('CREATE TABLE facts(value TEXT)')
            connection.execute('INSERT INTO facts VALUES (?)', ('persistent TLS fixture',))
        token_file = self.root / 'token'
        self.token = secrets.token_hex(32)
        token_file.write_text(self.token)
        token_file.chmod(0o600)
        config = self.root / 'databases.json'
        config.write_text(json.dumps({'registry': str(self.db)}))
        self.backups = self.root / 'backups'
        self.process = subprocess.Popen(
            [sys.executable, str(SOURCE / 'service.py'), '--databases', str(config),
             '--backups', str(self.backups), '--token-file', str(token_file),
             '--cert', str(self.cert), '--key', str(self.key)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env={**os.environ, 'PYTHONDONTWRITEBYTECODE': '1'})
        self.addCleanup(self.stop)
        ready, _, _ = select.select([self.process.stdout], [], [], 5)
        if not ready:
            self.fail('TLS service did not announce readiness within five seconds')
        line = self.process.stdout.readline()
        if not line:
            self.fail(self.process.stderr.read())
        self.port = json.loads(line)['port']
        self.endpoint = 'https://localhost:' + str(self.port)

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(timeout=5)
        self.process.stdout.close()
        self.process.stderr.close()

    def test_trusted_tls_backup_and_fresh_restore(self):
        client = Client(self.endpoint, self.token, ca_file=str(self.cert))
        self.assertEqual(client.health()['status'], 'ready')
        self.assertEqual(client.integrity('registry'), {'integrity': 'ok'})
        artifact = client.backup('registry')
        source = self.backups / artifact['backup_id']
        self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(), artifact['sha256'])
        target = self.root / 'replacement.sqlite'
        restore(source, target, artifact['sha256'])
        with sqlite3.connect(target) as connection:
            self.assertEqual(connection.execute('SELECT value FROM facts').fetchall(),
                             [('persistent TLS fixture',)])
        with self.assertRaises(HTTPError) as failure:
            Client(self.endpoint, 'wrong', ca_file=str(self.cert)).health()
        self.assertEqual(failure.exception.code, 401)

    def test_untrusted_certificate_rejected(self):
        with self.assertRaises(URLError) as failure:
            Client(self.endpoint, self.token).health()
        self.assertIn('CERTIFICATE_VERIFY_FAILED', str(failure.exception))

    def test_hostname_mismatch_rejected_even_with_trusted_ca(self):
        with self.assertRaises(URLError) as failure:
            Client('https://127.0.0.1:' + str(self.port), self.token,
                   ca_file=str(self.cert)).health()
        self.assertIn('CERTIFICATE_VERIFY_FAILED', str(failure.exception))


if __name__ == '__main__':
    unittest.main(verbosity=2)
