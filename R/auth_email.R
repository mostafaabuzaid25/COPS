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

#' Resolve and validate the public root CA used by the HTTPS server.
#'
#' The root certificate is public material. Its private key is never read by
#' COPS and is never attached to mail. Only a self-signed certificate is
#' accepted here so a leaf/server certificate cannot be distributed by
#' mistake.
cops_https_root_ca_info <- function() {
  configured <- trimws(Sys.getenv("SERVER_CA_CERT", ""))
  candidates <- unique(c(
    configured,
    "/var/lib/cops-pki/public/cops-root-ca.crt",
    "/var/lib/cops-pki/public/cops-server-root-ca.crt"
  ))
  candidates <- candidates[nzchar(candidates)]
  unavailable <- list(
    available = FALSE, path = "", filename = "cops-root-ca.crt",
    fingerprint = "Unavailable", subject = "Unavailable",
    expires = "Unavailable", error = "HTTPS root CA is unavailable"
  )

  for (path in candidates) {
    if (!file.exists(path) || isTRUE(file.info(path)$isdir) ||
        is.na(file.info(path)$size) || file.info(path)$size < 1L ||
        file.info(path)$size > 1024L * 1024L) next
    result <- tryCatch({
      path <- normalizePath(path, mustWork = TRUE)
      cert <- openssl::read_cert(path)
      info <- as.list(cert)
      if (!isTRUE(info$self_signed)) stop("configured certificate is not a root CA")

      openssl_bin <- Sys.which("openssl")
      if (!nzchar(openssl_bin)) stop("OpenSSL certificate validator is unavailable")
      cert_text <- system2(openssl_bin,
        c("x509", "-in", shQuote(path), "-noout", "-text"),
        stdout = TRUE, stderr = TRUE)
      cert_status <- attr(cert_text, "status") %||% 0L
      cert_text <- paste(cert_text, collapse = "\n")
      if (!identical(as.integer(cert_status), 0L) ||
          !grepl("Basic Constraints[^\n]*\n[^\n]*CA:TRUE", cert_text,
                 ignore.case = TRUE, perl = TRUE) ||
          !grepl("Key Usage[^\n]*\n[^\n]*(Certificate Sign|Cert Sign)", cert_text,
                 ignore.case = TRUE, perl = TRUE)) {
        stop("configured certificate is not a certificate-signing CA")
      }
      validity <- suppressWarnings(system2(openssl_bin,
        c("x509", "-in", shQuote(path), "-noout", "-checkend", "0"),
        stdout = FALSE, stderr = FALSE))
      if (!identical(as.integer(validity), 0L)) stop("configured root CA is expired or not yet valid")
      valid_from <- as.POSIXct(info$validity[1L],
                               format = "%b %d %H:%M:%S %Y GMT", tz = "UTC")
      if (is.na(valid_from) || Sys.time() < valid_from) {
        stop("configured root CA is not yet valid")
      }

      leaf_path <- trimws(Sys.getenv("SERVER_CERT", ""))
      if (!nzchar(leaf_path) || !file.exists(leaf_path) ||
          isTRUE(file.info(leaf_path)$isdir)) {
        stop("SERVER_CERT is unavailable for root relationship validation")
      }
      leaf_path <- normalizePath(leaf_path, mustWork = TRUE)
      leaf <- openssl::read_cert(leaf_path)
      if (identical(as.character(openssl::sha256(leaf)),
                    as.character(openssl::sha256(cert)))) {
        stop("SERVER_CERT must be a distinct leaf certificate")
      }
      roots <- openssl::read_cert_bundle(path)
      if (!isTRUE(openssl::cert_verify(leaf, roots))) {
        stop("configured root CA does not verify SERVER_CERT")
      }
      digest <- toupper(as.character(openssl::sha256(cert)))
      if (!grepl("^[0-9A-F]{64}$", digest)) stop("root CA fingerprint is invalid")
      fingerprint <- paste(
        substring(digest, seq(1L, 63L, 2L), seq(2L, 64L, 2L)),
        collapse = ":"
      )
      expiry <- as.POSIXct(info$validity[2L],
                           format = "%b %d %H:%M:%S %Y GMT", tz = "UTC")
      list(
        available = TRUE,
        path = path,
        filename = substr(gsub("[^A-Za-z0-9._-]", "_", basename(path)), 1L, 128L),
        fingerprint = fingerprint,
        subject = as.character(info$subject[1L]),
        expires = if (is.na(expiry)) as.character(info$validity[2L]) else
          format(expiry, "%B %d, %Y", tz = "UTC"),
        error = ""
      )
    }, error = function(e) NULL)
    if (!is.null(result)) return(result)
  }
  unavailable
}

cops_https_public_url <- function() {
  host <- tryCatch(as.character(cops_site()$fnd)[1L], error = function(e) "")
  host <- trimws(Sys.getenv("COPS_TLS_HOSTNAME", host))
  if (!grepl("^[A-Za-z0-9][A-Za-z0-9.-]{0,252}[A-Za-z0-9]$", host)) {
    host <- "cops.example.edu"
  }
  paste0("https://", tolower(host))
}

cops_https_ca_template_data <- function(username, info = cops_https_root_ca_info()) {
  list(
    username = username,
    cops_url = cops_https_public_url(),
    ca_filename = info$filename,
    ca_fingerprint = info$fingerprint,
    ca_expires = info$expires
  )
}

cops_https_ca_audit <- function(event, username, result, reason = "", source_ip = "") {
  if (!exists("cops_auth_audit_log", mode = "function")) return(invisible(FALSE))
  cops_auth_audit_log(event, actor = username, target_user = username,
                      result = result, reason = reason, source_ip = source_ip)
  invisible(TRUE)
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

# The MIME builder is also used standalone by HTTPS onboarding, before the
# notification configuration module is sourced.
cops_email_single_recipient_valid <- function(to) {
  is.character(to) && length(to) == 1L && !is.na(to) &&
    !grepl("[[:cntrl:]]", to) &&
    grepl("^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$", trimws(to))
}

cops_email_mime_message <- function(to, from, subject, body, body_html = NULL,
                                    attachments = NULL, boundary = NULL,
                                    message_id = NULL) {
  if (!cops_email_single_recipient_valid(to)) stop("Invalid email recipient")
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
  headers <- c(paste0("To: ", to), paste0("From: ", from),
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
                                            message_id = NULL) {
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
                                 message_id = message_id)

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
                                     body_html = NULL, attachments = NULL) {
  isTRUE(cops_send_email_sendmail_result(to, from, subject, body, sendmail_path,
                                         body_html = body_html,
                                         attachments = attachments)$ok)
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
  ca <- cops_https_root_ca_info()
  if (!isTRUE(ca$available)) {
    cops_https_ca_audit("HTTPS_CA_DELIVERY_FAILED", username, "ca_unavailable",
                        reason = ca$error)
    return(FALSE)
  }
  rendered <- cops_notification_render(
    "access_approved", cops_https_ca_template_data(username, ca), html = TRUE)
  sent <- cops_send_email(email, rendered$subject, rendered$text,
                          body_html = rendered$html, attachments = ca$path)
  cops_https_ca_audit(
    if (sent) "HTTPS_CA_DELIVERY_SENT" else "HTTPS_CA_DELIVERY_FAILED",
    username, if (sent) "accepted_by_sendmail" else "transport_failed",
    reason = "access_approved"
  )
  sent
}

#' Re-send the public HTTPS root CA to an allowed user's institutional email.
cops_send_https_ca_email <- function(username, reason = "self_service", source_ip = "") {
  u <- cops_validate_username(username)
  if (is.null(u) || !cops_server_user_exists(u) ||
      !identical(cops_user_access_state(u, ensure = FALSE), "ALLOWED")) {
    cops_https_ca_audit("HTTPS_CA_DELIVERY_DENIED", cops_or_dash(u, "unknown"),
                        "not_allowed", reason = reason, source_ip = source_ip)
    return(FALSE)
  }
  email <- cops_institutional_email_for(u)
  ca <- cops_https_root_ca_info()
  if (is.null(email) || !isTRUE(ca$available)) {
    cops_https_ca_audit("HTTPS_CA_DELIVERY_FAILED", u, "ca_unavailable",
                        reason = reason, source_ip = source_ip)
    return(FALSE)
  }
  rendered <- cops_notification_render(
    "https_ca_onboarding", cops_https_ca_template_data(u, ca), html = TRUE)
  sent <- cops_send_email(email, rendered$subject, rendered$text,
                          body_html = rendered$html, attachments = ca$path)
  cops_https_ca_audit(
    if (sent) "HTTPS_CA_DELIVERY_SENT" else "HTTPS_CA_DELIVERY_FAILED",
    u, if (sent) "accepted_by_sendmail" else "transport_failed",
    reason = reason, source_ip = source_ip
  )
  sent
}
