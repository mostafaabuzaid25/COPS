# COPS Frontend Audit

Baseline: `efda2b61` on `main` (clean tree). Framework: R Shiny + vanilla JS/CSS — no React/TS; React-specific audit items are N/A.

## Method

- Repo-driven inventory (all `R/*_ui.R`, `www/*`, `app.R`, `R/app_server.R` 12.6k-line server).
- **Real-browser evidence** via `bin/cops-ui-verify` mock mode (isolated fixture: own Shiny instance on 127.0.0.1, seeded state, Playwright/Chromium). Harness: `/mnt/labdata/cops-work/ui-harness` (Playwright 1.47 + Chromium 1134); artifacts under `/mnt/labdata/cops-work/ui-results-frontend-audit/`.
- Prior Mission Control Pro work is **already landed** (`design-system.css` `--cops-ds-*` tokens, `theme.css` data-theme layer, `theme.js` persistence, splash/pre-paint theme restore, lazy authenticated asset manifest). The audit therefore measures *residual* gaps, not a from-scratch redesign.

## Evidence runs (fixture, `efda2b61`)

| Driver | Result | Coverage |
|---|---|---|
| `verify.js` (default suite) | **278/278 PASS** | full click-path: tabs, drawers, modals, VNC/SEL/maintenance, notifications, reports retirement, URL redirects, zero console/page errors |
| `frontend-layout-audit.js` | **125/125 PASS** | every Config section + all 9 tabs, light+dark, 1440/390px, zero overflow, zero output errors |
| `table-scroll-accessibility.js` | **4/4 PASS** | overflow table = labelled focusable region, keyboard scroll, visible focus ring |
| `responsive.js` | **73/73 PASS** | 320/375/430/768/1024/1440/1920/2560px — no page/content overflow, nav reachable at all widths |
| `workspace-perf.js` | **PASS** | warm render: racks_revisit 119ms, jobs 325ms, config 840ms, clusters 846ms, hardware_issues 851ms, network_topology 1884ms — all under 4s budget; worst long-task 122ms |

## Findings log

Severity: P0 critical functional/security · P1 major operational/usability · P2 design/consistency/a11y · P3 polish/maintainability.

| ID | Sev | Surface | Finding | Evidence | Status |
|---|---|---|---|---|---|
| F-001 | P1 | SSH console (xterm) | `UserKnownHostsFile=/a /b` space value re-split by `xterm -e` shell → `/root/.ssh/known_hosts` treated as hostname | live screenshot (operator-reported), `R/services/ssh_ca_service.R` | **FIXED+DEPLOYED** — single managed path; test asserts no arg may embed a space |
| F-002 | P2 | Agent registry fast path | presence-gated fields (`agent_bmc_ip` etc.) flagged dirty on every beat → permanent queue churn | live registry evidence | **FIXED+DEPLOYED** (bin/cops-api gated compare) |
| F-003 | P2 | sshd config (nodes) | `Include` inside `Match` block treated as drop-in coverage → `HostCertificate` match-scoped, `sshd -t` fails | fleet `apply_result` telemetry | **FIXED+DEPLOYED** (agent 1.3.15) |
| F-004 | P2 | Node records | converged beats never updated `apply_result` → stale `config_invalid` recorded forever | live record inspection | **FIXED+DEPLOYED** (`_ssh_apply_note` fast-path patch) |

*(Frontend-specific findings continue below as the surface-by-surface pass proceeds.)*

## Audit state

In progress — inventory + baseline complete; surface-by-surface findings, design-system conformance, and remediation continue.
