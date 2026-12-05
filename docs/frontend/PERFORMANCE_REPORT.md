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

## Scale measurement — 2,000-node fixture (`--nodes 2000`, warm navigation)

**P1 finding — first measured budget breaches:**

| Surface | 2k render | Small-fixture render | Budget | Status |
|---|---|---|---|---|
| network_topology | **11309 ms** | 1884 ms | 4 s | **FAIL 2.8×** |
| hardware_issues | **5788 ms** | 851 ms | 4 s | **FAIL 1.4×** |
| clusters | 4011 ms | 846 ms | 4 s | FAIL marginal (+11 ms) |
| config | 896 ms | 840 ms | 4 s | PASS |
| jobs | 205 ms | 325 ms | 4 s | PASS |
| racks_revisit | 150 ms | 119 ms | 4 s | PASS |

Long tasks during nav: worst **579–721 ms** (vs 122 ms at small scale) — visible jank on topology mount.

**Opts landed (this cycle):** `applyFocus` node lookup O(n²)→O(n) via id-set; `drawConnectors` batched all layout reads before SVG writes; **cluster node rows now mount lazily on first `<details>` open** (`mountClusterRows` + `_copsNodes` stash; `applyFocus` force-mounts matches synchronously since `<details>` toggle events are queued). **Measured impact: ~nil** (11.36s / still 2500 DOM) — either the driver's settle wait forces expansion or server payload dominates; mount phases not yet instrumented.

**Analysis:** `hardware_issues` mounts **14,306 DOM nodes / 1,000 rows** as a single server-rendered HTML blob (`cops_hardware_issue_rows_html`, `issues_ui.R`) — **no pagination exists on that surface**; fix = wire the existing keyset/paged-table path. Topology needs phase instrumentation (payload vs mount vs layout) before further work. **Tracked as P1 (F-008/F-009) — not yet remediated.**

## Not measured yet

- Scale fixture renders at 500 and 10k tiers — 2k measured above.
- Bundle byte sizes / coverage audit — not run.
