# cops-inventory-live-truth

The inventory identity model. Read before touching `rack_placements`,
`inventory_rows`, `racks.csv`, live sync, or any inventory write path.

## The one binding key

**Normalized in-band BMC IP is the runtime agent→inventory key.**
`assets.agent_bmc_ip` after `cops_bmc_ip_normalize()` (`R/utils.R`).
Hostname, alias, FQDN, Slurm name, agent_id are display/diagnostic
fields — never binding keys.  Duplicate asset hostnames are legal data:
imports report them `ambiguous`, exports write both rows.

**No-BMC exception:** an agent reporting *no* BMC address has no BMC
identity at all — it can never match by `bmc_ip`. Such an agent binds
its unplaced record by canonical hostname, but only while BOTH the
record and the asset carry no BMC key (symmetric absence).  Hostname
never substitutes for a BMC match, never binds a BMC'd agent, and never
creates placement — rack+RU remain operator-owned.

## Placement authority (schema v16)

`rack_placements` is placement truth — one row per placed asset
(`asset_id`, `rack`, `ru`, `height`, `placed_by`, `placed_at`,
`updated_at`, `source`).  `inventory_rows` is a projection rebuilt
transactionally from `assets ⋈ rack_placements` (+ registered empty
racks from `racks`).  `racks.csv` is a controlled **export/import**
artifact — four columns `hostname,KH,RU,H`, commissioned rows
only, atomic temp+rename, deterministic order.  Nothing reads it for
placement truth.  v16 adds the `csv_sync_events` outbox: every
committed placement mutation queues an event in the same transaction,
and `cops_csv_sync_process()` drains pending/failed/stale rows
path-scoped (never finishing unrelated paths), so a committed change
cannot leave the file permanently stale; failed exports retry via
`bin/cops-inventory-reconcile --sync` / maintenance /
`GET /api/v1/inventory/csv-sync` status.

`assets.lifecycle_state`: `discovered` / `commissioned` /
`decommissioned` — with `retired`/`merged` treated as parked synonyms
(`COPS_ASSET_LIFECYCLE_PARKED`).  Parked assets are never exported,
never auto-placed, and never resurrected by a frame write; only
`cops_asset_recommission()` brings them back.

## Runtime sync (`R/inventory_live_sync.R`)

`cops_inventory_live_sync()` under v15 writes **no CSV rows and appends
nothing**: live identity (hostname/profile/bmc_ip) is stored on `assets`
by heartbeat/enroll itself, and an unplaced live agent is simply an
asset without a `rack_placements` row — the Not-placed list derives from
the placement predicate, not a file row.  Sync refreshes
`inventory_rows` and re-exports the CSV only when the export text
changed.  **BMC collisions fail safe** — two live agents claiming one
normalized BMC produce no winner: a structured
`inventory_live_bmc_collision` audit fires.  No freshest-wins, no UI
conflict workflow.

## The one write path

Every placement mutation goes through `cops_inventory_mutate()`:
lock (`<path>.update.lock`) → canonical frame from the registry
(`cops_inventory_frame_db`) → caller mutation → diff/apply inside ONE
transaction (placement upsert/delete per `asset_id`, operator field
writes, lifecycle transitions — all-or-nothing, any row error rolls
back) → `inventory_rows` refresh → outbox-drained atomic 4-column
export → audit.
Export failure returns `ok=TRUE, csv_exported=FALSE` and is surfaced
honestly (`placement saved; racks.csv export FAILED: …`).

- Server hostnames are agent-owned — a rename edit is rejected; infra
  hostnames rename freely.
- `profile`/`bmc_ip`/`bmc_user`/`bmc_check` write through to the asset.
  BMC assignment is operator-owned (`assets.bmc_ip_assigned` +
  `_at`/`_by`/`_verified_at`) — assigned via
  `POST /api/v1/assets/<asset_id>/bmc` (`asset:bmc:manage`), audited,
  conflict-checked, preserved across heartbeat/enroll; the agent-reported
  value stays on `agent_bmc_ip` and the effective read model is
  `COALESCE(assigned, agent, legacy bmc_ip)`.
- Unmatched hostnames error `unmatched` unless `create_infra=TRUE`
  (import paths), which creates a `discovered` infra asset.
- Removing a live-agent row unplaces it (discovered); removing an
  infra/agent-less row decommissions it.

`cops_inventory_write()` is a thin shim that delegates to the funnel —
never `writeLines`/`file.rename` the canonical file directly.

## Import contract

`cops_racks_csv_import(path, actor, dry_run)` accepts only the exact
4-column header; the retired 5-column file returns `reason =
"legacy_5col"`, a legacy 8-column file `"legacy_schema"`, anything else
`"bad_header"`.  Per-row checks: valid rack name, integer RU/H with
H ≤ RU, in-file overlap, duplicate hostnames, `KH<digits>`-decorated
hostnames, exactly one case-insensitive asset match (hostname or active
alias — the artifact carries no BMC field), no placement of parked
assets, and no overlap with existing placements.  Any error row aborts
the whole import — nothing is applied.

## Placement truth

`cops_placement_exists_sql()` / `cops_asset_placement()` /
`cops_asset_is_racked()` are the one predicate: a `rack_placements` row
for the asset.  `assets.inventory_state`/`rack`/`ru`/`height` are
mirrors — no active logic reads them as truth.  Vocabulary is `placed` /
`not_placed`; `scope=unracked`, `inventory_state`, `identity_state`, and
`identity_conflict` are retired.

## Edit surfaces

- **Bulk Edit**: forces a local live sync before opening; live-bound
  rows render hostname/BMC/profile read-only (per-row placement +
  credential inputs only); offline rows edit as CSV text. Typed identity
  fields for a live row are discarded server-side.
- **Export CSV** (`cfg_inv_export_csv`): canonical racks.csv content —
  the 4-column export.
- **Placement editor** (empty-RU click): searches canonical Not-placed
  assets via `cops_inventory_unplaced_search()` and places the selected
  one — no identity dropdown, no reconciliation workflow.
