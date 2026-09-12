# R/services/slurm_service.R — Slurm administrative API service layer.
#
# All Slurm administrative actions go through this service.  The service calls
# the head node exporter HTTP API; it never runs scontrol/sinfo directly in
# a Shiny reactive or over SSH.

cops_svc_slurm_status <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- cops_agent_url_for_host(ep$host, "/api/v1/slurm/health", ep$port)
  tls <- cops_agent_tls()
  cops_curl_get_json(url, ca = tls$ca, cert = tls$cert, key = tls$key)
}

cops_svc_slurm_nodes <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- cops_agent_url_for_host(ep$host, "/api/v1/slurm/nodes", ep$port)
  tls <- cops_agent_tls()
  cops_curl_get_json(url, ca = tls$ca, cert = tls$cert, key = tls$key)
}

cops_svc_slurm_partitions <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- cops_agent_url_for_host(ep$host, "/api/v1/slurm/partitions", ep$port)
  tls <- cops_agent_tls()
  cops_curl_get_json(url, ca = tls$ca, cert = tls$cert, key = tls$key)
}

cops_svc_slurm_jobs <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- cops_agent_url_for_host(ep$host, "/api/v1/slurm/jobs", ep$port)
  tls <- cops_agent_tls()
  cops_curl_get_json(url, ca = tls$ca, cert = tls$cert, key = tls$key)
}

cops_svc_slurm_job <- function(cluster, jobid) {
  cops_exporter_slurm_job_detail(cluster, jobid)
}

#' Shared permission gate for Slurm maintenance actions.  Returns NULL when
#' the actor is allowed, or the denial result to return to the caller.
cops_svc_slurm_action_perm <- function(action, actor) {
  perm <- switch(action, drain = COPS_PERMISSIONS$slurm.drain,
                 resume = COPS_PERMISSIONS$slurm.resume, NULL)
  if (is.null(perm)) {
    return(list(ok = FALSE, output = "unsupported slurm action"))
  }
  if (!cops_is_permitted(actor, perm)) {
    cops_audit_api_action(actor, "", sprintf("slurm.%s", action),
                          sprintf("api/v1/slurm/nodes/{n}/%s", action), "denied")
    return(list(ok = FALSE,
                output = sprintf("Permission denied: %s required", perm)))
  }
  NULL
}

#' Async maintenance action: the permission gate and node-name resolution
#' run synchronously; only the exporter POST runs in the background so the
#' Shiny event loop never blocks on a slow controller.
#' Finish with cops_svc_slurm_action_finish().
cops_svc_slurm_action_begin <- function(cluster, node, action, reason = "",
                                        actor = "") {
  denied <- cops_svc_slurm_action_perm(action, actor)
  if (!is.null(denied)) return(denied)
  cops_exporter_slurm_action_start(
    cluster, cops_resolve_slurm_node_name(node), action,
    reason = reason, actor = actor)
}

#' Complete a cops_svc_slurm_action_begin() call.  Returns NULL while the
#' request is in flight; otherwise audits and returns the result.
cops_svc_slurm_action_finish <- function(started, node, action, actor = "") {
  res <- cops_exporter_slurm_action_finish(started)
  if (is.null(res)) return(NULL)
  cops_audit_api_action(actor, node, sprintf("slurm.%s", action),
                        sprintf("api/v1/slurm/nodes/{n}/%s", action),
                        if (res$ok) "ok" else "error", res$output)
  res
}

cops_svc_slurm_drain <- function(cluster, node, reason, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$slurm.drain)) {
    cops_audit_api_action(actor, node, "slurm.drain", "api/v1/slurm/nodes/{n}/drain", "denied")
    return(list(ok = FALSE, output = "Permission denied: slurm.drain required"))
  }
  res <- cops_exporter_slurm_action(cluster, cops_resolve_slurm_node_name(node), "drain", reason = reason, actor = actor)
  cops_audit_api_action(actor, node, "slurm.drain", "api/v1/slurm/nodes/{n}/drain", if (res$ok) "ok" else "error", res$output)
  res
}

cops_svc_slurm_resume <- function(cluster, node, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$slurm.resume)) {
    cops_audit_api_action(actor, node, "slurm.resume", "api/v1/slurm/nodes/{n}/resume", "denied")
    return(list(ok = FALSE, output = "Permission denied: slurm.resume required"))
  }
  res <- cops_exporter_slurm_action(cluster, cops_resolve_slurm_node_name(node), "resume", actor = actor)
  cops_audit_api_action(actor, node, "slurm.resume", "api/v1/slurm/nodes/{n}/resume", if (res$ok) "ok" else "error", res$output)
  res
}
