import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('iso_payload', Path(__file__).resolve().parents[1] / 'installer/payload.py')
payload = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(payload)


class PayloadTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / 'repo'
        self.images = self.root / 'images'
        self.images.mkdir()
        self.destination = self.root / 'payload'
        self.destination.mkdir(mode=0o700)
        for source, _ in payload.METADATA:
            path = self.repo / source
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('synthetic public metadata: ' + source)
        source = self.repo / 'R/site.R'
        source.parent.mkdir()
        source.write_text('# current synthetic primary source')
        packages = self.images / 'packages.tsv'
        packages.write_text('synthetic\t1\tamd64\n')
        self.manifest = {'schema': 1, 'image_kind': 'inventory-domain-poc',
                         'iso_built': False, 'lxc_execution_verified': False,
                         'service_identity': {'user': 'copsdata', 'uid': 999, 'gid': 991},
                         'packages_sha256': payload.verifier.builder.digest(packages), 'images': []}
        for role in ('database', 'client'):
            archive = self.images / (role + '.tar.zst')
            archive.write_bytes(b'synthetic bytes for integrity only; not a rootfs')
            self.manifest['images'].append({'role': role, 'image_kind': 'inventory-domain-poc',
                'lxc_execution_verified': False, 'file': archive.name, 'bytes': archive.stat().st_size,
                'sha256': payload.verifier.builder.digest(archive),
                'source_sha256': {'R/site.R': payload.verifier.builder.digest(source)}})
        self.save()
        self.primary = patch.object(payload, 'ROOT', self.repo)
        self.primary.start()
        self.addCleanup(self.primary.stop)

    def save(self):
        (self.images / 'inventory-domain-poc-manifest.json').write_text(json.dumps(self.manifest))

    def stage(self):
        return payload.stage_payload(self.images, self.destination)

    def test_actual_copy_hashes_and_deterministic_metadata(self):
        result = self.stage()
        self.assertEqual(result['status'], 'DEVELOPMENT_INVENTORY_PROOF_ONLY')
        self.assertFalse(result['alpha_ready'])
        self.assertFalse(result['boot_verified'])
        for relative, info in result['files'].items():
            staged = self.destination / relative
            self.assertEqual(info['sha256'], payload.verifier.builder.digest(staged))
            self.assertEqual(info['bytes'], staged.stat().st_size)
            self.assertEqual(staged.stat().st_mtime, 0)
        self.assertEqual(json.loads((self.destination / 'cops-os/payload.json').read_text()), result)
        self.assertFalse(any(path.suffix == '.sqlite' for path in self.destination.rglob('*')))
        again = self.root / 'again'
        again.mkdir(mode=0o700)
        self.assertEqual(payload.stage_payload(self.images, again), result)
        self.assertEqual((self.destination / 'cops-os/payload.json').read_bytes(), (again / 'cops-os/payload.json').read_bytes())

    def test_hash_or_manifest_failure_publishes_nothing(self):
        (self.images / 'database.tar.zst').write_bytes(b'tampered')
        with self.assertRaisesRegex(ValueError, 'image hash or size'):
            self.stage()
        self.assertEqual(list(self.destination.iterdir()), [])

    def test_source_drift_is_rejected_before_copy(self):
        (self.repo / 'R/site.R').write_text('# changed after image build')
        with self.assertRaisesRegex(ValueError, 'primary source differs'):
            self.stage()
        self.assertFalse((self.destination / 'cops-os/payload.json').exists())

    def test_traversal_and_symlink_inputs_rejected(self):
        self.manifest['images'][0]['file'] = '../escape.tar.zst'
        self.save()
        with self.assertRaisesRegex(ValueError, 'basename'):
            self.stage()
        self.manifest['images'][0]['file'] = 'database.tar.zst'
        self.save()
        path = self.images / 'database.tar.zst'
        path.unlink()
        path.symlink_to(self.images / 'client.tar.zst')
        with self.assertRaisesRegex(ValueError, 'symlink'):
            self.stage()

    def test_nonempty_or_public_destination_rejected(self):
        (self.destination / 'operator-file').write_text('preserve')
        with self.assertRaisesRegex(ValueError, 'empty'):
            self.stage()
        self.assertEqual((self.destination / 'operator-file').read_text(), 'preserve')
        (self.destination / 'operator-file').unlink()
        self.destination.chmod(0o755)
        with self.assertRaisesRegex(ValueError, 'mode0700'):
            self.stage()

    def test_symlink_destination_and_metadata_rejected(self):
        linked = self.root / 'linked'
        linked.symlink_to(self.destination, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'symlink'):
            payload.stage_payload(self.images, linked)
        license_path = self.repo / 'LICENSE'
        license_path.unlink()
        license_path.symlink_to(self.repo / 'cops-os/versions.lock')
        with self.assertRaisesRegex(ValueError, 'symlink'):
            self.stage()

    def test_invalid_preclaimed_manifest_rejected(self):
        self.manifest['lxc_execution_verified'] = True
        self.save()
        with self.assertRaisesRegex(ValueError, 'preclaim'):
            self.stage()


if __name__ == '__main__':
    unittest.main()
