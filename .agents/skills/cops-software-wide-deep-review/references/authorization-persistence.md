# Authorization and persistence verification patterns

Reference for the canonical workflow's server-side authorization and
persistence round-trip stages. Sources: `R/auth.R`, `R/auth_sessions.R`,
`R/http_api.R`, `R/inventory_csv.R`, `R/inventory_live_sync.R`,
`R/setup_state.R`, `R/setup_wizard.R`.

## Server-side authorization — the only authorization

**UI visibility is NOT authorization.** Hidden controls, disabled
buttons, and role-shaped menus prove nothing; every check below runs
server-side.

- Role hierarchy (`R/auth.R`): `viewer(0) < operator(1) < admin(2)` via
  `cops_require_authenticated()` / `cops_require_role()` /
  `cops_guard()`. Direct Shiny input events from unauthenticated
  sessions are rejected, not merely hidden.
- Per-operation capability: `cops_capability_allowed()` does a **fresh**
  check per call — authenticated flag + real username + auth mode
  `NORMAL` + `cops_session_validate(token)` whose `username` must match
  the session's claimed user + `cops_is_authorized(user, capability)`.
  It deliberately does not trust the role cached when the WebSocket
  opened. `cops_guard_capability()` is the UI-notification wrapper.
- API routes (`R/http_api.R`): every route-table entry declares `cap`;
  dispatch resolves `cops_api_actor(req)` (X-COPS-Session header →
  `cops_session_validate`) then `cops_actor_can(actor, rt$cap)` before a
  single row is read. Services re-enforce the capability — RBAC never
  depends on the route table alone (e.g. `POST /api/v1/assets/<id>/bmc`
  declares `asset:bmc:manage`, re-checked inside the handler).
- Mutation guard (`cops_api_mutation_guard`): content-length cap → 413,
  non-`application/json` body → 415, per-key rate limit
  (`api:mutate:user:<actor>` + `api:mutate:ip:<ip>`) → 429 with
  `Retry-After`.
- **Verification requirement**: test authorization with an *unauthorized
  fixture identity* and record the actual 401/403/denied — the absence
  of a visible control is not evidence of enforcement.

## Token / session guards

- Sessions live in SQLite (`auth_sessions`); stored value is the
  SHA-256 of a 32-byte random token — the raw token never persists.
- Idle + absolute expiry per principal class; root-recovery principals
  get tighter `auth.root.*` limits. `COPS_SESSION_TOUCH_MIN_SEC = 60`
  coalesces `last_activity_at` writes without making expiry dishonest.
- `cops_auth_method_permitted()` blocks sessions outside provider
  policy (e.g. a password session for a non-local user, or CAS while
  the provider is local).
- Audit sanitizes 64-hex session ids to `sid_redacted`; audit entries
  never carry passwords, tokens, or credential values.
- Setup token: SHA-256-only storage, burn-on-complete, root-only
  reopen — see `get-started.md`.

## Atomic write + chmod + rename (the durable-write shape)

Canonical single-file pattern (`cops_setup_write`, SNMP cred store,
racks.csv export):

1. `tempfile()` **in the destination directory** (same filesystem — a
   rename across devices is not atomic),
2. write fully, `Sys.chmod(tmp, "0600")` for credential/state files,
3. `file.rename(tmp, target)` — with a verified copy+unlink fallback
   for cross-device targets; a failed copy must not report success,
4. `.prev` backup of the prior file where the contract requires
   (racks.csv export),
5. content-compare to skip no-op rewrites (no mtime churn).

Registry writes go through `DBI::dbWithTransaction`; a committed
placement mutation records a pending `csv_sync_events` row **in the
same transaction**, then `cops_csv_sync_process()` drains the export
after commit — a crashed export can never leave racks.csv permanently
stale (retried from `cops_inventory_maintenance` /
`bin/cops-inventory-reconcile --sync`).

## Cache / read-model refresh

- `inventory_rows` is a projection rebuilt transactionally from
  `assets ⋈ rack_placements` (+ registered `racks`) — a write is not
  verified until the projection and the API read reflect it.
- Failed refresh keeps last-good records and marks them **stale** with
  the original timestamp — never substitute zeros/freshness.
- API cache validators: etag seeds (`cops_etag_seed_snapshot`,
  `cops_etag_seed_jobs_scope`, `cops_etag_seed_racks`).

## Concurrency

- `cops_inventory_lock(path, timeout_s = 10)` + `on.exit` unlock;
  `PRAGMA busy_timeout = 60000` on the registry handle.
- Durable dirty-mark: `<racks>.live-dirty` stamp file survives process
  boundaries (heartbeat applied by the Python edge hot path, drained by
  `cops_inventory_maintenance` in a different process);
  `COPS_INV_SYNC_MIN_INTERVAL = 30` coalesces sync passes — unchanged
  cycles never touch the file.
- BMC-key collisions are fail-safe: multi-claimant normalized BMC keys
  produce a structured diagnostic and **no mutation** — never a
  freshest-winner pick.
- Audit is append-only JSONL; `cops_audit_recent()` reads a bounded
  tail (default 256 KiB) so a multi-GB log never loads whole-file.
