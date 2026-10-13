# COPS Deep Review — Verification Matrix (Deliverable D)

Every issue found in this audit, its severity, root cause, correction,
regression coverage, and verification status. "Verified" means the
named harness ran green on the change, not that it compiles.

| # | Sev | Component | Root cause | Correction | Regression coverage | Status |
|---|-----|-----------|-----------|------------|--------------------|--------|
| 1 | Critical | `R/cache.R` | `cops_cache_content_id` key was un-tiered; `live.rds` hydration never matched, leaving a perpetual UI skeleton | tier-suffixed cache key (`"|live"` on merged paths) | `test-collection-generation.R` + live `snapshot_loaded` resumption | **Fixed — c3402157** |
| 2 | High | `R/app_server.R` `rack_view` | `rack_paint_marked()` read+write inside the render self-invalidated, racing the in-flight output | `isolate()` the read+write | zero console/page errors on the responsive sweep + full suite | **Fixed — d3089d5b** |
| 3 | High | `bin/cops-ui-verify` | fixed default port `43838` + curl-only readiness: a stale fixture answered the probe while the spawned app died on bind | ephemeral default port; `kill -0 $APP_PID` inside the readiness loop | contaminated runs reproduced the defect; clean run on :40059 → 232/232 | **Fixed — d3089d5b** |
| 4 | Medium | `www/cops-paged-table.js` | `bindFilter` delegated `document` listeners had no unsubscribe — every `renderUI` replace leaked one per instance | per-instance jQuery namespaces + native-path `removeEventListener`; detach guard self-cleans on next event | jobs/inventory/agents filter checks in `verify.js` | **Fixed — d3089d5b** |
| 5 | Medium | `www/styles.css`, `racks.css`, `clusters.css`, `network-topology.css` | `shiny.min.css` `.shiny-input-container{width:300px}` became the intrinsic minimum of `1fr`/`auto` grid tracks; toolbars lacked `flex-wrap` | global `min-width:0;max-width:100%`; `minmax(0,1fr)` tracks; wrap rules on all flagged toolbars | `tests/ui/responsive.js` 81/81 | **Fixed — d3089d5b** |
| 6 | Medium | `www/styles.css` appbar | admin Time-Machine strip (~547px) overflowed ≤1024px viewports | wrap + `max-width:100%`; `:has()`-scoped unstick so non-admins keep the compact sticky bar | responsive.js all widths | **Fixed — d3089d5b** |
| 7 | Test | `tests/test-brand-splash.R` | missing `auth_config`/`auth_mode` sources for `cops_auth_provider()` | source them | test green | **Fixed — 8218028f** |
| 8 | Test | `tests/test-login-landing-performance.R` | password login impossible under root-only local auth | fixture `config/auth.yml` permitting the perf principal + scoped `setwd` restore | test green (~68ms median login) | **Fixed — 8218028f** |
| 9 | Test | `tests/test-network-flow.R`, `test-network-tree.R` | read live tier but need detail subtrees | migrated to `cops_cache_read_full()` | both green | **Fixed — 8218028f** |
| 10 | Test | `tests/test-http-api.R`, `test-p3-scale.R` | `auth_method="test"` invalid under provider gate | → `"cas"` | both green | **Fixed — 8218028f** |
| 11 | Test | `tests/test_hardware.py` | asserted `vm-guest` lacks `hardware`; profile deliberately keeps it (honest-degrade) | assert the real contract: `hardware` on, `sel.read`/`/api/v1/sel` off | test green | **Fixed — 8218028f** |
| 12 | Test | `tests/test_transport_retirement.py` | legitimate `oob` LANplus refs lacked the ±2-line marker the scanner requires | wording/comments only | test green | **Fixed — 8218028f** |
| 13 | Info | docs/harness | full-suite "failures" on a stale fixture were misread as app regressions | this matrix + the port fix prevent recurrence | n/a | **Closed** |

## Items audited — no defect (evidence in the per-area reports)

- REST `/api/v1` authz (fail-closed caps), uniform error envelope,
  401/403/404/405, request ids, ETag/304 cheap seeds, keyset cursors.
- SQLite: verified WAL, armed `busy_timeout`, `synchronous=NORMAL`,
  parameterized writes, contention test green.
- Jobs engine: claim/lease/reaper/cancel/retry/rollup, bounded
  backoff+jitter, per-type inflight caps, cooperative cancel.
- Agent update lifecycle: preflight → dispatch → resumable staged
  state machine → import/service/profile verification →
  heartbeat-gated COMPLETED; honest UNCONFIRMED; verified rollback.
- Ring rollout (`rollout_tick` in `cops-refresh`): canary→controller
  ordering, policy gates, stall-on-failure, bounded fan-out.
- `CopsPagedTable`/`CopsJobStream` cleanup semantics after the listener
  fix; `action-busy` 30s failsafe.

## Open items (documented, not blockers)

- ~500 `tryCatch(…NULL)` error-tolerance sites — sampled write paths
  propagate; a dedicated write-path audit is a follow-up.
- Fleet telemetry freshness ceiling (~17–20 min) — tracked on the
  push-ingestion work.
- `snapshot-history.sqlite` growth (~47GB/yr) + ~6GB backup payloads —
  capacity items.
- `update_all` fleet sweep is channel-agnostic and stays gated off;
  ring rollout is the safe path (see agent-rollout-audit).
- No operator-facing rollout pause button — cancel-between-chunks +
  release RETIRE covers the safety case.
