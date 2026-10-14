# =============================================================================
# source_loader.R — bytecode-cached source() for the COPS application
# =============================================================================
#
# Sourcing ~140 R files leaves every function uncompiled; R's JIT then
# byte-compiles them lazily inside the first sessions' reactive flushes —
# measured as a multi-second stall between session restore and first paint.
# Precompile each file once into a bytecode cache (<cache_dir>/rbc/) and
# loadcmp() it: code arrives compiled, sessions never pay the JIT tax, and
# later process starts skip the parse+compile entirely.  Any failure falls
# back to plain sys.source() — a missing/unwritable cache must never break
# the app.
#
# Depends on cops_site() (R/site.R) for the cache directory.

cops_rbc_dir <- function() {
  base <- tryCatch({
    cfg <- cops_site()
    as.character(cfg$cache_dir %||% "")[1L]
  }, error = function(e) "")
  if (is.null(base) || !nzchar(base)) return(NULL)
  dir <- file.path(base, "rbc",
                   paste(R.version$major, R.version$minor, sep = "."))
  # Re-check after create: concurrent compilers may win the race.
  if (!dir.exists(dir)) {
    tryCatch(dir.create(dir, recursive = TRUE, showWarnings = FALSE),
             error = function(e) NULL)
    if (!dir.exists(dir)) return(NULL)
  }
  dir
}

# Resolve a fresh bytecode file for `path`, compiling when absent or stale.
# Returns NULL when the cache is unavailable or compilation failed.
cops_rbc_entry <- function(path) {
  tryCatch({
    dir <- cops_rbc_dir()
    if (is.null(dir)) return(NULL)
    # Content-keyed staleness: mtime/size alone can survive a deploy that
    # preserves timestamps, and stale bytecode would silently load old code.
    stamp <- digest::digest(path, file = TRUE, algo = "xxhash64")
    key <- digest::digest(normalizePath(path, mustWork = FALSE),
                          algo = "xxhash64")
    rbc <- file.path(dir, paste0(key, ".rbc"))
    meta <- file.path(dir, paste0(key, ".meta"))
    if (file.exists(rbc) && file.exists(meta)) {
      cur <- tryCatch(readLines(meta, n = 1, warn = FALSE),
                      error = function(e) character(0))
      if (identical(cur, stamp)) return(rbc)
    }
    tmp <- tempfile(pattern = "rbc-", tmpdir = dir)
    # cmpfile chatters "saving to file …" per file to stdout — capture it;
    # compile errors still propagate to the tryCatch -> NULL -> fallback.
    invisible(utils::capture.output(compiler::cmpfile(path, tmp)))
    # Atomic publish: a concurrent starter never sees a half-written file.
    if (file.rename(tmp, rbc)) {
      writeLines(stamp, meta)
      return(rbc)
    }
    if (file.exists(tmp)) file.remove(tmp)
    NULL
  }, error = function(e) NULL)
}

# source() replacement: same evaluation-environment semantics (local=FALSE ->
# .GlobalEnv; local=TRUE -> caller's frame), but through compiled bytecode.
cops_source <- function(path, local = FALSE) {
  envir <- if (isTRUE(local)) parent.frame() else .GlobalEnv
  rbc <- cops_rbc_entry(path)
  if (!is.null(rbc)) {
    ok <- tryCatch({
      compiler::loadcmp(rbc, envir = envir)
      TRUE
    }, error = function(e) FALSE)
    if (ok) return(invisible(TRUE))
    message(sprintf("[cops] bytecode load failed for %s — sourcing plain", path))
  }
  sys.source(path, envir = envir)
  invisible(TRUE)
}

# Compile a set of files ahead of the sequential loads.  Compilation is
# order-free, so a cold cache pays it once across all cores; a warm cache
# returns immediately.  Falls back silently — the loads still work either way.
cops_rbc_warm <- function(paths) {
  tryCatch({
    if (is.null(cops_rbc_dir())) return(invisible(FALSE))
    cores <- suppressWarnings(as.integer(parallel::detectCores(logical = TRUE)))
    cores <- max(1L, min(8L, cores, na.rm = TRUE), na.rm = TRUE)
    t0 <- proc.time()[[3L]]
    if (!is.finite(cores) || cores < 2L || .Platform$OS.type != "unix") {
      lapply(paths, cops_rbc_entry)
    } else {
      parallel::mclapply(paths, cops_rbc_entry, mc.cores = cores,
                         mc.preschedule = TRUE)
    }
    ms <- round((proc.time()[[3L]] - t0) * 1000)
    if (ms > 500) message(sprintf("[cops] bytecode cache warm: %d files in %dms",
                                  length(paths), ms))
    invisible(TRUE)
  }, error = function(e) invisible(FALSE))
}
