# =============================================================================
# startup_guard.R — production fail-closed contamination guard
# =============================================================================
#
# Production services call cops_production_guard() at startup.  It refuses
# to boot when the environment carries test-only seams or resolved state
# paths point into test/temp territory — a production instance must never
# silently run on fixture state.
#
# The single escape hatch is COPS_DEV_INSTANCE=1, an explicit operator
# declaration that this is a development/test instance (the ui-verify
# harness and isolated dev runs set it).  It is never set by deployment.

# Environment variables that must NEVER be present on a production
# service.  These were retired seams — none of them change behavior
# anymore, so a set variable can only mean the process was launched with
# a contaminated test environment.  Fail closed rather than guess.
COPS_FORBIDDEN_TEST_ENV <- c(
  # Retired: canned SNMP output.  Tests inject exec_fn explicitly.
  "COPS_SNMP_MOCK_DIR",
  # Retired: auth bootstrap bypass.  Harnesses write an explicit
  # auth-mode file into their isolated tree instead.
  "COPS_TEST_MODE",
  # Retired: redirected every institutional email.  Template review now
  # rebinds cops_institutional_email_for() in its own session.
  "COPS_TEST_EMAIL",
  # Generic fixture/seed feeds — no legitimate production meaning.
  "COPS_FIXTURE_DIR",
  "COPS_SEED_DIR",
  "COPS_UI_FIXTURE"
)

# cops_site() keys whose resolved path must not live under the process
# tempdir or the repo's tests/ tree on a production instance.
COPS_GUARD_PATH_KEYS <- c(
  "racks_file", "collection_dir", "collection_merged_file", "auth_db",
  "auth_mode_file", "agent_registry", "snmp_creds_file", "bmc_creds_file",
  "bmc_map_file", "clusters_config", "audit_log"
)

#' TRUE when `path` resolves inside `root` (or equals it).
cops_path_under <- function(path, root) {
  if (!nzchar(cops_or_dash(path, "")) || !nzchar(cops_or_dash(root, ""))) {
    return(FALSE)
  }
  p <- normalizePath(path, mustWork = FALSE)
  r <- normalizePath(root, mustWork = FALSE)
  identical(p, r) || startsWith(paste0(p, "/"), paste0(r, "/"))
}

#' Production startup contamination check.  Returns TRUE invisibly when
#' the environment is clean; stop()s with an explicit report otherwise.
#' `env`/`site` are injectable so tests exercise the guard without
#' mutating their own process environment.
cops_production_guard <- function(env = Sys.getenv, site = NULL) {
  if (identical(env("COPS_DEV_INSTANCE"), "1")) return(invisible(TRUE))

  problems <- character(0)
  for (v in COPS_FORBIDDEN_TEST_ENV) {
    if (nzchar(env(v))) {
      problems <- c(problems,
        sprintf("test-only environment variable %s is set", v))
    }
  }

  site <- site %||% tryCatch(cops_site(), error = function(e) NULL)
  if (is.list(site)) {
    tmp <- normalizePath(tempdir(), mustWork = FALSE)
    tests_dir <- file.path(
      tryCatch(cops_or_dash(site$app_dir, ""), error = function(e) ""),
      "tests")
    for (key in COPS_GUARD_PATH_KEYS) {
      p <- cops_or_dash(site[[key]], "")
      if (!nzchar(p)) next
      if (cops_path_under(p, tmp)) {
        problems <- c(problems, sprintf(
          "site path %s=%s resolves under the process tempdir", key, p))
      } else if (nzchar(tests_dir) && cops_path_under(p, tests_dir)) {
        problems <- c(problems, sprintf(
          "site path %s=%s resolves inside the tests/ tree", key, p))
      }
    }
  }

  if (length(problems)) {
    stop(paste0(
      "COPS production startup refused — test contamination detected:\n  - ",
      paste(problems, collapse = "\n  - "),
      "\nUnset the test-only variables / point paths at production state, ",
      "or set COPS_DEV_INSTANCE=1 to declare a development instance."),
      call. = FALSE)
  }
  invisible(TRUE)
}

# =============================================================================
# Fixture-side guard — the reverse direction of cops_production_guard().
# A declared development/fixture instance (COPS_DEV_INSTANCE=1) must never
# resolve a writable state path into production territory.  Checked at dev
# startup and inside the inventory write service so a stray fixture env can
# never reach production state.
#
# There is deliberately NO production-override escape here: production
# services never set COPS_DEV_INSTANCE, so the guard simply does not run
# for them.
# =============================================================================

# Writable-path env vars a fixture must keep out of production territory
# (mirrors COPS_FIXTURE_WRITABLE_VARS in bin/cops-fixture-guard).
COPS_FIXTURE_WRITABLE_ENV <- c(
  "COPS_COLLECTION_DIR", "COPS_COLLECTION_FILE", "COPS_CONFIG_DIR",
  "COPS_CACHE_DIR", "COPS_LIB_DIR", "COPS_RACKS", "COPS_RACKS_PATH",
  "COPS_AUTH_DB", "COPS_AUTH_MODE_FILE", "COPS_AGENT_REGISTRY",
  "COPS_FETCH_STATUS_FILE", "COPS_FETCH_LOCK", "COPS_AUDIT_LOG",
  "COPS_RETIRED_ASSETS_DIR", "COPS_SEL_ARCHIVE_DIR",
  "COPS_CLUSTERS_CONFIG", "COPS_BMC_CREDS_FILE", "COPS_BMC_CREDS",
  "COPS_BMC_MAP_FILE", "COPS_LOG_DIR", "COPS_CONSOLE_TOKEN_FILE",
  "COPS_CONSOLE_LOG_DIR", "COPS_REFRESH_LOG", "COPS_REPORTS_DIR",
  "COPS_NOTIFY_SNAPSHOT", "COPS_IPMI_CYCLE_FILE", "COPS_AGENT_CA_DIR",
  "COPS_API_TOKEN_FILE", "COPS_EXPORTER_TOKEN_FILE",
  "COPS_NODE_HOSTS_FILE", "COPS_PROXY_SECRET_FILE",
  "COPS_SECURITY_CONFIG", "COPS_SNAPSHOT_RESTORE_LOCK",
  "COPS_SETUP_STATE_FILE", "COPS_SITE_CONFIG", "COPS_SNMP_CREDS_FILE"
)

# Roots a fixture writable path must never resolve under.  <app_dir>/config
# is added dynamically — the checked-in repo config is production state for
# the served tree and must not absorb fixture writes either.  The /etc
# family is matched as a PATH PREFIX ("/etc/cops" covers cops, cops-hpc,
# cops-hpc-ops, cops-agent); the others match as directory roots.
COPS_FIXTURE_PROTECTED_PREFIXES <- c("/etc/cops")
COPS_FIXTURE_PROTECTED_ROOTS <- c("/var/lib/cops", "/var/log/cops")

#' Fixture isolation check.  When `env("COPS_DEV_INSTANCE") == "1"` every
#' writable COPS_* path must resolve OUTSIDE the protected production
#' roots; violations stop() with an explicit report.  Non-dev processes
#' pass through untouched.  `extra_paths` lets write services check a
#' resolved path directly (e.g. the racks.csv a caller passed in).
cops_fixture_guard <- function(env = Sys.getenv, app_dir = NULL,
                               extra_paths = character(0)) {
  if (!identical(env("COPS_DEV_INSTANCE"), "1")) return(invisible(TRUE))

  app_dir <- cops_or_dash(app_dir, env("COPS_APP_DIR"))
  roots <- COPS_FIXTURE_PROTECTED_ROOTS
  if (nzchar(app_dir)) roots <- c(roots, file.path(app_dir, "config"))

  protected_hit <- function(p) {
    pn <- normalizePath(p, mustWork = FALSE)
    pre <- COPS_FIXTURE_PROTECTED_PREFIXES[
      startsWith(pn, COPS_FIXTURE_PROTECTED_PREFIXES)]
    if (length(pre)) return(pre[1])
    hit <- roots[vapply(roots, function(r) cops_path_under(pn, r), TRUE)]
    if (length(hit)) hit[1] else character(0)
  }

  problems <- character(0)
  for (v in COPS_FIXTURE_WRITABLE_ENV) {
    p <- env(v)
    if (!nzchar(p)) next
    hit <- protected_hit(p)
    if (length(hit)) problems <- c(problems, sprintf(
      "%s=%s resolves under protected path %s", v, p, hit[1]))
  }
  # Resolved site paths: site.yml can pin a production path that a scoped
  # env var (e.g. COPS_LIB_DIR) never overrides — check the RESOLVED
  # locations, not just the raw env vars.  Only meaningful when `env` is the
  # real process environment, since cops_site() reads Sys.getenv directly.
  site <- if (identical(env, Sys.getenv)) tryCatch(
    if (exists("cops_site", mode = "function")) cops_site() else NULL,
    error = function(e) NULL) else NULL
  if (is.list(site)) {
    for (key in c("racks_file", "agent_registry", "auth_db",
                  "collection_dir", "audit_log", "site_config")) {
      p <- cops_or_dash(site[[key]], "")
      if (!nzchar(p)) next
      hit <- protected_hit(p)
      if (length(hit)) problems <- c(problems, sprintf(
        "resolved site path %s=%s resolves under protected path %s",
        key, p, hit[1]))
    }
  }
  for (p in extra_paths) {
    if (!nzchar(p)) next
    hit <- protected_hit(p)
    if (length(hit)) problems <- c(problems, sprintf(
      "writable path %s resolves under protected path %s", p, hit[1]))
  }

  if (length(problems)) {
    stop(paste0(
      "COPS fixture isolation violated — writable path resolves into ",
      "production territory:\n  - ", paste(problems, collapse = "\n  - "),
      "\nRepoint the COPS_* variables at the fixture workspace."),
      call. = FALSE)
  }
  invisible(TRUE)
}
