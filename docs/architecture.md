# Architecture

> [← Back to README](../README.md)

COPS — Cluster Operations Platform & Services uses a three-layer architecture:

1. **Frontend / Access** — `<COPS_FND>` terminates browser HTTPS and the reverse tunnel. It does not collect infrastructure data and is not a compute jump host.
2. **Application / Operations / Collection** — `<COPS_MGMT>` runs Shiny, collection orchestration, merge/cache, BMC LANplus actions, audit, reporting, notifications, and console helpers.
3. **Managed Infrastructure** — compute/GPU/login nodes, Slurm head nodes, and BMCs. Normal OS and Slurm telemetry is exposed through the native HTTP exporter; BMC telemetry uses Redfish or LANplus.

The central architectural rule is:

> **API-first means remote collection is requested through an API and commands execute locally on the system that owns the data.**

COPS does not normally SSH into every node to execute telemetry commands. SSH remains for explicitly opened interactive consoles, controlled administrator bootstrap/deployment, custom remote-command rules, the frontend reverse tunnel, and explicitly enabled legacy fallback.

See [Data Acquisition and Command Execution](data-acquisition.md) for the command-by-command reference.

## Topology

```text
Browser
   |
   | HTTPS
   v
<COPS_FND>
   |
   | reverse tunnel to loopback Shiny listener
   v
<COPS_MGMT>
   |
   +-- HTTP --> node cops-exporter ------> local Linux commands + /proc + /sys
   |
   +-- HTTP --> Slurm head exporter -----> local sinfo/scontrol/squeue/sacct
   |
   +-- HTTPS ----------------------------> BMC Redfish
   |
   +-- local ipmitool -I lanplus --------> BMC RMCP+
```

![COPS architecture layer stack](infographics/architecture-stack.svg)

![COPS production architecture](infographics/architecture-overview.svg)

![COPS collection and consumer flow](infographics/data-flow.svg)

## Layer responsibilities

| Layer | Host / target | Role |
|---|---|---|
| Frontend / Access | `<COPS_FND>` | Browser-facing HTTPS, reverse-tunnel termination, WebSocket proxying. No collectors and no infrastructure command execution. |
| Application / Operations / Collection | `<COPS_MGMT>` | Shiny, collection orchestration, normalized snapshot, direct BMC-network access, local LANplus actions, merge/cache, reporting, notifications, audit, console helpers. |
| Managed Linux nodes | CPU/GPU/login/utility nodes | Run `cops-exporter`; local exporter reads `/proc`, `/sys`, DMI and bounded OS commands. |
| Slurm head nodes | configured `head_node` / `exporter_host` | Run `cops-exporter`; local exporter executes Slurm CLI and exposes scheduler APIs. |
| BMCs | iDRAC/BMC management controllers | Redfish HTTPS for supported telemetry; RMCP+ LANplus fallback from `<COPS_MGMT>`. |
| Network/facility devices | switches, PDUs, UPSs | No production SNMP provider yet. Future `SnmpProvider` boundary. |

## Deployment and remote access

The Shiny application runs as `cops-hpc-ops-shiny` on `<COPS_MGMT>`, bound to `127.0.0.1:<COPS_SHINY_PORT>` only. Browser traffic reaches it through the reverse tunnel initiated by `<COPS_MGMT>` toward `<COPS_FND>`.

The frontend is intentionally outside the collection path. Compromise or outage of the browser-facing proxy must not turn it into a privileged compute/BMC jump host.

## Runtime data-source separation

COPS keeps independent source state and provenance even though the default transport has changed from SSH to HTTP exporter.

| Logical source | Default transport | Execution location | Primary persisted evidence |
|---|---|---|---|
| BMC | Redfish HTTPS / local LANplus | BMC or `<COPS_MGMT>` | `collection/ipmi/<host>.json` |
| OS / node telemetry | HTTP exporter | Managed node | compatibility node record, historically represented through the `ssh` source schema |
| Slurm | HTTP exporter | Slurm head | `collection/slurm/<cluster>/slurm.json` |

### Compatibility naming

Some normalized fields and paths still use historical names such as `ssh`, `ssh_status`, `collection/ssh/`, and `state/ssh.json`. Under the default runtime these names identify the **OS telemetry source schema**, not the transport. HTTP exporter collection can populate that compatibility shape without making an SSH connection.

Actual SSH collection is legacy and requires explicit operator opt-in (`COPS_USE_HTTP_COLLECTOR=0` or `COPS_LEGACY_SSH_FALLBACK=1`).

## Command execution boundary

### Linux nodes

`<COPS_MGMT>` calls `cops-exporter` over HTTP. The exporter locally reads or executes bounded operations such as:

- `/proc/stat`, `/proc/loadavg`, `/proc/meminfo`, `/proc/uptime`
- `/sys/class/net`, `/sys/class/dmi/id/*`
- `hostname`, `nproc`, `df`, `systemctl`, sanitized `ps`
- optional `ip`, `bridge`, `nmcli`, `lldpcli`, `ethtool`, `lscpu`, `dmidecode`, `lspci`, `lsblk`, `sensors`
- `nvidia-smi` on GPU-capable nodes

Shiny never parses those raw commands directly.

### Slurm

`<COPS_MGMT>` requests `GET /slurm` or structured `/api/v1/slurm/...` endpoints from the head-node exporter. The exporter locally runs `sinfo`, `scontrol`, `squeue`, and `sacct`.

Drain/resume uses token-gated HTTP POST actions. The exporter executes:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<validated-reason>
scontrol update NodeName=<node> State=UNDRAIN
```

No runtime SSH to the head is required for normal scheduler collection or maintenance.

### BMC

BMC telemetry is Redfish-first where firmware supports the required resource. LANplus fallback executes locally on `<COPS_MGMT>` using `IPMI_PASSWORD` + `ipmitool -E`.

Current power mutation is local LANplus, not Redfish-first. Do not describe it otherwise unless the implementation changes.

## Data publication

Every collection generation stages transient results under `collection/raw/<run-id>/`. Current missing/unreachable workers become explicit failure evidence; an older success is never allowed to look like a fresh success.

`cops_merge_collection()` publishes:

- `collection/nodes/<hostname>.json`
- `collection/merged/all.json`

Shiny renders from the merged snapshot. Opening a rack, node drawer, cluster page, report, or topology view must not trigger raw infrastructure collection in the render path.

## Service monitoring

Watched systemd services use exporter HTTP (`GET /api/v1/services?names=...`) on the normal path. The exporter runs read-only systemd inspection locally. A rule does not create its own SSH session.

Node/exporter unreachability and stale telemetry suppress dependent service checks rather than manufacturing a storm of service failures.

## SNMP boundary

The current Development branch does not yet implement production SNMP polling for switches, PDUs, UPSs, or environmental devices. The intended design is a separate provider:

```text
NodeProvider  -> HTTP exporter
SlurmProvider -> HTTP exporter
BmcProvider   -> Redfish / LANplus
SnmpProvider  -> switches / PDUs / UPSs
```

SNMP must not be mixed into the node exporter merely because it is another monitoring protocol.

## Security invariants

- `<COPS_FND>` is browser access only and never a collection jump host.
- Normal node and Slurm monitoring is HTTP exporter based.
- Interactive SSH is a separate, explicit operator workflow.
- Legacy SSH/pdsh collection is opt-in only and must never be a silent fallback.
- BMC credentials remain outside git in root-only files.
- `ipmitool` passwords use `IPMI_PASSWORD` and `-E`, never `-P`.
- Exporter POST actions require a configured token and fail closed without one.
- Process telemetry excludes argv/environment secrets.
- Historical Time Machine state is display-only and cannot authorize live mutation.
- Current failures remain failures; last-known values are contextual history only.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [API-First Migration](api-migration.md)
- [BMC / Redfish / IPMI](ipmi.md)
- [Slurm](slurm.md)
- [Security](security.md)
