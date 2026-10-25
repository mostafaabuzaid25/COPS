# =============================================================================
# api_client.R — the ONLY place the frontend talks to the backend.
# =============================================================================
#
# Architectural contract (project rules 6 and 62):
#
#   * Shiny NEVER parses raw infrastructure output. It calls cops_api_* and
#     receives already-normalized objects.
#   * Shiny NEVER runs scontrol / pdsh / ipmitool itself, and is never the
#     privileged execution engine (rule 56.10).
#   * COPS runs on the COPS management node.  ALL node hardware access is
#     through the per-node Target Agent API (OS-native collectors plus local
#     `ipmitool -I open` on the node itself).  There is no management-side
#     BMC transport — no network IPMI, no LANplus, no out-of-band client —
#     and SOL/network power control of a powered-off host is honestly
#     unavailable until a future dedicated OOB provider exists.
#
# Security notes:
#   * Commands are built as argument VECTORS for system2(), never as shell
#     strings, so no user input can be interpolated into a shell (rule 56.2).
#   * Node names are validated here as defence-in-depth even though the backend
#     validates again against trusted inventory (rule 75).
#   * StrictHostKeyChecking is never disabled (rule 47).  Compute-node SSH
#     uses accept-new (auto-enrol first key, reject changed keys).

# Thin view over cops_site(): the site configuration is the single source of
# truth for these deployment values.  Environment overrides still win at read
# time inside cops_site() and in the *_base accessor below.
#
# Resolution must stay lazy: under shiny.autoload.r (the default) shiny
# sources every R/*.R file alphabetically into the app environment BEFORE
# app.R runs, so this file evaluates before site.R has defined cops_site().
# A source-time cops_site() snapshot therefore collapses to list() inside the
# app environment and silently drops every site.yml/env override for these
# keys (racks_file, clusters_config, api_base, collector_command).
.cops_cfg <- function(key, default) {
  site <- if (exists("cops_site")) cops_site() else list()
  v <- site[[key]]
  if (is.null(v) || length(v) == 0L || !nzchar(as.character(v)[1L])) default
  else v
}
# Environment of lazy bindings: COPS_CONFIG$key still reads like a list for
# callers, but each value resolves cops_site() on first access — after all
# modules are loaded — instead of at source time.  Treat it as READ-ONLY:
# unlike the list it replaced, an assignment (COPS_CONFIG$key <- v) mutates
# this shared environment process-wide for every Shiny session, so
# per-session or per-test overrides must go through cops_site() env vars —
# never assign into COPS_CONFIG itself.
COPS_CONFIG <- new.env(parent = emptyenv())
delayedAssign("collector",
              as.character(.cops_cfg("collector_command",
                                     file.path("/opt/COPS", "bin", "cops-collect"))),
              assign.env = COPS_CONFIG)
delayedAssign("racks_file",
              as.character(.cops_cfg("racks_file",
                                     file.path("/opt/COPS", "config", "racks.csv"))),
              assign.env = COPS_CONFIG)
delayedAssign("ssh_timeout",
              as.numeric(.cops_cfg("ssh_timeout", 180)),
              assign.env = COPS_CONFIG)
delayedAssign("api_base",
              as.character(.cops_cfg("api_base", "http://127.0.0.1:8000")),
              assign.env = COPS_CONFIG)
# Global cluster config (editable from the Config page)
delayedAssign("clusters_file",
              as.character(.cops_cfg("clusters_config",
                                     "/etc/cops-hpc/clusters/clusters.json")),
              assign.env = COPS_CONFIG)

# Load cluster configuration from JSON. Falls back to hardcoded defaults
# if the file is missing or unreadable.
# Resolve the clusters path at CALL time.  COPS_CONFIG$clusters_file is a
# delayedAssign that caches the first forced resolution — and this file is
# sourced before site.R under shiny autoload, so a source-time call (e.g.
# COPS_CLUSTERS_CFG below) would permanently pin the site.yml/default path
# and drop later env overrides (COPS_CLUSTERS_CONFIG in the UI fixture).
.cops_clusters_path <- function() {
  as.character(.cops_cfg("clusters_config",
                         "/etc/cops-hpc/clusters/clusters.json"))
}

cops_load_clusters <- function() {
  path <- .cops_clusters_path()
  site <- if (exists("cops_site")) cops_site() else list()
  defaults <- list(
    clusters = list(),
    ipmi = list(
      # In-band hardware collection via node agents.  `interface` is the
      # local IPMI interface the AGENT uses; there is no network-BMC
      # interface value.  creds_file is retained only as a deprecated
      # pointer for legacy config compatibility — nothing reads it.
      execution = "agent",
      creds_file = if (!is.null(site$bmc_creds_file) && nzchar(as.character(site$bmc_creds_file[1]))) as.character(site$bmc_creds_file[1]) else "/etc/cops-hpc/bmc_creds.json",
      interface = "inband",
      timeout_s = 10,
      max_workers = 24,
      collection_cycle_min = 10
    ),
    ssh = list(max_workers = 32),
    bmc_map_file = if (!is.null(site$bmc_map_file) && nzchar(as.character(site$bmc_map_file[1]))) as.character(site$bmc_map_file[1]) else Sys.getenv("COPS_BMC_MAP_FILE", "/opt/COPS/config/bmc_map.txt"),
    colors = list(
      slurm = list(),
      health = list(),
      hardware = list(),
      cluster_palette = list(),
      hardware_graph = list()
    )
  )
  if (!nzchar(path) || !file.exists(path)) return(defaults)
  # mtime-based cache: avoid re-reading and re-parsing the JSON on every
  # call. cops_load_clusters() is called 20+ times per reactive cycle.
  info <- file.info(path)
  if (identical(COPS_CLUSTERS_CACHE$path, path) &&
      !is.null(COPS_CLUSTERS_CACHE$mtime) &&
      COPS_CLUSTERS_CACHE$mtime == info$mtime &&
      !is.null(COPS_CLUSTERS_CACHE$data)) {
    return(COPS_CLUSTERS_CACHE$data)
  }
  tryCatch({
    json <- jsonlite::fromJSON(readLines(path, warn = FALSE), simplifyVector = FALSE)
    if (is.null(json$clusters)) json$clusters <- list()
    if (is.null(json$ipmi)) json$ipmi <- defaults$ipmi
    if (is.null(json$ipmi$execution))
      json$ipmi$execution <- defaults$ipmi$execution
    if (is.null(json$ipmi$collection_cycle_min))
      json$ipmi$collection_cycle_min <- defaults$ipmi$collection_cycle_min
    if (is.null(json$colors)) json$colors <- defaults$colors
    if (is.null(json$colors$slurm)) json$colors$slurm <- defaults$colors$slurm
    if (is.null(json$colors$health)) json$colors$health <- defaults$colors$health
    if (is.null(json$colors$hardware)) json$colors$hardware <- defaults$colors$hardware
    if (is.null(json$colors$cluster_palette)) json$colors$cluster_palette <- defaults$colors$cluster_palette
    if (is.null(json$colors$hardware_graph)) json$colors$hardware_graph <- defaults$colors$hardware_graph
    COPS_CLUSTERS_CACHE$path <<- path
    COPS_CLUSTERS_CACHE$mtime <<- info$mtime
    COPS_CLUSTERS_CACHE$data <<- json
    json
  }, error = function(e) defaults)
}

# In-memory cache for cops_load_clusters keyed on file mtime.
COPS_CLUSTERS_CACHE <- list(path = NULL, mtime = NULL, data = NULL)

COPS_CLUSTERS_CFG <- cops_load_clusters()

# --- backend integration endpoints -------------------------------------------
# Loaded from config/integrations.yml (when present) and overridable by env.
# This moves monitoring, slurm, bmc, and console endpoints out of hard-coded
# defaults and into explicit configuration.

cops_load_integrations <- function() {
  defaults <- list(
    monitoring = list(enabled = TRUE, api_url = "", timeout = 5),
    slurm = list(enabled = TRUE, api_url = "", timeout = 30),
    bmc = list(enabled = TRUE, provider = "agent_inband", api_url = "", timeout = 10),
    console = list(enabled = TRUE, protocol = "ssh", idle_timeout_minutes = 15),
    inventory = list(enabled = TRUE, api_url = "", timeout = 30),
    network = list(enabled = TRUE, api_url = "", timeout = 30),
    alerting = list(enabled = TRUE, api_url = "", timeout = 10),
    reporting = list(enabled = TRUE, api_url = "", timeout = 60),
    agent = list(enabled = TRUE, server = "", port = 3835,
                 update_channel = "production", rollout = "manual")
  )
  site <- if (exists("cops_site")) tryCatch(cops_site(), error = function(e) list()) else list()
  path <- file.path(Sys.getenv("COPS_APP_DIR", "/opt/COPS"), "config", "integrations.yml")
  if (!file.exists(path)) {
    path <- Sys.getenv("COPS_INTEGRATIONS_CONFIG", "")
  }
  if (!nzchar(path) || !file.exists(path)) {
    return(cops_merge_site(defaults, site$integrations %||% list()))
  }
  tryCatch({
    y <- yaml::read_yaml(path)
    if (!is.list(y)) y <- list()
    cops_merge_site(defaults, y)
  }, error = function(e) defaults)
}

COPS_INTEGRATIONS <- cops_load_integrations()

# Build named vectors for backward compatibility
COPS_SLURM_HEADS <- setNames(
  sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$head_node),
  sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$name)
)
COPS_CLUSTER_NAMES <- setNames(
  sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$name),
  sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$public_name)
)
# Reverse map: internal name -> display name
COPS_CLUSTER_DISPLAY <- setNames(
  sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$public_name),
  sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$name)
)

#' Resolve a cluster's internal name to its display name.
#' Falls back to the raw name if not configured.
cops_cluster_display <- function(name) {
  if (is.null(name) || length(name) == 0) return("")
  nm <- as.character(name[1])
  if (is.na(nm) || !nzchar(nm)) return("")
  if (length(COPS_CLUSTER_DISPLAY) == 0) return(nm)
  # Try exact match first
  d <- tryCatch(COPS_CLUSTER_DISPLAY[[nm]], error = function(e) NULL)
  if (!is.null(d) && length(d) > 0 && nzchar(as.character(d))) {
    return(as.character(d))
  }
  # Case-insensitive fallback
  id <- tolower(nm)
  for (cl in COPS_CLUSTERS_CFG$clusters) {
    if (!is.null(cl$name) && tolower(cl$name) == id) {
      return(as.character(cl$public_name))
    }
  }
  nm
}

#' Resolve any cluster name form (display or internal) to the INTERNAL name
#' used as the key of COPS_SLURM_HEADS.  Returns NULL when the cluster is not
#' configured, so callers can report an honest error instead of indexing a
#' named vector with a missing key — `x[["nope"]]` raises "subscript out of
#' bounds" rather than returning NULL, which crashed the Slurm action handler
#' for any node whose cluster was absent or stored in display form.
cops_cluster_internal <- function(name) {
  if (is.null(name) || length(name) == 0 || !nzchar(name[1])) return(NULL)
  nm <- as.character(name[1])
  if (length(COPS_CLUSTER_NAMES) == 0) return(NULL)
  heads <- names(COPS_SLURM_HEADS)
  # Exact match first
  if (nm %in% heads) return(nm)
  # Display name -> internal
  if (nm %in% names(COPS_CLUSTER_NAMES)) {
    internal <- unname(COPS_CLUSTER_NAMES[[nm]])
    if (internal %in% heads) return(internal)
  }
  # Case-insensitive match on internal names
  hit <- heads[tolower(heads) == tolower(nm)]
  if (length(hit) == 1) return(hit)
  # Case-insensitive match on display names
  disp <- names(COPS_CLUSTER_NAMES)
  hit <- disp[tolower(disp) == tolower(nm)]
  if (length(hit) == 1) {
    internal <- unname(COPS_CLUSTER_NAMES[[hit]])
    if (internal %in% heads) return(internal)
  }
  NULL
}

#' Normalize a cluster name to a case-insensitive identity key.
#' Used for all cluster comparisons: uniqueness, color lookup, deletion.
#' "Bioneer", "bioneer", "BIONEER" all -> "bioneer"
cops_cluster_identity <- function(name) {
  if (is.null(name) || length(name) == 0 || !nzchar(name[1])) return("")
  tolower(trimws(as.character(name[1])))
}

#' Check if a cluster name already exists (case-insensitive).
#' Returns TRUE if any configured cluster matches the normalized identity.
cops_cluster_exists <- function(name, cfg = NULL) {
  id <- cops_cluster_identity(name)
  if (!nzchar(id)) return(FALSE)
  if (is.null(cfg)) cfg <- COPS_CLUSTERS_CFG
  if (is.null(cfg$clusters) || length(cfg$clusters) == 0) return(FALSE)
  for (cl in cfg$clusters) {
    if (!is.null(cl$name) && cops_cluster_identity(cl$name) == id) return(TRUE)
  }
  FALSE
}

COPS_CLUSTER_PALETTE_DEFAULT <- c(
  # Brand cluster identity: soft, outlined, deliberately weaker than state.
  "#A6C8FF", "#FFD19A", "#D7A9E3",
  "#9AA9BC", "#A5F3FC", "#FBCFE8", "#BBF7D0",
  "#FDE68A", "#C7D2FE", "#FECACA", "#BAE6FD"
)

COPS_CLUSTER_PALETTE <- local({
  cfg <- COPS_CLUSTERS_CFG$colors$cluster_palette
  if (is.character(cfg) && length(cfg) > 0 && all(nzchar(cfg))) as.character(cfg)
  else COPS_CLUSTER_PALETTE_DEFAULT
})

#' Check if a node name is a configured Slurm head/login host.
#'
#' Head nodes are not subject to compute-node slurm-drain interlocks and must
#' not be drain/resume targets.
cops_is_head_node <- function(node) {
  if (is.null(node) || length(node) == 0) return(FALSE)
  node <- tolower(trimws(as.character(node)[1]))
  if (!nzchar(node)) return(FALSE)
  # Check both the configured head_node and the optional login_node.
  cfg <- cops_load_clusters()
  if (is.null(cfg$clusters) || length(cfg$clusters) == 0) return(FALSE)
  heads <- unlist(lapply(cfg$clusters, function(c) {
    c(tolower(cops_or_dash(c$login_node, "")),
      tolower(cops_or_dash(c$head_node, "")))
  }))
  heads <- heads[nzchar(heads)]
  node %in% heads
}

# Save cluster configuration back to the JSON file.
cops_save_clusters <- function(cfg) {
  path <- .cops_clusters_path()
  if (!nzchar(path)) return(FALSE)
  json <- jsonlite::toJSON(cfg, auto_unbox = TRUE, pretty = TRUE)
  writeLines(json, path)
  # Bust the mtime cache BEFORE re-reading: a write landing inside the same
  # mtime tick must not return the pre-write config (theme saves reverted
  # on reload when it did).
  if (identical(COPS_CLUSTERS_CACHE$path, path))
    COPS_CLUSTERS_CACHE$mtime <<- NULL
  # Reload into the global
  COPS_CLUSTERS_CFG <<- cops_load_clusters()
  cops_refresh_color_globals(COPS_CLUSTERS_CFG)
  slurm_clusters <- Filter(function(c) tolower(c$kind %||% "slurm") == "slurm", COPS_CLUSTERS_CFG$clusters)
  COPS_SLURM_HEADS <<- setNames(
    sapply(slurm_clusters, function(c) c$head_node),
    sapply(slurm_clusters, function(c) c$name)
  )
  COPS_CLUSTER_NAMES <<- setNames(
    sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$name),
    sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$public_name)
  )
  COPS_CLUSTER_DISPLAY <<- setNames(
    sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$public_name),
    sapply(COPS_CLUSTERS_CFG$clusters, function(c) c$name)
  )
  TRUE
}

JSON_BEGIN <- "---COPS-JSON-BEGIN---"
JSON_END   <- "---COPS-JSON-END---"

# --- validation -------------------------------------------------------------

#' Validate a node name before it is ever passed to a command.
#' Mirrors app/services/validate.py. Returns NULL when invalid.
cops_validate_node <- function(node) {
  if (is.null(node) || length(node) != 1 || is.na(node)) return(NULL)
  node <- tolower(trimws(as.character(node)))
  if (!nzchar(node)) return(NULL)
  if (nchar(node) > 63) return(NULL)
  if (!grepl("^[a-z0-9][a-z0-9._-]*$", node)) return(NULL)
  if (grepl("\\.\\.", node)) return(NULL)
  node
}

cops_validate_jobid <- function(jobid) {
  if (is.null(jobid) || length(jobid) != 1 || is.na(jobid)) return(NULL)
  jobid <- trimws(as.character(jobid))
  if (!grepl("^[0-9]{1,18}(_[0-9]{1,10})?$", jobid)) return(NULL)
  jobid
}

# --- Node power control (single-node) ----------------------------------------
#
# Power actions POST to the Target Agent's `/api/v1/hardware/power`, which
# executes `ipmitool -I open chassis power <action>` locally on the node.
# `stat` is a read-only GET of the same capability.  Only whitelisted
# actions are accepted and the node name is validated before any request.
# A powered-off host has no reachable agent, so power-ON is honestly
# unavailable — there is no out-of-band transport to fall back to.

COPS_POWER_COMMANDS <- c("on" = "Power on", "off" = "Power off",
                        "reset" = "Hard reset", "cycle" = "Power cycle",
                        "stat" = "Refresh state")

# --- node naming -------------------------------------------------------------
#
# Multiple name forms coexist in this environment (inventory hostname,
# Slurm NodeName, OS hostname, FQDN).  They are FACTS from their sources —
# names are NEVER transformed or guessed (no 't' insertion, no prefix
# rules).  Resolution goes through the Agent Registry's verified
# alias/canonical-name map only; a miss returns NULL so callers report
# honestly instead of guessing an identity.

#' Resolve any name form to the key actually present in the snapshot.
#' Resolution order: direct hit -> Agent Registry aliases (authoritative,
#' short-TTL memoized).  No naming-convention transforms — a miss returns
#' NULL so callers can report honestly instead of guessing an identity.
cops_resolve_node <- function(name, nodes) {
  if (is.null(name) || !nzchar(name) || is.null(nodes)) return(NULL)
  if (!is.null(nodes[[name]])) return(name)
  reg <- cops_registry_canonical_names(name)
  for (n in reg) {
    if (!is.null(nodes[[n]])) return(n)
  }
  NULL
}

# Memoized alias->canonical-names cache (registry may be absent in tests).
.cops_registry_name_cache <- new.env(parent = emptyenv())
.cops_registry_name_cache_time <- 0

# Bulk alias->asset_id and asset_id->canonical-names maps, refreshed under the
# same 5s TTL as the per-name cache. One pair of queries per window replaces
# two per-name sqlite round-trips (each of which used to open its own
# connection) when rack rendering resolves hundreds of device names.
.cops_registry_alias_map <- new.env(parent = emptyenv())
.cops_registry_asset_map <- new.env(parent = emptyenv())
.cops_registry_map_time <- 0
.cops_registry_map_ready <- FALSE

# Called by registry write paths (alias/asset upserts) so name writes are
# visible to resolution immediately instead of waiting out the 5s window.
cops_registry_name_maps_invalidate <- function() {
  .cops_registry_map_time <<- 0
  .cops_registry_map_ready <<- FALSE
  invisible(TRUE)
}

cops_registry_name_maps_refresh <- function() {
  now <- as.numeric(Sys.time())
  if (now - .cops_registry_map_time <= 5) return(.cops_registry_map_ready)
  rm(list = ls(.cops_registry_alias_map), envir = .cops_registry_alias_map)
  rm(list = ls(.cops_registry_asset_map), envir = .cops_registry_asset_map)
  rm(list = ls(.cops_registry_name_cache), envir = .cops_registry_name_cache)
  .cops_registry_map_time <<- now
  .cops_registry_map_ready <<- FALSE
  ok <- tryCatch({
    con <- cops_registry_db()
    if (is.null(con)) return(FALSE)
    on.exit(cops_registry_close(con))
    cops_registry_init(con)
    # Exact-match semantics of cops_registry_alias_lookup: keys are the raw
    # stored aliases; duplicate aliases keep the most-recent last_seen row.
    adf <- cops_registry_query(con,
      "SELECT alias, asset_id FROM aliases WHERE active = 1
        ORDER BY last_seen DESC")
    sdf <- cops_registry_query(con,
      "SELECT asset_id, inventory_name, os_hostname, slurm_name, fqdn,
              routes_json FROM assets")
    if (is.null(adf) || is.null(sdf) || !nrow(adf) || !nrow(sdf)) return(FALSE)
    adf <- adf[!duplicated(adf$alias), , drop = FALSE]
    for (i in seq_len(nrow(adf))) {
      a <- cops_registry_str(adf$alias[i])
      if (length(a) && !is.na(a) && nzchar(a)) .cops_registry_alias_map[[a]] <- as.character(adf$asset_id[i])
    }
    for (i in seq_len(nrow(sdf))) {
      aid <- as.character(sdf$asset_id[i])
      if (is.na(aid) || !nzchar(aid)) next
      routes <- tryCatch(jsonlite::fromJSON(
        as.character(sdf$routes_json[i] %||% "{}")), error = function(e) list())
      out <- unique(c(cops_registry_str(sdf$inventory_name[i]),
                      cops_registry_str(sdf$os_hostname[i]),
                      cops_registry_str(sdf$slurm_name[i]),
                      cops_registry_str(sdf$fqdn[i]),
                      as.character(unlist(routes$agent %||% character(0)))))
      .cops_registry_asset_map[[aid]] <- out[!is.na(out) & nzchar(out)]
    }
    TRUE
  }, error = function(e) FALSE)
  .cops_registry_map_ready <<- isTRUE(ok)
  .cops_registry_map_ready
}

#' All canonical names an alias may map to (registry + its own forms).
#' Returns character(0) quickly when the registry is unavailable.
cops_registry_canonical_names <- function(name) {
  if (!exists("cops_registry_alias_lookup") ||
      !exists("cops_registry_get_asset")) return(character(0))
  key <- tolower(as.character(name))
  hit <- .cops_registry_name_cache[[key]]
  if (!is.null(hit)) return(hit)
  out <- tryCatch({
    if (!cops_registry_name_maps_refresh()) return(character(0))
    aid <- .cops_registry_alias_map[[key]]
    if (is.null(aid)) return(character(0))
    .cops_registry_asset_map[[aid]] %||% character(0)
  }, error = function(e) character(0))
  .cops_registry_name_cache[[key]] <- out
  out
}

#' Authoritative Slurm NodeName for a node — a scheduler fact resolved via
#' the registry/inventory only; never a name transform.
cops_resolve_slurm_node_name <- function(node) {
  if (exists("cops_identity_slurm_name")) {
    return(tryCatch(cops_identity_slurm_name(node),
                    error = function(e) node))
  }
  node
}


#' Shared token for exporter action endpoints (drain/resume and future
#' privileged calls).  Resolution order: COPS_EXPORTER_TOKEN env var, then the
#' token file named by COPS_EXPORTER_TOKEN_FILE (default
#' /etc/cops-hpc-ops/exporter.token).  Never logged or audited.
cops_exporter_token <- function() {
  tok <- Sys.getenv("COPS_EXPORTER_TOKEN", "")
  if (nzchar(tok)) return(tok)
  f <- Sys.getenv("COPS_EXPORTER_TOKEN_FILE",
                  if (exists("cops_site")) cops_site()$exporter_token_file
                  else "/etc/cops-hpc-ops/exporter.token")
  if (nzchar(f) && file.exists(f)) trimws(readLines(f, warn = FALSE, n = 1L)) else ""
}

#' Exporter host/port for a cluster's Slurm extension.
#' The Slurm extension runs on the configured login/head node; an explicit
#' cluster$exporter_host / cluster$exporter_port overrides both.
cops_cluster_exporter <- function(cluster) {
  cfg <- if (exists("COPS_CLUSTERS_CFG") && !is.null(COPS_CLUSTERS_CFG)) COPS_CLUSTERS_CFG
         else cops_load_clusters()
  cl <- NULL
  for (c in (cfg$clusters %||% list())) {
    if (identical(c$name, cluster)) { cl <- c; break }
  }
  host <- if (!is.null(cl)) (cl$exporter_host %||% cl$login_node %||% cl$head_node) else NULL
  raw_port <- if (!is.null(cl)) cl$exporter_port else NULL
  port <- if (!is.null(raw_port) && length(raw_port) > 0L && !is.na(raw_port[1L])) {
    suppressWarnings(as.integer(raw_port[1L]))
  } else NA_integer_
  if (length(port) == 0L || is.null(port) || is.na(port) || port < 1L) {
    port <- cops_agent_port()
  }
  host <- cops_or_dash(host, "")
  list(host = sub("^[^@]+@", "", host), port = port)
}

#' POST a Slurm management action to the cluster head node's exporter API.
#'
#' Replaces the legacy `ssh <head> scontrol update ...` transport — no SSH in
#' the action path.  Authentication, capability, confirmation and audit stay
#' in the caller (cops_slurm_maintain / app.R); the exporter only executes the
#' local `scontrol update` on the Slurm management host.
cops_exporter_slurm_action <- function(cluster, node, action, reason = "",
                                       actor = "") {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) {
    return(list(ok = FALSE,
                output = sprintf("Cluster '%s' has no exporter host", cluster)))
  }
  token <- cops_exporter_token()
  if (!nzchar(token)) {
    return(list(ok = FALSE,
                output = paste("Exporter action token is not configured",
                               "(COPS_EXPORTER_TOKEN or",
                               "/etc/cops-hpc-ops/exporter.token)")))
  }
  url <- cops_agent_url_for_host(ep$host, sprintf(
    "/api/v1/slurm/nodes/%s/%s",
    utils::URLencode(node, reserved = TRUE), action), ep$port)
  body <- jsonlite::toJSON(list(reason = cops_or_dash(reason, ""),
                                actor = cops_or_dash(actor, "")),
                           auto_unbox = TRUE)
  tls <- cops_agent_tls()
  res <- cops_curl_post_json(url, token, as.character(body),
                             ca = tls$ca, cert = tls$cert, key = tls$key)
  list(ok = isTRUE(res$ok), output = res$output,
       exit_code = if (isTRUE(res$ok)) 0L else 1L)
}

#' GET /api/v1/slurm/nodes from the head-node exporter.
cops_exporter_slurm_nodes <- function(cluster) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) {
    return(list(ok = FALSE, output = sprintf("Cluster '%s' has no exporter host", cluster)))
  }
  token <- cops_exporter_token()
  url <- cops_agent_url_for_host(ep$host, "/api/v1/slurm/nodes", ep$port)
  tls <- cops_agent_tls()
  cops_curl_get_json(url, token = token, timeout = 30L,
                     ca = tls$ca, cert = tls$cert, key = tls$key)
}

#' Confirm a node's Slurm state by re-reading the exporter node list.
cops_slurm_confirm_state <- function(node) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, state = "", reason = "Invalid node name"))

  data <- cops_cache_read_live()
  key <- if (!is.null(data) && is.list(data$nodes)) cops_resolve_node(node, data$nodes) else NULL
  if (is.null(key)) return(list(ok = FALSE, state = "", reason = "Node not in trusted inventory"))
  node <- key

  raw_cluster <- cops_or_dash(data$nodes[[node]]$cluster, "")
  cluster <- cops_cluster_internal(raw_cluster)
  if (is.null(cluster)) {
    return(list(ok = FALSE, state = "", reason = sprintf("Cluster '%s' has no known Slurm head host", if (nzchar(raw_cluster)) raw_cluster else "unknown")))
  }

  res <- cops_exporter_slurm_nodes(cluster)
  if (!isTRUE(res$ok)) return(list(ok = FALSE, state = "", reason = res$output))

  slurm_node <- cops_resolve_slurm_node_name(node)
  nodes <- if (is.list(res$output) && !is.null(res$output$nodes)) res$output$nodes else res$output
  if (!is.list(nodes) || length(nodes) == 0L) {
    return(list(ok = FALSE, state = "", reason = "Exporter returned empty node list"))
  }

  # exporter rows are named lists; node may be in $node or $name field
  names_found <- vapply(nodes, function(x) {
    nm <- if (!is.null(x$node)) x$node else x$name
    as.character(nm)[1L]
  }, character(1), USE.NAMES = FALSE)
  hit <- which(tolower(names_found) == tolower(slurm_node))
  if (length(hit) == 0L) {
    return(list(ok = FALSE, state = "", reason = paste("Node", slurm_node, "not found in exporter response")))
  }
  rec <- nodes[[hit[1L]]]
  state_raw <- toupper(as.character(rec$state)[1L])
  state_base <- sub("([^A-Za-z].*)$", "", state_raw)
  if (!nzchar(state_base)) state_base <- state_raw
  state_flags <- if (nchar(state_raw) > nchar(state_base))
    substring(state_raw, nchar(state_base) + 1L) else ""
  reason <- as.character(rec$reason %||% "")[1L]
  list(ok = TRUE,
       state = state_base,
       state_flags = if (nzchar(state_flags)) state_flags else character(0),
       reason = reason,
       output = paste0(slurm_node, " is ", state_base,
                       if (nzchar(state_flags)) paste0(" (", state_flags, ")") else ""))
}

#' Lightweight POST helper using the system curl binary.
cops_curl_post_json <- function(url, token, body, raw = FALSE, ca = NULL,
                                cert = NULL, key = NULL, resolve = NULL) {
  bin <- Sys.which("curl")
  if (!nzchar(bin)) {
    return(list(ok = FALSE, output = "curl command not found"))
  }
  body_file <- tempfile("cops_body_")
  hdr_file <- tempfile("cops_hdr_")
  on.exit({
    unlink(body_file)
    unlink(hdr_file)
  }, add = TRUE)
  writeLines(body, body_file)
  writeLines(paste0("X-COPS-Token: ", token), hdr_file)
  ca_args <- if (!is.null(ca) && file.exists(ca))
    c("--cacert", shQuote(ca)) else character(0)
  cert_args <- if (!is.null(cert) && !is.null(key) &&
                   file.exists(cert) && file.exists(key))
    c("--cert", shQuote(cert), "--key", shQuote(key)) else character(0)
  resolve_args <- cops_curl_resolve_args(resolve)
  args <- c("-s", "-S", "-m", "30", "--connect-timeout", "10",
            ca_args, cert_args, resolve_args,
            "-X", "POST",
            "-H", shQuote("Content-Type: application/json"),
            "-H", shQuote(paste0("@", hdr_file)),
            "-d", shQuote(paste0("@", body_file)),
            url)
  out <- system2(bin, args, stdout = TRUE, stderr = TRUE)
  if (!is.null(attr(out, "status"))) {
    return(list(ok = FALSE, output = paste(out, collapse = " ")))
  }
  text <- paste(out, collapse = "\n")
  parsed <- tryCatch(jsonlite::fromJSON(text, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) {
    return(list(ok = FALSE, output = text))
  }
  if (isTRUE(raw)) {
    return(list(ok = isTRUE(parsed$ok), output = parsed))
  }
  if (isTRUE(parsed$ok)) {
    msg <- if (!is.null(parsed$data$output)) parsed$data$output else text
    return(list(ok = TRUE, output = msg))
  }
  msg <- if (!is.null(parsed$error$message)) parsed$error$message else text
  list(ok = FALSE, output = msg)
}

# ---------------------------------------------------------------------------
# Agent transport helpers — scheme-aware URLs + TLS args for enrolled
# agents.  These live here (not in agent_store.R) because agent-facing
# call sites exist below the registry layer; optional registry/CA deps are
# resolved through exists()/tryCatch so this file stays self-contained.
# ---------------------------------------------------------------------------

#' curl --resolve args for a connect-address != TLS-name endpoint.
#' `resolve` is NULL or list(host=, port=, addr=): connect to `addr` while
#' the URL (and therefore TLS SNI/hostname verification) keeps `host`.
#' This preserves certificate hostname validation — it is the safe
#' equivalent of "--resolve host:port:addr", never "-k".
cops_curl_resolve_args <- function(resolve) {
  if (is.null(resolve)) return(character(0))
  host <- cops_or_dash(resolve$host, "")
  addr <- cops_or_dash(resolve$addr, "")
  port <- suppressWarnings(as.integer(resolve$port %||% 0L))
  if (!nzchar(host) || !nzchar(addr) || !is.finite(port) || port <= 0L ||
      identical(host, addr)) {
    return(character(0))
  }
  c("--resolve", shQuote(sprintf("%s:%d:%s", host, port, addr)))
}

#' Structured agent endpoints — the TLS server name (what the certificate
#' must cover) is tracked separately from the connect address (where TCP
#' goes).  Agent certs carry os_hostname + FQDN + IP SANs, so the
#' preference order is: registered cert names first (name == address),
#' then each name pinned to every registered IP route via --resolve (a
#' stale DNS record or an inventory alias that is not on the cert cannot
#' produce a curl(51) failure this way), then bare IPs last.
#'
#' Each entry: list(connect_address, tls_server_name, port, source,
#' verified, url, resolve).  `verified` marks routes whose name came from
#' the enrolled identity (os_hostname/fqdn/self-reported addresses)
#' rather than display aliases (inventory_name/ssh_host).
cops_agent_route_endpoints <- function(asset, port = NULL) {
  if (is.null(asset)) return(list())
  if (is.null(port)) port <- cops_agent_port()
  port <- as.integer(port)
  scheme <- cops_agent_scheme(asset)
  routes <- tryCatch(jsonlite::fromJSON(
    as.character(asset$routes_json %||% "{}")), error = function(e) list())
  ips <- unique(vapply(unlist(routes$agent %||% character(0)),
                       function(x) cops_or_dash(as.character(x), ""),
                       character(1), USE.NAMES = FALSE))
  ips <- ips[nzchar(ips)]
  # The enrolled `routes$mgmt` route (the agent's measured network
  # selection) always leads the list when present.  There is no in-app
  # CIDR policy — upstream owns network policy.
  mgmt <- routes$mgmt %||% list()
  mgmt_ip <- sub(":.*$", "", cops_or_dash(mgmt$source_ip, ""))
  # Cert-covered identity names (verified) — OS hostname is what the
  # enrollment cert is issued for; FQDN is also a cert SAN.
  names_v <- unique(c(cops_registry_str(asset$os_hostname),
                      cops_registry_str(asset$fqdn)))
  names_v <- names_v[!is.na(names_v) & nzchar(names_v)]
  # Display/alias names — usable as connect hints only, never trusted as
  # the TLS name unless they coincide with a verified name.
  aliases <- unique(c(cops_registry_str(asset$inventory_name),
                      cops_registry_str(asset$slurm_name),
                      cops_registry_str(asset$ssh_host)))
  aliases <- aliases[!is.na(aliases) & nzchar(aliases)]
  aliases <- setdiff(aliases, names_v)
  mk <- function(tls_name, addr, source, verified) {
    tls_name <- sub(":.*$", "", cops_or_dash(tls_name, ""))
    addr <- sub(":.*$", "", cops_or_dash(addr, ""))
    if (!nzchar(tls_name) || !nzchar(addr)) return(NULL)
    list(connect_address = addr, tls_server_name = tls_name,
         port = port, source = source, verified = isTRUE(verified),
         url = sprintf("%s://%s:%d", scheme, tls_name, port),
         resolve = if (identical(tls_name, addr)) NULL
                   else list(host = tls_name, port = port, addr = addr))
  }
  eps <- list()
  # 0) the enrolled management route — the interface+address the agent
  #    measured at enrollment.  Verified by definition (it came from
  #    enrollment, not display aliases).
  if (nzchar(mgmt_ip)) {
    eps <- c(eps, list(mk(mgmt_ip, mgmt_ip, "mgmt", TRUE)))
    for (n in names_v) {
      eps <- c(eps, list(mk(n, mgmt_ip, "mgmt+identity", TRUE)))
    }
  }
  # 1) verified names via DNS
  for (n in names_v) eps <- c(eps, list(mk(n, n, "identity", TRUE)))
  # 2) verified names pinned to self-reported IPs (DNS-independent)
  for (n in names_v) for (ip in ips) {
    eps <- c(eps, list(mk(n, ip, "identity+route", TRUE)))
  }
  # 3) bare self-reported IPs (cert IP SANs)
  for (ip in ips) eps <- c(eps, list(mk(ip, ip, "route", TRUE)))
  # 4) aliases via DNS — last resort; flagged unverified so a SAN
  #    mismatch here classifies as TLS_NAME_MISMATCH, not success.
  for (a in aliases) eps <- c(eps, list(mk(a, a, "alias", FALSE)))
  Filter(Negate(is.null), eps)
}

#' All candidate URLs for an asset endpoint, most-preferred first —
#' endpoint-aware variant returning the full endpoint records.
cops_agent_endpoint_candidates <- function(asset, path, port = NULL) {
  eps <- cops_agent_route_endpoints(asset, port = port)
  for (i in seq_along(eps)) eps[[i]]$url <- paste0(eps[[i]]$url, path)
  eps
}

cops_agent_route <- function(asset) {
  cands <- cops_agent_route_candidates(asset)
  if (!length(cands)) NULL else cands[1]
}

#' Every routable name/address for an asset, most-preferred first.
#' Agent certs carry hostname + FQDN + IP SANs; when the preferred route is
#' a name the cert does not cover (TLS verify fails) callers should retry
#' the remaining candidates instead of failing the action outright.
cops_agent_route_candidates <- function(asset) {
  if (is.null(asset)) return(character(0))
  routes <- tryCatch(jsonlite::fromJSON(
    as.character(asset$routes_json %||% "{}")), error = function(e) list())
  cands <- c(routes$agent, asset$fqdn, asset$ssh_host,
             asset$os_hostname, asset$inventory_name)
  cands <- vapply(cands, function(x) {
    x <- cops_or_dash(as.character(x), "")
    sub(":.*$", "", x)
  }, character(1), USE.NAMES = FALSE)
  unique(cands[nzchar(cands)])
}

#' All candidate URLs for an asset endpoint, most-preferred first.
cops_agent_url_candidates <- function(asset, path, port = NULL) {
  hosts <- cops_agent_route_candidates(asset)
  if (!length(hosts)) return(character(0))
  if (is.null(port)) port <- cops_agent_port()
  scheme <- cops_agent_scheme(asset)
  sprintf("%s://%s:%d%s", scheme, hosts, as.integer(port), path)
}

#' Enrolled agents wrap the whole listener in TLS; pre-enrollment endpoints
#' are plain HTTP.  Scheme follows certificate presence on the asset record.
cops_agent_scheme <- function(asset) {
  if (is.null(asset)) return("http")
  sstr <- if (exists("cops_registry_str")) cops_registry_str else as.character
  serial <- tryCatch(sstr(asset$certificate_serial), error = function(e) NA)
  fp <- tryCatch(sstr(asset$certificate_fingerprint), error = function(e) NA)
  if ((!is.na(serial) && nzchar(serial)) ||
      (!is.na(fp) && nzchar(fp))) {
    return("https")
  }
  "http"
}

#' CA bundle used to verify agent certificates (the enrollment CA lives on
#' the management host).  NULL when no CA exists yet -> plain http anyway.
cops_agent_ca <- function() {
  if (!exists("cops_agent_ca_paths")) return(NULL)
  ca <- tryCatch(cops_agent_ca_paths()$ca_crt, error = function(e) NULL)
  if (!is.null(ca) && file.exists(ca)) ca else NULL
}

#' Build the management-facing URL for an asset endpoint.  Uses the
#' registered route, TLS when the asset is enrolled.
cops_agent_url <- function(asset, path, port = NULL) {
  host <- cops_agent_route(asset)
  if (is.null(host)) return(NULL)
  host <- sub(":.*$", "", as.character(host))
  if (is.null(port)) port <- cops_agent_port()
  sprintf("%s://%s:%d%s", cops_agent_scheme(asset), host,
          as.integer(port), path)
}

#' Scheme-aware endpoint URL when only a host name/IP is known (legacy
#' exporter call sites).  Enrolled agents serve TLS; everything else stays
#' plain HTTP — identical to the pre-enrollment behaviour.
cops_agent_url_for_host <- function(host, path, port = NULL) {
  host <- sub(":.*$", "", sub("^[^@]+@", "",
                              cops_or_dash(as.character(host), "")))
  if (is.null(port)) port <- cops_agent_port()
  scheme <- "http"
  hit <- if (exists("cops_registry_alias_lookup")) {
    tryCatch(cops_registry_alias_lookup(host), error = function(e) NULL)
  }
  if (!is.null(hit) && exists("cops_registry_get_asset")) {
    asset <- tryCatch(cops_registry_get_asset(hit$asset_id),
                      error = function(e) NULL)
    if (!is.null(asset)) scheme <- cops_agent_scheme(asset)
  }
  sprintf("%s://%s:%d%s", scheme, host, as.integer(port), path)
}

#' TLS args for agent-facing curl calls: CA verify + management client
#' identity for enrolled (https) assets; NULL set for plain-http legacy.
#' cops_agent_mgmt_identity() is defined in R/agent_store.R — when it is
#' unavailable this still returns the CA bundle alone.
cops_agent_tls <- function(asset = NULL) {
  if (!is.null(asset) && !identical(cops_agent_scheme(asset), "https")) {
    return(list(ca = NULL, cert = NULL, key = NULL))
  }
  ca <- cops_agent_ca()
  id <- if (exists("cops_agent_mgmt_identity")) {
    tryCatch(cops_agent_mgmt_identity(), error = function(e) NULL)
  }
  if (is.null(id)) return(list(ca = ca, cert = NULL, key = NULL))
  list(ca = ca, cert = id$cert, key = id$key)
}

#' Lightweight GET helper using the system curl binary.
#'
#' The R `curl` package can fail inside the Shiny process with libcurl
#' "unknown option" errors on this host, while the system `curl` binary is
#' reliable.  Headers with secrets are passed via a temp header file (-H @file)
#' so the token never appears in a process list.
cops_curl_get_json <- function(url, token = "", timeout = 30L, ca = NULL,
                               cert = NULL, key = NULL, resolve = NULL) {
  bin <- Sys.which("curl")
  if (!nzchar(bin)) {
    return(list(ok = FALSE, output = "curl command not found"))
  }
  hdr <- NULL
  hdr_args <- character(0)
  if (nzchar(token)) {
    hdr <- tempfile("cops_hdr_")
    on.exit(unlink(hdr), add = TRUE)
    writeLines(paste0("X-COPS-Token: ", token), hdr)
    hdr_args <- c("-H", shQuote(paste0("@", hdr)))
  }
  ca_args <- if (!is.null(ca) && file.exists(ca))
    c("--cacert", shQuote(ca)) else character(0)
  cert_args <- if (!is.null(cert) && !is.null(key) &&
                   file.exists(cert) && file.exists(key))
    c("--cert", shQuote(cert), "--key", shQuote(key)) else character(0)
  resolve_args <- cops_curl_resolve_args(resolve)
  args <- c("-s", "-S", "-m", as.character(timeout), "--connect-timeout", "10",
            ca_args, cert_args, hdr_args, resolve_args, url)
  out <- system2(bin, args, stdout = TRUE, stderr = TRUE)
  if (!is.null(attr(out, "status"))) {
    return(list(ok = FALSE, output = paste(out, collapse = " ")))
  }
  text <- paste(out, collapse = "\n")
  parsed <- tryCatch(jsonlite::fromJSON(text, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) {
    return(list(ok = FALSE, output = text))
  }
  if (isTRUE(parsed$ok)) {
    return(list(ok = TRUE, output = parsed$data))
  }
  msg <- if (!is.null(parsed$error$message)) parsed$error$message else text
  list(ok = FALSE, output = msg)
}

#' Raw-text variant of cops_curl_get_json for legacy endpoints that return
#' framed/plain bodies rather than the {ok,data} envelope (GET /slurm, /health,
#' /telemetry).  Returns list(ok, text, http_status).
cops_curl_get_text <- function(url, token = "", timeout = 30L, ca = NULL,
                               cert = NULL, key = NULL) {
  bin <- Sys.which("curl")
  if (!nzchar(bin)) {
    return(list(ok = FALSE, text = "", http_status = 0L,
                output = "curl command not found"))
  }
  hdr <- NULL
  hdr_args <- character(0)
  if (nzchar(token)) {
    hdr <- tempfile("cops_hdr_")
    on.exit(unlink(hdr), add = TRUE)
    writeLines(paste0("X-COPS-Token: ", token), hdr)
    hdr_args <- c("-H", shQuote(paste0("@", hdr)))
  }
  ca_args <- if (!is.null(ca) && file.exists(ca))
    c("--cacert", shQuote(ca)) else character(0)
  cert_args <- if (!is.null(cert) && !is.null(key) &&
                   file.exists(cert) && file.exists(key))
    c("--cert", shQuote(cert), "--key", shQuote(key)) else character(0)
  marker <- "___COPS_HTTP_%{http_code}"
  args <- c("-s", "-S", "-m", as.character(timeout), "--connect-timeout", "10",
            "-w", marker,
            ca_args, cert_args, hdr_args, url)
  out <- system2(bin, args, stdout = TRUE, stderr = TRUE)
  if (!is.null(attr(out, "status"))) {
    return(list(ok = FALSE, text = "", http_status = 0L,
                output = paste(out, collapse = " ")))
  }
  text <- paste(out, collapse = "\n")
  status <- suppressWarnings(as.integer(sub(".*___COPS_HTTP_", "", text)))
  if (is.na(status)) status <- 200L
  body <- sub("___COPS_HTTP_[0-9]+$", "", text)
  list(ok = status >= 200L && status < 300L, text = body,
       http_status = status, output = body)
}

#' In-memory cache for per-node exporter discovery status.
.cops_exporter_status_cache <- new.env(parent = emptyenv())

#' Probe a node's native COPS exporter and return a structured status.
#'
#' This function never installs, upgrades, or modifies the remote node.  It is
#' used by discovery and UI status display.
#'
#' Fields mirror the requested discovery contract:
#'   configured, dns_resolved, tcp_reachable, http_reachable, authenticated,
#'   healthy, version, api_version, compatible, last_success, last_failure,
#'   failure_reason.
cops_exporter_status_check <- function(host, port = NULL, token = "", timeout = 15L) {
  ts <- function() format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  base_status <- function(reason = "") list(configured = FALSE, dns_resolved = FALSE,
                              tcp_reachable = FALSE, http_reachable = FALSE,
                              authenticated = FALSE, healthy = FALSE,
                              version = "", api_version = "",
                              compatible = FALSE, last_success = "",
                              last_failure = ts(), failure_reason = reason)
  if (is.null(host) || !nzchar(host)) {
    return(base_status("no host configured"))
  }
  if (is.null(port)) port <- cops_agent_port()
  port <- as.integer(port)

  # DNS resolution check (best-effort; curl will also report DNS failures).
  dns_ok <- tryCatch({
    getent <- Sys.which("getent")
    if (!nzchar(getent)) stop("getent not available")
    out <- system2(getent, c("hosts", host), stdout = TRUE, stderr = TRUE)
    is.null(attr(out, "status")) && length(out) > 0L && nzchar(out[1L])
  }, error = function(e) TRUE)

  url <- cops_agent_url_for_host(host, "/api/v1/health", port)
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, token = token, timeout = timeout,
                            ca = tls$ca, cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) {
    txt <- tolower(cops_or_dash(res$output, ""))
    reason <- if (grepl("403|forbidden|unauthorized|authentication", txt)) {
      "authentication_failed"
    } else if (grepl("could not resolve|name or service not known|no route", txt)) {
      dns_ok <- FALSE
      "dns_failure"
    } else if (grepl("connection refused", txt)) {
      "connection_refused"
    } else if (grepl("timeout|timed out", txt)) {
      "timeout"
    } else if (grepl("network is unreachable|host is down", txt)) {
      "network_unreachable"
    } else {
      "exporter_unreachable"
    }
    return(list(configured = TRUE, dns_resolved = dns_ok,
                tcp_reachable = dns_ok && !reason %in% c("dns_failure", "network_unreachable"),
                http_reachable = FALSE, authenticated = FALSE, healthy = FALSE,
                version = "", api_version = "", compatible = FALSE,
                last_success = "", last_failure = ts(), failure_reason = reason))
  }

  data <- res$output
  version <- cops_or_dash(data$version, "")
  api_version <- cops_or_dash(data$api_version, "")
  healthy <- identical(data$status, "ok") || identical(data$status, "up")
  min_version <- Sys.getenv("COPS_EXPORTER_MIN_VERSION", "")
  compatible <- TRUE
  if (nzchar(min_version) && nzchar(version)) {
    compatible <- utils::compareVersion(version, min_version) >= 0
  }
  list(configured = TRUE, dns_resolved = TRUE, tcp_reachable = TRUE,
       http_reachable = TRUE,
       authenticated = nzchar(token),
       healthy = healthy, version = version, api_version = api_version,
       compatible = compatible, last_success = ts(), last_failure = "",
       failure_reason = "")
}

#' Cached per-node exporter status.
#'
#' Reuses the last `cops_exporter_status_check()` result for the same
#' host/port for `ttl_seconds` to avoid discovery storms during UI polling.
cops_exporter_status <- function(host, port = NULL, token = "", ttl_seconds = 30) {
  key <- paste(cops_or_dash(host, ""), as.integer(port %||% cops_agent_port()), sep = ":")
  now <- as.numeric(Sys.time())
  old <- .cops_exporter_status_cache[[key]]
  if (!is.null(old) && !isTRUE(old$force) && (now - old$time) < ttl_seconds) {
    return(old$value)
  }
  val <- cops_exporter_status_check(host, port = port, token = token)
  .cops_exporter_status_cache[[key]] <- list(time = now, value = val)
  val
}

#' Resolve a node name to its exporter target candidates and return status.
#'
#' Used by the central API (`bin/cops-api`) to answer
#' `GET /api/v1/nodes/<node>/exporter` without exposing credentials or running
#' installation commands.
cops_node_exporter_status <- function(node, token = "", timeout = 15L) {
  node <- cops_validate_node(node)
  if (is.null(node)) {
    return(list(ok = FALSE, error = list(status = "invalid_request",
                                         message = "invalid node name")))
  }
  port <- cops_agent_port()

  hosts <- character(0)
  if (exists("cops_read_inventory", mode = "function")) {
    racks <- tryCatch(cops_read_inventory(), error = function(e) NULL)
    if (!is.null(racks) && "hostname" %in% names(racks)) {
      row <- racks[tolower(racks$hostname) == tolower(node), , drop = FALSE]
      if (nrow(row) == 0L && node %in% racks$hostname) {
        row <- racks[racks$hostname == node, , drop = FALSE]
      }
      if (nrow(row) > 0L) {
        for (field in c("ssh_host", "hostname")) {
          if (field %in% names(row)) {
            h <- cops_or_dash(row[[field]][1L], "")
            if (nzchar(h) && !h %in% hosts) hosts <- c(hosts, h)
          }
        }
      }
    }
  }
  if (length(hosts) == 0L) hosts <- node

  best <- NULL
  best_score <- -1L
  best_h <- ""
  for (h in hosts) {
    st <- cops_exporter_status_check(h, port = port, token = token, timeout = timeout)
    score <- as.integer(st$http_reachable) * 100L +
             as.integer(st$tcp_reachable) * 10L +
             as.integer(st$dns_resolved) * 1L
    if (score > best_score) {
      best <- st
      best_h <- h
      best_score <- score
    }
    if (score >= 100L) break
  }
  list(ok = TRUE, data = c(list(node = node, host = best_h), best),
       error = NULL)
}

#' Discover the Slurm cluster name from a head node's exporter API.
#' Replaces the legacy `ssh <head> "scontrol show config ..."` probe.
cops_exporter_slurm_cluster_name <- function(host, port = NULL) {
  host <- sub("^[^@]+@", "", cops_or_dash(host, ""))
  if (!nzchar(host)) return(NULL)
  if (is.null(port)) port <- cops_agent_port()
  url <- cops_agent_url_for_host(host, "/api/v1/slurm/cluster_name", port)
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, ca = tls$ca, cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) return(NULL)
  name <- cops_or_dash(res$output$cluster_name, "")
  if (nzchar(name)) name else NULL
}

#' Query the Target Agent in-band hardware API.
#'
#' `GET /api/v1/hardware[/<capability>]` — the agent serves OS-native
#' collectors plus local `ipmitool -I open` on its own host; this function
#' never invokes a transport itself.  Per-capability `source`/`provenance`
#' fields are preserved so callers can see which provider produced data.
#'
#' @param host     node hostname or IP to query.
#' @param capability NULL for all, or one of health|inventory|sensors|
#'        thermal|power|firmware|sel|fru|management.
#' @param refresh  bypass the agent-side TTL cache when TRUE.
#' @return list(ok, data, error) — `data` is the capability map (or the
#'         single-capability entry when `capability` is given).
cops_agent_hardware <- function(host, capability = NULL, port = NULL,
                                refresh = FALSE, timeout = 30L) {
  host <- sub("^[^@]+@", "", cops_or_dash(host, ""))
  if (!nzchar(host)) {
    return(list(ok = FALSE, error = list(status = "invalid_request",
                                         message = "no host configured")))
  }
  if (is.null(port)) port <- cops_agent_port()
  allowed <- c("health", "inventory", "sensors", "thermal", "power",
               "firmware", "sel", "fru", "management")
  path <- "/api/v1/hardware"
  if (!is.null(capability) && nzchar(capability)) {
    capability <- tolower(as.character(capability))
    if (!capability %in% allowed) {
      return(list(ok = FALSE, error = list(
        status = "invalid_request",
        message = sprintf("unknown hardware capability '%s'", capability))))
    }
    path <- paste0(path, "/", capability)
  }
  if (isTRUE(refresh)) path <- paste0(path, "?refresh=1")
  url <- cops_agent_url_for_host(host, path, port)
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, timeout = timeout,
                            ca = tls$ca, cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) {
    return(list(ok = FALSE, error = list(
      status = "backend_failure",
      message = cops_or_dash(res$error$message %||% res$output,
                             "hardware endpoint unreachable"))))
  }
  body <- res$output
  # cops_curl_get_json already unwraps the envelope: `body` is the data
  # payload.  Single-capability data still carries its own ok flag (the
  # envelope stays ok even when the capability is unsupported); the
  # aggregate payload is {generated_at, capabilities, providers} and has
  # no top-level ok — require the capabilities map instead.
  if (!is.null(capability)) {
    if (!isTRUE(body$ok)) {
      return(list(ok = FALSE, error = body$error %||%
                    list(status = "backend_failure",
                         message = cops_or_dash(body$message,
                                                "hardware capability failed"))))
    }
    return(list(ok = TRUE, data = body$data, error = NULL))
  }
  if (is.null(body$capabilities)) {
    return(list(ok = FALSE, error = list(
      status = "backend_failure",
      message = "hardware endpoint returned malformed data")))
  }
  list(ok = TRUE, data = body, error = NULL)
}

#' Fetch `scontrol show job <jobid>` details from a cluster head exporter.
cops_exporter_slurm_job_detail <- function(cluster, jobid) {
  ep <- cops_cluster_exporter(cluster)
  if (is.null(ep) || !nzchar(ep$host)) {
    return(list(ok = FALSE, output = sprintf("Cluster '%s' has no exporter host", cluster)))
  }
  url <- cops_agent_url_for_host(ep$host, sprintf(
    "/api/v1/slurm/jobs/%s",
    utils::URLencode(jobid, reserved = TRUE)), ep$port)
  tls <- cops_agent_tls()
  cops_curl_get_json(url, ca = tls$ca, cert = tls$cert, key = tls$key)
}

#' Fetch the original sbatch script for a job from a cluster head exporter.
cops_exporter_slurm_job_script <- function(cluster, jobid) {
  ep <- cops_cluster_exporter(cluster)
  if (is.null(ep) || !nzchar(ep$host)) {
    return(list(ok = FALSE, output = sprintf("Cluster '%s' has no exporter host", cluster)))
  }
  token <- cops_exporter_token()
  if (!nzchar(token)) {
    return(list(ok = FALSE, output = "Exporter token is not configured"))
  }
  url <- cops_agent_url_for_host(ep$host, sprintf(
    "/api/v1/slurm/jobs/%s/script",
    utils::URLencode(jobid, reserved = TRUE)), ep$port)
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, token = token, ca = tls$ca,
                            cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) return(res)
  if (!is.null(res$output$script)) {
    return(list(ok = TRUE, output = res$output$script))
  }
  list(ok = FALSE, output = "script not found in exporter response")
}

cops_slurm_maintain <- function(node, action, reason = "", actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, output = "Invalid node name"))
  # Drain/resume are operator actions — there is no skip_auth path.  The
  # API boundary authorizes first; this is the collector-side re-check so
  # direct invocation stays safe.
  if (!identical(tryCatch(cops_auth_mode(), error = function(e) "LOCKDOWN"),
                 "NORMAL")) {
    return(list(ok = FALSE, output = "Maintenance operations are locked by authentication policy"))
  }

  capability <- if (identical(action, "drain")) "node:drain" else
    if (identical(action, "resume")) "node:resume" else ""
  if (!nzchar(capability)) return(list(ok = FALSE, output = "Invalid maintenance action"))
  if (!is.character(actor) || length(actor) != 1L || !nzchar(actor) ||
      !isTRUE(tryCatch(cops_is_authorized(actor, capability), error = function(e) FALSE))) {
    return(list(ok = FALSE, output = "Maintenance action is not authorized"))
  }
  if (isTRUE(cops_cache_time_machine_active())) {
    return(list(ok = FALSE,
                output = "Maintenance actions are locked while Time Machine is active"))
  }

  data <- cops_cache_read_live()
  key <- if (!is.null(data) && is.list(data$nodes)) cops_resolve_node(node, data$nodes) else NULL
  if (is.null(key)) {
    return(list(ok = FALSE, output = "Node not in trusted inventory"))
  }
  node <- key
  if (cops_is_head_node(node)) {
    return(list(ok = FALSE, output = "Slurm drain/resume is not permitted for head nodes"))
  }

  raw_cluster <- cops_or_dash(data$nodes[[node]]$cluster, "")
  cluster <- cops_cluster_internal(raw_cluster)
  if (is.null(cluster)) {
    return(list(ok = FALSE, output = sprintf(
      "Cluster '%s' has no known Slurm head host",
      if (nzchar(raw_cluster)) raw_cluster else "unknown")))
  }
  # Exporter host resolution is delegated to cops_cluster_exporter() inside
  # cops_exporter_slurm_action(); no separate COPS_SLURM_HEADS lookup is needed.

  # scontrol expects the authoritative Slurm NodeName.  The Identity
  # Resolver supplies it when an agent/Slurm identity-map has registered;
  # otherwise the compatibility transform applies (and is logged).
  slurm_node <- cops_resolve_slurm_node_name(node)

  # Validate drain reason — reject shell metacharacters
  clean_reason <- ""
  if (action == "drain") {
    clean_reason <- cops_validate_drain_reason(reason)
    if (is.null(clean_reason)) {
      return(list(ok = FALSE, output = "Invalid drain reason: contains forbidden characters"))
    }
    if (!nzchar(clean_reason)) clean_reason <- "maintenance"
  }

  # Transport: HTTP POST to the head node's exporter Slurm extension, which
  # runs `scontrol update` locally on the Slurm management host.  No SSH.
  res <- cops_exporter_slurm_action(cluster, slurm_node, action,
                                    reason = clean_reason, actor = actor)
  list(ok = isTRUE(res$ok), output = cops_or_dash(res$output, ""),
       exit_code = res$exit_code)
}

cops_ipmi_power <- function(node, cmd, actor = "", skip_auth = FALSE,
                            expected_evidence_id = NULL,
                            executor = exec_local_bash,
                            timeout = NULL, oob = FALSE) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, output = "Invalid node name"))
  if (!cmd %in% names(COPS_POWER_COMMANDS)) return(list(ok = FALSE, output = "Invalid power command"))
  # skip_auth is honored ONLY for read-only "stat": the fleet collector
  # refreshes power state inside an already-authorized collection cycle,
  # so a UI maintenance lock must not blank fleet power data.  Control
  # commands always authorize the actor — this flag can never skip a
  # power mutation.  Internal stat NEVER takes the OOB plane: LANplus is
  # operator-triggered control only, never a telemetry fallback.
  internal_stat <- isTRUE(skip_auth) && identical(cmd, "stat")
  if (internal_stat) oob <- FALSE
  if (!internal_stat &&
      !identical(tryCatch(cops_auth_mode(), error = function(e) "LOCKDOWN"),
                 "NORMAL")) {
    return(list(ok = FALSE, output = "Power operations are locked by authentication policy",
                interlock_reason = "auth_mode_locked"))
  }

  # Under oob_collection=enabled ALL BMC power is the out-of-band control
  # plane (FreeIPMI ipmipower) — the agent in-band path is retired, so a
  # powered-off host can still be powered on.  `oob_effective` folds the
  # operator's explicit oob=TRUE choice with the retired-transport default.
  oob_effective <- isTRUE(oob) ||
    (exists("cops_oob_collection_mode", mode = "function") &&
     identical(cops_oob_collection_mode(), "enabled"))

  if (cmd != "stat") {
    if (oob_effective) {
      # OOB control plane: the dedicated oob.power.<cmd> permission, not
      # bmc:power.  The provider re-checks it at execution.
      perm <- COPS_PERMISSIONS[[paste0("oob.power.", cmd)]]
      if (is.null(perm) ||
          !is.character(actor) || length(actor) != 1L || !nzchar(actor) ||
          !isTRUE(tryCatch(cops_is_permitted(actor, perm),
                           error = function(e) FALSE))) {
        return(list(ok = FALSE, output = "OOB power action is not authorized."))
      }
    } else if (!is.character(actor) || length(actor) != 1L || !nzchar(actor) ||
        !isTRUE(tryCatch(cops_is_authorized(actor, "bmc:power"), error = function(e) FALSE))) {
      return(list(ok = FALSE, output = "Power action is not authorized."))
    }
    decision <- cops_power_live_decision(node, oob = oob_effective)
    if (!isTRUE(decision$allowed)) {
      return(list(ok = FALSE, output = decision$message,
                  interlock_reason = decision$reason))
    }
    if (!is.null(expected_evidence_id) &&
        !identical(as.character(expected_evidence_id), decision$evidence_id)) {
      return(list(ok = FALSE,
                  output = "Maintenance evidence changed before execution; action cancelled.",
                  interlock_reason = "evidence_changed"))
    }
    key <- decision$node
    if (oob_effective) {
      # Explicit OOB dispatch — the single FreeIPMI control-plane boundary.
      res <- cops_oob_power(key, cmd, actor = actor)
      if (!isTRUE(res$ok)) {
        err <- res$error
        return(list(ok = FALSE,
                    command = paste("oob power", cmd, key),
                    output = cops_or_dash(err$message, "OOB power action failed"),
                    state = cops_or_dash(err$status, "ipmi_command_failed"),
                    exit_code = -1L))
      }
      return(list(ok = TRUE,
                  command = paste("oob power", cmd, key),
                  output = sprintf("OOB (FreeIPMI) power %s dispatched to %s",
                                   cmd, res$data$bmc),
                  state = cops_or_dash(res$data$state, ""),
                  exit_code = 0L))
    }
  } else {
    data <- cops_cache_read_live()
    if (is.null(data) || is.null(data$nodes)) {
      return(list(ok = FALSE, output = "Live node cache not available"))
    }
    key <- cops_resolve_node(node, data$nodes)
    if (is.null(key)) return(list(ok = FALSE, output = "Node not in trusted inventory"))
    if (oob_effective) {
      # Read-only chassis status through the same FreeIPMI boundary.
      res <- cops_oob_power(key, "status", actor = actor)
      if (!isTRUE(res$ok)) {
        err <- res$error
        return(list(ok = FALSE,
                    command = paste("oob power stat", key),
                    output = cops_or_dash(err$message, "OOB power status failed"),
                    state = cops_or_dash(err$status, "ipmi_command_failed"),
                    exit_code = -1L))
      }
      return(list(ok = TRUE,
                  command = paste("oob power stat", key),
                  output = cops_or_dash(res$data$raw, ""),
                  state = cops_or_dash(res$data$state, ""),
                  exit_code = 0L))
    }
  }

  # LEGACY PATH (oob_collection shadow/disabled only): map power commands to
  # agent chassis-power actions — `stat` GETs /api/v1/hardware/power and
  # mutations POST to it.  This endpoint exists only on pre-migration agents;
  # once the fleet upgrades, this branch can never succeed — the OOB plane
  # above is the production path.
  agent_action <- switch(cmd,
    "on"     = "on",
    "off"    = "off",
    "reset"  = "reset",
    "stat"   = "status",
    "cycle"  = "cycle",
    cmd)

  tls <- cops_agent_tls()
  timeout_s <- if (is.null(timeout)) COPS_CONFIG$ssh_timeout else timeout
  if (identical(agent_action, "status")) {
    url <- cops_agent_url_for_host(key, "/api/v1/hardware/power")
    res <- cops_curl_get_json(url, token = cops_exporter_token(),
                              timeout = timeout_s,
                              ca = tls$ca, cert = tls$cert, key = tls$key)
    if (!isTRUE(res$ok)) {
      state <- if (grepl("timed out|timeout", cops_or_dash(res$output, ""),
                         ignore.case = TRUE)) "timeout" else "agent_offline"
      return(list(ok = FALSE,
                  command = paste("agent power", cmd, key),
                  output = cops_or_dash(res$output, "agent unreachable"),
                  state = state, exit_code = -1L))
    }
    out <- res$output
    # Envelope-unwrapped entry: {ok, source, data:{state,raw}, provenance}.
    payload <- if (is.list(out) && is.list(out$data)) out$data else list()
    raw_state <- cops_or_dash(payload$state,
                              cops_or_dash(out$state, ""))
    power <- cops_ipmi_power_state(cops_or_dash(payload$raw, ""), raw_state)
    return(list(ok = TRUE,
                command = paste("agent power", cmd, key),
                output = if (is.list(out)) jsonlite::toJSON(out, auto_unbox = TRUE) else as.character(out),
                state = power, exit_code = 0L))
  }

  url <- cops_agent_url_for_host(key, "/api/v1/hardware/power")
  body <- jsonlite::toJSON(list(action = agent_action), auto_unbox = TRUE)
  res <- cops_curl_post_json(url, cops_exporter_token(), as.character(body),
                             raw = TRUE, timeout = timeout_s,
                             ca = tls$ca, cert = tls$cert, key = tls$key)
  output <- if (is.list(res$output)) {
    cops_or_dash(res$output$detail,
                 cops_or_dash(res$output$message,
                              jsonlite::toJSON(res$output, auto_unbox = TRUE)))
  } else {
    cops_or_dash(res$output, "")
  }
  if (!isTRUE(res$ok)) {
    state <- if (grepl("timed out|timeout", output, ignore.case = TRUE)) "timeout"
             else if (grepl("not.supported|unsupported", output, ignore.case = TRUE)) "not_supported"
             else "agent_offline"
    return(list(ok = FALSE,
                command = paste("agent power", cmd, key),
                output = if (nzchar(output)) output else "agent unreachable",
                state = state, exit_code = -1L))
  }
  list(ok = TRUE,
       command = paste("agent power", cmd, key),
       output = output,
       state = "commanded",
       exit_code = 0L)
}

# --- SOL console (Serial-over-LAN) — RETIRED ---------------------------------
#
# SOL required `ipmitool -I lanplus -H <bmc>` from the management host —
# network IPMI, which this architecture prohibits.  There is no in-band
# SOL path: the serial console payload lives behind the BMC and cannot be
# reached through the OS.  The entry points below remain so stale callers
# and session cleanup still work, but every start attempt reports an
# honest unsupported state until a future dedicated OOB provider exists.

#' Build the fixed remote wrapper for an encoded command.
#'
#' The payload is base64, so it contains no shell metacharacters.  The decoded
#' script is stored in a unique mode-0600 file and removed on every normal or
#' signalled exit.  A former fixed /tmp filename allowed concurrent sessions
#' to overwrite one another and left command material behind.
cops_ssh_remote_script <- function(encoded) {
  encoded <- as.character(encoded)[1L]
  if (!nzchar(encoded) || !grepl("^[A-Za-z0-9+/=]+$", encoded)) {
    stop("Invalid encoded remote command")
  }
  paste0(
    "umask 077; ",
    "_cops_tmp=$(mktemp \"${TMPDIR:-/tmp}/cops-remote.XXXXXX\") || exit 70; ",
    "trap 'rm -f -- \"$_cops_tmp\"' EXIT HUP INT TERM; ",
    "printf '%s' ", encoded, " | base64 -d >\"$_cops_tmp\" || exit 71; ",
    "bash \"$_cops_tmp\""
  )
}

#' Build a tmux-safe SSH terminal session name from a node name.
cops_ssh_term_session_name <- function(node) {
  node <- cops_validate_node(node)
  if (is.null(node) || !nzchar(node)) node <- "0"
  node <- gsub("[^A-Za-z0-9_.:-]", "", node)
  if (!nzchar(node)) node <- "0"
  paste0("cops-ssh-", node)
}

#' Start a detached SSH terminal session in tmux.
#'
#' SSHes from the COPS management node directly to the target node, giving the operator an
#' interactive shell.  Like SOL, the tmux session is keyed on the node name
#' (Proxmox-style detachable).  Closing the browser does NOT kill the session;
#' only cops_ssh_term_stop() tears it down.
cops_ssh_term_start <- function(node) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, error = "Invalid node name"))
  session <- cops_ssh_term_session_name(node)
  # Reuse existing session (detachable)
  has <- system2("tmux", c("has-session", "-t", session),
                 stdout = FALSE, stderr = FALSE, wait = TRUE)
  if (identical(as.integer(has), 0L)) {
    return(list(ok = TRUE, session = session, output = "SSH session already running (reattached)"))
  }

  # Resolve the SSH target from the merged cache.  ssh_host is the actual
  # Slurm/scheduling host name (and for head/infrastructure nodes it is
  # usually the same as the host name).  Names are facts — no 't'-insert
  # or any other naming-convention transform is ever applied.
  data <- cops_cache_read()
  if (is.null(data) || is.null(data$nodes)) {
    return(list(ok = FALSE, error = "Node cache not available"))
  }
  key <- cops_resolve_node(node, data$nodes)
  if (is.null(key)) {
    return(list(ok = FALSE, error = "Node not in trusted inventory"))
  }
  # The Identity Resolver's verified ssh_host wins when an agent has
  # registered one; the merged ssh_host remains the fallback.
  ssh_target <- ""
  if (exists("cops_identity_ssh_host")) {
    ssh_target <- tryCatch(cops_identity_ssh_host(node),
                           error = function(e) "")
  }
  if (!nzchar(ssh_target)) {
    ssh_target <- cops_or_dash(data$nodes[[key]]$ssh_host, "")
  }
  if (!nzchar(ssh_target)) ssh_target <- key
  if (!nzchar(ssh_target)) {
    return(list(ok = FALSE, error = "Cannot resolve SSH target"))
  }

  # Direct SSH from the COPS management node to the node with a PTY.
  # StrictHostKeyChecking=accept-new auto-accepts the compute node's host key
  # on first connection (private network) but still rejects CHANGED keys for
  # known hosts.  This is NOT the same as StrictHostKeyChecking=no, which
  # disables all verification.
  ssh_cmd <- sprintf(
    "ssh -tt -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new %s",
    shQuote(ssh_target))
  res <- system2("tmux", c("new-session", "-d", "-s", session, "-x", "200", "-y", "50",
                           ssh_cmd),
                 stdout = TRUE, stderr = TRUE, wait = TRUE)
  status <- attr(res, "status")
  if (!is.null(status) && !identical(as.integer(status), 0L)) {
    return(list(ok = FALSE, error = paste(res, collapse = " ")))
  }
  # Give ssh a moment to connect; if the session is already gone, it failed
  # (unreachable host, key, or permission).
  Sys.sleep(1.5)
  has <- system2("tmux", c("has-session", "-t", session),
                 stdout = FALSE, stderr = FALSE, wait = TRUE)
  if (!identical(as.integer(has), 0L)) {
    return(list(ok = FALSE, error = "SSH session exited immediately (host unreachable, key, or permission)"))
  }
  list(ok = TRUE, session = session, output = "SSH terminal started")
}

#' Stop an SSH terminal session (kill the tmux session).
cops_ssh_term_stop <- function(node) {
  session <- cops_ssh_term_session_name(node)
  if (identical(as.integer(system2("tmux", c("has-session", "-t", session),
                                   stdout = FALSE, stderr = FALSE, wait = TRUE)), 0L)) {
    system2("tmux", c("kill-session", "-t", session),
            stdout = FALSE, stderr = FALSE, wait = FALSE)
  }
  list(ok = TRUE, session = session, output = "SSH terminal stopped")
}

#' Capture text from an SSH terminal tmux session.
cops_ssh_term_capture <- function(node) {
  session <- cops_ssh_term_session_name(node)
  if (!identical(as.integer(system2("tmux", c("has-session", "-t", session),
                                    stdout = FALSE, stderr = FALSE, wait = TRUE)), 0L)) {
    return(NULL)
  }
  res <- system2("tmux", c("capture-pane", "-t", session, "-p", "-S", "-500"),
                 stdout = TRUE, stderr = FALSE, wait = TRUE)
  paste(res, collapse = "\n")
}

#' Send text or a special key to an SSH terminal tmux session.
cops_ssh_term_send <- function(node, key, literal = FALSE) {
  session <- cops_ssh_term_session_name(node)
  if (!identical(as.integer(tryCatch(
    system2("tmux", c("has-session", "-t", session),
            stdout = FALSE, stderr = FALSE, wait = TRUE),
    error = function(e) 1L)), 0L)) {
    return(list(ok = FALSE, error = "No active SSH terminal session"))
  }
  res <- tryCatch({
    if (literal) {
      system2("tmux", c("send-keys", "-t", session, "-l", key),
              stdout = TRUE, stderr = TRUE, wait = TRUE)
    } else {
      system2("tmux", c("send-keys", "-t", session, key),
              stdout = TRUE, stderr = TRUE, wait = TRUE)
    }
  }, error = function(e) {
    structure(e$message, status = 1L)
  })
  status <- attr(res, "status")
  ok <- is.null(status) || identical(as.integer(status), 0L)
  list(ok = ok, error = if (!ok && length(res)) paste(res, collapse = " ") else NULL)
}

#' Build a tmux-safe SOL session name from a node name.
#'
#' Sessions are keyed on the NODE (not the Shiny session token) so the SOL
#' console is detachable Proxmox-style: closing the Shiny drawer or losing the
#' browser tab does NOT kill the tmux session.  Reopening the drawer for the
#' same node reattaches to the existing session.  Only an explicit "Stop SOL"
#' tears down the tmux session and deactivates SOL on the BMC.
cops_sol_session_name <- function(node) {
  node <- tryCatch(cops_validate_node(node), error = function(e) NULL)
  node <- cops_or_dash(as.character(node), "")
  if (!nzchar(node)) node <- "0"
  node <- gsub("[^A-Za-z0-9_.:-]", "", node)
  if (!nzchar(node)) node <- "0"
  paste0("cops-sol-", node)
}

#' Build the local bash command that runs ipmitool sol on the COPS management node.
#'
#' For `op = "activate"` the command first deactivates any existing SOL session
#' on the BMC, sleeps briefly, then activates.  This makes the Connect button
#' idempotent: pressing it when SOL is already active does not error with
#' "SOL payload already active" — it cleanly re-establishes the session.
#'
#' The returned string is a raw bash script body.  The Python one-liner that
#' reads the root-only credential file is already `shQuote()`d so the shell
#' parses it as a single argument.  The password is exported for `ipmitool -E`
#' and never appears on a command line.
cops_asset_name_candidates <- function(node) {
  # Every name an asset may be keyed under in flat config files
  # (bmc_map.txt, bmc_creds.json): canonical + registry facts + aliases.
  cands <- c(node)
  if (exists("cops_registry_canonical_names"))
    cands <- c(cands, tryCatch(cops_registry_canonical_names(node),
                             error = function(e) character(0)))
  if (exists("cops_resolve_asset")) {
    res <- tryCatch(cops_resolve_asset(node), error = function(e) NULL)
    a <- res$asset %||% NULL
    if (!is.null(a)) {
      cands <- c(cands,
        cops_registry_str(a$inventory_name), cops_registry_str(a$os_hostname),
        cops_registry_str(a$slurm_name), cops_registry_str(a$slurm_hostname),
        cops_registry_str(a$fqdn), cops_registry_str(a$ssh_host))
      al <- tryCatch(cops_registry_aliases_for(a$asset_id),
                     error = function(e) NULL)
      if (!is.null(al) && nrow(al)) cands <- c(cands, al$alias)
    }
  }
  unique(cands[!is.na(cands) & nzchar(cands)])
}

#' SOL runs through the LANplus OOB provider ONLY.
#'
#' Serial-over-LAN is an interactive console payload — it is never a
#' telemetry transport and never runs without an explicit, authorized user
#' action.  The single execution boundary is
#' R/services/oob_service.R (CopsOobProvider): `ipmitool -I lanplus … sol
#' activate` inside a node-keyed tmux PTY, credentials resolved from the
#' root-only credential store by the spawned process itself.
COPS_SOL_UNAVAILABLE <- paste(
  "SOL console unavailable: no out-of-band provider is enabled or no",
  "verified BMC endpoint/credential exists for this asset.")

cops_sol_remote_command <- function(node, op = "activate") {
  # Retained signature for stale call sites — the raw-command helper is gone.
  # All LANplus execution goes through cops_oob_exec() in oob_service.R.
  ""
}

#' Start a SOL session through the LANplus OOB provider.
#'
#' The tmux session keying is preserved (detachable console; reconnects
#' reattach to the same node-keyed session).  Returns state "already_active"
#' when the BMC reports an existing payload so the UI can offer an explicit,
#' authorized "deactivate existing session" path.
cops_sol_start <- function(node, token = NULL, actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, error = "Invalid node name"))
  if (exists("cops_oob_sol_start", mode = "function")) {
    return(cops_oob_sol_start(node, actor = actor))
  }
  list(ok = FALSE, error = COPS_SOL_UNAVAILABLE,
       session = cops_sol_session_name(node), state = "not_supported")
}

#' Stop the SOL tmux session and deactivate the BMC SOL payload.
#'
#' This is the only function that tears down a SOL session.  The tmux session
#' is killed and the BMC SOL payload is explicitly deactivated so the serial
#' port is freed for other operators or future sessions.
cops_sol_stop <- function(node, token = NULL) {
  session <- cops_sol_session_name(node)
  # Stop ipmitool gracefully inside the tmux pane.  The '~.' escape sequence
  # makes ipmitool exit the SOL session and sends the BMC a Deactivate Payload
  # command, so the serial port is freed.  Give ipmitool a moment to exit, then
  # tear down the tmux session if it is still present.
  if (identical(as.integer(system2("tmux", c("has-session", "-t", session),
                                   stdout = FALSE, stderr = FALSE, wait = TRUE)), 0L)) {
    system2("tmux", c("send-keys", "-t", session, "-l", "~."),
            stdout = FALSE, stderr = FALSE, wait = TRUE)
    Sys.sleep(0.5)
    system2("tmux", c("kill-session", "-t", session),
            stdout = FALSE, stderr = FALSE, wait = TRUE)
  }
  # Best-effort BMC-side deactivate in case the pane died without sending
  # '~.' — frees the serial payload for future sessions.  Metadata-only
  # credential resolution; the one-shot command goes through the provider
  # boundary like every other LANplus call.
  if (exists("cops_oob_endpoint", mode = "function") &&
      exists("cops_oob_exec", mode = "function")) {
    ep <- tryCatch(cops_oob_endpoint(node), error = function(e) NULL)
    if (isTRUE(ep$ok) && isTRUE(ep$cred$ok) && nzchar(ep$bmc_user)) {
      tryCatch(cops_oob_exec(ep, "sol.deactivate", timeout = 10),
               error = function(e) NULL)
    }
  }
  # Remove the per-node launcher script (contains no secret — belt & braces).
  log_dir <- tryCatch(cops_site()$console_log_dir, error = function(e) "")
  if (nzchar(cops_or_dash(log_dir, ""))) {
    unlink(file.path(log_dir, sprintf("%s.sh", session)))
  }
  list(ok = TRUE, session = session, output = "SOL session stopped")
}

#' Return the current tmux pane text for a SOL session, or NULL if missing.
cops_sol_capture <- function(node) {
  session <- cops_sol_session_name(node)
  if (!identical(as.integer(system2("tmux", c("has-session", "-t", session),
                                    stdout = FALSE, stderr = FALSE, wait = TRUE)), 0L)) {
    return(NULL)
  }
  res <- system2("tmux", c("capture-pane", "-t", session, "-p", "-S", "-500"),
                 stdout = TRUE, stderr = TRUE, wait = TRUE)
  if (length(res) == 0) return("")
  paste(res, collapse = "\n")
}

#' Send literal text or a special key sequence to a SOL tmux session.
#' `key` is sent with `tmux send-keys` either as a literal string or as a tmux
#' key name (Enter, Escape, C-c, C-d, C-z, etc.).
#' Wrapped in tryCatch so a tmux failure never crashes the Shiny session.
cops_sol_send <- function(node, key, literal = FALSE) {
  session <- cops_sol_session_name(node)
  if (!identical(as.integer(tryCatch(
    system2("tmux", c("has-session", "-t", session),
            stdout = FALSE, stderr = FALSE, wait = TRUE),
    error = function(e) 1L)), 0L)) {
    return(list(ok = FALSE, error = "No active SOL session"))
  }
  res <- tryCatch({
    if (literal) {
      system2("tmux", c("send-keys", "-t", session, "-l", key),
              stdout = TRUE, stderr = TRUE, wait = TRUE)
    } else {
      system2("tmux", c("send-keys", "-t", session, key),
              stdout = TRUE, stderr = TRUE, wait = TRUE)
    }
  }, error = function(e) {
    structure(e$message, status = 1L)
  })
  status <- attr(res, "status")
  ok <- is.null(status) || identical(as.integer(status), 0L)
  list(ok = ok,
       error = if (!ok && length(res)) paste(res, collapse = " ") else NULL)
}

#' Parse raw `ipmitool sel elist` text into a list of event objects.
#'
#' The IPMI collector stores SEL as `sel.raw` (raw text) with `sel.count`
#' but does not always populate `sel.events`.  This parser converts the
#' raw text into the same event structure used by the live collector:
#'   list(record_id, severity, timestamp, sensor, description, state)
#'
#' Format: "ID | Date | Time | Sensor | Description | State"
#' Severity is derived from the description + sensor + state text.
cops_parse_sel_raw <- function(raw) {
  if (is.null(raw) || !nzchar(raw)) return(list())
  lines <- strsplit(raw, "\n", fixed = TRUE)[[1]]
  events <- list()
  for (line in lines) {
    line <- trimws(line)
    if (!nzchar(line)) next
    if (grepl("SEL has no entries", line, ignore.case = TRUE)) next
    parts <- strsplit(line, "|", fixed = TRUE)[[1]]
    parts <- trimws(parts)
    if (length(parts) < 6) next
    date_str <- parts[2]
    time_str <- parts[3]
    ts <- if (nzchar(date_str) || nzchar(time_str))
      trimws(paste(date_str, time_str)) else ""
    sensor <- parts[4]
    desc <- parts[5]
    state <- parts[6]
    combined <- tolower(paste(desc, sensor))
    state_lower <- tolower(state)
    sev <- if (grepl("deasserted", state_lower)) {
      "Recovered"
    } else if (grepl("non-critical|non critical", combined)) {
      "Warning"
    } else if (grepl("critical", combined)) {
      "Critical"
    } else if (grepl("warning", combined)) {
      "Warning"
    } else {
      "Info"
    }
    events <- c(events, list(list(
      record_id = parts[1],
      severity = sev,
      timestamp = ts,
      sensor = sensor,
      description = desc,
      state = state
    )))
  }
  events
}

#' Get SEL events from a node, parsing sel.raw if sel.events is missing.
cops_sel_events <- function(sel) {
  if (is.null(sel)) return(list())
  events <- sel$events
  if (!is.null(events) && length(events) > 0) return(events)
  # Fallback: parse sel.raw
  cops_parse_sel_raw(sel$raw)
}

# --- transport --------------------------------------------------------------

#' Extract the framed JSON document from mixed output.
#'
#' Every host in this environment prints a multi-line legal login banner on SSH
#' connection, which lands in the middle of stdout. The collector therefore
#' frames its JSON with explicit markers; we slice between them rather than
#' guessing where the banner ends.
cops_extract_json <- function(lines) {
  if (length(lines) == 0) return(NULL)
  start <- which(trimws(lines) == JSON_BEGIN)
  end   <- which(trimws(lines) == JSON_END)
  if (length(start) == 0 || length(end) == 0) return(NULL)
  start <- start[1]; end <- end[length(end)]
  if (end <= start + 1) return(NULL)
  paste(lines[(start + 1):(end - 1)], collapse = "\n")
}

#' Run the collector locally on the COPS management node.
#'
#' The rack layout is NOT passed to the backend: it is loaded locally by
#' rack_config.R and merged into the snapshot in app.R.  This keeps the rack
#' file on the COPS management node without writing anything to the Slurm head nodes.
# The legacy SSH collection transport (cops_transport_ssh /
# COPS_USE_TRANSPORT_SSH) is RETIRED and removed — COPS is API-first;
# SSH remains only for the interactive console and manual operator
# bootstrap, never data collection.

#' Shared service token for the COPS backend API.
#'
#' Resolution order: COPS_API_TOKEN env var, then the token file named by
#' COPS_API_TOKEN_FILE (default /etc/cops-hpc-ops/api.token).  Empty means the
#' backend is running without a token (loopback-only deployments).
#' The token never leaves the server — it is added as an HTTP header and is
#' never placed in URLs, logs, or audit metadata.
cops_api_token <- function() {
  tok <- Sys.getenv("COPS_API_TOKEN", "")
  if (nzchar(tok)) return(tok)
  f <- Sys.getenv("COPS_API_TOKEN_FILE",
                  if (exists("cops_site")) cops_site()$api_token_file
                  else "/etc/cops-hpc-ops/api.token")
  if (nzchar(f) && file.exists(f)) {
    line <- tryCatch(readLines(f, warn = FALSE, n = 1L), error = function(e) "")
    return(trimws(line))
  }
  ""
}

#' HTTP/HTTPS transport to the COPS backend API.
#'
#' Sends {command, args} to POST {api_base}/api/v1/commands and returns the
#' same list(lines, status) contract as cops_transport_ssh() so callers and
#' cops_call() handle both transports identically.  The backend always
#' answers with a JSON envelope, so the body is framed between the shared
#' sentinels for cops_extract_json() to pick up — even on HTTP errors, where
#' the body carries the normalized error object.
#' The live COPS session token for the current Shiny session ("" outside a
#' reactive domain — service/CLI contexts then send no session header).
#' The token is registered on session$userData at login; reading it through
#' getDefaultReactiveDomain() binds the call to the calling session only.
cops_session_assertion_token <- function() {
  dom <- tryCatch(
    if (requireNamespace("shiny", quietly = TRUE))
      shiny::getDefaultReactiveDomain() else NULL,
    error = function(e) NULL)
  tok <- tryCatch(dom$userData$cops_session_token, error = function(e) NULL)
  val <- tryCatch(if (is.function(tok)) tok() else tok, error = function(e) NULL)
  if (is.character(val) && length(val) == 1L && nzchar(val)) val else ""
}

#' Shared secret for a service:<name> actor (COPS_SERVICE_KEY >
#' site$service_key_file contents > documented default path).
cops_service_key <- function() {
  key <- Sys.getenv("COPS_SERVICE_KEY", "")
  if (nzchar(key)) return(trimws(key))
  path <- tryCatch(cops_site()$service_key_file, error = function(e) "")
  if (!nzchar(path)) path <- "/etc/cops-hpc-ops/service.key"
  key <- tryCatch(
    paste(readLines(path, warn = FALSE), collapse = ""),
    error = function(e) "")
  trimws(key)
}

#' Raw HMAC key shared with bin/cops-api for actor assertions
#' (COPS_ACTOR_KEY_FILE > site$actor_key_file > the documented default).
cops_actor_key <- function() {
  path <- Sys.getenv("COPS_ACTOR_KEY_FILE", "")
  if (!nzchar(path)) {
    path <- tryCatch(cops_site()$actor_key_file, error = function(e) "")
  }
  if (!nzchar(path)) path <- "/etc/cops-hpc-ops/actor.key"
  key <- tryCatch(
    paste(readLines(path, warn = FALSE), collapse = ""),
    error = function(e) "")
  trimws(key)
}

#' Mint an X-COPS-Actor-Assertion value — the service-side counterpart of
#' X-COPS-Session for contexts with no Shiny session (refresh service,
#' headless workers).  The HMAC binds the actor to this exact request:
#' username, optional session hash, issued/expiry, a single-use jti,
#' method, path, and the sha256 of the raw JSON body — so a captured
#' assertion cannot be replayed against a different command or payload,
#' and cannot be replayed at all once its jti is consumed.  Format must
#' match the _actor_assertion_user() validator in bin/cops-api.
cops_actor_assertion <- function(username, method, path, body_raw = charToRaw("{}"),
                                 session_hash = "", ttl = 120) {
  key <- cops_actor_key()
  if (!nzchar(key)) return("")
  now <- as.numeric(Sys.time())
  # CSPRNG jti — the API consumes each jti once (replay is refused).
  jti <- as.character(openssl::sha256(openssl::rand_bytes(24)))
  claims <- list(
    u = username, sid = session_hash,
    iat = floor(now), exp = floor(now + ttl), jti = jti,
    m = toupper(method), p = path,
    b = as.character(openssl::sha256(body_raw)))
  payload <- jsonlite::toJSON(claims, auto_unbox = TRUE)
  payload_b64 <- gsub("=", "",
                      openssl::base64_encode(charToRaw(as.character(payload))))
  payload_b64 <- chartr("+/", "-_", payload_b64)
  sig <- as.character(openssl::sha256(charToRaw(payload_b64),
                                      key = charToRaw(key)))
  paste0(payload_b64, ".", sig)
}

cops_transport_http <- function(args, actor = "", reason = "", timeout = NULL,
                                base = NULL, payload = NULL) {
  base <- sub("/+$", "", trimws(
    if (length(base) && nzchar(as.character(base)[1L]))
      as.character(base)[1L] else cops_or_dash(COPS_CONFIG$api_base, "")))
  if (!nzchar(base)) stop("COPS_API_BASE is not configured")
  url <- paste0(base, "/api/v1/commands")
  command <- as.character(args[1])
  rest <- if (length(args) > 1L) as.list(as.character(args[-1L])) else list()
  req <- list(command = command, args = rest,
              reason = as.character(reason)[1])
  if (!is.null(payload)) req$payload <- payload
  body <- jsonlite::toJSON(req, auto_unbox = TRUE, null = "null")

  headers <- c("Content-Type" = "application/json", "Accept" = "application/json",
               "Expect" = "")  # suppress libcurl 100-continue waits
  token <- cops_api_token()
  if (nzchar(token)) headers[["X-COPS-Token"]] <- token
  # The validated session is the actor proof — the header is attached
  # automatically inside Shiny sessions so callers never assert identity
  # themselves.  X-COPS-Actor remains only for non-account service names.
  sess_tok <- cops_session_assertion_token()
  if (nzchar(sess_tok)) headers[["X-COPS-Session"]] <- sess_tok
  if (!nzchar(actor)) actor <- Sys.getenv("COPS_API_ACTOR", "")
  if (nzchar(actor) && !nzchar(sess_tok)) {
    headers[["X-COPS-Actor"]] <- actor
    # A service:<name> actor must prove the configured principal secret —
    # the name alone is refused by the API.  The credential comes from
    # COPS_SERVICE_KEY / the site key file, never from the caller.
    if (grepl("^service:", actor)) {
      skey <- cops_service_key()
      if (nzchar(skey)) headers[["X-COPS-Service-Key"]] <- skey
    }
  }

  timeout_s <- if (is.null(timeout)) COPS_CONFIG$ssh_timeout else timeout
  # The R `curl` package fails inside the Shiny process on this host's
  # libcurl with "An unknown option was passed in to libcurl" (same quirk
  # documented at cops_curl_get_json); the system curl binary is the
  # reliable transport.  Headers carry the session/service secrets, so they
  # are passed via a -K config file — never on the command line — and the
  # JSON body via a --data-binary @file.
  bin <- Sys.which("curl")
  if (!nzchar(bin)) {
    return(list(lines = character(0), status = -1L,
                message = "curl command not found"))
  }
  cfg_file <- tempfile("cops_curlcfg_")
  body_file <- tempfile("cops_body_")
  on.exit(unlink(c(cfg_file, body_file)), add = TRUE)
  writeLines(sprintf('header = "%s"',
                     gsub('"', "", paste0(names(headers), ": ", headers))),
           cfg_file)
  Sys.chmod(cfg_file, "0600")
  writeBin(charToRaw(as.character(body)), body_file)
  Sys.chmod(body_file, "0600")
  args <- c("-s", "-S", "-m", as.character(max(5, timeout_s)),
            "--connect-timeout", "10",
            "-K", shQuote(cfg_file),
            "-X", "POST",
            "--data-binary", shQuote(paste0("@", body_file)),
            "-w", shQuote("\n%{http_code}"),
            url)
  out <- system2(bin, args, stdout = TRUE, stderr = TRUE)
  rc <- attr(out, "status")
  if (!is.null(rc) && !identical(as.integer(rc), 0L)) {
    msg <- cops_or_dash(paste(out, collapse = " "), "curl failed")
    if (nzchar(Sys.getenv("COPS_API_DEBUG_TRANSPORT", ""))) {
      cat("[cops_transport_http]", url, "ERR:", msg, "\n", file = stderr())
    }
    # curl exit 28 is the operation timeout — map to the collector's 124.
    status <- if (as.integer(rc) == 28L ||
                  grepl("timed? ?out", msg, ignore.case = TRUE)) 124L else -1L
    return(list(lines = character(0), status = status, message = msg))
  }
  n <- length(out)
  http_code <- suppressWarnings(as.integer(trimws(out[n])))
  body_lines <- if (n > 1L) out[-n] else character(0)
  if (is.na(http_code)) {
    # -w line missing: keep the body but mark the transport failed.
    body_lines <- out
    http_code <- -1L
    return(list(lines = character(0), status = -1L,
                message = "curl returned no HTTP status"))
  }
  # Frame the envelope so cops_extract_json() recognises it.  HTTP status is
  # passed through: non-2xx with a valid envelope still surfaces the backend's
  # normalized error, while a missing envelope maps to backend_unreachable.
  list(lines = c(JSON_BEGIN, body_lines, JSON_END),
       status = http_code)
}

# --- public API -------------------------------------------------------------

#' Normalized error object, shaped like the collector's own error envelope so
#' callers handle transport and backend failures identically (rule 46).
cops_error <- function(status, message, detail = NULL, data = NULL) {
  list(ok = FALSE, data = data,
       error = list(status = status, message = message, detail = detail))
}

#' Call the backend and return the parsed envelope.
#'
#' Always returns a list with $ok, $data, $error. Never throws for ordinary
#' infrastructure failure, so the UI can render a normalized message instead of
#' an SSH transcript.
cops_call <- function(command, args = character(0), reason = "", actor = "", timeout = NULL,
                      base = NULL, payload = NULL) {
  stopifnot(is.character(command), length(command) == 1)
  argv <- c(command, args)
  payload_file <- NULL
  if (!is.null(payload) &&
      !(nzchar(cops_or_dash(base, "")) || nzchar(COPS_CONFIG$api_base))) {
    # Local/SSH transport: payload commands consume a JSON file path as
    # args[1] — same contract dispatch_payload() uses on the API side.
    payload_file <- tempfile("cops-payload-", fileext = ".json")
    on.exit(unlink(payload_file), add = TRUE)
    writeLines(jsonlite::toJSON(payload, auto_unbox = TRUE, null = "null"),
               payload_file)
    Sys.chmod(payload_file, "0600")
    argv <- c(command, payload_file, args)
  }

  result <- tryCatch(
    if (nzchar(cops_or_dash(base, "")) || nzchar(COPS_CONFIG$api_base))
      cops_transport_http(argv, actor = actor, reason = reason,
                          timeout = timeout, base = base, payload = payload)
    else stop("no COPS API base configured (api_base) — the SSH transport is retired"),
    error = function(e) list(lines = character(0), status = -1L,
                             message = conditionMessage(e))
  )

  json <- cops_extract_json(result$lines)

  if (is.null(json)) {
    # No framed payload: transport itself failed. Surface the most useful
    # non-banner line rather than the whole banner.
    detail <- cops_first_meaningful(result$lines)
    if (identical(result$status, 124L) || identical(result$status, -1L)) {
      transport_msg <- cops_or_dash(result$message, "")
      return(cops_error("timeout",
                       if (identical(result$status, 124L))
                         sprintf("Backend did not respond within %ss",
                                 COPS_CONFIG$ssh_timeout)
                       else sprintf("Backend transport failed: %s",
                                    if (nzchar(transport_msg)) transport_msg
                                    else "connection error"),
                       detail))
    }
    return(cops_error("backend_unreachable",
                     "Could not run the local collector", detail))
  }

  parsed <- tryCatch(jsonlite::fromJSON(json, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) {
    return(cops_error("malformed_response",
                     "Backend returned unparseable JSON"))
  }
  if (isTRUE(parsed$ok)) return(parsed)

  err <- parsed$error
  cops_error(if (!is.null(err$status)) err$status else "command_failed",
            if (!is.null(err$message)) err$message else "Backend reported an error",
            err$field)
}

# --- privilege-separated auth/admin writes -----------------------------------
# These run through the API so the unprivileged UI process never writes the
# authorization DB or the registry.  `auth-admin` requires the auth.admin
# capability; `auth-password-change` is credentialed by the one-time change
# token inside the payload; asset lifecycle ops require identity.manage.

#' Run an authorization-DB admin operation via the API.
#' `op` is one of the cops-collect auth-admin ops; `params` is its payload.
cops_api_auth_admin <- function(op, params = list(), actor = "",
                                reason = "") {
  cops_call("auth-admin", actor = actor, reason = reason,
            payload = c(list(op = as.character(op)[1]), params))
}

#' Complete a forced password change via the API (credentialed by the
#' change token — the caller may not have a session yet).
#' Same contract as cops_auth_complete_password_change(): the session
#' token string on success, or a diagnostic message string on failure.
cops_api_auth_password_change <- function(change_token, new_password,
                                          confirmation,
                                          source_ip = "", user_agent = "") {
  res <- tryCatch(
    cops_call("auth-password-change",
              payload = list(change_token = change_token,
                             new_password = new_password,
                             confirm_password = confirmation)),
    error = function(e) cops_error("backend_unreachable",
                                   conditionMessage(e)))
  if (isTRUE(res$ok) && is.list(res$data) &&
      nzchar(cops_or_dash(res$data$session_token, "")))
    return(as.character(res$data$session_token))
  cops_or_dash(res$error$message, "Password change failed")
}

#' Self-service temporary-password request via the API (public surface —
#' the payload carries no credential, the backend rate-limits and answers
#' generically).  Returns the public result string.
cops_api_auth_temporary_password <- function(username, purpose = "initial",
                                             source_ip = "") {
  res <- tryCatch(
    cops_call("auth-temporary-password",
              payload = list(username = username, purpose = purpose,
                             source_ip = source_ip)),
    error = function(e) cops_error("backend_unreachable",
                                   conditionMessage(e)))
  if (isTRUE(res$ok) && is.list(res$data) &&
      nzchar(cops_or_dash(res$data$result, "")))
    return(as.character(res$data$result)[1])
  cops_or_dash(res$error$message, "REQUEST_ACCEPTED")
}

#' Asset lifecycle writes via the API (identity.manage).
cops_api_asset_retire <- function(asset_id, actor = "", reason = "") {
  cops_call("asset-retire", actor = actor, reason = reason,
            payload = list(asset_id = as.character(asset_id)[1]))
}

cops_api_asset_recommission <- function(asset_id, actor = "", reason = "") {
  cops_call("asset-recommission", actor = actor, reason = reason,
            payload = list(asset_id = as.character(asset_id)[1]))
}

#' First line that is not part of the shared SSH login banner.
cops_first_meaningful <- function(lines) {
  if (length(lines) == 0) return(NULL)
  banner <- c("unauthorized access", "private system", "acceptable use",
              "strictly prohibited", "disciplinary action", "warning!",
              "criminal prosecution", "concurrence with",
              "case western reserve")
  for (raw in lines) {
    line <- trimws(raw)
    if (!nzchar(line)) next
    if (grepl("^\\*+$", line)) next
    if (identical(line, JSON_BEGIN) || identical(line, JSON_END)) next
    low <- tolower(line)
    if (any(vapply(banner, function(b) grepl(b, low, fixed = TRUE),
                   logical(1)))) next
    return(line)
  }
  NULL
}

# --- typed endpoints --------------------------------------------------------
# These mirror the Phase 6 REST routes one-for-one (rule 39), so swapping the
# transport later needs no changes above this line.

#' GET /api/v1/nodes/{node}/sel/export — export SEL as CSV.
cops_api_sel_export <- function(node) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  cops_call("sel-export", node)
}

#' POST /api/v1/commands power-<cmd> — central API power action.
cops_api_power <- function(node, cmd, actor = "", timeout = NULL) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, output = "Invalid node name"))
  if (!cmd %in% names(COPS_POWER_COMMANDS)) {
    return(list(ok = FALSE, output = "Invalid power command"))
  }
  res <- cops_call(paste0("power-", cmd), node, actor = actor, timeout = timeout)
  if (isTRUE(res$ok)) return(res)
  list(ok = FALSE, output = cops_or_dash(res$error$message, "Power action failed"))
}

#' POST /api/v1/commands slurm-drain — central API Slurm drain.
cops_api_slurm_drain <- function(node, reason, actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, output = "Invalid node name"))
  res <- cops_call("slurm-drain", node, reason = reason, actor = actor)
  if (isTRUE(res$ok)) return(res)
  list(ok = FALSE, output = cops_or_dash(res$error$message, "Drain action failed"))
}

#' POST /api/v1/commands slurm-resume — central API Slurm resume.
cops_api_slurm_resume <- function(node, actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(list(ok = FALSE, output = "Invalid node name"))
  res <- cops_call("slurm-resume", node, actor = actor)
  if (isTRUE(res$ok)) return(res)
  list(ok = FALSE, output = cops_or_dash(res$error$message, "Resume action failed"))
}

# --- asynchronous SEL refresh (R has no future package, so we background an
# ssh process and poll it with later).

cops_start_background <- function(command, out, err, pidfile) {
  launch <- sprintf("nohup /bin/bash -c %s > %s 2> %s & echo $! > %s",
                    shQuote(command), shQuote(out), shQuote(err), shQuote(pidfile))
  status <- tryCatch(
    system2("/bin/bash", c("-c", shQuote(launch)), stdout = FALSE,
            stderr = FALSE, wait = TRUE),
    error = function(e) 1L)
  identical(as.integer(status), 0L) && file.exists(pidfile)
}

#' Launch an allowlisted backend command through the COPS API in the background.
#'
#' The request itself is synchronous on the API side (dispatch runs the
#' collector and returns its JSON envelope); we run the HTTP call under
#' cops_start_background() so the Shiny event loop never blocks.  The job
#' handle matches cops_sel_async_check()/cops_sel_async_parse(): the envelope
#' lands in the .out file exactly as it did for direct collector spawns.
#' Returns NULL when the API is not configured or the launch failed.
cops_api_async_start <- function(command, args, tag, node = NULL, timeout = 180,
                                 actor = "", payload = NULL) {
  api_base <- sub("/+$", "", trimws(cops_or_dash(COPS_CONFIG$api_base, "")))
  if (!nzchar(api_base)) return(NULL)
  if (!is.null(node)) {
    node <- cops_validate_node(node)
    if (is.null(node)) return(NULL)
  }
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), sprintf("cops-api-%s-%s", tag, stamp))
  out <- paste0(base, ".out")
  err <- paste0(base, ".err")
  pidfile <- paste0(base, ".pid")
  # Identity goes in validated headers only — the body's actor field is
  # never trusted by the API.
  req <- list(command = command, args = as.list(as.character(args)))
  if (!is.null(payload)) req$payload <- payload
  body <- jsonlite::toJSON(req, auto_unbox = TRUE, null = "null")
  headers <- "Content-Type: application/json"
  token <- cops_api_token()
  if (nzchar(token)) headers <- c(headers, paste0("X-COPS-Token: ", token))
  sess_tok <- cops_session_assertion_token()
  if (nzchar(sess_tok))
    headers <- c(headers, paste0("X-COPS-Session: ", sess_tok))
  if (nzchar(actor) && !nzchar(sess_tok)) {
    headers <- c(headers, paste0("X-COPS-Actor: ", actor))
    if (grepl("^service:", actor)) {
      skey <- cops_service_key()
      if (nzchar(skey))
        headers <- c(headers, paste0("X-COPS-Service-Key: ", skey))
    }
  }
  header_args <- paste(sprintf("-H %s", shQuote(headers)), collapse = " ")
  url <- paste0(api_base, "/api/v1/commands")
  # Frame the response between the shared sentinels so cops_extract_json()
  # treats it exactly like direct collector output.
  cmd <- sprintf("{ printf '%%s\\n' %s; curl -sS --max-time %d %s -d %s %s; printf '\\n%%s\\n' %s; }",
                 shQuote(JSON_BEGIN), as.integer(timeout) + 30L, header_args,
                 shQuote(as.character(body)), shQuote(url), shQuote(JSON_END))
  if (!cops_start_background(cmd, out, err, pidfile)) return(NULL)
  list(node = node, out = out, err = err, pidfile = pidfile,
       start = Sys.time(), timeout = timeout)
}

cops_sel_async_start <- function(node, timeout = 15, actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(NULL)
  api_job <- cops_api_async_start("sel-refresh", node, "sel", node, timeout, actor)
  if (!is.null(api_job)) return(api_job)
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), sprintf("cops-sel-%s-%s", node, stamp))
  out <- paste0(base, ".out")
  err <- paste0(base, ".err")
  pidfile <- paste0(base, ".pid")
  # Run the collector directly on the COPS management node; it dispatches internally.
  cmd <- sprintf("%s sel %s --no-cache", shQuote(COPS_CONFIG$collector), shQuote(node))
  if (!cops_start_background(cmd, out, err, pidfile)) return(NULL)
  list(node = node, out = out, err = err, pidfile = pidfile,
       start = Sys.time(), timeout = timeout)
}

#' Start an async SEL clear + verified refresh in the background.
cops_sel_async_start_clear <- function(node, timeout = 90, actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(NULL)
  api_job <- cops_api_async_start("sel-clear", node, "selclear", node, timeout, actor)
  if (!is.null(api_job)) return(api_job)
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), sprintf("cops-selclear-%s-%s", node, stamp))
  out <- paste0(base, ".out")
  err <- paste0(base, ".err")
  pidfile <- paste0(base, ".pid")
  # sel-clear archives, clears, polls the BMC, and returns the verified result.
  # Do not mask a failed clear by running a second unconditional collection.
  cmd <- sprintf("%s sel-clear %s",
                 shQuote(COPS_CONFIG$collector), shQuote(node))
  if (!cops_start_background(cmd, out, err, pidfile)) return(NULL)
  list(node = node, out = out, err = err, pidfile = pidfile,
       start = Sys.time(), timeout = timeout)
}

cops_sel_async_check <- function(job) {
  if (is.null(job)) return(list(running = FALSE, done = FALSE))
  if (!file.exists(job$pidfile)) return(list(running = FALSE, done = FALSE))
  pid <- trimws(tryCatch(readLines(job$pidfile, warn = FALSE),
                         error = function(e) ""))
  proc_path <- file.path("/proc", pid)
  running <- file.exists(proc_path)
  elapsed <- as.numeric(difftime(Sys.time(), job$start, units = "secs"))
  if (running && elapsed > job$timeout) {
    try(tools::pskill(pid, 15), silent = TRUE)
    Sys.sleep(0.2)
    try(tools::pskill(pid, 9), silent = TRUE)
    return(list(running = FALSE, done = TRUE, timeout = TRUE,
                job_timeout = job$timeout,
                out = character(0), err = character(0)))
  }
  if (running) return(list(running = TRUE))
  out <- if (file.exists(job$out)) tryCatch(readLines(job$out, warn = FALSE),
                                            error = function(e) character(0)) else character(0)
  err <- if (file.exists(job$err)) tryCatch(readLines(job$err, warn = FALSE),
                                            error = function(e) character(0)) else character(0)
  list(running = FALSE, done = TRUE, timeout = FALSE, out = out, err = err)
}

#' Start an async OOB command (LANplus control plane) in the background.
#' Dispatches through the backend API when reachable; falls back to the
#' local collector binary — both paths authorize at the API boundary and
#' re-check inside the collector.  `command` is one of the oob-* names in
#' the cops-api command table.
cops_oob_async_start <- function(command, node, timeout = 60, actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(NULL)
  api_job <- cops_api_async_start(command, node, "oob", node, timeout, actor)
  if (!is.null(api_job)) return(api_job)
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), sprintf("cops-oob-%s-%s", node, stamp))
  out <- paste0(base, ".out")
  err <- paste0(base, ".err")
  pidfile <- paste0(base, ".pid")
  cmd <- sprintf("%s %s %s", shQuote(COPS_CONFIG$collector),
                 shQuote(command), shQuote(node))
  if (!cops_start_background(cmd, out, err, pidfile)) return(NULL)
  list(node = node, out = out, err = err, pidfile = pidfile,
       start = Sys.time(), timeout = timeout)
}

#' Async one-shot OOB chassis power status.
cops_oob_power_stat_async_start <- function(node, timeout = 30, actor = "") {
  cops_oob_async_start("oob-power-stat", node, timeout = timeout,
                       actor = actor)
}

#' Start an async single-node refresh (IPMI + SSH + merge) for the drawer.
cops_refresh_node_async_start <- function(node, timeout = 360, actor = "") {
  node <- cops_validate_node(node)
  if (is.null(node)) return(NULL)
  api_job <- cops_api_async_start("refresh-node", node, "refresh", node, timeout, actor)
  if (!is.null(api_job)) return(api_job)
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), sprintf("cops-refresh-%s-%s", node, stamp))
  out <- paste0(base, ".out")
  err <- paste0(base, ".err")
  pidfile <- paste0(base, ".pid")
  base_dir <- if (exists("cops_site")) cops_site()$app_dir
              else Sys.getenv("COPS_APP_DIR", "/opt/COPS")
  script <- file.path(base_dir, "bin", "cops-refresh-node")
  cmd <- sprintf("%s %s", shQuote(script), shQuote(node))
  if (!cops_start_background(cmd, out, err, pidfile)) return(NULL)
  list(node = node, out = out, err = err, pidfile = pidfile,
       start = Sys.time(), timeout = timeout)
}

cops_refresh_node_async_check <- cops_sel_async_check

#' Start an async SNMP poll for ONE infrastructure asset (PDU/switch/UPS…).
#' Goes through the API command surface (`snmp-poll` allowlisted command)
#' when configured; the direct fallback spawns bin/cops-snmp-poll under
#' cops_start_background so the Shiny loop never blocks.  The community
#' resolves server-side inside the collector — never an argument here.
cops_infra_poll_async_start <- function(asset_id, timeout = 180,
                                        actor = "") {
  # One execution authority: the UI may only request a poll through the
  # API allowlist (snmp-poll -> cops-collect snmp-poll -> the SNMP
  # service).  Shiny never spawns bin/cops-snmp-poll itself — when the
  # backend cannot accept the request the caller gets an explicit
  # failure, not a silent local collector.
  asset_id <- trimws(cops_or_dash(asset_id, ""))
  if (!nzchar(asset_id) ||
      !grepl("^[A-Za-z0-9._-]{1,64}$", asset_id)) return(NULL)
  api_job <- cops_api_async_start("snmp-poll", asset_id, "snmp", NULL,
                                  timeout, actor)
  if (is.null(api_job)) return(NULL)
  api_job$node <- asset_id
  api_job
}

#' Decode a finished OOB background job (oob-sel / oob-sel-clear /
#' oob-power-stat).  Same envelope contract as cops_sel_async_parse; also
#' hoists `data$state`/`data$raw` to the top level so the power confirm
#' loop and status output read the same fields the agent path produces.
cops_oob_async_parse <- function(check) {
  res <- cops_sel_async_parse(check)
  if (is.null(res)) return(NULL)
  if (isTRUE(res$ok) && is.list(res$data)) {
    if (is.null(res$state) && !is.null(res$data$state)) {
      res$state <- res$data$state
    }
    if (is.null(res$output)) {
      res$output <- cops_or_dash(res$data$raw, "ok")
    }
  } else if (!isTRUE(res$ok) && is.null(res$output)) {
    res$output <- cops_or_dash(res$error$message, "OOB action failed")
  }
  res
}

cops_sel_async_parse <- function(check) {
  if (isTRUE(check$timeout)) {
    secs <- tryCatch(as.integer(check$job_timeout), error = function(e) 0L)
    return(cops_error("timeout",
                     "SEL collection timed out",
                     if (is.finite(secs) && secs > 0L)
                       sprintf("The collector did not respond within %d seconds.", secs)
                     else "The collector did not respond in time."))
  }
  if (isTRUE(check$running)) return(NULL)
  json <- cops_extract_json(check$out)
  if (is.null(json)) {
    detail <- cops_first_meaningful(c(check$out, check$err))
    if (length(check$out) == 0 && length(check$err) == 0) {
      return(cops_error("unreachable",
                       "Node unreachable",
                       "The SEL collector produced no output."))
    }
    return(cops_error("backend_unreachable",
                     "SEL collection failed",
                     detail))
  }
  parsed <- tryCatch(jsonlite::fromJSON(json, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) {
    return(cops_error("malformed_response",
                     "Backend returned unparseable JSON"))
  }
  if (isTRUE(parsed$ok)) return(parsed)
  err <- parsed$error
  cops_error(if (!is.null(err$status)) err$status else "command_failed",
            if (!is.null(err$message)) err$message else "Backend reported an error",
            err$detail, data = err$data)
}

# ---------------------------------------------------------------------------
# Generic background HTTP jobs
#
# The Shiny action state machines (power, Slurm maintenance, host actions)
# must never block the event loop on a slow agent/controller round-trip.
# These helpers run curl detached via
# cops_start_background(); the caller polls with cops_sel_async_check() and
# decodes the finished job with cops_http_async_parse()/cops_api_async_result().
# ---------------------------------------------------------------------------

#' Launch an HTTP(S) request in a detached background process.
#'
#' Returns a job handle (list) compatible with cops_sel_async_check(), or
#' NULL when the launch itself failed.  `timeout` bounds curl itself; the
#' handle's own watchdog is timeout + 15s so curl's error surfaces before a
#' kill.  Header/body helper files live beside the job files and are removed
#' by cops_http_async_parse().
cops_http_async_start <- function(url, method = "GET", body = NULL,
                                  token = "", timeout = 30L,
                                  ca = NULL, cert = NULL, key = NULL,
                                  tag = "http") {
  url <- cops_or_dash(as.character(url)[1L], "")
  if (!nzchar(url)) return(NULL)
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  basef <- file.path(tempdir(), sprintf("cops-http-%s-%s", tag, stamp))
  out <- paste0(basef, ".out")
  err <- paste0(basef, ".err")
  pidfile <- paste0(basef, ".pid")
  aux <- character(0)

  args <- c("-sS", "--max-time", as.character(as.integer(timeout)),
            "--connect-timeout", "10")
  if (!is.null(ca) && file.exists(ca)) args <- c(args, "--cacert", shQuote(ca))
  if (!is.null(cert) && !is.null(key) && file.exists(cert) && file.exists(key))
    args <- c(args, "--cert", shQuote(cert), "--key", shQuote(key))
  if (toupper(method) != "GET") args <- c(args, "-X", shQuote(toupper(method)))

  hdrs <- character(0)
  if (nzchar(token)) hdrs <- c(hdrs, paste0("X-COPS-Token: ", token))
  if (!is.null(body)) hdrs <- c(hdrs, "Content-Type: application/json")
  if (length(hdrs)) {
    hdr_file <- paste0(basef, ".hdr")
    writeLines(hdrs, hdr_file)
    aux <- c(aux, hdr_file)
    args <- c(args, "-H", shQuote(paste0("@", hdr_file)))
  }
  if (!is.null(body)) {
    body_file <- paste0(basef, ".body")
    writeLines(as.character(body), body_file)
    aux <- c(aux, body_file)
    args <- c(args, "-d", shQuote(paste0("@", body_file)))
  }

  cmd <- paste(c("curl", args, shQuote(url)), collapse = " ")
  if (!cops_start_background(cmd, out, err, pidfile)) {
    unlink(aux)
    return(NULL)
  }
  list(out = out, err = err, pidfile = pidfile, aux = aux,
       start = Sys.time(), timeout = as.integer(timeout) + 15L)
}

#' Decode a finished cops_http_async_start() job into the same
#' list(ok, output) shape the synchronous cops_curl_* helpers produce.
#' `mode = "data"` returns parsed$data (GET endpoints); `mode = "message"`
#' returns parsed$data$output or the raw text (POST action endpoints).
#' Returns NULL while the job is still running.
cops_http_async_parse <- function(check, job, mode = c("data", "message")) {
  if (is.null(job)) return(list(ok = FALSE, output = "request failed to launch"))
  if (is.null(check)) check <- cops_sel_async_check(job)
  if (isTRUE(check$running)) return(NULL)
  on.exit(unlink(c(job$aux, job$out, job$err, job$pidfile)), add = TRUE)
  mode <- match.arg(mode)
  if (isTRUE(check$timeout)) {
    return(list(ok = FALSE, output = "Request timed out", timed_out = TRUE))
  }
  txt <- paste(check$out, collapse = "\n")
  if (!nzchar(txt)) {
    detail <- cops_or_dash(cops_first_meaningful(c(check$out, check$err)),
                           "no response")
    return(list(ok = FALSE, output = detail))
  }
  parsed <- tryCatch(jsonlite::fromJSON(txt, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) return(list(ok = FALSE, output = txt))
  if (isTRUE(parsed$ok)) {
    if (mode == "message") {
      msg <- parsed$data$output %||% parsed$message %||% txt
      return(list(ok = TRUE, output = msg, data = parsed$data))
    }
    return(list(ok = TRUE, output = parsed$data))
  }
  msg <- parsed$error$message %||% parsed$message %||% txt
  list(ok = FALSE, output = msg,
       status = cops_or_dash(parsed$error$status, "command_failed"))
}

#' Decode a finished cops_api_async_start() job into the synchronous
#' cops_call() result shape: the parsed collector envelope on success
#' ({ok, output, state, ...}) or list(ok = FALSE, output = <message>).
#' Returns NULL while the job is still running.
cops_api_async_result <- function(job) {
  check <- cops_sel_async_check(job)
  if (isTRUE(check$running)) return(NULL)
  on.exit(unlink(c(job$out, job$err, job$pidfile)), add = TRUE)
  if (isTRUE(check$timeout)) {
    return(list(ok = FALSE, output = "Backend request timed out",
                timed_out = TRUE))
  }
  json <- cops_extract_json(check$out)
  if (is.null(json)) {
    detail <- cops_or_dash(cops_first_meaningful(c(check$out, check$err)),
                           "Backend produced no output")
    return(list(ok = FALSE, output = detail))
  }
  parsed <- tryCatch(jsonlite::fromJSON(json, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) {
    return(list(ok = FALSE, output = "Backend returned unparseable JSON"))
  }
  if (isTRUE(parsed$ok)) return(parsed)
  list(ok = FALSE,
       output = cops_or_dash(parsed$error$message %||% parsed$output,
                             "Backend reported an error"),
       status = cops_or_dash(parsed$error$status, "command_failed"))
}

#' Begin an async Slurm drain/resume POST against the cluster head agent.
#'
#' Permission, confirmation and audit stay in the caller.  Returns
#' list(ok = TRUE, job = <handle>) or the immediate failure result
#' list(ok = FALSE, output = ...) when nothing could be launched —
#' identical messages to cops_exporter_slurm_action().
cops_exporter_slurm_action_start <- function(cluster, node, action,
                                             reason = "", actor = "",
                                             timeout = 30L) {
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) {
    return(list(ok = FALSE,
                output = sprintf("Cluster '%s' has no exporter host", cluster)))
  }
  token <- cops_exporter_token()
  if (!nzchar(token)) {
    return(list(ok = FALSE,
                output = paste("Exporter action token is not configured",
                               "(COPS_EXPORTER_TOKEN or",
                               "/etc/cops-hpc-ops/exporter.token)")))
  }
  url <- cops_agent_url_for_host(ep$host, sprintf(
    "/api/v1/slurm/nodes/%s/%s",
    utils::URLencode(node, reserved = TRUE), action), ep$port)
  body <- jsonlite::toJSON(list(reason = cops_or_dash(reason, ""),
                                actor = cops_or_dash(actor, "")),
                           auto_unbox = TRUE)
  tls <- cops_agent_tls()
  job <- cops_http_async_start(url, "POST", body = as.character(body),
                               token = token, timeout = timeout,
                               ca = tls$ca, cert = tls$cert, key = tls$key,
                               tag = sprintf("slurm-%s", action))
  if (is.null(job)) {
    return(list(ok = FALSE, output = "Failed to launch exporter request"))
  }
  list(ok = TRUE, job = job)
}

#' Finish a cops_exporter_slurm_action_start() job.  Returns NULL while the
#' request is still in flight; otherwise the same result shape as
#' cops_exporter_slurm_action().
cops_exporter_slurm_action_finish <- function(started) {
  job <- if (!is.null(started$job)) started$job else started
  res <- cops_http_async_parse(NULL, job, mode = "message")
  if (is.null(res)) return(NULL)
  list(ok = isTRUE(res$ok), output = res$output,
       exit_code = if (isTRUE(res$ok)) 0L else 1L)
}

#' Async two-phase variant of cops_slurm_confirm_state().
#'
#' `_start` performs the local resolution (node validation, cache read,
#' cluster/endpoint lookup) synchronously and launches only the exporter
#' GET in the background.  It returns either a started handle
#' list(started = TRUE, job, slurm_node) or the immediate failure result
#' list(started = FALSE, result = list(ok = FALSE, ...)) — never blocks.
cops_slurm_confirm_state_start <- function(node, timeout = 30L) {
  node <- cops_validate_node(node)
  if (is.null(node)) {
    return(list(started = FALSE,
                result = list(ok = FALSE, state = "", reason = "Invalid node name")))
  }
  data <- cops_cache_read_live()
  key <- if (!is.null(data) && is.list(data$nodes)) cops_resolve_node(node, data$nodes) else NULL
  if (is.null(key)) {
    return(list(started = FALSE,
                result = list(ok = FALSE, state = "", reason = "Node not in trusted inventory")))
  }
  node <- key
  raw_cluster <- cops_or_dash(data$nodes[[node]]$cluster, "")
  cluster <- cops_cluster_internal(raw_cluster)
  if (is.null(cluster)) {
    return(list(started = FALSE,
                result = list(ok = FALSE, state = "",
                              reason = sprintf("Cluster '%s' has no known Slurm head host",
                                               if (nzchar(raw_cluster)) raw_cluster else "unknown"))))
  }
  ep <- cops_cluster_exporter(cluster)
  if (!nzchar(ep$host)) {
    return(list(started = FALSE,
                result = list(ok = FALSE, state = "",
                              reason = sprintf("Cluster '%s' has no exporter host", cluster))))
  }
  token <- cops_exporter_token()
  url <- cops_agent_url_for_host(ep$host, "/api/v1/slurm/nodes", ep$port)
  tls <- cops_agent_tls()
  job <- cops_http_async_start(url, "GET", token = token, timeout = timeout,
                               ca = tls$ca, cert = tls$cert, key = tls$key,
                               tag = "slurm-nodes")
  if (is.null(job)) {
    return(list(started = FALSE,
                result = list(ok = FALSE, state = "",
                              reason = "Failed to launch exporter request")))
  }
  list(started = TRUE, job = job,
       slurm_node = cops_resolve_slurm_node_name(node))
}

#' Finish a cops_slurm_confirm_state_start() handle.  Returns NULL while the
#' request is in flight; otherwise the same result shape as
#' cops_slurm_confirm_state().
cops_slurm_confirm_state_finish <- function(started) {
  if (!isTRUE(started$started)) return(started$result)
  res <- cops_http_async_parse(NULL, started$job, mode = "data")
  if (is.null(res)) return(NULL)
  if (!isTRUE(res$ok)) {
    return(list(ok = FALSE, state = "", reason = res$output))
  }
  slurm_node <- started$slurm_node
  nodes <- if (is.list(res$output) && !is.null(res$output$nodes)) res$output$nodes else res$output
  if (!is.list(nodes) || length(nodes) == 0L) {
    return(list(ok = FALSE, state = "", reason = "Exporter returned empty node list"))
  }
  # exporter rows are named lists; node may be in $node or $name field
  names_found <- vapply(nodes, function(x) {
    nm <- if (!is.null(x$node)) x$node else x$name
    as.character(nm)[1L]
  }, character(1), USE.NAMES = FALSE)
  hit <- which(tolower(names_found) == tolower(slurm_node))
  if (length(hit) == 0L) {
    return(list(ok = FALSE, state = "",
                reason = paste("Node", slurm_node, "not found in exporter response")))
  }
  rec <- nodes[[hit[1L]]]
  state_raw <- toupper(as.character(rec$state)[1L])
  state_base <- sub("([^A-Za-z].*)$", "", state_raw)
  if (!nzchar(state_base)) state_base <- state_raw
  state_flags <- if (nchar(state_raw) > nchar(state_base))
    substring(state_raw, nchar(state_base) + 1L) else ""
  reason <- as.character(rec$reason %||% "")[1L]
  list(ok = TRUE,
       state = state_base,
       state_flags = if (nzchar(state_flags)) state_flags else character(0),
       reason = reason,
       output = paste0(slurm_node, " is ", state_base,
                       if (nzchar(state_flags)) paste0(" (", state_flags, ")") else ""))
}
