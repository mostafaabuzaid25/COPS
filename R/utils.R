# =============================================================================
# utils.R — Shared safe extraction helpers used across report modules.
#
# These helpers normalize the NULL/empty/list/value patterns that appear
# throughout the COPS snapshot. Each report module previously defined its
# own copy (cops_rep_or, cops_rd_or, cops_lc_or, cops_rec_or). They now
# delegate to these shared implementations.
# =============================================================================

#' Safe string extraction: return default for NULL/empty/NA.
#' SCALAR — reads x[1] only; never apply to a column vector (the result
#' recycles over rows and collapses the column).  Element-wise paths use
#' cops_rack_text_vec / vapply.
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

#' Coerce a SCALAR x to string with a fallback for NULL/NA/empty values.
#' Takes x[1] only — NEVER apply to a data.frame column or other vector:
#' the result is a single string and will be recycled over every row,
#' silently collapsing the whole column to the first element's value
#' (see the rack-layout cluster regression).  For element-wise
#' normalisation use cops_rack_text_vec / vapply instead.
cops_or_dash <- function(x, dash = "") {
  if (is.null(x) || length(x) == 0) return(as.character(dash))
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(dash) else v
}

#' Emit a cops:action-state custom message for the request-correlated
#' busy contract (www/action-busy.js).  Defined at package level (not
#' inside server()) so module server functions such as
#' cops_setup_wizard_server() share the same per-session message channel —
#' the seq counter lives in session$userData and is monotonic per session,
#' letting the client drop stale/duplicate transitions.  Never throws:
#' busy messaging is advisory, the job journal stays authoritative.
cops_send_action_state <- function(session, id, state, job_id = "", message = "") {
  if (is.null(session)) return(invisible(FALSE))
  cid <- cops_or_dash(id, "")
  if (!nzchar(cid)) return(invisible(FALSE))
  cur <- session$userData$.cops_action_seq
  if (is.null(cur) || length(cur) == 0L || is.na(suppressWarnings(as.numeric(cur))))
    cur <- 0
  seq <- as.numeric(cur) + 1
  session$userData$.cops_action_seq <- seq
  tryCatch(
    session$sendCustomMessage("cops:action-state", list(
      id      = as.character(cid),
      state   = as.character(state %||% "busy"),
      job_id  = as.character(job_id %||% ""),
      message = as.character(message %||% ""),
      seq     = seq)),
    error = function(e) NULL)
  invisible(TRUE)
}

#' Turn machine identifiers into readable copy for user-facing text:
#' "login_ai_workload" -> "Login AI Workload".  Keeps known acronyms
#' uppercase; never leaks underscores into mail or UI.
cops_humanize_id <- function(x) {
  x <- cops_or_dash(x, "")
  if (!nzchar(x)) return("")
  acr <- c(ai = "AI", cpu = "CPU", gpu = "GPU", hpc = "HPC",
           io = "I/O", ssh = "SSH", api = "API", uid = "UID",
           gid = "GID", bmc = "BMC", vnc = "VNC", sel = "SEL",
           slurm = "Slurm", rcci = "RCCI", cops = "COPS", ldap = "LDAP")
  toks <- strsplit(gsub("[-_]+", " ", trimws(x)), "\\s+")[[1]]
  toks <- vapply(toks, function(t) {
    low <- tolower(t)
    if (low %in% names(acr)) acr[[low]] else
      paste0(toupper(substr(t, 1, 1)), tolower(substr(t, 2, nchar(t))))
  }, character(1))
  paste(toks, collapse = " ")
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

#' Envelope-aware numeric extraction shared by every metric read path.
#'
#' A `{value,status,...}` metric wrapper is honoured: a reading whose status
#' is not "ok" is NA — never silently zero and never "last known".  Plain
#' numerics and numeric strings pass through; missing, NA, NaN, and
#' non-finite values are all NA.  cops_metric_value() (node_ui.R) delegates
#' here — there is exactly one interpretation of a metric reading.
cops_metric_finite <- function(m) {
  if (is.null(m)) return(NA_real_)
  if (is.list(m)) {
    st <- m$status
    if (!is.null(st) && length(st) &&
        !identical(as.character(st)[1L], "ok")) return(NA_real_)
    m <- m$value
  }
  v <- suppressWarnings(as.numeric(m)[1L])
  if (!length(v) || !is.finite(v)) NA_real_ else v
}

#' Chassis power draw (watts) from a snapshot node record — the single
#' interpretation of node power for rack aggregation (cops_merge_local_racks)
#' and the rack API.  Reads node$bmc$power_w, which may be a plain number or
#' a metric envelope.  A node without a finite, ok-status reading is NA so
#' callers count it as missing — a missing/failed reading is never zero and
#' a non-finite value can never poison a rack total.
cops_power_draw_w <- function(node) {
  if (is.null(node) || !is.list(node)) return(NA_real_)
  cops_metric_finite(node$bmc$power_w)
}

#' Telemetry status of the chassis power reading: the envelope's own status
#' ("ok", "not_collected", "stale", "error", ...), "ok" for a plain finite
#' number, or "not_collected" when the node/field is absent.  Aggregation
#' keys off cops_power_draw_w(); this exists for per-row provenance.
cops_power_draw_status <- function(node) {
  if (is.null(node) || !is.list(node)) return("not_collected")
  m <- node$bmc$power_w
  if (is.list(m)) {
    st <- cops_or_dash(m$status, "")
    if (nzchar(st)) return(st)
    m <- m$value
  }
  v <- suppressWarnings(as.numeric(m)[1L])
  if (length(v) && is.finite(v)) "ok" else "not_collected"
}

#' Safely extract one scalar from a rack snapshot field.
#'
#' Collection metrics may be plain scalars or `{value,status,unit}` wrappers.
#' Consumers must never coerce a status/list wrapper into text or a number —
#' one malformed node would otherwise abort the whole page/read.
cops_rack_scalar <- function(value, default = "") {
  if (is.null(value) || length(value) == 0L) return(as.character(default))
  if (is.list(value)) {
    value <- value[["value", exact = TRUE]]
    if (is.null(value)) return(as.character(default))
  }
  if (is.list(value) || length(value) == 0L) return(as.character(default))
  scalar <- as.character(value[[1L]])
  if (is.na(scalar) || !nzchar(trimws(scalar))) as.character(default) else trimws(scalar)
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
#' Resolve the real write target for an atomic tempfile+rename update.
#' `file.rename()` onto a symlinked path replaces the LINK itself — on
#' deployments where config/state dirs are symlinked onto shared (NFS)
#' storage that silently forks the file into divergent local state and
#' breaks the atomic contract.  Resolve the file when it exists, else its
#' parent directory, so tempfile staging and the rename land on the real
#' filesystem object.
cops_atomic_path <- function(path) {
  path <- as.character(path)[1L] %||% ""
  if (!nzchar(path)) return(path)
  if (file.exists(path)) {
    r <- tryCatch(normalizePath(path, mustWork = FALSE),
                  error = function(e) "")
    if (nzchar(r)) return(r)
  }
  d <- tryCatch(normalizePath(dirname(path), mustWork = FALSE),
                error = function(e) "")
  if (nzchar(d)) file.path(d, basename(path)) else path
}

#' `init` (schema/migration callback) runs at most once per process per
#' `key`.  Per-connection pragmas — busy_timeout, synchronous, foreign_keys —
#' are connection-local state and are always set.
#'
#' `init` receives the open connection.  Concurrency note: the WAL write and
#' the schema callback can still collide with a peer process performing its
#' own first-time init; busy_timeout absorbs the wait and both paths are
#' idempotent.
#' Shared-state single-writer gate — the cops-serve lease lives at
#' $COPS_PROD_ROOT/SERVE.lock (an flock held for life by cops-serve-hold
#' on the serving node); the SERVING record carries the holder hostname
#' plus a ~15s mtime heartbeat.  Only the holder may write shared SQLite
#' state; every other node opens it read-only.
cops_serve_state_root <- function() {
  root <- Sys.getenv("COPS_PROD_ROOT", "")
  if (!nzchar(root)) "/mnt/labdata/cops-prod" else root
}

# Does the serve-lease infrastructure exist AND does `path` live under
# it?  Gate only fires then — fixture/dev DBs and local installs with no
# serving lease are never gated.
cops_serve_gate_applies <- function(path) {
  root <- cops_serve_state_root()
  if (!file.exists(file.path(root, "SERVE.lock"))) return(FALSE)
  p <- tryCatch(normalizePath(path, mustWork = FALSE),
                error = function(e) as.character(path))
  r <- tryCatch(normalizePath(root, mustWork = FALSE),
                error = function(e) root)
  startsWith(paste0(p, "/"), paste0(r, "/"))
}

# Who holds the lease + is the heartbeat fresh?  A stale/absent record
# means no live holder — writers stay gated (fail-closed).
cops_serve_holder <- function(ttl = 60) {
  serving <- file.path(cops_serve_state_root(), "SERVING")
  st <- file.info(serving)$mtime
  if (is.na(st)) return(list(holder = NA_character_, fresh = FALSE))
  holder <- tryCatch(
    strsplit(trimws(readLines(serving, n = 1L, warn = FALSE)),
             "\\s+")[[1]][1],
    error = function(e) NA_character_)
  list(holder = holder,
       fresh = as.numeric(difftime(Sys.time(), st, units = "secs")) <= ttl)
}

# TRUE = this host may write; FALSE = lease held elsewhere or stale;
# NA = gate does not apply to this path at all.
cops_serve_write_ok <- function(path, ttl = 60) {
  if (!cops_serve_gate_applies(path)) return(NA)
  h <- cops_serve_holder(ttl)
  if (is.na(h$holder) || !isTRUE(h$fresh)) return(FALSE)
  hn <- tolower(Sys.info()[["nodename"]] %||% "")
  tolower(h$holder) %in% c(hn, sub("\\..*$", "", hn))
}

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
  # Single-writer gate: when this DB lives under the shared state root
  # and another node holds the serving lease, pin the connection
  # read-only BEFORE any schema work — a standby never migrates or
  # initializes shared state (the holder owns schema evolution), and a
  # gated connection can never write no matter which code path asks.
  gated <- identical(cops_serve_write_ok(path), FALSE)
  if (gated) {
    DBI::dbExecute(con, "PRAGMA query_only = ON")
    attr(con, "cops_read_only") <- TRUE
  }
  if (!isTRUE(.cops_sqlite_init[[init_key]]) && !gated) {
    read_mode <- function() tolower(as.character(tryCatch(
      DBI::dbGetQuery(con, "PRAGMA journal_mode")[[1]][1],
      error = function(e) "")))
    # WAL is the default for local storage.  Shared/network filesystems
    # (NFS) cannot keep the WAL -shm mmap index coherent — deployments
    # serving state from NFS set COPS_SQLITE_JOURNAL=delete so commits go
    # through the rollback journal instead (no shared memory required).
    want <- tolower(Sys.getenv("COPS_SQLITE_JOURNAL", "wal"))
    if (!want %in% c("wal", "delete", "truncate", "persist")) want <- "wal"
    mode <- read_mode()
    if (!identical(mode, want) && !identical(mode, "memory")) {
      # Request the mode, then RE-READ to verify — a swallowed failure
      # here would leave every later connection assuming journal
      # semantics that never took effect.  Transient BUSY is retried up
      # to busy_ms; anything else fails explicitly.
      deadline <- Sys.time() + (as.numeric(busy_ms) / 1000)
      repeat {
        tryCatch(DBI::dbExecute(con, sprintf("PRAGMA journal_mode = %s", want)),
                 error = function(e) NULL)
        mode <- read_mode()
        if (identical(mode, want)) break
        if (Sys.time() >= deadline) {
          stop(sprintf(paste0(
            "cops_sqlite_open: journal_mode=%s did not take effect for ",
            "%s (mode=%s) — refusing to run without verified journaling"),
            want, path, mode), call. = FALSE)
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
  if (!length(x)) return(character(0))
  # Key only the distinct values and map back — rack/cluster columns
  # repeat heavily (2k rows -> ~20 racks), and the per-element PCRE split
  # is the dominant cost of every racks.csv export.
  u <- unique(x)
  keys <- vapply(strsplit(u, "(?<=[0-9])(?=[^0-9])|(?<=[^0-9])(?=[0-9])",
                          perl = TRUE),
         function(ch) {
           ch <- trimws(ch)
           is_num <- grepl("^[0-9]+$", ch)
           ch[is_num] <- sprintf("%010d",
                                 suppressWarnings(as.numeric(ch[is_num])))
           paste(ch, collapse = "")
         }, character(1), USE.NAMES = FALSE)
  keys[match(x, u)]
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

#' IPv4-mapped embeds rejected (identity must be the native address).
cops_bmc_ip_normalize <- function(ip) {
  ip <- trimws(as.character(ip %||% ""))[1L]
  if (!nzchar(ip) || is.na(ip)) return(NA_character_)
  # Strip URL-style brackets — bracketed and bare link-local spellings
  # are one identity.
  if (startsWith(ip, "[") && endsWith(ip, "]"))
    ip <- substr(ip, 2L, nchar(ip) - 1L)
  if (grepl(":", ip, fixed = TRUE)) {
    # IPv6 — expand :: then strip leading zeros per hextet.
    low <- tolower(ip)
    if (grepl("[^0-9a-f:.]", low)) return(NA_character_)
    if (grepl("%", low, fixed = TRUE)) low <- sub("%.*$", "", low)
    parts <- strsplit(low, "::", fixed = TRUE)[[1L]]
    if (length(parts) > 2L) return(NA_character_)
    if (length(parts) == 2L) {
      left <- if (nzchar(parts[1L])) strsplit(parts[1L], ":", fixed = TRUE)[[1L]] else character(0)
      right <- if (nzchar(parts[2L])) strsplit(parts[2L], ":", fixed = TRUE)[[1L]] else character(0)
      fill <- 8L - length(left) - length(right)
      if (fill < 1L) return(NA_character_)
      groups <- c(left, rep("0", fill), right)
    } else {
      groups <- strsplit(low, ":", fixed = TRUE)[[1L]]
      # IPv4-mapped tail (::ffff:a.b.c.d) — reject: identity must be the
      # native address, not an embed.
      if (grepl("\\.", groups[length(groups)])) return(NA_character_)
      if (length(groups) != 8L) return(NA_character_)
    }
    if (length(groups) != 8L) return(NA_character_)
    canon <- vapply(groups, function(g) {
      if (!nzchar(g) || nchar(g) > 4L || grepl("[^0-9a-f]", g))
        return(NA_character_)
      g <- sub("^0+", "", g)
      if (nzchar(g)) g else "0"
    }, character(1))
    if (anyNA(canon)) return(NA_character_)
    out <- paste(canon, collapse = ":")
    if (out %in% c("0:0:0:0:0:0:0:0", "0:0:0:0:0:0:0:1")) return(NA_character_)
    return(out)
  }
  # IPv4 — strict dotted quad, canonical integer octets.
  if (!grepl("^[0-9.]+$", ip)) return(NA_character_)
  oct <- strsplit(ip, ".", fixed = TRUE)[[1L]]
  if (length(oct) != 4L) return(NA_character_)
  nums <- suppressWarnings(as.integer(oct))
  if (any(is.na(nums)) || any(nums < 0L | nums > 255L)) return(NA_character_)
  if (any(nchar(oct) < 1L | nchar(oct) > 3L)) return(NA_character_)
  canon <- paste(nums, collapse = ".")
  # 0.0.0.0 / loopback cannot identify a physical BMC.
  if (canon == "0.0.0.0" || startsWith(canon, "127.")) return(NA_character_)
  canon
}

#' TRUE for a usable canonical BMC identity.

#' Log a swallowed-error write failure without changing control flow.
#' tryCatch sites that intentionally continue past a failed write call
#' this from the error handler so the failure is never silent.
cops_swallow_log <- function(tag, e) {
  message(sprintf("[cops] %s failed: %s", tag, conditionMessage(e)))
}

#' Canonical tmux socket directory for all COPS console PTYs.
#'
#' tmux's default socket lives under /tmp/tmux-<uid> — a routine /tmp
#' cleanup orphans every live SOL/SSH session (clients then print
#' "no sessions" while the panes die silently).  All COPS tmux traffic is
#' pinned to a root-owned dir under console_log_dir instead so routine
#' /tmp purges can never detach a live console.
cops_tmux_dir <- function() {
  base <- tryCatch(cops_site()$console_log_dir, error = function(e) "")
  if (!nzchar(cops_or_dash(base, ""))) base <- "/var/log/cops-hpc-ops"
  d <- file.path(base, "tmux")
  if (!dir.exists(d)) {
    dir.create(d, recursive = TRUE, showWarnings = FALSE, mode = "0700")
  }
  # Root-only is mandatory: session panes can carry secrets on screen.
  tryCatch(Sys.chmod(d, mode = "0700", use_umask = FALSE),
           error = function(e) NULL)
  if (!dir.exists(d)) "" else d
}

#' tmux invocation pinned to the COPS socket dir.
#'
#' Same signature shape as system2() for the calls used here; falls back to
#' the default socket only if the dedicated dir cannot be created.
cops_tmux <- function(args, stdout = FALSE, stderr = FALSE, wait = TRUE) {
  d <- cops_tmux_dir()
  env <- if (nzchar(d)) paste0("TMUX_TMPDIR=", d) else character(0)
  system2("tmux", args, stdout = stdout, stderr = stderr, wait = wait,
          env = env)
}
