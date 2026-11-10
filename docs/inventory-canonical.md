# Canonical Inventory

Since schema v15 the agent registry owns rack placement; schema v16 adds
the durable `csv_sync_events` export outbox and the operator-owned BMC
assignment columns. `racks.csv` is a controlled export/import artifact —
never the live authority — and `inventory_rows` is a transactionally
rebuilt projection (read model) of the database join.

## Authority chain

```text
operator writes ──► cops_inventory_mutate()   (R/inventory_live_sync.R)
                        │  the ONE write funnel:
                        │  lock → DB frame → caller mutation →
                        │  validation + overlap → ONE transaction:
                        │  placements + csv_sync_events row
                        ▼
             rack_placements ⋈ assets         (placement truth)
                        │
                        ▼  cops_inventory_rows_refresh()
             inventory_rows                   (projection — DELETE+INSERT
                        │                      inside one transaction;
                        │                      readers see old or new,
                        │                      never empty)
                        ▼  cops_csv_sync_process() → cops_racks_csv_export()
             racks.csv  hostname,KH,RU,H      (export artifact —
                                              atomic temp+rename;
                                              failed exports stay
                                              pending/failed in the
                                              outbox for retry)
```

`assets.inventory_state`, `assets.in_inventory`,
`assets.inventory_present`, and the mirrored `assets.rack`/`ru`/`height`
are caches — written by lifecycle/placement paths, never read as truth.

## CSV sync outbox (v16)

Every committed placement mutation inserts a `csv_sync_events` row in
the same transaction, so a committed DB change can never leave the CSV
permanently stale.  `cops_csv_sync_process()` claims `pending`/`failed`
(and stale `processing`) events **for one path**, content-compares the
rendered export against the file, writes atomically only on a real diff,
and settles every claimed event (`done`/`failed` + error + attempts).
State is inspectable via `cops_csv_sync_status()` /
`GET /api/v1/inventory/csv-sync` and retryable via
`bin/cops-inventory-reconcile --sync` or `cops_inventory_maintenance()`.
Automatic drains (`allow_empty = FALSE`) never write an empty placement
set over a populated file — a torn pre-migration state defers instead;
explicit operator mutations (`allow_empty = TRUE`) may legitimately
export an empty file.

## BMC ownership (v16)

```text
assets.bmc_ip_assigned    operator-owned canonical assignment
assets.bmc_ip_assigned_at assignment timestamp
assets.bmc_ip_assigned_by assigning actor (audited)
assets.bmc_ip_verified_at agent report == assignment, last verified
assets.agent_bmc_ip       agent-reported detection (heartbeat/enroll)
assets.bmc_ip             legacy mirror — compatibility only
```

`POST /api/v1/assets/<asset_id>/bmc` (`asset:bmc:manage`) assigns or
clears the canonical address: normalized, conflict-checked against other
assignments, audited (`asset_bmc_assign`/`asset_bmc_unassign`), and
preserved across heartbeat/enrollment — heartbeats write only
`agent_bmc_ip`/`bmc_ip_source`/`bmc_ip_detected_at` and refresh
`bmc_ip_verified_at`.  A compatibility read model may display agent-reported or legacy BMC metadata.
Executable OOB routing is stricter: `cops_oob_endpoint()` uses operator assignment,
inventory BMC binding or the operator map, never `agent_bmc_ip`. Diagnostic
metadata is not authority to contact a controller.

## Placement lifecycle

```text
   enroll/heartbeat                commission / import / edit
        │                                │
        ▼                                ▼
  ┌────────────┐   rack+RU applied   ┌──────────────┐
  │ discovered │ ──────────────────► │ commissioned │
  │ (no row in │                     │ (row in      │
  │ rack_plac.)│ ◄────────────────── │ rack_plac.)  │
  └────────────┘   placement removed └──────┬───────┘
        ▲          (blank rack in edit;     │
        │          row removed for live     │ decommission /
        │          agent; deleting an       │ retire
        │          infra/agent-less row     ▼
        │          decommissions)    ┌────────────────┐
        └─────────────────────────── │ decommissioned │  (retired/merged
            cops_asset_recommission  │  parked set    │   are synonyms)
                                     └────────────────┘
              never exported, never auto-placed, never resurrected
              by a frame write
```

- `server` hostnames are agent-owned — a rename edit through the funnel
  is rejected; `infra` hostnames (switches, PDUs, KVMs) rename freely.
- Same-rack `[ru-height+1, ru]` span overlap is rejected inside the
  write transaction (`cops_placement_conflicts`).
- Vertical-PDU bay positions (`ru` `1.1`–`1.4`) are **not** integer rack
  placements. Bay bindings stay authoritative in `rack_pdus.csv` and are
  reported as `pdu_bay` by the migration tool — they never enter
  `rack_placements`.

## racks.csv contract

Header is exactly `hostname,KH,RU,H` (KH=rack, RU=top unit, H=height).
Export writes commissioned placements only, ordered by natural rack
order, RU descending, hostname — byte-identical for unchanged state.
The write is atomic (temp file + rename); the previous file is
preserved as `racks.csv.prev`.

Import (`cops_racks_csv_import()`, `bin/cops-inventory-migrate`,
bulk-save CSV paths) accepts only that header — the retired five-column
export is rejected with `legacy_5col`, a legacy 8-column file with
`legacy_schema` (convert with the migration tool), anything else with
`bad_header`.  Rows are all-or-nothing: `unmatched`, `ambiguous`
(duplicate asset hostname), decorated `KH<digits>` hostname, invalid
RU/height, or overlap errors abort the entire import.  Binding is
hostname-only — the artifact carries no BMC field.

## Migration (→ v16)

`cops_registry_migrate_v16()` (invoked by `bin/cops-inventory-migrate`
and `cops_registry_init`): adds the `csv_sync_events` table, the four
`assets.bmc_ip_*` assignment/verification columns plus assigned-BMC
indexes, backfills a pre-v16 operator `bmc_ip` into `bmc_ip_assigned`
(preserving `agent_bmc_ip` and marking matching pairs verified), and
queues a pending outbox event so a pre-v16 five-column file is rewritten
to the four-column contract on the next drain.  Idempotent — re-running
on a v16 registry is a no-op.

## Migration (v14 → v15)

`bin/cops-inventory-migrate` (dry-run by default; `--apply` writes):

1. `assets` gains `asset_kind` (`server`/`infra`), `bmc_user`,
   `bmc_check`; new table `rack_placements`.
2. Each `inventory_rows` row with non-empty rack+RU: bound rows (by
   `asset_id` or exact normalized BMC IP) become placements; rows
   binding to nothing create an `infra` asset (commissioned) — but a
   case-insensitive hostname match against an existing asset **binds**
   instead of creating a duplicate. Ambiguous matches are reported, not
   silently picked.
3. Blank-hostname rows register the rack in `racks` (empty-rack
   placeholders); `1.x` bay rows are counted as `pdu_bay`.
4. Before `--apply`, the registry is backed up to
   `<lib_dir>/migrations/agent-registry.pre-v15.sqlite`; a JSON report
   lands at `<lib_dir>/migrations/v15-placements-<ts>.json` (counts:
   placed, infra_created, unmatched, conflicts, placeholders,
   blank/unplaced, pdu_bay).
5. Idempotent — re-running on a v15 registry is a no-op; `inventory_rows`
   is rebuilt in place.

`bin/cops-inventory-reconcile` is the read-only check: CSV-only
hostnames, duplicate-name assets, infra assets never seen, stale
discovered registrations, orphaned placements, invalid foreign keys.

## Rollback

The migration is forward-only inside the registry. To roll back:

1. Stop writers (the app and any `bin/cops-*` inventory mutation).
2. Restore the pre-migration registry:
   `cp <lib_dir>/migrations/agent-registry.pre-v15.sqlite
       <lib_dir>/agent-registry.sqlite`
3. Restore the previous CSV if it was rewritten:
   `cp /etc/cops-hpc-ops/racks.csv.prev /etc/cops-hpc-ops/racks.csv`
4. Run `bin/cops-inventory-reconcile --json` and confirm
   `csv_only`/`orphaned_placements`/`invalid_fk` are empty.
