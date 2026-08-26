# IPMI / BMC Collection

> [← Back to README](../README.md)

## Overview

IPMI collection provides out-of-band hardware telemetry: power state, sensor
readings, system event log, field replaceable unit data, and management
controller info. All commands run via `ipmitool -I lanplus` locally on
<COPS_MGMT>, fanned out with `xargs -P`.

## Collection phases

### Phase 1: Power discovery

`cops_discover_ipmi_power()` runs `ipmitool chassis power status` against every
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

`cops_collect_ipmi_details()` runs for nodes with `power=on` or `power=off`
only. Each node gets five `ipmitool` subcommands in a single worker:

| Command | Data collected |
|---|---|
| `sdr list` | Sensor data records — temperatures, fans, power, CPU/MEM usage. Value+unit in field 2 (e.g. `8280 RPM`). |
| `sdr type temperature` | Temperature records only (`Inlet Temp \| 04h \| ok \| 7.1 \| 24 degrees C`). Used for temperature parsing; replaced `sensor list`, which walked the full repository (~16 s vs ~2 s on iDRAC7/8). |
| `fru print 0` | Field replaceable unit — **only Builtin FRU Device (ID 0)** is the server. Parsing all FRU devices and letting the last win reports a NIC as the node model. |
| `sel elist last 50` | System event log — bounded to last 50 entries. Aged Dell BMCs hold thousands of entries; a full elist would dominate per-node cost. |
| `mc info` | Management controller — manufacturer name, firmware revision. |

> **Both `sdr list` and `sdr type temperature` are collected on purpose.**
> `sdr list` (value+unit in field 2) feeds the fan parser and the
> power/CPU/memory regexes. `sdr type temperature` feeds
> `cops_ipmi_temperatures()`, which parses both the historical `sensor list`
> format and the sdr-type format. Do not reintroduce `sensor list` in the
> bulk pass — it walks the full sensor repository and costs ~16 s per node on
> iDRAC7/8-era BMCs versus ~2 s for the per-type walk.

## SEL bounding

Bulk SEL is bounded to `sel elist last 50`. Records carry `bounded = TRUE`
and `window = 50`, so `sel$count` is a **recent-window size**, never a
lifetime total. Full SEL is available on demand via the node drawer's SEL
tab refresh button.

> Every Dell node carries ≥1 benign SEL entry. Warning on SEL count alone
> would mark all nodes WARNING, so only actual severities escalate.

## Credential handling

### Storage

BMC credentials live in a **root-only file** on <COPS_MGMT>
(`<COPS_BMC_CREDS_FILE>`, mode `0600`), outside git. The file is
referenced by path from `clusters.json` (`ipmi.creds_file`).

### Transport

The password **never** enters an R object, command argument, source record,
or log. `ipmitool` receives it only through:

1. <COPS_MGMT> reads the credential file with Python (`json.load`)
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
profile ID per node (`cops_remember_bmc_profiles()`). Subsequent telemetry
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

The primary path: `ipmitool -I lanplus -H <BMC_IP>` run locally on <COPS_MGMT>.
This works for powered-on **and** powered-off nodes, and supports SOL console.

### In-band

When in-band IPMI via `pdsh` is used as a fallback, it:

- Runs `ipmitool` on the compute node itself (via local pdsh from <COPS_MGMT>)
- Requires a running OS — **cannot** serve powered-off nodes or SOL console
- Is tagged `source=ipmi_inband`, `access=in_band`, with a `limitation` string

## Power control

Single-node power control (`cops_ipmi_power()`) runs `ipmitool chassis power
<on|off|reset|status>` locally on <COPS_MGMT>. The BMC IP is resolved from
`bmc_map.txt` using the **legacy** node name.

### Drain interlock

State-changing power commands (`on`, `off`, `reset`) are only permitted when
Slurm has intentionally removed the node from scheduling (DRAIN/DRAINED/
DRAINING base state or +DRAIN flag). This is a hard safety rule enforced
both in the UI and in `cops_ipmi_power()`.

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

## Infographic

![Security Model](infographics/security-model.svg)

## IPMI collection sequence

```mermaid
sequenceDiagram
    participant K as <COPS_MGMT>
    participant B as BMC / iDRAC
    participant C as Cache

    K->>K: Read <COPS_BMC_CREDS_FILE> (root-only)
    K->>K: Export IPMI_PASSWORD
    par Parallel (24 workers)
        K->>B: ipmitool -I lanplus -E chassis power status
        K->>B: ipmitool -I lanplus -E sdr list
        K->>B: ipmitool -I lanplus -E sel elist last 50
        K->>B: ipmitool -I lanplus -E fru
    end
    B-->>K: Power / SDR / SEL / FRU data
    K->>C: Write to collection/ipmi/<node>.json
    K->>K: cops_merge_collection()
    K->>C: Write merged snapshot
```

## SOL console sequence

```mermaid
sequenceDiagram
    participant U as User (Admin)
    participant S as Shiny Server
    participant T as tmux (cops-sol-{node})
    participant H as <COPS_MGMT> (local)
    participant B as BMC

    U->>S: Click "Open Console"
    S->>S: cops_guard(admin)
    S->>T: tmux new-session (if not exists)
    T->>H: local ipmitool on <COPS_MGMT>
    H->>H: Export IPMI_PASSWORD
    H->>B: ipmitool -I lanplus -E sol deactivate
    H->>B: ipmitool -I lanplus -E sol activate
    B-->>H: SOL stream
    H-->>T: PTY data

    loop Every 500ms
        S->>T: tmux capture-pane
        T-->>S: Captured text
        S-->>U: sendCustomMessage("sol_update")
    end

    U->>S: Type text + Enter
    S->>T: tmux send-keys -l
    T->>H: PTY input
    H->>B: SOL input

    U->>S: Click "Disconnect"
    S->>T: tmux kill-session
    T->>H: ipmitool exits
    H->>B: ipmitool sol deactivate
```
