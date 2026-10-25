# Mission Control Pro regression evidence

> Historical implementation evidence: the frontend and Inventory fix are now on main. See [the approved verification and deployment follow-up](mission-control-pro-deployment.md) for current source, test results, remaining limits and activation status. Counts and approval statements below describe the earlier run.

Acceptance status: **PARTIALLY VERIFIED**. Final maintained evidence is **127/135 PASS**, **8 nonpass**, **0 SKIP**: seven baseline-reproduced cases plus the new test exposing inherited Inventory filter composition. Comprehensive browser checks pass **280/280**, Templates **81/81**, and Collection cleanup **15/15** actual-process plus **40/40** descendant-aware browser checks. The recorded final runs have finished; exercised warm fixture paths pass, while cold-start reliability remains unverified. Three inherited backend defects remain unchanged pending a scope or documented-exception decision, and the production checks below remain unverified.

Verification date: 2026-10-25. No deployment, commit, service restart, or real-node operation was performed.

## Executed checks

| Check | Actual result |
| --- | --- |
| Required rack/cluster/drawer/theme/notification/API suites | 6/6 PASS after the appearance migration |
| Authentication overlay related suites | 5/5 PASS: CAS, hardening, password auth, app authorization, public docs |
| Anchor-scoped administration navigation followup | 6/6 Admin/config/API suites PASS; original renderer followup R7/7 + browser121/121; later PDU extension listed below |
| Maintained top-level R/Python regression set | 127 PASS / 8 nonpass / 0 SKIP; merged 135 unique suites with related final reruns |
| R syntax | All 177 R source files parse |
| JavaScript syntax | All 21 top-level www scripts pass node --check |
| Documentation | Final reconciliation PASS: 71 Markdown files and 88 existing infographics; both new Collection SVGs separately parse and render in Chromium |
| Synthetic network tree and flow | PASS: four fixture nodes; flow initial payload 1,196 bytes |
| Sanity | 74 PASS / 6 WARN / 0 FAIL / 2 SKIP; exit 1, OVERALL WARN |
| Six frontend suites with existing Playwright dependency resolved | 562/562 PASS; initial missing-module setup failures retained |
| Independent frozen-runtime review | 189/189 browser assertions, six R parses, four JS syntax checks PASS; no additional material issue found in review scope |
| Appearance browser checks (companion evidence) | 275/275 assertions |
| CSS cascade browser checks (companion evidence) | 85/85 assertions |
| Expanded restricted-role browser/API checks | 161/163; original 65/65 preserved; two restricted overview evidence_json username leaks; zero browser errors |
| Real auth/Appearance/topology/PDU renderer integration | 9/9 R + 141/141 Chromium; full warning geometry preserved at 390/1440px |
| Inventory row-menu pointer and fallback regression | 77/77 PASS, baseline 41/77; zero browser errors |
| Current dedicated pointer-required Inventory roundtrips | 19/20 light + 19/20 dark; combined Not placed/search still fails; placement/confirmation/API/reload/rack/CSV pass |
| Canonical Inventory mutation and actual PDU rail/drawer persistence | 31/31 PASS, both appearances; no protected-production changes |
| URL-state actual-script browser regression | 27/27 PASS; immutable baseline 11/27; zero browser errors |
| Administration navigation/search in real fixture app | 58/58 PASS; seven routes in each appearance, exact Inventory headings/IDs preserved; zero errors |
| Real pending-change workflow followup | 21/21 PASS, both appearances; no actual Security save |
| Exact Collection fields followup | 8/8 PASS; ten original labels/units/values equal independent unchanged service in both appearances |
| Async Collection controller | PASS: no overlap, generation cancellation, crash/malformed result, timeout/Retry, permission loss/session cleanup |
| Actual Collection worker process/descendant lifecycle | 15/15 PASS, exact pre-fix helper 5/15; actual-browser companion 40/40 PASS |
| Final Collection browser lifecycle and exact ten-field truth | 40/40 PASS, both modes; Auth 124/350 ms; zero errors; post-harness PID/start/marker/parent cleanup PASS with no fallback signals |
| Final Templates selection, byte preservation, zoom and complete native scrolling | 81/81 PASS, all four widths/both modes/125% and 150%; 18 PNGs/two traces; zero errors |
| Final related R set / last notification-config-auth set | 9/9 PASS / 4/4 PASS; overlapping suites retained individually |
| Network/VM focused closure | 174/174 PASS: actual app 76/76, network-ready 67/67, real R VM table 31/31; 50 screenshots/two traces |
| Comprehensive browser driver | 280/280 PASS; raw/unexpected/ignored errors all empty; fixture configuration and exact post-run CSS delta documented below |
| Script-free sandbox/trace reproduction | 10/10 PASS; source wrapper bytes unchanged; snapshot-only diagnostics isolated |
| Frozen-candidate diff check | git diff --check PASS |

These are separate companion suites, not one aggregate software-wide percentage. All seven real Administration route switches now pass in both modes at 58/58. The three former first-visit failures were queued behind a measured 67,906 ms synchronous Collection metadata read; the unchanged service now runs in a supervised presentation child. The final resource-aware browser run measures first Auth at 124 ms light / 350 ms dark while that read remains active. Earlier direct worker PID/RDS checks missed six cache-warm fork descendants surviving the deliberately aborted JNGbbd bootstrap. The worker now evaluates canonical app_sources expressions in order, skipping only the top-level parallel warm call while retaining the compiled sequential loader. Actual process regression passes 15/15 versus 5/15 on the exact old helper, with no surviving descendants across cancellation/reset/session-close/completion. The descendant-aware actual-browser followup passes 40/40 in both modes. All six generations retain exact PID/start and processx-marker evidence before cancellation/completion/closure; every worker and private RDS is removed. The separate post-harness audit also checks recorded identities including zombies, all markers and the original fixture parent; none remains and no fallback cleanup signal is sent. The URL-state regression separately uses the actual frontend with a recording Shiny adapter; it is not an operational backend test.

The raw async Administration result remains 58/61: one server-rendered pending-bar timing check and two CSS-uppercase label comparisons were test-calibration failures. Actual-browser 21/21 pending and 8/8 DOM-text field followups close those checks. Raw records remain in mission-control-admin-async. Earlier click results 263/276, 279/280 and 267 executed/incomplete remain separate from the final 280/280. Main/responsive results are in the parity report. No unexecuted workflow is credited as passing.

The authoritative maintained set is gap-closure-summary.json: 135 unique suites, 127 PASS and eight nonpasses. It merges the completed 134-suite set with the new actual-process suite and related reruns. The initial gap-closure-final.json completed 82 suites before supervisor SIGTERM (143); only unfinished suites were resumed. The final nine related cases are in gap-closure-lifecycle-resource-final.json; the last four notification/config/auth reruns are in mission-control-templates/unit-results.json. The per-suite table below uses the latest recorded attempt for those four cases. This is a merged ledger, not a claim that every suite reran after every presentation edit. Latest completed-source syntax evidence passes 22/22 commands; configured frontend evidence is gap-closure-configured-frontend-js.json (six suites, 562/562 assertions). Earlier missing-module failures remain recorded.

The new tests/test-mission-control-collection-process.R is included once in the 135-suite ledger. Its 15/15 current and 5/15 exact pre-fix results are retained under tests/ui/results/mission-control-pro-gap-closure/collection-resource-proof. The existing controller test also passes after the resource repair. Six old fixture leftovers were cleaned only after exact PID/start/environment guards; production processes were untouched.

The final comprehensive browser run has 280/280 PASS and empty raw, unexpected and ignored error arrays. Its fixture-only Chromium flag --disable-site-isolation-trials permits interception of sealed genuine public images in opaque email frames; trace snapshots are disabled. The application sandbox and template bytes are unchanged. The separate 10/10 reproduction in mission-control-pro-gap-closure/trace-sandbox-proof identifies trace-snapshot diagnostics. Default production isolation/email-resource loading is NOT VERIFIED by this run.

Only www/styles.css changed after that full run: the Templates collapse breakpoint moved 760px→960px to fix measured 18px overflow at 768px. Reconstructing the old stylesheet exactly matches the recorded full-run hash; the other 18 recorded files are unchanged. Final Templates 81/81 covers all four widths, both appearances, 125%/150% zoom, exact HTML/text/sandbox preservation and native keyboard/horizontal gestures reaching the right edge within 1px. Source accounting is mission-control-pro-gap-closure/whole-click-final-source-accounting.json.

Templates raw attempts 36/47 (calibration), 51/55 (mobile overflow), 59/59, 0/1 incomplete (cold-start mount timeout), and 67/79 (old tablet breakpoint and pointer/wheel calibration) remain separate. The final 81/81 strict warm direct-link check waits for the selected chooser, bound zoom, real 12,382-byte srcdoc, settled Shiny state and non-null canonical list/frame identities: light 13.341s, dark 5.851s. That warm recovery does not establish cold-start reliability; the cold timeout remains an unresolved diagnostic.

The cold 0/1 trace and the earlier 81/81 attempt contain opaque about:blank localStorage SecurityErrors before their page error listeners attached; the earlier 81/81 has one per appearance. Their empty page-level errors arrays do not establish error-free traces. That 81/81 attempt is preserved in after-context-observer-gap. The final 81/81 rerun adds a test-only opaque-page storage guard and BrowserContext console/weberror capture before creating any page; both context-wide arrays are empty. Application R/CSS is unchanged. Causation of the earlier 45-second cold mount stall remains unproven.

## Existing baseline failures

| Suite | Current | Baseline | Evidence / limitation |
| --- | --- | --- | --- |
| `tests/test-power-safety.R` | FAIL | FAIL | Static confirmation-handler assertion fails. |
| `tests/test-sel-live.R` | TIMEOUT (30 s) | TIMEOUT (30 s) | Legacy SEL fixture does not finish within the 30-second bound; status remains NOT VERIFIED. |
| `tests/test-sel-oob.R` | FAIL | FAIL | Collector/OOB transport assertion fails. |
| `tests/test-snapshot-history.R` | FAIL | FAIL | Identical-snapshot metadata/metric deduplication assertion fails. |
| `tests/test-workload-policy.R` | FAIL | FAIL | Expected one notification outbox row; observed two. |
| `tests/test_agent_profile.py` | FAIL | FAIL | Two of 59 Python tests fail; management versus CPU legacy-profile expectations. |
| `tests/test_agent_resiliency.py` | FAIL | FAIL | 15 of 47 Python tests fail in installed-package integrity/stager fixture expectations. |

Both current and baseline logs are retained under final/ and baseline-final/. No backend behavior was changed to make these tests green.

The latest maintained run adds tests/test-inventory-filter-composition.R, which fails 9 of its 12 actual-handler/SQLite/keyset assertions. R/read_models.R remains unchanged; an isolated source copy with the proposed two parentheses changes passes 12/12. The correction is approval-gated and has not been applied. The old seven cases plus this newly exposed inherited defect make eight current maintained nonpasses.

## Isolation and reproduction

All maintained R/Python suites run under bubblewrap with a read-only host root, production COPS configuration/state directories masked, private writable temporary state, a private /tmp, an isolated PID namespace, and a separate network namespace containing loopback only. The fixture guard executes before each suite. No test can reach a live node. At most two test processes run concurrently.

Runtime: R 4.5.3, Node 20.20.2, Python 3.12. The system default Python is 3.6.8; legacy subprocesses that explicitly invoke python3 retain that host interpreter. No dependency or system package was installed.

Generated runner and machine-readable evidence: `tests/ui/results/mission-control-pro-regression/`. Commands, exit codes, durations, and complete stdout/stderr are retained per suite. All terminal activity is also appended to `/var/log/cops/session.log`. Generated evidence is ignored by Git.

Reproduce with `python3.12 tests/ui/results/mission-control-pro-regression/run-regressions.py final final`; supplemental cases and baseline comparisons are recorded in their JSON files. Baseline source is selected with `MCP_REGRESSION_SOURCE=/opt/COPS/.worktrees/mission-control-pro-baseline`.

## Source boundary

- R: **170 of 176 files byte-identical to baseline; six presentation exceptions**: R/admin_sections.R, R/app_server.R, R/auth_ui.R, R/docs_public.R, R/notification_ui.R, R/topology.R. No new R source file. app.R is accounted for separately as frontend bootstrap.
- bin: 46 files byte-identical to baseline; changed files: none.
- agent: 32 files byte-identical to baseline; changed files: none.

The six R exceptions are presentation changes: supervised Collection metadata reads and the unchanged ten-field formatter; shared authentication appearance; public-document bootstrap; explicit Appearance section scope; responsive SVG height; and stable Templates parent controls plus a focusable scrolling preview viewport. API handlers, service algorithms, operational collection, schemas, permissions, job semantics and agent/updater source were not rewritten. R/read_models.R remains unchanged. There are 248 byte-identical R/bin/agent source files in total. Generated Python bytecode is excluded. The independent review (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gap-closure/final-runtime-review/source-review.json`) records its earlier five-exception snapshot and 189 browser assertions/six R parses/four JS checks; final source accounting (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gap-closure/whole-click-final-source-accounting.json`) records the later sixth exception and final post-full-run CSS delta.

The URL-state navigation handler now targets administration navigation anchors only; inner input/button clicks retain their existing Shiny behavior without remounting the section. This fixes a browser-proven search-reset bug while preserving route keys and input IDs.

The canonical fixture-seed correction creates rack placements through the existing inventory mutation path so browser rack/drawer tests have data. The same corrected seed is used for baseline and redesigned screenshots. The SWE prompt received heading-level and final-newline formatting repairs only; its instructions are retained.

## Sanity environment findings

The sanity checker intentionally inspected deployed service states, listening ports, cached snapshot/metric health, and a single HTTP application-health response. It ran with the host filesystem read-only and a private writable temporary directory. It did not collect from nodes or mutate infrastructure.

The latest six warnings concern uncommitted work, Development/Production local branch names absent in this checkout, a cached partial Slurm cycle and missing cached CPU/GPU readings on some assets. The prior shared-address warning is absent from this latest read-only snapshot. All required runtime dependencies and recorded renv dependencies were present. No sanity check failed. Complete output is in gap-closure-sanity.log and the command/exit summary in gap-closure-sanity.json.

## Complete maintained-suite results

| Suite | Result | Seconds | Log |
| --- | --- | --- | --- |
| `tests/test-admin-draft.R` | PASS | 1.67 | `tests/ui/results/mission-control-pro-regression/gap-closure-lifecycle/resource-final/tests_test-admin-draft.R.log` |
| `tests/test-admin-sections.R` | PASS | 2.09 | `tests/ui/results/mission-control-pro-regression/gap-closure-lifecycle/resource-final/tests_test-admin-sections.R.log` |
| `tests/test-admin-shell.R` | PASS | 1.79 | `tests/ui/results/mission-control-pro-regression/gap-closure-lifecycle/resource-final/tests_test-admin-shell.R.log` |
| `tests/test-agent-bootstrap.R` | PASS | 6.01 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-agent-bootstrap.R.log` |
| `tests/test-agent-host-actions.R` | PASS | 2.79 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-agent-host-actions.R.log` |
| `tests/test-agent-identity.R` | PASS | 10.57 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-agent-identity.R.log` |
| `tests/test-agent-release-policy.R` | PASS | 7.99 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-agent-release-policy.R.log` |
| `tests/test-agent-transport.R` | PASS | 1.8 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-agent-transport.R.log` |
| `tests/test-agent-ui.R` | PASS | 20.6 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-agent-ui.R.log` |
| `tests/test-agent-update-flow.R` | PASS | 10.64 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-agent-update-flow.R.log` |
| `tests/test-api-first-migration.R` | PASS | 2.7 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-api-first-migration.R.log` |
| `tests/test-api-hardening.R` | PASS | 3.68 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-api-hardening.R.log` |
| `tests/test-app-authorization.R` | PASS | 1.0 | `tests/ui/results/mission-control-templates/after/unit/tests_test-app-authorization.R.log` |
| `tests/test-asset-lifecycle.R` | PASS | 4.62 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-asset-lifecycle.R.log` |
| `tests/test-auth-cas.R` | PASS | 3.0 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-auth-cas.R.log` |
| `tests/test-auth-hardening.R` | PASS | 4.26 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-auth-hardening.R.log` |
| `tests/test-bmc-assignment.R` | PASS | 3.16 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-bmc-assignment.R.log` |
| `tests/test-bmc-creds-observers.R` | PASS | 0.67 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-bmc-creds-observers.R.log` |
| `tests/test-bmc-creds.R` | PASS | 1.19 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-bmc-creds.R.log` |
| `tests/test-bootstrap-integrity.R` | PASS | 14.69 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-bootstrap-integrity.R.log` |
| `tests/test-brand-splash.R` | PASS | 3.15 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-brand-splash.R.log` |
| `tests/test-capability-registry.R` | PASS | 5.67 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-capability-registry.R.log` |
| `tests/test-capability-scope.R` | PASS | 1.17 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-capability-scope.R.log` |
| `tests/test-clusters-ui.R` | PASS | 18.72 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-clusters-ui.R.log` |
| `tests/test-collection-architecture.R` | PASS | 9.08 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-collection-architecture.R.log` |
| `tests/test-collection-freshness.R` | PASS | 0.87 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-collection-freshness.R.log` |
| `tests/test-collection-generation.R` | PASS | 1.26 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-collection-generation.R.log` |
| `tests/test-collection-lease.R` | PASS | 2.84 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-collection-lease.R.log` |
| `tests/test-collection.R` | PASS | 6.02 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-collection.R.log` |
| `tests/test-config-ui.R` | PASS | 1.76 | `tests/ui/results/mission-control-templates/after/unit/tests_test-config-ui.R.log` |
| `tests/test-console-security.R` | PASS | 0.92 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-console-security.R.log` |
| `tests/test-csv-sync-outbox.R` | PASS | 3.85 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-csv-sync-outbox.R.log` |
| `tests/test-custom-rules.R` | PASS | 2.65 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-custom-rules.R.log` |
| `tests/test-directory-lifecycle.R` | PASS | 4.44 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-directory-lifecycle.R.log` |
| `tests/test-display-labels.R` | PASS | 0.73 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-display-labels.R.log` |
| `tests/test-docs-api-first-diagrams.R` | PASS | 1.16 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-docs-api-first-diagrams.R.log` |
| `tests/test-docs-security.R` | PASS | 1.89 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-docs-security.R.log` |
| `tests/test-docs-ui.R` | PASS | 2.34 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-docs-ui.R.log` |
| `tests/test-docs.R` | PASS | 1.57 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-docs.R.log` |
| `tests/test-exporter-status.R` | PASS | 1.08 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-exporter-status.R.log` |
| `tests/test-freeipmi-adapter.R` | PASS | 3.0 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-freeipmi-adapter.R.log` |
| `tests/test-generic-bmc-console.R` | PASS | 1.04 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-generic-bmc-console.R.log` |
| `tests/test-http-api.R` | PASS | 12.41 | `tests/ui/results/mission-control-pro-regression/gap-closure-lifecycle/resource-final/tests_test-http-api.R.log` |
| `tests/test-install-netselect.py` | PASS | 1.21 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-install-netselect.py.log` |
| `tests/test-installer-publish.py` | PASS | 1.82 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-installer-publish.py.log` |
| `tests/test-inventory-edit.R` | PASS | 4.3 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-inventory-edit.R.log` |
| `tests/test-inventory-filter-composition.R` | FAIL | 1.68 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-inventory-filter-composition.R.log` |
| `tests/test-inventory-import.R` | PASS | 1.08 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-inventory-import.R.log` |
| `tests/test-inventory-live-truth.R` | PASS | 5.78 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-inventory-live-truth.R.log` |
| `tests/test-inventory-migrate.R` | PASS | 15.03 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-inventory-migrate.R.log` |
| `tests/test-inventory-profile-migrate.R` | PASS | 4.42 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-inventory-profile-migrate.R.log` |
| `tests/test-inventory-sync.R` | PASS | 4.19 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-inventory-sync.R.log` |
| `tests/test-invitations.R` | PASS | 2.9 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-invitations.R.log` |
| `tests/test-issues-ui.R` | PASS | 16.73 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-issues-ui.R.log` |
| `tests/test-job-store-contention.R` | PASS | 6.88 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-job-store-contention.R.log` |
| `tests/test-jobs-engine.R` | PASS | 3.04 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-jobs-engine.R.log` |
| `tests/test-ledger-concurrency.R` | PASS | 2.77 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-ledger-concurrency.R.log` |
| `tests/test-login-landing-performance.R` | PASS | 11.9 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-login-landing-performance.R.log` |
| `tests/test-migration-report.R` | PASS | 2.61 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-migration-report.R.log` |
| `tests/test-mission-control-collection-process.R` | PASS | 4.28 | `tests/ui/results/mission-control-pro-regression/gap-closure-lifecycle/resource-final/tests_test-mission-control-collection-process.R.log` |
| `tests/test-mission-control-collection.R` | PASS | 2.16 | `tests/ui/results/mission-control-pro-regression/gap-closure-lifecycle/resource-final/tests_test-mission-control-collection.R.log` |
| `tests/test-mission-control-renderers.R` | PASS | 23.34 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-mission-control-renderers.R.log` |
| `tests/test-network-flow.R` | PASS | 25.14 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-network-flow.R.log` |
| `tests/test-network-report.R` | PASS | 1.72 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-network-report.R.log` |
| `tests/test-network-tree.R` | PASS | 22.27 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-network-tree.R.log` |
| `tests/test-node-drawer-ui.R` | PASS | 19.14 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-node-drawer-ui.R.log` |
| `tests/test-node-ui-helpers.R` | PASS | 19.4 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-node-ui-helpers.R.log` |
| `tests/test-notification-deliveries.R` | PASS | 2.01 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-notification-deliveries.R.log` |
| `tests/test-notification-delivery.R` | PASS | 2.87 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-notification-delivery.R.log` |
| `tests/test-notification-engine.R` | PASS | 8.86 | `tests/ui/results/mission-control-templates/after/unit/tests_test-notification-engine.R.log` |
| `tests/test-notification-slurm.R` | PASS | 3.73 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-notification-slurm.R.log` |
| `tests/test-notification-templates.R` | PASS | 10.3 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-notification-templates.R.log` |
| `tests/test-notification-ui.R` | PASS | 5.06 | `tests/ui/results/mission-control-templates/after/unit/tests_test-notification-ui.R.log` |
| `tests/test-notifications.R` | PASS | 3.38 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-notifications.R.log` |
| `tests/test-oob-collect.R` | PASS | 1.88 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-oob-collect.R.log` |
| `tests/test-oob-provider.R` | PASS | 8.42 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-oob-provider.R.log` |
| `tests/test-optimistic-merge.R` | PASS | 1.98 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-optimistic-merge.R.log` |
| `tests/test-p3-scale.R` | PASS | 11.2 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-p3-scale.R.log` |
| `tests/test-pagination.R` | PASS | 2.73 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-pagination.R.log` |
| `tests/test-password-auth.R` | PASS | 4.61 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-password-auth.R.log` |
| `tests/test-power-safety.R` | FAIL | 1.38 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-power-safety.R.log` |
| `tests/test-profile-contract.R` | PASS | 2.67 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-profile-contract.R.log` |
| `tests/test-public-docs.R` | PASS | 75.59 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-public-docs.R.log` |
| `tests/test-public-reports.R` | PASS | 1.14 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-public-reports.R.log` |
| `tests/test-rack-pdu.R` | PASS | 18.86 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-rack-pdu.R.log` |
| `tests/test-rack-placements.R` | PASS | 4.62 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-rack-placements.R.log` |
| `tests/test-racks-workspace-ui.R` | PASS | 27.18 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-racks-workspace-ui.R.log` |
| `tests/test-report.R` | PASS | 3.69 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-report.R.log` |
| `tests/test-reports-retirement.R` | PASS | 0.83 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-reports-retirement.R.log` |
| `tests/test-retired-assets.R` | PASS | 19.46 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-retired-assets.R.log` |
| `tests/test-rule-engine.R` | PASS | 5.78 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-rule-engine.R.log` |
| `tests/test-rule-suggested-name.R` | PASS | 1.97 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-rule-suggested-name.R.log` |
| `tests/test-runtime-hardening.R` | PASS | 2.84 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-runtime-hardening.R.log` |
| `tests/test-sel-live.R` | TIMEOUT (30 s) | 30.04 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-sel-live.R.log` |
| `tests/test-sel-oob.R` | FAIL | 0.88 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-sel-oob.R.log` |
| `tests/test-sel-service.R` | PASS | 0.89 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-sel-service.R.log` |
| `tests/test-service-rules.R` | PASS | 4.97 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-service-rules.R.log` |
| `tests/test-site-config.R` | PASS | 0.81 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-site-config.R.log` |
| `tests/test-slurm-collection.R` | PASS | 1.85 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-slurm-collection.R.log` |
| `tests/test-snapshot-history.R` | FAIL | 2.19 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-snapshot-history.R.log` |
| `tests/test-snapshot-sync.R` | PASS | 4.19 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-snapshot-sync.R.log` |
| `tests/test-snmp-pipeline.R` | PASS | 3.11 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-snmp-pipeline.R.log` |
| `tests/test-source-loader.R` | PASS | 0.95 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-source-loader.R.log` |
| `tests/test-startup-guard.R` | PASS | 0.92 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-startup-guard.R.log` |
| `tests/test-telemetry-drain.R` | PASS | 4.02 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-telemetry-drain.R.log` |
| `tests/test-telemetry-status.R` | PASS | 3.02 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-telemetry-status.R.log` |
| `tests/test-theme-state.R` | PASS | 1.78 | `tests/ui/results/mission-control-pro-regression/gap-closure/final/tests_test-theme-state.R.log` |
| `tests/test-topology-psu.R` | PASS | 2.07 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-topology-psu.R.log` |
| `tests/test-ui-stability.R` | PASS | 0.69 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-ui-stability.R.log` |
| `tests/test-user-api.R` | PASS | 6.85 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-user-api.R.log` |
| `tests/test-user-permissions.R` | PASS | 2.52 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-user-permissions.R.log` |
| `tests/test-user-registry.R` | PASS | 2.65 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-user-registry.R.log` |
| `tests/test-user-warnings.R` | PASS | 9.64 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-user-warnings.R.log` |
| `tests/test-validators.R` | PASS | 16.23 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-validators.R.log` |
| `tests/test-vnc-console.R` | PASS | 1.21 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-vnc-console.R.log` |
| `tests/test-workload-api.R` | PASS | 5.29 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-workload-api.R.log` |
| `tests/test-workload-notify-ui.R` | PASS | 0.76 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-workload-notify-ui.R.log` |
| `tests/test-workload-policy.R` | FAIL | 3.73 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test-workload-policy.R.log` |
| `tests/test_agent.py` | PASS | 3.87 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_agent.py.log` |
| `tests/test_agent_bmc_detect.py` | PASS | 0.54 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_agent_bmc_detect.py.log` |
| `tests/test_agent_directory_lookup.py` | PASS | 0.56 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_agent_directory_lookup.py.log` |
| `tests/test_agent_profile.py` | FAIL | 4.55 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_agent_profile.py.log` |
| `tests/test_agent_resiliency.py` | FAIL | 4.37 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_agent_resiliency.py.log` |
| `tests/test_agent_util.py` | PASS | 0.6 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_agent_util.py.log` |
| `tests/test_cops_api.py` | PASS | 0.98 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_cops_api.py.log` |
| `tests/test_edge_concurrency.py` | PASS | 4.88 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_edge_concurrency.py.log` |
| `tests/test_edge_progress.py` | PASS | 0.57 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_edge_progress.py.log` |
| `tests/test_edge_substitution.py` | PASS | 0.54 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_edge_substitution.py.log` |
| `tests/test_hardware.py` | PASS | 0.64 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_hardware.py.log` |
| `tests/test_infra_drawer.R` | PASS | 2.27 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_infra_drawer.R.log` |
| `tests/test_install_modes.R` | PASS | 1.02 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_install_modes.R.log` |
| `tests/test_mgmt_routes.R` | PASS | 1.1 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_mgmt_routes.R.log` |
| `tests/test_netselect.py` | PASS | 0.58 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_netselect.py.log` |
| `tests/test_snmp_collector.R` | PASS | 2.36 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_snmp_collector.R.log` |
| `tests/test_transport_retirement.py` | PASS | 1.38 | `tests/ui/results/mission-control-pro-regression/gap-closure-complete/resume-final/tests_test_transport_retirement.py.log` |

## Seed placement audit

An isolated seed-only execution passed actual in-process API checks: unr001, unr002 and unr003 appear in both assets and inventory placement=not_placed results, have no canonical rack_placements rows, and retain blank inventory rack/RU. node340 remains KH03 / U4 with effective BMC 192.0.2.40. Direct live sync completed without an error (changed=false; csv_exported=true).

Observed fixture counts: 52 unplaced live assets, 54 unplaced inventory rows, registry landing count 52, and hydrated Racks Not placed KPI 0. The difference follows existing source scopes: the Racks summary counts unplaced names in the merged telemetry snapshot, and this eight-node snapshot contains only placed nodes; the registry-only unr001..003 rows are still available to Inventory. No backend counting logic was changed.

Evidence: seed-placement-audit.json and seed-confirmed/explicit/ log under the regression results directory. This seed audit is an additional fixture check, separate from the maintained 135-suite count.

## Unexecuted checks and functionality

- `tests/test-deployment-tools.R`: Copies actual deployment trees into multi-GB backup artifacts; outside appearance-change verification scope.
- `tests/test-fresh-node-e2e.sh`: Installer lifecycle is unchanged; no install/service lifecycle exercise performed.
- `tests/testthat/test-auth.R`: Legacy separate testthat harness is outside the maintained top-level regression runner; current plain-R auth suites and fixture roles exercised.
- `tests/bench-scale.R`: Optional standalone benchmark was not run; maintained test-p3-scale.R synthetic benchmark was executed.

Live CAS/SSO exchange, physical BMC/VNC/SOL connectivity, actual email delivery, production operational writes, default-isolation email resources, cold Templates startup and every possible role/capability combination remain NOT VERIFIED. No unsafe infrastructure action was executed to test visual styling. Real power, reboot, shutdown, drain, SEL-clear, retirement, enrollment, update, and reprofile operations were not dispatched. The three unchanged backend defects and review-only proposals remain approval decisions in the backend scope index (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-backend-proposals/INDEX.md`).

## Diagnostic evidence retained

The initial broad diagnostic sweep recorded 103 PASS / 20 FAIL / 2 SKIP across 125 suites. Many initial failures came from conflicting harness aliases or a missing writable /tmp for subprocesses; isolation was corrected without application changes. An intermediate network result selected an absolute read-only cached snapshot after a path override was removed; that result is explicitly discarded. Final network checks use exactly four synthetic nodes. The final consolidated results supersede initial diagnostics and include subsequent documentation and fixture corrections.

The authoritative maintained count is the 135 unique per-suite records in gap-closure-summary.json, with final notification reruns identified in the table. Earlier summary.json and phase records describe their earlier snapshots. All attempts remain reviewable through their machine-readable phase files and terminal transcript.
