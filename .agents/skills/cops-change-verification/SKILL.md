# cops-change-verification

Every COPS change must end with evidence, not claims. This skill defines
the verification ladder and the fixture-safety contract.

## Verification ladder

Run the narrowest sufficient tier, then widen:

1. **Parse**: `Rscript -e 'parse("<file>")'` for every touched R file;
   `node --check` for JS.
2. **Unit**: the test file(s) covering the touched module.
3. **Integration**: `tests/test-http-api.R` (in-process `/api/v1`) and
   `tests/test-inventory-live-truth.R` for inventory writes.
4. **Browser**: `bin/cops-ui-verify` fixture run (isolated `COPS_*`
   paths) — required for any UI-visible change.
5. **Sanity**: `./bin/cops-sanity-check` — must reach 0 FAIL.

## Fixture safety (hard gate)

Fixture/test code must **never** resolve a writable path to production:

- `/opt/COPS` working tree config (`config/racks.csv`, `config/*.yml`)
- `/etc/cops*` (deployed `racks.csv`, `bmc_map.txt`, site config)
- the production registry DB (`$COPS_LIB_DIR/agent-registry.sqlite`)
- production collection/audit/cache directories

`cops_fixture_guard()` (see `R/startup_guard.R`) hard-fails when a
fixture env var points at a production path. Every fixture test sets
`COPS_*`/`COPS_AGENT_REGISTRY`/`COPS_AUDIT_LOG` to `tempfile()` paths
**before** sourcing the app modules, and calls the guard first.
Fixtures run against the primary `main` checkout's source — never a
worktree or parallel copy — with all writable runtime state (config,
DB, racks.csv, registry, cache, audit) redirected to temporary paths,
so tests do not mutate production runtime state. There is no
production override for this guard — do not create one.

## Evidence required before reporting done

- Green output lines from each test run (not "should pass").
- For UI changes: browser verification counts (e.g. `227/227`) and zero
  console/page errors.
- For inventory changes: the live-truth chain (heartbeat → dirty mark →
  sync → CSV → `inventory_rows` → API → UI) demonstrated end to end on a
  fixture.
- There is no canary and no live-node verification gate — the
  automated evidence above is the complete bar.  A live action happens
  only when the operator separately requests one, under the external
  system-change approval rules.
