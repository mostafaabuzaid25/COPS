---
name: cops-change-verification
description: Per-change verification gate for any COPS edit — wiring proof, consumer tracing, persistence round-trip, browser evidence, and the RULE.md §22 completion checklist. Use before reporting any nontrivial change done. Full method lives in cops-software-wide-deep-review; this skill is the per-change checklist form.
---

# cops-change-verification — Per-Change Evidence Gate

Every COPS change ends with **evidence, not claims**. Method details and
the software-wide workflow: `.agents/skills/cops-software-wide-deep-review/SKILL.md`.
This skill is the **per-change wiring/evidence checklist** — RULE.md
§§132-961 (the mandatory software-wide change verification rule) in
checklist form. `MODULE TEST PASSED` → `NOT COMPLETE`.

## Completion gate — answer YES with evidence for each (RULE.md §22)

- [ ] New/changed source is actually **loaded** (`R/app_sources.R`,
  `app.R`, `source()`, JS/CSS includes, worker/CLI bootstrap, API route
  registration — dependency order correct, runtime consumer resolves it).
- [ ] All **direct consumers** updated (function callers, routes,
  renderers, JS selectors, tests).
- [ ] **Indirect/shared-contract consumers** checked (assets/profile
  fields, racks.csv, job schema, heartbeat, `inventory_rows`,
  permissions, API envelopes, cache generation, sessions).
- [ ] **API contract** verified (route capability, request/response,
  status codes, error envelope).
- [ ] **Persistence** verified after reload where applicable
  (write → reload → read → same value; outbox/export drain lands).
- [ ] **UI actually wired** (element in rendered DOM, listener
  registered, Shiny input reaches server, observer fires, response
  renders, state survives refresh).
- [ ] **Real browser workflow** exercised for UI-visible change
  (`bin/cops-ui-verify` fixture; console/page errors 0 or documented).
- [ ] At least one **cross-module consumer** regression test run.
- [ ] **Broader software-wide regression** run (parse + affected unit +
  related subsystem + API/integration + browser fixture +
  `./bin/cops-sanity-check`).
- [ ] **Stale references** searched (deletes/renames leave zero
  unexplained active hits; hits classified active/compatibility/
  test-fixture/historical-docs).
- [ ] **Docs/rules** updated where behavior or architecture changed
  (including affected SVG diagrams).
- [ ] **Zero unexplained console/page errors**.

Any required NO → **TASK IS NOT COMPLETE**. Missing evidence → report
`PARTIALLY VERIFIED` / `VERIFICATION INCOMPLETE` / `NOT VERIFIED`,
never DONE/FIXED/PRODUCTION READY (RULE.md §§17, 23 for report format).

## Fixture safety (hard gate)

Fixture/test code must **never** resolve a writable path to production:
the `/opt/COPS` working-tree config (`config/racks.csv`,
`config/*.yml`), `/etc/cops*`, the production registry DB, or
production collection/audit/cache dirs. `cops_fixture_guard()`
(`R/startup_guard.R`) hard-fails on production paths — call it first,
with all `COPS_*`/registry/audit paths redirected to `tempfile()` before
sourcing modules. Fixtures run against the **primary `main` checkout** —
no worktrees or parallel copies — and never restart services or mutate
production runtime state. There is no production override; do not
create one.

## Evidence bar

- Green output lines + assertion counts from each run — never
  "should pass".
- UI change → browser verification counts and console/page-error count.
- Inventory change → live-truth chain end to end on a fixture
  (heartbeat → dirty mark → sync → CSV export → `inventory_rows` → API
  → UI), plus one external consumer regression.
- **No canary, no live-node verification gate** — automated fixture
  evidence on `main` is the complete bar. A live action happens only
  when the operator separately orders one under external-system
  approval, on exactly one named node, never combined
  change+restart+verify in one command.
