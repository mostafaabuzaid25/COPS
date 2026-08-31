#!/usr/bin/env Rscript

repo <- getwd()
root <- tempfile("cops-generation-")
dir.create(root, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(root, "collection"),
           COPS_RACKS = file.path(root, "racks.csv"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "collect.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

cops_ensure_collection_dirs()

run_a <- cops_collection_run_id(as.POSIXct("2026-08-31 12:00:00", tz = "UTC"), 123L)
run_b <- cops_collection_run_id(as.POSIXct("2026-08-31 12:00:00", tz = "UTC"), 123L)
expect(grepl("^[A-Za-z0-9][A-Za-z0-9._-]+$", run_a), "run id is path safe")
expect(!identical(run_a, run_b), "run ids isolate concurrent generations")

lock_path <- file.path(root, "writer.lock")
owned <- cops_collection_lock_acquire(lock_path)
expect_equal(owned, lock_path, "writer acquires canonical directory lock")
blocked <- tryCatch({ cops_collection_lock_acquire(lock_path); FALSE }, error = function(e) TRUE)
expect(blocked, "a live writer cannot be displaced")
expect(cops_collection_lock_release(lock_path), "owner releases its writer lock")
expect(!dir.exists(lock_path), "released writer lock is removed")

dir.create(lock_path)
writeLines("99999999", file.path(lock_path, "pid"))
reclaimed <- cops_collection_lock_acquire(lock_path)
expect_equal(reclaimed, lock_path, "dead writer lock is reclaimed")
cops_collection_lock_release(lock_path)

stamp <- "2026-08-31T16:00:00Z"
cops_write_json_atomic(list(hostname = "node01", state = "collected", power = "on",
                            collected_at = "2026-08-31T15:00:00Z"),
                       file.path(COPS_IPMI_DIR, "node01.json"))
cops_write_missing_node_records(c("node01", "../escape"),
                                reason = "worker_did_not_complete",
                                collected_at = stamp)
ipmi <- jsonlite::fromJSON(file.path(COPS_IPMI_DIR, "node01.json"), simplifyVector = FALSE)
ssh <- jsonlite::fromJSON(file.path(COPS_SSH_DIR, "node01.json"), simplifyVector = FALSE)
expect_equal(ipmi$state, "failed", "missing worker replaces old IPMI success")
expect_equal(ipmi$error, "worker_did_not_complete", "IPMI failure reason is explicit")
expect_equal(ipmi$last_known_power_state, "on",
             "current IPMI failure retains last-known power as historical evidence")
expect_equal(ipmi$last_known_power_at, "2026-08-31T15:00:00Z",
             "last-known BMC evidence retains its own timestamp")
expect_equal(ssh$state, "failed", "missing worker writes explicit SSH failure")
expect_equal(ssh$collected_at, stamp, "failure evidence belongs to the current generation")
expect(!file.exists(file.path(COPS_IPMI_DIR, "escape.json")), "invalid inventory names cannot escape staging")

collector <- paste(readLines(file.path(repo, "R", "collect.R"), warn = FALSE), collapse = "\n")
driver <- paste(readLines(file.path(repo, "bin", "cops-collect-parallel"), warn = FALSE), collapse = "\n")
worker <- paste(readLines(file.path(repo, "bin", "cops-collect-one-node"), warn = FALSE), collapse = "\n")
refresh_node <- paste(readLines(file.path(repo, "bin", "cops-refresh-node"), warn = FALSE), collapse = "\n")
sel_live <- paste(readLines(file.path(repo, "bin", "cops-sel-live"), warn = FALSE), collapse = "\n")
expect(grepl('raw", run_id', collector, fixed = TRUE), "fleet raw results are run scoped")
expect(grepl("COPS_COLLECTION_RUN_ID", driver, fixed = TRUE), "parallel driver forwards generation id")
expect(grepl("COPS_COLLECTION_RUN_ID", worker, fixed = TRUE), "worker requires generation id")
expect(grepl("cops_collection_lock_acquire", refresh_node, fixed = TRUE), "node refresh shares writer lock")
expect(grepl("COLLECTION_LOCK", sel_live, fixed = TRUE), "SEL publisher shares writer lock")
expect(grepl("--kill-after=15s", collector, fixed = TRUE), "fleet subprocess tree has a hard timeout")
expect(grepl('final_state <- if (timed_out || process_failed || length(missing_hosts)) "partial"',
             collector, fixed = TRUE), "incomplete generations cannot report done")

cat("collection generation safety tests: OK\n")
