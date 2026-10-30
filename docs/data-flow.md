# Data Flow

> [← Back to README](../README.md)

This document describes the current end-to-end runtime data path from inventory through exporter/BMC collection, Slurm collection, merge, browser rendering, reporting, and notifications.

For exact commands and execution locations, see [Data Acquisition and Command Execution](data-acquisition.md).

## Current collection sequence

![Inventory](infographics/data-flow-inventory-1.svg)

These domains are independent. A scheduler outage does not erase OS/BMC evidence, and a BMC failure does not make an exporter-successful node disappear.

## 1. Load inventory

`cops_read_inventory()` reads the rack/inventory CSV. `cops_inventory_servers(..., require_bmc = FALSE)` keeps managed Linux nodes eligible for Target Agent collection even when a BMC address is missing or malformed.

This is important: lack of BMC configuration no longer drops a node before OS collection is attempted.

## 2. Build exporter targets

For each managed node, `cops_collect_nodes()` builds an ordered alias set from available inventory fields such as:

1. agent-registry canonical names (verified routes lead)
2. `ssh_host`
3. fabric/legacy hostname form (`cops_legacy_name`)
4. canonical hostname

Agent route authority is the identity registry — verified aliases plus the canonical hostname, never `ssh_host` (console routing) or transformed names.

`bin/cops-collect-http` requests the Target Agent over verified HTTPS only (CA validation + management client identity), normally on port `3835`:

```text
GET https://<alias>:3835/?host=<hostname>
```

There is no plaintext-HTTP fallback: missing CA (`agent_ca_unavailable`), missing mgmt identity (`management_identity_unavailable`), pending (`enrollment_pending`) or unresolved (`identity_unresolved`) routes all fail closed without a network request. The first successful alias wins.

## 3. Node-local telemetry

The node exporter performs inspection locally. Depending on endpoint/payload, it reads `/proc`, `/sys`, DMI data, and bounded command output for:

- hostname, OS, kernel, uptime
- CPU count/load/utilization and per-core activity
- memory and swap
- filesystem usage
- interfaces, addresses, routes, neighbors, bonds, bridges, VLANs, LLDP, link details
- systemd services
- sanitized process/user utilization
- DMI/PCI/block inventory
- GPU telemetry through local `nvidia-smi` where available

The management host does not need to remotely shell into the node for normal telemetry.

## 4. Exporter failure handling

If none of a node's aliases answers, `bin/cops-collect-http` writes a `.missing` record with the reason and bounded curl errors.

Default behavior is honest failure evidence:

```text
exporter unreachable -> mark current node collection missing/failed
```

not:

```text
exporter unreachable -> silently SSH and pretend normal collection succeeded
```

There is no alternate collector: `COPS_USE_HTTP_COLLECTOR` and `COPS_LEGACY_SSH_FALLBACK` are deleted, and `cops-collect --ssh`/`--ipmi` refuse with a retirement error. Unreachable agents are reported as failed evidence.

## 5. Hardware collection (out-of-band)

Hardware evidence has two lanes. OS-native facts are produced locally on
each node by its Target Agent — `<COPS_MGMT>` requests
`GET /api/v1/hardware/<capability>` and the agent answers from OS-native
sources (`/proc`, `/sys`, DMI, hwmon) only; it carries no IPMI path.
BMC-facing evidence (sensors/SDR, SEL, FRU, chassis, DCMI, power state)
is produced by the management-side FreeIPMI collector
(`bin/cops-oob-collect` → `cops_oob_collect_fleet`), which issues
read-only ops (`ipmi-sensors`, `ipmi-sel`, `ipmi-fru`, `ipmi-chassis`,
`ipmi-dcmi`, `bmc-info`, `ipmipower --stat`) over remote IPMI 2.0 LAN
from the management host to each asset's bound BMC.

Typical requests:

```text
GET /api/v1/hardware/inventory  # agent OS-native: DMI/proc identity
GET /api/v1/hardware/sensors    # agent OS-native: hwmon readings
GET /api/v1/hardware/thermal    # agent OS-native: hwmon thermal
GET /api/v1/sel                 # retired — honest `unsupported`; SEL is
                                # OOB-only via CopsSelService / ipmi-sel
```

A capability the host cannot serve is an explicit availability state
(`tool_missing`, `device_missing`, `not_supported`, `agent_offline`,
`oob_not_configured`, ...) — it remains a current source failure. Any
prior power value retained for operator context must be labeled as
last-known and cannot satisfy a live safety interlock.

## 6. GPU telemetry

GPU nodes use the same verified-HTTPS Target Agent architecture as CPU nodes. The agent locally executes a bounded `nvidia-smi --query-gpu=...` request and returns structured or compatibility telemetry.

Slurm GRES remains the authority for whether GPUs are expected. A CPU node with no usable NVIDIA driver is not automatically a GPU fault.

## 7. Slurm collection

Slurm is independent of node/BMC collection.

For each configured cluster, `<COPS_MGMT>` requests:

```text
GET https://<exporter-host>:<port>/slurm   # verified HTTPS on enrolled agents
```

The exporter on the Slurm head executes locally:

```bash
sinfo -N -l -r
scontrol show nodes
squeue -h -a -t RUNNING,COMPLETING ...
scontrol show hostnames <nodelist>
sacct -X -S now-1day --state=RUNNING,PENDING -n -P
scontrol show partition
```

The framed response is parsed on `<COPS_MGMT>` and indexed by node/job. Normal scheduler collection does not SSH to the head node.

## 8. Slurm actions

Drain and resume are action paths, not collector paths. COPS sends a token-gated POST to the head-node exporter. The exporter executes locally:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<validated-reason>
scontrol update NodeName=<node> State=UNDRAIN
```

COPS then re-reads the exporter state and performs a fast Slurm refresh so the merged snapshot reflects the confirmed result.

## 9. Normalize and merge

`cops_merge_collection()` combines inventory plus current per-source evidence.

Conceptually:

1. inventory/rack identity and placement
2. BMC evidence
3. OS/hardware/GPU evidence from the node exporter compatibility source
4. Slurm state/jobs/resources
5. derived health and display metrics
6. atomic per-node and fleet publication

Outputs:

```text
collection/nodes/<hostname>.json
collection/merged/all.json
```

### Compatibility naming

The normalized OS telemetry source still uses historical names such as `ssh`/`ssh_status` in parts of the schema. Under the default runtime this is compatibility metadata and **does not prove SSH transport**.

## 10. Snapshot read path

Shiny reads the published snapshot rather than executing infrastructure commands from render functions.

A rack render, node drawer, topology view, report, or cluster page should only consume normalized/cache data unless the user explicitly triggers a separately authorized action or live-detail request.

The cache layer versions on `merged/generation.json` — the semantic snapshot version written last by `cops_merge_collection()` — rather than mtime/size alone, so a same-second, same-size republish still invalidates the view. The RDS companion is only served when its generation matches the marker; an RDS that lags `all.json` past the write window falls back to the JSON parse instead of freezing the view on stale data.

## 11. Authorization scope

Before operational data reaches the browser, COPS applies server-side capability/data scope. Cluster-scoped sessions receive only authorized nodes/rack slots and do not inherit unrelated fleet/facilities evidence merely because the browser hides a control.

## 12. History and Time Machine

The history recorder deduplicates timestamp-only rewrites while preserving meaningful operational/event timestamps. Changed metrics and heartbeat policy continue to populate history.

Time Machine mounts historical evidence for display. It never replaces the live collection file and cannot authorize live BMC, scheduler, or console mutation.

## 13. Network model

Network topology is built primarily from node-side OS evidence, rack/inventory data, BMC addresses, and normalized interface/route data.

Switch/PDU/UPS/environmental evidence enters through the dedicated management-side SNMP collector (`bin/cops-snmp-poll`, `R/services/snmp_service.R` + `config/snmp_profiles/`). Per-asset snapshots publish under `collection/snmp/` and feed the PDU drawer; they are separate from the per-node merge. SNMP calls never live in the node exporter.

## Fetch Missing Data

Fetch/refresh logic evaluates current state/staleness and dispatches only the required collection domains. The HTTP node collector remains the default OS path.

Historical CLI/source labels may still say `ipmi`, `ssh`, and `slurm` because the normalized schema and command interface predate the exporter migration. Interpret `ssh` as the OS telemetry source unless the legacy transport flags were explicitly enabled.

## Background refresh

The background service keeps scheduler data on a faster cadence than the heavier full-fleet cycle. The exact interval is configuration/deployment policy, but the conceptual split is:

- **fast cycle:** Slurm/jobs via head-node Target Agent
- **node cycle:** Target Agent API sweep (OS telemetry) + management-side FreeIPMI OOB BMC sweep + merge; Slurm runs on the fast cycle

Interactive refreshes participate in the same writer-lock protocol so multiple publishers do not overwrite each other.

## Writer coordination

Full collection, recurring refresh, single-node refresh, and live SEL publication coordinate through per-scope lock directories under `COPS_COLLECTION_DIR`:

- `.collect.lock` — node/BMC collection, FETCH DATA, single-node refresh, live SEL publication
- `.collect.lock.slurm` — the Slurm/jobs cycle
- `.collect.lock.merge` — merge/publish

Scopes are independent: the Slurm cycle can collect and publish while the node/BMC scope lease is held.

Each lock carries `lease.json` (`run_id`, `pid`, `pid_start_time`, `process` identity, `source`, `phase`, `origin`, `hostname`, `started_at`, `heartbeat_at`). A lease is valid only while the recorded PID is alive with a matching `/proc` start time (PID-reuse proof), the process identity looks like a COPS collector, and the heartbeat is younger than `COPS_COLLECTION_LEASE_TTL` (default 600 s).

`origin` distinguishes `"interactive"` work the operator is waiting on (FETCH DATA, drawer refresh, live SEL) from `"scheduled"` daemon cycles (`bin/cops-refresh` exports `COPS_COLLECTION_ORIGIN=scheduled`). The header badge contract follows from this: **SYNC** only while an interactive operation is in flight, **STUCK** when a lease heartbeat ages out, **LIVE** otherwise — routine scheduled cycles surface as per-source RUNNING chips rather than a global SYNC. See `cops_collection_status()` (`foreground`/`background`/`stuck`) and `cops_snapshot_badge_state()`.

A current generation that fails to produce all intended records is published as `partial`; it must not leave missing workers represented by an older successful record.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Architecture](architecture.md)
- [API-First Migration](api-migration.md)
- [Slurm](slurm.md)
- [Hardware / out-of-band IPMI](ipmi.md)
