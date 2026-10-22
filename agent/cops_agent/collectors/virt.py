"""Virtualization collectors: guest facts + hypervisor VM inventory.

Provider abstraction: VM enumeration goes through a small provider layer so
KVM/libvirt today and VMware/hyper-v later plug in without touching the API
surface.  ``get_virt_provider()`` returns the first available provider or
None; providers expose ``list_vms()`` and ``vm_action(name, op)``.

Actions are fixed operations only (``vm.start``, ``vm.shutdown``,
``vm.stop``, ``vm.reset``) — never arbitrary virsh arguments.
"""

import re
import xml.etree.ElementTree as ET

from ..util import api, have, now_iso, run, to_int


class LibvirtProvider(object):
    """KVM/QEMU guests via the local ``virsh`` CLI (bounded argv, no shell)."""

    name = "libvirt"

    def available(self):
        return have("virsh")

    def _dominfo(self, dom):
        rc, out, _ = run(["virsh", "dominfo", dom], timeout=20)
        kv = {}
        for ln in out.splitlines():
            if ":" in ln:
                k, v = ln.split(":", 1)
                kv[k.strip()] = v.strip()
        return kv

    def _domiflist(self, dom):
        rc, out, _ = run(["virsh", "domiflist", dom], timeout=20)
        ifaces = []
        for ln in out.splitlines()[2:]:
            p = ln.split()
            if len(p) >= 5:
                ifaces.append({"interface": p[0], "type": p[1],
                               "source": p[2], "model": p[3], "mac": p[4]})
        return ifaces

    def _domblklist(self, dom):
        rc, out, _ = run(["virsh", "domblklist", dom, "--details"], timeout=20)
        disks = []
        for ln in out.splitlines()[2:]:
            p = ln.split()
            if len(p) >= 4:
                disks.append({"target": p[0], "type": p[1],
                              "device": p[2], "source": p[3]})
        return disks

    def list_vms(self):
        rc, out, _ = run(["virsh", "list", "--all", "--name"], timeout=20)
        if rc != 0:
            return []
        vms = []
        for name in [n.strip() for n in out.splitlines() if n.strip()]:
            info = self._dominfo(name)
            vms.append({
                "name": name,
                "uuid": info.get("UUID") or None,
                "state": (info.get("State") or "").lower() or None,
                "vcpus": to_int(info.get("CPU(s)")),
                "memory_kib": _kib(info.get("Max memory") or
                                   info.get("Used memory")),
                "os_type": info.get("OS Type") or None,
                "persistent": (info.get("Persistent") or "").lower() == "yes",
                "autostart": (info.get("Autostart") or "").lower() == "enable",
                "nics": self._domiflist(name),
                "disks": self._domblklist(name),
            })
        return vms

    _OPS = {
        "vm.start": ["start"],
        "vm.shutdown": ["shutdown"],
        "vm.stop": ["destroy"],
        "vm.reset": ["reset"],
    }

    def vm_action(self, vm_name, operation):
        argv = self._OPS.get(operation)
        if argv is None:
            return False, "unsupported operation"
        if not re.match(r"^[A-Za-z0-9._\-]{1,128}$", vm_name or ""):
            return False, "bad vm name"
        rc, out, err = run(["virsh"] + argv + [vm_name], timeout=60)
        ok = rc == 0
        return ok, (out or err).strip()


def _kib(text):
    m = re.match(r"^\s*([0-9]+)", text or "")
    return to_int(m.group(1)) if m else None


_PROVIDERS = (LibvirtProvider(),)


def get_virt_provider():
    for p in _PROVIDERS:
        if p.available():
            return p
    return None


def _self_is_guest():
    """Pipeline-B self check: this node IS a VM guest.  Guests never
    enumerate or control the host's domains — the protection that used
    to live in the retired `vm-guest` profile now binds to the
    virtualization evidence itself."""
    try:
        from .identity import _virtualization
        return bool(_virtualization().get("is_guest"))
    except Exception:
        return False


def api_vms(cfg):
    """``GET /api/v1/vms`` — VM inventory for confirmed virt hosts."""
    if _self_is_guest():
        return api(True, {"provider": None, "vms": [], "count": 0,
                          "note": "guest node — not a VM host",
                          "collected_at": now_iso()})
    provider = get_virt_provider()
    if provider is None:
        return api(True, {"provider": None, "vms": [], "count": 0,
                          "note": "no virtualization provider detected",
                          "collected_at": now_iso()})
    try:
        vms = provider.list_vms()
    except Exception as e:
        return api(False, status="backend_failure", message=str(e))
    return api(True, {"provider": provider.name, "vms": vms,
                      "count": len(vms), "collected_at": now_iso()})


def api_vm_action(cfg, vm_name, operation):
    """Fixed-operation VM control through the detected provider."""
    if _self_is_guest():
        return api(False, status="forbidden",
                   message="guest node — never controls host VMs")
    provider = get_virt_provider()
    if provider is None:
        return api(False, status="unsupported",
                   message="no virtualization provider")
    ok, msg = provider.vm_action(vm_name, operation)
    return api(ok, {"vm": vm_name, "operation": operation,
                    "provider": provider.name, "output": msg},
               status="command_failed" if not ok else "",
               message="" if ok else msg)


def collect_guest(cfg):
    """VM-guest facts — never includes a self hard-reset capability."""
    from .identity import _virtualization
    virt = _virtualization()
    return {
        "virtualization": virt,
        "is_guest": virt["type"] not in ("baremetal", None),
        "note": "guest agents never perform hard reset of themselves",
    }
