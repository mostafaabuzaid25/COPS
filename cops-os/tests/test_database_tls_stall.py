"""A stalled unauthenticated TLS client must release the sole server worker."""
import shutil
import socket
import time
import unittest

import test_database_tls as tls_fixture
from client import Client
from service import TLS_HANDSHAKE_TIMEOUT


@unittest.skipUnless(shutil.which('openssl'), 'openssl required for ephemeral TLS fixture')
class DatabaseTLSStallTests(unittest.TestCase):
    setUp = tls_fixture.DatabaseTLSTests.setUp
    stop = tls_fixture.DatabaseTLSTests.stop

    def test_stalled_client_is_closed_and_legitimate_client_recovers(self):
        stalled = socket.create_connection(('127.0.0.1', self.port), timeout=2)
        self.addCleanup(stalled.close)
        # No TLS ClientHello is sent. A correct client queues behind this
        # connection and must succeed after the server's handshake deadline.
        started = time.monotonic()
        client = Client(self.endpoint, self.token, ca_file=str(self.cert))
        self.assertEqual(client.health()['status'], 'ready')
        elapsed = time.monotonic() - started
        self.assertLess(elapsed, TLS_HANDSHAKE_TIMEOUT + 3)
        stalled.settimeout(1)
        self.assertEqual(stalled.recv(1), b'')
        self.assertEqual(client.integrity('registry'), {'integrity': 'ok'})
        self.assertIsNone(self.process.poll())


if __name__ == '__main__':
    unittest.main(verbosity=2)
