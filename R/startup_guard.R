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
