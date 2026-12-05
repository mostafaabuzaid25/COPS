# COPS — Codebase Reference

> [← Back to README](../README.md)

This reference describes the current code organization and execution boundaries. It intentionally avoids fragile line numbers.

For the authoritative transport/command model, see [Data Acquisition and Command Execution](data-acquisition.md).

## Core architecture

![Shiny/UI](infographics/codebase_reference-shiny-ui-1.svg)

Legacy SSH/pdsh collection remains only behind explicit migration/fallback settings.

## Major source areas

| Path | Responsibility |
|---|---|
| `app.R` | UI bootstrap/layout and application launcher |
| `R/app_server.R` | Main Shiny server behavior and action orchestration |
| `R/api_client.R` | Backend/exporter client helpers, cluster/name resolution, BMC/console helpers |
| `R/http_api.R`, `R/read_models.R`, `R/api/` | In-process `/api/v1` route table, auth + capability checks, mutation guards, read models |
| `R/services/` | Service-layer boundaries for monitoring, Slurm, BMC and related operations |
| `R/services/agent_update_service.R`, `R/api/routes_agent_updates.R` | Agent update channel/policy authority, eligibility, ring rollout, update jobs |
| `R/workload_policy.R`, `R/workload_store.R`, `R/services/workload_service.R`, `R/workload_ui.R` | Login-node workload policy definitions, evidence store, evaluation, Users & Workloads workspace |
| `R/api_health_ui.R` | Config → API Health panel (route latency/failure metrics + dependency probes) |
| `R/collect.R` | Fleet collection orchestration, parsers, normalization, merge, source-state handling |
| `R/cache.R` | Snapshot cache/read path |
| `R/inventory.R`, `R/rack_config.R`, rack config modules | Inventory and physical layout |
| `R/inventory_csv.R`, `R/inventory_live_sync.R` | racks.csv 4-column export/import contract (`hostname,KH,RU,H`) + `cops_inventory_mutate` write funnel + `csv_sync_events` export outbox; placement truth is `rack_placements` in the registry (schema v16) — see `docs/inventory-canonical.md` |
| `R/network*.R` | Network normalized model, topology, findings, UI |
| `R/node_ui.R`, `R/topology.R` | Node drawer and hardware topology |
| `R/service_monitor.R` | Exporter-based watched-service monitoring |
| `R/notification_*.R` | Notification engine: config, store/outbox, events, rules, delivery, digest, UI |
| `R/notification_email.R` | Single design-system email renderer — structured message contract, tones, HTML+text, all `cops_email_build_*` builders and feed digests |
| `R/notification_slurm.R` | Deterministic Slurm state parse + classification policy (incident vs LOGGED activity vs data quality) |
| `R/notification_time.R` | Canonical UTC `Z` timestamps, legacy `%z` parsing, display-timezone resolution/formatting |
| `R/rule_*.R` | Metric/service incident rules and custom script rules |
| `bin/cops-exporter` | Native per-node HTTP API and local execution engine |
| `bin/cops-collect-http` | Fleet HTTP compatibility snapshot collector |
| `bin/cops-collect` | Collection/action dispatcher |
| `bin/cops-refresh` | Background refresh loop |
| `bin/cops-api` | Loopback backend API façade/dispatch |
| `bin/cops-sel-*` | Live/OOB SEL helpers |
| `tests/` | Offline regression suite |
| `docs/` | Maintained operational/developer documentation |

## Node exporter

`bin/cops-exporter` is the default OS telemetry execution boundary.

### Structured API groups

- health/snapshot/system
- CPU/memory/storage/network
- GPU
- services
- sanitized processes/users
- inventory/utilization
- policy violations
- SEL
- Slurm on scheduler hosts

The exporter reads local kernel/system files and invokes bounded commands locally. Shiny should not reproduce these command parsers.

### Compatibility endpoints

`GET /`, `GET /slurm`, `GET /health`, and `GET /telemetry` preserve payloads used by older parsers. Compatibility payload does not mean compatibility transport: these are still HTTP requests in the normal runtime.

## Collection orchestration

### `cops_collect_nodes()`

Default behavior:

1. load managed inventory without requiring a valid BMC for HTTP eligibility;
2. build alias candidates (registry names, `ssh_host`, legacy name, hostname);
3. call `bin/cops-collect-http`;
4. accept current raw compatibility records;
5. turn exporter misses into explicit current failure evidence;
6. only use the legacy worker when an operator explicitly enables it;
7. publish source state and merge.

Important controls:

```text
(none — the legacy SSH/pdsh collector and its env switches are deleted)
```

`COPS_USE_HTTP_COLLECTOR` and `COPS_LEGACY_SSH_FALLBACK` are both gone;
`cops-collect --ssh`/`--ipmi` refuse with a retirement error.

### Historical `ssh` schema

The parser/merged model still uses `ssh`/`ssh_status` names for OS telemetry in several places. Under the default HTTP collector that name is compatibility metadata, not proof of SSH transport.

Do not “fix” this by casually renaming fields: use a versioned schema migration with tests if the compatibility source is renamed.

## Hardware provider boundary (out-of-band)

BMC hardware collection is management-side out-of-band FreeIPMI — the
agent serves OS-native capabilities only and carries no IPMI path.

- `cops_ipmi_power()` → `cops_oob_exec` drives `ipmipower` over remote
  IPMI 2.0 LAN to the bound BMC; the agent's `POST /api/v1/hardware/power`
  is retired (404).
- `GET /api/v1/hardware/<capability>` returns OS-native (`/proc`, `/sys`,
  DMI, hwmon) evidence; BMC-facing capabilities report unsupported —
  SEL/FRU/SDR/chassis/DCMI come from the FreeIPMI OOB collector.
- A capability the host cannot serve reports an explicit availability
  state (`tool_missing`, `device_missing`, `not_supported`,
  `agent_offline`, `oob_not_configured`, ...) — never a fabricated
  network error, never a retry through another transport.
- RETIRED and removed: Redfish, network IPMI telemetry (`ipmitool -H`
  collection), `bin/cops-bmc-redfish`, `bin/cops-sel-oob`, management-side
  BMC sweeps.
- An explicit OOB **control plane** exists: `R/services/oob_service.R`
  (`CopsOobProvider`/FreeIPMI) serves operator-triggered power, SEL
  list/clear, and SOL through a fixed allowlist — never telemetry, never
  an agent-offline fallback, never scheduled. `oob.*` permissions gate
  every operation; the password reaches FreeIPMI via a per-execution
  0600 `freeipmi.conf`, never argv.
- Power-on of a fully powered-off host is available only through the
  explicit OOB power control (interlock still applies; only the
  agent-liveness check is substituted).
- Agent-provisioned lanes supplement the OOB store: the agent creates
  its own BMC account in-band (`bmc_provision`), enables the BMC VNC
  server via local `racadm` (`vnc_provision`), and exchanges SSH
  certificates over mTLS heartbeats (`ssh_access` ↔
  `R/services/ssh_ca_service.R`, per-node material under
  `site$ssh_ca_dir`). Secrets ride the `bmc_account`/`ssh_access`
  heartbeat blocks — never argv — keyed to the enrolled hostname.

## Slurm provider boundary

Slurm collection uses the head-node Target Agent over verified HTTPS.

Exporter-local command set includes:

```bash
sinfo -N -l -r
scontrol show nodes
squeue ...
scontrol show hostnames ...
sacct ...
scontrol show partition
```

Drain/resume uses token-gated POSTs. Resume must execute `State=UNDRAIN`.

New scheduler features should be added to the exporter/service boundary rather than by adding `ssh <head> ...` calls to Shiny.

## GPU path

GPU telemetry is an exporter-local `nvidia-smi` query. The node exporter returns normalized GPU evidence; Slurm GRES supplies scheduler expectation/allocation context.

## Service monitoring

`R/service_monitor.R` queries node exporters rather than pdsh in the normal path. Read-only systemd inspection stays local to each node exporter.

Custom notification rules are different: remote Bash/Python execution is an intentional feature and can use its own explicitly authorized transport.

## SEL paths

- one service: `CopsSelService` (`R/services/sel_service.R`) —
  `read`/`clear`/`source_status`; the UI never picks a transport, and
  exactly one transport exists: the FreeIPMI OOB control plane.
- read: one explicit FreeIPMI `ipmi-sel` over remote IPMI 2.0 LAN to
  the verified bound BMC endpoint (`oob.sel.read`).  The agent's
  `GET /api/v1/sel` answers `unsupported` — in-band IPMI is purged, no
  agent lane, no fallback.  Records carry
  `source_type`/`transport`/`source_label` provenance.
- clear: `CopsSelService.clear()` — exactly one OOB `ipmi-sel --clear`
  (`oob.sel.clear`) with archive-first evidence preservation; one
  verification re-read afterward.  Three outcomes: `cleared`
  (executed+verified), `sel_clear_unverified` (executed, verification
  failed — previous record kept marked `unknown_after_clear`, no
  fabricated empty SEL, never retried), `sel_clear_failed` (nothing
  executed).  Audit: `sel.clear.executed`/`verified`/`unverified`/
  `failed`.
- fleet fan-out: `bin/cops-sel-live` — dispatches the OOB sweep
  (`bin/cops-oob-collect --sel`) for refresh and `cops_svc_sel_clear()`
  per node for clears; the normalized store feeds Node → SEL
  and Hardware Issues.
- surfaces: Node → SEL tab + Hardware Issues (`sel.read`/`sel.clear`
  user-facing; `oob.sel.*` are backend/provider permissions).
- RETIRED: the OOB Redfish bulk lane (`bin/cops-sel-oob`) is removed.
- `oob.sel.read`/`oob.sel.clear` remain explicit API-gated diagnostic
  commands (`bin/cops-collect oob-sel[-clear]`) — control plane only,
  not UI surfaces.

## Interactive consoles

SSH/SOL/BMC Web/VNC consoles are explicit operator workflows sharing one
noVNC popup shell. They are not monitoring collectors.

Console types are canonical: `ssh`, `sol`, `bmc_web`, `vnc`
(`idrac`/`bmc` normalize to `bmc_web`; `kvm` is a deprecated alias that
normalizes to `vnc` — never to `bmc_web`). Sessions key on
`node + console_type` so BMC Web and VNC coexist on one asset; popup
titles carry the type label.

`bmc_web` embeds the BMC's own web UI: Xvfb + Chromium →
`https://<verified-bmc>/` + x11vnc + websockify (TLS errors are not
bypassed unless `bmc_console_insecure_tls: true`). `vnc` launches a real
native VNC client: `cops_oob_vnc_lookup()` resolves the bound credential
profile's `vnc{enabled,port,password}` block (explicit configuration —
never vendor-inferred), `cops_console_start_vnc()` writes a per-session
0600 password file (standard VNC obfuscated form via `openssl` — the
same bytes `vncpasswd` produces; plaintext is rejected by TigerVNC) and
runs `vncviewer -passwd <file> <bmc>::<port>` on
the session's Xvfb display (`cops_console_start_x_session_vnc()`, never
the Chromium launcher). The VNC secret never reaches the browser —
noVNC sees only the proxied local display. Missing prerequisites disable
the control with an explicit reason (`vnc_not_configured` /
`vnc_disabled` / `vnc_port_missing` / `vnc_password_missing` /
`vnc_client_missing` / `provider_missing` / `endpoint_missing` /
`credential_missing` / `permission_denied`); no silent fallback to
`bmc_web`.

VNC paste (`Shift+Insert` / `PASTE TEXT`) is keystroke injection, not
the VNC clipboard protocol: `cops_console_vnc_paste()` validates
session ownership (`console_type=vnc`, same bearer session), then types
the clipboard text into the session's own Xvfb display via `xdotool`
(`search` → `windowactivate` → `type`/`key` events; `\r\n`/`\r` →
`Return`, `\t` → `Tab`). Paste payloads are ephemeral — never logged,
audited beyond a byte count, stored, or echoed. `console_paste_max_bytes`
(default 16 KiB), a per-session paste lock (`paste_busy`), and
`console_paste_key_delay_ms` bound the path; a session that closes
mid-paste aborts with `console_session_closed`.

Interactive SSH may legitimately execute an operator shell on the target. SOL runs through the FreeIPMI OOB provider (`ipmiconsole` activate/deactivate inside the existing tmux/noVNC session machinery; `oob.sol.open` + `sol:interactive` required, `sol_already_active` handled with an authorized deactivate). Console authorization/session isolation must remain separate from cache read permissions.

## Merge/cache boundary

`cops_merge_collection()` combines per-source current evidence and writes per-node plus fleet snapshots. Source status/timestamp/staleness remain explicit.

Shiny render paths consume this normalized cache. They must not run fleet commands just because a page/tab opens.

## Failure semantics

Important invariants:

- exporter miss is current failure evidence;
- incomplete generation is `partial`;
- prior success never looks freshly current after a worker miss;
- BMC failure does not overwrite exporter/Slurm observations;
- Slurm failure does not erase hardware/OS evidence;
- last-known data is contextual history only.

## Network / SNMP

Current network topology is primarily built from node-side network evidence plus inventory/BMC context.

Switches, PDUs, UPSs, and environmental devices are polled by the dedicated SNMP collector: `R/services/snmp_service.R` (exec + credential refs + poll), `R/snmp_profiles.R` (YAML profile loader), `R/snmp_normalize.R` (provenance normalization), `bin/cops-snmp-poll` / `bin/cops-snmp-discover` (CLIs), `config/snmp_profiles/*.yml` (vendor OID maps + tables), `config/snmp_assets.example.csv` (inventory schema), and `R/pdu_ui.R` (the PDU drawer). Secrets live only in `site$snmp_creds_file` via `snmp_credential_ref`. SNMP stays out of Shiny render functions and the node agent.

## Maintainer workflow

Before changing collection/transport behavior:

1. read `AGENTS.md`;
2. read `docs/data-acquisition.md`;
3. identify the owning provider/service boundary;
4. preserve failure provenance and action authorization;
5. update docs/tests together;
6. run at least:

```bash
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-docs.R
```

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [API-First Migration](api-migration.md)
- [Slurm](slurm.md)
- [Hardware / out-of-band IPMI](ipmi.md)
- [Login-Node Workload Monitoring](workload-monitoring.md)
- [Notifications](notifications.md)
- [Backend Performance](backend-performance.md)
- [Security](security.md)
