#!/usr/bin/env Rscript --vanilla
# tests/send-example-emails.R — Send example COPS user-facing emails for review.
#
# Usage: COPS_TEST_EMAIL=mxa1026@case.edu Rscript tests/send-example-emails.R
#
# This script sends one example of each COPS user-facing email template to the
# address in COPS_TEST_EMAIL so an admin can review the wording before release.

Sys.setenv(COPS_TEST_EMAIL = Sys.getenv("COPS_TEST_EMAIL", "mxa1026@case.edu"))

cat("Test email recipient:", Sys.getenv("COPS_TEST_EMAIL"), "\n")

r_dir <- if (file.exists(file.path("R", "auth.R"))) "R" else if (file.exists(file.path("..", "R", "auth.R"))) file.path("..", "R") else "R"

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
source(file.path(r_dir, "auth_email.R"))
source(file.path(r_dir, "auth_core.R"))

if (!ksl_mail_available()) {
  cat("ERROR: COPS mail transport is not available.\n")
  quit(status = 1)
}

results <- list(
  pending   = ksl_send_access_pending_email("mxa1026"),
  approved  = ksl_send_access_approved_email("mxa1026"),
  enrollment = ksl_send_enrollment_token("mxa1026", "ABCD-EFGH-IJKL-MNOP", 10),
  reset     = ksl_send_reset_token("mxa1026", "1234-5678-9012-3456", 10)
)

cat("\nResults:\n")
for (nm in names(results)) {
  cat(sprintf("  %-12s: %s\n", nm, if (isTRUE(results[[nm]])) "SENT" else "FAILED"))
}

if (!all(vapply(results, isTRUE, logical(1)))) {
  quit(status = 1)
}
