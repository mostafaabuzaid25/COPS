"""Offline tests of provenance validation; no network or runtime mutation."""
import copy
import json
from pathlib import Path
import unittest
import audit


class AuditValidation(unittest.TestCase):
    def setUp(self):
        self.manifest = json.loads((Path(__file__).parent / 'source-manifest.json').read_text())

    def test_recorded_manifest(self):
        self.assertEqual(len(audit.validate(self.manifest)), 10)

    def test_missing_repository(self):
        self.manifest['components'].pop()
        with self.assertRaises(ValueError):
            audit.validate(self.manifest)

    def test_moving_reference(self):
        self.manifest['components'][0]['revision'] = 'master'
        with self.assertRaises(ValueError):
            audit.validate(self.manifest)

    def test_non_authoritative_origin(self):
        self.manifest['components'][0]['repository'] = 'https://example.com/proxmox/pve-installer'
        with self.assertRaises(ValueError):
            audit.validate(self.manifest)

    def test_duplicate_component(self):
        self.manifest['components'][0] = copy.deepcopy(self.manifest['components'][1])
        with self.assertRaises(ValueError):
            audit.validate(self.manifest)

    def test_unknown_schema(self):
        self.manifest['schema_version'] = 2
        with self.assertRaises(ValueError):
            audit.validate(self.manifest)


if __name__ == '__main__':
    unittest.main()
