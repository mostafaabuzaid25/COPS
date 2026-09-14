# R/api/routes_bmc.R — BMC/IPMI and SEL routes.

cops_api_bmc_power <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cmd <- as.character(params$cmd)[1L]
  cops_svc_bmc_power(node, cmd, actor)
}

cops_api_bmc_status <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$bmc.read)) {
    return(cops_error("forbidden", "Permission denied: bmc.read"))
  }
  cops_svc_bmc_status(node, actor)
}

cops_api_sel_read <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$sel.read)) {
    return(cops_error("forbidden", "Permission denied: sel.read"))
  }
  cops_svc_sel_read(node, use_cache = isTRUE(params$use_cache))
}

cops_api_sel_clear <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_svc_sel_clear(node, actor)
}
