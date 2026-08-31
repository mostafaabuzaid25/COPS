#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/utils.R")

root <- tempfile("cops-snapshot-history-")
dir.create(root, recursive = TRUE)
on.exit(unlink(root, recursive = TRUE), add = TRUE)
Sys.setenv(
  COPS_SNAPSHOT_DB = file.path(root, "history.sqlite"),
  COPS_SNAPSHOT_TIME_MACHINE_DIR = file.path(root, "time-machine"),
  COPS_SNAPSHOT_RESTORE_LOCK = file.path(root, "restore.lock"),
  COPS_SNAPSHOT_RESTORE_INTERVAL = "3600",
  COPS_SNAPSHOT_HEARTBEAT = "300"
)
COPS_CACHE_DIR <- file.path(root, "cache")
COPS_CACHE_FILE <- file.path(COPS_CACHE_DIR, "snapshot.json")
COPS_COLLECTION_FILE <- file.path(root, "live.json")
COPS_CACHE_LAST <- list(path = NULL, mtime = NULL, size = NULL, data = NULL)
source("R/cache.R")
# Override the defaults assigned by cache.R with the isolated fixture paths.
COPS_CACHE_DIR <- file.path(root, "cache")
COPS_CACHE_FILE <- file.path(COPS_CACHE_DIR, "snapshot.json")
COPS_COLLECTION_FILE <- file.path(root, "live.json")
source("R/snapshot_history.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

node <- function(cpu, jobs = 1L) list(
  node = "node01", power = "on", health = list(state = "HEALTHY"),
  ssh = list(status = "reachable", collected_at = "2026-08-31T08:00:00Z"),
  slurm = list(state = "ALLOCATED", active_jobs = jobs, cpu_allocated = 8L,
               cpu_total = 32L, memory_allocated_mb = 2048L,
               memory_total_mb = 65536L, collected_at = "2026-08-31T08:00:00Z"),
  os = list(cpu_pct = list(value = cpu, status = "ok"),
            memory_pct = list(value = 24, status = "ok"),
            load_1 = list(value = 3.5, status = "ok")),
  bmc = list(status = "ok", power_state = "on", collected_at = "2026-08-31T08:00:00Z",
             power_w = list(value = 420, status = "ok"),
             inlet_temp_c = list(value = 24, status = "ok"),
             cpu_temp_max_c = list(value = 68, status = "ok")),
  gpu = list(status = "not_applicable", devices = list())
)

write_snapshot <- function(time, cpu, jobs = 1L) {
  jsonlite::write_json(list(generated_at = time, nodes = list(node01 = node(cpu, jobs))),
                       COPS_COLLECTION_FILE, auto_unbox = TRUE, pretty = FALSE)
}

write_snapshot("2026-08-31T08:00:00Z", 35, 1L)
first <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "test", force_payload = TRUE)
expect(isTRUE(first$new) && isTRUE(first$restorable),
       "the first collection must create a full restore point")
expect(first$metric_rows == 1L, "the first collection must create one node history row")

duplicate <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "duplicate")
stats <- cops_snapshot_storage_stats()
expect(!isTRUE(duplicate$new) && stats$snapshots == 1L && stats$metric_points == 1L,
       "identical collection content must deduplicate metadata and metrics")

write_snapshot("2026-08-31T08:02:00Z", 51, 2L)
second <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "changed")
history <- cops_snapshot_node_history("NODE01", since_epoch = 0L)
expect(isTRUE(second$new) && second$metric_rows == 1L && nrow(history) == 2L,
       "changed node metrics must append a case-insensitive history point")
expect(identical(as.numeric(tail(history$cpu_pct, 1L)), 51),
       "node history must retain the changed CPU value")
expect(!isTRUE(second$restorable),
       "full payloads must honor the bounded restore interval")

second_full <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "manual", force_payload = TRUE)
expect(isTRUE(second_full$restorable), "manual capture must upgrade metadata to a restore point")
points <- cops_snapshot_list()
expect(nrow(points) == 2L, "both explicitly captured payloads must be listed")

# Restore the first observation as a display override. The live collector file
# must remain the newer observation and become visible again after return-live.
restored <- cops_snapshot_restore(first$snapshot_id, actor = "test")
expect(identical(restored$snapshot_id, first$snapshot_id), "restore must activate the selected ID")
live <- cops_snapshot_parse_raw(readBin(COPS_COLLECTION_FILE, "raw", n = file.info(COPS_COLLECTION_FILE)$size))
expect(cops_snapshot_number(live$nodes$node01$os$cpu_pct) == 51,
       "Time Machine must not overwrite the collector's live merged snapshot")
mounted <- cops_cache_read()
expect(cops_snapshot_number(mounted$nodes$node01$os$cpu_pct) == 35,
       "COPS cache reads must use the mounted historical observation")
expect(!is.null(cops_snapshot_time_machine_state()),
       "an active Time Machine restore must have a durable state marker")
cops_snapshot_return_live()
expect(is.null(cops_snapshot_time_machine_state()), "return-live must remove the display override")
live_again <- cops_cache_read()
expect(cops_snapshot_number(live_again$nodes$node01$os$cpu_pct) == 51,
       "return-live must immediately expose current collector data")

cat("snapshot history and Time Machine tests: OK\n")
