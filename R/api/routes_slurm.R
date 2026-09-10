# R/api/routes_slurm.R — Slurm status and admin routes.

cops_route_slurm_status <- function(params, actor) {
  cluster <- as.character(params$cluster)[1L]
  if (!nzchar(cluster)) return(cops_error("invalid_request", "Missing cluster"))
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$slurm.read)) {
    return(cops_error("forbidden", "Permission denied: slurm.read"))
  }
  cops_svc_slurm_status(cluster)
}

cops_route_slurm_drain <- function(params, actor) {
  cluster <- as.character(params$cluster)[1L]
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  reason <- as.character(params$reason)[1L]
  cops_svc_slurm_drain(cluster, node, reason, actor)
}

cops_route_slurm_resume <- function(params, actor) {
  cluster <- as.character(params$cluster)[1L]
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_svc_slurm_resume(cluster, node, actor)
}
