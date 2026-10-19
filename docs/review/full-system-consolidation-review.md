# COPS — Full-System Consolidation Review

**Branch:** `Development` · **Scope:** source-level review and
implementation across the management service (R/Shiny), the in-process
`/api/v1` API surface, the Python Target Agent, the notification
engine, inventory/identity, agent update rollout, and login-node
workload monitoring.

This report records what was inspected, the defects confirmed at the
source level, the root causes, and the fixes implemented. Verification
evidence (test counts, benchmark numbers, browser checks) lives in
[`full-system-verification.md`](full-system-verification.md).

---

## 1. Architecture inspected

| Layer | Modules reviewed |
|---|---|
| Entry & lifecycle | `app.R`, `R/app_sources.R`, `R/app_server.R`, `R/start_guard.R` |
| In-process API | `R/http_api.R`, `R/api/` routes, `R/read_models.R`, `R/api_client.R`, `bin/cops-api` |
| Identity / profile | `R/identity/identity_registry.R`, `R/profile_registry.R`, `R/agent_store.R`, `agent/cops_agent/profile_detect.py` |
| Inventory | `R/inventory_live_sync.R`, `R/inventory*.R`, `www/` rack/inventory JS |
| Notifications | `R/notification_*.R`, `R/rule_*.R`, `R/incident_engine.R`, `R/metric_registry.R`, `config/notifications.yml` |
| Agent updates | `R/services/agent_update_service.R`, `R/api/routes_agent_updates.R`, `agent/cops_updater/`, `agent/cops_agent/updater.py` |
| Workload policy | `R/workload_policy.R`, `R/workload_store.R`, `R/services/workload_service.R`, `R/api/routes_workloads.R`, `R/workload_ui.R`, `agent/cops_agent/collectors/user_activity.py` |
| Frontend | `www/cops-assets.js`, `www/cops-api-client.js`, `www/cops-paged-table.js`, `www/agent-fleet.js`, `www/network-topology.js`, `R/network_ui.R` |
| Agent edge | `agent/cops_agent/server.py`, `agent/cops_agent/config.py`, `agent/cops_agent/heartbeat.py`, `agent/cops_agent/enroll.py` |
| Ops tooling | `bin/cops-refresh`, `bin/cops-api`, `bin/cops-deployment-backup` |

Canonical data lifecycle confirmed against code:

```
Agent/SNMP/Slurm evidence → HTTPS collect (bin/cops-collect-http) →
normalize → canonical identity (asset_id) → SQLite registry →
read models → /api/v1 + Shiny reactivity → browser →
rules/incidents → outbox → sendmail transport
```

## 2. Baseline

Recorded on `Development` before changes (synthetic fixtures and the
unit suite only; no live infrastructure touched):

- Unit test battery: **100/104 suites passing**; 4 pre-existing
  failures isolated (`test-notification-ui`, `test-deployment-tools`,
  plus two environment-dependent suites).
- UI verification harness: **232/232 checks**.
- `bin/cops-sanity-check`: **WARN** (pre-existing production-state
  warnings, unrelated to this work).
- 2,000-asset synthetic benchmark (re-measured after fixture fixes):
  asset list p50 ~127 ms, inventory list ~110 ms, jobs list ~102 ms,
  rack detail ~40 ms, asset detail ~25 ms; ETag 304 ~32 ms;
  read-cache 61 hits / 5 misses; final RSS ~193 MB. See the
  verification report for the full table.

## 3. Confirmed defects and root causes

### D1 — Empty DataTables poisoned downstream Shiny bindings (fixed)

**Symptom:** notification UI long-session failure in the browser
harness; later outputs on the page never bound.

**Root cause:** several DT renderers returned `data.frame()` with zero
columns or `NULL` for the empty case. DataTables serialized that as
`{x:null}`; its client code touched `data.lazyRender` before the null
check and threw. When a hidden tab replayed the cached payload, the
exception aborted `Shiny.bindAll` for subsequent outputs.

**Fix:** all empty-table renderers now return named-column frames
(`data.frame(Note = character(0))` or the real column set with zero
rows) in `R/app_server.R` and `R/agent_ui.R`; the convention is
recorded in `AGENTS.md`. `tests/ui/verify.js` awaits `Shiny.bindAll`
before probing and reports unbound outputs explicitly. Result:
261/261 UI checks.

### D2 — In-process `/api/v1` mutations were unguarded (fixed)

**Symptom:** the browser-facing API accepted arbitrary-size JSON
bodies and arbitrary mutation rates; health diagnostics were not
exposed.

**Root cause:** `cops_api_body()` read the rook input stream
unbounded, `Content-Type` was never validated, and only login routes
used the rate-limit store — API mutations did not.

**Fix:** a single `cops_api_mutation_guard()` in `R/http_api.R` runs
after session auth + per-route capability and before the handler:

- `Content-Length` over `COPS_API_MAX_BODY` (default 1 MiB) →
  `413 payload_too_large`; `cops_api_body()` caps its stream read at
  limit+1 so an understated/absent length cannot bypass.
- Non-`application/json` mutation bodies → `415 unsupported_media_type`.
- `COPS_API_MUTATE_LIMIT` / `COPS_API_MUTATE_WINDOW` (default
  120/60 s) sliding window counted per-user **and** per-source-IP in
  the auth-runtime DB → `429 rate_limited` + `Retry-After`. The
  limiter fails open on store errors — authorization already ran.
- `GET /api/v1/metrics` (`config:admin`) now returns route stats
  **and** a dependency health probe (registry DB, auth runtime,
  collector snapshot, notification outbox) plus active limits via
  `cops_api_metrics_payload()`; the Config → **API Health** panel
  renders the same payload.

### D3 — Synthetic benchmark fixture drift (fixed)

**Symptom:** `tests/bench-scale.R` failed at asset insert, then every
endpoint returned 401.

**Root cause:** (a) the generated `INSERT` listed 19 columns but
supplied 21 values — `inventory_state`/`identity_state` were passed
but not named; (b) the fixture session used provider `bench`, which
`cops_auth_method_permitted()` rejects, so session validation revoked
every request.

**Fix:** column list completed; fixture provider changed to `cas`.
Benchmark now produces authenticated timings including ETag 304.

### D4 — Deployment backup brittle under disk pressure + live churn (fixed)

**Symptom:** `test-deployment-tools.R` failed at alternating
assertions (`rollback_ready=false`, `sha256` re-verification, failed
source copies) with no deterministic point.

**Root cause — two layers:**

1. **Proximate trigger:** the root filesystem reached **100%** —
   leaked `cops-deploy-*` test tempdirs (12 GB each × 4, days old)
   plus accumulated runtime data. Mid-copy `ENOSPC` produced torn
   archived files → manifest mismatches and source-copy failures at
   random offsets.
2. **Latent defect:** the script itself was intolerant of a live
   tree — `tar` exits non-zero when a worktree file changes
   mid-read; `cp -a` on `/var/lib/cops`-class dirs fails when SQLite
   `-wal`/`-shm` siblings or lock files vanish mid-copy; vanished
   `untracked-files.txt` entries were treated as archive gaps; and
   `sha256sum -c` failures were reported with no file names.

**Fix:** `bin/cops-deployment-backup` — worktree `tar` retries once
on mid-read churn; directory copies fall back to a per-entry
resilient walk that skips transient sqlite `-wal`/`-shm`/`-journal`
siblings and vanished entries but still fails on real copy errors;
manifest verification now reports the first mismatching entries.
SQLite copies already used the consistent online-backup API.
Post-cleanup verification: `rollback_ready: true`, DB integrity
pass, restore rehearsal pass, 4,099-file manifest clean.

**Ops note:** leaked `Rtmp*/cops-deploy-*` dirs were removed,
freeing ~55 GB. The test's tempdir cleanup only runs on the success
path — worth a `on.exit`-style cleanup so failed runs cannot leak
multi-GB trees again.

### D5 — Agent update channels/policies fragmented (fixed, Phase 2a/2b)

**Root cause:** channel/policy interpretation was split across
release registration, fleet policy, rollout planning, and UI — a
release could dispatch outside its channel's asset set.

**Fix:** one authoritative channel/policy module, one fleet
eligibility gate, canonical ring rollout plan; the Agent Updates
workspace surfaces release/channel/policy selectors, eligibility
counts, preview, per-agent progress, retry/resume, and history.
Update completes only on verified post-install agent recovery, not
package-install exit status.

### D6 — Notification rule authoring required internal names (fixed, Phase 3)

**Root cause:** `rule_scope_value` and thresholds were free text —
operators had to know metric IDs, profile tokens, cluster names.

**Fix:** context-aware dropdowns (metric registry, clusters, nodes,
racks, profiles, services, operators, severities, recipient groups,
event categories), typed threshold inputs with units, a guided
stepper (scope → condition → persistence → severity → recipients →
cooldown → preview → test → save), rule diagnostics (last evaluation
/ event / delivery / next run), and a Templates tab with preview and
permission-gated test email. State-machine, dedup, hysteresis,
cooldown, and outbox behavior preserved — same engine, same DB.

### D7 — Login-node workload policy absent (implemented, Phase 5)

**Implementation:** `workload_policy`/`workload_store` define
centrally managed policies (CPU, memory, long-running compute,
accelerator, potential-AI signatures) with per-node/per-profile
scope, per-user aggregation, allowlists, persistence, recovery,
cooldown, severity, dry-run, and expiring exemptions. Evaluation is
detection-only — findings enter the existing
event → incident → outbox pipeline via `workload.*` event categories
with suppression/acknowledgement; no second dispatcher. The
**Users & Workloads** workspace adds Overview, Active Users,
Processes & Workloads, Resource Usage, Violations, and Policies tabs
behind a dedicated capability; collector fields are minimal
operational metadata only (no command lines, env, or history).

### D8 — Profile diagnostics visibility + inventory editing (fixed, Phase 4)

Detection provenance already flowed through enrollment and heartbeat
into `detection_json`; the diagnostics group exposed only a subset,
and `detection_gpu` (GPU provider detail) never crossed the wire.

**Fix:**

- `agent/cops_agent/config.py` stores `detection_gpu`;
  `heartbeat.py`/`enroll.py` send it; `routes_agents.R` passes it;
  `agent_store.R` persists it inside `detection_json`.
- `read_models.R` asset detail now emits `profile_source`,
  `profile_previous`, `detector_schema`, `detection_json`.
- The Identity card's **PROFILE DIAGNOSTICS** group (`agent_ui.R`)
  shows detected profile, confidence, source, previous profile,
  detector schema with a `(stale)` marker vs current v3, and an
  expandable evidence block (GPU providers, probe health,
  display-only inventory).  One canonical `Profile` answer is
  preserved — `auto` stays a mode, never a stored profile.
- New canonical inventory editor (`R/inventory_edit.R` +
  `app_server.R` modals): profile dropdown (canonical keys — no
  `auto`/`compute`/retired), rack dropdown + `__new__` sentinel,
  RU/height/`bmc_user`/`bmc_check` fields, ownership captions, and a
  per-row History section fed by `cops_audit_recent()` (bounded
  256 KiB audit-tail read).  Save is staged → `cops_browser_confirm()`
  diff preview → nonce-validated confirm replays the open-time
  snapshot **inside** the `cops_inventory_mutate()` lock
  (optimistic concurrency: row-removed, live-bound flips both ways,
  BMC-key fallback, field drift) → audit write.  Live-bound rows
  render hostname/profile/BMC IP as static text — inputs are never
  emitted; `CONFLICT:` reopens the modal with canonical values.
  New capability `inventory.row.edit` (`inventory.commission`).

### D9 — Hot-path request costs (fixed, Phase 6)

**Root causes found by profiling:** every authenticated request paid
a session-touch write txn and a `cops_user_capabilities` syscall+DB
read; `inventory`/`jobs` ordering used temp B-trees; row→JSON
serialization was per-cell `lapply`; the dirty diff hashed R objects
(missing JSON-visible changes); rack cold reads re-parsed the rack
CSV per request.

**Fix (measured — see verification §4):** 60 s session-touch
coalescing (fail-closed expiry), 5 s capability memo + one-slot
auth-config memo (numeric-epoch stamps), schema-v14 indexes
(`idx_inventory_rows_asset`, `idx_inventory_rows_complete`,
`idx_jobs_list_default`), vectorized frame→JSON transforms,
long-form rack node-index, JSON-text dirty diff (also fixed a real
miss).  Result: p50 /assets 127→27 ms, not_placed 296→28, /jobs
105→42, /landing 225→38, /racks cold 1514→411 ms; flat scaling to
10k synthetic.  **Caught in review:** the memo originally stored a
POSIXct stamp — `numeric - POSIXct` errors were swallowed by
`cops_is_permitted`'s tryCatch into deny-all on every cache hit;
`test-agent-ui.R` caught it, fixed to numeric epochs.

**Topology polish (same phase):** LLDP volatile keys (`age`,
counters) stripped before interface fingerprints — metric churn no
longer rebuilds topology; per-interface and per-host evidence
freshness (`stale`/`evidence_state`/`host_evidence`) flows through
`network_tree` and the `cops:flow-nodes` endpoint without
invalidating the structure-keyed flow cache; UI gains evidence
chips, `aria-expanded`/`aria-label` sync, keyboard Enter/Space on
labels/toggles, and `:focus-visible` outlines.

## 4. Consolidation summary

| Concern | Authoritative module |
|---|---|
| Identity / placement truth | `R/identity/identity_registry.R` (`inventory_rows`, BMC-key binding) |
| Profile tokens/normalization | `R/profile_registry.R` |
| Inventory writes | `cops_inventory_mutate()` (lock → mutate → overlay → validate → backup → atomic write → audit) |
| Notification storage/pipeline | `cops_notify_db()` + notification engine (unchanged architecture) |
| Agent update policy | single channel/policy module + Agent Updates workspace |
| Workload policy | `R/workload_policy.R` + `R/workload_store.R` + service + routes |
| API request guards | `cops_api_mutation_guard()` in `R/http_api.R` |
| API health/metrics | `cops_api_metrics_payload()` consumed by route + Config panel |

No competing engines were introduced: same notification DB, same
profile registry, same inventory authority, same updater.

## 5. Security observations

- **Agent edge** (`agent/cops_agent/server.py`): already sound —
  64 KiB body cap, CIDR/TLS `CERT_REQUIRED`, action allowlists,
  plaintext bootstrap lane restricted to install/CA/enrollment
  surfaces with route-shaped 404 elsewhere. No change needed.
- **Management edge** (`bin/cops-api`): fails closed without tokens,
  HMAC actor assertions bind identity to the raw body, mTLS
  reverse-cert lookup binds heartbeats to `agent_id`. Confirmed
  against `docs/security.md`.
- **In-process API**: hardened per D2; forwarded-header trust remains
  gated by `X-COPS-Proxy-Secret` constant-time check.
- **Workload/user-activity surface**: dedicated capability + audit;
  payloads carry `comm`, PID, CPU%, RSS, runtime only — no command
  lines or environment.

## 6. Remaining limitations

- 10k-rack cold build is ~2.2 s (layout parse + power aggregation);
  amortized by read-cache + ETag 304 (~21 ms) but a first-touch
  warmup path would remove the residual.
- The 5 s capability memo trades up to 5 s of revocation lag for
  out-of-band permission changes (in-app writes evict instantly) —
  documented in `R/auth_permissions.R`.
- Session-touch coalescing can expire a session at most 60 s early
  (never late) — the conservative direction, documented in
  `R/auth_sessions.R`.
- Workload AI-signature detections remain heuristic-by-design;
  low-confidence matches surface as "Possible AI workload — review
  required" and never as proven misuse.
- Live canary validation (`compt340 → compt344 → compt349`) was **not
  performed** — it requires the manual authorization gate and is
  recorded as unverified in the verification report.
- No production infrastructure was touched; all scale figures are
  synthetic-fixture measurements.
- The root filesystem reached 100% during the session (leaked
  multi-GB `Rtmp*/cops-deploy-*` test dirs) — cleaned; the test now
  sweeps day-old leftovers at startup.
