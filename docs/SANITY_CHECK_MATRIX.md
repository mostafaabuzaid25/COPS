# COPS — Sanity Check Matrix

**Documentation reconciliation date:** 2026-09-11.

This matrix records the expected architectural boundaries after the API-first migration. It is not a substitute for live deployment validation.

| Subsystem | Expected | Current model | Status | Evidence |
|---|---|---|---|---|
| Node telemetry | Verified-HTTPS Target Agent is the only fleet transport | `cops_collect_nodes()` invokes `bin/cops-collect-http`; missing trust material fails closed (`agent_ca_unavailable`/`management_identity_unavailable`), pending/unknown nodes produce `enrollment_pending`/`identity_unresolved`, unreachable agents become explicit failed evidence | PASS | `R/collect.R`, `bin/cops-collect-http` |
| Legacy SSH collection | No path exists | `COPS_USE_HTTP_COLLECTOR`/`COPS_LEGACY_SSH_FALLBACK`/`COPS_SSH_PROBE` deleted; `cops-collect --ssh`/`--ipmi` exit 1 with `retired:` | PASS | `R/collect.R`, `bin/cops-collect` |
| Hardware telemetry | In-band via node Target Agent only — no management-side BMC transport | `GET /api/v1/hardware/*` on each node agent; agent answers from OS-native sources + local `ipmitool -I open`; unservable capabilities report explicit availability states | PASS | `R/collect.R`, `R/api_client.R`, `agent/cops_agent/collectors/hardware.py` |
| Chassis power | Agent `POST /api/v1/hardware/power` (allowlisted) | Agent runs `ipmitool -I open chassis power <action>` locally; offline agent = honestly unavailable (no OOB fallback) | PASS | `R/api_client.R`, `agent/cops_agent/server.py`, `R/services/bmc_service.R` |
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
| SNMP infrastructure | Dedicated collector, credential-ref secrets, honest failure snapshots | `bin/cops-snmp-poll` + `R/services/snmp_service.R` + `config/snmp_profiles/`; mock-tested | PASS | `tests/test_snmp_collector.R`, `docs/data-acquisition.md` |
| Documentation | One consistent API-first model | architecture, collectors, data flow, API migration, BMC, Slurm, GPU and acquisition reference reconciled | PASS | `docs/*.md` |

## Important schema note

Historical source names such as `ssh`, `ssh_status`, `collection/ssh/`, and `state/ssh.json` still exist for compatibility. Under the default HTTP collector these names represent the OS telemetry source schema, not proof of SSH transport.

## Current architecture summary

![CPU/GPU/login OS  <- HTTP -> node exporter -> local OS commands](infographics/sanity_check_matrix-cpu-gpu-login-os-http-node-exp-1.svg)

## Status counts

| Status | Count |
|---|---:|
| PASS | 16 |
| PARTIAL | 0 |
| FAIL | 0 |

Passing this documentation/code sanity matrix is not a production-readiness claim. Live connectivity, authorization, action safety, vendor BMC behavior, and deployment policy still require environment-specific validation.
