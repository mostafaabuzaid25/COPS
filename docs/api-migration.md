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
| `bin/cops-agent` | Per-node Target Agent: telemetry, identity, lifecycle actions |
| `bin/cops-updater` | Root HTTPS+mTLS broker (:3837) — fixed privileged ops + pip updates |
| `bin/cops-exporter` | Compatibility wrapper → `cops-agent` (transitional) |
| `bin/cops-collect-http` | Fleet agent snapshot collection (verified HTTPS only) |
| `bin/cops-sel-discover` / `bin/cops-sel-fanout` | DELETED — in-band SEL lane purged; SEL is OOB-only |
| `R/identity/` | Agent/Asset Registry + Identity Resolver (SQLite) |
| `R/agent_store.R` | Enrollment tokens, CA, heartbeats, update jobs |
| Shiny | UI/client of normalized backend objects and snapshot |

> The exporter has evolved into the **COPS Target Agent**.  The telemetry
> contract below is unchanged — see [Target Agent](target-agent.md) for
> profiles, identity discovery, enrollment/mTLS, heartbeats, API-driven
> updates, and fixed privileged operations.

## Node exporter / Target Agent

The agent normally listens on `COPS_AGENT_PORT` (default `3835`; `COPS_EXPORTER_PORT` is a deprecated fallback). GET access can be restricted by `COPS_EXPORTER_ALLOW`; POST actions additionally require `COPS_EXPORTER_TOKEN` or `COPS_EXPORTER_TOKEN_FILE`. Missing action token fails closed. Enrolled agents serve verified HTTPS; the management side presents its client identity and never falls back to plaintext.

### Compatibility endpoints

These endpoints retain older payload shapes; transport is verified HTTPS for enrolled agents:

- `GET /?host=` — full raw node compatibility record
- `GET /slurm` — framed Slurm batch
- `GET /health`
- `GET /telemetry`

Agent requests carry identity concepts only (`host`); the SSH-era `ssh_target` parameter is removed from both request generation and server parsing.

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
- `/api/v1/sel` — **retired**: kept only as an honest `unsupported` envelope; SEL is OOB-only
- `/api/v1/slurm/...` on scheduler hosts

Token-gated action endpoints are Slurm drain/resume (the former SEL-clear POST is retired and falls through to 404).

### Target Agent endpoints (new)

- `GET /api/v1/agent`, `/agent/health`, `/agent/version`, `/agent/profile`, `/agent/capabilities`, `/agent/identity`
- `GET /api/v1/slurm/identity`, `/api/v1/slurm/identity-map` (controller profile — authoritative `NodeName`/`NodeHostName`/`NodeAddr`)
- `GET /api/v1/agent/user-activity` (login profile, `user.activity.read`)
- `GET /api/v1/vms` (virt_host collector)
- `POST /api/{update-agent,update-updater,host-reboot,host-shutdown}` on :3837 — validated, expiry- and replay-protected, executed by `cops-updater` (the agent's `/api/self-update` delegates to it on loopback)
- `POST /api/v1/vm/<name>/{start|shutdown|stop|reset}` (virt_host collector)

Management-side endpoints (`bin/cops-api`):

- `GET /api/v1/agents`, `GET /api/v1/agents/<id>`, `GET /api/v1/agents/resolve/<name>`
- `POST /api/v1/agents/enroll` (one-time token → signed cert), `POST /api/v1/agents/enroll-token`
- `POST /api/v1/agents/heartbeat` (agent-facing, own credential model)
- `POST /api/v1/agents/<id>/update`, `POST /api/v1/agents/<id>/profile`, `POST /api/v1/releases`
- `GET /api/v1/identity/conflicts`, `POST /api/v1/identity/refresh`

## Runtime transport migration

| Feature | Previous transport | Current default |
|---|---|---|
| Fleet node telemetry | SSH/pdsh probe | verified-HTTPS Target Agent compatibility snapshot |
| Live CPU/NIC telemetry | SSH/R `ssh` package | agent HTTPS `/telemetry` / structured APIs |
| GPU telemetry | remote SSH probe + `nvidia-smi` | HTTPS agent; local `nvidia-smi` |
| Systemd service watch | pdsh + `systemctl` | `GET /api/v1/services?names=...` |
| Single-node refresh | legacy SSH worker | verified-HTTPS agent |
| Slurm collection | SSH to head + Slurm CLI | HTTP `GET /slurm`; local Slurm CLI on head |
| Slurm drain/resume | SSH to head + `scontrol` | token-gated exporter POST |
| Slurm cluster-name discovery | SSH + `scontrol show config` | exporter `/api/v1/slurm/cluster_name` |
| Live SEL | SSH/pdsh (then agent GET/POST, now retired) | OOB-only: management-side FreeIPMI `ipmi-sel` via `CopsSelService`/`bin/cops-oob-collect --sel` |
| Agent miss | silent SSH/install fallback | explicit failed/missing evidence; fail closed, no transport fallback |

## Hardware rides the management-side OOB boundary — in-band/agent BMC transports are retired

Hardware/BMC telemetry is produced **out-of-band on the management
side** — `bin/cops-oob-collect` → `CopsFreeIpmiAdapter` issues remote
IPMI 2.0 LAN calls to each asset's bound BMC. The Target Agent serves
OS-native telemetry only and carries no IPMI path.

- `GET /api/v1/hardware/<capability>` serves OS-native capabilities
  with per-capability provenance (`os_native`, `hwmon`); BMC-facing
  capabilities report honest unsupported.
- `POST /api/v1/hardware/power` and `GET/POST /api/v1/sel` are retired —
  the agent returns unsupported; power/SEL live on the OOB plane.
- RETIRED and removed: Redfish, raw `ipmitool -H` argv, the
  `bin/cops-bmc-redfish` helper, the `bin/cops-sel-oob` fan-out,
  legacy raw-ipmitool BMC sweeps, and agent in-band IPMI.
  The current management-side FreeIPMI read-only sweep is implemented.
- The OOB **control plane** — `CopsOobProvider`
  (`R/services/oob_service.R`) — runs allowlisted FreeIPMI ops
  (`ipmipower` on/off/reset/cycle/stat, `ipmi-sel` read/`--clear`,
  `ipmiconsole` SOL) strictly on operator action, behind `oob.*`
  permissions, the maintenance interlock, Jobs journaling, and audit.
- A powered-off host's BMC is still reachable OOB: power controls
  remain available when BMC binding + credential + permission exist.

This is intentional: OOB collection concentrates BMC credential custody
in one server-side store on `<COPS_MGMT>` (`site$bmc_creds_file`,
write-only profiles resolved only inside the FreeIPMI exec boundary —
never on nodes, argv, or the browser), and the agent needs no BMC trust
material at all.  A powered-off node's BMC remains reachable.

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
These uses must not be conflated with normal telemetry collection.

## Legacy collector controls

The legacy collector controls are deleted: `COPS_USE_HTTP_COLLECTOR`,
`COPS_LEGACY_SSH_FALLBACK`, and `COPS_SSH_PROBE` no longer exist and
`cops-collect --ssh`/`--ipmi`/`--ipmi-only`/`--ssh-only` exit with a
retirement error.  A failed agent request is published as failure
evidence — the runtime never changes transports.

## SNMP / non-server infrastructure

Non-server infrastructure (switches, PDUs, UPSs, environmental devices) is
polled by the dedicated management-side SNMP collector:

- `bin/cops-snmp-poll` / `R/services/snmp_service.R` — per-asset read-only
  `get`/`bulkwalk` at cadence classes (`snmp_poll_*_sec` site keys).
- `config/snmp_profiles/*.yml` — vendor OID maps + indexed tables.
- `R/snmp_normalize.R` — normalizes into the same provenance-bearing
  evidence model; failures publish `unavailable`/`stale` snapshots.
- `snmp_assets.csv` + `site$snmp_creds_file` (`snmp_credential_ref`) —
  secrets resolved server-side into a private temp `snmp.conf`, never
  argv/logs/browser.
- `bin/cops-snmp-discover` — read-only OID walk for profile authoring.

SNMP stays out of Shiny render functions and out of the node agent.

![Provider layer incl. SnmpProvider](infographics/api-migration-nodeprovider-cops-exporter-htt-1.svg)

## Remaining migration / cleanup stages

1. Introduce a versioned normalized `node/exporter` source name and eventually retire misleading SSH-era schema labels.
2. ~~Remove legacy SSH collector code~~ — done: the workers, env switches, and dispatcher flags are deleted.
3. Continue promoting structured `/api/v1` endpoints over compatibility text payloads where the migration has clear value.
4. Add exporter reachability/version/compatibility visibility without automatic runtime installation.
5. ~~A dedicated out-of-band provider~~ — done for the control plane:
   `CopsOobProvider`/`LanplusOobProvider` covers explicit power/SEL/SOL
   actions. Telemetry for powered-off hosts remains honestly unavailable
   by design — OOB is control-only.
6. ~~Implement the dedicated SNMP provider for switches, PDUs, UPSs, and
   related infrastructure~~ — done: `bin/cops-snmp-poll`,
   `R/services/snmp_service.R`, `R/snmp_profiles.R`,
   `R/snmp_normalize.R`, `config/snmp_profiles/`, `snmp_assets.csv` +
   `snmp_creds_file` credential refs, PDU drawer provenance.
7. Keep the browser out of direct infrastructure command execution.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [Slurm](slurm.md)
- [Hardware / out-of-band IPMI](ipmi.md)
