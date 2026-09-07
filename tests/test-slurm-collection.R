#!/usr/bin/env Rscript

repo <- getwd()
tmp <- tempfile("cops-slurm-collection-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "collect.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected),
         call. = FALSE)
  }
}

batch_output <- function(statuses = stats::setNames(rep(0L, 5L),
                                                     names(COPS_SLURM_SECTIONS))) {
  bodies <- list(
    sinfo = "node01 idle",
    scontrol = "NodeName=node01 State=IDLE",
    squeue = "123|user|acct|job|RUNNING|1:00|2:00|1:00|4|cpu||node01",
    sacct = "123|job|RUNNING",
    partitions = "PartitionName=cpu"
  )
  paste(vapply(names(COPS_SLURM_SECTIONS), function(name) {
    label <- COPS_SLURM_SECTIONS[[name]]
    paste0("---", label, "_START---\n", bodies[[name]], "\n---", label,
           "_STATUS=", statuses[[name]], "---\n---", label, "_END---")
  }, character(1)), collapse = "\n")
}

# Every scheduler command has its own status marker and bounded remote runtime.
remote_command <- cops_slurm_batch_command(17L)
expect(grepl("timeout", remote_command, fixed = TRUE),
       "remote Slurm commands require coreutils timeout")
expect(grepl("--kill-after=5s 17s", remote_command, fixed = TRUE),
       "configured per-command timeout is embedded as a bounded integer")
for (label in unname(COPS_SLURM_SECTIONS)) {
  expect(grepl(paste0("_cops_run ", label), remote_command, fixed = TRUE),
         paste(label, "uses the status-emitting command wrapper"))
}

# Execute that fixed script against fake Slurm binaries.  A failing sacct must
# survive the trailing successful partition command and the squeue host-range
# expansion must still produce one row per node.
fake_bin <- file.path(tmp, "fake-slurm-bin")
dir.create(fake_bin)
fake_command <- function(name, body) {
  path <- file.path(fake_bin, name)
  writeLines(c("#!/bin/sh", body), path)
  Sys.chmod(path, "0755")
}
fake_command("timeout", c("shift 3", "exec \"$@\""))
fake_command("sinfo", c("echo node01-idle", "exit 0"))
fake_command("squeue", c(
  "echo '123|u|a|job|RUNNING|1:00|2:00|1:00|4|cpu||node[01-02]'", "exit 0"))
fake_command("sacct", c("echo accounting-broken >&2", "exit 7"))
fake_command("scontrol", c(
  "if [ \"$1 $2\" = 'show hostnames' ]; then echo node01; echo node02; exit 0; fi",
  "echo NodeName=node01 State=IDLE", "exit 0"))
old_path <- Sys.getenv("PATH")
Sys.setenv(PATH = paste(fake_bin, old_path, sep = .Platform$path.sep))
executed <- suppressWarnings(system2(
  "/bin/sh", c("-c", shQuote(remote_command)), stdout = TRUE, stderr = TRUE))
Sys.setenv(PATH = old_path)
executed_status <- attr(executed, "status")
if (is.null(executed_status)) executed_status <- 0L
executed_parsed <- cops_parse_slurm_batch_output(executed, executed_status)
expect_equal(as.integer(executed_status), 1L,
             "batch exits non-zero when an earlier command fails")
expect_equal(executed_parsed$statuses[["sacct"]], 7L,
             "actual failing command status is not masked by later success")
expect_equal(length(strsplit(executed_parsed$pieces$squeue, "\n", fixed = TRUE)[[1L]]),
             2L, "squeue host ranges expand into per-node job rows")

good <- cops_parse_slurm_batch_output(batch_output(), outer_status = 0L)
expect(isTRUE(good$complete), "all-zero section statuses form a complete generation")
expect_equal(good$statuses[["scontrol"]], 0L, "scontrol status is parsed independently")
expect(grepl("NodeName=node01", good$pieces$scontrol, fixed = TRUE),
       "scontrol body is retained without protocol markers")

partial_status <- stats::setNames(c(0L, 0L, 0L, 2L, 0L),
                                  names(COPS_SLURM_SECTIONS))
partial <- cops_parse_slurm_batch_output(batch_output(partial_status),
                                         outer_status = 1L,
                                         stderr = "sacct failed")
expect(!isTRUE(partial$complete), "one failed command makes the generation incomplete")
expect_equal(partial$failed, "sacct", "the failed command is identified exactly")
expect_equal(length(partial$succeeded), 4L, "successful sections remain distinguishable")

truncated <- sub("---COPS_PARTITIONS_STATUS=0---", "", batch_output(), fixed = TRUE)
truncated <- cops_parse_slurm_batch_output(truncated, outer_status = 1L)
expect("partitions" %in% truncated$failed,
       "a missing status marker is failure evidence, not implicit success")

# A partial attempt must not overwrite the last completely valid scheduler
# snapshot.  Its diagnostics live in last_attempt.json instead.
cops_ensure_collection_dirs()
cluster_dir <- file.path(COPS_SLURM_DIR, "alpha")
dir.create(cluster_dir, recursive = TRUE)
last_good_path <- file.path(cluster_dir, "slurm.json")
last_good <- list(cluster = "alpha", state = "collected",
                  collected_at = "2026-08-30T00:00:00Z",
                  scontrol = list(status = 0L, stdout = "NodeName=old State=IDLE"))
cops_write_json_atomic(last_good, last_good_path)
last_good_bytes <- readBin(last_good_path, "raw", n = file.info(last_good_path)$size)

# Slurm collection now runs over the native exporter HTTP API on the head
# node.  Guard the SSH path explicitly: any connect_cluster() call means the
# no-SSH transport contract regressed.
connect_cluster <- function(...) stop("SSH transport must not be used for Slurm collection")
disconnect_remote <- function(...) invisible(NULL)
exec_remote <- function(...) stop("SSH transport must not be used for Slurm collection")

# An unreachable exporter reports a failed cluster with honest evidence; the
# attempt record is persisted but no slurm.json is published.
cops_slurm_exporter_batch <- function(host, port, timeout) {
  list(ok = FALSE, message = "exporter http://beta-head:3835 unreachable: refused",
       stdout = "", status = 255L, stderr = "refused", timed_out = FALSE)
}
unreachable <- cops_collect_one_slurm_cluster(
  list(name = "beta", login_node = "beta-head"), 1L, 1L)
expect_equal(unreachable$state, "failed",
             "unreachable exporter reports failed with no SSH fallback")
beta_dir <- file.path(COPS_SLURM_DIR, "beta")
beta_attempt <- jsonlite::fromJSON(file.path(beta_dir, "last_attempt.json"),
                                   simplifyVector = FALSE)
expect_equal(beta_attempt$state, "failed",
             "unreachable exporter attempt diagnostics are persisted")
expect(grepl("exporter", beta_attempt$message, fixed = TRUE),
       "failure message names the exporter transport")
expect(!file.exists(file.path(beta_dir, "slurm.json")),
       "failed exporter attempt does not publish a scheduler snapshot")

# A partial command set still preserves last-known-good snapshot bytes.
cops_slurm_exporter_batch <- function(host, port, timeout) {
  list(ok = TRUE, status = 1L, stdout = batch_output(partial_status),
       stderr = "sacct failed", timed_out = FALSE)
}
attempt <- cops_collect_one_slurm_cluster(
  list(name = "alpha", public_name = "Alpha", login_node = "alpha-head"),
  1L, 1L)
expect_equal(attempt$state, "partial", "partial command set returns partial")
expect_equal(readBin(last_good_path, "raw", n = file.info(last_good_path)$size),
             last_good_bytes, "partial attempt preserves last-known-good bytes")
attempt_record <- jsonlite::fromJSON(file.path(cluster_dir, "last_attempt.json"),
                                     simplifyVector = FALSE)
expect_equal(attempt_record$state, "partial", "partial attempt is retained separately")
expect_equal(attempt_record$sacct$status, 2L, "attempt records the exact failing exit status")

# A fully successful generation atomically replaces the published snapshot.
cops_slurm_exporter_batch <- function(host, port, timeout) {
  list(ok = TRUE, status = 0L, stdout = batch_output(), stderr = "",
       timed_out = FALSE)
}
success <- cops_collect_one_slurm_cluster(
  list(name = "alpha", public_name = "Alpha", login_node = "alpha-head"),
  1L, 1L)
expect_equal(success$state, "collected", "complete scheduler attempt is collected")
published <- jsonlite::fromJSON(last_good_path, simplifyVector = FALSE)
expect_equal(published$state, "collected", "complete scheduler snapshot is published")
expect(grepl("NodeName=node01", published$scontrol$stdout, fixed = TRUE),
       "published snapshot contains the new scheduler evidence")

# Cluster names are cache-directory components and therefore reject traversal.
expect(is.null(cops_validate_slurm_cluster_name("../escape")),
       "path traversal cannot become a scheduler cache directory")
expect_equal(cops_validate_slurm_cluster_name("cluster-01.example"),
             "cluster-01.example", "normal scheduler names remain valid")

# Mixed cluster outcomes finish as PARTIAL, never DONE.  This test replaces the
# worker with deterministic offline results; no SSH or scheduler is contacted.
cops_collect_one_slurm_cluster <- function(cl, i, total, keyfile = NULL) {
  if (identical(cl$name, "good")) {
    cops_slurm_result(cl$name, "collected", succeeded = names(COPS_SLURM_SECTIONS))
  } else {
    cops_slurm_result(cl$name, "failed", "synthetic failure",
                      failed = names(COPS_SLURM_SECTIONS))
  }
}
mixed <- cops_collect_slurm(
  list(clusters = list(
    list(name = "good", kind = "slurm", login_node = "good-head"),
    list(name = "bad", kind = "slurm", login_node = "bad-head")
  )), worker_timeout = 2)
expect_equal(mixed$state, "partial", "one successful and one failed cluster is partial")
expect_equal(cops_read_source_states()$slurm$state, "partial",
             "persisted scheduler source state is partial")
expect_equal(cops_read_source_states()$slurm$nodes, 1L,
             "source state counts only complete scheduler clusters")

cops_collect_one_slurm_cluster <- function(cl, i, total, keyfile = NULL) {
  cops_slurm_result(cl$name, "partial", "synthetic command failure",
                    succeeded = "scontrol", failed = "sacct")
}
all_partial <- cops_collect_slurm(
  list(clusters = list(
    list(name = "section-partial", kind = "slurm", login_node = "partial-head")
  )), worker_timeout = 2)
expect_equal(all_partial$state, "partial",
             "successful sections with no complete cluster remain partial, not failed or done")

# A non-responsive collection worker is terminated by the parent-side deadline
# and converted into explicit timeout evidence quickly.
cops_collect_one_slurm_cluster <- function(cl, i, total, keyfile = NULL) {
  Sys.sleep(5)
  cops_slurm_result(cl$name, "collected")
}
started <- Sys.time()
timed <- cops_collect_slurm(
  list(clusters = list(
    list(name = "hung", kind = "slurm", login_node = "hung-head")
  )), worker_timeout = 0.15)
elapsed <- as.numeric(difftime(Sys.time(), started, units = "secs"))
expect_equal(timed$state, "failed", "timed-out only cluster makes source failed")
expect(isTRUE(timed$results[[1L]]$timed_out), "worker deadline is explicit in result")
expect(elapsed < 2, "parent-side deadline returns without waiting for hung SSH")
expect(file.exists(file.path(COPS_SLURM_DIR, "hung", "last_attempt.json")),
       "timeout attempt diagnostics are persisted")

cat("Slurm collection correctness tests: OK\n")
