# Mission Control Pro implementation record

> Historical implementation evidence: the frontend and Inventory fix are now on main. See [the approved verification and deployment follow-up](mission-control-pro-deployment.md) for current source, test results, remaining limits and activation status. Counts and approval statements below describe the earlier run.

Acceptance status: **PARTIALLY VERIFIED**. Final comprehensive browser checks pass **280/280**, Templates checks pass **81/81**, and the maintained set is **127/135** with eight explicit nonpasses. Collection cleanup passes **15/15** actual-process and **40/40** descendant-aware browser checks. Three inherited backend defects still require a scope or documented-exception decision: Inventory filter composition, Collection failure tally and restricted workload-overview evidence masking. Production workflows listed below remain unverified; nothing has been committed, pushed or deployed.

The implementation is prepared in the isolated mission-control-pro worktree from base 99059346. The requested documentation branch is no longer advertised remotely; its skill (4a8eb966) and complete SWE prompt (7543757f) exist in this history and were read before application edits. No interactive preview was supplied, so the skill's explicit tokens provide the visual reference and existing COPS source remains the functional authority.

## Phase 0 and preservation boundary

[The parity matrix](mission-control-pro-parity.md) and machine-readable source inventory were created before application edits. They identify fields, units, permissions, controls, exports, data sources and before/after evidence. All 72 primary combinations were captured: nine workspaces, light/dark and 1920×1080, 1440×900, 768×1024 and 390×844.

Existing Shiny input/output IDs, route keys, API models, authorization, operational collection, job semantics, report generation and data palettes remain in place. No production values were replaced by sample values. The changes cover appearance and browser-proven presentation/wiring defects; the proposed Inventory SQL correction has not been applied.

The final R source boundary has **170 byte-identical files and six changed presentation files out of 176**, with no new R source file:

| File | Change |
| --- | --- |
| R/admin_sections.R | Session-child helpers and the unchanged ten-field Collection status formatter |
| R/app_server.R | Explicit Appearance palette-section scope; asynchronous Collection status presentation |
| R/auth_ui.R | Shared canvas and muted-text tokens for existing authentication forms |
| R/docs_public.R | Shared appearance bootstrap for public documentation |
| R/notification_ui.R | Preserve parent Templates controls when selection changes; labeled focusable viewport around the unchanged preview iframe |
| R/topology.R | Responsive SVG height expressed as CSS instead of an invalid SVG attribute |

All 46 operational bin source files and 32 agent/updater source files remain byte-identical to baseline. Generated Python bytecode is not source. The existing source manifest still loads these R modules; processx was already an application dependency. The independent runtime review (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gap-closure/final-runtime-review/source-review.json`) records the earlier reviewed snapshot, 189/189 browser assertions, six R parses and four JS syntax checks; it found no additional material issue within that scope. Final source accounting (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gap-closure/whole-click-final-source-accounting.json`) records the later Templates presentation repair and exact coverage of the final CSS change.

## Appearance ownership

CSS loads Bootstrap/Shiny dependencies, design-system.css, styles.css, brand/cops-brand.css and then authoritative theme.css. Authenticated feature styles load through the existing cache manifest and consume the shared tokens. They retain the physical rack geometry, source-driven state/profile/cluster colors and continuous metric palettes.

The browser restores the existing cops-theme preference before external styles paint, handles invalid or inaccessible storage, maintains the toggle's accessible label/pressed state and binds dynamically replaced appbars once. Login and standalone public documentation use the same appearance. Appearance selection does not rewrite operational color-scheme configuration.

Scoped presentation repairs preserve full data access: Fleet's direct tabset can shrink without clipping tables; complete authentication timestamps wrap; existing renderer-selected badge text remains readable; the contrast preview receives its existing section explicitly; and topology keeps its viewBox, component relationships and metadata with standards-compliant responsive height.

Administration navigation now targets actual navigation anchors. Ordinary input, button and nested-tab clicks retain their existing Shiny behavior and no longer remount the enclosing section. The Inventory action menu preserves its original controls, row payloads, input IDs and delegated handler while escaping sticky-cell/scroll-container stacking through native Popover or a positioned fallback.

Templates selection now isolates the selected value when building the parent panel, so the parent no longer recreates its controls and resets Mobile/zoom choices. The child preview remains reactive. A labeled, focusable scroll viewport retains the existing iframe, exact HTML/text and sandbox. Scoped grid sizing, subject wrapping and a 960px collapse breakpoint contain scaled previews; keyboard and bounded horizontal gestures reach the complete right edge within 1px. The final 81/81 checks cover both appearances, all four widths and 125%/150% zoom. No email is sent. Warm direct-link controls recover, but the earlier cold-start timeout remains a diagnostic; this is not a claim that cold startup is fixed.

## Collection status scheduling

First Auth/Users/Network-boundary visits were queued behind the Collection summary's synchronous local metadata read. WebSocket/Rprof evidence measured **67,906 ms** in the original cfg_oob_summary recalculation through the existing status service and inventory-wide identity resolution.

The presentation now invokes the same cops_oob_collection_status service in one supervised, session-bound Rscript child. It shows honest Loading or Error/Retry, polls without blocking Shiny, cancels obsolete generations and enforces a 180-second deadline. Its cleanup helper stops/reaps the direct child and deletes its private RDS result on cancellation, permission loss or session end. An aborted-bootstrap audit found six cache-warm fork descendants from the new presentation worker. Its bootstrap now evaluates the canonical app_sources expressions in order while skipping only the top-level parallel cache-warm call; the compiled sequential loader remains intact. The actual-process regression passes 15/15, versus 5/15 on the exact pre-fix helper, with no surviving descendants across bootstrap cancellation, reset, session closure and normal completion. The actual browser followup passes 40/40 in both appearances: all six worker generations, their recorded PID/start identities, exact processx markers and private RDS files disappear after reset, completion or active bootstrap session closure. Its independent post-harness scan also finds the original fixture parent gone, with no surviving worker identity/marker and no fallback signal needed. Child output uses discard sinks; raw credentials or child diagnostics are not emitted to the browser. No operational job is registered and no service algorithm or permission rule is changed.

The source-backed flow is documented in [light SVG](diagrams/mission-control-collection-status-light.svg) and [dark SVG](diagrams/mission-control-collection-status-dark.svg), with its [editable specification](diagrams/mission-control-collection-status.architecture.json). It shows presentation scheduling, local metadata reads and the cleanup lifecycle; the 15/15 process and 40/40 actual-browser checks above verify its bounded cleanup behavior. No operational collection is dispatched.

All **ten existing fields** retain their original labels, units, values and formatting: FreeIPMI, Collection mode, BMC bindings, Credential coverage, Reachable BMCs, IPMI 2.0 / 1.5, Last sweep, Stale assets, Failures and Concurrency. First Auth in the final resource-aware browser run takes **124 ms light / 350 ms dark** during an active read. Earlier route-probe measurements are Users **333/352 ms** and Boundary **422/313 ms**.

The ordinary mixed fixture exposed an inherited service error: the repeated non-ready binding tally applies arithmetic to a character value after cops_or_dash. The old renderer swallowed that exception and returned unavailable status; the new renderer exposes Error with Retry. **That backend bug remains unchanged.** A separate guarded all-bound metadata fixture uses explicit TEST-NET map fallbacks and the existing dummy credential profile; it changes no placement, profile or snapshot records and contacts no endpoint. Successful field verification compares the rendered output with an independent read of the unchanged service.

Reproduce the isolated lifecycle checks with `Rscript --vanilla tests/test-mission-control-collection-process.R` and `./bin/cops-ui-verify --driver mission-control-admin-resources.js`. The browser driver first invokes mission-control-collection-seed.R with the guarded harness WORK path to prepare the all-bound metadata fixture; running an ordinary mixed fixture without that preparation hits the unchanged tally defect. It retains PID/start ticks and processx markers for reset, completion and session closure. The independent post-harness audit is reproduced by `bash tests/ui/results/mission-control-admin-resources/run.sh`, retained with harness-cleanup.json in the evidence bundle.

## Current focused verification

Counts below are separate executed suites, not a combined claim of complete application coverage. Browser console/page errors are zero in each current candidate row.

| Check | Actual result | Evidence under tests/ui/results |
| --- | --- | --- |
| Appearance persistence/prepaint/keyboard/dynamic appbar | **275/275 PASS** | mission-control-pro-theme/after.log |
| Actual foundation/deferred CSS, palettes, contrast and containment | **85/85 PASS** | mission-control-pro-theme/css-results.json |
| Expanded restricted-role shell/Racks/Jobs/HTTP and workload masking | **161/163**; original **65/65** preserved; two overview-evidence privacy failures | mission-control-roles/results.json |
| Actual contrast/topology/authentication/PDU renderers | **9/9 R + 141/141 Chromium PASS** | mission-control-pro-theme/renderers-after/ |
| Actual Administration URL-state script and guards | **27/27 PASS**, baseline 11/27 | mission-control-pro-theme/url-state-after/results.json |
| Actual final login, both appearances/all four widths | **103/103 PASS**, eight captures | mission-control-login-after/results.json |
| Actual Administration navigation and Assets search | **58/58 PASS**, 16 captures | mission-control-admin-switch/results.json |
| Complete real pending-change workflow, both appearances | **21/21 PASS** | mission-control-admin-async/pending-followup-results.json |
| Exact Collection fields and unchanged values across appearances | **8/8 PASS** | mission-control-admin-async/field-followup-results.json |
| Collection child lifecycle/controller and real process tree | Controller **PASS**; actual-process **15/15 PASS** (pre-fix 5/15); actual-browser **40/40 PASS** | tests/test-mission-control-collection.R; tests/test-mission-control-collection-process.R; mission-control-pro-gap-closure/collection-resource-proof/ |
| Final actual Collection worker cleanup and unchanged ten-field metadata, both appearances | **40/40 PASS**; independent post-harness identity/marker/parent cleanup **PASS**, no fallback signals | mission-control-admin-resources/results.json; harness-cleanup.json |
| Network/VM gap closure | **174/174 PASS**, 50 screenshots/two traces | mission-control-network-vms/summary.json |
| Inventory pointer menu, native/fallback, both appearances | **77/77 PASS**, baseline 41/77 | mission-control-pro-inventory/row-menu-after/results.json |
| Actual Inventory roundtrip starting light, pointer required | **19/20 PASS**, one combined-filter failure | mission-control-inventory-edit-light/results.json |
| Actual Inventory roundtrip starting dark, pointer required | **19/20 PASS**, one combined-filter failure | mission-control-inventory-edit-dark/results.json |
| Canonical Inventory mutation preserves configured PDU rail, metadata and actual SNMP drawer | **31/31 PASS**, both appearances | mission-control-pdu-persistence/results.json |
| Final Templates selection, preview preservation, four widths, zoom and complete native scrolling | **81/81 PASS**, both appearances | mission-control-templates/after/results.json |

The original main parity sweep remains **1998/2037** with zero browser errors. Raw timestamps, artifact sizes, transient states and pre-repair failures remain available. The asynchronous Administration run retains its raw **58/61** result: one pending-bar render race and two CSS-uppercase label comparisons were test-calibration failures. Actual-browser **21/21** pending and **8/8** DOM-text field followups close those specific checks; the raw result was not deleted. The earlier SIGTERM-interrupted run is also retained separately. Templates evidence exercises three selection actions and its initial/warm preview; it does not claim every catalog entry was driven. Strict warm readiness is 13.341s light / 5.851s dark, with real srcdoc and settled identities present.

For the sealed Templates fixture, first run `python3.12 tests/ui/cache-preview-assets.py` to cache the exact public image referenced by the unchanged email wrapper with provenance/hash. Then run `COPS_TEMPLATE_PROOF_PHASE=after ./bin/cops-ui-verify --driver mission-control-templates.js`. No email is sent; the browser flag and default-isolation limitation below apply.

The Network/VM followup covers first-entry lazy flow, subnet/hardware/cluster expansion, node-to-Topology routing, ordinary-profile hypervisor/guest/standalone evidence, full guest UUID/type/host identity and on-demand VM reads. It also proves native scrolling reaches the final OS column at 390px in both appearances. Existing profile classification remains independent of virtualization evidence. See [the dedicated report](mission-control-pro-network-vms.md).

The Collection controller test exercises the actual server block with controllable child completion: hidden-page deferral, no overlap, canceled generations, successful completion, crash, malformed result, timeout, Retry, permission loss and direct-child session-end cleanup. Earlier browser assertions checked only the direct worker PID/private result and missed six reparented cache-warm fork descendants from the aborted JNGbbd bootstrap. The repair is now covered by the separate actual-process 15/15 regression; all six old fixture descendants were cleaned only after exact PID/start/environment guards. Production processes were untouched. The current descendant-aware actual-browser run passes 40/40. Its separate post-harness audit checks recorded PID/start identities including zombies, exact processx markers and the fixture parent; all are gone, all private results removed, and no fallback cleanup was needed. This later evidence closes the cleanup gap; earlier direct-PID assertions are not substituted for it.

Expanded role evidence retains all original 65 shell/Racks/Jobs/HTTP assertions and passes actual restricted Users/Processes API and DOM masking. Its two new failures are the same restricted workload-overview API finding-evidence leak in light and dark: recent findings retain raw source usernames inside evidence_json. This is an inherited backend serialization defect, not a new frontend grant. No masking or permission implementation was changed; the backend correction is awaiting explicit scope approval. The complete role result remains **161/163**, with 32 captures and zero console/page errors.

## Inventory filter proposal and remaining approval

Pointer activation is repaired and required in the two current Inventory runs; neither driver falls back to keyboard. Each passes the actual editor, shared before/after confirmation, canonical placement API, identity/profile/BMC preservation, reload, light/dark Inventory/rack and byte-identical four-column CSV export.

The one remaining failure per run is Missing placement plus Find asset: the frontend sends and retains the correct query, but the page contains 25 unplaced rows. The existing read-model Not placed OR expressions lack parentheses before composition with search/profile/cluster/cursor AND predicates. This is a backend SQL precedence defect, not a client filtering issue.

| Predicate check | Result |
| --- | --- |
| Actual unchanged handler, SQLite and keyset regression | **3/12 PASS**, nine failures |
| Isolated proposed source copy with only the two parentheses corrections | **12/12 PASS** |

The reviewable proposal is tests/ui/results/mission-control-pro-inventory/proposed-read-model-parentheses.patch. **R/read_models.R remains unchanged while explicit scope approval is pending**, because the original request prohibited backend logic changes. The two browser runs remain 19/20, never 20/20. No client-only filter is substituted for canonical pagination.

## PDU fixture and warning verification

The comprehensive run exposed invalid zero-U fixture placements: direct SQL rows disappeared on a legitimate canonical Inventory frame write. The fixture now defines verified `pdu-kh03-a` through the existing `rack_pdus.csv` configuration at KH03 slot 1, preserving its 30 A, 208 V and one-phase metadata. No PDU receives a fabricated integer-RU placement. `pdu-kh03-b` remains a canonical Not placed PDU with blank rack/RU/height, unchanged identity/profile and no assigned rail. This changes test setup only; production placement and projection logic remain unchanged.

The dedicated guarded fixture audit performs an actual `cops_inventory_mutate()` placement of `unr001`, then proves all other physical placements, all PDU identity/unplaced facts, configured metadata bytes and the complete SNMP snapshot remain intact. Actual HTTP reads preserve the edited placement and PDU state. Real pointer activation of A's surviving rail opens the actual SNMP drawer in both appearances with 1,520 W, serial SN12345, all six tabs and absent humidity rendered as unavailable. The driver passes **31/31**, with zero console/page errors and no protected-production-file changes. No SNMP poll or operational action is dispatched.

Unknown-bay import compatibility is verified separately from canonical placement. The actual existing import, merge and rack renderer retain `PDU BAY REQUIRED`, the complete `pdu-kh03-b` name and assignment guidance without assigning B a rail. The shared warning previously squeezed its name to zero width; scoped wrapping in `www/racks.css` now preserves the entire tag, device list and guidance. Chromium verifies unclipped nonzero text boxes, all 42 unit labels, all four rail bindings and zero document overflow at 390/1440 px in both appearances. The complete renderer suite passes **9/9 R + 141/141 Chromium** with zero errors. This compatibility fixture does not assert that an unplaced canonical asset owns a rack.

Reproduction commands:

```bash
Rscript --vanilla tests/test-mission-control-renderers.R
./bin/cops-ui-verify --driver mission-control-pdu-persistence.js
```

Evidence: `tests/ui/results/mission-control-pro-theme/renderers-after.log`, `tests/ui/results/mission-control-pro-theme/renderers-after/pdu-compat-*.png`, `tests/ui/results/mission-control-pro-inventory/pdu-persistence.log`, and `tests/ui/results/mission-control-pdu-persistence/{results.json,workflow.zip,*-after-edit.png}`. The existing guarded `tests/test-rack-pdu.R` also passes; its log is `tests/ui/results/mission-control-pro-regression/network-vm-pdu/explicit/tests_test-rack-pdu.R.log`.

## Whole-application regression and release boundary

The final maintained set is **127/135 PASS**, with eight nonpasses: seven reproduced on the immutable baseline plus the new regression exposing inherited Inventory filter composition. This merges the completed 134-suite run with the new actual-process suite and relevant reruns; it does not imply every suite was rerun after each presentation edit. The final related set passes **9/9**, with the last notification/config/auth set **4/4**. Syntax checks pass for all **177 R files and 21 browser scripts (22/22 commands)**. The six frontend suites pass **562/562** after explicitly resolving the existing Playwright dependency; initial missing-module failures remain recorded. Read-only sanity is **74 PASS / 6 WARN / 0 FAIL / 2 SKIP**, exit 1/OVERALL WARN. The complete per-suite ledger identifies actual attempts and source snapshots.

The final comprehensive browser run passes **280/280**, with raw, unexpected and ignored error arrays all empty. Its fixture-only Chromium flag disables site-isolation trials so sealed real public images can be intercepted inside opaque email frames; trace snapshots are disabled. Application sandbox and template bytes are unchanged, and a separate **10/10** reproduction identifies the trace-snapshot artifact. Default production browser isolation/resource loading is **NOT VERIFIED** by this run.

Only one source change followed that full run: the notification grid breakpoint moved from 760px to 960px to fix measured 18px overflow at 768px. Reconstructing the old stylesheet matches the recorded full-run hash; the other 18 recorded files are unchanged. Final **81/81** Templates checks cover the resulting 960px rule at all four widths. Exact evidence is whole-click-final-source-accounting.json. Earlier full runs **263/276**, **279/280** and **267 executed/incomplete** remain unchanged, alongside the original mount-timeout diagnostic. Templates diagnostics **36/47**, **51/55**, **59/59**, **0/1 incomplete** and **67/79** also remain separate; none is silently recast as green.

This migration's writes are confined to isolated development/integration worktrees and guarded fixtures. Source-boundary comparisons describe the isolated implementation against its immutable baseline. A temporary main-integration checkout based on 7b2ac2db is prepared for readiness verification; it is not a publication. No deployment, service restart, main-branch merge/update or implementation commit has been performed by this migration. The user's later main-publication request remains conditional on readiness; it does not resolve any of the three pending backend-scope decisions.

Live CAS/SSO exchange, physical BMC/VNC/SOL connectivity, actual mail delivery, production operational writes, default-isolation email-resource loading, cold Templates startup and exhaustive role/profile/action combinations are **NOT VERIFIED**. No destructive/live infrastructure action was dispatched. Screenshots and focused passing checks do not certify actions that were not driven. The three unapplied backend proposals and their exact before/after test results are indexed in the backend scope record (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-backend-proposals/INDEX.md`).

[The regression ledger](mission-control-pro-regression.md), [parity/unverified matrix](mission-control-pro-parity.md), [review](mission-control-pro-review.md) and `screenshot gallery` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-pro-gallery.html`) provide the complete evidence boundary.
