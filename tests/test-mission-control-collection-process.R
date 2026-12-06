#!/usr/bin/env Rscript
# Actual process cancellation during a controlled canonical-style bootstrap.
# No application, stores, collector, network endpoint or infrastructure action.
source("R/utils.R")
helper <- commandArgs(TRUE)
source(if (length(helper)) helper[1L] else "R/admin_sections.R")
results <- list()
check <- function(name, ok, detail = "") {
  results[[length(results) + 1L]] <<- list(name = name, ok = isTRUE(ok), detail = detail)
  cat(if (isTRUE(ok)) "PASS " else "FAIL ", name, if (nzchar(detail)) paste0(" — ", detail), "\n", sep = "")
}
fixture <- tempfile("cops-collection-process-")
dir.create(fixture)
app <- file.path(fixture, "app")
dir.create(file.path(app, "R"), recursive = TRUE)
state <- file.path(fixture, "state")
dir.create(state)
old_env <- Sys.getenv()
cops_keys <- names(old_env)[startsWith(names(old_env), "COPS_")]
Sys.unsetenv(cops_keys)
paths <- c(config_dir = "config", cache_dir = "cache", lib_dir = "lib",
  collection_dir = "collection", collection_merged_file = "collection/merged/all.json",
  racks_file = "racks.csv", agent_registry = "registry.sqlite", auth_db = "auth.sqlite",
  auth_runtime_db = "runtime.sqlite", auth_mode_file = "auth-mode.json",
  log_dir = "log",
  audit_log = "audit.log", site_config = "site.yml", clusters_config = "clusters.json",
  bmc_creds_file = "bmc-creds.json", bmc_map_file = "bmc-map.txt",
  snmp_creds_file = "snmp-creds.json")
paths <- setNames(file.path(state, paths), names(paths))
dir.create(paths[["config_dir"]]); dir.create(paths[["cache_dir"]])
writeLines(sprintf('%s: "%s"', names(paths), paths), paths[["site_config"]])
do.call(Sys.setenv, as.list(c(COPS_DEV_INSTANCE = "1", COPS_APP_DIR = app,
  COPS_SITE_CONFIG = paths[["site_config"]], COPS_COLLECTION_DIR = paths[["collection_dir"]],
  COPS_COLLECTION_FILE = paths[["collection_merged_file"]],
  COPS_CONFIG_DIR = paths[["config_dir"]], COPS_CACHE_DIR = paths[["cache_dir"]],
  COPS_LIB_DIR = paths[["lib_dir"]], COPS_AGENT_REGISTRY = paths[["agent_registry"]],
  COPS_AUTH_DB = paths[["auth_db"]], COPS_AUTH_RUNTIME_DB = paths[["auth_runtime_db"]],
  COPS_AUDIT_LOG = paths[["audit_log"]])))
for (file in c("site.R", "utils.R", "startup_guard.R", "source_loader.R"))
  file.copy(file.path("R", file), file.path(app, "R", file))
order_file <- file.path(state, "source-order")
bootstrap_file <- file.path(state, "bootstrap-active")
release_file <- file.path(state, "finish")
warm_file <- file.path(state, "warm-invoked")
rq <- function(x) encodeString(x, quote = '"')
writeLines(c(
  'source("R/site.R"); source("R/startup_guard.R"); source("R/source_loader.R")',
  'COPS_R_SOURCES <- c("R/phase-one.R", "R/phase-two.R")',
  # A deterministic dangerous warm-up models the actual mclapply path.
  sprintf('cops_rbc_warm <- function(paths) { writeLines("warm", %s); parallel::mclapply(1:2, function(i) Sys.sleep(60), mc.cores = 2L) }', rq(warm_file)),
  'cops_rbc_warm(COPS_R_SOURCES)',
  'for (.cops_src in COPS_R_SOURCES) cops_source(.cops_src)',
  'rm(.cops_src)'
), file.path(app, "R/app_sources.R"))
writeLines(c(
  sprintf('writeLines("first", %s)', rq(order_file)),
  sprintf('if (!file.exists(%s)) { writeLines("active", %s); Sys.sleep(60) }', rq(release_file), rq(bootstrap_file))
), file.path(app, "R/phase-one.R"))
writeLines(c(
  sprintf('cat("second\\n", file = %s, append = TRUE)', rq(order_file)),
  sprintf('cops_oob_collection_status <- function() list(order = readLines(%s), collection_dir = cops_site()$collection_dir, collection_file = Sys.getenv("COPS_COLLECTION_FILE"), cwd = getwd())', rq(order_file))
), file.path(app, "R/phase-two.R"))
jobs <- list()
marker <- function(job) job$proc$.__enclos_env__$private$tree_id
members <- function(job) {
  handles <- ps::ps_find_tree(marker(job))
  Filter(function(p) isTRUE(tryCatch(ps::ps_is_running(p) &&
    !identical(ps::ps_status(p), "zombie"), error = function(e) FALSE)), handles)
}
pids <- function(handles) vapply(handles, ps::ps_pid, integer(1))
wait_for <- function(predicate, seconds = 5) {
  deadline <- Sys.time() + seconds
  while (Sys.time() < deadline) {
    if (isTRUE(predicate())) return(TRUE)
    Sys.sleep(0.03)
  }
  FALSE
}
cleanup <- function() {
  for (job in jobs) {
    try(ps::ps_kill_tree(marker(job)), silent = TRUE)
    try(job$proc$wait(1000), silent = TRUE)
    unlink(job$path)
  }
  Sys.unsetenv(names(Sys.getenv())[startsWith(names(Sys.getenv()), "COPS_")])
  if (length(cops_keys)) do.call(Sys.setenv, as.list(old_env[cops_keys]))
  unlink(fixture, recursive = TRUE)
}
main <- function() {
  on.exit(cleanup(), add = TRUE)
  for (reason in c("configuration reset", "session close")) {
    unlink(c(order_file, bootstrap_file, warm_file))
    job <- cops_admin_collection_status_start(app)
    if (is.null(job)) { check(paste(reason, "starts actual R process"), FALSE); next }
    jobs[[length(jobs) + 1L]] <<- job
    reached <- wait_for(function() file.exists(bootstrap_file), 4)
    descendants <- setdiff(pids(members(job)), job$proc$get_pid())
    check(paste(reason, "reaches real sequential source bootstrap"), reached)
    check(paste(reason, "does not invoke parallel cache warm-up"), !file.exists(warm_file))
    check(paste(reason, "creates zero live fork descendants"), length(descendants) == 0L,
          paste(descendants, collapse = ","))
    cops_admin_collection_status_stop(job)
    gone <- wait_for(function() length(members(job)) == 0L, 3)
    check(paste(reason, "stops every actual process including descendants"), gone)
    check(paste(reason, "reaps direct worker and removes result"),
      !job$proc$is_alive() && !is.null(job$proc$get_exit_status()) && !file.exists(job$path))
  }
  unlink(c(order_file, bootstrap_file, warm_file))
  file.create(release_file)
  job <- cops_admin_collection_status_start(app)
  if (is.null(job)) {check("successful actual worker starts", FALSE); return(invisible(NULL))}
  jobs[[length(jobs) + 1L]] <<- job
  done <- wait_for(function() !job$proc$is_alive(), 8)
  value <- if (done && file.exists(job$path)) readRDS(job$path) else NULL
  check("successful actual worker exits normally", done && identical(job$proc$get_exit_status(), 0L))
  check("canonical source loop retains module order",
    isTRUE(value$ok) && identical(value$data$order, c("first", "second")))
  check("actual worker inherits isolated site/snapshot paths and working directory",
    isTRUE(value$ok) && identical(value$data$collection_dir, paths[["collection_dir"]]) &&
      identical(value$data$collection_file, paths[["collection_merged_file"]]) &&
      identical(value$data$cwd, normalizePath(app)))
  check("sequential sources retain existing compiled cache",
    length(list.files(file.path(paths[["cache_dir"]], "rbc"), pattern = "\\.rbc$", recursive = TRUE)) == 2L)
  cops_admin_collection_status_stop(job)
  check("successful worker leaves zero live processes or result files",
    length(members(job)) == 0L && !file.exists(job$path))
}
main()
out <- file.path("tests/ui/results/mission-control-pro-gap-closure/collection-resource-proof",
  if (length(helper)) "before-results.json" else "after-results.json")
dir.create(dirname(out), recursive = TRUE, showWarnings = FALSE)
jsonlite::write_json(list(results = results, limits = "Actual process helper and guarded temporary canonical-style source manifest; no operational service or live infrastructure invoked."),
  out, auto_unbox = TRUE, pretty = TRUE)
passed <- sum(vapply(results, function(x) x$ok, logical(1)))
cat(sprintf("Collection actual process resource tests: %d/%d passed\n", passed, length(results)))
if (passed != length(results)) quit(status = 1L)
