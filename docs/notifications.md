# COPS Notifications

COPS provides a single shared notification platform for authentication,
access, infrastructure, and operational alerts. It does **not** install,
configure, restart, or modify the host mail service. It only discovers and
uses the existing mail transport.

## Supported transports

COPS looks for one of the following, in order of preference:

1. Local `sendmail` interface (`/usr/sbin/sendmail`)
2. Configured SMTP via environment variables (`COPS_SMTP_HOST`, `COPS_SMTP_PORT`, `COPS_SMTP_USER`, `COPS_SMTP_PASSWORD`)
3. Local mail user agent (`mail`, `mailx`, `s-nail`)

If none is available, the system reports the condition and stores notifications
in the outbox until a transport appears.

## Configuration

`config/notifications.yml` controls:

- Enabled/disabled state
- Recipient groups and rules
- Severity and threshold settings
- Daily/weekly report schedules
- Per-recipient hourly and pending-message safety caps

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
Normalized event
   |
   v
Rule engine / deduplication
   |
   v
Persistent outbox
   |
   v
Discovered mail transport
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

The worker heartbeat, transport readiness, queued/failed/suppressed totals,
and recent delivery activity are shown in **Config > Notifications**.

## Security

- No BMC, SSH, SMTP, or TOTP secrets are stored in rendered email history.
- Subjects are stripped of CR/LF to prevent header injection.
- HTML bodies are escaped when HTML output is produced.
- The SQLite database is created with `0600` permissions.
