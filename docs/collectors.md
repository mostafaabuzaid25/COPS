# Collectors

> [← Back to README](../README.md)

COPS has three logical collection domains with independent state and provenance:

1. **Hardware ("ipmi")** — local in-band IPMI + OS-native sources, collected by the Target Agent on each node.
2. **Node OS telemetry** — the same Target Agent HTTP API on each managed node.
3. **Slurm** — Target Agent HTTP API on each configured Slurm head/login host.

No management-side BMC transport exists: hardware data is *requested* through the agent API and *produced* on the node.

Legacy SSH/pdsh collectors are fully removed. The Target Agent API is the only managed-node collection transport; `cops-collect --ipmi/--ssh` are refused, and `bin/cops-collect-one-node`/`bin/cops-collect-parallel` are deleted.

See [Data Acquisition and Command Execution](data-acquisition.md) for the exact commands and execution locations.

## Overview

| Collector | Default path | Execution location | Legacy path | State / output |
|---|---|---|---|---|
| Hardware (in-band) | `<COPS_MGMT>` → agent `GET /api/v1/hardware/*` | agent on each node (`ipmitool -I open`, OS-native) | RETIRED — no BMC-network transport remains | `collection/ipmi/<host>.json`, `state/ipmi.json` |
| Node telemetry / inventory | `<COPS_MGMT>` → HTTPS → node `cops-agent` | locally on managed node | retired — no runtime SSH probe path | compatibility node source, historically stored as `ssh` schema |
| Slurm | `<COPS_MGMT>` → HTTP → head-node `cops-agent` | locally on Slurm head | SSH head collection, explicit opt-in only | `collection/slurm/<cluster>/slurm.json`, `state/slurm.json` |

## Node collection

`cops_collect_nodes()` uses `bin/cops-collect-http`. For each inventory node it builds a priority list of resolvable aliases (agent-registry names, `ssh_host`, legacy name, hostname, plus the agent's heartbeat-reported IP routes) and tries the node agent over HTTPS first.

Enrolled agents serve TLS only. For nodes whose registry asset completed enrollment the collector attempts **HTTPS only** — plain HTTP is never tried (an enrolled agent resets it anyway, and a dead node would burn a full timeout twice per alias). Unknown or `enrollment_pending` nodes get HTTPS first, then a plain-HTTP fallback for legacy exporters. HTTPS attempts verify against the enrollment CA and present the `cops-mgmt` client certificate so agents running `tls: require` are covered.

The historical variable name `ssh_target` is retained in parts of the compatibility payload and TSV format, but under the HTTP path it is simply an alias/target name for HTTP(S). It does **not** mean an SSH session is opened.

A typical request is:

```text
GET https://<node>:3835/?host=<canonical-name>&ssh_target=<alias>
```

Each attempt is bounded by `COPS_EXPORTER_CONNECT_TIMEOUT` (default 15s connect) and `COPS_EXPORTER_TIMEOUT` (default 240s total) so unreachable nodes fail fast instead of stalling a worker slot.

The exporter returns the compatibility raw node record. The existing R parsers then normalize it without requiring a remote shell.

### Structured exporter endpoints

The same exporter also exposes structured endpoints for:

- system
- CPU
- memory
- storage
- network
- GPU
- services
- processes/users
- inventory
- utilization
- policy violations
- SEL
- Slurm on scheduler hosts

These endpoints return normalized JSON envelopes rather than raw command text.

### Local execution on the node

The exporter may locally read `/proc`, `/sys`, and DMI files and execute bounded commands such as `hostname`, `nproc`, `df`, `systemctl`, sanitized `ps`, `ip`, `ethtool`, `lscpu`, `dmidecode`, `lspci`, `lsblk`, and `nvidia-smi` where supported.

That is the architectural distinction:

```text
old: COPS -> SSH -> node -> command
new: COPS -> HTTP API -> exporter -> local command
```

## HTTP collection failure behavior

If no configured alias answers the exporter request, `bin/cops-collect-http` writes an honest `.missing` record. The normal runtime does not silently SSH into that node and does not automatically install or restart the exporter.

The in-band SSH probe collector (`cops_collect_ssh`) has been removed from the codebase — the `--ssh` source flag is kept as a compatibility alias that routes to the HTTP node collector. `COPS_USE_HTTP_COLLECTOR=0` remains an explicit operator opt-in that selects the standalone legacy workers (`bin/cops-collect-one-node`) for transition periods; nothing invokes them by default. `COPS_LEGACY_SSH_FALLBACK` is retired — missed nodes are reported as failed evidence, never retried over SSH.

Missing workers are published as current failure evidence and cause a `partial` generation when appropriate. A prior successful node result is not allowed to remain looking current.

## Compatibility source naming

The collection schema predates the HTTP exporter. Existing normalized records still use names such as:

- `ssh`
- `ssh_status`
- `collection/ssh/`
- `state/ssh.json`

On the default HTTP path those names identify the historical **OS telemetry source shape**, not the transport. Documentation and UI code should not infer “SSH was used” from the source name alone.

## Hardware collector (in-band)

`<COPS_MGMT>` never reaches a BMC network. The `ipmi` source refreshes by
requesting the Target Agent hardware capability API on each node:

```text
GET  /api/v1/hardware
GET  /api/v1/hardware/<capability>   # health, inventory, sensors,
                                     # thermal, power, firmware, fru,
                                     # management
GET  /api/v1/sel
POST /api/v1/sel/clear
POST /api/v1/hardware/power          # on | off | cycle | reset (allowlisted)
```

On the node, `HardwareCollector` resolves two providers:

- `OsNativeProvider` — `/proc`, `/sys`, DMI, `lscpu`, `lsblk`, `lspci`,
  `dmidecode`, `hwmon`, `nvidia-smi`, `ethtool`, machine-id — preferred
  wherever Linux exposes the fact.
- `IpmiInbandProvider` — local `ipmitool -I open` against `/dev/ipmi*` —
  SEL, FRU, SDR/sensors, chassis power.

Capabilities the host cannot serve return an explicit availability state
(`tool_missing`, `device_missing`, `permission_denied`, `timeout`,
`command_failed`, `not_supported`, `agent_offline`,
`hardware_unavailable`, `oob_not_configured`) — never a fabricated
network-BMC error and never a silent retry through another transport.

### Power actions

Chassis power mutation POSTs `/api/v1/hardware/power` on the node agent,
which executes `ipmitool -I open chassis power <action>` locally.

Consequence: **power-on from a fully powered-off host is unavailable** —
the agent is offline too, and no out-of-band provider is configured. The
UI disables the action and explains why.

Power mutation remains protected by authorization, LIVE evidence, Slurm
drain/job safety checks, agent liveness, confirmation binding, and audit.

## GPU telemetry

GPU nodes use the same HTTP exporter as CPU nodes.

`GET /api/v1/gpu` executes a local bounded `nvidia-smi --query-gpu=...` query when available and returns structured metrics including model, UUID, PCI bus, driver, temperature, utilization, memory, power, fan, and P-state.

The full compatibility snapshot may additionally capture current clocks. A node without `nvidia-smi` returns an empty GPU list; Slurm GRES determines whether GPUs are expected.

## Service monitoring

Normal watched-service monitoring uses:

```text
GET /api/v1/services?names=<unit1>,<unit2>,...
```

The node agent runs read-only `systemctl` inspection locally. One rule does not create one SSH session — there is no legacy pdsh/systemctl collector mode anymore.

## Slurm collector

For each configured cluster, `<COPS_MGMT>` fetches scheduler data over HTTP from the head-node exporter:

```text
GET http://<exporter-host>:<port>/slurm
```

The exporter locally executes:

```bash
sinfo -N -l -r
scontrol show nodes
squeue -h -a -t RUNNING,COMPLETING ...
scontrol show hostnames <nodelist>
sacct -X -S now-1day --state=RUNNING,PENDING -n -P
scontrol show partition
```

The returned framed batch is parsed and indexed on `<COPS_MGMT>`. No normal runtime SSH to the Slurm head is required.

### Slurm actions

Drain and resume are token-gated exporter POSTs. The local head-node commands are:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<validated-reason>
scontrol update NodeName=<node> State=UNDRAIN
```

After an action COPS re-reads the exporter state and performs a fast Slurm refresh so the global snapshot reflects the confirmed result.

## SEL

One SEL path exists — the node agent:

- `GET /api/v1/sel` for bounded recent-window reads;
- `POST /api/v1/sel/clear` (token-gated, verified by re-read) for clears.

`bin/cops-sel-live` fans the operation out over the node agents and
publishes verified results. An unreachable agent is a failed target —
there is no out-of-band second transport.

## Parallelism

Parallelism depends on the provider:

- node HTTP collection uses the bounded worker pool in `bin/cops-collect-http`;
- hardware requests ride the same agent fan-out (the agent does the local work);
- Slurm collection is per cluster and can run multiple cluster fetches concurrently;
- there is no legacy SSH/pdsh fallback mode; unreachable agents are recorded offline.

The objective is bounded fan-out without one slow device serializing the entire fleet.

## Writer coordination and source states

Full collection, recurring refresh, single-node refresh, and live SEL publication coordinate through per-scope lock dirs under `collection/`: `.collect.lock` (node/BMC, FETCH DATA, single-node refresh, live SEL), `.collect.lock.slurm` (Slurm/jobs cycle), and `.collect.lock.merge` (merge/publish). Each carries a PID-owned `lease.json` with `run_id`, `pid`, `pid_start_time`, process identity, `source`, `phase`, `origin`, and `heartbeat_at`; validity requires a live PID, a `/proc` start-time match, collector identity, and a heartbeat younger than `COPS_COLLECTION_LEASE_TTL` (default 600 s).

The `origin` field separates `"interactive"` work (operator-waited: FETCH DATA, drawer refresh, live SEL) from `"scheduled"` daemon cycles — `bin/cops-refresh` exports `COPS_COLLECTION_ORIGIN=scheduled`, and anything else normalizes to `"interactive"`. The app-bar badge shows SYNC only for interactive work; scheduled cycles surface as per-source RUNNING chips. `bin/cops-lease-check` validates a lease without an R startup and `bin/cops-collect collection-status` prints the aggregate view.

Normalized source state includes:

- `collected`
- `partial`
- `missing`
- `failed`
- `not_configured`

Progress state may use `done` for a successful completed pass. `partial` is not equivalent to success.

## Merge

`cops_merge_collection()` combines current evidence into:

- `collection/nodes/<hostname>.json`
- `collection/merged/all.json`
- `collection/merged/generation.json` — the semantic snapshot version, written last so readers version on `generation_id` instead of fragile mtime/size pairs

Each source retains its own status, timestamp, and staleness semantics. Merge is the boundary where evidence is combined; collectors must not silently overwrite another source's observation.

## What is not implemented yet

The current Development branch does not yet contain a production SNMP provider for switches, PDUs, UPSs, or environmental devices. Those devices should be added through a dedicated `SnmpProvider` rather than through the node exporter.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Data Flow](data-flow.md)
- [API-First Migration](api-migration.md)
- [Hardware / in-band IPMI](ipmi.md)
- [Slurm](slurm.md)
- [GPU Monitoring](gpu.md)
