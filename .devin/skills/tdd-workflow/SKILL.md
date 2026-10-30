---
name: tdd-workflow
trigger: writing or reviewing tests
description: Testing workflow for COPS. Use when writing any code (new features, bug fixes, refactors) or reviewing tests.
---

# Testing workflow (COPS)

COPS has **no testthat/devtools** — tests are plain R scripts under
`tests/test-*.R` plus one Python unittest file. Each test sources the
files it needs and exits non-zero on failure.

## Running tests

```bash
Rscript --vanilla tests/test-agent-update-flow.R
Rscript --vanilla tests/test-agent-ui.R
python3 tests/test_agent.py                 # agent/updater unit tests
Rscript --vanilla -e 'parse("R/agent_ui.R")'  # quick parse check
./bin/cops-sanity-check                     # repo-wide sanity (0/1/2)
```

The full verified command list lives in `AGENTS.md` — keep it updated when
adding tests.

## Writing a test

Copy the nearest existing test's structure:

```r
# tests/test-my-feature.R
source("R/utils.R"); source("R/site.R")
source("R/agent_store.R")
# ... minimal sources needed

local <- new.env()
# stub heavy deps by shadowing functions in the calling env, or use
# tempdirs/temp sqlite paths via Sys.setenv(COPS_AGENT_REGISTRY=tmp)

stopifnot(isTRUE(res$ok), res$data$x == "expected")
cat("my feature tests: OK\n")
```

- End every test file with a `*: OK` line — that's the success signal.
- Prefer `stopifnot`/`identical` assertions; print the got-vs-expected on
  failure paths that have bitten before.
- For DB tests point `COPS_AGENT_REGISTRY` at a tempfile so the real
  registry is never touched.
- For network tests stub the HTTP layer (`cops_agent_post` etc.) — never
  hit real nodes in unit tests.

## TDD discipline

1. Reproduce the bug or write the failing test first.
2. Implement the minimal fix.
3. Run the file's test + the tests of callers.
4. For infra-touching code: mock first, then verify live on one explicitly approved node
   (the designated test node — currently `gpu034`/`gput034`) — never straight to fleet.

## Verification ladder for infra changes

unit test → mock/stub → `Rscript` headless path (`bin/cops-collect`) →
read-only live check (curl/ssh inspect) → one approved node → small batch → fleet.

Reboot/shutdown/power actions: mocks and dry-run only, always.

## Regression patterns worth testing

- **Verify-what-you-assert**: a check that only tests "service active" or
  "healthy answer" credits the *old* state — always compare the version/
  end-state you intended, not just liveness.
- **Envelope shapes**: both `res$data$x` and `res$output$x` nestings.
- **Bounded queries**: any `LIMIT`/`head()` candidate selection needs
  deterministic ORDER BY or tail items starve.
- **NA leaks**: NA fields rendering as literal "NA" strings in UI.
