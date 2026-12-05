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
| in progress | `mission-control-pro.js` (baseline capture) | running | — | DOM JSON + PNG per surface×theme×width |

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
