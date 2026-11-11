# Documentation architecture refresh — 2026-11-10

Status: **PUBLISHED AND ACTIVATED — DELIVERY PARTIALLY VERIFIED**.
The operator subsequently authorized publication. Source files, public HTTPS
content and anonymous WebSocket transport are verified below; authenticated
browser acceptance and the previously incomplete broader regression remain
**NOT VERIFIED**. Initial source-phase evidence is preserved in this report.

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

## Authorized publication follow-up

The operator's subsequent “go ahead” authorized publishing the reviewed changes.
The source checkout was clean at `a2eccad4e915e1760ad89535ba5d41d540cd39e2`;
all 37 committed files matched the preceding fixture evidence manifest. No commit,
push, branch, agent update, node power action or proxy/configuration change ran.

The existing path was used: authenticated transfer to `cops-mgm1`, `pct push`
into Core CT 100, atomic scoped replacement under `/opt/COPS`, then a separate
restart of only `cops-app.service`. All expected old hashes were checked first.
The container README matched historical commit `cd700b5a`, rather than an
unrecognized edit. Tests, handover/review files and the appliance development
README were excluded from the application payload.

The initial 30-file publication exposed an absent Changelog in the deployed tree.
The tested, unchanged `CHANGELOG.md` was added as the 31st file, and the existing
curated publisher was run with the service's environment and VERSION. This
restored all 39 guides without another restart. Its output directory is
`/var/cache/cops-hpc-ops/public-docs`.

| Live observation | Actual result |
| --- | --- |
| Application activation | PASS — `cops-app.service` active after the single restart |
| Deployed source fingerprint | PASS — 31/31 file hashes match reviewed source |
| Public catalog | PASS — 39 guides, including the new deployment guide |
| Public HTTPS reads | PASS — index, Architecture, Deployment, CSS and SVG; bounded GETs |
| Publisher-to-URL wiring | PASS — served Architecture HTML hash equals the actual Core publisher artifact |
| Asset refresh/content | PASS — served CSS and architecture SVG bytes equal tested source; CSS Last-Modified updated |
| Public WebSocket transport | PASS — HTTP 101 and valid Sec-WebSocket-Accept through the proxy; closed after five seconds |
| Production browser rendering | NOT VERIFIED — Chromium lacks site CA trust; private-profile import did not succeed |
| Authenticated views/tabs | NOT VERIFIED — no existing authorized production login session was available |

HTTPS verification remained enabled. The public server certificate was retrieved
through the existing, strictly host-key-verified management-to-frontend SSH path
and used as an explicit trust anchor for curl. No insecure-TLS flag, global trust
change, certificate rotation or authentication bypass was used. The anonymous
WebSocket check sent no Shiny inputs or operational actions; curl exit 28 reflects
the deliberate timeout after a successful persistent upgrade, not an upgrade failure.

Core startup also reported its existing C-locale/UTF-8 translation warnings; no
locale or system configuration was changed. The application served valid updated
public artifacts. Earlier full-regression/Config and sanity limits remain open.

Rollback archive (Core CT 100):
`/var/backups/cops-docpub/cops-docpub-a2eccad4-20261110T203558Z/previous.tar.gz`.
The adjacent `receipt.json` records prior hashes and absent files. Rollback must
restore only the receipt-listed original files, remove only publication-added
files and separately reactivate the app; it must not restore unrelated stores or
configuration. The host/container staging files were removed; the backup remains.

Publication evidence: `tests/ui/results/documentation-publication-20261110/`
(`publication-summary.json`, source hashes, HTTP results/headers, publisher logs,
WebSocket result and reviewed payload/receipt details). Native-browser attempts
and their trust failures are retained and are not counted as passing smoke.
