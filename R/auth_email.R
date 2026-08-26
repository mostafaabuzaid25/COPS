# R/auth_email.R — Send COPS authentication/notification emails via the
# shared template and transport pipeline.

if (!exists("ksl_sanitize_recipient", mode = "function")) {
  .utils_path <- "R/utils.R"
  if (!file.exists(.utils_path)) {
    .app_dir <- Sys.getenv("COPS_APP_DIR", "/opt/ksl-hpc-ops")
    .utils_path <- file.path(.app_dir, "R", "utils.R")
  }
  source(.utils_path)
}

ksl_institutional_email_for <- function(username) {
  test_addr <- Sys.getenv("COPS_TEST_EMAIL", "")
  if (nzchar(test_addr)) return(test_addr)

  domain <- ksl_auth_cfg("institutional_domain") %||%
            if (exists("ksl_site") && !is.null(ksl_site()$institutional_domain) && nzchar(as.character(ksl_site()$institutional_domain[1]))) as.character(ksl_site()$institutional_domain[1]) else "example.edu"
  u <- ksl_validate_username(username)
  if (is.null(u)) return(NULL)
  paste0(u, "@", domain)
}

#' Send an email using the discovered transport.
#' Returns TRUE on accepted delivery, FALSE otherwise.
#' Audits using the notification delivery pipeline and does not claim
#' success before the transport accepts the message.
ksl_send_email <- function(to, subject, body, from = NULL) {
  if (is.null(to) || !nzchar(to)) {
    ksl_auth_audit_log("EMAIL_FAILED", target_user = to, result = "no_recipient")
    return(FALSE)
  }

  mail <- ksl_discover_mail()
  if (is.null(from) || !nzchar(from)) from <- ksl_notify_from()

  # If no transport is ready, record failure and stop.
  if (!isTRUE(mail$ready) || !isTRUE(mail$send_capable)) {
    ksl_auth_audit_log("EMAIL_FAILED", target_user = to, result = mail$reason %||% "unavailable")
    return(FALSE)
  }

  # Always prefer sendmail if it is available and working.  Only fall back
  # to a configured SMTP relay when no sendmail interface is present.
  ksl_auth_audit_log("EMAIL_SEND_ATTEMPT", target_user = to, result = mail$transport)

  if (!is.null(mail$sendmail_path) && nzchar(mail$sendmail_path)) {
    return(ksl_send_email_sendmail(to, from, subject, body, mail$sendmail_path))
  }

  host <- Sys.getenv("COPS_SMTP_HOST", "")
  if (nzchar(host)) {
    return(ksl_send_email_smtp(to, from, subject, body))
  }

  ksl_auth_audit_log("EMAIL_FAILED", target_user = to, result = "no_transport")
  FALSE
}

ksl_send_email_sendmail <- function(to, from, subject, body, sendmail_path) {
  if (is.null(sendmail_path) || !nzchar(sendmail_path)) sendmail_path <- "/usr/sbin/sendmail"

  # Strip CR/LF from headers to prevent email header injection.
  to <- ksl_sanitize_recipient(to)
  from <- ksl_sanitize_recipient(from)
  subject <- gsub("[\r\n]", "", as.character(subject))

  # The sendmail -f argument needs the bare envelope sender, not the
  # display name.  If from is "COPS <cops@example.edu>", extract cops@example.edu.
  from_bare <- if (grepl("<.*@.*>", from, perl = TRUE)) {
    sub("^.*<", "", sub(">.*$", "", from))
  } else {
    from
  }

  msg <- c(
    paste0("To: ", to),
    paste0("From: ", from),
    paste0("Subject: ", subject),
    "Content-Type: text/plain; charset=utf-8",
    "",
    body
  )

  res <- ksl_safe_process_run(sendmail_path, c("-f", from_bare, "-t", "-i"),
    stdin = paste(msg, collapse = "\n"), timeout = 30)
  ok <- res$status == 0
  ksl_auth_audit_log(if(ok) "EMAIL_SENT" else "EMAIL_FAILED",
                     target_user = to, result = if(ok) "success" else res$stderr)
  ok
}

ksl_send_email_mailx <- function(to, from, subject, body, mailx_path) {
  if (is.null(mailx_path) || !nzchar(mailx_path)) return(FALSE)
  tryCatch({
    res <- ksl_safe_process_run(mailx_path,
      c("-s", subject, "-r", from, "-t", to),
      timeout = 30, stdin = body)
    ok <- res$status == 0
    ksl_auth_audit_log(if(ok) "EMAIL_SENT" else "EMAIL_FAILED",
                       target_user = to, result = if(ok) "success" else res$stderr)
    ok
  }, error = function(e) {
    ksl_auth_audit_log("EMAIL_FAILED", target_user = to, result = conditionMessage(e))
    FALSE
  })
}

ksl_send_email_smtp <- function(to, from, subject, body) {
  if (!requireNamespace("blastula", quietly = TRUE)) {
    ksl_auth_audit_log("EMAIL_FAILED", target_user = to, result = "blastula_unavailable")
    return(FALSE)
  }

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
    ksl_auth_audit_log("EMAIL_SENT", target_user = to, result = "success")
    TRUE
  }, error = function(e) {
    ksl_auth_audit_log("EMAIL_FAILED", target_user = to, result = conditionMessage(e))
    FALSE
  })
}

ksl_send_enrollment_token <- function(username, token, expiry_min = 10) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- ksl_notification_render("enrollment_token", list(
    username = username,
    enrollment_code = token,
    expires_minutes = expiry_min
  ))
  ksl_send_email(email, rendered$subject, rendered$text)
}

ksl_send_reset_token <- function(username, token, expiry_min = 10) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- ksl_notification_render("reset_token", list(
    username = username,
    reset_code = token,
    expires_minutes = expiry_min
  ))
  ksl_send_email(email, rendered$subject, rendered$text)
}

ksl_send_access_pending_email <- function(username) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- ksl_notification_render("access_approved", list(username = username))
  # Pending notification is intentionally generic.
  body <- paste0("Hello ", username, ",\n\n",
    "Your COPS access request has been received and is pending administrator approval.\n\n",
    "You will receive another email once your request has been reviewed.\n",
    "If you were not expecting this, no action is needed.\n\n",
    "COPS Cluster Operations\n")
  ksl_send_email(email, "COPS access request pending", body)
}

ksl_send_access_approved_email <- function(username) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- ksl_notification_render("access_approved", list(username = username))
  ksl_send_email(email, rendered$subject, rendered$text)
}

ksl_send_enrollment_completed_email <- function(username, timestamp) {
  email <- ksl_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- ksl_notification_render("enrollment_completed", list(
    username = username,
    timestamp = timestamp
  ))
  ksl_send_email(email, rendered$subject, rendered$text)
}
