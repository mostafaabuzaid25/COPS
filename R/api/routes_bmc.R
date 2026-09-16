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

# --- OOB control plane (CopsOobProvider / LANplus) ---------------------------
# Explicit operator actions only — each handler re-checks its own oob.*
# permission inside the provider.  None of these feed the telemetry plane.

cops_api_oob_capabilities <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$oob.view)) {
    return(cops_error("forbidden", "Permission denied: oob.view"))
  }
  list(ok = TRUE,
       data = cops_oob_capabilities(node, actor = actor) %||%
         list(provider = "lanplus", available = FALSE, caps = character(0)))
}

cops_api_oob_power <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cmd <- as.character(params$cmd)[1L]
  # The guarded path re-runs the maintenance interlock (drain, zero jobs,
  # fresh evidence) with the OOB transport substitution.
  res <- cops_oob_power_guarded(node, cmd, actor = actor)
  if (!isTRUE(res$ok)) {
    return(cops_error(cops_or_dash(res$state, "ipmi_command_failed"),
                      cops_or_dash(res$output, "OOB power action failed")))
  }
  res
}

cops_api_oob_status <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  res <- cops_oob_power(node, "status", actor = actor)
  if (!isTRUE(res$ok)) {
    return(cops_error(cops_or_dash(res$error$status, "ipmi_command_failed"),
                      cops_or_dash(res$error$message, "OOB status failed")))
  }
  list(ok = TRUE, data = res$data)
}

cops_api_oob_sel <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_oob_sel_list(node, actor = actor)
}

cops_api_oob_sel_clear <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_oob_sel_clear(node, actor = actor)
}

cops_api_oob_sol_deactivate <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_oob_sol_deactivate(node, actor = actor)
}

cops_api_oob_idrac <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_oob_idrac_url(node, actor = actor)
}

cops_api_oob_kvm <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_oob_kvm_info(node, actor = actor)
}
