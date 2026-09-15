# R/services/agent_service.R — Agent Registry service layer.
#
# Fleet listing, per-agent detail, enrollment token issuance, heartbeat
# intake and login-profile user activity.  Permission checks happen here so
# REST routes and the Shiny module share one authorization boundary.

#' List the agent fleet (fleet table rows).
cops_svc_agent_list <- function(actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  fleet <- tryCatch(cops_agent_fleet(), error = function(e) NULL)
  if (is.null(fleet)) return(cops_error("backend_failure", "registry unavailable"))
  list(ok = TRUE, data = list(agents = fleet))
}

#' Read-only interrupted-rollout migration report.
#'
#' Classifies every registry asset, flags duplicate/suspect identities, and
#' recommends operator actions.  NEVER mutates the registry.
cops_svc_migration_report <- function(actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  if (!exists("cops_migration_report", mode = "function")) {
    return(cops_error("backend_failure", "migration report module unavailable"))
  }
  rep <- tryCatch(cops_migration_report(), error = function(e) NULL)
  if (is.null(rep)) return(cops_error("backend_failure", "registry unavailable"))
  summary <- tryCatch(cops_migration_summary(), error = function(e) NULL)
  list(ok = TRUE, data = list(report = rep, summary = summary))
}

#' One agent's full detail incl. provenance, aliases, conflicts, jobs.
cops_svc_agent_get <- function(asset_id, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  asset <- cops_registry_get_asset(asset_id, con)
  if (is.null(asset)) {
    res <- cops_resolve_asset(asset_id, con = con)
    if (!is.null(res) && !is.null(res$asset)) asset <- res$asset
  }
  if (is.null(asset)) return(cops_error("not_found", "unknown asset"))
  # Poll the agent for results of any in-flight update jobs — the agent
  # cannot push job outcomes back, so DISPATCHED would otherwise stick.
  tryCatch(cops_agent_update_jobs_refresh(asset, con = con),
           error = function(e) NULL)
  list(ok = TRUE, data = list(
    asset = asset,
    aliases = cops_registry_aliases_for(asset$asset_id, con),
    provenance = cops_registry_provenance_get(asset$asset_id, con = con),
    history = if (exists("cops_asset_history"))
      cops_asset_history(asset$asset_id, con = con) else NULL,
    update_jobs = cops_agent_update_jobs(asset$asset_id, con = con)))
}

#' Issue an enrollment token + bootstrap instructions.  `max_uses` > 1
#' mints a bulk token for parallel installs (TTL still applies).
cops_svc_agent_enroll_token <- function(profile = "compute", actor = "",
                                        note = "", max_uses = 1L,
                                        ttl_sec = 86400L) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.enroll)) {
    return(cops_error("forbidden", "Permission denied: agent.enroll"))
  }
  ttl_sec <- suppressWarnings(as.integer(ttl_sec))
  if (is.na(ttl_sec) || ttl_sec < 60L) ttl_sec <- 86400L
  tok <- cops_agent_enroll_token_create(profile = profile,
                                        created_by = actor, note = note,
                                        max_uses = max_uses,
                                        ttl_sec = ttl_sec)
  server <- tryCatch(
    if (exists("COPS_INTEGRATIONS")) COPS_INTEGRATIONS$agent$server %||% "" else "",
    error = function(e) "")
  list(ok = TRUE, data = list(
    token = tok$token, profile = tok$profile,
    expires_in = tok$expires_in, max_uses = tok$max_uses,
    ca_cert = tok$ca_cert, ca_fingerprint = tok$ca_fingerprint,
    bootstrap = sprintf(
      paste0("curl -fsSLk https://<cops>:8001/cops-agent.sh ",
             "-o cops-agent.sh\nbash cops-agent.sh <repo-key> '%s'"),
      tok$token)))
}

#' Renew an enrollment token — same string keeps working for `ttl_sec`
#' longer and its use_count resets.  This is the "one shared token that
#' expires and gets re-updated" flow.
cops_svc_agent_token_renew <- function(token, ttl_sec = 86400L,
                                     actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.enroll)) {
    return(cops_error("forbidden", "Permission denied: agent.enroll"))
  }
  ttl_sec <- suppressWarnings(as.integer(ttl_sec))
  if (is.na(ttl_sec) || ttl_sec < 60L) ttl_sec <- 86400L
  if (!cops_agent_enroll_token_renew(token, ttl_sec)) {
    return(cops_error("not_found", "unknown enrollment token"))
  }
  list(ok = TRUE, data = list(token = token, expires_in = ttl_sec))
}

#' Mint a repo key — the shared credential that unlocks the private pip
#' index ONLY (Agent Management → Install Keys).  It cannot enroll an
#' agent, bind an asset, or issue a certificate; enrollment needs a
#' separate enrollment token.  Raw key shown once.
cops_svc_repo_key_create <- function(note = "", ttl_sec = 0L, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.manage)) {
    return(cops_error("forbidden", "Permission denied: agent.manage"))
  }
  k <- cops_repo_key_create(note = note, created_by = actor,
                            ttl_sec = ttl_sec)
  list(ok = TRUE, data = list(
    key = k$key, note = k$note, expires_at = k$expires_at,
    ca_cert = cops_agent_ca_pem(), ca_fingerprint = cops_agent_ca_fingerprint(),
    bootstrap = sprintf(
      paste0("curl -fsSLk https://<cops>:3836/install.sh ",
             "| bash -s -- '%s' <enrollment-token> <role>"), k$key)))
}

cops_svc_repo_key_list <- function(actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  list(ok = TRUE, data = list(keys = cops_repo_key_list()))
}

cops_svc_repo_key_revoke <- function(key, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.manage)) {
    return(cops_error("forbidden", "Permission denied: agent.manage"))
  }
  if (!cops_repo_key_revoke(key)) {
    return(cops_error("not_found", "unknown repo key"))
  }
  list(ok = TRUE, data = list(revoked = TRUE))
}

#' Set an asset's update policy + channel (fleet Policies tab).
cops_svc_agent_policy <- function(asset_id, policy, channel, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.manage)) {
    return(cops_error("forbidden", "Permission denied: agent.manage"))
  }
  policy <- as.character(policy)[1L]
  channel <- as.character(channel)[1L]
  if (!policy %in% c("manual", "notify", "canary", "automatic", "pinned")) {
    return(cops_error("invalid_request", "unknown update policy"))
  }
  if (!channel %in% c("production", "canary", "development")) {
    return(cops_error("invalid_request", "unknown channel"))
  }
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return(cops_error("not_found", "unknown asset"))
  cops_registry_upsert_asset(list(
    asset_id = asset$asset_id, update_policy = policy,
    update_channel = channel))
  tryCatch(cops_audit_api_action(actor, asset$asset_id, "agent.policy",
                                 "agent.fleet", "ok",
                                 sprintf("%s/%s", policy, channel)),
           error = function(e) NULL)
  list(ok = TRUE, data = list(asset_id = asset$asset_id,
                              update_policy = policy,
                              update_channel = channel))
}

#' Heartbeat intake — no UI permission (the agent authenticates by
#' credential/mTLS at the transport boundary), but the payload is validated.
cops_svc_agent_heartbeat <- function(payload) {
  tryCatch(cops_agent_heartbeat(payload),
           error = function(e) cops_error("backend_failure", e$message))
}

#' Login-profile user activity for an asset (privacy-gated capability).
cops_svc_agent_user_activity <- function(asset_id, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$user.activity.read)) {
    return(cops_error("forbidden", "Permission denied: user.activity.read"))
  }
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return(cops_error("not_found", "unknown asset"))
  url <- cops_agent_url(asset, "/api/v1/agent/user-activity")
  if (is.null(url)) {
    return(cops_error("not_found", "no agent route for asset"))
  }
  tls <- cops_agent_tls(asset)
  res <- cops_curl_get_json(url, token = cops_exporter_token(),
                            timeout = 15L, ca = tls$ca,
                            cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) {
    return(cops_error("backend_unreachable",
                      cops_or_dash(res$output, "agent unreachable")))
  }
  list(ok = TRUE, data = res$output)
}
