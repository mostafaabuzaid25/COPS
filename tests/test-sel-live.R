#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

root <- tempfile("cops-sel-live-test-")
dir.create(root, recursive = TRUE)
on.exit(unlink(root, recursive = TRUE), add = TRUE)
fake_bin <- file.path(root, "bin")
dir.create(fake_bin)

write_executable <- function(path, lines) {
  writeLines(lines, path, useBytes = TRUE)
  Sys.chmod(path, mode = "0755")
}

write_executable(file.path(fake_bin, "ssh"), c(
  "#!/bin/bash",
  "printf '%s\\n' node01t nodet02"
))
write_executable(file.path(fake_bin, "pdsh"), c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_PDSH_ARGS\"",
  "case \"$*\" in",
  "  *\"sel clear\"*)",
  "    printf '%s\\n' \\",
  "      'node01t: __COPS_CLEAR_RC__=0' \\",
  "      'node01t: SEL has no entries' \\",
  "      'node01t: __COPS_VERIFY_RC__=0' \\",
  "      'nodet02: __COPS_CLEAR_RC__=0' \\",
  "      'nodet02: 0002 | 08/31/2026 | 01:00:00 | Power Supply | Failure detected | Asserted' \\",
  "      'nodet02: __COPS_VERIFY_RC__=22' \\",
  "      'nodet02: __COPS_REMAINING__=1'",
  "    exit 1",
  "    ;;",
  "  *)",
  "    printf '%s\\n' \\",
  "      'node01t: SEL has no entries' \\",
  "      'node01t: __COPS_COLLECT_RC__=0' \\",
  "      'nodet02: 0003 | 08/31/2026 | 01:10:00 | Fan | Lower non-critical | Asserted' \\",
  "      'nodet02: __COPS_COLLECT_RC__=0'",
  "    exit 0",
  "    ;;",
  "esac"
))

clusters <- file.path(root, "clusters.json")
writeLines(toJSON(list(clusters = list(list(
  name = "fixture", head_node = "fixture-head", enabled = TRUE
))), auto_unbox = TRUE, pretty = TRUE), clusters)

old_event <- list(
  record_id = "0001", severity = "Critical", timestamp = "2026-08-30 01:00:00",
  sensor = "Power Supply", description = "Old failure", state = "Asserted"
)
snapshot_fixture <- function() list(nodes = list(
  node01 = list(hostname = "node01", high_bw = "node01t", bmc = list(sel_count = 1L),
                sel = list(status = "ok", entries = 1L, events = list(old_event),
                           raw = "0001 | 08/30/2026 | 01:00:00 | Power Supply | Old failure | Asserted")),
  node02 = list(hostname = "node02", high_bw = "nodet02", bmc = list(sel_count = 1L),
                sel = list(status = "ok", entries = 1L, events = list(old_event),
                           raw = "0001 | 08/30/2026 | 01:00:00 | Power Supply | Old failure | Asserted"))
))

collection_dir <- file.path(root, "collection")
dir.create(file.path(collection_dir, "merged"), recursive = TRUE)
dir.create(file.path(collection_dir, "ipmi"), recursive = TRUE)
snapshot <- file.path(collection_dir, "merged", "all.json")
write_snapshot <- function() {
  fixture <- snapshot_fixture()
  writeLines(toJSON(fixture, auto_unbox = TRUE, pretty = TRUE, null = "null"), snapshot)
  for (node in names(fixture$nodes)) {
    writeLines(toJSON(list(hostname = node, state = "collected", sel = fixture$nodes[[node]]$sel),
                      auto_unbox = TRUE, pretty = TRUE, null = "null"),
               file.path(collection_dir, "ipmi", paste0(node, ".json")))
  }
}
write_snapshot()

old_env <- Sys.getenv(c("PATH", "COPS_COLLECTION_DIR", "COPS_COLLECTION_FILE", "COPS_CLUSTERS_CONFIG",
                        "COPS_APP_DIR", "COPS_SEL_ARCHIVE_DIR", "COPS_SEL_LIVE_LOCK",
                        "COPS_TEST_PDSH_ARGS"), unset = NA_character_)
on.exit({
  for (name in names(old_env)) {
    if (is.na(old_env[[name]])) Sys.unsetenv(name) else do.call(Sys.setenv, setNames(list(old_env[[name]]), name))
  }
}, add = TRUE)

args_log <- file.path(root, "pdsh.args")
Sys.setenv(
  PATH = paste(fake_bin, Sys.getenv("PATH"), sep = .Platform$path.sep),
  COPS_COLLECTION_DIR = collection_dir,
  COPS_COLLECTION_FILE = snapshot,
  COPS_CLUSTERS_CONFIG = clusters,
  COPS_APP_DIR = normalizePath("."),
  COPS_SEL_ARCHIVE_DIR = file.path(root, "archive"),
  COPS_SEL_LIVE_LOCK = file.path(root, "sel-live.lock"),
  COPS_TEST_PDSH_ARGS = args_log
)

script <- normalizePath("bin/cops-sel-live")
refresh_driver <- paste(readLines("bin/cops-refresh", warn = FALSE), collapse = "\n")
expect(grepl("flock -u 9", refresh_driver, fixed = TRUE),
       "the recurring collector must release its shared lock between cycles")
clear_output <- suppressWarnings(system2(script, "--clear", stdout = TRUE, stderr = TRUE))
clear_status <- attr(clear_output, "status") %||% 0L
expect_equal(as.integer(clear_status), 2L, "a mixed clear must return partial status")
expect(any(grepl("RESULT action=clear targets=2 succeeded=1 failed=1", clear_output, fixed = TRUE)),
       "clear summary must report verified and failed nodes")
after_clear <- fromJSON(snapshot, simplifyVector = FALSE)
expect_equal(after_clear$nodes$node01$sel$entries, 0L, "verified empty SEL must replace stale events")
expect(isTRUE(after_clear$nodes$node01$sel$clear_verified), "verified clear must be recorded")
expect_equal(after_clear$nodes$node02$sel$status, "clear_failed", "failed verification must be explicit")
expect_equal(length(after_clear$nodes$node02$sel$events), 1L, "failed clear must preserve prior evidence")
persistent_failure <- fromJSON(file.path(collection_dir, "ipmi", "node02.json"), simplifyVector = FALSE)
expect_equal(persistent_failure$sel$status, "clear_failed",
             "clear failure state must persist across later snapshot merges")
expect(grepl("-R ssh", paste(readLines(args_log), collapse = " "), fixed = TRUE),
       "fan-out must force the SSH pdsh module")
expect(length(list.files(file.path(root, "archive"), recursive = TRUE)) > 0L,
       "clear must archive evidence first")

write_snapshot()
refresh_output <- suppressWarnings(system2(script, stdout = TRUE, stderr = TRUE))
refresh_status <- attr(refresh_output, "status") %||% 0L
expect_equal(as.integer(refresh_status), 0L, "successful live refresh must return success")
expect(any(grepl("RESULT action=refresh targets=2 succeeded=2 failed=0", refresh_output, fixed = TRUE)),
       "refresh summary must report every patched node")
after_refresh <- fromJSON(snapshot, simplifyVector = FALSE)
expect_equal(after_refresh$nodes$node01$sel$entries, 0L, "empty live result must clear stale snapshot events")
expect_equal(after_refresh$nodes$node02$sel$entries, 1L, "live event must be published")
expect_equal(after_refresh$nodes$node02$sel$source, "ipmi_inband_live_verified",
             "published data must identify verified live collection")
persistent_refresh <- fromJSON(file.path(collection_dir, "ipmi", "node02.json"), simplifyVector = FALSE)
expect_equal(persistent_refresh$sel$source, "ipmi_inband_live_verified",
             "verified live SEL must persist across later snapshot merges")

cat("verified SEL live pipeline tests: OK\n")
