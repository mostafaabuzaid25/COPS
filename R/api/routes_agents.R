# R/api/routes_agents.R — Agent Registry routes.

cops_route_agents_list <- function(params, actor) {
  cops_svc_agent_list(actor)
}

#' Read-only interrupted-rollout migration analysis (never writes).
cops_route_migration_report <- function(params, actor) {
  cops_svc_migration_report(actor)
}

cops_route_agents_get <- function(params, actor) {
  asset_id <- as.character(params$asset_id %||% params$id)[1L]
  if (!nzchar(asset_id)) {
    return(cops_error("invalid_request", "asset_id required"))
  }
  cops_svc_agent_get(asset_id, actor)
}

cops_route_agents_enroll <- function(params, actor) {
  cops_svc_agent_enroll_token(
    profile = as.character(params$profile %||% "auto")[1L],
    actor = actor,
    note = as.character(params$note %||% "")[1L])
}

#' Agent-facing heartbeat — authenticated at the transport boundary
#' (mTLS or enrollment token by cops-api), no interactive actor.
cops_route_agents_heartbeat <- function(params, actor) {
  cops_svc_agent_heartbeat(params)
}

#' Agent-facing enrollment — CSR signing against the COPS CA.
cops_route_agents_enroll_csr <- function(params, actor) {
  token <- as.character(params$token %||% "")[1L]
  csr <- as.character(params$csr %||% "")[1L]
  if (!nzchar(token) || !nzchar(csr)) {
    return(cops_error("invalid_request", "token and csr required"))
  }
  cops_agent_enroll(
    token, csr,
    profile = as.character(params$profile %||% "")[1L],
    hostname = as.character(params$hostname %||% "")[1L],
    fqdn = as.character(params$fqdn %||% "")[1L],
    agent_version = as.character(params$agent_version %||% "")[1L],
    # Part J: profile dimensions ride their own fields — the requested
    # setup `profile` is never overloaded with hardware detection.
    detected_profile = as.character(params$detected_profile %||% "")[1L],
    detection_evidence = params$detection_evidence,
    detection_gpu = params$detection_gpu,
    detection_confidence =
      as.character(params$detection_confidence %||% "")[1L],
    operational_role = as.character(params$operational_role %||% "")[1L],
    network_facts = params$network_facts,
    profile_mode = as.character(params$profile_mode %||% "")[1L],
    effective_profile =
      as.character(params$effective_profile %||% "")[1L],
    detector_schema = as.character(params$detector_schema %||% "")[1L],
    bmc_ip = as.character(params$bmc_ip %||% "")[1L],
    bmc_ip_source = as.character(params$bmc_ip_source %||% "")[1L],
    bmc_ip_detected_at =
      as.character(params$bmc_ip_detected_at %||% "")[1L])
}

cops_route_agents_user_activity <- function(params, actor) {
  asset_id <- as.character(params$asset_id)[1L]
  if (!nzchar(asset_id)) {
    return(cops_error("invalid_request", "asset_id required"))
  }
  cops_svc_agent_user_activity(asset_id, actor)
}
