#!/usr/bin/env Rscript
# Snapshot badge / SYNC contract tests.
#
# Reproduces the reported production sequence in a temp collection dir:
#   FETCH DATA begins (interactive fetch lease + fetch_status.json running)
#     -> mock nodes updated -> cops_merge_collection() publishes a NEW
#        generation -> fetch_status.json becomes "done" -> the interactive
#        fetch lease is released -> a SCHEDULED background lease is still held.
# The badge must resolve LIVE in that terminal window — never SYNC — and a
# scheduled daemon lease must never drive SYNC at any point.

repo <- getwd()
tmp <- tempfile("cops-snapshot-sync-")
dir.create(tmp, recursive = TRUE)
dir.create(file.path(tmp, "config"), recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_COLLECTION_FILE = file.path(tmp, "collection", "merged", "all.json"),
           COPS_CONFIG_DIR = file.path(tmp, "config"),
           COPS_FETCH_LOCK = file.path(tmp, "fetch.lock"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BMC_CREDS = file.path(tmp, "bmc_creds.json"),
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_BASE = repo,
           COPS_COLLECTION_LEASE_TTL = "120")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "comp001,R1,4,1,cpu,,,",
             "comp002,R1,5,1,cpu,,,"), Sys.getenv("COPS_RACKS"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "inventory.R"))
source(file.path(repo, "R", "service_catalog.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "cache.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

status_path <- cops_config_file("fetch_status.json")
write_fetch_status <- function(state, message = "", nodes = 0L) {
  cops_write_json_atomic(list(
    total = 5L, current = if (state == "done") 5L else 1L,
    nodes = nodes, state = state, source = "cops-fetch-missing",
    phase = if (state == "done") "complete" else "prepare",
    message = message, updated_at = cops_timestamp()
  ), status_path)
}
badge_for <- function(coll) {
  cops_snapshot_badge_state(cops_fetch_process_active(), coll,
                            fetch_stuck = identical(
                              cops_collection_lease_status(
                                cops_fetch_lock_dir())$state, "stuck"))
}

node_lock <- file.path(Sys.getenv("COPS_COLLECTION_DIR"), ".collect.lock")
slurm_lock <- file.path(Sys.getenv("COPS_COLLECTION_DIR"), ".collect.lock.slurm")

# --- Phase 1: FETCH begins ----------------------------------------------------
# Interactive fetch lease + collection lease + fetch_status.json running.
fetch_lease <- cops_collection_lock_acquire(cops_fetch_lock_dir(), source = "fetch")
coll_lease <- cops_collection_lock_acquire(node_lock, source = "fetch")
write_fetch_status("running", "Preparing 2 inventory nodes")
coll <- cops_collection_status()
expect(isTRUE(coll$foreground), "interactive fetch reports foreground")
expect(isTRUE(cops_fetch_process_active()), "fetch lease reads active")
expect_equal(badge_for(coll), "sync",
             "interactive fetch in flight drives SYNC")

# --- Phase 2: nodes updated; merge publishes a NEW generation ------------------
cops_write_source_state("ipmi", "done", nodes = 2L, message = "collected")
res1 <- cops_merge_collection()
gen1 <- cops_snapshot_generation()
expect(nzchar(gen1), "merge publishes a generation id")
expect_equal(badge_for(cops_collection_status()), "sync",
             "badge stays SYNC while the interactive fetch holds its lease")

# --- Phase 3: fetch done; scheduled background lease still held ----------------
# This is the exact reported sequence: FETCH DATA shows DONE while the
# supervised daemon's ~70s publish window still holds a scheduled lease.
write_fetch_status("done", "Updated 533 nodes in 42.3 seconds", nodes = 533L)
cops_collection_lock_release(coll_lease)
cops_collection_lock_release(fetch_lease)
Sys.setenv(COPS_COLLECTION_ORIGIN = "scheduled")
bg_lease <- cops_collection_lock_acquire(slurm_lock, source = "slurm")
coll <- cops_collection_status()
expect(isTRUE(coll$background), "scheduled daemon lease reports background")
expect(!isTRUE(coll$foreground), "no interactive lease -> no foreground")
expect(!isTRUE(cops_fetch_process_active()), "fetch lease released")
# The fetch_status.json record just written says "done" — it is not an input
# to the badge decision, so it can never hold the badge in SYNC.
expect_equal(badge_for(coll), "live",
             "done fetch + scheduled lease resolves LIVE, not SYNC")
expect_equal(badge_for(coll), "live",
             "scheduled-only collection is LIVE regardless of status file")

# A stale (dead-owner) lease must not produce SYNC either.
dead_lease <- list(run_id = "dead", pid = 2147483647L, pid_start_time = "",
                   process = "Rscript", source = "fetch",
                   origin = "interactive", heartbeat_at = cops_timestamp())
dir.create(node_lock, showWarnings = FALSE)
cops_write_json_atomic(dead_lease, cops_collection_lease_path(node_lock))
coll <- cops_collection_status()
expect(!isTRUE(coll$foreground), "stale lease is not foreground work")
expect_equal(badge_for(coll), "live", "stale lease never drives SYNC")
unlink(node_lock, recursive = TRUE)
cops_collection_lock_release(bg_lease)
Sys.unsetenv("COPS_COLLECTION_ORIGIN")

# --- Per-source freshness stays independent ------------------------------------
# A slurm-only fast cycle republishes with a newer slurm stamp while ipmi
# keeps its older collected_at — sources are versioned independently.
cops_write_source_state("ipmi", "done", nodes = 2L, message = "seed")
ipmi_stamp <- cops_read_source_states()$ipmi$updated_at
Sys.sleep(1.1)
cops_write_source_state("slurm", "done", total = 2L, nodes = 2L,
                        message = "fast cycle")
cops_merge_collection()
srcs <- cops_snapshot_sources()
expect(!is.null(srcs$slurm) && !is.null(srcs$ipmi),
       "generation marker carries per-source metadata")
expect(cops_parse_timestamp(srcs$slurm$collected_at) >
         cops_parse_timestamp(srcs$ipmi$collected_at),
       "slurm-only refresh shows a newer slurm collected_at than ipmi")

# --- Poller key versions on generation ------------------------------------------
# app_server.R's cache_info checkFunc is
#   paste(info$mtime, info$size, cops_or_dash(info$generation, ""), sep="\037")
# A same-second, same-size republish must still change that key.
app_src <- readLines(file.path(repo, "R", "app_server.R"), warn = FALSE)
expect(any(grepl("info\\$generation", app_src)),
       "app_server cache_info checkFunc includes the generation")
info1 <- cops_cache_info()
key1 <- paste(info1$mtime, info1$size, cops_or_dash(info1$generation, ""),
              sep = "\037")
cops_merge_collection()
# Force identical mtime so only the generation component can differ.
Sys.setFileTime(file.path(COPS_MERGED_DIR, "all.json"), info1$mtime)
info2 <- cops_cache_info()
key2 <- paste(info2$mtime, info2$size, cops_or_dash(info2$generation, ""),
              sep = "\037")
expect_equal(as.numeric(info2$mtime), as.numeric(info1$mtime),
             "republish mtime forced identical for the isolation check")
expect_equal(info2$size, info1$size,
             "republish size identical (fixed-length generation id)")
expect(!identical(info1$generation, info2$generation),
       "republish produces a new generation")
expect(!identical(key1, key2),
       "poller key changes on a generation-only republish")

# --- RDS lagging the JSON must not freeze the reader ------------------------------
# When all.rds is older than all.json beyond the write window (e.g. an RDS
# write failed or a republish touched only the JSON), the generation marker
# makes the JSON authoritative — cops_cache_read_path() must parse it rather
# than returning NULL forever.
json_path <- file.path(COPS_MERGED_DIR, "all.json")
rds_path <- file.path(COPS_MERGED_DIR, "all.rds")
Sys.setFileTime(rds_path, info2$mtime - 10)
stale_read <- cops_cache_read_path(json_path)
expect(is.list(stale_read) && is.list(stale_read$nodes) &&
         length(stale_read$nodes) > 0,
       "JSON is read when the RDS companion lags past the write window")

# --- FETCH DATA contention reports waiting, not failed ---------------------------
# Exercise the real contention logic from bin/cops-fetch-missing in a sandbox:
# an active fetch lease makes fetch_lock_acquire() FALSE, and the script's
# waiting branch writes state="waiting" — it never reports FAILED for a busy
# collection.
fm_exprs <- parse(file.path(repo, "bin", "cops-fetch-missing"))
pick <- function(nm) {
  for (e in fm_exprs) {
    if (is.call(e) && as.character(e[[1L]]) %in% c("<-", "=") &&
        identical(as.character(e[[2L]]), nm)) return(e)
  }
  stop("could not find ", nm, " in cops-fetch-missing")
}
fetch_env <- new.env(parent = globalenv())
fetch_env$fetch_lock <- file.path(tmp, "fetch-sandbox.lock")
fetch_env$status_path <- file.path(tmp, "fetch_status_sandbox.json")
fetch_env$request_id <- "req-sandbox"
eval(pick("fetch_lock_acquire"), fetch_env)
eval(pick("write_status"), fetch_env)
held <- cops_collection_lock_acquire(fetch_env$fetch_lock, source = "fetch")
# The script's actual contention branch: busy lease -> waiting status.
if (!eval(quote(fetch_lock_acquire()), fetch_env)) {
  eval(quote(write_status("waiting", 0L, 5L, 0L,
                          "Waiting for the active fetch", "prepare")),
       fetch_env)
}
st <- jsonlite::fromJSON(fetch_env$status_path, simplifyVector = FALSE)
expect_equal(st$state, "waiting",
             "fetch contention writes waiting, not failed")
expect_equal(st$request_id, "req-sandbox",
             "status records carry the request binding")
cops_collection_lock_release(held)
expect(eval(quote(fetch_lock_acquire()), fetch_env),
       "fetch lock acquires once the active lease releases")

# --- run_fetch's own contention path must queue, not fail (source check) --------
# The sandbox proves the helpers behave; this binds the test to the actual
# run_fetch() control flow so a regression that wrote "failed" on legitimate
# contention could not slip through.  Ordering required in the deparsed body:
#   !fetch_lock_acquire() -> write_status("waiting") -> while loop ->
#   write_status("failed")  (only after the wait loop, on timeout).
rf_src <- paste(deparse(pick("run_fetch"), width.cutoff = 500L),
                collapse = "\n")
acq_pos   <- regexpr("!fetch_lock_acquire()", rf_src, fixed = TRUE)
wait_pos  <- regexpr('write_status("waiting"', rf_src, fixed = TRUE)
while_pos <- regexpr("while (", rf_src, fixed = TRUE)
fail_pos  <- regexpr('write_status("failed"', rf_src, fixed = TRUE)
expect(acq_pos > 0 && wait_pos > acq_pos,
       "run_fetch contention branch reports waiting, not failed")
expect(while_pos > wait_pos,
       "run_fetch queues in the wait loop after the waiting status")
expect(fail_pos > while_pos,
       "run_fetch never writes failed before the wait loop completes")

# --- A waiting fetch adopts a freshly published generation ----------------------
# The adoption predicate is lifted verbatim from bin/cops-fetch-missing so the
# test cannot drift from the script: a changed generation whose marker
# timestamp is at/after the request start is adopted; an unchanged generation
# or one stamped before the request is not.
eval(pick("fetch_adopt_fresh"), fetch_env)
merged_path <- file.path(COPS_MERGED_DIR, "all.json")
gen_path <- file.path(COPS_MERGED_DIR, "generation.json")
request_started <- Sys.time()
started <- request_started
gen_at_start <- cops_snapshot_generation(merged_path)
expect(nzchar(gen_at_start),
       "adoption test starts from a published generation")
merged_at_start <- file.info(merged_path)$mtime
adopts <- function() {
  eval(quote(fetch_adopt_fresh(merged_path, gen_path, gen_at_start,
                               merged_at_start, started, request_started)),
       fetch_env)
}
expect(!adopts(), "unchanged generation is not adopted")

cops_merge_collection()
expect(adopts(),
       "a newer generation published after the request is adopted")

cops_merge_collection()
marker <- jsonlite::fromJSON(gen_path, simplifyVector = FALSE)
marker$generated_at <- format(request_started - 3600,
                              "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
cops_write_json_atomic(marker, gen_path)
expect(!adopts(),
       "a generation stamped before the request is not adopted")

# --- A stale fetch_status.json can never finish a UI job -----------------------
# Regression for the observed live race: the waiter's first poll ran while the
# spawned collector was still booting (no lease yet), read the PREVIOUS run's
# state="done", and finished the job in ~1s with the stale message while the
# real collection was still running.  Status records are now bound to the
# request_id the spawned collector carries; anything else is foreign.
cls <- function(st, req = "req-1", active = FALSE, age = NA_real_, el = 1) {
  cops_fetch_status_classify(st, req, active, status_age = age, elapsed = el)
}
stale_done <- list(state = "done", source = "cops-fetch-missing",
                   request_id = "old-run", current = 5L, total = 5L,
                   nodes = 533L, message = "Updated 533 nodes in 1.1 minutes",
                   phase = "complete", updated_at = cops_timestamp())
# Boot window: a foreign "done" is starting state, never terminal.
expect_equal(cls(stale_done)$kind, "starting",
             "stale done status during spawn window must not finish the job")
expect_equal(cls(stale_done, active = TRUE)$kind, "starting",
             "foreign status while another fetch runs is not ours")
# Past the boot grace with no lease and no record of ours: honest failure.
expect_equal(cls(stale_done, el = 120)$kind, "exited",
             "spawn that never reported fails as exited, not adopted done")
# An unmarked record (pre-request_id status file) is equally foreign.
unmarked <- stale_done; unmarked$request_id <- NULL
expect_equal(cls(unmarked)$kind, "starting",
             "status without request_id cannot finish a bound job")
# Our own run's records drive the real transitions.
ours_wait <- list(state = "waiting", request_id = "req-1", total = 5L,
                  current = 0L, message = "Waiting for the active fetch",
                  updated_at = cops_timestamp())
expect_equal(cls(ours_wait, active = TRUE)$kind, "waiting",
             "our waiting record reports contention as waiting")
expect_equal(cls(ours_wait, active = FALSE, age = 120)$kind, "stale_waiter",
             "our stale waiting record with no live lease fails")
ours_run <- list(state = "running", request_id = "req-1", total = 5L,
                 current = 2L, message = "collecting",
                 updated_at = cops_timestamp())
r <- cls(ours_run, active = TRUE)
expect_equal(r$kind, "running", "our running record reports progress")
expect_equal(r$progress, 0.4, "progress follows current/total")
ours_done <- stale_done; ours_done$request_id <- "req-1"
expect_equal(cls(ours_done, active = TRUE)$kind, "running",
             "done while the lease is still held is still finishing")
expect_equal(cls(ours_done, active = FALSE)$kind, "done",
             "our done record after lease release finishes the job")
ours_fail <- ours_done; ours_fail$state <- "failed"
expect_equal(cls(ours_fail, active = FALSE)$kind, "failed",
             "our failed record finishes the job failed")

cat("snapshot sync badge tests: OK\n")
