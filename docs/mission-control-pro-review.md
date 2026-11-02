# Mission Control Pro implementation review

> Historical implementation evidence: the frontend and Inventory fix are now on main. See [the approved verification and deployment follow-up](mission-control-pro-deployment.md) for current source, test results, remaining limits and activation status. Counts and approval statements below describe the earlier run.

Acceptance status: **PARTIALLY VERIFIED**. Final comprehensive browser evidence is **280/280**, Templates **81/81**, and the maintained set **127/135** with eight explicit nonpasses. Collection cleanup passes **15/15** actual-process and **40/40** descendant-aware browser checks. Three inherited backend defects remain unchanged pending a scope or documented-exception decision: Inventory filter composition, Collection failure tally and restricted workload-overview evidence masking. The production checks below remain unverified; publication is on hold.

Prepared in the isolated mission-control-pro worktree from 99059346. No implementation commit, main update, deployment or service restart has been performed by this migration. The user's later main-publication request is conditional on readiness.

## SOFTWARE-WIDE IMPACT

The existing Shiny application remains the functional authority. Mission Control Pro provides light/dark tokens, shell/card/table/rack/network/drawer styling and browser-local appearance persistence. Existing input/output IDs, API contracts, permissions, operational values, units, data palettes, report generators and job/collection semantics remain in place.

Browser-proven repairs also cover Fleet containment, full authentication value wrapping, correct badge foreground contrast, Appearance section scope, responsive SVG height, authentication canvas inheritance, anchor-only Administration navigation, reachable Inventory pointer menus, first-entry lazy network binding and narrow VM-table scrolling. These retain data and existing handlers rather than replace controls.

Collection status computation is now scheduled outside Shiny's event loop through one supervised session child. Its existing service and all ten fields are unchanged. Loading, Error/Retry, generation cancellation and a 180-second deadline make the same local read responsive. An aborted-bootstrap audit found six surviving cache-warm fork descendants from the new worker. The repaired bootstrap skips only the parallel warm call and passes 15/15 actual-process plus 40/40 descendant-aware actual-browser checks. The original fixture stall was **67,906 ms**; first Auth in the final resource-aware browser run is **124 ms light / 350 ms dark** while the child runs.

## SOURCE BOUNDARY AND WIRING

There are **170 unchanged R source files and six presentation exceptions out of 176**: R/admin_sections.R, R/app_server.R, R/auth_ui.R, R/docs_public.R, R/notification_ui.R and R/topology.R. No R source file was added. All 46 operational bin source files and 32 agent/updater source files are byte-identical to baseline; generated Python bytecode is excluded from this source comparison. R/read_models.R and backend service algorithms are unchanged.

The existing app asset order remains design system → shared styles → brand → theme, followed by lazily loaded feature styles. The existing manifest loads the affected R helpers and processx was already used by the application. No new backend service, route, schema or runtime dependency is introduced.

The independent runtime review (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gap-closure/final-runtime-review/source-review.json`) records its earlier source snapshot. Its 189/189 browser assertions, six R parses and four JS syntax checks pass, with no additional material issue found within that scope. Final source accounting (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gap-closure/whole-click-final-source-accounting.json`) records the later Templates change and exact final CSS coverage.

The theme control keeps its existing ID and storage key, binds dynamic appbars once and leaves semantic palettes intact. Administration links retain route keys and the legacy config_tabs mirror. Ordinary input/button/tab clicks no longer resolve section-wrapper metadata as navigation.

The Collection child evaluates canonical app_sources expressions in order with production/fixture guards and fixed argument vectors. It skips only the top-level parallel cache-warm call while retaining the compiled sequential loader. No operational job is created. The actual-process 15/15 regression proves no descendants survive bootstrap cancellation, reset, session closure or normal completion; the actual-browser 40/40 followup also proves all six worker generations and RDS files disappear, and an independent post-harness scan finds no recorded PID/start identity, processx marker or fixture parent remaining. Child output is discarded and private RDS files are removed.

## TARGETED TESTS

These are separate executed suites; totals are not merged into a software-wide acceptance percentage.

| Check | Current evidence |
| --- | --- |
| Appearance/prepaint/keyboard/dynamic appbar | **275/275 PASS** |
| Actual CSS/deferred cascade/palettes/contrast/containment | **85/85 PASS** |
| Actual Appearance/topology/authentication/PDU renderers | **9/9 R + 141/141 Chromium PASS**; earlier baseline before PDU extension 3/7 + 70/121 |
| Actual Administration URL-state script | **27/27 PASS**; baseline 11/27 |
| Expanded restricted roles and workload masking | **161/163**; original 65/65 preserved; two overview-evidence API privacy failures |
| Actual login, both appearances/four widths | **103/103 PASS** |
| Final Administration routing and Assets search | **58/58 PASS**, 16 captures |
| Full actual pending-change workflow, both appearances | **21/21 PASS** |
| Exact ten Collection fields versus independent unchanged service | **8/8 PASS** |
| Collection controller and actual process lifecycle | Controller **PASS**; real-process **15/15 PASS** (pre-fix 5/15); actual-browser **40/40 PASS** |
| Network/VM closure | **174/174 PASS**: actual app 76/76, network-ready 67/67, R VM table 31/31 |
| Inventory row-menu pointer/keyboard/popover/fallback | **77/77 PASS**; baseline 41/77 |
| Dedicated pointer-required Inventory roundtrip | **19/20 light and 19/20 dark**; remaining combined-filter failure |
| Canonical Inventory mutation → HTTP → PDU rail → actual SNMP drawer | **31/31 PASS**, both appearances |
| Final Templates controls, exact preview bytes, zoom and complete native scrolling | **81/81 PASS**, both modes/all four widths |

All listed current browser checks report zero console/page errors. They include actual controls and service/API reads where stated; the URL-state script regression uses a recording Shiny adapter and is not presented as an operational backend test.

## BROWSER AND CROSS-MODULE EVIDENCE

The original main sweep captured all **72 primary combinations**: nine workspaces, two appearances and four viewport sizes. Its raw result remains **1998/2037**, zero browser errors. Later focused evidence closes specific failures without erasing timestamp, transient-state, artifact-size or earlier rendering diagnostics. Fresh login evidence is 103/103.

The earlier Administration 49/52 result had three failed mounts and therefore skipped six follow-on assertions. All seven routes now pass in each appearance for **58/58**. Fresh first-visit Auth/Users/Boundary navigation is responsive while Collection metadata runs. The real pending workflow proves edit, review, Keep editing, Discard/revert, cancel-navigation preservation, accept-discard navigation and unchanged persisted Security configuration without dispatching its actual save.

The raw async Administration aggregate is **58/61**. One pending-bar render timing assertion and two CSS-uppercase label comparisons were calibrated against actual server rendering and DOM source text; separate real-browser followups pass **21/21** and **8/8**. The raw failed aggregate and a SIGTERM-interrupted diagnostic are retained, not silently recast as green.

All ten Collection labels, units and values equal an independent unchanged-service read in both appearances, and toggling appearance leaves that metadata identical. Screenshots show the complete summary. Earlier direct worker PID/RDS removal assertions missed six reparented cache-warm fork descendants after an active-session-close bootstrap. The source repair passes a separate 15/15 actual-process regression and 40/40 actual-browser checks in both modes. The post-harness audit verifies every recorded PID/start identity including zombies, all exact processx markers, the original fixture parent and private result removal; none remains, and no fallback cleanup signal was needed. Old fixture leftovers were cleaned with exact PID/start/environment guards, without touching production.

[The Network/VM report](mission-control-pro-network-vms.md) records **174/174**, 50 screenshots and two traces. It covers first-entry flow, nested expansion, node-to-Topology routing, conditional ordinary-profile host/guest/standalone identity, on-demand loopback VM API reads and access to every VM-table column at 390px. No VM lifecycle operation was executed.

The Inventory pointer repair preserves original row actions, payloads and delegated handlers. Current light/dark roundtrips require real pointer activation and pass confirmation, canonical placement, identity preservation, reload, rack rendering and byte-identical CSV export. The frontend does not emulate server pagination with a client-only filter.

Templates no longer rerenders its parent when its selected input changes: the parent reads that value through isolate, while the child preview stays reactive. The unchanged iframe sits inside a labeled focusable scroll viewport. Scoped min-width sizing, subject wrapping and the 960px grid breakpoint preserve all original HTML/text/sandbox bytes and contain 125%/150% previews at 1920/1440/768/390px in both appearances. Real keyboard and bounded horizontal gestures reach the final right edge within 1px. The cold-start timeout is retained; warm direct-link recovery is not a cold-start resolution claim.

The 500-node synthetic navigation run remains **12/12**, zero unexpected browser errors. Recorded transitions are Hardware Issues 1471 ms, Clusters 1726 ms, Network 1973 ms, Jobs 248 ms, Config 882 ms and Racks revisit 211 ms. This is bounded fixture evidence, not a live fleet benchmark.

## KNOWN BACKEND LIMITATIONS AND APPROVAL

Three inherited backend limitations are explicit and await scope approval:

- The Collection status service's repeated non-ready binding tally applies arithmetic to character output from cops_or_dash. The old renderer swallowed the exception; the new presentation displays Error with Retry. The service is untouched. A separate guarded all-bound metadata fixture supplies legitimate TEST-NET map fallbacks and dummy fixture credential bindings to verify the unchanged successful service path.
- Inventory's Not placed predicates compose an unparenthesized OR with other AND predicates. Missing placement plus Find still shows extra rows despite the correct frontend request. The actual handler/SQLite/keyset regression is **3/12**; an isolated two-parentheses proposal is **12/12**. The proposal is reviewable, but **R/read_models.R remains unchanged pending explicit backend-scope approval**.
- Restricted workload overview serializes raw source usernames inside recent findings' evidence_json without reveal permission. Actual restricted Users/Processes API and DOM masking pass, and all original 65 role assertions remain green. The two overview API failures, one per appearance, keep the expanded role result at **161/163** with 32 captures and zero browser errors. Neither permissions nor backend masking was changed to hide this result.

Neither Inventory browser run is reported as 20/20. None of the three defects is concealed by fabricated values, client-only filtering or a changed permission decision.

The review-only backend index (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-backend-proposals/INDEX.md`) provides all three unapplied patches and exact current/proposed comparisons: Inventory 3/12→12/12, Collection tally 8/20→20/20, and structured Workload evidence store 18/29→29/29 plus REST 12/15→15/15. The Workload proposal does not claim arbitrary prose, notification-history or search-inference privacy. These are approval choices, not applied application changes.

## FULL REGRESSION

The full 135-suite table and all eight current nonpasses are listed in [the regression report](mission-control-pro-regression.md). Earlier 125/132 and 126/134 maintained snapshots remain historical evidence.

The final maintained set is **127/135**, merging the completed 134-suite set, the new actual-process suite and related reruns. Eight nonpasses remain: seven baseline-reproduced cases plus the new test exposing inherited Inventory filter composition. Final related checks pass **9/9**, and the last notification/config/auth set **4/4**. All **177 R files and 21 browser scripts** pass syntax checks; six frontend suites pass **562/562** after explicit existing Playwright resolution. Read-only sanity reports **74 PASS / 6 WARN / 0 FAIL / 2 SKIP**. The ledger identifies the actual source snapshots and attempts; it does not imply a fresh run of every suite after every presentation edit.

The final comprehensive browser run passes **280/280**, with raw, unexpected and ignored error arrays all empty. The fixture uses a sealed cache of genuine public images, Chromium's fixture-only --disable-site-isolation-trials flag, and trace snapshots disabled. Application sandbox and template bytes are unchanged. The separate **10/10** sandbox reproduction identifies the trace-snapshot diagnostic; default production browser isolation/email-resource loading remains **NOT VERIFIED**.

Only the Templates grid breakpoint changed after that run, from 760px to 960px to fix 18px overflow at 768px. Reconstructing the previous stylesheet matches the recorded full-run hash; the other 18 recorded files match. Final **81/81** focused checks cover the resulting rule at all four widths. The earlier **263/276**, **279/280**, **267 executed/incomplete** and original mount-timeout results remain intact. Templates raw **36/47**, **51/55**, **59/59**, **0/1 incomplete** and **67/79** attempts are retained with their specific calibration, containment and startup limitations. No failed aggregate is recast as green.

## UNVERIFIED

No live node operation, deployment, restart, package update, fleet rollout, real CAS/SSO exchange, physical BMC/SOL/VNC session, email delivery or production restore was performed. Screenshot/DOM evidence does not certify every conditional hardware/profile/role state, tooltip, export combination or operational action.

The control ledger distinguishes discovered controls from actual driven semantics. The unresolved Inventory filter, inherited Collection tally error, restricted overview evidence leak, cold Templates startup, default-isolation email-resource loading and all unexecuted production workflows remain acceptance limitations. The exercised warm fixture paths pass; cold-start reliability remains unverified and the backend scope/exception decision is still outstanding.

The retained cold 0/1 trace and prior 81/81 attempt contain opaque about:blank localStorage SecurityErrors before page-level listeners attached, so their empty errors arrays do not mean those traces were error-free. The prior 81/81 is retained in after-context-observer-gap. The final 81/81 uses a test-only opaque-page storage guard and context-wide console/weberror capture attached before any page is created; both arrays are empty and application R/CSS is unchanged. Causation of the earlier 45-second cold mount timeout remains unproven.

The requested documentation branch is no longer advertised remotely; its skill and complete prompt exist in history and were read before edits. No interactive preview was supplied, so pixel comparison against that preview is unverified.

Backend service algorithms remain unchanged. New source-backed [light](diagrams/mission-control-collection-status-light.svg) and [dark](diagrams/mission-control-collection-status-dark.svg) SVGs document supervised Collection presentation, private-result handling and the required cleanup lifecycle alongside the implementation record. The actual-process and browser cleanup proofs are recorded above.

## Deliverables

- `Implementation diff` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-delivery/implementation.diff`), regenerated during final packaging.
- `Light Racks screenshot` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-after/light/1920/Racks.png`), `dark Racks screenshot` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-after/dark/1920/Racks.png`) and `responsive gallery` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gallery.html`).
- `Light ten-field Collection screenshot` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-admin-async/light/1440/collection-fields-verified.png`) and `dark counterpart` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-admin-async/dark/1440/collection-fields-verified.png`).
- Final worker verification `light fields` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-admin-resources/light/1440/collection-final-fields.png`), `dark fields` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-admin-resources/dark/1440/collection-final-fields.png`), `40/40 result` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-admin-resources/results.json`) and independent harness cleanup (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-admin-resources/harness-cleanup.json`).
- [Parity/unverified ledger](mission-control-pro-parity.md), [regression results](mission-control-pro-regression.md), [implementation record](mission-control-pro-implementation.md) and [Network/VM report](mission-control-pro-network-vms.md).
- Evidence bundle `../tests/ui/results/mission-control-pro-delivery/mission-control-pro-evidence.tar.gz` (historical artifact not retained in this checkout; regenerated during final packaging).
