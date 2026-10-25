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

# In-band transport goes over the node Target Agent HTTP API through the
# cops-sel-discover / cops-sel-fanout helpers.  These fixtures stand in for
# the HTTP layer: discovery returns the Slurm node list, and the fan-out
# writes "node: <line>" output identical to what the real helper produces
# from agent responses.  node04's agent is unreachable — there is no OOB
# successful fallback in this fixture, so it remains a failed target.
write_executable(file.path(fake_bin, "cops-sel-discover"), c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_DISCOVER_ARGS\"",
  "printf '%s\\n' node01t nodet02 node03t node04 > \"$3\""
))
write_executable(file.path(fake_bin, "cops-sel-fanout"), c(
  "#!/bin/bash",
  "# args: <targets> <out> <err> <rc> <action> [port]",
  "targets=$1 out=$2 err=$3 rcfile=$4 action=$5",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_FANOUT_ARGS\"",
  "echo 0 > \"$rcfile\"",
  ": > \"$out\"; : > \"$err\"",
  "if [ \"$action\" = clear ]; then",
  "  printf '%s\\n' \\",
  "    'node01t: __COPS_CLEAR_RC__=0' \\",
  "    'node01t: SEL has no entries' \\",
  "    'node01t: __COPS_VERIFY_RC__=0' \\",
  "    'nodet02: __COPS_CLEAR_RC__=0' \\",
  "    'nodet02: 0002 | 08/31/2026 | 01:00:00 | Power Supply | Failure detected | Asserted' \\",
  "    'nodet02: __COPS_VERIFY_RC__=22' \\",
  "    'nodet02: __COPS_REMAINING__=1' \\",
  "    'node03t: __COPS_CLEAR_RC__=0' \\",
  "    'node03t: SEL has no entries' \\",
  "    'node03t: __COPS_VERIFY_RC__=0' > \"$out\"",
  "  # node04: agent offline — only an error line, no success markers.",
  "  printf '%s\\n' 'node04: agent unreachable: connection refused' > \"$err\"",
  "  echo 1 > \"$rcfile\"",
  "  exit 0",
  "fi",
  "printf '%s\\n' \\",
  "  'node01t: SEL has no entries' \\",
  "  'node01t: __COPS_COLLECT_RC__=0' \\",
  "  'nodet02: 0003 | 08/31/2026 | 01:10:00 | Fan | Lower non-critical | Asserted' \\",
  "  'nodet02: __COPS_COLLECT_RC__=0' \\",
  "  'node03t: SEL has no entries' \\",
  "  'node03t: __COPS_COLLECT_RC__=0' \\",
  "  'node04: SEL has no entries' \\",
  "  'node04: __COPS_COLLECT_RC__=0' > \"$out\"",
  "exit 0"
))

# This test covers the retained agent-primary migration path explicitly.
# The default mode now dispatches to the real unified service before the
# mocked fan-out, so every subprocess boundary must be fixture-owned.
for (helper in c("cops-sel-archive", "cops-lease-check")) {
  expect(file.copy(file.path("bin", helper), file.path(fake_bin, helper),
                   copy.mode = TRUE), paste("fixture copies", helper))
}
write_executable(file.path(fake_bin, "cops-collect"), c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_SERVICE_ARGS\"",
  "printf '%s\\n' '__COPS_JSON_BEGIN__' '{\"ok\":false,\"error\":{\"message\":\"fixture fallback unavailable\"}}' '__COPS_JSON_END__'"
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
  node01 = list(hostname = "node01", ssh_host = "node01t", bmc = list(sel_count = 1L),
                sel = list(status = "ok", entries = 1L, events = list(old_event),
                           raw = "0001 | 08/30/2026 | 01:00:00 | Power Supply | Old failure | Asserted")),
  node02 = list(hostname = "node02", ssh_host = "nodet02", bmc = list(sel_count = 1L),
                sel = list(status = "ok", entries = 1L, events = list(old_event),
                           raw = "0001 | 08/30/2026 | 01:00:00 | Power Supply | Old failure | Asserted")),
  node03 = list(hostname = "node03", profile = "gpu", bmc_ip = "192.0.2.33",
                ssh_host = "node03t", bmc = list(sel_count = 1L),
                sel = list(status = "ok", entries = 1L, events = list(old_event),
                           raw = "0001 | 08/30/2026 | 01:00:00 | Power Supply | Old failure | Asserted")),
  node04 = list(hostname = "node04", profile = "gpu", bmc_ip = "192.0.2.44",
                ssh_host = "node04", bmc = list(sel_count = 1L),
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
                        "COPS_SEL_DISCOVER", "COPS_SEL_FANOUT",
                        "COPS_TEST_DISCOVER_ARGS", "COPS_TEST_FANOUT_ARGS",
                        "COPS_INTERACTIVE_REQUEST", "COPS_SEL_VERIFY_DELAY",
                        "COPS_TEST_SERVICE_ARGS", "COPS_OOB_COLLECTION"),
                      unset = NA_character_)
on.exit({
  for (name in names(old_env)) {
    if (is.na(old_env[[name]])) Sys.unsetenv(name) else do.call(Sys.setenv, setNames(list(old_env[[name]]), name))
  }
}, add = TRUE)

fanout_args_log <- file.path(root, "fanout.args")
discover_args_log <- file.path(root, "discover.args")
Sys.setenv(
  PATH = paste(fake_bin, Sys.getenv("PATH"), sep = .Platform$path.sep),
  COPS_COLLECTION_DIR = collection_dir,
  COPS_COLLECTION_FILE = snapshot,
  COPS_CLUSTERS_CONFIG = clusters,
  COPS_APP_DIR = root,
  COPS_OOB_COLLECTION = "disabled",
  COPS_TEST_SERVICE_ARGS = file.path(root, "service.args"),
  COPS_SEL_ARCHIVE_DIR = file.path(root, "archive"),
  COPS_SEL_LIVE_LOCK = file.path(root, "sel-live.lock"),
  COPS_INTERACTIVE_REQUEST = file.path(root, "interactive.request"),
  COPS_SEL_DISCOVER = file.path(fake_bin, "cops-sel-discover"),
  COPS_SEL_FANOUT = file.path(fake_bin, "cops-sel-fanout"),
  COPS_TEST_DISCOVER_ARGS = discover_args_log,
  COPS_TEST_FANOUT_ARGS = fanout_args_log,
  COPS_SEL_VERIFY_DELAY = "0"
)

# The script must not reference a BMC helper or credential surface at all —
# every SEL read/clear goes through the node agent (in-band only).
sel_live_src <- paste(readLines("bin/cops-sel-live", warn = FALSE), collapse = "\n")
expect(!grepl("COPS_BMC_REDFISH|COPS_BMC_CREDS|cops-sel-oob|cops-bmc-redfish",
              sel_live_src),
       "live SEL pipeline has no BMC helper or credential dependency")

script <- normalizePath("bin/cops-sel-live")
refresh_driver <- paste(readLines("bin/cops-refresh", warn = FALSE), collapse = "\n")
expect(grepl("flock -u 9", refresh_driver, fixed = TRUE),
       "the recurring collector must release its shared lock between cycles")
clear_output <- suppressWarnings(system2(script, "--clear", stdout = TRUE, stderr = TRUE))
clear_status <- attr(clear_output, "status") %||% 0L
expect_equal(as.integer(clear_status), 2L, "a mixed clear must return partial status")
expect(any(grepl("RESULT action=clear targets=4 succeeded=2 failed=2", clear_output, fixed = TRUE)),
       "clear summary must report verified and failed nodes")
after_clear <- fromJSON(snapshot, simplifyVector = FALSE)
expect_equal(after_clear$nodes$node01$sel$entries, 0L, "verified empty SEL must replace stale events")
expect(isTRUE(after_clear$nodes$node01$sel$clear_verified), "verified clear must be recorded")
expect_equal(after_clear$nodes$node02$sel$status, "clear_failed", "failed verification must be explicit")
expect_equal(length(after_clear$nodes$node02$sel$events), 1L, "failed clear must preserve prior evidence")
expect_equal(after_clear$nodes$node03$sel$entries, 0L, "in-band clear must replace cached SEL evidence")
expect_equal(after_clear$nodes$node03$sel$source, "ipmi_inband_live_verified",
             "in-band clear must identify its authoritative transport")
# node04's agent and the injected unified service both fail; the clear
# remains explicit and prior evidence is preserved.
expect_equal(after_clear$nodes$node04$sel$status, "clear_failed",
             "unreachable agent fails the clear honestly")
expect_equal(length(after_clear$nodes$node04$sel$events), 1L,
             "unreachable-agent clear preserves prior evidence")
persistent_failure <- fromJSON(file.path(collection_dir, "ipmi", "node02.json"), simplifyVector = FALSE)
expect_equal(persistent_failure$sel$status, "clear_failed",
             "clear failure state must persist across later snapshot merges")
fanout_calls <- paste(readLines(fanout_args_log), collapse = "\n")
expect(grepl(" clear ", paste0(" ", fanout_calls, " "), fixed = TRUE),
       "clear action must reach the in-band fan-out helper")
expect(file.exists(discover_args_log),
       "node discovery must go through the exporter discovery helper")
expect(length(list.files(file.path(root, "archive"), recursive = TRUE)) > 0L,
       "clear must archive evidence first")

service_calls <- readLines(file.path(root, "service.args"), warn = FALSE)
expect_equal(sort(service_calls), c("sel-clear node02", "sel-clear node04"),
             "only failed canonical targets reach the fixture unified service once")

write_snapshot()
refresh_output <- suppressWarnings(system2(script, stdout = TRUE, stderr = TRUE))
refresh_status <- attr(refresh_output, "status") %||% 0L
expect_equal(as.integer(refresh_status), 0L, "successful live refresh must return success")
expect(any(grepl("RESULT action=refresh targets=4 succeeded=4 failed=0", refresh_output, fixed = TRUE)),
       "refresh summary must report every patched node")
after_refresh <- fromJSON(snapshot, simplifyVector = FALSE)
expect_equal(after_refresh$nodes$node01$sel$entries, 0L, "empty live result must clear stale snapshot events")
expect_equal(after_refresh$nodes$node02$sel$entries, 1L, "live event must be published")
expect_equal(after_refresh$nodes$node02$sel$source, "ipmi_inband_live_verified",
             "published data must identify verified live collection")
expect_equal(after_refresh$nodes$node03$sel$source, "ipmi_inband_live_verified",
             "all SEL collection is verified in-band via the node agent")
expect_equal(after_refresh$nodes$node04$sel$source, "ipmi_inband_live_verified",
             "node04 publishes verified in-band data when its agent answers")
persistent_refresh <- fromJSON(file.path(collection_dir, "ipmi", "node02.json"), simplifyVector = FALSE)
expect_equal(persistent_refresh$sel$source, "ipmi_inband_live_verified",
             "verified live SEL must persist across later snapshot merges")
# No BMC helper lane exists — the fan-out args are the only transport log.
fanout_calls_all <- paste(readLines(fanout_args_log), collapse = " ")
expect(!grepl("lanplus|ipmitool -H|-I lan|redfish", fanout_calls_all,
              ignore.case = TRUE),
       "no network-BMC transport may remain in the SEL pipeline")

cat("verified SEL live pipeline tests: OK\n")
