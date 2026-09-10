# R/services/slurm_service.R — Slurm administrative API service layer.
#
# All Slurm administrative actions go through this service.  The service calls
# the head node exporter HTTP API; it never runs scontrol/sinfo directly in
# a Shiny reactive or over SSH.

cops_svc_slurm_status <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- sprintf("http://%s:%d/api/v1/slurm/health", ep$host, ep$port)
  cops_curl_get_json(url)
}

cops_svc_slurm_nodes <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- sprintf("http://%s:%d/api/v1/slurm/nodes", ep$host, ep$port)
  cops_curl_get_json(url)
}

cops_svc_slurm_partitions <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- sprintf("http://%s:%d/api/v1/slurm/partitions", ep$host, ep$port)
  cops_curl_get_json(url)
}

cops_svc_slurm_jobs <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) return(cops_error("not_configured", "Cluster has no exporter host"))
  url <- sprintf("http://%s:%d/api/v1/slurm/jobs", ep$host, ep$port)
  cops_curl_get_json(url)
}

cops_svc_slurm_job <- function(cluster, jobid) {
  cops_exporter_slurm_job_detail(cluster, jobid)
}

cops_svc_slurm_drain <- function(cluster, node, reason, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$slurm.drain)) {
    cops_audit_api_action(actor, node, "slurm.drain", "api/v1/slurm/nodes/{n}/drain", "denied")
    return(list(ok = FALSE, output = "Permission denied: slurm.drain required"))
  }
  res <- cops_exporter_slurm_action(cluster, cops_slurm_name(node), "drain", reason = reason, actor = actor)
  cops_audit_api_action(actor, node, "slurm.drain", "api/v1/slurm/nodes/{n}/drain", if (res$ok) "ok" else "error", res$output)
  res
}

cops_svc_slurm_resume <- function(cluster, node, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$slurm.resume)) {
    cops_audit_api_action(actor, node, "slurm.resume", "api/v1/slurm/nodes/{n}/resume", "denied")
    return(list(ok = FALSE, output = "Permission denied: slurm.resume required"))
  }
  res <- cops_exporter_slurm_action(cluster, cops_slurm_name(node), "resume", actor = actor)
  cops_audit_api_action(actor, node, "slurm.resume", "api/v1/slurm/nodes/{n}/resume", if (res$ok) "ok" else "error", res$output)
  res
}
