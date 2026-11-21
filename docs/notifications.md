# COPS Notifications

COPS provides one email-only notification platform for authentication,
access, infrastructure, and operational alerts. It does **not** install,
configure, restart, or modify the host mail service. It submits messages to
the existing local `sendmail` interface.

## Pipeline at a glance

Every notification flows through the same pipeline:

![Notification pipeline](infographics/notifications-pipeline.svg)

- **Event sources** — merged snapshot diffs (including Slurm state changes),
  the watched-service cache, audit and operator action events, workload-policy
  findings, and metric/service rules all produce the same normalized event
  shape. There is no separate dispatcher per source.
- **Classify** — Slurm transitions pass through the deterministic
  classifier in `R/notification_slurm.R`, which decides between an incident,
  a LOGGED activity record, or no event at all (see
  [Slurm state classification](#slurm-state-classification)).
- **Incident** — events and their outbox entries commit in one SQLite
  transaction, so a stored incident is never silently dropped when delivery
  fails. Acknowledgement, suppression, recovery, cooldown, and repeat state
  reuse the standard incident machinery.
- **Render** — `cops_email_render()` turns one structured
  `cops_email_message` into branded HTML plus a genuine plain-text
  alternative (see [Email design system](#email-design-system)).
- **Outbox & audit** — the durable outbox claims, retries, and records every
  attempt in `delivery_attempts`. A sendmail handoff is stored as `SENT` and
  shown as **Accepted** — local acceptance, never inbox delivery.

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
- Display timezone for rendered times (`display_timezone`)
- Slurm state-classification policy (`slurm.*`)
- Per-recipient hourly and pending-message safety caps

The **Config > Notifications** workspace is divided into focused sections:

- **Overview** — worker and sendmail health, policy queue counts, recent
  activity, and operator actions. Unavailable or unreadable storage is shown
  distinctly from zero activity, and transport readiness is never presented
  as inbox-delivery confirmation.
- **Rules** — metric/service incident rules, health, diagnostics, and
  event/delivery history.
- **Deliveries** — paginated, filterable outbox audit (status, type,
  recipient/subject search, 24h/7d/30d/all date presets; 25/50/100-row pages)
  with per-message detail and audited retry for `notifications:manage`.
- **Templates** — branded template preview (desktop/mobile width,
  HTML/plain-text modes, rendered-output checks) and authorized test send.
- **Settings & Routing** — global flood limits, display timezone, built-in
  feeds with repeat-interval presets (Immediate … Weekly, or custom
  dd/hh/mm), and recipient groups with per-address validation.

Only the active section loads its operational data. Opening Config does not
run database migrations or query delivery history.
The server revalidates the authenticated bearer session and exact capability
for each section: `notifications:view` for overview/delivery visibility,
`notifications:manage` for settings, deliveries detail bodies, and retry,
and `notifications:test` for test mail.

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
| `slurm_alerts` | `SLURM` | Slurm node state transitions that open incidents | Administrators, slurm |
| `slurm_activity` | `SLURM` activity | LOGGED Slurm activity (PLANNED, RESERVED, power transitions) — digest only | Administrators, slurm |
| `maintenance_actions` | `MAINT` | Explicit drain/resume action in node drawer | Administrators, operators, slurm |
| `power_actions` | `POWER` | Explicit IPMI power ON/OFF/Reset action | Administrators, hardware, operators |
| `audit_alerts` | `AUDIT` | State-changing audit events | Administrators, security, operators |
| `hardware_alerts` | `SSH`, `BMC`, `THERMAL`, `CPU`, `MEMORY`, `GPU`, `STORAGE` | Hardware, storage, and connectivity alerts | Administrators, hardware |
| `hardware_alerts` | `SEL` | All BMC system event log entries, including informational and deasserted entries | Administrators, hardware |
| `hardware_alerts` | `AGENT` | Agent heartbeat offline (registry `assets.last_seen` beyond `agent_offline_sec`) | Administrators, hardware |
| `security_alerts` | `SECURITY` | Security events | Administrators, security |
| `collection_alerts` | `COLLECTION` | Collection health issues | Administrators, operators |
| `workload_alerts` | `WORKLOAD` | Login-node workload-policy findings | Administrators, operators |
| `daily_digest` | report | Daily operations summary on a clock schedule | Operators; administrators if operators have no enabled recipients |
| `weekly_report` | report | Weekly operations summary on a clock schedule | Weekly-reports group |

System event log (SEL) events share **Hardware alerts** routing and its
immediate or digest schedule. Their severity, source timestamps, raw SEL
evidence, and explanation remain available. There is no separate SEL feed
setting. Existing `sel_alerts` configuration is folded into `hardware_alerts`:
an explicit hardware policy takes precedence; a legacy SEL-only policy is
carried over when no hardware policy exists. Previously queued SEL messages
retain their rendered content and remain visible in delivery history. Hardware
digests skip SEL entries already covered by a legacy SEL digest while retaining
unreported hardware events in the same time window. Pending SEL entries keep
their previous reporting window until the first combined digest, even if the
hardware feed ran more recently.

New SEL entries are recorded as activity (`LOGGED`), including informational
entries and deassertions (recorded as informational evidence). They appear in
hardware digests and daily/weekly notable events without increasing open-incident
counts. The first usable SEL
observation establishes a silent baseline; only newly observed entries after
that point notify. Existing checkpoint records seed this baseline during an
upgrade, so the change does not replay the historical SEL backlog.
Notification evaluation consumes published SEL evidence from operator reads;
it does not schedule BMC sweeps or clear SEL records.

Action events (maintenance, power) always run through the normal event store,
rule matching, and outbox flow. They appear in **Deliveries** like any other
notification and respect per-recipient hourly/pending caps. The `audit_alerts`
rule is fired from `cops_audit_log()` and deliberately excludes login/logout,
rule triggers, and mail transport events to avoid noise.

The `slurm_activity` feed is digest-oriented: PLANNED allocations,
RESERVED transitions, and power-state changes are LOGGED as activity rows
rather than incidents, then summarized on the feed's repeat interval. An
empty interval produces no mail. A typical digest subject:

```text
[COPS][INFO][SLURM] 8 scheduler events | Oct 21
```

### Repeat interval

Every feed row carries a **Repeat** preset select — `Immediate (0)`,
`Every 5 minutes`, `Every 15 minutes`, `Hourly`, `Every 2 hours`, `Daily`,
`Weekly`, or `Custom…` (which reveals the raw `dd`/`hh`/`mm` pickers). Presets
map onto the stored `repeat_days`/`repeat_hours`/`repeat_minutes` keys, so the
configuration format is unchanged. A positive interval turns the feed into a
scheduled digest flushed by the notification worker:

- `0 dd / 0 hh / 0 mm` keeps the feed's native behavior — event feeds dispatch
  each event immediately, while `daily_digest` and `weekly_report` keep their
  built-in clock schedule (hour/minute, and day-of-week for the weekly).
- Any positive interval makes the feed a digest: matching events accumulate in
  the event store and the worker emails one batched summary each interval.
  The window covers events since the previous run (or the last interval on the
  first run — enabling a feed never mails historical backlog). A feed with no
  matching events produces no digest and does not advance the schedule.
- For `daily_digest` and `weekly_report`, a positive interval replaces the
  clock schedule; the report content itself is unchanged.

Feed digests are rendered by `cops_email_build_digest()`: severity-count
summary tiles, then one section per group (severity by default) with a
`Time (<TZ>) | Node | State | Severity` table — `Summary` replaces `State`
for non-SLURM feeds, and Severity shows the tone label. Rows are sorted by
time, capped at 40 per digest, with an "… and N more — open COPS" tail.
Digests use the feed's normal recipient routing and respect the same flood
limits as every other notification.

### Time handling

Canonical timestamps are stored as UTC ISO-8601 with a `Z` suffix
(`cops_notify_timestamp()`). Rows written by older versions with a `%z`
numeric offset still parse through `cops_notify_parse_time()` — the reader
accepts both formats; only the writer changed. Display times are rendered in
`display_timezone`, resolved in this order:

1. `display_timezone` in `notifications.yml`
2. `COPS_NOTIFY_DISPLAY_TZ` environment variable
3. `display_timezone` in `site.yml`
4. `America/New_York` (the RCCI deployment default)

The value must be an `OlsonNames()` zone — invalid values fall back to UTC
rather than crashing the renderer. DST transitions are handled by the Olson
database; scheduling (digests, daily/weekly reports, cooldown windows)
follows the display zone, so a digest window labelled "Oct 21" means Oct 21
in the configured zone. Digest table cells show `1:31 PM` when the window
sits on one display-zone day and `Oct 21, 1:31 PM` when it spans days.

### Slurm state classification

Slurm node-state transitions are parsed token-wise (never by substring) by
`cops_notify_slurm_parse()` and mapped by `cops_notify_slurm_classify()` in a
deterministic first-match order. The collector's display label
(`IDLE+DRAIN`, `DRAINED$`, `MIXED-`) is split into a base state plus flag
tokens; structured `state_base`/`state_flags` take precedence when present.
Each transition maps to exactly one condition:

| # | Condition (first match wins) | Default severity | Result |
|---|---|---|---|
| 1 | Base `UNKNOWN`, missing, or `INVALID_REG` flag | WARNING | `data_quality` event — never opens or recovers an incident |
| 2 | `NOT_RESPONDING` flag with a live base state | WARNING | `unresponsive` incident |
| 3 | Base `DOWN`/`FAIL` | CRITICAL | `down` incident — INFO `maintenance` incident when maintenance context applies |
| 4 | Base `FAILING`/`ERROR` | HIGH | `failing` incident |
| 5 | Base `DRAINING`/`DRAINED` or `DRAIN` flag | WARNING | `drain` incident — INFO `maintenance` incident when maintenance context applies |
| 6 | Power flags (`POWERED_DOWN`, `POWERING_*`, `POWER_DOWN`, `REBOOT_*`) or base `FUTURE` | INFO | `power_activity` — LOGGED activity, no incident |
| 7 | `PLANNED` flag or base `PLANNED` | INFO | `planned` — LOGGED activity (`MIXED-` shorthand parses to MIXED+PLANNED) |
| 8 | `RESERVED` flag or base `RESERVED` | INFO | `reserved` activity — `maintenance` activity with maintenance context |
| 9 | Healthy base (`IDLE`, `ALLOCATED`, `MIXED`, `COMPLETING`) without `DRAIN` | INFO | `healthy`/`recovered` — closes a tracked incident; `maintenance` activity only when the explicit `MAINTENANCE` flag is set |
| — | Anything unrecognized | WARNING | `data_quality` — records nothing, touches no incident |

**Maintenance context** is true when any of these hold: the explicit
`MAINTENANCE` flag (sinfo `$` suffix), the operator-set Slurm reason matching
one of `slurm.maintenance_reason_patterns` (default: `maint`, `firmware`,
`upgrade`, `reboot`, `scheduled`, `planned`, `reservation`,
`hardware replacement` — case-insensitive), or a fully-drained node the
collector flagged `safe_for_maintenance` with an operator-set reason. In
maintenance context a DOWN or drain transition is an INFO `maintenance`
incident instead of a CRITICAL/WARNING alert. Rule 9 deliberately honors only
the explicit flag — a stale reason string left over from a cleared drain must
never block a healthy node from recovering.

**Data quality** results never create, update, or recover an incident: they
record a WARNING event so operators see unreadable classification without
corrupting incident state.

**Escalation** — when a tracked incident's severity worsens (for example
`DRAIN → DOWN`), the follow-up event carries `escalated = TRUE`, bypasses
suppression the same way recoveries do, and mails with a `[CRITICAL]`
(or new-severity) subject tag.

**Recovery** — a Slurm recovery mail is emitted only when a transition clears
a *tracked* incident. Healthy observations on a node with no open incident
produce nothing, and missing/unreadable observations produce nothing either —
recovery requires current verified evidence.

### Agent heartbeat liveness

The authoritative liveness signal is the agent-registry heartbeat:
`assets.last_seen` compared against the shared `agent_stale_sec` /
`agent_offline_sec` thresholds (`cops_agent_thresholds()` in
`R/agent_store.R`; defaults 900 s / 7200 s, overridable in `site.yml` or via
`COPS_AGENT_STALE_SEC`/`COPS_AGENT_OFFLINE_SEC`). The engine's
`cops_notify_agent_liveness()` pass runs inside the same worker tick as the
other diff passes and reuses `cops_agent_status_label()` for the timeout math
— SSH or BMC reachability is never consulted. Each evaluation maps the
label to one tracked state per `asset_id`:

| Tracked state | Meaning |
|---|---|
| `ok` | agent heartbeats inside `stale_sec` (Healthy and the update/certificate labels all mean "agent alive") |
| `stale` | heartbeat age beyond `stale_sec` but inside `offline_sec` |
| `offline` | heartbeat age beyond `offline_sec` |

The per-asset map rides the notification snapshot checkpoint
(`agent_liveness` on the previous-snapshot RDS), so worker restarts resume
the comparison instead of re-alerting. Transitions:

- `ok`/`stale` → `offline` fires one `AGENT_OFFLINE` incident (category
  `AGENT`, severity WARNING, `hardware_alerts` feed, `agent_offline`
  template). Repeated evaluations dedupe on the open incident — no duplicate
  mail.
- any → `ok` emits a RECOVERED mail (`agent_recovered` template) **only**
  while an open `AGENT_OFFLINE` incident exists — recovery never opens a new
  incident.
- any → `stale` records the state but produces no event.
- **First observation seeds the baseline and never alerts.** An asset first
  seen already `offline` is indistinguishable from "offline before tracking
  existed"; seeding avoids an alert storm on first deploy or upgrade. The
  only exception is that a first-seen `ok` asset still runs the recovery
  check so an incident orphaned by a lost state file closes cleanly.
- Decommissioned/retired assets never alert: `lifecycle_state` of
  `retired`/`decommissioned`/`merged`, `status` of
  `retired`/`inventory_only`/`slurm_only`, assets without an `agent_id`, and
  agentless/enrollment-pending rows are excluded from tracking. A tracked
  asset that is retired or removed drops its state; an open incident
  resolves silently with no mail.
- While an open Slurm maintenance incident covers the node (recorded
  metadata `condition = "maintenance"`), an `offline` transition is
  suppressed **and** the tracked state is frozen — a heartbeat that never
  resumes still fires the `ok → offline` edge once the window closes.

The `AGENT` category routes to `hardware_alerts` (administrators + hardware
group) and renders through the shared email design system: the mail carries
hostname, asset id, last heartbeat, offline threshold, profile, and cluster.
Delivery status semantics are unchanged — `SENT` means *accepted by local
sendmail*, never an inbox-delivery guarantee.

## Rule names and validation

Rule names are not user-entered. COPS derives each name from the executable
condition and scope, for example `CPU Temperature (max) | All infrastructure |
>= 85` or `slurmd.service | Cluster Pioneer | not running`. Generated
descriptions include the real trigger/recovery persistence, notification
behavior, repeat interval, and aggregation setting.

Before evaluation, COPS validates that the metric/service exists, the scope
matches nodes, coverage is non-zero, and recipient groups are enabled with
valid addresses. Rule health and coverage are shown rather than silently
skipping invalid rules.

## Stateful incident policy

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

## Service availability rules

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

## Guided rule editor

The incident-rule editor keeps its ten logical steps (`data-rule-step` 1–10:
What to monitor → Scope → Trigger → Persistence & recovery → Severity →
Cooldown/batching → Recipients & escalation → Preview → Test → Save &
enable), grouped under four disclosure blocks — **Details & trigger**,
**Recovery**, **Notification behavior**, and **Recipients** — with Preview,
Test, and Save always visible. The same inputs and ids
back every step; a client-side completeness marker is cosmetic only —
`cops_rule_validate()` remains authoritative. The Details block renders a
one-line human sentence of the staged condition via `cops_rule_condition_label()`.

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
- **Preview and test.** The Preview step renders the generated name/description
  plus the real trigger-mail layout (subject, sandboxed HTML iframe,
  plain-text fallback) against synthetic evidence. The Test step hosts
  **Evaluate Current State** (read-only evidence preview) and **Send Synthetic
  Test** (authorized test recipient only, unchanged).

### Evaluation diagnostics

The rule detail panel shows a "Why did / didn't it fire" list built by
`cops_rule_explain()` from stored evidence: rule/global enablement, metric or
service coverage, scoped-node state counts, persistence progress, cooldown
remaining, recipient-group enabled state and valid address count, last
evaluation, last event, and last delivery result (including the `SENT` →
"ACCEPTED (sendmail handoff)" translation). The next evaluation is always the
next collection cycle.

## Deliveries audit view

The Deliveries tab is a server-side paginated audit of the outbox
(`cops_notify_outbox_page()` — one count query plus one page query):

- **Filters** — status (all six states), template/type, debounced
  recipient-or-subject free-text search (literal `%`/`_` in the term are
  escaped — they are not wildcards), and a date preset (24 h / 7 d / 30 d /
  all).
- **Columns** — Queued (display timezone), Recipient, Subject, Type, status
  pill, Attempts, truncated last error (full text in the tooltip), next
  retry, transport acceptance (`transport` + `transport_id`), and a related
  incident link that opens the event summary from `events` or
  `notification_rule_events`.
- **Status vocabulary** — `QUEUED`/`PENDING`, `RETRY`, `SENDING`,
  `FAILED`, `SUPPRESSED`, and `SENT` presented as **Accepted**. A standing
  caption under the table reads "Accepted by local sendmail ≠ inbox
  delivery". `SENDING` rows are live claims that have not yet completed or
  expired.
- **Message detail** — headers (queued, recipient, subject, type, status),
  the full `delivery_attempts` trail, and for `notifications:manage` the
  rendered body as a sandboxed `srcdoc` iframe or plain text. Viewers see
  headers and attempts only.
- **Retry** — a `FAILED` row can be requeued by `notifications:manage`
  after a confirmation overlay. Retry uses the same update as
  `bin/cops-notify retry <message-id>`: `RETRY` status, attempt counter
  reset, immediate next attempt, cleared last-error. Because a crashed
  submission has an unknown outcome — sendmail may have accepted it before
  the worker lost its database connection — **an operator-confirmed retry
  may send a duplicate message**; check the host mail log first. The retry is
  audit-logged with the message id as target.

## Flood protection

Two per-recipient safety caps apply to every message at queue time:
`delivery.max_per_recipient_per_hour` (hourly rate) and
`delivery.max_pending_per_recipient` (outstanding backlog). Messages marked
**priority** — `CRITICAL` severity or a recovery — bypass the hourly cap
entirely and are allowed up to **twice** the pending cap; if even the doubled
pending cap is full the message is refused with an explicit error rather than
silently dropped. Suppression windows block repeats of the same fingerprint,
but recoveries and severity escalations bypass suppression by design —
a `DRAIN → DOWN` escalation inside a cooldown window still reaches
operators. Feed digests and report runs share the same caps; a capped digest
is retried on the next worker pass.

## Templates tab

**Config > Notifications > Templates** previews every registered template
with the realistic synthetic payloads from `cops_notify_template_samples()`:
subject, branded HTML in a sandboxed iframe, and the plain-text body. A
desktop/mobile toggle applies 680 px or 360 px width to the preview iframe;
an HTML/plain-text toggle switches the rendered body. Every preview renders
a checks strip computed from the output — HTML size, tone-label presence,
entity-free plain text, subject length ≤ 120, and the dashboard link host —
as pass/fail pills. **Send test** (`notifications:test`) renders the sample
through `cops_notify_send_test(template = ...)` — the authorized test
recipient lock and `test_mode` are preserved, and the send is confirmed
through the standard overlay.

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
bin/cops-notify retry <message-id>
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

- `events` — normalized alert events (including LOGGED activity rows)
- `outbox` — pending/retrying/sending/sent/failed/suppressed messages,
  indexed on `created_at` (`idx_outbox_created`) for the audit view
- `delivery_attempts` — audit trail per attempt
- `notification_rules` — rule definitions and latest evaluation health
- `notification_rule_state` — persistent per-node incident state
- `notification_rule_transitions` — trigger/repeat/escalation/recovery ledger
- `notification_incidents` — durable incident identity and notification counters
- `notification_rule_events` — metric/service-rule events linked to outbox rows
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

Daily and weekly reports are scheduled by the worker in the display timezone,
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

## Email design system

COPS renders multipart/alternative email (plain text + HTML) for every
notification. All mail is described by one structured message
(`cops_email_message` in `R/notification_email.R`) and rendered by a single
design-system renderer (`cops_email_render`) into the shared branded wrapper
(`www/brand/email/cops-email-wrapper.html`). The contract:

- `kind`, `title`, `tone`, `summary` — template key, heading, tone key, and
  a one-to-two-sentence human summary.
- `eyebrow`, `meta` — small-caps context line (e.g. `SLURM · Pioneer`) and a
  key/value table (Cluster, Node, Rack, Timestamp…); empty values are dropped.
- `sections` — `cops_email_section()` blocks: paragraphs, key/value pairs,
  data tables, bullets, or monospace evidence (raw SEL, script output).
- `action`, `link`, `identifier`, `preheader`, `footnote` — recommended
  operator action, a secure (https-only) dashboard link built from
  `cops_site()$fnd`, the incident/notification id in the footer strip, the
  hidden preheader text (defaults to the summary), and an operator-internal
  note (currently used only by `test_email` for the
  "Accepted by local sendmail — not a delivery confirmation" reminder).

**Tones** (`COPS_EMAIL_TONES`) drive the banner, badge text, and subject tag
for every renderer: INFO, WARNING, HIGH, CRITICAL, RECOVERED, MAINTENANCE,
SECURITY, and DATA QUALITY. Every tone prints its label text — mail is never
color-only — and SECURITY additionally carries a double-rule border marker so
it is distinguishable without color.

**HTML** uses a table-based layout with inline critical styles, no JavaScript,
and no external fonts. Data tables cap at 40 rows per section with an
"… and N more — open COPS" note, and the renderer shrinks tables until the
message is under ~200 KB. All dynamic values are HTML-escaped.

**Plain text** is genuine text — title, tone label, summary, `Label: value`
meta, `====`-underlined section headings, aligned-column tables, the action,
the link URL on its own line, and the identifier footer — wrapped at 78
characters with no HTML entities.

**Subjects** come from `cops_email_subject()`:
`[COPS][<TONE>][<SCOPE>] <text>` plus an optional ` | <short date>`,
CR/LF-stripped and truncated to 120 characters.

### Template catalog

Each kind has a `cops_email_build_<kind>()` builder that turns event data
into the message contract; `cops_notification_render()` dispatches on the
template key and always produces both bodies.

| Template | Producer | Tone |
|---|---|---|
| `temporary_password` | `auth_email.R` — temporary credential issue (password appears only in a mono block, never in subject/preheader) | security |
| `password_changed` | `auth_email.R` | security |
| `access_approved` / `access_pending` | `auth_email.R` — access requests, CA fingerprint/expiry, install steps | security |
| `https_ca_onboarding` | `auth_email.R` — CA trust onboarding | security |
| `critical_alert` | snapshot-diff engine — generic infrastructure events | severity-driven |
| `recovery` | event lifecycle — original condition, duration, occurrences | recovered |
| `sel_alert` | Hardware alerts — SEL evidence, raw entry and explanation; retained template key for compatibility | severity-driven |
| `slurm_alert` | Slurm classifier incidents — tone from `metadata$tone` else severity; state evidence + reason meta | severity-driven |
| `maintenance_alert` | operator drain/resume actions | maintenance |
| `power_alert` | operator power actions | warning/info by result |
| `audit_alert` | `cops_audit_log()` state-changing events | security |
| `workload_policy_alert` | workload-policy findings (user/process/confidence, measured vs threshold) | severity-driven |
| `daily_digest` / `weekly_digest` | report scheduler — summary tiles + notable-events table | dominant severity |
| `rule_alert` / `rule_recovery` / `rule_batch` | metric/service rule engine — grouped and per-node paths; operator subject/body templates preserved | severity-driven / recovered |
| `custom_rule` | script-rule CSV output (mono section + node table) | info |
| `test_email` | `cops_notify_send_test()` — the only template carrying the sendmail-acceptance footnote | info |
| feed digests | `cops_email_build_digest()` for `slurm_activity`, `warning_digest`, and any interval-scheduled feed | dominant severity |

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

## Configuration compatibility & migration

The refactor adds configuration keys but requires no schema migration:

- `display_timezone` — display zone for all rendered times (validated
  against `OlsonNames()`; falls back through env/site/`America/New_York`).
- `slurm.maintenance_reason_patterns`, `slurm.planned_is_activity`,
  `slurm.reserved_is_activity`, `slurm.down_requires_reason` — the
  classification policy table above.
- `rules.slurm_activity` — the LOGGED-activity feed (default enabled,
  `repeat_hours = 2`).

Existing `repeat_days`/`repeat_hours`/`repeat_minutes` keys are unchanged —
the UI presets write the same fields. The outbox gains one index,
`idx_outbox_created ON outbox(created_at)`, created idempotently by
`CREATE INDEX IF NOT EXISTS` at initialization. Timestamps written before
this release (`%z` offset format) remain readable.

The `www/brand/email/*.html` body fragments were removed — all mail renders
through `cops_email_build_<kind>()` in `R/notification_email.R`. Custom
deployments that patched those fragments must port their changes to the
corresponding builder; the wrapper `cops-email-wrapper.html` is unchanged.

## Known limitations

- **No inbox-delivery confirmation** — `SENT`/`Accepted` means the local
  sendmail binary accepted the message; downstream relay and mailbox
  delivery are only visible in the host mail log.
- **DOWN is CRITICAL on first observation** — there is no multi-snapshot
  confirmation for Slurm down transitions; a transient flap mails once.
- **Maintenance context relies on patterns/flags** — the explicit
  `MAINTENANCE` flag, configured reason patterns, or the collector's
  `safe_for_maintenance` hint; a free-text reason outside the patterns is
  treated as an operational event.
- **LOGGED activity rows are retained indefinitely** — `slurm_activity`
  and other activity events accumulate in `events`; a prune policy is TBD.
- **Browser UI verification ran on the fixture harness**, not the live
  service — the deliveries/templates/settings drivers exercise a seeded
  temporary database and a dead API endpoint.

## Security

- No BMC, SSH, mail, or plaintext password secrets are stored in rendered email history.
- Subjects are stripped of CR/LF to prevent header injection.
- HTML bodies escape every dynamic value; plain-text bodies contain no HTML entities.
- Temporary passwords appear only inside a mono block of the mail that
  delivers them — never in the subject or preheader.
- Dashboard links are https-only and built from `cops_site()$fnd`.
- The SQLite database is created with `0600` permissions.
