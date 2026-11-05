#!/usr/bin/env python3
"""Development host handoff. Verifies payload; never provisions or powers nodes."""
import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile

BLOCKERS = [
    'complete Core database consumer conversion',
    'managed service LXC provisioning and private TLS',
    'full setup wizard and management interface integration',
    'offline installation, backup and recovery acceptance',
]


def digest(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            result.update(block)
    return result.hexdigest()


def verify_files(root):
    """Authenticate packaged image bytes against the owner-generated manifest."""
    image_dir = root / 'cops-os' / 'images'
    manifest = json.loads((image_dir / 'inventory-domain-poc-manifest.json').read_text())
    if manifest.get('schema') != 1 or manifest.get('image_kind') != 'inventory-domain-poc':
        raise ValueError('unsupported development payload')
    images = manifest.get('images')
    if not isinstance(images, list) or {item.get('role') for item in images} != {'database', 'client'} or len(images) != 2:
        raise ValueError('both development images required')
    for item in images:
        name = item.get('file')
        if not isinstance(name, str) or Path(name).name != name or not name.endswith('.tar.zst'):
            raise ValueError('invalid image reference')
        path = image_dir / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size != item.get('bytes') or digest(path) != item.get('sha256'):
            raise ValueError('development image integrity failure')
    if digest(image_dir / 'packages.tsv') != manifest.get('packages_sha256'):
        raise ValueError('package inventory integrity failure')
    return {item['role']: item['sha256'] for item in images}


def initialize(payload, state, probe=None):
    payload, state = Path(payload), Path(state)
    if not payload.is_absolute() or not state.is_absolute() or state.is_symlink():
        raise ValueError('explicit absolute payload and state paths required')
    if not state.parent.is_dir() or state.parent.is_symlink() or state.parent.stat().st_mode & 0o077:
        raise ValueError('private existing state directory required')
    descriptor = os.open(state.parent / 'bootstrap.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if state.exists():
            existing = json.loads(state.read_text())
            if not isinstance(existing, dict) or existing.get('schema') != 1:
                raise ValueError('existing state needs recovery; refusing initialization')
            return existing
        image_hashes = verify_files(payload)
        if probe is None:
            probe = lambda: subprocess.run(['/usr/bin/pveversion'], capture_output=True, text=True,
                                           timeout=10, check=True).stdout.strip()
        version = probe()
        if not isinstance(version, str) or re.match(r'^pve-manager/9[.]2(?:[.]|/)', version) is None:
            raise ValueError('supported Proxmox VE 9.2 host required')
        if platform.machine() not in ('x86_64', 'amd64'):
            raise ValueError('x86-64 host required')
        usage = shutil.disk_usage(state.parent)
        if usage.used >= usage.total * .60:
            raise ValueError('state filesystem reaches the 60% quota')
        value = {'schema': 1, 'product': 'COPS OS', 'version': '1.0.0-development',
                 'state': 'HOST_READY', 'services': 'NOT_PROVISIONED',
                 'alpha_ready': False, 'created_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                 'proxmox': version, 'image_sha256': image_hashes, 'release_blockers': BLOCKERS}
        fd, temporary = tempfile.mkstemp(prefix='.state-', dir=state.parent)
        try:
            with os.fdopen(fd, 'w') as stream:
                json.dump(value, stream, indent=2)
                stream.write('\n'); stream.flush(); os.fsync(stream.fileno())
            os.link(temporary, state)  # no replacement of racing/existing installation state
            directory = os.open(state.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            Path(temporary).unlink(missing_ok=True)
        return value
    finally:
        os.close(descriptor)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--payload', type=Path, required=True)
    parser.add_argument('--state', type=Path, required=True)
    parser.add_argument('--status', action='store_true')
    args = parser.parse_args()
    try:
        value = json.loads(args.state.read_text()) if args.status else initialize(args.payload, args.state)
        print(json.dumps(value, indent=2))
        return 0
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print('COPS OS bootstrap requires recovery: ' + type(exc).__name__)
        return 2


if __name__ == '__main__':
    raise SystemExit(main())
