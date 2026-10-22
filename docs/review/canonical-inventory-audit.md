# Canonical inventory, commissioning, telemetry and notification audit

Phase 1 findings for the COPS v1.0 canonical-inventory program. Every
finding below was reproduced against the Development tree or the live
registry (read-only) on 2026-10-21.

## 1. Incident that motivated the program

A single commission (`compt362 -> KH05 U11`, 22:47 EDT) rewrote
`/etc/cops-hpc-ops/racks.csv` with one row. Cause: `cops_inventory_match()`
(`R/rack_config.R`) evaluated `frame$hostname == node | frame$ssh_host == node`;
the canonical file frame has no `ssh_host` column, so the second operand was
`logical(0)`, the whole mask collapsed to `logical(0)` and
`inventory[!mask, ]` kept zero rows. The live sync then re-appended 248
agents as Not-placed.

Fixed (`rack_config.R` per-column NA-safe mask; commission handler refuses a
write that drops unrelated rows; regression in `tests/test-inventory-edit.R`).
Placements were restored from `asset_history` (temporal rows open at the
wipe instant) plus the Oct-19 pre-purge infra rows.

Architectural lesson: as long as the CSV is the authoritative placement
store, any frame-shaped mutation bug destroys production placements. The
database already carries a temporal copy (`asset_history`) that survived —
that is the store that must be authoritative.

## 2. Current architecture (as implemented)

| Concern | Where | Authority today |
| --- | --- | --- |
| Asset identity | `assets.asset_id` (stable TEXT id), `aliases`, `identity_history` | Registry (correct) |
| Agent registration | `R/agent_store.R` enroll/heartbeat, `bin/cops-api` native path | Registry (correct) |
| Rack placement | `racks.csv` (8 columns: hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check) | **CSV file** |
| Placement read model | `inventory_rows` — rebuilt by `DELETE FROM` + reinsert from the CSV frame (`cops_inventory_rows_refresh`) | Derived from CSV |
| Placement predicate | `cops_asset_is_racked()` / `cops_placement_exists_sql()` | Reads `inventory_rows` |
| Placement history | `asset_history` (append-only, valid_from/valid_to) | Registry |
| Agent -> inventory | `cops_inventory_live_sync()` writes hostname/profile/bmc into the CSV and appends unplaced rows | Writes CSV |
| Operator edits | `cops_inventory_mutate()` funnel: lock -> read CSV -> mutate frame -> live overlay -> validate -> write CSV -> refresh `inventory_rows` | Writes CSV |
| CSV readers | 14 files (`rack_config.R`, `inventory_live_sync.R`, `inventory_migrate.R`, `read_models.R`, `rack_pdu.R`, `rack_pdf.R`, `snmp_service.R`, `api_client.R`, `startup_guard.R`, `setup_wizard.R`, `site.R`, `bin/cops-sanity-check`, `bin/cops-pdu-report`, `bin/cops-first-install`) | — |

Findings:

- **F1 (S1)** Two sources of truth for placement: CSV (authoritative) and
  `inventory_rows`/`assets.rack,ru` (mirrors). `asset_history` is the only
  durable record and nothing reads it operationally.
- **F2 (S1)** The CSV carries agent-owned and operator-owned fields in one
  row (profile, bmc_ip, bmc creds) so a live-sync pass and an operator save
  race over the same file; the lock + overlay mitigates but cannot remove
  the hazard (section 1).
- **F3 (S2)** Infra rows (switches, PDUs, KVMs, cable managers) exist only
  as CSV rows — no asset identity, no history, not reachable from the
  registry; a CSV loss deletes them irrecoverably (they were recovered from
  a 2-day-old backup).
- **F4 (S2)** `inventory_rows` is rebuilt with `DELETE FROM` on every CSV
  revision — a transient read during refresh sees an empty inventory.
- **F5 (S2)** Registration already does not commission (agents append as
  Not-placed) but the unplaced record is written INTO the CSV, violating
  "do not insert the asset into rack.csv".
- **F6 (S3)** Lifecycle is split across `assets.status`,
  `assets.inventory_state`, `assets.lifecycle_state` (`active`/`retired`)
  and the placement predicate; no single state machine.

## 3. CPU utilization — root cause

`R/collect.R:3581-3610,3645`: `os$cpu_pct` and `os$memory_pct` are derived
ONLY from the IPMI SDR text (`^CPU Usage ... percent`, a Dell-specific
sensor). The agent's in-band utilization (`/api/v1/cpu`,
`/api/v1/utilization`, `/telemetry`) is never mapped into the stored node
record; `cops_telemetry_parse()` is called only on demand from the node
drawer (`app_server.R:3198`). With BMC polling retired for telemetry
(RULE.md), `cpu_pct` is NULL fleet-wide and `modes$cpu` says `ipmi_sdr`.

Presentation defect: `R/node_ui.R:791` renders the progress bar with
`else 0` when CPU is non-finite — a visual 0 % for a missing measurement
(the label correctly shows `--`).

Agent defect: `agent/cops_agent/collectors/system.py:94` returns `0.0`
when the counter delta is zero (`dt == 0`) instead of `None`, and samples
over a 0.2 s window (noisy).

Status vocabulary required: `ok` (finite value, including 0), `null`
(`not_collected`), `stale` (age > freshness), `error` (collector/ingest
failure), `warming_up` (first interval after agent start).

## 4. Notifications — gaps relative to the brief

- Agent-offline detection is absent: `cops_notify_diff_nodes()` keys on
  SSH reachability and BMC state transitions (`notification_engine.R:92,113`)
  — legacy concepts. The registry heartbeat (`assets.last_seen`,
  `COPS_AGENT_OFFLINE_SEC`) is the authoritative liveness signal and must
  drive an `agent_offline` / `agent_recovered` event pair, evaluated
  server-side.
- Rendering, Slurm policy, digest, delivery states and the test-send action
  were rebuilt in the notification refactor (see
  `notification-system-audit.md`); they are reused, not duplicated.

## 5. Design decisions (settled with the operator)

1. Database is authoritative for identity, placement and lifecycle.
2. `racks.csv` header becomes `hostname,KH,RU,H,bmc_ip` — hostname is
   agent-owned, KH/RU/H operator-owned, `bmc_ip` retained by operator
   decision (needed for agent-less infra rows and BMC-bound binding).
   profile / bmc_user / bmc_check move to the registry.
3. Existing infra rows are migrated once into agent-less `infra` assets;
   CSV import never creates assets afterwards.
4. Legacy 8-column files are migrated explicitly (dry-run first), never
   parsed silently.
