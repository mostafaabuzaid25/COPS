# Mission Control remediation session checkpoint

## Authority and safety

- Main checkout `/opt/COPS`, branch `main`, base SHA
  `1e40218aa827faa71fdb89b875b51f298444c2ff`.
- No commits, pushes, deployment, service restarts, SSH, live BMC or node
  actions authorized or performed in this session.
- User requests full application redesign, OOB hardening, copy cleanup,
  global busy feedback, regression and eventual approved URL delivery.
  Do not claim completion before actual fixture and authorized URL proof.
- Read RULE.md, AGENTS.md, HANDOVER.md, global rules and relevant skills
  again after compaction. Repository policy overrides obsolete skill
  instructions about live tests, worktrees and canaries.
- Use only persistent `sidekick` for delegated implementation/testing.
  Lead investigates, designs, reviews all diffs and authors eval changes.

## Baseline (executed)

- Fresh actual Shiny run:
  `COPS_MCP_PHASE=fresh-baseline COPS_AGENT_PORT=53653 ./bin/cops-ui-verify --keep --driver mission-control-complete.js`.
- 3954/3967 passing checks, 13 failing, 897 screenshots, zero browser
  console/page errors and zero failed resource requests.
- Evidence `tests/ui/results/mission-control-fresh-baseline/`.
- All nine top-level workspaces, nested sections, eight rack modes,
  drawer, PDU, docs articles, VMs and job detail captured at
  1920/1440/768/390 in both themes.
- Not all workflows/roles are covered by that sweep. Do not confuse
  captures with exhaustive action semantics.
- Proven failures: Warning Center bare table, Jobs child table,
  notification titlebar/nav and Collection grid overflow at narrow sizes.
- Theme reload failure was a TEST bug: browser-context init script
  overwrote saved theme on every document load. Exact lead-authored fix
  initializes storage only when key is absent; app theme code unchanged.

## UI batch (implemented and lead-reviewed)

- Nine modified files and new `UI_REMEDIATION_SCOPE.md`; no commits.
- VMs/Workloads/Jobs shared hero and scoped styling; native VM buttons;
  Workloads shared tab treatment and policy copy; Warning Center and
  Jobs child table focusable named scroll regions; responsive Config
  notification/grid repairs; curated policy labels and unit cases.
- Read full current diff, not just this note.
- Parse and units green except pre-existing protected-profiles dropdown
  inversion, now explicitly included in next batch.
- CSS suite 85/85; theme appearance 275/275.
- Focused raw parity suite includes intentional-copy FAILs: never mark
  them all expected without examining each artifact.
- Latest focused Config 390 run: zero overflow failures. Broad focused
  run covered VMs/Workloads/Jobs/Config at 1440/768/390.
- Evidence `tests/ui/results/mission-control-remediation-ui-after/` and
  `mission-control-remediation-ui-after{,2,3}.harness.log`.
- Owned fixture last reported `127.0.0.1:37131`,
  `/tmp/cops-ui-verify.9mBpbS`, PID 1048971. May now be superseded.
- Foreign fixture `127.0.0.1:54001`, PID 3543720: do not touch.

## In-flight handoff (sidekick)

The latest handoff implements and narrowly verifies:

1. UI refinements: span children inside native VM button, accurate
   discovery copy, hero/content gaps and actual Workloads panel padding.
2. Protected profiles dropdown fix:
   `setNames(prof_keys, vapply(prof_keys, label_lookup, character(1)))`
   so human labels display and canonical keys submit.
3. OOB endpoint hardening: remove both untrusted `agent_bmc_ip` and
   unassigned bare registry `bmc_ip` as execution authority; explicit
   assignment, exact inventory, exact map only; ambiguous alias targets
   and duplicate registry claims fail closed; additive binding_source.
4. FreeIPMI literal unicast IPv4 validation: reject hostnames, malformed,
   zero/loopback/link-local/multicast/reserved and configured management
   host IP before execution. Preserve explicit ipmi15 and secret boundary.
5. Pass authenticated actor through `cops_api_sel_read`.
6. SNMP private credential file creation/write/chmod failures become
   typed errors without dispatch or secret leakage; cleanup created files.
7. Mocked OOB/SEL/SNMP and policy-select regression cases plus docs
   `OOB_ONLY_IPMI_CALL_GRAPH.md` and `UI_COPY_AUDIT.md`.

Wait for the report, then review the ENTIRE diff before any next action.
No busy implementation or final full regression was delegated yet.
Do not duplicate in-flight tests.

## Grounded audit findings

- Current SEL service and agent hardware collectors ALREADY OOB-only;
  older review prompt assumptions about executable agent-first paths
  are stale. Preserve historical source metadata.
- OOB status tally at oob_collect_service.R:506 ALREADY uses numeric
  `%||%` default, with test-oob-collection-status-counts.R. Do not re-fix.
- Actual Jobs renderers are in app_server.R ~11832 onward, not a
  nonexistent jobs_ui.R/job_ui.R.
- Warning Center renderers are in R/user_ui.R.
- Workload evidence masking/search hardening already exists in current
  workload_store.R; old docs list historical gaps.
- `rg` absent; use grep/find without installing system packages.
- Existing isolated regression runner:
  `tests/ui/results/mission-control-pro-regression/run-regressions.py`.
  It uses bwrap, read-only source, masked production paths, private
  state and isolated loopback network. Inspect before reuse; do not
  resurrect its obsolete parallel-source option.
- Existing drivers include roles, conditional drawer, hardware,
  network/VM, full-click (wraps verify.js), login/setup and reports.

## Remaining lead work

- Settle global busy lifecycle design BEFORE delegating it. Current
  action-busy.js only opt-in and blind 30s re-enable. No fix yet.
- Need exact request-to-job association, never infer success from Shiny
  idle or an unrelated output. Keep navigation unblocked, no synthetic
  events, distinguish acknowledged from terminal, retain unknown states
  on disconnect/timeouts and existing backend idempotency/confirmation.
- R/app_server.R has session-local cops_job_add/update/finish helpers
  around 4963; CopsJobStream already streams actual terminal states.
  Agent UI module async job results need explicit association too.
- Generic input ACK cannot by itself prove an async operation complete.
- Audit cleanup by reachability; do not delete uncertain dynamic code.
- Read `docs/mission-control-pro-deployment.md` for existing procedure.
  URL request is not permission for unspecified service restart or
  external change. Ask with exact required action if gate reached.
- Final frozen gate must include full app capture in both modes, role/
  conditional drawer/full-click/setup checks, full isolated software
  regression and sanity. Record actual failures, no estimated PASS.
- Required evidence docs: UI_PARITY_MATRIX.md, ORPHAN_REMOVAL_LEDGER.md,
  GLOBAL_BUSY_STATE_TEST_MATRIX.md, DEEP_REVIEW_EXECUTION_RESULTS.md,
  APP_URL_DELIVERY.md; OOB/copy docs in flight.

## Latest lead investigation and pending design

- Lead found raw parity failures are NOT all intentional copy:
  Config-agents-fleet after capture had header/filter/pager but no loaded
  rows; DataTables generated IDs vary across partial runs; top-level
  Config retains the last subsection across loops, making generic Config
  before/after comparisons route-mismatched.
- Lead authored a correctness-critical capture readiness patch in
  `tests/ui/mission-control-complete.js`: visible recalculating Shiny
  outputs must settle; visible paged wrappers require `_copsTable`,
  `loading === false` and a tbody row. Bound 30 seconds. No comparison
  assertion removed or normalization changed. Sidekick notified and
  asked to parse-check only, not run another broad sweep yet.
- Another in-flight addition removes ONLY the unreferenced synchronous
  `cops_agent_verify_update` function in agent_update_service.R ~1249-1325
  (unless actual dynamic-use evidence contradicts static search).
  Sidekick will write orphan ledger and narrow agent-update tests.
- Historical deployment doc is `docs/mission-control-pro-deployment.md`.
  It describes a PAST approved restart of cops-hpc-ops-shiny.service,
  not current approval; prior anonymous HTTPS checks did NOT authenticate
  every tab. Do not inherit that authorization.

Busy design under consideration (not yet delegated or implemented):

- Client per-action request IDs, immediate caption/spinner on actual
  Shiny action buttons, duplicate capture guard; defer actual disabling
  until after event propagation so original Shiny input arrives once.
- Queue action metadata before original event using Shiny default
  batching, never re-dispatch the original action.
- Root server feedback helper holds bounded validated intent records,
  acknowledges receipt after flush without claiming business success.
  Synchronous response receipt and async terminal outcome are DIFFERENT.
- Explicit `action_id` annotation at each session `cops_job_add` site;
  map returned job to the exact original input/request. Existing
  `cops_job_update`/`finish` send actual lifecycle messages.
- Agent module update/profile/rollout/retry job-returning observers also
  need explicit association and existing CopsJobStream terminal tracking.
  Do not infer job association from "newest job" or global idle.
- Messages contain request_id, action_id, state, job_id and safe message.
  Old/out-of-order messages cannot clear a newer request.
- Watchdog/disconnect replaces spinner with honest uncertain-state
  feedback and recovery instructions, NEVER silently re-enables an
  unacknowledged active mutation after 30 seconds.
- Preserve server-disabled controls across dynamic rerender; all other
  navigation remains usable. Native client-only tabs need no spinner;
  existing lazy-output local loading remains.
- This design still requires a concrete audit of async actions not
  represented by session jobs before any software-wide coverage claim.

## Second batch returned; review INCOMPLETE

Sidekick returned OOB/SNMP/actor/orphan/UI refinement batch with narrow
tests green (see conversation report/log paths it must provide if needed).
Lead has read only runtime diffs for oob_service, freeipmi_service,
snmp_service, routes_bmc, VM and workloads CSS so far. Must read remaining
test/doc/removal/UI diffs before dispatching consolidated findings.

Review findings to carry forward:

- freeipmi validator wrongly rejects every last octet `.255`. Without a
  subnet mask it cannot know that address is broadcast; legitimate /23
  BMC hosts can end `.255`. Correct the lead's overbroad design assumption:
  reject known non-unicast ranges/all-ones broadcast, not every `.255`.
- Reject noncanonical leading-zero octets (or normalize before execution)
  to avoid interpretation/management-IP comparison ambiguity.
- OOB assigned-path now skips inventory lookup entirely, dropping its
  bmc_user fallback (old code loaded inventory when an asset existed).
  Restore read-only inventory metadata lookup while keeping assignment
  route authority.
- OOB shared validator is guarded with `exists`, silently bypassing safety
  when absent; should fail binding_unavailable rather than skip.
- Asset resolution errors are still swallowed to NULL and can select
  another authority. Consider explicit binding_unavailable for resolver
  errors; missing asset is different from lookup failure.
- Conflict helper exceptions fail closed (good), but malformed/non-frame
  return shape currently bypasses; reject unexpected results.
- Read remaining tests carefully: sidekick realigned stale power assertion
  to current oob_effective/internal-stat semantics; confirm actual negative
  path remains tested rather than accepting prose.
- UI VM spans and accurate copy accepted; margin/padding must still be
  visually rechecked against final fixtures.
- No busy implementation, full regression, final parity reconciliation,
  or authorized URL delivery has occurred yet.
