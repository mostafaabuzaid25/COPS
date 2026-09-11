# API-First Migration Map

> [← Back to README](../README.md)

This document records the current API-first runtime boundary and the remaining migration/cleanup work.

The authoritative command-by-command reference is [Data Acquisition and Command Execution](data-acquisition.md).

## Core principle

> **COPS removes remote SSH execution from normal monitoring by moving inspection to local exporters.**

API-first does not mean Linux/Slurm commands no longer exist. It means the management application requests normalized data over HTTP and the exporter executes bounded commands locally on the managed system.

## Response envelope

Structured APIs use:

```json
{"ok": true, "data": {}, "error": null}
```

or:

```json
{
  "ok": false,
  "data": null,
  "error": {
    "status": "timeout|not_found|unreachable|invalid_request|...",
    "message": "human text",
    "detail": null
  }
}
```

Unreachable/missing/stale evidence must remain explicit. No API layer may manufacture placeholder success.

## Components

| Component | Role |
|---|---|
| `bin/cops-api` | Loopback backend façade, allowlisted dispatch, audit, snapshot/actions |
| `bin/cops-exporter` | Per-node local inspection and token-gated local actions |
| `bin/cops-collect-http` | Fleet HTTP snapshot collection |
| `bin/cops-sel-discover` / `bin/cops-sel-fanout` | Live SEL over exporter HTTP |
| Shiny | UI/client of normalized backend objects and snapshot |

## Node exporter

The exporter normally listens on `COPS_EXPORTER_PORT` (default `3835`). GET access can be restricted by `COPS_EXPORTER_ALLOW`; POST actions additionally require `COPS_EXPORTER_TOKEN` or `COPS_EXPORTER_TOKEN_FILE`. Missing action token fails closed.

### Compatibility endpoints

These endpoints retain older payload shapes but use HTTP transport:

- `GET /?host=&ssh_target=&type=` — full raw node compatibility record
- `GET /slurm` — framed Slurm batch
- `GET /health`
- `GET /telemetry`

The `ssh_target` parameter name is historical. `bin/cops-collect-http` uses it as an HTTP target alias; it does not imply SSH.

### Structured endpoints

- `/api/v1/health`
- `/api/v1/snapshot`
- `/api/v1/system`
- `/api/v1/cpu`
- `/api/v1/memory`
- `/api/v1/storage`
- `/api/v1/network`
- `/api/v1/gpu`
- `/api/v1/services` and `/api/v1/services/<unit>`
- `/api/v1/processes`
- `/api/v1/users`
- `/api/v1/utilization`
- `/api/v1/inventory`
- `/api/v1/policy/violations`
- `/api/v1/sel`
- `/api/v1/slurm/...` on scheduler hosts

Token-gated action endpoints include Slurm drain/resume and SEL clear.

## Runtime transport migration

| Feature | Previous transport | Current default |
|---|---|---|
| Fleet node telemetry | SSH/pdsh probe | HTTP exporter compatibility snapshot |
| Live CPU/NIC telemetry | SSH/R `ssh` package | exporter HTTP `/telemetry` / structured APIs |
| GPU telemetry | remote SSH probe + `nvidia-smi` | HTTP exporter; local `nvidia-smi` |
| Systemd service watch | pdsh + `systemctl` | `GET /api/v1/services?names=...` |
| Single-node refresh | legacy SSH worker | HTTP exporter |
| Slurm collection | SSH to head + Slurm CLI | HTTP `GET /slurm`; local Slurm CLI on head |
| Slurm drain/resume | SSH to head + `scontrol` | token-gated exporter POST |
| Slurm cluster-name discovery | SSH + `scontrol show config` | exporter `/api/v1/slurm/cluster_name` |
| Live in-band SEL | SSH/pdsh | exporter GET/POST SEL endpoints |
| Exporter miss | silent SSH/install fallback | explicit failed/missing evidence; optional legacy fallback only |

## BMC is a separate provider boundary

BMC telemetry is not routed through the compute-node HTTP transport.

- Redfish HTTPS is used where supported for BMC telemetry.
- LANplus fallback runs locally on `<COPS_MGMT>`.
- Current BMC power mutation uses local LANplus/IPMI, not Redfish-first mutation.
- SOL is a BMC/IPMI console workflow.

This is intentional: the BMC has a different trust/network boundary from the node OS.

## Current Slurm action commands

Drain endpoint executes locally on the head:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<validated-reason>
```

Resume endpoint executes:

```bash
scontrol update NodeName=<node> State=UNDRAIN
```

Do not reintroduce `ssh <head> scontrol ...` into the Shiny/service path.

## Compatibility source naming

The normalized collection schema still contains historical `ssh` source/path/status names. Under the HTTP default, that is a schema compatibility layer and does not prove transport.

Future cleanup may rename this logical source to `node`, `os`, or `exporter`, but any migration must preserve compatibility for stored snapshots/tests until a versioned schema transition is implemented.

## Remaining intentional SSH

SSH remains allowed for clearly separate workflows:

- interactive operator SSH console;
- reverse tunnel from `<COPS_MGMT>` to `<COPS_FND>`;
- administrator-only exporter bootstrap/deployment;
- custom rules that explicitly execute remote scripts;
- explicit legacy collector fallback during transition.

These uses must not be conflated with normal telemetry collection.

## Legacy collector controls

Legacy node collection remains reachable only by explicit operator configuration, including:

- `COPS_USE_HTTP_COLLECTOR=0`
- `COPS_LEGACY_SSH_FALLBACK=1`

A default HTTP failure must be published as failure evidence rather than silently changing transports.

## SNMP / non-server infrastructure

There is currently no production SNMP provider in the Development branch for switches, PDUs, UPSs, or environmental devices.

The planned provider architecture is:

```text
NodeProvider  -> cops-exporter HTTP
SlurmProvider -> head-node exporter HTTP
BmcProvider   -> Redfish / LANplus
SnmpProvider  -> switch / PDU / UPS / environment
```

The SNMP provider should normalize data into the same evidence model without embedding SNMP polling inside Shiny render functions or node exporters.

## Remaining migration / cleanup stages

1. Introduce a versioned normalized `node/exporter` source name and eventually retire misleading SSH-era schema labels.
2. Remove legacy SSH collector code once exporter coverage and rollback requirements allow it.
3. Continue promoting structured `/api/v1` endpoints over compatibility text payloads where the migration has clear value.
4. Add exporter reachability/version/compatibility visibility without automatic runtime installation.
5. Evaluate Redfish action support separately from Redfish telemetry; do not change power action transport without vendor/live tests.
6. Implement the dedicated SNMP provider for switches, PDUs, UPSs, and related infrastructure.
7. Keep the browser out of direct infrastructure command execution.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [Slurm](slurm.md)
- [BMC / Redfish / IPMI](ipmi.md)
