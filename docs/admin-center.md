# Administration Center

> [← Back to README](../README.md)

The **Administration Center** is the redesigned **Config** workspace: a
persistent left-nav shell with six grouped sections, staged
edit → review → apply changes, human-readable labels, unified tables, and
consistent empty/error/permission states. It is feature-flagged — when the
flag is off, Config renders the legacy `config_tabs` tabset unchanged.

## Feature flag

`cops_admin_center_enabled()` (`R/site.R`) resolves the flag through the
normal `cops_site()` precedence: `COPS_ADMIN_CENTER` environment variable,
then `admin_center` in `config/site.yml`, then the built-in default (OFF —
the shipped `site.yml` enables it). The environment variable always wins,
so a deployment can force the legacy shell with `COPS_ADMIN_CENTER=false`
without editing `site.yml`.

When the flag is off, `output$config_view` returns the legacy
`tabsetPanel(id = "config_tabs")` exactly as before — no admin markup, no
admin observers. All admin-only UI is additionally gated server-side, so
nothing from the new shell is reachable with the flag off.

## Deep links and navigation

- `?tab=Config&admin=<section-key>` selects a section (e.g.
  `?tab=Config&admin=auth-audit`). `www/cops-url-state.js` keeps the URL in
  sync, restores it on load/popstate, and mirrors the section's legacy
  `config_tabs` value into `input$config_tabs` so server code that gates on
  the old tab name keeps working.
- Sections that wrap a legacy multi-tab body carry
  `data-admin-inner-tabset` / `data-admin-inner-value` hints; the client
  activates the matching inner pill after render (e.g. Communications →
  Rules opens `notify_section = "rules"`).
- `COPS_ADMIN_LEGACY_MAP` (`R/admin_shell.R`) maps each retired
  `config_tabs` value to its new section key — Infrastructure →
  `collection`, Backup & Restore → `backups`, Auth Status → `auth-status`,
  Security → `network-boundary`, Users & Access → `users-capabilities`,
  User Activity → `activity-audit`, Notifications → `comms-overview`,
  API Health → `api-health`, Time Machine → `time-machine`, Reports →
  `reports`, Color Scheme → `appearance-status`. Legacy `?section=` deep
  links resolve through the same map.

## Information architecture

`COPS_ADMIN_SECTIONS` + `COPS_ADMIN_NAV` (`R/admin_shell.R`) define 26 leaf
sections in six groups. The registry is the single source of truth — nav,
breadcrumb, and section bodies all derive from it.

| Group | Sections |
|---|---|
| Overview | `overview` — landing summary and health strip |
| Infrastructure | `assets` — inventory view + asset edits; **Agents**: `agents-fleet`, `agents-enrollment`, `agents-updates`; **Hardware access**: `bmc-profiles`, `bmc-bindings`; `collection` — OOB pipeline + chassis groups |
| Access & Security | `auth-status` — identity boundary + sessions; `users-capabilities` — access state + capability matrix; `network-boundary` — trusted subnets + proxy port; `auth-audit` — sign-in/security events; `activity-audit` — operator action log |
| Operations & Recovery | `backups` — verified rollback archives; `time-machine` — snapshot history + retention; `reports` — published DC/Network artifacts; `api-health` — in-process /api/v1 diagnostics |
| Communications | `comms-overview`, `comms-rules` (catalog + custom rules), `comms-deliveries`, `comms-templates`, `comms-routing` — the Notifications workspace remounted through inner-tab hints |
| Appearance | `appearance-status` (state palettes), `appearance-profiles`, `appearance-metrics`, `appearance-contrast` — color surfaces with live previews |

Each section page renders a breadcrumb, `h1`, purpose line, freshness
stamp, and the mounted body via `cops_admin_section_page()` +
`cops_admin_section_body()`.

## Edit and apply configuration

![Configuration draft and review flow](infographics/admin-draft-flow.svg)

Admin edits never write on keystroke. The shared interaction is:

1. **Stage** — controls opt in with `data-cops-draft="<page>:<field>"` or a
   wrapping `[data-cops-draft-scope="<page>"]` container.
   `www/admin-pending.js` captures the original value and reports the edit
   to `input$cops_draft_stage`; `R/admin_draft.R` stores drafts per session
   under `session$userData$cops_drafts`.
2. **Pending bar** — the sticky bar shows the draft count with **Apply
   changes** / **Discard**. Discard clears every staged value and tells the
   client to revert the controls to their originals. Editing a field back
   to its saved value drops that draft automatically.
3. **Review** — Apply opens a human-readable diff modal (field label,
   current → new, provenance). Nothing is written yet.
4. **Apply** — confirming dispatches the page's *existing* save path,
   registered via `cops_draft_register_apply(session, page, input = ...)` —
   the same button or handler the legacy form uses. The draft machinery
   adds no parallel write path.

A `beforeunload` guard warns on navigation while drafts are staged, and
section switches route through the same pending check.

### Provenance

Each staged/reviewed value carries a provenance label from
`cops_value_source()` — `environment override`, `settings file`,
`default`, `generated` (keys derived from other site settings), or a
page-declared source such as `inventory` / `settings file (snapshot
settings)`; unresolved keys report `unknown` honestly rather than guessing.

## Display labels

`R/display_labels.R` (+ `www/display-labels.js`) is the label registry for
human-readable surfaces:

- `COPS_DISPLAY_LABELS` — curated backend-key → display-label map
  (e.g. `bmc_oob` → "Out-of-band BMC").
- `COPS_LABEL_ACRONYMS` — acronyms preserved through humanization
  (API, BMC, CPU, GPU, LDAP, SEL, SSH, VNC, Slurm, …).
- `cops_display_label()` / `cops_display_labels()` — resolve a key to its
  curated label, else humanize: split on `_`/`-`, title-case, keep
  acronyms.

**Invariant:** backend keys never change. Humanization is a presentation
layer only — API payloads, database columns, and capability keys stay in
snake_case; only what an operator reads is relabeled.

## Tables

Two table treatments exist, chosen by data source:

- **`CopsAdminTable` (`www/cops-admin-table.js`)** wraps `CopsPagedTable`
  for `/api/v1` keyset-paged surfaces: caption/description/result count,
  column picker, comfortable/compact density, named saved filters in
  `localStorage`, a row `⋯` menu whose first item is "View technical
  details" when `detailInput` is configured, and mobile card mode at
  ≤560 px. Use this for anything backed by a paged endpoint.
- **Server-rendered admin tables** — surfaces with no paged endpoint
  (auth/activity audit logs, the rule catalog) keep `DT::datatable`
  through `cops_admin_dt_table()` (`R/admin_sections.R`): screen-reader
  `<caption>`, shared `pageLength`/`scrollX` defaults, and a `drawCallback`
  stamping `data-label` per cell so `.cops-admin-dt` CSS renders the same
  ≤560 px card layout. Their mount points are `uiOutput`s whose renderers
  return `cops_state_*` shells for no-permission/error/empty instead of a
  bare datatable. Existing filters, element ids, and row-selection inputs
  are unchanged — `elementId` keeps contracts such as
  `input$rule_table_rows_selected` working.

## State matrix

`R/admin_states.R` (`cops_state_*` helpers) standardizes every
"cannot render real content" case:

| Helper | Role | Use |
|---|---|---|
| `cops_state_loading` | `status` | fetch in flight |
| `cops_state_empty` | `status` | query succeeded, nothing matched |
| `cops_state_error` | `alert` | backend failed; supports `retry_input` + raw `<details>` |
| `cops_state_stale` | `status` | data shown may be out of date |
| `cops_state_partial` | `status` | some sources failed — missing is unknown, not healthy |
| `cops_state_noperm` | `alert` | capability missing |

Rules: never fabricate metrics or counts in a state; error copy says what
failed and what to do next; raw payloads only behind a `<details>`
disclosure.

## Maintainer map

| Area | Files |
|---|---|
| Registry, shell, nav, legacy map | `R/admin_shell.R`, `www/cops-url-state.js` |
| Section bodies | `R/admin_sections.R`, `R/admin_infra.R` |
| Draft/apply model | `R/admin_draft.R`, `www/admin-pending.js` |
| Label registry | `R/display_labels.R`, `www/display-labels.js` |
| Unified table | `www/cops-admin-table.js`, `www/cops-paged-table.js` |
| State kit | `R/admin_states.R` |
| Styles | `www/admin-center.css` |
| Tests | `tests/test-admin-shell.R`, `tests/test-admin-sections.R`, `tests/test-display-labels.R`, `tests/ui/admin-center.js`, `tests/ui/admin-sections.js` |

Verify with `COPS_ADMIN_CENTER=1 bin/cops-ui-verify --driver
admin-sections.js` and `--driver admin-center.js`.
