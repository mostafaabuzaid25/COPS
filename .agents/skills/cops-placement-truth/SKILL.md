# COPS Placement Truth

Rack placement is determined from actual inventory placement evidence —
the normalized `inventory_rows` read model (the racks.csv projection) —
never from the cached `assets.inventory_state` derivative alone.

## The bug this prevents

`assets.inventory_state`, `assets.in_inventory`,
`assets.inventory_present`, `assets.rack`, `assets.ru` are
cached/indexed derivatives written by reconciliation. They can lag or
miss the real placement (e.g. an alias-named inventory row, a reconcile
that ran before the row existed, a failed bind). Querying Unracked on
the derivative alone surfaced already-placed assets as unracked and
offered them "Assign to Rack".

## Authority chain

```text
racks.csv  (operator-authored desired state — only admins write it)
    |
    v
inventory_rows  (normalized SQLite projection — read-model authority)
    |
    v
assets.inventory_state / rack / ru  (cached derivatives — repaired by
                                      reconciliation, never authoritative)
```

## The one predicate

`cops_asset_placement(asset_id, con)` /
`cops_asset_is_racked(asset_id, con)` (R side) and
`cops_placement_exists_sql(a)` (SQL fragment) share ONE definition:

An asset is RACKED when an `inventory_rows` row exists with

- non-empty `rack` AND non-empty `ru`, AND
- a controlled identity link to the asset:
  - `inventory_rows.asset_id = assets.asset_id` (bound at refresh by
    `cops_inventory_derive`), OR
  - `inventory_rows.hostname` matches a controlled identity name of the
    asset — `canonical_hostname`, `os_hostname`, `inventory_name`,
    `slurm_name`, `fqdn` (case-insensitive), OR
  - `inventory_rows.hostname` is an active row in `aliases` for that
    `asset_id`.

No fuzzy hostname matching, no wildcard transforms — identity resolution
goes through the registry's controlled name/alias sets only.

`UNRACKED = live managed asset (agent_id set, not retired, not
identity-conflict) AND NOT EXISTS(valid placement)`.

## State matrix

| Situation | Placement | Unracked? |
|---|---|---|
| Valid row bound to asset | RACKED | no |
| Live agent, no inventory row | none | yes |
| Live agent, row with blank rack/ru | incomplete | yes |
| Retired asset | whatever | no (excluded) |
| Inventory-only row (no agent) | racked | not an asset scope row |
| Stale `inventory_state='unracked'` + valid row | RACKED | no — predicate wins |

## Reconciliation repair

`cops_reconcile_asset_identity` consults the same placement truth: when
identity matching found no row but `cops_asset_placement()` does, the
asset is repaired to `inventory_state='racked'` with `rack`/`ru`/`height`
mirrored from the authoritative row, and the correction is audit-logged.
A valid bind with missing rack/ru stays `unracked` — placement requires
both fields, never invented values.

## Invariants

1. Every Unracked surface (`/api/v1/assets?scope=unracked`,
   `cops_unracked_choices_db`, `cops_unracked_assets`, fleet counts)
   uses `cops_placement_exists_sql()` / `cops_asset_placement()` — no
   second definition.
2. `cops_inventory_derive` binds `agent_asset_id` through the registry
   alias map so alias-named CSV rows populate `inventory_rows.asset_id`.
3. Commission never offers a placed asset "Assign to Rack"; placed
   assets get EDIT LOCATION / MOVE semantics.
4. Never invent rack/RU — a blank or partial placement is unracked, not
   a guess.
5. `inventory_state` writes happen only in reconcile/maintenance paths;
   readers treat it as a hint.

## Anti-patterns

- `WHERE inventory_state = 'unracked'` as the sole Unracked predicate.
- Pickers listing assets by derivative flags instead of placement truth.
- Silent `inventory_state` writes outside reconcile.
- Hostname substring/glob matching to bind placement.
- Showing `Assign to Rack` for an asset with a valid location.

## Files to inspect

- `R/read_models.R` — `cops_placement_exists_sql`,
  `cops_asset_placement`, `cops_asset_is_racked`, `cops_assets_where`,
  `cops_unracked_choices_db`, `cops_inventory_state_counts`
- `R/services/identity_reconcile.R` — `cops_reconcile_asset_identity`,
  `cops_unracked_assets`
- `R/rack_config.R` — `cops_inventory_derive` (agent_asset_id binding)
- `R/app_server.R` — `output$cfg_unracked_table`, `commission_open`
- `R/node_ui.R` — commission modal picker
- `www/cops-paged-table.js` — unracked row renderer (LOCATION display)

## Required tests

- `tests/test-placement-truth.R` — placed-but-stale-state excluded,
  true unracked included, alias-bound placement counts, incomplete
  rack/ru excluded, reconcile repairs derivative.
- `tests/test-identity-reconcile.R` — regressions.
- `tests/test-http-api.R` — `scope=unracked` contract.
- `tests/ui/verify.js` — placed fixture absent from Unracked; Assign to
  Rack only on true unracked; LOCATION column shows `RACK / U<ru>`.
