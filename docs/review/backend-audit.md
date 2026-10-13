# COPS Deep Review — Backend Audit (Phase 3 / Deliverable B)

Read of the backend surfaces on 2026-10-13: `R/http_api.R` (REST
`/api/v1`), `R/api/*` (internal dispatch), `R/identity/identity_registry.R`
(registry + schema), `R/job_store.R` + `R/jobs/*` (job engine),
`R/services/*`, `R/read_models.R`, SQLite layer in `R/utils.R`.

## Verified sound (evidence, not inspection alone)

**API contracts**
- Per-route capability table in `cops_api_routes()` is enforced before
  the handler (`cops_actor_can`), fail-closed: no session → 401,
  missing capability → 403, path mismatch → 404, method mismatch →
  405. `cops_api_actor` validates the session token server-side;
  capabilities come from `cops_user_capabilities`, never the request.
- Error envelope is uniform `{ok, error:{code,message}}` with a
  `request_id`; unexpected handler errors become JSON 500 with the id
  (no stack, no credentials); `cops_invalid_cursor` maps to a clean
  400.
- Pagination is keyset + HMAC-signed cursors, clamped at 250 rows;
  `test-pagination.R` + `test-p3-scale.R` green (100k-job sweep
  5.2s/40 pages measured in Phase 1).
- ETag/304 uses cheap revision seeds (`COUNT(*)`/`MAX(updated_at)`,
  generation marker) — never serializes the payload to decide.

**Data integrity / concurrency**
- `cops_sqlite_open()` arms `busy_timeout` before any other statement,
  sets `synchronous=NORMAL`, requests WAL and **re-reads the pragma to
  prove it took effect** — refuses to run degraded.
- All writes go through parameterized `cops_registry_exec`/`dbExecute`;
  no string interpolation into SQL values anywhere on the audited
  paths. Errors propagate (no `tryCatch(...NULL)` on the write calls
  audited).
- Job engine: claim via `UPDATE … WHERE state='queued'` lease, stale
  lease reaper marks `interrupted` or requeues, parent rollup refreshes
  when the last child lands, cancel is cooperative between chunks,
  `resumable` jobs survive backend restart.

**Authn/authz**
- Auth is provider-driven (CAS default), local password is root-only
  recovery, sessions are provider-aware and revoked on provider change.
- Server-side `cops_guard_capability` on every mutating observeEvent;
  the REST surface enforces its own `cap` table — UI-hidden controls
  cannot be reached by direct API call.

## Findings — no defect, documented as design

- `curl -k` on wheel/manifest fetch inside the updater stager: package
  integrity is proven by RECORD-hash inspection + release-manifest
  sha256 when fetchable; authenticity is carried by the mTLS/management
  edge channel, and `docs/` is explicit that site TLS is upstream-owned.
- `cops_cache_read` live tier deliberately follows the Time-Machine
  pointer; mutation paths must use `cops_cache_read_live` (enforced by
  convention + tests).
- `update_jobs.state NOT IN (terminal)` reconcile scan is bounded by
  `max_assets=32` + 120s budget — the table is small (retention-bounded
  journal), so no extra index is warranted yet.

## Remaining limitations / follow-ups

1. `app_server.R` scale (~10.8k lines) — refactor risk only.
2. ~500 `tryCatch(error=function(e) NULL)` sites across `R/` are mostly
   read-path tolerance; a write-path audit is queued as low priority —
   sampled mutation paths propagate correctly.
3. `collection_merged_file` resolves independently of `collection_dir`
   in `site.yml` precedence — wart, documented in baseline inventory.
4. Fleet telemetry freshness ceiling ~17–20 min — transport bound of
   the collect sweep; push-ingestion design is the tracked fix.
5. `snapshot-history.sqlite` ~47GB/yr trajectory and ~6GB deployment
   backups — capacity items, tracked in the database-architecture work.

## Regression coverage already in tree

`test-http-api.R` (route contract + write routes + SSE),
`test-pagination.R`, `test-p3-scale.R`, `test-jobs-engine.R`,
`test-job-store-contention.R`, `test-inventory-live-truth.R`,
`test-collection-generation.R`, `test-agent-update-flow.R`,
`test-app-authorization.R`, `test-capability-scope.R` — all green in
the 146-entry baseline sweep.
