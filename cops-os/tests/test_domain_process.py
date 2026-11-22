"""Core R client -> real owner R service -> canonical SQLite transaction.

This verifies independent processes, not LXC/filesystem/network isolation.
"""
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
SERVICE = ROOT / 'cops-os/database/run.R'
CORE = ROOT / 'cops-os/database/core-cli.R'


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
        config = {key: str(self.owner / name) for key, name in {
            'auth_db': 'auth.sqlite', 'auth_runtime_db': 'runtime.sqlite',
            'agent_registry': 'registry.sqlite', 'auth_mode_file': 'auth-mode.json',
            'racks_file': 'racks.csv', 'audit_log': 'audit.log',
            'collection_dir': 'collection', 'collection_merged_file': 'collection/all.json',
            'cache_dir': 'cache', 'config_dir': 'config', 'lib_dir': 'lib',
            'log_dir': 'logs', 'bmc_map_file': 'bmc-map.txt',
            'bmc_creds_file': 'bmc-creds.json', 'clusters_config': 'clusters.json',
        }.items()}
        config.update(data_service_token_file=str(service_secret), superusers='ops', app_dir=str(ROOT))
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
        self.client_config.write_text(json.dumps({
            'data_service_url': 'http://127.0.0.1:' + str(port),
            'data_service_token_file': str(service_secret), 'data_service_timeout_s': 5,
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
