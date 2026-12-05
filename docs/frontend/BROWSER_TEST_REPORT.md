# COPS Browser Test Report

Harness: `bin/cops-ui-verify` mock mode — dedicated fixture Shiny on 127.0.0.1 (scratch config/DB/collection/auth; `COPS_API_BASE` pointed at a dead port so fixture clicks can't fan out to real infrastructure). Driver: Playwright 1.47 + Chromium 1134 at `/mnt/labdata/cops-work/ui-harness`. Artifacts: `/mnt/labdata/cops-work/ui-results-frontend-audit/` (screenshots + `results.json` + `browser-errors.json` per run).

## Run ledger — baseline `efda2b61`

| Run (UTC) | Driver | Result | Console/page errors | Artifacts |
|---|---|---|---|---|
| 2026-12-05 ~19:15–19:32 | `verify.js` | **278/278 PASS** | 0 raw / 0 unexpected | 23 PNGs + results.json |
| ~19:35–19:50 | `frontend-layout-audit.js` | **125/125 PASS** | 0 | 99 PNGs (all Config sections + 9 tabs × light/dark × 1440/390) |
| ~19:52 | `table-scroll-accessibility.js` | **4/4 PASS** | 0 | region/keyboard/focus-ring evidence |
| ~19:55–20:0x | `responsive.js` | **73/73 PASS** | 0 | 8 widths × all tabs |
| ~20:0x | `workspace-perf.js` | **PASS** | 0 | warm-render timings |
| ~21:0x–21:4x | `mission-control-pro.js` baseline | **707/707 PASS** | 0 | 183 captures (9 surfaces × 4 widths × 2 themes + drawers + admin sections) |
| ~21:5x | `mission-control-pro.js` after | **2177/2184** | 0 | parity diff: structure 100% preserved; 7 documented live-value dynamics |
| ~21:5x–22:0x | `mission-control-roles.js` | **163/163 PASS** | 0 | viewer/operator/root × light/dark; workload API↔DOM identity parity, reveal/masking permission flags, overflow. Harness exit 4 = `site.yml`/`agent.yml` mid-run external drift (immutability trip), checks green |
| ~22:0x | `--login` (`login-landing.js`) | **12/12 PASS** | 0 | restored session→shell 3.6s/10s, first rack paint 4.0s/15s |
| ~22:0x | `--setup` (`setup.js`) | **39/39 PASS** | 0 | wizard end-to-end: admin bootstrap→site save→READY, token burned |
| ~22:0x–22:1x | `verify.js` `--nodes 2000` | **8 FAIL + early abort** | 0 | driver scale-assumption gaps (F-010): rack-power contract/slot checks expect small-fixture ordering; FS## filler racks list first → run died at rack-power `waitForFunction` |
| ~22:2x–23:1x | `verify.js` `--nodes 2000` ×3 iterations | **270/278** | 0 | F-010 remediation series: `rack_search` host/rack fills at 8+ sites, `maint_oob` hardening, `retire`/`node342` waits, 'KH' paging-filter fix, `N of M` KPI regex, search-membership inventory proof. Residual 8: hpe001 first-call + retire modal — driver timing, interactive diag needed |
| ~22:2x | `workspace-perf.js` `--nodes 2000` | **9/12** | 0 | **P1 measured**: topology 11.3s, hardware_issues 5.8s vs 4s budget (F-008/F-009); re-run after micro-opts 11.15s — DOM-mass bound |
| ~22:3x | `workspace-perf.js` `--nodes 2000` (after micro-opts) | **9/12** | 0 | topology 11.15s — O(n²)→O(n) + batched layout reads landed, impact ~nil → virtualization required |
| ~23:0x | `workspace-perf.js` `--nodes 2000` (after lazy-mount) | **9/12** | 0 | topology 11.36s / 2500 DOM — no delta (expand-all driver flow = worst case; per-subnet server lazy-load already exists → F-008 reclassified) |
| ~22:5x–23:3x | `mission-control-network-vms.js` | **166/166 PASS** (final run) | 0 | previously unrun driver; iterate: 16→106→140→166 as F-012 reveal + F-013 capability/merged-schema fixes landed; exercises Network/VM companion workflow, user drawer, agents-fleet tables × light/dark |

## Performance measurements (fixture, warm navigation)

| Surface | Warm render | Budget | Long-task max |
|---|---|---|---|
| racks revisit | 119 ms | 4 s | 122 ms |
| jobs | 325 ms | 4 s | |
| config | 840 ms | 4 s | |
| clusters | 846 ms | 4 s | |
| hardware_issues | 851 ms | 4 s | |
| network_topology | 1884 ms | 4 s | |

## Live observation (operator-reported)

- SSH console on `compt347` failed: `ssh: Could not resolve hostname /root/.ssh/known_hosts` — fixed (single managed known_hosts path), deployed to CT 100, `cops-app` restarted.
