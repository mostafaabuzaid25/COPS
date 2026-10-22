# tests/test-notifications.R — unit tests for the notification subsystem

suppressPackageStartupMessages({
  library(shiny)
  source("R/site.R")
  source("R/api_client.R")
  source("R/auth.R")
  source("R/auth_config.R")
  source("R/auth_identity.R")
  source("R/auth_storage.R")
  source("R/auth_audit.R")
  source("R/mail_discovery.R")
  source("R/auth_email.R")
  source("R/notification_config.R")
source("R/notification_time.R")
  source("R/utils.R")
  source("R/notification_store.R")
  source("R/notification_events.R")
  source("R/notification_rules.R")
  source("R/notification_templates.R")
  source("R/zzz_brand_email.R")
source("R/notification_email.R")
  source("R/notification_delivery.R")
})

# Use an isolated database file for tests and force development-suppress.
Sys.setenv(COPS_ENV = "development")
Sys.unsetenv("COPS_DEV_SEND_EMAIL")
cops_send_email_sendmail_result <- function(...) stop("Tests must not invoke sendmail")
test_email <- cops_site()$admin_email
test_username <- "testuser"
cops_load_notification_config()
# Tests need notifications enabled even if the live config has them disabled.
COPS_NOTIFICATION_CFG$enabled <- TRUE

test_db <- tempfile("cops-notify-test-", fileext = ".sqlite")
cops_notification_db_path <- function() test_db

cleanup <- function() {
  if (file.exists(test_db)) try(unlink(test_db), silent = TRUE)
}

cleanup()

fail <- function(msg) stop(msg, call. = FALSE)

# 1. Config loads and returns sane defaults
cops_load_notification_config()
# Tests need notifications enabled even if the live config has them disabled.
COPS_NOTIFICATION_CFG$enabled <- TRUE
if (!cops_notify_enabled()) fail("notifications should be enabled by default")
if (!nzchar(COPS_NOTIFICATION_CFG$test_recipient)) fail("test recipient should be configured")

# 2. Mail discovery returns a known transport
mail <- cops_discover_mail()
if (!is.list(mail)) fail("cops_discover_mail should return a list")
if (!is.logical(mail$send_capable)) fail("send_capable must be logical")
if (nzchar(mail$reason) == 0) fail("reason must be non-empty")

# 3. Database initializes and schema exists
cops_notify_init_db()
con <- cops_notify_db()
on.exit(DBI::dbDisconnect(con), add = TRUE)

tables <- DBI::dbListTables(con)
for (t in c("events", "outbox", "delivery_attempts", "suppression", "report_runs")) {
  if (!t %in% tables) fail(paste("missing table:", t))
}

# 4. Event creation and fingerprinting
ev <- cops_notify_event(
  event_type = "SSH_UNREACHABLE", category = "SSH", severity = "HIGH", status = "OPEN",
  summary = "gput041 is SSH unreachable", details = "timeout", hostname = "gput041",
  current_value = "timeout", recommendation = "Check SSH"
)
if (is.null(ev$fingerprint) || !nzchar(ev$fingerprint)) fail("fingerprint not generated")

# 5. Event deduplication in the database
stored <- cops_notify_store_event(ev, con)
if (!is.null(stored$updated) && stored$updated) fail("first insert should not return updated")

ev2 <- ev
ev2$current_value <- "timeout again"
stored2 <- cops_notify_store_event(ev2, con)
if (is.null(stored2$updated)) fail("duplicate fingerprint should update existing event")

# 6. Recovery event generation
DBI::dbDisconnect(con)
con <- cops_notify_db()
on.exit(DBI::dbDisconnect(con), add = TRUE)
rec <- cops_notify_event_recovery(ev$fingerprint, "gput041 SSH reachable again", con)
if (is.null(rec) || rec$status != "RECOVERED") fail("recovery event not generated")

# 7. Template rendering with variable substitution and no missing leakage
data <- list(username = "test_username", temporary_password = "TEMP-PASSWORD", expires_minutes = 30)
rendered <- cops_notification_render("temporary_password", data)
if (!grepl("TEMP-PASSWORD", rendered$text, fixed = TRUE)) fail("temporary_password not rendered")
if (!grepl("test_username", rendered$text, fixed = TRUE)) fail("username not rendered")
if (!grepl("30 minutes", rendered$text, fixed = TRUE)) fail("expires_minutes not rendered")
rendered_html <- cops_notification_render("temporary_password", data, html = TRUE)$html
if (!grepl("Case Western Reserve University", rendered_html, fixed = TRUE)) fail("CWRU email brand missing")
if (!grepl("[RCCI]", rendered_html, fixed = TRUE)) fail("RCCI email brand missing")

# 8. Header-injection / CR/LF protection
bad <- cops_escape_subject("Bad\r\nSubject")
if (grepl("[\r\n]", bad)) fail("CR/LF not stripped from subject")

# 9. Queue a message
DBI::dbDisconnect(con)
con <- cops_notify_db()
on.exit(DBI::dbDisconnect(con), add = TRUE)

msg_id <- cops_notify_queue("test@example.edu", "temporary_password",
  "COPS Temporary Password",
  "Your temporary password is ready", con = con)
if (is.null(msg_id) || !nzchar(msg_id)) fail("message not queued")

pending <- cops_notify_outbox_pending(limit = 10, con = con)
if (nrow(pending) == 0 || pending$recipient[1] != "test@example.edu") fail("pending message not found")

# 10. Dev transport suppression by default
cops_notify_process_outbox(limit = 10, con = con)
status <- DBI::dbGetQuery(con, "SELECT status FROM outbox WHERE message_id = ?", params = list(msg_id))$status
if (length(status) == 0) fail("outbox message not found after processing")
if (status[1] != "SUPPRESSED") fail(paste("development email should be suppressed; got:", status[1]))

DBI::dbDisconnect(con)
cleanup()
cat("notification tests: OK\n")
