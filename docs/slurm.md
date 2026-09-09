# Slurm Integration

> [← Back to README](../README.md)

## Overview

COPS integrates with Slurm through the native HTTP node exporter running on each
cluster's Slurm head node. The head node exposes the Slurm batch output via the
exporter; no SSH is used at runtime. Slurm 25.05.3 has no JSON serializer
plugin (`--json` fails), so **text parsing is mandatory**.

## Commands collected

All commands are executed locally on the cluster's head node by the
`cops-exporter` and returned as a framed batch over `GET /slurm`. The COPS
collection worker on the management host fetches that batch over HTTP and parses
it; no SSH is used.

| Command | Purpose | Parsed by |
|---|---|---|
| `sinfo -N -l -r` | Node list with long format | `cops_build_slurm_index()` |
| `scontrol show nodes` | Detailed per-node state, resources, GRES | `cops_build_slurm_index()` |
| `squeue -h -a -t RUNNING,COMPLETING` | Running/completing jobs, expanded per-node | `cops_build_slurm_index()` |
| `sacct -X -S now-1day` | Recent job history (last 24 hours) | Stored raw |
| `scontrol show partition` | Partition configuration | Stored raw |

## Node state parsing

`scontrol show nodes` output is split into per-node blocks (separated by blank
lines). Each block is parsed for:

| Field | scontrol key | Example |
|---|---|---|
| Node name | `NodeName` | `cpu-node-01` |
| State | `State` | `IDLE+DRAIN` |
| Reason | `Reason` | `maintenance [admin@2025-01-15T12:00:00]` |
| CPU allocated | `CPUAlloc` | `0` |
| CPU total | `CPUTot` | `128` |
| CPU load | `CPULoad` | `0.05` |
| Memory allocated | `AllocMem` | `0` |
| Memory total | `RealMemory` | `257000` |
| Memory free | `FreeMem` | `256000` |
| GRES | `Gres` | `gpu:4` |
| Allocated TRES | `AllocTRES` | `gres/gpu=2` |
| Partitions | `Partitions` | `gpu,debug` |
| Slurm version | `Version` | `25.05.3` |
| Boot time | `BootTime` | `2025-01-10T08:00:00` |
| slurmd start | `SlurmdStartTime` | `2025-01-10T08:01:00` |

### State and flags

The full `State` string (e.g. `IDLE+DRAIN`) is split into:

- **Base state** — `IDLE`, `MIXED`, `ALLOCATED`, `DRAIN`, `DRAINED`,
  `DRAINING`, `DOWN`, `FAIL`, `FAILING`, `RESERVED`, `COMPLETING`, `UNKNOWN`
- **Flags** — everything after the first `+`, `-`, or `~` separator

`DYNAMIC_NORM` (node-registration metadata) is filtered out of flags so
`IDLE+DYNAMIC_NORM` displays as `IDLE`.

### Gotchas encoded in the parser

| Trap | Fix |
|---|---|
| `sinfo -N %R` returns the **partition**, not the reason | Use `%E` for the reason |
| `mixed-` means `MIXED+PLANNED`, not draining | Take state from `scontrol`; keep base state separate from flags |
| `DOWN+DRAIN` exists | DOWN wins for display; DRAIN stays visible in flags |
| `scontrol` blocks split on blank line | Split on `\n\s*\n`, not look-ahead (which consumed the leading "N") |

## Job listing

`squeue` output is expanded per-node on the head node (using
`scontrol show hostnames`) so the drawer can index jobs without running any
scheduler command when a node is clicked.

Format: `%i|%u|%a|%j|%T|%M|%l|%L|%C|%P|%b|%o|%Z|%N` (job ID, user, account,
name, state, runtime, time limit, time left, CPUs, partition, GRES, command,
working directory, nodelist).

> Job names contain `,` and may contain `|`. The job name (`%j`) is kept
> **last** in the squeue format and split with a bounded maxsplit so
> embedded delimiters cannot corrupt parsing.

Each job placement is indexed by node name in `cops_build_slurm_index()` and
attached to the node's merged record as `node$jobs`.

## Job detail

Clicking a job opens a modal that shows the live scheduler record. Two
exporter endpoints are used:

- `GET /api/v1/slurm/jobs/<jobid>` — parsed `scontrol show job <jobid>` with
  sbatch parameters such as `NumNodes`, `NumCPUs`, `NumTasks`, `ReqTRES`,
  `AllocTRES`, `Features`, `QOS`, `TimeLimit`, `SubmitTime`, `MailUser`, etc.
- `GET /api/v1/slurm/jobs/<jobid>/script` — the original sbatch script content.

Both are gated by the `jobs:details` capability. Users without that capability
see a redaction notice instead of the command, working directory, parameters, and
script.

## GRES / GPU allocation

GRES (Generic Resource) strings are parsed for GPU counts:

| scontrol field | Example | Parsed value |
|---|---|---|
| `Gres` | `gpu:4` | `gpu_total = 4` |
| `AllocTRES` | `gres/gpu=2` | `gpu_allocated = 2` |

Slurm `Gres` is the **authority** on whether GPUs are expected. `nvidia-smi`
is installed on CPU nodes and fails there normally — treating that as a fault
would raise ~150 false alarms. Only nodes with `gpu:N` in `Gres` are expected
to have GPUs.

## Cluster configuration

Clusters are configured in `clusters.json` (see [Configuration](configuration.md)).
Each cluster entry specifies:

- `name` — internal identifier (snapshot key)
- `public_name` — display name
- `head_node` / `login_node` — the exporter host for Slurm commands
- `exporter_host` / `exporter_port` — optional override for the HTTP exporter
  (default: `head_node` and `COPS_EXPORTER_PORT` / `3835`)
- `ssh_username` — SSH user for legacy fallback paths only (default: `root`)
- `naming` — node-name transform (`before`/`after`) mapping COPS inventory keys
  to Slurm node names, e.g. `comp285` → `compt285`
- `color` — UI badge color

When no clusters are configured, Slurm state is `not_configured` and the
combined Clusters workspace shows "No cluster registered."

## Drain / Resume actions

| Action | Command | Role required |
|---|---|---|
| Drain | `scontrol update nodename=<slurm_name> state=drain reason=<validated_reason>` | operator |
| Resume | `scontrol update nodename=<slurm_name> state=resume` | operator |

### Validation

- Node names are validated by `cops_validate_node()` (allowlist + trusted inventory)
- Drain reasons are validated by `cops_validate_drain_reason()` — shell
  metacharacters (`;$\|&<>!\"'{}()[]`) and control characters are rejected
- Commands use `scontrol` with `shQuote()` for the reason, not shell string
  interpolation
- The **Slurm name** is used for scontrol actions; the **legacy name** is
  used for IPMI power control

### Audit logging

All drain/resume actions are logged to `<COPS_AUDIT_LOG>` with
timestamp, actor, action, target, reason, and result.

## Node name duality

Node names exist in two forms and mixing them silently breaks features:

| Form | Example | Used by |
|---|---|---|
| Slurm | `compt285` | Snapshot keys, `scontrol`, `sinfo`, pdsh targets |
| Legacy | `comp285` | Rack CSV, `bmc_map.txt` |

The transformation is configured by `clusters.json` `naming.before` and
`naming.after`. For Pioneer, `before` is `t` (e.g. `comp285` → `compt285`).
Always convert with
`cops_slurm_name()` / `cops_legacy_name()` and resolve snapshot lookups with
`cops_resolve_node()`. Never hand-roll the regex — appending `t`
unconditionally yields `gpu-node-01` → `gpu-node-01t`, which matches nothing.

## Related documentation

- [Collectors](collectors.md) — The three independent collectors
- [GPU](gpu.md) — GPU monitoring and GRES-based detection
- [Node Viewer](node-viewer.md) — Cluster / Groups evidence and maintenance actions
- [Configuration](configuration.md) — clusters.json structure
