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

# SEL read/clear routes resolve cops_svc_sel_read / cops_svc_sel_clear from
# R/services/sel_service.R directly — the unified OOB-only service enforces
# its own oob.sel.* permissions, journals, and audits.  No wrapper here:
# a second definition would silently shadow the service by load order.
