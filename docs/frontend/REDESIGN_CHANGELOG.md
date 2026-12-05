# COPS Frontend Redesign Changelog

## 2026-12-05 — Frontend audit cycle (efda2b61)

### Verified current state (browser fixture, all runs green)

- Full-app driver: 278/278 · layout audit both themes: 125/125 · responsive 8 widths: 73/73 · table a11y: 4/4 · perf budgets all < 4 s (worst 1.88 s topology).
- Mission Control Pro baseline captured for the lossless-parity contract: 43 PNGs + 45 DOM JSONs across 9 surfaces × 4 widths × 2 themes (`/mnt/labdata/cops-work/ui-results-frontend-audit/mission-control-baseline/`). Future `COPS_MCP_PHASE=after` runs diff against it.

### Changes landed (production CT 100, this cycle)

| Area | Change |
|---|---|
| SSH console (cert lane) | `UserKnownHostsFile` → single managed path — fixes xterm `-e` re-shell splitting (live-reported failure) |
| Agent registry fast path | presence-gated dirty comparator — ends permanent re-queue churn |
| Agent ssh_access apply | `Include`-inside-`Match` no longer counts as drop-in coverage (1.3.15 fleet rollout, 266 applied) |
| Node record telemetry | converged beats patch `apply_result` via `_ssh_apply_note` — no stale failures |

### Documentation created

`docs/frontend/`: FRONTEND_AUDIT, COMPONENT_INVENTORY, DESIGN_SYSTEM, BROWSER_TEST_REPORT, PERFORMANCE_REPORT, ACCESSIBILITY_REPORT, REMEDIATION_TRACKER, REDESIGN_CHANGELOG.

### Prior redesign (pre-existing, verified — not re-done)

Mission Control Pro design system (`--cops-ds-*` tokens, both themes, splash/pre-paint theme restore, lazy asset manifest, density/overflow conventions, shared overlay/busy/url-state components) was already landed before this cycle — the evidence runs above re-verified it on the recorded SHA.
