# Collectors

> [← Back to README](../README.md)

COPS has **three independent collectors**, each with its own SSH path,
parallelism, storage, and state tracking. They are designed so that a failure
in one never stops the others. Source timestamps and state remain independent;
an incomplete current node generation replaces missing workers' prior success
with explicit failure evidence so stale data cannot look freshly healthy.

## Overview

| Collector | Path | Tool | Stores to | State file |
|---|---|---|---|---|
| **IPMI** | <COPS_MGMT> → local `ipmitool` → BMC | `ipmitool -I lanplus` | `collection/ipmi/<host>.json` | `collection/state/ipmi.json` |
| **SSH** | <COPS_MGMT> → `ssh` → compute node | `ssh` + static probe | `collection/ssh/<host>.json` | `collection/state/ssh.json` |
| **Slurm** | <COPS_MGMT> → SSH → head node | `sinfo` / `scontrol` / `squeue` | `collection/slurm/<cluster>/slurm.json` | `collection/state/slurm.json` |

By default, the IPMI and SSH passes are run together through the **combined node
collector** (`cops_collect_nodes()` invoking `bin/cops-collect-parallel`). Each
worker runs `bin/cops-collect-one-node`, a Python script that performs IPMI
power discovery, detailed BMC telemetry, and the SSH probe in one session per
target. The R merge pipeline splits the raw results into per-source files.

Each invocation stages its transient files under
`collection/raw/<run-id>/<host>.json`. The run identifier is validated and
passed through the parallel driver to every worker. Only that directory is
observed and processed, and it is removed when the parent exits, preventing a
late or abandoned worker from another run from being accepted as current.

The legacy split paths (`cops_collect_ipmi()` and `cops_collect_ssh()` using
`xargs -P` and `pdsh`) are still present and are used when
`COPS_NODE_COLLECTOR` is not `1` or when only one of the two sources is
requested.

## IPMI collector

### Path

```
<COPS_MGMT> --local ipmitool -I lanplus--> <BMC IP>
```

In the combined path, the per-node worker (`bin/cops-collect-one-node`) runs
`ipmitool` locally for each BMC. In the legacy split path, `cops_collect_ipmi()`
fans out `ipmitool` commands on <COPS_MGMT> using `xargs -P`. <COPS_MGMT>
has direct access to BMC subnets.

The rack inventory remains the primary source for a node's BMC address. When
that field is blank, malformed, or a placeholder such as `0.0.0.0`, collection
resolves the address from the canonical BMC map instead. The fallback is
in-memory only: collection never rewrites a protected live inventory value to
hide the configuration problem. A node is excluded from BMC collection only
when neither source provides a valid IPv4 address.

Every generation records the current IPMI result. A timeout or unreachable
BMC therefore remains a current failure and is never presented as a fresh
power reading. If the preceding successful generation contained an explicit
`on` or `off`, it is retained only in the separately labelled
`last_known_power_state` and `last_known_power_at` fields for operator context.
Last-known state is not used by power interlocks or to claim current health.

### What it collects

1. **Power discovery** — `chassis power status` for every BMC in the inventory
2. **Detailed telemetry** (for `power=on` and `power=off` nodes only):
   - `sdr list` — sensor data records (temperatures, fans, power, CPU/MEM usage)
   - `sdr type temperature` — temperature records only (used for temperature parsing; replaced the full `sensor list` walk, ~2 s vs ~16 s on iDRAC7/8)
   - `fru print 0` — field replaceable unit (server product name only — ID 0)
   - `sel elist last 50` — bounded system event log (recent 50 entries)
   - `mc info` — management controller info (manufacturer, firmware)

### Parallelism

`xargs -P <max_workers>` locally on <COPS_MGMT>. Default: 24 parallel `ipmitool`
targets. Configured via `ipmi.max_workers` in `clusters.json`.

### Performance

| Metric | Value |
|---|---|
| 346 BMCs, 64 workers | ~99 s |
| 346 BMCs, 10 workers | ~310 s |

BMC RMCP+ handshakes are slow and session-limited, so the worker count has
diminishing returns above ~24.

### State file

`collection/state/ipmi.json`:

```json
{
  "source": "ipmi",
  "state": "done",
  "current": 346,
  "total": 346,
  "nodes": 281,
  "message": "281 on, 39 off, 26 bmc_unreachable",
  "updated_at": "2025-01-15T12:00:00Z"
}
```

## SSH collector

### Path

```
<COPS_MGMT> --bin/cops-collect-parallel--> <compute node>
```

<COPS_MGMT> connects directly to each compute node via `ssh`. The combined
worker (`bin/cops-collect-one-node`) first checks IPMI power state and runs the
SSH probe when power is `on`, `unknown`, or `bmc_unreachable`. Only an explicit
`off` result suppresses SSH.

### What it collects

A single SSH session per node runs a static, base64-encoded probe
(`COPS_SSH_PROBE`) that collects:

- Hostname verification
- OS release information
- CPU cores, memory, load average
- Filesystem usage
- GPU telemetry (`nvidia-smi --query-gpu` CSV)
- DMI hardware details (manufacturer, model, serial, BIOS, board)
- Failed systemd services
- Network interface addresses, states, and routes
- `ip -j` output for addresses, links, routes, neighbors, extended link detail
- Bridges, VLANs, bond/team configuration, and LLDP neighbors (optional)
- `ethtool` speed, duplex, driver, and statistics per interface
- `/etc/resolv.conf` and `hostname -f`

### Key invariant: one session per node

`cops_validate_powered_on_ssh()` proves reachability **and** returns telemetry
in a single SSH session. Reintroducing a separate telemetry round trip would
double SSH cost and restore the old serial loop (~20–40 min at scale).

### Parallelism

When the combined node collector is active, GNU Parallel is used via
`bin/cops-collect-parallel`. It runs `bin/cops-collect-one-node` per target
with `--jobs <max_workers>`, configured via `ipmi.max_workers` and
`ssh.max_workers` in `clusters.json`.

The complete parallel process tree is bounded by a parent timeout and a short
kill-after window. The timeout derives from fleet size and concurrency unless
`COPS_NODE_COLLECTION_TIMEOUT` supplies a bounded override. If the wrapper
fails, times out, or omits one or more workers, the collector marks both IPMI
and SSH source states `partial`, reports the completed count, and writes
current failure records for each missing target.

In the legacy split path, `cops_collect_ssh()` uses `pdsh` fan-out, defaulting
to `ssh.max_workers`.

### Performance

| Metric | Value |
|---|---|
| 307 eligible nodes, 64 workers | ~36 s |
| Reachable with full telemetry | 239 nodes |

### Error classification

| Classification | Trigger |
|---|---|
| `authentication_failed` | "Permission denied" / "no supported authentication" |
| `host_key_error` | "host key verification failed" / "identification has changed" |
| `timeout` | "connection timed out" / "operation timed out" |
| `unreachable` | "no route" / "connection refused" / exit 255 |

SSH login banners appear on stdout **and** stderr for every connection. Only
`#K|` sentinel lines from the probe are parsed; banner lines are skipped in
error classification.

### State file

`collection/state/ssh.json` — same structure as IPMI.

## Slurm collector

### Path

```
<COPS_MGMT> --R ssh--> <cluster head node> --sinfo/scontrol/squeue-->
```

<COPS_MGMT> connects via the R `ssh` package to each configured cluster's head
node. This path is independent of the local IPMI/SSH collectors.

### What it collects

- `sinfo -N -l -r` — node list with long format
- `scontrol show nodes` — detailed per-node state, CPU/memory, GRES, partitions
- `squeue` (expanded per-node) — running/completing jobs with per-node placement
- `sacct` — recent job history (last 24 hours)
- `scontrol show partition` — partition configuration

### Parallelism

Slurm collection is per-cluster (one SSH session per head node). Multiple
clusters are launched concurrently in isolated child processes, with one
bounded parent deadline per configured cluster. A slow or unreachable head
therefore cannot serialize the other scheduler snapshots. The Slurm text parser
(`cops_build_slurm_index()`) runs locally on <COPS_MGMT> and indexes all
nodes/jobs in a single pass over the `scontrol` output.

### Performance

| Metric | Value |
|---|---|
| Single cluster (205 nodes) | ~1–2 s per SSH round trip |
| Parse + index | <1 s |

Slurm runs on a fast cadence (~2 min) via `bin/cops-refresh`, independent of the
slower IPMI/SSH full sweep.

### State file

`collection/state/slurm.json` — same structure, with `state: "not_configured"`
when no clusters are configured.

## Streaming progress tracking

Workers emit start markers and atomic raw results while the parent observes the
fan-out at a 100 ms cadence. UI writes are batched, and the browser receives a
compact live model with five phases: Prepare, Fleet scan, Scheduler, Snapshot,
and Complete. The view presents completed/active/remaining/issues, throughput,
estimated time, active workers, and a bounded live event stream. Final writes
are forced so 100% progress always advances through Snapshot to Complete.

## Writer coordination and source states

Full collection, recurring refresh, single-node refresh, and live SEL updates
share the PID-owned `collection/.collect.lock` protocol. A live owner prevents
another publisher from starting; an abandoned lock is reclaimed only after
the owner is no longer present or the stale-lock policy applies.

Normalized source state is one of `collected`, `partial`, `missing`, `failed`,
or `not_configured`. Progress/state files may use `done` for a successful
completed pass. `partial` means the generation produced some current evidence
but did not complete every intended target; consumers must not present it as a
healthy full sweep.

## Merge

After any combination of collectors finishes, `cops_merge_collection()` reads
all per-source node files and produces:

- `collection/nodes/<hostname>.json` — one merged record per node
- `collection/merged/all.json` — combined snapshot

The merge is the only step that combines data from different sources. Each
source retains its own `state`, `status`, `collected_at`, and staleness
window in the merged record's `sources` field.

## Related documentation

- [IPMI](ipmi.md) — BMC collection details and credential handling
- [Slurm](slurm.md) — Scheduler integration and text parsing
- [Data Flow](data-flow.md) — End-to-end collection sequence
- [Architecture](architecture.md) — Single-host topology

## Infographic

![Data Collection Flow](infographics/data-flow.svg)

## Collector fan-out sequence

```mermaid
sequenceDiagram
    participant K as <COPS_MGMT>
    participant W as Generation-scoped Workers
    participant T as Targets (BMC/Nodes)

    K->>K: Read bmc_creds.json (root-only)
    K->>W: bounded parallel fan-out with run ID
    par 24 parallel workers
        W->>T: ipmitool chassis power status
        W->>T: ipmitool sdr list
        W->>T: ipmitool sel elist last 50
        W->>T: ipmitool fru
    end
    T-->>W: Results
    W-->>K: raw/run-id JSON per node
    alt worker missing or parent timeout
        K->>K: write explicit failure record; state = partial
    end
    K->>K: cops_merge_collection()
    Note over K: Per-source state files updated<br/>Progress throttled at 350ms
```
