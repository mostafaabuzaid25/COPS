# R/identity/identity_discovery.R — pull discovered facts from Target Agents.
#
# The agent is the identity discovery authority on each node.  This module
# fetches /api/v1/agent/identity and /api/v1/slurm/identity-map over the
# agent HTTP/mTLS API and hands normalized records to the correlator.
# Reachability validation (which candidate becomes ssh_host) is decided
# HERE on the management side — the agent only reports candidates.

if (!exists("%||%")) `%||%` <- function(a, b) if (is.null(a)) b else a

#' Fetch an agent's identity document.
cops_agent_fetch_identity <- function(host, port = 3835L, token = "",
                                      timeout = 15L) {
  url <- cops_agent_url_for_host(host, "/api/v1/agent/identity", port)
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, token = token, timeout = timeout,
                            ca = tls$ca, cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) return(NULL)
  res$output$data %||% res$output
}

#' Fetch a controller agent's authoritative Slurm identity map.
cops_agent_fetch_slurm_map <- function(host, port = 3835L, token = "",
                                       timeout = 30L) {
  url <- cops_agent_url_for_host(host, "/api/v1/slurm/identity-map", port)
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, token = token, timeout = timeout,
                            ca = tls$ca, cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) return(NULL)
  res$output$data %||% res$output
}

#' Fetch a controller agent's Slurm identity (cluster name/controller).
cops_agent_fetch_slurm_identity <- function(host, port = 3835L,
                                            token = "", timeout = 15L) {
  url <- cops_agent_url_for_host(host, "/api/v1/slurm/identity", port)
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, token = token, timeout = timeout,
                            ca = tls$ca, cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) return(NULL)
  res$output$data %||% res$output
}

#' Verify SSH reachability for a candidate endpoint from the management host.
#'
#' The agent never picks its own ssh_host — COPS validates candidates and
#' persists the verified choice.  A TCP connect to the SSH port is the
#' cheapest honest check; sshd_banner verification is done when the console
#  path needs it.
cops_identity_verify_ssh <- function(host, port = 22L, timeout = 4L) {
  if (!nzchar(host)) return(FALSE)
  con <- tryCatch({
    socketConnection(host = host, port = as.integer(port),
                     blocking = TRUE, open = "r+", timeout = timeout)
  }, error = function(e) NULL, warning = function(w) NULL)
  if (is.null(con)) return(FALSE)
  banner <- tryCatch(readLines(con, n = 1L, warn = FALSE),
                     error = function(e) "")
  tryCatch(close(con), error = function(e) NULL)
  grepl("^SSH-", banner %||% "")
}

#' Select and persist the verified SSH route for an asset.
#'
#' Preference order: FQDN first (stable DNS), then each reported address.
#' The first candidate that answers on the SSH port wins and is persisted
#' with provenance "agent+cops-validation".
cops_identity_select_ssh_route <- function(asset_id, identity, con = NULL) {
  ssh <- identity$ssh %||% list()
  port <- as.integer(ssh$port %||% 22L)
  candidates <- unique(c(
    as.character(identity$os$fqdn %||% ""),
    as.character(identity$os$hostname %||% ""),
    unlist(ssh$candidates %||% character(0))))
  candidates <- candidates[nzchar(candidates) & !is.na(candidates)]
  for (cand in candidates) {
    if (isTRUE(cops_identity_verify_ssh(cand, port))) {
      cops_identity_set_ssh_route(asset_id, cand, port, con = con)
      return(cand)
    }
  }
  NULL
}

#' Refresh the registry from one agent identity document.
#'
#' Correlates the identity to an asset, merges discovered fields with
#' provenance, records aliases, and surfaces conflicts.  Returns asset_id.
cops_identity_refresh_agent <- function(identity, source_host = "",
                                        con = NULL) {
  if (is.null(identity)) return(NULL)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_correlate_agent_identity(identity, source_host = source_host,
                                con = con)
}

#' Refresh identities for every registered agent route (daemon entry point).
#'
#' Iterates registry assets with an agent route, pulls each identity, and
#' re-correlates.  Bounded: per-agent timeout, failures mark last_seen stale
#' honestly rather than fabricating data.
cops_identity_refresh_agents <- function(port = 3835L, token = "") {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  assets <- cops_registry_list_assets(con = con)
  refreshed <- 0L
  for (i in seq_len(nrow(assets))) {
    a <- as.list(assets[i, , drop = FALSE])
    routes <- tryCatch(
      jsonlite::fromJSON(as.character(a$routes_json %||% "{}")),
      error = function(e) list())
    target <- routes$agent %||% a$fqdn %||% a$ssh_host %||% a$os_hostname
    if (is.null(target) || is.na(target) ||
        !nzchar(as.character(target))) next
    host <- sub(":.*$", "", as.character(target))
    ident <- cops_agent_fetch_identity(host, port = port, token = token)
    if (is.null(ident)) {
      cops_registry_upsert_asset(list(asset_id = a$asset_id,
                                      status = "stale"), con)
      next
    }
    cops_correlate_agent_identity(ident, source_host = host, con = con)
    refreshed <- refreshed + 1L
  }
  refreshed
}

#' Refresh Slurm identity maps from all controller agents.
#'
#' Discovers controller-profile agents (or falls back to configured cluster
#' heads for unmigrated fleets) and pulls their authoritative identity-map.
cops_identity_refresh_slurm_maps <- function(port = 3835L, token = "",
                                             cluster_heads = NULL) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  assets <- cops_registry_list_assets(con = con)
  targets <- character(0)
  if (nrow(assets)) {
    prof <- tolower(as.character(assets$profile %||% ""))
    routes <- assets$routes_json %||% rep("", nrow(assets))
    for (i in which(prof == "controller")) {
      r <- tryCatch(jsonlite::fromJSON(as.character(routes[i])),
                    error = function(e) list())
      t <- r$agent %||% assets$fqdn[i] %||% assets$ssh_host[i]
      if (!is.null(t) && !is.na(t) && nzchar(as.character(t))) {
        targets <- c(targets, sub(":.*$", "", as.character(t)))
      }
    }
  }
  targets <- unique(c(targets, cluster_heads %||% character(0)))
  maps <- 0L
  for (host in targets) {
    m <- cops_agent_fetch_slurm_map(host, port = port, token = token)
    if (is.null(m)) next
    cops_correlate_slurm_map(m, source = sprintf("slurm-controller:%s", host),
                             con = con)
    maps <- maps + 1L
  }
  maps
}

#' One identity refresh pass: registered agents first, then controller
#' Slurm identity maps.  Used by cops-refresh (no user actor) and by
#' cops_svc_identity_refresh (permission-gated API path).
cops_identity_refresh <- function(port = 3835L, token = "", actor = "") {
  # Deep-process queued heartbeat payloads first — the edge applies
  # liveness natively and only queues beats whose identity changed.
  queued <- if (exists("cops_agent_heartbeat_drain")) {
    tryCatch(cops_agent_heartbeat_drain(), error = function(e) 0L)
  } else 0L
  # Opt-in telemetry push spool — pushed raw node records land through the
  # same splitter as the pull sweep; the drain publishes under the merge
  # lease so freshness beats the ~17-20 min sweep ceiling.  Disabled
  # unless COPS_AGENT_TELEMETRY_PUSH is on (push supplements, never
  # replaces, the pull sweep's authoritative reconciliation).
  telemetry <- if (exists("cops_telemetry_push_enabled") &&
                   isTRUE(tryCatch(cops_telemetry_push_enabled(),
                                   error = function(e) FALSE)) &&
                   exists("cops_agent_telemetry_drain")) {
    tryCatch(cops_agent_telemetry_drain(), error = function(e) 0L)
  } else 0L
  imported <- tryCatch(cops_identity_import_inventory(),
                       error = function(e) 0L)
  agents <- tryCatch(cops_identity_refresh_agents(port = port, token = token),
                     error = function(e) 0L)
  maps <- tryCatch(cops_identity_refresh_slurm_maps(port = port, token = token),
                   error = function(e) 0L)
  list(inventory_imported = imported, agents_refreshed = agents,
       slurm_maps = maps, heartbeats_merged = queued,
       telemetry_merged = telemetry)
}
