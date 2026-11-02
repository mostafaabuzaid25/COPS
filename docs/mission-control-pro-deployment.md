# Mission Control Pro approved verification and deployment

The operator approved the remaining repairs, full verification, code cleanup,
and deployment on 25 October 2026. This follow-up uses the primary `main`
checkout; the starting revision is `ae1a867c0ba23324fff96ef57829e12fef613c41`.
The previous implementation reports are historical evidence, not the status
of this follow-up.

Status: deployed to the configured frontend at `https://cops` on
25 October 2026 at 15:18 UTC. Runtime commit
`7a22d6d3a60ce3af41140d56c0be02693f735b01` was published to `main`.
Fixture regression passes; the remaining verification limits below are explicit.

## Change boundary

The Mission Control Pro frontend and Inventory filter parentheses were already
integrated into `main` before this follow-up. The remaining approved runtime
changes fix numeric Collection failure counts and mask structured workload
evidence identities consistently with the existing reveal permission. Restricted
searches must not reveal hidden identities through matching rows. Authorized
evidence and persisted source rows remain unchanged. A final visual review also
identified unreadable labels on bright Appearance contrast-preview swatches;
their foreground correction preserves the exact configured background colors.

The production Shiny service reads `/opt/COPS` directly. Candidate files are
therefore tested through read-only bind mounts inside private fixture namespaces
before activation. No parallel Git worktree is created. The existing production
source stays intact until the tested files are ready to apply.

Cleanup removes the browser harness's obsolete forced legacy-shell setting.
Regression fixtures use recent snapshot timestamps and explicit notification
recipients rather than depending on calendar age or site recipient groups.
Operational snapshot retention and notification routing are unchanged.

## Evidence

The new evidence directory is
`tests/ui/results/mission-control-approved-20261025/`. It contains the captured
source hashes, candidate patch, exact source rollback files, per-suite logs,
isolated browser runs, screenshots and bounded deployment observations.
Existing evidence and another session's tracked screenshot changes are preserved.
The `current screenshot gallery` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025/gallery.html`),
`per-surface preservation report` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025/surface-preservation.md`)
and `regression ledger` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025/regression/maintained.csv`)
provide the detailed evidence. The downloadable bundle retains repository-relative
paths so these current-evidence links also work when extracted. References in
historical reports are not a claim that every old private artifact is retained.
Some private artifacts referenced by the earlier reports were not retained in
this checkout when the old worktrees were removed. Their links now explicitly
say so; missing evidence is not reconstructed or counted as new verification.

The pre-deployment HTTPS check made four requests through the configured
frontend with TLS verification: the login page, theme CSS and theme JavaScript
returned 200; the unauthenticated Inventory API returned 401. This does not
verify authenticated production workflows.

## Software-wide impact and wiring

| Contract | Source and consumers | Verification |
| --- | --- | --- |
| Collection failure totals | `R/services/oob_collect_service.R` → read-only child in `R/admin_sections.R` → `cfg_oob_summary` in `R/app_server.R`; existing registration in `R/app_sources.R` | Numeric first/repeated failures, ten exact metadata fields, asynchronous navigation and process cleanup |
| Workload identity visibility | `R/workload_store.R` → workload service overview/findings/detail → existing `/api/v1/workloads/*` routes and `R/workload_ui.R` | Restricted/revealing readers, API serialization, signed pagination, unchanged stored bytes and permission gates |
| Appearance and operational palettes | Existing frontend already on `main`; theme storage, dynamic shell, tables, rack and drawer renderers retain their existing IDs and data sources | Actual Chromium cascade, keyboard, persistence, URL state, role rendering and workspace captures |
| Contrast-preview labels | Existing `admin_contrast_preview` renderer in `R/app_server.R` and its scoped CSS | Actual foreground/background contrast for preset and custom palettes; configured RGB values and labels preserved |

The Collection correction replaces a string-producing display helper with a
numeric NULL default. It does not change collection dispatch or transport.
Workload evidence masking replaces structured `user`/`username` fields at read
boundaries. SQLite JSON editing preserves unrelated numeric literals. Restricted
search removes identity subtrees before pagination, while revealing searches
and persisted evidence retain their existing behavior. Malformed JSON and
ambiguous duplicate paths return `{}` to restricted readers. Arbitrary prose
and separately permissioned notification history are outside this correction.

The consumer audit is retained in `consumer-wiring.json`. Existing source
registration is unchanged. The removed `COPS_ADMIN_CENTER=0` harness default
has no remaining active harness override; explicit configuration and tests of
the feature flag remain valid. No application control, schema, operational
palette or data source was removed. The existing architecture diagrams remain
accurate for these read-boundary corrections.

## Regression accounting

| Verification | Actual result |
| --- | --- |
| Maintained R/Python suites | 137 PASS / 137 executed on recorded source versions; original failures and corrections retained |
| Frontend behavior and actual CSS | 562 / 562 assertions across six suites |
| Syntax | 177 R files and 21 browser JavaScript files; 22 check commands passed |
| Final actual renderer contract | 11 / 11 R + 273 / 273 Chromium assertions; zero browser errors |
| Collection worker process lifecycle | 15 / 15 passed |
| Collection failure-count regression | 2 / 7 before; 7 / 7 corrected |
| Workload privacy regression | 38 / 64 before; final 66 / 66, including two additional duplicate-ancestor cases |
| Inventory filter composition | 12 / 12 passed on the already-integrated fix |
| Isolated installer end-to-end | 59 / 59 passed; no host installation or service change |
| Explicit local-auth fixture | 22 / 22 passed |
| Final viewer/operator/revealing browser roles | 163 / 163; zero whole-context errors; private namespace cleanup verified |
| Comprehensive full-click browser run | 280 / 280; zero browser errors; source differences to final candidates recorded |
| All-bound Collection resource lifecycle | 40 / 40; exact ten metadata fields and worker cleanup |
| Ordinary mixed Collection fixture | 20 / 20; all ten fields match independent per-session reads in both themes, unchanged input hashes, zero errors and verified cleanup |
| Final PDU persistence workflow | 31 / 31; canonical edit → HTTP → configured rail → six-tab SNMP drawer; real fixture units, serial, power and unavailable humidity preserved |
| Templates browser workflow | 81 / 81; selection, HTML/text preview, sandbox, zoom and scrolling; no mail sent |
| Final Appearance, assets and Routing follow-up | 52 / 52; zero context errors or failed requests; exact image replay, saved/reloaded custom palette and hydrated routing controls |
| Corrected Racks/Overview capture subsection | 48 / 48 core checks at all four widths in both themes; the later recorder failure in that attempt remains recorded |

The final renderer checks include nine preset palettes and two custom sets in
both appearances at 390 and 1440 px. They verify both comparison surfaces,
unchanged RGB values, labels and keys, fit, and actual text contrast. Invalid
legacy custom colors still render their labels without an R error. The original
preview failed 44 contrast checks; the corrected preview passes them.

`regression/aggregate.json` and `regression/maintained.csv` retain each suite,
command, tested source hash, elapsed time, original failure, rerun and reason.
The initial broad run had seven failures. Fixture path/date/recipient repairs
and the approved runtime corrections resolved six. The final SEL test correction
resolved the seventh static-test failure; unsuccessful attempts were not deleted. The extra deployment-backup/restore tool suite was not run because
it copies real deployment trees; it needs its own isolated deployment fixture.

The original `tests/test-sel-oob.R` failure was a blanket prefix scan:
it treated the read-only `cops_oob_collection_mode()` configuration getter as
provider execution. Concurrent commit `6b8366dc` published a test correction
excluding that getter while retaining provider-call checks. Its exact committed
version passes in the isolated four-candidate fixture; the original failure is
retained. A pre-existing conflict remains between older hardware transport
policy text and the shipped management FreeIPMI collection architecture.
This release changes neither policy nor transport.

That concurrent commit also published our shared test/documentation changes,
independently authored backup-tool changes and tracked screenshots. It is
preserved as the deployment's ancestor. The backup tool was reviewed but was
not used or fully regression-tested in this deployment. Later unowned
working-tree changes are excluded from our commits.

The bounded workload benchmark used 1,000 synthetic findings and 100-row pages.
The final masked-page maximum was 314 ms and visible-search maximum was 278 ms;
revealing page/search medians were 27/27 ms. Masking adds read cost. These
measurements do not establish fleet-scale or concurrent-user performance.

Browser comparison failures are retained separately from regression failures.
The original workspace sweep captured 181 images and recorded 1,977 / 2,083
passing checks. Its raw differences include corrected canonical PDU fixture
placement, a populated network fixture compared with an empty baseline,
timestamps, generated table IDs, missing historical baseline captures and
unhydrated or mislabeled captures. Each requires classification or focused
replacement evidence; the raw sweep is not reported as an all-pass run.
The focused follow-up verifies the actual Overview tab at all four widths in
both appearances and preserves all 335 recorded rack-slot metadata entries,
with no page-wide overflow. Its successful core captures are retained separately
from a later detached-DOM sampling failure in the test's color reader.

The full-click run used an earlier workload candidate. Its revealing-reader
branch is unchanged; the final privacy tests and all-four-candidate role run
cover the later restricted-reader correction. The preview foreground correction
has its own final-source renderer and browser checks. Exact per-run source
hashes and deltas are retained rather than implying every broad suite was
repeated on every final byte.

A later role attempt could not start R when the host filesystem filled, and
another mixed-data attempt lost its browser page during that pressure. Those
attempts are retained and do not count as successful verification. No unrelated
backup or production data was deleted. Final browser runs completed after storage was freed externally. Launch free-space
checks and cleanup were limited to their own private fixture processes.

## Verification limits

Fixture results do not establish live SSO/CAS, external email delivery, physical
BMC/SOL/VNC behavior, hypervisor operations, production recovery, or every custom
role/hardware/export combination. Destructive operations are tested only with
mocks. No live node action or fleet rollout is part of this deployment.

The unchanged global rack-label foreground helper uses an approximate dark
luminance. A source-level probe predicts ratios below 4.5 for some colors,
including DOWN `#F03E3E`; that particular rack state was not browser-verified.
The scoped contrast-preview correction does not establish universal WCAG AA
compliance for every existing rack label or custom operational palette. Mobile
Jobs keeps the existing responsive column policy; a narrow screenshot does not
show every column simultaneously, and full values use the existing detail flow.

Remote email resource loading under default production browser isolation remains
NOT VERIFIED: sealed image-replay fixtures used `--disable-site-isolation-trials`
for exact cached public-image interception. Production browser isolation is
unchanged. Historical baseline gaps and the 17 unverified raw workspace
comparisons remain explicit in the per-surface report.

The source-to-UI matrix remains in
[the parity ledger](mission-control-pro-parity.md); its original lexical source
snapshot is preserved. The per-surface report distinguishes preserved fields,
intentional presentation changes, corrected fixture captures and unverified
comparisons without rewriting the original baseline results.

## Deployment result

Only the four frozen runtime candidates were applied. Their SHA256 values
match the final browser and regression manifests. Original source bytes are
retained under `rollback/`; no schema, production configuration, inventory,
palette or operational data was changed. The user-authorized deployment
restarted only `cops-hpc-ops-shiny.service`, at 15:18:18 UTC. The replacement
process, PID 415727, became active and listened on its configured local port;
the bounded startup journal records no startup error.

The post-deployment TLS-verified HTTPS smoke passed **5/5**: login page, theme
CSS, theme JavaScript and admin CSS returned 200; the unauthenticated Inventory
API returned 401. Each served static asset matched its repository SHA256.
This confirms deployment and the anonymous access boundary, not authenticated
production workflows. See `service-activation.json`,
`production-after.json` and `production-startup.log`.

The read-only sanity run returned **73 PASS / 7 WARN / 0 FAIL / 2 SKIP**.
Warnings are the concurrent uncommitted checker edit, absent legacy
`development` and `production` branches, partial cached Slurm status, a
duplicate virtual-bridge OS IP, six missing CPU readings and eight missing
GPU field readings. GitLab and the development listener are not configured.
These observations were reported without changing nodes or cached data.

The first sanity wrapper inherited a read-only `/dev`, preventing R shell
commands from redirecting stderr to `/dev/null`. Its 4 FAIL and 34 WARN were
wrapper failures. A minimal lookup reproduced the error; private device
mounts corrected it while keeping host files read-only. Both attempts and the
diagnosis are retained. The exact concurrently edited checker is saved as
`sanity-check-reviewed.R`; that unowned working-tree edit is not in this
release's commits.

GitHub's push response reported 10 dependency alerts (5 high, 3 moderate,
2 low). Those alerts were not audited or remediated by this UI verification.
This release is not a general security certification.

## Delivery files

The `follow-up implementation diff` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025/implementation-followup.patch`)
contains the 33 explicitly reviewed source, harness, test and documentation
paths relative to the start of this follow-up. The
`cumulative runtime diff` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025/mission-control-runtime-from-original.patch`)
also shows selected frontend changes from original baseline `99059346`;
it includes earlier authors' work and is not attributed wholly to this session.
The `evidence bundle` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025.zip`)
contains the detailed ledger, original attempts, baseline and final screenshots,
source manifests and deployment receipts. Each archive entry is checked by
byte count and SHA256 after writing.

Representative final Rack screenshots:
`light` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025/runs/candidate-workspace-followup-02/results/mission-control-workspace-followup/light/1440/Racks.png`)
and
`dark` (historical artifact not retained in this checkout: `../tests/ui/results/mission-control-approved-20261025/runs/candidate-workspace-followup-02/results/mission-control-workspace-followup/dark/1440/Racks.png`).
The gallery includes 354 browser screenshots and 38 isolated renderer images;
18 cached source images are separately classified. All 829 local gallery links
resolve.
