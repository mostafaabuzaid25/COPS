---
name: cops-production-smoke-fix
description: Audit COPS, run bounded production smoke tests, and repair verified resource leaks, frontend lag, and inconsistent application behavior through conservative repository-only changes. Use for COPS production stabilization, incremental rewrites, smoke testing, leak diagnosis, and release-readiness work.
---

# COPS production smoke testing and repair

Read [references/production-prompt.md](references/production-prompt.md) for the complete execution prompt and [references/smoke-matrix.md](references/smoke-matrix.md) for coverage. Apply these constraints before executing any repository code.

## Scope and authority

- Treat the checked-out repository as production code. Confirm its absolute root, applicable AGENTS.md files, active branch, dirty files, runtime, and actual application entry points. If no repository is available, request its path or access; never claim production testing occurred.
- Permit source edits, repository documentation, regression tests, and repository-contained temporary fixtures. Resolve symlinks and reject write paths escaping the root. Do not touch another user's edits or use destructive Git resets.
- Permit low-volume, read-only production requests only to identified COPS endpoints using existing authorized access. Preserve TLS verification and redact secrets and personal information.
- Do not reboot, shut down, restart/reload services, signal processes, change deployment links, install packages, alter system configuration, reverse proxy, firewall, mail/Postfix, authentication providers, infrastructure, scheduler state, or nodes. Do not roll out agents. Do not write to production databases, inventory CSVs, queues, or user records. Do not send real email or trigger webhooks. Do not commit or push the COPS repository unless explicitly authorized.
- Repository-only is an effects boundary: inspect scripts and imported startup hooks before execution. Reject commands that write outside the repository, contact real integrations, migrate data, launch collectors, or start background workers. Disable those paths through verified test configuration or mocks before running tests. Avoid production imports with initialization side effects.
- Distinguish saving this reusable skill from modifying the COPS repository; skill publishing does not authorize COPS commits.
- If a source file is watched or loaded dynamically, writing it may activate changes immediately. Determine reload behavior before editing; defer that specific live edit if activation requires a restart or creates an unsafe multi-file intermediate state. Complete safe diagnosis, tests, and a reviewable patch first, then name the exact blocked activation step.

## Execution isolation details

- For R checks, disable automatic startup/environment files using a reviewed `Rscript --vanilla` launch; set repository-contained TMPDIR and cache/output paths before startup. Use a reviewed environment allowlist without production credentials and mock external integrations. Inspect explicit source/load calls too. If isolation cannot be established, run safe static checks only.
- Before opening a live view, verify that it does not write application state or trigger jobs. Limit a live observation batch to 60 seconds and 20 requests total, including automatic polling; disable reviewed polling where possible and close newly opened views afterward. If request volume or side effects cannot be bounded, mark that live check BLOCKED. Do not close the user’s pre-existing sessions.
- For overlapping dirty files or watched source, construct an isolated candidate inside the repository from current working-tree content, including relevant untracked files. Preserve the user’s changes and produce only your incremental delta. Compare current file content with the captured baseline before applying or reversing it; stop on intervening edits. Do not assume a clean Git checkout reproduces the current application.

## Preserve the product

- Preserve the existing COPS stack, supported routes, API contracts, configuration, access roles, and reverse-proxy compatibility. Do not revive COPS-Python or migrate frameworks.
- Collect servers through agents and APIs; collect non-server infrastructure through SNMP. Do not introduce SSH collection.
- Keep stable canonical node IDs, agent-owned live telemetry, explicit user overrides, and consistent UI/API/storage semantics. Missing, stale, and offline readings must not become valid zeros.
- Preserve read-only directory integration and existing authentication behavior. Keep role authorization enforced server-side.
- Use Wazuh and Prometheus as a quality aspiration for coherent navigation, clear health states, useful alerts, and maintainability. Do not copy their architecture or promise equivalent maturity.

## Execute in small verified batches

1. Record a baseline: routes and tabs, critical data paths, current failures, existing checks, dependencies, and deployment activation behavior. Capture bounded timings and resource observations only where access permits. Never log credentials or dump environment variables.
2. Trace each problem from visible symptom to owner, lifecycle, and actual cause. Prioritize data loss/security exposure, crashes/leaks, incorrect state, then lag and consistency. Separate verified defects from hypotheses.
3. For each selected defect, state the evidence, smallest repair, affected contracts, exact validation, rollback patch, and expected activation. Preserve pre-edit content inside a private ignored repository directory if necessary; never include secrets in patches or reports.
4. Implement one coherent, reversible change. Rewrite only the smallest proven broken function/module. Preserve exported contracts or add compatibility adapters. Remove assets only after checking dynamic sourcing, module registration, templates, packaging, and runtime references.
5. Run syntax/static checks and meaningful regression tests in isolation. Use temporary databases, fixture CSVs, mocked agents/SNMP, and intercepted mail. Do not use production credentials in test fixtures. Derive commands from the repository instead of inventing endpoints or test runners.
6. Run the bounded smoke matrix. Default to one sequential request per critical route, no concurrency or automatic retries, and a 10-second request timeout. Reuse already-open authorized sessions; do not launch an extra production application. For leak investigation, use isolated lifecycle repetitions first. In production use at most three sequential repetitions of an already proven read-only action; stop on errors or visible degradation. Do not run load tests, long soaks, profilers, or allocation tracing against production.
7. Compare with baseline and review the diff. Stop the affected batch on new errors, authorization bypasses, data mismatch, worsening responsiveness, or uncontrolled resource growth. Reverse only your own patch when safely possible; never overwrite intervening edits. Report a blocked rollback explicitly.
8. Repeat for remaining verified in-scope defects. Defer broad redesign, destructive cleanup, external activation, and data migrations with concrete reasons. Update repository documentation and existing SVG architecture diagrams when behavior changes.

## Investigate leaks precisely

Check R/Shiny observer and reactive lifetimes, repeated module initialization, session-end cleanup, futures/promises, timers, polling cancellation, retained closures, global session references, database connections/results/transactions, HTTP connections, file descriptors, subprocesses, caches, logs, and temporary files. Check browser event listeners, intervals, subscriptions, duplicate requests, growing DOM trees, and retained chart/table instances.

Give every resource an owner, bounded lifetime, and cleanup on success, error, cancellation, and session exit. Bound cache size and TTL; avoid treating garbage collection, worker killing, or restarts as fixes. Do not label high RSS alone a leak: distinguish retained growth from allocator behavior, warm-up, and intentional caching. State workload, repetitions, measurement scope, baseline, final value, and uncertainty; do not claim leak freedom from a short smoke test.

## Completion evidence

Report changed files and behavior, verified causes, exact checks and results, baseline comparison, observed resource trends, deferred items, rollback method, and activation status. Label every coverage item PASS, FAIL, BLOCKED, or NOT RUN. Separate isolated-test success from live production observations. Never claim deployment, production validation, mail delivery, or comprehensive leak elimination without evidence.
