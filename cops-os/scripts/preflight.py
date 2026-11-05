#!/usr/bin/env python3
"""Read-only build capability probe. A report is never ISO/boot evidence."""
import argparse
import datetime
import hashlib
import json
import os
import platform
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ("xorriso", "qemu-system-x86_64", "proxmox-auto-install-assistant",
         "mmdebstrap", "dpkg-deb", "Rscript", "make", "chroot", "unshare", "mount", "tar", "zstd")


def find_tools():
    tools = {name: shutil.which(name) for name in TOOLS}
    packaged_qemu = Path("/usr/libexec/qemu-kvm")
    if tools["qemu-system-x86_64"] is None and packaged_qemu.is_file() and os.access(packaged_qemu, os.X_OK):
        tools["qemu-system-x86_64"] = str(packaged_qemu)
    return tools


def git(*args):
    result = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True,
                            text=True, timeout=10, check=False)
    return result.stdout.strip() if result.returncode == 0 else None


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def report(workspace, base_iso=None, expected_hash=None):
    workspace = Path(workspace).resolve(strict=True)
    if not workspace.is_dir():
        raise ValueError("workspace must be an existing directory")
    space = shutil.disk_usage(workspace)
    # Use total free space, including reserved space, for a conservative quota.
    used_percent = 100 * (space.total - space.free) / space.total
    tools = find_tools()
    blockers = []
    if used_percent >= 60:
        blockers.append("workspace filesystem is at or above the 60% quota")
    for tool in ("xorriso", "qemu-system-x86_64", "proxmox-auto-install-assistant", "chroot", "unshare", "mount", "tar", "zstd"):
        if tools[tool] is None:
            blockers.append("missing build tool: " + tool)
    iso = None
    if base_iso is None:
        blockers.append("no pinned Proxmox base ISO supplied")
    else:
        path = Path(base_iso).resolve(strict=True)
        if not path.is_file() or path.suffix.lower() != ".iso":
            raise ValueError("base ISO must be a regular .iso file")
        actual_hash = digest(path)
        iso = {"path": str(path), "bytes": path.stat().st_size, "sha256": actual_hash}
        if not expected_hash or actual_hash != expected_hash.lower():
            blockers.append("base ISO digest absent or mismatched")
    blockers.extend([
        "existing COPS direct SQLite consumers are not integrated with a database LXC",
        "mandatory offline LXC images and dependency closure are not built",
        "Proxmox release/package compatibility has not been installation-tested",
        "complete host and installer branding has not been browser/boot verified",
    ])
    sources = {}
    for subtree in (ROOT / "cops-os",):
        for path in sorted(subtree.rglob("*")):
            if path.is_file() and not path.is_symlink() and "__pycache__" not in path.parts:
                sources[str(path.relative_to(ROOT))] = digest(path)
    return {
        "schema": 1, "product": "COPS OS", "target_version": "1.0.0",
        "created_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "source": {"commit": git("rev-parse", "HEAD"), "branch": git("branch", "--show-current"),
                   "status": git("status", "--porcelain"), "files_sha256": sources},
        "build_environment": {"architecture": platform.machine(), "tools": tools,
                              "workspace": str(workspace), "filesystem_used_percent": round(used_percent, 2)},
        "base_iso": iso, "alpha_readiness": "BLOCKED", "blockers": blockers,
        "evidence": {"iso_built": False, "boot_verified": False, "lxc_verified": False,
                     "core_database_integration_verified": False, "deployed": False},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--base-iso")
    parser.add_argument("--base-sha256")
    args = parser.parse_args()
    try:
        result = report(args.workspace, args.base_iso, args.base_sha256)
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        print("preflight: " + str(exc), file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2, sort_keys=True))
    return 2 if result["blockers"] else 0


if __name__ == "__main__":
    sys.exit(main())
