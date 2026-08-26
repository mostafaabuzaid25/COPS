# =============================================================================
# auth_permissions.R — Linux group to COPS capability mapping
# =============================================================================

library(DBI)

# Ensure safe app cache helpers are available when this module is loaded
# outside of the full Shiny source order (e.g. tests or direct source).
if (!exists("cops_app_cache_file", mode = "function")) {
  cache_path <- if (file.exists("R/cache.R")) "R/cache.R" else file.path("..", "R", "cache.R")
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
    "cops-power" = c("bmc:view", "bmc:power", "sol:view"),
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
  caps <- cops_user_capabilities(username)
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
