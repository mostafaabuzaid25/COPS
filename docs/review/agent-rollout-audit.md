# COPS Deep Review — Agent Update & Rollout (Phase 4 / Deliverable C)

Audit of the full lifecycle on 2026-10-13: backend service
(`R/services/agent_update_service.R`, `R/agent_store.R`), engine
handlers (`R/jobs/handlers.R`, `R/jobs/engine.R`), node side
(`agent/cops_updater/` — `stager.py`, `jobs.py`, `pkg_integrity.py`),
agent client (`agent/cops_agent/updater.py`, `heartbeat.py`),
orchestration (`bin/cops-collect rollout-tick`, `bin/cops-refresh`).

## Architecture as-found

```
operator | rollout_tick (every cops-refresh cycle)
   |
   v
update_jobs (registry DB)  -- persistent, survives restarts
   |
   v
cops_svc_agent_update  -- version gate + release gate + in-flight dedup
   + preflight (route/TLS/trust probed over every verified endpoint)
   |
   v   mTLS POST /api/update-agent  (node cops-updater :3837)
cops_updater.stager  -- persistent per-request job record, resumable
   STAGING -> PACKAGE_VALIDATING -> EXISTING_INSTALL_CHECK
     -> ALREADY_CURRENT | INSTALLING | REPAIRING
     -> IMPORT_VERIFYING -> DISTINFO_RECONCILING
     -> RESTARTING -> SERVICE_VERIFYING
     -> PROFILE_STATE_RESET -> PROFILE_DETECTING -> PROFILE_RECONCILING
     -> HEARTBEAT_WAITING -> COMPLETED
   |
   v   heartbeat carries version + agent_uptime_s + fingerprint
backend reconcile (per collect tick + per UI status poll)
   beat_after_dispatch AND version_match -> COMPLETED
   still-old-version past grace          -> FAILED(VERSION_MISMATCH)
   dark past offline threshold           -> UNCONFIRMED
```

## Verified properties (spec §4.1–4.5)

- **Version discovery/reporting**: `installed_version`, `desired_version`,
  `update_channel`, `update_policy` on every asset row; version
  equality is packaging-era-safe (`1.1.0-0.devN` ≡ `1.1.0.devN`).
- **Compatibility/eligibility**: `cops_agent_update_resolve_version`
  gates "latest"→exact wheel + `AVAILABLE` release state; RETIRED
  releases are refused even when a wheel exists.
- **Artifact integrity**: wheel `inspect_wheel` (RECORD hashes,
  required modules) is mandatory; release-manifest sha256 match is
  enforced when fetchable (`package_hash_mismatch` terminal);
  integrity is verified *before* install, never after failure.
- **Audit trail**: `update_jobs` row + journal mirror + bootstrap
  tokens are hash-only single-use; retry creates a new attempt on the
  same `parent_id` chain — full lineage.
- **Completion semantics** (spec: "a download or restart alone must
  never count"): COMPLETED requires a heartbeat *after* dispatch
  carrying the exact desired version; `agent_uptime_s < job_age` is the
  restart proof. No updater record + silent agent → waits to the
  offline threshold → `UNCONFIRMED`, never silent-success.
- **Idempotency / no concurrent conflicting updates**: identical
  in-flight update returns the existing job; engine `inflight` caps
  bound per-type concurrency; `agent.update` is `cancellable=FALSE`
  (mid-flight pip is not safely interruptible) while `update_all` is
  cooperatively cancellable *between* chunks.
- **Rollback**: `pkg_integrity.backup_installation` snapshots before
  install; restore runs only when the backup itself verifies healthy —
  `REPAIR_FAILED` is the honest outcome when it can't.
- **Resilience**: bounded backoff+jitter for retries
  (`2/5/10/20s + 25%`), retryable-vs-semantic classifier, reconcile is
  capped (32 assets / 120s per tick, FIFO — no starvation), dead-agent
  connect cost is bounded.
- **Fleet sweep safety**: `agent.update_all` is feature-gated OFF by
  default (`COPS_AGENT_UPDATE_ALL=1` to enable); in-flight dedup
  returns the live group rather than forking; a dead worker seals the
  parent `failed` — never silently lost.

## Controlled rollout (spec §4.3)

`cops_agent_rollout_plan` + `cops_agent_rollout_tick` (invoked by
`cops-refresh` every cycle) implement ring deployment:
`ring0 generic → ring1 canary compute → ring2 compute → ring3 vm-guest
→ ring4 login/hypervisor → ring5 controller`. `update_policy`
manual/pinned/notify assets are excluded; one ring advances per tick;
any FAILED/UNCONFIRMED job stalls the ring for review — an automatic
health stop, not a retry storm. `max_dispatch=25` bounds fan-out.
`cops_agent_rollout_status` exposes per-ring done/in-flight/failed.

Canary-of-one is the per-asset Update button; batch/cluster sweeps are
the gated `update_all` parent job; ring rollout is the default-safe
continuous path.

## Real-time rollout interface (spec §4.4)

- Fleet table (server-paginated) carries Installed/Release/Channel/
  Policy/Last Seen; update state column renders the live `update_jobs`
  row.
- The drawer shows the in-flight job card with stage pill fed by
  `cops_svc_agent_update_status` every 2.5s (drives server-side
  reconcile so the UI is never waiting on the next refresh tick).
- Update-All renders as one expandable parent in Jobs (`group_id`
  rollup) with per-node journal events; INTERRUPTED is surfaced
  honestly with "Re-run Update All to resume."

## Test coverage mapping (spec §5 failure list)

`tests/test-agent-update-flow.R` (716 lines, fully mocked transports)
covers: SUCCESS / REPLAY (duplicate attach) / LEGACY-NAME / SAN FAILURE
/ UNKNOWN CA / INSTALL-OK-VERIFY-MISSING / PIP FAILURE / RESTART DELAY
(agent crash mid-restart) / WRONG VERSION / STALE HEARTBEAT
(telemetry-verify failed). `tests/test-jobs-engine.R` covers claim/
lease/reaper/cancel/retry/rollup; `test-job-store-contention.R` covers
concurrent writers. Browser-level coverage in `verify.js`: update job
appears in Jobs, stage advances, completes, retry/cancel controls,
update-all group rollup.

Spec items not exercised as automated tests today: backend-restart-
during-rollout (covered by design — all state is DB+file, worker claim
is lease-based), browser-refresh-during-update (covered — job tracking
rebinds from `agent_update_jobs` on drawer open), multiple concurrent
admins (covered — idempotency keys + in-flight dedup).

## Findings

| Sev | Item | Status |
|-----|------|--------|
| Info | Fleet `update_all` sweeps all eligible assets regardless of the release's channel label — the canary control is the *ring engine* + per-asset `update_policy`, not channel scoping on the sweep | Documented; `update_all` stays gated off by default |
| Info | No dedicated pause button — equivalent semantics exist via cancel-between-chunks + resubmit, and rollout_tick stops when a release is RETIRED | Documented |
| Info | `curl -k` wheel fetch: same-channel manifest check is integrity, not a cryptographic signature — auth boundary is the mTLS management edge | Documented design (upstream owns site TLS) |
| Low  | `update_jobs.state NOT IN (terminal)` reconcile scan has no `state` index — bounded table size makes this acceptable now; revisit if job history grows | Noted |

No critical or high defects were found in the update/rollout path; the
machinery predates this audit and is already hardened against the
failure classes the spec lists.
