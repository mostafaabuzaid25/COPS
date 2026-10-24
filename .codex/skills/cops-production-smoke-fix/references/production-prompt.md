# Copy-ready production execution prompt

Use $cops-production-smoke-fix on the COPS repository available in this workspace. First identify and report the repository root; if it is unavailable, ask for the path/access. Treat this as production stabilization work with changes and test writes limited to the repository.

Goal: make the existing COPS application coherent, responsive, predictable, and maintainable, using Wazuh and Prometheus as quality references. Review the entire repository, map reachable application paths, and repair verified defects in small batches. Incrementally rewrite broken functions/modules when justified by evidence; retain the current stack and public contracts. Do not perform a whole-application rewrite or revive COPS-Python.

Authorization: proceed with conservative, reversible repository edits and isolated tests plus bounded read-only production smoke checks. Check whether edits auto-activate before writing live source. Do not restart/reload services, reboot/shut down hosts, deploy agents, change system configuration or reverse proxy, alter Postfix, install dependencies, mutate production data, send email, or commit/push COPS. Do not run test commands whose imports or startup hooks can cause those effects. Build a reviewable patch and complete safe validation before reporting a specific blocked external action.

Read AGENTS.md and existing tests/docs. Preserve dirty work. Establish a baseline and identify the actual R/Shiny or other runtime, entry points, API routes, modules, authentication/authorization, agent ingestion, infrastructure SNMP path, canonical identity mapping, inventory/rack placement, topology, notifications, and background jobs.

Prioritize:
1. Verified leaks: R/Shiny observers/reactives/sessions, timers, futures/promises, worker lifetimes, database connections/results, HTTP handles, file descriptors, temporary files, unbounded caches/logging, browser listeners, subscriptions, DOM/chart retention, and duplicate polling.
2. Slow initial loads, unnecessary full refreshes, duplicate collection/requests, blocking reactive work, repeated expensive queries, missing cancellation, and stale responses overwriting newer state.
3. Consistent node IDs and precedence between agent observations and explicit user overrides; clear missing/stale/offline states; distinguish absent metrics from valid zero CPU utilization; preserve commissioning and rack placement behavior.
4. Notification rule evaluation, severity, deduplication, cooldown/recovery, retry limits, delivery state, email template rendering, recipient validation, manual versus automatic actions, and user-facing errors. Mock mail delivery; do not notify real recipients.
5. Profile detection, VM-tab population, topology rendering, inventory edits, login-node workload/violation views, server-side access controls, API error handling, and responsive navigation. Verify repository-supported rules before changing them.

For each defect: show evidence and root cause; define a minimal change, rollback, and verification; implement it; add a focused regression test when it protects a meaningful contract; run relevant existing checks; then perform bounded read-only smoke checks if safe access exists. Keep test state inside the repository and isolate all external integrations. Never run load/stress tests on production.

Use one sequential request per critical route with a 10-second timeout and no retries by default. For production leak observations, use at most three sequential repetitions of a proven read-only action; prefer isolated lifecycle testing for meaningful leak evidence. Stop on new errors, degradation, or unexpected side effects. Do not bypass TLS verification or authentication to make checks pass.

Keep server collection agent/API based and infrastructure collection SNMP based. Preserve stable IDs, authentication roles, API compatibility, and reverse-proxy behavior. Remove code only after proving it unreachable, including dynamic registrations/sourcing. Update relevant repository docs and existing SVG diagrams.

Continue until the selected in-scope repairs are complete and validated. Report: findings by severity; files changed and resulting behavior; exact checks with PASS/FAIL/BLOCKED/NOT RUN; before/after timings and resource trends where measured; remaining risks and deferred work; rollback instructions; and whether edits are live or require activation. Do not claim production testing or leak elimination when only isolated tests ran.
