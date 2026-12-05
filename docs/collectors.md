# Collectors

> [← Back to README](../README.md)

COPS has three logical collection domains with independent state and provenance:

1. **Hardware ("ipmi")** — BMC sensors/FRU/chassis/SEL collected **out-of-band** by the management-side FreeIPMI collector over remote IPMI 2.0 LAN to each asset's bound BMC, plus OS-native facts (`/proc`, `/sys`, DMI, hwmon) served by the Target Agent.
2. **Node OS telemetry** — the same Target Agent HTTP API on each managed node.
3. **Slurm** — Target Agent HTTP API on each configured Slurm head/login host.

The only BMC telemetry/control transport is management-side out-of-band FreeIPMI: the agent carries **no IPMI telemetry path** — hardware data is *produced* on the management host by `bin/cops-oob-collect` talking remote LAN to the BMC. One-shot local account bootstrap is separate and does not supply BMC readings.

Legacy SSH/pdsh collectors are fully removed. The Target Agent API is the only managed-node collection transport; `cops-collect --ipmi/--ssh` are refused, and `bin/cops-collect-one-node`/`bin/cops-collect-parallel` are deleted.

See [Data Acquisition and Command Execution](data-acquisition.md) for the exact commands and execution locations.

## Overview

| Collector | Default path | Execution location | Legacy path | State / output |
|---|---|---|---|---|
| Hardware (out-of-band) | `bin/cops-oob-collect` → `CopsFreeIpmiAdapter` → remote IPMI 2.0 LAN | COPS management services → bound BMC endpoints | FreeIPMI (`bmc-info`, `ipmi-sensors`, `ipmi-fru`, `ipmi-sel`, `ipmi-chassis`, `ipmi-dcmi`, `ipmipower`) | `collection/ipmi/<host>.json` w/ `freeipmi_oob` provenance, `state/ipmi.json` |
| Node telemetry / inventory | `<COPS_MGMT>` → HTTPS → node `cops-agent` | locally on managed node | retired — no runtime SSH probe path | compatibility node source, historically stored as `ssh` schema |
| Slurm | `<COPS_MGMT>` → agent API → head-node `cops-agent` (HTTPS when enrolled) | locally on Slurm head | SSH head collection deleted | `collection/slurm/<cluster>/slurm.json`, `state/slurm.json` |
| IB fabric discovery | `bin/cops-ib-collect` → `ibnetdiscover` (infiniband-diags) → IB MAD | host with IB access + reachable Subnet Manager | none — new lane | `collection/ib/fabric.json` + `ib-status.json`; merges per-NIC `ib.peer_switch`/`peer_port` |

## Deployment boundary

Management-side means the configured collection runtime, which may run inside
Core or a separately provisioned service. The current LXC deployment does not
prove that all telemetry/worker roles have migrated. See
[COPS OS & Deployment](deployment-architecture.md).

## Node collection

`cops_collect_nodes()` uses `bin/cops-collect-http`. For each inventory node it builds a target list from the identity registry — verified agent aliases plus the canonical hostname — and stamps a route state (`enrolled`/`pending`/`unknown`) per row.  `ssh_host` is console routing only and never feeds agent targets; no transformed or guessed names.

The transport is **verified HTTPS only**: the Agent CA validates the server certificate and the `cops-mgmt` client certificate authenticates management.  Missing trust material fails closed before any request — `agent_ca_unavailable` (no CA bundle) or `management_identity_unavailable` (no client cert/key).  `pending` assets fail with `enrollment_pending` and unresolved names with `identity_unresolved`, both without network I/O.  Wire failures classify as `tls_verification_failed`, `certificate_name_mismatch`, `connection_timeout`, or `agent_unreachable` — never a transport downgrade.

A typical request is:

```text
GET https://<node>:3835/?host=<canonical-name>
```

Agent requests carry identity concepts only — no `ssh_target` parameter; the payload's answered-route field is filled by the agent's own hostname.

Each attempt is bounded by `COPS_AGENT_CONNECT_TIMEOUT` (default 15s connect) and `COPS_AGENT_TIMEOUT` (default 240s total) so unreachable nodes fail fast instead of stalling a worker slot.  (`COPS_EXPORTER_*` spellings remain as deprecated fallbacks for one release.)

The agent returns the compatibility raw node record. The existing R parsers then normalize it without requiring a remote shell.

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
- Slurm on scheduler hosts

(`GET /api/v1/sel` still exists but answers an honest `unsupported` envelope — SEL is OOB-only; `POST /api/v1/sel/clear` is retired and 404s.)

These endpoints return normalized JSON envelopes rather than raw command text.

### Local execution on the node

The exporter may locally read `/proc`, `/sys`, and DMI files and execute bounded commands such as `hostname`, `nproc`, `df`, `systemctl`, sanitized `ps`, `ip`, `ethtool`, `lscpu`, `dmidecode`, `lspci`, `lsblk`, and `nvidia-smi` where supported.

That is the architectural distinction:

![Transport: SSH retired, HTTP API](infographics/collectors-transport.svg)

## HTTP collection failure behavior

If no verified route answers, `bin/cops-collect-http` writes an honest `.missing` record carrying `source=agent` and a machine-readable `error_code`. The normal runtime does not silently SSH into that node and does not automatically install or restart the agent.

The SSH/pdsh collector is deleted entirely: `cops-collect --ssh`/`--ipmi`/`--ipmi-only`/`--ssh-only` exit with a `retired:` error, `bin/cops-collect-one-node`/`bin/cops-collect-parallel` are removed, and the `COPS_USE_HTTP_COLLECTOR`/`COPS_LEGACY_SSH_FALLBACK`/`COPS_SSH_PROBE` switches no longer exist.

Missing workers are published as current failure evidence and cause a `partial` generation when appropriate. A prior successful node result is not allowed to remain looking current.

## Compatibility source naming (payload-domain debt)

The collection schema predates the agent architecture. Existing normalized records and state files still use names such as:

- `ssh`, `ssh_status`, `collection/ssh/`, `state/ssh.json` — the **agent OS domain** (`agent.os`)
- `ipmi`, `collection/ipmi/`, `state/ipmi.json` — **management-side OOB BMC evidence**; distinct from agent OS-native hardware

These are payload-domain names, not transports. New code and UI provenance
use the semantic `agent.*` concepts; on-disk file names remain as
compatibility debt (a filesystem rename would be a risky schema migration
with no functional benefit). Documentation and UI code must not infer "SSH"
or "IPMI" was the collection transport from a domain name.

## Hardware collector (out-of-band)

`<COPS_MGMT>` reaches each BMC directly over the management/OOB network.
The `ipmi` source refreshes through `bin/cops-oob-collect` —
`cops_oob_collect_fleet()` resolves canonical BMC bindings, checks the
per-node credential records agents provisioned in-band (legacy profile
bindings still resolve during migration), and execs FreeIPMI read-only ops
(`bmc-info`, `ipmi-sensors`, `ipmi-fru`, `ipmi-sel`, `ipmi-chassis`,
`ipmi-dcmi`, `ipmipower --stat`) over remote IPMI 2.0 LAN:

![Out-of-band read acquisition](infographics/collectors-oob-read-path.svg)

[Open full-size flowchart](infographics/collectors-oob-read-path.svg)

The agent's SEL read/clear and hardware power endpoints are retired —
they return honest `unsupported`/404.  On the node, `HardwareCollector`
resolves OS-native providers only (`OsNativeProvider` — `/proc`, `/sys`,
DMI, `lscpu`, `lsblk`, `lspci`, `dmidecode`, `hwmon`, `nvidia-smi`,
`ethtool`, machine-id); there is no IPMI telemetry path in the agent.

BMC-facing capabilities are served by the management-side FreeIPMI
collector (`bin/cops-oob-collect` → `cops_oob_collect_fleet`), which
issues `bmc-info`, `ipmi-sensors`, `ipmi-fru`, `ipmi-sel`,
`ipmi-chassis`, `ipmi-dcmi`, `ipmipower` over remote IPMI 2.0 LAN to
each asset's bound BMC — normalized failures from
`COPS_OOB_FAILURE_CATEGORIES` (`bmc_not_mapped`, `credential_missing`,
`unreachable`, `connection_timeout`, `authentication_failed`,
`insufficient_privilege`, `bmc_busy`, `unsupported_capability`,
`partial_response`, `rate_limited`, `collection_cancelled`, …).

### Power actions

Chassis power mutation is an explicit control-plane operation:
authorized operator intent → `cops_oob_exec` → `ipmipower` over remote
IPMI 2.0 LAN, behind permission + confirmation + journal + audit and
the existing drain/job safety interlocks.  The scheduled collector can
never invoke a control op — its op set is intersected with
`COPS_FREEIPMI_READ_OPS` before any exec, and a `user`-privileged
binding fails closed rather than silently escalating.

## GPU telemetry

GPU nodes use the same verified-HTTPS Target Agent as CPU nodes.

`GET /api/v1/gpu` executes a local bounded `nvidia-smi --query-gpu=...` query when available and returns structured metrics including model, UUID, PCI bus, driver, temperature, utilization, memory, power, fan, and P-state.

The full compatibility snapshot may additionally capture current clocks. A node without `nvidia-smi` returns an empty GPU list; Slurm GRES determines whether GPUs are expected.

## Service monitoring

Normal watched-service monitoring uses:

```text
GET /api/v1/services?names=<unit1>,<unit2>,...
```

The node agent runs read-only `systemctl` inspection locally. One rule does not create one SSH session — there is no legacy pdsh/systemctl collector mode anymore.

## Slurm collector

For each configured cluster, `<COPS_MGMT>` fetches scheduler data over verified HTTPS from the head-node agent:

```text
GET https://<exporter-host>:<port>/slurm   # verified HTTPS on enrolled agents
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

One SEL path exists — the management-side OOB control plane:

- `CopsSelService` (`R/services/sel_service.R`) is the single SEL boundary — `ipmi-sel` over remote IPMI 2.0 LAN to the verified bound BMC endpoint + bound credential + `oob.sel.*` permission;
- `bin/cops-sel-live` fans the refresh out by dispatching `bin/cops-oob-collect --sel` (and `cops_svc_sel_clear()` per node for clears).

The agent's `/api/v1/sel` answers an honest `unsupported` and `POST /api/v1/sel/clear` is gone — in-band IPMI is purged; there is no agent lane and no fallback. Scheduled read-only OOB sweeps may collect SEL evidence; explicit refresh and clear use the same OOB boundary. Clears are always operator-triggered. An unreachable BMC is reported honestly.

## Parallelism

Parallelism depends on the provider:

- node HTTP collection uses the bounded worker pool in `bin/cops-collect-http`;
- hardware collection fans out over bound BMC endpoints via `bin/cops-oob-collect` (management-side FreeIPMI, bounded per-asset sessions);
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

## SNMP infrastructure collector

Switches, PDUs, UPSs, and environmental devices are polled by a dedicated
management-side collector — `R/services/snmp_service.R` driven by
`bin/cops-snmp-poll` — with vendor profiles in `config/snmp_profiles/*.yml`
and credential references resolved server-side from
`site$snmp_creds_file`. Only infrastructure device classes are eligible;
server profiles are refused, all operations are reads, and failures
publish honest `unavailable`/`stale` snapshots. See
[data-acquisition.md](data-acquisition.md#switches-pdus-upss-and-snmp)
for the full contract.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Data Flow](data-flow.md)
- [API-First Migration](api-migration.md)
- [Hardware / out-of-band IPMI](ipmi.md)
- [Slurm](slurm.md)
- [GPU Monitoring](gpu.md)
