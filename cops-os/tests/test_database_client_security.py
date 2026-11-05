"""Real loopback transport checks for database client credential confinement."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import sys
import threading
import unittest
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'database'))
from client import Client, MAX_RESPONSE_BYTES


class ClientSecurityTests(unittest.TestCase):
    def server(self, handler):
        server = HTTPServer(('127.0.0.1', 0), handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join, 3)
        self.addCleanup(server.shutdown)
        return 'http://127.0.0.1:' + str(server.server_port)

    def test_redirect_cannot_forward_credentials_or_contact_another_origin(self):
        received = []

        class Sink(BaseHTTPRequestHandler):
            def do_GET(self):
                received.append(self.headers.get('Authorization'))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{}')

            def log_message(self, *args):
                pass

        sink = self.server(Sink)
        for status in (301, 302, 303, 307, 308):
            class Redirect(BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(status)
                    self.send_header('Location', sink + '/capture')
                    self.end_headers()

                def log_message(self, *args):
                    pass

            with self.subTest(status=status):
                endpoint = self.server(Redirect)
                with self.assertRaises(HTTPError) as error:
                    Client(endpoint, 'synthetic-secret').health()
                self.assertEqual(error.exception.code, status)
                error.exception.close()
                self.assertEqual(received, [])

    def test_declared_and_undeclared_oversize_responses_are_bounded(self):
        for declared in (True, False):
            class Large(BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    if declared:
                        self.send_header('Content-Length', str(MAX_RESPONSE_BYTES + 1))
                    self.end_headers()
                    try:
                        self.wfile.write(b' ' * (MAX_RESPONSE_BYTES + 1))
                    except (BrokenPipeError, ConnectionResetError):
                        pass

                def log_message(self, *args):
                    pass

            with self.subTest(declared=declared):
                with self.assertRaisesRegex(ValueError, 'size limit'):
                    Client(self.server(Large), 'synthetic-secret').health()

    def test_invalid_endpoint_rejected_before_network_access(self):
        for endpoint in ('https:///missing', 'https://host:0', 'https://host:65536',
                         'https://host:notaport', 'https://user:secret@host',
                         'https://host/path\n', 'http://192.0.2.1:8080'):
            with self.subTest(endpoint=endpoint), self.assertRaises(ValueError):
                Client(endpoint, 'synthetic-secret')


if __name__ == '__main__':
    unittest.main(verbosity=2)
