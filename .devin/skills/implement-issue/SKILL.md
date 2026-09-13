---
name: implement-issue
trigger: implement issue / work on #NNN
description: Implements a GitHub issue end-to-end. Use when asked to implement, work on, or fix a specific issue number.
compatibility: Requires the `gh` CLI and an authenticated GitHub session.
---

# Implement a GitHub issue (COPS)

## Before

1. `gh issue view {number}` — read the issue fully, including comments.
   If `gh` isn't authenticated, stop and ask the user.
2. Check the branch: if on the default branch, ask before creating
   `fix-{number}-{short_desc}` (snake_case, hyphen-separated) — COPS does
   not auto-branch/commit.
3. Locate the code with the search tools; read `AGENTS.md` gotchas first.

## During

Follow `AGENTS.md`: source files load via `R/app_sources.R` order;
tests are `Rscript --vanilla tests/test-*.R`; keep the working tree
clean of unrelated changes (`config/racks.csv` is live-mutated).

Verify via the ladder: unit test → headless `bin/cops-collect` →
read-only live → `comp340` → batch.

## After

- Report `git status` + `git diff` summary — do **not** commit/push
  unless explicitly asked.
- Update docs/SVGs/`AGENTS.md` if behavior or architecture changed.
- Reference the issue in your summary (`Implements #NNN`).
