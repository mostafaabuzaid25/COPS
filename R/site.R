# R/site.R — site/deployment topology and owner-specific constants.
#
# These values are intentionally not hard-coded so the same COPS codebase can
# be distributed and installed on different management/frontend pairs without
# source edits.  Override them via config/site.yml or COPS_* environment
# variables.

KSL_SITE_DEFAULTS <- list(
  mgmt = "hpcmgmt1",
  fnd  = "cops.case.edu",
  fnd_port = 3838,
  admin_email = "mxa1026@case.edu",
  from_name = "COPS Cluster Operations",
  from_address = "cops@case.edu",
  superusers = "root,mxa1026",
  bootstrap_admins = "root,mxa1026",
  console_token_file = "/etc/ksl-hpc-ops/console-tokens",
  console_ttl = 3600
)

KSL_SITE <- KSL_SITE_DEFAULTS

ksl_merge_site <- function(base, override) {
  if (!is.list(override) || length(override) == 0) return(base)
  res <- base
  for (nm in names(override)) {
    if (nm %in% names(res) && is.list(res[[nm]]) && is.list(override[[nm]]) &&
        !is.null(names(override[[nm]]))) {
      res[[nm]] <- ksl_merge_site(res[[nm]], override[[nm]])
    } else {
      res[[nm]] <- override[[nm]]
    }
  }
  res
}

ksl_site <- function() {
  if (exists("KSL_SITE", envir = .GlobalEnv)) {
    cached <- get("KSL_SITE", envir = .GlobalEnv)
    if (!is.null(cached) && is.list(cached)) return(cached)
  }

  cfg <- KSL_SITE_DEFAULTS

  # Environment variables override defaults.
  env <- list(
    mgmt = Sys.getenv("COPS_MGMT", ""),
    fnd  = Sys.getenv("COPS_FND", ""),
    fnd_port = as.integer(Sys.getenv("COPS_FND_PORT", "0")),
    admin_email = Sys.getenv("COPS_ADMIN_EMAIL", ""),
    from_name = Sys.getenv("COPS_FROM_NAME", ""),
    from_address = Sys.getenv("COPS_FROM_ADDRESS", ""),
    superusers = Sys.getenv("COPS_SUPERUSERS", ""),
    bootstrap_admins = Sys.getenv("COPS_BOOTSTRAP_ADMINS", ""),
    console_token_file = Sys.getenv("COPS_CONSOLE_TOKEN_FILE", ""),
    console_ttl = as.integer(Sys.getenv("COPS_CONSOLE_TTL", "0"))
  )

  # Drop empty env values so they don't overwrite defaults.
  env <- env[vapply(names(env), function(n) {
    v <- env[[n]]
    if (is.integer(v)) return(v > 0)
    !is.null(v) && nzchar(as.character(v))
  }, logical(1))]

  if (length(env) > 0) cfg <- ksl_merge_site(cfg, env)

  # config/site.yml can be used for persistent per-deployment values.
  path <- file.path(getwd(), "config", "site.yml")
  if (file.exists(path)) {
    tryCatch({
      y <- yaml::read_yaml(path)
      if (is.list(y) && length(y) > 0) cfg <- ksl_merge_site(cfg, y)
    }, error = function(e) {
      message("[COPS][site] failed to load config/site.yml: ", conditionMessage(e))
    })
  }

  assign("KSL_SITE", cfg, envir = .GlobalEnv)
  cfg
}
