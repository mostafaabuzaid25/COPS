# =============================================================================
# auth_access.R — COPS-local user access policy (ALLOWED / PENDING / BANNED)
# =============================================================================

library(DBI)

#' Read the access row on a caller-owned connection (no ensure write).
#' Returns the state string, the default when no row exists, or "NO_LINUX"
#' when linux_exists is explicitly FALSE.  Pass linux_exists = TRUE to skip
#' a second getent when the caller already resolved identity.
cops_user_access_state_read <- function(username, con, linux_exists = NULL) {
  u <- cops_validate_username(username)
  if (is.null(u)) return("NO_LINUX")
  if (is.null(linux_exists)) linux_exists <- cops_server_user_exists(u)
  if (!isTRUE(linux_exists)) return("NO_LINUX")
  row <- dbGetQuery(con, "SELECT * FROM user_access WHERE username = :u", list(u = u))
  if (nrow(row) == 0) return(cops_default_access_state())
  as.character(row$state[1])
}

#' Get the COPS access state for a user, creating the row if necessary.
#' Returns one of: PENDING, ALLOWED, BANNED, or "NO_LINUX" if no Linux user.
#' linux_exists may be pre-resolved by the caller to skip a second getent.
cops_user_access_state <- function(username, actor = "system", ensure = TRUE,
                                   linux_exists = NULL) {
  u <- cops_validate_username(username)
  if (is.null(u)) return("NO_LINUX")

  if (is.null(linux_exists)) linux_exists <- cops_server_user_exists(u)
  if (!isTRUE(linux_exists)) return("NO_LINUX")

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  row <- dbGetQuery(con, "SELECT * FROM user_access WHERE username = :u", list(u = u))

  if (nrow(row) == 0) {
    if (!isTRUE(ensure)) return(cops_default_access_state())

    default <- cops_default_access_state()
    dbExecute(con,
      "INSERT INTO user_access (username, state, created_by, updated_by, previous_state) VALUES (:u, :s, :c, :c, '')",
      list(u = u, s = default, c = actor))
    cops_auth_audit_log("USER_ACCESS_CREATED", actor = actor, target_user = u, result = default)
    return(default)
  }

  as.character(row$state[1])
}

#' Set the access state for a user. Requires manager permission (checked by caller).
cops_user_access_set <- function(username, state, actor = "", reason = "") {
  u <- cops_validate_username(username)
  if (is.null(u)) stop("Invalid username")
  state <- toupper(state)
  if (!state %in% c("PENDING", "ALLOWED", "BANNED")) stop("Invalid access state")

  exists <- cops_server_user_exists(u)
  if (!isTRUE(exists)) stop("Linux user does not exist")

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  row <- dbGetQuery(con, "SELECT * FROM user_access WHERE username = :u", list(u = u))
  if (nrow(row) == 0) {
    dbExecute(con,
      "INSERT INTO user_access (username, state, created_by, updated_by, reason, previous_state) VALUES (:u, :s, :c, :c, :r, '')",
      list(u = u, s = state, c = actor, r = reason))
    cops_auth_audit_log("USER_ACCESS_CREATED", actor = actor, target_user = u, result = state, reason = reason)
  } else {
    prev <- as.character(row$state[1])
    now <- cops_ts()
    extras <- list()
    if (state == "ALLOWED") {
      extras$allowed_at <- now
      extras$allowed_by <- actor
    }
    if (state == "BANNED") {
      extras$banned_at <- now
      extras$banned_by <- actor
    }
    dbExecute(con,
      "UPDATE user_access SET state = :s, updated_at = :t, updated_by = :a, reason = :r, previous_state = :p, allowed_at = :aa, allowed_by = :ab, banned_at = :ba, banned_by = :bb WHERE username = :u",
      list(u = u, s = state, t = now, a = actor, r = reason, p = prev,
           aa = extras$allowed_at %||% row$allowed_at %||% NA,
           ab = extras$allowed_by %||% row$allowed_by %||% NA,
           ba = extras$banned_at %||% row$banned_at %||% NA,
           bb = extras$banned_by %||% row$banned_by %||% NA))
    cops_auth_audit_log(
      if (state == "BANNED") "USER_BANNED" else if (state == "ALLOWED") "USER_ALLOWED" else "USER_UNBANNED",
      actor = actor, target_user = u, result = state, reason = reason,
      metadata = list(previous_state = prev)
    )
  }

  # If banning, immediately revoke all sessions
  if (state == "BANNED") {
    cops_session_revoke_all_user(u, reason = reason)
  }

  state
}

#' Ban a user with reason.
cops_user_ban <- function(username, actor = "", reason = "") {
  if (!nzchar(reason)) stop("A reason is required to ban a user")
  cops_user_access_set(username, "BANNED", actor = actor, reason = reason)
}

#' Allow a user.
cops_user_allow <- function(username, actor = "", reason = "") {
  cops_user_access_set(username, "ALLOWED", actor = actor, reason = reason)
}

#' Remove a user from COPS access management.
cops_user_remove <- function(username, actor = "", reason = "") {
  u <- cops_validate_username(username)
  if (is.null(u)) stop("Invalid username")
  cops_session_revoke_all_user(u, reason = "user_removed")
  cops_password_remove(u, actor = actor, reason = reason)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbExecute(con, "DELETE FROM user_access WHERE username = ?", params = list(u))
  DBI::dbExecute(con, "DELETE FROM user_capabilities WHERE username = ?", params = list(u))
  DBI::dbExecute(con, "DELETE FROM invitations WHERE target = ? AND type = 'user'", params = list(u))
  cops_auth_audit_log("USER_REMOVED", actor = actor, target_user = u, result = "success", reason = reason)
  invisible(TRUE)
}

#' Default access state from configuration.
cops_default_access_state <- function() {
  toupper(cops_auth_cfg("access_policy", "default_state") %||% "PENDING")
}

#' List user access rows with optional search.
cops_user_access_search <- function(query = "", limit = 100L) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  sql <- "SELECT * FROM user_access"
  params <- list()
  if (nzchar(query)) {
    sql <- paste(sql, "WHERE username LIKE :q")
    params$q <- paste0("%", tolower(query), "%")
  }
  sql <- paste(sql, "ORDER BY updated_at DESC LIMIT :lim")
  params$lim <- as.integer(limit)

  dbGetQuery(con, sql, params)
}
