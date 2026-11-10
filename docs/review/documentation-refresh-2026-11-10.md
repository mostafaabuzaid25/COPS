# Documentation architecture refresh — 2026-11-10

Status: **IMPLEMENTED IN REPOSITORY — PARTIALLY VERIFIED — NOT DEPLOYED**.
**URL DELIVERY BLOCKED:** production publication needs separate authorization;
no deployment, service restart, host operation or public-URL verification ran.

## Source and software-wide impact

Baseline: `main`, `2aad61a8cb1f1a9c912c20a0e83b5af784263a40`, initially clean.
Changes remain uncommitted in the primary checkout. No other active agent was
reported. Ownership covers README, documentation/catalog/diagrams, documentation
tests and this run's private fixtures.

Reworked README and the Documentation Center around the current application,
recorded Core CT 100 deployment, service-allocation boundaries, local SQLite
consumers, registry placement and independent Agent/OOB/SNMP evidence. Updated
installation, development, Target Agent, configuration, data flow and affected
operator guides. Contributor/release guidance now follows main-only, fixture-first
verification and the current private-listener deployment model. Retained dated historical evidence and clearly labeled targets.

The catalog now exposes 39 guides in seven categories, including seven previously
missing architecture/operations references. Stable existing IDs are unchanged.
Architecture replaces Feature Reference as the third starting card; Feature
Reference remains searchable and navigable. Category grouping is explicit.

A real large-article failure also exposed quadratic sanitizer copying and Unicode
prefix rescans. The renderer now uses byte offsets, preallocated output and the
same tag/URL allowlist, restoring the original encoding. A public-reader overflow was also reproduced: without Bootstrap, its 100%
workspace width excluded padding, adding 36 pixels. Scoped public-page border-box
sizing restores the application sizing model. Visual inspection also found an
intrinsic-width grid child clipping mobile content; `#public-doc-article` now
permits shrinking. The browser test checks article scroll/client widths as well
as page overflow, so hidden clipping cannot pass.
No authorization, provider, database schema, API envelope or operational mutation
contract changed.

## Wiring and consumer matrix

| Surface/contract | Entry and producer | Consumer/permission | Evidence |
| --- | --- | --- | --- |
| Catalog | `cops_docs_catalog()` in `R/docs_ui.R` | Authenticated navigation, search, selected guide, Markdown download; existing authorization unchanged | Documentation UI tests; browser workflow |
| In-app reader | Main Documentation tab → `docs_select_id` / `docs_link` → `R/app_server.R` observers | `docs_active_id` → `cops_doc_reader()` → rendered article/outline | Actual guide/cross-link selection and exact download checks |
| Public reader | `cops_docs_build_public_site()` in `R/docs_public.R` | Same curated catalog, public static articles and client routing | Public builder test, stale-output cleanup and browser catalog parity |
| Markdown/sanitizer | CommonMark → raw HTML escape → tag/URL allowlist | Both readers, including Changelog and new references | Security and Unicode/large-input regression |
| Diagrams | Markdown infographic links → documented static resource registration | `docs.js` / `public-docs.js` theme variants | SVG XML/link tests, rendered theme images and screenshots |
| Placement/API consumers | Documentation describes existing registry/outbox contract | Inventory services, exports and API unchanged | Inventory fast-path and HTTP API regression |
| Broader application | Existing main source and isolated synthetic fixture | Jobs, Config and other workspaces | Full browser suite attempted; incomplete at Config navigation |

Source/load path: `R/app_sources.R` loads the existing documentation modules;
`app.R` registers docs JS/CSS, Documentation and infographic resources.
The catalog is not a new shadow module. New Markdown is read through that existing
path; its public article is built through the same allowlist as all other guides.

Persistence: no runtime persistence code changed. Public build/rebuild and
stale-file cleanup are exercised by `test-public-docs.R`; browser evidence
covers selected public URL restoration and exact Markdown download.
No production publishing directory is used by tests.

## Targeted and cross-module tests

| Test | Result |
| --- | --- |
| Application/documentation R parse; both documentation browser drivers JS syntax; diff whitespace | PASS |
| `tests/test-docs.R` | PASS — 95 Markdown files, local links and 110 accessible SVGs |
| `tests/test-docs-ui.R` | PASS — 39 guides, seven categories, new guide rendering/search/nested links |
| `tests/test-docs-api-first-diagrams.R` | PASS |
| `tests/test-docs-security.R` | PASS — unsafe HTML/URLs rejected, supported markup preserved |
| `tests/test-docs-sanitizer.R` | PASS — nine checks; 804,000-byte mixed Unicode/security input in 11.559 s |
| `tests/test-public-docs.R` | PASS — 39 public guides; rebuild, stale-output cleanup and symlink boundaries |
| `tests/test-collection.R` | PASS |
| `tests/test-inventory-fastpath.R` | PASS |
| `tests/test-http-api.R` | PASS |
| `tests/test-app-authorization.R` | PASS |
| `tests/test-deployment-tools.R` | PASS |
| `tests/test-site-config.R` | PASS |

An obsolete sanitizer execution was stopped after more than three minutes before
the corrected implementation was run. Its incomplete run is not counted as a pass.

## Browser evidence

Focused workflow: `tests/ui/documentation-architecture.js`, against a genuine
loopback Shiny fixture with temporary config, auth/runtime DBs, registry, cache,
reports and audit paths. Final result: **160/160 assertions PASS, zero console/page errors**, 12
light/dark screenshots across desktop/tablet/phone. The harness exited 0 and
its production-immutability check passed. Both internal and public article
widths were checked directly to rule out hidden clipping.

Checks cover all catalog guides in authenticated/public readers, actual Shiny
WebSocket, relative/nested links, search, exact source-byte download, light/dark
diagram loading, outline navigation, native print dispatch with independent
browsers, public deep-link reload and 1440/768/390 layouts. Screenshots were
visually inspected. No infrastructure operation is part of this workflow.

The first attempts found slow Changelog rendering and an overly strict new
heading-count assertion: historical Changelog includes a setext heading in
addition to its title. The test now checks the rendered title without rewriting
history. Native Chromium print needs independent browsers, as in the existing
print fixture. The public browser check also uses the real URL/loading/title contract, not
article data attributes deliberately removed by the client sanitizer.
Interrupted attempts remain in separate bundles.

## Full regression and sanity limits

`bin/cops-ui-verify` with existing `verify.js` ran 37 passing assertions and
zero recorded browser errors, then stopped on an invisible
`.cops-admin-nav-toggle` while opening Config → Agents
(`navConfigSection`, `tests/ui/verify.js:57`). Config code and that driver were
not changed in this task. Full application browser coverage is **INCOMPLETE**.

`bin/cops-sanity-check` on final source: **FAIL**, 52 PASS / 22 WARN / 3 FAIL /
4 SKIP. Failures are the absent console listener on 6080, missing configured
SNMP credential file, and configured production app not returning HTTP 200.
Warnings include unavailable conventional services/tools, stale configured
snapshot, and R runtime 4.6.1 versus lockfile 4.5.3. No credentials, packages,
services or infrastructure were changed to force sanity green.

## Stale-reference audit

Searched README and maintained operator guides for retired agent power/SEL paths,
SNMP-not-implemented statements, SSH collection fallback, CSV authority,
loopback-only deployment assumptions, and agent-hardware/BMC conflation.
Active contradictions in the edited guides were corrected. Remaining legacy
tokens describe explicit retirement, compatibility source names, examples of
failure states, or dated history. Changelog and historical reviews are preserved.

No functions, routes, controls, data fields or catalog IDs were removed.
The old README.txt one-off patch instructions were replaced by current entry
points. The old eight-column inventory schema and standalone exporter installation
instructions were removed from current operating guidance.

## Evidence locations and unverified delivery

- `tests/ui/results/documentation-refresh-checks/`: cross-module logs, sanitizer
  results, final sanity and SVG inspection.
- `tests/ui/results/documentation-refresh-regression/`: full-suite results,
  incomplete record, screenshots and trace.
- `tests/ui/results/documentation-refresh-completed-proof/`: final focused reader
  result and theme/viewport screenshots.
- Terminal transcript: `/var/log/cops/session.log`.

Evidence is local and generated files stay untracked. Source verification does
not establish a deployed revision or application-URL visibility.
Full regression remains incomplete; production browser/authentication/WebSocket,
actual infrastructure and appliance release/HA acceptance were not tested.
