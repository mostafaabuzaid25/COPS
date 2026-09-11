# COPS — Sanity Check Matrix

**Documentation reconciliation date:** 2026-09-11.

This matrix records the expected architectural boundaries after the API-first migration. It is not a substitute for live deployment validation.

| Subsystem | Expected | Current model | Status | Evidence |
|---|---|---|---|---|
| Node telemetry | HTTP exporter is the default fleet transport | `cops_collect_nodes()` invokes `bin/cops-collect-http`; missed exporters become explicit missing/failed evidence | PASS | `R/collect.R`, `bin/cops-collect-http` |
| Legacy SSH collection | Never a silent normal fallback | Only explicit `COPS_USE_HTTP_COLLECTOR=0` or `COPS_LEGACY_SSH_FALLBACK=1` enters legacy SSH/IPMI worker path | PASS | `R/collect.R` |
| BMC telemetry | Redfish where supported, local LANplus fallback | BMC network is reached from `<COPS_MGMT>`; `ipmitool` fallback uses local LANplus | PASS | `R/collect.R`, `bin/cops-collect-one-node`, `R/services/bmc_service.R` |
| BMC power | Current action transport accurately documented | Power executor uses local `ipmitool chassis power ...`; docs no longer claim Redfish-first mutation | PASS | `R/api_client.R`, `R/services/bmc_service.R` |
| Slurm collection | HTTP to head-node exporter, local CLI on head | `GET /slurm`; exporter locally runs `sinfo`/`scontrol`/`squeue`/`sacct` | PASS | `bin/cops-exporter`, `R/collect.R` |
| Slurm maintenance | Token-gated exporter action | Drain uses `State=DRAIN`; resume uses `State=UNDRAIN` | PASS | `bin/cops-exporter`, `R/services/slurm_service.R` |
| GPU | HTTP exporter; local GPU command | `/api/v1/gpu` executes local bounded `nvidia-smi`; no normal SSH required | PASS | `bin/cops-exporter` |
| Services | HTTP exporter, one bounded host request | `/api/v1/services?names=...`; legacy pdsh only in explicit legacy mode | PASS | `R/service_monitor.R`, `bin/cops-exporter` |
| Live SEL | Exporter HTTP rather than pdsh | `GET /api/v1/sel`; token-gated verified `POST /api/v1/sel/clear` | PASS | `bin/cops-sel-discover`, `bin/cops-sel-fanout`, `bin/cops-exporter` |
| Merge | Atomic/current source evidence preserved | `cops_merge_collection()` publishes per-node and fleet snapshots with source state/timestamps | PASS | `R/collect.R` |
| Missing worker semantics | No stale success masquerading as current | incomplete generations become `partial`; missing workers receive current failure evidence | PASS | `R/collect.R` |
| Frontend | Render path does not execute raw infrastructure commands | Shiny consumes normalized snapshot/service objects; explicit actions are separately authorized | PASS | `R/api_client.R`, `R/app_server.R` |
| Interactive SSH | Separate from monitoring | SSH terminal remains an explicit operator console, not the normal telemetry path | PASS | `R/api_client.R`, console code |
| Credentials | Not in argv/browser/cache | BMC password supplied via `IPMI_PASSWORD` + `-E`; exporter action token handled outside payload data | PASS | `R/collect.R`, `bin/cops-exporter` |
| SNMP infrastructure | Documentation must match implementation | No production switch/PDU/UPS SNMP provider exists yet; documented as planned provider work | PASS | repository search, `docs/data-acquisition.md` |
| Documentation | One consistent API-first model | architecture, collectors, data flow, API migration, BMC, Slurm, GPU and acquisition reference reconciled | PASS | `docs/*.md` |

## Important schema note

Historical source names such as `ssh`, `ssh_status`, `collection/ssh/`, and `state/ssh.json` still exist for compatibility. Under the default HTTP collector these names represent the OS telemetry source schema, not proof of SSH transport.

## Current architecture summary

```text
CPU/GPU/login OS  <- HTTP -> node exporter -> local OS commands
Slurm             <- HTTP -> head exporter -> local Slurm commands
BMC telemetry     <- HTTPS Redfish / local LANplus from <COPS_MGMT>
BMC power         <- local LANplus from <COPS_MGMT>
Interactive shell <- explicit SSH console
Legacy telemetry  <- SSH/pdsh only when explicitly enabled
Switch/PDU/UPS    <- SNMP provider not implemented yet
```

## Status counts

| Status | Count |
|---|---:|
| PASS | 16 |
| PARTIAL | 0 |
| FAIL | 0 |

Passing this documentation/code sanity matrix is not a production-readiness claim. Live connectivity, authorization, action safety, vendor BMC behavior, and deployment policy still require environment-specific validation.
