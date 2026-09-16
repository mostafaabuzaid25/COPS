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
| `R/services/` | Service-layer boundaries for monitoring, Slurm, BMC and related operations |
| `R/collect.R` | Fleet collection orchestration, parsers, normalization, merge, source-state handling |
| `R/cache.R` | Snapshot cache/read path |
| `R/inventory.R`, rack config modules | Inventory and physical layout |
| `R/network*.R` | Network normalized model, topology, findings, UI |
| `R/node_ui.R`, `R/topology.R` | Node drawer and hardware topology |
| `R/service_monitor.R` | Exporter-based watched-service monitoring |
| notification/rule modules | Incident/rule/outbox/email engine |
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

## Hardware provider boundary (in-band)

Hardware collection rides the node agent boundary — there is no
management-side BMC transport.

- `cops_ipmi_power()` → Target Agent `POST /api/v1/hardware/power`;
  the agent executes `ipmitool -I open chassis power <action>` locally.
- `GET /api/v1/hardware/<capability>` returns OS-native (`/proc`, `/sys`,
  DMI, hwmon) and in-band IPMI (SEL, FRU, SDR) evidence with provenance.
- A capability the host cannot serve reports an explicit availability
  state (`tool_missing`, `device_missing`, `not_supported`,
  `agent_offline`, `oob_not_configured`, ...) — never a fabricated
  network error, never a retry through another transport.
- RETIRED and removed: Redfish, network IPMI telemetry (`ipmitool -H`
  collection), `bin/cops-bmc-redfish`, `bin/cops-sel-oob`, management-side
  BMC sweeps.
- An explicit OOB **control plane** exists: `R/services/oob_service.R`
  (`CopsOobProvider`/LANplus) serves operator-triggered power, SEL
  list/clear, and SOL through a fixed allowlist — never telemetry, never
  an agent-offline fallback, never scheduled. `oob.*` permissions gate
  every operation; the password reaches `ipmitool` via `IPMI_PASSWORD`
  (`-E`), never argv.
- Power-on of a fully powered-off host is available only through the
  explicit OOB power control (interlock still applies; only the
  agent-liveness check is substituted).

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

- read: agent `GET /api/v1/sel` (bounded recent window, in-band IPMI on the node);
- clear: agent token-gated `POST /api/v1/sel/clear`, verified by re-read;
- fleet fan-out: `bin/cops-sel-live` — unreachable agent = failed target;
- RETIRED: the OOB Redfish bulk lane (`bin/cops-sel-oob`) is removed.
- OOB SEL (operator-triggered): `oob.sel.read` → `sel elist` over LANplus;
  `oob.sel.clear` → archive-first `sel clear`, journaled + audited.
  Control-plane actions only — nothing here feeds the snapshot.

## Interactive consoles

SSH/SOL/vendor consoles are explicit operator workflows. They are not monitoring collectors.

Interactive SSH may legitimately execute an operator shell on the target. SOL runs through the LANplus OOB provider (`sol activate`/`deactivate` inside the existing tmux/noVNC session machinery; `oob.sol.open` + `sol:interactive` required, `sol_already_active` handled with an authorized deactivate). Console authorization/session isolation must remain separate from cache read permissions.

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
- [Hardware / in-band IPMI](ipmi.md)
