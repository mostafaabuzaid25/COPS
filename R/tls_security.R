# =============================================================================
# tls_security.R — HTTPS trust boundary and certificate enrollment integration
# =============================================================================

`%cops_or%` <- function(a, b) {
  if (is.null(a) || length(a) == 0L || is.na(a[1]) || !nzchar(as.character(a[1]))) b else a
}

cops_tls_expected_host <- function() {
  host <- tolower(trimws(Sys.getenv("COPS_TLS_HOSTNAME", "cops.case.edu")))
  if (!grepl("^[a-z0-9][a-z0-9.-]{0,252}[a-z0-9]$", host)) "cops.case.edu" else host
}

cops_tls_proxy_secret_file <- function() {
  Sys.getenv("COPS_BOOTSTRAP_PROXY_SECRET_FILE", "/etc/cops/bootstrap-proxy.secret")
}

cops_tls_proxy_secret <- function() {
  path <- cops_tls_proxy_secret_file()
  if (!file.exists(path)) return("")
  value <- tryCatch(trimws(readLines(path, n = 1L, warn = FALSE)), error = function(e) "")
  if (length(value) != 1L || nchar(value) < 32L) "" else value
}

cops_tls_allow_insecure_development <- function() {
  identical(tolower(Sys.getenv("COPS_ENV", "production")), "development") &&
    identical(tolower(Sys.getenv("COPS_ALLOW_INSECURE_DEV", "false")), "true")
}

cops_tls_request_value <- function(request, key, default = "") {
  value <- tryCatch(request[[key]], error = function(e) NULL)
  if (is.null(value) || length(value) == 0L || is.na(value[1])) return(default)
  as.character(value[1])
}

cops_tls_request_from_loopback <- function(request) {
  remote <- cops_tls_request_value(request, "REMOTE_ADDR")
  remote %in% c("127.0.0.1", "::1", "::ffff:127.0.0.1")
}

cops_constant_time_equal <- function(a, b) {
  if (!is.character(a) || !is.character(b) || length(a) != 1L || length(b) != 1L) return(FALSE)
  ar <- as.integer(charToRaw(enc2utf8(a)))
  br <- as.integer(charToRaw(enc2utf8(b)))
  if (length(ar) != length(br) || length(ar) == 0L) return(FALSE)
  difference <- 0L
  for (i in seq_along(ar)) difference <- bitwOr(difference, bitwXor(ar[i], br[i]))
  identical(difference, 0L)
}

cops_tls_request_proxy_authenticated <- function(request) {
  expected <- cops_tls_proxy_secret()
  supplied <- cops_tls_request_value(request, "HTTP_X_COPS_PROXY_SECRET")
  nzchar(expected) && nzchar(supplied) && cops_constant_time_equal(expected, supplied)
}

cops_request_is_secure <- function(request) {
  if (cops_tls_allow_insecure_development()) return(TRUE)
  if (!cops_tls_request_from_loopback(request)) return(FALSE)
  if (!cops_tls_request_proxy_authenticated(request)) return(FALSE)
  proto <- tolower(trimws(cops_tls_request_value(request, "HTTP_X_FORWARDED_PROTO")))
  host <- tolower(trimws(cops_tls_request_value(request, "HTTP_X_FORWARDED_HOST",
                                                cops_tls_request_value(request, "HTTP_HOST"))))
  host <- sub(":[0-9]+$", "", host)
  identical(proto, "https") && identical(host, cops_tls_expected_host())
}

cops_request_source_ip <- function(request) {
  remote <- cops_tls_request_value(request, "REMOTE_ADDR")
  if (!cops_tls_request_from_loopback(request) || !cops_tls_request_proxy_authenticated(request)) {
    return(substr(remote, 1L, 64L))
  }
  candidate <- trimws(strsplit(cops_tls_request_value(request, "HTTP_X_FORWARDED_FOR"),
                               ",", fixed = TRUE)[[1]][1])
  valid <- tryCatch({ ipaddress::ip_address(candidate); TRUE }, error = function(e) FALSE)
  if (isTRUE(valid)) candidate else substr(remote, 1L, 64L)
}

cops_secure_access_required_ui <- function() {
  host <- cops_tls_expected_host()
  div(class = "cops-login-overlay cops-secure-required",
    div(class = "cops-login-card cops-secure-required-card",
      tags$img(src = "brand/logos/svg/cops-mark-light.svg",
               class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "Secure Access Required"),
      div(class = "cops-login-sub",
          "COPS authentication is disabled because this request did not arrive through the trusted HTTPS proxy."),
      div(class = "cops-tls-warning",
          strong("Do not enter credentials or bypass a certificate warning."),
          p("First-time devices must install and verify the public COPS Root CA.")),
      tags$a(class = "btn btn-primary btn-block",
             href = paste0("https://", host, "/"), "Open Secure COPS"),
      tags$a(class = "cops-secure-setup-link",
             href = paste0("http://", host, "/setup"), "Configure secure access")
    )
  )
}

cops_enrollment_db_path <- function() {
  Sys.getenv("COPS_ENROLLMENT_DB", "/var/lib/cops-bootstrap/enrollment.sqlite")
}

cops_enrollment_token_from_search <- function(search) {
  if (is.null(search) || length(search) == 0L) return("")
  query <- sub("^\\?", "", as.character(search[1]))
  if (!nzchar(query)) return("")
  parts <- strsplit(query, "&", fixed = TRUE)[[1]]
  for (part in parts) {
    pair <- strsplit(part, "=", fixed = TRUE)[[1]]
    if (length(pair) >= 2L && identical(utils::URLdecode(pair[1]), "enrollment")) {
      token <- utils::URLdecode(paste(pair[-1], collapse = "="))
      if (grepl("^[A-Za-z0-9_-]{40,64}$", token)) return(token)
    }
  }
  ""
}

cops_enrollment_token_hash <- function(token) {
  digest::digest(token, algo = "sha256", serialize = FALSE)
}

cops_enrollment_resolve <- function(token) {
  if (!is.character(token) || length(token) != 1L ||
      !grepl("^[A-Za-z0-9_-]{40,64}$", token)) return(NULL)
  path <- cops_enrollment_db_path()
  if (!file.exists(path)) return(NULL)
  con <- tryCatch(DBI::dbConnect(RSQLite::SQLite(), path), error = function(e) NULL)
  if (is.null(con)) return(NULL)
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch({
    DBI::dbExecute(con, "PRAGMA busy_timeout=3000")
    row <- DBI::dbGetQuery(con,
      "SELECT enrollment_id, username, expires_at, status FROM enrollments WHERE token_hash = :h",
      params = list(h = cops_enrollment_token_hash(token)))
    if (nrow(row) != 1L || as.numeric(row$expires_at[1]) < as.numeric(Sys.time()) ||
        !row$status[1] %in% c("TLS_VERIFIED", "AUTH_REQUIRED")) return(NULL)
    if (identical(row$status[1], "TLS_VERIFIED")) {
      now <- as.integer(Sys.time())
      DBI::dbWithTransaction(con, {
        DBI::dbExecute(con,
          "UPDATE enrollments SET status='AUTH_REQUIRED', last_seen_at=:now " %+%
            "WHERE enrollment_id=:id AND status='TLS_VERIFIED'",
          params = list(now = now, id = row$enrollment_id[1]))
        DBI::dbExecute(con,
          "INSERT INTO enrollment_events " %+%
            "(enrollment_id, username, event_type, event_at, source_ip, detail) " %+%
            "VALUES (:id, :username, 'auth_required', :now, '127.0.0.1', '')",
          params = list(id = row$enrollment_id[1], username = row$username[1], now = now))
      })
    }
    as.character(row$username[1])
  }, error = function(e) NULL)
}

cops_enrollment_mark_authenticated <- function(token, username) {
  if (!is.character(token) || length(token) != 1L ||
      !grepl("^[A-Za-z0-9_-]{40,64}$", token)) return(FALSE)
  username <- cops_validate_username(username)
  if (is.null(username)) return(FALSE)
  path <- cops_enrollment_db_path()
  if (!file.exists(path)) return(FALSE)
  con <- tryCatch(DBI::dbConnect(RSQLite::SQLite(), path), error = function(e) NULL)
  if (is.null(con)) return(FALSE)
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch({
    now <- as.integer(Sys.time())
    changed <- DBI::dbWithTransaction(con, {
      n <- DBI::dbExecute(con,
        "UPDATE enrollments SET status='AUTHENTICATED', authenticated_at=:now, last_seen_at=:now " %+%
          "WHERE token_hash=:h AND username=:username AND expires_at>=:now " %+%
          "AND status IN ('TLS_VERIFIED','AUTH_REQUIRED')",
        params = list(now = now, h = cops_enrollment_token_hash(token), username = username))
      if (n == 1L) {
        row <- DBI::dbGetQuery(con,
          "SELECT enrollment_id FROM enrollments WHERE token_hash=:h",
          params = list(h = cops_enrollment_token_hash(token)))
        DBI::dbExecute(con,
          "INSERT INTO enrollment_events " %+%
            "(enrollment_id, username, event_type, event_at, source_ip, detail) " %+%
            "VALUES (:id, :username, 'authenticated', :now, '127.0.0.1', '')",
          params = list(id = row$enrollment_id[1], username = username, now = now))
      }
      n
    })
    identical(as.integer(changed), 1L)
  }, error = function(e) FALSE)
}

# Small string-concatenation helper used only for constant SQL fragments above.
`%+%` <- function(a, b) paste0(a, b)

cops_tls_format_fingerprint <- function(raw_hash) {
  value <- toupper(gsub("[^0-9A-Fa-f]", "", as.character(raw_hash)[1]))
  if (nchar(value) != 64L) return("Unavailable")
  paste(substring(value, seq(1L, 63L, 2L), seq(2L, 64L, 2L)), collapse = ":")
}

cops_tls_certificate_snapshot <- function() {
  host <- cops_tls_expected_host()
  result <- list(
    https = FALSE, hostname = host, issuer = "Unavailable", subject = "Unavailable",
    valid_from = NA_character_, expires = NA_character_, days_remaining = NA_integer_,
    san = character(0), chain_length = 0L, self_signed = NA, server_sha256 = "Unavailable",
    root_ca_sha256 = "Unavailable", tls12 = NA, tls13 = NA, error = ""
  )
  tryCatch({
    chain <- openssl::download_ssl_cert(host, port = 443L, ipv4_only = FALSE)
    if (length(chain) < 1L) stop("No server certificate returned")
    cert <- chain[[1]]
    info <- as.list(cert)
    result$https <- TRUE
    result$issuer <- info$issuer %cops_or% "Unavailable"
    result$subject <- info$subject %cops_or% "Unavailable"
    result$valid_from <- info$validity[1] %cops_or% NA_character_
    result$expires <- info$validity[2] %cops_or% NA_character_
    expiry <- as.POSIXct(result$expires, format = "%b %d %H:%M:%S %Y GMT", tz = "UTC")
    result$days_remaining <- if (is.na(expiry)) NA_integer_ else as.integer(floor(difftime(expiry, Sys.time(), units = "days")))
    result$san <- as.character(info$alt_names %cops_or% character(0))
    result$chain_length <- length(chain)
    result$self_signed <- isTRUE(info$self_signed)
    result$server_sha256 <- cops_tls_format_fingerprint(as.character(openssl::sha256(cert)))
  }, error = function(e) {
    result$error <<- conditionMessage(e)
  })
  ca_path <- Sys.getenv("COPS_PUBLIC_CA_CERT", "/var/lib/cops-pki/public/cops-root-ca.crt")
  if (file.exists(ca_path)) {
    result$root_ca_sha256 <- tryCatch(
      cops_tls_format_fingerprint(as.character(openssl::sha256(openssl::read_cert(ca_path)))),
      error = function(e) "Unavailable")
  }
  result
}

cops_tls_protocol_probe <- function(protocol = c("tls1_2", "tls1_3")) {
  protocol <- match.arg(protocol)
  host <- cops_tls_expected_host()
  if (!grepl("^[a-z0-9.-]+$", host)) return(FALSE)
  openssl_bin <- Sys.getenv("COPS_OPENSSL_PATH", "/usr/bin/openssl")
  if (!file.exists(openssl_bin)) return(FALSE)
  res <- cops_safe_process_run(openssl_bin,
    c("s_client", "-connect", paste0(host, ":443"), "-servername", host,
      paste0("-", protocol), "-brief"), timeout = 8, stdin = "\n")
  isTRUE(res$status == 0L) && grepl("Protocol version: TLSv1\\.[23]", paste(res$stdout, res$stderr))
}

cops_tls_enrollment_summary <- function() {
  empty <- list(total = 0L, verified = 0L, pending = 0L)
  path <- cops_enrollment_db_path()
  if (!file.exists(path)) return(empty)
  con <- tryCatch(DBI::dbConnect(RSQLite::SQLite(), path), error = function(e) NULL)
  if (is.null(con)) return(empty)
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch({
    df <- DBI::dbGetQuery(con, "SELECT status, COUNT(*) AS n FROM enrollments GROUP BY status")
    counts <- stats::setNames(as.integer(df$n), df$status)
    getn <- function(keys) sum(counts[intersect(keys, names(counts))], na.rm = TRUE)
    list(total = sum(counts, na.rm = TRUE),
         verified = getn(c("TLS_VERIFIED", "AUTH_REQUIRED", "AUTHENTICATED")),
         pending = getn(c("USER_VERIFIED", "CA_DOWNLOADED", "TLS_VERIFIED", "AUTH_REQUIRED")))
  }, error = function(e) empty)
}

cops_tls_enrollment_logs <- function(limit = 100L) {
  path <- cops_enrollment_db_path()
  if (!file.exists(path)) return(data.frame())
  con <- tryCatch(DBI::dbConnect(RSQLite::SQLite(), path), error = function(e) NULL)
  if (is.null(con)) return(data.frame())
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch(DBI::dbGetQuery(con,
    "SELECT datetime(event_at, 'unixepoch', 'localtime') AS event_time, " %+%
      "event_type, COALESCE(username, '') AS username, COALESCE(source_ip, '') AS source_ip, " %+%
      "COALESCE(detail, '') AS detail FROM enrollment_events " %+%
      "ORDER BY event_at DESC LIMIT :limit", params = list(limit = as.integer(limit))),
    error = function(e) data.frame())
}

cops_tls_security_ui <- function() {
  div(class = "cops-tls-admin",
    div(class = "cops-tls-admin-head",
      div(h3("TLS / Certificates"),
          p(class = "cops-muted", "Read-only HTTPS, certificate, and enrollment health. Private keys are never available in this interface.")),
      div(class = "cops-tls-admin-actions",
        actionButton("tls_test", "Test TLS", icon = icon("shield"), class = "btn btn-sm btn-primary"),
        tags$a(class = "btn btn-sm btn-default", href = "/ca/cops-root-ca.crt",
               download = "cops-root-ca.crt", icon("download"), " Public CA"),
        actionButton("tls_copy_fingerprint", "Copy Fingerprint", icon = icon("copy"), class = "btn btn-sm btn-default"),
        actionButton("tls_logs_refresh", "Refresh Logs", icon = icon("refresh"), class = "btn btn-sm btn-default")
      )
    ),
    uiOutput("tls_status_view"),
    uiOutput("tls_test_result"),
    h4("Recent enrollment security events"),
    DT::DTOutput("tls_enrollment_logs")
  )
}

cops_tls_status_ui <- function(snapshot, enrollments) {
  val <- function(value, fallback = "Unavailable") {
    if (is.null(value) || length(value) == 0L || is.na(value[1]) || !nzchar(as.character(value[1]))) fallback else as.character(value[1])
  }
  healthy <- isTRUE(snapshot$https) && identical(snapshot$hostname, cops_tls_expected_host()) &&
    cops_tls_expected_host() %in% snapshot$san && !isTRUE(snapshot$self_signed) &&
    !is.na(snapshot$days_remaining) && snapshot$days_remaining > 0L
  div(
    class = "cops-tls-status-grid",
    div(class = paste("cops-tls-status-card", if (healthy) "ok" else "warn"),
        span("HTTPS status"), strong(if (healthy) "Healthy" else "Attention required"),
        small(val(snapshot$error, if (snapshot$https) "TLS endpoint reachable" else "TLS endpoint unavailable"))),
    div(class = "cops-tls-status-card", span("Hostname"), strong(snapshot$hostname),
        small(paste("SAN:", if (length(snapshot$san)) paste(snapshot$san, collapse = ", ") else "missing"))),
    div(class = "cops-tls-status-card", span("Certificate expiry"), strong(val(snapshot$expires)),
        small(if (is.na(snapshot$days_remaining)) "Days remaining unavailable" else paste(snapshot$days_remaining, "days remaining"))),
    div(class = "cops-tls-status-card", span("Enrollment activity"), strong(enrollments$total),
        small(paste(enrollments$verified, "verified ·", enrollments$pending, "pending"))),
    div(class = "cops-tls-status-card wide", span("Issuer"), strong(val(snapshot$issuer)),
        small(paste("Chain length:", snapshot$chain_length))),
    div(class = "cops-tls-status-card wide", span("Root CA SHA-256"),
        code(id = "tls_root_fingerprint", snapshot$root_ca_sha256),
        small("Public fingerprint only; no private key material is exposed."))
  )
}
