# Smoke coverage

Discover real routes, commands, and fixtures before running checks. Run write-path cases only in an isolated harness with repository-contained data and mocked external services. Record PASS, FAIL, BLOCKED, or NOT RUN with evidence for each applicable row.

| Area | Isolated verification | Bounded production observation |
| --- | --- | --- |
| Startup | Parse/load with collectors, mail, jobs and migrations disabled; verify no startup side effects | Existing health/readiness endpoint if present; do not start another instance |
| Authentication | Allowed/denied roles, expired sessions, unauthorized API rejection | Existing authorized session and its permitted read views; no credential guessing |
| Navigation | Tab/module lifecycle and meaningful loading/error/empty states | Open critical tabs once; check visible errors and responsiveness |
| Telemetry | Fresh/stale/missing/offline and true-zero fixtures; malformed payload rejection | Compare authorized displayed sample with corresponding read API |
| Identity/profile | Stable IDs, override precedence, classification fixtures, VM display | Inspect existing records without editing |
| Rack/inventory | Fixture import/export, placement validation and canonical mapping | Read rack placement and existing inventory; no commissioning |
| Topology | Empty/disconnected/malformed fixtures, duplicate IDs and cleanup | Read existing topology once |
| Notifications | Threshold, severity, cooldown, recovery, dedup, bounded retries; intercepted template delivery | Read rules/history only; never press send/test-delivery |
| User workloads | Fixture severity/credit rules and access restrictions | Authorized read-only view; redact personal data |
| API resilience | Timeouts, invalid JSON, partial failures, cancellation, stale responses | Existing read requests only; no fault injection |
| Lifecycle/leaks | Repeated session/module open-close; resource ownership and cleanup on errors | At most three sequential safe read cycles; no heavy profiler |
| Regression | Existing affected checks plus focused contract regression | Compare with baseline; mark unactivated code as not live-validated |

For isolated lifecycle observations record warm-up separately, then use a fixed small workload with resource counts before/after cleanup. Prefer deterministic evidence such as closed handles and removed observers/listeners alongside memory trends. Fail on repeatable unbounded retention; document inconclusive measurements honestly.
