"""Deterministic hardware/role profile detection.

Facts, not hostnames.  Every rule produces EVIDENCE from the machine
itself (sysfs, DMI, process table, block devices, PCI devices, explicit
machine marks).  Hostname-pattern inference is deliberately absent — a
node named ``gpu01`` is only ``gpu`` when accelerator PCI hardware is
actually present.

Model
-----
``detect_hardware_profile()`` returns::

    {
        "detected_profile":   "storage",
        "confidence":         "high",
        "evidence":           {... per-rule facts ...},
        "candidates":         {... every rule that fired, by precedence},
        "operational_role":   <role mark from /etc/cops-agent/profile>,
    }

``hardware_profile`` (this file's detected profile) is kept separate from
``operational_role`` (explicit machine mark / inventory role) and from the
scheduler role.  An explicit configured profile always wins over detection
— that precedence is applied by :class:`AgentConfig`, not here.

Detection precedence (highest wins):

    cluster-head                 slurmctld runs locally, or the
                                 controller package is installed and
                                 no worker daemon is (standby heads)
    cluster-login                explicit machine mark, or Slurm client
                                 tools + slurm.conf with NO daemon
                                 (submit/login node, never a worker)
    management                   explicit machine mark, or the xCAT
                                 head (xcatd) is running
    gpu                          verified compute accelerator hardware
    storage                      disk-bay occupancy over threshold
    cpu                          bare-metal Slurm worker, nothing stronger
    auto                         no rule produced sufficient evidence —
                                 the unresolved policy state, never a
                                 catch-all classification

Virtualization is a SEPARATE pipeline (B): ``virt_facts``/
``hypervisor_facts`` are collected into ``evidence["virtualization"]``
and the heartbeat payload — a VM guest running Slurm still detects as
``cluster-login``/``cpu``/…; a physical libvirt host keeps its
operational role.  ``is_vm_guest``/``is_hypervisor`` remain the guest/
host predicates consumed by the VM inventory surface.
"""

import json
import os
import re

# Explicit machine mark: /etc/cops-agent/profile holds one role word.
# Written by config-management or the operator; never inferred here.
PROFILE_MARKER = "/etc/cops-agent/profile"

# DEPRECATED (config migration only): raw capacity is no longer the
# storage classifier — occupied_bays / total_bays > 70% is (Part C).
DEFAULT_STORAGE_MIN_TB = 15.0
# Storage classification: strictly GREATER THAN this occupancy percent.
DEFAULT_STORAGE_BAY_OCCUPANCY_PCT = 70.0

# Detection precedence — index IS the rank (higher index wins).
# gpu ranks ABOVE storage: a verified compute accelerator defines the
# machine — a DGX/HGX node with highly occupied local NVMe bays is a
# GPU server that happens to carry drives, not a storage box.
#
# Retired 2026-10 (profile/virtualization separation): vm-guest,
# hypervisor and generic are no longer classifications.  Virtualization
# facts (virt_facts/hypervisor_facts) still feed EVIDENCE and the
# `virtualization` heartbeat payload — they never compete in precedence;
# a VM running Slurm detects as its operational role.  When nothing
# fires, the unresolved state is "auto", never a catch-all profile.
PRECEDENCE = ("cpu", "storage", "gpu", "management",
              "cluster-login", "cluster-head")

# /sys/block device basenames that are never physical local disks.
_NON_PHYSICAL_BLOCK = re.compile(
    r"^(loop|ram|dm-|md|sr|zram|nbd|rbd|zd|vd[a-z]*-part|fd|mtd|ubi|"
    r"mmcblk[0-9]+boot|drbd|xvd[a-z]+\d|nvme[0-9]+c[0-9]+n[0-9]+p)")

# Detector schema — bumped whenever detection logic materially changes.
# Stored in profile-state.json; a stale schema invalidates persisted
# detected/effective/candidate state so old false classifications (the
# Matrox-VGA-as-GPU generation, the H200/DGX-falls-to-CPU generation)
# can never survive a detector fix.
DETECTOR_SCHEMA_VERSION = 4
# Machine reason surfaced in rollout jobs / UI when v4 state replaces a
# stale persisted profile (kept as a constant so the updater can read
# it without importing the patient package).
SCHEMA_CHANGE_REASON = "detector_v4_profile_virt_separation"

# PCI class codes that mark an accelerator/GPU: 0x03xxxx is the whole
# display controller class; 0x12xxxx covers processing accelerators
# (Tesla-class compute cards can present there).
_PCI_GPU_CLASSES = ("0x03", "0x12")
# COMPUTE accelerator vendors only.  A GPU profile means a compute
# accelerator — never "any VGA controller".  Matrox/ASPEED are
# server-management console graphics (BMC/motherboard video), explicitly
# excluded: they live in display_devices inventory instead.
_PCI_GPU_VENDORS = ("0x10de", "0x1002")  # NVIDIA, AMD
# Vendors whose accelerators count ONLY under PCI class 0x12
# (processing accelerator): Intel ships ubiquitous integrated VGA
# (0x0300) on every workstation — an 0x8086 + 0x03 device is display,
# never compute.  Data Center GPU / Gaudi-class parts present as 0x12.
_PCI_ACCEL_ONLY_VENDORS = ("0x8086",)   # Intel — accelerator class only
_PCI_DISPLAY_VENDORS = {"0x102b": "Matrox", "0x1a03": "ASPEED"}


def _pci_is_compute(cls4, vendor):
    """Compute-accelerator gate shared by every PCI enumerator.

    NVIDIA/AMD devices count under any GPU class (03 or 12); restricted
    vendors (Intel) count only under 0x12 so integrated/discrete
    workstation graphics can never false-positive a node into gpu.
    """
    if vendor in _PCI_GPU_VENDORS:
        return True
    return cls4 == "0x12" and vendor in _PCI_ACCEL_ONLY_VENDORS

# DMI strings that positively identify a virtual platform.
_DMI_VM_MARKS = ("vmware", "kvm", "qemu", "virtualbox", "hyper-v",
                 "microsoft corporation virtual", "xen", "bhyve",
                 "openstack", "parallels", "virt")


def _read(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def _run(argv, timeout=5):
    try:
        import subprocess
        p = subprocess.run(argv, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=timeout)
        return p.returncode, p.stdout.decode("utf-8", "replace")
    except Exception:
        return 127, ""


def _have(binary):
    for d in os.environ.get("PATH", "/usr/sbin:/usr/bin:/sbin:/bin").split(":"):
        if os.path.isfile(os.path.join(d, binary)):
            return True
    return False


# ---------------------------------------------------------------------------
# Fact collectors — each returns a dict; all paths injectable for tests.
# ---------------------------------------------------------------------------

def virt_facts(sys_root="/", runner=_run):
    """Virtualization facts: systemd-detect-virt, DMI, /sys hypervisor."""
    ev = {"systemd_detect_virt": "", "dmi_product": "",
          "dmi_vendor": "", "hypervisor_flag": False,
          "cpuinfo_hypervisor_flag": False}
    rc, out = runner(["systemd-detect-virt"], timeout=5)
    if rc == 0:
        ev["systemd_detect_virt"] = out.strip().lower() or "yes"
    elif rc == 1:
        ev["systemd_detect_virt"] = "none"
    dmi = os.path.join(sys_root, "sys/class/dmi/id")
    ev["dmi_product"] = _read(os.path.join(dmi, "product_name")).lower()
    ev["dmi_vendor"] = _read(os.path.join(dmi, "sys_vendor")).lower()
    # Xen-aware kernels create /sys/hypervisor as an EMPTY kset on bare
    # metal — directory existence alone is not a guest fact.  A running
    # hypervisor populates attribute files inside it (type/uuid/version).
    hv_dir = os.path.join(sys_root, "sys/hypervisor")
    try:
        ev["hypervisor_flag"] = any(
            os.path.isfile(os.path.join(hv_dir, e))
            for e in os.listdir(hv_dir))
    except OSError:
        ev["hypervisor_flag"] = False
    cpuinfo = _read(os.path.join(sys_root, "proc/cpuinfo")).lower()
    ev["cpuinfo_hypervisor_flag"] = "\nflags" in "\n" + cpuinfo and \
        " hypervisor" in cpuinfo
    return ev


def is_vm_guest(virt):
    """Strong VM-guest marks — a bare-metal host answers 'none'."""
    v = virt.get("systemd_detect_virt", "")
    if v and v != "none":
        return True
    blob = "%s %s" % (virt.get("dmi_product", ""),
                      virt.get("dmi_vendor", ""))
    if any(m in blob for m in _DMI_VM_MARKS):
        return True
    return bool(virt.get("hypervisor_flag") or
                virt.get("cpuinfo_hypervisor_flag"))


def hypervisor_facts(sys_root="/", runner=_run):
    """KVM/libvirt host marks: daemon running or VM definitions present."""
    ev = {"libvirtd_active": False, "virtqemud_active": False,
          "virsh_present": _have("virsh"),
          "libvirt_dir": os.path.isdir(os.path.join(sys_root,
                                                  "etc/libvirt")),
          "vm_definitions": 0}
    for unit in ("libvirtd", "virtqemud"):
        rc, out = runner(["systemctl", "is-active", unit], timeout=5)
        if rc == 0 and out.strip() in ("active", "activating"):
            ev[unit + "_active"] = True
    qdir = os.path.join(sys_root, "etc/libvirt/qemu")
    if os.path.isdir(qdir):
        try:
            ev["vm_definitions"] = len(
                [n for n in os.listdir(qdir) if n.endswith(".xml")])
        except OSError:
            pass
    return ev


def is_hypervisor(hv):
    return (hv.get("libvirtd_active") or hv.get("virtqemud_active") or
            (hv.get("virsh_present") and hv.get("libvirt_dir") and
             hv.get("vm_definitions", 0) > 0))


def block_facts(sys_root="/"):
    """RAW physical local block capacity from /sys/block.

    Top-level devices only — partitions live below their parent and are
    never double-counted.  Loop/ram/dm/md/optical/zram/nbd/rbd devices and
    removable media are excluded; network filesystems (NFS/Ceph mounts)
    are mounts, not block devices, so they contribute nothing.
    """
    block = os.path.join(sys_root, "sys/block")
    disks = []
    total_bytes = 0
    try:
        names = sorted(os.listdir(block))
    except OSError:
        names = []
    for name in names:
        if _NON_PHYSICAL_BLOCK.match(name):
            continue
        dev = os.path.join(block, name)
        if _read(os.path.join(dev, "removable")) == "1":
            continue
        try:
            sectors = int(_read(os.path.join(dev, "size")) or "0")
        except ValueError:
            continue
        if sectors <= 0:
            continue
        # Skip pure partition containers: an NVMe entry in /sys/block is
        # the namespace (n1), never the controller (c0) — sysfs layout
        # already prevents double-count, but a 'hidden' flag check keeps
        # odd drivers honest.
        if _read(os.path.join(dev, "hidden")) == "1":
            continue
        capacity = sectors * 512
        total_bytes += capacity
        disks.append({"device": name, "bytes": capacity})
    return {"physical_disk_count": len(disks),
            "total_raw_capacity_tb": round(total_bytes / 1e12, 1),
            "disks": disks}


def _enclosure_bays_sysfs(sys_root="/"):
    """sysfs SES enclosure components — total bays = component dirs,
    occupied = components carrying a ``device`` symlink."""
    root = os.path.join(sys_root, "sys/class/enclosure")
    try:
        encs = sorted(os.listdir(root))
    except OSError:
        return None
    slots = []
    for enc in encs:
        edir = os.path.join(root, enc)
        if not os.path.isdir(edir):
            continue
        try:
            comps = sorted(os.listdir(edir))
        except OSError:
            continue
        for comp in comps:
            cdir = os.path.join(edir, comp)
            if not os.path.isdir(cdir):
                continue
            # Enclosure components are directories named by slot; the
            # 'type' attribute confirms a device-capable slot.
            typ = _read(os.path.join(cdir, "type")).lower()
            if typ and "array device" not in typ and \
                    "slot" not in typ and "device" not in typ:
                continue
            occupied = os.path.exists(os.path.join(cdir, "device"))
            slots.append({"slot": "%s/%s" % (enc, comp),
                          "occupied": occupied,
                          "device": comp if occupied else ""})
    if not slots:
        return None
    return {"slots": slots, "source": "sysfs_enclosure"}


def _bays_storcli(binary, runner):
    """storcli/perccli JSON: enclosure slot count vs populated PD slots."""
    rc, out = runner([binary, "/call/eall/sall", "show", "J"],
                   timeout=15)
    if rc != 0 or not out.strip():
        return None
    try:
        doc = json.loads(out)
    except ValueError:
        return None
    slots = []
    for ctrl in doc.get("Controllers") or []:
        data = ctrl.get("Response Data") or ctrl
        encs = data.get("Enclosure List") or []
        pds = data.get("PD LIST") or data.get("PD List") or []
        for enc in encs:
            try:
                total = int(enc.get("Slots") or
                            enc.get("PD Slots") or 0)
            except (TypeError, ValueError):
                total = 0
            eid = enc.get("EID", "?")
            for i in range(total):
                slots.append({"slot": "%s:%d" % (eid, i),
                              "occupied": False, "device": ""})
        for pd in pds:
            eid_slt = str(pd.get("EID:Slt") or pd.get("EID:SLOT") or "")
            state = str(pd.get("State") or "")
            for s in slots:
                if s["slot"] == eid_slt:
                    s["occupied"] = True
                    s["device"] = state or "pd"
    if not slots:
        # No enclosure table — a plain JBOD/HBA reports only the PD
        # list; slot count is then unknowable -> occupancy_unknown.
        return None
    return {"slots": slots, "source": os.path.basename(binary)}


def _bays_ssacli(runner):
    """ssacli: 'physicaldrive' rows occupy bays; 'Number of Bays' totals."""
    rc, out = runner(["ssacli", "ctrl", "all", "show", "config"],
                   timeout=15)
    if rc != 0 or "physicaldrive" not in out:
        return None
    occupied = len(re.findall(r"physicaldrive\s+\S+", out))
    rc, out = runner(["ssacli", "ctrl", "all", "enclosure", "all",
                      "show", "detail"], timeout=15)
    total = 0
    if rc == 0:
        for m in re.finditer(r"(?:Number of|Drive)\s+Bays[:\s]+(\d+)",
                             out, re.I):
            total += int(m.group(1))
    slots = [{"slot": "pd%d" % i, "occupied": True, "device": "pd"}
             for i in range(occupied)]
    if total > occupied:
        slots += [{"slot": "empty%d" % i, "occupied": False,
                   "device": ""} for i in range(total - occupied)]
    return {"slots": slots, "source": "ssacli",
            "total_hint": total or None}


def _bays_arcconf(runner):
    """arcconf: PD entries occupy slots; EN section reports slot count."""
    rc, out = runner(["arcconf", "getconfig", "1", "PD"],
                   timeout=15)
    if rc != 0 or "Device #" not in out:
        return None
    occupied = len(re.findall(r"^\s*Device #\d+", out, re.M))
    rc, out = runner(["arcconf", "getconfig", "1", "EN"], timeout=15)
    total = 0
    if rc == 0:
        for m in re.finditer(r"Number of Slots[:\s]+(\d+)", out, re.I):
            total += int(m.group(1))
    slots = [{"slot": "pd%d" % i, "occupied": True, "device": "pd"}
             for i in range(occupied)]
    if total > occupied:
        slots += [{"slot": "empty%d" % i, "occupied": False,
                   "device": ""} for i in range(total - occupied)]
    return {"slots": slots, "source": "arcconf",
            "total_hint": total or None}


def disk_bay_facts(sys_root="/", runner=_run, environ=None):
    """Physical disk-bay occupancy from LOCAL read-only hardware facts.

    Provider order: sysfs enclosure -> storcli/perccli -> ssacli ->
    arcconf.  Vendor CLIs are used ONLY when already installed — nothing
    is ever installed to satisfy detection (C2).

    Returns the spec shape: total/occupied/empty bays, ratio, percent,
    source, confidence, slots[].  When occupied is known but total is
    not, ``occupancy_unknown`` is True and the caller must NOT classify
    storage from the ratio (C3)."""
    env = os.environ if environ is None else environ
    result = None
    for provider in (_enclosure_bays_sysfs(sys_root),):
        if provider:
            result = provider
            break
    if result is None:
        for binary in ("storcli", "perccli"):
            if _have(binary) or environ is not None:
                got = _bays_storcli(binary, runner)
                if got:
                    result = got
                    break
    if result is None:
        got = _bays_ssacli(runner)
        if got and (got.get("slots") or got.get("total_hint")):
            result = got
    if result is None:
        got = _bays_arcconf(runner)
        if got and (got.get("slots") or got.get("total_hint")):
            result = got

    if result is None:
        return {"total_bays": 0, "occupied_bays": 0, "empty_bays": 0,
                "occupancy_ratio": 0.0, "occupancy_pct": 0.0,
                "source": "", "confidence": "low",
                "occupancy_unknown": True, "slots": []}

    slots = result.get("slots") or []
    total = result.get("total_hint") or len(slots)
    occupied = sum(1 for s in slots if s.get("occupied"))
    ratio = (occupied / float(total)) if total else 0.0
    return {"total_bays": total, "occupied_bays": occupied,
            "empty_bays": max(0, total - occupied),
            "occupancy_ratio": round(ratio, 4),
            "occupancy_pct": round(ratio * 100.0, 2),
            "source": result.get("source", ""),
            "confidence": "high" if total else "low",
            "occupancy_unknown": not bool(total),
            "slots": slots}


def _display_vendor_name(vendor_hex, lspci_line=""):
    """Human name for a non-compute display vendor."""
    if vendor_hex in _PCI_DISPLAY_VENDORS:
        return _PCI_DISPLAY_VENDORS[vendor_hex]
    low = (lspci_line or "").lower()
    if "matrox" in low:
        return "Matrox"
    if "aspeed" in low:
        return "ASPEED"
    return vendor_hex or "unknown"


def _lspci_compute_vendor(low):
    """True when an lspci line carries COMPUTE-vendor evidence.

    A bare "3D controller" or "VGA compatible controller" class string
    is never sufficient — the vendor must be a known compute
    accelerator maker.  Matrox/ASPEED BMC graphics are refused no
    matter what class they present.
    """
    if "matrox" in low or "aspeed" in low:
        return False
    # Intel carries ubiquitous integrated/discrete VGA — it counts only
    # when the class string itself says accelerator/3D (integrated
    # graphics always presents as "VGA compatible controller").
    if "intel" in low:
        return "processing accel" in low or "3d controller" in low
    # "amd" covers both "Advanced Micro Devices, Inc. [AMD/ATI]" and
    # bare "AMD ..." device strings; no non-compute vendor carries it.
    return "nvidia" in low or "amd" in low


# --- GPU evidence helpers ---------------------------------------------------

_PCI_BUS_RE = re.compile(
    r"^\s*(?:([0-9a-fA-F]{1,8}):)?([0-9a-fA-F]{1,2}):"
    r"([0-9a-fA-F]{1,2})\.([0-7])\s*$")


def norm_pci_bus(value):
    """Canonical PCI address ``dddd:bb:dd.f`` for deduplication.

    Accepts ``0000:65:00.0``, ``65:00.0``, ``00000000:65:00.0`` and
    nvidia-smi's ``00000000:65:00.0`` form.  Returns "" when the value
    is not a PCI bus address.
    """
    m = _PCI_BUS_RE.match(value or "")
    if not m:
        return ""
    dom = int(m.group(1) or "0", 16)
    return "%04x:%02x:%02x.%x" % (dom, int(m.group(2), 16),
                                int(m.group(3), 16), int(m.group(4), 16))


def _gpu_add(devices, key, rec):
    """Dedup insert: one physical GPU may surface via sysfs, lspci,
    nvidia-smi and /proc — key it by normalized PCI bus ID."""
    if key in devices:
        seen = devices[key].setdefault("also_via", [])
        src = rec.get("source", "")
        if src and src not in seen and src != devices[key].get("source"):
            seen.append(src)
        for k in ("model", "uuid", "device"):
            if rec.get(k) and not devices[key].get(k):
                devices[key][k] = rec[k]
        return devices[key]
    rec = dict(rec)
    rec["compute_gpu"] = True
    devices[key] = rec
    return rec


_LSPCI_NUM_RE = re.compile(
    r'^\s*(\S+)\s+"?([0-9a-fA-F]{4})"?\s+"?([0-9a-fA-F]{4})"?'
    r'\s+"?([0-9a-fA-F]{4})?')


def _gpu_sysfs(sys_root, devices, displays):
    """Primary provider: numeric sysfs PCI vendor+class evidence."""
    pci = os.path.join(sys_root, "sys/bus/pci/devices")
    try:
        names = sorted(os.listdir(pci))
    except OSError as e:
        return {"ok": False, "found": 0, "error": "unreadable: %s" % e}
    found = 0
    for name in names:
        dev = os.path.join(pci, name)
        cls = _read(os.path.join(dev, "class")).lower()
        vendor = _read(os.path.join(dev, "vendor")).lower()
        if cls[:4] not in _PCI_GPU_CLASSES:
            continue
        if _pci_is_compute(cls[:4], vendor):
            _gpu_add(devices, norm_pci_bus(name) or name, {
                "pci": name, "class": cls, "vendor": vendor,
                "device": _read(os.path.join(dev, "device")).lower(),
                "subsystem_vendor": _read(
                    os.path.join(dev, "subsystem_vendor")).lower(),
                "subsystem_device": _read(
                    os.path.join(dev, "subsystem_device")).lower(),
                "source": "sysfs_pci"})
            found += 1
        elif cls[:4] == "0x03":
            # Display-class device from a non-compute vendor — console/
            # management graphics, recorded as inventory only.
            displays.append({
                "pci": name, "class": cls, "vendor": vendor,
                "vendor_name": _display_vendor_name(vendor),
                "purpose": "server_console_graphics"
                if vendor in _PCI_DISPLAY_VENDORS else "display_controller",
                "compute_gpu": False})
        # 0x12 (processing accelerator) from an unknown vendor: unknown
        # compute capability — not classified as GPU, not a display.
    return {"ok": True, "found": found}


def _gpu_lspci_numeric(run, devices, displays):
    """Numeric lspci fallback — vendor/device IDs, never product names."""
    rc, out = run(["lspci", "-Dn"], timeout=5)
    if rc != 0 or not out.strip():
        return {"ok": False, "found": 0, "error": "rc=%d" % rc}
    found = 0
    for line in out.splitlines():
        m = _LSPCI_NUM_RE.match(line)
        if not m:
            continue
        slot, cls4, vendor4, dev4 = m.groups()
        cls_base = (cls4 or "")[:2]
        if cls_base not in ("03", "12"):
            continue
        key = norm_pci_bus(slot)
        if _pci_is_compute("0x" + cls_base, "0x" + vendor4.lower()):
            _gpu_add(devices, key or slot, {
                "pci": slot, "class": "0x" + cls4.lower(),
                "vendor": "0x" + vendor4.lower(),
                "device": ("0x" + dev4.lower()) if dev4 else "",
                "source": "lspci_numeric"})
            found += 1
        elif cls_base == "03":
            if any(norm_pci_bus(d.get("pci", "")) == key and key
                   for d in displays):
                continue
            displays.append({
                "pci": slot, "class": "0x" + cls4.lower(),
                "vendor": "0x" + vendor4.lower(),
                "vendor_name": _display_vendor_name("0x" + vendor4.lower()),
                "purpose": "server_console_graphics"
                if ("0x" + vendor4.lower()) in _PCI_DISPLAY_VENDORS
                else "display_controller",
                "compute_gpu": False, "source": "lspci_numeric"})
    return {"ok": True, "found": found}


def _gpu_lspci_text(run, devices, displays):
    """Human-readable lspci fallback — last resort, still vendor-gated."""
    rc, out = run(["lspci"], timeout=5)
    if rc != 0:
        return {"ok": False, "found": 0, "error": "rc=%d" % rc}
    found = 0
    seen = set(k for k in devices if k)
    for d in displays:
        k = norm_pci_bus(d.get("pci", ""))
        if k:
            seen.add(k)
    for line in out.splitlines():
        low = line.lower()
        slot = line.split(None, 1)[0] if line else ""
        if norm_pci_bus(slot) in seen:
            continue
        is_display_class = ("vga" in low or "3d controller" in low or
                            "display" in low or "accel" in low)
        if not is_display_class:
            continue
        if _lspci_compute_vendor(low):
            _gpu_add(devices, norm_pci_bus(slot) or slot, {
                "pci": slot, "class": "", "vendor": "",
                "source": "lspci_text"})
            found += 1
        elif "vga" in low:
            displays.append({
                "pci": slot, "class": "", "vendor": "",
                "vendor_name": _display_vendor_name("", low),
                "purpose": "server_console_graphics"
                if ("matrox" in low or "aspeed" in low)
                else "display_controller",
                "compute_gpu": False, "source": "lspci_text"})
    return {"ok": True, "found": found}


_SMI_LIST_RE = re.compile(
    r"^\s*GPU\s+(\d+)\s*:\s*(.+?)\s*(?:\(UUID:\s*([^)]+)\))?\s*$")


def _gpu_nvidia_smi(run, devices):
    """nvidia-smi is REAL evidence only when it enumerates GPUs.

    ``nvidia-smi -L`` proves driver-visible GPUs; the CSV query maps
    them to PCI bus IDs / UUIDs for dedup.  A binary that errors is not
    evidence — a broken driver cannot demote PCI hardware anyway.
    """
    rc, out = run(["nvidia-smi", "-L"], timeout=10)
    if rc != 0 or not out.strip():
        return {"ok": False, "found": 0, "error": "rc=%d" % rc}
    listed = []
    for line in out.splitlines():
        m = _SMI_LIST_RE.match(line)
        if m:
            listed.append({"index": int(m.group(1)),
                           "model": m.group(2).strip(),
                           "uuid": (m.group(3) or "").strip()})
    if not listed:
        return {"ok": True, "found": 0}
    # Bus IDs/UUIDs come from the query interface — parse it when it
    # works so smi devices dedup against PCI-sourced records.
    qmap = {}
    rc, out = run(["nvidia-smi",
                   "--query-gpu=index,name,pci.bus_id,uuid",
                   "--format=csv,noheader"], timeout=10)
    if rc == 0:
        for line in out.splitlines():
            parts = [p.strip() for p in line.split(",")]
            if len(parts) >= 4 and parts[0].isdigit():
                qmap[int(parts[0])] = {"bus": norm_pci_bus(parts[2]),
                                       "uuid": parts[3]}
    found = 0
    for rec in listed:
        q = qmap.get(rec["index"], {})
        bus = q.get("bus") or ""
        key = bus or ("smi:%s" % (q.get("uuid") or rec["uuid"] or
                                  rec["index"]))
        if bus and bus in devices:
            _gpu_add(devices, bus, {"source": "nvidia_smi",
                                    "model": rec["model"],
                                    "uuid": q.get("uuid") or rec["uuid"]})
            continue
        if not bus and any(d.get("source") != "nvidia_smi"
                           for d in devices.values()):
            # No bus ID to dedup on and PCI enumeration already found
            # devices — assume overlap rather than double-count; the
            # record stays in sources.nvidia_smi.found.
            continue
        _gpu_add(devices, key, {
            "pci": bus, "model": rec["model"],
            "uuid": q.get("uuid") or rec["uuid"],
            "source": "nvidia_smi"})
        found += 1
    return {"ok": True, "found": max(found, len(listed))}


def _gpu_nvidia_proc(sys_root, devices):
    """/proc/driver/nvidia/gpus — driver-level GPU inventory."""
    root = os.path.join(sys_root, "proc/driver/nvidia/gpus")
    try:
        ents = sorted(os.listdir(root))
    except OSError:
        return {"ok": False, "found": 0, "error": "absent"}
    found = 0
    for ent in ents:
        info = os.path.join(root, ent, "information")
        if not os.path.isfile(info):
            continue
        body = _read(info)
        model = ""
        for line in body.splitlines():
            if line.lower().startswith("model:"):
                model = line.split(":", 1)[1].strip()
        key = norm_pci_bus(ent) or ("proc:%s" % ent)
        _gpu_add(devices, key, {"pci": norm_pci_bus(ent), "model": model,
                                "source": "nvidia_proc"})
        found += 1
    return {"ok": True, "found": found}


def _gpu_dmi_platform(sys_root):
    """NVIDIA DGX/HGX platform identity from DMI — real hardware fact,
    never hostname inference.  OEM-integrated HGX still needs PCI/
    driver evidence; only NVIDIA-branded platforms qualify here."""
    dmi = os.path.join(sys_root, "sys/class/dmi/id")
    vendor = _read(os.path.join(dmi, "sys_vendor"))
    product = _read(os.path.join(dmi, "product_name"))
    version = _read(os.path.join(dmi, "product_version"))
    blob = "%s %s" % (product.lower(), version.lower())
    platform = "nvidia" in vendor.lower() and \
        any(t in blob for t in ("dgx", "hgx"))
    return {"ok": True, "found": 1 if platform else 0,
            "gpu_platform": platform,
            "platform_vendor": vendor, "platform_model": product}


def gpu_facts(sys_root="/", runner=None):
    """Compute-accelerator evidence from independent LOCAL providers.

    Providers (priority order): numeric sysfs PCI, numeric ``lspci -Dn``,
    ``nvidia-smi -L`` + query, ``/proc/driver/nvidia/gpus``, NVIDIA
    DGX/HGX DMI platform, textual lspci fallback.  A physical GPU seen
    through several providers is ONE device — dedup is by normalized
    PCI bus ID, then UUID.  Driver health never decides the physical
    profile; provider health is reported so a total probe failure is
    distinguishable from a proven zero-GPU scan.
    """
    run = runner or _run
    devices = {}
    displays = []
    sources = {}
    evidence_sources = []

    src = _gpu_sysfs(sys_root, devices, displays)
    sources["sysfs"] = src
    if src["ok"] and src["found"]:
        evidence_sources.append("sysfs_pci")
    src = _gpu_lspci_numeric(run, devices, displays)
    sources["lspci_numeric"] = src
    if src["ok"] and src["found"]:
        evidence_sources.append("lspci_numeric")
    src = _gpu_nvidia_smi(run, devices)
    sources["nvidia_smi"] = src
    if src["ok"] and src["found"]:
        evidence_sources.append("nvidia_smi")
    src = _gpu_nvidia_proc(sys_root, devices)
    sources["nvidia_proc"] = src
    if src["ok"] and src["found"]:
        evidence_sources.append("nvidia_proc")
    src = _gpu_dmi_platform(sys_root)
    sources["dmi_platform"] = src
    platform = bool(src.get("gpu_platform"))
    if platform:
        evidence_sources.append("dmi_platform")
    src = _gpu_lspci_text(run, devices, displays)
    sources["lspci_text"] = src
    if src["ok"] and src["found"]:
        evidence_sources.append("lspci_text")

    # PCI enumeration = sysfs or lspci numeric actually listed the
    # devices.  A DGX platform with zero PCI-visible GPUs still
    # classifies gpu — but the missing inventory is reported, not
    # hidden.
    pci_seen = any(d.get("source") in ("sysfs_pci", "lspci_numeric")
                   for d in devices.values())
    if platform and not pci_seen:
        _gpu_add(devices, "platform:dgx", {
            "pci": "", "model": sources["dmi_platform"].get(
                "platform_model", ""),
            "source": "dmi_platform", "platform_only": True})
    inventory_unavailable = platform and not pci_seen

    # Probe health: enumeration failed ONLY when every provider that can
    # enumerate hardware failed — a missing driver on a readable sysfs
    # node is not a probe failure.
    enum_ok = (sources["sysfs"]["ok"] or sources["lspci_numeric"]["ok"] or
               sources["lspci_text"]["ok"] or sources["nvidia_smi"]["ok"] or
               sources["nvidia_proc"]["ok"])
    probe_failed = not enum_ok
    probe_failures = [k for k, v in sources.items() if not v.get("ok")]

    models = []
    for d in devices.values():
        m = d.get("model")
        if m and m not in models:
            models.append(m)

    dev_list = [devices[k] for k in sorted(devices)]
    return {"gpu_devices": dev_list, "count": len(dev_list),
            "display_devices": displays,
            "models": models,
            "sources": sources,
            "evidence_sources": evidence_sources,
            "probe_failed": probe_failed,
            "probe_failures": probe_failures,
            "gpu_platform": platform,
            "platform_vendor": sources["dmi_platform"].get(
                "platform_vendor", ""),
            "platform_model": sources["dmi_platform"].get(
                "platform_model", ""),
            "gpu_pci_inventory_unavailable": inventory_unavailable,
            "nvidia_smi_present": _have("nvidia-smi")}


_SLURM_CONF_PATHS = ("etc/slurm/slurm.conf", "etc/slurm-llnl/slurm.conf")


def slurm_facts(sys_root="/", runner=_run):
    """Local Slurm facts: controller daemon vs worker daemon vs conf.

    Package shape is the standby-head signal: ``slurmctld`` installed is
    the controller package — a node carrying it without the worker
    daemon (``slurmd`` absent) is a head node even when the daemon is
    not currently running (failover/standby)."""
    conf_path = ""
    for rel in _SLURM_CONF_PATHS:
        p = os.path.join(sys_root, rel)
        if os.path.isfile(p):
            conf_path = p
            break
    ev = {"slurmctld_active": False,
          "slurmctld_present": _have("slurmctld"),
          "slurmd_present": _have("slurmd"),
          # Submission clients — sinfo/srun/sbatch with no daemon is the
          # login/submit node shape (compute workers run slurmd).
          "slurm_client": any(_have(b)
                              for b in ("sinfo", "srun", "sbatch")),
          "slurm_conf": bool(conf_path)}
    rc, out = runner(["pgrep", "-x", "slurmctld"], timeout=5)
    if rc == 0:
        ev["slurmctld_active"] = True
    else:
        rc, out = runner(["systemctl", "is-active", "slurmctld"], timeout=5)
        ev["slurmctld_active"] = (rc == 0 and out.strip() == "active")
    return ev


def xcat_facts(sys_root="/", runner=_run):
    """xCAT head facts: the management node's daemon is the signal.

    ``xcatd_active`` — xcatd process live or the ``xcat`` unit active.
    Installed-but-stopped xCAT (a standby head) is not classified: an
    idle xcatd proves nothing about the node's current role."""
    ev = {"xcatd_present": _have("xcatd") or os.path.isfile(os.path.join(
              sys_root, "opt/xcat/sbin/xcatd")),
          "xcatd_active": False}
    rc, out = runner(["pgrep", "-x", "xcatd"], timeout=5)
    if rc == 0:
        ev["xcatd_active"] = True
    else:
        rc, out = runner(["systemctl", "is-active", "xcat"], timeout=5)
        ev["xcatd_active"] = (rc == 0 and out.strip() == "active")
    return ev


def machine_mark(marker=PROFILE_MARKER, environ=None):
    """Explicit operator/config-management machine role mark.

    ``/etc/cops-agent/profile`` carries ONE role word (e.g.
    ``cluster-login``, ``management``) — a strong explicit mark for roles
    with no hardware signature.  ``COPS_AGENT_ROLE_MARK`` is the env form
    for config-management that prefers env over files.
    """
    env = os.environ if environ is None else environ
    for source, value in (("env", env.get("COPS_AGENT_ROLE_MARK", "")),
                          ("file", _read(marker))):
        mark = (value or "").strip().splitlines()
        mark = mark[0].strip().lower() if mark else ""
        if mark:
            return mark, source
    return "", ""


_HW_REPORT_CACHE = {}


def detect_hardware_profile(facts=None, environ=None,
                            sys_root="/", runner=_run,
                            marker=PROFILE_MARKER, _refresh=False):
    """Run every rule over collected facts; highest precedence wins.

    ``facts`` may pre-seed any collector's output (tests inject synthetic
    facts — no live probes run).  Returns the detected profile, a
    confidence label, and the full evidence record.

    Live probing is memoized per process — hardware facts cannot change
    within one process lifetime, and AgentConfig loads (enroll, heartbeat,
    reconcile, CLI) would otherwise re-run lspci/nvidia-smi/storcli on
    every instantiation.  Injected-facts calls always probe fresh.
    """
    cacheable = (facts is None and environ is None and
                 sys_root == "/" and runner is _run and
                 marker == PROFILE_MARKER)
    if cacheable and not _refresh and _HW_REPORT_CACHE:
        return dict(_HW_REPORT_CACHE)
    env = os.environ if environ is None else environ
    f = dict(facts or {})
    f.setdefault("virt", virt_facts(sys_root, runner))
    f.setdefault("hypervisor", hypervisor_facts(sys_root, runner))
    f.setdefault("block", block_facts(sys_root))
    f.setdefault("gpu", gpu_facts(sys_root, runner))
    f.setdefault("slurm", slurm_facts(sys_root, runner))
    f.setdefault("xcat", xcat_facts(sys_root, runner))
    f.setdefault("disk_bays", disk_bay_facts(sys_root, runner, env))
    mark, mark_source = machine_mark(marker, env)

    try:
        bay_pct = float(env.get("COPS_STORAGE_BAY_OCCUPANCY_PCT", "") or
                        DEFAULT_STORAGE_BAY_OCCUPANCY_PCT)
    except (TypeError, ValueError):
        bay_pct = DEFAULT_STORAGE_BAY_OCCUPANCY_PCT

    candidates = {}
    evidence = {"storage_bay_occupancy_pct_threshold": bay_pct,
                "machine_mark": mark or None,
                "machine_mark_source": mark_source or None,
                # Capacity is telemetry/evidence, never the classifier.
                "physical_disk_count":
                f["block"].get("physical_disk_count", 0),
                "total_raw_capacity_tb":
                f["block"].get("total_raw_capacity_tb", 0),
                "disk_bays": {k: f["disk_bays"].get(k) for k in
                              ("total_bays", "occupied_bays",
                               "occupancy_pct", "source",
                               "occupancy_unknown")},
                # Probe blindness is not "no storage": when no bay
                # provider could enumerate slots, operators must see
                # "unknown" — a storage node without enclosure tooling
                # must never silently read as a non-storage node.
                "storage_probe_unknown":
                bool(f["disk_bays"].get("occupancy_unknown")) and
                not f["disk_bays"].get("total_bays"),
                # Non-compute display hardware (Matrox/ASPEED BMC
                # graphics) stays in inventory as evidence — it never
                # reaches the candidate set.
                "display_devices": f["gpu"].get("display_devices") or []}

    # Pipeline B — virtualization discovery is EVIDENCE, never a
    # classification candidate.  The facts ride the report and the
    # heartbeat `virtualization` block; the VM tab consumes them without
    # touching the primary profile.
    evidence["virtualization"] = {
        "is_guest": is_vm_guest(f["virt"]),
        "is_hypervisor_host": is_hypervisor(f["hypervisor"]),
        "guest_facts": f["virt"],
        "host_facts": f["hypervisor"]}
    if f["slurm"].get("slurmctld_active") or \
            (f["slurm"].get("slurmctld_present") and
             f["slurm"].get("slurm_conf") and
             not f["slurm"].get("slurmd_present")):
        # Active controller, or the controller package is installed with
        # no worker daemon — a standby head (the slurm-slurmctld package
        # only lands on controllers in sane deployments).
        candidates["cluster-head"] = {"source": "slurmctld",
                                      "facts": f["slurm"]}
    if f["xcat"].get("xcatd_active"):
        candidates["management"] = {"source": "xcatd",
                                    "facts": f["xcat"]}
    if mark in ("cluster-login", "management"):
        candidates[mark] = {"source": "machine_mark:%s" % mark_source,
                            "facts": {"mark": mark}}
    # Login/submit node: slurm.conf + submission clients, no Slurm daemon
    # anywhere (a worker always carries slurmd; a controller always
    # carries slurmctld).  The absence of both daemons is the signal —
    # never a hostname pattern.
    if f["slurm"].get("slurm_conf") and f["slurm"].get("slurm_client") and \
            not f["slurm"].get("slurmd_present") and \
            not f["slurm"].get("slurmctld_present") and \
            not f["slurm"].get("slurmctld_active"):
        candidates["cluster-login"] = {"source": "slurm_client",
                                       "facts": f["slurm"]}
    # Storage = physical disk-bay occupancy STRICTLY above the
    # threshold (Part C).  Raw capacity remains evidence only — it no
    # longer classifies.  Unknown total bays can never satisfy the rule.
    bays = f["disk_bays"]
    if bays.get("total_bays", 0) > 0 and \
            bays.get("occupancy_pct", 0.0) > bay_pct:
        candidates["storage"] = {
            "source": "disk_bay_occupancy",
            "facts": {"total_bays": bays.get("total_bays", 0),
                      "occupied_bays": bays.get("occupied_bays", 0),
                      "occupancy_pct": bays.get("occupancy_pct", 0.0),
                      "provider": bays.get("source", "")}}
    if f["gpu"].get("count", 0) > 0:
        candidates["gpu"] = {"source": "+".join(
            f["gpu"].get("evidence_sources") or ["pci"]),
            "facts": f["gpu"]}
    if f["slurm"].get("slurmd_present") or f["slurm"].get("slurm_conf"):
        candidates["cpu"] = {"source": "slurmd", "facts": f["slurm"]}

    detected = "auto"   # unresolved floor — below every PRECEDENCE rank
    best_rank = -1
    for cand in candidates:
        rank = PRECEDENCE.index(cand) if cand in PRECEDENCE else -1
        if rank > best_rank:
            best_rank = rank
            detected = cand

    if detected in ("cluster-head", "storage", "gpu", "management",
                    "cluster-login"):
        confidence = "high"
    elif detected == "cpu":
        confidence = "medium"
    else:
        confidence = "low"
    # Detection failure is not a negative GPU result.  When EVERY GPU
    # enumeration provider failed, the evidence is incomplete — the
    # classification drops to low confidence so hysteresis (3 matching
    # cycles) protects a previously-detected GPU node from a single
    # transient probe outage demoting it to cpu.
    if confidence != "low" and f["gpu"].get("probe_failed") and \
            f["gpu"].get("count", 0) == 0:
        confidence = "low"
        evidence["gpu_probe_failed"] = True

    gf = f["gpu"]
    rep = {"detected_profile": detected,
            "winning_rule": detected,
            "confidence": confidence,
            "operational_role": mark or "",
            "detector_schema": DETECTOR_SCHEMA_VERSION,
            "gpu": {"count": gf.get("count", 0),
                    "models": gf.get("models") or [],
                    "sources": gf.get("evidence_sources") or [],
                    "probe_failed": bool(gf.get("probe_failed")),
                    "probe_failures": gf.get("probe_failures") or [],
                    "gpu_platform": bool(gf.get("gpu_platform")),
                    "platform_model": gf.get("platform_model") or "",
                    "pci_inventory_unavailable": bool(
                        gf.get("gpu_pci_inventory_unavailable"))},
            "evidence": evidence,
            "candidates": candidates}
    if cacheable:
        _HW_REPORT_CACHE.clear()
        _HW_REPORT_CACHE.update(rep)
    return rep


def detect_profile():
    """Compat shim: profile name only (AgentConfig keeps the record)."""
    return detect_hardware_profile()["detected_profile"]


def profile_report(cfg=None, facts=None):
    """JSON-serializable detection report for CLI/Jobs/identity payloads.

    Reports every dimension distinctly — a caller must never conflate
    detected hardware profile, effective profile, and configured role.
    """
    rep = detect_hardware_profile(facts=facts)
    rep["configured_profile"] = getattr(cfg, "configured_profile", "") or ""
    rep["effective_profile"] = getattr(cfg, "profile",
                                     rep["detected_profile"])
    rep["profile_mode"] = getattr(cfg, "profile_mode", "auto") or "auto"
    rep["profile_source"] = ("operator_lock"
                           if rep["profile_mode"] == "locked"
                           else "auto_detection")
    rep["profile_previous"] = getattr(cfg, "profile_previous", "") or ""
    rep["profile_reconciled"] = (
        rep["effective_profile"] == rep["detected_profile"]
        if rep["profile_mode"] == "auto" else True)
    return rep
