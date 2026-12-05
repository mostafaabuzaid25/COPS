# R/site.R — site/deployment topology and owner-specific constants.
#
# These values are intentionally not hard-coded so the same COPS codebase can
# be distributed and installed on different management/frontend pairs without
# source edits.  Override them via config/site.yml or COPS_* environment
# variables.
#
# Resolution order (lowest to highest precedence):
#   1. COPS_SITE_DEFAULTS below (immutable, no environment reads).
#   2. config/site.yml — located by $COPS_SITE_CONFIG, then
#      <cwd>/config/site.yml, then <app_dir>/config/site.yml.
#   3. COPS_* environment variables (parsed once, in cops_site()).
#
# The merged result is cached in the read-only COPS_SITE object; accessors
# throughout the codebase follow the convention
#   Sys.getenv("COPS_FOO", cops_site()$foo)
# so an environment override still wins at read time for hot-reloadable
# settings.

COPS_SITE_DEFAULTS <- list(
  mgmt = "cops-mgmt",
  fnd  = "cops.example.edu",
  tls_hostname = "cops.example.edu",
  fnd_port = 3838L,
  shiny_port = 3838L,
  websockify_port = 6080L,
  tunnel_port = 3837L,
  admin_email = "admin@example.edu",
  institutional_domain = "example.edu",
  from_name = "COPS Cluster Operations",
  from_address = "cops@example.edu",
  superusers = "root,admin",
  bootstrap_admins = "root,admin",
  clusters_config = "/etc/cops-hpc/clusters/clusters.json",
  bmc_creds_file = "/etc/cops-hpc/bmc_creds.json",
  racks_file = "",
  bmc_map_file = "",
  auth_db = "/var/lib/cops-auth/auth.sqlite",
  auth_runtime_db = "/var/lib/cops-auth/runtime.sqlite",
  auth_mode_file = "/var/lib/cops-auth/control/auth-mode.json",
  audit_log = "/var/log/cops-hpc-ops/audit.log",
  sel_archive_dir = "/var/lib/cops/sel-archive",
  retired_assets_dir = "",
  workload_policies = "",
  workload_db = "",
  users_db = "",
  # Identity lookups come only from the read-only agent user-lookup API on
  # the protected node.  Local NSS on the management host is a dev/test
  # escape hatch, never the production path.
  users_local_nss = FALSE,
  app_dir = "/opt/COPS",
  cache_dir = "/var/cache/cops-hpc-ops",
  collection_dir = "/etc/cops-hpc-ops/collection",
  collection_merged_file = "/etc/cops-hpc-ops/collection/merged/all.json",
  log_dir = "/var/log/cops-hpc-ops",
  console_token_file = "/etc/cops-hpc-ops/console-tokens",
  console_ttl = 3600L,
  console_log_dir = "/var/log/cops-hpc-ops",
  refresh_log = "",
  reports_dir = "",
  public_docs_dir = "",
  notify_snapshot = "",
  ipmi_cycle_file = "/etc/cops-hpc-ops/collection/cycle_min",
  slurm_head_example = "cluster-head",
  lib_dir = "/var/lib/cops",
  # State offload: when true, lib_dir is local-authoritative and this
  # node's cops-refresh cycle publishes a consistent replica (sqlite via
  # the online backup API + rsync mirror) to state_replica_dir — the
  # shared path a standby node seeds from on promotion.
  state_offload = FALSE,
  state_replica_dir = "",
  state_offload_interval_s = 120L,
  # Target Agent / API transport
  agent_port = 3835L,
  updater_port = 3837L,
  agent_registry = "",
  agent_ca_dir = "/etc/cops-hpc-ops/agent-ca",
  ssh_ca_dir = "/etc/cops-hpc-ops/ssh-ca",
  ssh_ca_principals = "root",
  # Separate trust root for the management client identity — agent certs
  # prove node identity, management certs prove operator authority; the
  # two issuers are never interchangeable.
  mgmt_ca_dir = "/etc/cops-hpc-ops/mgmt-ca",
  # Fleet heartbeat cadence advised to agents in the heartbeat reply, and the
  # last_seen ages (seconds) at which an asset is labelled Stale / Offline.
  # Stale must exceed the largest expected interval plus jitter.
  agent_heartbeat_sec = 300L,
  agent_stale_sec = 900L,
  agent_offline_sec = 7200L,
  # Optional typed inventory data-service boundary; empty keeps local mode.
  data_service_url = "",
  data_service_token_file = "",
  data_service_ca_file = "",
  data_service_daemon_file = "",
  data_service_timeout_s = 15L,
  api_base = "http://127.0.0.1:8000",
  api_token_file = "/etc/cops-hpc-ops/api.token",
  exporter_token_file = "/etc/cops-hpc-ops/exporter.token",
  # Configured service principals (name -> secret_sha256 + fixed
  # capability set) and the shared secret a headless R service presents
  # as X-COPS-Service-Key.
  service_principals_file = "/etc/cops-hpc-ops/service-principals.json",
  service_key_file = "/etc/cops-hpc-ops/service.key",
  collector_command = "",
  ssh_timeout = 180,
  # Edge listener (agent enrollment/pip index) advertised to nodes; the private
  # cluster domain appended to host entries/SANs.
  mgmt_edge = "",
  # Client-facing edge IP inventory for Proxmox migration/frontend failover.
  # Comma/space-separated scalar in flat site.yml; the logical management
  # name remains the TLS identity and these addresses are only connect
  # candidates for measured per-request pinning.
  agent_edge_ips = "",
  # "1" re-opens plaintext public bootstrap (CA + install.sh) on the agent
  # edge — same flag bin/cops-api reads; default off (hardened edge).
  agent_edge_allow_http = "",
  mgmt_priv_domain = "",
  # mgmt_ip is the address the management edge serves on the cluster
  # fabric (used for --resolve/direct-IP install commands).  There is no
  # in-app CIDR/interface policy — upstream owns network policy; agent
  # route selection is measured, never gated.
  mgmt_ip = "",
  # SNMP infrastructure collector.  snmp_creds_file holds credential
  # material keyed by snmp_credential_ref — the ONLY place a community
  # string or SNMPv3 auth may live; assets carry the ref, never the
  # secret.  Default cadence classes (seconds) per device class.
  snmp_creds_file = "/etc/cops-hpc-ops/snmp_creds.json",
  snmp_poll_fast_sec = 60,
  snmp_poll_normal_sec = 300,
  snmp_poll_slow_sec = 1800,
  config_dir = "",
  node_hosts_file = "",
  # "0"/"false"/"no"/"off" disables the out-of-band control plane entirely.
  # Default enabled; per-node availability still requires a verified BMC
  # endpoint + credential binding + capability grant.  Transport is
  # FreeIPMI over remote IPMI LAN — in-band IPMI is purged entirely.
  oob_lanplus = "",
  # Out-of-band BMC collection mode.  "enabled" (default): the management-
  # side FreeIPMI collector is authoritative for sensor/FRU/SEL/chassis/
  # identity data.  In-band IPMI is purged — there is no agent lane.
  # "shadow" collects OOB records under a parallel provenance (canary/
  # compare window).  "disabled" runs no OOB collection — BMC data simply
  # goes stale; nothing replaces it.
  oob_collection = "enabled",
  # Fleet sweep tunables: bounded worker fan-out, per-op timeout (s),
  # retry budget (transient codes only), per-BMC minimum interval (s),
  # global dispatch floor (ms), circuit-breaker trip count + cooldown (s),
  # stale marker age (s), SEL read window (records).
  oob_collection_workers = 8L,
  oob_collection_timeout_sec = 25L,
  oob_collection_retries = 2L,
  oob_collection_rate_bmc_sec = 60L,
  oob_collection_rate_global_ms = 50L,
  oob_collection_circuit_failures = 4L,
  oob_collection_circuit_cooldown_sec = 900L,
  oob_collection_stale_sec = 1800L,
  oob_collection_sel_window = 50L,
  # FreeIPMI SDR cache directory for ipmi-sensors (-s/--sdr-cache-dir is
  # implicit via HOME; a managed dir keeps the cache owner-consistent).
  freeipmi_sdr_cache_dir = "/var/cache/cops-hpc-ops/freeipmi-sdr",
  # SEL is OOB-only: every explicit SEL read/clear goes through the
  # FreeIPMI provider — no agent lane, no source selection knob remains.
  # Embedded BMC console TLS posture.  FALSE (default): Chromium shows its
  # normal certificate warning for self-signed BMC certs — COPS never
  # silently bypasses BMC TLS.  TRUE is an explicit documented site policy
  # that adds --ignore-certificate-errors to the embedded session.
  bmc_console_insecure_tls = "",
  # Documented site default VNC port pre-filled in BMC credential profiles.
  # COPS never probes port ranges — VNC is enabled only by explicit profile
  # configuration against the asset's verified BMC address.
  vnc_default_port = 5901L,
  # Operator clipboard paste into a VNC console session (Shift+Insert /
  # PASTE TEXT): max payload bytes and per-keystroke delay in milliseconds
  # for BMCs that drop fast input.  Pasted text is ephemeral — injected as
  # keyboard events and never stored, logged, or echoed.
  console_paste_max_bytes = 16384L,
  console_paste_key_delay_ms = 8L,
  # COMPATIBILITY: prefix -> cluster hints for nodes the Slurm identity map
  # has not covered yet.  Deployment-owned: configure in site.yml as
  #   cluster_prefix_map: {cluster_name: ["^prefixregex", ...]}
  # Empty by default; a site without the key gets no heuristic mapping.
  cluster_prefix_map = list()
)

#' Locate the site.yml file: $COPS_SITE_CONFIG, then alongside the working
#' directory, then under the application directory ($COPS_APP_DIR, then
#' $COPS_BASE as set by the bin/ launchers, then the built-in default).
cops_site_config_path <- function() {
  env <- Sys.getenv("COPS_SITE_CONFIG", "")
  if (nzchar(env) && file.exists(env)) return(env)
  cwd_path <- file.path(getwd(), "config", "site.yml")
  if (file.exists(cwd_path)) return(cwd_path)
  app_dir <- Sys.getenv("COPS_APP_DIR",
                        Sys.getenv("COPS_BASE", COPS_SITE_DEFAULTS$app_dir))
  file.path(app_dir, "config", "site.yml")
}

cops_merge_site <- function(base, override) {
  if (!is.list(override) || length(override) == 0) return(base)
  res <- base
  for (nm in names(override)) {
    if (nm %in% names(res) && is.list(res[[nm]]) && is.list(override[[nm]]) &&
        !is.null(names(override[[nm]]))) {
      res[[nm]] <- cops_merge_site(res[[nm]], override[[nm]])
    } else {
      res[[nm]] <- override[[nm]]
    }
  }
  res
}

#' Environment variables that override site.yml keys.  Parsed exactly once
#' here; empty values are dropped so they cannot erase configured values.
cops_site_env <- function() {
  env <- list(
    mgmt = Sys.getenv("COPS_MGMT", ""),
    fnd  = Sys.getenv("COPS_FND", ""),
    public_url = Sys.getenv("COPS_PUBLIC_URL", ""),
    tls_hostname = Sys.getenv("COPS_TLS_HOSTNAME", Sys.getenv("COPS_FND", "")),
    fnd_port = as.integer(Sys.getenv("COPS_FND_PORT", "0")),
    shiny_port = as.integer(Sys.getenv("COPS_SHINY_PORT", "0")),
    websockify_port = as.integer(Sys.getenv("COPS_WEBSOCKIFY_PORT", "0")),
    tunnel_port = as.integer(Sys.getenv("COPS_TUNNEL_PORT", "0")),
    admin_email = Sys.getenv("COPS_ADMIN_EMAIL", ""),
    institutional_domain = Sys.getenv("COPS_INSTITUTIONAL_DOMAIN", ""),
    from_name = Sys.getenv("COPS_FROM_NAME", ""),
    from_address = Sys.getenv("COPS_FROM_ADDRESS", ""),
    superusers = Sys.getenv("COPS_SUPERUSERS", ""),
    bootstrap_admins = Sys.getenv("COPS_BOOTSTRAP_ADMINS", ""),
    clusters_config = Sys.getenv("COPS_CLUSTERS_CONFIG", ""),
    bmc_creds_file = Sys.getenv("COPS_BMC_CREDS_FILE", ""),
    racks_file = Sys.getenv("COPS_RACKS_FILE", Sys.getenv("COPS_RACKS", "")),
    agent_edge_allow_http = Sys.getenv("COPS_AGENT_EDGE_ALLOW_HTTP", ""),
    bmc_map_file = Sys.getenv("COPS_BMC_MAP_FILE", ""),
    auth_db = Sys.getenv("COPS_AUTH_DB", ""),
    auth_runtime_db = Sys.getenv("COPS_AUTH_RUNTIME_DB", ""),
    auth_mode_file = Sys.getenv("COPS_AUTH_MODE_FILE", ""),
    audit_log = Sys.getenv("COPS_AUDIT_LOG", ""),
    sel_archive_dir = Sys.getenv("COPS_SEL_ARCHIVE_DIR", ""),
    retired_assets_dir = Sys.getenv("COPS_RETIRED_ASSETS_DIR", ""),
    workload_policies = Sys.getenv("COPS_WORKLOAD_POLICIES_CONFIG", ""),
    workload_db = Sys.getenv("COPS_WORKLOAD_DB", ""),
    users_db = Sys.getenv("COPS_USERS_DB", ""),
    users_local_nss =
      identical(tolower(Sys.getenv("COPS_USERS_LOCAL_NSS", "")), "true"),
    app_dir = Sys.getenv("COPS_APP_DIR", Sys.getenv("COPS_BASE", "")),
    cache_dir = Sys.getenv("COPS_CACHE_DIR", ""),
    collection_dir = Sys.getenv("COPS_COLLECTION_DIR", ""),
    collection_merged_file = Sys.getenv("COPS_COLLECTION_FILE", ""),
    log_dir = Sys.getenv("COPS_LOG_DIR", ""),
    console_token_file = Sys.getenv("COPS_CONSOLE_TOKEN_FILE", ""),
    console_ttl = as.integer(Sys.getenv("COPS_CONSOLE_TTL", "0")),
    console_log_dir = Sys.getenv("COPS_CONSOLE_LOG_DIR", ""),
    refresh_log = Sys.getenv("COPS_REFRESH_LOG", ""),
    reports_dir = Sys.getenv("COPS_REPORTS_DIR", ""),
    public_docs_dir = Sys.getenv("COPS_PUBLIC_DOCS_DIR", ""),
    notify_snapshot = Sys.getenv("COPS_NOTIFY_SNAPSHOT", ""),
    ipmi_cycle_file = Sys.getenv("COPS_IPMI_CYCLE_FILE", ""),
    slurm_head_example = Sys.getenv("COPS_SLURM_HEAD_EXAMPLE", ""),
    lib_dir = Sys.getenv("COPS_LIB_DIR", ""),
    state_offload = Sys.getenv("COPS_STATE_OFFLOAD", ""),
    state_replica_dir = Sys.getenv("COPS_STATE_REPLICA_DIR", ""),
    state_offload_interval_s = as.integer(
      Sys.getenv("COPS_STATE_OFFLOAD_INTERVAL_S", "0")),
    agent_port = as.integer(Sys.getenv("COPS_AGENT_PORT",
                                       Sys.getenv("COPS_EXPORTER_PORT", "0"))),
    updater_port = as.integer(Sys.getenv("COPS_UPDATER_PORT", "0")),
    agent_registry = Sys.getenv("COPS_AGENT_REGISTRY", ""),
    agent_ca_dir = Sys.getenv("COPS_AGENT_CA_DIR", ""),
    mgmt_ca_dir = Sys.getenv("COPS_MGMT_CA_DIR", ""),
    ssh_ca_dir = Sys.getenv("COPS_SSH_CA_DIR", ""),
    ssh_ca_principals = Sys.getenv("COPS_SSH_CA_PRINCIPALS", ""),
    agent_heartbeat_sec = as.integer(Sys.getenv("COPS_AGENT_HEARTBEAT_SEC", "0")),
    agent_telemetry_push = Sys.getenv("COPS_AGENT_TELEMETRY_PUSH", ""),
    admin_center = Sys.getenv("COPS_ADMIN_CENTER", ""),
    agent_stale_sec = as.integer(Sys.getenv("COPS_AGENT_STALE_SEC", "0")),
    agent_offline_sec = as.integer(Sys.getenv("COPS_AGENT_OFFLINE_SEC", "0")),
    data_service_url = Sys.getenv("COPS_DATA_SERVICE_URL", ""),
    data_service_token_file = Sys.getenv("COPS_DATA_SERVICE_TOKEN_FILE", ""),
    data_service_ca_file = Sys.getenv("COPS_DATA_SERVICE_CA_FILE", ""),
    data_service_daemon_file = Sys.getenv("COPS_DATA_SERVICE_DAEMON_FILE", ""),
    data_service_timeout_s = as.numeric(Sys.getenv("COPS_DATA_SERVICE_TIMEOUT_S", "0")),
    api_base = Sys.getenv("COPS_API_BASE", ""),
    api_token_file = Sys.getenv("COPS_API_TOKEN_FILE", ""),
    exporter_token_file = Sys.getenv("COPS_EXPORTER_TOKEN_FILE", ""),
    collector_command = Sys.getenv("COPS_COLLECTOR", ""),
    ssh_timeout = as.numeric(Sys.getenv("COPS_SSH_TIMEOUT", "0")),
    oob_lanplus = Sys.getenv("COPS_OOB_LANPLUS", ""),
    oob_collection = Sys.getenv("COPS_OOB_COLLECTION", ""),
    oob_collection_workers = as.integer(
      Sys.getenv("COPS_OOB_COLLECTION_WORKERS", "0")),
    oob_collection_timeout_sec = as.integer(
      Sys.getenv("COPS_OOB_COLLECTION_TIMEOUT_SEC", "0")),
    oob_collection_retries = as.integer(
      Sys.getenv("COPS_OOB_COLLECTION_RETRIES", "0")),
    oob_collection_rate_bmc_sec = as.integer(
      Sys.getenv("COPS_OOB_COLLECTION_RATE_BMC_SEC", "0")),
    oob_collection_circuit_failures = as.integer(
      Sys.getenv("COPS_OOB_COLLECTION_CIRCUIT_FAILURES", "0")),
    freeipmi_sdr_cache_dir = Sys.getenv("COPS_FREEIPMI_SDR_CACHE_DIR", ""),
    bmc_console_insecure_tls = Sys.getenv("COPS_BMC_CONSOLE_INSECURE_TLS", ""),
    vnc_default_port = as.integer(Sys.getenv("COPS_VNC_DEFAULT_PORT", "0")),
    console_paste_max_bytes = as.integer(
      Sys.getenv("COPS_CONSOLE_PASTE_MAX_BYTES", "0")),
    console_paste_key_delay_ms = as.integer(
      Sys.getenv("COPS_CONSOLE_PASTE_KEY_DELAY_MS", "0")),
    actor_key_file = Sys.getenv("COPS_ACTOR_KEY_FILE", ""),
    service_principals_file = Sys.getenv("COPS_SERVICE_PRINCIPALS_FILE", ""),
    service_key_file = Sys.getenv("COPS_SERVICE_KEY_FILE", ""),
    mgmt_edge = Sys.getenv("COPS_MGMT_EDGE", Sys.getenv("COPS_AGENT_EDGE", "")),
    agent_edge_ips = Sys.getenv("COPS_AGENT_EDGE_IPS", ""),
    mgmt_priv_domain = Sys.getenv("COPS_MGMT_PRIV_DOMAIN", ""),
    mgmt_ip = Sys.getenv("COPS_MGMT_IP", ""),
    snmp_creds_file = Sys.getenv("COPS_SNMP_CREDS_FILE", ""),
    config_dir = Sys.getenv("COPS_CONFIG_DIR", ""),
    node_hosts_file = Sys.getenv("COPS_NODE_HOSTS_FILE", "")
  )
  env[vapply(names(env), function(n) {
    v <- env[[n]]
    if (is.numeric(v)) return(is.finite(v) && v > 0)
    !is.null(v) && nzchar(as.character(v))
  }, logical(1))]
}

cops_site <- function() {
  if (exists("COPS_SITE", envir = .GlobalEnv)) {
    cached <- get("COPS_SITE", envir = .GlobalEnv)
    if (!is.null(cached) && is.list(cached)) return(cached)
  }

  cfg <- COPS_SITE_DEFAULTS

  # config/site.yml provides the base deployment configuration.
  path <- cops_site_config_path()
  if (file.exists(path)) {
    tryCatch({
      y <- yaml::read_yaml(path)
      if (is.list(y) && length(y) > 0) cfg <- cops_merge_site(cfg, y)
    }, error = function(e) {
      message("[COPS][site] failed to load ", path, ": ", conditionMessage(e))
    })
  }

  # Environment variables override site.yml for ops/runtime reconfiguration.
  env <- cops_site_env()
  if (length(env) > 0) cfg <- cops_merge_site(cfg, env)

  # Derive paths from the resolved base directories when not configured.
  if (!nzchar(as.character(cfg$config_dir)))
    cfg$config_dir <- file.path(cfg$app_dir, "config")
  if (!nzchar(as.character(cfg$racks_file)))
    cfg$racks_file <- file.path(cfg$config_dir, "racks.csv")
  if (!nzchar(as.character(cfg$bmc_map_file)))
    cfg$bmc_map_file <- file.path(cfg$config_dir, "bmc_map.txt")
  if (!nzchar(as.character(cfg$node_hosts_file)))
    cfg$node_hosts_file <- file.path(cfg$config_dir, "node_hosts.json")
  if (!nzchar(as.character(cfg$refresh_log)))
    cfg$refresh_log <- file.path(cfg$cache_dir, "refresh.log")
  if (!nzchar(as.character(cfg$reports_dir)))
    cfg$reports_dir <- file.path(cfg$cache_dir, "reports")
  if (!nzchar(as.character(cfg$public_docs_dir)))
    cfg$public_docs_dir <- file.path(cfg$cache_dir, "public-docs")
  if (!nzchar(as.character(cfg$notify_snapshot)))
    cfg$notify_snapshot <- file.path(cfg$cache_dir, "notify-prev-snapshot.rds")
  if (!nzchar(as.character(cfg$retired_assets_dir)))
    cfg$retired_assets_dir <- file.path(cfg$lib_dir, "retired-assets")
  if (!nzchar(as.character(cfg$workload_policies)))
    cfg$workload_policies <- file.path(cfg$config_dir,
                                       "workload_policies.yml")
  if (!nzchar(as.character(cfg$workload_db)))
    cfg$workload_db <- file.path(cfg$lib_dir, "workload.sqlite")
  if (!nzchar(as.character(cfg$users_db)))
    cfg$users_db <- file.path(cfg$lib_dir, "users.sqlite")
  if (!nzchar(as.character(cfg$agent_registry)))
    cfg$agent_registry <- file.path(cfg$lib_dir, "agent-registry.sqlite")
  if (!nzchar(as.character(cfg$collector_command)))
    cfg$collector_command <- file.path(cfg$app_dir, "bin", "cops-collect")

  assign("COPS_SITE", cfg, envir = .GlobalEnv)
  cfg
}

#' Drop the cached site map and re-resolve it (site.yml + env).  Writers
#' that modify config/site.yml in-process (the setup wizard, admin draft
#' apply) MUST call this after a successful write — otherwise every
#' accessor in this session keeps serving the pre-write cache.
cops_site_reload <- function() {
  if (exists("COPS_SITE", envir = .GlobalEnv)) {
    rm("COPS_SITE", envir = .GlobalEnv)
  }
  cops_site()
}

#' Canonical accessor for the Target Agent/edge port.  The legacy
#' COPS_EXPORTER_PORT variable is still honoured for one release.
cops_agent_port <- function() {
  port <- suppressWarnings(as.integer(Sys.getenv(
    "COPS_AGENT_PORT", Sys.getenv("COPS_EXPORTER_PORT", ""))))
  if (length(port) == 0L || is.na(port) || port < 1L)
    port <- suppressWarnings(as.integer(cops_site()$agent_port))
  if (length(port) == 0L || is.na(port) || port < 1L) port <- 3835L
  port
}

#' Canonical accessor for the cops-updater port (mTLS privileged-ops API).
cops_updater_port <- function() {
  port <- suppressWarnings(as.integer(Sys.getenv("COPS_UPDATER_PORT", "")))
  if (length(port) == 0L || is.na(port) || port < 1L)
    port <- suppressWarnings(as.integer(cops_site()$updater_port))
  if (length(port) == 0L || is.na(port) || port < 1L) port <- 3837L
  port
}

#' Opt-in agent telemetry PUSH ingestion (POST /api/v1/agents/telemetry ->
#' telemetry_queue spool -> cops_agent_telemetry_drain()).  Default OFF:
#' push only supplements the pull sweep — the sweep remains the
#' authoritative reconciliation path.  bin/cops-api honors the same flag
#' (env var wins, site.yml agent_telemetry_push is the file-level toggle).
cops_telemetry_push_enabled <- function() {
  v <- Sys.getenv("COPS_AGENT_TELEMETRY_PUSH", "")
  if (!nzchar(v)) v <- as.character(cops_site()$agent_telemetry_push %||% "")
  tolower(trimws(v)) %in% c("1", "true", "yes", "on")
}

#' Opt-in Administration Center shell (Config > Administration redesign).
#' Default OFF: the legacy tabbed Config workspace stays the default until
#' the new shell is verified.  Env var wins; site.yml `admin_center` is the
#' file-level toggle.
cops_admin_center_enabled <- function() {
  v <- Sys.getenv("COPS_ADMIN_CENTER", "")
  if (!nzchar(v)) v <- as.character(cops_site()$admin_center %||% "")
  tolower(trimws(v)) %in% c("1", "true", "yes", "on")
}

#' Local-authoritative state + NFS replica toggle.  When enabled the
#' node keeps lib_dir on its own filesystem and the refresh cycle
#' publishes a consistent replica to state_replica_dir for the standby.
cops_state_offload_enabled <- function() {
  v <- Sys.getenv("COPS_STATE_OFFLOAD", "")
  if (!nzchar(v)) v <- as.character(cops_site()$state_offload %||% "")
  tolower(trimws(v)) %in% c("1", "true", "yes", "on")
}

#' Path to a file inside the deployment configuration directory
#' (<app_dir>/config unless overridden).  Use this instead of
#' file.path(getwd(), "config", ...) so background collectors launched from
#' other working directories resolve the same files.
cops_config_file <- function(name) {
  file.path(cops_site()$config_dir, name)
}

#' TRUE when an edge spec names a wildcard bind address rather than a
#' client-reachable destination (COPS_AGENT_EDGE is a LISTENER bind spec —
#' 0.0.0.0/:: are valid to bind but must never be advertised to agents).
cops_edge_is_wildcard <- function(edge) {
  host <- sub(":.*$", "", sub("^[a-z]+://", "", trimws(edge %||% "")))
  host <- gsub("^\\[|\\]$", "", host)
  !nzchar(host) || host %in% c("0.0.0.0", "::", "*")
}

#' Port part of an edge spec ("" when absent).
cops_edge_port <- function(edge) {
  edge <- trimws(edge %||% "")
  if (!grepl(":", edge)) return("")
  sub("^.*:", "", sub("/+$", "", edge))
}

#' The management edge URL advertised to agents (enrollment, repo,
#' install.sh).  Must be a client-usable https://host:port — never a bind
#' wildcard.  Precedence:
#'   1. COPS_MGMT_EDGE           — explicit advertised URL, verbatim
#'   2. COPS_AGENT_EDGE          — only when it binds a specific name
#'   3. COPS_MGMT/site mgmt name + edge port — the canonical TLS identity
#'      (bin/cops-api issues the edge cert for this name, so the derived
#'      URL is the one --cacert verification actually matches)
#'   4. site.yml mgmt_edge       — configured fallback (may be a literal IP)
cops_mgmt_edge <- function() {
  edge <- Sys.getenv("COPS_MGMT_EDGE", "")
  if (nzchar(edge)) return(sub("/+$", "", edge))
  bind <- Sys.getenv("COPS_AGENT_EDGE", "")
  if (nzchar(bind) && !cops_edge_is_wildcard(bind)) {
    if (!grepl("^[a-z]+://", bind)) bind <- paste0("https://", bind)
    return(sub("/+$", "", bind))
  }
  port <- cops_edge_port(bind)
  site_edge <- as.character(cops_site()$mgmt_edge %||% "")
  if (!nzchar(port)) port <- cops_edge_port(site_edge)
  if (!nzchar(port)) port <- "3836"
  mgmt <- as.character(cops_site()$mgmt %||% "")
  if (nzchar(mgmt) && !cops_edge_is_wildcard(mgmt))
    return(sprintf("https://%s:%s", mgmt, port))
  if (nzchar(site_edge) && !cops_edge_is_wildcard(site_edge))
    return(sub("/+$", "", site_edge))
  ""
}

#' Canonical public URL for links that leave the management plane — mail,
#' warnings, incident references.  Precedence:
#'   1. explicit `public_url` site key / COPS_PUBLIC_URL
#'   2. `fnd` verbatim when it already is a URL or a hostname
#'   3. auth.cas.service_url — the CAS-registered public identity — when
#'      `fnd` is a bare IP (an IP means "no name was configured")
#'   4. `fnd` IP verbatim — a reachable address beats a guessed name.
#' Bare values without a scheme get https://; trailing slashes drop.
cops_public_url <- function() {
  site <- tryCatch(cops_site(), error = function(e) list())
  norm <- function(v) {
    v <- trimws(as.character(v %||% "")[1L])
    if (!nzchar(v)) return("")
    if (!grepl("^[a-z][a-z0-9+.-]*://", v, ignore.case = TRUE))
      v <- paste0("https://", v)
    sub("/+$", "", v)
  }
  pub <- norm(site$public_url)
  if (nzchar(pub)) return(pub)
  fnd_raw <- trimws(as.character(site$fnd %||% "")[1L])
  fnd <- norm(fnd_raw)
  if (grepl("^\\d{1,3}(\\.\\d{1,3}){3}(:\\d+)?$", fnd_raw) &&
      exists("cops_auth_cfg", mode = "function")) {
    svc <- tryCatch(
      trimws(as.character(cops_auth_cfg("cas", "service_url") %||% "")[1L]),
      error = function(e) "")
    if (nzchar(svc)) return(norm(svc))
  }
  fnd
}

#' Measured client-facing edge IP inventory for agent failover.  The
#' logical management name is the durable identity; these addresses are
#' connect candidates only.  Explicit site/env inventory is authoritative
#' first because a Proxmox frontend/VIP or second fabric address may not be
#' local to the management container at all.
cops_agent_edge_ips <- function() {
  site <- cops_site()
  vals <- character()
  add <- function(x) {
    x <- trimws(as.character(x %||% ""))
    x <- x[grepl("^\\d+\\.\\d+\\.\\d+\\.\\d+$", x)]
    x <- x[!x %in% c("0.0.0.0", "255.255.255.255")]
    for (ip in x) if (!ip %in% vals) vals <<- c(vals, ip)
    invisible(vals)
  }
  split_ips <- function(x) unlist(strsplit(as.character(x %||% ""), "[,\\s]+"))
  add(split_ips(site$agent_edge_ips))
  add(split_ips(Sys.getenv("COPS_AGENT_EDGE_IPS", "")))
  add(site$mgmt_ip)
  host <- sub(":.*$", "", sub("^[a-z]+://", "", sub("/+$", "",
    as.character(site$mgmt_edge %||% ""))))
  add(host)
  env_host <- sub(":.*$", "", sub("^[a-z]+://", "", sub("/+$", "",
    Sys.getenv("COPS_MGMT_EDGE", ""))))
  add(env_host)
  add(site$fnd)
  # Resolve the durable logical names each time the advertisement is built.
  # DNS/hosts is the migration signal controlled by the frontend/Proxmox
  # deployment; do not freeze the failover inventory at install time.
  resolve_ips <- function(name) {
    name <- trimws(as.character(name %||% ""))
    if (!nzchar(name) || grepl("^\\d+\\.\\d+\\.\\d+\\.\\d+$", name) ||
        !grepl("^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$", name)) {
      return(character())
    }
    out <- tryCatch(
      system2("getent", c("ahostsv4", name), stdout = TRUE, stderr = FALSE),
      error = function(e) character(), warning = function(w) character())
    if (!length(out)) return(character())
    sub("^\\s*([^\\s]+).*$", "\\1", out)
  }
  mgmt_name <- as.character(site$mgmt %||% "")
  add(resolve_ips(mgmt_name))
  domain <- as.character(site$mgmt_priv_domain %||% "")
  if (nzchar(mgmt_name) && nzchar(domain) &&
      !grepl(".", mgmt_name, fixed = TRUE)) {
    add(resolve_ips(paste0(mgmt_name, ".", domain)))
  }
  add(resolve_ips(site$fnd))
  local <- tryCatch(strsplit(system2("hostname", "-I", stdout = TRUE,
    stderr = FALSE), "\\s+")[[1L]], error = function(e) character())
  add(local)
  vals
}

#' Canonical management-edge metadata sent in authenticated heartbeat
#' replies.  Agents may adopt `url` only after the CA/mTLS-verified beat;
#' `ips` seed measured failover pins and never relax TLS verification.
cops_agent_edge_advertisement <- function() {
  site <- cops_site()
  edge <- cops_mgmt_edge()
  port <- cops_edge_port(edge)
  if (!nzchar(port)) port <- cops_edge_port(site$mgmt_edge %||% "")
  if (!nzchar(port)) port <- "3836"
  mgmt <- as.character(site$mgmt %||% "copsmgmt")
  if (!nzchar(mgmt)) mgmt <- "copsmgmt"
  ips <- cops_agent_edge_ips()
  list(
    url = sprintf("https://%s:%s", mgmt, port),
    name = mgmt,
    domain = as.character(site$mgmt_priv_domain %||% ""),
    ip = if (length(ips)) ips[[1L]] else "",
    ips = as.list(ips))
}

# Eagerly resolve once so COPS_SITE exists for direct readers/tests; this is
# also what makes config/site.yml effective (a bare `COPS_SITE <-
# COPS_SITE_DEFAULTS` assignment here would short-circuit all merging).
invisible(cops_site())
