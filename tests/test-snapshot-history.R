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

expect(is.na(cops_snapshot_number(list(value = NULL, status = "not_collected"))),
       "null metric envelopes must be treated as missing history values")
expect(is.na(cops_snapshot_number(list(status = "not_collected"))),
       "status-only metric envelopes must be treated as missing history values")
expect(identical(cops_snapshot_number(list(value = 42, status = "ok")), 42),
       "measured metric envelopes must retain their numeric value")

collection_entrypoints <- c("bin/cops-collect", "bin/cops-fetch-missing", "bin/cops-refresh-node")
expect(all(vapply(collection_entrypoints, function(path) {
  any(grepl("cops-snapshot-record", readLines(path, warn = FALSE), fixed = TRUE))
}, logical(1))), "every production collection entry point must record live history")

node <- function(cpu, jobs = 1L, collected_at = "2026-08-31T08:00:00Z") list(
  node = "node01", power = "on", health = list(state = "HEALTHY"),
  collected_at = collected_at,
  ssh = list(status = "reachable", collected_at = collected_at),
  slurm = list(state = "ALLOCATED", active_jobs = jobs, cpu_allocated = 8L,
               cpu_total = 32L, memory_allocated_mb = 2048L,
               memory_total_mb = 65536L, collected_at = collected_at),
  os = list(cpu_pct = list(value = cpu, status = "ok"),
            memory_pct = list(value = 24, status = "ok"),
            load_1 = list(value = 3.5, status = "ok")),
  bmc = list(status = "ok", power_state = "on", collected_at = collected_at,
             power_w = list(value = 420, status = "ok"),
             inlet_temp_c = list(value = 24, status = "ok"),
             cpu_temp_max_c = list(value = 68, status = "ok")),
  gpu = list(status = "not_applicable", devices = list())
)

write_snapshot <- function(time, cpu, jobs = 1L) {
  jsonlite::write_json(list(generated_at = time,
                       meta = list(node_count = 1L, generated_at = time),
                       nodes = list(node01 = node(cpu, jobs, time))),
                       COPS_COLLECTION_FILE, auto_unbox = TRUE, pretty = FALSE)
}

semantic_fixture <- function(collected_at, triggered_at, raw_output = "ok") {
  charToRaw(jsonlite::toJSON(list(
    generated_at = collected_at,
    nodes = list(node01 = list(collected_at = collected_at,
      event = list(triggered_at = triggered_at), raw = raw_output))
  ), auto_unbox = TRUE))
}
semantic_a <- cops_snapshot_semantic_id(semantic_fixture(
  "2026-08-31T08:00:00Z", "2026-08-30T12:00:00Z"))
semantic_b <- cops_snapshot_semantic_id(semantic_fixture(
  "2026-08-31T08:05:00Z", "2026-08-30T12:00:00Z"))
semantic_event <- cops_snapshot_semantic_id(semantic_fixture(
  "2026-08-31T08:05:00Z", "2026-08-30T12:01:00Z"))
expect(identical(semantic_a, semantic_b) && !identical(semantic_b, semantic_event),
       "semantic identity must ignore collector clocks but retain event timestamps")
semantic_embedded <- cops_snapshot_semantic_id(semantic_fixture(
  "2026-08-31T08:05:00Z", "2026-08-30T12:00:00Z",
  raw_output = '{"collected_at":"embedded evidence"}'))
expect(!identical(semantic_b, semantic_embedded),
       "JSON-looking command output must remain part of semantic identity")

write_snapshot("2026-08-31T08:00:00Z", 35, 1L)
first <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "test", force_payload = TRUE)
expect(isTRUE(first$new) && isTRUE(first$restorable),
       "the first collection must create a full restore point")
expect(first$metric_rows == 1L, "the first collection must create one node history row")

duplicate <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "duplicate")
stats <- cops_snapshot_storage_stats()
expect(!isTRUE(duplicate$new) && stats$snapshots == 1L && stats$metric_points == 1L,
       "identical collection content must deduplicate metadata and metrics")

# A normal refresh changes collection timestamps in the root, meta, node, and
# source envelopes.  It must reuse the semantic record until an actual value
# changes, while the five-minute node heartbeat continues independently.
write_snapshot("2026-08-31T08:02:00Z", 35, 1L)
timestamp_only <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "timestamp-only")
stats <- cops_snapshot_storage_stats()
expect(!isTRUE(timestamp_only$new) && timestamp_only$metric_rows == 0L &&
       stats$snapshots == 1L && stats$metric_points == 1L,
       "timestamp-only refreshes must not create semantic snapshot churn")

write_snapshot("2026-08-31T08:06:00Z", 35, 1L)
heartbeat <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "heartbeat")
stats <- cops_snapshot_storage_stats()
expect(!isTRUE(heartbeat$new) && heartbeat$metric_rows == 1L &&
       stats$snapshots == 1L && stats$metric_points == 2L,
       "semantic deduplication must preserve the configured node heartbeat")

duplicate_force <- cops_snapshot_record_file(COPS_COLLECTION_FILE,
                                              reason = "duplicate-force",
                                              force_payload = TRUE)
expect(isTRUE(duplicate_force$restorable) && is.na(duplicate_force$compressed_bytes),
       "an existing restore payload must not be recompressed or rewritten")

write_snapshot("2026-08-31T08:07:00Z", 51, 2L)
second <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "changed")
history <- cops_snapshot_node_history("NODE01", since_epoch = 0L)
expect(isTRUE(second$new) && second$metric_rows == 1L && nrow(history) == 3L,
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

# Semantic IDs are cohort-bounded so an unchanged fleet still gets periodic
# retention-safe metadata and remains eligible for a fresh restore payload.
write_snapshot("2026-08-31T09:08:00Z", 51, 2L)
next_cohort <- cops_snapshot_record_file(COPS_COLLECTION_FILE, reason = "next-cohort")
expect(isTRUE(next_cohort$new) && isTRUE(next_cohort$restorable),
       "an unchanged fleet must create a fresh record at the restore interval")

cat("snapshot history and Time Machine tests: OK\n")
