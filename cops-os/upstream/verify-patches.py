#!/usr/bin/env python3
"""Fetch only affected pinned upstream files and dry-run the title patch."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent
manifest = json.loads((ROOT / 'source-manifest.json').read_text())
evidence = json.loads((ROOT / 'inspection-evidence.json').read_text())
component = next(c for c in manifest['components'] if c['name'] == 'pve-manager')
paths = ('www/index.html.tpl', 'www/manager6/Workspace.js')
with tempfile.TemporaryDirectory(prefix='cops-upstream-patch-') as temporary:
    base = Path(temporary)
    for path in paths:
        record = next(f for f in evidence['files'] if f['repository'] == 'pve-manager' and f['path'] == path)
        if record['revision'] != component['revision']:
            raise SystemExit('inspection evidence does not match source pin')
        url = 'https://raw.githubusercontent.com/proxmox/pve-manager/' + component['revision'] + '/' + path
        with urllib.request.urlopen(url, timeout=30) as response:
            content = response.read()
        if hashlib.sha256(content).hexdigest() != record['sha256']:
            raise SystemExit('pinned source content hash mismatch: ' + path)
        target = base / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
    patch = ROOT / 'patches/pve-manager-product-title.patch'
    subprocess.run(['patch', '--batch', '--fuzz=0', '--dry-run', '-p1', '-d', str(base), '-i', str(patch)], check=True)
    subprocess.run(['patch', '--batch', '--fuzz=0', '-p1', '-d', str(base), '-i', str(patch)], check=True)
    if '<title>[% nodename %] - COPS OS</title>' not in (base / paths[0]).read_text():
        raise SystemExit('patched document title missing')
    if "title: 'COPS OS'" not in (base / paths[1]).read_text():
        raise SystemExit('patched workspace title missing')
print('Pinned pve-manager title patch: PASS (2 files, zero fuzz). Full rebranding NOT VERIFIED.')
