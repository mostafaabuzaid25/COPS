---
name: cops-software-wide-deep-review
description: THE canonical COPS software-wide review workflow — current-source provenance, full-surface coverage matrix, producer-to-UI tracing, server-side authorization, persistence round-trips, browser evidence, and staged release evidence (SOURCE VERIFIED -> DEPLOYED). Use for any whole-application audit, cleanup, redesign, or release-readiness review. Other skills (entire-software, change-verification, production-smoke-fix) are scoped entry points into this workflow.
---

# COPS Software-Wide Deep Review — Canonical Workflow

This is the **single canonical software-wide review workflow** for COPS.
Scoped entry points:

- `.agents/skills/cops-entire-software-deep-review/SKILL.md` — full-release
  audit scope list (all 9 tabs + drawers + login/setup + role views).
- `.agents/skills/cops-change-verification/SKILL.md` — per-change wiring
  and evidence checklist (RULE.md §22 gate in checklist form).
- `.codex/skills/cops-production-smoke-fix/SKILL.md` — post-deploy
  read-only smoke sequence + hotfix procedure.

Reference docs (this directory, `references/`): `appliance-iso.md`,
`get-started.md`, `authorization-persistence.md`, `performance.md`,
`release-evidence.md`.

## Read first

`RULE.md` (esp. the MANDATORY SOFTWARE-WIDE CHANGE VERIFICATION RULE,
§§132-961), `AGENTS.md`, `HANDOVER.md`, `global_rules.md`. Then the
sibling skills: `cops-mission-control-pro`, `cops-ui-data-contract`,
`cops-profile-contract`, `cops-theme-persistence`,
`cops-inventory-live-truth`, `cops-placement-truth`,
`.agent/skills/cops-ui-verification`,
`.agent/skills/cops-full-click-verification`,
`.devin/skills/cops-copy-polish`. Historical baseline (dated, not
authoritative for current state):
`docs/review/COPS_SCREENSHOT_OOB_UI_DEEP_REVIEW_2026-10-25.md`.

## Nonnegotiable contracts

1. **Main-only, fixture-first.** All review and verification run on the
   primary `main` checkout with isolated fixture paths (config, DB,
   racks.csv, registry, cache, audit) and mock/injected agents — no
   worktrees, no parallel source copies, no canary, **no live-node
   verification gate** (RULE.md §§18-20). Reboot/shutdown/SEL-clear are
   mocks or dry-run only. A live operation exists only when the operator
   separately orders one under external-system approval — it is never a
   verification stage.
2. **No feature/data loss.** Every authorized visible field, unit,
   provenance label, export, audit entry, permission, and action flow is
   preserved or explicitly retired with zero-reference evidence.
3. **API-first architecture.** Server collection is agent/API; infra is
   SNMP. No SSH-based monitoring or collection. No COPS-Python revival.
4. **OOB-only BMC plane (current invariant, post-purge).** In-band IPMI
   is purged everywhere: the Target Agent runs zero IPMI
   (`agent/cops_agent/collectors/hardware.py`, `bmc_detect.py` are
   OS-native/cache-only). Management-side FreeIPMI over remote LAN is
   the single BMC transport — a **read-only** collection sweep
   (`R/services/oob_collect_service.R`, ops intersected with
   `COPS_FREEIPMI_READ_OPS`) plus the **operator-triggered** control
   plane (`cops_oob_exec()` in `R/services/oob_service.R`: power, SEL,
   SOL). `CopsSelService` (`R/services/sel_service.R`) is the single SEL
   boundary — no agent lane, no fallback, exactly-once archived clear.
   `agent_bmc_ip` is diagnostic metadata, never binding authority
   (`cops_oob_endpoint()` resolves `bmc_ip_assigned` → inventory `bmc_ip`
   → operator `bmc_map` only). Preserve this; never reintroduce agent or
   in-band IPMI.
5. **Canonical placement storage.** `rack_placements`/`assets` in the
   registry DB are authority; `inventory_rows` is a projection;
   `config/racks.csv` is a controlled 4-column export
   (`hostname,KH,RU,H`) + import boundary driven by the durable
   `csv_sync_events` outbox — never a runtime authority (schema v16,
   `R/inventory_csv.R`, `R/inventory_live_sync.R`).
6. **Server-side authorization is the only authorization.** UI
   visibility proves nothing; every mutation re-checks capability,
   session, and auth mode server-side (`R/auth.R`, `R/http_api.R`).
7. **No speculative deletion.** Reachability tracing + classification
   before any removal; unknown = retain. Historical audit/identity/
   migration records are preserved and labeled, never rewritten.
8. **No schema changes to fix display text.** Machine tokens/IDs are
   immutable; only visible prose is humanized
   (`R/display_labels.R` + `www/display-labels.js`).
9. **Git policy.** After required verification, create a local commit by
   default for each completed, session-owned change; exclude unrelated
   or in-flight work. Never amend/rewrite history or push without an
   explicit request. Production deployment requires approval for the
   exact tested revision, target, and procedure; after that approval,
   execute deployment and post-deploy checks automatically. A standing
   preference is not authorization.

## Phase 0 — Current-source discovery and provenance (required first step)

Before any finding or fix, record provenance so every later claim is
anchored to an exact source state:

- `git rev-parse HEAD` (record the full SHA), `git branch --show-current`
  (must be `main`), `git status --short` (record dirty/untracked files —
  name other agents' in-flight files and do not touch them).
- `git log -3 --oneline` for the files you will review — a claim about
  "current" behavior is only valid for the recorded SHA.
- Tool inventory: which verification tools exist *now*
  (`bin/cops-ui-verify`, `bin/cops-sanity-check`, `bin/cops-iso-build`,
  Rscript, node, python3, Playwright/Chromium provisioning) — check, do
  not assume.
- Multi-agent ownership: inspect `git diff`, handoffs, and declare your
  file/contract/test ownership before editing (AGENTS.md → Multi-agent
  coordination).
- Screenshot inventory: enumerate `tests/ui/results/**/*.png` *at review
  time* by route, fixture, theme, and capture age. The 2026-10-25 review
  catalogued **60** files; the set has changed since — re-enumerate,
  never reuse the count or the findings as current. Classify each image
  `current | historical | stale-fixture | duplicate` before treating it
  as evidence.

## Coverage matrix (build it, don't narrate it)

Produce and maintain the software-wide matrix — one row per reachable
surface/contract, no "n/a" without a stated reason:

```
surface | entry point | producer | persistence | API | cache/worker |
permission | UI consumer | tests | finding | status
```

- **surface**: tab, drawer, modal, API route family, job type, report,
  CLI command, or shared contract (e.g. `Racks / Node drawer / SEL tab`,
  `POST /api/v1/assets/<id>/bmc`, `csv_sync_events drain`).
- **entry point**: menu path, URL/route, or trigger (heartbeat, timer,
  operator click).
- **producer**: the function/service that writes the data (file:line).
- **persistence**: where it lands (registry table, JSON store, CSV
  export, cache file, audit JSONL) + writer.
- **API**: the route(s) + capability that expose it.
- **cache/worker**: read model, snapshot, job engine, or collector sweep
  that can serve stale data.
- **permission**: server-side capability + gate location.
- **UI consumer**: renderer/control(s) reading it (file:line).
- **tests**: existing coverage; `MISSING` is a finding.
- **finding / status**: linked finding id and PASS/FAIL/BLOCKED/NOT RUN.

Minimum surface list (verify against live `app.R`, not this list): Racks,
VMs, Clusters, Users & Workloads, Hardware Issues, Network Topology,
Jobs, Documentation, Config/Administration + Reports inside Admin,
login/CAS, setup wizard, Node/PDU/VM drawers, maintenance/SEL/SOL,
notifications, reports/exports, role-dependent subtabs, busy/error/
empty/stale states.

## Findings model — severity-ranked with reproducible evidence

Every finding carries:

```
id | severity | surface | file:line(s) | evidence | repro | status
```

- **Severity**: S1 data-loss/security-exposure, S2 crash/incorrect-state,
  S3 broken wiring/dead control, S4 UX/consistency/perf.
- **Evidence is actual**: test name + result, API status + body, rendered
  DOM observation, console errors, file:line, query/row counts. Never
  "should work", "appears wired", "likely fixed".
- **Repro**: the smallest deterministic fixture path that demonstrates it
  (seed → action → observed vs expected).
- A claim that a defect *exists* needs the same rigor as a claim it is
  *fixed*: verify against the recorded SHA — several historically cited
  defects are already repaired (see "Resolved historical findings").

## Tracing requirements — both directions, every link

For each changed or audited contract trace:

- **producer → consumer**: function → service → API/job/store → cache/
  read model → renderer. Enumerate *all* consumers (tables, filters,
  badges, drawers, reports, exports, JS, browser tests).
- **UI → backend**: control → DOM event → Shiny input/JS request →
  server observer/route → service → persistence → response → rendered
  final state. A button existing is not wiring.
- **Shared contracts** (`assets`/profile fields, `racks.csv`,
  job schema/state, heartbeat, `inventory_rows`, permissions, API
  envelopes, cache generation, session contracts): enumerate, update,
  and test every consumer — module-only testing is prohibited
  (RULE.md §7).

## Server-side authorization verification (independent of visible controls)

Do not infer authorization from what a role can see. For every mutation
route/handler prove, at the server:

- route-level capability is declared (`R/http_api.R` route table) **and**
  re-enforced in the service (RBAC never depends on the route table or on
  hidden controls);
- session token is validated fresh (`cops_session_validate`, username
  match, auth mode `NORMAL` — `cops_capability_allowed` does not trust a
  role cached at WebSocket open);
- forged/direct input is rejected: Shiny input events from unauthorized
  sessions fail; API mutations pass `cops_api_mutation_guard`
  (content-length cap, JSON content-type, per-user+IP rate limit);
- denial evidence: unauthorized fixture identity gets 401/403/denied —
  record the status, not the assumption.

See `references/authorization-persistence.md` for the full pattern set.

## Persistence and failure-recovery verification

A write is not verified until it survives a reload and a failure:

- **round-trip**: write → reload process/session → read → identical
  value → runtime behavior uses it. In-memory state is not evidence.
- **durability shape**: atomic tempfile + `chmod 0600` + rename
  (`.prev` backup where used); registry writes inside one transaction;
  `csv_sync_events` outbox row committed in the *same* transaction then
  drained by `cops_csv_sync_process()` — a crashed export can never
  leave the file permanently stale.
- **failure recovery**: kill mid-write → restart → no torn state;
  failed export retried from the pending outbox row; lock contention
  (`cops_inventory_lock`, PRAGMA busy_timeout) reports busy honestly.
- **cache/read-model refresh**: after the write, the projection,
  snapshot, or API read reflects it — including the stale-marker and
  last-good semantics on failed refreshes.

## Browser interaction evidence (required for every UI-visible claim)

Static source inspection never proves wiring. Using the isolated fixture
browser (`bin/cops-ui-verify`, Playwright):

- exercise the actual click path: open → locate control → act → observe
  request → observe backend effect → observe rendered result → reload
  and re-observe;
- capture console/page errors (target 0, or a narrowly documented
  external fault), DOM overflow/clipping, keyboard/focus path, busy →
  terminal state transitions, and unauthorized-role rendering;
- evidence = driver name + assertion counts + screenshots by viewport/
  theme, tied to the matrix row. Screenshots alone are not deployment
  and not wiring proof.

## Evidence stages — distinct, labeled, never conflated

Release-level evidence is staged. Each stage reports **PASS / FAIL /
BLOCKED / NOT RUN** and the artifact that counts as proof:

| Stage | Counts as evidence | Does NOT count |
|---|---|---|
| SOURCE VERIFIED | parse + unit + API/integration + browser fixture + software-wide regression + sanity, all on recorded `main` SHA | module test only; "should work" |
| PAYLOAD STAGED | `bin/cops-iso-build --stage-only` → `dist/payload/` + manifest (commit, dirty flag, payload sha256, file count) + ks.cfg wiring checks (`tests/test-iso-stage.sh`) | source parse; a clean worktree |
| ISO BUILT | `bin/cops-iso-build --base <EL9 dvd>` → `COPS-Appliance-<ver>-x86_64.iso` + `SHA256SUMS` + manifest with base-ISO sha256 | staged payload; tarball existence |
| BOOT VERIFIED | actual VM/metal boot of the built ISO reaching the Anaconda storage hub + `%post` log + `SETUP_REQUIRED` console state | syntax checks of ks.cfg; ISO file existing |
| SETUP VERIFIED | wizard token gate → all sections saved through real services → admin bootstrap round-trip → `setup.json` complete/READY + token burned → `SETUP_REQUIRED` removed → normal units activate | first-boot unit starting; wizard rendering |
| DEPLOYED | separately authorized release → served build SHA/fingerprint == tested SHA → authenticated read-only browser confirms tabs/themes/login/WebSocket at the app URL | git commit; screenshots; "GitHub merged" |

A staged payload is not an ISO; an ISO file is not a boot; a syntax
check is not a boot; a screenshot is not a deployment. Report
`IMPLEMENTED IN REPOSITORY — URL DELIVERY BLOCKED` + `NOT DEPLOYED`
when authorization/access is missing (vocabulary detail:
`references/release-evidence.md`).

## NO MODULE-ONLY COMPLETION

Mirroring RULE.md §§132-961 (apply fully — do not excerpt):

- A change is complete only when the source is **loaded**, the feature
  is **wired**, its consumers agree, the browser uses it, persistence
  survives reload where relevant, and the wider application stays green.
- Module green ≠ COPS green. `MODULE TEST PASSED` → `NOT COMPLETE`.
- Removals need a repository-wide stale-reference audit classified
  `active / compatibility / test fixture / historical documentation`
  with zero unexplained active hits; removal of UI needs browser proof
  of both absence and working replacement.
- Every nontrivial change needs ≥1 cross-module consumer regression.
- Missing required evidence → `PARTIALLY VERIFIED` /
  `VERIFICATION INCOMPLETE` / `NOT VERIFIED` — never DONE/COMPLETE/
  FIXED/PRODUCTION READY.
- The §22 completion gate checklist is enforced via
  `.agents/skills/cops-change-verification/SKILL.md`; the §23 report
  format is the required completion-report shape.

## Verification suite (derive from the repo — verify existence)

Reference suite at the time of writing (all present on `main`):
parse checks on touched R files (`Rscript --vanilla -e 'parse(...)'`),
`node --check` on touched JS, `tests/test-*.R` per subsystem,
`tests/test_agent*.py`, `tests/test-iso-stage.sh`,
`tests/test-inventory-fastpath.R`, `tests/test-inventory-mutation-perf.R`,
`tests/test-jobs-engine.R`, `tests/test-http-api.R`,
`tests/test-pagination.R`, `tests/test-p3-scale.R`,
`tests/test-mission-control-css.js`, `tests/test-theme-appearance.js`,
`bin/cops-ui-verify`, `bin/cops-sanity-check`. The authoritative list is
`AGENTS.md` → Verification. If a command is absent, report it
unavailable — never invent success.

## Resolved historical findings — dated ledger (verify, don't re-fix)

These were real defects documented on the dates/revisions shown; the
fixes are **already in `main`**. Re-verify only; do not re-implement:

- **2026-10-25, commit `320ebd0a`** — in-band IPMI purged: agent
  in-band IPMI (`ipmitool -I open`, `/dev/ipmi`, `IpmiInband`,
  `agent_read`/`agent_clear`, `sel_service.R` `agent_first`/`agent_only`
  modes, `cops_collect_sel`/`cops_agent_sel_read`) removed; OOB
  FreeIPMI is the only BMC data path. Older skill text describing these
  as "still present" is historical.
- **2026-10-25+** — `agent/cops_agent/bmc_detect.py` returns empty
  detection fields (cache-only, no in-band IPMI); `heartbeat.py`
  consumes nothing executable. Agent BMC-IP data is discovery metadata,
  never an executable endpoint.
- **commit `6889065f`** — `cops_oob_endpoint()` no longer treats
  `agent_bmc_ip` as a route fallback; it is diagnostic-only. Binding
  authority is `bmc_ip_assigned` → inventory `bmc_ip` → operator
  `bmc_map`, fail-closed.
- **2026-10-25** — `www/action-busy.js` blind 30 s reset replaced by a
  request-correlated busy contract (server ack/job/request id drives
  terminal clearing).
- **2026-10-26+** — `R/workload_ui.R` raw `login_cpu (cpu)` /
  `severity HIGH · dry_run no` rendering replaced by
  `cops_display_label` + "Dry-run mode: On/Off" presentation.
- **`oob_collection` site modes** — `enabled` (default) / `shadow`
  (parallel provenance) / `disabled` still exist; `disabled` can never
  fall back to in-band (the lane is purged) — BMC data simply goes
  stale. No migration to in-band exists or is permitted.
- **Screenshot count** — "60 screenshots" refers to the 2026-10-25
  capture set, not a current fixture count; always re-enumerate.

Historical screenshots and review docs under `docs/review/` and
`tests/ui/results/` keep their dates; findings quoted from them are
historical evidence, not current-state claims.
