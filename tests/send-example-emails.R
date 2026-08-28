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
Sys.setenv(COPS_TEST_EMAIL = test_email)
test_username <- Sys.getenv("COPS_TEST_USERNAME", "testuser")

source(file.path(r_dir, "auth.R"))
source(file.path(r_dir, "auth_storage.R"))
source(file.path(r_dir, "auth_identity.R"))
source(file.path(r_dir, "auth_config.R"))
source(file.path(r_dir, "auth_master_key.R"))
source(file.path(r_dir, "auth_totp.R"))
source(file.path(r_dir, "auth_totp_db.R"))
source(file.path(r_dir, "auth_sessions.R"))
source(file.path(r_dir, "auth_audit.R"))
source(file.path(r_dir, "auth_access.R"))
source(file.path(r_dir, "auth_permissions.R"))
source(file.path(r_dir, "auth_rate_limit.R"))
source(file.path(r_dir, "auth_mode.R"))
source(file.path(r_dir, "auth_enrollment.R"))
source(file.path(r_dir, "mail_discovery.R"))
source(file.path(r_dir, "notification_config.R"))
source(file.path(r_dir, "notification_templates.R"))
source(file.path(r_dir, "zzz_brand_email.R"))
source(file.path(r_dir, "auth_email.R"))
source(file.path(r_dir, "auth_core.R"))

cops_load_notification_config()

if (!cops_mail_available()) {
  cat("ERROR: COPS mail transport is not available.\n")
  quit(status = 1)
}

results <- list(
  pending   = cops_send_access_pending_email("test_username"),
  approved  = cops_send_access_approved_email("test_username"),
  enrollment = cops_send_enrollment_token("test_username", "ABCD-EFGH-IJKL-MNOP", 10),
  reset     = cops_send_reset_token("test_username", "1234-5678-9012-3456", 10)
)

cat("\nResults:\n")
for (nm in names(results)) {
  cat(sprintf("  %-12s: %s\n", nm, if (isTRUE(results[[nm]])) "SENT" else "FAILED"))
}

if (!all(vapply(results, isTRUE, logical(1)))) {
  quit(status = 1)
}
