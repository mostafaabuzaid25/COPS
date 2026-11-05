# Login-Node Workload Monitoring

COPS samples per-user and per-process activity on protected login and
head nodes, evaluates configurable resource policies, and raises
findings through the standard notification pipeline.  It is
**detection-only**: the engine never kills, suspends, migrates, or
otherwise mutates any process, job, or scheduler state.

## Architecture

```text
agent (cops-agent on each login/head node)
  GET /api/v1/agent/user-activity   per-user cpu/mem/process/session rollups
  GET /api/v1/processes             pid/ppid/comm/cpu/rss/elapsed table
        |
        v
bin/cops-workload-poll  (--schedule via bin/cops-refresh run_workload_cycle)
  cops_workload_sweep()  — API-first fetch per protected asset,
                           detached under .collect.lock.workload.
                           Node load/ncpu/memory context is merged from
                           the collector's live snapshot
                           (cops_workload_snapshot_node -> os/hardware
                           telemetry objects, normalized to flat fields)
        |
        v
R/workload_store.R  (workload.sqlite)
  workload_samples / workload_users / workload_processes / workload_findings
        |
        v
R/workload_policy.R
  cops_workload_evaluate() — classify -> candidates -> finding state
  machine (pending -> firing -> recovering -> resolved, with
  acknowledged/suppressed operator states)
        |
        v
notification pipeline (cops_notify_*)
  WORKLOAD category -> workload_alerts feed -> workload_policy_alert
  template (text + branded HTML).  Events and outbox are committed in
  the same transaction; dry-run policies store SUPPRESSED events only.
        |
        v
Users & Workloads UI (Phase 5b) + REST /api/v1/workloads/*
```

## CPU accounting

`cpu_pct` comes from `ps pcpu`: **lifetime-average** CPU, expressed as a
percentage of *one* core (`cputime / elapsed * 100`).  400 means four
cores-equivalent sustained on average over the process's whole
lifetime — it is *not* instantaneous utilization.  Thresholds are
therefore most useful for "sustained average over N minutes", which is
why every policy pairs `threshold` with `min_duration_s` and
`trigger_persistence_s`.

## Privacy contract

Collected and stored:

- `comm` — the executable name only.  Command lines / argv are **never**
  collected or stored.
- `user`, `uid` — needed for deterministic masking and for policy
  correlation (uid-based system-account exemptions).

Readers:

- `workload.view` sees `user` masked to a deterministic `uid:<n>` handle
  plus the existing PID, executable name and operational metrics.
- `user.activity.read` or `workload.users.reveal` sees real usernames
  instead of handles. Every reveal is audited (`workload.users.view`, at most
  once per actor per hour per service process).

Finding readers apply the same identity rule to structured `user` and
`username` fields inside evidence JSON, including nested objects and arrays.
Handles use the nearest containing object's UID, then the finding UID; an
unknown UID remains `uid:?`. Other evidence fields, numeric precision, zero,
false and source metadata remain available. Authorized readers retain the
original evidence bytes, and masking never rewrites the stored finding.

Restricted finding searches exclude structured identity fields before signed
cursor pagination, so a hidden username cannot be inferred from matching rows.
Visible evidence, node, policy, executable and UID searches remain available.
Malformed or ambiguous identity evidence fails closed. This boundary does not
scrub arbitrary prose or change separately authorized notification history.

## Permissions

| Permission | Capability | Grants |
| --- | --- | --- |
| `workload.view` | `workload:view` | Overview, nodes, trends, masked users/processes/findings, policy read |
| `workload.users.reveal` | `workload:users:reveal` | Real usernames (also granted by `user.activity.read`) |
| `workload.policy.manage` | `workload:policy:manage` | Policy save (PUT) |
| `workload.finding.ack` | `workload:finding:ack` | Acknowledge findings |
| `workload.finding.suppress` | `workload:finding:suppress` | Suppress/unsuppress findings |

Admin/root get everything; `operator` gets `workload.view` (masked only);
`viewer` gets nothing.

## Collection

`bin/cops-refresh` calls `run_workload_cycle()`, which launches
`bin/cops-workload-poll --schedule --write` detached under its own flock
(`$COPS_WORKLOAD_LOCK`, log `$COPS_WORKLOAD_POLL_LOG`) — it never blocks
the node or SNMP cycles, and overlapping ticks collapse.  The poller
honours `poll_interval_s` (minimum 30 s) through a stamp file under the
collection directory.  An unreachable agent records an `ok=0` sample
with an `error_code`; it never fabricates data and never changes
findings — plus a freshness gate freezes a node's findings when its
latest sample is older than `3 * poll_interval_s`.

## Retention

- `retention.samples_days` (default 7): raw per-sample user/process rows.
- `retention.findings_days` (default 90): resolved findings.
- Open findings are retained regardless of age.

## Configuration reference

`config/workload_policies.yml` (path overridable via
`COPS_WORKLOAD_POLICIES_CONFIG` / site key `workload_policies`; the
store lives at site key `workload_db` / `COPS_WORKLOAD_DB`):

```yaml
enabled: yes
poll_interval_s: 120          # min 30
retention:
  samples_days: 7
  findings_days: 90
scope:
  protected_profiles: [cluster-login, cluster-head]  # canonical COPS_PROFILES
  protected_nodes: []       # additive explicit hostnames
  excluded_nodes: []
exemptions:
  system_uid_below: 1000    # uid < this -> classification "system"
  users: []                 # [{user, note, expires}]
  commands: [sshd, bash, ...] # comm allowlist -> "interactive"
  slurm_step_parents: yes   # ancestor slurmstepd -> "slurm_step"
ai_signatures:              # exact case-insensitive comm -> confidence
  - {comm: ollama, confidence: high, label: "Ollama inference server"}
  # Signatures match the stored comm field only — argv/cmdline is never
  # collected (privacy boundary), so generic runtimes (python, node) are
  # NOT signatures: a bare python3 process cannot be told apart from a
  # plain script and stays "compute" by resource shape.  Only dedicated
  # AI executables belong here (inference servers/runtimes at high,
  # agent CLIs such as claude/codex/aider/llm at medium).
policies:
  - id: login_cpu
    type: cpu               # cpu|memory|long_running|gpu|ai_workload|
                            # user_cpu|user_memory
    enabled: yes
    severity: HIGH          # INFO|WARNING|HIGH|CRITICAL
    threshold: 150          # cpu/user_cpu: % of one core (lifetime avg);
                            # memory/user_memory: GiB RSS; gpu: util %
                            # long_running: cpu% floor over min_duration_s
    min_duration_s: 600     # elapsed_s floor for candidates
    trigger_persistence_s: 300   # over-threshold span before firing
    recovery_persistence_s: 300  # clean span before resolved
    cooldown_s: 3600
    dry_run: no             # yes -> event stored SUPPRESSED, never mailed
    recipient_group: administrators
    min_confidence: medium  # ai_workload only: low<medium<high
notifications:
  max_events_per_cycle: 20  # beyond -> one WORKLOAD_POLICY_SUMMARY event
```

Policy writes go through `PUT /api/v1/workloads/policies`
(`workload:policy:manage`) — validated, written atomically (temp →
rename, mode 0600), and audited.

## Users & Workloads workspace

The **USERS & WORKLOADS** top-level tab (lazy — its body renders on first
activation and is gated on `workload:view`; unauthorized sessions see the
standard no-permission card) hosts six sub-tabs:

| Sub-tab | Content |
|---|---|
| **Overview** | Node + window (6 h/24 h/7 d) selectors; LIVE/STALE/UNREACHABLE freshness pills — one per *currently protected* node: the strip is scope-filtered (a node removed from the fleet or scope disappears, though its samples remain queryable per-node until retention) and a protected node with no sample yet shows `UNREACHABLE — no_sample` rather than being silently absent. LIVE = latest sample < 2×poll_interval; UNREACHABLE carries the agent error code; KPI grid (load/cores, memory %, sessions, users, high-resource workloads, active violations); protected-scope summary; per-node cards with descriptive stats (current load/memory/sessions/users plus windowed avg/peak — up to 8 nodes); leaderboards for top-5 users by CPU and RSS and top violators ranked by finding frequency and summed wall time |
| **Active Users** | Server-paginated per-user table from the latest sample per node (sessions, processes, CPU %, cores-equivalent, RSS GiB) with node filter and search |
| **Processes & Workloads** | Server-paginated process table — user, node, PID, comm, CPU %, RSS, runtime, classification pill, policy-state pill. `ai_candidate` rows show "Possible AI workload — review required" with confidence |
| **Violations** | Paginated findings with state/severity/node/policy/search filters; `workload:policy:manage` holders get per-row Acknowledge (note capture), Suppress (1h/4h/24h/7d), and Unsuppress actions behind the shared confirmation overlay; a detail panel shows pretty-printed evidence JSON plus event/outbox transport status (queued/sent/failed) |
| **Policies** | `workload:policy:manage` holders edit scope (protected profiles/nodes, exclusions), exemptions (users with expiry, command allowlist), AI signatures, and per-policy cards (enabled/severity/type-aware threshold — "% of one core", "GiB", "% summed", "GPU %" — durations, dry-run, recipients, min confidence). "Test against latest sample" dry-runs the edited config against the selected node's stored sample — no state change, no mail. Other viewers see a read-only summary |

Usernames in workload tables and structured finding evidence render as `uid:N`
unless the existing reveal permission is granted (a lock pill explains the mask); every
reveal call is audited once per actor per hour. Mutations re-check the
server-side capability — hidden controls are never the enforcement.

Screenshots from the UI verification run:
`tests/ui/results/workloads-overview.png`,
`workloads-processes.png`, `workloads-violations.png`,
`workloads-ack-confirm.png`, `workloads-policies.png`.

## Detection-only guarantee

The sweep performs GET requests only.  No agent endpoint that mutates
state is invoked, and the evaluator only writes to the workload store
and the notification outbox.  Findings are a signal for operators, not
an enforcement mechanism — the recommended action text always routes
through human review ("consider moving the workload to a Slurm job").
