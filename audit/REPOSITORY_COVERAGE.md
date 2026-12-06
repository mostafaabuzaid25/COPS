# Repository Coverage — 2026-12-06

Audit scope map at `main @ 7397e529`: which areas were inspected and
how. Scale: 187 R files (~108K LOC), 37+ agent Python files,
~8K LOC `www/` JS, 53 `bin/` scripts, 196 test files, 40 late-source
modules, 136 early-source modules.

## Load-path coverage (100% of R/)

| Load path | Files | Verified |
|---|---|---|
| `COPS_R_SOURCES` (R/app_sources.R) | 136 | all source clean — zero parse errors |
| `COPS_R_SOURCES_LATE` (app.R) | 40 | incl. AI block added by BUG-001 |
| `app_server.R` local=TRUE | 1 | 21/21 `exists()`-guarded symbols resolve |
| `bin/*` script `source()` | 46 | all live — every bin script referenced |
| lazy `exists()`-guarded `source()` | 8 report modules | CONDITIONALLY USED |
| **Orphaned R files** | **0** | |

## Frontend coverage (www/)

40 JS/CSS files — all referenced via `cops_asset_manifest()`
(common + per-tab bundles) or `tags$script(src=)`. `brand/`,
`favicon.ico`, `topology/` = static dirs. **0 orphaned assets.**

## Backend/API coverage (R/http_api.R)

- 23 mutation routes — all carry `cap` capability + mutation guard
  (413/415/429).
- Read routes — session bearer auth.
- SSE + job write routes covered by `test-http-api.R`,
  `test-jobs-engine.R`, `test-pagination.R`.

## Agent coverage (agent/cops_agent/*.py — 23 modules)

All modules reached via `from . import` / `from .x import` chains off
`cli.py`/`server.py`/`heartbeat.py`/`telemetry_push.py` — **0
unreferenced**. pytest suite 372/372 PASS.

## bin/ coverage

53 scripts — all referenced from `deploy/systemd` units, docs,
packaging, or tests. **0 unreferenced.**

## Subsystem review matrix

| Subsystem | Inspected | Result |
|---|---|---|
| Module loading / source lists | yes | BUG-001 found+fixed |
| Startup guard / fixture isolation | yes | BUG-002 found+fixed |
| Secrets / .gitignore | yes | BUG-003 found+fixed |
| Policy docs integrity | yes | BUG-004 found+fixed |
| BMC creds UI contract | yes | BUG-005 test-debt fixed |
| API authn/authz/limits | yes | clean (SEC table) |
| Cache/queue bounds | yes | clean (PERF table) |
| Dead code (R/www/bin/py) | yes | 0 confirmed dead |
| Telemetry drain/merge | yes | NOTE-001 — context-dependent lane, production OK |
| Network timeouts | yes | clean |
| SQL construction | yes | parameterized — clean |
| JS listeners/intervals | yes | clean |

## Top-level directories — classified

| Dir | Tracked | Class |
|---|---|---|
| `dev/` | 0 (gitignored `:87`) | local dev sandbox — site.yml/sqlite/racks + `run-dev.sh`; 46M untracked by design |
| `dist/` | 0 (gitignored `:62`) | build output (`cops-payload-1.0.0.tar.gz`) — ignored |
| `migration/` | 4 | tracked migration data (reachability/racks CSVs) — historical evidence |
| `cops-os/` | 66 | live subsystem — OS installer payload (build.py/debian.py/bootstrap); 0 tracked .pyc |
| `COPS_Brand_Kit_v1.1/` | 30 | tracked brand assets (tokens, PDFs, SVGs) |
| `audit/` | n | audit ledgers F1–F12 + this audit's 6 reports |
| `compt265/` | n | Nov-3 live-verification evidence (`7018fddb`) |
| `tests/ui/results/` | 71 | tracked evidence bundles (prior-release proof) |
| `packaging/` | n | release packaging incl. pinned `vendor/` blobs |

## Not fully covered (honest limits)

- `cops-os/` and `packaging/` internals were classified, not audited
  line-by-line — outside the app/agent/API execution paths.
- `renv/` lockfile deps — dependency-vulnerability scan not run
  (no scanner on box).

## Direct unit-test coverage gaps (observation — not defects)

| File | Entry functions | Coverage |
|---|---|---|
| `R/admin_infra.R` | `cops_admin_step/chip/bulk_menu` | none direct; admin surfaces exercised by browser E2E (Config sections in verify.js) |
| `R/ai_ui.R`, `R/ai_chat_ui.R` | `cops_ai_config_ui`, `cops_ai_server`, `cops_ai_assistant_server` | `tests/test-ai-wiring.R` (new, BUG-001) pins load-path only; `test-ai-provider.R` covers provider internals |
| `R/api_health_ui.R` | `.cops_health_pill/kpi/table` | none direct |

All other sourced R files have at least one direct test reference or
are covered by the 278-check browser E2E.
