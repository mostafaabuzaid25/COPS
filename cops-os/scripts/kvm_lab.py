#!/usr/bin/env python3
"""Repeatable KVM lab bring-up for the COPS OS Proxmox test environment.

Subcommands:
  iso     Build the unattended-install media: proxmox-ais answer volume
          (FAT32 image) and an ISO copy carrying auto-installer-mode.toml
          plus a proxmox-first-boot provisioning hook.
  install Launch the isolated install fixture via kvm_console, then poll
          QMP until the guest powers off.
  boot    Relaunch the installed disk (no ISO) with SSH host forwarding.
  verify  Assert SSH reachability and basic PVE state inside the guest.

This is lab tooling only; it does not produce or verify a COPS OS release.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from kvm_console import QMP, prepare, start  # noqa: E402


def run(argv):
    return subprocess.run(argv, check=True, capture_output=True, text=True)


def build_answer_volume(answer_toml, image, label="PROXMOX-AIS", mib=16):
    image = Path(image)
    run(["dd", "if=/dev/zero", f"of={image}", "bs=1M", f"count={mib}", "status=none"])
    run(["mkfs.vfat", "-n", label, str(image)])
    run(["mcopy", "-i", str(image), str(answer_toml), "::"])


def inject(iso, mapping):
    """xorriso in-place file injection, same mechanism as prepare-iso."""
    result = subprocess.run(
        ["xorriso", "-boot_image", "any", "keep", "-dev", str(iso)]
        + [arg for pair in mapping for arg in ("-map", str(pair[0]), pair[1])],
        check=True, capture_output=True, text=True)
    return result.stdout


def cmd_iso(args):
    build_answer_volume(args.answer, args.answer_image)
    inject(args.iso, [(args.mode_toml, "/auto-installer-mode.toml"),
                      (args.first_boot, "/proxmox-first-boot")])
    print(json.dumps({"answer_image": str(args.answer_image), "iso": str(args.iso)}))


def wait_poweroff(workspace, timeout=900):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            connection = QMP(Path(workspace) / "qmp.sock")
            try:
                state = connection.command("query-status")
            finally:
                connection.close()
            if state.get("status") == "shutdown":
                return True
        except (FileNotFoundError, ConnectionRefusedError, OSError):
            pass
        time.sleep(10)
    return False


def cmd_install(args):
    plan = prepare(args.iso, args.sha256, args.workspace, args.vnc_port,
                   firmware_code=args.firmware_code,
                   firmware_vars_template=args.firmware_vars_template,
                   answer_image=args.answer_image,
                   allow_host_net=args.allow_host_net)
    plan = start(plan)
    powered_off = wait_poweroff(args.workspace)
    print(json.dumps({"console_ready": plan["console_ready"],
                      "powered_off": powered_off}))
    return 0 if powered_off else 2


def cmd_boot(args):
    work = Path(args.workspace).resolve()
    argv = ["/usr/libexec/qemu-kvm", "-name", f"cops-pve-{work.name}",
            "-machine", "q35", "-enable-kvm", "-cpu", "host",
            "-smp", str(args.smp), "-m", str(args.memory),
            "-display", "none", "-vnc", f"127.0.0.1:{args.display},password=on",
            "-qmp", f"unix:{work / 'qmp.sock'},server=on,wait=off",
            "-drive", f"file={work / 'disk.raw'},format=raw,if=virtio",
            "-netdev", f"user,id=n0,hostfwd=tcp:127.0.0.1:{args.ssh_port}-:22",
            "-device", "virtio-net-pci,netdev=n0",
            "-monitor", "none", "-serial", f"file:{work / 'serial.log'}",
            "-drive", "if=pflash,format=raw,unit=0,readonly=on,"
                      f"file={args.firmware_code}",
            "-drive", "if=pflash,format=raw,unit=1,"
                      f"file={work / 'firmware-vars.fd'}",
            "-daemonize"]
    subprocess.run(argv, check=True)
    time.sleep(1)
    connection = QMP(work / "qmp.sock")
    try:
        connection.command("set_password", {"protocol": "vnc",
                                            "password": args.vnc_password,
                                            "connected": "keep"})
    finally:
        connection.close()
    print(json.dumps({"vnc": f"127.0.0.1:{args.display}",
                      "ssh": f"127.0.0.1:{args.ssh_port}"}))


def cmd_verify(args):
    result = subprocess.run(
        ["ssh", "-i", args.key, "-o", "BatchMode=yes",
         "-o", "StrictHostKeyChecking=no", "-p", str(args.ssh_port),
         f"root@{args.host}", "pveversion && pct list"],
        capture_output=True, text=True, timeout=30)
    print(result.stdout + result.stderr)
    return result.returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    iso = sub.add_parser("iso")
    iso.add_argument("--iso", required=True)
    iso.add_argument("--answer", required=True)
    iso.add_argument("--answer-image", required=True)
    iso.add_argument("--mode-toml", required=True)
    iso.add_argument("--first-boot", required=True)

    install = sub.add_parser("install")
    install.add_argument("--iso", required=True)
    install.add_argument("--sha256", required=True)
    install.add_argument("--workspace", required=True)
    install.add_argument("--vnc-port", type=int, required=True)
    install.add_argument("--firmware-code", required=True)
    install.add_argument("--firmware-vars-template", required=True)
    install.add_argument("--answer-image", required=True)
    install.add_argument("--allow-host-net", action="store_true",
                         help="slirp restrict=off — required when answer.toml fetches the first-boot hook from-url (10.0.2.2)")

    boot = sub.add_parser("boot")
    boot.add_argument("--workspace", required=True)
    boot.add_argument("--display", type=int, required=True)
    boot.add_argument("--ssh-port", type=int, required=True)
    boot.add_argument("--vnc-password", default="cops-test")
    boot.add_argument("--firmware-code", required=True)
    boot.add_argument("--smp", type=int, default=4)
    boot.add_argument("--memory", type=int, default=4096)

    verify = sub.add_parser("verify")
    verify.add_argument("--key", required=True)
    verify.add_argument("--ssh-port", type=int, required=True)
    verify.add_argument("--host", default="127.0.0.1")

    args = parser.parse_args()
    if args.command == "iso":
        cmd_iso(args); return 0
    if args.command == "install":
        return cmd_install(args)
    if args.command == "boot":
        cmd_boot(args); return 0
    return cmd_verify(args)


if __name__ == "__main__":
    sys.exit(main())
