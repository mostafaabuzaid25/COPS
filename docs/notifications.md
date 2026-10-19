# COPS Notifications

COPS provides one email-only notification platform for authentication,
access, infrastructure, and operational alerts. It does **not** install,
configure, restart, or modify the host mail service. It submits messages to
the existing local `sendmail` interface.

## Transport

COPS uses only the local `sendmail` interface (`/usr/sbin/sendmail` by
default). The path can be changed with `mail.sendmail_path` in
the file selected by `COPS_NOTIFICATIONS_CONFIG` or `COPS_SENDMAIL_PATH`. If it is unavailable,
messages remain in the durable outbox and retry on schedule. COPS records local
sendmail acceptance; final relay delivery remains visible in the host mail log.

## Configuration

`COPS_NOTIFICATIONS_CONFIG` controls the live routing file (with
`config/notifications.yml` as the development fallback). It controls:

- Enabled/disabled state
- Recipient groups and rules
- Severity and threshold settings
- Daily/weekly report schedules
- Per-recipient hourly and pending-message safety caps

The **Config > Notifications** workspace is divided into focused sections:

- **Overview** — worker and sendmail health, policy queue counts, and operator actions
- **Rules** — metric/service incident rules, health, activity, and delivery history
- **Deliveries** — filterable outbox audit with exact subjects and retry details
- **Templates** — branded template preview and authorized test send
- **Settings & Routing** — global flood limits, built-in feeds, and recipient groups

Only the active section loads its operational data. Opening Config does not
run database migrations or query delivery history.
The server revalidates the authenticated bearer session and exact capability
for each section: `notifications:view` for overview/delivery visibility,
`notifications:manage` for settings, and `notifications:test` for test mail.

## Built-in event feeds

In addition to custom metric rules, COPS ships with built-in event-driven
notification rules. These are toggled in **Config > Notifications > Settings &
Routing > Built-in Event Feeds**:

| Feed | Category | Trigger | Default recipients |
|---|---|---|---|
| `critical_alerts` | `CRITICAL` | Snapshot-inferred critical infrastructure events | Administrators, operators |
| `high_alerts` | `HIGH` | High-severity infrastructure events | Administrators, operators |
| `warning_digest` | `WARNING` | Warning events batched for digest | Administrators, operators |
| `recovery_alerts` | `RECOVERY` | Node/component recovery | Administrators, operators |
| `sel_alerts` | `SEL` | BMC SEL events | Administrators, hardware |
| `slurm_alerts` | `SLURM` | Slurm node state transitions | Administrators, slurm |
| `maintenance_actions` | `MAINT` | Explicit drain/resume action in node drawer | Administrators, operators, slurm |
| `power_actions` | `POWER` | Explicit IPMI power ON/OFF/Reset action | Administrators, hardware, operators |
| `audit_alerts` | `AUDIT` | State-changing audit events | Administrators, security, operators |
| `hardware_alerts` | `HARDWARE` | Hardware sensor alerts | Administrators, hardware |
| `security_alerts` | `SECURITY` | Security events | Administrators, security |
| `collection_alerts` | `COLLECTION` | Collection health issues | Administrators, operators |

Action events (maintenance, power) always run through the normal event store,
rule matching, and outbox flow. They appear in **Deliveries** like any other
notification and respect per-recipient hourly/pending caps. The `audit_alerts`
rule is fired from `cops_audit_log()` and deliberately excludes login/logout,
rule triggers, and mail transport events to avoid noise.

### Repeat interval (dd/hh/mm)

Every feed row carries **Repeat every** `dd`/`hh`/`mm` dropdowns that turn the
feed into a scheduled digest flushed by the notification worker:

- `0 dd / 0 hh / 0 mm` keeps the feed's native behavior — event feeds dispatch
  each event immediately, while `daily_digest` and `weekly_report` keep their
  built-in clock schedule (hour/minute, and day-of-week for the weekly).
- Any positive interval makes the feed a digest: matching events accumulate in
  the event store and the worker emails one batched summary each interval.
  The window covers events since the previous run (or the last interval on the
  first run — enabling a feed never mails historical backlog).
- For `daily_digest` and `weekly_report`, a positive interval replaces the
  clock schedule; the report content itself is unchanged.

Feed digests use the feed's normal recipient routing and respect the same
flood limits as every other notification.

Rule names are not user-entered. COPS derives each name from the executable
condition and scope, for example `CPU Temperature (max) | All infrastructure |
>= 85` or `slurmd.service | Cluster Pioneer | not running`. Generated
descriptions include the real trigger/recovery persistence, notification
behavior, repeat interval, and aggregation setting.

### Stateful incident policy

Evaluation cadence, persistence, notification behavior, and aggregation are
independent:

- **Trigger after condition remains true for** controls `NORMAL → PENDING →
  FIRING` qualification.
- **Recovery persistence** controls `FIRING → RECOVERING → RESOLVED` and is
  separate from metric hysteresis.
- **Notification behavior** selects trigger-only, trigger plus recovery,
  repeat-while-active, one-level escalation, or digest behavior.
- **Aggregation window** is immediate or a chosen timed window. It controls
  email grouping, not evaluation frequency.
- **Group affected nodes by** supports individual node, rule, cluster, rack,
  or the entire affected scope.

The scheduled worker normally evaluates once per minute. Persistent per-node
state includes pending/recovering timestamps and the active incident ID, so a
worker restart does not lose qualification time or create a duplicate
incident. Repeats and escalations remain attached to that incident; they do not
create a new one. The re-alert cooldown applies only after verified recovery.

Absence of telemetry is never interpreted as healthy. Each rule chooses
**Ignore**, **Mark state UNKNOWN** (the conservative default), **Warning**, or
**Create data-quality incident**. A recovery notification requires a current,
verified healthy observation.

Every notification still uses the responsive scope table and plain-text
fallback. **Triggered at** and **Recovered at** remain separate. Timed windows
send only when transitions exist; immediate policy groups transitions produced
by the same evaluation. Durable dedupe keys and recipient flood caps apply to
triggers, repeats, recoveries, and escalations.

Before evaluation, COPS validates that the metric/service exists, the scope
matches nodes, coverage is non-zero, and recipient groups are enabled with
valid addresses. Rule health and coverage are shown rather than silently
skipping invalid rules.

### Service Availability

The rule editor uses a keyboard-searchable systemd service catalog. Search
matches both the exact unit value and its displayed coverage label.
`slurmd.service` is pinned as the recommended Slurm compute-node target and
shows its `observed / scoped nodes` coverage. Pinning keeps it selectable when
catalog coverage is temporarily absent; normal save-time coverage validation
still prevents an enabled zero-coverage rule.

The default path uses the native HTTP node exporter: each target receives
`GET /api/v1/services` to discover units and `GET /api/v1/services?names=...`
to check watched services. Results populate the persistent `service_catalog`,
including first/last seen, last active, current discovery status, and
historical units that are no longer active. Unreferenced historical units are
retained for 180 days. An unchanged full inventory generation is
identity-deduplicated, so the one-minute notification worker does not rewrite
the full catalog. The legacy `pdsh`/`systemctl` collector path is deleted — service discovery is
agent-API only.

Enabled Service Availability rules produce a union of watched services and
scoped hosts. One bounded fanout queries structured `systemctl show` properties
(via the HTTP exporter endpoint) and atomically publishes:

```text
<COPS_COLLECTION_DIR>/services/watched.json
```

The worker evaluates this lightweight cache, whose default maximum age is 150
seconds. Remote collection finishes before the SQLite incident transaction.
No browser session polls nodes, and no rule creates its own SSH connection.

Normalized service states are `RUNNING`, `STOPPED`, `FAILED`, `ACTIVATING`,
`DEACTIVATING`, `RELOADING`, `NOT_INSTALLED`, `DISABLED`, `MASKED`, `UNKNOWN`,
`NODE_UNREACHABLE`, and `COLLECTION_STALE`. Service names must pass a strict
`.service` unit-name validator. Monitoring calls only `systemctl show`; it can
never start, stop, restart, enable, disable, reload, mask, or unmask a service.

Scope can mean every node explicitly selected by the administrator or only
nodes where the service was previously observed. The searchable service picker
is ranked within the selected scope and displays coverage. If the node is
powered off, SSH-unreachable, or its service snapshot is stale, dependent
checks become `SUPPRESSED`/`UNKNOWN`; they do not become failed services and do
not emit an alert storm. Evaluation resumes only after current service state is
verified.

Rule detail exposes two distinct tests. **Evaluate Current State** is a
read-only preview of the current cached evidence and writes no incident or
email state. **Send Synthetic Test** sends fixture failure evidence through the
test delivery path; it does not alter a real node or service.

Scope reports use multipart email: a responsive HTML table for modern clients
and a plain-text fallback. In narrow reading panes, rows become labeled cards
so timestamps and state remain readable without columns running together.

### Guided rule editor

The incident-rule editor is a ten-step wizard (What to monitor → Scope →
Trigger → Persistence & recovery → Severity → Recipients & escalation →
Cooldown/batching → Preview → Test → Save & enable). The same inputs and ids
back every step; a client-side completeness marker is cosmetic only —
`cops_rule_validate()` remains authoritative.

- **Context-aware scope selector.** Scope values are no longer free text:
  `cops_rule_scope_choices()` builds searchable selectize options from the live
  snapshot and the cluster registry — clusters, nodes (labelled
  `node · profile · cluster`, natural-sorted), racks, and canonical profile
  keys from `COPS_PROFILES`. `nodes`/`clusters` are multi-select; the stored
  `scope_value` stays the same comma-separated string. Stored values no longer
  observed are kept and labelled "(not currently observed)". Scope types with
  no value (`all`, `has_gpu`, `cpu_nodes`, `gpu_nodes`) render no selector.
  Custom script rules use the same selector.
- **Typed thresholds.** Numeric metrics render `numericInput`s whose label
  carries the registry unit — `Threshold (°C)`, `(%)`, `(W)`, `(MB)`, `(RPM)` —
  with a unit-appropriate step. `data_type = "state"` metrics render a select
  of observed values (`cops_rule_state_values()`), e.g. current Slurm states.
  Values are still stored as text; validation is unchanged.
- **Preview and test.** Step 8 renders the generated name/description plus the
  real trigger-mail layout (subject, sandboxed HTML iframe, plain-text
  fallback) against synthetic evidence. Step 9 hosts **Evaluate Current
  State** (read-only evidence preview) and **Send Synthetic Test** (authorized
  test recipient only, unchanged).

### Evaluation diagnostics

The rule detail panel shows a "Why did / didn't it fire" list built by
`cops_rule_explain()` from stored evidence: rule/global enablement, metric or
service coverage, scoped-node state counts, persistence progress, cooldown
remaining, recipient-group enabled state and valid address count, last
evaluation, last event, and last delivery result (including the `SENT` →
"ACCEPTED (sendmail handoff)" translation). The next evaluation is always the
next collection cycle.

### Templates tab

**Config > Notifications > Templates** (`notifications:manage`) previews every
registered template with the realistic synthetic payloads from
`cops_notify_template_samples()`: subject, branded HTML in a sandboxed iframe,
and the plain-text body. A light/dark toggle restyles only the iframe
background, not the app theme. **Send test** (`notifications:test`) renders the
sample through `cops_notify_send_test(template = ...)` — the authorized test
recipient lock and `test_mode` are preserved, and the send is confirmed through
the standard overlay.

### Delivery status vocabulary

The Deliveries tab distinguishes `QUEUED`/`PENDING`, `SENDING`, `ACCEPTED`,
`RETRY`, `FAILED`, and `SUPPRESSED`. A successful sendmail handoff is stored as
`SENT` and presented as **Accepted by sendmail** — it confirms local
submission, never inbox delivery. A legend under the table spells out each
state.

## Test email

Synthetic tests use the configured `test_recipient`. Set
`COPS_NOTIFY_TEST_RECIPIENT` to pin the authorized mailbox independently of
editable routing. The setting appears read-only in the workspace while pinned.
Every synthetic message is validated both before it enters the outbox and again
before submission. A mismatch is rejected, never redirected to another group.
Use the **Send Test Email** button in **Config > Notifications** or the CLI:

```bash
bin/cops-notify test --to <authorized-test-address>
```

The CLI, workspace test button, rule synthetic tests, custom-rule test emails,
and template-review script all share this recipient policy. Test buttons submit
only the messages they create; they cannot drain unrelated queued mail. A
transport diagnostic can run while ordinary notifications are paused, provided
the saved configuration is valid. Rule tests do not change production incident
state, trigger counters, or pending operational batches. The compatibility
`cops_rule_trigger()` helper also uses this synthetic test path.

The CLI reports local acceptance and exits nonzero when the message was not
accepted. `SENT` in SQLite means **accepted by local sendmail**. The UI calls
this **Accepted**; neither confirms inbox delivery.

## CLI

```bash
bin/cops-notify status
bin/cops-notify process
bin/cops-notify evaluate
bin/cops-notify test
bin/cops-notify weekly-report --dry-run
bin/cops-notify weekly-report --send
bin/cops-weekly-report --dry-run
```

The command-line tool reads `/etc/cops/cops.env` (or `COPS_ENV_FILE`) before
choosing its application, routing, and database paths. Explicit environment
variables still take precedence. This makes an administrator's direct CLI run
use the same external production configuration as the systemd worker instead
of the repository's development fallback.

## Database

Persistent state lives in SQLite:

- Production: `<COPS_LIB_DIR>/notifications.sqlite`
- Development: `<COPS_LIB_DIR>/notifications-dev.sqlite`

Configuration writes validate the entire candidate before an atomic file
replacement. Malformed or missing explicitly configured routing pauses delivery
and exposes an error in the workspace. Empty or disabled recipient groups stay
empty; they are never repopulated with the administrator address.

Tables:

- `events` — normalized alert events
- `outbox` — pending/retrying/sent/failed messages
- `delivery_attempts` — audit trail per attempt
- `notification_rules` — rule definitions and latest evaluation health
- `notification_rule_state` — persistent per-node incident state
- `notification_rule_transitions` — trigger/repeat/escalation/recovery ledger
- `notification_incidents` — durable incident identity and notification counters
- `service_catalog` — persistent discovered systemd unit inventory by host
- `service_catalog_runs` — discovery-generation identity and timing instrumentation
- `suppression` — active suppression rules
- `report_runs` — digest/report run history

## Architecture

![Notification pipeline](infographics/notification-pipeline.svg)

Rule evaluation is deliberately not performed by Shiny browser sessions.
Enable the worker timer so rules continue to run when nobody has the UI open
and multiple users cannot evaluate the same incident concurrently:

```bash
systemctl enable --now cops-hpc-ops-notify-worker.timer
systemctl status cops-hpc-ops-notify-worker.timer
```

The timer is the sole evaluator owner in a normal production deployment.
`bin/cops-refresh` does not evaluate notifications by default. The compatibility
switch `COPS_NOTIFY_AFTER_REFRESH=1` exists only for installations that do not
run the timer; if enabled, evaluation starts only after the collection lock is
released. Do not enable both scheduling paths.

The worker records snapshot events and their immediate outbox entries in one
transaction, then evaluates metric/service incidents. Recovery fingerprints use
the same identity as the original alert; recoveries update that incident and
retain its original severity for reports. Missing reachability observations do
not manufacture outage or recovery events. Missing telemetry interrupts both
trigger and recovery persistence, including the Ignore policy.

The worker acquires its PID-owned process lock before opening or migrating the
SQLite database. SQLite uses WAL, a bounded busy timeout, transactional incident
updates, and atomic outbox claims. A competing invocation exits cleanly before
database work instead of becoming a second evaluator. A fresh lock directory without its PID
file is treated as an acquisition in progress.

Each delivery claim has an owner token and expiry. The claim increments the
attempt counter; completion and its attempt audit commit atomically. A stale
reader cannot reclaim a message after another worker has attempted it. Missing
transport and transport failures use the same bounded retry policy. The legacy
`delivery.max_retries` setting denotes the **total allowed attempts**, including
the first submission. Retry delays are selected from `retry_minutes`.

A crashed submission has an unknown outcome: sendmail may have accepted it
before the worker lost its database connection. Expired claims therefore become
Failed with an explicit unknown-outcome explanation, rather than automatically
resending. Check the host mail log before using `cops-notify retry <message-id>`.
A manual retry resets the delivery attempt budget while retaining attempt history
and the original Message-ID. Failure of the optional authentication audit log
cannot turn known sendmail acceptance into a retry.

Collection failure does not prevent `process` from draining already queued mail.
The heartbeat reports a degraded evaluation and the CLI returns a failure status
while preserving delivery results. Paused notifications skip evaluation and
remote custom-rule execution.

Daily and weekly reports are scheduled by the worker using the host timezone,
after their configured time (Sunday is `dow: 0`) — or by their `dd`/`hh`/`mm`
repeat interval when one is configured, measured from the previous run.
Every built-in feed can also opt into interval digests the same way (see
"Repeat interval" above). The `report_runs` period claim
and queued messages commit together, so repeated timer runs cannot create the
same report twice. Reports count incident identities across built-in and custom
metric/service rules, exclude synthetic tests, and include unresolved incidents
from before the reporting period. Daily new/recovery counts cover the previous
24 hours; weekly activity covers the reporting period. Scheduled reports queue
without invoking transport inside the scheduling transaction.

The worker heartbeat, sendmail readiness, metric coverage, queued/retrying/
failed totals, and delivery history are shown in **Config > Notifications**.

## Branded email templates

COPS renders multipart/alternative email (plain text + HTML) for every
notification. HTML is built from a shared branded wrapper
(`www/brand/email/cops-email-wrapper.html`) and a per-template body fragment.
The current template set is:

- `temporary-password`
- `password-changed`
- `access-approved` / `access-pending`
- `https-ca-onboarding`
- `critical-alert`
- `recovery`
- `sel-alert`
- `slurm-alert`
- `maintenance-alert`
- `power-alert`
- `audit-alert`
- `daily-digest`
- `weekly-digest`
- `workload_policy_alert` — login-node resource-policy findings
  (branded HTML + plain text), fed by the `workload_alerts` feed

Templates are loaded at startup by `R/zzz_brand_email.R`, which also provides a
plain-text fallback for each when a branded HTML fragment is missing or
disabled. Dynamic values are escaped before rendering; subjects are stripped of
CR/LF to prevent header injection.

## Workload-policy findings

Login-node workload evaluation (`R/workload_policy.R`, documented in
[workload-monitoring.md](workload-monitoring.md)) emits `workload.*`
event categories into the same normalized event → incident → outbox
pipeline described above — there is no separate dispatcher.  Events
and outbox rows commit in one transaction, so a stored incident is
never silently dropped when delivery fails; acknowledgement,
suppression, recovery, cooldown, and repeat behavior reuse the
standard incident machinery.  Policies in dry-run mode store
SUPPRESSED events only.  Findings carry the bounded evidence payload
(`comm`, PID, CPU%, RSS, runtime — never command lines or
environment) and link back to the Users & Workloads finding detail.

## Action email flow

When an operator triggers a maintenance or power action, the handler:

1. Validates authorization and node safety (Slurm drain interlock, head-node
   checks, etc.).
2. Runs the command (`cops_slurm_maintain()` or `cops_ipmi_power()`).
3. On success, calls `cops_notify_event()` with category `MAINT` or `POWER`,
   queues it with `cops_notify_queue_event()`, and processes the outbox so the
   message is submitted to sendmail immediately.
4. `cops_audit_log()` separately records the action; when `audit_alerts` is
   enabled it also queues an `AUDIT` event, except for actions that already have
   a dedicated email or for high-frequency/noisy events (login/logout, rule
   triggers, mail transport).

Both paths use the same outbox, retry, and delivery-audit infrastructure as
rule-based alerts.

## Custom Rules

The **Config > Notifications > Rules** tab is split into two areas:

- **Rule Catalog** — all metric rules (the original rule engine).
- **Custom Rules** — administrator-authored Bash or Python commands that run
  independently on every SSH-managed node in a selected scope and produce one
  combined CSV email table.

Each custom rule contains:

| Field | Purpose |
|-------|---------|
| Rule name / description | Identification and notes |
| Script type | Bash or Python (dropdown) |
| Command / script | The body executed once per scoped node |
| Output | CSV written to standard output; COPS adds node execution columns |
| Schedule | Months / days / hours / minutes / seconds interval |
| Scope | All, cluster(s), node(s), rack, node type, CPU, GPU, or has-GPU |
| Recipient group | Optional COPS group to email the output to |
| Enabled | Whether the scheduler runs it |
| Dry run | Runs on schedule but prefixes status with `DRY_RUN_` and does not email |

The worker resolves the scope to validated SSH targets, transports the script
without interpolating it into the local shell, and executes one bounded `pdsh`
fan-out. Each node runs the selected interpreter independently. The combined
schema always begins with `Hostname` and `Status`, includes the command's CSV
columns, and ends with `Error`.

A one-line result is data rather than a header. For example:

```bash
echo "hello,world"
```

produces `Column 1 = hello` and `Column 2 = world` for every responding node.
For named columns, print a header followed by at least one data row:

```bash
printf 'check,value\nkernel,%s\n' "$(uname -r)"
```

The **Test Rule** button executes immediately without changing schedule state.
**Send Test Email** uses the real branded table and outbox. Successful and
failed nodes remain together, with transport/script failures in their row.

Custom-rule authority is intentionally separate from the notification
administrator role:

| Operation | Required capability |
|---|---|
| Create, edit, delete, enable/disable | `custom-rules:manage` |
| Test, execute, or send its table | `custom-rules:execute` |

The default permission map grants these only through the dedicated
`cops-custom-rule-admin` Linux group. `cops-notify-admin` can manage ordinary
notification routing but cannot fan out commands. At scheduled evaluation,
the worker rechecks the rule's `created_by`/`updated_by` owner; a rule whose
owner no longer has execution permission is disabled as
`DISABLED_UNAUTHORIZED` before any remote target is contacted.

Custom rules are evaluated by `bin/cops-notify process`. In production their
effective resolution is the one-minute worker-timer cadence.
An atomic database claim prevents concurrent workers from executing and
emailing the same due rule twice. Remote execution happens after the metric
rule transaction commits so unreachable nodes cannot hold the notification
database write lock.

The default remote timeout is 60 seconds and the default fan-out is 32, bounded
by `COPS_CUSTOM_RULE_TIMEOUT` and `COPS_CUSTOM_RULE_FANOUT`. Scripts are limited
to 64 KiB. Normalized CSV output and schedule state are stored in
`custom_rules`.

> Custom rules are remote code execution by design. Grant the dedicated
> capabilities only to trusted operators, use the narrowest scope, test before
> enabling, and avoid printing secrets.

![Notification pipeline](infographics/notification-pipeline.svg)

## Security

- No BMC, SSH, mail, or plaintext password secrets are stored in rendered email history.
- Subjects are stripped of CR/LF to prevent header injection.
- HTML bodies are escaped when HTML output is produced.
- The SQLite database is created with `0600` permissions.
