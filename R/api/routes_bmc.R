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
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$sel.clear)) {
    return(cops_error("forbidden", "Permission denied: sel.clear"))
  }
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

cops_api_oob_bmc_web <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_oob_bmc_web_url(node, actor = actor)
}

cops_api_oob_vnc <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_oob_vnc_console(node, actor = actor)
}

# Deprecated aliases kept for out-of-tree clients of the old route names.
# oob.kvm resolves the SAME VNC configuration — never a bmc_web session.
cops_api_oob_kvm <- cops_api_oob_vnc
cops_api_oob_idrac <- cops_api_oob_bmc_web

# --- BMC credential-profile administration -----------------------------------
# Write-only secret handling: list/bind routes never return passwords; the
# service enforces bmc.creds.manage, atomic 0600 writes, and audit events.

cops_api_bmc_creds_list <- function(params, actor) {
  cops_bmc_creds_list(actor)
}

cops_api_bmc_creds_upsert <- function(params, actor) {
  cops_bmc_creds_upsert(actor,
    id = params$id, username = params$username,
    password = params$password,
    vendor_hint = params$vendor_hint,
    enabled = isTRUE(params$enabled),
    vnc_enabled = isTRUE(params$vnc_enabled),
    vnc_port = params$vnc_port,
    vnc_password = params$vnc_password)
}

cops_api_bmc_creds_remove <- function(params, actor) {
  cops_bmc_creds_remove(actor, id = params$id)
}

cops_api_bmc_creds_bind <- function(params, actor) {
  cops_bmc_creds_bind(actor, asset = params$asset,
                      profile_id = params$profile_id)
}

cops_api_bmc_creds_test <- function(params, actor) {
  cops_bmc_creds_test(actor, asset = params$asset)
}

#' Read-only VNC probe for the bound profile — TCP reachability (and RFB
#' banner when visible) against the configured VNC port.  Never sends
#' keyboard/mouse input and never returns the VNC secret.
cops_api_bmc_creds_test_vnc <- function(params, actor) {
  cops_bmc_creds_test_vnc(actor, asset = params$asset)
}
