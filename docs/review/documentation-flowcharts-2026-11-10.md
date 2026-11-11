# Documentation color flowcharts — 2026-11-10

Status: **PUBLISHED / ACTIVATED; PARTIALLY VERIFIED.** The documentation workflow
passes its isolated checks and public HTTP delivery checks. Full application
regression and native authenticated production-browser delivery remain incomplete.

## Source and software-wide impact

Primary `main` checkout, base commit `a2eccad4e915e1760ad89535ba5d41d540cd39e2`,
with explicitly recorded uncommitted changes. Published 77-file payload fingerprint:
`123853d70ed9b1c8d0394245a60c7e47d66f87f9228012725a32673b0c692beb`.
No commit, push, extra branch or source copy was made.

- Replaced 13 SVG-wrapped ASCII graphs and 10 fenced text diagrams with 23 native
  color flowcharts (46 light/dark assets). Stable existing filenames retained.
- Repaired 10 existing exported color figures (20 assets): explicit standalone
  paint/theme/background definitions prevent the screenshot's black triangles and
  black control-plane region. Existing geometry is retained.
- Seven maintained Markdown guides now embed the new assets with full-size links.
  README and unchanged architecture/provider guides inherit corrected stable assets.
  Actual shell, API, schema and configuration examples remain selectable code.
- `docs/infographics/regenerate/flowcharts.json` owns semantic node/edge models;
  the standard-library Python renderer produces deterministic native SVG pairs.
  SVG titles/descriptions retain detailed relationships and transition labels.
- Reader contract: nested/root image and full-size links use the same published
  asset route. Both JavaScript readers select the matching theme for both images
  and full-size links. New-tab links use `noopener noreferrer`.
- Cache contract: both SVG siblings feed a content version on each URL. The public
  builder also fingerprints renderer source and all SVGs, so changing only a figure
  invalidates unchanged-guide HTML. A reproduced stale-cache failure has a permanent
  regression test. No database schema, runtime configuration or mutation API changed.

## Wiring and consumers

| Surface | Producer / entry | Cache or persistence | Consumer / evidence |
| --- | --- | --- | --- |
| Authenticated Documentation | Catalog → Markdown preparation → sanitized render in `R/docs_ui.R` | SVG pair content key; theme preference | `www/docs.js`; all 39 guides in both themes in the real Shiny fixture |
| Public documentation | Same catalog/render → `R/docs_public.R` | Atomic public articles + content-keyed build manifest | `www/public-docs.js`; real public reader, versioned images and full-size clicks |
| Standalone SVG | Reviewed JSON model → Python generator, or repaired native export | Stable light/dark asset filenames | Actual Chromium SVG render; node/label bounds and standalone paint checks |
| Nested engineering guides | `../infographics/` links | Same asset route and version key | Source/link tests plus public and authenticated AI/inventory views |
| Static delivery | Core startup public builder; existing static routes | 39 generated guides + source assets | TLS-verified public bytes match Core artifacts and tested source |

`R/docs_ui.R` and `R/docs_public.R` retain their existing app startup registration;
`docs.js` and `public-docs.js` retain their existing reader includes. Browser
navigation exercises the real Shiny input/reader response, not static mockups.
The public reader remains catalog-allowlisted; no extra repository documents or
runtime files were published. Cross-subsystem API, authorization and reports tests
check consumers outside documentation.

## Targeted tests and persistence

Passed: `python3 tests/test_docs_flowcharts.py` (four broad tests, including all
23 graph pairs and all 130 published SVGs); `tests/test-docs.R`,
`test-docs-ui.R`, `test-docs-api-first-diagrams.R`, `test-docs-security.R`,
`test-docs-sanitizer.R`, `test-public-docs.R`, and `test-docs-asset-cache.R`.
Both changed JavaScript files pass `node --check`; `git diff --check` passes.

Paired-asset content changes produce new reader URL versions. The public-builder
round-trip writes an initial manifest, changes an injected private diagram
without editing Markdown, rebuilds, and reads fresh article HTML. The fixture
never edits repository SVGs or production state.

Cross-module passes: `tests/test-http-api.R`, `test-app-authorization.R`,
`test-report.R`, `test-public-reports.R`.

Recorded targeted/cross-module commands:
`tests/ui/results/documentation-flowchart-checks/results.json`.
The initial expected stale-cache failure is retained as `asset-cache-before.log`.

## Browser evidence

Final current-source isolated driver `documentation-flowcharts.js`: **692/692
PASS, zero console/page errors**. All 66 changed assets rendered standalone;
all 39 authenticated guides loaded in both themes. Affected public guides were
checked at 1440 and 390 pixels in both themes. Actual full-size links opened
actual SVGs in the selected theme; content-version URLs were asserted. Article
and image bounds were checked; requests stayed on the fixture origin.

Evidence: `tests/ui/results/documentation-flowcharts-release-proof/` and
`tests/ui/results/documentation-flowcharts-release-browser.log`. Standalone
architecture/acquisition and placement screenshots were visually reviewed.
Earlier diagnostic runs are retained separately; final claims use this run.

## Stale-reference audit

Repository searches covered `ASCII diagram:`, box-drawing characters, ASCII
box/arrow markers, image paths, asset route consumers and fenced diagram sources.
No text-only SVG remains in the 130 published assets. Maintained guide diagrams
are replaced; actual code/data examples and historical review/prompt material
remain text. No active asset filename was removed. Semantic node/edge parity,
source fence replacement and deterministic regeneration are permanent checks.

## Broader regression and unverified work

The comprehensive fixture driver passed 37 assertions, then timed out clicking
an invisible `.cops-admin-nav-toggle` during Config → Agents navigation. That
selector and Config implementation were not changed by this work; the same
failure was recorded in the preceding documentation refresh. Remaining full-app
views were not verified by this run. Evidence:
`tests/ui/results/documentation-flowcharts-regression/` and
`tests/ui/results/documentation-flowcharts-regression-browser.log`.

Local sanity: **52 PASS / 22 WARN / 3 FAIL / 4 SKIP**. Failures: missing 6080
listener, missing configured SNMP credential file, and the configured local
production HTTP health response. Evidence:
`tests/ui/results/documentation-flowchart-checks/sanity.log`.
No unrelated system repair was attempted. Full application green is not claimed.

## Authorized publication and delivery

Continuation of the operator-authorized documentation publication, using the
existing cops-mgm1 → `pct push` → Core CT 100 `/opt/COPS` path. Target disk quota
checked. Exact baseline hashes checked before any replacement; rollback archive
created; 77 files replaced atomically, with automatic rollback on application
failure. Published R files parsed before activation. ONLY `cops-app.service` was
restarted, in a separate command. Active service rebuilt all 39 public guides.

Read-only delivery checks: **77/77 deployed source hashes match tested payload**;
**108/108 TLS-verified HTTP artifacts match** (39 public articles, 66 SVGs, two
reader scripts and one versioned SVG request). Versioned full-size links present;
anonymous Shiny WebSocket HTTP 101 and accept key valid. TLS stayed enabled with
the previously retrieved public server certificate explicitly trusted by curl.
No proxy, trust store, credentials, database, collector, agent or fleet changes.

Native live Chromium and authenticated production delivery remain **NOT VERIFIED**:
the native browser lacks site certificate trust, and no existing authorized
production login session was available. Fixture authentication/browser coverage
and public HTTP checks do not substitute for that evidence.

Live URL: <https://cops.case.edu/documentation/?doc=architecture>.
Publication manifest, source hashes, HTTP bodies/headers, activation receipt and
summary: `tests/ui/results/documentation-flowchart-publication/`.
Rollback retained in Core CT 100:
`/var/backups/cops-docpub/cops-flowcharts-20261110T212508Z/previous.tar.gz`
with `receipt.json`. Exact owned host/container staging archives removed.
