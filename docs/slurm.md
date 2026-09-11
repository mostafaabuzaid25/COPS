# Slurm Integration

> [← Back to README](../README.md)

## Overview

COPS integrates with Slurm through the native HTTP exporter running on each configured cluster head/login host. Normal scheduler collection and drain/resume actions do **not** require runtime SSH to the Slurm head.

The management host requests scheduler data over HTTP; the exporter executes Slurm CLI commands locally on the head and returns normalized/framed results.

See [Data Acquisition and Command Execution](data-acquisition.md) for the full command/transport reference.

## Collection path

```text
<COPS_MGMT>
    |
    | HTTP GET /slurm
    v
Slurm head :3835
    |
    v
cops-exporter
    |
    +--> local sinfo
    +--> local scontrol
    +--> local squeue
    +--> local sacct
```

No normal runtime SSH is used for this path.

## Commands collected

The exporter executes locally:

| Command | Purpose |
|---|---|
| `sinfo -N -l -r` | Node list and state summary |
| `scontrol show nodes` | Detailed per-node resources/state/GRES |
| `squeue -h -a -t RUNNING,COMPLETING -o ...` | Running/completing jobs |
| `scontrol show hostnames <nodelist>` | Expand multi-node job placement |
| `sacct -X -S now-1day --state=RUNNING,PENDING -n -P` | Recent accounting/job history evidence |
| `scontrol show partition` | Partition configuration |

The legacy framed `GET /slurm` response is kept because the R parser is stable and the current Slurm installation requires text parsing. Structured `/api/v1/slurm/...` endpoints are also available for live/detail/action workflows.

## Structured Slurm endpoints

The exporter exposes endpoints including:

- `GET /api/v1/slurm/health`
- `GET /api/v1/slurm/nodes`
- `GET /api/v1/slurm/partitions`
- `GET /api/v1/slurm/jobs`
- `GET /api/v1/slurm/users`
- `GET /api/v1/slurm/utilization`
- `GET /api/v1/slurm/accounting`
- `GET /api/v1/slurm/cluster_name`
- `GET /api/v1/slurm/jobs/<jobid>`
- `GET /api/v1/slurm/jobs/<jobid>/script`
- token-gated `POST /api/v1/slurm/nodes/<node>/drain`
- token-gated `POST /api/v1/slurm/nodes/<node>/resume`

## Node state parsing

`scontrol show nodes` output is normalized into node records containing state, reason, CPU/memory resources, GRES, allocated TRES, partitions, boot/slurmd timestamps, and related scheduler evidence.

State is split into a base state plus flags so values such as `IDLE+DRAIN` do not lose their drain context.

## Job listing

`squeue` output is expanded per node on the Slurm head using `scontrol show hostnames`, so opening the COPS node drawer does not need to run a scheduler command.

The compatibility format includes fields such as job ID, user, account, name, state, runtime, time limits, CPU count, partition, GRES, command, workdir, and node placement.

## Job detail

Live job detail uses exporter endpoints rather than SSH:

- `GET /api/v1/slurm/jobs/<jobid>` for parsed `scontrol show job` detail
- `GET /api/v1/slurm/jobs/<jobid>/script` for the original batch script where permitted

Sensitive job-detail visibility remains capability controlled.

## GRES / GPU allocation

Slurm GRES remains the scheduler authority for whether a node is expected to contain GPUs and for allocated GPU resources. Hardware telemetry from the node exporter is then reconciled with that scheduler expectation.

## Cluster configuration

Each cluster can define:

- internal and public names
- `head_node` / `login_node`
- optional `exporter_host` / `exporter_port`
- naming transforms between inventory and Slurm node names
- UI color/metadata
- legacy SSH fields used only by explicit fallback/bootstrap paths

When `exporter_host` is absent, COPS falls back to the configured head/login host and `COPS_EXPORTER_PORT` (default `3835`).

## Drain / resume

The browser does not run `scontrol`. COPS validates authorization and safety, then POSTs to the head-node exporter.

### Drain

```text
POST /api/v1/slurm/nodes/<node>/drain
```

The exporter executes locally:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<validated-reason>
```

### Resume

```text
POST /api/v1/slurm/nodes/<node>/resume
```

The exporter executes locally:

```bash
scontrol update NodeName=<node> State=UNDRAIN
```

`State=RESUME` is not the current implementation and must not be documented as the runtime command.

After the action, COPS re-reads the exporter node state and triggers a fast Slurm-only refresh so the global snapshot converges on the confirmed scheduler state.

## Node-name duality

Inventory/BMC naming and Slurm naming can differ. Use the configured naming helpers instead of manually appending/removing characters.

The historical documentation may mention pdsh targets in this context. Under the current default runtime, Slurm names are used for scheduler API/command identity, not because pdsh is required.

## Legacy SSH

Legacy Slurm-over-SSH code remains only for explicit transition/fallback use. The normal runtime path is exporter HTTP.

Do not add new scheduler features by introducing fresh SSH command execution from Shiny. Add them to the Slurm exporter/provider boundary instead.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [GPU Monitoring](gpu.md)
- [Configuration](configuration.md)
