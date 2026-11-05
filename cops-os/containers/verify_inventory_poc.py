#!/usr/bin/env python3
"""Verify actual inventory-domain image runtime in private chroots, not LXC."""
import argparse
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import shutil
import sqlite3
import stat
import subprocess
import sys
import tarfile
import time

SPEC = importlib.util.spec_from_file_location("inventory_builder", Path(__file__).with_name("build_inventory_poc.py"))
builder = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(builder)
KIND = "inventory-domain-poc"


def require(value, message):
    if not value:
        raise ValueError(message)


def load_images(directory, repo):
    """Validate immutable artifacts and primary source; never manufacture PASS."""
    directory = builder.no_symlink_path(directory)
    repo = builder.no_symlink_path(repo)
    manifest_path = builder.no_symlink_path(directory / "inventory-domain-poc-manifest.json")
    require(manifest_path.is_file(), "image manifest required")
    manifest = json.loads(manifest_path.read_text())
    require(isinstance(manifest, dict), "image manifest must be an object")
    require(manifest.get("schema") == 1 and manifest.get("image_kind") == KIND,
            "unsupported image manifest")
    require(manifest.get("lxc_execution_verified") is False and manifest.get("iso_built") is False,
            "build manifest must not preclaim LXC or ISO verification")
    require("verification" not in manifest and "chroot_runtime_verified" not in manifest,
            "build manifest must not preclaim runtime verification")
    packages = builder.no_symlink_path(directory / "packages.tsv")
    require(packages.is_file() and builder.digest(packages) == manifest.get("packages_sha256"),
            "package manifest hash mismatch")
    images = manifest.get("images")
    require(isinstance(images, list) and len(images) == 2 and all(isinstance(item, dict) for item in images),
            "exactly database and client images are required")
    require({item.get("role") for item in images if isinstance(item, dict)} == {"database", "client"},
            "database and client image roles are required")
    identity = manifest.get("service_identity", {})
    require(isinstance(identity, dict) and identity.get("user") == "copsdata" and
            all(type(identity.get(key)) is int and 0 < identity[key] < 65535 for key in ("uid", "gid")),
            "nonroot service identity required")
    for image in images:
        name = image.get("file")
        require(isinstance(name, str) and name == PurePosixPath(name).name and
                name.endswith(".tar.zst") and "\\" not in name,
                "image file must be a tar.zst basename")
        path = builder.no_symlink_path(directory / name)
        require(image.get("image_kind") == KIND and image.get("lxc_execution_verified") is False,
                "invalid image kind or preclaimed LXC verification")
        require("chroot_runtime_verified" not in image,
                "image manifest must not preclaim runtime verification")
        require(path.is_file() and path.stat().st_size == image.get("bytes") and
                builder.digest(path) == image.get("sha256"), "image hash or size mismatch")
        sources = image.get("source_sha256")
        require(isinstance(sources, dict) and bool(sources), "image source references required")
        for relative, expected in sources.items():
            require(isinstance(relative, str) and not relative.startswith("/") and
                    ".." not in PurePosixPath(relative).parts and
                    (relative.startswith("R/") or relative.startswith("cops-os/database/")),
                    "source reference escapes primary repository")
            source = builder.no_symlink_path(repo / relative)
            require(source.is_file() and builder.digest(source) == expected,
                    "primary source differs from image: " + relative)
    return manifest


def validate_archive(path):
    process = subprocess.Popen(["zstd", "-q", "-dc", str(path)], stdout=subprocess.PIPE)
    try:
        with tarfile.open(fileobj=process.stdout, mode="r|") as archive:
            expanded = builder.validate_members(archive)
    except BaseException:
        process.kill()
        process.wait()
        raise
    finally:
        process.stdout.close()
    require(process.wait() == 0, "image decompression failed")
    return expanded


def command(argv, **kwargs):
    return subprocess.run(argv, check=True, text=True, capture_output=True,
                          timeout=kwargs.pop("timeout", 60), **kwargs)


def secret_absent_from_archive(path, secret):
    process = subprocess.Popen(["zstd", "-q", "-dc", str(path)], stdout=subprocess.PIPE)
    needle, previous = secret.encode(), b""
    try:
        for block in iter(lambda: process.stdout.read(1024 * 1024), b""):
            require(needle not in previous + block, "runtime credential unexpectedly present in immutable archive")
            previous = block[-len(needle):]
    except BaseException:
        process.kill()
        process.wait()
        raise
    finally:
        process.stdout.close()
    require(process.wait() == 0, "credential archive inspection failed")


def write(path, text, uid=None, gid=None):
    require(not path.exists() and not path.is_symlink(), "fixture output already exists")
    descriptor = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "w") as output:
        output.write(text)
    if uid is not None:
        os.chown(path, uid, gid)


def private_mounts(root):
    for directory in ("dev", "proc", "run", "sys", "tmp"):
        target = root / directory
        require(target.is_dir() and not target.is_symlink(), "unsafe rootfs mount directory")
    command(["mount", "-t", "tmpfs", "-o", "mode=755,nosuid", "tmpfs", str(root / "dev")])
    for name, minor in (("null", 3), ("zero", 5), ("random", 8), ("urandom", 9)):
        os.mknod(root / "dev" / name, stat.S_IFCHR | 0o666, os.makedev(1, minor))
        (root / "dev" / name).chmod(0o666)
    command(["mount", "-t", "proc", "-o", "nosuid,nodev,noexec", "proc", str(root / "proc")])
    command(["mount", "-t", "tmpfs", "-o", "mode=755,nosuid,nodev", "tmpfs", str(root / "run")])


def chroot_command(root, uid, gid, argv, owner=False):
    environment = ["PATH=/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/state", "LC_ALL=C"]
    if owner:
        environment += ["COPS_SITE_CONFIG=/state/site.json", "COPS_DEV_INSTANCE=1",
                        "COPS_BASE=/opt/COPS", "COPS_SUPERUSERS=ops"]
    return ["chroot", f"--userspec={uid}:{gid}", str(root), "/usr/bin/env", "-i",
            *environment, "/bin/sh", "-c", 'cd /opt/COPS && exec "$@"', "fixture", *argv]


def runtime(args, manifest):
    require(os.readlink("/proc/self/ns/mnt") != args.parent_mnt,
            "a private mount namespace is required before any mount or process")
    command(["mount", "--make-rprivate", "/"])
    work = Path(args.workspace)
    repo = Path(args.repo)
    uid, gid = (manifest["service_identity"][key] for key in ("uid", "gid"))
    roots = {}
    for image in manifest["images"]:
        role = image["role"]
        root = work / role
        root.mkdir(mode=0o755)
        archive = Path(args.images_dir) / image["file"]
        command(["tar", "--use-compress-program=zstd -q -d", "--extract", "--file", str(archive),
                 "--directory", str(root), "--numeric-owner", "--same-owner", "--no-overwrite-dir"], timeout=300)
        for relative, expected in image["source_sha256"].items():
            payload = builder.no_symlink_path(root / "opt/COPS" / relative)
            require(payload.is_file() and builder.digest(payload) == expected, "extracted source provenance mismatch")
        private_mounts(root)
        state = root / "state"
        require(not state.exists() and not state.is_symlink(), "image unexpectedly contains fixture state")
        state.mkdir(mode=0o700)
        os.chown(state, uid, gid)
        roots[role] = root
        builder.quota(work)
    database, client = roots["database"], roots["client"]
    secret = secrets.token_hex(32)
    for image in manifest["images"]:
        secret_absent_from_archive(Path(args.images_dir) / image["file"], secret)
    config = {key: "/state/" + value for key, value in {
        "auth_db": "auth.sqlite", "auth_runtime_db": "runtime.sqlite", "agent_registry": "registry.sqlite",
        "auth_mode_file": "auth-mode.json", "racks_file": "racks.csv", "audit_log": "audit.log",
        "collection_dir": "collection", "collection_merged_file": "collection/all.json", "cache_dir": "cache",
        "config_dir": "config", "lib_dir": "lib", "log_dir": "logs", "bmc_map_file": "bmc-map.txt",
        "bmc_creds_file": "bmc-creds.json", "snmp_creds_file": "snmp-creds.json",
        "clusters_config": "clusters.json", "data_service_token_file": "service-token"}.items()}
    config.update(superusers="ops", app_dir="/opt/COPS")
    write(database / "state/site.json", json.dumps(config), uid, gid)
    write(database / "state/service-token", secret, uid, gid)
    write(database / "state/auth-mode.json", '{"version":1,"mode":"NORMAL"}', uid, gid)
    seed = repo / "cops-os/tests/domain_seed.R"
    destination = database / "opt/COPS/domain_seed_fixture.R"
    require(not destination.exists(), "seed destination unexpectedly exists")
    shutil.copyfile(seed, destination)
    destination.chmod(0o644)
    seed_result = subprocess.run(chroot_command(database, uid, gid,
        ["Rscript", "--vanilla", "/opt/COPS/domain_seed_fixture.R"], owner=True),
        text=True, capture_output=True, timeout=60)
    write(work / "seed.stdout", seed_result.stdout)
    write(work / "seed.stderr", seed_result.stderr)
    require(seed_result.returncode == 0, "fixture seed failed; inspect seed.stderr")
    write(work / "service.stdout", "")
    write(work / "service.stderr", "")
    stdout = (work / "service.stdout").open("r+")
    stderr = (work / "service.stderr").open("r+")
    service = subprocess.Popen(chroot_command(database, uid, gid,
        ["Rscript", "--vanilla", "/opt/COPS/cops-os/database/run.R", "--site-config", "/state/site.json"], owner=True),
        stdout=stdout, stderr=stderr)
    evidence = []
    try:
        port = None
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and service.poll() is None:
            stdout.seek(0)
            for line in stdout.read().splitlines():
                try:
                    value = json.loads(line)
                    if type(value.get("port")) is int and 0 < value["port"] < 65536:
                        port = value["port"]
                except (ValueError, AttributeError):
                    pass
            if port:
                break
            time.sleep(.05)
        require(port is not None, "image data service failed readiness; inspect service.stderr")
        write(client / "state/site.json", json.dumps({"data_service_url": f"http://127.0.0.1:{port}",
            "data_service_token_file": "/state/service-token", "data_service_timeout_s": 5}), uid, gid)
        write(client / "state/service-token", secret, uid, gid)
        def call(operation, arguments, session="fixture-ops"):
            for name, value in (("session", session), ("request.json", json.dumps({"operation": operation, "args": arguments}))):
                target = client / "state" / name
                if target.exists():
                    target.unlink()
                write(target, value, uid, gid)
            result = subprocess.run(chroot_command(client, uid, gid,
                ["Rscript", "--vanilla", "/opt/COPS/cops-os/database/core-cli.R", "/state/site.json",
                 "/state/session", "/state/request.json"]), capture_output=True, text=True, timeout=20)
            require(result.returncode in (0, 2), "image client process failed")
            return json.loads(result.stdout)
        row = call("inventory.row.read", {"hostname": "isolated-node"})
        require(row.get("ok") is True and row["data"]["rack"] == "KH01", "initial inventory read failed")
        evidence.append("client image read through owner image with real session")
        save = {"hostname": "isolated-node", "row": {"hostname": "isolated-node", "rack": "KH09",
            "ru": "30", "height": "2", "profile": "cpu", "bmc_ip": "192.0.2.10",
            "bmc_user": "root", "bmc_check": "open"}, "expected": {"rack": "KH01", "ru": "10"}}
        denied = call("inventory.row.save", save, "fixture-reader")
        require(denied.get("ok") is False and denied.get("error", {}).get("code") == "access_denied", "viewer mutation must be denied")
        evidence.append("viewer save denied by fresh server authorization")
        changed = call("inventory.row.save", save)
        require(changed.get("ok") is True and changed["data"].get("csv_exported") is True, "placement transaction failed")
        again = call("inventory.row.read", {"hostname": "isolated-node"})
        require(again.get("ok") is True and again["data"]["rack"] == "KH09" and again["data"]["ru"] == "30", "fresh client reload lost placement")
        stale = call("inventory.row.save", save)
        require(stale.get("ok") is False and stale.get("error", {}).get("code") == "inventory_conflict", "stale expectation must conflict")
        with sqlite3.connect(database / "state/registry.sqlite") as connection:
            require(connection.execute("SELECT rack,ru,height FROM rack_placements").fetchall() == [("KH09", 30, 2)], "canonical placement differs")
        require("isolated-node,KH09,30,2" in (database / "state/racks.csv").read_text(), "CSV projection differs")
        evidence.append("placement write, canonical DB, CSV export and fresh client read agree; stale write rejected")
        require(not list((client / "state").glob("*.sqlite*")), "client unexpectedly contains local fixture database")
        with sqlite3.connect(database / "state/runtime.sqlite") as connection:
            connection.execute("UPDATE auth_sessions SET status='REVOKED' WHERE username='ops'")
        revoked = call("inventory.row.read", {"hostname": "isolated-node"})
        require(revoked.get("ok") is False and revoked.get("error", {}).get("code") == "access_denied",
                "revoked session must be denied")
        evidence.append("runtime session revocation enforced on next client process")
        evidence.append("injected runtime credential absent from both immutable archive streams")
        require(service.poll() is None, "data service unexpectedly exited")
    finally:
        if service.poll() is None:
            service.terminate()
            try:
                service.wait(timeout=5)
            except subprocess.TimeoutExpired:
                service.kill()
                service.wait(timeout=5)
        stdout.close()
        stderr.close()
    builder.quota(work)
    report = {"schema": 1, "image_kind": KIND, "scope": "isolated chroot rootfs runtime",
              "chroot_runtime_verified": True, "lxc_execution_verified": False, "iso_built": False,
              "image_sha256": {image["role"]: image["sha256"] for image in manifest["images"]},
              "seed_sha256": builder.digest(seed), "checks": evidence,
              "limitations": ["not Proxmox LXC", "not complete COPS Core", "not container network isolation",
                              "no UI, offline installation, persistent LXC volume or production readiness proof"]}
    write(work / "verification.json", json.dumps(report, indent=2) + "\n")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--images-dir", required=True)
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--repo", default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument("--inside", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--parent-mnt", help=argparse.SUPPRESS)
    args = parser.parse_args()
    try:
        require(os.geteuid() == 0, "root required for private chroot runtime verification")
        for tool in ("zstd", "tar", "unshare", "mount", "chroot"):
            require(shutil.which(tool), "missing runtime verifier dependency: " + tool)
        manifest = load_images(args.images_dir, args.repo)
        if args.inside:
            require(bool(args.parent_mnt), "parent mount namespace reference required")
            print(json.dumps(runtime(args, manifest), indent=2))
            return 0
        workspace = builder.validate_workspace(args.workspace)
        expanded = sum(validate_archive(Path(args.images_dir) / image["file"]) for image in manifest["images"])
        builder.quota(workspace, expanded + 256 * 1024 ** 2)
        parent = os.readlink("/proc/self/ns/mnt")
        argv = ["unshare", "--mount", "--pid", "--fork", "--kill-child", "--propagation", "private",
                sys.executable, str(Path(__file__).resolve()), "--inside", "--parent-mnt", parent,
                "--images-dir", str(Path(args.images_dir).resolve()), "--workspace", str(workspace),
                "--repo", str(Path(args.repo).resolve())]
        return subprocess.run(argv, check=False).returncode
    except (OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as exc:
        print("image verification: " + str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
