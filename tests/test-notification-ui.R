# tests/test-notification-ui.R — lazy notification workspace checks

suppressPackageStartupMessages({
  library(shiny)
  source("R/site.R")
  source("R/utils.R")
  source("R/notification_config.R")
source("R/notification_time.R")
  source("R/ui_components.R")
  source("R/display_labels.R")
  source("R/admin_states.R")
  source("R/admin_sections.R")
  source("R/metric_registry.R")
  source("R/rule_ui.R")
  source("R/rule_custom_ui.R")
  source("R/notification_ui.R")
})

fail <- function(message) stop(message, call. = FALSE)
Sys.setenv(COPS_NOTIFY_TEST_RECIPIENT = "mxa1026@case.edu", TZ = "UTC")

# The shell is part of the general Config page. It must remain pure/static so
# opening Config never touches SQLite, probes sendmail, or scans node metrics.
cops_notify_db <- function(...) fail("notification shell touched SQLite")
cops_discover_mail <- function(...) fail("notification shell probed sendmail")
cops_notify_worker_status_read <- function(...) fail("notification shell read worker state")
started <- proc.time()[["elapsed"]]
markup <- as.character(cops_notify_config_ui())
elapsed <- proc.time()[["elapsed"]] - started

for (label in c("Overview", "Rules", "Deliveries", "Settings &amp; Routing")) {
  if (!grepl(label, markup, fixed = TRUE)) fail(paste("missing notification section:", label))
}
if (grepl("Metric Explorer", markup, fixed = TRUE) ||
    grepl("metric_explorer", markup, fixed = TRUE)) {
  fail("removed Metric Explorer remains in the notification shell")
}
if (!grepl('id="notify_section"', markup, fixed = TRUE)) fail("missing notification section state input")
if (!grepl('id="notify_overview_panel"', markup, fixed = TRUE)) fail("overview is not lazy")
if (!grepl('id="notify_settings_panel"', markup, fixed = TRUE)) fail("settings are not lazy")
if (!grepl('id="notify_deliveries_panel"', markup, fixed = TRUE)) fail("deliveries are not lazy")
if (!grepl('id="notify_deliveries_panel"', markup, fixed = TRUE)) fail("deliveries panel must stay lazy")
# Filter inputs live in the static shell so lazy re-renders never recreate a
# text field the operator is typing into.
for (needle in c('id="notify_delivery_status"', 'value="SENDING"',
                 'id="notify_delivery_search"', 'id="notify_delivery_range"',
                 'for="notify_delivery_search"')) {
  if (!grepl(needle, markup, fixed = TRUE)) {
    fail(paste("delivery filter shell missing:", needle))
  }
}
if (!grepl("cops-config-workspace", markup, fixed = TRUE)) fail("notification workspace shell missing")
if (grepl("Five-minute", markup, fixed = TRUE)) fail("notification shell still presents five-minute batching as the architecture")
if (elapsed > 0.75) fail(sprintf("static notification shell is unexpectedly slow: %.3fs", elapsed))

editor <- as.character(cops_rule_editor_modal())
for (label in c("Service Availability", "Trigger after condition remains true for",
                "Notification behavior", "Repeat while active", "Aggregation window",
                "If telemetry becomes unavailable", "Escalation")) {
  if (!grepl(label, editor, fixed = TRUE)) fail(paste("incident rule editor missing:", label))
}
cops_rule_suggested_name <- function(rule, ...) rule$name
detail_markup <- as.character(cops_rule_detail_ui(list(
  name = "slurmd.service | Cluster Pioneer | not running", enabled = 1L,
  condition_type = "service_availability", metric_count = 2L, scope_count = 2L,
  notification_mode = "repeat", batch_window_seconds = 0L, group_by = "rule",
  evaluation_status = "OK", evaluation_detail = "Observed on 2 / 2 scoped nodes",
  last_triggered = NA_character_), "Healthy", "Not Required",
  data.frame(), data.frame(), can_admin = TRUE))
if (!grepl("Evaluate Current State", editor, fixed = TRUE) ||
    !grepl("Send Synthetic Test", editor, fixed = TRUE)) {
  fail("editor test step must distinguish read-only current evaluation from synthetic delivery testing")
}
rule_server_source <- paste(readLines("R/rule_server.R", warn = FALSE), collapse = "\n")
if (!grepl("Search discovered services", rule_server_source, fixed = TRUE)) {
  fail("service rule editor is missing its searchable discovered-service selector placeholder")
}
for (needle in c("COPS_SERVICE_RULE_RECOMMENDED", "slurmd.service is pinned",
                 'searchField = c("text", "value")', "maxOptions = 5000",
                 "isolate(cops_or_dash(input$rule_service_name",
                 "rule_service_scope <- debounce(reactive({",
                 "millis = 250")) {
  if (!grepl(needle, rule_server_source, fixed = TRUE)) {
    fail(paste("service selector is missing stable searchable behavior:", needle))
  }
}
styles <- paste(readLines("www/styles.css", warn = FALSE), collapse = "\n")
if (!grepl(".selectize-dropdown.cops-rule-service-dropdown .selectize-dropdown-content", styles, fixed = TRUE) ||
    !grepl("max-height: min(48vh, 420px)", styles, fixed = TRUE)) {
  fail("service selector dropdown is missing its searchable long-catalog presentation")
}
if (!grepl("dropdownClass = \"cops-rule-service-dropdown\"", rule_server_source, fixed = TRUE)) {
  fail("service selector must carry dropdownClass for the body-parented menu")
}

# Migrated rules can legitimately contain SQL NULL/NA for policy fields that
# did not exist when they were created. Opening Edit Rule must normalize those
# values instead of leaving an orphaned modal backdrop after a Shiny error.
source("R/rule_server.R")
legacy_session <- shiny::MockShinySession$new()
legacy_rule <- list(
  rule_id = "LEGACY-EDITOR", enabled = 1L,
  condition_type = "metric_threshold", metric = "cpu_temp_max_c",
  operator = ">=", threshold = "85", threshold2 = NA_character_,
  duration = NA_integer_, batch_window_seconds = NA_integer_,
  notification_mode = "legacy_digest", scope_type = "all",
  scope_value = NA_character_, severity = "WARNING",
  recipient_group = "hardware", group_by = NA_character_,
  missing_data_policy = NA_character_, service_expected_state = NA_character_,
  service_expectation = NA_character_, subject_template = NA_character_,
  body_template = NA_character_, recovery_enabled = NA_integer_,
  recovery_operator = NA_character_, recovery_threshold = NA_character_,
  recovery_subject_template = NA_character_, recovery_body_template = NA_character_,
  recovery_duration = NA_integer_, repeat_interval = NA_integer_,
  escalation_after_seconds = NA_integer_, escalation_recipient_group = NA_character_,
  cooldown_seconds = NA_integer_)
tryCatch(update_rule_editor_inputs(legacy_session, legacy_rule),
  error = function(error) fail(paste("legacy rule editor crashed:", conditionMessage(error))))

recent <- data.frame(
  message_id = "MSG1",
  created_at = "2026-08-28T12:00:00-0400",
  recipient = "mxa1026@case.edu",
  subject = "[COPS] CPU activity — 2 triggered, 1 recovered",
  template = "rule_batch",
  status = "SENT",
  transport = "local_sendmail",
  transport_id = "sm-1",
  event_id = "EV1",
  attempt_count = 1L,
  next_attempt_at = NA_character_,
  sent_at = "2026-08-28T12:00:01-0400",
  error_summary = NA_character_,
  stringsAsFactors = FALSE
)
delivery_markup <- as.character(cops_notify_delivery_panel(recent))
if (!grepl("Delivery Audit", delivery_markup, fixed = TRUE)) fail("delivery audit heading missing")
if (!grepl("2 triggered, 1 recovered", delivery_markup, fixed = TRUE)) fail("delivery subject missing")
if (!grepl("Accepted by local sendmail", delivery_markup, fixed = TRUE) ||
    !grepl("inbox delivery", delivery_markup, fixed = TRUE)) {
  fail("delivery audit must distinguish transport acceptance from inbox delivery")
}
if (!grepl("Accepted by sendmail confirms submission", delivery_markup, fixed = TRUE) ||
    !grepl("Delivery states:", delivery_markup, fixed = TRUE)) {
  fail("delivery status vocabulary / legend missing")
}
for (needle in c('id="notify_delivery_template"',
                 'id="notify_delivery_page_size"', 'id="notify_delivery_prev"',
                 'id="notify_delivery_next"', "Showing 1–1 of 1",
                 "notify_delivery_open", "notify_event_open")) {
  if (!grepl(needle, delivery_markup, fixed = TRUE)) {
    fail(paste("deliveries panel missing:", needle))
  }
}
recent$status <- "FAILED"
recent$next_attempt_at <- "2099-01-01T12:00:00+0000"
recent$subject <- "<script>alert('subject')</script>"
failed_markup <- as.character(cops_notify_delivery_panel(recent, can_manage = TRUE))
if (grepl("2099", failed_markup, fixed = TRUE)) fail("terminal failures must not advertise a future retry")
if (grepl("<script>", failed_markup, fixed = TRUE) ||
    !grepl("&lt;script&gt;", failed_markup, fixed = TRUE)) fail("delivery subject is not HTML escaped")
if (!grepl("notify_delivery_retry", failed_markup, fixed = TRUE)) {
  fail("manage permission must expose the retry row action")
}
if (grepl("notify_delivery_retry", delivery_markup, fixed = TRUE)) {
  fail("viewers must not see the retry row action")
}

# Health cards must separate unknown storage state from zero activity, and
# viewers must never see controls for capabilities they have not been granted.
snapshot <- list(counts = cops_notify_empty_counts(), checked_at = Sys.time())
mail <- list(ready = TRUE, send_capable = TRUE, reason = "Interface available",
  sendmail_path = "/test/sendmail", postfix_active = TRUE)
worker <- list(healthy = TRUE, detail = "Recent worker run", checked_at = "2026-09-09T12:00:00+0000", rules = 2L)
viewer <- as.character(cops_notify_overview_panel(snapshot, mail, worker))
for (id in c("cfg_notify_test", "cfg_notify_process", "cfg_notify_weekly")) {
  if (grepl(paste0('id="', id, '"'), viewer, fixed = TRUE)) fail(paste("viewer sees privileged control:", id))
}
tester <- as.character(cops_notify_overview_panel(snapshot, mail, worker, can_test = TRUE))
if (!grepl('id="cfg_notify_test"', tester, fixed = TRUE) ||
    grepl('id="cfg_notify_process"', tester, fixed = TRUE)) fail("test permission exposes wrong controls")
manager <- as.character(cops_notify_overview_panel(snapshot, mail, worker, can_manage = TRUE))
if (!grepl('id="cfg_notify_process"', manager, fixed = TRUE) ||
    grepl('id="cfg_notify_test"', manager, fixed = TRUE)) fail("manage permission exposes wrong controls")
broken <- as.character(cops_notify_overview_panel(snapshot, mail, worker, db_error = "Database locked"))
if (!grepl("Database unavailable", broken, fixed = TRUE) ||
    grepl('cops-ds-kpi-value">0<', broken, fixed = TRUE)) fail("database errors are displayed as zero activity")
if (!grepl("AVAILABLE", viewer, fixed = TRUE) ||
    !grepl("Inbox delivery is not verified", viewer, fixed = TRUE)) fail("transport readiness overstates delivery")
COPS_NOTIFICATION_CONFIG_STATUS <- list(ok = FALSE, error = "Invalid route <address>")
invalid <- as.character(cops_notify_overview_panel(snapshot, mail, worker))
if (!grepl("configuration is invalid", invalid, fixed = TRUE) ||
    !grepl("Invalid route &lt;address&gt;", invalid, fixed = TRUE)) fail("invalid config status is missing or unescaped")
COPS_NOTIFICATION_CONFIG_STATUS <- list(ok = TRUE, error = "")
COPS_NOTIFICATION_CFG$delivery$retry_minutes <- c(2, 8, 20)
settings <- as.character(cops_notify_settings_panel())
if (!grepl('readonly="readonly"', settings, fixed = TRUE) ||
    !grepl('value="mxa1026@case.edu"', settings, fixed = TRUE)) fail("pinned test recipient is not read-only")
if (!grepl("Configured retry delays: 2, 8, 20 minutes.", settings, fixed = TRUE)) {
  fail("settings retry explanation does not follow configuration")
}
# Phase E: one preset select per feed (8 options) instead of raw interval
# text fields; dd/hh/mm survive only behind the Custom… conditionalPanel.
preset_id <- 'id="cfg_notify_rule_hardware_alerts_preset"'
if (!grepl(preset_id, settings, fixed = TRUE)) fail("feed preset select missing")
preset_block <- sub(".*(id=\"cfg_notify_rule_hardware_alerts_preset\".*)", "\\1",
                    settings)
if (grepl('id="cfg_notify_rule_sel_alerts', settings, fixed = TRUE) ||
    !grepl("all system event log (SEL) events", settings, fixed = TRUE)) {
  fail("SEL must share the hardware feed control and description")
}
if (!identical(cops_display_label("sel_alert"), "Hardware alert · SEL") ||
    !identical(cops_display_label("sel_alerts"), "Hardware alerts · SEL (legacy)")) {
  fail("SEL delivery history labels must identify the hardware feed")
}
for (opt in c("Immediate (0)", "Every 5 minutes", "Every 15 minutes",
              "Hourly", "Every 2 hours", "Daily", "Weekly", "Custom…")) {
  if (!grepl(opt, settings, fixed = TRUE)) fail(paste("missing interval preset:", opt))
}
if (!grepl('id="cfg_notify_display_timezone"', settings, fixed = TRUE)) {
  fail("display timezone selector missing")
}
if (grepl('textInput("cfg_notify_rule_', paste(readLines("R/notification_ui.R",
    warn = FALSE), collapse = "\n"), fixed = TRUE)) {
  fail("repeat interval must not be a raw textInput")
}
if (!grepl("Slurm activity (PLANNED/RESERVED/power transitions", settings,
           fixed = TRUE)) {
  fail("slurm_activity digest-only label missing")
}
if (!grepl('aria-live="polite"', settings, fixed = TRUE)) {
  fail("save result region must be aria-live polite")
}
# Per-group recipient validation markup: aria-describedby + inline error.
err_settings <- as.character(cops_notify_settings_panel(
  errors = list(hardware = "Invalid recipient address: bad-addr")))
if (!grepl('aria-describedby="cfg_notify_group_hardware_recipients_err"',
           err_settings, fixed = TRUE) ||
    !grepl("Invalid recipient address: bad-addr", err_settings, fixed = TRUE)) {
  fail("per-group recipient errors are not exposed inline")
}

# Read-only snapshots are exercised against real SQLite fixtures. This also
# verifies filtering, bounded result sizes, queue counts and rule health.
source("R/notification_time.R")
source("R/notification_store.R")
snapshot_db <- tempfile("cops-notification-ui-", fileext = ".sqlite")
cops_notification_db_path <- function() snapshot_db
con <- DBI::dbConnect(RSQLite::SQLite(), snapshot_db)
cops_notify_init_db(con)
fixtures <- recent[rep(1, 120), , drop = FALSE]
fixtures$message_id <- sprintf("MSG%03d", seq_len(nrow(fixtures)))
fixtures$status <- rep(c("PENDING", "RETRY", "SENDING", "FAILED", "SUPPRESSED", "SENT"), 20)
DBI::dbWriteTable(con, "outbox", fixtures, overwrite = TRUE)
DBI::dbWriteTable(con, "notification_rule_transitions", data.frame(status = c("PENDING", "PENDING", "QUEUED")), overwrite = TRUE)
DBI::dbWriteTable(con, "notification_rules", data.frame(
  enabled = c(1L, 1L, 0L, 1L), evaluation_status = c("OK", "ERROR", "INVALID", "INVALID"),
  deleted_at = c(NA_character_, NA_character_, NA_character_, "2026-09-09")), overwrite = TRUE)
DBI::dbDisconnect(con)
db_before <- unname(tools::md5sum(snapshot_db))
all_snapshot <- cops_notify_ui_snapshot(TRUE, "ALL", 10000)
if (nrow(all_snapshot$recent) != 100L || all_snapshot$counts$sending != 20L ||
    all_snapshot$counts$scope_pending != 2L || all_snapshot$counts$enabled_rules != 2L ||
    all_snapshot$counts$unhealthy_rules != 1L) fail("snapshot counts or result limit are incorrect")
in_flight <- cops_notify_ui_snapshot(TRUE, "SENDING", 10)
if (nrow(in_flight$recent) != 10L || any(in_flight$recent$status != "SENDING")) fail("delivery filter failed")
bad_filter <- tryCatch({ cops_notify_ui_snapshot(TRUE, "INVALID"); FALSE }, error = function(e) TRUE)
if (!bad_filter) fail("snapshot accepts unsupported delivery statuses")
if (!identical(db_before, unname(tools::md5sum(snapshot_db)))) fail("reading notification workspace mutated SQLite")
unlink(snapshot_db)
missing_db <- tryCatch({ cops_notify_ui_snapshot(); FALSE }, error = function(e) TRUE)
if (!missing_db || file.exists(snapshot_db)) fail("opening workspace creates a missing notification database")

# Phase 3: guided rule editor + Templates tab.
if (!grepl("Templates", markup, fixed = TRUE)) fail("Templates tab missing from notification shell")
editor_markup <- as.character(cops_rule_editor_modal())
if (!grepl('id="rule_scope_value_ui"', editor_markup, fixed = TRUE)) {
  fail("rule editor is missing the context-aware scope selector")
}
rule_ui_source <- paste(readLines("R/rule_ui.R", warn = FALSE), collapse = "\n")
if (grepl('textInput("rule_scope_value"', rule_ui_source, fixed = TRUE) ||
    grepl('id="rule_scope_value"', editor_markup, fixed = TRUE)) {
  fail("free-text scope input is still rendered by the rule editor")
}
if (!grepl('id="rule_threshold_ui"', editor_markup, fixed = TRUE)) {
  fail("typed threshold input missing")
}
for (step in paste0('data-rule-step="', 1:10, '"')) {
  if (!grepl(step, editor_markup, fixed = TRUE)) fail(paste("missing stepper section:", step))
}
# Phase E: fields are grouped into four disclosure blocks plus a flat
# preview/test/save tail; the condition gets a one-line sentence preview.
n_blocks <- length(gregexpr('class="cops-notify-routing-group cops-rule-editor-block"',
                            editor_markup, fixed = TRUE)[[1]])
if (n_blocks != 4L) fail(paste("expected 4 disclosure blocks in editor, found", n_blocks))
for (blk in c("Details &amp; trigger", "Recovery", "Notification behavior", "Recipients")) {
  if (!grepl(blk, editor_markup, fixed = TRUE)) fail(paste("missing disclosure block:", blk))
}
if (!grepl('id="rule_condition_sentence"', editor_markup, fixed = TRUE)) {
  fail("one-line condition sentence preview missing")
}
if (!grepl("<details", editor_markup, fixed = TRUE)) {
  fail("disclosure blocks must use <details>")
}
if (!grepl('id="rule_email_preview"', editor_markup, fixed = TRUE)) {
  fail("step 8 email preview missing")
}
if (!grepl('id="rule_diagnostics"', as.character(cops_rule_detail_ui(
    list(enabled = 1, name = "r", severity = "HIGH"), "OK", "OK",
    data.frame(), data.frame())), fixed = TRUE)) {
  fail("evaluation diagnostics block missing from rule detail")
}
legend_markup <- as.character(cops_notify_delivery_panel(data.frame(
  message_id = "M1", created_at = "2026-01-01", recipient = "a@b.c",
  subject = "s", status = "SENT", transport = "sendmail", attempt_count = 1L,
  next_attempt_at = "", sent_at = "2026-01-01", error_summary = "",
  stringsAsFactors = FALSE)))
if (!grepl("Accepted by sendmail", legend_markup, fixed = TRUE) ||
    !grepl("Delivery states:", legend_markup, fixed = TRUE)) {
  fail("delivery status vocabulary / legend missing")
}

cat(sprintf("notification UI tests: OK (static shell %.3fs)\n", elapsed))
