# Backend Performance: In-Process Read API, Cursor Pagination, Read Models

This document describes the management-app REST surface added for the
backend-performance pass (registry schema v9). It is the browser-facing
API served **in-process by the Shiny app** — not the per-node Target
Agent API.

> **Naming note — two `/api/v1/` namespaces exist:**
>
> | Surface | Served by | Port | Auth |
> |---|---|---|---|
> | App read API (this doc) | Shiny `ui(req)` handler | app origin (3838, via reverse proxy) | `X-COPS-Session` + capability |
> | Target Agent API | `cops-agent` on each node | 3835 (HTTPS/mTLS) | exporter token / mTLS |
>
> Agent endpoints (`/api/v1/snapshot`, `/api/v1/sel`, …) are per-node and
> documented in `api-migration.md`. Everything below is the app surface.

## Architecture

```
browser ── same-origin fetch ──> Shiny ui(req)
                                  ├─ /api/v1/*  → cops_http_api() → JSON httpResponse
                                  └─ anything else → normal app page (HTML)
```

- No subprocess is spawned on a read — handlers query SQLite in-process
  via DBI (`R/read_models.R`).
- Same-origin means the existing reverse-proxy/tunnel/auth deployment is
  unchanged; there is no second listener to secure.
- The agent edge (`bin/cops-api` :3836) is untouched — it serves
  enrollment/heartbeat/installer to nodes, not browsers.

> **Routing requirement — `uiPattern`**: `shinyApp()` defaults to
> `uiPattern = "^/$"`, meaning `ui(req)` is only invoked for the exact
> root path — every `/api/v1/*` request would fall through to httpuv's
> 404 (in-process tests mask this because they call `cops_http_api()`
> directly). `app.R` therefore passes
> `uiPattern = "(?:/api.*|/)"`. Session, static-resource, and WebSocket
> handlers run earlier in `joinHandlers`, so widening the pattern only
> affects paths that would otherwise 404.

## Request lifecycle (`R/http_api.R`)

1. `ui(req)` calls `cops_http_api(req)`; non-`/api/` paths return `NULL`
   and Shiny renders the app page as before.
2. Routes match on `PATH_INFO` regex + method. The dispatcher keeps
   scanning past a path match with the wrong method, so same-path pairs
   (`GET`/`POST /api/v1/jobs`, `GET /jobs/<id>` vs `POST
   /jobs/<id>/cancel`) coexist. `405` only when some route matched the
   path but none matched the method; `404` when no path matched.
3. `X-COPS-Session` resolves the actor through `cops_session_validate()`
   (the same session the SPA keeps in `localStorage.cops_session_token`).
   Missing/expired → `401`.
4. `cops_user_capabilities(actor)` is checked against the route's
   capability before any row is read → `403` when lacking.
5. `If-None-Match` is compared against the route ETag seed → `304`.
6. The handler returns `cops_api_ok()` / `cops_api_error()` responses —
   `{ok, data, page?, meta}` envelope.

Errors are structured: `{ok:false, error:{code, message}}` with codes
`unauthenticated`, `forbidden`, `not_found`, `method_not_allowed`,
`invalid_cursor`, `internal_error`. An unexpected handler error is a
JSON 500 carrying a request id — never an HTML error page.

## Cursor pagination (`R/pagination.R`)

All list endpoints accept `limit` (default 50, max 250) and `cursor`,
and return `page{limit, has_more, next_cursor}`.

- **Wire form**: `base64url(JSON values).<HMAC-SHA256 hex>` — values
  only, never SQL fragments. The signing key comes from
  `COPS_CURSOR_KEY`, else the site API token file, else the registry
  path (per-deployment). Tampered or malformed cursors fail closed as
  `400 invalid_cursor` — they never silently return page 1.
- **Keyset, not OFFSET**: the cursor holds the last row's sort values;
  the next page is `WHERE (sort > :v) OR (sort = :v AND tie > :t)`.
  Inserts mid-sweep cannot duplicate or displace rows.
- **Deterministic**: every sort ends in a unique tiebreaker
  (`asset_id`, `row_id`, `id`, `job_id`).
- **NULL-safe**: nullable sort columns are flagged per call and get an
  explicit `NULLS LAST` in both ASC and DESC. A NULL cursor position is
  marked by a sentinel in the wire form and continues inside the NULL
  tail on the tiebreaker (`col IS NULL AND id > ?`).
- **Types**: cursor values keep JSON types — numeric sort keys must not
  be stringified, because SQLite compares `INTEGER < TEXT` by type rank
  and a quoted number would corrupt the keyset.

## Routes

| Method + path | Capability | Notes |
|---|---|---|
| `GET /api/v1/assets` | `agent:read` | filters: `inventory_state`, `identity_state`, `profile`, `desired_profile`, `profile_mode`, `lifecycle_state`, `rack`, `cluster`, `online`, `q`; `sort` ∈ whitelist (`hostname`, `last_seen`, `inventory_state`, `identity_state`, `profile`, `rack`, `ru`, `lifecycle_state`), `direction=asc|desc`; ETag |
| `GET /api/v1/assets/<id>` | `agent:read` | single asset detail |
| `GET /api/v1/assets/<id>/identity-history` | `identity:read` | per-asset audit rows |
| `GET /api/v1/identity-history` | `identity:read` | global audit feed |
| `GET /api/v1/inventory` | `inventory:view` | `inventory_rows` read model; filters `rack`, `profile`, `cluster`, `state`, `q`; ETag |
| `GET /api/v1/jobs` | `jobs:view` | filters `state`, `status`, `actor`, `type`, `asset_id`, `from`, `to` |
| `POST /api/v1/jobs` | per-type `cap` | body `{type, parameters}`; `Idempotency-Key` header dedups in-flight submissions → `202` + `Location`, `200` on replay |
| `GET /api/v1/jobs/<id>` | `jobs:view` | detail + sanitized 200-line `log_tail` |
| `GET /api/v1/jobs/<id>/events` | `jobs:view` | `after=<id>` resume contract |
| `GET /api/v1/jobs/<id>/events/stream` | `jobs:view` | SSE-framed deltas (`id:`/`event:`/`data:`) + `retry:` hint within the request/response model |
| `POST /api/v1/jobs/<id>/cancel` | per-type `cap` or `jobs:manage` | cooperative cancel; `409` when already terminal |
| `POST /api/v1/jobs/<id>/retry` | per-type `cap` or `jobs:manage` | terminal jobs only → `202` + fresh linked `job_id` |
| `GET /api/v1/profile-jobs` | `agent:read` | `asset_id`, `state`, `desired_profile`, `group_id`, `from`, `to` |
| `GET /api/v1/dashboard/summary` | `dashboard:view` | fleet counts, profiles, open jobs |
| `GET /api/v1/metrics` | `config:admin` | per-route n/mean/p50/p95/p99 |

Capabilities map through `cops_permission_map()` / role expansion —
the same authorization the UI uses; viewing never implies mutation.

## Instrumentation

Every response carries:

- `Server-Timing: db;dur=.., serialize;dur=.., total;dur=..`
- `X-Request-Id` — correlates slow-log lines and error bodies
- `Cache-Control: no-store`

Slow requests (`COPS_API_SLOW_MS`, default 500 ms) append JSONL to
`<registry dir>/api-slow.log`. In-process counters power
`GET /api/v1/metrics`. Responses over ~1 MB log a warning (a paginated
surface should never emit them).

## `inventory_rows` read model (schema v9)

`racks.csv` remains the operator-authored desired state. `inventory_rows`
is its indexed SQLite projection — one row per CSV row, stamped with
`source_revision` = the file's sha256.

- **Refresh-on-read**: handlers call `cops_inventory_rows_refresh()`;
  when `file.mtime:size` is unchanged the revision check is a no-op.
- **Refresh-on-write**: `cops_inventory_write()` and
  `cops_inventory_identity_commit()` kick a refresh after their atomic
  rename (guarded — collectors that don't source `read_models.R` skip).
- Physical placement in this table is still read-through of the CSV —
  the API never writes placement.

## `job_events` (jobs store)

Append-only per-job event stream: `cops_job_event(job_id, type, stage,
message, payload)` inserts a sanitized row (`cops_job_sanitize` runs on
message and payload JSON — secrets never enter the stream). Consumers
resume with `GET .../events?after=<id>` — the monotonic rowid is the
SQL-side equivalent of `Last-Event-ID`. Shiny WebSocket push remains
the live-progress path for the SPA; the REST endpoint serves polling
and API clients.

## Job engine (`R/jobs/`, `bin/cops-jobs-worker`)

Long-running operator actions never run inside the Shiny event loop.
`cops_job_submit()` validates + inserts a `queued` row and kicks
`bin/cops-jobs-worker` — a detached R process that is the only executor
for engine handlers.

- **Claim**: `BEGIN IMMEDIATE` + per-type `inflight` caps
  (`COPS_*_MAX_INFLIGHT` tuning knobs, same convention as `R/collect.R`).
  Only rows with a registered `job_type` are claimable — legacy journal
  and mirror rows stay invisible to the worker.
- **Lease**: the worker owns `worker_id`/`worker_pid`/`lease_until` and
  heartbeats between chunks (`COPS_JOB_LEASE_SEC`,
  `COPS_JOB_HEARTBEAT_SEC`). Stale leases are reaped; resumable jobs
  requeue with bounded backoff (`attempt`/`max_attempts`,
  `next_attempt_at`).
- **Canonical states**: `queued`, `running`, `waiting`, `cancelling`,
  `completed`, `completed_with_errors`, `failed`, `cancelled`,
  `interrupted` — mapped onto the legacy UI `status` vocabulary by
  `cops_job_engine_status()`. `waiting` is explicit (e.g. a parent whose
  children are still verifying), never a false failure; it releases the
  lease until reconciliation seals the row.
- **Parent/child**: child transitions recompute the parent rollup in the
  same transaction; journal-mirrored children (`profile_jobs`,
  `update_jobs`) call the parent-refresh hook so waiting parents seal
  when their mirrors go terminal.
- **Migrated flows**: FETCH DATA (`collection.full`), Sync live agents
  (`identity.reconcile`, chunked + batched CSV commits),
  profile batch (`profile.batch` → per-asset mirror children), and
  fleet Update All (`agent.update_all` → per-asset `agent.update`
  children) all submit through the engine.
- **Browser delivery**: `www/cops-job-stream.js` subscribes over the
  authenticated Shiny WebSocket first (`cops_job_stream_sub`), falls
  back to `api/v1/jobs/<id>/events?after=` polling, and understands the
  SSE framing of `/events/stream`. Relative `api/v1/...` paths keep
  reverse-proxy sub-path deployments working.
- **Retention**: bounded-batch deletes
  (`COPS_JOBS_RETENTION_DAYS`, `COPS_JOB_EVENTS_RETENTION_DAYS`,
  `COPS_JOB_RETENTION_BATCH`) — never an auto-VACUUM.

## Browser-paginated fleet tables (schema v10)

The four largest surfaces — Agents fleet, Active Inventory, Unracked
Assets, and Jobs history — are browser-paginated against this API.
The server emits a container plus a JS config (`renderUI`); the
browser owns pagination.

- `www/cops-api-client.js` — session header
  (`X-COPS-Session` from `localStorage.cops_session_token`), query
  serialization, `{ok,data,page,meta}` unwrap, `AbortController`
  generation guard (a superseded fetch can never overwrite newer
  page state), `ETag`/`If-None-Match` → 304 reuse.
- `www/cops-paged-table.js` — shared controller: cursor stack with
  Prev/Next, footer (row count + page indicator), loading/error
  chrome, per-table row renderers, selection that survives page
  navigation and same-cursor revalidation, and same-cursor polling
  while visible job rows are in active states.
- **Filter binding**: external Shiny filter inputs bind through
  **jQuery-delegated** handlers on `document`. Two reasons:
  selectize (`selectInput`) drives changes via
  `$input.trigger('change')` — a jQuery-only event that a native
  `addEventListener` never observes — and delegation keeps working
  when `renderUI` replaces the input element.
- **Server-side surface** (`R/read_models.R`, `R/job_store.R`):
  - `assets`: `scope=all|unracked`, `state` (SQL port of
    `cops_agent_status_label` precedence including the Unplaced/RIP
    overlays — the label is materialized in a subquery so `state`
    both filters and sorts), `profile`, `q`, `identity`, `update`,
    `rack`, whitelisted sorts.
  - `inventory`: `record=all|incomplete_only|complete_first`,
    `profile`, `q`, `agent`, whitelisted sorts; natural-hostname
    ordering uses the materialized `hostname_nat` key column
    (zero-padded digit runs, written at refresh; registry schema
    v10 adds `hostname_nat`/`bmc_user`/`bmc_check` +
    `idx_inventory_rows_nat`).
  - `jobs`: `q` (id/type/stage/message), `state`, `type`,
    `parent`, whitelisted sorts; children resolve through an
    indexed `parent_job_id` query (bounded); detail and event
    routes require `jobs:details`.
  - KPI strips are SQL aggregates (`GROUP BY`/`COUNT`) — never
    page-derived counts.
- **Bounded lookups**: commission picker, batch-apply preview, and
  pending-asset helpers use indexed `IN ()`/LIMIT queries instead
  of fleet-frame scans.
- **Layout containment**: `.cops-asset-shell` is a
  `minmax(0, 1fr)` grid with `min-width: 0` on grid/tab children —
  the intentionally wide table scrolls inside `.cops-paged-wrap`
  (`overflow-x: auto`) without inflating the page. Job children use
  the distinct `cops-job-children-table` class.

Scale fixture (`tests/test-p3-scale.R`): 2,000 assets + 100,000
jobs — full keyset sweeps return exactly the seeded sets, page
payloads stay bounded, and fleet aggregates (label counts, job
status counts, dashboard summary) answer in tens of milliseconds.

## Testing

- `tests/test-pagination.R` — sweep coverage, mid-sweep insert
  stability, NULL ordering in both directions, NULL-tail continuation,
  malformed/tampered cursors, EXPLAIN QUERY PLAN index checks.
- `tests/test-http-api.R` — fall-through, 401/403/404/405, envelope and
  page contract, cursor errors → 400, ETag → 304, event resume,
  dashboard/metrics, plus the P3 filter surface (assets
  scope/state/q, inventory record/agent, jobs q/state/type/parent,
  children) and the job write surface (submit → `202` + `Location`,
  idempotent replay → `200`, cancel → `200`/`409`, retry → `202`,
  SSE `/events/stream` framing).
- `tests/test-jobs-engine.R` — submit/claim/lease/reaper/cancel/retry,
  parent rollup from children, resumable requeue with bounded backoff,
  in-flight idempotency dedup, chunk checkpoint resume.
- `tests/test-p3-scale.R` — synthetic 2,000-asset/100,000-job
  benchmark: exact cursor sweeps, bounded pages, aggregate timings.
- `tests/ui/verify.js` + `tests/ui/seed.R` — real-browser fixture:
  seeds 54 registry assets (unracked/conflict/retired/cert-expiring/
  updating) and 88 jobs (fleet parent + children), then drives all
  four tables — navigation, selectize-aware filters, pagination,
  selection persistence, children rendering, overflow, contrast.
