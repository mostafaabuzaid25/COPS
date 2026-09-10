# R/auth/permissions.R — canonical permission definitions for the API-first
# COPS architecture.
#
# UI authorization and API authorization are independent.  Every sensitive
# API endpoint checks the authenticated user's role/permissions using these
# constants, regardless of what the UI happens to render.

COPS_PERMISSIONS <- list(
  node.read       = "node.read",
  metrics.read    = "metrics.read",
  hardware.read   = "hardware.read",
  slurm.read      = "slurm.read",
  slurm.admin     = "slurm.admin",
  bmc.read        = "bmc.read",
  bmc.control     = "bmc.control",
  sel.read        = "sel.read",
  sel.clear       = "sel.clear",
  console.open    = "console.open",
  reports.read    = "reports.read",
  alerts.manage   = "alerts.manage",
  config.admin    = "config.admin",
  monitoring.read = "monitoring.read",
  network.read    = "network.read",
  lifecycle.read  = "lifecycle.read"
)

# Default role-to-permission map.  Site-specific auth (LDAP/AD/Keycloak) may
# override these via cops_site()$role_permissions.
COPS_ROLE_PERMISSIONS <- list(
  admin = names(COPS_PERMISSIONS),
  operator = c("node.read", "metrics.read", "hardware.read", "slurm.read",
               "bmc.read", "sel.read", "console.open", "reports.read",
               "alerts.manage", "monitoring.read", "network.read", "lifecycle.read"),
  viewer = c("node.read", "metrics.read", "hardware.read", "slurm.read",
             "bmc.read", "sel.read", "reports.read", "monitoring.read",
             "network.read", "lifecycle.read")
)

#' Return the permissions granted to a role.
cops_role_permissions <- function(role) {
  role <- tolower(as.character(role)[1L])
  perms <- COPS_ROLE_PERMISSIONS[[role]]
  if (is.null(perms)) perms <- COPS_ROLE_PERMISSIONS$viewer
  perms
}

#' Check whether an actor has a permission.
#'
#' @param actor   authenticated username
#' @param perm    one of the COPS_PERMISSIONS values
#' @param roles   optional explicit roles vector for the actor
#' @return logical
cops_is_permitted <- function(actor, perm, roles = NULL) {
  if (is.null(actor) || !nzchar(as.character(actor)[1L])) return(FALSE)
  perm <- as.character(perm)[1L]
  if (is.null(roles) && exists("cops_user_roles", mode = "function")) {
    roles <- tryCatch(cops_user_roles(actor), error = function(e) NULL)
  }
  if (is.null(roles) || length(roles) == 0L) roles <- "viewer"
  granted <- unique(unlist(lapply(roles, cops_role_permissions)))
  isTRUE(perm %in% granted)
}
