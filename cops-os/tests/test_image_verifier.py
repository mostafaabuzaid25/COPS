import importlib.util
import io
import json
import os
from pathlib import Path
import tarfile
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch

SPEC = importlib.util.spec_from_file_location("image_verifier", Path(__file__).resolve().parents[1] / "containers/verify_inventory_poc.py")
verifier = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(verifier)


class ImageVerifierTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.repo = self.directory / "repo"
        (self.repo / "R").mkdir(parents=True)
        source = self.repo / "R/site.R"
        source.write_text("# synthetic current primary source")
        (self.directory / "packages.tsv").write_text("synthetic-package\t1\tamd64\n")
        self.manifest = {"schema": 1, "image_kind": verifier.KIND,
            "iso_built": False, "lxc_execution_verified": False,
            "packages_sha256": verifier.builder.digest(self.directory / "packages.tsv"),
            "service_identity": {"user": "copsdata", "uid": 999, "gid": 991}, "images": []}
        for role in ("database", "client"):
            archive = self.directory / (role + ".tar.zst")
            archive.write_bytes(b"synthetic hashed image; not a runnable rootfs")
            self.manifest["images"].append({"role": role, "image_kind": verifier.KIND,
                "lxc_execution_verified": False, "file": archive.name, "bytes": archive.stat().st_size,
                "sha256": verifier.builder.digest(archive),
                "source_sha256": {"R/site.R": verifier.builder.digest(source)}})
        self.save()

    def save(self):
        (self.directory / "inventory-domain-poc-manifest.json").write_text(json.dumps(self.manifest))

    def load(self):
        return verifier.load_images(self.directory, self.repo)

    def test_valid_hashes_do_not_preclaim_runtime(self):
        self.assertEqual(self.load(), self.manifest)
        self.assertFalse((self.directory / "verification.json").exists())

    def test_malformed_manifest_object_rejected(self):
        (self.directory / "inventory-domain-poc-manifest.json").write_text("[]")
        with self.assertRaisesRegex(ValueError, "must be an object"):
            self.load()

    def test_bad_image_and_package_hashes_rejected(self):
        path = self.directory / self.manifest["images"][0]["file"]
        original = path.read_bytes()
        path.write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "image hash or size"):
            self.load()
        path.write_bytes(original)
        (self.directory / "packages.tsv").write_text("changed")
        with self.assertRaisesRegex(ValueError, "package manifest hash"):
            self.load()

    def test_primary_source_drift_rejected(self):
        (self.repo / "R/site.R").write_text("# changed after build")
        with self.assertRaisesRegex(ValueError, "primary source differs"):
            self.load()

    def test_manifest_path_traversal_rejected(self):
        self.manifest["images"][0]["file"] = "../escape.tar.zst"
        self.save()
        with self.assertRaisesRegex(ValueError, "basename"):
            self.load()
        self.manifest["images"][0]["file"] = "database.tar.zst"
        self.manifest["images"][0]["source_sha256"] = {"R/../../escape": "0" * 64}
        self.save()
        with self.assertRaisesRegex(ValueError, "escapes primary"):
            self.load()

    def test_preclaimed_pass_and_invalid_identity_rejected(self):
        self.manifest["lxc_execution_verified"] = True
        self.save()
        with self.assertRaisesRegex(ValueError, "preclaim"):
            self.load()
        self.manifest["lxc_execution_verified"] = False
        self.manifest["chroot_runtime_verified"] = True
        self.save()
        with self.assertRaisesRegex(ValueError, "preclaim runtime"):
            self.load()
        del self.manifest["chroot_runtime_verified"]
        self.manifest["service_identity"]["uid"] = 0
        self.save()
        with self.assertRaisesRegex(ValueError, "nonroot"):
            self.load()

    def test_archive_traversal_uses_shared_builder_validator(self):
        payload = io.BytesIO()
        with tarfile.open(fileobj=payload, mode="w") as archive:
            entry = tarfile.TarInfo("../../escape")
            entry.size = 1
            archive.addfile(entry, io.BytesIO(b"x"))
        process = MagicMock()
        process.stdout = io.BytesIO(payload.getvalue())
        process.wait.return_value = 0
        with patch.object(verifier.subprocess, "Popen", return_value=process):
            with self.assertRaisesRegex(ValueError, "traversal"):
                verifier.validate_archive(self.directory / "database.tar.zst")
        process.kill.assert_called_once()

    def test_host_namespace_denied_before_mount_or_process(self):
        args = SimpleNamespace(parent_mnt=os.readlink("/proc/self/ns/mnt"))
        with patch.object(verifier, "command") as command:
            with self.assertRaisesRegex(ValueError, "private mount namespace"):
                verifier.runtime(args, self.manifest)
            command.assert_not_called()
        self.assertFalse((self.directory / "verification.json").exists())

    def test_injected_secret_detection_denies_archive(self):
        process = MagicMock()
        process.stdout = io.BytesIO(b"some immutable content secret-token trailing")
        process.wait.return_value = 0
        with patch.object(verifier.subprocess, "Popen", return_value=process):
            with self.assertRaisesRegex(ValueError, "runtime credential unexpectedly"):
                verifier.secret_absent_from_archive(self.directory / "database.tar.zst", "secret-token")
        process.kill.assert_called_once()


if __name__ == "__main__":
    unittest.main()
