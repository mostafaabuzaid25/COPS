# lib_dir -> replica state offload.
#
# Writers stay local-authoritative: every SQLite transaction commits on
# the node's own filesystem instead of paying synchronous NFS round
# trips per page.  This pass publishes a consistent replica to the
# configured replica dir (the shared NFS state the standby node and ops
# tooling read) — sqlite files copy through the online backup API, which
# is consistent under WAL, then rename into place; the rest of the tree
# mirrors via rsync --delete so removals stay faithful.
#
# Disabled unless site$state_offload is truthy AND a replica dir is
# configured.  Every failure degrades to a logged skip — the offload is
# never allowed to take writers down with it.

cops_state_offload <- function(site = NULL, lib_dir = NULL,
                               replica_dir = NULL, force = FALSE) {
  site <- site %||% (if (exists("cops_site", mode = "function"))
    tryCatch(cops_site(), error = function(e) list()) else list())
  lib_dir <- lib_dir %||% site$lib_dir %||% ""
  replica_dir <- replica_dir %||% site$state_replica_dir %||% ""
  res <- list(ok = FALSE, dbs = 0L, mirrored = FALSE,
              skipped = NULL, errors = character(0))
  if (!cops_state_offload_enabled()) {
    res$skipped <- "state_offload disabled"; return(res)
  }
  if (!nzchar(lib_dir) || !dir.exists(lib_dir)) {
    res$errors <- c(res$errors, "no lib_dir"); return(res)
  }
  if (!nzchar(replica_dir)) {
    res$skipped <- "no state_replica_dir"; return(res)
  }
  ivl <- suppressWarnings(as.numeric(
    site$state_offload_interval_s %||% 120))
  stamp <- Sys.getenv("COPS_STATE_OFFLOAD_STAMP",
                      "/run/cops-state-offload.stamp")
  if (!force && is.finite(ivl) && ivl > 0 && file.exists(stamp) &&
      as.numeric(difftime(Sys.time(), file.mtime(stamp),
                          units = "secs")) < ivl) {
    res$skipped <- "interval"; return(res)
  }
  same <- tryCatch(identical(
      normalizePath(replica_dir, mustWork = FALSE),
      normalizePath(lib_dir, mustWork = FALSE)),
    error = function(e) FALSE)
  if (isTRUE(same)) {
    res$skipped <- "replica equals lib_dir"; return(res)
  }
  if (!dir.exists(replica_dir))
    dir.create(replica_dir, recursive = TRUE, showWarnings = FALSE)
  if (!dir.exists(replica_dir)) {
    res$errors <- c(res$errors,
      sprintf("replica dir unreachable: %s", replica_dir))
    return(res)
  }
  now0 <- proc.time()[["elapsed"]]

  # --- sqlite replicas: consistent copy via the online backup API,
  # written to a sibling tmp then renamed so replica readers never see
  # a torn main/wal pair.
  dbs <- list.files(lib_dir, pattern = "\\.sqlite$", full.names = TRUE)
  for (db in dbs) {
    nm <- basename(db)
    tmp <- file.path(replica_dir, paste0(".", nm, ".offload-tmp"))
    dst <- file.path(replica_dir, nm)
    con <- tryCatch(DBI::dbConnect(RSQLite::SQLite(), db),
                    error = function(e) NULL)
    if (is.null(con)) {
      res$errors <- c(res$errors, sprintf("%s: open failed", nm))
      next
    }
    tryCatch(RSQLite::sqliteCopyDatabase(con, tmp),
             error = function(e)
               res$errors <<- c(res$errors,
                 sprintf("%s: %s", nm, conditionMessage(e))))
    tryCatch(DBI::dbDisconnect(con), error = function(e) NULL)
    if (file.exists(tmp) && isTRUE(file.size(tmp) > 0))
      file.rename(tmp, dst)
  }
  res$dbs <- sum(file.exists(file.path(replica_dir, basename(dbs))))

  # --- non-DB tree mirror.  --delete keeps the replica faithful, so it
  # is refused against a suspiciously empty source (a wiped or
  # wrong-mounted lib_dir must never wipe the standby's copy).
  rsync <- Sys.which("rsync")
  if (nzchar(rsync)) {
    if (length(list.files(lib_dir)) < 1L) {
      res$errors <- c(res$errors, "lib_dir empty — skipped mirror")
    } else {
      out <- tryCatch(system2(rsync,
        c("-a", "--delete-after",
          "--exclude", "*.sqlite*", "--exclude", "*.backup-tmp",
          "--exclude", "*.offload-tmp", "--exclude", "locks/",
          paste0(lib_dir, "/"), paste0(replica_dir, "/")),
        stdout = TRUE, stderr = TRUE),
        error = function(e) structure(conditionMessage(e), status = 1L))
      st <- attr(out, "status") %||% 0L
      res$mirrored <- identical(as.integer(st), 0L)
      if (!res$mirrored)
        res$errors <- c(res$errors, paste0("rsync: ",
          paste(as.character(out), collapse = " ")))
    }
  }

  tryCatch({
    dir.create(dirname(stamp), recursive = TRUE, showWarnings = FALSE)
    writeLines(format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"), stamp)
  }, error = function(e) NULL)
  res$ok <- !length(res$errors)
  res$elapsed_s <- round(proc.time()[["elapsed"]] - now0, 2)
  res
}
