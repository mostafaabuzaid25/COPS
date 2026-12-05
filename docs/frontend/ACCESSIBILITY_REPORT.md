# COPS Accessibility Report — WCAG 2.2 AA target

Baseline: `efda2b61`. Evidence: `table-scroll-accessibility.js` (4/4) + `frontend-layout-audit.js` (125/125 both themes) + `responsive.js` (73/73, 8 widths) + source inspection.

## Verified in browser

- **Keyboard-scrollable dense tables**: overflowing table wrapper is `role="region"` + `tabindex="0"` + accessible label ("Auth audit — scrollable table region"); focus enables horizontal scroll (0→28px); 2px solid visible focus ring.
- **Zero page overflow** at 320–2560px on every tab (73 checks); nav reachable at mobile widths via toggle.
- **Focus indicators**: `--cops-ds` focus token `#6EA8FE` both themes; visible ring verified on table region.
- **Reduced motion**: splash honors `prefers-reduced-motion` (0ms reveal path, `app.R:248`).
- **Theme toggle**: accurate `aria-pressed`/`aria-label` ("Switch to dark/light theme"), single icon.
- **Splash**: `role="status"` + `aria-label="Opening COPS"` + `aria-hidden` after reveal; focus lands on login username.
- **Confirmation overlay**: modal stacks over drawer, drawer content does not move, Escape/Cancel semantics (verify.js PASS block).

## Structural (source-verified)

- Semantic landmarks: `tags$main#cops-main[aria-label="Workspace"]`, nav via `cops_nav_menu`.
- `viewport` meta present; `cops_tab_loading` live regions for lazy tabs.
- `keyboard-activation.js` — keyboard activation helper loaded app-wide.
- Conditional form fields render only when their condition holds (no "(x only)" labels) — invite-group/BMC-VNC/AI-egress blocks are the pattern.
- Field-anchored `.cops-field-error` + `uiOutput` — machine-checkable input errors; server stays authoritative.

## Not yet audited (open)

- Screen-reader pass (NVDA/VoiceOver) — no driver exists; manual pass pending.
- axe-core automated scan — not wired into the harness; candidate addition.
- Color-contrast token audit per surface (`--cops-ds-*` pairings) — theme.css/ds tokens designed for AA; per-surface measurement pending.
- `prefers-reduced-motion` coverage outside the splash — verify no other animation paths.
