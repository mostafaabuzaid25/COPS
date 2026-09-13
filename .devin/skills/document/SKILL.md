---
name: document
trigger: document functions / update docs
description: Documentation conventions for COPS. Use when asked to document functions or update documentation.
---

# Documentation (COPS)

COPS has no roxygen2/pkgdown pipeline. Documentation is layered:

## Code-level

- Lightweight `#'` comments above functions — one or two lines on purpose,
  tricky invariants, or non-obvious contracts (e.g. "SHA256 fingerprint of
  the agent CA cert ("" when unavailable)"). Not every function needs one;
  name things well instead.
- Do **not** add/remove comments unless asked — and never delete existing
  comments accidentally. Match the surrounding density.

## Repo docs

- `AGENTS.md` — operational knowledge: verification commands, service
  names, config accessors, agent platform notes, gotchas. **Append learned
  facts here** (new test commands, port numbers, migration steps).
- `docs/` — topical references (`docs/target-agent.md` for the agent
  platform, `docs/api-migration.md` for transport moves). Keep these in
  sync with behavior changes.
- `HANDOVER.md` — session-level state for continuity.

## Rule

Whenever COPS behavior or architecture changes, update:

1. the relevant `docs/*.md` page;
2. affected **SVG architecture diagrams** under `docs/` or `www/`;
3. `AGENTS.md` if new commands/paths/gotchas emerged.

Do not create new doc files to describe a change — update the existing
canonical page for that domain.
