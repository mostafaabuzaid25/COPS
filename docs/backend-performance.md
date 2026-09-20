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

## Request lifecycle (`R/http_api.R`)

1. `ui(req)` calls `cops_http_api(req)`; non-`/api/` paths return `NULL`
   and Shiny renders the app page as before.
2. Routes match on `PATH_INFO` regex + method. Wrong method on a matched
   path → `405`. Unknown → `404`.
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
| `GET /api/v1/jobs/<id>` | `jobs:view` | detail + sanitized 200-line `log_tail` |
| `GET /api/v1/jobs/<id>/events` | `jobs:view` | `after=<id>` resume contract |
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

## Testing

- `tests/test-pagination.R` — sweep coverage, mid-sweep insert
  stability, NULL ordering in both directions, NULL-tail continuation,
  malformed/tampered cursors, EXPLAIN QUERY PLAN index checks.
- `tests/test-http-api.R` — fall-through, 401/403/404/405, envelope and
  page contract, cursor errors → 400, ETag → 304, event resume,
  dashboard/metrics.
