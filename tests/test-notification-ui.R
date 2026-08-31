# tests/test-notification-ui.R — lazy notification workspace checks

suppressPackageStartupMessages({
  library(shiny)
  source("R/site.R")
  source("R/utils.R")
  source("R/notification_config.R")
  source("R/ui_components.R")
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
cops_metric_registry_df <- function(...) fail("notification shell scanned metrics")

started <- proc.time()[["elapsed"]]
markup <- as.character(cops_notify_config_ui())
elapsed <- proc.time()[["elapsed"]] - started

for (label in c("Overview", "Rules", "Deliveries", "Settings &amp; Routing",
                "Metric Explorer")) {
  if (!grepl(label, markup, fixed = TRUE)) fail(paste("missing notification section:", label))
}
if (!grepl('id="notify_section"', markup, fixed = TRUE)) fail("missing notification section state input")
if (!grepl('id="notify_overview_panel"', markup, fixed = TRUE)) fail("overview is not lazy")
if (!grepl('id="notify_settings_panel"', markup, fixed = TRUE)) fail("settings are not lazy")
if (!grepl('id="notify_deliveries_panel"', markup, fixed = TRUE)) fail("deliveries are not lazy")
if (!grepl("cops-config-workspace", markup, fixed = TRUE)) fail("notification workspace shell missing")
if (elapsed > 0.75) fail(sprintf("static notification shell is unexpectedly slow: %.3fs", elapsed))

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
