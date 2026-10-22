# COPS Notification & Email System — Audit (Phase A)

Date: 2026-10-21 · Branch: `Development` · Scope: every email and
notification pathway in the R/Shiny runtime.

Baseline before changes: `test-notifications`, `test-notification-engine`,
`test-notification-delivery`, `test-notification-templates`,
`test-notification-ui`, `test-rule-engine`, `test-service-rules`,
`test-custom-rules` — all OK.

## 1. Subsystem inventory

| Layer | File(s) | Role |
|---|---|---|
| Event normalization | `R/notification_events.R` | `cops_notify_event()`, `cops_notify_event_fingerprint()` (sha1 of `category::type::host::component`), `cops_notify_event_recovery()` |
| Snapshot diff (producer) | `R/notification_engine.R` | `cops_notify_process_snapshot()` → `diff_nodes` (SSH/BMC/Slurm), `diff_infra` (SNMP), `diff_collection` (stale) |
| Other producers | `R/auth.R:186`, `R/audit/audit_logger.R:89`, `R/app_server.R:5540,5868` (power/maint), `R/workload_policy.R:823-903`, `R/rule_engine.R` (metric rules), `R/rule_custom.R` (script rules), `R/incident_engine.R` (service rules) | call `cops_notify_event()+cops_notify_queue_event()` or `cops_notify_queue()` directly |
| Feed routing | `R/notification_rules.R` | `cops_notify_feed_for_event()`, `cops_notify_rule_match()`, `cops_notify_recipient_groups()` |
| Policy/config | `R/notification_config.R` | defaults, YAML load/save/validate, `cops_notify_rule_interval_s()`, `cops_notify_parse_time()` |
| Stores | `R/notification_store.R` | SQLite: `events`, `outbox`, `delivery_attempts`, `suppression`, `report_runs`, `notification_rules*`, `notification_incidents`, `custom_rules` |
| Throttle + queue | `R/notification_delivery.R` | `cops_notify_queue_event()` (cooldown window, `max_immediate`), `cops_notify_template_for()`, `cops_notify_process_outbox()` (claim → sendmail → audit) |
| Digests | `R/notification_digest.R` | daily/weekly reports, `cops_notify_feed_digest()` (interval feeds), `cops_notify_schedule_reports()` |
| Rendering | `R/notification_templates.R` (text + `{{var}}` engine), `R/zzz_brand_email.R` (loads `www/brand/email/*.html`, wraps in `cops-email-wrapper.html`) | `cops_notification_render()` |
| Parallel renderers | `R/rule_engine.R:542-664` (grouped alert/recovery — **text only**), `R/rule_engine.R:1009-1089` (batch table HTML), `R/rule_custom.R:338-490` (custom-rule HTML), `R/notification_digest.R:127-129` (text→`<pre>`-style wrapper) | hand-built HTML |
| Transport | `R/auth_email.R` (`cops_send_email`, MIME builder, `cops_send_email_sendmail_result`), `R/mail_discovery.R` | local `/usr/sbin/sendmail` only |
| UI | `R/notification_ui.R` (Overview/Rules/Deliveries/Templates/Settings), `R/rule_ui.R`, `R/rule_custom_ui.R`, `R/rule_custom_server.R` | Config → Notifications |
| Worker/CLI | `bin/cops-notify` | `status|process|evaluate|…|test|weekly-report` |

### Pipeline (as implemented today)

```
snapshot / producer
  → cops_notify_event()            normalize + fingerprint
  → cops_notify_store_event()      dedupe on (fingerprint, OPEN) — updates in place
  → cops_notify_rule_match()       feed, enabled, severity gate, suppression
  → cops_notify_queue_event()      cooldown window → render → cops_notify_queue()
  → outbox (PENDING)               per-(recipient,template) caps → SUPPRESSED
  → cops_notify_process_outbox()   claim token → sendmail → finish_attempt
  → delivery_attempts              audit (SENT = accepted by sendmail, not inbox)
scheduled: cops_notify_schedule_reports() → feed/daily/weekly digests → report_runs
```

## 2. Findings (evidence-backed)

Severity: **S1** wrong/missing notifications or data corruption · **S2** incorrect
content or policy · **S3** architecture/maintainability · **S4** UX.

### S1 — Slurm classification is wrong in several directions

`R/notification_engine.R:64-72,131`. `cops_notify_slurm_state()` does substring
matching on the raw label and `diff_nodes` maps everything not healthy to
`WARNING` (or `CRITICAL`). Reproduced:

| Raw label | Normalized | Effect today | Correct |
|---|---|---|---|
| `MIXED+PLANNED` | `planned` | WARNING incident mail per node per backfill | INFO activity, no incident |
| `MIXED-` | `planned` | WARNING | INFO activity |
| `ALLOCATED+RESERVED` | `reserved` | WARNING | INFO (unless policy) |
| `IDLE+POWERED_DOWN` | `down` (substring "DOWN") | **CRITICAL** | power-saving activity, INFO |
| `IDLE*` (not responding) | `idle` | treated as **recovery** | data-quality WARNING |
| `IDLE+NOT_RESPONDING` | `idle` | **recovery** | data-quality |
| `DRAINED+MAINTENANCE`/`$` | `drained` | WARNING | MAINTENANCE |
| `UNKNOWN`/`missing` | skipped | open incidents never recover, never re-notify | correct intent, undocumented |

Consequence observed by the operator: a digest of 8 `PLANNED` events all
labelled WARNING, plus a RECOVERED mail when each node returned to `MIXED`.
Flags are collapsed to one word; raw state is not preserved on the event.

### S1 — Escalation is silent

`R/notification_store.R:489-515`. An open `SLURM_NODE_STATE` incident that
moves DRAIN(WARNING) → DOWN(CRITICAL) hits the fingerprint dedupe path, stores
the new severity, sets `updated=TRUE`, and `cops_notify_queue_event()`
returns without mailing. Operators never see the escalation.

### S1 — Plain-text alternative and Subject are HTML-escaped

`R/notification_templates.R:319-331`. With `html=TRUE` every character
field is `cops_escape_html()`-ed **before** rendering subject and text.
Reproduced: subject `[COPS][HIGH] n1 — Fan A &amp; B &lt;failed&gt;`, text
body `Details: … &amp; …`. Every HTML email COPS sends today has a corrupted
Subject header whenever the summary contains `&`, `<`, `>` or `"`.

### S1 — Template substitution uses regex replacement

`R/notification_templates.R:302` (`gsub(..., fixed = FALSE)`) and
`R/rule_engine.R:1729-1752`. Backslashes and `\1…\9` in values are
interpreted as replacement escapes. Reproduced: `C:\\x \1 end` renders as
`C:\x  end`. Drain reasons and script output containing backslashes are
silently altered.

### S1 — Digest window SQL compares mixed-offset timestamps lexically

`R/notification_digest.R:263-269` builds `first_seen >= '<now-interval>'`
with `%z` strings. Stored stamps carry the writer's local offset
(`cops_notify_timestamp()` → `%z`), so a row written at `…T11:00:00-0400`
sorts *before* a bound `…T15:00:00+0000` although it is the same instant;
events can be dropped from a digest. The R post-filter is instant-based but
only sees the pre-filtered rows. `cops_notify_schedule_reports()` uses
`as.POSIXlt(now)` in the worker's local zone for daily/weekly due checks —
unspecified timezone semantics.

### S1 — Critical mail can be silenced by the generic per-recipient cap

`R/notification_store.R:586-607`. `max_per_recipient_per_hour` applies per
(recipient, template); a burst of `critical_alert` (shared by every
hardware/SSH/BMC/SNMP category) marks later CRITICAL messages SUPPRESSED
with no escalation path.

### S2 — Mixed time zones inside one email

Digest bodies format `%Z` in the worker zone; `cops_notify_ui_time()` uses
`Sys.timezone()`; rule batch HTML says "Times use the COPS server timezone";
`workload_policy_alert` and `critical_alert` show raw ISO `%z` stamps.
Subjects embed two full timestamps (`cops_notify_feed_digest` line 308-310).

### S2 — Digest is text lines pasted into a generic HTML shell

`cops_notify_feed_digest()` produces `- [SEV] host — summary (stamp)` lines;
`cops_notify_report_queue()` wraps them in `<div style='white-space:pre-wrap'>`.
Hostname repeats in summary and host column; no table, no grouping, no
severity counts; the 50-row cap has no dashboard link.

### S2 — Grouped rule alerts have no HTML

`R/rule_engine.R:563-664` queues `body` only (no `body_html`) — grouped
alerts/recoveries arrive unbranded while per-node alerts are branded.

### S2 — `cops_notify_event_recovery` recommendation / summary are fixed

Recovery mail always says "No action required."; recovery of a maintenance
drain and recovery of a DOWN node read identically.

### S3 — Four rendering paths

(1) `cops_notification_render` + `www/brand/email/*.html` fragments;
(2) `cops_rule_batch_table_html`; (3) `cops_custom_rule_email`;
(4) inline HTML in `cops_notify_send_test` / `cops_notify_report_queue`.
Severity colours are defined independently in (1) (`slurm-alert.html`
hard-codes purple), (2) (`severity_color` switch) and (3). Mobile CSS in the
wrapper (`.cops-table td { display:flex }`) only applies to renderer (2).

### S3 — Two `{{var}}` engines

`cops_render_template()` (dynamic keys) and `cops_rule_render_text()`
(27 hard-coded `gsub`s, `{{event_id}}` substituted with `status`).

### S3 — `cops_notify_event()` accepts only four severities

No `MAINTENANCE`/`SECURITY` tone can be expressed; producers encode it in
`category` and templates diverge.

### S3 — Legacy fallbacks

`zzz_brand_email.R:81-230` fills subjects/text for templates "when missing"
although every template is always present; `cops_rule_batch_table_html`
carries a non-wrapper fallback that cannot execute because
`cops_email_html_wrap` is always sourced first.

### S4 — UI

Deliveries: fixed `LIMIT` page, no search, no offset paging, no message
detail, no related-incident column, `transport_id` not shown. Templates: no
width/mode toggle. Settings: repeat interval entered as three selects
(dd/hh/mm) without presets. Overview re-reads config on every render
(`cops_load_notification_config()` is file-mtime cached — acceptable).

### Verified sound (keep as-is)

Outbox claim tokens + unknown-outcome handling (`cops_notify_recover_claims`),
SAVEPOINT composition, per-recipient validation, test-recipient lock, MIME
base64 line folding (RFC 5322), recipient control-char rejection, dev
environment suppression, `report_runs` once-per-period claim.

## 3. Remediation map → phases

| Phase | Work |
|---|---|
| B | `R/notification_slurm.R` parser + policy; escalation re-notify; text/subject escaping; fixed-string substitution; UTC storage + display tz; instant-safe digest window; critical cap bypass |
| C | `R/notification_email.R` design system (blocks → HTML + text from one structure); all producers through it; retire `www/brand/email/*-fragment*.html` and the three parallel renderers |
| D | Rebuild all 16 template categories + structured digest renderer |
| E | Config → Notifications UI (Overview/Rules/Deliveries/Templates/Settings) |
| F | Tests, preview renders, docs, diagram |
