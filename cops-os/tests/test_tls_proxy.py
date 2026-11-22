"""TLS proxy process fixtures; loopback upstream only, never real state."""
import json
from pathlib import Path
import select
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest

SOURCE = Path(__file__).resolve().parents[1] / 'database'
PROXY = SOURCE / 'tls_proxy.py'

BODY = b'{"ok":true,"data":{"status":"ready"},"error":null,"request_id":null}'
RESPONSE = (b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
            b'Content-Length: ' + str(len(BODY)).encode() + b'\r\n\r\n' + BODY)


def backend(listener, stop):
    listener.settimeout(0.2)
    while not stop.is_set():
        try:
            connection, _ = listener.accept()
        except socket.timeout:
            continue
        try:
            while True:
                data = connection.recv(65536)
                if not data or b'\r\n\r\n' in data:
                    break
            connection.sendall(RESPONSE)
        finally:
            connection.close()
    listener.close()


@unittest.skipUnless(shutil.which('openssl'), 'openssl required for ephemeral TLS fixture')
class DataDomainProxyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='cops-tls-proxy-')
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.cert, self.key = root / 'cert.pem', root / 'key.pem'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-days', '1', '-subj', '/CN=localhost',
                        '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1',
                        '-keyout', str(self.key), '-out', str(self.cert)],
                       check=True, capture_output=True, timeout=15)
        self.key.chmod(0o600)
        self.listener = socket.socket()
        self.listener.bind(('127.0.0.1', 0))
        self.listener.listen(8)
        self.backend_port = self.listener.getsockname()[1]
        self.stop = threading.Event()
        self.worker = threading.Thread(
            target=backend, args=(self.listener, self.stop), daemon=True)
        self.worker.start()
        self.process = None

    def tearDown(self):
        self.stop.set()
        self.worker.join(timeout=5)
        if self.process:
            if self.process.poll() is None:
                self.process.terminate()
                self.process.wait(timeout=5)
            self.process.stdout.close()
            self.process.stderr.close()

    def start_proxy(self, *extra):
        argv = [sys.executable, str(PROXY), '--bind', '127.0.0.1', '--port', '0',
                '--cert', str(self.cert), '--key', str(self.key),
                '--target-port', str(self.backend_port), *extra]
        self.process = subprocess.Popen(argv, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, text=True)
        ready, _, _ = select.select([self.process.stdout], [], [], 5)
        if not ready:
            self.fail('proxy did not announce readiness; ' + self.process.stderr.read())
        line = self.process.stdout.readline()
        if not line:
            self.fail('proxy exited before readiness; ' + self.process.stderr.read())
        return json.loads(line)['port']

    def connect(self, port, cafile=None, hostname='localhost'):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        if cafile is not None:
            context.load_verify_locations(cafile)
        context.verify_mode = ssl.CERT_REQUIRED if cafile else ssl.CERT_NONE
        context.check_hostname = cafile is not None
        secured = context.wrap_socket(socket.socket(), server_hostname=hostname)
        try:
            secured.settimeout(5)
            secured.connect(('127.0.0.1', port))
        except Exception:
            secured.close()
            raise
        return secured

    def test_tls_round_trip_to_loopback_upstream(self):
        port = self.start_proxy()
        with self.connect(port, cafile=str(self.cert)) as secured:
            secured.sendall(b'GET /v1/health HTTP/1.1\r\nHost: x\r\n\r\n')
            received = b''
            while b'\r\n\r\n' not in received:
                received += secured.recv(65536)
            self.assertIn(b'200 OK', received)
            self.assertIn(BODY, received + secured.recv(65536))

    def test_plaintext_rejected(self):
        port = self.start_proxy()
        plain = socket.create_connection(('127.0.0.1', port), timeout=5)
        try:
            plain.sendall(b'GET /v1/health HTTP/1.1\r\n\r\n')
            plain.settimeout(5)
            try:
                self.assertEqual(plain.recv(1024), b'')
            except ConnectionResetError:
                pass  # handshake failure may close with pending unread bytes
        finally:
            plain.close()

    def test_untrusted_certificate_rejected(self):
        port = self.start_proxy()
        with self.assertRaises(ssl.SSLCertVerificationError):
            self.connect(port, cafile=str(self.cert), hostname='forged.example')

    def test_missing_upstream_closes_cleanly(self):
        free = socket.socket()
        free.bind(('127.0.0.1', 0))
        dead_port = free.getsockname()[1]
        free.close()
        self.process = subprocess.Popen(
            [sys.executable, str(PROXY), '--bind', '127.0.0.1', '--port', '0',
             '--cert', str(self.cert), '--key', str(self.key),
             '--target-port', str(dead_port)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        ready, _, _ = select.select([self.process.stdout], [], [], 5)
        if not ready:
            self.fail('proxy did not announce readiness; ' + self.process.stderr.read())
        line = self.process.stdout.readline()
        if not line:
            self.fail('proxy exited before readiness; ' + self.process.stderr.read())
        port = json.loads(line)['port']
        with self.connect(port, cafile=str(self.cert)) as secured:
            secured.sendall(b'GET / HTTP/1.1\r\n\r\n')
            try:
                self.assertEqual(secured.recv(1024), b'')
            except (ConnectionResetError, ssl.SSLError):
                pass  # an abrupt refusal is still an honest refusal

    def test_nonloopback_target_refused(self):
        result = subprocess.run(
            [sys.executable, str(PROXY), '--bind', '127.0.0.1', '--port', '0',
             '--cert', str(self.cert), '--key', str(self.key),
             '--target', '10.77.10.110', '--target-port', '8091'],
            capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 2)
        self.assertIn('loopback', result.stderr)

    def test_shared_key_refused(self):
        self.key.chmod(0o640)
        result = subprocess.run(
            [sys.executable, str(PROXY), '--bind', '127.0.0.1', '--port', '0',
             '--cert', str(self.cert), '--key', str(self.key),
             '--target-port', str(self.backend_port)],
            capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 2)
        self.assertIn('owner', result.stderr)


if __name__ == '__main__':
    unittest.main(verbosity=2)
