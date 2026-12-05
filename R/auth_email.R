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

cops_institutional_email_for <- function(username, override = NULL) {
  # `override` is the explicit injection point for template-review tooling
  # (tests/send-example-emails.R rebinds this resolver in its own session).
  # No environment variable may silently redirect user-facing mail.
  if (!is.null(override) && nzchar(cops_or_dash(override, ""))) {
    return(override)
  }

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
cops_send_email <- function(to, subject, body, from = NULL, body_html = NULL,
                            attachments = NULL) {
  to <- cops_sanitize_recipient(to)
  if (!nzchar(to)) {
    cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = "no_recipient")
    return(FALSE)
  }
  if (!cops_email_valid(to)) {
    cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = "invalid_recipient")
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
    return(cops_send_email_sendmail(to, from, subject, body, mail$sendmail_path,
                                    body_html = body_html, attachments = attachments))
  }

  cops_auth_audit_log("EMAIL_FAILED", target_user = to, result = "no_transport")
  FALSE
}

cops_email_ascii <- function(x) {
  tryCatch(iconv(as.character(x), to = "ASCII//TRANSLIT", sub = "?"),
           error = function(e) as.character(x))
}

# Encode MIME bodies instead of submitting arbitrarily long 8-bit lines to the
# local MTA. RFC 5322 limits a message line to 998 characters; a scope-table
# HTML document can easily exceed 20 KB on one generated line. Some relays fold
# such a line in the middle of a tag, which causes Outlook to display raw HTML.
cops_email_base64_lines <- function(x, width = 76L) {
  value <- enc2utf8(paste(as.character(x), collapse = ""))
  encoded <- as.character(openssl::base64_encode(charToRaw(value)))
  if (!nzchar(encoded)) return("")
  width <- max(4L, as.integer(width))
  starts <- seq.int(1L, nchar(encoded), by = width)
  paste(substring(encoded, starts, pmin(starts + width - 1L, nchar(encoded))),
        collapse = "\r\n")
}

#' Build a standards-compliant sendmail message. When HTML is present, retain
#' a plain-text alternative for clients and security gateways that strip HTML.
cops_email_base64_bytes <- function(raw_value, width = 76L) {
  encoded <- as.character(openssl::base64_encode(raw_value))
  if (!nzchar(encoded)) return("")
  width <- max(4L, as.integer(width))
  starts <- seq.int(1L, nchar(encoded), by = width)
  paste(substring(encoded, starts, pmin(starts + width - 1L, nchar(encoded))),
        collapse = "\r\n")
}

cops_email_attachment_part <- function(path, boundary) {
  if (!file.exists(path)) return(character())
  size <- as.integer(file.info(path)$size)
  raw <- readBin(path, "raw", n = size)
  name <- substr(gsub("[^A-Za-z0-9._-]", "_", basename(path)), 1L, 128L)
  content_type <- if (grepl("\\.(?:crt|cer|pem)$", name, ignore.case = TRUE)) {
    "application/x-x509-ca-cert"
  } else {
    "application/octet-stream"
  }
  c(paste0("--", boundary),
    paste0("Content-Type: ", content_type, "; name=\"", name, "\""),
    "Content-Transfer-Encoding: base64",
    paste0("Content-Disposition: attachment; filename=\"", name, "\""),
    "",
    cops_email_base64_bytes(raw),
    "")
}

cops_email_single_recipient_valid <- function(to) {
  is.character(to) && length(to) == 1L && !is.na(to) &&
    !grepl("[[:cntrl:]]", to) &&
    grepl("^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$", trimws(to))
}

cops_email_mime_message <- function(to, from, subject, body, body_html = NULL,
                                    attachments = NULL, boundary = NULL,
                                    message_id = NULL, cc = NULL) {
  if (!cops_email_single_recipient_valid(to)) stop("Invalid email recipient")
  cc <- unique(trimws(unlist(strsplit(as.character(unlist(cc, use.names = FALSE)),
                                      ",", fixed = TRUE))))
  cc <- cc[nzchar(cc)]
  if (length(cc) &&
      !all(vapply(cc, cops_email_single_recipient_valid, logical(1))))
    stop("Invalid email cc recipient")
  to <- trimws(as.character(to))
  from <- cops_email_ascii(cops_sanitize_recipient(from))
  subject <- cops_email_ascii(gsub("[\r\n]", "", as.character(subject)))
  body <- enc2utf8(as.character(body))
  html <- enc2utf8(cops_or_dash(body_html, ""))
  attachments <- as.character(unlist(attachments, use.names = FALSE))
  attachments <- attachments[file.exists(attachments)]
  if (is.null(message_id) || !nzchar(message_id)) {
    host <- gsub("[^A-Za-z0-9.-]", "", cops_or_dash(Sys.info()[["nodename"]], "localhost"))
    message_id <- paste0("<", format(Sys.time(), "%Y%m%d%H%M%OS3"), ".",
      paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""), "@", host, ">")
  }
  if (length(message_id) != 1L || is.na(message_id) ||
      !grepl("^<[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+>$", message_id)) stop("Invalid email Message-ID")
  if (!is.null(boundary) && (length(boundary) != 1L || is.na(boundary) ||
      !grepl("^[A-Za-z0-9._-]{1,70}$", boundary))) stop("Invalid MIME boundary")
  headers <- c(paste0("To: ", to),
               if (length(cc)) paste0("Cc: ", paste(cc, collapse = ", ")),
               paste0("From: ", from),
               paste0("Subject: ", subject),
               paste0("Date: ", format(Sys.time(), "%a, %d %b %Y %H:%M:%S %z")),
               paste0("Message-ID: ", message_id),
               "Auto-Submitted: auto-generated", "X-Auto-Response-Suppress: All",
               "MIME-Version: 1.0")

  if (length(attachments) == 0L) {
    if (!nzchar(html)) {
      return(paste(c(headers, "Content-Type: text/plain; charset=utf-8",
                     "Content-Transfer-Encoding: base64", "",
                     cops_email_base64_lines(body), ""), collapse = "\r\n"))
    }
    if (is.null(boundary) || !nzchar(boundary)) {
      boundary <- paste0("COPS_ALT_", format(Sys.time(), "%Y%m%d%H%M%OS3"), "_",
                         paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
    }
    return(paste(c(
      headers,
      paste0("Content-Type: multipart/alternative; boundary=\"", boundary, "\""),
      "",
      paste0("--", boundary),
      "Content-Type: text/plain; charset=utf-8",
      "Content-Transfer-Encoding: base64",
      "", cops_email_base64_lines(body),
      paste0("--", boundary),
      "Content-Type: text/html; charset=utf-8",
      "Content-Transfer-Encoding: base64",
      "", cops_email_base64_lines(html),
      paste0("--", boundary, "--"), ""
    ), collapse = "\r\n"))
  }

  mixed_boundary <- paste0("COPS_MIXED_", format(Sys.time(), "%Y%m%d%H%M%OS3"), "_",
                           paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
  alt_boundary <- if (is.null(boundary) || !nzchar(boundary)) {
    paste0("COPS_ALT_", format(Sys.time(), "%Y%m%d%H%M%OS3"), "_",
           paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
  } else boundary

  body_parts <- if (nzchar(html)) {
    c(paste0("--", alt_boundary),
      "Content-Type: text/plain; charset=utf-8",
      "Content-Transfer-Encoding: base64",
      "", cops_email_base64_lines(body),
      paste0("--", alt_boundary),
      "Content-Type: text/html; charset=utf-8",
      "Content-Transfer-Encoding: base64",
      "", cops_email_base64_lines(html),
      paste0("--", alt_boundary, "--"), "")
  } else {
    c("Content-Type: text/plain; charset=utf-8",
      "Content-Transfer-Encoding: base64",
      "", cops_email_base64_lines(body), "")
  }

  attachment_parts <- unlist(lapply(attachments, cops_email_attachment_part,
                                    boundary = mixed_boundary), use.names = FALSE)

  paste(c(
    headers,
    paste0("Content-Type: multipart/mixed; boundary=\"", mixed_boundary, "\""),
    "",
    paste0("--", mixed_boundary),
    if (nzchar(html)) paste0("Content-Type: multipart/alternative; boundary=\"", alt_boundary, "\"") else NULL,
    if (nzchar(html)) "" else NULL,
    body_parts,
    attachment_parts,
    paste0("--", mixed_boundary, "--"), ""
  ), collapse = "\r\n")
}

cops_send_email_sendmail_result <- function(to, from, subject, body, sendmail_path,
                                            body_html = NULL, attachments = NULL,
                                            message_id = NULL, cc = NULL) {
  if (is.null(sendmail_path) || !nzchar(sendmail_path)) sendmail_path <- "/usr/sbin/sendmail"

  # Strip CR/LF from envelope/header values and downgrade to ASCII for legacy
  # relays that do not advertise SMTPUTF8.
  if (!cops_email_single_recipient_valid(to)) stop("Invalid email recipient")
  to <- trimws(as.character(to))
  from <- cops_email_ascii(cops_sanitize_recipient(from))

  # The sendmail -f argument needs the bare envelope sender, not the
  # display name.  If from is "COPS <cops@example.edu>", extract cops@example.edu.
  from_bare <- if (grepl("<.*@.*>", from, perl = TRUE)) {
    sub("^.*<", "", sub(">.*$", "", from))
  } else {
    from
  }

  msg <- cops_email_mime_message(to, from, subject, body, body_html,
                                 attachments = attachments,
                                 message_id = message_id, cc = cc)

  res <- tryCatch(cops_safe_process_run(sendmail_path,
      c("-f", from_bare, "-t", "-oi"), stdin = msg,
      timeout = COPS_NOTIFICATION_CFG$delivery$timeout_s %||% 30),
    error = function(e) list(status = 255L, stdout = "", stderr = conditionMessage(e)))
  ok <- identical(as.integer(res$status), 0L)
  response <- trimws(paste(cops_or_dash(res$stdout, ""), cops_or_dash(res$stderr, "")))
  # Transport acceptance is authoritative even when the optional auth audit
  # store is unavailable. An audit exception must never provoke a resend.
  tryCatch(cops_auth_audit_log(if(ok) "EMAIL_SENT" else "EMAIL_FAILED",
                     target_user = to, result = if(ok) "accepted_by_sendmail" else response),
           error = function(error) invisible(NULL))
  list(ok = ok, exit_code = as.integer(res$status), response = response,
       transport = "local_sendmail", transport_id = cops_or_dash(message_id, ""))
}

cops_send_email_sendmail <- function(to, from, subject, body, sendmail_path,
                                     body_html = NULL, attachments = NULL,
                                     cc = NULL) {
  isTRUE(cops_send_email_sendmail_result(to, from, subject, body, sendmail_path,
                                         body_html = body_html,
                                         attachments = attachments, cc = cc)$ok)
}

cops_send_temporary_password <- function(username, temporary_password, expiry_min = 30,
                                         purpose = "initial") {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("temporary_password", list(
    username = username,
    temporary_password = temporary_password,
    expires_minutes = expiry_min,
    purpose = purpose
  ), html = TRUE)
  cops_send_email(email, rendered$subject, rendered$text, body_html = rendered$html)
}

cops_send_password_changed_email <- function(username, timestamp) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("password_changed", list(
    username = username,
    timestamp = timestamp
  ), html = TRUE)
  cops_send_email(email, rendered$subject, rendered$text, body_html = rendered$html)
}

cops_send_access_pending_email <- function(username) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  rendered <- cops_notification_render("access_pending", list(username = username), html = TRUE)
  cops_send_email(email, rendered$subject, rendered$text, body_html = rendered$html)
}

cops_send_access_approved_email <- function(username) {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  # SSO provider (CAS): the approval mail carries IdP login instructions
  # only — no CA certificate is attached.  Local provider: the mail
  # still walks the user through trusting the server CA, so the
  # certificate is attached and its identity fields rendered — when no
  # CA is configured it sends with an explicit "not attached" note.
  # Detection mirrors the login page exactly: cops_auth_provider() is
  # the EFFECTIVE provider (the runtime control file can override
  # configured auth.mode), so the mail never advertises a button the
  # user won't see.
  sso <- isTRUE(tryCatch(
    exists("cops_auth_provider", mode = "function") &&
      identical(cops_auth_provider(), "cas"),
    error = function(e) FALSE))
  ca <- tryCatch(cops_mgmt_ca_paths()$ca_crt, error = function(e) "")
  have_ca <- !sso && nzchar(ca) && file.exists(ca)
  next_steps <- if (sso) c(
    "Open the COPS dashboard and choose \"Sign In with CWRU CAS\" — your CWRU network ID is your COPS identity.",
    "COPS never issues a separate password.")
  else c(
    "Open the COPS dashboard and sign in with your COPS account.",
    if (have_ca)
      "The server CA certificate is attached — verify the fingerprint above before installing it."
    else
      "No CA certificate is configured on the server — contact the administrator if your browser warns about the connection.")
  data <- list(
    username = username,
    sso = sso,
    next_steps = next_steps,
    login_instructions = paste(next_steps, collapse = "\n"),
    ca_filename = if (have_ca) basename(ca) else "(no CA attached — request it from the administrator)",
    ca_fingerprint = if (have_ca) cops_cert_fingerprint(ca) else "—",
    ca_expires = if (have_ca) cops_cert_expiry(ca) else "—"
  )
  rendered <- cops_notification_render("access_approved", data, html = TRUE)
  cops_send_email(email, rendered$subject, rendered$text, body_html = rendered$html,
                  attachments = if (have_ca) ca else NULL)
}

#' Expiry date ("Oct 13 00:00:00 2030 GMT") of a PEM certificate via the
#' openssl binary — display evidence for CA-attachment mails.
cops_cert_expiry <- function(path) {
  out <- tryCatch(
    system2("openssl",
            c("x509", "-in", shQuote(path), "-noout", "-enddate"),
            stdout = TRUE, stderr = TRUE),
    error = function(e) character(0))
  sub("^notAfter=", "", trimws(paste(out, collapse = " ")))
}

#' SHA-256 fingerprint of a PEM certificate via the openssl binary.
cops_cert_fingerprint <- function(path) {
  out <- tryCatch(
    system2("openssl",
            c("x509", "-in", shQuote(path), "-noout", "-fingerprint", "-sha256"),
            stdout = TRUE, stderr = TRUE),
    error = function(e) character(0))
  sub(".*=", "", trimws(paste(out, collapse = " ")))
}

#' Re-send the COPS management CA certificate to an allowed user's
#' institutional email so their browser/agent can trust the HTTPS endpoints.
#' Attaches mgmt-ca/ca.crt when present; audits delivery either way.
cops_send_https_ca_email <- function(username, reason = "self_service",
                                     source_ip = "") {
  email <- cops_institutional_email_for(username)
  if (is.null(email)) return(FALSE)
  ca <- tryCatch(cops_mgmt_ca_paths()$ca_crt, error = function(e) "")
  attachments <- if (nzchar(ca) && file.exists(ca)) ca else character(0)
  fingerprint <- if (length(attachments)) cops_cert_fingerprint(attachments) else ""
  host <- tryCatch(as.character(cops_site()$fnd)[1L], error = function(e) "")
  if (!nzchar(host)) host <- "the COPS server"
  data <- list(
    username = username,
    ca_filename = if (length(attachments)) basename(attachments) else "(no CA attached — request it from the administrator)",
    ca_fingerprint = if (nzchar(fingerprint)) fingerprint else "—",
    ca_expires = if (length(attachments)) cops_cert_expiry(attachments) else "—"
  )
  rendered <- tryCatch(
    cops_notification_render("https_ca_onboarding", data, html = TRUE),
    error = function(e) NULL)
  subject <- cops_or_dash(if (!is.null(rendered)) rendered$subject else "",
                          "COPS Management CA Certificate")
  ca_block <- if (length(attachments)) paste0(
    "\nThe COPS management CA certificate is attached (",
    basename(attachments), ").\n",
    if (nzchar(fingerprint)) paste0("SHA-256 fingerprint: ", fingerprint, "\n") else "",
    "Import it into your browser/OS trust store to trust https://", host,
    " without warnings.\n") else
    "\nNo CA certificate is currently configured on the server; contact the administrator.\n"
  body <- if (!is.null(rendered)) rendered$text else paste0(
    "Hello ", username, ",\n\n",
    "Here is the COPS management CA certificate you requested.", ca_block,
    "\nCOPS Cluster Operations\n")
  audit <- function(result)
    tryCatch(cops_auth_audit_log("HTTPS_CA_DELIVERY", actor = username,
                                 target_user = username, result = result,
                                 reason = reason, source_ip = source_ip),
             error = function(e) NULL)
  sent <- cops_send_email(email, subject, body, body_html = rendered$html,
                          attachments = if (length(attachments)) attachments else NULL)
  audit(if (sent) "accepted_by_sendmail" else "transport_failed")
  sent
}

