# Mission Control Pro complete frontend migration

This revision addresses the incomplete workspace migration identified on
25 October 2026. Baseline: `d543143f` on `main`. No deployment, service restart,
commit or push is authorized for this revision. The live checkout remains
unchanged; runtime candidate files are mounted only into isolated Shiny fixtures.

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
  its own container.
- Administration mobile cards omitted table fields and controls. The full table
  is the default at every width; existing summary cards remain an explicit
  alternative, with a visible route back to all columns and actions.
- Rack label foreground selection failed AA contrast for red and middle-gray
  configured colors. The renderer chooses the higher-contrast black or white
  foreground using sRGB luminance; exact configured data colors remain intact.
- Drawer topology styling depended on idle loading of the Network workspace
  stylesheet. Its existing stylesheet now belongs to the shared drawer assets.

These changes are presentation-only. They do not modify source telemetry,
permissions, service calls, inventory authority, job lifecycle or persisted
appearance palettes.

## Candidate delivery boundary

This checkout is directly sourced by the live Shiny service. Repository rules
prohibit changing that running source during verification and also prohibit an
implementation worktree. Runtime candidates therefore live in this checkout's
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
