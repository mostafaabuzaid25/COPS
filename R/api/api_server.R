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
    "console.paste"       = cops_api_console_paste(params, actor, session),
    # OOB control plane (FreeIPMI provider) — explicit operator actions only.
    "oob.capabilities"    = cops_api_oob_capabilities(params, actor),
    "oob.power"           = cops_api_oob_power(params, actor),
    "oob.status"          = cops_api_oob_status(params, actor),
    "oob.sel"             = cops_api_oob_sel(params, actor),
    "oob.sel_clear"       = cops_api_oob_sel_clear(params, actor),
    "oob.sol_deactivate"  = cops_api_oob_sol_deactivate(params, actor),
    # BMC credential-profile administration (write-only secrets).
    "bmc.creds.list"      = cops_api_bmc_creds_list(params, actor),
    "bmc.creds.upsert"    = cops_api_bmc_creds_upsert(params, actor),
    "bmc.creds.remove"    = cops_api_bmc_creds_remove(params, actor),
    "bmc.creds.bind"      = cops_api_bmc_creds_bind(params, actor),
    "bmc.creds.test"      = cops_api_bmc_creds_test(params, actor),
    "bmc.creds.test_vnc"  = cops_api_bmc_creds_test_vnc(params, actor),
    "oob.bmc_web"         = cops_api_oob_bmc_web(params, actor),
    "oob.vnc"             = cops_api_oob_vnc(params, actor),
    "oob.kvm"             = cops_api_oob_kvm(params, actor),
    "oob.idrac"           = cops_api_oob_idrac(params, actor),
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
    "agents.update_preview"  = cops_route_agents_update_preview(params, actor),
    "agents.update_status"   = cops_route_agents_update_status(params, actor),
    "agents.update_retry"    = cops_route_agents_update_retry(params, actor),
    "agents.set_profile"     = cops_route_agents_set_profile(params, actor),
    "releases.register"      = cops_route_release_register(params, actor),
    "releases.rollout"       = cops_route_release_rollout(params, actor),
    "agents.rollout_pause"   = cops_route_agents_rollout_pause(params, actor),
    # Login-node workload console + policy (Phase 5a)
    "workloads.overview"        = cops_route_workloads_overview(params, actor),
    "workloads.nodes"           = cops_route_workloads_nodes(params, actor),
    "workloads.users"           = cops_route_workloads_users(params, actor),
    "workloads.processes"       = cops_route_workloads_processes(params, actor),
    "workloads.findings"        = cops_route_workloads_findings(params, actor),
    "workloads.finding"         = cops_route_workloads_finding(params, actor),
    "workloads.trend"           = cops_route_workloads_trend(params, actor),
    "workloads.policies"        = cops_route_workloads_policies(params, actor),
    "workloads.policies_save"   = cops_route_workloads_policies_save(params, actor),
    "workloads.finding_ack"     = cops_route_workloads_finding_ack(params, actor),
    "workloads.finding_suppress" = cops_route_workloads_finding_suppress(params, actor),
    "workloads.finding_unsuppress" = cops_route_workloads_finding_unsuppress(params, actor),
    "users.list"               = cops_route_users_list(params, actor),
    "users.get"                = cops_route_users_get(params, actor),
    "users.sync"               = cops_route_users_sync(params, actor),
    "users.verify_email"       = cops_route_users_verify_email(params, actor),
    "users.credit_reset"       = cops_route_users_credit_reset(params, actor),
    "incidents.list"           = cops_route_incidents_list(params, actor),
    "incidents.from_finding"   = cops_route_incidents_from_finding(params, actor),
    "incidents.confirm"        = cops_route_incidents_confirm(params, actor),
    "incidents.overturn"       = cops_route_incidents_overturn(params, actor),
    "incidents.resolve"        = cops_route_incidents_resolve(params, actor),
    "warnings.templates"       = cops_route_warn_templates(params, actor),
    "warnings.template_save"   = cops_route_warn_template_save(params, actor),
    "warnings.preview"         = cops_route_warn_preview(params, actor),
    "warnings.send"            = cops_route_warn_send(params, actor),
    "warnings.resend"          = cops_route_warn_resend(params, actor),
    "warnings.deliveries"      = cops_route_warn_deliveries(params, actor),
    "identity.resolve"       = cops_route_identity_resolve(params, actor),
    "identity.refresh"       = cops_route_identity_refresh(params, actor),
    "migration.report"       = cops_route_migration_report(params, actor),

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
