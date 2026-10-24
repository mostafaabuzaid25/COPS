# R/services/bmc_service.R — node hardware administrative API service layer.
#
# All hardware access goes through the Target Agent API (in-band
# `ipmitool -I open` on the node itself).  The management host holds no
# BMC transport; "bmc.*" names below are permission/route labels kept for
# API compatibility — the capabilities they gate are agent-served.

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

# SEL service functions live in R/services/sel_service.R — the earlier
# shadowing stubs here were removed so a source-order change can never
# silently degrade the read/clear contract (validation, OOB fallback,
# publish).
