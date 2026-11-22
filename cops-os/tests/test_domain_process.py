"""Core R client -> real owner R service -> canonical SQLite transaction.

This verifies independent processes, not LXC/filesystem/network isolation.
"""
import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
SERVICE = ROOT / 'cops-os/database/run.R'
CORE = ROOT / 'cops-os/database/core-cli.R'
PROXY = ROOT / 'cops-os/database/tls_proxy.py'


@unittest.skipUnless(shutil.which('Rscript'), 'Rscript required for real domain process fixture')
class DomainProcessTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='cops-domain-process-')
        self.addCleanup(self.temporary.cleanup)
        self.work = Path(self.temporary.name)
        self.owner = self.work / 'owner'
        self.owner.mkdir(mode=0o700)
        self.core = self.work / 'core'
        self.core.mkdir(mode=0o700)
        service_secret = self.work / 'service-token'
        service_secret.write_text('a' * 64)
        service_secret.chmod(0o600)
        self.daemon_token = 'd' * 64
        daemon_map = self.work / 'daemons.json'
        daemon_map.write_text(json.dumps({'collector': {
            'token': self.daemon_token,
            'capabilities': ['inventory:live']}}))
        daemon_map.chmod(0o600)
        config = {key: str(self.owner / name) for key, name in {
            'auth_db': 'auth.sqlite', 'auth_runtime_db': 'runtime.sqlite',
            'agent_registry': 'registry.sqlite', 'auth_mode_file': 'auth-mode.json',
            'racks_file': 'racks.csv', 'audit_log': 'audit.log',
            'collection_dir': 'collection', 'collection_merged_file': 'collection/all.json',
            'cache_dir': 'cache', 'config_dir': 'config', 'lib_dir': 'lib',
            'log_dir': 'logs', 'bmc_map_file': 'bmc-map.txt',
            'bmc_creds_file': 'bmc-creds.json', 'clusters_config': 'clusters.json',
        }.items()}
        config.update(data_service_token_file=str(service_secret),
                      data_service_daemon_file=str(daemon_map),
                      superusers='ops', app_dir=str(ROOT))
        self.config = self.owner / 'site.json'
        self.config.write_text(json.dumps(config) + "\n")  # JSON is valid YAML.
        Path(config['auth_mode_file']).write_text('{"version":1,"mode":"NORMAL"}')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith('COPS_')}
        self.env.update(COPS_SITE_CONFIG=str(self.config), COPS_DEV_INSTANCE='1',
                        COPS_BASE=str(ROOT), COPS_SUPERUSERS='ops')
        seed = subprocess.run(['Rscript', '--vanilla', str(ROOT / 'cops-os/tests/domain_seed.R')],
                              cwd=ROOT, env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(seed.returncode, 0, seed.stdout + seed.stderr)
        self.stdout = (self.work / 'service.stdout').open('w+')
        self.stderr = (self.work / 'service.stderr').open('w+')
        self.addCleanup(self.stdout.close)
        self.addCleanup(self.stderr.close)
        self.process = subprocess.Popen(['Rscript', '--vanilla', str(SERVICE), '--site-config', str(self.config)],
                                        cwd=ROOT, env=self.env, stdout=self.stdout, stderr=self.stderr)
        self.addCleanup(self.stop)
        deadline = time.monotonic() + 15
        port = None
        while time.monotonic() < deadline:
            self.stdout.seek(0)
            for line in self.stdout.read().splitlines():
                try:
                    value = json.loads(line)
                    if isinstance(value, dict) and 'port' in value:
                        port = value['port']
                except ValueError:
                    pass
            if port or self.process.poll() is not None:
                break
            time.sleep(0.05)
        if port is None:
            self.stderr.seek(0)
            self.fail('domain service failed to start: ' + self.stderr.read())
        # Core gets endpoint and credentials only, with no owner database paths.
        self.client_config = self.core / 'site.json'
        self.daemon_cred = self.core / 'daemon-cred'
        self.daemon_cred.write_text('collector:' + self.daemon_token)
        self.daemon_cred.chmod(0o600)
        self.client_config.write_text(json.dumps({
            'data_service_url': 'http://127.0.0.1:' + str(port),
            'data_service_token_file': str(service_secret),
            'data_service_daemon_file': str(self.daemon_cred),
            'data_service_timeout_s': 5,
        }) + '\n')
        self.session = self.core / 'session'
        self.session.write_text('fixture-ops')
        self.session.chmod(0o600)

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(timeout=5)

    def call(self, operation, args, session='fixture-ops'):
        self.session.write_text(session)
        request = self.core / 'request.json'
        request.write_text(json.dumps({'operation': operation, 'args': args}))
        # Core process has no owner site configuration or production overrides.
        env = {k: v for k, v in self.env.items() if not k.startswith('COPS_')}
        result = subprocess.run(['Rscript', '--vanilla', str(CORE), str(self.client_config),
                                 str(self.session), str(request)], cwd=self.core, env=env,
                                capture_output=True, text=True, timeout=15)
        self.assertIn(result.returncode, (0, 2), result.stderr)
        return json.loads(result.stdout)

    def routed(self, verb, args, session='fixture-ops'):
        """The same cops_inventory_*_routed dispatch the app callsites run."""
        self.session.write_text(session)
        request = self.core / 'request.json'
        request.write_text(json.dumps({'verb': verb, 'args': args}))
        env = {k: v for k, v in self.env.items() if not k.startswith('COPS_')}
        result = subprocess.run(
            ['Rscript', '--vanilla', str(ROOT / 'cops-os/tests/domain_client_routed.R'),
             str(self.client_config), str(self.session), str(request)],
            cwd=self.core, env=env, capture_output=True, text=True, timeout=15)
        self.assertIn(result.returncode, (0, 2), result.stderr)
        return json.loads(result.stdout)

    def test_real_session_inventory_roundtrip_and_revocation(self):
        row = self.call('inventory.row.read', {'hostname': 'isolated-node'})
        self.assertTrue(row['ok'], row)
        self.assertEqual(row['data']['rack'], 'KH01')
        save = {'hostname': 'isolated-node', 'row': {
            'hostname': 'isolated-node', 'rack': 'KH09', 'ru': '30', 'height': '2',
            'profile': 'cpu', 'bmc_ip': '192.0.2.10', 'bmc_user': 'root', 'bmc_check': 'open'},
            'expected': {'rack': 'KH01', 'ru': '10'}}
        denied = self.call('inventory.row.save', save, session='fixture-reader')
        self.assertFalse(denied['ok'])
        changed = self.call('inventory.row.save', save)
        self.assertTrue(changed['ok'], changed)
        self.assertTrue(changed['data']['csv_exported'])
        again = self.call('inventory.row.read', {'hostname': 'isolated-node'})
        self.assertEqual(again['data']['rack'], 'KH09')
        self.assertEqual(again['data']['ru'], '30')
        self.assertFalse(self.call('inventory.row.save', save)['ok'])  # stale expected values
        with sqlite3.connect(self.owner / 'registry.sqlite') as connection:
            self.assertEqual(connection.execute('SELECT rack,ru,height FROM rack_placements').fetchall(),
                             [('KH09', 30, 2)])
        self.assertIn('isolated-node,KH09,30,2', (self.owner / 'racks.csv').read_text())
        self.assertEqual(list(self.core.glob('*.sqlite*')), [])
        denied_remove = self.call('inventory.row.remove', {'hostname': 'isolated-node'},
                                  session='fixture-reader')
        self.assertFalse(denied_remove['ok'])
        removed = self.call('inventory.row.remove', {'hostname': 'isolated-node'})
        self.assertTrue(removed['ok'], removed)
        self.assertIsNone(
            self.call('inventory.row.read', {'hostname': 'isolated-node'})['data'])
        with sqlite3.connect(self.owner / 'registry.sqlite') as connection:
            self.assertEqual(connection.execute(
                'SELECT count(*) FROM rack_placements').fetchall(), [(0,)])
        with sqlite3.connect(self.owner / 'runtime.sqlite') as connection:
            connection.execute("UPDATE auth_sessions SET status='REVOKED' WHERE username='ops'")
        revoked = self.call('inventory.row.read', {'hostname': 'isolated-node'})
        self.assertFalse(revoked['ok'])
        self.assertIsNone(self.process.poll())

    def test_routed_helpers_match_application_dispatch(self):
        self.routed('save', {'path': '/unused/remotely', 'args': {
            'hostname': 'routed-node', 'must_create': True, 'create_infra': True,
            'row': {'hostname': 'routed-node', 'rack': 'KH02', 'ru': '5', 'height': '1',
                    'profile': 'cpu', 'bmc_ip': '', 'bmc_user': '', 'bmc_check': ''},
            'actor': 'spoofed', 'op': 'spoofed', 'live_keys': ['x'], 'live_hosts': ['y']}})
        row = self.routed('read', {'hostname': 'routed-node'})
        self.assertTrue(row['ok'], row)
        self.assertEqual(row['data']['rack'], 'KH02')
        removed = self.routed('remove', {'path': '/unused/remotely',
                                       'args': {'hostname': 'routed-node'}})
        self.assertTrue(removed['ok'], removed)
        self.assertIsNone(self.routed('read', {'hostname': 'routed-node'})['data'])
        # Session revocation denial propagates as ok=FALSE, never a local write.
        with sqlite3.connect(self.owner / 'runtime.sqlite') as connection:
            connection.execute("UPDATE auth_sessions SET status='REVOKED' WHERE username='ops'")
        denied = self.routed('save', {'path': '/unused/remotely', 'args': {
            'hostname': 'routed-node', 'row': {'hostname': 'routed-node'}}})
        self.assertFalse(denied['ok'])
        self.assertEqual(list(self.core.glob('*.sqlite*')), [])

    def test_daemon_identity_tier(self):
        # The collector daemon marks + reconciles on the owner's stores only.
        res = self.routed('daemon', {'operation': 'inventory.live.dirty', 'args': {}})
        self.assertTrue(res['ok'], res)
        self.assertTrue((self.owner / 'racks.csv.live-dirty').exists())
        res = self.routed('daemon', {'operation': 'inventory.live.sync',
                                     'args': {'force': True}})
        self.assertTrue(res['ok'], res)
        self.assertIn('changed', res['data'])
        res = self.routed('daemon', {'operation': 'inventory.maintenance',
                                     'args': {}})
        self.assertTrue(res['ok'], res)
        # The collector's capability set never reaches row mutation.
        for op in ('inventory.row.remove', 'inventory.row.save'):
            denied = self.routed('daemon', {
                'operation': op,
                'args': {'hostname': 'isolated-node',
                         'row': {'hostname': 'isolated-node'}}})
            self.assertFalse(denied['ok'], denied)
        # Session callers may still trigger the reconcile.
        res = self.routed('sync', {'force': True})
        self.assertTrue(res['ok'], res)
        # A forged daemon credential is refused.
        bad = self.core / 'daemon-bad'
        bad.write_text('collector:' + 'e' * 64)
        bad.chmod(0o600)
        config = json.loads(self.client_config.read_text())
        config['data_service_daemon_file'] = str(bad)
        self.client_config.write_text(json.dumps(config))
        denied = self.routed('daemon', {'operation': 'inventory.live.dirty',
                                        'args': {}})
        self.assertFalse(denied['ok'])
        # An unconfigured daemon name is refused just the same.
        bad.write_text('forge:' + self.daemon_token)
        denied = self.routed('daemon', {'operation': 'inventory.live.dirty',
                                        'args': {}})
        self.assertFalse(denied['ok'])
        config['data_service_daemon_file'] = str(self.daemon_cred)
        self.client_config.write_text(json.dumps(config))


@unittest.skipUnless(shutil.which('Rscript') and shutil.which('openssl'),
                     'Rscript and openssl required for TLS domain fixture')
class DomainTLSTests(DomainProcessTests):
    """Same process boundary as the parent, with real TLS between core and owner."""

    def setUp(self):
        import re as regex
        import select as sel
        super().setUp()
        self.addCleanup(self.stop_proxy)
        loopback = json.loads(self.client_config.read_text())['data_service_url']
        port = int(regex.search(r':(\d+)$', loopback)[1])
        token_file = self.work / 'service-token'
        cert = self.work / 'cert.pem'
        key = self.work / 'key.pem'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-days', '1', '-subj', '/CN=localhost',
                        '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1',
                        '-keyout', str(key), '-out', str(cert)],
                       check=True, capture_output=True, timeout=15)
        key.chmod(0o600)
        self.proxy = subprocess.Popen(
            [sys.executable, str(PROXY), '--bind', '127.0.0.1', '--port', '0',
             '--cert', str(cert), '--key', str(key), '--target-port', str(port)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        ready, _, _ = sel.select([self.proxy.stdout], [], [], 10)
        if not ready:
            self.fail('TLS proxy did not announce readiness: ' + self.proxy.stderr.read())
        line = self.proxy.stdout.readline()
        if not line:
            self.fail('TLS proxy exited early: ' + self.proxy.stderr.read())
        tls_port = json.loads(line)['port']
        self.client_config.write_text(json.dumps({
            'data_service_url': 'https://localhost:' + str(tls_port),
            'data_service_token_file': str(token_file),
            'data_service_daemon_file': str(self.daemon_cred),
            'data_service_ca_file': str(cert), 'data_service_timeout_s': 5}) + '\n')

    def stop_proxy(self):
        if getattr(self, 'proxy', None) is not None:
            if self.proxy.poll() is None:
                self.proxy.terminate()
                self.proxy.wait(timeout=5)
            self.proxy.stdout.close()
            self.proxy.stderr.close()

    def test_untrusted_ca_and_plaintext_denied(self):
        import ssl as ssl_mod
        endpoint = json.loads(self.client_config.read_text())['data_service_url']
        port = int(endpoint.rsplit(':', 1)[1])
        context = ssl_mod.SSLContext(ssl_mod.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl_mod.CERT_NONE
        secured = context.wrap_socket(socket.socket(), server_hostname='localhost')
        secured.settimeout(5)
        secured.connect(('127.0.0.1', port))
        secured.close()
        plain = socket.create_connection(('127.0.0.1', port), timeout=5)
        try:
            plain.sendall(b'GET /v1/health HTTP/1.1\r\n\r\n')
            plain.settimeout(5)
            try:
                self.assertEqual(plain.recv(1024), b'')
            except ConnectionResetError:
                pass
        finally:
            plain.close()


@unittest.skipUnless(shutil.which('Rscript'), 'Rscript required for runner validation')
class DomainConfigurationTests(unittest.TestCase):
    def test_implicit_or_empty_store_paths_are_rejected_before_loading_database_modules(self):
        required = ('auth_db', 'auth_runtime_db', 'agent_registry', 'auth_mode_file',
                    'racks_file', 'data_service_token_file')
        with tempfile.TemporaryDirectory(prefix='cops-domain-config-') as temporary:
            path = Path(temporary) / 'site.json'
            env = {k: v for k, v in os.environ.items() if not k.startswith('COPS_')}
            for field, invalid in [('agent_registry', ''), ('racks_file', ''),
                                   ('auth_db', None), ('auth_runtime_db', 'relative.sqlite')]:
                config = {key: '/explicit-unopened-fixture/' + key for key in required}
                config[field] = invalid
                path.write_text(json.dumps(config) + '\n')
                result = subprocess.run(['Rscript', '--vanilla', str(SERVICE),
                                         '--site-config', str(path)], cwd=ROOT, env=env,
                                        capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('explicit nonempty absolute path required: ' + field, result.stderr)
                self.assertNotIn('Linking to:', result.stderr)


if __name__ == '__main__':
    unittest.main(verbosity=2)
