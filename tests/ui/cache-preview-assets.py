"""Cache the exact public logo referenced by the real email template.

Run before a network-isolated browser fixture. No application template or
image is substituted; provenance and SHA256 accompany the downloaded bytes.
"""
import datetime
import hashlib
import json
import pathlib
import re
import urllib.request

repo = pathlib.Path(__file__).resolve().parents[2]
template = repo / 'www/brand/email/cops-email-wrapper.html'
source = template.read_text()
match = re.search(r'https://[^"\s<>]+/cwru_logo_primary_white\.png', source)
if not match:
    raise SystemExit('Source template logo URL was not found')
url = match.group(0)
with urllib.request.urlopen(url, timeout=30) as response:
    payload = response.read(2_000_001)
if not payload.startswith(b'\x89PNG\r\n\x1a\n') or len(payload) > 2_000_000:
    raise SystemExit('Expected a bounded PNG response')
out = repo / 'tests/ui/results/mission-control-preview-assets'
out.mkdir(parents=True, exist_ok=True)
name = 'cwru_logo_primary_white.png'
(out / name).write_bytes(payload)
manifest = dict(url=url, file=name, sha256=hashlib.sha256(payload).hexdigest(),
                size=len(payload), source='www/brand/email/cops-email-wrapper.html',
                fetched_at=datetime.datetime.now(datetime.timezone.utc).isoformat())
(out / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(json.dumps(manifest))
