# Regression Test Report — 2026-12-06

Pass-5 verification at `main @ 7397e529` + audit changes (uncommitted).

## Baseline → final

- **Baseline full R sweep:** 138 pass / 6 fail
  (`test-bmc-creds-observers`, `test-docs`,
  `test-mission-control-collection-process`,
  `test-mission-control-renderers`, `test-rack-foreground-contrast`,
  `test-userdir-card`).
- **After fixes:** all 6 pass — root causes were fixture-env drift
  (BUG-002), doc-link integrity (BUG-004), a retired-architecture
  assertion (BUG-005), and missing browser deps (ENV-002, harness
  provisioned).

## Post-change verification runs

| Suite | Result |
|---|---|
| `test-agent-identity` | PASS (post agent_store.R skip-lane warning) |
| `test-telemetry-drain` | PASS |
| `test-bmc-creds` | PASS |
| `test-bmc-creds-observers` | PASS (rewritten contract) |
| `test-docs` | PASS — 120 MD files, 150 SVGs, no dangling links |
| `test-userdir-card` | PASS |
| `test-mission-control-collection-process` | PASS |
| `test-workload-evidence-masking` | PASS |
| `test-rack-foreground-contrast` | PASS (browser harness) |
| `test-mission-control-renderers` | PASS (browser harness) |
| `parse("app.R")`, `parse("R/agent_store.R")` | OK |
| Agent pytest | 372/372 PASS |
| `exists()`-guard sweep post-load | 21/21 guarded symbols resolve |

## AGENTS.md verification suite

Re-run of the AGENTS.md verification list under the browser harness
(`COPS_UI_BROWSER`, `NODE_PATH`, `PLAYWRIGHT_BROWSERS_PATH` pointed at
`/tmp/pw-harness`): **51/51 PASS, 0 real failures.** (The sweep list
also named two nonexistent files — `test-fixture-isolation.R`,
`test-edge-substitution.R`, the latter a Python test — excluded from
the count.)

## Syntax/parse integrity sweep (Pass 6)

- `parse()` over all **187/187** `R/**/*.R` files — 0 failures.
- `bash -n` over all **25** bash-shebang `bin/` scripts + `tests/*.sh`
  — 0 failures (shebang census: 18 Rscript, 25 bash, 10 python3).
- `node --check` over all **40** `www/*.js` + `tests/ui/*.js` — 0.
- `py_compile` over `agent/cops_agent/*.py` (23), `bin/cops-api`,
  `cops-os/installer/*.py` — 0.
- `git diff --check` — no whitespace errors in the change set.
- `git check-ignore` verified: real `config/snmp_creds.json` ignored,
  example tracked, `snmp_creds.test.json` pattern covered.

## Shell test sweep

| Test | Result |
|---|---|
| test-first-install.sh | PASS |
| test-installer-enrollment-probe.sh | PASS |
| test-installer-freeipmi.sh | PASS |
| test-iso-blockers.sh | PASS |
| test-iso-stage.sh | PASS |
| test-fresh-node-e2e.sh | ENV-BLOCKED (bwrap, below) |

## Environment-blocked tests (not code failures)

- `tests/test-fresh-node-e2e.sh` — `bwrap pivot_root: Invalid
  argument`; the container lacks bubblewrap's kernel capability.
  12/61 inner checks pass; every failure traces to the `bwrap`
  launcher itself.
- Playwright-dependent tests need the harness env above; without it
  they fail on missing `playwright-core`/`/usr/bin/chromium-browser`
  (ENV-002).

## Browser validation evidence

- **Canonical harness `bin/cops-ui-verify` (verify.js driver):
  RESULT 278/278 PASS** against a fixture Shiny instance booted from
  the current `main` + audit changes. Coverage executed: app shell +
  snapshot badge states; Jobs KPIs/table/pagination/disjoint pages;
  all 9 nav surfaces; Racks power contract (numeric draw, coverage
  ratios, no fake-zero fallbacks); PDU drawer six tabs + SNMP
  provenance (no community string rendered); stale-node/PDU regression
  drawers; node drawer lazy tabs (load-once); OOB vendor-neutral
  surfaces (Dell/HPE/generic); VNC popup + paste surface; SEL
  refresh/clear/export + shared danger-modal stack; drain-interlocked
  power controls; retire flow validation; SYNC→LIVE lease badge and
  republish-without-reload; workloads workspace + freshness pills +
  acknowledge overlay; notification rule editor + template previews;
  Reports retirement redirect incl. back/forward history;
  light/dark theme + 1440/390/375px responsive, zero horizontal
  overflow; **zero browser console/page errors**; production
  immutability assertion passed.
- Chromium headless-shell 131 verified launching on this dnf box.
- `tests/ui/rack-foreground-contrast.js` — rendered slot CSS
  light+dark × 1440/390: PASS.
- `tests/ui/mission-control-renderers.js` — real-browser renderer
  integration light+dark: PASS.
- Evidence bundle: `/tmp/cops-ui-audit` (screenshots, traces).

## New regression coverage added

- `test-bmc-creds-observers.R` rewritten — pins ≤1 dynamic
  `observeEvent(input[[...]])` site, and requires a dedup helper when
  one exists (BUG-005).
- Skip-lane warning covered indirectly by `test-telemetry-drain` +
  `test-bmc-creds` (both PASS with the new message branch).
