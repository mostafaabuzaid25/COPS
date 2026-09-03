# R/https_security.R — server-side HTTPS boundary and status UI
#
# COPS uses ordinary server-authenticated HTTPS at the browser boundary.
# Users authenticate with their Linux identity, COPS password, access state, and
# capabilities. This module never places another browser gate in that path.

`%cops_or%` <- function(a, b) {
  if (is.null(a) || length(a) == 0L || is.na(a[1]) || !nzchar(as.character(a[1]))) b else a
}

cops_https_expected_host <- function() {
  site_host <- tryCatch(as.character(cops_site()$fnd)[1L], error = function(e) "cops.example.edu")
  host <- tolower(trimws(Sys.getenv("COPS_TLS_HOSTNAME", site_host)))
  if (!grepl("^[a-z0-9][a-z0-9.-]{0,252}[a-z0-9]$", host)) "cops.example.edu" else host
}

cops_proxy_secret_file <- function() {
  Sys.getenv("COPS_PROXY_SECRET_FILE", "/etc/cops/proxy.secret")
}

cops_proxy_secret <- function() {
  path <- cops_proxy_secret_file()
  if (!file.exists(path)) return("")
  value <- tryCatch(trimws(readLines(path, n = 1L, warn = FALSE)), error = function(e) "")
  if (length(value) != 1L || nchar(value) < 32L) "" else value
}

cops_https_allow_insecure_development <- function() {
  identical(tolower(Sys.getenv("COPS_ENV", "production")), "development") &&
    identical(tolower(Sys.getenv("COPS_ALLOW_INSECURE_DEV", "false")), "true")
}

cops_request_value <- function(request, key, default = "") {
  value <- tryCatch(request[[key]], error = function(e) NULL)
  if (is.null(value) || length(value) == 0L || is.na(value[1])) return(default)
  as.character(value[1])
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

cops_request_proxy_authenticated <- function(request) {
  expected <- cops_proxy_secret()
  supplied <- cops_request_value(request, "HTTP_X_COPS_PROXY_SECRET")
  nzchar(expected) && nzchar(supplied) && cops_constant_time_equal(expected, supplied)
}

cops_request_is_secure <- function(request) {
  if (cops_https_allow_insecure_development()) return(TRUE)
  if (!cops_request_proxy_authenticated(request)) return(FALSE)
  proto <- tolower(trimws(cops_request_value(request, "HTTP_X_FORWARDED_PROTO")))
  host <- tolower(trimws(cops_request_value(
    request, "HTTP_X_FORWARDED_HOST", cops_request_value(request, "HTTP_HOST"))))
  host <- sub(":[0-9]+$", "", host)
  identical(proto, "https") && identical(host, cops_https_expected_host())
}

cops_request_source_ip <- function(request) {
  remote <- cops_request_value(request, "REMOTE_ADDR")
  if (!cops_request_proxy_authenticated(request)) return(substr(remote, 1L, 64L))
  forwarded <- cops_request_value(request, "HTTP_X_FORWARDED_FOR")
  candidate <- trimws(strsplit(forwarded, ",", fixed = TRUE)[[1L]][1L])
  valid <- nzchar(candidate) && tryCatch({
    ipaddress::ip_address(candidate)
    TRUE
  }, error = function(e) FALSE)
  if (isTRUE(valid)) candidate else substr(remote, 1L, 64L)
}

cops_https_format_fingerprint <- function(raw_hash) {
  value <- toupper(gsub("[^0-9A-Fa-f]", "", as.character(raw_hash)[1L]))
  if (nchar(value) != 64L) return("Unavailable")
  paste(substring(value, seq(1L, 63L, 2L), seq(2L, 64L, 2L)), collapse = ":")
}

cops_https_file_fingerprint <- function(path) {
  if (!file.exists(path)) return("Unavailable")
  tryCatch(
    cops_https_format_fingerprint(as.character(openssl::sha256(openssl::read_cert(path)))),
    error = function(e) "Unavailable"
  )
}

cops_https_certificate_snapshot <- function() {
  host <- cops_https_expected_host()
  result <- list(
    https = FALSE, hostname = host, issuer = "Unavailable", subject = "Unavailable",
    valid_from = NA_character_, expires = NA_character_, days_remaining = NA_integer_,
    san = character(0), chain_length = 0L, self_signed = NA,
    server_sha256 = "Unavailable", server_ca_sha256 = "Unavailable", error = ""
  )
  tryCatch({
    chain <- openssl::download_ssl_cert(host, port = 443L, ipv4_only = FALSE)
    if (length(chain) < 1L) stop("No server certificate returned")
    cert <- chain[[1L]]
    info <- as.list(cert)
    result$https <- TRUE
    result$issuer <- info$issuer %cops_or% "Unavailable"
    result$subject <- info$subject %cops_or% "Unavailable"
    result$valid_from <- info$validity[1L] %cops_or% NA_character_
    result$expires <- info$validity[2L] %cops_or% NA_character_
    expiry <- as.POSIXct(result$expires, format = "%b %d %H:%M:%S %Y GMT", tz = "UTC")
    result$days_remaining <- if (is.na(expiry)) NA_integer_ else
      as.integer(floor(difftime(expiry, Sys.time(), units = "days")))
    result$san <- as.character(info$alt_names %cops_or% character(0))
    result$chain_length <- length(chain)
    result$self_signed <- isTRUE(info$self_signed)
    result$server_sha256 <- cops_https_format_fingerprint(as.character(openssl::sha256(cert)))
  }, error = function(e) result$error <<- conditionMessage(e))
  result$server_ca_sha256 <- cops_https_file_fingerprint(Sys.getenv(
    "SERVER_CA_CERT", "/var/lib/cops-pki/public/cops-server-root-ca.crt"))
  result
}

cops_https_protocol_probe <- function(protocol = c("tls1_2", "tls1_3")) {
  protocol <- match.arg(protocol)
  host <- cops_https_expected_host()
  openssl_bin <- Sys.getenv("COPS_OPENSSL_PATH", "/usr/bin/openssl")
  if (!file.exists(openssl_bin) || !grepl("^[a-z0-9.-]+$", host)) return(FALSE)
  res <- cops_safe_process_run(
    openssl_bin,
    c("s_client", "-connect", paste0(host, ":443"), "-servername", host,
      paste0("-", protocol), "-brief"),
    timeout = 8, stdin = "\n"
  )
  isTRUE(res$status == 0L) && grepl("Protocol version: TLSv1\\.[23]", paste(res$stdout, res$stderr))
}

cops_https_security_ui <- function() {
  cops_config_workspace(
    "HTTPS Security",
    "Validate the server certificate, hostname, trust chain, and supported TLS protocols at the public COPS endpoint.",
    icon_name = "shield-alt",
    eyebrow = "Transport security posture",
    badges = tagList(
      cops_config_badge("Server-authenticated HTTPS", "lock", "good"),
      cops_config_badge("Server trust boundary", "user-shield", "neutral")
    ),
    actions = tagList(
        actionButton("https_test", "Test HTTPS", icon = icon("shield"),
                     class = "btn btn-sm btn-primary"),
        actionButton("https_refresh", "Refresh", icon = icon("refresh"),
                     class = "btn btn-sm btn-default")
    ),
    class = "cops-config-security",
    cops_config_panel(
      "Certificate and endpoint evidence",
      subtitle = "Live read-only checks against the configured HTTPS hostname.",
      icon_name = "certificate",
      uiOutput("https_status_view"),
      uiOutput("https_test_result")
    ),
    cops_security_config_ui()
  )
}

cops_https_status_ui <- function(snapshot) {
  val <- function(value, fallback = "Unavailable") {
    if (is.null(value) || !length(value) || is.na(value[1L]) || !nzchar(as.character(value[1L]))) {
      fallback
    } else {
      as.character(value[1L])
    }
  }
  healthy <- isTRUE(snapshot$https) && cops_https_expected_host() %in% snapshot$san &&
    !isTRUE(snapshot$self_signed) && !is.na(snapshot$days_remaining) && snapshot$days_remaining > 0L
  div(class = "cops-tls-status-grid",
    div(class = paste("cops-tls-status-card", if (healthy) "ok" else "warn"),
        span("HTTPS"), strong(if (healthy) "Healthy" else "Attention required"),
        tags$small(val(snapshot$error, "Endpoint reachable"))),
    div(class = "cops-tls-status-card", span("Hostname"), strong(snapshot$hostname),
        tags$small(if (snapshot$hostname %in% snapshot$san) "Certificate name matches" else "Certificate name mismatch")),
    div(class = "cops-tls-status-card", span("Certificate expiry"), strong(val(snapshot$expires)),
        tags$small(if (is.na(snapshot$days_remaining)) "Unavailable" else paste(snapshot$days_remaining, "days remaining"))),
    div(class = "cops-tls-status-card", span("Certificate chain"), strong(snapshot$chain_length),
        tags$small(val(snapshot$issuer))),
    div(class = "cops-tls-status-card wide", span("Server certificate SHA-256"),
        code(snapshot$server_sha256)),
    div(class = "cops-tls-status-card wide", span("Server CA SHA-256"),
        code(snapshot$server_ca_sha256))
  )
}
