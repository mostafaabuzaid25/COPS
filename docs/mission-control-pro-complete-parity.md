# Mission Control Pro complete frontend migration

This revision addresses the incomplete workspace migration identified on
25 October 2026. Baseline: `d543143f` on `main`. No deployment, service restart,
commit or push is authorized for this revision. This implementation team has not
applied its runtime candidates to the live application; they are mounted only
into isolated Shiny fixtures. Concurrent edits by another actor are recorded
separately below.

## Previous omissions

The previous implementation changed shared appearance tokens and Administration
interactions, but did not migrate `clusters.css`, `issues.css`,
`network-topology.css`, `workloads.css`, `docs.css`, `reports.css` or the shared
component styles. Racks received eleven changed lines and the drawer two.
Existing feature layouts therefore remained inconsistent despite theme colors.

Actual baseline captures show: excessive stacked Racks/Clusters/Network headers;
a Jobs table without a workspace container; ungrouped Workloads tabs and filters;
an unstructured VM board; hidden mobile Hardware/Network metadata; uneven drawer
sections; and a Documentation hero larger than operational workspace headings.
These are presentation defects, not reasons to change operational data.

## Source-to-UI preservation contract

The existing [source inventory](mission-control-pro-source-inventory.json) and
[earlier field ledger](mission-control-pro-parity.md) remain the discovery index.
Fresh baseline hashes and rendered records are retained under
`tests/ui/results/mission-control-complete-20261025/`. Lexical source matches do
not count as browser verification. All permissions, inputs, output IDs and
conditional render paths remain authoritative in the existing application.

| Surface | Sources / role boundary | Fields and behavior to preserve | Required visual migration |
| --- | --- | --- | --- |
| Global shell/login | `app.R`, `R/auth_ui.R`, existing authentication/capabilities | Branding, navigation/deep links, theme preference, snapshot/source ages, Time Machine, alerts, logout, login errors | Shared headings, controls, dialogs, loading, keyboard/focus and responsive chrome |
| Racks | `R/racks_workspace_ui.R`, `R/rack_ui.R`, rack outputs in `R/app_server.R` | All ten KPIs/notes, eight modes, RU/height geometry, every node/data attribute, exact operational colors, PDU rails, search/paging/2/4/6/8, exports/actions | Compact controls, clear chassis hierarchy, quiet empty slots, readable labels |
| Node Drawer | `R/node_ui.R`, `R/topology.R`, history/PDU/Agent renderers | Every conditional tab, identity/provenance, CPU/GPU/memory/storage/network diagrams, sensor units, unavailable states, consoles and authorized actions | Consistent full workspace, persistent identity/navigation, aligned cards, accessible scroll/detail canvas |
| Clusters | `R/clusters_ui.R`, Slurm outputs and permissions | Twelve metrics, cluster/state selectors, all capacity/job columns, scheduler semantics, cluster/node links, table controls | Compact scope/KPIs, coherent cards and tables, mobile metadata retained |
| Jobs | Jobs renderers in `R/app_server.R`, paged API and stream | Four KPIs, all nine columns, search/type/state/sorting/paging, timeline/log/children, permissioned controls | Workspace header, filter/table frame, detailed timeline and technical metadata; no hidden mobile columns |
| VMs | `R/vm_ui.R`, actual virtualization discovery | Host/Standalone groups, count, hostname/FQDN/type/state, refresh and node drawer | Dedicated board/header/cards with responsive sizing and keyboard access |
| Users & Workloads | `R/workload_ui.R`, `R/user_ui.R`, workload API | Six tabs, six KPIs, all user/process/finding columns, CPU semantics, trends, identity masking/reveal, findings/profile/warnings/policies and confirmations | Unified nested navigation, toolbar, cards, charts and user profile presentation |
| Hardware Issues | `R/issues_ui.R`, SEL outputs | Severity/grouped-event counts, latest snapshot/failures, filters, Node/Sensor/Description/Occurrences/First/Last, actions and links | Compact severity summary, alert log/table, visible mobile provenance |
| Network Topology | `R/network_ui.R`, network/tree/flow renderers | Six tabs, four filters, CSV/JSON, relationships/expansion/pan/zoom/fit, all subnet/interface/route/BMC/finding fields | Compact control hierarchy, readable canvas/legend, complete metadata at narrow widths |
| Documentation | `R/docs_ui.R`, repository Markdown | Catalog/search/articles, all content/code/tables, contents navigation, links/print/download | Compact header and library/reader layout, no clipped titles, usable narrow tables |
| Config / Reports | Existing Administration registry/components, `R/report_ui.R` | All existing improvements, fields/actions/permissions, previews/routing/palettes, report status/HTML/PDF links | Preserve Config and align Reports/cards/shared components; no top-level Reports tab |

## Confirmed presentation repairs

Fresh rendered review also found defects that token changes could not address:

- A centered rack grid wider than its viewport placed the first rack before the
  scroll origin. Safe centering preserves the existing columns and physical
  geometry while making the first rack reachable.
- The Clusters state summary indexed a frequency table by an empty state name
  and raised an R rendering error. Its new presentation helper indexes the same
  counts by position and labels blank source states “Unknown”; collection and
  scheduler classification remain unchanged.
- Mobile CSS hid secondary Jobs columns. The complete table now scrolls inside
  its own container. The fleet-job children table also gains a named,
  keyboard-focusable scroll region that retains all nine columns.
- Administration mobile cards omitted table fields and controls. The full table
  is the default at every width; existing summary cards remain an explicit
  alternative, with a visible route back to all columns and actions.
- Rack label foreground selection failed AA contrast for red and middle-gray
  configured colors. The renderer chooses the higher-contrast black or white
  foreground using sRGB luminance; exact configured data colors remain intact.
- Drawer topology styling depended on idle loading of the Network workspace
  stylesheet. Its existing stylesheet now belongs to the shared drawer assets.

- The Administration Columns menu opened before the left viewport edge on a
  phone. It now anchors to its own left edge; Filters retain their existing
  placement.
- A dismissed user profile could not reopen for the same canonical user because
  its parent focus value had not changed. Resetting that presentation focus
  before assigning the same ID reopens the existing authorized user-card module.
  User lookup, permissions, credit and warning services remain unchanged.
- Hardware topology components were pointer-only. Their existing inspector
  dispatch now supports Enter and Space with matching source labels. Static
  read-only diagrams do not acquire inert controls.
- Large Unicode articles repeatedly scanned their prefixes during HTML
  sanitization. The renderer now extracts tag ranges once and reuses decisions
  for identical tags. The existing tag and URL policies are unchanged. Old/new
  output was byte-identical for all 32 catalog articles and nine adversarial or
  Unicode cases; Changelog sanitization measured 19.481 seconds before and
  0.031 seconds after (this is the sanitizer, not the complete page load).
- Selectize's default dark arrows were nearly invisible in rendered Clusters,
  Workloads and Network controls. Open/closed arrows and placeholders now use
  the existing appearance text tokens.
- An empty topology inspector must remain measurable: hiding that Shiny output
  suspended its first response. The candidate's empty-output hiding rule was
  removed after the real pointer test exposed the problem.
- Public Documentation overflowed by 36px at 1440/768px and 20px at 390px in
  both themes. It lacked the box-sizing reset that the Shiny page receives from
  Bootstrap. Its reader now contains its own layout, keeps narrow contents and
  branding visible, and wraps the selected article title.
- Public contents links were absent because CommonMark wraps the existing
  anchor span in a paragraph. The existing client reader now resolves that
  sanitized span without inventing headings or changing the sanitizer policy.
  Browser print styles retain the public article and give headings readable
  print colors independently of the selected screen appearance.

These changes are presentation-only. They do not modify source telemetry,
permissions, service calls, inventory authority, job lifecycle or persisted
appearance palettes.

## Candidate delivery boundary

This checkout is directly sourced by the live Shiny service. Repository rules
require preventing refresh processes from executing unfinished source and
prohibit an implementation worktree. Runtime candidates therefore live in this checkout's
evidence directory and are overlaid at canonical paths only inside private
process/network namespaces. The review patch uses the real application paths;
it has not been applied to the live source tree.

## Verification matrix

PASS requires actual candidate browser evidence, preserved data and exercised
functions. Until those checks finish, FAIL below means acceptance is incomplete,
not an assertion that every existing workflow is broken.

| Workspace | Dark | Light | Data preserved | Functions verified |
| --- | --- | --- | --- | --- |
| Racks | FAIL | FAIL | FAIL | FAIL |
| VMs | FAIL | FAIL | FAIL | FAIL |
| Clusters | FAIL | FAIL | FAIL | FAIL |
| Users & Workloads | FAIL | FAIL | FAIL | FAIL |
| Hardware Issues | FAIL | FAIL | FAIL | FAIL |
| Network Topology | FAIL | FAIL | FAIL | FAIL |
| Jobs | FAIL | FAIL | FAIL | FAIL |
| Documentation | FAIL | FAIL | FAIL | FAIL |
| Config / Administration | FAIL | FAIL | FAIL | FAIL |
| Node Drawer | FAIL | FAIL | FAIL | FAIL |

## Execution and evidence

Baseline and candidate use the same isolated synthetic source data, protected
production paths, private process/network namespaces and exact source hashes.
Capture widths are 1920, 1440, 768 and 390 pixels in light and dark, including
nested tabs, rack modes and conditional drawers. Any source-clock normalization
is named; operational values, units, palette colors and identifiers remain exact.
No result from the previous deployment is counted as new acceptance evidence.

## Repository provenance during verification

The discovery baseline is `d543143f`. During this task, another actor created
`bcabff89`, `e1c313a6`, `1343fa40`, `12dfb780`, `320ebd0a` and `73cadf75`, incorporating test/runner/documentation edits and
updating repository policy. No agent in this implementation team committed,
pushed, merged or rebased. The independent audit in
`concurrent-repository-provenance.json` confirmed all 327 original application
runtime hashes were unchanged at that audit. Later concurrent backend and node
renderer edits triggered the source-drift guard; those edits are preserved and
excluded from the frontend diff. Subsequent comparison fixtures pin affected
dependencies to the original discovery bytes with an explicit dependency
manifest. Every fixture records source, test and candidate hashes. Integration
with the concurrently changing backend is not implied by those comparisons.
The final candidate also preserves the later backend revision's SEL wording:
the original UI-only hunks were applied to those current source bytes inside
the evidence directory. The live files and Git index were not changed.

## Focused evidence already completed

- Responsive controls: `responsive-controls-02`, **48/48 PASS**, zero browser
  errors and verified namespace cleanup. All 14 Fleet and nine Inventory
  columns, column preferences, summary-card/detail switching, native VM keyboard
  activation and saved-theme reload were exercised at 1440 and 390 pixels in
  both themes.
- User profiles: `user-profile-03`, **89/89 PASS**, zero browser errors and
  verified cleanup. Profile, Warnings and History ran at all four widths in both
  themes; canonical identity, credit 88, ledger, incident and suppressed notice
  facts were verified, including repeated dismissal/reopening of the same user.
  The dark 390px hero capture occurred during a modal transition and is excluded
  from visual acceptance; its settled tab captures remain evidence.
- Final profile companion: `user-profile-final-01`, **97/97 PASS**, with settled
  hero captures, complete Profile/Warnings/History data and native horizontal
  access to the final table columns at all four widths in both themes.
- Role companion: `roles-final-01`, **163/163 PASS**, exercising actual fixture
  API and DOM masking/reveal boundaries with verified cleanup and no source drift.
- Rich hardware: `hardware-after-03`, **1,135/1,135 browser assertions**, zero
  browser errors or failed requests. Actual inspector pointer/Enter/Space
  responses, source values/units, Agent and unavailable states
  ran at all four widths in both themes. Its wrapper correctly flagged concurrent
  host-source edits; final layout polish still requires its focused successor.
  Its mode-switch checks did not prove that the server had rendered the selected
  mode. Those mode captures are excluded pending the synchronized paired run.
- Documentation sanitizer: `docs-sanitizer-final02`, **8/8 PASS**, preserving
  Unicode and the existing security policy across 804,000 input bytes. Separate
  exact-output comparison covers all current articles.
- Public/documentation unit checks: actual build/security checks pass for all
  32 curated guides; the current source link check passes for 69 Markdown files
  and 88 SVGs. Generated, ignored browser evidence is excluded from published
  source link validation; canonical documentation remains checked.

Current-backend integration is not all green: the separate 20-case run records
18 PASS and two FAIL (`test-oob-provider.R`, `test-power-safety.R`). Their prior
agent-versus-OOB assertions conflict with the concurrent OOB-only transport
rewrite. They were not weakened or repaired inside this frontend task.

These focused results do not substitute for the final whole-application matrix.
