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

    vm-guest / hypervisor        physical virtualization facts
    cluster-head                 slurmctld runs locally
    cluster-login                explicit machine mark
    management                   explicit machine mark
    storage                      local raw block capacity over threshold
    gpu                          accelerator PCI hardware present
    cpu                          bare-metal Slurm worker, nothing stronger
    generic                      no rule produced sufficient evidence
"""

import json
import os
import re

# Explicit machine mark: /etc/cops-agent/profile holds one role word.
# Written by config-management or the operator; never inferred here.
PROFILE_MARKER = "/etc/cops-agent/profile"

DEFAULT_STORAGE_MIN_TB = 15.0

# Detection precedence — index IS the rank (higher index wins).
PRECEDENCE = ("generic", "cpu", "gpu", "storage", "management",
              "cluster-login", "cluster-head", "hypervisor", "vm-guest")

# /sys/block device basenames that are never physical local disks.
_NON_PHYSICAL_BLOCK = re.compile(
    r"^(loop|ram|dm-|md|sr|zram|nbd|rbd|zd|vd[a-z]*-part|fd|mtd|ubi|"
    r"mmcblk[0-9]+boot|drbd|xvd[a-z]+\d|nvme[0-9]+c[0-9]+n[0-9]+p)")

# PCI class codes that mark an accelerator/GPU: 0x03xxxx is the whole
# display controller class; 0x12xxxx covers processing accelerators
# (Tesla-class compute cards can present there).
_PCI_GPU_CLASSES = ("0x03", "0x12")
_PCI_GPU_VENDORS = ("0x10de", "0x1002", "0x102b")  # NVIDIA, AMD, Matrox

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


def gpu_facts(sys_root="/"):
    """Accelerator PCI hardware — driver availability is NOT required."""
    devices = []
    pci = os.path.join(sys_root, "sys/bus/pci/devices")
    try:
        names = sorted(os.listdir(pci))
    except OSError:
        names = []
    for name in names:
        dev = os.path.join(pci, name)
        cls = _read(os.path.join(dev, "class")).lower()
        vendor = _read(os.path.join(dev, "vendor")).lower()
        if cls[:4] in _PCI_GPU_CLASSES and vendor in _PCI_GPU_VENDORS:
            devices.append({"pci": name, "class": cls, "vendor": vendor})
    # lspci / nvidia-smi supplement the sysfs evidence but a missing or
    # broken driver never demotes the hardware fact.
    rc, out = _run(["lspci"], timeout=5)
    if rc == 0:
        for line in out.splitlines():
            low = line.lower()
            if ("nvidia" in low or "3d controller" in low or
                    "vga compatible" in low and "amd" in low):
                if not any(d["pci"] in line for d in devices):
                    slot = line.split(None, 1)[0] if line else ""
                    devices.append({"pci": slot, "class": "",
                                    "vendor": "", "source": "lspci"})
    return {"gpu_devices": devices, "count": len(devices),
            "nvidia_smi_present": _have("nvidia-smi")}


def slurm_facts(sys_root="/", runner=_run):
    """Local Slurm facts: controller daemon vs worker daemon vs conf."""
    ev = {"slurmctld_active": False, "slurmd_present": _have("slurmd"),
          "slurm_conf": os.path.isfile(os.path.join(
              sys_root, "etc/slurm/slurm.conf"))}
    rc, out = runner(["pgrep", "-x", "slurmctld"], timeout=5)
    if rc == 0:
        ev["slurmctld_active"] = True
    else:
        rc, out = runner(["systemctl", "is-active", "slurmctld"], timeout=5)
        ev["slurmctld_active"] = (rc == 0 and out.strip() == "active")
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


def detect_hardware_profile(facts=None, environ=None,
                            sys_root="/", runner=_run,
                            marker=PROFILE_MARKER):
    """Run every rule over collected facts; highest precedence wins.

    ``facts`` may pre-seed any collector's output (tests inject synthetic
    facts — no live probes run).  Returns the detected profile, a
    confidence label, and the full evidence record.
    """
    env = os.environ if environ is None else environ
    f = dict(facts or {})
    f.setdefault("virt", virt_facts(sys_root, runner))
    f.setdefault("hypervisor", hypervisor_facts(sys_root, runner))
    f.setdefault("block", block_facts(sys_root))
    f.setdefault("gpu", gpu_facts(sys_root))
    f.setdefault("slurm", slurm_facts(sys_root, runner))
    mark, mark_source = machine_mark(marker, env)

    try:
        min_tb = float(env.get("COPS_STORAGE_PROFILE_MIN_TB", "") or
                       DEFAULT_STORAGE_MIN_TB)
    except (TypeError, ValueError):
        min_tb = DEFAULT_STORAGE_MIN_TB

    candidates = {}
    evidence = {"storage_min_tb": min_tb, "machine_mark": mark or None,
                "machine_mark_source": mark_source or None}

    if is_vm_guest(f["virt"]):
        candidates["vm-guest"] = {"source": "virt", "facts": f["virt"]}
    if is_hypervisor(f["hypervisor"]):
        candidates["hypervisor"] = {"source": "hypervisor",
                                    "facts": f["hypervisor"]}
    if f["slurm"].get("slurmctld_active"):
        candidates["cluster-head"] = {"source": "slurmctld",
                                      "facts": f["slurm"]}
    if mark in ("cluster-login", "management"):
        candidates[mark] = {"source": "machine_mark:%s" % mark_source,
                            "facts": {"mark": mark}}
    if f["block"].get("total_raw_capacity_tb", 0) >= min_tb and \
            f["block"].get("physical_disk_count", 0) > 0:
        candidates["storage"] = {"source": "block_capacity",
                                 "facts": {k: f["block"][k] for k in
                                           ("physical_disk_count",
                                            "total_raw_capacity_tb")}}
    if f["gpu"].get("count", 0) > 0:
        candidates["gpu"] = {"source": "pci", "facts": f["gpu"]}
    if f["slurm"].get("slurmd_present") or f["slurm"].get("slurm_conf"):
        candidates["cpu"] = {"source": "slurmd", "facts": f["slurm"]}

    detected = "generic"
    for cand in candidates:
        if PRECEDENCE.index(cand) > PRECEDENCE.index(detected):
            detected = cand

    if detected in ("vm-guest", "hypervisor", "cluster-head", "storage",
                    "gpu", "management", "cluster-login"):
        confidence = "high"
    elif detected == "cpu":
        confidence = "medium"
    else:
        confidence = "low"

    return {"detected_profile": detected,
            "confidence": confidence,
            "operational_role": mark or "",
            "evidence": evidence,
            "candidates": candidates}


def detect_profile():
    """Compat shim: profile name only (AgentConfig keeps the record)."""
    return detect_hardware_profile()["detected_profile"]


def profile_report(cfg=None):
    """JSON-serializable detection report for CLI/Jobs/identity payloads."""
    rep = detect_hardware_profile()
    rep["configured_profile"] = getattr(cfg, "configured_profile", "") or ""
    rep["effective_profile"] = getattr(cfg, "profile",
                                     rep["detected_profile"])
    return rep
