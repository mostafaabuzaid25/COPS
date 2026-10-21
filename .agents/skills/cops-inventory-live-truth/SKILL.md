# cops-inventory-live-truth

The inventory identity model. Read before touching `racks.csv`,
`inventory_rows`, live sync, or any inventory write path.

## The one binding key

**Normalized in-band BMC IP is the runtime agent→inventory key.**
`assets.agent_bmc_ip` ≡ `inventory_rows.bmc_ip` after
`cops_bmc_ip_normalize()` (`R/utils.R`). Hostname, alias, FQDN, Slurm
name, agent_id are display/diagnostic fields — never binding keys.
`inventory_rows.hostname` is a **plain index** (schema v12): duplicate
hostnames are legal data and must never fail the projection.

**No-BMC exception:** an agent reporting *no* BMC address has no BMC
identity at all — it can never match by `bmc_ip`. Such an agent is
recorded and bound by canonical hostname, but only while BOTH the
inventory row and the asset carry no BMC key (symmetric absence).
Hostname never substitutes for a BMC match, never binds a BMC'd
agent, and never creates placement — rack+RU remain operator-owned.

## Runtime sync (`R/inventory_live_sync.R`)

`cops_inventory_live_sync()` is the steady-state writer, driven by the
durable dirty stamp `<racks.csv>.live-dirty` (it must survive across
collector processes) and coalesced by `COPS_INV_SYNC_MIN_INTERVAL`:

- **BMC match** → update `hostname`/`profile`/normalize `bmc_ip`;
  `rack`/`ru`/`height`/`bmc_user`/`bmc_check` are operator-owned and
  never touched.
- **No BMC match** → append a canonical Not-placed row (BMC-keyed).
- **No BMC identity** (agent reports none) → append a canonical
  Not-placed row keyed by the agent's canonical hostname. An existing
  same-named row IS the record — never duplicated.
- **Offline rows are immutable** — a row with no live claimant is
  byte/field-preserved even if its hostname equals a live agent's.
- **BMC collisions fail safe** — two live agents claiming one normalized
  BMC produce NO mutation for that key: the canonical row stands, a
  structured `inventory_live_bmc_collision` audit fires, and the
  `collided_keys` diagnostic counter increments. No freshest-wins, no
  UI conflict workflow. The same fail-safe applies to BMC-less
  hostname claims (`hostname_collisions`).

There is **no** runtime alias bind, fuzzy bind, or duplicate merge.
The no-BMC hostname binding in `cops_inventory_derive()` is the only
hostname-keyed resolution — it fills `inventory_rows.asset_id` so a
placed record racks its BMC-less agent through the normal
`asset_id` predicate.

## One-time migration

`cops_inventory_migrate_bmc_keys(path, dry_run = TRUE)` is the ONLY code
that reconciles pre-BMC-key files: hostname-binds blank-BMC rows to live
agents and merges duplicate-hostname rows (live-bound survivor inherits
blank operator fields). It is invoked manually
(`bin/cops-inventory-migrate`), never from heartbeat/refresh.

## The one write path

Every mutation of `racks.csv` goes through `cops_inventory_mutate()`:
lock (`<path>.update.lock`) → read canonical frame → caller mutation →
live-truth overlay (`cops_inventory_live_apply`) → structural
validation → `.prev` backup → atomic write (`cops_inventory_write`) →
`inventory_rows` refresh → audit. Operator saves and heartbeat syncs
serialize on the same lock — no lost updates. `cops_inventory_write` is
the persistence service; never `writeLines`/`file.rename` the canonical
file directly.

## Placement truth

`cops_placement_exists_sql()` / `cops_asset_placement()` /
`cops_asset_is_racked()` are the one predicate: non-empty rack+RU bound
through `inventory_rows.asset_id` or normalized `bmc_ip` equality.
`assets.inventory_state`/`assets.rack`/`assets.ru` are retired cache —
no active logic reads them. Vocabulary is `placed` / `not_placed`;
`scope=unracked`, `inventory_state`, `identity_state`, and
`identity_conflict` are retired.

## Edit surfaces

- **Bulk Edit**: forces a local live sync before opening; live-bound
  rows render hostname/BMC/profile read-only (per-row placement +
  credential inputs only); offline rows edit as CSV text. Typed identity
  fields for a live row are discarded server-side.
- **Export CSV** (`cfg_inv_export_csv`): canonical racks.csv content
  after a local live sync. JSON bundle remains `cfg_inv_export`.
- **Placement editor** (empty-RU click): searches canonical Not-placed
  rows via `cops_inventory_unplaced_search()` and places the selected
  row — no identity dropdown, no reconciliation workflow.
