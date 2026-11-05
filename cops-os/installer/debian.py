"""Create the COPS-owned offline handoff package; no host package installation."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = 'cops-os-bootstrap_1.0.0~development1_all.deb'
UNIT = '''[Unit]
Description=COPS OS development host handoff (services not provisioned)
After=pve-cluster.service network-online.target
Wants=network-online.target
ConditionPathExists=/usr/bin/pveversion
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /usr/lib/cops-os/bootstrap.py --payload /usr/share/cops-os/payload --state /var/lib/cops-os/state.json
RemainAfterExit=yes
UMask=0077
NoNewPrivileges=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/cops-os
[Install]
WantedBy=multi-user.target
'''


def sha256(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def put(root, relative, content, mode=0o644):
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(mode)


def archive_tree(source, destination):
    with tarfile.open(destination, 'w') as output:
        for path in sorted(source.rglob('*')):
            info = output.gettarinfo(str(path), arcname=str(path.relative_to(source)))
            info.uid = info.gid = 0
            info.uname = info.gname = 'root'
            info.mtime = 0
            if info.isfile():
                with path.open('rb') as stream:
                    output.addfile(info, stream)
            else:
                output.addfile(info)


def create_package(payload, workspace):
    payload, workspace = Path(payload), Path(workspace)
    if not payload.is_dir() or not workspace.is_dir() or any(workspace.iterdir()):
        raise ValueError('existing payload and empty package workspace required')
    if any(path.is_symlink() for path in (payload, *payload.parents, workspace, *workspace.parents)):
        raise ValueError('symlink package inputs prohibited')
    if any(path.is_symlink() for path in payload.rglob('*')):
        raise ValueError('payload must contain regular files only')
    data, control = workspace / 'data', workspace / 'control'
    data.mkdir(); control.mkdir()
    target = data / 'usr/share/cops-os/payload'
    target.parent.mkdir(parents=True)
    shutil.copytree(payload, target)
    put(data, 'usr/lib/cops-os/bootstrap.py', (ROOT / 'cops-os/installer/bootstrap.py').read_text(), 0o755)
    put(data, 'usr/bin/cops-os-status', '#!/bin/sh\nexec /usr/bin/python3 /usr/lib/cops-os/bootstrap.py --payload /usr/share/cops-os/payload --state /var/lib/cops-os/state.json --status\n', 0o755)
    put(data, 'usr/lib/systemd/system/cops-os-firstboot.service', UNIT)
    link = data / 'etc/systemd/system/multi-user.target.wants/cops-os-firstboot.service'
    link.parent.mkdir(parents=True)
    link.symlink_to('/usr/lib/systemd/system/cops-os-firstboot.service')
    (data / 'var/lib/cops-os').mkdir(parents=True, mode=0o700)
    put(data, 'etc/cops-os-release', 'NAME="COPS OS"\nVERSION="1.0.0-development"\nBASE="Proxmox VE 9.2"\nSTATUS="SERVICE_INTEGRATION_INCOMPLETE"\n')
    put(data, 'etc/issue.d/50-cops-os.issue', '\nCOPS OS 1.0.0 development | Based on Proxmox VE 9.2\nService integration incomplete. Native Proxmox recovery remains available.\n')
    size_kib = (sum(path.stat().st_size for path in data.rglob('*') if path.is_file()) + 1023) // 1024
    put(control, 'control', f'''Package: cops-os-bootstrap
Version: 1.0.0~development1
Section: admin
Priority: optional
Architecture: all
Depends: python3 (>= 3.11)
Maintainer: COPS OS Development <cops@example.invalid>
Installed-Size: {size_kib}
Description: COPS OS development payload and first-boot handoff
 Contains inventory-domain proof images and an honest persistent host status.
 This development package does not provision the complete COPS appliance.
''')
    (workspace / 'debian-binary').write_text('2.0\n')
    archive_tree(control, workspace / 'control.tar')
    archive_tree(data, workspace / 'data.tar')
    for name in ('control', 'data'):
        subprocess.run(['zstd', '-q', '-T2', '-3', str(workspace / (name + '.tar')), '-o', str(workspace / (name + '.tar.zst'))], check=True)
    output = workspace / PACKAGE
    subprocess.run(['ar', 'crD', str(output), 'debian-binary', 'control.tar.zst', 'data.tar.zst'], cwd=workspace, check=True)
    return {'file': str(output), 'sha256': sha256(output), 'bytes': output.stat().st_size,
            'package': 'cops-os-bootstrap', 'version': '1.0.0~development1',
            'installed_services': ['cops-os-firstboot.service'], 'full_appliance': False}
