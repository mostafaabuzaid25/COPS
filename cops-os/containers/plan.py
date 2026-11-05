#!/usr/bin/env python3
"""Validate and plan isolated LXC resources; never execute host operations.

Input is an operator-supplied JSON object with storage, backend_bridge and
application_bridge. Optional `ai` accepts true/false or an object
{enabled, ctid, mode, gpu} describing the Mr. Kelvin AI container: an
unprivileged LXC with approved NVIDIA device nodes, host-kernel driver and
container userspace, internal-only networking, and persistent model storage.
`ai: true` keeps the historical defaults (preferred CTID 140, local-fast
GPU-backed inference). An explicit `ctid` is honored exactly and fails on
collision rather than silently relocating a GPU-bound container.

Storage names describe already validated Proxmox resources; this planner does
not discover availability, reserve IDs, create volumes or enforce firewalls.
"""
import argparse
import json
from pathlib import Path
import re
import sys

SERVICES = (
    ("core", 100, 4, 8192, 24, ("configuration",)),
    ("database", 110, 2, 4096, 16, ("database",)),
    ("telemetry", 120, 2, 4096, 16, ("telemetry",)),
    ("workers", 130, 2, 2048, 12, ("worker-state",)),
    ("ai", 140, 4, 8192, 32, ("models", "cache", "index")),
    ("gateway", 150, 2, 1024, 8, ("certificates",)),
)
NAME = re.compile(r"[A-Za-z][A-Za-z0-9_-]{0,31}\Z")
MAX_CTID = 999999999
# Database image service user and systemd unit use this independent data mount.
SERVICE_DATA_PATHS = {"database": "/var/lib/cops-data"}
# Per-volume mount targets; entries here override the /var/lib/cops/<volume>
# default for that (service, volume) pair only.
VOLUME_PATHS = {
    ("ai", "models"): "/var/lib/cops-ai/models",
    ("ai", "cache"): "/var/lib/cops-ai/cache",
    ("ai", "index"): "/var/lib/cops-ai/index",
}
# Spec capacity table (docs/architecture/cops-os-1.0-design.md §5) — starting
# points; persistent_gib overrides adjust after inspecting real data volume.
DEFAULT_PERSISTENT_GIB = {"database": 100, "telemetry": 200, "ai": 100}
AI_MODES = ("local-fast", "cpu", "remote")
# NVIDIA control nodes every GPU-capable LXC needs; compute devices
# (/dev/nvidiaN) are enumerated on the host at dispatch and must match the
# operator-approved list when one is supplied.
AI_GPU_CONTROL_DEVICES = (
    "/dev/nvidiactl", "/dev/nvidia-uvm", "/dev/nvidia-uvm-tools",
    "/dev/nvidia-modeset",
)
AI_GPU_DEVICE = re.compile(r"/dev/nvidia[A-Za-z0-9._-]*\Z")


def identifier(value, label):
    if not isinstance(value, str) or not NAME.fullmatch(value):
        raise ValueError(label + " must be a Proxmox identifier")
    return value


def integer(value, label, low, high):
    if type(value) is not int or not low <= value <= high:
        raise ValueError(f"{label} must be an integer between {low} and {high}")
    return value


def ai_options(raw):
    """Normalize the optional ai block into a plan contract or None.

    `ai: true` selects the defaults: preferred CTID 140, local-fast mode and
    required GPU passthrough. `ai: false` or {"enabled": false} disables the
    service entirely — the appliance must remain fully operational without it.
    """
    if raw is None or raw is False:
        return None
    if raw is True:
        return {"ctid": None, "mode": "local-fast",
                "gpu": {"required": True, "devices": None}}
    if not isinstance(raw, dict):
        raise ValueError("ai must be a boolean or an object")
    if set(raw) - {"enabled", "ctid", "mode", "gpu"}:
        raise ValueError("unknown ai keys: " +
                         ", ".join(sorted(set(raw) - {"enabled", "ctid", "mode", "gpu"})))
    if type(raw.get("enabled", True)) is not bool:
        raise ValueError("ai.enabled must be a boolean")
    if not raw.get("enabled", True):
        return None
    ctid = raw.get("ctid")
    if ctid is not None:
        ctid = integer(ctid, "ai ctid", 100, MAX_CTID)
    mode = raw.get("mode", "local-fast")
    if mode not in AI_MODES:
        raise ValueError("ai mode must be one of: " + ", ".join(AI_MODES))
    gpu = raw.get("gpu", {})
    if not isinstance(gpu, dict) or set(gpu) - {"required", "devices"}:
        raise ValueError("ai gpu must be an object with required/devices")
    required = gpu.get("required", mode == "local-fast")
    if type(required) is not bool:
        raise ValueError("ai gpu.required must be a boolean")
    if required and mode != "local-fast":
        raise ValueError("ai gpu.required is only valid with mode local-fast")
    devices = gpu.get("devices")
    if devices is not None:
        if not isinstance(devices, list) or not 0 < len(devices) <= 32:
            raise ValueError("ai gpu.devices must be a list of 1-32 /dev/nvidia* paths")
        if any(not isinstance(d, str) or not AI_GPU_DEVICE.fullmatch(d)
               for d in devices):
            raise ValueError("ai gpu.devices entries must be /dev/nvidia* paths")
        devices = sorted(set(devices))
    return {"ctid": ctid, "mode": mode,
            "gpu": {"required": required, "devices": devices}}


def volume_path(service, volume):
    return (VOLUME_PATHS.get((service, volume)) or
            SERVICE_DATA_PATHS.get(service) or "/var/lib/cops/" + volume)


def build_plan(config, existing_ids=()):
    """Produce deterministic allocation intent, leaving live validation explicit.

    Existing IDs must include both VMs and CTs. Callers must revalidate/reserve
    allocations at dispatch; this output is never proof that an ID is free.
    A versioned rootfs artifact digest is mandatory for every enabled service.
    """
    if not isinstance(config, dict):
        raise ValueError("configuration must be an object")
    allowed = {"storage", "backend_bridge", "application_bridge", "ai", "images",
               "persistent_gib", "resources"}
    if set(config) - allowed:
        raise ValueError("unknown configuration keys: " + ", ".join(sorted(set(config) - allowed)))
    storage = identifier(config.get("storage"), "storage")
    backend = identifier(config.get("backend_bridge"), "backend_bridge")
    application = identifier(config.get("application_bridge"), "application_bridge")
    if backend == application:
        raise ValueError("backend and application bridges must differ")
    ai = ai_options(config.get("ai", False))
    used = {integer(value, "existing ID", 100, MAX_CTID) for value in existing_ids}
    images = config.get("images", {})
    sizes = config.get("persistent_gib", {})
    resources = config.get("resources", {})
    if not all(isinstance(value, dict) for value in (images, sizes, resources)):
        raise ValueError("images, persistent_gib and resources must be objects")
    enabled = [service for service in SERVICES if service[0] != "ai" or ai]
    names = {service[0] for service in enabled}
    if (set(images) | set(sizes) | set(resources)) - names:
        raise ValueError("image, volume or resource entry names an unknown or disabled service")
    result = []
    for name, preferred, cores, memory, rootfs, volumes in enabled:
        if name == "ai" and ai["ctid"] is not None:
            preferred = ai["ctid"]
        image = images.get(name)
        if not isinstance(image, dict) or set(image) != {"version", "sha256"}:
            raise ValueError(name + " requires image version and sha256")
        if not isinstance(image["version"], str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[.-][A-Za-z0-9.-]+)?", image["version"]):
            raise ValueError(name + " image version is invalid")
        if not isinstance(image["sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", image["sha256"]):
            raise ValueError(name + " image sha256 is invalid")
        override = resources.get(name, {})
        if not isinstance(override, dict) or set(override) - {"cores", "memory_mib", "rootfs_gib"}:
            raise ValueError(name + " resource override is invalid")
        cores = integer(override.get("cores", cores), "cores", 1, 256)
        memory = integer(override.get("memory_mib", memory), "memory_mib", 256, 1048576)
        rootfs = integer(override.get("rootfs_gib", rootfs), "rootfs_gib", 4, 1048576)
        size = integer(sizes.get(name, DEFAULT_PERSISTENT_GIB.get(name, 16)),
                       "persistent_gib", 1, 1048576)
        ctid = preferred
        if name == "ai" and ai["ctid"] is not None:
            if ctid in used:
                raise ValueError(f"ai ctid {ctid} collides with an existing VM or CT")
        else:
            while ctid in used:
                ctid += 1
                if ctid > MAX_CTID:
                    raise ValueError("no available container ID")
        used.add(ctid)
        bridges = [backend]
        if name in ("core", "gateway"):
            bridges.append(application)
        result.append({
            "service": name, "ctid": ctid, "preferred_ctid": preferred,
            "image": dict(image), "unprivileged": True,
            "resources": {"cores": cores, "memory_mib": memory, "swap_mib": 0},
            "rootfs": {"storage": storage, "size_gib": rootfs, "replaceable": True},
            "mounts": [{"slot": "mp" + str(index), "storage": storage,
                        "purpose": volume, "path": volume_path(name, volume),
                        "size_gib": size, "backup": True, "preserve_on_replace": True,
                        "ownership": "service-only"} for index, volume in enumerate(volumes)],
            "network": {"bridges": bridges, "firewall": True, "default_policy": "deny"},
            "features": {"nesting": False, "privileged_devices": []},
            "health": {"required": True, "status": "not-probed"},
        })
        if name == "ai":
            result[-1]["gpu"] = {
                "required": ai["gpu"]["required"],
                "driver": "host-kernel",
                "userspace": "container",
                "privileged": False,
                "control_devices": list(AI_GPU_CONTROL_DEVICES),
                "compute_device_pattern": "/dev/nvidia[0-9]+",
                "approved_devices": ai["gpu"]["devices"],
            }
            result[-1]["ai"] = {
                "mode": ai["mode"],
                "inference_api": "openai-compatible",
                "context_source": "core-api",
                "public_listener": False,
            }
    network_policy = {"default": "deny", "database_public_listener": False,
                      "database_clients": ["core", "workers"]}
    if ai:
        network_policy["ai_public_listener"] = False
        network_policy["ai_clients"] = ["core"]
    return {
        "schema": 1, "kind": "allocation-intent", "services": result,
        "network_policy": network_policy,
        "dispatch_prerequisites": ["revalidate IDs against VMs and CTs", "validate storage capabilities and capacity",
                                   "verify image digests and UID mappings", "provision network addresses and explicit firewall rules",
                                   "verify service health, readiness and backup recovery"],
        "deployed": False,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("configuration", type=Path)
    parser.add_argument("--existing-ids", type=Path, help="JSON array including all VM and CT IDs")
    args = parser.parse_args()
    try:
        config = json.loads(args.configuration.read_text())
        existing = json.loads(args.existing_ids.read_text()) if args.existing_ids else []
        if not isinstance(existing, list):
            raise ValueError("existing IDs must be a JSON array")
        print(json.dumps(build_plan(config, existing), indent=2, sort_keys=True))
    except (OSError, ValueError, TypeError) as exc:
        print("container plan: " + str(exc), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
