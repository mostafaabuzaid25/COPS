# Lead Review — 2026-11-01

Revision: `main @ d3620633` (snapshot SHA per work order; working set uncommitted)
Scope: source leads A–F + follow-on defects found while tracing them.

## Findings ledger

| # | Severity | Finding | Root cause | Fix | Status |
|---|----------|---------|-----------|-----|--------|
| A | High | Confirm modal lost originating-control id — `claimPending()` returned `best.id` but pending entries had no `id` key → `source_control` was `undefined`; `newestPending` reverse-lookup hack masked it | missing `id` field on pending entry | `www/action-busy.js`: store `id` in entry; `newestPending` returns `best.id` directly | FIXED |
| B | High | `cops_ds_progress(1%)` labelled "5.0%" — sliver floor mutated `pct` then formatted the label from it | measurement reused as visual floor | `R/ui_components.R`: `bar_pct` visual floor, label/fill keep true `pct` | FIXED |
| C | Medium | `tmark("total")` recorded only the last segment — every `tmark()` reset `tm0` | no fixed start anchor | `R/inventory_live_sync.R`: `ttotal()` anchored to function entry on success + failure paths | FIXED |
| D | High | Rejected mutation left committed asset — `create_infra` upsert autocommitted before the deferred `dbWithTransaction`; later CONFLICT returns orphaned the row | insert outside txn boundary | `fail()` now deletes exactly the seeded `assets` row when `created`; verified upsert writes only `assets` | FIXED |
| E | Low | RULE.md/AGENTS.md called racks.csv "the authoritative physical inventory" — contradicts v15+ DB/outbox model | stale docs | Both files updated: `rack_placements` authoritative, CSV = `hostname,KH,RU,H` export/import boundary via `csv_sync_events` | FIXED |
| F | Medium | Perf benchmark timed potential no-ops: baseline result unchecked; "all three stores" never read the CSV | missing assertions | `test-inventory-mutation-perf.R`: `expect(isTRUE(res$ok))` on baseline; reads exported `racks.csv` and asserts row truth | FIXED |
| G | High (live) | Rack badges showed `0.1 %` in dark maroon on idle nodes | `cops_metric_theme_current` fell back to `CHOICES[[1]]` (viridis/plasma → ~0% = dark purple); declared `green_red` default never reached raw `COPS_CLUSTERS_CFG` | `R/color_scheme.R`: fallback honors `cops_default_color_scheme()` — verified 0.1%→#0B5D1E, 50%→#B77900, 99%→#C62A27 | FIXED |
| H | High (live) | 12 rack slots labelled "inventory" | registry-corruption salvage misaligned `os_hostname='inventory'` on nameless stubs; frame coalesce fell through to it | Data repair: names recovered from racks.csv RU map → `inventory_name`+`canonical_hostname`; `os_hostname` junk blanked; integrity `ok` | FIXED (prod data) |
| I | Medium | `bin/cops-first-install` forced `journal_mode=WAL` ignoring `COPS_SQLITE_JOURNAL` | unconditional pragma | honors env/cops.env, same whitelist; verified all branches | FIXED (prior commit `d3620633`) |

## Verification

- Parse: all edited files clean (`Rscript --vanilla`, `node --check`).
- Tests: `test-inventory-fastpath`, `test-inventory-live-truth`, `test-busy-state`, `test-racks-workspace-ui` — **OK**.
- Live data: `integrity_check ok`; 12 slots renamed (compt269/275–277/283–285/287–289/293–294); zero `hostname='inventory'` rows.
- Synced to cops-mgm1 + cops-mgm3 (rsync); production registry repair applied on mgm1 (lease holder).

## Remaining risks / not run

- `test-inventory-mutation-perf.R` strengthened but not executed (heavy 10k fixture) — run before citing benchmark numbers.
- `node-72956ae3` (unplaced, no BMC/identity) + 4 timestamp-`asset_id` salvage rows remain flagged for operator decision.
- Full 9-tab browser matrix and perf baselines: NOT RUN this pass — surface-level evidence only for Racks (live screenshot).
- Files uncommitted in tree pending review.
