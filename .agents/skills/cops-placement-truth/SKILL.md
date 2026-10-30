# COPS Placement Truth

Rack placement is owned by the registry: `rack_placements` (schema v15+,
one row per placed asset) joined to `assets`. `inventory_rows` is a
transactionally rebuilt *projection* of that join — a read model, never
the authority. `racks.csv` is a controlled export/import artifact
(`hostname,KH,RU,H` — schema v16, commissioned placements only), never a
live write target. The cached `assets.inventory_state` /
`in_inventory` / `inventory_present` / `rack` / `ru` / `height` mirrors
are never authoritative.

## The bug this prevents

`assets.inventory_state`, `assets.in_inventory`,
`assets.inventory_present`, `assets.rack`, `assets.ru` are
cached/indexed derivatives. They can lag or miss the real placement.
Querying unplaced assets on the derivative alone surfaced already-placed
assets as unracked and offered them "Assign to Rack".

## Authority chain

```text
cops_inventory_mutate()  (the ONE write funnel — validation, overlap
    |                     check, lifecycle transitions, audit)
    v
rack_placements ⋈ assets  (placement truth — registry schema v16)
    |
    v
inventory_rows  (DELETE+INSERT in one transaction — readers always see
    |            the old or the new projection, never an empty table)
    |
    v
racks.csv  (atomic 4-column export of commissioned placements —
            drained through the csv_sync_events outbox so a committed
            change never leaves the file stale; operator import/export
            artifact, never authority)
    |
    v
assets.inventory_state / rack / ru / height  (cached mirrors)
```

## Live binding key

Live agent → inventory row binding uses the normalized agent-reported BMC IP
(`assets.agent_bmc_ip`, after `cops_bmc_ip_normalize()` in `R/utils.R`) —
normalized BMC binding metadata, not a transport (agent-side detection is
cache-only; in-band IPMI is purged).
Hostname, alias, FQDN, Slurm name and wildcard transforms are NEVER
live-binding keys — **except** for an agent reporting no BMC address: a
BMC-less asset binds its canonical hostname to a BMC-less record (no-BMC
identity on both sides). Placement still requires operator rack+RU — the
hostname only resolves which live agent a no-BMC record refers to.

`cops_inventory_live_sync()` (`R/inventory_live_sync.R`) writes **no CSV
rows for identity** under v16: hostname/profile/BMC facts live on
`assets` via heartbeat/enroll; sync refreshes the projection and
re-exports only when the export text changed.  There is no append pass —
an unplaced agent is simply an asset without a `rack_placements` row and
surfaces under **Not placed**.  BMC collisions stay audited
diagnostics (fail-safe, never a double-binding).

`cops_inventory_mutate()` is the only write path: it reads the canonical
frame from the registry (`cops_inventory_frame_db`), diffs the caller's
mutated frame against it, and applies placement upserts/deletes,
operator-field writes, and lifecycle transitions inside ONE transaction
(all-or-nothing — any row error rolls back).  Server hostnames are
agent-owned (a rename edit is rejected); infra hostnames rename freely.
Same-rack `[ru-height+1, ru]` span overlap is rejected by
`cops_placement_conflicts()` inside the transaction.  After commit the
projection refreshes and the CSV re-exports; export failure returns
`ok=TRUE, csv_exported=FALSE` with the honest
`placement saved; racks.csv export FAILED: …` message — audited, never
silently ignored.

## Lifecycle

`assets.lifecycle_state`: `discovered` (registered, unplaced),
`commissioned` (has a placement), `decommissioned` (never exported,
never auto-placed; only `cops_asset_recommission()` brings it back).
Legacy `retired`/`merged` markers are parked synonyms —
`COPS_ASSET_LIFECYCLE_PARKED` — excluded from the canonical frame,
export, and funnel writes.

## The one predicate

`cops_asset_placement(asset_id, con)` /
`cops_asset_is_racked(asset_id, con)` (R side) and
`cops_placement_exists_sql(a)` (SQL fragment) share ONE definition:

An asset is RACKED when a `rack_placements` row exists for its
`asset_id` (the projection's `inventory_rows.asset_id` is resolved at
refresh by `asset_id` or normalized BMC equality — never hostname for a
BMC'd asset).

`UNRACKED = live managed asset (agent_id set, not parked) AND NOT
EXISTS(rack_placements row)`. There is no identity-conflict state — BMC
collisions are audited sync diagnostics.

## State matrix

| Situation | Placement | Unracked? |
|---|---|---|
| `rack_placements` row bound to asset | RACKED | no |
| Live agent, no placement | none | yes |
| Decommissioned/retired/merged asset | cleared | no (excluded) |
| Infra asset (no agent) with placement | racked | not an agent scope row |
| Stale `inventory_state='unracked'` + placement | RACKED | no — predicate wins |

## Invariants

1. Every unplaced surface (`/api/v1/assets?placement=not_placed`,
   landing/dashboard counts, `cops_inventory_unplaced_search`, fleet
   counts) uses `cops_placement_exists_sql()` /
   `cops_asset_placement()` — no second definition.
2. Commission never offers a placed asset "Assign to Rack"; placed
   assets get EDIT LOCATION / MOVE semantics.
3. Never invent rack/RU — a blank or partial placement is unplaced, not
   a guess.  Vertical-PDU bay positions (`1.1`–`1.4`) are NOT integer
   placements — bay bindings live in `rack_pdus.csv` and never enter
   `rack_placements`.
4. `inventory_state`/rack/ru/height mirrors are written only by
   lifecycle/placement paths; readers treat them as hints.
5. racks.csv exports are deterministic (byte-identical for the same DB
   state) and atomic (temp + rename; `.prev` backup; no partial file).

## Anti-patterns

- `WHERE inventory_state = 'unracked'` as the sole unplaced predicate.
- Pickers listing assets by derivative flags instead of placement truth.
- Hostname/alias/substring/glob matching to bind placement.
- Reading racks.csv for placement truth — it is a derived export.
- Any inventory write that bypasses `cops_inventory_mutate()`.
- Showing `Assign to Rack` for an asset with a valid location.
- Reintroducing an `identity_state`/conflict gate — it is retired.

## Files to inspect

- `R/identity/identity_registry.R` — `rack_placements` schema,
  `cops_inventory_frame_db`, `cops_inventory_rows_refresh`,
  `cops_placement_conflicts`, lifecycle accessors, v16 migration
- `R/inventory_live_sync.R` — `cops_inventory_mutate` (the funnel),
  `cops_inventory_live_sync`, `cops_inventory_unplaced_search`
- `R/inventory_csv.R` — `cops_racks_csv_export` / `_import` /
  `_read`, `COPS_RACKS_CSV_COLUMNS` (the 4-column contract)
- `R/rack_config.R` — `cops_inventory_frame`/`derive`,
  `cops_load_local_racks` (DB-backed on the canonical path)
- `R/app_server.R` — Active Inventory table, `commission_open`, rack
  add/remove, `inventory_csv_warn` (export-failure notification)
- `bin/cops-inventory-migrate` — v16 migration tool (dry-run/`--apply`,
  pre-migration backup, JSON report)
- `bin/cops-inventory-reconcile` — read-only registry/CSV consistency

## Required tests

- `tests/test-rack-placements.R` — migration, overlap, lifecycle,
  import/export contract, determinism, atomicity, projection isolation.
- `tests/test-inventory-sync.R` — inventory authority regressions.
- `tests/test-inventory-live-truth.R` — BMC-key binding, no CSV appends,
  collisions, dirty-mark durability.
- `tests/test-inventory-edit.R`, `tests/test-inventory-migrate.R`.
- `tests/test-http-api.R` — `placement=not_placed` contract.
