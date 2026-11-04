#!/usr/bin/env Rscript

# State offload fixture tests — cops_state_offload(): local-authoritative
# lib_dir -> replica publish.  Covers the disabled no-op, the sqlite
# online-backup copy (WAL-consistent), the rsync mirror incl. deletions,
# the same-dir / empty-source / missing-replica guards, and the interval
# stamp gate — all in isolated temp dirs, no production paths.

repo <- getwd()
tmp <- tempfile("cops-offload-")
dir.create(tmp, recursive = TRUE)
lib <- file.path(tmp, "lib")
rep <- file.path(tmp, "replica")
dir.create(lib, recursive = TRUE)
Sys.setenv(COPS_BASE = repo,
           COPS_STATE_OFFLOAD = "1",
           COPS_STATE_OFFLOAD_STAMP = file.path(tmp, "offload.stamp"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "state_offload.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

site <- list(state_offload = TRUE,
             state_replica_dir = rep,
             state_offload_interval_s = 120)

# --- fixture lib_dir: one live sqlite + tree files -------------------
db <- file.path(lib, "fixture.sqlite")
con <- DBI::dbConnect(RSQLite::SQLite(), db)
DBI::dbExecute(con, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
DBI::dbExecute(con, "INSERT INTO t (v) VALUES ('alpha'), ('beta')")
DBI::dbDisconnect(con)
writeLines("record-1", file.path(lib, "state.json"))
dir.create(file.path(lib, "retired-assets"))
writeLines("retired-1", file.path(lib, "retired-assets", "n1.json"))

# 1. disabled is a no-op ----------------------------------------------
Sys.setenv(COPS_STATE_OFFLOAD = "0")
r <- cops_state_offload(site = site, lib_dir = lib, force = TRUE)
expect(identical(r$skipped, "state_offload disabled"),
       "disabled should skip")
expect(!file.exists(file.path(rep, "fixture.sqlite")),
       "disabled pass must not write the replica")
cat("disabled no-op: OK\n")
Sys.setenv(COPS_STATE_OFFLOAD = "1")

# 2. first pass: db copied consistently, tree mirrored -----------------
r <- cops_state_offload(site = site, lib_dir = lib, force = TRUE)
expect(isTRUE(r$ok), paste("first pass failed:", r$errors))
expect(identical(r$dbs, 1L), "one db replicated")
expect(isTRUE(r$mirrored), "tree mirror should succeed")
rcon <- DBI::dbConnect(RSQLite::SQLite(), file.path(rep, "fixture.sqlite"))
got <- DBI::dbGetQuery(rcon, "SELECT v FROM t ORDER BY id")$v
DBI::dbDisconnect(rcon)
expect(identical(got, c("alpha", "beta")), "replica rows must match")
expect(identical(readLines(file.path(rep, "state.json")), "record-1"),
       "tree file must mirror")
expect(identical(readLines(file.path(rep, "retired-assets", "n1.json")),
                 "retired-1"), "subtree file must mirror")
expect(!any(grepl("wal|shm|journal|offload-tmp",
                  list.files(rep, all.files = TRUE))),
       "no WAL/journal/tmp artifacts leak into the replica")
cat("first pass copy+mirror: OK\n")

# 3. writes land locally; replica updates on next pass ----------------
con <- DBI::dbConnect(RSQLite::SQLite(), db)
DBI::dbExecute(con, "INSERT INTO t (v) VALUES ('gamma')")
DBI::dbDisconnect(con)
unlink(file.path(lib, "state.json"))     # deletion must mirror too
r <- cops_state_offload(site = site, lib_dir = lib, force = TRUE)
expect(isTRUE(r$ok), paste("second pass failed:", r$errors))
rcon <- DBI::dbConnect(RSQLite::SQLite(), file.path(rep, "fixture.sqlite"))
n <- DBI::dbGetQuery(rcon, "SELECT COUNT(*) n FROM t")$n
DBI::dbDisconnect(rcon)
expect(identical(n, 3L), "replica must carry the new row")
expect(!file.exists(file.path(rep, "state.json")),
       "deletions must mirror")
cat("update + delete propagate: OK\n")

# 4. interval gate: no force, fresh stamp -> skipped -------------------
Sys.setFileTime(file.path(tmp, "offload.stamp"), Sys.time())
r <- cops_state_offload(site = site, lib_dir = lib, force = FALSE)
expect(identical(r$skipped, "interval"), "fresh stamp should gate")
r <- cops_state_offload(site = site, lib_dir = lib, force = TRUE)
expect(isTRUE(r$ok), "force bypasses the gate")
cat("interval gate: OK\n")

# 5. guards ------------------------------------------------------------
r <- cops_state_offload(site = site, lib_dir = lib, replica_dir = lib,
                        force = TRUE)
expect(identical(r$skipped, "replica equals lib_dir"),
       "same-dir must refuse")
empty <- file.path(tmp, "empty"); dir.create(empty)
rep2 <- file.path(tmp, "rep2")
r <- cops_state_offload(site = site, lib_dir = empty,
                        replica_dir = rep2, force = TRUE)
expect(any(grepl("empty", r$errors)), "empty source must error-skip")
expect(!isTRUE(r$mirrored), "empty source must never mirror")
missing_rep <- cops_state_offload(
  site = modifyList(site, list(state_replica_dir = "")),
  lib_dir = lib, replica_dir = "", force = TRUE)
expect(identical(missing_rep$skipped, "no state_replica_dir"),
       "missing replica dir must skip")
cat("same-dir + empty-source + no-replica guards: OK\n")

cat("state offload tests: OK\n")
