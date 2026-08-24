# =============================================================================
# auth_email.R — Send COPS enrollment/reset tokens using existing mail only
# =============================================================================
#
# Never installs or configures mail. Uses discovered sendmail or blastula SMTP
# if an admin has supplied external SMTP credentials via env vars (NOT in code).

ksl_institutional_email_for <- function(username) {
  test_addr <- Sys.getenv("COPS_TEST_EMAIL", "")
  if (nzchar(test_addr)) return(test_addr)

  domain <- ksl_auth_cfg("institutional_domain") %||% "case.edu"
  u <- ksl_validate_username(username)
  if (is.null(u)) return(NULL)
  paste0(u, "@", domain)
}

#' Send an email. Returns TRUE on accepted delivery, FALSE otherwise.
ksl_send_email <- function(to, subject, body, from = NULL) {
  if (is.null(to) || !nzchar(to)) return(FALSE)
  if (!ksl_mail_available()) {
    ksl_auth_audit_log("MAIL_UNAVAILABLE", target_user = to, result = "unavailable")
    return(FALSE)
  }

  mail <- ksl_discover_mail()
  if (is.null(from) || !nzchar(from)) from <- paste0("cops@", ksl_auth_cfg("institutional_domain") %||% "case.edu")

  if (mail$transport == "local_sendmail") {
    return(ksl_send_email_sendmail(to, from, subject, body, mail$sendmail_path))
  }

  # Fall back to blastula SMTP if COPS_SMTP_HOST is configured.
  host <- Sys.getenv("COPS_SMTP_HOST", "")
  if (nzchar(host)) {
    return(ksl_send_email_smtp(to, from, subject, body))
  }

  ksl_auth_audit_log("MAIL_UNAVAILABLE", target_user = to, result = "no_transport")
  FALSE
}

#' Send via local sendmail-compatible interface using processx.
ksl_send_email_sendmail <- function(to, from, subject, body, sendmail_path) {
  if (is.null(sendmail_path) || !nzchar(sendmail_path)) sendmail_path <- "/usr/sbin/sendmail"

  # Build a properly formatted RFC5322 message.
  msg <- c(
    paste0("To: ", to),
    paste0("From: ", from),
    paste0("Subject: ", subject),
    "Content-Type: text/plain; charset=utf-8",
    "",
    body
  )

  tmp <- tempfile("cops-mail-")
  on.exit(unlink(tmp), add = TRUE)
  writeLines(msg, tmp, useBytes = TRUE)

  res <- ksl_safe_process_run(sendmail_path, c("-f", from, "-t", "-i"), stdin = paste(readLines(tmp, warn = FALSE), collapse = "\n"), timeout = 30)
  ok <- res$status == 0
  ksl_auth_audit_log(if(ok) "MAIL_TEST_SUCCESS" else "MAIL_TEST_FAILURE",
                     target_user = to, result = if(ok) "success" else res$stderr)
  ok
}

#' Send via blastula SMTP using environment-provided credentials.
ksl_send_email_smtp <- function(to, from, subject, body) {
  if (!requireNamespace("blastula", quietly = TRUE)) return(FALSE)

  host <- Sys.getenv("COPS_SMTP_HOST")
  port <- as.integer(Sys.getenv("COPS_SMTP_PORT", "587"))
  user <- Sys.getenv("COPS_SMTP_USER", "")
  pass <- Sys.getenv("COPS_SMTP_PASSWORD", "")

  email <- blastula::compose_email(
    body = blastula::md(body),
    footer = blastula::md("COPS Cluster Operations")
  )

  tryCatch({
    blastula::smtp_send(
      email = email,
      to = to,
      from = from,
      subject = subject,
      credentials = blastula::creds(
        host = host,
        port = port,
        username = user,
        password = pass,
        use_ssl = TRUE
      )
    )
    ksl_auth_audit_log("MAIL_TEST_SUCCESS", target_user = to, result = "success")
    TRUE
  }, error = function(e) {
    ksl_auth_audit_log("MAIL_TEST_FAILURE", target_user = to, result = conditionMessage(e))
    FALSE
  })
}

#' Convenience wrapper for enrollment token email.
ksl_send_enrollment_token <- function(username, token, expiry_min = 10) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  body <- paste0(
    "Your COPS access has been approved and your authenticator enrollment code is ready.\n\n",
    "Enrollment code: ", token, "\n",
    "Expires in: ", expiry_min, " minutes\n\n",
    "To set up your authenticator:\n",
    "1. Go to the COPS login page.\n",
    "2. Click \"Set up authenticator\" (or \"Request access\" if you are not yet approved).\n",
    "3. Enter your username: ", username, "\n",
    "4. Click \"Send Code\" and enter the code above when prompted.\n",
    "5. Scan the QR code with your authenticator app (Google Authenticator, Authy, etc.).\n",
    "6. Enter the 6-digit code from the app to finish enrollment.\n\n",
    "If you did not request this, contact a COPS administrator immediately.\n"
  )
  ksl_send_email(email, "COPS authenticator enrollment", body)
}

#' Convenience wrapper for TOTP reset token email.
ksl_send_reset_token <- function(username, token, expiry_min = 10) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  body <- paste0(
    "Your COPS authenticator reset code is: ", token, "\n\n",
    "This code will expire in ", expiry_min, " minutes.\n\n",
    "To set up a new authenticator:\n",
    "1. Go to the COPS login page.\n",
    "2. Click \"Reset authenticator\".\n",
    "3. Enter your username and this reset code when prompted.\n",
    "4. Scan the new QR code with your authenticator app.\n",
    "5. Enter the 6-digit code from the app to finish the reset.\n\n",
    "If you did not request this, contact a COPS administrator immediately.\n"
  )
  ksl_send_email(email, "COPS authenticator reset", body)
}

#' Send a pending-approval confirmation to a user who just requested access.
ksl_send_access_pending_email <- function(username) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  body <- paste0(
    "Hello ", username, ",\n\n",
    "Your COPS access request has been received and is pending administrator approval.\n\n",
    "You will receive another email once your request has been reviewed.\n",
    "If you were not expecting this, no action is needed.\n\n",
    "COPS Cluster Operations\n"
  )
  ksl_send_email(email, "COPS access request pending", body)
}

#' Send an access-approved notification (separate from the enrollment token email).
ksl_send_access_approved_email <- function(username) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  body <- paste0(
    "Hello ", username, ",\n\n",
    "Your COPS access request has been approved.\n\n",
    "A separate email with your one-time enrollment code and authenticator setup instructions has been sent.\n",
    "If you do not see it, check your spam folder or request a new code from the COPS login page.\n\n",
    "COPS Cluster Operations\n"
  )
  ksl_send_email(email, "COPS access request approved", body)
}
