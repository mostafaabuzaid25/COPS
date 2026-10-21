# COPS Placement Truth

Rack placement is determined from actual inventory placement evidence —
the normalized `inventory_rows` read model (the racks.csv projection) —
never from the cached `assets.inventory_state` derivative alone.

## The bug this prevents

`assets.inventory_state`, `assets.in_inventory`,
`assets.inventory_present`, `assets.rack`, `assets.ru` are
cached/indexed derivatives. They can lag or miss the real placement.
Querying unplaced assets on the derivative alone surfaced already-placed
assets as unracked and offered them "Assign to Rack".

## Authority chain

```text
racks.csv  (canonical inventory — operator placement + live-truth sync)
    |
    v
inventory_rows  (normalized SQLite projection — read-model authority)
    |
    v
assets.inventory_state / rack / ru  (cached derivatives — repaired by
                                      live sync, never authoritative)
```

## Live binding key

Live agent → inventory row binding uses the normalized in-band BMC IP
(`inventory_rows.bmc_ip` ≡ `assets.agent_bmc_ip` after
`cops_bmc_ip_normalize()` in `R/utils.R`). Hostname, alias, FQDN, Slurm
name and wildcard transforms are NEVER live-binding keys — **except**
for an agent reporting no BMC address: a BMC-less asset binds its
canonical hostname to a BMC-less row (no-BMC identity on both sides)
so unracked nodes become placeable inventory records. Placement still
requires operator rack+RU — the hostname only resolves which live
agent a no-BMC record refers to.

`cops_inventory_live_sync()` (`R/inventory_live_sync.R`) is the only
automatic writer: operator fields (rack/RU/height/bmc_user/bmc_check)
are never mutated; hostname/profile update to live truth; offline rows
are preserved; live agents with no BMC match are appended unplaced.
Before appending, an unmatched agent whose hostname equals a row with a
blank `bmc_ip` binds that row (live truth writes `bmc_ip`/`hostname`/
`profile`; placement stays operator-owned) — `inventory_rows.hostname`
has a UNIQUE index, so duplicate hostnames are fatal to every refresh.
Residual duplicate-hostname rows are healed in the same pass: the
live-bound row survives and inherits operator fields from the dropped
duplicate; a still-colliding append is skipped and audited.
Sync is dirty-marked (durable stamp `racks.csv.live-dirty` — it must
survive across collector processes), coalesced
(`COPS_INV_SYNC_MIN_INTERVAL`), writes only via
`cops_inventory_write()` on real content change, and audits appends,
identity updates and BMC collisions (freshest heartbeat wins).

## The one predicate

`cops_asset_placement(asset_id, con)` /
`cops_asset_is_racked(asset_id, con)` (R side) and
`cops_placement_exists_sql(a)` (SQL fragment) share ONE definition:

An asset is RACKED when an `inventory_rows` row exists with

- non-empty `rack` AND non-empty `ru`, AND
- a controlled identity link to the asset:
  - `inventory_rows.asset_id = assets.asset_id` (bound at refresh), OR
  - normalized `inventory_rows.bmc_ip = assets.agent_bmc_ip`.

`UNRACKED = live managed asset (agent_id set, not retired) AND NOT
EXISTS(valid placement)`. There is no identity-conflict state — BMC
collisions are audited sync diagnostics (schema v11 clears legacy
`identity_state='conflict'` markers).

## State matrix

| Situation | Placement | Unracked? |
|---|---|---|
| Valid row bound to asset | RACKED | no |
| Live agent, no inventory row | none | yes (sync appends a blank-placement row) |
| Live agent, row with blank rack/ru | incomplete | yes |
| Retired asset | whatever | no (excluded) |
| Inventory-only row (no agent) | racked | not an asset scope row |
| Stale `inventory_state='unracked'` + valid row | RACKED | no — predicate wins |

## Invariants

1. Every unplaced surface (`/api/v1/assets?scope=unracked`, landing /
   dashboard counts, `cops_inventory_unplaced_search`, fleet counts)
   uses `cops_placement_exists_sql()` / `cops_asset_placement()` — no
   second definition.
2. `cops_inventory_derive` / the projection bind `agent_asset_id` by
   the same normalized BMC key.
3. Commission never offers a placed asset "Assign to Rack"; placed
   assets get EDIT LOCATION / MOVE semantics.
4. Never invent rack/RU — a blank or partial placement is unplaced,
   not a guess.
5. `inventory_state` writes happen only in sync/maintenance paths;
   readers treat it as a hint.

## Anti-patterns

- `WHERE inventory_state = 'unracked'` as the sole unplaced predicate.
- Pickers listing assets by derivative flags instead of placement truth.
- Hostname/alias/substring/glob matching to bind placement.
- Showing `Assign to Rack` for an asset with a valid location.
- Reintroducing an `identity_state`/conflict gate — it is retired.

## Files to inspect

- `R/read_models.R` — `cops_placement_exists_sql`,
  `cops_asset_placement`, `cops_asset_is_racked`, `cops_assets_where`,
  `cops_inventory_state_counts`, landing/dashboard counts
- `R/inventory_live_sync.R` — `cops_inventory_live_sync`,
  `cops_inventory_live_dirty`, `cops_inventory_live_sync_maybe`,
  `cops_inventory_live_by_bmc`, `cops_inventory_unplaced_search`
- `R/identity/identity_registry.R` — projection refresh, placement
  predicate, v11 conflict-clear migration
- `R/rack_config.R` — `cops_inventory_frame`/`derive`,
  `cops_inventory_maintenance` (tick that runs `sync_maybe`)
- `R/app_server.R` — Active Inventory table (LOCATION column,
  placed/not-placed filter), `commission_open`
- `R/node_ui.R` — commission modal row search
- `www/cops-paged-table.js` — inventory row renderer (LOCATION,
  `Not placed` pill, live-agent badges)

## Required tests

- `tests/test-inventory-live-truth.R` — upsert-by-BMC, placement
  preservation, offline rows, appends, no-change no-write, collisions,
  cross-process dirty-mark durability.
- `tests/test-inventory-sync.R` — inventory authority regressions.
- `tests/test-http-api.R` — `scope=unracked` contract (fail closed).
- `tests/ui/verify.js` — LOCATION column, `Not placed` filter,
  live-appended rows, no Unracked tab, single PROFILE column.
