# R/api/routes_identity.R — Identity Resolver routes.

cops_route_identity_resolve <- function(params, actor) {
  name <- as.character(params$name %||% params$node)[1L]
  if (!nzchar(name)) return(cops_error("invalid_request", "name required"))
  cops_svc_identity_resolve(name, actor)
}

cops_route_identity_refresh <- function(params, actor) {
  cops_svc_identity_refresh(actor)
}

