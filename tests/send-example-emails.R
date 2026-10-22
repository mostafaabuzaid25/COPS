#!/usr/bin/env Rscript --vanilla
# tests/send-example-emails.R — Send example COPS user-facing emails for review.
#
# Usage: COPS_TEST_EMAIL=admin@example.edu COPS_TEST_USERNAME=testuser Rscript tests/send-example-emails.R
#
# This script sends one example of each COPS user-facing email template to the
# address in COPS_TEST_EMAIL so an admin can review the wording before release.

cat("Test email recipient:", Sys.getenv("COPS_TEST_EMAIL"), "\n")

r_dir <- if (file.exists(file.path("R", "auth.R"))) "R" else if (file.exists(file.path("..", "R", "auth.R"))) file.path("..", "R") else "R"

source(file.path(r_dir, "site.R"))
test_email <- Sys.getenv("COPS_TEST_EMAIL", cops_site()$admin_email)
test_username <- Sys.getenv("COPS_TEST_USERNAME", "testuser")

source(file.path(r_dir, "auth.R"))
source(file.path(r_dir, "auth_storage.R"))
source(file.path(r_dir, "auth_identity.R"))
source(file.path(r_dir, "auth_config.R"))
source(file.path(r_dir, "auth_sessions.R"))
source(file.path(r_dir, "auth_audit.R"))
source(file.path(r_dir, "auth_access.R"))
source(file.path(r_dir, "auth_password.R"))
source(file.path(r_dir, "auth_permissions.R"))
source(file.path(r_dir, "auth_rate_limit.R"))
source(file.path(r_dir, "auth_mode.R"))
source(file.path(r_dir, "auth_enrollment.R"))
source(file.path(r_dir, "mail_discovery.R"))
source(file.path(r_dir, "notification_config.R"))
source(file.path(r_dir, "notification_time.R"))
source(file.path(r_dir, "notification_templates.R"))
source(file.path(r_dir, "zzz_brand_email.R"))
source(file.path(r_dir, "notification_email.R"))
source(file.path(r_dir, "auth_email.R"))
source(file.path(r_dir, "auth_core.R"))

# Redirect every user-facing template to the review address — explicit
# session-local injection (production has no env-var recipient override).
.institutional_resolver <- cops_institutional_email_for
cops_institutional_email_for <- function(username, override = NULL) {
  test_email
}

cops_load_notification_config()
authorized <- cops_notify_test_recipient()
if (!cops_email_valid(test_email) || !identical(tolower(test_email), tolower(authorized))) {
  stop("Template review email may only be sent to ", authorized)
}

if (!cops_mail_available()) {
  cat("ERROR: COPS mail transport is not available.\n")
  quit(status = 1)
}

results <- list(
  pending   = cops_send_access_pending_email("test_username"),
  approved  = cops_send_access_approved_email("test_username"),
  temporary = cops_send_temporary_password(
    "test_username", "01234567-89ABCDEF-01234567-89ABCDEF", 30, "initial"),
  changed   = cops_send_password_changed_email("test_username", cops_ts())
)

cat("\nResults:\n")
for (nm in names(results)) {
  cat(sprintf("  %-12s: %s\n", nm, if (isTRUE(results[[nm]])) "SENT" else "FAILED"))
}

if (!all(vapply(results, isTRUE, logical(1)))) {
  quit(status = 1)
}
