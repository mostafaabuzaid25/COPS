# API-First Migration Map

This document records the current transport paths, the `/api/v1` boundary,
and the remaining migration stages. It is the authoritative map for the
"remove SSH from the runtime path" effort.

## Envelope contract

All API responses use the normalized envelope:

```json
{"ok": true, "data": {}, "error": null}
{"ok": false, "data": null,
 "error": {"status": "timeout|not_found|unreachable|invalid_request|...",
           "message": "human text", "detail": null}}
```

Honesty rule: unreachable / missing / stale evidence is always reported as
such — never replaced with fake success or placeholder values.

## Components

| Component | Role | Bind |
| --- | --- | --- |
| `bin/cops-api` (`cops-hpc-ops-api.service`) | Backend façade over `bin/cops-collect`; dispatch + audit | `127.0.0.1:8000`, token `X-COPS-Token` (`COPS_API_TOKEN` / `/etc/cops-hpc-ops/api.token`) |
| `bin/cops-exporter` (per node) | Local read-only inspection + token-gated actions | node `:3835` (`COPS_EXPORTER_PORT`), network allow-list + `X-COPS-Token` for POST |
| `bin/cops-collect-http` | Fleet HTTP collection → raw node JSON | — |
| `bin/cops-sel-discover` / `bin/cops-sel-fanout` | In-band SEL over HTTP | — |
| Shiny (`cops-hpc-ops-shiny`) | UI only; reads normalized objects | `127.0.0.1:3838` |

## Backend `bin/cops-api` routes

- `GET /api/v1/health`, `GET /api/v1/version`
- `GET /api/v1/snapshot` — merged snapshot from `COPS_COLLECTION_FILE`
- `GET /api/v1/nodes/<node>/sel`, `GET .../sel/export`, `DELETE .../sel`
- `POST /api/v1/commands` — allowlisted dispatch (`sel`, `sel-clear`,
  `sel-export`, `power-on|off|cycle|stat`, `slurm-drain|resume`) through the
  existing framed collector output

## Exporter `bin/cops-exporter` routes

Legacy (unchanged):

- `GET /?host=&ssh_target=&type=` — raw node JSON (local `ipmitool` + OS probe)
- `GET /slurm` — framed `---COPS_<SECTION>_*---` batch text consumed by
  `cops_parse_slurm_batch_output()`
- `GET /health`, `GET /telemetry` — live CPU/NIC probe text consumed by
  `cops_telemetry_parse()`

Structured `/api/v1` (JSON envelope):

- `GET /api/v1/health`, `/system`, `/cpu`, `/memory`, `/storage`,
  `/network`, `/gpu`, `/inventory`, `/utilization`, `/telemetry`
- `GET /api/v1/services`, `GET /api/v1/services/<unit>`,
  `GET /api/v1/services?names=a.service,b.service`
- `GET /api/v1/processes`, `/users` — sanitized (no argv; command lines can
  carry secrets)
- `GET /api/v1/policy/violations` — detection only on hosts marked
  `COPS_EXPORTER_PROTECTED=1`; never kills or throttles
- `GET /api/v1/sel` — in-band `ipmitool sel elist` with `__COPS_COLLECT_RC__`
- `GET /api/v1/slurm/health|nodes|partitions|jobs|users|utilization|
  accounting|cluster_name`
- `GET /api/v1/slurm/jobs/<jobid>` — parsed `scontrol show job`
- `GET /api/v1/slurm/jobs/<jobid>/script` — sbatch script (token-gated)
- `POST /api/v1/slurm/nodes/<node>/drain|resume` — token-gated
- `POST /api/v1/sel/clear` — token-gated, verified clear

Exporter action token: `COPS_EXPORTER_TOKEN` or
`/etc/cops-hpc-ops/exporter.token` (`COPS_EXPORTER_TOKEN_FILE`). Empty token
fails closed — POST actions are refused.

## Runtime transport after migration

| Path | Before | Now |
| --- | --- | --- |
| Slurm collection (`cops_collect_one_slurm_cluster`) | `ssh head "batch"` | `GET http://<head>:<port>/slurm` via `cops_slurm_exporter_batch()` |
| Drain/resume (`cops_slurm_maintain`) | `system2("ssh", head, "scontrol ...")` | `POST /api/v1/slurm/nodes/<n>/drain|resume` via `cops_exporter_slurm_action()`; the UI re-reads the exporter node list to confirm the new state and triggers a fast Slurm-only refresh so the change is written to the global snapshot and reflected across all views |
| Cluster-name discovery (Config add cluster) | `ssh head "scontrol show config"` | `GET /api/v1/slurm/cluster_name` via `cops_exporter_slurm_cluster_name()` |
| Live node telemetry (`cops_telemetry_fetch_cpu`) | `ssh::ssh_connect` + probe | `GET /telemetry` on the node exporter |
| Single-node refresh (`bin/cops-refresh-node`) | `cops-collect-one-node` (SSH) | `GET /` on the node exporter |
| SEL live in-band (`bin/cops-sel-live`) | `ssh` discovery + `pdsh -R ssh` fan-out | `bin/cops-sel-discover` + `bin/cops-sel-fanout` over exporter HTTP |
| Watched-service monitor (`cops_service_monitor_refresh`) | `pdsh` + `systemctl show` | `GET /api/v1/services?names=...` per host |
| HTTP-miss node fallback (`cops_collect_nodes`) | automatic legacy SSH/IPMI retry, plus auto-install of the exporter | honest failed/missing records only; COPS never installs or upgrades the exporter at runtime; `COPS_USE_HTTP_COLLECTOR=0` enables explicit operator SSH/IPMI fallback |

## Remaining SSH (intentional)

- `cops_console_start_ssh()` / `xterm -e ssh` — interactive operator console
  (interactive ops path, still authenticated + audited).
- `bin/cops-exporter-install`, `bin/cops-exporter-standalone` and `bin/cops-tunnel-start`
  are administrator-only bootstrap/deployment tooling and are never invoked by the COPS
  runtime. The Config > Infrastructure & Collection > Node exporter panel now shows manual
  deployment instructions instead of generating a downloadable installer.
- `cops_collect_ssh()` / `cops-collect-one-node` / `exec_pdsh` legacy path —
  only reachable via explicit `COPS_NODE_COLLECTOR=0` or
  `COPS_USE_HTTP_COLLECTOR=0`, or the `COPS_LEGACY_SSH_FALLBACK=1` opt-in.
- `bin/cops-sel-oob` — IPMI LANplus OOB SEL (BMC network, not SSH).
- Dead code: `cops_ssh_term_start`/`cops_ssh_term_session_name` in
  `R/api_client.R` and the `exec_single_ssh` stub in `R/ssh.R` have no call
  sites; the `ssh_popup_*` observers in `app.R` are unreachable without the
  start routine.

## Config keys

- Cluster object: `exporter_host`, `exporter_port` override the
  head/login-node default for Slurm + action endpoints.
- `COPS_EXPORTER_PORT` (default 3835), `COPS_EXPORTER_TIMEOUT` (default 240).
- `COPS_EXPORTER_TOKEN` / `COPS_EXPORTER_TOKEN_FILE`.
- `COPS_EXPORTER_PROTECTED=1` + `COPS_EXPORTER_HEAD_CPU_PCT`,
  `COPS_EXPORTER_HEAD_MEM_GB`, `COPS_EXPORTER_HEAD_MIN_SEC`,
  `COPS_EXPORTER_SYSTEM_USERS` — protected head/login-node policy.
- `COPS_API_BASE` / `COPS_CONFIG$api_base` — backend API base
  (`http://127.0.0.1:8000` default).

## Remaining stages

- SEL/SOL/power over Redfish where BMC firmware supports it (evaluate
  `bin/cops-collect-one-node` Redfish path for promotion).
- `bin/cops-api` route expansion: `/api/v1/nodes`, `/api/v1/source-states`,
  `/api/v1/refresh`, `/api/v1/nodes/<node>/exporter`, rule/incident/outbox read APIs.
- Interactive SSH console: move to a websockify-proxied terminal behind the
  central API (`/api/v1/terminal/sessions`) so the browser never establishes a
  direct SSH connection.
- Exporter discovery/status UI: surface per-node exporter reachability, version,
  and compatibility without running installation commands.
