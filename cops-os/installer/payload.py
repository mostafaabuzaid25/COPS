#!/usr/bin/env python3
"""Stage verified inventory-domain development images; no installation claim.

Only the explicit image/provenance/documentation allowlist is copied. No live
configuration, credentials, application database or second source checkout is
included. Source already inside images must match the primary checkout.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import stat
import sys

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('cops_payload_image_verifier', ROOT / 'cops-os/containers/verify_inventory_poc.py')
verifier = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(verifier)
METADATA = (
    ('cops-os/versions.lock', 'versions.lock'),
    ('cops-os/upstream/source-manifest.json', 'upstream/source-manifest.json'),
    ('LICENSE', 'LICENSE'),
    *((f'docs/architecture/{name}.md', f'docs/architecture/{name}.md') for name in (
        'upstream-audit', 'proxmox-compatibility', 'source-ownership', 'patch-strategy',
        'target-architecture', 'security-boundaries', 'database-isolation', 'development-verification')),
)
LIMITATIONS = [
    'Development inventory-domain proof payload only; not a complete COPS OS Alpha release.',
    'Images contain a typed inventory database service and minimal domain client, not full COPS Core.',
    'Staging does not prove ISO boot, installation, LXC execution, managed persistence or offline installation.',
    'Separate-container operation requires explicit credentials, configuration and a private TLS proxy.',
    'Upstream compatibility, complete redistribution notices and production readiness remain unverified.',
]


def destination_path(destination):
    path = verifier.builder.no_symlink_path(destination)
    info = path.stat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError('destination must be an existing owned mode0700 directory')
    if next(path.iterdir(), None) is not None:
        raise ValueError('destination must be empty')
    return path


def regular(path):
    path = verifier.builder.no_symlink_path(path)
    if not path.is_file():
        raise ValueError('regular payload input required: ' + str(path))
    return path


def stage_payload(images_dir, destination):
    """Return deterministic actual file hashes after atomic subtree publication.

    A failure leaves only an explicitly named partial subtree and never publishes
    cops-os/payload.json. This API does not inspect/extract archives or run services;
    immutable artifact and primary source validation uses load_images().
    """
    destination = destination_path(destination)
    images_dir = verifier.builder.no_symlink_path(images_dir)
    manifest = verifier.load_images(images_dir, ROOT)
    names = [image['file'] for image in manifest['images']]
    if len(names) != len(set(names)):
        raise ValueError('image archives require distinct basenames')
    copies = [(regular(images_dir / name), 'images/' + name) for name in names]
    copies.extend((regular(images_dir / name), 'images/' + name) for name in (
        'inventory-domain-poc-manifest.json', 'packages.tsv'))
    copies.extend((regular(ROOT / source), relative) for source, relative in METADATA)
    expected = {path: verifier.builder.digest(source) for source, path in copies}
    projected = sum(source.stat().st_size for source, _ in copies) + 1024 * 1024
    verifier.builder.quota(destination, projected)
    partial = destination / '.cops-os.partial'
    partial.mkdir(mode=0o755)
    files = {}
    for source, relative in sorted(copies, key=lambda item: item[1]):
        target = partial / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        with source.open('rb') as handle, target.open('xb') as output:
            shutil.copyfileobj(handle, output, length=1024 * 1024)
        target.chmod(0o644)
        os.utime(target, (0, 0))
        actual = verifier.builder.digest(target)
        if actual != expected[relative]:
            raise ValueError('payload input changed while copying: ' + relative)
        files['cops-os/' + relative] = {'sha256': actual, 'bytes': target.stat().st_size}
        verifier.builder.quota(destination)
    # Verify the copied artifacts against the same primary source, including
    # package and embedded source digests. Detect concurrent source movement.
    if verifier.load_images(partial / 'images', ROOT) != manifest:
        raise ValueError('image manifest changed during staging')
    report = {
        'schema': 1, 'product': 'COPS OS', 'image_kind': verifier.KIND,
        'status': 'DEVELOPMENT_INVENTORY_PROOF_ONLY', 'alpha_ready': False,
        'iso_built': False, 'boot_verified': False, 'lxc_execution_verified': False,
        'files': files, 'limitations': LIMITATIONS,
        'source_validation': 'image source hashes match current primary checkout at staging',
    }
    # No self-hash: files describes every staged input other than payload.json.
    metadata = partial / 'payload.json'
    metadata.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    metadata.chmod(0o644)
    os.utime(metadata, (0, 0))
    for directory in sorted((path for path in partial.rglob('*') if path.is_dir()), reverse=True):
        directory.chmod(0o755)
        os.utime(directory, (0, 0))
    os.utime(partial, (0, 0))
    partial.rename(destination / 'cops-os')
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--images-dir', required=True, type=Path)
    parser.add_argument('--destination', required=True, type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(stage_payload(args.images_dir, args.destination), indent=2, sort_keys=True))
    except (OSError, ValueError) as exc:
        print('payload staging: ' + str(exc), file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
