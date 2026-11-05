import importlib.util
from pathlib import Path
import tempfile
import tarfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('image_builder', Path(__file__).resolve().parents[1] / 'containers/build_inventory_poc.py')
builder = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(builder)


def member(name, kind=tarfile.REGTYPE, link=''):
    value = tarfile.TarInfo(name)
    value.type = kind
    value.linkname = link
    return value


class ImageBuilderTests(unittest.TestCase):
    def test_archive_paths_and_links(self):
        builder.validate_members([member('./usr/bin/tool'), member('./bin', tarfile.SYMTYPE, 'usr/bin'),
                                  member('./usr/bin/editor', tarfile.SYMTYPE, '/etc/alternatives/editor')])
        for name in ('/etc/passwd', '../escape', 'usr/../../escape', ''):
            with self.subTest(name=name), self.assertRaises(ValueError):
                builder.validate_members([member(name)])
        for values in ([member('usr/bin/x', tarfile.SYMTYPE, '../../../../etc')],
                       [member('etc-link', tarfile.SYMTYPE, '/etc'), member('etc-link/passwd')],
                       [member('a', tarfile.LNKTYPE, '../outside')],
                       [member('a', tarfile.FIFOTYPE)],
                       [member('a'), member('a')]):
            with self.assertRaises(ValueError):
                builder.validate_members(values)

    def test_workspace_rejects_nonempty_or_public_or_symlink(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.assertEqual(builder.validate_workspace(root), root)
            (root / 'existing').write_text('do not overwrite')
            with self.assertRaises(ValueError):
                builder.validate_workspace(root)
            (root / 'existing').unlink()
            root.chmod(0o755)
            with self.assertRaises(ValueError):
                builder.validate_workspace(root)
            root.chmod(0o700)
            link = root / 'linked'
            link.symlink_to(root, target_is_directory=True)
            with self.assertRaises(ValueError):
                builder.validate_workspace(link)
        with self.assertRaises(ValueError):
            builder.validate_workspace(Path('/tmp'))

    def test_quota_includes_projected_bytes(self):
        usage = type('Usage', (), {'total': 100, 'free': 50})()
        with patch.object(builder.shutil, 'disk_usage', return_value=usage):
            builder.quota('/tmp', 9)
            with self.assertRaises(ValueError):
                builder.quota('/tmp', 10)

    def test_digest_and_image_manifest_are_actual(self):
        with tempfile.TemporaryDirectory() as temp:
            image = Path(temp) / 'fixture.tar.zst'
            image.write_bytes(b'fixture bytes, not an LXC image')
            result = builder.image_manifest('client', image, {'R/site.R': 'source-digest'})
            self.assertEqual(result['image_kind'], 'inventory-domain-poc')
            self.assertEqual(result['bytes'], image.stat().st_size)
            self.assertEqual(result['sha256'], builder.digest(image))
            self.assertFalse(result['lxc_execution_verified'])
            self.assertEqual(len(builder.digest(image, 'sha512')), 128)

    def test_failed_hash_does_not_start_extraction(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp) / 'template.tar.zst'
            base.write_bytes(b'untrusted')
            with patch.object(builder.subprocess, 'Popen') as proc:
                with self.assertRaisesRegex(ValueError, 'mismatch'):
                    builder.validate_template(base, '0' * 128)
                proc.assert_not_called()

    def test_writes_never_follow_rootfs_escape(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / 'root'
            root.mkdir()
            (root / 'etc').symlink_to('/etc')
            with self.assertRaises(ValueError):
                builder.write(root, 'etc/new-file', 'blocked')


if __name__ == '__main__':
    unittest.main()
