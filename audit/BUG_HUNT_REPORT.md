# Bug Hunt Report — 2026-12-06

Pass-2 functional defect findings for the comprehensive audit at
`main @ 7397e529` (baseline). Unique IDs `BUG-###`; severities:
S1 crash/data-loss, S2 feature-dead, S3 correctness/hygiene, S4 test-debt.

## Confirmed bugs — fixed

### BUG-001 — AI assistant + AI provider config entirely unwired (S2)

- **Subsystem:** Shiny app module loading (`COPS_R_SOURCES_LATE`).
- **Location:** `app.R` source list; call sites `R/app_server.R:291`
  (`cops_ai_assistant_server(session)`), `R/app_server.R:342`
  (`cops_ai_server`), `R/admin_shell.R:482` (`cops_ai_config_ui`).
- **Root cause:** `R/ai_provider.R`, `R/ai_context.R`, `R/ai_ui.R`,
  `R/ai_chat_ui.R` appear in **neither** `COPS_R_SOURCES`
  (`R/app_sources.R`) **nor** `COPS_R_SOURCES_LATE` (`app.R`).
  `git log -S ai_provider` shows they were never in either list —
  nothing ever loaded them. `setup_wizard.R` only lazily sources
  `ai_provider.R` for its own narrow use.
- **Reproduction:** after sourcing the real load lists,
  `exists("cops_ai_assistant_server", mode="function")` → FALSE while
  `app_server.R:291` calls it unconditionally at session start →
  `could not find function "cops_ai_assistant_server"` for every
  session that reaches that line; the AI Provider admin section errors
  on open.
- **Fix:** added the four files to `COPS_R_SOURCES_LATE` in dependency
  order (provider → context → ui → chat_ui) immediately before
  `app_server.R`, with a comment explaining the load contract.
- **Regression evidence:** post-fix, all four functions resolve
  TRUE post-load; `parse("app.R")` OK; an `exists()`-guard sweep over
  every guarded symbol in `app_server.R`/`*.R` reports 21/21 resolved
  (only `map`, a local variable name, correctly absent).
- **Status:** FIXED.

### BUG-002 — Startup-guard fixture drift: 5 tests trip the production-path guard (S3)

- **Subsystem:** test isolation vs `R/startup_guard.R`
  `COPS_FIXTURE_SITE_PATH_KEYS` (12 protected keys incl.
  `auth_mode_file`, `collection_merged_file`, `log_dir`, `cache_dir`).
- **Location:** `tests/test-mission-control-collection-process.R`,
  `test-mission-control-renderers.R`, `test-rack-foreground-contrast.R`,
  `test-userdir-card.R`, `test-workload-evidence-masking.R`.
- **Root cause:** the guard's protected-key set grew after the tests
  were written; each test pins only ~9 `COPS_*` env vars, leaving
  `COPS_AUTH_MODE_FILE`, `COPS_COLLECTION_FILE`, `COPS_LOG_DIR` (and
  `COPS_CACHE_DIR` for userdir-card) pointing at real production paths
  → `startup_guard` aborts the test as a production-path violation.
- **Reproduction:** `Rscript --vanilla tests/test-userdir-card.R` →
  guard error naming `/var/cache/cops-hpc-ops`.
- **Fix:** added the missing env pins to each test's `Sys.setenv` /
  `paths` block (collection-process gets `log_dir` inside its
  generated `site.yml` `paths:` list; the others get env vars;
  userdir-card additionally gets `COPS_CACHE_DIR`).
- **Regression evidence:** all 5 tests now PASS standalone
  (`PASS test-userdir-card`, collection-process,
  workload-evidence-masking, rack-foreground-contrast,
  mission-control-renderers — latter two also needing the browser
  harness below).
- **Status:** FIXED.

### BUG-003 — `config/snmp_creds.json` unprotected by .gitignore (S3, security-adjacent)

- **Subsystem:** secrets hygiene.
- **Location:** `.gitignore`; producer `R/infra_snmp.R` / snmp creds
  store reads `snmp_creds_file` (env-configurable, default
  `/etc/cops-hpc-ops/`); `config/snmp_creds.example.json` invites
  copy-in-place.
- **Root cause:** existing ignore patterns `*.creds` / `*credential*`
  do not match `snmp_creds.json` — the real creds file was untracked
  *and* unignored; one `git add -A` commits community strings.
- **Reproduction:** `git check-ignore config/snmp_creds.json` →
  no match (before fix); a real `config/snmp_creds.json` existed on
  disk untracked.
- **Fix:** `.gitignore` += `config/*creds*.json` with
  `!config/snmp_creds.example.json` negation so the template stays
  tracked.
- **Regression evidence:** `git check-ignore -v` now matches the real
  file and still excludes the example.
- **Status:** FIXED.

### BUG-004 — `global_rules.md` corrupted Git section + dangling RULE.md links (S3)

- **Subsystem:** repo policy docs / doc-test contract.
- **Location:** `global_rules.md` (Git + core-rule table);
  `AGENTS.md` (4 references to `RULE.md`).
- **Root cause:** operator deliberately deleted `RULE.md`
  (`6e1165e0`, Dec 5) and trimmed `global_rules.md`; the trim dropped
  "Do not"/"never" from the Git sentence, leaving
  " automatically `git commit`…" and a core-rule table saying
  "Git commit/push → automatically" — inverting the intended rule and
  contradicting the declared AGENTS.md mirror. AGENTS.md still linked
  `RULE.md` in 4 places → `test-docs.R` link-check failure.
- **Reproduction:** `Rscript tests/test-docs.R` → FAIL dangling-link;
  reading `global_rules.md` shows the corrupted sentence.
- **Fix:** repaired the Git sentence and core-rule table to match the
  AGENTS.md mirror ("never automatically"); repointed the 4 AGENTS.md
  references to `global_rules.md`/`HANDOVER.md`/skills.
- **Regression evidence:** `test-docs.R` green — 120 MD files,
  150 SVGs, no dangling links.
- **Status:** FIXED.

### BUG-005 — `test-bmc-creds-observers` asserts a retired architecture (S4)

- **Subsystem:** BMC credentials UI contract.
- **Location:** `tests/test-bmc-creds-observers.R`.
- **Root cause:** commit `0f8fe442` switched BMC creds to
  agent-provisioned accounts — the UI became read-only + one *static*
  verify button. The test still asserted a dynamic per-row
  `reg_button_observer` (which no longer exists by design), so it
  failed while the production code is correct.
- **Fix:** rewrote the test to the current contract — asserts exactly
  one static-id verify observer and zero dynamic-id observers (the
  protective value preserved: stacked observers can never return).
- **Regression evidence:** `test-bmc-creds-observers.R` PASS.
- **Status:** FIXED.

## Environmental failures (not code bugs — documented, not masked)

### ENV-001 — `tests/test-fresh-node-e2e.sh` fails on `bwrap pivot_root: Invalid argument`

- Root cause: the container lacks the bubblewrap kernel capabilities
  the harness needs; 12/61 inner checks pass, every failure traces to
  the `bwrap` launch, not code. No code change made — environment
  limitation, flagged for CI capability config.

### ENV-002 — playwright-dependent UI tests need a provisioned browser

- `tests/ui/rack-foreground-contrast.js`,
  `tests/ui/mission-control-renderers.js` require `playwright-core` +
  a Chromium at `COPS_UI_BROWSER` (default `/usr/bin/chromium-browser`).
  This box had neither. Provisioned a harness into `/tmp/pw-harness`
  (outside the repo, under the 60% `/` quota): `playwright-core` npm
  module + Chromium headless_shell 131. With
  `NODE_PATH=/tmp/pw-harness/node_modules`,
  `PLAYWRIGHT_BROWSERS_PATH=/tmp/pw-harness/browsers`,
  `COPS_UI_BROWSER=/tmp/pw-harness/browsers/chromium_headless_shell-1148/chrome-linux/headless_shell`
  both tests PASS (browser verified launching).

## Production-verified non-bug (recorded for accuracy)

### NOTE-001 — BMC-creds drain lane is context-dependent, not a code bug

- During tonight's live investigation, credential beats replayed
  through `cops_agent_heartbeat` headless stored correctly; the
  "silent loss" was that *headless* drain flushes did not source
  `R/services/bmc_creds_service.R`, so the merge lane's
  `exists("cops_bmc_creds_store_agent")` gate evaluated FALSE and
  skipped. The production drain (`bin/cops-collect identity-refresh`)
  sources the service — verified converging the backlog live
  (`agent_provisioned` 61→69). The `exists()` gate is defensive by
  design; this audit's `exists()`-guard sweep found no other lane in
  the app that can silently skip under the real load path.
- Recommendation (not applied, low severity): the gate could emit a
  once-per-process log line when it skips so future headless flushes
  surface the missing source immediately.

## BUG-004 addendum — remaining `RULE.md` references (classified)

After repointing the live read-first pointers (README, CONTRIBUTING,
docs/development.md, two skill read-lists, AGENTS.md), these
references remain — all historical/attributional, none are load-bearing:

- `CHANGELOG.md`, `HANDOVER.md`, `docs/review/*`, `audit/*` —
  accurate history of a file that existed at the time. Keep.
- `docs/prompts/*.md` (`§24`, `§22` etc.) — canonical task prompts
  citing section numbers of the deleted file. DEPRECATED refs; the
  sections' content is mirrored in
  `.agents/skills/cops-software-wide-deep-review/SKILL.md`
  (declared "Mirroring RULE.md §§132-961") and AGENTS.md. Left as-is —
  repointing section numbers to mirrored ranges is a doc owner call.
- `.agents/skills/*` §-references — same disposition; the deep-review
  skill carries the mirrored checklist text inline.
- Code comments (`cops-agent.sh:934`, `R/app_server.R:4133`,
  `R/agent_store.R:467`) — "(RULE.md)" attributions; the rule text is
  in the comment itself. Keep.

## BUG-001 addendum — committed regression test

`tests/test-ai-wiring.R` pins the fix: asserts the four AI modules
appear in `COPS_R_SOURCES_LATE` in dependency order before
`app_server.R`, and that `cops_ai_server`/`cops_ai_config_ui`/
`cops_ai_assistant_server` resolve after sourcing. Verified by
negative check — fails when the block is stashed, passes when present.

### BUG-006 — `cops-collect sel-export` calls a removed function → /api/v1/nodes/<n>/sel/export broken (S2)

- **Subsystem:** SEL export CLI/API dispatch.
- **Location:** `bin/cops-collect:567` calls
  `cops_collect_sel_export`; removed by `cd7602ad` (Nov 4, "retire dead
  export shims") under a mistaken "zero callers repo-wide" premise —
  the audit grepped R sources only and missed the bin/ dispatch call
  site. Production path: `bin/cops-api` `/api/v1/nodes/<n>/sel/export`
  → `dispatch("sel-export")` → `cops-collect sel-export` →
  `could not find function`.
- **Fix:** restored the 11-line shim in `R/collect.R` (cache via
  `cops_cached_sel` → `cops_svc_sel_read` → `cops_sel_events_csv`) —
  all helpers still live; only the wrapper was deleted.
- **Evidence:** function resolves post-source; invalid-node input
  returns the `cops_error` envelope (reaches validation, not
  "function not found"). `test-sel-oob`/`test-sel-live` PASS.
- **Status:** FIXED.

### BUG-007 — `cops-inventory-import` calls removed `cops_inventory_import_file` (S2)

- **Subsystem:** inventory CSV import CLI.
- **Location:** `bin/cops-inventory-import:45` — same `cd7602ad`
  retirement; the file-path wrapper was deleted, leaving
  `cops_inventory_import(lines)`.
- **Fix:** inlined the 7-line `readLines` + read-error contract in the
  script (keeps `res$error`/`res$report`/`res$frame` shape the
  script consumes).
- **Evidence:** end-to-end run on a 2-row CSV produces the expected
  report (`REPAIR` rows, quarantine accounting). Braced if/else —
  first draft tripped R's same-line-`else` parse rule.
- **Status:** FIXED.

### BUG-006/007 systemic guard — `tests/test-bin-call-sites.R` (new)

Extracts every `cops_*(` call site in `bin/` (184 sites) and asserts
each resolves to a definition in `R/**` or a shell function in `bin/*`
(2687 defs). Pins the R↔bin boundary an R-only grep cannot see.

## Pass 7 — cross-boundary dangling-reference audit

Systematic check of every producer↔consumer boundary a per-language
grep cannot see. Two real production bugs (BUG-006/007 above); all
other boundaries clean:

| Boundary | Scale | Result |
|---|---|---|
| `bin/` → `R/` `cops_*(` call sites | 184 sites vs 2687 defs | **2 dangling → BUG-006/007 fixed**; guarded by `tests/test-bin-call-sites.R` |
| cops-api `COMMANDS` → cops-collect dispatch | ~54 commands | clean — `sel-refresh`/`refresh-node`/`refresh` are verified remaps |
| JS `Shiny.setInputValue` → `input$*` | 32 ids | all resolve |
| R `sendCustomMessage` → JS handlers | 32 types | all handled (direct + `onMessage` wrappers) |
| JS/R → API URLs | 9 paths | all resolve (`slurm/*` exporter-facing; `assets`/`inventory` in R table) |
| `uiOutput`/`*Output` → `output$*` | 189 consumers / 233 producers | 0 orphans — `cfg_lazy_*` via `output[[key]]`, module ids via `ns()`, group-assign via `paste0` |
| Duplicate function definitions across `R/` | 2687 defs | zero name collisions |
