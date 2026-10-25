# UI remediation scope — VMs / Users & Workloads / Jobs / containment

**Revision:** `1e40218aa827faa71fdb89b875b51f298444c2ff` + working-tree batch
**Baseline evidence:** `tests/ui/results/mission-control-fresh-baseline/`
(fresh actual fixture sweep, 2026-10-25, 3954/3967 checks, 897 captures)

## Fresh-baseline defects this batch addresses

Captured this session — not inherited/stale claims:

| Baseline FAIL | Overflow | Root cause |
| --- | --- | --- |
| `Workloads-warnings` @390 both themes | 272px | bare `table.cops-table` (Warning Center deliveries, 9 cols) — no scroll region |
| `Jobs-detail-job-fleet-1` @390 both themes | 347px | bare `cops-job-children-table` — no `.cops-job-children-wrap` region |
| `Config-comms-overview` / `-rules-rule_section-custom_rules` @768/390 both themes | 41–410px | `.cops-config-workspace`/`body` single-column grid sized to max-content; notify titlebar + `#notify_section` pills don't wrap |
| `Config-collection` @390 both themes | 40px | same grid track defect around `#cfg_ipmi_summary` panels |
| `dark preference restored after reload` | — | test-seed defect: `configureContext` init script reset `cops-theme` to light on every navigation |

## Changes (this batch)

- `R/vm_ui.R` — `cops-config-hero` header (eyebrow/h2/p + Refresh in
  hero-actions); inline styles moved to `www/styles.css` `cops-vm-*`
  section; kanban now `repeat(auto-fit, minmax(min(100%,260px),1fr))`;
  card is a native `<button type="button">` keeping the exact
  `node_click` payload (keyboard-activatable, `:focus-visible` ring, no
  nested buttons). Grouping, counts, hostname/type/state/FQDN unchanged.
- `R/workload_ui.R` — shared hero above the six existing tabs; tabset
  switched `pills → tabs` under `.cops-asset-tabs` shared navigation;
  policy cards: friendly heading via `cops_display_label(pid)`, separate
  `Policy ID: <raw> · Type: <raw>` line, `Severity: High`-style labels,
  `Dry-run mode: On/Off`, grammatical read-only summary, friendly option
  labels with enum values unchanged.
- `R/display_labels.R` — six `login_*` policy-id labels appended to
  `COPS_DISPLAY_LABELS`.
- `R/app_server.R` (Jobs presentation block only) — `cops-config-hero`
  header in `output$jobs_view`; `h5#cops_job_children_title` +
  `.cops-job-children-wrap` (`tabindex=0`, `role=region`,
  `aria-labelledby`) around the children table — nine columns and every
  row preserved.
- `R/user_ui.R` (Warning Center renderers only) — catalog + deliveries
  tables wrapped in named `.cops-table-wrap` regions.
- `www/styles.css` — global `.cops-table-wrap`/`.cops-job-children-wrap`
  scroll-region rules (focus ring, sticky `th`); `minmax(0,1fr)` tracks
  on `.cops-config-workspace`/`body`; `.cops-config-panel-body`
  `overflow-wrap: break-word`; notify titlebar `flex-wrap` +
  `min-width:0` children + wrapping `#notify_section` pills.
- `www/workloads.css` — workload tab-content padding under
  `.cops-asset-tabs`; policy head/id helpers.
- `tests/ui/mission-control-browser-context.js` — exact conditional
  `localStorage.setItem('cops-theme')` fix (theme persists across
  reloads; error observation/assertions untouched).
- `tests/test-display-labels.R` — `login_cpu`/`login_ai_workload` cases
  + unchanged `cpu`/`high` value cases.

## Preserved coverage

All IDs, inputs, permissions, columns, rows, KPIs, charts, filters,
delegated `node_click`/`jobs_row` payloads, enum values, and the paged
`jobs_api_table` controller are unchanged. No control was removed,
hidden, or re-scoped.

## Omitted / incomplete surfaces (for lead review)

- `Workloads` nested sub-tab captures exist only for tabs rendered by
  `cops_workload_ui`; User Directory internals (`cops_user_dir_*`) and
  Warning Center editor modal were not part of this batch.
- Notification deliveries/templates/settings panels: titlebar/pills
  contained via CSS; inner panel content not re-audited this pass.
- `Slurm`, `Hardware Issues`, `Network Topology`, `Documentation`,
  `Racks`, node drawer: already styled — retained unchanged per settled
  design.
- Focused after-driver run covers `VMs|Workloads|Jobs|Config` at
  `1440,768,390`; full-surface sweep + full regression deferred per
  handoff.
