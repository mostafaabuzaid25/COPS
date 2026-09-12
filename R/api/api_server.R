# R/api/api_server.R — COPS internal API router.
#
# Routes incoming internal API requests to the appropriate service layer.
# This file is the single entry point for the COPS API; the Shiny frontend
# calls functions in this module instead of running commands directly.

cops_api_dispatch <- function(endpoint, params = list(), actor = "", session = "") {
  switch(endpoint,
    "nodes.list"          = cops_api_nodes_list(params),
    "nodes.status"        = cops_api_node_status(params, actor),
    "metrics.read"        = cops_api_metrics(params, actor),
    "slurm.status"        = cops_route_slurm_status(params, actor),
    "slurm.drain"         = cops_route_slurm_drain(params, actor),
    "slurm.resume"        = cops_route_slurm_resume(params, actor),
    "bmc.power"           = cops_api_bmc_power(params, actor),
    "bmc.status"          = cops_api_bmc_status(params, actor),
    "sel.read"            = cops_api_sel_read(params, actor),
    "sel.clear"           = cops_api_sel_clear(params, actor),
    "console.open"        = cops_api_console_open(params, actor, session),
    "console.close"       = cops_api_console_close(params, actor),
    "monitoring.status"   = cops_api_monitoring_status(params, actor),
    "monitoring.test"     = cops_api_monitoring_test(params, actor),
    # Target Agent platform
    "agents.list"            = cops_route_agents_list(params, actor),
    "agents.get"             = cops_route_agents_get(params, actor),
    "agents.enroll"          = cops_route_agents_enroll(params, actor),
    "agents.heartbeat"       = cops_route_agents_heartbeat(params, actor),
    "agents.enroll_csr"      = cops_route_agents_enroll_csr(params, actor),
    "agents.user_activity"   = cops_route_agents_user_activity(params, actor),
    "agents.update"          = cops_route_agents_update(params, actor),
    "agents.update_status"   = cops_route_agents_update_status(params, actor),
    "agents.set_profile"     = cops_route_agents_set_profile(params, actor),
    "releases.register"      = cops_route_release_register(params, actor),
    "releases.rollout"       = cops_route_release_rollout(params, actor),
    "identity.resolve"       = cops_route_identity_resolve(params, actor),
    "identity.refresh"       = cops_route_identity_refresh(params, actor),
    "identity.conflicts"     = cops_route_identity_conflicts(params, actor),
    "identity.conflict_resolve" = cops_route_identity_conflict_resolve(params, actor),
    "identity.compat"        = cops_route_identity_compat(params, actor),
    "host.action_confirm"    = cops_route_host_action_confirm(params, actor),
    "host.action"            = cops_route_host_action(params, actor),
    "vm.list"                = cops_route_vm_list(params, actor),
    "vm.action"              = cops_route_vm_action(params, actor),
    list(ok = FALSE, error = list(status = "not_found", message = paste("Unknown endpoint:", endpoint)))
  )
}

cops_api_nodes_list <- function(params) {
  racks <- tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks)) return(cops_error("not_configured", "No inventory"))
  hosts <- if ("hostname" %in% names(racks)) racks$hostname else character(0)
  list(ok = TRUE, data = list(nodes = as.character(hosts)), error = NULL)
}
