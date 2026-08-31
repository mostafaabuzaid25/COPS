# =============================================================================
# auth_permissions.R — Linux group to COPS capability mapping
# =============================================================================

library(DBI)

# Ensure safe app cache helpers are available when this module is loaded
# outside of the full Shiny source order (e.g. tests or direct source).
if (!exists("cops_app_cache_file", mode = "function")) {
  cache_path <- if (file.exists("R/cache.R")) "R/cache.R" else if (file.exists(file.path("..", "R", "cache.R"))) file.path("..", "R", "cache.R") else file.path("..", "..", "R", "cache.R")
  source(cache_path)
}

#' Default permission mapping. Admins can override via config/permissions.yml.
cops_default_permission_map <- function() {
  list(
    "cops-viewer" = c("dashboard:view", "racks:view", "nodes:view",
                      "sensors:view", "inventory:view"),
    "cops-operator" = c("dashboard:view", "racks:view", "nodes:view",
                        "sensors:view", "inventory:view", "jobs:view",
                        "node:drain", "node:resume", "collection:run"),
    "cops-power" = c("bmc:view", "bmc:power", "sol:view",
                     "sol:interactive", "bmc:console"),
    "cops-notify-admin" = c("notifications:view", "notifications:manage",
                             "notifications:test"),
    "cops-auth-admin" = c("auth:users:view", "auth:users:manage",
                          "auth:enrollment", "auth:reset", "auth:audit:view",
                          "auth:mail:view", "auth:mail:test", "auth:sessions:revoke"),
    "cops-admin" = "*",
    "root" = "*",
    "pioneer-users" = c("cluster:pioneer:view"),
    "pioneer-operators" = c("cluster:pioneer:view", "cluster:pioneer:operate"),
    "markov3-users" = c("cluster:markov3:view"),
    "markov3-operators" = c("cluster:markov3:view", "cluster:markov3:operate")
  )
}

#' Load permission mapping from config/permissions.yml or use defaults.
cops_permission_map <- function() {
  path <- file.path("config", "permissions.yml")
  if (file.exists(path)) {
    return(cops_app_cache_file("permissions_map", path, function(p) {
      tryCatch({
        cfg <- config::get(file = p)
        if (!is.null(cfg$permissions)) return(cfg$permissions)
      }, error = function(e) {
        warning("Failed to load config/permissions.yml: ", conditionMessage(e))
      })
      cops_default_permission_map()
    }))
  }
  cops_default_permission_map()
}

#' Resolve a user's capabilities from their Linux groups.
#' Returns a sorted vector of unique capability strings.
#' Return the configured per-user superusers (always "*").
cops_superusers <- function() {
  env <- Sys.getenv("COPS_SUPERUSERS",
                    if (exists("cops_site")) cops_site()$superusers else "")
  cfg <- cops_auth_cfg("permissions", "superusers") %||% character(0)
  c(
    unlist(strsplit(env, "[,[:space:]]+"), use.names = FALSE),
    as.character(cfg)
  )
}

cops_user_capabilities <- function(username) {
  u <- cops_normalise_username(username)
  if (is.null(u)) return(character(0))

  # Per-user superuser override
  if (u %in% cops_superusers()) return("*")

  groups <- cops_get_server_groups(u)
  if (length(groups) == 0) return(character(0))

  pmap <- cops_permission_map()
  caps <- character(0)

  for (g in groups) {
    if (g %in% names(pmap)) {
      entry <- pmap[[g]]
      if (length(entry) == 1 && as.character(entry) == "*") {
        return("*")
      }
      caps <- c(caps, as.character(entry))
    }
  }

  sort(unique(caps))
}

#' Check whether a user has a specific capability.
#' Always FALSE if BANNED (caller should check access state first).
cops_user_has_capability <- function(username, capability) {
  u <- cops_normalise_username(username)
  if (is.null(u)) return(FALSE)
  if (!identical(tryCatch(cops_user_access_state(u, ensure = FALSE),
                          error = function(e) "DENIED"), "ALLOWED")) return(FALSE)
  if (!isTRUE(tryCatch(cops_server_user_exists(u), error = function(e) FALSE))) return(FALSE)
  if (!isTRUE(tryCatch(cops_totp_is_enrolled(u), error = function(e) FALSE))) return(FALSE)
  caps <- cops_user_capabilities(u)
  if (length(caps) == 1 && caps == "*") return(TRUE)
  capability %in% caps
}

#' Backward-compatible role-to-capability shim for existing cops_guard calls.
cops_role_capabilities <- function(role) {
  switch(tolower(role),
    "admin" = "*",
    "operator" = c("dashboard:view", "racks:view", "nodes:view",
                   "sensors:view", "inventory:view", "jobs:view",
                   "node:drain", "node:resume", "collection:run"),
    c("dashboard:view", "racks:view", "nodes:view",
      "sensors:view", "inventory:view")
  )
}

#' Check if a user is authorized for a capability, including admin fallback.
cops_authorize <- function(username, capability) {
  caps <- cops_user_capabilities(username)
  if (length(caps) == 1 && caps == "*") return(TRUE)
  if (length(capability) == 1) return(capability %in% caps)
  any(capability %in% caps)
}

#' Return the complete set of known COPS capability strings.
#' Derived from the default permission map, the config file mapping, and
#' the role capability shim so the permission editor always stays in sync.
cops_all_capabilities <- function() {
  pmap <- cops_permission_map()
  vals <- unlist(pmap, use.names = FALSE)
  vals <- as.character(vals)
  vals <- vals[vals != "*"]
  role_caps <- c(cops_role_capabilities("admin"), cops_role_capabilities("operator"))
  all <- sort(unique(c(vals, role_caps)))
  all[nzchar(all) & all != "*"]
}

#' List per-user COPS application capabilities persisted in the auth DB.
cops_user_extra_capabilities <- function(username, con = NULL) {
  u <- cops_normalise_username(username)
  if (is.null(u)) return(character(0))
  close_con <- is.null(con)
  con <- if (close_con) cops_auth_db() else con
  on.exit(if (close_con) cops_auth_db_close(con), add = TRUE)

  rows <- DBI::dbGetQuery(con,
    "SELECT capability FROM user_capabilities WHERE username = :u ORDER BY capability",
    list(u = u))
  if (nrow(rows) == 0) return(character(0))
  as.character(rows$capability)
}

#' Return all effective capabilities for a user: Linux group-derived
#' capabilities plus application-level per-user capabilities.
cops_user_capabilities <- function(username) {
  u <- cops_normalise_username(username)
  if (is.null(u)) return(character(0))

  # Per-user superuser override
  if (u %in% cops_superusers()) return("*")

  groups <- cops_get_server_groups(u)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  extra <- cops_user_extra_capabilities(u, con)

  if (length(groups) == 0) return(extra)

  pmap <- cops_permission_map()
  caps <- character(0)

  for (g in groups) {
    if (g %in% names(pmap)) {
      entry <- pmap[[g]]
      if (length(entry) == 1 && as.character(entry) == "*") {
        return("*")
      }
      caps <- c(caps, as.character(entry))
    }
  }

  sort(unique(c(caps, extra)))
}

#' Set the per-user COPS application capabilities.
#' Replaces the existing extra capabilities for the user with the supplied
#' vector. Requires auth:users:manage capability to be enforced by the caller.
cops_user_capabilities_set <- function(username, capabilities, actor = "", reason = "") {
  u <- cops_normalise_username(username)
  if (is.null(u)) stop("Invalid username")
  if (!cops_server_user_exists(u)) stop("Linux user does not exist")

  capabilities <- as.character(capabilities)
  capabilities <- unique(trimws(capabilities[nzchar(capabilities)]))
  delegable <- cops_all_capabilities()
  invalid <- setdiff(capabilities, delegable)
  if (length(invalid)) {
    stop("Capability is not delegable: ", paste(invalid, collapse = ", "))
  }
  actor_name <- cops_normalise_username(actor)
  if (!is.null(actor_name)) {
    actor_caps <- cops_user_capabilities(actor_name)
    actor_is_admin <- length(actor_caps) == 1L && identical(actor_caps, "*")
    if (!actor_is_admin && any(!capabilities %in% actor_caps)) {
      stop("Cannot delegate a capability the actor does not possess")
    }
  }

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  DBI::dbBegin(con)
  tryCatch({
    DBI::dbExecute(con, "DELETE FROM user_capabilities WHERE username = :u", list(u = u))

    now <- cops_ts()

    if (length(capabilities) > 0) {
      for (cap in capabilities) {
        DBI::dbExecute(con,
          "INSERT INTO user_capabilities (username, capability, granted_at, granted_by, reason)
           VALUES (:u, :c, :t, :a, :r)",
          list(u = u, c = cap, t = now, a = actor, r = reason))
      }
    }

    DBI::dbCommit(con)
  }, error = function(e) {
    DBI::dbRollback(con)
    stop(e)
  })

  cops_auth_audit_log("USER_PERMISSIONS_UPDATED", actor = actor, target_user = u,
                      result = paste(capabilities, collapse = ","),
                      reason = reason,
                      metadata = list(capabilities = capabilities))
  invisible(TRUE)
}

#' List all per-user capability grants with optional username filter.
cops_user_capabilities_list <- function(query = "", limit = 200L) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  sql <- "SELECT * FROM user_capabilities"
  params <- list()
  if (nzchar(query)) {
    sql <- paste(sql, "WHERE username LIKE :q OR capability LIKE :q")
    params$q <- paste0("%", tolower(query), "%")
  }
  sql <- paste(sql, "ORDER BY username, capability LIMIT :lim")
  params$lim <- as.integer(limit)
  DBI::dbGetQuery(con, sql, params)
}
