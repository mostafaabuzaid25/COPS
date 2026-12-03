# Findings ledger

| # | Severity | Area | Finding | Status |
|---|----------|------|---------|--------|
| F1 | S2→FIXED | collect.R | Blank-profile (`auto` display-blanked) dropped agent-bound servers from sweep+OOB lanes — 10 nodes starved (cops, hpc-ww1, hpc-db3t, lab2t-9t). Root-caused + fixed `10a9e81f`, deployed, live-verified (389→400 servers, ssh/cops.json written) | RESOLVED |
| F2 | S3 | registry data | hpc-db3t → `identity_unresolved` — no verified route name despite enrollment trail. Honest closed failure now visible (was silent `missing`). Registry/enrollment data gap, not code | OPEN — operator-side |
| F3 | S3 | infra state | lab2t/3t/6t/7t/8t/9t → `agent_unreachable` (powered down or agent absent) — now honestly reported instead of invisible | OPEN — external |
| F4 | S3 | fabric activation | 0/1318 NICs carry LLDP on prod — `___NET_LLDPAD___` ships in the agent package; fleet agents are 1.3.5 → needs agent rollout. arp_gateway edges additionally need switch `bridge_mac` (snmp_assets.csv enrollment) | OPEN — documented deps |
| F5 | S4 | collect.R:3582/3588 | `cops_read_ssh`/`cops_read_ipmi` build file paths from registry hostnames without local `cops_validate_node` re-check. Writers validate (`cops_write_missing_node_records:513`); readers trust frame data. Defense-in-depth gap only — registry `os_hostname` can't contain `/` | NOTED — hardening |
| F6 | S2 | external | `cops-hpc-ops-backup.service` DR-mirror SSH `copsdata@10.77.10.1` denied nightly — standing finding, external credential fix | OPEN — external |
| F7 | INFO | zz_console.R | `bash -c` interpolations audited — `port`/`display` are `sample()`-generated ints, not user input | CLEAN |
| F8 | INFO | sweep classes | 64 unguarded `as.POSIXct` sites sampled — all epoch-numeric or suppressWarnings-guarded; `env[[key]]` audited; `if(length())`/`1:nrow` classes clean. **Correction**: "suppressWarnings-guarded" was a false clean — as.POSIXct `stop()`s (not warns) on non-matching input, and suppressWarnings cannot contain a stop() → see F9 | SUPERSEDED — see F9 |
| F9 | S2→FIXED | issues_ui.R:57 + 5 sites | **Hardware Issues tab rendered only "character string is not in a standard unambiguous format"** — `.cops_sel_event_time` called `as.POSIXct(tryFormats=…)` inside `suppressWarnings`; prod SEL events carry stamps outside all tryFormats (bare sequence numbers on ~9 nodes: compt337/338/341/343/344/345/348/371, wmaster) → `as.POSIXlt.character` → `stop()` → `output$issues_view` died (journal stack captured). Same latent class at retired_inventory_summary (app_server.R:4085), audit-table day filter (7877), collection freshness gate (collect.R:579), TM projection (admin_sections.R:576), agent enrolled ordering (agent_ui.R:1191), workload retention ref (workload_store.R:237). All wrapped `tryCatch→NA` (fallback contracts preserved). Fixed `a2a56823`, deployed, live-verified: summary → **243 grouped records / 2,032 events / 34 nodes** | RESOLVED |
| F10 | S4→FIXED | sel producer + parser | Prod SEL events carried literal `N/A N/A` timestamps (FreeIPMI emits `N/A` date/time for pre-RTC-sync records — the actual F9 crash trigger). Second latent gap: freeipmi legacy raw emitted four-field lines while `cops_parse_sel_raw` demanded six → every persisted raw parsed to zero events on the fallback path. Normalized N/A→"" at producer + `cops_sel_events` boundary + parser; producer emits six-field shape; parser accepts four-field legacy. `8f453b39` deployed — live-verified 0 N/A stamps, 2,035 events (+3 recovered by fixed fallback) | RESOLVED |
| F11 | S2→FIXED | jobs/engine.R | `cops_job_submit` + `cops_jobs_claim` ran `BEGIN IMMEDIATE` outside their documented failure contract — a locked/busy jobs.sqlite (busy_timeout 15s) threw `database is locked` through the fleet Update-All observer and POST /api/v1/jobs as an unhandled error instead of degrading to `store_error`/NULL. Both tx blocks wrapped tryCatch (COMMIT/ROLLBACK same). RED test: shadowed `cops_job_db` busy_timeout=0 + held write lock → threw before, returns honest failure after. Fixed `ef3f4de7`, deployed | RESOLVED |
| F12 | S2→FIXED | app_server.R:3140 + report paths | `as.Date` has identical uncontained semantics to the F9 `as.POSIXct` class — tryFormats still `stop()`s on no-match (suppressWarnings can't contain a stop), and `as.Date(NULL)` returns length-0 Date → `is.na()` → `logical(0)` → `if()` throws "argument is of length zero". Three latent sites: `tm_restore_date` observer (crash on empty/garbage calendar input), `cops_rd_bios_date` (one unparseable vendor BIOS stamp killed the whole report build), `cops_lc_bios_date_score` (bare as.Date on a vector — one bad element threw; now per-element tryCatch). `a949f74d` deployed, 3/3 sha256, app live | RESOLVED |

## Module coverage matrix (canonical review workflow)

| Module | Coverage | Verdict |
|---|---|---|
| R/jobs/{engine,handlers,chunks,stream_server}.R | line | 1 fix (F11); claim atomicity/lease reaper/rollup/sanitize sound |
| R/services/agent_update_service.R | targeted line (dispatch/reconcile/version-gate) | clean — URLencoded query, verified endpoints, permission-first |
| R/services/{oob_service,oob_collect_service}.R | line | clean — allowlist ops, per-exec 0600 creds, charset session names, pre-beat cred keying |
| R/{inventory_live_sync,agent_store}.R | line | clean — peer-cert reverse binding before payload trust, single write funnel, durable outbox |
| R/app_server.R (12.4k) | class sweep: process spawns, file paths, confirm overlays, stop() sites, eval classes, as.Date class | 1 fix (F12); confirmation-overlay coverage consistent (nonce+capability re-check) |
| R/api/ (14 route files) + http_api.R | line | clean — layered authz (route caps + service re-checks), param'd SQL, rate/body/malformed guards, bounded metrics keys |
| www/*.js (23) | line (innerHTML/document.write/jQuery-append audit) | clean — esc()/jsq()/textContent discipline, whitelist sanitizer, header-token auth, relative paths |
| agent/cops_agent/ + cops_updater/ | line (server/actions/validator/enroll/mgmt_ca/updater/stager/user_lookup + all shell sites) | clean — mTLS role split (mgmt/self/other), replay cache, fixed op maps, RECORD-verified wheels, no insecure opt-out |
| DB layer (job_store, identity_registry, user_store, auth_storage, read_models, pagination) | line | clean — additive-column migrations (static literals), allowlist-gated dynamic SQL, ?-bound params, integer rowid IN-lists, pagination metachar gate |
| config/ + packaging/ | scripts/templates | clean — no secrets in templates, locked ks.cfg accounts, no --insecure anywhere in install.sh |

## Evidence gates (session 3)

| Gate | Result | Evidence |
|---|---|---|
| test-p3-scale.R (2k assets / 100k jobs, synthetic) | PASS | all endpoints bounded — worst: 40-page keyset sweep 2.35s (~59ms/page); assets p1 1.47s cold; jobs p1 on 100k journal 101ms; aggregates ≤125ms |
| test-inventory-mutation-perf.R (500/2k/10k assets, synthetic) | PASS | fast-path save median 50/74/204ms, p95 960/355/307ms |
| bin/cops-ui-verify (fixture Shiny + Playwright/chromium-1134) | PASS | **278/278** assertions, zero console/page errors — jobs/racks/agents/inventory/workloads/BMC/OOB/drawers/consoles all wired |
| bin/cops-ui-verify --live (authenticated read-only at :3838) | BLOCKED | needs COPS_UI_LIVE_TOKEN; minting a prod session row is an external write |
| bin/cops-ui-verify --setup (wizard lifecycle, fixture) | PASS | **39/39** — token gate + per-session unlock, 10-step adaptive flow, mid-wizard reload resume, activation helper sandboxed, setup.json READY + burned token |
| bin/ sweep (60 entry points) | CLEAN | argv vectors everywhere; ssh accept-new (never accept-any); mktemp+trap; no eval on dynamic strings; no insecure TLS; rm -rf only on self-created/mktemp paths; cops-api boundary has prior documented review |
