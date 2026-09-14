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

# In-band transport now goes over the node exporter HTTP API through the
# cops-sel-discover / cops-sel-fanout helpers.  These fixtures stand in for
# the HTTP layer: discovery returns the Slurm node list, and the fan-out
# writes "node: <line>" output identical to what the real helper produces
# from exporter responses.
write_executable(file.path(fake_bin, "cops-sel-discover"), c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_DISCOVER_ARGS\"",
  "printf '%s\\n' node01t nodet02 > \"$3\""
))
write_executable(file.path(fake_bin, "cops-sel-fanout"), c(
  "#!/bin/bash",
  "# args: <targets> <out> <err> <rc> <action> [port]",
  "targets=$1 out=$2 err=$3 rcfile=$4 action=$5",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_FANOUT_ARGS\"",
  "echo 0 > \"$rcfile\"",
  ": > \"$out\"; : > \"$err\"",
  "if grep -q node04 \"$targets\"; then",
  "  if [ \"$action\" = clear ]; then",
  "    printf '%s\\n' 'node04: __COPS_CLEAR_RC__=0' 'node04: SEL has no entries' 'node04: __COPS_VERIFY_RC__=0' > \"$out\"",
  "  else",
  "    printf '%s\\n' 'node04: SEL has no entries' 'node04: __COPS_COLLECT_RC__=0' > \"$out\"",
  "  fi",
  "  exit 0",
  "fi",
  "if [ \"$action\" = clear ]; then",
  "  printf '%s\\n' \\",
  "    'node01t: __COPS_CLEAR_RC__=0' \\",
  "    'node01t: SEL has no entries' \\",
  "    'node01t: __COPS_VERIFY_RC__=0' \\",
  "    'nodet02: __COPS_CLEAR_RC__=0' \\",
  "    'nodet02: 0002 | 08/31/2026 | 01:00:00 | Power Supply | Failure detected | Asserted' \\",
  "    'nodet02: __COPS_VERIFY_RC__=22' \\",
  "    'nodet02: __COPS_REMAINING__=1' > \"$out\"",
  "  echo 1 > \"$rcfile\"",
  "  exit 0",
  "fi",
  "printf '%s\\n' \\",
  "  'node01t: SEL has no entries' \\",
  "  'node01t: __COPS_COLLECT_RC__=0' \\",
  "  'nodet02: 0003 | 08/31/2026 | 01:10:00 | Fan | Lower non-critical | Asserted' \\",
  "  'nodet02: __COPS_COLLECT_RC__=0' > \"$out\"",
  "exit 0"
))
# OOB transport goes through the cops-bmc-redfish helper (invoked as
# `python3 $COPS_BMC_REDFISH --creds F --node N <bmc_ip> <subcmd>...`).
# This fixture emits the same ipmitool-compatible text the real helper does.
write_executable(file.path(fake_bin, "cops-bmc-redfish"), c(
  "#!/usr/bin/env python3",
  "import os, sys",
  "argv = sys.argv[1:]",
  "open(os.environ['COPS_TEST_REDFISH_ARGS'], 'a').write(' '.join(argv) + '\\n')",
  "ip = next(a for a in argv if a.count('.') == 3)",
  "sub = ' '.join(argv[-2:])",
  "if ip == '192.0.2.44':",
  "    sys.stderr.write('REDFISH_UNAVAILABLE: connection refused\\n'); sys.exit(255)",
  "if 'sel clear' in sub:",
  "    open(os.environ['COPS_TEST_OOB_CLEARED'], 'w').write('1')",
  "    print('Clearing SEL')",
  "elif 'sel elist' in sub:",
  "    if os.path.exists(os.environ.get('COPS_TEST_OOB_CLEARED', '')):",
  "        print('0002 | 08/31/2026 | 06:00:08 | Event Logging Disabled SEL | Log area reset/cleared | Asserted')",
  "    else:",
  "        print('0004 | 08/31/2026 | 01:20:00 | Temperature | Upper Critical going high | Asserted')",
  "else:",
  "    sys.exit(3)"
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
                        "COPS_BMC_CREDS_FILE", "COPS_BMC_REDFISH",
                        "COPS_INTERACTIVE_REQUEST", "COPS_SEL_VERIFY_DELAY", "COPS_TEST_REDFISH_ARGS", "COPS_TEST_OOB_CLEARED"),
                      unset = NA_character_)
on.exit({
  for (name in names(old_env)) {
    if (is.na(old_env[[name]])) Sys.unsetenv(name) else do.call(Sys.setenv, setNames(list(old_env[[name]]), name))
  }
}, add = TRUE)

fanout_args_log <- file.path(root, "fanout.args")
discover_args_log <- file.path(root, "discover.args")
redfish_args_log <- file.path(root, "redfish.args")
credentials <- file.path(root, "credentials.json")
writeLines(toJSON(list(
  profiles = list(list(id = "fixture", username = "operator", password = "fixture-secret")),
  node_credentials = list(node03 = "fixture", node04 = "fixture")
), auto_unbox = TRUE, pretty = TRUE), credentials)
Sys.setenv(
  PATH = paste(fake_bin, Sys.getenv("PATH"), sep = .Platform$path.sep),
  COPS_COLLECTION_DIR = collection_dir,
  COPS_COLLECTION_FILE = snapshot,
  COPS_CLUSTERS_CONFIG = clusters,
  COPS_APP_DIR = normalizePath("."),
  COPS_SEL_ARCHIVE_DIR = file.path(root, "archive"),
  COPS_SEL_LIVE_LOCK = file.path(root, "sel-live.lock"),
  COPS_INTERACTIVE_REQUEST = file.path(root, "interactive.request"),
  COPS_SEL_DISCOVER = file.path(fake_bin, "cops-sel-discover"),
  COPS_SEL_FANOUT = file.path(fake_bin, "cops-sel-fanout"),
  COPS_TEST_DISCOVER_ARGS = discover_args_log,
  COPS_TEST_FANOUT_ARGS = fanout_args_log,
  COPS_BMC_CREDS_FILE = credentials,
  COPS_BMC_REDFISH = file.path(fake_bin, "cops-bmc-redfish"),
  COPS_SEL_VERIFY_DELAY = "0",
  COPS_TEST_REDFISH_ARGS = redfish_args_log,
  COPS_TEST_OOB_CLEARED = file.path(root, "oob-cleared")
)

script <- normalizePath("bin/cops-sel-live")
refresh_driver <- paste(readLines("bin/cops-refresh", warn = FALSE), collapse = "\n")
expect(grepl("flock -u 9", refresh_driver, fixed = TRUE),
       "the recurring collector must release its shared lock between cycles")
clear_output <- suppressWarnings(system2(script, "--clear", stdout = TRUE, stderr = TRUE))
clear_status <- attr(clear_output, "status") %||% 0L
expect_equal(as.integer(clear_status), 2L, "a mixed clear must return partial status")
expect(any(grepl("RESULT action=clear targets=4 succeeded=3 failed=1", clear_output, fixed = TRUE)),
       "clear summary must report verified and failed nodes")
after_clear <- fromJSON(snapshot, simplifyVector = FALSE)
expect_equal(after_clear$nodes$node01$sel$entries, 0L, "verified empty SEL must replace stale events")
expect(isTRUE(after_clear$nodes$node01$sel$clear_verified), "verified clear must be recorded")
expect_equal(after_clear$nodes$node02$sel$status, "clear_failed", "failed verification must be explicit")
expect_equal(length(after_clear$nodes$node02$sel$events), 1L, "failed clear must preserve prior evidence")
expect_equal(after_clear$nodes$node03$sel$entries, 0L, "Redfish clear must replace cached SEL evidence")
expect_equal(after_clear$nodes$node03$sel$source, "redfish_oob_verified",
             "Redfish clear must identify its authoritative transport")
expect_equal(after_clear$nodes$node04$sel$entries, 0L,
             "a failed Redfish clear must fall back to verified in-band collection")
expect_equal(after_clear$nodes$node04$sel$source, "ipmi_inband_live_verified",
             "fallback clear must identify its in-band transport")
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
expect_equal(after_refresh$nodes$node03$sel$source, "redfish_oob_verified",
             "eligible BMC nodes must use verified Redfish collection")
expect_equal(after_refresh$nodes$node04$sel$source, "ipmi_inband_live_verified",
             "failed Redfish refresh must publish its verified in-band fallback")
persistent_refresh <- fromJSON(file.path(collection_dir, "ipmi", "node02.json"), simplifyVector = FALSE)
expect_equal(persistent_refresh$sel$source, "ipmi_inband_live_verified",
             "verified live SEL must persist across later snapshot merges")
redfish_calls <- paste(readLines(redfish_args_log), collapse = " ")
expect(grepl("sel elist", redfish_calls, fixed = TRUE),
       "global SEL collection must use the Redfish helper for eligible BMC targets")
expect(!grepl("lanplus", redfish_calls, fixed = TRUE),
       "no LANplus transport may remain in the SEL pipeline")

cat("verified SEL live pipeline tests: OK\n")
