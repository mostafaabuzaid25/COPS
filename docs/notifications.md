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
- **Settings & Routing** — global flood limits, built-in feeds, and recipient groups
- **Metric Explorer** — telemetry available for building rules

Only the active section loads its operational data. Opening Config does not
run database migrations, query delivery history, or scan the metric registry.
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

Full SSH inventory periodically runs read-only `systemctl list-units` and
`list-unit-files` through the existing bounded pdsh collector. Results populate
the persistent `service_catalog`, including first/last seen, last active,
current discovery status, and historical units that are no longer active.
Unreferenced historical units are retained for 180 days. An unchanged full
inventory generation is identity-deduplicated, so the one-minute notification
worker does not rewrite the full catalog.

Enabled Service Availability rules produce a union of watched services and
scoped hosts. One bounded pdsh fanout queries structured `systemctl show`
properties and atomically publishes:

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

## Test email

The only authorized test recipient during development is `<COPS_ADMIN_EMAIL>`.
Use the **Send Test Email** button in **Config > Notifications** or the CLI:

```bash
bin/cops-notify test --to <COPS_ADMIN_EMAIL>
```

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

```text
COPS metric snapshot + watched-service cache
   |
   v
Single system notification worker (once per minute)
   |
   v
Rule evaluator + coverage validation
   |
   v
Persistent incident state machine
   |
   v
Suppress / trigger / recover / repeat / escalate
   |
   v
Notification policy + optional grouping/aggregation
   |
   v
Persistent outbox and atomic delivery claim
   |
   v
Local sendmail
   |
   v
Delivery history / audit
```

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

The worker acquires its PID-owned process lock before opening or migrating the
SQLite database. SQLite uses WAL, a bounded busy timeout, transactional incident
updates, and atomic outbox claims. A competing invocation exits cleanly before
database work instead of becoming a second evaluator.

The worker heartbeat, sendmail readiness, metric coverage, queued/retrying/
failed totals, and delivery history are shown in **Config > Notifications**.

## Branded email templates

COPS renders multipart/alternative email (plain text + HTML) for every
notification. HTML is built from a shared branded wrapper
(`www/brand/email/cops-email-wrapper.html`) and a per-template body fragment.
The current template set is:

- `enrollment-token`
- `reset-token`
- `access-approved` / `access-pending`
- `https-ca-onboarding`
- `enrollment-completed`
- `critical-alert`
- `recovery`
- `sel-alert`
- `slurm-alert`
- `maintenance-alert`
- `power-alert`
- `audit-alert`
- `daily-digest`
- `weekly-digest`

Templates are loaded at startup by `R/zzz_brand_email.R`, which also provides a
plain-text fallback for each when a branded HTML fragment is missing or
disabled. Dynamic values are escaped before rendering; subjects are stripped of
CR/LF to prevent header injection.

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

- No BMC, SSH, mail, or TOTP secrets are stored in rendered email history.
- Subjects are stripped of CR/LF to prevent header injection.
- HTML bodies are escaped when HTML output is produced.
- The SQLite database is created with `0600` permissions.
