import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location('iso_bootstrap', Path(__file__).resolve().parents[1] / 'installer/bootstrap.py')
module = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(module)


class BootstrapTests(unittest.TestCase):
    def fixture(self, root):
        payload = root / 'payload'
        images = payload / 'cops-os/images'
        images.mkdir(parents=True)
        records = []
        for role in ('database', 'client'):
            p = images / (role + '.tar.zst')
            p.write_bytes(('fixture-' + role).encode())
            records.append({'role': role, 'file': p.name, 'bytes': p.stat().st_size, 'sha256': module.digest(p)})
        (images / 'packages.tsv').write_text('fixture\t1.0\tall\n')
        (images / 'inventory-domain-poc-manifest.json').write_text(json.dumps({'schema': 1, 'image_kind': 'inventory-domain-poc', 'images': records, 'packages_sha256': module.digest(images / 'packages.tsv')}))
        state = root / 'state'
        state.mkdir(mode=0o700)
        return payload, state / 'state.json'

    def test_handoff_persists_honest_status_and_does_not_reinitialize(self):
        with tempfile.TemporaryDirectory() as temp:
            payload, state = self.fixture(Path(temp))
            value = module.initialize(payload, state, probe=lambda: 'pve-manager/9.2.1/fixture')
            self.assertEqual(value['state'], 'HOST_READY')
            self.assertEqual(value['services'], 'NOT_PROVISIONED')
            self.assertFalse(value['alpha_ready'])
            self.assertEqual(state.stat().st_mode & 0o777, 0o600)
            self.assertEqual(module.initialize(payload, state, probe=lambda: self.fail('must not rerun')), value)

    def test_corrupt_payload_never_initializes(self):
        with tempfile.TemporaryDirectory() as temp:
            payload, state = self.fixture(Path(temp))
            (payload / 'cops-os/images/client.tar.zst').write_bytes(b'changed')
            with self.assertRaises(ValueError):
                module.initialize(payload, state, probe=lambda: self.fail('must verify first'))
            self.assertFalse(state.exists())

    def test_existing_corrupt_state_not_replaced(self):
        with tempfile.TemporaryDirectory() as temp:
            payload, state = self.fixture(Path(temp))
            state.write_text('{invalid')
            with self.assertRaises(ValueError):
                module.initialize(payload, state, probe=lambda: 'pve-manager/9.2.1/fixture')
            self.assertEqual(state.read_text(), '{invalid')

    def test_wrong_host_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            payload, state = self.fixture(Path(temp))
            with self.assertRaises(ValueError):
                module.initialize(payload, state, probe=lambda: 'debian/13')
            self.assertFalse(state.exists())


if __name__ == '__main__':
    unittest.main()
