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
2. `racks.csv` header is `hostname,KH,RU,H` — hostname is
   agent-owned, KH/RU/H operator-owned.  **Superseded by the v16
   addendum:** the original decision kept a fifth `bmc_ip` column for
   agent-less infra rows; v16 moved BMC identity fully into the registry
   (`assets.bmc_ip_assigned` operator-owned, `assets.agent_bmc_ip`
   agent-reported) and the artifact dropped the column.  profile /
   bmc_user / bmc_check live on the registry.
3. Existing infra rows are migrated once into agent-less `infra` assets;
   CSV import never creates assets afterwards.
4. Legacy 8-column files are migrated explicitly (dry-run first), never
   parsed silently.

## 6. Dead-code pass

Conservative removal sweep over the canonical-inventory, notification and
frontend code paths.  The removal bar: a symbol is dead only with **zero
references** across `R/`, `app.R`, `bin/`, `tests/`, `www/`, `config/`,
`docs/`, `packaging/` and systemd units — including string forms and
`get()`/`do.call` indirection.  Anything that did not clear the bar was
kept and is listed under candidates.

### Removed / consolidated

| Item | Evidence (greps run) | Action |
|---|---|---|
| `cops_racks_csv_read()` (`R/inventory_csv.R`) | `grep -rn "cops_racks_csv_read"` over R/, app.R, tests/, bin/, docs/, config/, packaging/, .agents/ — only the definition | **Removed.** Read-side helper superseded by the DB-backed `cops_inventory_frame()`; the importer does its own read so it can quarantine malformed rows. |
| `cops_inventory_migrate_bmc_keys()` (`R/inventory_live_sync.R`) | `grep -rn "migrate_bmc_keys"` over the same set — only the definition; `bin/cops-inventory-migrate` does not call it despite the docstring | **Removed.** One-time pre-BMC-key migration whose caller never landed; the v16 model reconciles keys through the funnel, not a CSV pass. |
| Dead `live <- cops_inventory_live_by_bmc(assets)` in `cops_inventory_live_sync()` | variable never read in the function; `cops_inventory_live_apply()` computes the map internally | **Removed** (the call was duplicated work, not dead behavior). |
| `agent_set` bookkeeping + `matched_assets` in `cops_inventory_derive()` (`R/rack_config.R`) | `grep -rn "agent_set\|matched_assets"` — written at rack_config.R:294/321/334/364, read nowhere | **Removed.** Orphans of the retired `cops_inventory_agent_sync()` CSV write-back ("Cells the agent actually wrote — only these may persist back to the CSV"); no reader survived the writer. The live-agent cell writes they guarded are unchanged. Also corrected the stale comment claiming unplaced agents are appended to racks.csv (v16 never appends). |
| Scalar `cops_rack_text()` (`R/rack_config.R`) | `grep -rn "cops_rack_text("` excluding `_vec` — only the definition and comments | **Removed.** Vectorized `cops_rack_text_vec()` covers the bulk path; no scalar caller remains. |
| `cops_csv_data_rows()` (`R/rack_config.R`) | `grep -rn "cops_csv_data_rows"` — only the definition | **Removed.** The header-only guard helper was extracted during the duplicated-lines fix but all current parsers index data rows another way. Its `2:1` hazard note was carried into the validator fix below. |
| `cops_notify_feed_label()` duplicate (`R/notification_email.R` + `R/notification_ui.R`) | two definitions, different fallbacks (`tools::toTitleCase` vs plain `gsub`); source order decided which won | **Consolidated** into a single definition in `R/notification_config.R` (map lookup guarded by `exists()`, plain de-underscore fallback — the semantics the app already resolved because `notification_ui.R` loads last). Email-only contexts lose title-casing for *unmapped* names — cosmetic edge case; mapped names unchanged. |
| `www/cops-brand.css` | 0-byte file; `grep -rn "cops-brand.css"` — `app.R` references `brand/cops-brand.css`, a different file | **Deleted.** |

### Fixed while auditing

| Item | Evidence | Action |
|---|---|---|
| `cops_inventory_read_raw()` header-only bug (`R/inventory_validator.R`) | `lines[(header_idx + 1):length(lines)]` counts DOWN (`2:1`) when the header is the last kept line — the documented fresh-install state — re-reading the header as a data row plus an NA row | Replaced with `seq_len(length(lines) - header_idx) + header_idx`, which covers both branches (no header → all lines; header-only → empty). |
| `tests/test-inventory-migrate.R` `.prev` assertion | pre-existing failure on the in-flight tree: v16 `cops_csv_sync_process()` content-compares and skips identical exports, so a no-op re-import legitimately writes no `.prev` | Moved one RU in the imported bundle so the import exercises a real-diff export; the "backup exists" coverage is preserved under the new contract. |

### Kept (verified live — not removal candidates)

| Item | Why |
|---|---|
| `cops_inventory_live_hosts()` / `cops_inventory_live_keys()` | active callers in `R/app_server.R` (~9589, 9844, 10088) and tests — the inventory edit guards. The `no_bmc` map they expose is required by that path. |
| `cops_inventory_live_by_bmc()` / `cops_inventory_live_apply()` | live-agent binding + sync/mutation reporting; called from live sync, migration and tests. |
| `cops_inventory_csv_read()` | canonical 8-column reader used by app_server, migrate dry-run, sync and tests. |
| `cops_racks_csv_import()` | the 4-column import contract; its own reader quarantines malformed rows — not a duplicate of `cops_inventory_read_raw()`. |
| `cops_inventory_read_raw()` | validator's raw parser — preserves malformed-row diagnostics by design. |
| `cops_inventory_write()` | compatibility shim; `bin/cops-inventory-import` and tests call it; routes through `cops_inventory_mutate()` when the funnel is loaded, and the direct-write fallback is exercised by minimal-source tests (`test-collection.R`). |
| `cops_email_build_*()` (all) | dispatched dynamically: `get(paste0("cops_email_build_", template))` at `R/notification_templates.R:428` — zero *static* references is expected. |
| Pre-v15/v16 branches (`user_version < 15` gate at rack_config.R, `bmc_ip_assigned` backfills, `pre-v16` fallbacks) | reachable during upgrades of older databases/files — migration code, not dead code. |
| `R/ssh.R`, `ssh_rec` in `R/collect.R`, `tests/results/email-previews/`, `bmc_ip` on inventory rows | explicitly retained by the operator (legacy agent payload name, email fixtures, infra-asset field). |

### Candidates declined for removal

| Item | Reason kept |
|---|---|
| `cops_bmc_ip_ok()` (`R/identity/identity_registry.R`) | documented canonical BMC-identity predicate; plausible external/operator API surface (bin tools source the registry directly). |
| `cops_registry_deactivate_alias()` | alias-lifecycle API that preserves history; no caller today but deliberately public. |
| `cops_registry_enrolled_names()` | docstring: "Retained for callers that need the simple enrolled-name set" — intentional compat helper. |
| `cops_identity_history()` | audit/history read API; likely operator tooling surface. |
| `cops_inventory_is_infra()` (`R/inventory_validator.R`) | documented sibling of live `cops_inventory_is_managed()` (CHANGELOG contract); API symmetry kept. |
| `cops_canonical_cluster()` (`R/inventory_validator.R`) | possible orphan of the old import pipeline, but a plausible canonicalization utility — insufficient proof. |
| `cops_notify_slurm_state()` (`R/notification_engine.R`) | documented "thin compatibility wrapper … for external callers"; referenced in `notification-system-audit.md`. |
| `www/topology/components/*.svg`, `www/brand/logos/**`, `www/brand/favicon/*-*.png` | committed "asset pack" (per `c97423e0`); zero code references but served statically and may back external links/email/future UI. |

### Verification

Full `AGENTS.md` list re-run after the pass — all green: every Rscript
test line (collection, lease, snapshot sync/history, retired assets,
clusters/jobs UI, racks workspace, rack PDU, node drawer, optimistic
merge, SEL OOB/live, BMC creds, OOB provider, generic/VNC console,
console security, migration report, rule/service-rule engine, network
tree/flow, notifications ×4, docs ×3, agent identity, inventory
live-truth + sync + migrate + edit, jobs engine, http-api, pagination,
p3-scale, capability registry, workload policy/api, startup guard, agent
host-actions/UI, SNMP collector, infra drawer, install modes, mgmt
routes, telemetry status, profile contract, bmc-assignment,
csv-sync-outbox, site config, collection inventory), all Python agent
tests, `test-fresh-node-e2e.sh` (59 passed), `node --check` on the five
listed JS files, and `bin/cops-sanity-check` (61 PASS / 5 WARN / 0 FAIL).
