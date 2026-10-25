# R/services/bmc_service.R — node hardware administrative API service layer.
#
# All BMC access goes through the management-side FreeIPMI OOB plane —
# `cops_ipmi_power` → `cops_oob_exec` → `ipmipower` over remote IPMI 2.0
# LAN to each asset's bound BMC.  The agent carries no IPMI path;
# "bmc.*" names below are the permission/route labels for that plane.

cops_svc_bmc_power <- function(node, cmd, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$bmc.control)) {
    cops_audit_api_action(actor, node, "bmc.power", "api/v1/nodes/{n}/power", "denied")
    return(list(ok = FALSE, output = "Permission denied: bmc.control required"))
  }
  res <- cops_ipmi_power(node, cmd, actor = actor)
  cops_audit_api_action(actor, node, "bmc.power", "api/v1/nodes/{n}/power", if (res$ok) "ok" else "error", res$output)
  res
}

cops_svc_bmc_status <- function(node, actor = NULL) {
  # `skip_auth` is honored by cops_ipmi_power ONLY for read-only "stat" and
  # only reachable here after the route authorized bmc.read.  When an actor
  # is passed we re-verify anyway — defense in depth against future callers
  # that skip the route boundary.
  if (!is.null(actor) &&
      !cops_is_permitted(actor, COPS_PERMISSIONS$bmc.read)) {
    cops_audit_api_action(actor, node, "bmc.status",
                          "api/v1/nodes/{n}/power/status", "denied")
    return(list(ok = FALSE, output = "Permission denied: bmc.read required"))
  }
  cops_ipmi_power(node, "stat", skip_auth = TRUE)
}

cops_svc_sel_read <- function(node, use_cache = TRUE) {
  cops_collect_sel(node, use_cache = use_cache)
}

cops_svc_sel_clear <- function(node, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$sel.clear)) {
    cops_audit_api_action(actor, node, "sel.clear", "api/v1/nodes/{n}/sel/clear", "denied")
    return(list(ok = FALSE, output = "Permission denied: sel.clear required"))
  }
  res <- cops_collect_sel_clear(node)
  cops_audit_api_action(actor, node, "sel.clear", "api/v1/nodes/{n}/sel/clear", if (isTRUE(res$ok)) "ok" else "error", res$output)
  res
}
