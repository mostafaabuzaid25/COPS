# IPMI / BMC Collection

> [← Back to README](../README.md)

## Overview

IPMI collection provides out-of-band hardware telemetry: power state, sensor
readings, system event log, field replaceable unit data, and management
controller info. All commands run via `ipmitool -I lanplus` on the OOB
management host, fanned out with `xargs -P`.

## Collection phases

### Phase 1: Power discovery

`ksl_discover_ipmi_power()` runs `ipmitool chassis power status` against every
BMC in the inventory. Each BMC is tried with configured credential profiles
until one succeeds. The matching profile ID is stored for subsequent
telemetry passes.

Power states:

| State | Detection |
|---|---|
| `on` | Output contains "Power is on" |
| `off` | Output contains "Power is off" |
| `bmc_unreachable` | Timeout, no route, connection refused, cannot connect |
| `unknown` | Unclassifiable response |

### Phase 2: Detailed telemetry

`ksl_collect_ipmi_details()` runs for nodes with `power=on` or `power=off`
only. Each node gets five `ipmitool` subcommands in a single worker:

| Command | Data collected |
|---|---|
| `sdr list` | Sensor data records — temperatures, fans, power, CPU/MEM usage. Value+unit in field 2 (e.g. `8280 RPM`). |
| `sensor list` | Same sensors in split format (e.g. `8280.000 \| RPM`). Used for temperature parsing. |
| `fru print 0` | Field replaceable unit — **only Builtin FRU Device (ID 0)** is the server. Parsing all FRU devices and letting the last win reports a NIC as the node model. |
| `sel elist last 50` | System event log — bounded to last 50 entries. Aged Dell BMCs hold thousands of entries; a full elist would dominate per-node cost. |
| `mc info` | Management controller — manufacturer name, firmware revision. |

> **Both `sdr list` and `sensor list` are collected on purpose.** They are
> not redundant: `sdr list` puts value+unit in field 2 while `sensor list`
> splits them. The fan parser and power/CPU/memory regexes are written
> against the `sdr list` shape. Dropping either breaks fans or
> power/CPU/memory metrics.

## SEL bounding

Bulk SEL is bounded to `sel elist last 50`. Records carry `bounded = TRUE`
and `window = 50`, so `sel$count` is a **recent-window size**, never a
lifetime total. Full SEL is available on demand via the node drawer's SEL
tab refresh button.

> Every Dell node carries ≥1 benign SEL entry. Warning on SEL count alone
> would mark all nodes WARNING, so only actual severities escalate.

## Credential handling

### Storage

BMC credentials live in a **root-only file** on the OOB host
(`/etc/ksl-hpc/bmc_creds.json`, mode `0600`), outside git. The file is
referenced by path from `clusters.json` (`ipmi.creds_file`).

### Transport

The password **never** enters an R object, command argument, source record,
or log. `ipmitool` receives it only through:

1. The OOB host reads the credential file with Python (`json.load`)
2. The password is exported as `IPMI_PASSWORD` environment variable
3. `ipmitool` reads it with `-E` (environment)

```bash
# Correct — password in environment, not visible in ps
IPMI_PASSWORD=$(python3 -c "import json;print(json.load(open('$CREDS_FILE'))['password'])")
export IPMI_PASSWORD
ipmitool -I lanplus -H "$BMC" -U "$USER" -E chassis power status

# WRONG — password visible in process list to any local user
ipmitool -I lanplus -H "$BMC" -U "$USER" -P "$PASSWORD" chassis power status
```

**Never use `-P`.** It puts the secret in the process list where any local
user can read it with `ps`.

### Profile rotation

The credential file supports multiple profiles (username/password pairs).
Power discovery tries each profile until one succeeds and stores the matching
profile ID per node (`ksl_remember_bmc_profiles()`). Subsequent telemetry
passes use the remembered profile first, falling back to the first profile
if the affinity is lost.

### What never contains credentials

- R source code
- Shiny UI / browser responses
- Rack CSV
- Git repository
- Command-line arguments (`ps` visible)
- Audit logs
- Collection JSON records

## In-band vs out-of-band access

### Out-of-band (OOB)

The primary path: `ipmitool -I lanplus -H <BMC_IP>` from the OOB host. This
works for powered-on **and** powered-off nodes, and supports SOL console.

### In-band

When BMC subnets are not routable from the OOB host, in-band IPMI via `pdsh`
can be used as a fallback. In-band IPMI:

- Runs `ipmitool` on the compute node itself (via pdsh from a login node)
- Requires a running OS — **cannot** serve powered-off nodes or SOL console
- Is tagged `source=ipmi_inband`, `access=in_band`, with a `limitation` string

## Power control

Single-node power control (`ksl_ipmi_power()`) runs `ipmitool chassis power
<on|off|reset|status>` via the OOB host. The BMC IP is resolved from
`bmc_map.txt` using the **legacy** node name.

### Drain interlock

State-changing power commands (`on`, `off`, `reset`) are only permitted when
Slurm has intentionally removed the node from scheduling (DRAIN/DRAINED/
DRAINING base state or +DRAIN flag). This is a hard safety rule enforced
both in the UI and in `ksl_ipmi_power()`.

| Slurm state | Power control |
|---|---|
| IDLE, MIXED, ALLOCATED, DOWN (without DRAIN) | **Locked** — "SCHEDULING ACTIVE · POWER CONTROL LOCKED" |
| DRAIN, DRAINED, DRAINING, IDLE+DRAIN, DOWN+DRAIN | **Enabled** — "DRAINED · POWER CONTROL ENABLED" |

`stat` (power status refresh) is always allowed.

## Related documentation

- [Collectors](collectors.md) — The three independent collectors
- [Security](security.md) — Credential protection and authorization
- [Node Viewer](node-viewer.md) — Power control UI and drain interlock
- [Troubleshooting](troubleshooting.md) — IPMI authentication failure, BMC not found
