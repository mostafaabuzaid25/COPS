# COPS Deep Review — Phase 1 Baseline Inventory

Baseline measurement pass over the repository, taken 2026-10-13.
Read-only inspection + full test sweep + targeted profiling. Nothing in
this document required infrastructure changes; fixes listed as FIXED
were verified by the test named.

## Repository shape

- R/Shiny monolith (`app.R` + ~90 `R/*.R` modules; `app_server.R` ≈10.8k
  lines) — UI, in-process `/api/v1` (httpuv handler), rule/incident
  engine.
- Python Target Agent (`agent/cops_agent/`) + updater, HTTPS/mTLS on
  3835/3837.
- Bash/systemd collectors and ops tools in `bin/` (40 scripts).
- JS front-end assets in `www/` (14 files, all `node --check` clean).
- Persistence: SQLite everywhere (`agent-registry`, `auth`,
  `notifications`, `jobs`, `snapshot-history` 5.5 GB) + file snapshots
  (`merged/all.json` ~47 MB, `all.rds`, `live.rds`).
- CSS: `www/styles.css` (21 media queries) + 12 component stylesheets.

## Baseline test results

146 suite entries executed. All green after the fixes below.
Notable measured numbers: 100 fixture logins ≈ 68 ms median-equiv; p3
scale (2k assets / 100k jobs): keyset sweep 5.2 s / 40 pages,
fleet label counts 8 ms, dashboard summary 101 ms.

## Issue inventory (prioritized)

### Critical — fixed

1. **`cops_cache_content_id` un-tiered cache key → perpetual UI skeleton**
   after the two-tier snapshot deploy. Sessions hydrated `live.rds` but
   the content-id lookup missed the `|live` suffix → `snapshot_hash = ""`
   → `raw_snapshot` never populated. Fixed in `R/cache.R`; verified live
   (snapshot_loaded resumed) and committed `c3402157`.

### High

2. **Fleet telemetry freshness ceiling ≈ 17–20 min.** The 825-node
   `cops-collect-http` sweep is the transport bound; dashboards inherit
   it. Long-term fix lives in the push-ingestion design
   (database-architecture track); short-term improvement options exist
   (parallel fan-out, incremental publish).
3. **`cops_network_build()` ≈ 4.7 s** per generation per session (433
   nodes) — runs whenever the Network tab is open on publish. A live
   projection can't feed it (needs `network`/`inventory` subtrees) so it
   pays the full hydrate + build. Candidate: dirty-set-scoped rebuild or
   a server-side cached model keyed on `network_structure_id` only.
4. **`snapshot-history.sqlite` ≈ 5.5 GB in 43 days** (~220k metric rows/
   day, ~47 GB/yr trajectory) — single-file SQLite is the scaling
   ceiling. ClickHouse offload design is queued in the database track.
5. **Deployment backup copies ~6 GB per run** (2m41s measured): the
   archive includes `/var/lib/cops` (5.5 GB history DB), `/var/cache`,
   `/var/log`. Backup/restore docs should address DB dump vs. raw copy
   and retention. Also makes `test-deployment-tools.R` need >5 min —
   the suite timeout had to grow (see Fixes).

### Medium

6. **`config/auth.yml` silent precedence wart**: `collection_merged_file`
   is an absolute path that does not derive from `collection_dir`, so
   `COPS_COLLECTION_DIR` alone cannot relocate a fixture — test envs
   could hydrate the production snapshot. `COPS_COLLECTION_FILE` env now
   outranks `site.yml` (fixed in `R/cache.R`); documented convention is
   `site.yml < COPS_* env` — worth normalizing for the remaining globals.
7. **511 `error = function(e) NULL` sites** — mostly legitimate optional
   reads, but the pattern can hide write-path failures. Needs a targeted
   audit of mutation paths only (read-path NULLs are fine).
8. **`app_server.R` 10.8k-line server function** — every session pays
   full registration; maintainability + per-connection cost. Modular
   extraction is a roadmap item, not a quick fix.
9. **`merged/all.json` (~47 MB) still written every publish** for
   compatibility while internal readers prefer RDS. Verify external
   consumers before considering it optional.

### Low / hygiene

10. Test drift vs. intentional contract changes — all corrected:
    - `test-http-api.R`, `test-p3-scale.R`: session fixture used
      `auth_method="test"` — invalid under the provider-aware session
      model; switched to `cas`.
    - `test-brand-splash.R`: missing `auth_config.R`/`auth_mode.R`
      sources for `cops_auth_provider()` default.
    - `test-login-landing-performance.R`: fixture needed a
      `config/auth.yml` permitting the perf user as a local principal
      (root-only local auth is now the default); scoped `setwd` so
      later repo-relative reads still work.
    - `test-network-flow.R`, `test-network-tree.R`: migrated to
      `cops_cache_read_full()` — flow/tree analysis needs the detail
      subtrees the live projection strips.
    - `test_hardware.py`: `vm-guest` intentionally keeps the `hardware`
      collector (honest-degrade); gated surface is `ipmi`/SEL. Test now
      asserts the real contract.
    - `test_transport_retirement.py`: three legitimate OOB LANplus
      references lacked the ±2-line `oob`/`out-of-band` context marker;
      wording/comment fixes only.
11. No TODO/FIXME backlog found; no `browser()`/debug leftovers; JS
    timers are bounded and self-clearing; paged tables preserve
    scroll/selection on refresh.

### Architecture notes carried forward

- Two-tier snapshot (`live.rds` + `all.rds`) now live: hot-path hydrate
  ~0.09 s / ~26 MB vs ~1.4 s / ~244 MB full. Detail consumers use
  `cops_cache_read_full()` or `cops_node_detail_enrich()`.
- Semantic dirty set (`cops_dirty_clean`) strips volatile keys —
  timestamp-only publishes dirty 0 nodes (was 433/433).
- Agent update subsystem already implements: release gate, idempotent
  in-flight dedup, request_id replay protection, preflight, stage
  machine (QUEUED→…→VERIFYING→COMPLETED), retry chains, fleet update-all
  (gated `COPS_AGENT_UPDATE_ALL`), rollout plan endpoint. Phase 4 audits
  depth, not greenfield.

## Follow-on phases — where the evidence lives

- **Phase 2 frontend**: `docs/review/frontend-audit.md` — five real
  defects fixed (rack_view hydration race, verify-harness port
  collision, paged-table listener leak, 300px-input/grid overflow,
  admin appbar wrap) + responsive sweep `81/81` + full suite `232/232`.
- **Phase 3 backend**: `docs/review/backend-audit.md` — authz,
  pagination, concurrency, error paths audited clean; limitations
  itemized.
- **Phase 4 agent lifecycle**: `docs/review/agent-rollout-audit.md` —
  update state machine, ring rollout, reconcile and resilience
  verified end-to-end.
- **Cross-cutting**: `docs/review/verification-matrix.md` — every
  issue's severity/root-cause/fix/regression/status.
