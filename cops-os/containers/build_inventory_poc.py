#!/usr/bin/env python3
"""Build two real LXC rootfs archives for inventory-domain-poc only.

This is not a full COPS Core image, offline dependency closure, ISO or LXC
execution proof. Package versions are recorded; live signed apt repositories
mean SOURCE_DATE_EPOCH normalizes tar metadata, not reproducible dependencies.
"""
import argparse
import datetime
import hashlib
import ipaddress
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tarfile

REPO = Path(__file__).resolve().parents[2]
IMAGE_KIND = "inventory-domain-poc"
VERSION = "0.1.0"
PROJECTED_BYTES = 4 * 1024 ** 3
PACKAGES = ("r-base-core", "r-cran-dbi", "r-cran-rsqlite", "r-cran-httpuv",
            "r-cran-jsonlite", "r-cran-openssl", "r-cran-yaml", "r-cran-curl",
            "r-cran-processx", "r-cran-digest", "r-cran-sodium")


def digest(path, algorithm="sha256"):
    h = hashlib.new(algorithm)
    with Path(path).open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def no_symlink_path(path):
    path = Path(os.path.abspath(path))
    for item in (path, *path.parents):
        if item.is_symlink():
            raise ValueError("symlink path is prohibited: " + str(item))
    return path


def quota(path, projected=0):
    space = shutil.disk_usage(path)
    if (space.total - space.free + projected) / space.total >= .60:
        raise ValueError("filesystem would reach the 60% quota")


def validate_workspace(path):
    path = no_symlink_path(path)
    if path == REPO or path == Path("/tmp") or not (path.is_relative_to(Path("/tmp")) or path.is_relative_to(REPO)):
        raise ValueError("workspace must be beneath /tmp or the repository")
    info = path.stat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError("workspace must be an existing owned mode0700 directory")
    if next(path.iterdir(), None) is not None:
        raise ValueError("workspace must be empty")
    quota(path, PROJECTED_BYTES)
    return path


def member_path(name):
    if not isinstance(name, str) or not name or "\x00" in name or name.startswith("/"):
        raise ValueError("absolute or empty archive member")
    value = PurePosixPath(name)
    if ".." in value.parts:
        raise ValueError("archive member contains traversal")
    return value


def validate_members(members):
    """Allow normal rootfs links, never archive writes through symlink parents."""
    names, symlinks, total = set(), set(), 0
    for member in members:
        path = member_path(member.name)
        if path in names and not member.isdir():
            raise ValueError("duplicate archive member")
        names.add(path)
        if not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
            raise ValueError("special archive members are prohibited")
        if member.issym():
            symlinks.add(path)
            link = PurePosixPath(member.linkname)
            if not member.linkname or "\x00" in member.linkname:
                raise ValueError("empty archive symlink")
            # Absolute targets are container-relative at runtime. No archive
            # member may traverse such a link during extraction (checked below).
            parts = [] if link.is_absolute() else list(path.parent.parts)
            for component in link.parts:
                if component in ("/", "."):
                    continue
                if component == "..":
                    if not parts:
                        raise ValueError("escaping relative archive symlink")
                    parts.pop()
                else:
                    parts.append(component)
        elif member.islnk():
            member_path(member.linkname)
        if member.isfile():
            total += member.size
            if member.size < 0 or total > 2 * 1024 ** 3:
                raise ValueError("template expanded size exceeds 2GiB")
    for path in names:
        if any(parent in symlinks for parent in path.parents):
            raise ValueError("archive member traverses a symlink")
    return total


def validate_template(path, expected):
    path = no_symlink_path(path)
    if not path.is_file() or not re.fullmatch(r"[0-9a-f]{128}", expected):
        raise ValueError("regular template and explicit lowercase SHA512 required")
    if digest(path, "sha512") != expected:
        raise ValueError("base template SHA512 mismatch")
    proc = subprocess.Popen(["zstd", "-q", "-dc", str(path)], stdout=subprocess.PIPE)
    try:
        with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
            total = validate_members(archive)
    except BaseException:
        proc.kill()
        proc.wait()
        raise
    finally:
        proc.stdout.close()
    if proc.wait() != 0:
        raise ValueError("template decompression failed")
    return path, total


def safe_target(root, relative):
    path = root / relative
    if not path.resolve().is_relative_to(root.resolve()):
        raise ValueError("rootfs output path escapes root")
    return path


def write(root, relative, data, mode=0o644):
    path = safe_target(root, relative)
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        raise ValueError("refusing to write through rootfs symlink")
    path.write_text(data)
    path.chmod(mode)


def source_payload(root, role):
    dest = safe_target(root, "opt/COPS")
    dest.mkdir(parents=True, exist_ok=True)
    files = list((REPO / "R").rglob("*.R")) if role == "database" else [REPO / "R" / name for name in ("utils.R", "site.R", "data_service_client.R")]
    files += list((REPO / "cops-os/database").glob("*.R")) if role == "database" else [REPO / "cops-os/database/core-cli.R"]
    hashes = {}
    for path in sorted(files):
        no_symlink_path(path)
        relative = path.relative_to(REPO)
        target = safe_target(root, "opt/COPS/" + str(relative))
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
        target.chmod(0o644)
        hashes[str(relative)] = digest(target)
        if hashes[str(relative)] != digest(path):
            raise ValueError("source changed while staging payload")
    return hashes


def image_manifest(role, image, sources):
    return {"image_kind": IMAGE_KIND, "role": role, "version": VERSION,
            "file": image.name, "bytes": image.stat().st_size, "sha256": digest(image),
            "source_sha256": sources, "lxc_execution_verified": False,
            "limitations": ["inventory domain proof only; not full COPS Core",
                            "TLS listener binds all interfaces; operator cert provisioning is deployment-side",
                            "no credentials, production configuration or persistent database included",
                            "live signed apt resolution; dependency versions are not reproducibly pinned"]}


def command(argv, workspace):
    """Monitor quota while a heavy child operation runs; stop its process group."""
    import signal
    proc = subprocess.Popen(argv, start_new_session=True)
    try:
        while True:
            try:
                status = proc.wait(timeout=1)
                if status:
                    raise subprocess.CalledProcessError(status, argv)
                quota(workspace)
                return
            except subprocess.TimeoutExpired:
                quota(workspace)
    except BaseException:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
        raise


def build(args):
    if os.geteuid() != 0:
        raise ValueError("root is required for isolated chroot image construction")
    for name in ("tar", "zstd", "unshare", "mount", "chroot"):
        if shutil.which(name) is None:
            raise ValueError("missing image build tool: " + name)
    if args.source_date_epoch < 0:
        raise ValueError("SOURCE_DATE_EPOCH must not be negative")
    workspace = validate_workspace(args.workspace)
    base, expanded = validate_template(args.base_template, args.base_sha512)
    dns = [str(ipaddress.ip_address(value)) for value in args.dns_server]
    if not dns:
        raise ValueError("explicit reachable DNS server required")
    root = workspace / "rootfs"
    root.mkdir(mode=0o700)
    output = workspace / "images.partial"
    output.mkdir(mode=0o700)
    command(["tar", "--use-compress-program=zstd -q -d", "--extract", "--file", str(base),
             "--directory", str(root), "--numeric-owner", "--same-owner", "--no-overwrite-dir"], workspace)
    for directory in ("dev", "proc", "sys", "run", "etc", "usr"):
        target = root / directory
        if target.is_symlink() or not target.is_dir():
            raise ValueError("rootfs mount/runtime directories must be real directories")
    release = safe_target(root, "etc/os-release").read_text()
    if not re.search(r'^ID=debian$', release, re.M) or not re.search(r'^VERSION_ID="?13"?$', release, re.M):
        raise ValueError("only Debian13 templates are supported")
    write(root, "etc/resolv.conf", "".join("nameserver " + server + "\n" for server in dns))
    write(root, "usr/sbin/policy-rc.d", "#!/bin/sh\nexit 101\n", 0o755)
    command(["bash", str(Path(__file__).with_name("build-rootfs.sh")), str(root)], workspace)
    package_list = subprocess.check_output(["chroot", str(root), "dpkg-query", "-W", "-f=${Package}\\t${Version}\\t${Architecture}\\n"], text=True)
    (output / "packages.tsv").write_text(package_list)
    identity = next(line.split(":") for line in (root / "etc/passwd").read_text().splitlines() if line.startswith("copsdata:"))
    service_identity = {"user": "copsdata", "uid": int(identity[2]), "gid": int(identity[3])}
    manifests = []
    for role, stem in (("database", "cops-database-domain"), ("client", "cops-core-domain-client")):
        if role == "client":
            shutil.rmtree(root / "opt/COPS")
            (root / "etc/systemd/system/cops-database-domain.service").unlink()
            (root / "etc/systemd/system/multi-user.target.wants/cops-database-domain.service").unlink()
            (root / "etc/systemd/system/cops-database-tls.service").unlink()
            (root / "etc/systemd/system/multi-user.target.wants/cops-database-tls.service").unlink()
        sources = source_payload(root, role)
        write(root, "etc/cops-image.json", json.dumps({"image_kind": IMAGE_KIND, "role": role, "version": VERSION}, indent=2) + "\n")
        if role == "database":
            write(root, "etc/systemd/system/cops-database-domain.service", """[Unit]
Description=COPS inventory-domain proof service
After=network.target
ConditionPathExists=/etc/cops-data/site.yml
[Service]
User=copsdata
Group=copsdata
ExecStart=/usr/bin/Rscript --vanilla /opt/COPS/cops-os/database/run.R --site-config /etc/cops-data/site.yml --port 8091
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/var/lib/cops-data /var/log/cops-data
[Install]
WantedBy=multi-user.target
""")
            unit = root / "etc/systemd/system/multi-user.target.wants/cops-database-domain.service"
            unit.parent.mkdir(parents=True, exist_ok=True)
            unit.symlink_to("../cops-database-domain.service")
            # TLS terminator — the R service stays loopback; the proxy owns the
            # container's private-fabric address. certs live under /etc/cops-data.
            write(root, "etc/systemd/system/cops-database-tls.service", """[Unit]
Description=COPS data-domain TLS listener
After=cops-database-domain.service
Requires=cops-database-domain.service
ConditionPathExists=/etc/cops-data/server.crt

[Service]
User=copsdata
Group=copsdata
ExecStart=/usr/bin/python3 /opt/COPS/cops-os/database/tls_proxy.py --bind 0.0.0.0 --port 8443 --cert /etc/cops-data/server.crt --key /etc/cops-data/server.key --target-port 8091
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
[Install]
WantedBy=multi-user.target
""")
            tls_unit = root / "etc/systemd/system/multi-user.target.wants/cops-database-tls.service"
            tls_unit.symlink_to("../cops-database-tls.service")
        image = output / f"{stem}-{VERSION}-amd64.tar.zst"
        command(["tar", "--sort=name", "--format=posix", "--pax-option=delete=atime,delete=ctime",
                 "--mtime=@" + str(args.source_date_epoch), "--numeric-owner", "--use-compress-program=zstd -q -T1 -3",
                 "--create", "--file", str(image), "--directory", str(root), "."], workspace)
        command(["zstd", "-q", "--test", str(image)], workspace)
        manifests.append(image_manifest(role, image, sources))
    report = {"schema": 1, "image_kind": IMAGE_KIND, "version": VERSION,
              "created_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
              "base_template": {"file": base.name, "sha512": args.base_sha512, "expanded_bytes": expanded},
              "source_date_epoch": args.source_date_epoch, "reproducible_dependency_resolution": False,
              "packages_sha256": digest(output / "packages.tsv"), "service_identity": service_identity, "images": manifests,
              "iso_built": False, "lxc_execution_verified": False}
    (output / "inventory-domain-poc-manifest.json").write_text(json.dumps(report, indent=2) + "\n")
    quota(workspace)
    output.rename(workspace / "images")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-template", required=True, type=Path)
    parser.add_argument("--base-sha512", required=True)
    parser.add_argument("--workspace", required=True, type=Path)
    parser.add_argument("--dns-server", required=True, action="append")
    parser.add_argument("--source-date-epoch", type=int, default=0)
    args = parser.parse_args()
    try:
        result = build(args)
    except (OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as exc:
        print("inventory image build failed: " + str(exc), file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
