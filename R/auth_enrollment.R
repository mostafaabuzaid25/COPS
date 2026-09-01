# =============================================================================
# auth_enrollment.R — COPS user and group invitations
# =============================================================================
#
# Invitation codes are random, stored only as SHA-256 hashes, and never
# grant an application session. Successful redemption delivers a temporary
# password to the user's institutional email address.

library(DBI)
library(openssl)

cops_invitation_code_format <- function(raw) {
  hex <- toupper(sodium::bin2hex(raw))
  paste(substring(hex, c(1, 9, 17, 25), c(8, 16, 24, 32)), collapse = "-")
}
# Invitation codes (user and group)
# =============================================================================
#
# Invitation codes are 16-byte random values formatted with
# cops_invitation_code_format and stored as SHA-256 hashes.
# Plaintext codes are returned exactly once at creation and never logged.

COPS_VALID_GROUP_RE <- "^[A-Za-z_][A-Za-z0-9_.-]{0,31}$"

#' Validate a Linux-style group name. Returns cleaned group or NULL.
cops_validate_group_name <- function(group) {
  if (is.null(group) || !is.character(group) || length(group) != 1) return(NULL)
  g <- trimws(group)
  if (!nzchar(g)) return(NULL)
  g <- tolower(g)
  if (!grepl(COPS_VALID_GROUP_RE, g)) return(NULL)
  if (nchar(g) > 32) return(NULL)
  g
}

#' Create a user invitation. Allows the user, delivers a temporary password,
#' and records the administrative invitation.
cops_invitation_create_user <- function(username, actor = "", reason = "invitation") {
  u <- cops_validate_username(username)
  if (is.null(u)) stop("Invalid username")
  if (!cops_server_user_exists(u)) stop("Linux user does not exist")
  if (isTRUE(cops_password_is_active(u))) {
    stop("Password is already configured; use the reset workflow")
  }

  cops_user_allow(u, actor = actor, reason = reason)
  cops_send_access_approved_email(u)

  cops_password_issue_temporary(u, purpose = "invitation", actor = actor)
  token <- cops_invitation_code_format(openssl::rand_bytes(16))

  role <- cops_capabilities_to_role(cops_user_capabilities(u))
  if (is.null(role) || !nzchar(role)) role <- "viewer"

  now <- as.numeric(Sys.time())
  exp_min <- as.numeric(cops_auth_cfg("invitations")$default_expiry_minutes %||% 10)
  exp <- now + exp_min * 60

  id <- toupper(sodium::bin2hex(openssl::rand_bytes(16)))
  hash <- as.character(openssl::sha256(token))

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  dbExecute(con,
    "INSERT INTO invitations (invitation_id, code_hash, type, target, role, created_by, created_at, expires_at, max_uses, use_count, status) VALUES (:i, :h, 'user', :u, :r, :a, :c, :e, 1, 0, 'ACTIVE')",
    list(i = id, h = hash, u = u, r = role, a = actor, c = cops_ts(now), e = cops_ts(exp)))

  cops_auth_audit_log("INVITATION_CREATED", actor = actor, target_user = u,
                     result = "success", reason = "user",
                     metadata = list(invitation_id = id, type = "user"))

  # The temporary password was delivered out of band. Never return it to an
  # administrator/browser; user invitations are not shared-secret codes.
  invisible(TRUE)
}

#' Create a group invitation.
#' Returns the plaintext code (admin copies and shares it).
cops_invitation_create_group <- function(group, role = "viewer", max_uses = 10,
                                         expiry_minutes = 60, actor = "") {
  g <- cops_validate_group_name(group)
  if (is.null(g)) stop("Invalid group name")

  role <- tolower(role)
  if (!role %in% c("viewer", "operator", "admin")) stop("Invalid role")

  max_uses <- as.integer(max_uses)
  if (is.na(max_uses) || max_uses < 1L) stop("max_uses must be a positive integer")

  exp_min <- as.numeric(expiry_minutes)
  if (is.na(exp_min) || exp_min < 1) stop("expiry_minutes must be a positive number")

  # Warn if the group is unknown, but still create the invitation.
  known <- FALSE
  if (nzchar(actor) && cops_server_user_exists(actor)) {
    if (g %in% cops_get_server_groups(actor)) known <- TRUE
  }
  if (!known && g %in% names(cops_permission_map())) known <- TRUE
  if (!known) warning(sprintf("Group '%s' was not found in any known Linux group", g))

  raw <- openssl::rand_bytes(16)
  token <- cops_invitation_code_format(raw)
  hash <- as.character(openssl::sha256(token))

  now <- as.numeric(Sys.time())
  exp <- now + exp_min * 60

  id <- toupper(sodium::bin2hex(openssl::rand_bytes(16)))

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  dbExecute(con,
    "INSERT INTO invitations (invitation_id, code_hash, type, target, role, created_by, created_at, expires_at, max_uses, use_count, status) VALUES (:i, :h, 'group', :u, :r, :a, :c, :e, :m, 0, 'ACTIVE')",
    list(i = id, h = hash, u = g, r = role, a = actor, c = cops_ts(now), e = cops_ts(exp), m = max_uses))

  cops_auth_audit_log("INVITATION_CREATED", actor = actor, target_user = g,
                     result = "success", reason = "group",
                     metadata = list(invitation_id = id, type = "group", max_uses = max_uses))

  token
}

#' List invitations with optional search.
cops_invitation_list <- function(query = "", limit = 100L) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  sql <- "SELECT invitation_id, type, target, role, created_by, created_at, expires_at, max_uses, use_count, status FROM invitations"
  params <- list()
  if (nzchar(query)) {
    q <- tolower(query)
    sql <- paste(sql, "WHERE type LIKE :q OR target LIKE :q OR role LIKE :q OR status LIKE :q")
    params$q <- paste0("%", q, "%")
  }
  sql <- paste(sql, "ORDER BY created_at DESC, rowid DESC LIMIT :lim")
  params$lim <- as.integer(limit)

  dbGetQuery(con, sql, params)
}

#' Revoke an active invitation.
cops_invitation_revoke <- function(invitation_id, actor = "") {
  if (is.null(invitation_id) || !nzchar(as.character(invitation_id))) stop("Invalid invitation id")

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  row <- dbGetQuery(con,
    "SELECT * FROM invitations WHERE invitation_id = :i",
    list(i = as.character(invitation_id)))
  if (nrow(row) == 0) stop("Invitation not found")
  if (as.character(row$status[1]) != "ACTIVE") stop("Invitation is not active")

  dbExecute(con,
    "UPDATE invitations SET status = 'REVOKED', revoked_at = :t WHERE invitation_id = :i",
    list(t = cops_ts(), i = as.character(invitation_id)))

  cops_auth_audit_log("INVITATION_REVOKED", actor = actor,
                     target_user = as.character(row$target[1]),
                     result = "success",
                     reason = as.character(row$invitation_id[1]))

  TRUE
}
#' Redeem an invitation code for a Linux user.
#' Issues a temporary password out of band on success, or returns FALSE.
cops_invitation_redeem <- function(username, code, actor = "") {
  u <- cops_validate_username(username)
  if (is.null(u)) {
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = "",
                       result = "invalid_username", reason = "redeem")
    return(FALSE)
  }

  if (!cops_server_user_exists(u)) {
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                       result = "no_linux_user", reason = "redeem")
    return(FALSE)
  }

  if (isTRUE(cops_password_is_active(u))) {
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                        result = "already_configured", reason = "redeem")
    return(FALSE)
  }

  code <- cops_or_dash(code, "")
  if (!nzchar(trimws(code))) {
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                       result = "no_code", reason = "redeem")
    return(FALSE)
  }

  code <- toupper(trimws(code))
  code_hash <- as.character(openssl::sha256(code))

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  row <- dbGetQuery(con,
    "SELECT * FROM invitations WHERE code_hash = :h AND status = 'ACTIVE' ORDER BY created_at DESC, rowid DESC LIMIT 1",
    list(h = code_hash))
  if (nrow(row) == 0 || !cops_constant_time_eq(code_hash, as.character(row$code_hash[1]))) {
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                       result = "not_found", reason = "redeem")
    return(FALSE)
  }

  now <- as.numeric(Sys.time())
  exp <- as.numeric(as.POSIXct(row$expires_at[1], format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
  if (is.na(exp) || now > exp) {
    dbExecute(con, "UPDATE invitations SET status = 'EXPIRED' WHERE invitation_id = :i",
              list(i = row$invitation_id[1]))
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                       result = "expired",
                       reason = as.character(row$invitation_id[1]))
    return(FALSE)
  }

  uses <- as.integer(row$use_count[1]) + 1L
  max_uses <- as.integer(row$max_uses[1])
  if (uses > max_uses) {
    dbExecute(con, "UPDATE invitations SET status = 'EXHAUSTED' WHERE invitation_id = :i",
              list(i = row$invitation_id[1]))
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                       result = "exhausted",
                       reason = as.character(row$invitation_id[1]))
    return(FALSE)
  }

  type <- as.character(row$type[1])
  target <- as.character(row$target[1])

  if (type == "user" && !identical(u, target)) {
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                       result = "wrong_user",
                       reason = as.character(row$invitation_id[1]))
    return(FALSE)
  }

  if (type == "group") {
    groups <- cops_get_server_groups(u)
    if (!target %in% groups) {
      cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                         result = "not_in_group",
                         reason = as.character(row$invitation_id[1]))
      return(FALSE)
    }
  }

  state <- cops_user_access_state(u)
  if (state != "ALLOWED") {
    cops_user_allow(u, actor = actor,
                   reason = paste("invitation", type, target, sep = ":"))
    cops_send_access_approved_email(u)
  }

  issued <- tryCatch(
    cops_password_issue_temporary(u, purpose = "invitation", actor = actor),
    error = function(e) e
  )
  if (inherits(issued, "error") || !isTRUE(issued)) {
    cops_auth_audit_log("INVITATION_REDEEM", actor = actor, target_user = u,
                       result = "token_failed",
                       reason = if (inherits(issued, "error")) conditionMessage(issued) else "not_issued",
                       metadata = list(invitation_id = as.character(row$invitation_id[1]),
                                      type = type))
    return(FALSE)
  }

  new_status <- if (uses >= max_uses) "USED" else "ACTIVE"
  dbExecute(con,
    "UPDATE invitations SET use_count = :u, status = :s WHERE invitation_id = :i",
    list(u = uses, s = new_status, i = row$invitation_id[1]))

  cops_auth_audit_log("INVITATION_REDEEMED", actor = actor, target_user = u,
                     result = "success",
                     reason = as.character(row$invitation_id[1]),
                     metadata = list(type = type, target = target))

  TRUE
}
