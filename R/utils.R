# =============================================================================
# utils.R — Shared safe extraction helpers used across report modules.
#
# These helpers normalize the NULL/empty/list/value patterns that appear
# throughout the COPS snapshot. Each report module previously defined its
# own copy (cops_rep_or, cops_rd_or, cops_lc_or, cops_rec_or). They now
# delegate to these shared implementations.
# =============================================================================

#' Safe string extraction: return default for NULL/empty/NA.
cops_safe_or <- function(x, default = NA_character_) {
  if (is.null(x) || length(x) == 0L) return(as.character(default))
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (is.list(x)) x <- unlist(x, use.names = FALSE)
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(default) else v
}

#' Strip CR/LF and other control characters from email addresses and
#' free-form text to prevent email header injection.  This intentionally
#' preserves angle brackets because the From: field may be a formatted
#' "Display Name <addr>" value; validate bare addresses with cops_email_valid().
cops_sanitize_recipient <- function(x) {
  if (is.null(x) || length(x) == 0) return("")
  x <- as.character(x)
  x <- gsub("[\r\n]", "", x)
  x <- gsub("[[:cntrl:]]", "", x)
  trimws(x)
}

#' Coerce x to string with a fallback for NULL/NA/empty values.
cops_or_dash <- function(x, dash = "") {
  if (is.null(x) || length(x) == 0) return(as.character(dash))
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(dash) else v
}

#' Escape a subject line by removing CR/LF.
cops_escape_subject <- function(x) {
  if (is.null(x)) return("")
  x <- as.character(x)
  x <- gsub("[\r\n]", "", x)
  x
}

#' Escape HTML special characters for safe rendering.
cops_escape_html <- function(x) {
  if (is.null(x) || length(x) == 0) return("")
  x <- as.character(x)
  x <- gsub("&", "&amp;", x, fixed = TRUE)
  x <- gsub("<", "&lt;", x, fixed = TRUE)
  x <- gsub(">", "&gt;", x, fixed = TRUE)
  x <- gsub('"', "&quot;", x, fixed = TRUE)
  x
}

#' Return the canonical COPS reports directory, creating it with 0700 if needed.
cops_report_root <- function() {
  reports_dir <- if (exists("cops_site", mode = "function")) {
    tryCatch(cops_site()$reports_dir, error = function(e) "")
  } else ""
  if (is.null(reports_dir) || !length(reports_dir) || !nzchar(reports_dir)) {
    reports_dir <- Sys.getenv("COPS_REPORTS_DIR", "/var/cache/cops-hpc-ops/reports")
  }
  if (!dir.exists(reports_dir)) dir.create(reports_dir, recursive = TRUE, mode = "0700")
  suppressWarnings(normalizePath(reports_dir, mustWork = FALSE))
}

#' Verify a file path is inside a given root directory after canonicalisation.
#' Used to prevent reports, snapshots, or downloads from being written outside
#' their intended cache directories.
cops_path_is_under <- function(path, root) {
  if (is.null(path) || length(path) == 0L || is.na(path[1L])) return(FALSE)
  abs_path <- suppressWarnings(normalizePath(as.character(path)[1L], mustWork = FALSE))
  if (is.na(abs_path) || !nzchar(abs_path)) return(FALSE)
  if (is.null(root) || length(root) == 0L || is.na(root[1L])) return(FALSE)
  abs_root <- suppressWarnings(normalizePath(as.character(root)[1L], mustWork = FALSE))
  if (is.na(abs_root) || !nzchar(abs_root)) return(FALSE)
  dir <- dirname(abs_path)
  identical(dir, abs_root) || startsWith(dir, paste0(abs_root, .Platform$file.sep))
}

#' Scalar-safe filesystem checks: NULL/empty/NA paths answer FALSE instead of
#' producing logical(0), which would crash `if`/`||` in reactive polls.
cops_fs_exists <- function(path) {
  if (is.null(path) || length(path) == 0L) return(FALSE)
  p <- as.character(path[1L])
  if (is.na(p) || !nzchar(p)) return(FALSE)
  isTRUE(file.exists(p))
}

cops_fs_dir_exists <- function(path) {
  if (is.null(path) || length(path) == 0L) return(FALSE)
  p <- as.character(path[1L])
  if (is.na(p) || !nzchar(p)) return(FALSE)
  isTRUE(dir.exists(p))
}

#' Scalar path join: never returns character(0) for empty components.
cops_fs_join <- function(...) {
  parts <- Filter(function(x) !is.null(x) && length(x) &&
                    !is.na(x[1L]) && nzchar(x[1L]), list(...))
  if (!length(parts)) return("")
  do.call(file.path, lapply(parts, function(x) as.character(x[1L])))
}

#' Safe numeric extraction: return default for NULL/empty/NA/non-finite.
cops_safe_num <- function(x, default = NA_real_) {
  if (is.null(x)) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (is.list(x)) x <- unlist(x, use.names = FALSE)
  v <- suppressWarnings(as.numeric(x[1L]))
  if (length(v) == 0L || is.na(v) || !is.finite(v)) default else v
}

# ---------------------------------------------------------------------------
# SQLite
# ---------------------------------------------------------------------------

# Process-local record of databases whose one-time initialization (WAL
# migration + schema) already ran.  Keyed by the caller-supplied `key`
# (defaults to the normalized path) so a process opens N connections without
# N redundant schema passes.
.cops_sqlite_init <- new.env(parent = emptyenv())

#' Open a SQLite database with COPS-standard pragmas.
#'
#' Persistent settings are initialized once, not per connection:
#' `journal_mode = WAL` is read back first (a bare `PRAGMA journal_mode`
#' query takes no write lock), so steady-state connections never issue the
#' write that produced "database is locked" warnings under concurrency.
#' `init` (schema/migration callback) runs at most once per process per
#' `key`.  Per-connection pragmas — busy_timeout, synchronous, foreign_keys —
#' are connection-local state and are always set.
#'
#' `init` receives the open connection.  Concurrency note: the WAL write and
#' the schema callback can still collide with a peer process performing its
#' own first-time init; busy_timeout absorbs the wait and both paths are
#' idempotent.
cops_sqlite_open <- function(path, busy_ms = 15000L, foreign_keys = FALSE,
                             init = NULL, key = NULL) {
  # synchronous = NULL skips RSQLite's connect-time synchronous pragma —
  # that write raced concurrent writers before busy_timeout could be armed
  # ("Couldn't set synchronous mode: database is locked").  busy_timeout is
  # NOT a real connect arg (silently ignored), so it stays the first
  # explicit statement: the handler is armed before any later pragma or
  # query can hit a busy writer.
  con <- DBI::dbConnect(RSQLite::SQLite(), path, synchronous = NULL)
  ready <- FALSE
  on.exit(if (!ready)
    tryCatch(DBI::dbDisconnect(con), error = function(e) NULL), add = TRUE)
  DBI::dbExecute(con, sprintf("PRAGMA busy_timeout = %d", as.integer(busy_ms)))
  DBI::dbExecute(con, "PRAGMA synchronous = NORMAL")
  if (isTRUE(foreign_keys)) DBI::dbExecute(con, "PRAGMA foreign_keys = ON")
  init_key <- if (is.null(key)) normalizePath(path, mustWork = FALSE) else key
  if (!isTRUE(.cops_sqlite_init[[init_key]])) {
    read_mode <- function() tolower(as.character(tryCatch(
      DBI::dbGetQuery(con, "PRAGMA journal_mode")[[1]][1],
      error = function(e) "")))
    mode <- read_mode()
    if (!identical(mode, "wal") && !identical(mode, "memory")) {
      # Request WAL, then RE-READ to verify — a swallowed failure here
      # would leave every later connection assuming WAL semantics that
      # never took effect.  Transient BUSY is retried up to busy_ms;
      # anything else fails explicitly instead of running degraded.
      deadline <- Sys.time() + (as.numeric(busy_ms) / 1000)
      repeat {
        tryCatch(DBI::dbExecute(con, "PRAGMA journal_mode = WAL"),
                 error = function(e) NULL)
        mode <- read_mode()
        if (identical(mode, "wal")) break
        if (Sys.time() >= deadline) {
          stop(sprintf(paste0(
            "cops_sqlite_open: journal_mode=WAL did not take effect for ",
            "%s (mode=%s) — refusing to run without verified WAL"),
            path, mode), call. = FALSE)
        }
        Sys.sleep(0.05)
      }
    }
    if (!is.null(init)) init(con)
    .cops_sqlite_init[[init_key]] <- TRUE
  }
  ready <- TRUE
  con
}

#' Secret-key names redacted by cops_redact_secrets() — any map entry whose
#' name matches (case-insensitive) is replaced with "[REDACTED]" before the
#' object reaches logs, Jobs, alerts, API responses, or UI diagnostics.
COPS_SECRET_KEYS <- c(
  "community", "auth_key", "auth_passphrase", "priv_key",
  "priv_passphrase", "password", "secret")

#' Recursively redact secret-bearing fields in a list/map-like structure.
#' Non-list values pass through untouched; nested lists recurse.  Use this
#' on any object before it crosses a disclosure boundary — logging, job
#' records, alert payloads, API JSON, or exception text shown to operators.
cops_redact_secrets <- function(x) {
  if (!is.list(x)) return(x)
  nms <- names(x)
  for (i in seq_along(x)) {
    key <- if (!is.null(nms) && length(nms) >= i) tolower(nms[i]) else ""
    if (nzchar(key) && key %in% COPS_SECRET_KEYS) {
      x[[i]] <- "[REDACTED]"
    } else if (is.list(x[[i]])) {
      x[[i]] <- cops_redact_secrets(x[[i]])
    }
  }
  x
}

#' Natural-order sort key: zero-pads digit runs so hostname ordering is
#' comp2 < comp10 instead of the lexicographic comp10 < comp2.  Shared by
#' the server-rendered tables and the inventory_rows read-model column
#' (hostname_nat) so SQL ORDER BY matches the historical UI order.
cops_natural_key <- function(x) {
  x <- as.character(x)
  sapply(strsplit(x, "(?<=[0-9])(?=[^0-9])|(?<=[^0-9])(?=[0-9])",
                  perl = TRUE),
         function(ch) {
           ch <- trimws(ch)
           is_num <- grepl("^[0-9]+$", ch)
           ch[is_num] <- sprintf("%010d",
                                 suppressWarnings(as.numeric(ch[is_num])))
           paste(ch, collapse = "")
         }, USE.NAMES = FALSE)
}

#' Ask a browser-side paged table to re-read its CURRENT page — used after
#' mutations (row update, profile set, inventory write) so the visible rows
#' revalidate without resetting cursor position or selection.
cops_paged_refresh <- function(session, ids) {
  for (id in as.character(ids)) {
    tryCatch(session$sendCustomMessage("cops:paged-refresh",
                                       list(id = id)),
             error = function(e) NULL)
  }
  invisible(TRUE)
}
