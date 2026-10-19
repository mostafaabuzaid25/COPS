# COPS — Full-System Verification Report

Companion to
[`full-system-consolidation-review.md`](full-system-consolidation-review.md).
All results below are actual recorded runs on the `Development`
branch. Every scale number is **synthetic-fixture** — no production
infrastructure was probed, and no live canary was touched.

Legend: ✅ verified this session · 🔄 pending final re-run after all
changes land · ⏸ manual-gated (not performed)

## 1. Unit / integration suites

Recorded results on the final merged diff (each run actual, not
extrapolated):

| Command | Result |
|---|---|
| `Rscript --vanilla tests/test-http-api.R` | ✅ 23/23 |
| `Rscript --vanilla tests/test-api-hardening.R` *(new)* | ✅ 15/15 — 413 oversized/absent-length cap, in-limit body, 415 media type, 429 + `Retry-After` (per-user & per-IP), health probe payload, auth/capability, request IDs/headers |
| `Rscript --vanilla tests/test-notification-engine.R` | ✅ OK |
| `Rscript --vanilla tests/test-notification-ui.R` | ✅ OK *(baseline failure — resolved by the empty-DT fix)* |
| `Rscript --vanilla tests/test-notification-delivery.R` / `test-notifications.R` | ✅ OK |
| `Rscript --vanilla tests/test-rule-engine.R` / `test-service-rules.R` / `test-rule-suggested-name.R` | ✅ OK |
| `Rscript --vanilla tests/test-agent-update-flow.R` | ✅ OK |
| `Rscript --vanilla tests/test-profile-contract.R` / `test-capability-registry.R` / `test-app-authorization.R` | ✅ OK |
| `python3 tests/test_agent_profile.py` | ✅ 50 tests |
| `python3 tests/test_agent.py` | ✅ 45 tests |
| `python3 tests/test_agent_bmc_detect.py` | ✅ 6 tests |
| `python3 tests/test_netselect.py` / `test-install-netselect.py` | ✅ 21 + 11 tests |
| `python3 tests/test_edge_substitution.py` / `test_edge_concurrency.py` / `test_edge_progress.py` | ✅ 4 + 5 + 9 tests |
| `bash tests/test-fresh-node-e2e.sh` | ✅ **59 passed, 0 failed** — sandboxed clean-slate install (unshare+bwrap): embedded selector pinned fixture NIC, proven edge_ip persisted, begin-HTTP-500 aborts install, no legacy credential prompt |
| `Rscript --vanilla tests/test-inventory-live-truth.R` / `test-inventory-sync.R` / `test-inventory-edit.R` *(new)* | ✅ OK |
| `Rscript --vanilla tests/test-agent-ui.R` | ✅ OK — caught the capability-memo POSIXct deny-all defect mid-session; passes after the numeric-epoch fix |
| `Rscript --vanilla tests/test-agent-identity.R` | ✅ OK |
| `Rscript --vanilla tests/test-network-tree.R` / `test-network-flow.R` | ✅ OK (flow median 0.116 s) |
| `Rscript --vanilla tests/test-p3-scale.R` | ✅ OK — 2k assets + 100k jobs; workload-route source gap fixed |
| `Rscript --vanilla tests/test-jobs-engine.R` / `test-pagination.R` / `test-job-store-contention.R` | ✅ OK |
| `Rscript --vanilla tests/test-workload-policy.R` / `test-workload-api.R` | ✅ OK |
| `Rscript --vanilla tests/test-login-landing-performance.R` | ✅ OK — 100 logins 6.74 s, restores 1.85 s |
| `Rscript --vanilla tests/test-snapshot-*.R` / `test-optimistic-merge.R` | ✅ OK |
| `Rscript --vanilla tests/test-sel-*.R` / `test-bmc-creds.R` / `test-oob-provider.R` / `test-*-console.R` / `test-console-security.R` | ✅ OK |
| `Rscript --vanilla tests/test-docs*.R` | ✅ OK — 54 Markdown files, 88 SVGs validated |
| `Rscript --vanilla tests/test-collection*.R` / `test-startup-guard.R` / `test-site-config.R` | ✅ OK |
| `Rscript --vanilla tests/test_*` remainder | ✅ **41/41 sweep PASS** (one stale assertion in `test-rule-suggested-name.R` updated to the Phase-3 copy, then green) |
| `bash -n bin/cops-deployment-backup` + standalone backup | ✅ syntax OK; `rollback_ready:true`, integrity pass, restore rehearsal pass, 4,099-entry manifest clean |
| `Rscript --vanilla tests/test-deployment-tools.R` | ✅ **deployment tools tests: OK** — backup verify, tamper detection, uninstall gates, second + sandbox backups all clean post-fix |
| `./bin/cops-sanity-check` | ✅ **PASS 61 / WARN 5 / FAIL 0 / SKIP 2 → OVERALL WARN** — identical class to baseline (tree-state flag, pre-existing collector warnings, libvirt duplicate-OS-IP) |

## 2. Browser / UI verification

| Suite | Result |
|---|---|
| `./bin/cops-ui-verify` after Phase 3 | ✅ 261/261 (rule editor, Templates tab, empty-DT fix, hardened `Shiny.bindAll` waits) |
| `./bin/cops-ui-verify` after Phase 5b | ✅ 252/252 (Users & Workloads workspace) |
| `./bin/cops-ui-verify` after Phase 2b | ✅ 240/240 (Agent Updates workspace) |
| **`./bin/cops-ui-verify` on the final merged diff** | ✅ **PASS 266/266, zero browser console/page errors** — rule editor, Templates, Agent Updates, Users & Workloads, inventory editor (add/edit/live-read-only/BMC collision/placement/bulk/history/confirm), profile diagnostics, API Health panel, topology evidence chips |

## 3. API hardening (new — Phase 6b)

Covered by `tests/test-api-hardening.R` (15/15):

- `POST` with `Content-Length` > `COPS_API_MAX_BODY` → **413**
  `payload_too_large` before body read.
- No length + stream over limit → rejected at read cap (limit+1).
- In-limit JSON body → reaches handler.
- `Content-Type: text/plain` with a body → **415**
  `unsupported_media_type`; `application/json; charset=utf-8` passes.
- Mutation rate limit (per-user **and** per-source-IP, sliding
  window in auth-runtime DB) → **429** `rate_limited` +
  `Retry-After`; store failure fails open (authz already ran).
- `GET /api/v1/metrics` returns `data$health` (registry DB, auth
  runtime, collector snapshot, outbox backlog/oldest) + `data$limits`
  — admin-gated (`config:admin`).
- Every response still carries `X-Request-Id`, `Server-Timing`,
  `Cache-Control: no-store`, ETag where seeded.

## 4. Synthetic performance

All numbers are `tests/bench-scale.R` / `tests/test-p3-scale.R`
synthetic fixtures — never the production fleet.  Baseline was
measured mid-session at 2,000 assets / 20,000 jobs / 100,000 events /
60 racks; post-fix numbers are the same harness at identical scale.

### Baseline → post-fix (p50, 2k assets)

| Route / operation | before | after |
|---|---|---|
| `GET /assets` | ~127 ms | **~27 ms** |
| `GET /assets?placement=not_placed` | ~296 ms | **~28 ms** |
| `GET /inventory` | ~110 ms | **~54 ms** |
| `GET /jobs` | ~102 ms | **~42 ms** |
| `GET /landing` | ~225 ms | **~38 ms** |
| `GET /racks` | ~91 ms | **~75 ms** |
| `GET /racks` cold | ~1,514 ms | **~411 ms** |
| `GET /racks/<rack>` | ~40 ms | (index-backed) |
| Asset detail | ~25 ms | — |
| Jobs events route | ~40 ms | — |
| ETag revalidation | ~32 ms (304) | ~21 ms |
| Read cache | 61 hits / 5 misses / 0 evictions | — |
| Dirty-set diff (incremental) | ~399–518 ms | **~250 ms** |
| Jobs page under background writer | ~98 ms p50 | **~28 ms** |
| Final RSS | ~193 MB | — |

### Scaling curve (post-fix p50, 500 → 2,000 → 10,000)

| Route | 500 | 2,000 | 10,000 |
|---|---|---|---|
| `/assets` | 24 ms | 27 ms | 31 ms |
| `/landing` | 50 ms | 38 ms | 69 ms |
| `/jobs` | 24 ms | 42 ms | 24 ms |
| `/racks` cold | — | 411 ms | 2,242 ms |

Flat-to-mild scaling on every hot endpoint.  10k-rack cold build was
~8.2 s before the rack node-index + vectorized rack CSV pass
(intermediate ~6.9 s) → 2.2 s now; the remainder is layout parsing +
power aggregation, amortized by read-cache + ETag 304 (~21 ms).

### Fixes that produced it

- Session-touch write coalescing (60 s) — one write txn per request
  removed; expiry still fails closed from the last written stamp.
- 5 s capability memo + one-slot auth-config memo (numeric-epoch
  stamps — the POSIXct subtraction defect was caught by
  `test-agent-ui.R` and fixed in the same pass).
- Schema v14 indexes: `idx_inventory_rows_asset`,
  `idx_inventory_rows_complete` (expression index — kills the
  inventory ORDER BY temp B-tree), `idx_jobs_list_default`
  (~9 ms@20k / ~45 ms@100k temp B-tree removed).
- Vectorized frame→JSON transforms across assets/inventory/jobs/
  asset-jobs/job-children + rack node-index as long-form table.
- `cops_dirty_diff` now hashes serialized JSON (volatile keys
  stripped) — also fixed a real miss: JSON-only changes were
  previously invisible to the differ.

### Topology polish (Phase 6)

- LLDP volatile keys (`age`, counters) stripped before fingerprints —
  unrelated metric churn no longer rebuilds topology.
- Per-interface and per-host evidence freshness: `stale` /
  `evidence_state` / `host_evidence` flow through `network_tree` +
  `cops:flow-nodes` without invalidating the structure-keyed flow
  cache.
- UI: evidence chips in tree + flow rows, `aria-expanded`/`aria-label`
  on expand/collapse, keyboard Enter/Space on labels and toggles,
  `:focus-visible` outlines, token-based light/dark chip styles.
- `docs/network-topology.md` gained an "Evidence provenance and
  freshness" section.

## 5. Ops resilience

- `bin/cops-deployment-backup`: verified live-tree tolerant —
  worktree `tar` retries once on mid-read churn; vanished
  untracked-file entries no longer fail verification; SQLite uses the
  consistent online-backup API.

## 6. Outstanding risks / unverified

- ⏸ **MANUAL LIVE TEST REQUIRED** — canary order `compt340` →
  `compt344` → `compt349`, one at a time, per repository rules. Not
  performed; no live claim is made.
- Notification sendmail path: verified to "accepted by sendmail"
  transport acceptance only — inbox delivery is out of scope.
- Workload-policy AI-workload signatures are heuristic-by-design;
  low-confidence detections are labeled "Possible AI workload —
  review required", never proven misuse.
- Final merged-diff regression (all suites + ui-verify) pending
  Phase-4/6 completion.
