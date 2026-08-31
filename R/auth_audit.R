# =============================================================================
# auth_audit.R — Security audit logging
# =============================================================================
#
# Writes both to the SQLite audit_log table and the legacy JSON audit log file
# used by the rest of COPS. Never logs secrets.

library(DBI)

#' Convert a bearer session token into a non-secret correlation identifier.
#' The raw token is authentication material and must never reach audit sinks.
cops_session_audit_id <- function(raw_token) {
  if (!is.character(raw_token) || length(raw_token) != 1L || !nzchar(raw_token)) return("")
  paste0("sid_", substr(as.character(openssl::sha256(charToRaw(raw_token))), 1L, 20L))
}

cops_sanitize_audit_session_id <- function(session_id) {
  value <- if (is.character(session_id) && length(session_id) == 1L) session_id else ""
  if (grepl("^[A-Fa-f0-9]{64}$", value)) cops_session_audit_id(value) else substr(value, 1L, 96L)
}

#' Write a security audit entry.
cops_auth_audit_log <- function(event, actor = "", target_user = "", result = "",
                                source_ip = "", session_id = "", reason = "",
                                metadata = list()) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  if (is.null(actor) || length(actor) != 1) actor <- ""
  if (is.null(event) || length(event) != 1) event <- ""
  if (is.null(target_user) || length(target_user) != 1) target_user <- ""
  if (is.null(result) || length(result) != 1) result <- ""
  if (is.null(source_ip) || length(source_ip) != 1) source_ip <- ""
  session_id <- cops_sanitize_audit_session_id(session_id)
  if (is.null(reason) || length(reason) != 1) reason <- ""
  meta_json <- if (length(metadata) > 0) as.character(jsonlite::toJSON(metadata, auto_unbox = TRUE)) else "{}"

  dbExecute(con,
    "INSERT INTO audit_log (actor, event, target_user, result, source_ip, session_id, metadata, reason) VALUES (:a, :e, :t, :r, :i, :s, :m, :n)",
    list(a = actor, e = event, t = target_user, r = result, i = source_ip,
         s = session_id, m = meta_json, n = reason)
  )

  # Also legacy audit file for operational visibility
  cops_audit_log(
    action = event,
    target = target_user,
    reason = reason,
    result = result,
    actor = actor,
    session_id = session_id
  )

  TRUE
}

#' Query audit log with optional filters.
cops_auth_audit_query <- function(target_user = NULL, event = NULL, limit = 1000) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  where <- character(0)
  params <- list()
  if (!is.null(target_user) && nzchar(target_user)) {
    where <- c(where, "target_user = :u")
    params$u <- cops_normalise_username(target_user)
  }
  if (!is.null(event) && nzchar(event)) {
    where <- c(where, "event = :e")
    params$e <- event
  }

  sql <- "SELECT timestamp, actor, event, target_user, result, source_ip, session_id, reason, metadata FROM audit_log"
  if (length(where) > 0) sql <- paste(sql, "WHERE", paste(where, collapse = " AND "))
  sql <- paste(sql, "ORDER BY timestamp DESC LIMIT :lim")
  params$lim <- as.integer(limit)

  dbGetQuery(con, sql, params)
}
