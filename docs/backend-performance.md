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
> Agent endpoints (`/api/v1/snapshot`, `/api/v1/utilization`, …) are per-node and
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
| `GET /api/v1/metrics` | `config:admin` | per-route n/errors/mean/p50/p95/p99 + dependency health + active limits |

Capabilities map through `cops_permission_map()` / role expansion —
the same authorization the UI uses; viewing never implies mutation.

## Request limits (mutations)

`POST`/`PUT`/`PATCH`/`DELETE` routes pass a centralized guard
(`cops_api_mutation_guard`) after auth+authz, before the handler:

- `413 payload_too_large` when declared `Content-Length` exceeds
  `COPS_API_MAX_BODY` (default 1 MiB); `cops_api_body` also caps its
  read at the same limit so an understated/absent length cannot
  bypass the gate (returns a body-parse 400).
- `415 unsupported_media_type` for non-`application/json` bodies.
- `429 rate_limited` + `Retry-After` past `COPS_API_MUTATE_LIMIT`
  per `COPS_API_MUTATE_WINDOW` (default 120/60s), sliding-window
  counted per user **and** per source IP via the auth-runtime DB.
  The limiter fails open on store errors — authorization already ran.

## Instrumentation

Every response carries:

- `Server-Timing: db;dur=.., serialize;dur=.., total;dur=..`
- `X-Request-Id` — correlates slow-log lines and error bodies
- `Cache-Control: no-store`

Slow requests (`COPS_API_SLOW_MS`, default 500 ms) append JSONL to
`<registry dir>/api-slow.log`. In-process counters power
`GET /api/v1/metrics` and the Config → API Health panel: per-route
latency percentiles and error counts, `rate_limited` total, and a
`dependencies` block probing registry DB, auth-runtime DB, collector
snapshot (generation/age), and notification outbox backlog. Responses
over ~1 MB log a warning (a paginated surface should never emit them).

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
  when their mirrors go terminal.  Purge paths (clear-terminal,
  retention, journal compaction) keep terminal children while their
  parent is still non-terminal, and a parent found childless rebuilds
  its mirrors from the authoritative subsystem ledger
  (`child_resync` spec — `update_jobs`/`profile_jobs`) before rolling
  up, so a purged or lost mirror can never strand the parent.
  Fleet dispatch handlers defer their own parent's rollup
  (`cops_jobs_parent_defer`/`cops_jobs_parent_flush`): mirror writes
  during the fanout loop skip the per-write child scan, and the rollup
  is replayed per chunk boundary plus once at exit — reconcile-path
  mirrors are never deferred, so the last terminal child still seals
  the parent immediately.  Journal compaction is housekeeping and runs
  on a per-process cadence (`COPS_JOBS_JOURNAL_COMPACT_MIN_S`), not per
  write.
- **Migrated flows**: FETCH DATA (`collection.full`),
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

The three largest surfaces — Agents fleet, Active Inventory,
and Jobs history — are browser-paginated against this API.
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
  seeds 54 registry assets (unplaced/retired/cert-expiring/
  updating) and 88 jobs (fleet parent + children), then drives all
  four tables — navigation, selectize-aware filters, pagination,
  selection persistence, children rendering, overflow, contrast.

---

## P7–P9 — Lazy Node Detail, Rack-Scoped Reads, Read Cache, Dirty Sets

## P7 lazy node detail

- **Drawer tabs are load-once and compute-on-select**
  (`R/node_ui.R::cops_node_tab_specs`, `R/app_server.R`).  The drawer
  emits a `uiOutput` placeholder + skeleton per hidden tab (the selected
  tab renders in the initial payload); a server observer keyed ONLY on
  `input$node_tabs` renders a body on first selection — reacting to
  `node_data`/seq inside that observer would assign the output during
  the drawer-open flush, before the placeholder element exists
  client-side, and Shiny drops values sent to unbound ids.  Each lazy
  output is registered with `suspendWhenHidden = FALSE`, otherwise the
  inactive Bootstrap pane (display:none) suspends the render and a late
  tab-bind event can leave a permanent skeleton.  Bodies keep a
  `node_data()` dependency so a Refresh re-renders the visible tabs; a
  stale-seq guard returns NULL once the drawer has moved to a different
  node.  Hidden tabs are never calculated on open, and rendered bodies
  are cached for the drawer session.  Output ids are namespaced per
  drawer open (`node_lazy_<seq>_<slug>`), so a late flush for node A
  cannot land in node B's drawer — structural stale-response protection,
  no fetch race.  A failed tab body renders a per-tab error card with a
  Retry button (`input$node_tab_retry_<seq>_<slug>` is the render
  dependency); other tabs and the drawer shell stay alive.
- **Domain endpoints** (`R/api/routes_node_domains.R`) expose one
  telemetry domain per request for API-first consumers:
  `GET /api/v1/assets/<id>/hardware|sensors|network|storage|gpu|sel|topology|jobs|history`.
  The segment is route-whitelisted (unknown domains are 404s).  Snapshot
  domains resolve the node via `cops_resolve_node`, ride the
  generation-aware snapshot cache, and extract only the domain subtree
  through `cops_node_domain_payload`.  `jobs`/`history` hit
  `jobs.sqlite`/`node_history` with indexed, bounded queries.
- **Rack-scoped reads**:
  `GET /api/v1/racks` returns per-rack aggregates (asset count, online,
  conflicts, used/free/total RU) from one `GROUP BY` over
  `inventory_rows LEFT JOIN assets`, plus normalized draw totals
  (`power_w`, `power_servers_reporting`, `power_servers_missing`,
  `power_coverage`, `power_capacity_w`) computed by
  `cops_rack_power_aggregate()` — the SAME helper the merged Rack View
  uses, run over the layout's device list (one record per inventory
  row, so multi-U devices count once and quarantined placements never
  reach it) resolved against the active snapshot via a bulk node index
  (`resolve_key`, no per-row `cops_resolve_node` registry walk).
  Aggregation dedupes on the resolved snapshot key, so duplicate
  inventory rows claiming one physical server contribute once.
  `GET /api/v1/racks/<rack>` returns one rack's placement rows + light
  asset fields via `idx_inventory_rows_rack` — never the whole
  datacenter — with per-row power provenance (`power_w`,
  `power_state`, `power_status`).  Both derivations sit behind the
  generation-keyed read cache (`racks:list|<rev>|<gen>`,
  `racks:detail|<rack>|<rev>|<gen>`).

## P8 generation cache, ETag fast path, dirty sets

- **Read cache** (`R/read_cache.R`): bounded in-process LRU for
  deterministic read derivations.  Limits:
  `COPS_READ_CACHE_MAX_ENTRIES` (default 128, cap 1024),
  `COPS_READ_CACHE_MAX_BYTES` (default 64 MiB).  Keys carry the
  caller's generation/revision seed (`domain:<d>|<node>|<gen>`,
  `rack_summary|<gen>`) — natural invalidation: a publish makes old keys
  unreachable, no global sweep.  Never caches auth decisions, mutation
  results, or secrets.  Counters (`hit`/`miss`/`evict`/`bytes`/`entries`)
  are exposed on `GET /api/v1/metrics` under `read_cache`.
- **ETag hardening**: route entries may carry an `etag` seed function
  evaluated BEFORE the handler runs (`cops_route_etag`), so a matching
  `If-None-Match` returns 304 without building or serializing the body.
  Seeds are cheap revision reads: the merged-generation commit marker
  (`cops_snapshot_generation`) for snapshot-derived routes, a combined
  inventory revision + merged generation (`cops_etag_seed_racks`) for
  rack routes — placement comes from `inventory_rows` while draw comes
  from the snapshot, so a power-only publish MUST move the tag — and
  `COUNT/MAX(updated_at)` for job-scoped routes.
- **Dirty sets**: `cops_merge_collection()` now writes
  `merged/node_hashes.json` ({node -> {xxhash64, rack}}) and
  `merged/dirty.json` (`changed_asset_ids`, `removed_asset_ids`,
  `changed_racks`) before the `generation.json` commit marker — atomic
  publication preserved; readers only ever see a dirty set belonging to
  a fully published generation.  `cops_dirty_diff()` is the pure diff;
  a missing/corrupt hash map marks everything dirty (full-rebuild
  fallback is a property of the format).  `cops_dirty_set()` is the
  reader.
- **N+1 audit**: no read path calls `cops_registry_get_asset` per asset
  or spawns a subprocess (`Rscript`/`curl`/`cops-collect`) on a hot
  read.  `jobs(asset_id)`/`jobs(target)` indexes were added for the
  per-asset jobs endpoint (UNION ALL of two indexed lookups).

## P9 synthetic scale benchmark

`tests/bench-scale.R` (env-tunable `BENCH_ASSETS`/`BENCH_JOBS`/
`BENCH_EVENTS`/`BENCH_SNAP`; defaults 10k/100k/1M/2k) builds a throwaway
registry + jobs DB under `tempdir()` and reports p50/p95/p99 latency,
payload bytes, EXPLAIN QUERY PLAN output, RSS, read-cache counters,
dirty-diff cost, and reader latency under a concurrent writer.  No
production paths are touched.

Representative run (10k assets / 100k jobs / 1M events, 60 racks):

- Jobs page p50 ≈ 116 ms; assets page1 p50 ≈ 119 ms; inventory page1
  p50 ≈ 100 ms (was 12.8 s — `idx_assets_os_host` added: the legacy
  `os_hostname` join fallback was an unindexed nested scan);
  `/racks` p50 ≈ 77 ms warm (≈ 7 s cold on the FIRST request — the
  shared snapshot parse, amortized by the generation-keyed read cache);
  `/racks/<rack>` p50 ≈ 108 ms;
  asset detail p50 ≈ 19 ms; domain reads p50 ≈ 17–53 ms;
  events `after=` p50 ≈ 32 ms over 1M rows.
- ETag 304 path ≈ 3.3× cheaper than a warm body build (87 → 26 ms).
- Read cache: hit=30 miss=2 across the warm pass; entries bounded.
- Plans: per-asset jobs (`idx_jobs_asset`/`idx_jobs_target`), rack
  detail (`idx_inventory_rows_rack`), events-after (`idx_job_events_job`)
  all SEARCH; page ORDER BY uses a bounded temp b-tree (accepted —
  pages are LIMIT-ed).
- Reader latency stays flat while a background writer commits progress
  (WAL): jobs page p50 113 ms during concurrent writes.
- Dirty-set diff: ~150–170 ms full-hash pass at 2k snapshot nodes;
  single changed node isolates to 1 changed rack.
- RSS: 266 MB idle → 273 MB after the full 10k/100k/1M bench.

## P11 — request-path pass (same synthetic fixture, measured)

Five hot-path fixes landed together; all numbers are
`tests/bench-scale.R` p50 at 2,000 assets / 20k jobs / 60 racks
unless noted.  Every EXPLAIN now uses an index — no TEMP B-TREE
remains on the paged reads.

| Endpoint | before | after |
|---|---|---|
| `GET /assets` | 127 ms | **27 ms** |
| `GET /assets?placement=not_placed` | 296 ms | **28 ms** |
| `GET /inventory` | 111 ms | **54 ms** |
| `GET /jobs` | 105 ms | **42 ms** |
| `GET /landing` | 225 ms | **38 ms** |
| `GET /racks` | 91 ms | **75 ms** |
| `GET /racks` cold | 1,514 ms | **411 ms** |
| `GET /jobs` under a background writer | 102 ms | **28 ms** |

Scaling curve stays flat-to-mild at 500 → 2,000 → 10,000 (`/assets`
24→27→31 ms, `/landing` 50→38→69 ms, `/jobs` 24→42→24 ms).  10k-rack
cold build: **2.2 s** (was ~8.2 s before the node-index + vectorized
CSV pass).  Dirty-set incremental diff: ~412 ms@2k → ~250 ms.

Changes that produced it:

- **Session touch coalescing** (`R/auth_sessions.R`) —
  `last_activity_at` writes skip while the stored stamp is fresher
  than 60 s (`COPS_SESSION_TOUCH_MIN_SEC`); expiry still fails
  closed from the last written stamp (a skipped touch can expire a
  session ≤60 s early, never late).  Every authenticated request
  previously paid a write transaction.
- **Capability memo** (`R/auth_permissions.R`) — 5 s in-process
  memo (`COPS_CAPS_MEMO_SEC`) for `cops_user_capabilities()`;
  `cops_user_capabilities_set()` evicts on write.  Stamps stored as
  numeric epochs — `Sys.time()` objects cannot be subtracted from a
  number.
- **Auth-config memo** (`R/auth_config.R`) — one-slot memo keyed on
  (path, mtime+size, resolved site); the file is stat'ed per call so
  no TTL lag exists.
- **Indexes** (`R/identity/identity_registry.R` schema v14,
  `R/job_store.R`) — `idx_inventory_rows_asset`,
  `idx_inventory_rows_complete` (expression index for the default
  inventory sort), `idx_jobs_list_default` — the per-request jobs
  TEMP B-TREE (~9 ms@20k, ~45 ms@100k) is gone.
- **Vectorized JSON transforms** (`R/read_models.R`,
  `R/api/routes_node_domains.R`) — frame→rows conversion for
  assets/inventory/jobs/asset-jobs/job-children plus the rack
  node-index rebuilt as a long-form table + env lookup; wire shape
  unchanged (NA→null).
- **Rack config vectorization** (`R/rack_config.R`) —
  `cops_rack_text_vec()`, `cops_kind_from_profile_vec()`, hash-env
  dedup replacing `%in%` scans.
- **Dirty diff on serialized JSON** (`R/collect.R`) —
  `cops_dirty_strip_json` hashes published JSON text (volatile keys
  stripped, hash-map v2); the old R-object hash missed changes that
  were only visible in serialized output.

## Jobs ledger fixes (same pass)

- **Flicker**: `jobs_view` no longer depends on `cops_session_jobs()`;
  the table DOM is stable, KPIs/detail are separate outputs, and live
  updates arrive via the existing `cops:paged-refresh` same-cursor
  refresh — no more destroy/refetch flash per job event.
- **All columns sortable**: every visible jobs column carries a
  whitelisted server-side sort key (`COPS_JOB_SORTS` in
  `R/read_models.R`) with keyset pagination in both directions.
- **Clear job records**: `POST /api/v1/jobs/clear-terminal` purges
  terminal rows in bounded batches (`jobs:manage`, confirm overlay in
  the UI via `jobs_clear_terminal`); `POST /api/v1/jobs/<id>/delete`
  removes a single terminal record.  Active/queued/leased jobs are
  refused (409).

## Sign-in + landing fast path (P10)

The anonymous → authenticated → first-rack flow is engineered so nothing
heavy runs before it is needed.  Targets: login first paint < 300 ms after
Shiny connect (warm process), non-hash auth work < 150 ms, shell→useful
landing < 500 ms, shell→first rack page < 1 s warm, and the full ~50 MB
fleet snapshot is never on the critical path.

### Static asset versioning

`cops_asset_version(path)` (`R/cache.R`) returns a stable
`mtime:size` token (content-length fallback).  Asset URLs change only
when the file changes — the previous `format(Sys.time(), "%s")`
cache-bust made every reload re-download every asset.

### Minimal login bundle + deferred loader

`app.R` HEAD ships only what the login card needs
(`design-system.css`, `styles.css`, `theme.js`, `cops-assets.js`).
`www/cops-assets.js` reads `window.COPS_ASSET_MANIFEST`
(`cops_asset_manifest()`): the `common` bundle (app CSS + core JS)
injects after `shiny:sessioninitialized` for authenticated sessions,
tab-scoped bundles (network-topology.js, docs.js, the Config bundle
with admin-center/reports assets, …) lazy-load on `tabshown` and
idle-preload afterwards.
Anonymous sessions never download the authenticated bundles.

### Auth context — one identity pass

`cops_auth_user_context()` / `cops_auth_session_context()` /
`cops_auth_login_ctx()` (`R/auth_core.R`) consolidate Linux existence
(`getent`), groups (`id -nG`), access state and capability expansion into
a single resolution per login/restore: one `getent`, one `id`, one
auth-DB open shared by `cops_user_access_state()` (conn-aware) and
`cops_password_verify_rows()` (row-aware).  Login previously forked
`getent`/`id` twice and opened the auth DB ~5 times.  `cops_auth_login()`
keeps its legacy signature for compatibility.

### Shell-first authenticated rendering

`authenticated(TRUE)` is set only after the resolved context (username,
capabilities, role, session token) is attached; `session$onFlushed`
emits `cops:ui-ready {authenticated:TRUE}` on the first shell flush so
the splash marks `cops_authenticated_shell` and drops immediately.
Job-stream wiring, the agent-fleet module (`agent_mgmt_ready`), retired
polling, and the network model (`network_structure_id` starts `""`) are
all post-auth/lazy.

### Lazy tab bodies

Hidden `tabPanel` bodies render as `uiOutput()` placeholders
(`vms_body`, `slurm_body`, `network_body`, `docs_body`, `config_body`,
`agents_body`, `issues_body`, `jobs_body`) whose renderers `req()` the
matching `input$main_nav` — a hidden tab constructs nothing.
`config_body` also `req()`s `config:view`; notification admin and the
Reports center keep their capability gates behind the same nav gate.

### Lightweight Racks landing

`GET /api/v1/landing` (`cops_landing_summary()`, `R/read_models.R`)
aggregates registry `inventory_rows`/`assets` + job counts and reads
power/staleness via `cops_cache_read_cached()` — a cache-hit-only path
that never parses the snapshot file.  The Racks KPI strip renders from
it while `output$rack_view` shows `cops-racks-skeleton` until
`raw_snapshot` hydrates via the deferred authenticated poll; the first
hydrated paint sends `cops:first-rack-paint` (browser marks
`cops_first_rack_paint`).

### Measurement surface

Browser `performance.mark`s: `cops_html_loaded`, `cops_shiny_connected`,
`cops_login_visible`, `cops_login_submit`, `cops_authenticated_shell`,
`cops_interactive`, `cops_first_rack_paint` (see `www/login-marks.js` /
`www/cops-assets.js`).  Harness: `bin/cops-ui-verify --login` +
`tests/ui/login-landing.js` (Playwright; asserts pending submit state,
shell swap, RACKS active, skeleton→cards, session restore, request
waterfall, console/page errors; writes `login-landing-perf.json` /
`login-landing-waterfall.json`).  Architectural invariants + a 100-login
fixture benchmark live in `tests/test-login-landing-performance.R`;
10k-asset landing latency is in `tests/bench-scale.R`
(`GET /api/v1/landing`).

## Two-tier snapshot (live projection + full record)

The merged snapshot ships in two tiers, both written before the
`generation.json` commit marker so readers never see a partial publish:

- `merged/all.rds` / `merged/all.json` — the **complete** record. Read
  via `cops_cache_read_full()` (domain endpoints, rule/metric registry,
  service catalog evaluation, notification worker, Time Machine,
  mutations, the fleet-wide network model).
- `merged/live.rds` — the **hot-path projection**: each node minus the
  detail subtrees (`COPS_LIVE_STRIP_FIELDS` in `R/collect.R` — sensors,
  sdr, sel, filesystems, node_telemetry, fru, mc_info, dcmi_power, psu,
  topology, storage, hardware, os, services, inventory, network — the
  same set `cops_node_domain_payload()` and the node drawer serve).
  `cops_cache_read()` ("auto" tier) returns this for the merged path;
  every other path (Time Machine, restored snapshots) stays full-tier.
  A missing `live.rds` (pre-upgrade snapshot) falls back to the full
  companion so the app keeps working.

Measured on the 433-node fleet: full hydrate ≈1.4 s / ~244 MB object
graph vs live ≈0.09 s / ~26 MB — a ~15× cheaper hot-path hydrate and
~90% less per-session snapshot memory.  `all.rds` is written
uncompressed (`compress = FALSE`): gzip saved ~0.3 s of disk time but
the object-graph rebuild dominates.

Detail consumers get heavyweight fields back on demand:

- `cops_node_detail_enrich(node, name)` merges the stripped subtrees
  into a live node from the cached full read — used at the drawer
  `node_data` write sites so drawer tabs (services, SEL, sensors,
  inventory, hardware, network) render complete records while fleet
  views stay slim.
- `cops_api_node_lookup()` and the domain routes read the full tier
  directly; `bin/cops-notify` evaluates rules/service catalog against
  the full record (metric registry sees `sensors`/`filesystems` etc.).
- `network_model` builds the topology from `cops_cache_read_full()`
  once per generation, lazily — pages that never open Network pay
  nothing.

Cache keys are tier-aware (`<path-key>|<tier>`): a live entry can never
satisfy a full request, and `cops_cache_read_cached()`/`content_id` are
tier-parameterized.

### Semantic dirty set

`cops_dirty_diff()` now hashes `cops_dirty_clean()` output — the node
record minus `COPS_DIRTY_VOLATILE_KEYS` (collected_at, generated_at,
observed_at, recorded_at, fetched_at, updated_at, timestamp, run_id,
generation_id).  Previously the hash covered the serialized record
including timestamps, so every node was dirty every generation.
Timestamp-only publishes now produce an empty dirty set (verified:
433 → 0); a real field change marks exactly that node.

### Config precedence fix

`COPS_COLLECTION_FILE` resolution now honors `COPS_COLLECTION_FILE`
env before `site$collection_merged_file` — the documented
`site.yml < COPS_* env` order.  Test fixtures redirect the merged path
through env and can no longer hydrate the production snapshot
(previously a test-time `read_full` could pull real fleet data into
rule validation).
