# tests/test-notification-ui.R — lazy notification workspace checks

suppressPackageStartupMessages({
  library(shiny)
  source("R/site.R")
  source("R/utils.R")
  source("R/notification_config.R")
  source("R/ui_components.R")
  source("R/metric_registry.R")
  source("R/rule_ui.R")
  source("R/rule_custom_ui.R")
  source("R/notification_ui.R")
})

fail <- function(message) stop(message, call. = FALSE)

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
if (!grepl("Evaluate Current State", detail_markup, fixed = TRUE) ||
    !grepl("Send Synthetic Test", detail_markup, fixed = TRUE)) {
  fail("rule detail must distinguish read-only current evaluation from synthetic delivery testing")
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
if (!grepl(".cops-rule-service-selector .selectize-dropdown-content", styles, fixed = TRUE) ||
    !grepl("max-height: min(48vh, 420px)", styles, fixed = TRUE)) {
  fail("service selector dropdown is missing its searchable long-catalog presentation")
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
  recipient = "ops@example.edu",
  subject = "[COPS] CPU activity — 2 triggered, 1 recovered",
  status = "SENT",
  transport = "local_sendmail",
  attempt_count = 1L,
  next_attempt_at = NA_character_,
  sent_at = "2026-08-28T12:00:01-0400",
  error_summary = NA_character_,
  stringsAsFactors = FALSE
)
delivery_markup <- as.character(cops_notify_delivery_panel(recent))
if (!grepl("Delivery Audit", delivery_markup, fixed = TRUE)) fail("delivery audit heading missing")
if (!grepl("2 triggered, 1 recovered", delivery_markup, fixed = TRUE)) fail("delivery subject missing")
if (!grepl("Accepted / next retry", delivery_markup, fixed = TRUE)) fail("delivery timing column missing")

cat(sprintf("notification UI tests: OK (static shell %.3fs)\n", elapsed))
