# R/api/routes_identity.R — Identity Resolver routes.

cops_route_identity_resolve <- function(params, actor) {
  name <- as.character(params$name %||% params$node)[1L]
  if (!nzchar(name)) return(cops_error("invalid_request", "name required"))
  cops_svc_identity_resolve(name, actor)
}

cops_route_identity_refresh <- function(params, actor) {
  cops_svc_identity_refresh(actor)
}

cops_route_identity_conflicts <- function(params, actor) {
  cops_svc_identity_conflicts(
    status = if (nzchar(as.character(params$status)[1L]))
      as.character(params$status)[1L] else NULL, actor)
}

cops_route_identity_conflict_resolve <- function(params, actor) {
  id <- suppressWarnings(as.integer(params$id)[1L])
  if (is.na(id)) return(cops_error("invalid_request", "conflict id required"))
  resolution <- as.character(params$resolution)[1L]
  if (!resolution %in% c("accept_discovered", "keep_configured", "dismiss")) {
    return(cops_error("invalid_request", "bad resolution"))
  }
  cops_svc_identity_conflict_resolve(id, resolution, actor)
}

cops_route_identity_compat <- function(params, actor) {
  cops_svc_identity_compat_report(actor)
}
