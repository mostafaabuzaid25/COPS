# COPS Design System — Current State

## Token layers (load order)

1. `www/design-system.css` — `--cops-ds-*` system tokens + `.cops-ds-*` components (Mission Control Pro namespace, 886 ln).
2. `www/brand/cops-brand.css` — brand tokens (COPS Brand Kit v1.1; official red `#D9252A`, blue `#155EEF` reserved for the two-unit rack mark).
3. `www/theme.css` — `html[data-theme]` light/dark variable layer (58 rules).
4. `www/styles.css` (5155 ln) — legacy global layer; per-feature files (racks, clusters, issues, node-drawer, admin-center, network-topology, topology, topo-explorer, docs, public-docs, reports, workloads, rule-editor).

## Core tokens (design-system.css `:root`)

- Surfaces: `--cops-ds-bg #0b1016` / `surface #131821` / `surface-2 #1a202b` / `surface-3 #202836` / `hover #263140` / `raised #2a3443`
- Borders: `--cops-ds-border{,-2,-3}` `#2c3544 / #3e4859 / #4f5b6e`
- Text: `--cops-ds-text #e8edf5` / `dim #a9b3c4` / `mute #6f7b90` / `invert`
- Type: `--cops-ds-sans` Inter→Segoe UI→system-ui; `--cops-ds-mono` JetBrains Mono→DejaVu Sans Mono→Consolas
- Modular type scale + spacing/radius/elevation/focus/transition tokens (verified in-file)

## Data colors are NOT theme colors

Slurm-state, health, profile/hardware, cluster and metric colors live in `R/color_scheme.R` (server-owned, user-editable via Config → Appearance). Appearance tokens never carry data meaning; `color_scheme` presets/custom values persist independently of light/dark.

## Theme mechanics (verified)

- `app.R:173` — inline pre-paint script restores `localStorage.cops-theme` before external CSS (no FOUC).
- `app.R:169` — inline style covers both themes during the pre-CSS window.
- `www/theme.js` — toggle + persistence + `aria-pressed`/`aria-label` accuracy; icon replacement (single appearance glyph); survives Shiny re-renders.
- Persisted preference separate from `color_scheme` save/reload engine (guardrail 7 honored).

## Shared components (shipped)

`.cops-ds-*` namespaced: buttons (primary/secondary/destructive), badges/status, cards, KPIs, tables, tabs, dialogs/drawers, tooltips, notifications, pagination, skeletons, empty/error states, confirmation overlay (`www/confirm-modal.js` — stacked-over-drawer verified), busy contract (`action-busy.js` request-correlated, not blind-timeout), `cops-paged-table.js` (sort/search/filter/pagination/export), `cops-admin-table.js` (`.cops-row-menu`, rowMenuMin=2), `cops-job-stream.js`, `cops-url-state.js` (deep links), `display-labels.js`.

## Density + overflow conventions (enforced by tests)

- ≤5 top-level visual chunks per surface; ≤9 cells per table row.
- Vertical nav overflow → `<details>` accordion; horizontal tab overflow → scroll-strip + `scrollActive()`.
- Conditional form fields render only when their condition holds.
- Field-anchored `uiOutput` + `.cops-field-error` for input errors.
