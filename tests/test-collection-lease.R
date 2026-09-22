#!/usr/bin/env Rscript

repo <- getwd()
tmp <- tempfile("cops-lease-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BMC_CREDS = file.path(tmp, "bmc_creds.json"),
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_BASE = repo,
           COPS_COLLECTION_LEASE_TTL = "120")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "comp001,R1,4,1,cpu,,,"), Sys.getenv("COPS_RACKS"))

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

lock_dir <- file.path(Sys.getenv("COPS_COLLECTION_DIR"), ".collect.lock")

# --- Lease acquire -> active -------------------------------------------------
got <- cops_collection_lock_acquire(lock_dir, source = "test")
expect_equal(got, lock_dir, "lock acquire returns lock dir")
st <- cops_collection_lease_status(lock_dir)
expect(st$active && identical(st$state, "active"), "fresh lease is active")
expect(nzchar(cops_or_dash(st$lease$run_id, "")), "lease carries run_id")
expect(nzchar(cops_or_dash(st$lease$pid_start_time, "")),
       "lease records process start time")

# --- Contention is a typed busy error, not a generic failure -----------------
outcome <- tryCatch({
  cops_collection_lock_acquire(lock_dir)
  "acquired"
}, cops_collection_busy = function(e) "busy",
   error = function(e) paste0("error:", conditionMessage(e)))
expect_equal(outcome, "busy", "active lease contention reports busy")

# --- Independent scopes do not contend ---------------------------------------
slurm_lock <- file.path(Sys.getenv("COPS_COLLECTION_DIR"), ".collect.lock.slurm")
got2 <- cops_collection_lock_acquire(slurm_lock, source = "slurm")
expect_equal(got2, slurm_lock, "Slurm scope acquires while node scope held")
cops_collection_lock_release(slurm_lock)

# --- Stale heartbeat -> STUCK (diagnostic, not SYNC) -------------------------
lease <- cops_collection_lease_read(lock_dir)
lease$heartbeat_at <- "2000-01-01T00:00:00Z"
cops_write_json_atomic(lease, cops_collection_lease_path(lock_dir))
st <- cops_collection_lease_status(lock_dir, ttl = 60)
expect_equal(st$state, "stuck", "stale heartbeat yields stuck")
expect(!st$active, "stuck lease is not active")

# Heartbeat refresh by the owner recovers it.
cops_collection_lease_heartbeat(lock_dir, force = TRUE)
st <- cops_collection_lease_status(lock_dir)
expect(st$active, "owner heartbeat refreshes the lease")

# --- PID reuse cannot validate the old lease ---------------------------------
lease <- cops_collection_lease_read(lock_dir)
lease$pid_start_time <- "999999999999999999"
cops_write_json_atomic(lease, cops_collection_lease_path(lock_dir))
st <- cops_collection_lease_status(lock_dir)
expect_equal(st$state, "stale", "mismatched start time invalidates lease")
expect_equal(st$reason, "pid_reused", "reuse is reported as pid_reused")

# Reclaiming a stale lease succeeds even while our pid file is still there.
got3 <- cops_collection_lock_acquire(lock_dir, source = "test2")
expect_equal(got3, lock_dir, "stale lease is reclaimed")
st <- cops_collection_lease_status(lock_dir)
expect(st$active, "reclaimed lease is active")

# --- Dead owner -> stale -----------------------------------------------------
lease <- cops_collection_lease_read(lock_dir)
pid_max <- suppressWarnings(as.integer(readLines("/proc/sys/kernel/pid_max",
                                                 n = 1, warn = FALSE)))
if (is.na(pid_max)) pid_max <- 4194304L
lease$pid <- pid_max + 100L
cops_write_json_atomic(lease, cops_collection_lease_path(lock_dir))
# The pid file no longer matches the lease; status must consult the lease pid.
st <- cops_collection_lease_status(lock_dir)
expect_equal(st$state, "stale", "dead owner pid is stale")
expect_equal(st$reason, "owner_exited", "dead owner reported as owner_exited")

# --- Aggregate status --------------------------------------------------------
agg <- cops_collection_status()
expect(agg$state %in% c("stale", "active", "none"),
       "aggregate status returns a known state")
expect(!is.null(agg$leases), "aggregate exposes per-scope leases")

# --- Generation-tagged publish ------------------------------------------------
cops_ensure_collection_dirs()
res <- cops_merge_collection()
gen <- cops_snapshot_generation()
expect(nzchar(gen), "merge publishes a generation_id")
expect(!is.null(res$generation_id), "merge returns the generation id")
expect_equal(res$generation_id, gen, "generation marker matches merge result")

srcs <- cops_snapshot_sources()
expect(is.list(srcs) && length(srcs) >= 1,
       "generation marker carries per-source metadata")
expect("merge" %in% names(srcs), "merge source recorded in generation")

# Same-size/same-second rewrite is still detected via the generation in the
# cache file identity.
merged_path <- file.path(COPS_MERGED_DIR, "all.json")
id1 <- cops_cache_file_id(merged_path)
res2 <- cops_merge_collection()
id2 <- cops_cache_file_id(merged_path)
expect(!identical(id1, id2),
       "new publish changes cache file identity via generation")
expect(!identical(res2$generation_id, res$generation_id),
       "each publish gets a distinct generation")

# --- JSON/RDS generation consistency -----------------------------------------
# Isolated snapshot dir so the cache file identity is fresh for each case.
consistency_dir <- file.path(tmp, "consistency")
dir.create(consistency_dir, recursive = TRUE)
json_path <- file.path(consistency_dir, "all.json")
rds_path <- file.path(consistency_dir, "all.rds")
gen_marker <- list(generation_id = "gen-current", generated_at = cops_timestamp())

# Stale RDS (old generation) must not be served as the current generation.
cops_write_text_atomic(
  '{"nodes":{"n1":{"hostname":"n1"}},"generated_at":"t","generation_id":"gen-current","meta":{"generation_id":"gen-current"}}',
  json_path)
saveRDS(list(nodes = list(n_stale = list(hostname = "n_stale")),
             generation_id = "gen-stale", meta = list(generation_id = "gen-stale")),
        rds_path)
cops_write_json_atomic(gen_marker, file.path(consistency_dir, "generation.json"))
data <- cops_cache_read_path(json_path)
expect(!is.null(data$nodes$n1), "snapshot loads from JSON when RDS is stale")
expect(is.null(data$nodes$n_stale),
       "stale RDS content is never served as current")

# Matching-generation RDS is accepted (fast path).
consistency_dir2 <- file.path(tmp, "consistency2")
dir.create(consistency_dir2, recursive = TRUE)
json_path2 <- file.path(consistency_dir2, "all.json")
cops_write_text_atomic(
  '{"nodes":{},"generated_at":"t","generation_id":"gen-good","meta":{"generation_id":"gen-good"}}',
  json_path2)
saveRDS(list(nodes = list(node_a = list(hostname = "node_a")),
             generation_id = "gen-good", meta = list(generation_id = "gen-good")),
        file.path(consistency_dir2, "all.rds"))
cops_write_json_atomic(list(generation_id = "gen-good", generated_at = cops_timestamp()),
                       file.path(consistency_dir2, "generation.json"))
data2 <- cops_cache_read_path(json_path2)
expect(!is.null(data2$nodes$node_a),
       "RDS accepted when its generation matches the marker")

# --- Legacy pid-only lock stays valid only briefly ----------------------------
legacy <- file.path(tmp, "legacy.lock")
dir.create(legacy)
writeLines(as.character(Sys.getpid()), file.path(legacy, "pid"))
st <- cops_collection_lease_status(legacy)
expect(st$active, "legacy pid-only lock with live owner is active")
old <- Sys.time() - 7 * 3600
Sys.setFileTime(legacy, old)
st <- cops_collection_lease_status(legacy)
expect_equal(st$state, "stale", "legacy lock expires with age")

# --- Lease origin: interactive vs scheduled ----------------------------------
# Badge contract: SYNC = an INTERACTIVE lease is in flight; a scheduled daemon
# lease is background work and surfaces as per-source RUNNING chips instead.
slurm_lock <- file.path(Sys.getenv("COPS_COLLECTION_DIR"), ".collect.lock.slurm")
merge_lock <- file.path(Sys.getenv("COPS_COLLECTION_DIR"), ".collect.lock.merge")

Sys.setenv(COPS_COLLECTION_ORIGIN = "scheduled")
bg <- cops_collection_lock_acquire(slurm_lock, source = "slurm")
agg <- cops_collection_status()
expect(isTRUE(agg$background), "scheduled lease reports background activity")
expect(!isTRUE(agg$foreground), "scheduled lease never counts as foreground")
expect_equal(cops_collection_lease_status(slurm_lock)$origin, "scheduled",
             "scheduled origin is persisted in the lease")
expect_equal(cops_snapshot_badge_state(FALSE, agg), "live",
             "scheduled-only collection keeps the badge LIVE")

Sys.setenv(COPS_COLLECTION_ORIGIN = "interactive")
fg <- cops_collection_lock_acquire(merge_lock, source = "merge")
agg <- cops_collection_status()
expect(isTRUE(agg$foreground), "interactive lease reports foreground")
expect(isTRUE(agg$background), "scheduled lease still active alongside")
expect_equal(cops_snapshot_badge_state(FALSE, agg), "sync",
             "interactive collection drives SYNC")
cops_collection_lock_release(fg)
cops_collection_lock_release(bg)

# Garbage or unset origin normalizes to interactive (conservative: unknown
# work must still surface SYNC rather than silently pass as background).
Sys.setenv(COPS_COLLECTION_ORIGIN = "definitely-not-valid")
expect_equal(cops_collection_origin(), "interactive",
             "unrecognized COPS_COLLECTION_ORIGIN normalizes to interactive")
Sys.unsetenv("COPS_COLLECTION_ORIGIN")
expect_equal(cops_collection_origin(), "interactive",
             "unset origin defaults to interactive")

# A legacy pid-only lock (no lease.json) counts as interactive foreground —
# never silently ignored as routine background work.
unlink(lock_dir, recursive = TRUE)
dir.create(lock_dir)
writeLines(as.character(Sys.getpid()), file.path(lock_dir, "pid"))
agg <- cops_collection_status()
expect(isTRUE(agg$foreground), "legacy pid-only lock counts as foreground")
expect_equal(cops_collection_lease_status(lock_dir)$origin, "interactive",
             "legacy lock origin defaults to interactive")
unlink(lock_dir, recursive = TRUE)

# --- Slurm scope publishes while the node/BMC scope lease is held --------------
# The headline scenario: a scheduled Slurm cycle merges and publishes while a
# slow interactive node/BMC collection still holds .collect.lock.  Publication
# serializes on .collect.lock.merge only — the node scope must not starve it.
node_held <- cops_collection_lock_acquire(lock_dir, source = "fetch")
Sys.setenv(COPS_COLLECTION_ORIGIN = "scheduled")
slurm_held <- cops_collection_lock_acquire(slurm_lock, source = "slurm")
gen_before <- cops_snapshot_generation()
pub <- cops_merge_collection()
gen_after <- cops_snapshot_generation()
expect(nzchar(gen_after),
       "merge publishes while the node scope lease is held")
expect(!identical(gen_after, gen_before),
       "the publish produces a new generation_id under the held node lease")
expect(isTRUE(cops_collection_lease_status(lock_dir)$active),
       "the node scope lease is still held after the Slurm publish")
cops_collection_lock_release(slurm_held)
cops_collection_lock_release(node_held)
Sys.unsetenv("COPS_COLLECTION_ORIGIN")

# --- Badge decision helper ----------------------------------------------------
expect_equal(cops_snapshot_badge_state(TRUE, list(foreground = FALSE)), "sync",
             "an active fetch lease drives SYNC")
expect_equal(
  cops_snapshot_badge_state(FALSE, list(foreground = FALSE, stuck = TRUE)),
  "stuck", "a stuck lease yields STUCK")
expect_equal(
  cops_snapshot_badge_state(FALSE, list(foreground = FALSE, state = "stuck")),
  "stuck", "aggregate stuck state yields STUCK")
# A terminal fetch_status.json record is not an input to the badge decision
# at all — a "done" fetch can never hold the badge in SYNC.
expect_equal(
  cops_snapshot_badge_state(FALSE, list(foreground = FALSE)),
  "live", "terminal done fetch leaves the badge LIVE")
expect_equal(
  cops_snapshot_badge_state(FALSE, list(foreground = FALSE, stuck = TRUE),
                            fetch_stuck = FALSE),
  "stuck", "stuck outranks live when no interactive work runs")

cat("collection lease tests: OK\n")
