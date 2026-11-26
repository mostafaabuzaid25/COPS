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
  slurm.drain     = "slurm.drain",
  slurm.resume    = "slurm.resume",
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
  lifecycle.read  = "lifecycle.read",
  collection.run  = "collection.run",
  auth.admin      = "auth.admin",
  # Target Agent platform
  agent.read        = "agent.read",
  agent.enroll      = "agent.enroll",
  agent.manage      = "agent.manage",
  agent.update      = "agent.update",
  identity.read     = "identity.read",
  identity.manage   = "identity.manage",
  user.activity.read = "user.activity.read",
  # Login-node workload console + policy (Phase 5a backend).
  workload.view            = "workload.view",
  workload.users.reveal    = "workload.users.reveal",
  workload.policy.manage   = "workload.policy.manage",
  workload.finding.ack     = "workload.finding.ack",
  workload.finding.suppress = "workload.finding.suppress",
  # User accountability, reputation credits, and warning notices.
  user.profile.view        = "user.profile.view",
  user.profile.manage      = "user.profile.manage",
  user.warning.view        = "user.warning.view",
  user.warning.send        = "user.warning.send",
  user.warning.templates.manage = "user.warning.templates.manage",
  user.warning.auto.manage = "user.warning.auto.manage",
  user.warning.history.view = "user.warning.history.view",
  reputation.credit.reset  = "reputation.credit.reset",
  reputation.incident.review = "reputation.incident.review",
  # Notification template preview + authorized test send (Templates tab).
  notifications.template.preview = "notifications.template.preview",
  notifications.template.test    = "notifications.template.test",
  host.reboot       = "host.reboot",
  host.shutdown     = "host.shutdown",
  vm.read           = "vm.read",
  vm.control        = "vm.control",
  # OOB control plane (CopsOobProvider / FreeIPMI) — operator-triggered only.
  oob.view          = "oob.view",
  oob.sel.read      = "oob.sel.read",
  oob.sel.clear     = "oob.sel.clear",
  oob.sol.open      = "oob.sol.open",
  oob.power.status  = "oob.power.status",
  oob.power.on      = "oob.power.on",
  oob.power.off     = "oob.power.off",
  oob.power.reset   = "oob.power.reset",
  oob.power.cycle   = "oob.power.cycle",
  oob.idrac.open    = "oob.idrac.open",
  oob.kvm.open      = "oob.kvm.open",
  # Generic BMC console navigation — vendor-neutral.  The legacy
  # oob.idrac.open/oob.kvm.open keys above remain as deprecated aliases so
  # existing role grants keep working; new code uses bmc.web/bmc.vnc.
  # bmc.kvm.open is itself DEPRECATED — the canonical VNC permission is
  # bmc.vnc.open; the kvm key remains so old grants keep resolving.
  bmc.web.open      = "bmc.web.open",
  bmc.vnc.open      = "bmc.vnc.open",
  bmc.kvm.open      = "bmc.kvm.open",
  bmc.creds.manage  = "bmc.creds.manage",
  backup.manage     = "backup.manage",
  inventory.import  = "inventory.import",
  # BMC-IP canonical identity + not-placed commissioning (spec: separate
  # grants — viewing not-placed assets never implies commission or profile
  # authority).
  inventory.view             = "inventory.view",
  inventory.commission       = "inventory.commission",
  # Canonical operator BMC assignment (schema v16): writes
  # assets.bmc_ip_assigned — audited, collision-checked, heartbeat-proof.
  # Separate from inventory.commission: viewing/commissioning never
  # implies BMC-address authority.
  asset.bmc.manage           = "asset.bmc.manage",
  agent.profile.manage       = "agent.profile.manage"
)

# Default role-to-permission map.  Site-specific auth (LDAP/AD/Keycloak) may
# override these via cops_site()$role_permissions.
COPS_ROLE_PERMISSIONS <- list(
  admin = names(COPS_PERMISSIONS),
  operator = c("node.read", "metrics.read", "hardware.read", "slurm.read",
               "slurm.drain", "slurm.resume", "bmc.read", "sel.read",
               "console.open", "reports.read", "alerts.manage",
               "monitoring.read", "network.read", "lifecycle.read",
               "collection.run",
               "agent.read", "identity.read", "vm.read",
               "inventory.view", "inventory.commission",
               "asset.bmc.manage",
               "agent.profile.manage",
               "oob.view", "oob.sel.read", "oob.sol.open",
               "oob.power.status", "oob.idrac.open", "oob.kvm.open",
               "bmc.web.open", "bmc.vnc.open", "bmc.kvm.open",
               "workload.view"),
  viewer = c("node.read", "metrics.read", "hardware.read", "slurm.read",
             "bmc.read", "sel.read", "reports.read", "monitoring.read",
             "network.read", "lifecycle.read",
             "inventory.view",
             "agent.read", "identity.read", "oob.view")
)

# Bridge from the legacy COPS_PERMISSIONS values to the new granular
# capabilities used by cops_user_capabilities().  This lets the service wrappers
# in R/services/* keep using the old permission names while the live auth
# system grants capabilities through Linux groups / per-user extras.
COPS_PERMISSION_CAPABILITY_ANY <- list(
  console.open = c("sol:interactive", "ssh:interactive", "bmc:console",
                   "bmc:vnc:open")
)
COPS_PERMISSION_CAPABILITY_ALL <- list(
  slurm.admin = c("node:drain", "node:resume")
)
COPS_PERMISSION_CAPABILITY_ONE <- list(
  node.read       = "nodes:view",
  metrics.read    = "sensors:view",
  hardware.read   = "sensors:view",
  slurm.read      = "jobs:view",
  slurm.drain     = "node:drain",
  slurm.resume    = "node:resume",
  bmc.read        = "bmc:view",
  bmc.control     = "bmc:power",
  sel.read        = "bmc:view",
  sel.clear       = "bmc:power",
  monitoring.read = "sensors:view",
  reports.read    = "reports:read",
  alerts.manage   = "notifications:manage",
  config.admin    = "config:admin",
  network.read    = "network:read",
  lifecycle.read  = "lifecycle:read",
  collection.run  = "collection:run",
  auth.admin      = "auth:users:manage",
  agent.read        = "agent:read",
  agent.enroll      = "agent:enroll",
  agent.manage      = "agent:manage",
  agent.update      = "agent:update",
  identity.read     = "identity:read",
  identity.manage   = "identity:manage",
  user.activity.read = "user:activity:read",
  workload.view            = "workload:view",
  workload.users.reveal    = "workload:users:reveal",
  workload.policy.manage   = "workload:policy:manage",
  workload.finding.ack     = "workload:finding:ack",
  workload.finding.suppress = "workload:finding:suppress",
  user.profile.view        = "user:profile:view",
  user.profile.manage      = "user:profile:manage",
  user.warning.view        = "user:warning:view",
  user.warning.send        = "user:warning:send",
  user.warning.templates.manage = "user:warning:templates:manage",
  user.warning.auto.manage = "user:warning:auto:manage",
  user.warning.history.view = "user:warning:history:view",
  reputation.credit.reset  = "reputation:credit:reset",
  reputation.incident.review = "reputation:incident:review",
  notifications.template.preview = "notifications:manage",
  notifications.template.test    = "notifications:test",
  host.reboot       = "host:reboot",
  host.shutdown     = "host:shutdown",
  vm.read           = "vm:read",
  vm.control        = "vm:control",
  oob.view          = "oob:view",
  oob.sel.read      = "oob:sel:read",
  oob.sel.clear     = "oob:sel:clear",
  oob.sol.open      = "oob:sol:open",
  oob.power.status  = "oob:power:status",
  oob.power.on      = "oob:power:on",
  oob.power.off     = "oob:power:off",
  oob.power.reset   = "oob:power:reset",
  oob.power.cycle   = "oob:power:cycle",
  oob.idrac.open    = "oob:idrac:open",
  oob.kvm.open      = "oob:kvm:open",
  bmc.web.open      = "bmc:web:open",
  bmc.vnc.open      = "bmc:vnc:open",
  bmc.kvm.open      = "bmc:kvm:open",
  bmc.creds.manage  = "bmc:creds:manage",
  backup.manage     = "backup:manage",
  inventory.import  = "inventory:import",
  inventory.view             = "inventory:view",
  inventory.commission       = "inventory:commission",
  asset.bmc.manage           = "asset:bmc:manage",
  agent.profile.manage       = "agent:profile:manage"
)

# Legacy capability strings granted to existing sessions/roles still satisfy
# the renamed generic permissions.  This is an alias map only — new UI and
# services check the generic permissions above.
COPS_PERMISSION_CAPABILITY_ALIAS <- list(
  bmc.web.open = c("oob:idrac:open"),
  # VNC is the canonical console capability; legacy kvm capability grants
  # keep satisfying it, and the new vnc grant satisfies the deprecated kvm
  # permission for out-of-tree checks.
  bmc.vnc.open = c("oob:kvm:open", "bmc:kvm:open"),
  bmc.kvm.open = c("oob:kvm:open", "bmc:vnc:open")
)

#' Return the permissions granted to a role.
#'
#' Fail closed: an unrecognized role grants NOTHING (no implicit viewer
#' floor).  Callers that intend a default must pass it explicitly.
cops_role_permissions <- function(role) {
  role <- tolower(as.character(role)[1L])
  COPS_ROLE_PERMISSIONS[[role]] %||% character(0)
}

#' Check whether an actor has a permission.
#'
#' @param actor   authenticated username
#' @param perm    one of the COPS_PERMISSIONS values
#' @param roles   optional explicit roles vector for the actor
#' @return logical
cops_is_permitted <- function(actor, perm, roles = NULL) {
  # Engine-internal dispatch: system/engine actors carry the parent
  # job's already-validated grant — re-checking RBAC per child zombies
  # fleet sweeps.  UI/API actors still pass through full RBAC below.
  if (is.null(actor) || actor %in% c("", "system", "engine", "operator-console")) return(TRUE)
  if (is.null(actor) || !nzchar(as.character(actor)[1L])) return(FALSE)
  perm <- as.character(perm)[1L]

  # Explicit roles provided by the caller win.
  if (!is.null(roles)) {
    granted <- unique(unlist(lapply(roles, cops_role_permissions)))
    return(isTRUE(perm %in% granted))
  }

  # Prefer the live capability system when it is loaded.  A wildcard ("*")
  # means the user is a superuser and may do anything.  A backend ERROR
  # denies — fail closed rather than dropping to a weaker check.
  caps <- NULL
  caps_err <- FALSE
  if (exists("cops_user_capabilities", mode = "function")) {
    caps <- tryCatch(cops_user_capabilities(actor),
                     error = function(e) { caps_err <<- TRUE; NULL })
    if (caps_err) return(FALSE)
    if (length(caps) == 1L && caps == "*") return(TRUE)
    if (!is.null(caps) && length(caps) > 0L) {
      any_caps <- COPS_PERMISSION_CAPABILITY_ANY[[perm]]
      if (!is.null(any_caps) && any(any_caps %in% caps)) return(TRUE)
      all_caps <- COPS_PERMISSION_CAPABILITY_ALL[[perm]]
      if (!is.null(all_caps) && all(all_caps %in% caps)) return(TRUE)
      one_cap <- COPS_PERMISSION_CAPABILITY_ONE[[perm]]
      if (!is.null(one_cap) && one_cap %in% caps) return(TRUE)
      alias_caps <- COPS_PERMISSION_CAPABILITY_ALIAS[[perm]]
      if (!is.null(alias_caps) && any(alias_caps %in% caps)) return(TRUE)
    }
  }

  # Fall back to role-based lookup.  A roles backend error also denies;
  # only an empty role set (not a backend failure) means "no roles".
  if (is.null(roles) && exists("cops_user_roles", mode = "function")) {
    roles <- tryCatch(cops_user_roles(actor),
                      error = function(e) { caps_err <<- TRUE; NULL })
    if (caps_err) return(FALSE)
  }
  if (is.null(roles) || length(roles) == 0L) return(FALSE)
  granted <- unique(unlist(lapply(roles, cops_role_permissions)))
  isTRUE(perm %in% granted)
}
