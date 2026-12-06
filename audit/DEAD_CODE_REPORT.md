# Dead Code Report — 2026-12-06

Pass-3 reachability analysis at `main @ 7397e529` across all load paths:
`COPS_R_SOURCES` (`R/app_sources.R`, 136 files) +
`COPS_R_SOURCES_LATE` (`app.R`, 40 files) + `app_server.R`
(`local=TRUE`) + `bin/*` script `source()` calls (46 files) + lazy
`exists()`-guarded `source()` calls.

## Method

- Enumerated 187 `R/**/*.R` files; subtracted every file reachable via
  any load path above.
- Enumerated `www/*.{js,css}`; subtracted the `cops_asset_manifest()`
  bundles (`R/cache.R` common+tabs) and direct `tags$script(src=)`
  references in `app.R`.
- Enumerated 53 `bin/cops-*` scripts; searched references across
  `deploy/systemd`, `docs/`, `packaging/`, `tests/`, `AGENTS.md`,
  `HANDOVER.md`.
- Enumerated 23 `agent/cops_agent/*.py` modules; traced `import` /
  `from . import` chains plus `pyproject.toml` entry points.
- Checked `tests/ui/results/` and top-level directories.

## Classification

### CONFIRMED DEAD — none removed

No file, module, script, or asset met the safety protocol for removal
(zero direct refs **and** zero indirect/dynamic refs). **Zero
deletions were performed** — consistent with the mandate that code
must never be removed on static zero-reference alone.

### CONDITIONALLY USED — preserved

- `R/report_analytics.R`, `R/report_data.R`, `R/report_lifecycle.R`,
  `R/report_metrics.R`, `R/report_plots.R`, `R/report_public.R`,
  `R/report_render.R`, `R/report_tables.R` — absent from both source
  lists but lazily sourced by `R/report.R:9-16` and
  `R/network_report.R:11` behind `exists()` guards, and directly by
  `tests/test-report.R`, `tests/test-snmp-pipeline.R`,
  `tests/test-network-report.R`, `tests/test-public-reports.R`.
  Reachable on every report render.
- `R/ai_provider.R`, `R/ai_context.R`, `R/ai_ui.R`, `R/ai_chat_ui.R` —
  were *unreachable* until BUG-001 wired them into
  `COPS_R_SOURCES_LATE`; now load-path members.
- `R/app_sources.R` — the loader itself (sourced by `app.R`).
- `tests/ui/results/` — 71 git-tracked evidence artifacts
  (prior-release proof bundles: `sel-publication-*`,
  `frontend-publication-*`, `documentation-flowchart-publication-*`)
  referenced only as evidence, not by code. Same class as `compt265/`.
- `compt265/` — Nov-3 live-verification evidence committed as
  `7018fddb`; zero code references; retained as evidence class.
- `audit/` — Dec 2–5 audit ledger (F1–F12) + this audit's reports.

### Working-tree artifacts (untracked — not repo debt)

- `tests/__pycache__/`, `**/*.pyc`, `bin/__pycache__/` — local bytecode
  caches; **0** tracked in `git ls-files`; already covered by ignore
  rules. No action.

### Duplicate/consolidation candidates — none confirmed removable

- `agent/cops_agent/legacy.py` holds `collect_node`/`collect_slurm`
  used by `server.py:45` and `telemetry_push.py:27` — a live
  compatibility shim, CONDITIONALLY USED, not dead.
- Vendor bundles under `packaging/vendor/` and `www/vendor/` are
  pinned distribution assets — not repo-owned dead code.

## Safety-protocol verification performed

For every candidate above: direct-reference grep, dynamic `source()` /
`exists()`-guard grep, manifest/`tags$script` reachability, systemd
ExecStart/unit reference check, test/fixture reference check, and
`git log` provenance (evidence dirs confirmed as deliberate commits).
Removal requires runtime evidence of unreachability — none qualified.
