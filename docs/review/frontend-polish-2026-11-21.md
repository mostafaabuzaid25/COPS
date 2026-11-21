# Frontend scan and polish — 2026-11-21

Repository changes on `main`, based on `a67a8a8d`. No commit or production
publication was performed. All browser workflows used temporary isolated
runtime state and synthetic data.

## Findings addressed

| Finding | Change | Verification |
| --- | --- | --- |
| Compact navigation never marked its current workspace | Correct selector for the actual Shiny tab list; visible workspace label and `aria-current` | Actual tab selection, desktop/mobile, history and both themes |
| Phone sticky menu retained a 52px gap after its header scrolled away | Compact header scrolls away; navigation sticks at the viewport top | 390px and 690px browser geometry |
| Short-screen navigation extended below the viewport | Menu scroll region uses the available viewport height on open, resize and scroll | 390×480 real menu and keyboard selection |
| Keyboard focus stayed in a closed navigation menu | Return focus to the visible trigger when selection hides its item | Enter, arrows and Escape in the actual app |
| Mobile administration drawer remained open over selected content | Close the outer drawer while retaining the active nested group; Escape closes drawer | Real delegated source with unsaved-change/history compatibility |
| Rack KPI strip and collapsed telemetry occupied obsolete grid columns | Full-width summary and disclosure; their existing responsive cards retain all values | Four headline metrics and eight detailed metrics, light/dark, desktop/phone |
| Rack workspace clipped its right edge despite zero document overflow | Shrinkable grid track and wrapping layout controls | Actual child bounds and reviewed 390px screenshots |
| Confirmation focus could escape to background controls | Trap keyboard traversal, restore the opener and handle disabled/busy controls | Nonce/capture/priority, retry/dismiss, underlying drawer and replacement-dialog tests |
| Long confirmation details hid action buttons on short screens | Bounded flex dialog, scrollable details, persistent header/footer | 390×480 and 1200×400 browser geometry |
| Native scrolling body caused a keyboard loop | Include overflowing details in the explicit Tab order | Forward/reverse full keyboard cycles; reproduced four failures before fix |
| Public docs printed blank; dark headings printed white | Restore public article print visibility; use dark ink and wrapping code/tables | Actual print-media styles in both readers/themes |
| Docs sidebar and selected article overlapped the fixed header | Header-aware sticky/scroll offsets | Desktop and phone browser geometry/screenshots |
| Section fragments were lost on opening links/history | Preserve fragments through initial loading and history; scroll after article insertion | Direct section link and browser Back |
| Documentation selection lost keyboard focus after Shiny replaced its reader | Focus the new reader after its bounded DOM replacement observation | Actual authenticated guide selection |
| Long guide titles were truncated | Wrap titles; retain audience and category hierarchy | Reviewed public/app navigation; responsive checks |

Reduced-motion scrolling, loading `aria-busy` and a single image observer are
also applied to the documentation readers. Existing control IDs, permission
gates, backend actions, source data and persistence contracts are preserved.

## Wiring

- `app.R` renders the compact summary hook; existing common assets load
  `cops-url-state.js` and `cops-shell.js`. The mirrored menu activates actual
  Shiny tabs. URL history and server-selected tab state remain authoritative.
- Administration selection still passes through the existing unsaved-change
  guard and `setAdminSection`; only disclosure dismissal/focus changed.
- Rack changes are CSS only. `output$racks_kpis` still emits its summary strip
  and telemetry disclosure with all original metrics. The physical rack view
  retains its own horizontal scrolling region.
- Confirmation uses the existing `cops_confirm`, reenable and dismiss handlers.
  Nonce, captured input values, event priority and busy-state contracts are
  covered by tests. No infrastructure action was executed.
- Both documentation readers retain their published asset/theme routes. The
  public catalog and sanitizer boundaries are unchanged and tested.

## Evidence

| Suite | Result | Artifact |
| --- | --- | --- |
| Whole-workspace layout scan | 125/125; 90 recorded surface/theme/viewport combinations, all nine workspaces and 27 administration sections; zero browser errors | `tests/ui/results/frontend-polish-scan-20261121/frontend-layout-audit/results.json` |
| Final shell, rack layout and pagination workflow | 41/41, zero browser errors | `tests/ui/results/frontend-shell-pagination-20261121/frontend-shell-polish/results.json` |
| Documentation reader polish | 18/18, zero browser errors; baseline 2/18 | `tests/ui/results/frontend-polish-docs-final-20261121/documentation-polish/results.json` |
| Confirmation focus and short-screen layout | 41/41, zero browser errors; native-scroll cycle baseline 37/41 | `tests/ui/results/confirm-modal-focus-after/results.json` |
| Administration/URL delegation | 39/39, zero browser errors | `tests/ui/results/frontend-url-state-20261121.log` |
| Persistent appearance and dynamic controls | 275/275, zero browser errors | `tests/ui/results/frontend-theme-20261121.log` |

The broad layout scan discovered the rack problem; final shell/rack checks cover
its subsequent correction. The final confirmation tests cover the keyboard edge
case found during independent review. These scoped results do not assert that
every conditional application state or role was exercised.

R checks pass for app parsing, administration shell, rack workspace, application
authorization, HTTP API, documentation UI/security, public documentation and
reports. Changed JavaScript passes syntax checking. Individual commands and exit
codes: `tests/ui/results/frontend-checks-20261121/results.json`.

The existing browser audit needed two test repairs: open native navigation
ancestor groups before choosing a section, and interact with the visible
Selectize dropdown. The comprehensive suite also assumed KH05 was on the first
four-rack page; it now uses actual Next/Previous controls to read that header.
No application behavior was changed to satisfy those stale assumptions.

## Comprehensive interaction run

The comprehensive `verify.js` run recorded **277 passing assertions and one
failure** before its command session terminated with exit 143, near the final
report-navigation history checks. It did not write the final result/error bundle;
this is **incomplete full-suite evidence**, not a green full-application result.
The sole recorded failure expected KH05 on the first four-rack page. That stale
test was corrected to navigate to its actual page, and the final focused run
verified KH05's 0.31 kW / 1-of-4 reporting values and Previous navigation in both
themes. The comprehensive suite was not rerun end to end after that test repair.

The recorded passes include inventory edit/save/reload/CSV export, theme
persistence, drawers, fixture console workflows, confirmation staging/cancel/
validation/dispatch, workload views, notification editors, template previews and
report navigation. These were isolated mock/fixture operations. Log:
`tests/ui/results/frontend-regression-20261121/run.log`.

## Delivery and limits

Changes are in the repository and remain uncommitted. They have not been
published to `https://cops.case.edu/`. This pass does not certify every role,
external identity provider, console endpoint or deployment. Existing production
browser certificate/login limitations were not altered.
