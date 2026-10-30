# R/setup_state.R — first-run setup lifecycle state (no Shiny dependencies).
#
# ONE authoritative durable state lives at
# /var/lib/cops-ops-state/setup.json (overridable by site.yml
# setup_state_file or COPS_SETUP_STATE_FILE).  Schema (version 1):
#
#   {"version":1,
#    "state":"UNCONFIGURED|CONFIGURING|VALIDATING|ACTIVATING|READY|RECOVERY_REQUIRED",
#    "setup_token_sha256":"hex",
#    "token_issued_at":"iso8601z","token_expires_at":"iso8601z",
#    "token_attempts":0,"token_locked":false,
#    "steps":{ ...non-secret progress + prefill values... },
#    "recovery_reason":"...",
#    "completed_at":"iso8601z","completed_by":"..."}
#
# A MISSING file means an installed deployment and never triggers the
# wizard (existing .missing behaviour).  A legacy {"complete":false,
# "setup_token_sha256":...} file migrates to UNCONFIGURED on read.
#
# /var/lib/cops-ops-state/SETUP_REQUIRED is a DERIVED marker (systemd
# ConditionPathExists for cops-first-boot.service): present while the
# state file exists and state != READY, removed at READY.  It is synced
# by cops_setup_sync_flag() from every write — never hand-edited.
#
# Completion is one-way — reopening requires the root-only bin/cops-setup
# tool.  The setup token is single-use (burned at READY), expires +24h
# after issue, locks after COPS_SETUP_TOKEN_MAX_ATTEMPTS invalid submits,
# and is never stored — only its SHA-256.

# api_client.R supplies the real envelope in the app; bin/cops-setup and
# lifecycle tests source this module standalone — keep the same shape.
if (!exists("cops_error", mode = "function")) {
  cops_error <- function(status, message, detail = NULL, data = NULL) {
    list(ok = FALSE, data = data,
         error = list(status = status, message = message, detail = detail))
  }
}

COPS_SETUP_STATES <- c("UNCONFIGURED", "CONFIGURING", "VALIDATING",
                       "ACTIVATING", "READY", "RECOVERY_REQUIRED")
COPS_SETUP_TOKEN_MAX_ATTEMPTS <- 10L
COPS_SETUP_TOKEN_TTL_DEFAULT  <- 86400L   # +24h

# Forward-flow transitions the wizard may request.  The primitives
# cops_setup_complete() (any -> READY) and cops_setup_reopen()
# (any -> UNCONFIGURED) deliberately bypass this map: reopen is the
# root-only escape hatch and complete() is the terminal write the
# activation path performs once bin/cops-setup-activate exits 0.
COPS_SETUP_FLOW <- list(
  UNCONFIGURED      = c("UNCONFIGURED", "CONFIGURING"),
  CONFIGURING       = c("CONFIGURING", "VALIDATING", "ACTIVATING",
                        "RECOVERY_REQUIRED"),
  VALIDATING        = c("VALIDATING", "CONFIGURING", "ACTIVATING",
                        "RECOVERY_REQUIRED"),
  ACTIVATING        = c("ACTIVATING", "READY", "RECOVERY_REQUIRED"),
  RECOVERY_REQUIRED = c("RECOVERY_REQUIRED", "CONFIGURING", "VALIDATING",
                        "ACTIVATING", "READY"),
  READY             = c("READY", "UNCONFIGURED")
)

cops_setup_state_file <- function() {
  p <- Sys.getenv("COPS_SETUP_STATE_FILE", "")
  if (nzchar(p)) return(p)
  s <- tryCatch(cops_site()$setup_state_file, error = function(e) "")
  if (nzchar(cops_or_dash(s, ""))) return(as.character(s))
  "/var/lib/cops-ops-state/setup.json"
}

#' The derived systemd gate marker.  Lives beside the state file so a
#' fixture-scoped COPS_SETUP_STATE_FILE scopes the marker identically.
cops_setup_flag_file <- function() {
  p <- Sys.getenv("COPS_SETUP_FLAG_FILE", "")
  if (nzchar(p)) return(p)
  file.path(dirname(cops_setup_state_file()), "SETUP_REQUIRED")
}

cops_setup_now <- function() {
  format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

#' Token lifetime in seconds: COPS_SETUP_TOKEN_TTL_SEC env, then site.yml
#' setup_token_ttl_sec, then +24h.  The env/site override exists for
#' tests and unusual deployments, never to weaken a shipped install.
cops_setup_token_ttl <- function() {
  v <- suppressWarnings(as.integer(Sys.getenv("COPS_SETUP_TOKEN_TTL_SEC", "0")))
  if (length(v) && !is.na(v) && is.finite(v) && v > 0L) return(v)
  v <- suppressWarnings(as.integer(
    tryCatch(cops_site()$setup_token_ttl_sec, error = function(e) 0L)))
  if (length(v) && !is.na(v) && is.finite(v) && v > 0L) return(v)
  COPS_SETUP_TOKEN_TTL_DEFAULT
}

cops_setup_parse_ts <- function(x) {
  v <- cops_or_dash(x, "")
  if (!nzchar(v)) return(NA_real_)
  t <- suppressWarnings(as.POSIXct(v, tz = "UTC",
                                 format = "%Y-%m-%dT%H:%M:%SZ"))
  if (is.na(t)) return(NA_real_)
  as.numeric(t)
}

#' Fill schema defaults and migrate a legacy {"complete":bool,...} state
#' in memory.  Legacy complete=TRUE maps to READY, anything else to
#' UNCONFIGURED.  `complete` is kept as a read mirror for callers that
#' still read the legacy key; `state` is authoritative.
cops_setup_normalize <- function(st) {
  if (!is.list(st)) st <- list()
  if (is.null(st$state) || !as.character(st$state)[1L] %in% COPS_SETUP_STATES) {
    st$state <- if (isTRUE(st$complete)) "READY" else "UNCONFIGURED"
  } else {
    st$state <- as.character(st$state)[1L]
  }
  st$complete <- identical(st$state, "READY")
  if (is.null(st$version)) st$version <- 1L
  if (is.null(st$token_attempts) ||
      !is.finite(suppressWarnings(as.numeric(st$token_attempts))))
    st$token_attempts <- 0L
  st$token_attempts <- as.integer(st$token_attempts)
  if (is.null(st$token_locked)) st$token_locked <- FALSE
  st$token_locked <- isTRUE(st$token_locked)
  if (is.null(st$steps) || !is.list(st$steps)) st$steps <- list()
  # The stored hash must be a plain string — a classed openssl 'hash'
  # object passed in by a caller would break toJSON (asJSON has no
  # method for it) and turn a valid write into a silent no-op.
  if (!is.null(st$setup_token_sha256)) {
    h <- suppressWarnings(unclass(as.character(st$setup_token_sha256)))
    st$setup_token_sha256 <-
      if (length(h) == 1L && !is.na(h) && nzchar(h)) tolower(h) else NULL
  }
  st
}

#' TRUE when the raw file predates the versioned schema and must be
#' migrated back on read (missing version or state).
cops_setup_needs_migration <- function(st) {
  is.null(st$version) || is.null(st$state)
}

cops_setup_state <- function() {
  f <- cops_setup_state_file()
  if (!file.exists(f)) {
    # Installed deployment — never triggers the wizard.  state reads as
    # READY so `st$state != "READY"` can never fire on a missing file.
    return(list(version = 1L, state = "READY", complete = TRUE,
                .missing = TRUE, steps = list()))
  }
  st <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                 error = function(e) NULL)
  if (is.null(st)) {
    # Unreadable state: the deployment IS unconfigured (fail toward the
    # wizard) but every write path will surface the same io error.
    return(list(version = 1L, state = "UNCONFIGURED", complete = FALSE,
                    .error = "unreadable", steps = list()))
  }
  migrated <- cops_setup_needs_migration(st)
  st <- cops_setup_normalize(st)
  if (migrated) {
    # Persist the migrated schema once so subsequent reads, the derived
    # SETUP_REQUIRED marker and `cops-setup status` all agree.  A failed
    # write-back (read-only fs) still returns the normalized in-memory
    # state — callers never see the legacy shape.
    tryCatch(cops_setup_write(st), error = function(e) NULL)
  }
  st
}

#' TRUE only when the state file exists AND its state is not READY.
#' Missing file = installed deployment = never required.
cops_setup_required <- function() {
  f <- cops_setup_state_file()
  if (!file.exists(f)) return(FALSE)
  st <- cops_setup_state()
  !isTRUE(st$.missing) && !identical(st$state, "READY")
}

#' Keep /var/lib/cops-ops-state/SETUP_REQUIRED in sync with the state
#' file: present while the file exists and state != READY, removed at
#' READY or when the file is absent.  Best-effort — returns TRUE/FALSE;
#' callers surface FALSE honestly rather than silently drifting.
cops_setup_sync_flag <- function(st = cops_setup_state()) {
  flag <- cops_setup_flag_file()
  need <- file.exists(cops_setup_state_file()) &&
    !identical(toupper(cops_or_dash(st$state, "")), "READY")
  ok <- TRUE
  if (need) {
    if (!file.exists(flag)) {
      dir.create(dirname(flag), showWarnings = FALSE, recursive = TRUE)
      ok <- isTRUE(tryCatch({
        writeLines("SETUP_REQUIRED", flag)
        file.exists(flag)
      }, error = function(e) FALSE))
    }
  } else if (file.exists(flag)) {
    ok <- isTRUE(tryCatch(unlink(flag) == 0L || !file.exists(flag),
                          error = function(e) FALSE))
  }
  invisible(ok)
}

#' Atomic write of the setup state file (0600, tempfile+rename, every
#' result checked).  Internal reader sentinels (".missing", ".error")
#' are never persisted — a written ".missing" would permanently suppress
#' the wizard.  On any failure the prior file is left intact and FALSE
#' is returned — callers must surface the error, never report success
#' without durable state.  SETUP_REQUIRED is synced on every write; a
#' flag failure also fails the write (a stale marker would gate systemd
#' into the wrong boot mode).
cops_setup_write <- function(st) {
  st <- st[!grepl("^\\.", names(st))]
  st <- cops_setup_normalize(st)
  f <- cops_setup_state_file()
  dir.create(dirname(f), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = ".setup.", tmpdir = dirname(f))
  on.exit(unlink(tmp), add = TRUE)
  json <- tryCatch(jsonlite::toJSON(st, auto_unbox = TRUE, pretty = TRUE),
                   error = function(e) NULL)
  if (is.null(json)) {
    tryCatch(cops_setup_sync_flag(st), error = function(e) NULL)
    return(invisible(FALSE))
  }
  wr <- tryCatch({
    writeLines(json, tmp)
    file.exists(tmp)
  }, error = function(e) FALSE)
  if (!isTRUE(wr)) {
    tryCatch(cops_setup_sync_flag(st), error = function(e) NULL)
    return(invisible(FALSE))
  }
  if (!isTRUE(tryCatch(Sys.chmod(tmp, "0600"), error = function(e) FALSE))) {
    tryCatch(cops_setup_sync_flag(st), error = function(e) NULL)
    return(invisible(FALSE))
  }
  if (!isTRUE(tryCatch(file.rename(tmp, f), error = function(e) FALSE))) {
    tryCatch(cops_setup_sync_flag(st), error = function(e) NULL)
    return(invisible(FALSE))
  }
  invisible(isTRUE(tryCatch(cops_setup_sync_flag(st),
                            error = function(e) FALSE)))
}

#' Validated forward transition for the wizard flow.  Returns
#' list(ok=TRUE, state) on success or cops_error() when the move is not
#' in COPS_SETUP_FLOW — the state machine cannot skip ACTIVATING on the
#' way to READY except through cops_setup_complete() after the helper.
cops_setup_transition <- function(to, actor = "setup-wizard",
                                  fields = list()) {
  to <- as.character(to)[1L]
  st <- cops_setup_state()
  if (isTRUE(st$.missing) || !is.null(st$.error)) {
    return(cops_error("io_error", "setup state is missing or unreadable"))
  }
  allowed <- COPS_SETUP_FLOW[[st$state]] %||% character(0)
  if (!to %in% allowed) {
    return(cops_error("invalid_transition", sprintf(
      "setup cannot move %s -> %s", st$state, to)))
  }
  st$state <- to
  st$transitioned_at <- cops_setup_now()
  st$transitioned_by <- actor
  for (k in names(fields)) st[[k]] <- fields[[k]]
  if (!isTRUE(cops_setup_write(st))) {
    return(cops_error("io_error", "cannot persist setup state"))
  }
  list(ok = TRUE, state = to)
}

#' Persist non-secret step progress + prefill values under steps{}.
#' Secrets never land here — callers pass only non-secret fields and mark
#' secret-bearing steps with a marker string (e.g. "stored").
cops_setup_step_save <- function(step_id, fields = list(), done = TRUE) {
  step_id <- cops_or_dash(step_id, "")
  if (!nzchar(step_id)) return(cops_error("invalid_request", "no step id"))
  st <- cops_setup_state()
  if (isTRUE(st$.missing) || !is.null(st$.error)) {
    return(cops_error("io_error", "setup state is missing or unreadable"))
  }
  cur <- st$steps[[step_id]] %||% list()
  for (k in names(fields)) cur[[k]] <- as.character(fields[[k]])
  cur$done <- isTRUE(done)
  cur$saved_at <- cops_setup_now()
  st$steps[[step_id]] <- cur
  if (!isTRUE(cops_setup_write(st))) {
    return(cops_error("io_error", "cannot persist setup progress"))
  }
  list(ok = TRUE)
}

# --- setup token --------------------------------------------------------------

#' Internal: count one INVALID submit against the token and persist the
#' lock once attempts reach the bound.  Only a non-empty wrong token
#' burns an attempt — empty input is a form error, not a guess.
cops_setup_token_attempt <- function(st) {
  if (isTRUE(st$.missing) || !is.null(st$.error)) return(invisible(FALSE))
  st$token_attempts <- as.integer(st$token_attempts %||% 0L) + 1L
  if (st$token_attempts >= COPS_SETUP_TOKEN_MAX_ATTEMPTS) {
    st$token_locked <- TRUE
  }
  tryCatch(cops_setup_write(st), error = function(e) NULL)
  invisible(st$token_locked)
}

#' Full token gate decision for the wizard: checks the stored hash, the
#' +24h expiry, the bounded-attempt lock, and that the deployment still
#' needs setup.  Returns list(ok, code, message) — code is one of
#' "ok", "no_token", "locked", "expired", "mismatch".  INVALID submits
#' (non-empty wrong token) increment token_attempts and lock the token at
#' COPS_SETUP_TOKEN_MAX_ATTEMPTS — locked means run `cops-setup reopen`.
cops_setup_token_check <- function(token) {
  st <- cops_setup_state()
  want <- as.character(st$setup_token_sha256 %||% "")
  if (isTRUE(st$.missing) || !is.null(st$.error) ||
      identical(st$state, "READY") || !nzchar(want)) {
    return(list(ok = FALSE, code = "no_token",
                message = "no active setup token — run cops-setup reopen"))
  }
  if (isTRUE(st$token_locked)) {
    return(list(ok = FALSE, code = "locked",
                message = "setup token locked — run cops-setup reopen"))
  }
  if (!is.character(token) || !nzchar(token)) {
    return(list(ok = FALSE, code = "mismatch",
                message = "enter the one-time setup token"))
  }
  exp <- cops_setup_parse_ts(st$token_expires_at)
  if (is.finite(exp) && as.numeric(Sys.time()) > exp) {
    return(list(ok = FALSE, code = "expired",
                message = "setup token expired — run cops-setup reopen"))
  }
  got <- tryCatch(unclass(as.character(openssl::sha256(charToRaw(token)))),
                  error = function(e) "")
  if (!isTRUE(tolower(got) == tolower(want))) {
    locked <- cops_setup_token_attempt(st)
    return(list(ok = FALSE,
                code = if (isTRUE(locked)) "locked" else "mismatch",
                message = if (isTRUE(locked))
                  "setup token locked — run cops-setup reopen"
                else "invalid setup token"))
  }
  list(ok = TRUE, code = "ok", message = "")
}

#' Verify the operator's setup token against the stored SHA-256.
#' Always hashes; compares unclassed lowercase hex strings.  Refuses when
#' the token is locked, expired, or absent.  Signature kept for the
#' API-side bootstrap authorization (bin/cops-collect
#' auth-setup-bootstrap) and the BMC credential setup path.
cops_setup_token_valid <- function(token) {
  isTRUE(tryCatch(cops_setup_token_check(token)$ok,
                  error = function(e) FALSE))
}

#' Issue a fresh one-time token into an existing or new state list:
#' stores only the SHA-256, sets issue/expiry (+24h), resets attempts and
#' clears the lock.  Returns the token in clear — never stored or logged.
cops_setup_token_issue <- function(st) {
  token <- paste0("cst-", sodium::bin2hex(openssl::rand_bytes(16)))
  now <- Sys.time()
  st$setup_token_sha256 <- unclass(as.character(
    openssl::sha256(charToRaw(token))))
  st$token_issued_at <- format(now, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  st$token_expires_at <- format(now + cops_setup_token_ttl(),
                              "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  st$token_attempts <- 0L
  st$token_locked <- FALSE
  list(st = st, token = token)
}

# --- lifecycle primitives -----------------------------------------------------

#' Mark setup READY — called ONLY after bin/cops-setup-activate exits 0.
#' Burns the setup token so it can never be reused, records completion,
#' and (via cops_setup_write) removes the SETUP_REQUIRED marker.
#' Reopening requires bin/cops-setup reopen (root-only).
cops_setup_complete <- function(actor = "setup") {
  st <- cops_setup_state()
  st$state <- "READY"
  st$completed_at <- cops_setup_now()
  st$completed_by <- actor
  st$setup_token_sha256 <- NULL   # burn the token after use
  st$token_locked <- FALSE
  if (!isTRUE(cops_setup_write(st))) return(FALSE)
  tryCatch(cops_audit_log("setup_complete", actor = actor,
                          result = "ok", email = FALSE),
           error = function(e) NULL)
  TRUE
}

#' Record a failed activation: state -> RECOVERY_REQUIRED with an
#' operator-visible reason.  The wizard may retry from review.
cops_setup_recover <- function(reason, actor = "setup-wizard") {
  reason <- cops_or_dash(reason, "activation failed")
  st <- cops_setup_state()
  if (isTRUE(st$.missing) || !is.null(st$.error)) return(FALSE)
  st$state <- "RECOVERY_REQUIRED"
  st$recovery_reason <- as.character(reason)[1L]
  st$recovery_at <- cops_setup_now()
  ok <- isTRUE(cops_setup_write(st))
  tryCatch(cops_audit_log("setup_recovery_required", actor = actor,
                          result = "error", reason = reason, email = FALSE),
           error = function(e) NULL)
  ok
}

#' Reopen setup mode (root-only maintenance path, bin/cops-setup reopen).
#' Generates a fresh one-time setup token (+24h expiry, attempts reset),
#' stores only its SHA-256, returns the token to the calling operator —
#' never logged or stored.  Re-materializes UNCONFIGURED even on a
#' missing or READY file: it is THE documented escape hatch.
cops_setup_reopen <- function(actor = "") {
  st <- cops_setup_state()
  if (isTRUE(st$.missing) || !is.null(st$.error)) st <- list()
  st$state <- "UNCONFIGURED"
  st$reopened_at <- cops_setup_now()
  st$reopened_by <- actor
  st$recovery_reason <- NULL
  issued <- cops_setup_token_issue(st)
  if (!isTRUE(cops_setup_write(issued$st))) return("")
  tryCatch(cops_audit_log("setup_reopen", actor = actor,
                          result = "ok", email = FALSE),
           error = function(e) NULL)
  issued$token
}
