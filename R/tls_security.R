# =============================================================================
# tls_security.R — HTTPS boundary, mTLS device registry, and security admin UI
# =============================================================================

`%cops_or%` <- function(a, b) {
  if (is.null(a) || length(a) == 0L || is.na(a[1]) || !nzchar(as.character(a[1]))) b else a
}

cops_tls_expected_host <- function() {
  site_host <- tryCatch(as.character(cops_site()$fnd)[1L], error = function(e) "cops.example.edu")
  host <- tolower(trimws(Sys.getenv("COPS_TLS_HOSTNAME", site_host)))
  if (!grepl("^[a-z0-9][a-z0-9.-]{0,252}[a-z0-9]$", host)) "cops.example.edu" else host
}

cops_tls_proxy_secret_file <- function() {
  configured <- Sys.getenv("COPS_PROXY_SECRET_FILE", "")
  if (nzchar(configured)) return(configured)
  legacy <- Sys.getenv("COPS_BOOTSTRAP_PROXY_SECRET_FILE", "")
  if (nzchar(legacy)) return(legacy)
  if (file.exists("/etc/cops/proxy.secret")) "/etc/cops/proxy.secret" else
    "/etc/cops/bootstrap-proxy.secret"
}

cops_tls_proxy_secret <- function() {
  path <- cops_tls_proxy_secret_file()
  if (!file.exists(path)) return("")
  value <- tryCatch(trimws(readLines(path, n = 1L, warn = FALSE)), error = function(e) "")
  if (length(value) != 1L || nchar(value) < 32L) "" else value
}

cops_tls_root_public_key <- function(ca_path = Sys.getenv("SERVER_CA_CERT", "/var/lib/cops-pki/public/cops-server-root-ca.crt")) {
  if (!file.exists(ca_path)) return(NULL)
  cert <- tryCatch(openssl::read_cert(ca_path), error = function(e) NULL)
  if (is.null(cert)) return(NULL)
  not_after <- cert$validity[2]
  expires <- as.integer(as.POSIXct(sub(" GMT$", "", not_after),
                                   format = "%b %d %H:%M:%S %Y", tz = "GMT"))
  if (expires < as.integer(Sys.time())) return(NULL)
  pubkey_pem <- tryCatch(system2("openssl", c("x509", "-in", ca_path, "-pubkey", "-noout"),
                                 stdout = TRUE, stderr = TRUE), error = function(e) NULL)
  if (is.null(pubkey_pem) || length(pubkey_pem) == 0L) return(NULL)
  keyhash <- tryCatch(system2("openssl", c("dgst", "-sha256"),
                              input = paste(pubkey_pem, collapse = "\n"),
                              stdout = TRUE, stderr = TRUE), error = function(e) NULL)
  if (is.null(keyhash) || length(keyhash) == 0L) return(NULL)
  toupper(trimws(gsub(".*= ", "", keyhash[1])))
}

cops_device_registry_path <- function() {
  Sys.getenv("DEVICE_REGISTRY", "/var/lib/cops-device-enrollment/devices.sqlite")
}

cops_device_db_connect <- function(path = cops_device_registry_path()) {
  con <- DBI::dbConnect(RSQLite::SQLite(), path)
  DBI::dbExecute(con, "PRAGMA journal_mode=WAL")
  DBI::dbExecute(con, "PRAGMA busy_timeout=5000")
  con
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
  cops_tls_request_value(request, "REMOTE_ADDR") %in%
    c("127.0.0.1", "::1", "::ffff:127.0.0.1")
}

cops_constant_time_equal <- function(a, b) {
  if (!is.character(a) || !is.character(b) || length(a) != 1L || length(b) != 1L) return(FALSE)
  ar <- as.integer(charToRaw(enc2utf8(a))); br <- as.integer(charToRaw(enc2utf8(b)))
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
  if (!cops_tls_request_proxy_authenticated(request)) return(FALSE)
  proto <- tolower(trimws(cops_tls_request_value(request, "HTTP_X_FORWARDED_PROTO")))
  host <- tolower(trimws(cops_tls_request_value(
    request, "HTTP_X_FORWARDED_HOST", cops_tls_request_value(request, "HTTP_HOST"))))
  host <- sub(":[0-9]+$", "", host)
  identical(proto, "https") && identical(host, cops_tls_expected_host())
}

cops_request_source_ip <- function(request) {
  remote <- cops_tls_request_value(request, "REMOTE_ADDR")
  if (!cops_tls_request_proxy_authenticated(request)) return(substr(remote, 1L, 64L))
  candidate <- trimws(strsplit(cops_tls_request_value(request, "HTTP_X_FORWARDED_FOR"),
                               ",", fixed = TRUE)[[1]][1])
  valid <- tryCatch({ ipaddress::ip_address(candidate); TRUE }, error = function(e) FALSE)
  if (isTRUE(valid)) candidate else substr(remote, 1L, 64L)
}

cops_mtls_mode <- function() {
  mode <- tolower(trimws(Sys.getenv("MTLS_MODE", "audit")))
  if (!mode %in% c("disabled", "audit", "optional", "enforced")) "audit" else mode
}

cops_mtls_normalize_serial <- function(value) {
  toupper(gsub("[^0-9A-Fa-f]", "", as.character(value %cops_or% "")))
}

cops_device_by_serial <- function(serial, mark_seen = FALSE) {
  serial <- cops_mtls_normalize_serial(serial); path <- cops_device_registry_path()
  if (!nzchar(serial) || !file.exists(path)) return(NULL)
  con <- tryCatch(cops_device_db_connect(path), error = function(e) NULL)
  if (is.null(con)) return(NULL)
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch({
    now <- as.integer(Sys.time())
    DBI::dbExecute(con,
      "UPDATE devices SET status='EXPIRED' WHERE certificate_serial=:serial AND expires_at<:now AND status='ACTIVE'",
      params = list(serial = serial, now = now))
    row <- DBI::dbGetQuery(con,
      "SELECT device_id,certificate_serial,certificate_fingerprint,associated_username,subject_dn,issued_at,expires_at,last_seen,status,revoked_at,revocation_reason,disabled_at FROM devices WHERE certificate_serial=:serial",
      params = list(serial = serial))
    if (nrow(row) != 1L) return(NULL)
    if (isTRUE(mark_seen) && identical(as.character(row$status[1]), "ACTIVE")) {
      DBI::dbExecute(con, "UPDATE devices SET last_seen=:now WHERE device_id=:id",
                     params = list(now = now, id = row$device_id[1]))
      row$last_seen[1] <- now
    }
    as.list(row[1, , drop = FALSE])
  }, error = function(e) NULL)
}

cops_mtls_context <- function(request, mark_seen = TRUE) {
  secure <- isTRUE(cops_request_is_secure(request))
  verify <- if (secure) cops_tls_request_value(request, "HTTP_X_COPS_CLIENT_VERIFY") else ""
  serial <- if (secure) cops_mtls_normalize_serial(cops_tls_request_value(
    request, "HTTP_X_COPS_CLIENT_SERIAL")) else ""
  dn <- if (secure) substr(cops_tls_request_value(request, "HTTP_X_COPS_CLIENT_DN"), 1L, 512L) else ""
  registry <- if (identical(verify, "SUCCESS") && nzchar(serial))
    cops_device_by_serial(serial, mark_seen = mark_seen) else NULL
  registry_status <- if (is.null(registry)) "UNKNOWN" else as.character(registry$status)
  valid <- secure && identical(verify, "SUCCESS") && !is.null(registry) &&
    identical(registry_status, "ACTIVE") && as.numeric(registry$expires_at) >= as.numeric(Sys.time())
  list(secure = secure, mode = cops_mtls_mode(), proxy_verify = verify,
       serial = serial, subject_dn = dn, registry = registry,
       registry_status = registry_status, valid = isTRUE(valid))
}

cops_mtls_access_allowed <- function(context) {
  if (!isTRUE(context$secure)) return(FALSE)
  if (!identical(context$mode, "enforced")) return(TRUE)
  isTRUE(context$valid)
}

cops_mtls_access_reason <- function(context) {
  if (!isTRUE(context$secure)) return("Request did not arrive through the trusted HTTPS proxy")
  if (isTRUE(context$valid)) return("Verified ACTIVE device certificate")
  if (!identical(context$proxy_verify, "SUCCESS")) return("No verified COPS device certificate was presented")
  if (!nzchar(context$serial)) return("The proxy did not provide a certificate serial number")
  if (identical(context$registry_status, "UNKNOWN")) return("The device certificate is not registered")
  paste("The device certificate is", tolower(context$registry_status))
}

cops_device_security_event <- function(event_type, context = NULL, username = "",
                                       source_ip = "", detail = "") {
  path <- cops_device_registry_path()
  if (!file.exists(path)) return(invisible(FALSE))
  con <- tryCatch(cops_device_db_connect(path), error = function(e) NULL)
  if (is.null(con)) return(invisible(FALSE))
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  registry <- if (!is.null(context)) context$registry else NULL
  tryCatch({
    DBI::dbExecute(con,
      "INSERT INTO device_security_events (event_type,event_at,device_id,username,certificate_serial,source_ip,detail) VALUES (:event,:now,:device,:username,:serial,:ip,:detail)",
      params = list(event = substr(event_type, 1L, 64L), now = as.integer(Sys.time()),
                    device = if (is.null(registry)) NA_character_ else as.character(registry$device_id),
                    username = substr(username, 1L, 64L),
                    serial = if (is.null(context)) "" else substr(context$serial, 1L, 128L),
                    ip = substr(source_ip, 1L, 64L), detail = substr(detail, 1L, 160L)))
    TRUE
  }, error = function(e) FALSE)
}

cops_device_enrollment_required_ui <- function(context = NULL) {
  host <- cops_tls_expected_host()
  reason <- if (is.null(context)) "A verified device certificate is required." else cops_mtls_access_reason(context)
  div(class = "cops-login-overlay cops-secure-required",
    div(class = "cops-login-card cops-secure-required-card",
      tags$img(src = "brand/logos/svg/cops-mark-light.svg", class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "Device Certificate Required"),
      div(class = "cops-login-sub", reason),
      div(class = "cops-tls-warning",
          strong("COPS requires HTTPS, a registered device certificate, and your TOTP login."),
          p("Enroll this browser or contact an administrator if this device was revoked or disabled.")),
      tags$a(class = "btn btn-primary btn-block", href = paste0("https://", host, "/enroll"),
             "Enroll This Device"),
      tags$p(class = "cops-muted", "Do not bypass certificate warnings or share enrollment installers.")
    )
  )
}

cops_secure_access_required_ui <- function() {
  host <- cops_tls_expected_host()
  div(class = "cops-login-overlay cops-secure-required",
    div(class = "cops-login-card cops-secure-required-card",
      tags$img(src = "brand/logos/svg/cops-mark-light.svg", class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "Secure Access Required"),
      div(class = "cops-login-sub", "Authentication is unavailable outside the trusted HTTPS endpoint."),
      div(class = "cops-tls-warning",
          strong("Do not enter credentials or bypass a certificate warning."),
          p("First-time devices must install and verify the public COPS Root CA.")),
      tags$a(class = "btn btn-primary btn-block", href = paste0("https://", host, "/setup"), "Configure Secure Access"),
      tags$a(class = "cops-secure-setup-link", href = paste0("https://", host, "/"), "Open Secure COPS")
    )
  )
}

cops_device_list <- function(limit = 1000L) {
  path <- cops_device_registry_path()
  if (!file.exists(path)) return(data.frame())
  con <- tryCatch(cops_device_db_connect(path), error = function(e) NULL)
  if (is.null(con)) return(data.frame())
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch({
    now <- as.integer(Sys.time())
    DBI::dbExecute(con, "UPDATE devices SET status='EXPIRED' WHERE expires_at<:now AND status='ACTIVE'",
                   params = list(now = now))
    DBI::dbGetQuery(con,
      paste0("SELECT device_id,associated_username AS username,certificate_serial AS serial,",
             "status,datetime(issued_at,'unixepoch','localtime') AS issued_at,",
             "datetime(expires_at,'unixepoch','localtime') AS expires_at,",
             "CAST((expires_at-:now)/86400 AS INTEGER) AS days_left,",
             "datetime(last_seen,'unixepoch','localtime') AS last_seen,",
             "COALESCE(revocation_reason,'') AS reason FROM devices ORDER BY issued_at DESC LIMIT :limit"),
      params = list(now = now, limit = as.integer(limit)))
  }, error = function(e) data.frame())
}

cops_enrollment_list <- function(limit = 1000L) {
  path <- cops_device_registry_path()
  if (!file.exists(path)) return(data.frame())
  con <- tryCatch(cops_device_db_connect(path), error = function(e) NULL)
  if (is.null(con)) return(data.frame())
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch(DBI::dbGetQuery(con,
    paste0("SELECT enrollment_id,username,status,detected_os,detected_browser,",
           "datetime(created_at,'unixepoch','localtime') AS created_at,",
           "datetime(expires_at,'unixepoch','localtime') AS expires_at,",
           "datetime(used_at,'unixepoch','localtime') AS used_at,",
           "COALESCE(failure_reason,'') AS failure_reason ",
           "FROM enrollment_authorizations ORDER BY created_at DESC LIMIT :limit"),
    params = list(limit = as.integer(limit))), error = function(e) data.frame())
}

cops_tls_enrollment_logs <- function(limit = 200L) {
  path <- cops_device_registry_path()
  if (!file.exists(path)) return(data.frame())
  con <- tryCatch(cops_device_db_connect(path), error = function(e) NULL)
  if (is.null(con)) return(data.frame())
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  tryCatch(DBI::dbGetQuery(con,
    paste0("SELECT datetime(event_at,'unixepoch','localtime') AS event_time,event_type,",
           "COALESCE(username,'') AS username,COALESCE(device_id,'') AS device_id,",
           "COALESCE(certificate_serial,'') AS serial,COALESCE(source_ip,'') AS source_ip,",
           "COALESCE(detail,'') AS detail FROM device_security_events ",
           "ORDER BY event_at DESC LIMIT :limit"), params = list(limit = as.integer(limit))),
    error = function(e) data.frame())
}

cops_tls_enrollment_summary <- function() {
  devices <- cops_device_list(100000L); enrollments <- cops_enrollment_list(100000L)
  count <- function(df, value) if (!nrow(df)) 0L else sum(as.character(df$status) == value, na.rm = TRUE)
  list(total = nrow(devices), active = count(devices, "ACTIVE"), revoked = count(devices, "REVOKED"),
       expired = count(devices, "EXPIRED"), disabled = count(devices, "DISABLED"),
       pending = count(enrollments, "AUTHORIZED"), failed = count(enrollments, "FAILED"))
}

cops_device_admin_action <- function(device_id, status, actor, reason = "") {
  status <- toupper(as.character(status)[1]); device_id <- as.character(device_id)[1]
  if (!status %in% c("ACTIVE", "DISABLED", "REVOKED") ||
      !grepl("^[0-9a-fA-F-]{36}$", device_id)) return(FALSE)
  executable <- Sys.getenv("COPS_DEVICE_ADMIN", file.path(getwd(), "bin", "cops-device-admin"))
  if (!file.exists(executable)) return(FALSE)
  result <- cops_safe_process_run(executable,
    c("status", "--device-id", device_id, "--status", status,
      "--actor", substr(actor, 1L, 64L), "--reason", substr(reason, 1L, 120L)), timeout = 15)
  isTRUE(result$status == 0L)
}

cops_tls_format_fingerprint <- function(raw_hash) {
  value <- toupper(gsub("[^0-9A-Fa-f]", "", as.character(raw_hash)[1]))
  if (nchar(value) != 64L) return("Unavailable")
  paste(substring(value, seq(1L, 63L, 2L), seq(2L, 64L, 2L)), collapse = ":")
}

cops_tls_file_fingerprint <- function(path) {
  if (!file.exists(path)) return("Unavailable")
  tryCatch(cops_tls_format_fingerprint(as.character(openssl::sha256(openssl::read_cert(path)))),
           error = function(e) "Unavailable")
}

cops_tls_certificate_snapshot <- function() {
  host <- cops_tls_expected_host()
  result <- list(https = FALSE, hostname = host, issuer = "Unavailable", subject = "Unavailable",
    valid_from = NA_character_, expires = NA_character_, days_remaining = NA_integer_, san = character(0),
    chain_length = 0L, self_signed = NA, server_sha256 = "Unavailable", error = "")
  tryCatch({
    chain <- openssl::download_ssl_cert(host, port = 443L, ipv4_only = FALSE)
    if (length(chain) < 1L) stop("No server certificate returned")
    cert <- chain[[1]]; info <- as.list(cert)
    result$https <- TRUE; result$issuer <- info$issuer %cops_or% "Unavailable"
    result$subject <- info$subject %cops_or% "Unavailable"; result$valid_from <- info$validity[1] %cops_or% NA_character_
    result$expires <- info$validity[2] %cops_or% NA_character_
    expiry <- as.POSIXct(result$expires, format = "%b %d %H:%M:%S %Y GMT", tz = "UTC")
    result$days_remaining <- if (is.na(expiry)) NA_integer_ else as.integer(floor(difftime(expiry, Sys.time(), units = "days")))
    result$san <- as.character(info$alt_names %cops_or% character(0)); result$chain_length <- length(chain)
    result$self_signed <- isTRUE(info$self_signed)
    result$server_sha256 <- cops_tls_format_fingerprint(as.character(openssl::sha256(cert)))
  }, error = function(e) result$error <<- conditionMessage(e))
  result$server_ca_sha256 <- cops_tls_file_fingerprint(Sys.getenv("SERVER_CA_CERT", "/var/lib/cops-pki/public/cops-server-root-ca.crt"))
  result$device_ca_sha256 <- cops_tls_file_fingerprint(Sys.getenv("DEVICE_CA_CERT", "/var/lib/cops-pki/public/cops-device-ca.crt"))
  result
}

cops_tls_protocol_probe <- function(protocol = c("tls1_2", "tls1_3")) {
  protocol <- match.arg(protocol); host <- cops_tls_expected_host()
  openssl_bin <- Sys.getenv("COPS_OPENSSL_PATH", "/usr/bin/openssl")
  if (!file.exists(openssl_bin) || !grepl("^[a-z0-9.-]+$", host)) return(FALSE)
  res <- cops_safe_process_run(openssl_bin,
    c("s_client", "-connect", paste0(host, ":443"), "-servername", host,
      paste0("-", protocol), "-brief"), timeout = 8, stdin = "\n")
  isTRUE(res$status == 0L) && grepl("Protocol version: TLSv1\\.[23]", paste(res$stdout, res$stderr))
}

cops_cert_gate_issue <- function(username) {
  u <- tryCatch(cops_validate_username(username), error = function(e) NULL)
  if (is.null(u) || isTRUE(!cops_server_user_exists(u))) {
    return(list(error = "Enter a valid Linux username."))
  }

  server_ca <- Sys.getenv("SERVER_CA_CERT", "/var/lib/cops-pki/public/cops-server-root-ca.crt")
  if (!file.exists(server_ca)) {
    return(list(error = "COPS root certificate is not available."))
  }

  cert <- tryCatch(openssl::read_cert(server_ca), error = function(e) NULL)
  if (is.null(cert)) return(list(error = "Cannot read the COPS root certificate."))
  not_after <- cert$validity[2]
  expires <- as.integer(as.POSIXct(sub(" GMT$", "", not_after),
                                   format = "%b %d %H:%M:%S %Y", tz = "GMT"))
  if (expires < as.integer(Sys.time())) {
    return(list(error = "COPS root certificate has expired. Contact an administrator to renew it."))
  }
  public_key <- cops_tls_root_public_key(server_ca)
  if (is.null(public_key) || !nzchar(public_key)) {
    return(list(error = "Cannot compute the public key from the COPS root certificate."))
  }
  app_dir <- Sys.getenv("COPS_APP_DIR", getwd())
  token_dir <- file.path(app_dir, "www", "cert-tokens")
  if (!dir.exists(token_dir)) dir.create(token_dir, recursive = TRUE, showWarnings = FALSE)
  crt_name <- paste0("cops-root-", u, "-ca.crt")
  crt_path <- file.path(token_dir, crt_name)
  if (!file.copy(server_ca, crt_path, overwrite = TRUE)) {
    return(list(error = "Cannot stage the COPS root certificate for email."))
  }

  reg_path <- cops_device_registry_path()
  if (file.exists(reg_path)) {
    con <- tryCatch(cops_device_db_connect(reg_path), error = function(e) NULL)
    if (!is.null(con)) {
      on.exit(DBI::dbDisconnect(con), add = TRUE)
      now <- as.integer(Sys.time())
      device_id <- if (requireNamespace("sodium", quietly = TRUE)) {
        sodium::bin2hex(sodium::random(16))
      } else {
        paste0(sprintf("%02X", sample(0:255, 16, replace = TRUE)), collapse = "")
      }
      serial <- paste0(public_key, "-", u)
      DBI::dbExecute(con,
        "INSERT OR REPLACE INTO devices (device_id, certificate_serial, certificate_fingerprint, associated_username, subject_dn, issued_at, expires_at, status) VALUES (:device_id, :serial, :fp, :username, :subject, :now, :expires, 'PENDING')",
        params = list(device_id = device_id, serial = serial, fp = serial,
                      username = u, subject = public_key, now = now, expires = expires))
    }
  }

  email <- cops_institutional_email_for(u)
  if (is.null(email) || !nzchar(as.character(email))) {
    return(list(error = "Cannot determine your institutional email address.",
                public_key = public_key, crt_path = crt_path, email_failed = TRUE))
  }

  download_url <- paste0("https://", cops_tls_expected_host(), "/cert-tokens/", crt_name)

  rendered <- cops_notification_render("cert_access", list(
    username = u,
    crt_name = crt_name,
    public_key = public_key
  ), html = TRUE)

  sent <- tryCatch(cops_send_email(email, rendered$subject, rendered$text,
                                   body_html = rendered$html,
                                   attachments = crt_path),
                   error = function(e) FALSE)
  if (!isTRUE(sent)) {
    return(list(error = "Could not send the certificate by email.",
                public_key = public_key, download_url = download_url, crt_path = crt_path,
                email_failed = TRUE))
  }
  list(sent = TRUE, username = u, public_key = public_key, download_url = download_url,
       crt_path = crt_path, error = NULL)
}

cops_cert_gate_validate <- function(username, install_code) {
  u <- tryCatch(cops_validate_username(username), error = function(e) NULL)
  install_code <- toupper(trimws(gsub("[^0-9A-Fa-f]", "", as.character(install_code))))
  if (is.null(u) || !nzchar(install_code)) return(list(valid = FALSE, error = "Invalid username or install code."))
  path <- cops_device_registry_path()
  if (!file.exists(path)) return(list(valid = FALSE, error = "Device registry is not available."))
  con <- tryCatch(cops_device_db_connect(path), error = function(e) NULL)
  if (is.null(con)) return(list(valid = FALSE, error = "Cannot open device registry."))
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  now <- as.integer(Sys.time())
  row <- DBI::dbGetQuery(con,
    "SELECT device_id, certificate_serial, associated_username, expires_at, status FROM devices WHERE LOWER(subject_dn)=LOWER(:code) AND LOWER(associated_username)=LOWER(:username) AND status='PENDING' AND expires_at>:now",
    params = list(code = install_code, username = u, now = now))
  if (nrow(row) != 1L) return(list(valid = FALSE, error = "Install code is unknown, expired, or already used."))
  DBI::dbExecute(con,
    "UPDATE devices SET status='ACTIVE', last_seen=:now WHERE device_id=:id",
    params = list(now = now, id = as.character(row$device_id[1])))
  list(valid = TRUE, error = NULL, device_id = as.character(row$device_id[1]), install_code = install_code)
}

cops_cert_gate_ui <- function(error = NULL, prefill = "") {
  u <- cops_validate_username(prefill)
  is_prefilled <- !is.null(u) && nzchar(u)
  div(class = "cops-login-overlay cops-secure-required",
    div(class = "cops-login-card cops-secure-required-card",
      tags$img(src = "brand/logos/svg/cops-mark-light.svg", class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "COPS HTTPS Access Required"),
      div(class = "cops-login-sub",
        if (is_prefilled) {
          paste0("Hi ", u, ". Install the COPS HTTPS root CA and enter its Public key to continue.")
        } else {
          "Enter your Linux username. The COPS HTTPS root CA will be emailed to you."
        }),
      if (!is.null(error)) div(class = "cops-login-error", error),
      div(class = "cops-login-form",
        if (!is_prefilled) textInput("cops_cert_username", "Linux username"),
        if (is_prefilled) div(style = "display:none;", textInput("cops_cert_username", "Linux username", value = u)),
        actionButton("cops_cert_issue", "send root certificate", class = "btn btn-primary btn-block"),
        uiOutput("cops_cert_message"),
        textInput("cops_cert_install_code", "Certificate public key", placeholder = "64-hex public key from the certificate details"),
        actionButton("cops_cert_open", "Continue", class = "btn btn-primary btn-block"),
        uiOutput("cops_cert_status")
      )
    )
  )
}

cops_tls_security_ui <- function() {
  div(class = "cops-tls-admin",
    div(class = "cops-tls-admin-head",
      div(h3("HTTPS & Device Certificates"),
          p(class = "cops-muted", "Trusted HTTPS, per-device mTLS certificates, TOTP user identity, and authorization remain separate controls.")),
      div(class = "cops-tls-admin-actions",
        actionButton("tls_test", "Test TLS", icon = icon("shield"), class = "btn btn-sm btn-primary"),
        tags$a(class = "btn btn-sm btn-default", href = "/enroll", target = "_blank", icon("plus"), " Enroll Device"),
        tags$a(class = "btn btn-sm btn-default", href = "/ca/server-root-ca.crt", download = "cops-server-root-ca.crt", icon("download"), " Server CA"),
        tags$a(class = "btn btn-sm btn-default", href = "/ca/device-ca.crt", download = "cops-device-ca.crt", icon("download"), " Device CA"),
        actionButton("tls_copy_fingerprint", "Copy Device CA Fingerprint", icon = icon("copy"), class = "btn btn-sm btn-default"),
        actionButton("tls_refresh", "Refresh", icon = icon("refresh"), class = "btn btn-sm btn-default")
      )),
    uiOutput("tls_status_view"), uiOutput("tls_test_result"), hr(),
    div(class = "cops-tls-admin-head", div(h4("Registered devices"),
      p(class = "cops-muted", "Revocation is permanent, updates the registry immediately, and publishes a new CRL. Disabled certificates can be re-enabled before expiry.")),
      div(class = "cops-tls-admin-actions",
        actionButton("tls_device_enable", "Enable", class = "btn btn-sm btn-success"),
        actionButton("tls_device_disable", "Disable", class = "btn btn-sm btn-warning"),
        actionButton("tls_device_revoke", "Revoke", icon = icon("ban"), class = "btn btn-sm btn-danger"))),
    DT::DTOutput("tls_device_table"), hr(), h4("Enrollment authorizations"),
    DT::DTOutput("tls_enrollment_table"), hr(), h4("Device security events"),
    DT::DTOutput("tls_enrollment_logs")
  )
}

cops_tls_status_ui <- function(snapshot, summary) {
  val <- function(value, fallback = "Unavailable") {
    if (is.null(value) || !length(value) || is.na(value[1]) || !nzchar(as.character(value[1]))) fallback else as.character(value[1])
  }
  healthy <- isTRUE(snapshot$https) && cops_tls_expected_host() %in% snapshot$san &&
    !isTRUE(snapshot$self_signed) && !is.na(snapshot$days_remaining) && snapshot$days_remaining > 0L
  div(class = "cops-tls-status-grid",
    div(class = paste("cops-tls-status-card", if (healthy) "ok" else "warn"), span("HTTPS"),
        strong(if (healthy) "Healthy" else "Attention required"), tags$small(val(snapshot$error, "Endpoint reachable"))),
    div(class = "cops-tls-status-card", span("mTLS rollout mode"), strong(toupper(cops_mtls_mode())),
        tags$small(if (identical(cops_mtls_mode(), "enforced")) "Only ACTIVE registered devices can sign in" else "Existing users remain available during staged rollout")),
    div(class = "cops-tls-status-card", span("Active devices"), strong(summary$active),
        tags$small(paste(summary$total, "total ·", summary$disabled, "disabled ·", summary$revoked, "revoked"))),
    div(class = "cops-tls-status-card", span("Certificate expiry"), strong(val(snapshot$expires)),
        tags$small(if (is.na(snapshot$days_remaining)) "Unavailable" else paste(snapshot$days_remaining, "days remaining"))),
    div(class = "cops-tls-status-card wide", span("Server CA SHA-256"), code(snapshot$server_ca_sha256)),
    div(class = "cops-tls-status-card wide", span("Device CA SHA-256"),
        code(id = "tls_root_fingerprint", snapshot$device_ca_sha256),
        tags$small("Public fingerprints only; CA private keys and device private keys are never exposed."))
  )
}
