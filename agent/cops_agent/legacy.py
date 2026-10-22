"""Compatibility payloads carried over from bin/cops-exporter.

The legacy probe reuses the same shell program the old COPS SSH collector ran,
so the node-side parsers in R/collect.R continue to work unchanged.  Local
``ipmitool -I open`` avoids any BMC network fan-out from the management host.
"""

import glob
import os
import socket
import stat
from concurrent.futures import ThreadPoolExecutor

from .util import b64, have, now_iso, run

IPMI_TIMEOUT = 45
SSH_TIMEOUT = 240
SLURM_TIMEOUT = 300

# Same shell program the COPS SSH probe sends through ssh.  Kept static so the
# node-side parsers in R/collect.R continue to work unchanged.
COPS_SSH_PROBE = r"""printf "__COPS_HOST__\n"; hostname 2>/dev/null
printf "__COPS_OS__\n"; cat /etc/os-release 2>/dev/null; uptime 2>/dev/null
printf "__COPS_HW__\n"; nproc 2>/dev/null; printf "%s\n" "---"; free -m 2>/dev/null; printf "%s\n" "---"; cat /proc/loadavg 2>/dev/null
printf "__COPS_FS__\n"; df -h -x tmpfs -x devtmpfs 2>/dev/null | head -20
printf "__COPS_GPU__\n"; command -v nvidia-smi >/dev/null 2>&1 && { nvidia-smi 2>/dev/null | grep -m1 Driver.Version; nvidia-smi --query-gpu=index,name,uuid,pci.bus_id,driver_version,temperature.gpu,utilization.gpu,utilization.memory,memory.total,memory.used,power.draw,power.limit,fan.speed,clocks.current.graphics,clocks.current.memory,pstate --format=csv,noheader,nounits 2>/dev/null; }
printf "__COPS_INVENTORY__\n";
printf "___LSCPU___\n"; command -v lscpu >/dev/null 2>&1 && lscpu 2>/dev/null;
printf "___DMIDECODE_CPU___\n"; command -v dmidecode >/dev/null 2>&1 && dmidecode -t 4 2>/dev/null;
printf "___DMIDECODE_CACHE___\n"; command -v dmidecode >/dev/null 2>&1 && dmidecode -t 7 2>/dev/null;
printf "___DMIDECODE_MEM___\n"; command -v dmidecode >/dev/null 2>&1 && dmidecode -t 17 2>/dev/null;
printf "___DMIDECODE_SYSTEM___\n"; command -v dmidecode >/dev/null 2>&1 && dmidecode -t 0 -t 1 -t 2 -t 3 2>/dev/null;
printf "___LSPCI___\n"; command -v lspci >/dev/null 2>&1 && lspci -mm -nn 2>/dev/null;
printf "___LSBLK___\n"; if command -v lsblk >/dev/null 2>&1; then lsblk -J -O 2>/dev/null || lsblk -J 2>/dev/null || lsblk -o NAME,SIZE,TYPE,ROTA,MODEL,STATE 2>/dev/null; fi;
printf "___NET_ADDR___\n"; if [ -d /sys/class/net ]; then (for i in /sys/class/net/*/address; do [ -f "$i" ] && { n=$(basename $(dirname $i)); [ "$n" != "lo" ] && printf "%s=%s\n" "$n" "$(cat $i)"; }; done) 2>/dev/null; fi;
printf "___NET_LINK___\n"; command -v ip >/dev/null 2>&1 && ip -brief link 2>/dev/null | grep -v "^lo[[:space:]]" || true;
printf "___NET_IP___\n"; command -v ip >/dev/null 2>&1 && { ip -j address 2>/dev/null || ip -brief address 2>/dev/null; } || true;
printf "___NET_ROUTE___\n"; command -v ip >/dev/null 2>&1 && { ip -j route 2>/dev/null || ip route 2>/dev/null; } || true;
printf "___NET_LINK_JSON___\n"; command -v ip >/dev/null 2>&1 && { ip -j -d link show 2>/dev/null; } || true;
printf "___NET_NEIGH___\n"; command -v ip >/dev/null 2>&1 && { ip -j neigh 2>/dev/null; } || true;
printf "___NET_BRIDGE___\n"; command -v bridge >/dev/null 2>&1 && { bridge -j link 2>/dev/null; printf -- "---\n"; bridge -j vlan 2>/dev/null; } || true;
printf "___NET_BONDING___\n"; if [ -d /proc/net/bonding ]; then for f in /proc/net/bonding/*; do printf -- "=== %s ===\n" "$(basename "$f")"; cat "$f" 2>/dev/null; done; fi;
printf "___NET_NMCLI___\n"; if command -v nmcli >/dev/null 2>&1; then ( command -v timeout >/dev/null 2>&1 && timeout 10 nmcli -t -f GENERAL.DEVICE,GENERAL.TYPE,GENERAL.HWADDR,IP4.ADDRESS,IP4.GATEWAY,GENERAL.MTU,802-3-ETHERNET.SPEED device show 2>/dev/null ) || nmcli -t -f GENERAL.DEVICE,GENERAL.TYPE,GENERAL.HWADDR,IP4.ADDRESS,IP4.GATEWAY,GENERAL.MTU,802-3-ETHERNET.SPEED device show 2>/dev/null; fi || true;
printf "___NET_RESOLV___\n"; cat /etc/resolv.conf 2>/dev/null || true;
printf "___NET_HOSTNAME_FQDN___\n"; hostname -f 2>/dev/null || true;
printf "___NET_LLDP___\n"; if command -v lldpcli >/dev/null 2>&1; then ( command -v timeout >/dev/null 2>&1 && timeout 10 lldpcli show neighbors -f json 2>/dev/null ) || lldpcli show neighbors -f json 2>/dev/null; fi || true;
printf "___NET_ETHTOOL___\n"; if command -v ethtool >/dev/null 2>&1; then for i in $(ls /sys/class/net 2>/dev/null | grep -v "^lo$"); do printf -- "=== %s ===\n" "$i"; ( command -v timeout >/dev/null 2>&1 && timeout 5 ethtool -i "$i" 2>/dev/null ) || ethtool -i "$i" 2>/dev/null; printf -- "---\n"; ( command -v timeout >/dev/null 2>&1 && timeout 5 ethtool "$i" 2>/dev/null ) || ethtool "$i" 2>/dev/null; done; fi;
printf "___NET_ETHTOOL_STATS___\n"; if command -v ethtool >/dev/null 2>&1; then for i in $(ls /sys/class/net 2>/dev/null | grep -v "^lo$"); do printf "=== %s ===\n" "$i"; ( command -v timeout >/dev/null 2>&1 && timeout 5 ethtool -S "$i" 2>/dev/null | head -n 50 ) || ethtool -S "$i" 2>/dev/null | head -n 50; done; fi;
printf "___SENSORS___\n"; if command -v sensors >/dev/null 2>&1; then ( command -v timeout >/dev/null 2>&1 && timeout 15 sensors 2>/dev/null ) || sensors 2>/dev/null; fi;
printf "___MDSTAT___\n"; cat /proc/mdstat 2>/dev/null;
printf "__COPS_SERVICES__\n"; if command -v systemctl >/dev/null 2>&1; then printf "___UNITS___\n"; systemctl list-units --type=service --all --no-pager --no-legend --plain 2>/dev/null; printf "___UNIT_FILES___\n"; systemctl list-unit-files --type=service --no-pager --no-legend 2>/dev/null; else printf "__NO_SYSTEMD__\n"; fi;
printf "__COPS_DETAIL__\n"; for f in sys_vendor product_name product_serial bios_version board_name board_serial; do printf "%s=" "$f"; cat /sys/class/dmi/id/$f 2>/dev/null; done
printf "kernel="; uname -r 2>/dev/null
printf "SERVICES\n"; command -v systemctl >/dev/null 2>&1 && systemctl --failed --no-legend --plain 2>/dev/null | head -20
printf "NETWORK\n"; command -v ip >/dev/null 2>&1 && ip -brief address 2>/dev/null"""


# Inner shell program for expanding a multi-node squeue into one-row-per-node.
SQUEUE_SCRIPT = r"""
_cops_tmp=$(mktemp "${TMPDIR:-/tmp}/cops-squeue.XXXXXX") || exit 70
trap 'rm -f -- "$_cops_tmp"' 0 1 2 15
squeue -h -a -t RUNNING,COMPLETING -o "%i|%u|%a|%j|%T|%M|%l|%L|%C|%P|%b|%o|%Z|%N" >"$_cops_tmp" || exit $?
_cops_expand_rc=0
while IFS="|" read -r jid usr acct jname state runtime timelimit timeleft cpus part gres command workdir nodes; do
  [ -n "$jid" ] || continue
  _cops_hosts=$(scontrol show hostnames "$nodes" 2>/dev/null); _cops_host_rc=$?
  if [ "$_cops_host_rc" -ne 0 ]; then _cops_expand_rc=$_cops_host_rc; continue; fi
  printf "%s\n" "$_cops_hosts" | while IFS= read -r node; do
    [ -n "$node" ] || continue
    printf "%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n" "$jid" "$usr" "$acct" "$jname" "$state" "$runtime" "$timelimit" "$timeleft" "$cpus" "$part" "$gres" "$command" "$workdir" "$node"
  done
done <"$_cops_tmp"
exit "$_cops_expand_rc"
"""


# Live CPU/NIC telemetry probe — identical marker sections to
# COPS_TELEMETRY_CPU_SCRIPT in R/telemetry.R so cops_telemetry_parse()
# consumes the output unchanged.  Runs locally; no SSH.
TELEMETRY_PROBE = """\
export PATH=/usr/local/bin:/usr/bin:/usr/local/sbin:/usr/sbin:/bin:/sbin
echo '___COPS_CPUSTAT1___'
cat /proc/stat
echo '___COPS_CPUFREQ___'
for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do
  [ -f "$f" ] && echo "$f $(cat "$f" 2>/dev/null)"
done
echo '___COPS_CPUTOPO___'
for c in /sys/devices/system/cpu/cpu[0-9]*; do
  [ -d "$c" ] || continue
  id=$(basename "$c")
  core=$(cat "$c/topology/core_id" 2>/dev/null)
  pkg=$(cat "$c/topology/physical_package_id" 2>/dev/null)
  sib=$(cat "$c/topology/thread_siblings_list" 2>/dev/null)
  online=$(cat "$c/online" 2>/dev/null)
  [ -z "$online" ] && online=1
  printf '%s core=%s pkg=%s sib=%s online=%s\\n' "$id" "$core" "$pkg" "$sib" "$online"
done
echo '___COPS_NIC1___'
for i in $(ls /sys/class/net 2>/dev/null | grep -v '^lo$'); do
  printf '=== %s ===\\n' "$i"
  ethtool -S "$i" 2>/dev/null | grep -E '^[[:space:]]*(rx_packets|rx_bytes|tx_packets|tx_bytes|rx_errors|tx_errors):' || true
done
sleep 1
echo '___COPS_CPUSTAT2___'
cat /proc/stat
echo '___COPS_NIC2___'
for i in $(ls /sys/class/net 2>/dev/null | grep -v '^lo$'); do
  printf '=== %s ===\\n' "$i"
  ethtool -S "$i" 2>/dev/null | grep -E '^[[:space:]]*(rx_packets|rx_bytes|tx_packets|tx_bytes|rx_errors|tx_errors):' || true
done
"""


# In-band SEL commands — identical to the COLLECT_COMMAND/CLEAR_COMMAND
# strings cops-sel-live used to push over pdsh/SSH.  Output keeps the
# __COPS_*__ markers so downstream parsers consume it unchanged.
#
# `-I open` is explicit so these commands can never select a network
# interface from IPMI_* environment or ipmitool defaults — in-band only.
SEL_COLLECT_SCRIPT = (
    'sel_output=$(ipmitool -I open sel elist 2>&1); sel_rc=$?; '
    'printf "%s\\n" "$sel_output"; '
    'printf "__COPS_COLLECT_RC__=%s\\n" "$sel_rc"; exit "$sel_rc"')

SEL_CLEAR_SCRIPT = (
    'clear_output=$(ipmitool -I open sel clear 2>&1); clear_rc=$?; '
    'printf "%s\\n" "$clear_output"; '
    'printf "__COPS_CLEAR_RC__=%s\\n" "$clear_rc"; '
    'if [ "$clear_rc" -ne 0 ]; then exit "$clear_rc"; fi; '
    'attempt=0; verify_rc=1; remaining=unknown; '
    'while [ "$attempt" -lt 8 ]; do sleep 2; '
    'verify_output=$(ipmitool -I open sel elist 2>&1); verify_rc=$?; '
    'if [ "$verify_rc" -eq 0 ]; then '
    'remaining=$(printf "%s\\n" "$verify_output" | grep -F "|" | '
    'grep -Eiv "log area (reset|cleared)|sel.*(reset|cleared)" | wc -l); '
    'if [ "$remaining" -eq 0 ]; then printf "%s\\n" "$verify_output"; '
    'printf "__COPS_VERIFY_RC__=0\\n"; exit 0; fi; fi; '
    'attempt=$((attempt + 1)); done; printf "%s\\n" "$verify_output"; '
    'printf "__COPS_VERIFY_RC__=%s\\n" "$verify_rc"; '
    'printf "__COPS_REMAINING__=%s\\n" "$remaining"; exit 22')


def ipmi_power_state(stdout, stderr, rc):
    """Normalize ``ipmitool -I open chassis power status`` output.

    In-band only — failures describe the LOCAL device/tool state, never a
    network BMC: tool_missing, device_missing, permission_denied,
    timeout, command_failed, unknown.
    """
    text = (stdout + "\n" + stderr).lower()
    if "chassis power is on" in text:
        return "on"
    if "chassis power is off" in text:
        return "off"
    if rc == 124 or "timed out" in text or "timeout" in text:
        return "timeout"
    if "permission denied" in text:
        return "permission_denied"
    if "could not open device" in text or "no such device" in text or \
            "cannot open" in text:
        return "device_missing"
    if "command not found" in text or "no such file" in text:
        return "tool_missing"
    if "not supported" in text or "not implemented" in text:
        return "not_supported"
    if "error" in text or "failed" in text or "unable" in text:
        return "command_failed"
    return "unknown"


def run_ipmi_open(*args):
    return run(["/usr/bin/timeout", str(IPMI_TIMEOUT), "/usr/bin/ipmitool",
                "-I", "open"] + list(args), timeout=IPMI_TIMEOUT + 5)


def _ipmi_probe_state():
    """Pre-flight check for in-band IPMI before running ipmitool.

    Returns a normalized power-state string (tool_missing,
    device_missing, permission_denied) or "" when the local interface
    looks usable.
    """
    if not have("ipmitool"):
        return "tool_missing"
    devices = []
    for path in glob.glob("/dev/ipmi*"):
        try:
            if stat.S_ISCHR(os.stat(path).st_mode):
                devices.append(path)
        except OSError:
            continue
    if not devices:
        return "device_missing"
    if not any(os.access(d, os.R_OK | os.W_OK) for d in devices):
        return "permission_denied"
    return ""


def collect_ipmi():
    rec = {
        "bmc_ip": "local",
        "credential_profile": "open",
        "power": "unknown",
        "power_status": 255,
        "power_stdout_b64": "",
        "power_stderr_b64": "",
    }
    probe = _ipmi_probe_state()
    if probe:
        rec["power"] = probe
        rc, out, err = 255, "", ""
    else:
        rc, out, err = run_ipmi_open("chassis", "power", "status")
        rec["power"] = ipmi_power_state(out, err, rc)
    rec["power_status"] = rc
    rec["power_stdout_b64"] = b64(out)
    rec["power_stderr_b64"] = b64(err)

    if rec["power"] in ("on", "off"):
        for key, subcmd in [
            ("sdr", ["sdr", "list"]),
            ("sensors", ["sdr", "type", "temperature"]),
            ("fru", ["fru", "print", "0"]),
            ("sel", ["sel", "elist", "last", "50"]),
            ("mc_info", ["mc", "info"]),
            ("dcmi_power", ["dcmi", "power", "reading"]),
            ("psu", ["sdr", "type", "power supply"]),
        ]:
            rc, out, err = run_ipmi_open(*subcmd)
            rec["%s_status" % key] = rc
            rec["%s_stdout_b64" % key] = b64(out)
            rec["%s_stderr_b64" % key] = b64(err)
    else:
        for key in ["sdr", "sensors", "fru", "sel", "mc_info", "dcmi_power", "psu"]:
            rec["%s_status" % key] = 255
            rec["%s_stdout_b64" % key] = ""
            rec["%s_stderr_b64" % key] = ""
    return rec


def collect_ssh():
    rc, out, err = run(COPS_SSH_PROBE, timeout=SSH_TIMEOUT, shell=True)
    return {
        "status": rc,
        "stdout_b64": b64(out),
        "stderr_b64": b64(err),
        "fallback": False,
    }


# Previous /proc/stat read — module state so a second collect_node() call in
# the same agent process computes a real delta.  The first call reports
# "warming_up" with cpu_utilization_pct = None rather than fabricating 0%.
_PREV_PROC_STAT = None


def _collect_utilization():
    """CPU utilization + memory-used percent for the legacy payload.

    ``cpu_status`` is ``ok`` when a finite delta exists, ``warming_up`` on
    the first sample in this process (no previous /proc/stat baseline yet),
    and ``error`` when the collector could not produce a reading.
    """
    from .collectors.system import (_cpu_util_delta, _mem_used_pct,
                                    _read_proc_stat)
    util = {"cpu_utilization_pct": None, "memory_used_pct": None,
            "sampled_at": now_iso(), "warmup": False,
            "cpu_status": "error"}
    try:
        curr = _read_proc_stat()
        global _PREV_PROC_STAT
        if not curr:
            util["cpu_status"] = "error"
        elif _PREV_PROC_STAT is None:
            _PREV_PROC_STAT = curr
            util["warmup"] = True
            util["cpu_status"] = "warming_up"
        else:
            total = _cpu_util_delta(_PREV_PROC_STAT, curr).get("total")
            _PREV_PROC_STAT = curr
            util["cpu_utilization_pct"] = total
            # dt <= 0 (counter reset after reboot / invalid interval) is an
            # invalid reading, not a first sample — report it as error.
            util["cpu_status"] = "ok" if total is not None else "error"
        util["memory_used_pct"] = _mem_used_pct()
    except Exception:
        util["cpu_status"] = "error"
    return util


def collect_node(host, node_profile="cpu"):
    if not host:
        rc, host, _ = run(["hostname", "-s"], timeout=5)
        host = (host or "unknown").strip()
    # The payload records the node's own canonical name as its answered
    # route — management no longer passes an ssh_target alias.
    rc, target, _ = run(["hostname"], timeout=5)
    answered_route = (target or host).strip()
    if not node_profile:
        node_profile = "cpu"

    # IPMI details and the OS probe can run concurrently.
    with ThreadPoolExecutor(max_workers=2) as pool:
        ipmi_future = pool.submit(collect_ipmi)
        ssh_future = pool.submit(collect_ssh)
        ipmi = ipmi_future.result()
        ssh = ssh_future.result()

    if ipmi["power"] == "off":
        ssh["skipped"] = True
        ssh["ssh_status"] = "not_attempted_powered_off"
    else:
        ssh["skipped"] = False
        ssh["ssh_status"] = "not_attempted" if ssh["status"] != 0 else "collected"
    ssh["target"] = answered_route

    utilization = _collect_utilization()

    return {
        "hostname": host,
        "collected_at": now_iso(),
        "profile": node_profile,
        "ipmi": ipmi,
        "ssh": ssh,
        "utilization": utilization,
        "cpu_status": utilization["cpu_status"],
    }


def collect_slurm():
    sections = []
    for name, cmd in [
        ("COPS_SINFO", ["sinfo", "-N", "-l", "-r"]),
        ("COPS_SCONTROL", ["scontrol", "show", "nodes"]),
        ("COPS_SQUEUE", ["sh", "-c", SQUEUE_SCRIPT]),
        ("COPS_SACCT", ["sacct", "-X", "-S", "now-1day", "--state=RUNNING,PENDING", "-n", "-P"]),
        ("COPS_PARTITIONS", ["scontrol", "show", "partition"]),
    ]:
        rc, stdout, stderr = run(cmd, timeout=45)
        if rc != 0 and not stdout:
            stdout = stderr
        sections.append("---%s_START---" % name)
        sections.append(stdout.rstrip("\n"))
        sections.append("---%s_STATUS=%d---" % (name, rc))
        sections.append("---%s_END---" % name)
    return "\n".join(sections) + "\n"


def hostname_short():
    rc, out, _ = run(["hostname", "-s"], timeout=5)
    return (out or socket.gethostname() or "unknown").strip()
