# R/auth_email.R — Send COPS authentication/notification emails via the
# shared template and transport pipeline.

if (!exists("cops_sanitize_recipient", mode = "function")) {
  .utils_path <- "R/utils.R"
  if (!file.exists(.utils_path)) {
    .app_dir <- Sys.getenv("COPS_APP_DIR", "/opt/COPS")
    .utils_path <- file.path(.app_dir, "R", "utils.R")
  }
  source(.utils_path)
}

cops_institutional_email_for <- function(username) {
  test_addr <- Sys.getenv("COPS_TEST_EMAIL", "")
  if (nzchar(test_addr)) return(test_addr)

  domain <- cops_auth_cfg("institutional_domain") %||%
            if (exists("cops_site") && !is.null(cops_site()$institutional_domain) && nzchar(as.character(cops_site()$institutional_domain[1]))) as.character(cops_site()$institutional_domain[1]) else "example.edu"
  u <- cops_validate_username(username)
  if (is.null(u)) return(NULL)
  paste0(u, "@", domain)
}

#' Send an email using the discovered transport.
#' Returns TRUE on accepted delivery, FALSE otherwise.
#' Audits using the notification delivery pipeline and does not claim
#' success before the transport accepts the message.
cops_send_email <- function(to, subject, body, from = NULL) {
  if (is.null(to) || !nzchar(to)) {
    cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = "no_recipient")
    return(FALSE)
  }

  mail <- cops_discover_mail()
  if (is.null(from) || !nzchar(from)) from <- cops_notify_from()

  # If no transport is ready, record failure and stop.
  if (!isTRUE(mail$ready) || !isTRUE(mail$send_capable)) {
    cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = mail$reason %||% "unavailable")
    return(FALSE)
  }

  # COPS uses the server's local sendmail interface exclusively.
  cops_auth_audit_log("EMAIL_SEND_ATTEMPT", target_user = to, result = mail$transport)

  if (!is.null(mail$sendmail_path) && nzchar(mail$sendmail_path)) {
    return(cops_send_email_sendmail(to, from, subject, body, mail$sendmail_path))
  }

  cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = "no_transport")
  FALSE
}

cops_email_ascii <- function(x) {
  tryCatch(iconv(as.character(x), to = "ASCII//TRANSLIT", sub = "?"),
           error = function(e) as.character(x))
}

#' Build a standards-compliant sendmail message. When HTML is present, retain
#' a plain-text alternative for clients and security gateways that strip HTML.
cops_email_mime_message <- function(to, from, subject, body, body_html = NULL,
                                    boundary = NULL, message_id = NULL) {
  to <- cops_email_ascii(cops_sanitize_recipient(to))
  from <- cops_email_ascii(cops_sanitize_recipient(from))
  subject <- cops_email_ascii(gsub("[\r\n]", "", as.character(subject)))
  body <- cops_email_ascii(body)
  html <- cops_email_ascii(cops_or_dash(body_html, ""))
  if (is.null(message_id) || !nzchar(message_id)) {
    host <- gsub("[^A-Za-z0-9.-]", "", cops_or_dash(Sys.info()[["nodename"]], "localhost"))
    message_id <- paste0("<", format(Sys.time(), "%Y%m%d%H%M%OS3"), ".",
      paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""), "@", host, ">")
  }
  headers <- c(paste0("To: ", to), paste0("From: ", from),
               paste0("Subject: ", subject),
               paste0("Date: ", format(Sys.time(), "%a, %d %b %Y %H:%M:%S %z")),
               paste0("Message-ID: ", message_id),
               "Auto-Submitted: auto-generated", "X-Auto-Response-Suppress: All",
               "MIME-Version: 1.0")
  if (!nzchar(html)) {
    return(paste(c(headers, "Content-Type: text/plain; charset=utf-8",
                   "Content-Transfer-Encoding: 8bit", "", body), collapse = "\n"))
  }
  if (is.null(boundary) || !nzchar(boundary)) {
    boundary <- paste0("COPS_ALT_", format(Sys.time(), "%Y%m%d%H%M%OS3"), "_",
                       paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
  }
  paste(c(
    headers,
    paste0("Content-Type: multipart/alternative; boundary=\"", boundary, "\""),
    "",
    paste0("--", boundary),
    "Content-Type: text/plain; charset=utf-8",
    "Content-Transfer-Encoding: 8bit",
    "", body,
    paste0("--", boundary),
    "Content-Type: text/html; charset=utf-8",
    "Content-Transfer-Encoding: 8bit",
    "", html,
    paste0("--", boundary, "--"), ""
  ), collapse = "\n")
}

cops_send_email_sendmail_result <- function(to, from, subject, body, sendmail_path,
                                            body_html = NULL, message_id = NULL) {
  if (is.null(sendmail_path) || !nzchar(sendmail_path)) sendmail_path <- "/usr/sbin/sendmail"

  # Strip CR/LF from envelope/header values and downgrade to ASCII for legacy
  # relays that do not advertise SMTPUTF8.
  to <- cops_email_ascii(cops_sanitize_recipient(to))
  from <- cops_email_ascii(cops_sanitize_recipient(from))

  # The sendmail -f argument needs the bare envelope sender, not the
  # display name.  If from is "COPS <cops@example.edu>", extract cops@example.edu.
  from_bare <- if (grepl("<.*@.*>", from, perl = TRUE)) {
    sub("^.*<", "", sub(">.*$", "", from))
  } else {
    from
  }

  msg <- cops_email_mime_message(to, from, subject, body, body_html,
                                 message_id = message_id)

  res <- tryCatch(cops_safe_process_run(sendmail_path,
      c("-f", from_bare, "-t", "-oi"), stdin = msg,
      timeout = COPS_NOTIFICATION_CFG$delivery$timeout_s %||% 30),
    error = function(e) list(status = 255L, stdout = "", stderr = conditionMessage(e)))
  ok <- identical(as.integer(res$status), 0L)
  response <- trimws(paste(cops_or_dash(res$stdout, ""), cops_or_dash(res$stderr, "")))
  cops_auth_audit_log(if(ok) "EMAIL_SENT" else "EMAIL_FAILED",
                     target_user = to, result = if(ok) "accepted_by_sendmail" else response)
  list(ok = ok, exit_code = as.integer(res$status), response = response,
       transport = "local_sendmail", transport_id = cops_or_dash(message_id, ""))
}

cops_send_email_sendmail <- function(to, from, subject, body, sendmail_path,
                                     body_html = NULL) {
  isTRUE(cops_send_email_sendmail_result(to, from, subject, body, sendmail_path,
                                         body_html = body_html)$ok)
}

cops_send_email_mailx <- function(to, from, subject, body, mailx_path) {
  if (is.null(mailx_path) || !nzchar(mailx_path)) return(FALSE)
  tryCatch({
    res <- cops_safe_process_run(mailx_path,
      c("-s", subject, "-r", from, "-t", to),
      timeout = 30, stdin = body)
    ok <- res$status == 0
    cops_auth_audit_log(if(ok) "EMAIL_SENT" else "EMAIL_FAILED",
                       target_user = to, result = if(ok) "success" else res$stderr)
    ok
  }, error = function(e) {
    cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = conditionMessage(e))
    FALSE
  })
}

cops_send_email_smtp <- function(to, from, subject, body, body_html = NULL) {
  if (!requireNamespace("blastula", quietly = TRUE)) {
    cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = "blastula_unavailable")
    return(FALSE)
  }

  host <- Sys.getenv("COPS_SMTP_HOST")
  port <- as.integer(Sys.getenv("COPS_SMTP_PORT", "587"))
  user <- Sys.getenv("COPS_SMTP_USER", "")
  pass <- Sys.getenv("COPS_SMTP_PASSWORD", "")

  email <- blastula::compose_email(
    body = if (nzchar(cops_or_dash(body_html, ""))) body_html else blastula::md(body),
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
    cops_auth_audit_log("EMAIL_SENT", target_user = to, result = "success")
    TRUE
  }, error = function(e) {
    cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = conditionMessage(e))
    FALSE
  })
}

cops_send_enrollment_token <- function(username, token, expiry_min = 10) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("enrollment_token", list(
    username = username,
    enrollment_code = token,
    expires_minutes = expiry_min
  ))
  cops_send_email(email, rendered$subject, rendered$text)
}

cops_send_reset_token <- function(username, token, expiry_min = 10) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("reset_token", list(
    username = username,
    reset_code = token,
    expires_minutes = expiry_min
  ))
  cops_send_email(email, rendered$subject, rendered$text)
}

cops_send_access_pending_email <- function(username) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("access_approved", list(username = username))
  # Pending notification is intentionally generic.
  body <- paste0("Hello ", username, ",\n\n",
    "Your COPS access request has been received and is pending administrator approval.\n\n",
    "You will receive another email once your request has been reviewed.\n",
    "If you were not expecting this, no action is needed.\n\n",
    "COPS Cluster Operations\n")
  cops_send_email(email, "COPS access request pending", body)
}

cops_send_access_approved_email <- function(username) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("access_approved", list(username = username))
  cops_send_email(email, rendered$subject, rendered$text)
}

cops_send_enrollment_completed_email <- function(username, timestamp) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("enrollment_completed", list(
    username = username,
    timestamp = timestamp
  ))
  cops_send_email(email, rendered$subject, rendered$text)
}
