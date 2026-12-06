---
name: cops-production-smoke-fix
description: Post-deploy read-only smoke observation and conservative hotfix procedure for COPS. Use after a separately authorized release to verify the deployed application, or to diagnose and patch verified production defects (leaks, lag, inconsistent behavior) through repository-only changes. Method defers to the canonical cops-software-wide-deep-review workflow.
---

# COPS Production Smoke + Hotfix — Entry Point

Method is the canonical workflow:
`.agents/skills/cops-software-wide-deep-review/SKILL.md` (provenance,
evidence stages, status vocabulary). Detailed constraints and coverage:
[references/production-prompt.md](references/production-prompt.md) and
[references/smoke-matrix.md](references/smoke-matrix.md). Policy:
`AGENTS.md`, `global_rules.md`, `HANDOVER.md`.

## What this skill is for (its specialty)

1. **Post-deploy smoke** — after a *separately authorized* release
   publishes a tested build, perform bounded **read-only** observation
   of the deployed app URL: served build SHA/fingerprint vs tested SHA,
   TLS + reverse-proxy headers, login/session flow, Shiny WebSocket,
   CSS/JS cache-busting, each reachable tab in both themes, real
   server-rendered data. Read-only means: existing authorized session,
   low-volume GETs, no state-changing clicks, no load test. Bounds from
   smoke-matrix.md (one sequential request per critical route, ~10 s
   timeout, ≤3 repetitions of a proven read-only action; stop on errors).
   This is the DEPLOYED stage of the release-evidence ladder — it is not
   a live-node verification gate and never substitutes fixture evidence.
2. **Hotfix filing** — when smoke or reports surface a verified defect:
   (a) reproduce it in an isolated fixture on `main` (a production
   symptom is a lead, not proof); (b) file the minimal reversible patch
   with evidence, affected contracts, rollback, and the exact activation
   step that is blocked (restart/deploy) — do not claim the running
   service is fixed; (c) hand the blocked activation to the operator
   with a named approval. Never commit/push without explicit request.

## Boundaries (hard)

- Repository-only effects: source edits, docs, regression tests,
  repository-contained fixtures. No service restart/reload, no `/etc`,
  no system packages, no proxy/firewall/systemd/Slurm/BMC/node changes,
  no writes to production DB/CSV/queues, no real email/webhooks, no
  agent rollouts — those are external-system changes needing separate
  explicit approval, and reboot/shutdown is never performed.
- Preserve dirty work and other agents' in-flight files; compare current
  content to the captured baseline before applying or reverting your own
  delta; stop on intervening edits.
- Live observation only with existing authorized access, bounded in
  volume/time; if access or bounds can't be met, mark the check
  `BLOCKED` — never widen scope to force it. `URL DELIVERY BLOCKED` /
  `NOT DEPLOYED` are honest report states.

## Report shape

Per the canonical workflow: findings by severity, changed files +
behavior, exact checks labeled PASS/FAIL/BLOCKED/NOT RUN, baseline vs
observed timings/resources where measured, rollback method, activation
status (live vs blocked), and — for hotfixes — the named blocked
external step. Never claim deployment, production validation, or leak
elimination without evidence.
