# R/setup_state.R — first-run setup state (no Shiny dependencies).
#
# The setup state file marks a deployment that bin/cops-first-install has
# scaffolded but the operator has not yet configured through the setup
# wizard.  It lives outside the app config (default
# /var/lib/cops-ops-state/setup.json, overridable by site.yml
# setup_state_file or COPS_SETUP_STATE_FILE) and carries ONLY a SHA-256 of
# the one-time setup token — never the token itself.
#
# A MISSING file means an installed deployment and never triggers the
# wizard; only an explicit "complete": false entry does.  Completion is
# one-way — reopening requires the root-only bin/cops-setup tool.

cops_setup_state_file <- function() {
  p <- Sys.getenv("COPS_SETUP_STATE_FILE", "")
  if (nzchar(p)) return(p)
  s <- tryCatch(cops_site()$setup_state_file, error = function(e) "")
  if (nzchar(cops_or_dash(s, ""))) return(as.character(s))
  "/var/lib/cops-ops-state/setup.json"
}

cops_setup_state <- function() {
  f <- cops_setup_state_file()
  if (!file.exists(f)) return(list(complete = TRUE, .missing = TRUE))
  st <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                 error = function(e) NULL)
  if (is.null(st)) return(list(complete = FALSE, .error = "unreadable"))
  st
}

#' TRUE only when the state file explicitly marks setup incomplete.
cops_setup_required <- function() {
  st <- cops_setup_state()
  !isTRUE(st$complete) && !isTRUE(st$.missing)
}

#' Verify the operator's setup token against the stored SHA-256.
#' Always hashes; compares unclassed lowercase hex strings.
cops_setup_token_valid <- function(token) {
  st <- cops_setup_state()
  want <- as.character(st$setup_token_sha256 %||% "")
  if (!nzchar(want) || !is.character(token) || !nzchar(token)) return(FALSE)
  got <- tryCatch(unclass(as.character(openssl::sha256(charToRaw(token)))),
                  error = function(e) "")
  isTRUE(tolower(got) == tolower(want))
}

#' Atomic write of the setup state file (0600, tempfile+rename).
#' Internal reader sentinels (".missing", ".error") are never persisted —
#' a written ".missing" would permanently suppress the wizard.
cops_setup_write <- function(st) {
  st <- st[!grepl("^\\.", names(st))]
  f <- cops_setup_state_file()
  dir.create(dirname(f), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = ".setup.", tmpdir = dirname(f))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(jsonlite::toJSON(st, auto_unbox = TRUE, pretty = TRUE), tmp)
  Sys.chmod(tmp, "0600")
  file.rename(tmp, f)
  invisible(TRUE)
}

#' Mark setup complete — one-way; burns the setup token so it can never be
#' reused.  Reopening requires bin/cops-setup reopen (root-only).
cops_setup_complete <- function(actor = "setup") {
  f <- cops_setup_state_file()
  st <- cops_setup_state()
  st$complete <- TRUE
  st$completed_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  st$completed_by <- actor
  st$setup_token_sha256 <- NULL   # burn the token after use
  cops_setup_write(st)
  tryCatch(cops_audit_log("setup_complete", actor = actor,
                          result = "ok", email = FALSE),
           error = function(e) NULL)
  TRUE
}

#' Reopen setup mode (root-only maintenance path, bin/cops-setup reopen).
#' Generates a fresh one-time setup token, stores only its SHA-256, and
#' returns the token to the calling operator — never logged or stored.
cops_setup_reopen <- function(actor = "") {
  st <- cops_setup_state()
  st$complete <- FALSE
  st$reopened_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  st$reopened_by <- actor
  token <- paste0("cst-", sodium::bin2hex(openssl::rand_bytes(16)))
  st$setup_token_sha256 <- unclass(as.character(
    openssl::sha256(charToRaw(token))))
  cops_setup_write(st)
  tryCatch(cops_audit_log("setup_reopen", actor = actor,
                          result = "ok", email = FALSE),
           error = function(e) NULL)
  token
}
