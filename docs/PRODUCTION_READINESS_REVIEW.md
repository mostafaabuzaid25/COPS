# Production Readiness Review

> Review date: 2026-09-01  
> Scope: COPS application, collectors, notification engine, reports, public
> documentation, deployment services, and the current production host.  
> Baseline revision: `bfc3dee` on the integration branch, plus the hardening
> changes recorded in the Unreleased changelog.

## Executive assessment

The reviewed build has no known open P0 defect. Two P1 concurrency failures
were reproduced from logs and fixed: competing notification evaluators could
touch SQLite before worker ownership was established, and authentication
storage was initialized for every browser session without a busy timeout.
Focused contention tests now cover both boundaries.

The application passed its complete offline regression suite and deployed-host
sanity checks before the changes. A release candidate must repeat those checks
after deployment. Passing them does not authorize destructive BMC, scheduler,
SEL, or identity tests on production equipment.

The principal residual engineering risk is concentration: `app.R`,
`R/collect.R`, and `R/rule_engine.R` remain large orchestration modules. Their
behavior is tested, but future work should extract server domains and pure
normalizers behind stable contracts rather than perform a broad rewrite.

## Runtime architecture reviewed

```text
Browser -> HTTPS reverse proxy -> loopback Shiny
                                  |
                                  +-> atomic merged snapshot -> UI / reports
                                  +-> auth SQLite (WAL, bounded waits)

systemd refresh daemon -> bounded Slurm / IPMI / SSH collectors
                       -> atomic per-source state and merged snapshot

systemd notification timer -> single locked evaluator
                           -> incident SQLite / durable outbox
                           -> local sendmail
```

Collection and notification scheduling are separate. The refresh daemon owns
collection cadence and never sends mail while holding the collection lock. The
notification timer owns rule cadence and acquires its process lock before it
opens SQLite. Shiny reads published files and does not collect infrastructure
data while rendering.

## Findings and disposition

| ID | Priority | Finding | Disposition |
|---|---:|---|---|
| PR-01 | P1 | Refresh and timer paths could become competing notification evaluators; the CLI opened SQLite before acquiring worker ownership. A production log contained `database is locked`. | Fixed. Timer-only is the default; the legacy switch is explicit and runs after collection unlock. The worker locks before DB initialization. |
| PR-02 | P1 | Authentication DB setup ran per browser session with no SQLite wait policy, creating intermittent login/enrollment lock risk. | Fixed. Process-start initialization, WAL, foreign keys, 15-second busy timeout, connection cleanup, and fail-closed UI were added. |
| PR-03 | P2 | Every active session emitted repetitive `snapshot_loaded` diagnostics, obscuring actionable failures and growing the JSONL log. | Fixed. Process-local keyed throttling retains periodic health evidence; malformed snapshot reads remain structured and visible. |
| PR-04 | P2 | Remote command execution used a shared `/tmp/cops-remote-cmd.sh`; telemetry child source was assembled with an interpolated path. | Fixed. Remote commands use a private `mktemp`, restrictive umask, validation, and cleanup trap. Telemetry paths are argv values. |
| PR-05 | P2 | Four direct R runtime packages were installed on the host but absent from `renv.lock`. | Fixed. Direct packages and required dependencies are pinned; sanity checks now fail on lock drift. |
| PR-06 | P2 | Cold network-model construction is material for a large snapshot. | Accepted with monitoring. The measured cold build was about five seconds, while structural hashing and warm caches keep interactive flow generation near a tenth of a second. Prefer incremental indices if fleet scale grows. |
| PR-07 | P2 | `app.R`, `R/collect.R`, and `R/rule_engine.R` have broad responsibilities. | Open architectural debt. Extract one tested domain at a time; do not combine this with feature work or a production cutover. |
| PR-08 | P3 | Compatibility collector and scheduling paths increase the number of supported runtime combinations. | Open cleanup. Inventory deployments, publish a deprecation window, then remove unused paths with migration notes. |

## Evidence collected

### Baseline verification

- 47 of 47 root R regression scripts passed.
- `cops-sanity-check` reported 59 PASS, 0 WARN, 0 FAIL, and 2 expected SKIP.
- All production services required by the application were active; the
  notification oneshot was correctly inactive between timer invocations.
- Local application requests returned HTTP 200 in about 27 ms warm and 97 ms
  cold during the sample.
- Current collection state completed 350/350 BMC, 350/350 SSH, and 3/3 Slurm
  scheduler targets, yielding 535 merged nodes.
- Notification state had no pending or failed outbox rows. Recent local
  sendmail attempts were accepted; downstream mailbox delivery was not
  independently asserted.
- Data Center and Network HTML/PDF artifacts existed and were non-empty.

### Focused hardening verification

- A real two-process SQLite test holds an immediate authentication write while
  a second process waits and succeeds.
- A competing notification CLI process exits cleanly while another live PID
  owns the worker lock, before database initialization.
- Malformed snapshots return no replacement data and emit a bounded structured
  diagnostic.
- Remote command wrappers reject invalid encoded input and contain no fixed
  temporary filename.
- Source and lockfile checks verify parseability, direct package coverage, and
  the R runtime version.

## Component conclusions

### Backend and collectors

The atomic publish model, PID-owned collection lock, run-scoped worker files,
current-generation failure records, independent source freshness, and bounded
fanout provide a sound failure-containment model. Slurm clusters run in
parallel child processes; a slow head does not serialize all clusters. Generic
SSH transport cancellation still depends partly on the underlying library, so
all new remote paths must retain an outer process deadline.

### Notifications

Incident transitions, recovery, escalation, grouping, durable outbox claims,
service discovery, and watched-service monitoring have fixture coverage. The
single scheduler/worker ownership rule is operationally important: production
must use the timer and leave `COPS_NOTIFY_AFTER_REFRESH` disabled.

### Frontend and reports

The browser consumes compact cached models and stable mounted outputs. Report
downloads are generated artifacts rather than browser-exported text. Current
artifacts are valid and non-empty. Browser-level role navigation, repeated
downloads, and light/dark visual checks remain release-candidate staging gates.

### Security and data protection

HTTPS is server-authenticated; COPS has no mTLS/device-certificate gate.
Authentication combines eligible Linux identity, application access state,
TOTP, bearer session ownership, and exact backend capability checks. Secrets
remain outside tracked source. Privileged power, maintenance, SEL, console,
inventory, notification, and custom-rule handlers require server-side guards
and audit records. Do not validate these controls by issuing destructive
production actions.

### Reproducibility and operations

The repository now records its directly used R packages in `renv.lock`.
Production currently uses the host R library; staging should perform a clean
`renv::restore()` before release so the lockfile, not ambient packages, proves
reproducibility. Logs are available through systemd journals plus structured
diagnostics; define site retention/rotation for JSONL and report artifacts.

## Required release checklist

- [x] All R sources parse.
- [x] Direct R dependencies are recorded in `renv.lock`.
- [x] Root regression scripts pass on the reviewed host.
- [x] Focused notification and authentication contention tests pass.
- [x] JavaScript assets pass syntax checks.
- [x] Documentation links and public rendering tests pass.
- [x] Deployed services, ports, collectors, reports, and sendmail acceptance are observable.
- [ ] Restore the lockfile into a clean staging library and rerun the suite.
- [ ] Exercise viewer, cluster-scoped operator, operator, and administrator browser sessions in staging.
- [ ] Verify repeated HTML/PDF report generation and download in supported browsers.
- [ ] Run an authorized non-destructive scheduler/service recovery drill and confirm trigger plus recovery delivery.
- [ ] Test BMC/SEL/power mutations only against designated staging hardware with an approved rollback.
- [ ] Confirm backup/restore, log rotation, disk alerts, and disaster-recovery ownership for the deployment.

## Recommendations

1. Treat the unchecked release gates above as deployment work, not implied test
   coverage.
2. Add a clean-host `renv::restore`, full regression suite, and documentation
   validation to CI.
3. Add browser automation for auth roles, navigation persistence, rack/node
   drawers, report regeneration, and repeated downloads.
4. Export collection duration, source freshness, notification heartbeat,
   outbox age, report age, and diagnostic-drop counts to the site's monitoring
   system with explicit service-level thresholds.
5. Extract authentication session orchestration and node-drawer server logic
   from `app.R` first; keep each extraction behavior-preserving and covered by
   contract tests.

Related: [Architecture](architecture.md), [Security](security.md),
[Collectors](collectors.md), [Notifications](notifications.md), and the
[Public Release Checklist](public-release-checklist.md).
