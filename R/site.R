# R/site.R — site/deployment topology and owner-specific constants.
#
# These values are intentionally not hard-coded so the same COPS codebase can
# be distributed and installed on different management/frontend pairs without
# source edits.  Override them via config/site.yml or COPS_* environment
# variables.

COPS_SITE_DEFAULTS <- list(
  mgmt = Sys.getenv("COPS_MGMT", "cops-mgmt"),
  fnd  = Sys.getenv("COPS_FND", "cops.example.edu"),
  fnd_port = as.integer(Sys.getenv("COPS_FND_PORT", "3838")),
  shiny_port = as.integer(Sys.getenv("COPS_SHINY_PORT", "3838")),
  websockify_port = as.integer(Sys.getenv("COPS_WEBSOCKIFY_PORT", "6080")),
  tunnel_port = as.integer(Sys.getenv("COPS_TUNNEL_PORT", "3837")),
  ssh_user = Sys.getenv("COPS_SSH_USER", "root"),
  admin_email = Sys.getenv("COPS_ADMIN_EMAIL", "admin@example.edu"),
  institutional_domain = Sys.getenv("COPS_INSTITUTIONAL_DOMAIN", "example.edu"),
  from_name = Sys.getenv("COPS_FROM_NAME", "COPS Cluster Operations"),
  from_address = Sys.getenv("COPS_FROM_ADDRESS", "cops@example.edu"),
  superusers = Sys.getenv("COPS_SUPERUSERS", "root,admin"),
  bootstrap_admins = Sys.getenv("COPS_BOOTSTRAP_ADMINS", "root,admin"),
  clusters_config = Sys.getenv("COPS_CLUSTERS_CONFIG",
                               Sys.getenv("COPS_CLUSTERS_CONFIG", "/etc/cops-hpc/clusters/clusters.json")),
  bmc_creds_file = Sys.getenv("COPS_BMC_CREDS_FILE",
                              Sys.getenv("COPS_BMC_CREDS", "/etc/cops-hpc/bmc_creds.json")),
  racks_file = Sys.getenv("COPS_RACKS_FILE",
                          Sys.getenv("COPS_RACKS", file.path(Sys.getenv("COPS_APP_DIR", "/opt/COPS"), "config", "racks.csv"))),
  bmc_map_file = Sys.getenv("COPS_BMC_MAP_FILE",
                            Sys.getenv("COPS_BMC_MAP", file.path(Sys.getenv("COPS_APP_DIR", "/opt/COPS"), "config", "bmc_map.txt"))),
  master_key = Sys.getenv("COPS_MASTER_KEY", "/etc/cops-auth/master.key"),
  auth_db = Sys.getenv("COPS_AUTH_DB", "/var/lib/cops-auth/auth.sqlite"),
  auth_mode_file = Sys.getenv("COPS_AUTH_MODE_FILE", "/var/lib/cops-auth/control/auth-mode.json"),
  auth_legacy_password_file = Sys.getenv("COPS_AUTH_LEGACY_PASSWORD_FILE", "/etc/cops-hpc/auth.json"),
  audit_log = Sys.getenv("COPS_AUDIT_LOG", "/var/log/cops-hpc-ops/audit.log"),
  sel_archive_dir = Sys.getenv("COPS_SEL_ARCHIVE_DIR", "/var/lib/cops/sel-archive"),
  retired_assets_dir = Sys.getenv("COPS_RETIRED_ASSETS_DIR", ""),
  app_dir = Sys.getenv("COPS_APP_DIR", "/opt/COPS"),
  cache_dir = Sys.getenv("COPS_CACHE_DIR",
                         Sys.getenv("COPS_CACHE_DIR", "/var/cache/cops-hpc-ops")),
  collection_dir = Sys.getenv("COPS_COLLECTION_DIR",
                              Sys.getenv("COPS_COLLECTION_DIR", "/etc/cops-hpc-ops/collection")),
  collection_merged_file = Sys.getenv("COPS_COLLECTION_FILE",
                                      Sys.getenv("COPS_COLLECTION_FILE", "/etc/cops-hpc-ops/collection/merged/all.json")),
  log_dir = Sys.getenv("COPS_LOG_DIR", "/var/log/cops-hpc-ops"),
  console_token_file = Sys.getenv("COPS_CONSOLE_TOKEN_FILE", "/etc/cops-hpc-ops/console-tokens"),
  console_ttl = as.integer(Sys.getenv("COPS_CONSOLE_TTL", "3600")),
  console_log_dir = Sys.getenv("COPS_CONSOLE_LOG_DIR", "/var/log/cops-hpc-ops"),
  refresh_log = Sys.getenv("COPS_REFRESH_LOG", ""),
  reports_dir = Sys.getenv("COPS_REPORTS_DIR", ""),
  public_docs_dir = Sys.getenv("COPS_PUBLIC_DOCS_DIR", ""),
  notify_snapshot = Sys.getenv("COPS_NOTIFY_SNAPSHOT", ""),
  ipmi_cycle_file = Sys.getenv("COPS_IPMI_CYCLE_FILE", "/etc/cops-hpc-ops/collection/cycle_min"),
  slurm_head_example = Sys.getenv("COPS_SLURM_HEAD_EXAMPLE", "cluster-head"),
  lib_dir = Sys.getenv("COPS_LIB_DIR", "/var/lib/cops")
)

COPS_SITE <- COPS_SITE_DEFAULTS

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

cops_site <- function() {
  if (exists("COPS_SITE", envir = .GlobalEnv)) {
    cached <- get("COPS_SITE", envir = .GlobalEnv)
    if (!is.null(cached) && is.list(cached)) return(cached)
  }

  cfg <- COPS_SITE_DEFAULTS

  # Environment variables override defaults.
  env <- list(
    mgmt = Sys.getenv("COPS_MGMT", ""),
    fnd  = Sys.getenv("COPS_FND", ""),
    fnd_port = as.integer(Sys.getenv("COPS_FND_PORT", "0")),
    shiny_port = as.integer(Sys.getenv("COPS_SHINY_PORT", "0")),
    websockify_port = as.integer(Sys.getenv("COPS_WEBSOCKIFY_PORT", "0")),
    tunnel_port = as.integer(Sys.getenv("COPS_TUNNEL_PORT", "0")),
    ssh_user = Sys.getenv("COPS_SSH_USER", ""),
    admin_email = Sys.getenv("COPS_ADMIN_EMAIL", ""),
    institutional_domain = Sys.getenv("COPS_INSTITUTIONAL_DOMAIN", ""),
    from_name = Sys.getenv("COPS_FROM_NAME", ""),
    from_address = Sys.getenv("COPS_FROM_ADDRESS", ""),
    superusers = Sys.getenv("COPS_SUPERUSERS", ""),
    bootstrap_admins = Sys.getenv("COPS_BOOTSTRAP_ADMINS", ""),
    clusters_config = Sys.getenv("COPS_CLUSTERS_CONFIG", ""),
    bmc_creds_file = Sys.getenv("COPS_BMC_CREDS_FILE", ""),
    racks_file = Sys.getenv("COPS_RACKS_FILE", ""),
    bmc_map_file = Sys.getenv("COPS_BMC_MAP_FILE", ""),
    master_key = Sys.getenv("COPS_MASTER_KEY", ""),
    auth_db = Sys.getenv("COPS_AUTH_DB", ""),
    auth_mode_file = Sys.getenv("COPS_AUTH_MODE_FILE", ""),
    auth_legacy_password_file = Sys.getenv("COPS_AUTH_LEGACY_PASSWORD_FILE", ""),
    audit_log = Sys.getenv("COPS_AUDIT_LOG", ""),
    sel_archive_dir = Sys.getenv("COPS_SEL_ARCHIVE_DIR", ""),
    retired_assets_dir = Sys.getenv("COPS_RETIRED_ASSETS_DIR", ""),
    app_dir = Sys.getenv("COPS_APP_DIR", ""),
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
    lib_dir = Sys.getenv("COPS_LIB_DIR", "")
  )

  # Drop empty env values so they don't overwrite defaults.
  env <- env[vapply(names(env), function(n) {
    v <- env[[n]]
    if (is.integer(v)) return(v > 0)
    !is.null(v) && nzchar(as.character(v))
  }, logical(1))]

  # config/site.yml provides the base deployment configuration.
  path <- file.path(getwd(), "config", "site.yml")
  if (file.exists(path)) {
    tryCatch({
      y <- yaml::read_yaml(path)
      if (is.list(y) && length(y) > 0) cfg <- cops_merge_site(cfg, y)
    }, error = function(e) {
      message("[COPS][site] failed to load config/site.yml: ", conditionMessage(e))
    })
  }

  # Environment variables override site.yml for ops/runtime reconfiguration.
  if (length(env) > 0) cfg <- cops_merge_site(cfg, env)

  # Derive cache-derived paths when not explicitly configured.
  if (!nzchar(as.character(cfg$refresh_log))) cfg$refresh_log <- file.path(cfg$cache_dir, "refresh.log")
  if (!nzchar(as.character(cfg$reports_dir))) cfg$reports_dir <- file.path(cfg$cache_dir, "reports")
  if (!nzchar(as.character(cfg$public_docs_dir))) cfg$public_docs_dir <- file.path(cfg$cache_dir, "public-docs")
  if (!nzchar(as.character(cfg$notify_snapshot))) cfg$notify_snapshot <- file.path(cfg$cache_dir, "notify-prev-snapshot.rds")
  if (!nzchar(as.character(cfg$retired_assets_dir))) cfg$retired_assets_dir <- file.path(cfg$lib_dir, "retired-assets")

  assign("COPS_SITE", cfg, envir = .GlobalEnv)
  cfg
}
