# =============================================================================
# auth_cas.R — CWRU CAS 3.0 authentication provider
# =============================================================================
#
# Flow: browser -> CAS /login?service=<app url> -> CAS redirects back with
# ?ticket=ST-... -> server-side /p3/serviceValidate -> local COPS session
# (auth_method = "cas"). University passwords never touch this process; CAS
# service tickets are never logged or stored (only their SHA-256 hash lands
# in the short-lived replay cache).
#
# Security invariants:
#   * Validation always uses HTTPS and the exact service URL sent to /login.
#   * The XML parser rejects every `<!...` construct before extraction —
#     no DOCTYPE, ENTITY or CDATA processing is possible (no XXE).
#   * Validated tickets are single-use locally as well as at the IdP.
#   * CAS success only proves identity — COPS access state and capabilities
#     are still mandatory (authorization is provider-independent).

library(DBI)

# --- Configuration ---------------------------------------------------------

cops_cas_cfg <- function() {
  cops_auth_cfg("cas") %||% list()
}

cops_cas_enabled <- function() {
  cfg <- cops_cas_cfg()
  isTRUE(cfg$enabled) && identical(cops_auth_provider(), "cas")
}

#' Service URL used in both /login and /serviceValidate — must be identical.
#' An explicit auth.cas.service_url is the canonical registered service and
#' always wins. When the user entered through a different URL (a reverse
#' proxy, OnDemand /rnode path, port forward...), the current URL rides along
#' in a `cb` query parameter inside the service — CAS preserves it verbatim,
#' so after ticket validation the browser can be bounced back to the origin
#' it started on via a one-time transfer code.
cops_cas_service_url <- function(client = NULL) {
  configured <- trimws(as.character(cops_cas_cfg()$service_url %||% "")[1L] %||% "")
  if (nzchar(configured)) {
    canonical <- sub("[?#].*$", "", configured)
    if (is.null(client)) return(canonical)
    current <- cops_cas_current_url(client)
    # Already on the canonical service URL — no bounce needed.
    if (!nzchar(current) || identical(current, canonical)) return(canonical)
    if (!isTRUE(cops_cas_return_allowed(current))) return(canonical)
    return(paste0(canonical, "?cb=", utils::URLencode(current, reserved = TRUE)))
  }
  cops_cas_current_url(client)
}

#' Browser-visible URL derived from clientData (scheme, host, port, path —
#' no query). Reverse-proxy safe: reflects exactly what the user navigated to.
cops_cas_current_url <- function(client = NULL) {
  if (is.null(client)) return("")
  proto <- tolower(as.character(client$url_protocol %||% "https:")[1L] %||% "https:")
  proto <- sub(":$", "", proto)
  host <- as.character(client$url_hostname %||% "")[1L] %||% ""
  port <- as.character(client$url_port %||% "")[1L] %||% ""
  path <- as.character(client$url_pathname %||% "/")[1L] %||% "/"
  if (!nzchar(host)) return("")
  # Default ports are implicit — emitting them would change the service
  # string and break exact-match validation against the URL the browser used.
  if (port %in% c("", "80", "443")) port <- ""
  authority <- if (nzchar(port)) paste0(host, ":", port) else host
  paste0(proto, "://", authority, path)
}

#' May the browser be bounced back to this URL after CAS validation?
#' HTTPS hosts under the configured institutional domain (plus the
#' registered service_url host, and localhost for development) only —
#' this is the open-redirect guard for the transfer bounce.  No
#' institution is hardcoded; the allowlist derives from the deployment
#' profile.
cops_cas_return_allowed <- function(url) {
  if (!grepl("^(https://|http://(localhost|127\\.0\\.0\\.1))", url)) return(FALSE)
  host <- tolower(sub("^[a-z]+://([^/:?#]+).*$", "\\1", url))
  if (host %in% c("localhost", "127.0.0.1")) return(TRUE)
  dom <- tryCatch(tolower(cops_or_dash(
    cops_auth_cfg("institutional_domain"), "")), error = function(e) "")
  svc <- tryCatch(tolower(sub("^[a-z]+://([^/:?#]+).*$", "\\1",
    as.character(cops_cas_cfg()$service_url %||% "")[1L] %||% "")),
    error = function(e) "")
  (nzchar(dom) && (identical(host, dom) ||
                   endsWith(host, paste0(".", dom)))) ||
    (nzchar(svc) && identical(host, svc))
}

#' Rebuild the exact service string sent to /login from the raw cb query
#' value received on the callback (byte-identical → exact-match validation).
cops_cas_service_url_for_callback <- function(cb_raw = "") {
  canonical <- sub("[?#].*$", "",
                   trimws(as.character(cops_cas_cfg()$service_url %||% "")[1L] %||% ""))
  if (!nzchar(canonical)) return("")
  if (!nzchar(cb_raw)) return(canonical)
  paste0(canonical, "?cb=", cb_raw)
}

cops_cas_login_url <- function(service) {
  cfg <- cops_cas_cfg()
  paste0(as.character(cfg$base_url %||% "")[1L],
         as.character(cfg$login_path %||% "/login")[1L],
         "?service=", utils::URLencode(service, reserved = TRUE))
}

# --- Ticket validation -----------------------------------------------------

#' HTTP GET through the system curl binary — the repo-documented transport
#' (the R curl package handle is not usable on this host). Never logs the
#' URL: it contains the CAS service ticket.
cops_cas_http_get <- function(url, timeout = 10L, connect_timeout = 5L,
                              tls_verify = TRUE) {
  args <- c("--silent", "--show-error", "--max-time", as.integer(timeout),
            "--connect-timeout", as.integer(connect_timeout),
            "--proto", "=https", "--proto-redir", "=https",
            "--location", "--max-redirs", "2")
  if (!isTRUE(tls_verify)) args <- c(args, "--insecure")
  # shQuote both format and URL: system2 pastes args into `sh -c`, so a bare
  # "&" in the URL or an unquoted newline would split the command. Inside
  # single quotes the real newline is preserved and curl emits the status
  # code as the last output line.
  args <- c(args, "--write-out", shQuote("\n%{http_code}"), shQuote(url))
  out <- tryCatch(
    system2("curl", args, stdout = TRUE, stderr = TRUE),
    error = function(e) NULL, warning = function(w) NULL)
  status <- attr(out, "status")
  if (is.null(out) || !length(out) || (!is.null(status) && status != 0L)) {
    return(list(ok = FALSE, reason = "transport_error"))
  }
  code <- suppressWarnings(as.integer(tail(out, 1L)))
  body <- paste(head(out, -1L), collapse = "\n")
  if (is.na(code) || code != 200L) {
    return(list(ok = FALSE, reason = paste0("http_", cops_or_dash(code, "unknown"))))
  }
  list(ok = TRUE, body = body)
}

#' Strict parser for a CAS 3.0 serviceValidate response.
#'
#' Returns list(ok, username, code, message). Any `<!` construct (DOCTYPE,
#' ENTITY, CDATA, comments) rejects the whole document before extraction —
#' there is no DTD processing path, so external entities cannot resolve.
cops_cas_parse_validate <- function(raw) {
  if (!is.character(raw) || !nzchar(raw)) {
    return(list(ok = FALSE, code = "empty_response", message = ""))
  }
  doc <- paste(raw, collapse = "\n")
  if (grepl("<!", doc, fixed = TRUE)) {
    return(list(ok = FALSE, code = "xml_declaration_rejected", message = ""))
  }
  extract <- function(tag, text) {
    pat <- paste0("<(?:[A-Za-z_][\\w.-]*:)?", tag,
                  "(\\s[^>]*)?>([^<]*)</(?:[A-Za-z_][\\w.-]*:)?", tag, ">")
    m <- regexpr(pat, text, perl = TRUE)
    if (m < 0L) return(NULL)
    sub(pat, "\\2", regmatches(text, m), perl = TRUE)
  }
  failure <- regexpr("<(?:[A-Za-z_][\\w.-]*:)?authenticationFailure(\\s[^>]*)?>",
                     doc, perl = TRUE)
  if (failure > 0L) {
    seg <- regmatches(doc, failure)
    code <- sub(".*code=\"([^\"]*)\".*", "\\1", seg)
    if (!grepl("code=", seg, fixed = TRUE)) code <- "authentication_failed"
    closing <- regexpr("</(?:[A-Za-z_][\\w.-]*:)?authenticationFailure>", doc, perl = TRUE)
    msg <- ""
    if (closing > 0L) {
      msg <- trimws(substr(doc, failure[1L] + attr(failure, "match.length"),
                           closing[1L] - 1L))
    }
    return(list(ok = FALSE, code = code, message = msg))
  }
  success <- regexpr("<(?:[A-Za-z_][\\w.-]*:)?authenticationSuccess(\\s[^>]*)?>",
                     doc, perl = TRUE)
  if (success < 0L) {
    return(list(ok = FALSE, code = "unrecognized_response", message = ""))
  }
  attr_name <- as.character(cops_cas_cfg()$username_attribute %||% "user")[1L] %||% "user"
  if (!grepl("^[A-Za-z_][\\w.-]*$", attr_name, perl = TRUE)) attr_name <- "user"
  username <- extract(attr_name, doc)
  if (is.null(username) || !nzchar(trimws(username))) {
    return(list(ok = FALSE, code = "missing_username", message = ""))
  }
  list(ok = TRUE, username = trimws(username), code = "", message = "")
}

#' Normalize a CAS-asserted identity into a COPS/Linux username.
cops_cas_normalize_username <- function(username) {
  u <- trimws(as.character(username)[1L] %||% "")
  # CWRU CAS asserts "abc123" — strip any realm suffix defensively.
  u <- sub("@.*$", "", u)
  if (identical(tolower(as.character(cops_cas_cfg()$username_case %||% "lower")[1L]), "lower")) {
    u <- tolower(u)
  }
  cops_validate_username(u)
}

#' Validate a CAS service ticket against the IdP.
#' Returns list(ok, username, reason). Never logs the ticket.
cops_cas_validate_ticket <- function(ticket, service,
                                     transport = cops_cas_http_get) {
  cfg <- cops_cas_cfg()
  if (!is.character(ticket) || length(ticket) != 1L ||
      !grepl("^[A-Za-z0-9._:-]{5,512}$", ticket, perl = TRUE)) {
    return(list(ok = FALSE, reason = "malformed_ticket"))
  }
  if (!nzchar(service) || !grepl("^https://", service)) {
    return(list(ok = FALSE, reason = "invalid_service_url"))
  }
  url <- paste0(as.character(cfg$base_url %||% "")[1L],
                as.character(cfg$validation_path %||% "/p3/serviceValidate")[1L],
                "?ticket=", utils::URLencode(ticket, reserved = TRUE),
                "&service=", utils::URLencode(service, reserved = TRUE))
  resp <- transport(url,
                    timeout = suppressWarnings(as.numeric(cfg$request_timeout_seconds %||% 10)),
                    connect_timeout = suppressWarnings(as.numeric(cfg$connect_timeout_seconds %||% 5)),
                    tls_verify = isTRUE(cfg$tls_verify))
  if (!isTRUE(resp$ok)) return(list(ok = FALSE, reason = resp$reason %||% "transport_error"))
  parsed <- cops_cas_parse_validate(resp$body)
  if (!isTRUE(parsed$ok)) {
    return(list(ok = FALSE, reason = cops_or_dash(parsed$code, "validation_failed")))
  }
  list(ok = TRUE, username = parsed$username, reason = "")
}

# --- Replay cache ------------------------------------------------------------

#' Record a validated ticket hash; FALSE when the hash was already used.
#' CAS tickets are single-use at the IdP — this cache makes local replay
#' equally impossible even against a lenient or misconfigured validator.
cops_cas_ticket_claim <- function(ticket_hash, username = "",
                                  now = as.numeric(Sys.time())) {
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbExecute(con, "DELETE FROM cas_tickets WHERE validated_at < :t",
                 list(t = now - 3600))
  claimed <- DBI::dbExecute(con,
    "INSERT OR IGNORE INTO cas_tickets (ticket_hash, username, validated_at)
     VALUES (:h, :u, :t)",
    list(h = as.character(ticket_hash), u = as.character(username), t = now))
  identical(as.integer(claimed), 1L)
}

# --- Login completion ---------------------------------------------------------

#' Complete a CAS login: validate ticket, enforce COPS authorization, and
#' create a local session. Returns a raw session token, or a character
#' error message — the cops_auth_login_ctx() contract.
cops_cas_complete_login <- function(ticket, service, source_ip = "",
                                    user_agent = "", transfer = FALSE,
                                    transport = cops_cas_http_get,
                                    now = as.numeric(Sys.time())) {
  audit <- function(action, target = "", result = "", reason = "") {
    if (!cops_auth_audit_enabled(if (identical(result, "success")) "log_login_success" else "log_login_failures")) return()
    tryCatch(cops_auth_audit_log(action, target_user = target, result = result,
                                 reason = reason, source_ip = source_ip),
             error = function(e) NULL)
  }

  mode_error <- tryCatch({
    cops_auth_check_mode("login")
    NULL
  }, error = function(e) as.character(e$message))
  if (!is.null(mode_error)) return(mode_error)
  if (!isTRUE(cops_cas_enabled())) {
    audit("CAS_LOGIN_FAILURE", result = "provider_inactive")
    return("Authentication failed")
  }

  # Per-IP bound only — the username is unknown until the ticket validates,
  # and a shared "cas" username key would cap ALL CAS logins globally at the
  # normal per-user budget (10/5min): a class of students signing in
  # together would lock the provider out.
  rl_cfg <- cops_auth_cfg("rate_limit")
  rl <- cops_rate_limit_check(paste0("cas:ip:", substr(source_ip, 1L, 64L)),
                              max_attempts = as.numeric(rl_cfg$login_max_attempts %||% 10) * 3,
                              window_seconds = as.numeric(rl_cfg$login_window_seconds %||% 300))
  if (!isTRUE(rl$allowed)) return("Too many attempts; try again later")

  validated <- cops_cas_validate_ticket(ticket, service, transport = transport)
  if (!isTRUE(validated$ok)) {
    audit("CAS_LOGIN_FAILURE", result = cops_or_dash(validated$reason, "invalid_ticket"))
    return("Authentication failed")
  }

  u <- cops_cas_normalize_username(validated$username)
  if (is.null(u)) {
    audit("CAS_LOGIN_FAILURE", result = "invalid_username")
    return("Authentication failed")
  }

  ctx <- cops_auth_user_context(u)
  cfg <- cops_cas_cfg()
  if (isTRUE(cfg$require_linux_identity) && !isTRUE(ctx$linux_exists)) {
    audit("CAS_LOGIN_FAILURE", target = u, result = "no_linux_user")
    return("Authentication failed")
  }
  if (isTRUE(cfg$require_cops_approval)) {
    state <- ctx$access_state
    if (!identical(state, "ALLOWED")) {
      audit("USER_ACCESS_DENIED", target = u,
            result = if (identical(state, "BANNED")) "banned" else cops_or_dash(state, "pending"))
      return("Authentication failed")
    }
  }
  if (isTRUE(cops_auth_cfg("authorization", "deny_users_without_capabilities")) &&
      !length(ctx$capabilities)) {
    audit("CAS_LOGIN_FAILURE", target = u, result = "no_capabilities")
    return("Authentication failed")
  }
  if (isTRUE(cops_auth_cfg("authorization", "deny_cluster_scoped_only")) &&
      !isTRUE(cops_has_staff_capability(ctx$capabilities))) {
    audit("CAS_LOGIN_FAILURE", target = u, result = "cluster_scoped_only")
    return("Authentication failed")
  }

  ticket_hash <- as.character(openssl::sha256(enc2utf8(ticket)))
  if (!cops_cas_ticket_claim(ticket_hash, u, now = now)) {
    audit("CAS_LOGIN_FAILURE", target = u, result = "ticket_replay")
    return("Authentication failed")
  }

  if (isTRUE(transfer)) {
    # The browser came through a non-canonical entry URL — don't create the
    # session here. Issue a one-time transfer code; the entry-origin session
    # redeems it for a fresh session on its own localStorage scope.
    code <- cops_cas_transfer_issue(u, source_ip = source_ip, now = now)
    if (is.null(code)) {
      audit("CAS_LOGIN_FAILURE", target = u, result = "transfer_issue_failed")
      return("Authentication failed")
    }
    audit("CAS_LOGIN_SUCCESS", target = u, result = "success")
    return(list(ok = TRUE, transfer_code = code, username = u))
  }

  raw <- cops_session_create(u, source_ip = source_ip, user_agent = user_agent,
                             auth_method = "cas")
  if (is.null(raw)) {
    audit("CAS_LOGIN_FAILURE", target = u, result = "session_create_failed")
    return("Authentication failed")
  }
  audit("CAS_LOGIN_SUCCESS", target = u, result = "success")
  structure(raw, cops_auth_ctx = ctx)
}

# --- Cross-origin transfer codes --------------------------------------------

#' Issue a one-time transfer code bound to a CAS-validated username. The code
#' carries the completed authentication across origins (canonical CAS service
#' URL -> the reverse-proxy URL the user actually browsed), where the entry
#' origin redeems it for its own session. Single-use, short-lived, stored as
#' a hash only; the raw code is never logged.
cops_cas_transfer_issue <- function(username, source_ip = "",
                                    ttl = NULL, now = as.numeric(Sys.time())) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(NULL)
  ttl <- suppressWarnings(as.numeric(
    ttl %||% cops_cas_cfg()$transfer_ttl_seconds %||% 60))
  if (!is.finite(ttl) || ttl <= 0 || ttl > 300) ttl <- 60
  raw <- sodium::bin2hex(sodium::random(24L))
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbExecute(con, "DELETE FROM cas_transfers WHERE expires_at < :t OR used_at IS NOT NULL",
                 list(t = now))
  DBI::dbExecute(con,
    "INSERT INTO cas_transfers (code_hash, username, source_ip, created_at, expires_at)
     VALUES (:h, :u, :i, :c, :e)",
    list(h = as.character(openssl::sha256(enc2utf8(raw))), u = u,
         i = source_ip, c = now, e = now + ttl))
  raw
}

#' Redeem a transfer code on the entry origin: single-use atomic consume,
#' then a fresh CAS-method session for the bound username. Returns the raw
#' session token (with cops_auth_ctx attr) or NULL.
cops_cas_transfer_redeem <- function(code, source_ip = "", user_agent = "",
                                    now = as.numeric(Sys.time())) {
  if (!is.character(code) || length(code) != 1L ||
      !grepl("^[a-f0-9]{48}$", code)) return(NULL)
  if (!isTRUE(cops_cas_enabled())) return(NULL)
  rl_cfg <- cops_auth_cfg("rate_limit")
  rl <- cops_rate_limit_check(paste0("cas-transfer:ip:", substr(source_ip, 1L, 64L)),
                              max_attempts = as.numeric(rl_cfg$login_max_attempts %||% 10) * 3,
                              window_seconds = as.numeric(rl_cfg$login_window_seconds %||% 300))
  if (!isTRUE(rl$allowed)) return(NULL)

  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))
  hash <- as.character(openssl::sha256(enc2utf8(code)))
  # Atomic single-use consume: only the first redeemer wins the row.
  claimed <- DBI::dbExecute(con,
    "UPDATE cas_transfers SET used_at = :t
     WHERE code_hash = :h AND used_at IS NULL AND expires_at >= :t",
    list(t = now, h = hash))
  if (!identical(as.integer(claimed), 1L)) return(NULL)
  row <- DBI::dbGetQuery(con,
    "SELECT username FROM cas_transfers WHERE code_hash = :h", list(h = hash))
  if (nrow(row) != 1L) return(NULL)
  u <- as.character(row$username[1])

  ctx <- cops_auth_user_context(u)
  if (!identical(ctx$access_state, "ALLOWED") || !length(ctx$capabilities)) {
    cops_auth_audit_log("CAS_TRANSFER_DENIED", target_user = u,
                        result = cops_or_dash(ctx$access_state, "denied"),
                        source_ip = source_ip)
    return(NULL)
  }
  raw <- cops_session_create(u, source_ip = source_ip, user_agent = user_agent,
                             auth_method = "cas")
  structure(raw, cops_auth_ctx = ctx)
}
