#!/usr/bin/env python3
"""Isolated upstream ISO KVM console. This does not build or verify COPS OS."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time

REPOSITORY = Path(__file__).resolve().parents[2]
# Operator directive: bulk lab scratch lives on /mnt/labdata with no quota.
LABDATA = Path("/mnt/labdata")
DISK_BYTES = 64 * 1024 ** 3


def safe_path(value):
    path = Path(os.path.abspath(value))
    if any(part.is_symlink() for part in (path, *path.parents)):
        raise ValueError("symlink paths are not accepted")
    if any(c in str(path) for c in (",", "\n", "\r")):
        raise ValueError("path contains unsupported QEMU option characters")
    return path


def private_file(path, value):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as handle:
        handle.write(value)
        handle.flush()
        os.fsync(handle.fileno())


def executable(requested=None):
    candidates = [requested] if requested else [shutil.which("qemu-system-x86_64"), "/usr/libexec/qemu-kvm"]
    for candidate in candidates:
        if candidate:
            path = safe_path(candidate)
            if path.is_file() and os.access(path, os.X_OK):
                return str(path)
    raise ValueError("KVM-capable QEMU executable is unavailable")


def firmware_reference(value):
    path = safe_path(value)
    if not path.is_file() or path.stat().st_size == 0:
        raise ValueError("firmware source must be a nonempty regular file")
    checksum = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            checksum.update(block)
    return {"path": str(path), "sha256": checksum.hexdigest(), "bytes": path.stat().st_size}


def prepare(iso, sha256, workspace, vnc_port, qemu=None,
            firmware_code=None, firmware_vars_template=None, answer_image=None,
            allow_host_net=False):
    """Validate all launch inputs without creating files or starting a VM."""
    image = safe_path(iso)
    work = safe_path(workspace)
    if answer_image is not None:
        answer_image = safe_path(answer_image)
        if not answer_image.is_file():
            raise ValueError("answer image must be a regular file")
    if bool(firmware_code) != bool(firmware_vars_template):
        raise ValueError("firmware code and variable template must be supplied together")
    firmware = None
    if firmware_code:
        firmware = {"code": firmware_reference(firmware_code),
                    "vars_template": firmware_reference(firmware_vars_template)}
        if firmware["code"]["path"] == firmware["vars_template"]["path"]:
            raise ValueError("firmware code and variable template must be different files")
    if not image.is_file() or image.suffix.lower() != ".iso":
        raise ValueError("ISO must be a regular .iso file")
    if not isinstance(sha256, str) or re.fullmatch(r"[0-9a-fA-F]{64}", sha256) is None:
        raise ValueError("an explicit SHA-256 digest is required")
    checksum = hashlib.sha256()
    with image.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            checksum.update(block)
    digest = checksum.hexdigest()
    if digest != sha256.lower():
        raise ValueError("ISO checksum mismatch")
    allowed = (REPOSITORY, Path(tempfile.gettempdir()).resolve(), LABDATA)
    if not any(work != root and root in work.parents for root in allowed):
        raise ValueError("workspace must be beneath the repository, temporary, or labdata directories")
    if not work.is_dir() or any(work.iterdir()):
        raise ValueError("workspace must be an existing empty directory")
    info = work.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("workspace must be owner-only")
    if len(str(work / "qmp.sock").encode()) >= 100:
        raise ValueError("workspace path is too long for a QMP socket")
    usage = shutil.disk_usage(work)
    firmware_bytes = firmware["vars_template"]["bytes"] if firmware else 0
    if LABDATA not in work.parents and \
            usage.total - usage.free + DISK_BYTES + firmware_bytes >= usage.total * .60:
        raise ValueError("projected 64 GiB disk allocation reaches the 60% quota")
    if type(vnc_port) is not int or not 5900 <= vnc_port <= 65535:
        raise ValueError("VNC port must be between 5900 and 65535")
    with socket.socket() as reservation:
        reservation.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        reservation.bind(("127.0.0.1", vnc_port))
    if not os.access("/dev/kvm", os.R_OK | os.W_OK):
        raise ValueError("/dev/kvm must be readable and writable")
    program = executable(qemu)
    argv = [program, "-name", "cops-upstream-iso-fixture", "-machine", "q35", "-enable-kvm", "-cpu", "host",
            "-smp", "4", "-m", "4096", "-S", "-no-reboot", "-no-shutdown",
            "-display", "none", "-vnc", f"127.0.0.1:{vnc_port - 5900},password=on",
            "-qmp", f"unix:{work / 'qmp.sock'},server=on,wait=off",
            "-drive", f"file={work / 'disk.raw'},format=raw,if=virtio",
            "-drive", f"file={image},media=cdrom,readonly=on", "-boot", "d",
            "-netdev", "user,id=isolated,restrict=off" if allow_host_net else "user,id=isolated,restrict=on",
            "-device", "virtio-net-pci,netdev=isolated",
            "-monitor", "none", "-serial", f"file:{work / 'serial.log'}"]
    if firmware:
        argv.extend(["-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={firmware['code']['path']}",
                     "-drive", f"if=pflash,format=raw,unit=1,file={work / 'firmware-vars.fd'}"])
    if answer_image is not None:
        # USB-attached answer volume: the upstream auto-installer's 'partition'
        # fetch mode scans removable media for the proxmox-ais filesystem label.
        argv.extend(["-device", "qemu-xhci,id=xhci",
                     "-drive", f"if=none,id=answer0,format=raw,readonly=on,file={answer_image}",
                     "-device", "usb-storage,bus=xhci.0,drive=answer0"])
    return {"schema": 1, "purpose": "upstream ISO console; not COPS OS acceptance",
            "iso": str(image), "iso_sha256": digest, "workspace": str(work),
            "vnc_port": vnc_port, "argv": argv, "disk_bytes": DISK_BYTES,
            "firmware": firmware, "answer_image": str(answer_image) if answer_image else None}


class QMP:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(5)
        try:
            self.socket.connect(str(path))
            self.stream = self.socket.makefile("rwb")
            greeting = self._read()
            if "QMP" not in greeting:
                raise ValueError("QMP greeting missing")
            self.command("qmp_capabilities")
        except BaseException:
            if hasattr(self, "stream"):
                self.stream.close()
            self.socket.close()
            raise

    def _read(self):
        line = self.stream.readline(1024 * 1024 + 1)
        if not line or len(line) > 1024 * 1024:
            raise ValueError("invalid or oversized QMP response")
        return json.loads(line)

    def command(self, name, arguments=None):
        message = {"execute": name, "id": secrets.token_hex(8)}
        if arguments is not None:
            message["arguments"] = arguments
        self.stream.write(json.dumps(message).encode() + b"\n")
        self.stream.flush()
        deadline = time.monotonic() + 10
        for _ in range(100):
            if time.monotonic() >= deadline:
                raise ValueError("QMP response deadline exceeded")
            response = self._read()
            if response.get("id") == message["id"]:
                if "error" in response:
                    raise ValueError("QMP operation failed: " + name)
                return response["return"]
        raise ValueError("QMP event limit exceeded")

    def close(self):
        self.stream.close()
        self.socket.close()


def start(plan):
    """Launch only this new fixture, paused until a VNC password is configured."""
    work = safe_path(plan["workspace"])
    if any(work.iterdir()):
        raise ValueError("workspace became occupied; refusing launch")
    firmware = plan.get("firmware")
    if firmware:
        for reference in firmware.values():
            if firmware_reference(reference["path"]) != reference:
                raise ValueError("firmware source changed since preflight")
        destination = work / "firmware-vars.fd"
        fd = os.open(destination, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as target, Path(firmware["vars_template"]["path"]).open("rb") as source:
            shutil.copyfileobj(source, target)
            target.flush()
            os.fsync(target.fileno())
        if firmware_reference(destination)["sha256"] != firmware["vars_template"]["sha256"]:
            raise ValueError("private firmware variables copy failed verification")
    password = secrets.token_urlsafe(6)  # VNC's protocol uses eight characters.
    private_file(work / "vnc-password", password + "\n")
    fd = os.open(work / "disk.raw", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "wb") as disk:
        disk.truncate(DISK_BYTES)
    with (work / "qemu.log").open("xb") as log:
        process = subprocess.Popen(plan["argv"], stdin=subprocess.DEVNULL, stdout=log,
                                   stderr=subprocess.STDOUT, start_new_session=True)
    plan = dict(plan, pid=process.pid, console_ready=False)
    private_file(work / "metadata.json", json.dumps(plan, indent=2) + "\n")
    connection = None
    try:
        for _ in range(100):
            if process.poll() is not None:
                raise ValueError("QEMU exited; inspect private qemu.log")
            try:
                connection = QMP(work / "qmp.sock")
                break
            except (FileNotFoundError, ConnectionRefusedError):
                time.sleep(.1)
        if connection is None:
            raise ValueError("QMP readiness deadline exceeded; fixture may remain paused")
        connection.command("set_password", {"protocol": "vnc", "password": password, "connected": "keep"})
        connection.command("cont")
        plan["console_ready"] = True
        # Preserve startup metadata; readiness is returned as observed evidence.
        return plan
    finally:
        if connection:
            connection.close()


def inspect(workspace, screenshot=False):
    work = safe_path(workspace)
    info = work.stat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("workspace must be an owner-only directory")
    metadata = safe_path(work / "metadata.json")
    if metadata.stat().st_mode & 0o077:
        raise ValueError("metadata must be owner-only")
    record = json.loads(metadata.read_text())
    if record.get("workspace") != str(work) or record.get("schema") != 1:
        raise ValueError("workspace metadata mismatch")
    connection = QMP(safe_path(work / "qmp.sock"))
    try:
        result = {name: connection.command("query-" + name) for name in ("status", "kvm", "vnc")}
        if screenshot:
            destination = work / ("screen-" + secrets.token_hex(8) + ".ppm")
            connection.command("screendump", {"filename": str(destination)})
            destination.chmod(0o600)
            result["screenshot"] = str(destination)
        return result
    finally:
        connection.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--iso")
    parser.add_argument("--sha256")
    parser.add_argument("--qemu")
    parser.add_argument("--firmware-code")
    parser.add_argument("--firmware-vars-template")
    parser.add_argument("--answer-image",
                        help="raw image (e.g. FAT32 labeled proxmox-ais with answer.toml) attached read-only via USB storage")
    parser.add_argument("--vnc-port", type=int)
    parser.add_argument("--inspect", action="store_true")
    parser.add_argument("--screenshot", action="store_true")
    args = parser.parse_args()
    try:
        if args.inspect:
            result = inspect(args.workspace, args.screenshot)
        else:
            if not args.iso or not args.sha256 or args.vnc_port is None or args.screenshot:
                parser.error("start requires --iso --sha256 --vnc-port; --screenshot requires --inspect")
            result = start(prepare(args.iso, args.sha256, args.workspace, args.vnc_port, args.qemu,
                                   args.firmware_code, args.firmware_vars_template,
                                   answer_image=args.answer_image))
        print(json.dumps(result, indent=2))
        return 0
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print("kvm-console: " + str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
