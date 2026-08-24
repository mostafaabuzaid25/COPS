# =============================================================================
# auth_permissions.R — Linux group to COPS capability mapping
# =============================================================================

library(DBI)

#' Default permission mapping. Admins can override via config/permissions.yml.
ksl_default_permission_map <- function() {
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
<<<<<<< HEAD
    "root" = "*",
=======
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
    "pioneer-users" = c("cluster:pioneer:view"),
    "pioneer-operators" = c("cluster:pioneer:view", "cluster:pioneer:operate"),
    "markov3-users" = c("cluster:markov3:view"),
    "markov3-operators" = c("cluster:markov3:view", "cluster:markov3:operate")
  )
}

#' Load permission mapping from config/permissions.yml or use defaults.
ksl_permission_map <- function() {
  path <- file.path("config", "permissions.yml")
  if (file.exists(path)) {
    tryCatch({
      cfg <- config::get(file = path)
      if (!is.null(cfg$permissions)) return(cfg$permissions)
    }, error = function(e) {
      warning("Failed to load config/permissions.yml: ", conditionMessage(e))
    })
  }
  ksl_default_permission_map()
}

#' Resolve a user's capabilities from their Linux groups.
#' Returns a sorted vector of unique capability strings.
<<<<<<< HEAD
#' Return the configured per-user superusers (always "*").
ksl_superusers <- function() {
  env <- Sys.getenv("COPS_SUPERUSERS", "")
  cfg <- ksl_auth_cfg("permissions", "superusers") %||% character(0)
  c(
    unlist(strsplit(env, "[,[:space:]]+"), use.names = FALSE),
    as.character(cfg)
  )
}

ksl_user_capabilities <- function(username) {
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(character(0))

  # Per-user superuser override
  if (u %in% ksl_superusers()) return("*")

  groups <- ksl_get_server_groups(u)
=======
ksl_user_capabilities <- function(username) {
  groups <- ksl_get_server_groups(username)
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  if (length(groups) == 0) return(character(0))

  pmap <- ksl_permission_map()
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
ksl_user_has_capability <- function(username, capability) {
  caps <- ksl_user_capabilities(username)
  if (length(caps) == 1 && caps == "*") return(TRUE)
  capability %in% caps
}

#' Backward-compatible role-to-capability shim for existing ksl_guard calls.
ksl_role_capabilities <- function(role) {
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
ksl_authorize <- function(username, capability) {
  caps <- ksl_user_capabilities(username)
  if (length(caps) == 1 && caps == "*") return(TRUE)
  if (length(capability) == 1) return(capability %in% caps)
  any(capability %in% caps)
}
