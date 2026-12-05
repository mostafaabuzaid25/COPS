# COPS Frontend Performance Report

Baseline: `efda2b61`. Evidence: `workspace-perf.js` (Playwright, fixture instance, warm navigations) + `responsive.js` + `verify.js` (278 checks, all interactions).

## Warm-render timings (fixture)

| Surface | Render | Rows | DOM nodes | Focusable | Budget |
|---|---|---|---|---|---|
| racks (revisit) | 119 ms | — | 1642 | 286 | 4 s |
| jobs | 325 ms | 0 | 1531 | 250 | 4 s |
| config | 840 ms | 0 | 1642 | 286 | 4 s |
| clusters | 846 ms | 2 | 1598 | 231 | 4 s |
| hardware_issues | 851 ms | 0 | 1512 | 232 | 4 s |
| network_topology | 1884 ms | 0 | 1629 | 244 | 4 s |

Worst long-task during navigation: **122 ms** (no blocking jank).

## Architecture choices already in place (verified in source)

- **Lazy authenticated bundle**: `COPS_ASSET_MANIFEST` + `cops-assets.js` — login page loads 4 stylesheets + theme.js only; feature CSS/JS loads post-auth (`app.R:177-190`).
- **Lazy tab bodies**: every tab but Racks is a `uiOutput` shell + `cops_tab_loading` — zero server render cost until activation (`app.R:420-460`).
- **Content-derived asset versioning**: `?v=mtime+size` — strong proxy/browser caching (`cops_asset_version`).
- **Heartbeat fast path**: `bin/cops-api` applies liveness directly (~1 ms sqlite) instead of Rscript-per-beat — fleet-scale headroom (verified in production: 287 agents, 0 backlog).
- **Inventory mutation fast path**: 643–1075x measured speedup on fixture (`test-inventory-mutation-perf.R`, HANDOVER).
- **Request-correlated busy**: `action-busy.js` (no blind 30s reset — fixed historically).
- Jobs stream, paged tables, URL state — incremental DOM updates, not full-table refreshes.

## Not measured yet

- Scale fixture (`--nodes N`) render budgets at 500/2000/10k rows — driver exists (`--nodes` seeding); not run this pass.
- Bundle byte sizes / coverage audit — not run.
