#!/usr/bin/env python3
"""Administrative device-registry and CRL operations."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys

from .pki import generate_crl
from .settings import Settings
from .storage import DeviceStore


DEVICE_ID_RE = re.compile(r"^[0-9a-fA-F-]{36}$")
ACTOR_RE = re.compile(r"^[a-zA-Z0-9_.@-]{1,64}$")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Manage COPS mTLS devices")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("summary")
    sub.add_parser("crl")
    status = sub.add_parser("status")
    status.add_argument("--device-id", required=True)
    status.add_argument("--status", required=True, choices=("ACTIVE", "DISABLED", "REVOKED"))
    status.add_argument("--actor", required=True)
    status.add_argument("--reason", default="Administrative action")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    settings = Settings.from_env()
    store = DeviceStore(settings.database, settings.token_ttl_seconds)
    if args.command == "summary":
        print(json.dumps(store.summary(), sort_keys=True))
        return 0
    if args.command == "crl":
        path = generate_crl(settings, store.revoked_devices())
        print(path)
        return 0
    if not DEVICE_ID_RE.fullmatch(args.device_id) or not ACTOR_RE.fullmatch(args.actor):
        return 2
    try:
        row = store.set_device_status(args.device_id, args.status, args.actor, args.reason)
        if row is None:
            return 3
        # Every status change republishes the CRL. REVOKED entries are included;
        # DISABLED remains an application-registry decision and can be restored.
        generate_crl(settings, store.revoked_devices())
        if os.getenv("COPS_CRL_SYNC_ENABLED", "false").strip().lower() in {"1", "true", "yes"}:
            app_dir = os.getenv("COPS_APP_DIR", "/opt/COPS")
            sync = os.path.join(app_dir, "bin", "cops-sync-device-crl")
            result = subprocess.run([sync], stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                    timeout=20, check=False, shell=False)
            if result.returncode != 0:
                store.event("crl_sync_failed", device_id=row["device_id"],
                            username=row["associated_username"], serial=row["certificate_serial"],
                            detail=f"actor={args.actor}")
                return 5
    except (OSError, RuntimeError, ValueError):
        return 4
    print(json.dumps({"device_id": row["device_id"], "status": row["status"]}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
