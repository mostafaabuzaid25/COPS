#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

root <- tempfile("cops-sel-live-test-")
dir.create(root, recursive = TRUE)
on.exit(unlink(root, recursive = TRUE), add = TRUE)
fake_bin <- file.path(root, "bin")
dir.create(fake_bin)

# cops-sel-live is OOB-only: refresh execs bin/cops-oob-collect --sel;
# --clear archives evidence then fans out through bin/cops-collect
# sel-clear per snapshot node (the unified OOB service).  These stubs
# stand in for both binaries — no BMC, agent, or FreeIPMI is touched.
write_executable <- function(path, lines) {
  writeLines(lines, path, useBytes = TRUE)
  Sys.chmod(path, mode = "0755")
}
write_executable(file.path(fake_bin, "cops-oob-collect"), c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_OOB_ARGS\"",
  "exit 0"))
write_executable(file.path(fake_bin, "cops-collect"), c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_COLLECT_ARGS\"",
  "[ \"$2\" = \"badnode\" ] && exit 1",
  "exit 0"))
write_executable(file.path(fake_bin, "cops-sel-archive"), c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_ARCHIVE_ARGS\"",
  "exit 0"))
write_executable(file.path(fake_bin, "cops-lease-check"), c(
  "#!/bin/bash", "exit 1"))

collection <- file.path(root, "collection")
dir.create(file.path(collection, "merged"), recursive = TRUE)
snapshot <- file.path(collection, "merged", "all.json")
writeLines(toJSON(list(nodes = list(
  node01 = list(hostname = "node01"),
  node02 = list(hostname = "node02"),
  badnode = list(hostname = "badnode"))), auto_unbox = TRUE), snapshot)

env <- paste(
  sprintf("COPS_COLLECTION_DIR=%s", collection),
  sprintf("COPS_COLLECTION_FILE=%s", snapshot),
  sprintf("COPS_APP_DIR=%s", root),
  sprintf("COPS_SEL_LIVE_LOCK=%s", file.path(root, "refresh.lock")),
  sprintf("COPS_INTERACTIVE_REQUEST=%s", file.path(root, "ireq")),
  sprintf("COPS_COLLECTION_LOCK=%s", file.path(collection, ".collect.lock")),
  sprintf("COPS_SEL_ARCHIVE_DIR=%s", file.path(root, "archive")),
  sprintf("COPS_TEST_OOB_ARGS=%s", file.path(root, "oob.args")),
  sprintf("COPS_TEST_COLLECT_ARGS=%s", file.path(root, "collect.args")),
  sprintf("COPS_TEST_ARCHIVE_ARGS=%s", file.path(root, "archive.args")),
  sep = " ")

sel_live <- file.path(getwd(), "bin", "cops-sel-live")

# --- refresh dispatch: execs the FreeIPMI sweep, nothing else ------------
rc <- system(sprintf("%s %s", env, shQuote(sel_live)))
expect(rc == 0L, "refresh exits 0")
oob_args <- readLines(file.path(root, "oob.args"))
expect(identical(oob_args, "--sel"),
       "refresh execs cops-oob-collect --sel exactly once")

# --- clear fan-out: archive first, then one service clear per node -------
rc <- system(sprintf("%s %s --clear", env, shQuote(sel_live)))
expect(rc != 0L, "clear exits nonzero when a node fails")
arch <- readLines(file.path(root, "archive.args"))
expect(length(arch) == 1L, "evidence archive ran exactly once before clear")
calls <- readLines(file.path(root, "collect.args"))
expect(identical(sort(calls), sort(c("sel-clear badnode", "sel-clear node01",
                                     "sel-clear node02"))),
       "clear fans out cops-collect sel-clear once per snapshot node")

# --- usage rejection ------------------------------------------------------
rc <- suppressWarnings(system(sprintf("%s %s --bogus", env, shQuote(sel_live))))
expect(rc != 0L, "unknown argument is rejected")

cat("verified SEL live pipeline tests: OK\n")
