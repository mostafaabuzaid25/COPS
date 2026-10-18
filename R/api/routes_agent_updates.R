# R/api/routes_agent_updates.R — Agent update + release routes.

cops_route_agents_update <- function(params, actor) {
  asset_id <- as.character(params$asset_id)[1L]
  if (!nzchar(asset_id)) {
    return(cops_error("invalid_request", "asset_id required"))
  }
  cops_svc_agent_update(
    asset_id,
    desired_version = as.character(params$desired_version %||% "latest")[1L],
    channel = as.character(params$channel %||% "production")[1L],
    actor = actor,
    override_channel = isTRUE(params$override_channel))
}

#' Dry-run fleet plan for a version/channel — the eligibility preview
#' behind Update-All and rollout, gated on the read capability.
cops_route_agents_update_preview <- function(params, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  gate <- cops_agent_update_resolve_version(
    as.character(params$version %||% "latest")[1L],
    params$channel)
  if (!isTRUE(gate$ok)) {
    return(cops_error("invalid_request",
                      sprintf("%s: %s", gate$error_code, gate$reason),
                      data = list(error_code = gate$error_code)))
  }
  list(ok = TRUE, data = cops_update_fleet_plan(
    gate$version, release_channel = gate$channel,
    mode = as.character(params$mode %||% "fleet")[1L],
    override_channel = isTRUE(params$override_channel)))
}

cops_route_agents_set_profile <- function(params, actor) {
  asset_id <- as.character(params$asset_id)[1L]
  if (!nzchar(asset_id)) {
    return(cops_error("invalid_request", "asset_id required"))
  }
  cops_svc_agent_set_profile(
    asset_id,
    profile = as.character(params$profile %||% "")[1L],
    actor = actor)
}

cops_route_agents_update_status <- function(params, actor) {
  job_id <- as.character(params$job_id)[1L]
  if (!nzchar(job_id)) return(cops_error("invalid_request", "job_id required"))
  cops_svc_agent_update_status(job_id, actor)
}

#' Retry a terminal-failed update job — new attempt, new request_id,
#' same parent chain.
cops_route_agents_update_retry <- function(params, actor) {
  job_id <- as.character(params$job_id)[1L]
  if (!nzchar(job_id)) return(cops_error("invalid_request", "job_id required"))
  cops_svc_agent_update_retry(job_id, actor = actor)
}

cops_route_release_register <- function(params, actor) {
  version <- as.character(params$version)[1L]
  if (!nzchar(version)) return(cops_error("invalid_request", "version required"))
  cops_svc_release_register(
    version,
    channel = as.character(params$channel %||% "production")[1L],
    notes = as.character(params$notes %||% "")[1L],
    state = as.character(params$state %||% "AVAILABLE")[1L],
    actor = actor)
}

cops_route_release_rollout <- function(params, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  list(ok = TRUE, data = cops_agent_rollout_plan(
    as.character(params$version %||% "")[1L],
    as.character(params$channel %||% "production")[1L]))
}
