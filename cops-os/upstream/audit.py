#!/usr/bin/env python3
"""Record or revalidate immutable official Proxmox source references.

No source checkout, host modification, or package installation is performed.
A verified source reference is not proof of binary release compatibility.
"""
import argparse
import concurrent.futures
import datetime
import json
import pathlib
import re
import urllib.parse
import urllib.request

REPOSITORIES = ('pve-installer', 'pve-manager', 'pve-container', 'pve-storage',
                'pve-cluster', 'pve-ha-manager', 'pve-access-control',
                'pve-common', 'pve-network', 'pve-docs')
API = 'https://api.github.com/repos/proxmox/'


def fetch(path):
    request = urllib.request.Request(API + path, headers={
        'Accept': 'application/vnd.github+json', 'User-Agent': 'COPS-OS-upstream-audit/1'})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def inspect(name):
    info = fetch(name)
    branch = info['default_branch']
    commit = fetch(name + '/commits/' + urllib.parse.quote(branch, safe=''))
    tags = fetch(name + '/tags?per_page=100')
    branches = fetch(name + '/branches?per_page=100')
    return dict(repository='https://github.com/proxmox/' + name,
                name=name, default_branch=branch, revision=commit['sha'],
                commit_date=commit['commit']['committer']['date'],
                archived=info['archived'], pushed_at=info['pushed_at'],
                branches=[{'name': b['name'], 'revision': b['commit']['sha']} for b in branches],
                reference_page_limit=100,
                tags=[{'name': tag['name'], 'revision': tag['commit']['sha']} for tag in tags],
                compatibility='NOT_VALIDATED')


def validate(manifest):
    components = manifest['components']
    if manifest.get('schema_version') != 1:
        raise ValueError('unsupported source manifest schema')
    if len(components) != len(REPOSITORIES) or {c['name'] for c in components} != set(REPOSITORIES):
        raise ValueError('manifest must contain all ten unique mandatory upstream repositories')
    for component in components:
        name = component['name']
        if component['repository'] != 'https://github.com/proxmox/' + name:
            raise ValueError('non-authoritative repository: ' + name)
        if not re.fullmatch('[0-9a-f]{40}', component['revision']):
            raise ValueError('immutable commit SHA required: ' + name)
    return components


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--refresh', type=pathlib.Path, help='explicitly record a new audit snapshot')
    group.add_argument('--verify', type=pathlib.Path, help='verify recorded SHAs exist upstream; never repin')
    group.add_argument('--check', type=pathlib.Path, help='validate manifest structure offline')
    args = parser.parse_args()
    if args.refresh:
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            components = list(pool.map(inspect, REPOSITORIES))
        manifest = dict(schema_version=1, captured_at=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                        purpose='Source audit snapshot; not a release compatibility assertion', components=components)
        validate(manifest)
        args.refresh.parent.mkdir(parents=True, exist_ok=True)
        temporary = args.refresh.with_suffix('.json.tmp')
        temporary.write_text(json.dumps(manifest, indent=2) + '\n')
        temporary.replace(args.refresh)
        print('Recorded 10 immutable source references; binary compatibility NOT VALIDATED')
        return
    path = args.verify or args.check
    components = validate(json.loads(path.read_text()))
    if args.verify:
        for component in components:
            observed = fetch(component['name'] + '/commits/' + component['revision'])
            if observed['sha'] != component['revision']:
                raise ValueError('upstream SHA mismatch: ' + component['name'])
            print(component['name'] + ': ' + component['revision'] + ' EXISTS')
    print('Source manifest valid; binary compatibility NOT VALIDATED')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError) as exc:
        raise SystemExit('upstream audit failed: ' + str(exc))
