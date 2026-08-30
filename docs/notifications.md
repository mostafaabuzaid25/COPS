# COPS Notifications

COPS provides one email-only notification platform for authentication,
access, infrastructure, and operational alerts. It does **not** install,
configure, restart, or modify the host mail service. It submits messages to
the existing local `sendmail` interface.

## Transport

COPS uses only the local `sendmail` interface (`/usr/sbin/sendmail` by
default). The path can be changed with `mail.sendmail_path` in
`config/notifications.yml` or `COPS_SENDMAIL_PATH`. If it is unavailable,
messages remain in the durable outbox and retry on schedule. COPS records local
sendmail acceptance; final relay delivery remains visible in the host mail log.

## Configuration

`config/notifications.yml` controls:

- Enabled/disabled state
- Recipient groups and rules
- Severity and threshold settings
- Daily/weekly report schedules
- Per-recipient hourly and pending-message safety caps

The **Config > Notifications** workspace is divided into focused sections:

- **Overview** — worker and sendmail health, queue/batch counts, and operator actions
- **Rules** — custom rule list, health, activity batches, and delivery history
- **Deliveries** — filterable outbox audit with exact subjects and retry details
- **Settings & Routing** — global flood limits, built-in feeds, and recipient groups
- **Metric Explorer** — telemetry available for building rules

Only the active section loads its operational data. Opening Config does not
run database migrations, query delivery history, or scan the metric registry.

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

Rule names are not user-entered. COPS derives each name in **metric | scope |
condition** order and refreshes stored names when definitions change. The rule
editor offers a fast 18-metric operational catalog covering availability,
collection, thermal, power, workload, memory, GPU, storage, and SEL data. The
full dynamic sensor registry remains available in Metric Explorer.

Rules have two independent time controls:

- **Condition must stay true for** is an optional persistence filter.
- **Send scope table every** is the batching interval (five minutes by
  default).

Every worker evaluation records node transitions. At each completed batch
boundary, COPS sends one table per rule containing all nodes in that rule's
scope that triggered or recovered during the interval. The table is used even
when only one node changed. **Triggered at** and **Recovered at** are separate
columns; a recovery in a later batch retains the incident's original trigger
time. Empty windows do not send mail. The re-alert cooldown applies only after
recovery and a later new incident.

Before evaluation, COPS validates that the metric exists, the scope matches at
least one node, telemetry is available inside that scope, and the selected
recipient group is enabled with valid addresses. Rule health and metric
coverage are displayed in the configuration page instead of silently skipping
bad rules.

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
- `notification_rule_transitions` — trigger/recovery ledger used for batching
- `suppression` — active suppression rules
- `report_runs` — digest/report run history

## Architecture

```text
COPS snapshot
   |
   v
Single system notification worker (once per minute)
   |
   v
Previous snapshot vs current snapshot
   |
   v
Metric/scope validation
   |
   v
Persistent per-node state and transition ledger
   |
   v
Five-minute per-rule batch + idempotency key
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
- **Custom Rules** — user-defined Bash or Python scripts that run on a schedule
  and display their output as either a CSV table or a plain-text log.

Each custom rule contains:

| Field | Purpose |
|-------|---------|
| Rule name / description | Identification and notes |
| Script type | Bash or Python (dropdown) |
| Script text | The script body; a shebang is added only if missing |
| Output format | CSV table or text log (dropdown) |
| Schedule | Months / days / hours / minutes / seconds interval |
| Scope | Same scope types as metric rules; scoped host list is exposed to the script |
| Recipient group | Optional COPS group to email the output to |
| Enabled | Whether the scheduler runs it |
| Dry run | Runs on schedule but prefixes status with `DRY_RUN_` and does not email |

The scoped host list is passed to the script as the `COPS_SCOPE_NODES`
environment variable. The **Test Rule** button executes the selected rule
immediately without changing its schedule. Results, exit code, duration, and
output are shown in the detail panel; CSV output is rendered as a table.

Custom rules are evaluated by `bin/cops-notify process` (called from
`bin/cops-refresh` after each collection cycle), so the effective resolution is
the refresh interval. When a recipient group is selected and the script succeeds,
the output is queued as a COPS branded email: CSV results are rendered as a
table; text results are shown as a `<pre>` code block.

Scripts run with a 120-second timeout and a 1 MiB output cap. Output is stored
in the `custom_rules` table and rotated by normal SQLite retention.

## Security

- No BMC, SSH, mail, or TOTP secrets are stored in rendered email history.
- Subjects are stripped of CR/LF to prevent header injection.
- HTML bodies are escaped when HTML output is produced.
- The SQLite database is created with `0600` permissions.
