# R/services/identity_service.R — Identity Resolver service layer.

#' Resolve a name to a canonical asset (all subsystems use this).
cops_svc_identity_resolve <- function(name, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$identity.read)) {
    return(cops_error("forbidden", "Permission denied: identity.read"))
  }
  res <- cops_resolve_asset(name)
  if (is.null(res)) return(cops_error("not_found", "unresolvable name"))
  list(ok = TRUE, data = res)
}

#' Trigger an identity refresh cycle (pull agent identities + slurm maps).
cops_svc_identity_refresh <- function(actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$identity.manage)) {
    return(cops_error("forbidden", "Permission denied: identity.manage"))
  }
  agents <- tryCatch(cops_identity_refresh_agents(
    token = cops_exporter_token()), error = function(e) 0L)
  maps <- tryCatch(cops_identity_refresh_slurm_maps(
    token = cops_exporter_token()), error = function(e) 0L)
  list(ok = TRUE, data = list(agents_refreshed = agents,
                              slurm_maps = maps))
}

#' List identity conflicts.
cops_svc_identity_conflicts <- function(status = NULL, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$identity.read)) {
    return(cops_error("forbidden", "Permission denied: identity.read"))
  }
  list(ok = TRUE, data = list(
    conflicts = cops_identity_conflicts_list(status = status)))
}

#' Resolve an identity conflict.
cops_svc_identity_conflict_resolve <- function(id, resolution, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$identity.manage)) {
    return(cops_error("forbidden", "Permission denied: identity.manage"))
  }
  ok <- cops_identity_conflict_resolve(as.integer(id), resolution, actor)
  if (!ok) return(cops_error("not_found", "unknown conflict id"))
  tryCatch(cops_audit_api_action(actor, as.character(id),
                                 "identity.conflict_resolve",
                                 "identity.conflicts", "ok", resolution),
           error = function(e) NULL)
  list(ok = TRUE, data = list(resolved = TRUE))
}

#' Compatibility-fallback telemetry: which naming-convention transforms
#' still fire.  Drives the phase-18 removal decision.
cops_svc_identity_compat_report <- function(actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$identity.read)) {
    return(cops_error("forbidden", "Permission denied: identity.read"))
  }
  list(ok = TRUE, data = list(fallbacks = cops_registry_compat_report()))
}
