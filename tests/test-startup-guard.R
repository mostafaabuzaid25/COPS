#!/usr/bin/env Rscript
# tests/test-startup-guard.R — production contamination guard assertions.
#
#   1. Clean environment + real state paths -> startup allowed.
#   2. Any retired test-seam env var set -> startup refuses, naming it.
#   3. State paths under tempdir()/tests tree -> startup refuses.
#   4. COPS_DEV_INSTANCE=1 is the explicit development opt-out.
#   5. Entry points actually invoke the guard (app.R, cops-collect,
#      cops-snmp-poll, cops-refresh, cops-api).

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "startup_guard.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}
refused <- function(expr) {
  err <- tryCatch({ force(expr); NULL }, error = identity)
  if (is.null(err)) return("")
  conditionMessage(err)
}

mk_env <- function(...) {
  vals <- list(...)
  function(key) cops_or_dash(vals[[key]], "")
}
clean_site <- list(
  app_dir = base,
  racks_file = file.path(base, "config", "racks.csv"),
  collection_dir = "/etc/cops-hpc-ops/collection",
  collection_merged_file = "/etc/cops-hpc-ops/collection/merged/all.json",
  auth_db = "/var/lib/cops-auth/auth.sqlite",
  auth_mode_file = "/var/lib/cops-auth/control/auth-mode.json",
  agent_registry = "/var/lib/cops/agent-registry.sqlite",
  snmp_creds_file = "/etc/cops-hpc-ops/snmp_creds.json",
  bmc_creds_file = "/etc/cops-hpc/bmc_creds.json",
  bmc_map_file = "/etc/cops-hpc/bmc_map.txt",
  clusters_config = "/etc/cops-hpc/clusters/clusters.json",
  audit_log = "/var/log/cops-hpc-ops/audit.log"
)

# -- 1. Clean production environment ----------------------------------------
check(isTRUE(cops_production_guard(env = mk_env(), site = clean_site)),
      "1. clean environment allowed")

# -- 2. Retired test seams refuse -------------------------------------------
for (v in c("COPS_SNMP_MOCK_DIR", "COPS_TEST_MODE", "COPS_TEST_EMAIL",
            "COPS_FIXTURE_DIR", "COPS_SEED_DIR", "COPS_UI_FIXTURE")) {
  env <- mk_env(); env_vals <- setNames(list("x"), v)
  env_fn <- function(key) cops_or_dash(env_vals[[key]], "")
  msg <- refused(cops_production_guard(env = env_fn, site = clean_site))
  check(nzchar(msg) && grepl(v, msg, fixed = TRUE),
        sprintf("2. %s refuses startup and names itself", v))
}

# -- 3. Contaminated paths refuse -------------------------------------------
bad_tmp <- modifyList(clean_site,
  list(racks_file = file.path(tempdir(), "racks.csv")))
msg <- refused(cops_production_guard(env = mk_env(), site = bad_tmp))
check(grepl("tempdir", msg), "3. racks_file under tempdir refused")

bad_tests <- modifyList(clean_site,
  list(collection_dir = file.path(base, "tests", "ui", "work")))
msg <- refused(cops_production_guard(env = mk_env(), site = bad_tests))
check(grepl("tests/", msg), "3. collection_dir inside tests/ refused")

# -- 4. Explicit dev opt-out --------------------------------------------------
dirty <- mk_env(COPS_DEV_INSTANCE = "1", COPS_TEST_MODE = "1")
check(isTRUE(cops_production_guard(env = dirty, site = bad_tmp)),
      "4. COPS_DEV_INSTANCE=1 opts a dev instance out")

# -- 5. Entry points wired ---------------------------------------------------
entry_has_guard <- function(path, pattern) {
  src <- paste(readLines(file.path(base, path), warn = FALSE),
               collapse = "\n")
  grepl(pattern, src)
}
check(entry_has_guard("app.R", "cops_production_guard"),
      "5. app.R invokes the guard")
check(entry_has_guard("bin/cops-collect", "cops_production_guard"),
      "5. cops-collect invokes the guard")
check(entry_has_guard("bin/cops-snmp-poll", "cops_production_guard"),
      "5. cops-snmp-poll invokes the guard")
check(entry_has_guard("bin/cops-refresh", "COPS_SNMP_MOCK_DIR"),
      "5. cops-refresh checks forbidden env")
check(entry_has_guard("bin/cops-api", "_FORBIDDEN_TEST_ENV"),
      "5. cops-api checks forbidden env")

cat(sprintf("\nStartup guard tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
