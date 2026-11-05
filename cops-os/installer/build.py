#!/usr/bin/env python3
"""Build a bootable COPS OS development installer; never claims Alpha acceptance."""
import argparse
import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
from debian import create_package

NAME = 'COPS-OS-1.0.0-development-amd64'


def sha256(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def quota(workspace, projected=0):
    usage = shutil.disk_usage(workspace)
    if usage.used + projected >= usage.total * .60:
        raise ValueError('build would reach filesystem 60% quota')


def run(argv, workspace, capture=False, cwd=None):
    """Monitor scratch capacity while a build subprocess runs."""
    import signal
    process = subprocess.Popen(argv, cwd=cwd, stdout=subprocess.PIPE if capture else None,
                               stderr=subprocess.PIPE if capture else None, start_new_session=True)
    try:
        while True:
            try:
                out, err = process.communicate(timeout=1)
                if process.returncode:
                    raise RuntimeError('build command failed: ' + str(argv[0]) + '\n' + (err or b'').decode(errors='replace')[-3000:])
                quota(workspace)
                return ((out or b'') + (err or b'')).decode(errors='replace') if capture else ''
            except subprocess.TimeoutExpired:
                quota(workspace)
    except BaseException:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
        raise


def safe_workspace(path):
    path = Path(os.path.abspath(path))
    if not (Path('/tmp') in path.parents or ROOT in path.parents):
        raise ValueError('build workspace must be beneath temporary storage or repository')
    if any(item.is_symlink() for item in (path, *path.parents)):
        raise ValueError('symlink workspace prohibited')
    info = path.stat()
    if not path.is_dir() or info.st_uid != os.getuid() or info.st_mode & 0o077 or any(path.iterdir()):
        raise ValueError('existing empty owner-only workspace required')
    quota(path, 8 * 1024 ** 3)
    return path


def extract(iso, source, destination, work):
    run(['xorriso', '-abort_on', 'FAILURE', '-osirrox', 'on', '-indev', str(iso),
         '-extract', source, str(destination)], work)


def repack_initrd(original, destination, cd_info, work):
    root = work / 'initrd-root'
    root.mkdir()
    compressed = subprocess.Popen(['zstd', '-q', '-dc', str(original)], stdout=subprocess.PIPE)
    try:
        extracted = subprocess.run(['cpio', '-idmu', '--no-absolute-filenames'], cwd=root,
                                   stdin=compressed.stdout, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=120)
        compressed.stdout.close()
        if extracted.returncode or compressed.wait():
            raise RuntimeError('initramfs extraction failed')
    finally:
        if compressed.poll() is None:
            compressed.kill(); compressed.wait()
    original_info = root / '.cd-info'
    if original_info.is_symlink() or original_info.read_bytes() != (work / 'cd-info.original').read_bytes():
        raise ValueError('initramfs media identity mismatch')
    original_info.write_bytes(cd_info.read_bytes())
    names = sorted(str(p.relative_to(root)) for p in root.rglob('*'))
    # Include the archive root and preserve file types/modes; there is no code execution.
    input_names = b'.\0' + b'\0'.join(name.encode() for name in names) + b'\0'
    raw = work / 'initrd.cpio'
    with raw.open('wb') as output:
        result = subprocess.run(['cpio', '--null', '-o', '-H', 'newc', '--reproducible'],
                                cwd=root, input=input_names, stdout=output, stderr=subprocess.PIPE, timeout=120)
    if result.returncode:
        raise RuntimeError('initramfs construction failed')
    run(['zstd', '-q', '-T2', '-10', str(raw), '-o', str(destination)], work)
    quota(work)


def media_packages(iso, work):
    listing = run(['xorriso', '-indev', str(iso), '-find', '/proxmox/packages', '-type', 'f', '-exec', 'echo', '--'], work, capture=True)
    packages = []
    for name in re.findall(r"'(/proxmox/packages/[^']+\.deb)'", listing):
        fields = Path(name).name[:-4].rsplit('_', 2)
        if len(fields) == 3:
            packages.append({'name': fields[0], 'version': fields[1], 'architecture': fields[2], 'media_path': name})
    if not packages:
        raise ValueError('upstream offline package inventory is empty')
    return packages


def spdx(packages, images, built):
    date = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    values = []
    for index, item in enumerate(packages):
        values.append({'name': item['name'], 'SPDXID': 'SPDXRef-Package-' + str(index),
                       'versionInfo': item['version'], 'downloadLocation': 'NOASSERTION',
                       'filesAnalyzed': False, 'licenseConcluded': 'NOASSERTION',
                       'licenseDeclared': 'NOASSERTION', 'copyrightText': 'NOASSERTION',
                       'comment': 'Distributed media package; conditional installation is upstream-controlled.'})
    for item in images['images']:
        for line in (built / 'payload' / 'cops-os/images/packages.tsv').read_text().splitlines():
            fields = line.split('\t')
            if len(fields) == 3:
                values.append({'name': fields[0], 'SPDXID': 'SPDXRef-' + item['role'] + '-' + str(len(values)),
                    'versionInfo': fields[1], 'downloadLocation': 'NOASSERTION', 'filesAnalyzed': False,
                    'licenseConcluded': 'NOASSERTION', 'licenseDeclared': 'NOASSERTION',
                    'copyrightText': 'NOASSERTION', 'comment': 'Inventory-domain proof image: ' + item['role']})
    return {'spdxVersion': 'SPDX-2.3', 'dataLicense': 'CC0-1.0', 'SPDXID': 'SPDXRef-DOCUMENT',
            'name': NAME, 'documentNamespace': 'urn:uuid:' + str(uuid.uuid4()),
            'creationInfo': {'created': date, 'creators': ['Tool: COPS-OS-development-builder']},
            'documentComment': 'Development distributed-package inventory. Not a validated installed BOM or complete release license audit.',
            'packages': values, 'relationships': [{'spdxElementId': 'SPDXRef-DOCUMENT', 'relationshipType': 'DESCRIBES',
                'relatedSpdxElement': item['SPDXID']} for item in values]}


def build(args):
    for tool in ('xorriso', 'cpio', 'zstd', 'ar', 'patch'):
        if not shutil.which(tool):
            raise ValueError('missing build tool: ' + tool)
    if os.geteuid() != 0:
        raise ValueError('root required to preserve initramfs ownership and device metadata')
    work = safe_workspace(args.workspace)
    source_files = [p for p in HERE.rglob('*') if p.is_file() and '__pycache__' not in p.parts]
    source_files += [ROOT / 'cops-os/versions.lock', ROOT / 'www/brand/logos/png/cops-logo-horizontal-1800.png']
    source_hashes = {str(p.relative_to(ROOT)): sha256(p) for p in source_files}
    commit = subprocess.check_output(['git', '-C', str(ROOT), 'rev-parse', 'HEAD'], text=True).strip()
    branch = subprocess.check_output(['git', '-C', str(ROOT), 'branch', '--show-current'], text=True).strip()
    if branch != 'main':
        raise ValueError('ISO development and verification require the primary main checkout')
    git_status = subprocess.check_output(['git', '-C', str(ROOT), 'status', '--porcelain'], text=True).strip()
    base = Path(args.base_iso).resolve(strict=True)
    lock = json.loads((ROOT / 'cops-os/versions.lock').read_text())
    if base.suffix != '.iso' or sha256(base) != lock['base']['sha256']:
        raise ValueError('base ISO differs from immutable version lock')
    spec = importlib.util.spec_from_file_location('cops_iso_payload', HERE / 'payload.py')
    payload_module = importlib.util.module_from_spec(spec); spec.loader.exec_module(payload_module)
    payload = work / 'payload'; payload.mkdir(mode=0o700)
    payload_info = payload_module.stage_payload(Path(args.images_dir), payload)
    image_manifest = json.loads((payload / 'cops-os/images/inventory-domain-poc-manifest.json').read_text())
    evidence = json.loads(Path(args.image_verification).read_text())
    expected = {item['role']: item['sha256'] for item in image_manifest['images']}
    if evidence.get('chroot_runtime_verified') is not True or evidence.get('image_sha256') != expected:
        raise ValueError('actual matching image runtime verification is required')
    for source, name in [('/boot/grub/grub.cfg', 'grub.cfg'), ('/.cd-info', 'cd-info.original'), ('/boot/initrd.img', 'initrd.original'), ('/boot/linux26', 'linux26')]:
        extract(base, source, work / name, work)
    files_lock = json.loads((HERE / 'base-files.lock.json').read_text())['files_sha256']
    if sha256(work / 'grub.cfg') != files_lock['grub.cfg'] or sha256(work / 'cd-info.original') != files_lock['cd-info']:
        raise ValueError('base configuration differs from inspected source')
    original_boot_commands = [line.strip() for line in (work / 'grub.cfg').read_text().splitlines() if re.match(r'^\s*(linux|initrd)\s', line)]
    run(['patch', '--batch', '--fuzz=0', '-p1', '-i', str(HERE / 'patches/proxmox-9.2-1-grub-branding.patch')], work, cwd=work)
    if [line.strip() for line in (work / 'grub.cfg').read_text().splitlines() if re.match(r'^\s*(linux|initrd)\s', line)] != original_boot_commands:
        raise ValueError('branding patch changed upstream boot commands')
    if shutil.which('grub2-script-check'):
        run(['grub2-script-check', str(work / 'grub.cfg')], work)
    original = (work / 'cd-info.original').read_text()
    if original.count("PRODUCTLONG='Proxmox VE'") != 1:
        raise ValueError('unexpected media display metadata')
    info = work / 'cd-info'
    info.write_text(original.replace("PRODUCTLONG='Proxmox VE'", "PRODUCTLONG='COPS OS development (Proxmox VE)'"))
    repack_initrd(work / 'initrd.original', work / 'initrd.img', info, work)
    package_work = work / 'package'; package_work.mkdir()
    package = create_package(payload, package_work)
    output = work / (NAME + '.iso.partial')
    readme = work / 'COPS-OS-DEVELOPMENT.txt'
    readme.write_text('COPS OS 1.0.0 development\nBased on Proxmox VE 9.2-1.\n\nNot Alpha or production ready. Inventory-domain proof images are embedded in an offline bootstrap package.\nInstaller execution has not yet verified the package handoff; full Core and service provisioning remain incomplete.\nUse the normal installer disk confirmation. No automatic answer file is embedded.\nUpstream kernel, storage, virtualization, authentication and recovery remain intact.\nRequired upstream notices are retained; Proxmox does not maintain or endorse COPS OS.\n')
    # Match pinned Proxmox assistant: copy then update the ISO in place.
    # Replaying hybrid GPT/APM with xorriso 1.5.4 can create overlapping gaps.
    shutil.copyfile(base, output)
    with base.open('rb') as source:
        source.seek(16 * 2048 + 813)
        volume_uuid = source.read(16).decode('ascii')
    if not re.fullmatch(r'[0-9]{16}', volume_uuid):
        raise ValueError('unexpected ISO9660 volume creation UUID')
    argv = ['xorriso', '-abort_on', 'FAILURE', '-boot_image', 'any', 'keep',
            '-volume_date', 'uuid', volume_uuid, '-dev', str(output),
            '-map', str(work / 'grub.cfg'), '/boot/grub/grub.cfg',
            '-map', str(HERE / 'branding/theme.txt'), '/boot/grub/pvetheme/theme.txt',
            '-map', str(ROOT / 'www/brand/logos/png/cops-logo-horizontal-1800.png'), '/boot/grub/pvetheme/cops-logo.png',
            '-map', str(work / 'initrd.img'), '/boot/initrd.img', '-map', str(info), '/.cd-info',
            '-map', package['file'], '/proxmox/packages/' + Path(package['file']).name,
            '-map', str(readme), '/COPS-OS-DEVELOPMENT.txt',
            '-map', str(payload / 'cops-os/payload.json'), '/cops-os/payload.json', '-commit', '-end']
    run(argv, work)
    report = run(['xorriso', '-indev', str(output), '-report_el_torito', 'plain', '-report_system_area', 'plain'], work, capture=True)
    if not all(token in report for token in ('BIOS', 'UEFI', 'GPT', '/efi.img')):
        raise ValueError('hybrid boot structures were not retained')
    (work / 'boot-structure.txt').write_text(report)
    verify = work / 'verify'; verify.mkdir()
    for source, name in [('/boot/linux26', 'linux26'), ('/boot/grub/grub.cfg', 'grub.cfg'), ('/proxmox/packages/' + Path(package['file']).name, 'cops-bootstrap.deb'), ('/COPYING', 'COPYING'), ('/COPYRIGHT', 'COPYRIGHT'), ('/EULA', 'EULA')]:
        extract(output, source, verify / name, work)
    if sha256(verify / 'linux26') != sha256(work / 'linux26') or sha256(verify / 'cops-bootstrap.deb') != package['sha256']:
        raise ValueError('kernel or embedded payload integrity failure')
    kernel_lines = lambda text: [line.strip() for line in text.splitlines() if re.match(r'^\s*(linux|initrd)\s', line)]
    extracted_grub = (verify / 'grub.cfg').read_text()
    if kernel_lines(extracted_grub) != kernel_lines((work / 'grub.cfg').read_text()):
        raise ValueError('output boot commands differ from staged source')
    root_listing = run(['xorriso', '-indev', str(output), '-find', '/', '-maxdepth', '1', '-type', 'f', '-exec', 'echo', '--'], work, capture=True)
    if re.search(r"^'/(answer[.]toml|auto-installer-mode[.]toml)'$", root_listing, re.M):
        raise ValueError('automatic installation configuration unexpectedly embedded')
    if 'Install COPS OS development' not in extracted_grub:
        raise ValueError('COPS boot entry missing')
    if any(sha256(ROOT / relative) != expected_hash for relative, expected_hash in source_hashes.items()):
        raise ValueError('assembler source changed during the build; rerun against frozen source')
    result = work / (NAME + '.iso')
    output.rename(result)
    iso_hash = sha256(result)
    manifest = {'schema': 1, 'product': 'COPS OS', 'version': '1.0.0-development',
                'artifact_kind': 'development installer', 'alpha_ready': False,
                'iso_write_method': 'Proxmox assistant style: base copy, boot_image any keep, in-place mapping',
                'source': {'commit': commit, 'branch': branch, 'status': git_status, 'files_sha256': source_hashes},
                'base': lock['base'], 'iso': {'file': result.name, 'bytes': result.stat().st_size, 'sha256': iso_hash},
                'bootstrap_package': package, 'payload': payload_info, 'image_sha256': expected,
                'image_verification_sha256': sha256(args.image_verification),
                'checks': {'hybrid_boot_structures': True, 'kernel_unchanged': True, 'embedded_package_integrity': True, 'manual_installation_only': True,
                           'boot_verified': False, 'installation_verified': False, 'lxc_provisioning_verified': False},
                'limitations': ['full Core/database conversion incomplete', 'service provisioning incomplete',
                                'complete host/installer branding incomplete', 'no unattended installation or recovery acceptance',
                                'binary package BOM compatibility and release legal review incomplete']}
    (work / (NAME + '.iso.sha256')).write_text(iso_hash + '  ' + result.name + '\n')
    (work / (NAME + '-manifest.json')).write_text(json.dumps(manifest, indent=2) + '\n')
    (work / (NAME + '-sbom.json')).write_text(json.dumps(spdx(media_packages(result, work), image_manifest, work), indent=2) + '\n')
    (work / (NAME + '-test-report.md')).write_text('# COPS OS development image build\n\nISO assembly and structural checks: PASS.\nMatching image chroot runtime evidence supplied and hashed in manifest.\n\nUEFI/BIOS boot: NOT RUN for this image.\nInstallation, full service provisioning, full branding, offline install and recovery: NOT VERIFIED.\nAlpha acceptance: NOT MET.\n')
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base-iso', required=True)
    parser.add_argument('--images-dir', required=True)
    parser.add_argument('--image-verification', required=True)
    parser.add_argument('--workspace', required=True)
    args = parser.parse_args()
    try:
        print(json.dumps(build(args), indent=2))
        return 0
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        print('COPS OS ISO build failed: ' + str(exc), file=sys.stderr)
        return 2


if __name__ == '__main__':
    raise SystemExit(main())
