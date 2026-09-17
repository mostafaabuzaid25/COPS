# R/services/bmc_creds_service.R — protected BMC credential-profile store.
#
# Single implementation backing BOTH the Setup Wizard and
# Config > Infrastructure > BMC Credentials.  The store is the root-only
# JSON file resolved by cops_bmc_creds_path():
#
#   { "profiles": [ {id, username, password, vendor_hint, enabled} ],
#     "node_credentials": { "<asset/hostname>": "<profile_id>" } }
#
# Security contract:
#   - passwords are WRITE-ONLY: list/describe paths never return them
#   - writes are atomic (tempfile + rename in the same directory)
#   - the file is created/kept at mode 0600; a non-root-owned store is
#     reported but never silently "fixed"
#   - every mutation emits an audit event; secret content is never logged
#   - Shiny calls these service functions — it never edits the file itself
#
# The TEST action is strictly read-only (allowlisted `chassis power status`
# through cops_oob_exec) and reports Reachable / Authentication failed /
# Unreachable / Timeout without exposing the password.

#' Resolve the credential store path (site config -> env -> default).
cops_bmc_creds_path <- function() {
  p <- tryCatch(cops_site()$bmc_creds_file, error = function(e) "")
  if (nzchar(cops_or_dash(p, ""))) return(as.character(p))
  Sys.getenv("COPS_BMC_CREDS_FILE",
             Sys.getenv("COPS_BMC_CREDS", "/etc/cops-hpc/bmc_creds.json"))
}

#' Raw store read — INTERNAL ONLY.  Callers outside this service must never
#' see profile `password` values; use cops_bmc_creds_list() for display.
.cops_bmc_creds_read <- function(path = cops_bmc_creds_path()) {
  if (!file.exists(path)) {
    return(list(profiles = list(), node_credentials = list()))
  }
  cfg <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
                  error = function(e) NULL)
  if (is.null(cfg)) {
    return(list(profiles = list(), node_credentials = list(),
                .error = "credential store is unreadable"))
  }
  list(profiles = cfg$profiles %||% list(),
       node_credentials = cfg$node_credentials %||% list(),
       username = cfg$username %||% "",
       password = cfg$password %||% "")
}

#' Atomic write of the store — tempfile in the same directory, mode 0600,
#' rename into place.  Fails closed on any write error.
.cops_bmc_creds_write <- function(store, path = cops_bmc_creds_path()) {
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = ".bmc_creds.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  json <- jsonlite::toJSON(store, auto_unbox = TRUE, pretty = TRUE)
  writeLines(json, tmp)
  if (!isTRUE(tryCatch(Sys.chmod(tmp, mode = "0600"), error = function(e) FALSE))) {
    return(cops_error("io_error", "cannot set 0600 on credential store"))
  }
  if (!file.rename(tmp, path)) {
    return(cops_error("io_error", "cannot atomically replace credential store"))
  }
  list(ok = TRUE)
}

#' Authorization: the bmc.creds.manage permission OR — ONLY while the
#' deployment is in first-run setup mode — a valid one-time setup token
#' (the same credential that unlocks the setup wizard).  The token path is
#' dead the moment setup completes: cops_setup_required() flips FALSE and
#' the token hash is burned by cops_setup_complete().
.cops_bmc_creds_authorized <- function(actor, setup_token = NULL) {
  if (isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$bmc.creds.manage),
                     error = function(e) FALSE))) return(TRUE)
  if (is.character(setup_token) && nzchar(setup_token) &&
      exists("cops_setup_required", mode = "function") &&
      isTRUE(tryCatch(cops_setup_required(), error = function(e) FALSE))) {
    return(isTRUE(tryCatch(cops_setup_token_valid(setup_token),
                           error = function(e) FALSE)))
  }
  FALSE
}

.cops_bmc_creds_deny <- function(actor, op) {
  tryCatch(cops_audit_log(sprintf("bmc_creds_%s", op), actor = actor,
                          result = "denied", reason = "bmc.creds.manage required",
                          email = FALSE),
           error = function(e) NULL)
  cops_error("permission_denied", "Permission denied: bmc.creds.manage")
}

.cops_bmc_creds_audit <- function(actor, op, target, result) {
  tryCatch(cops_audit_log(sprintf("bmc_creds_%s", op), actor = actor,
                          target = target, result = result, email = FALSE),
           error = function(e) NULL)
}

#' List profiles and bindings for display — NEVER includes passwords.
#' Each profile reports configured = TRUE when a password is stored.
cops_bmc_creds_list <- function(actor = "", setup_token = NULL) {
  if (!.cops_bmc_creds_authorized(actor, setup_token)) {
    return(.cops_bmc_creds_deny(actor, "list"))
  }
  path <- cops_bmc_creds_path()
  store <- .cops_bmc_creds_read(path)
  if (!is.null(store$.error)) return(cops_error("io_error", store$.error))
  info <- file.info(path)
  profiles <- lapply(store$profiles, function(p) {
    list(id = as.character(p$id %||% ""),
         username = as.character(p$username %||% ""),
         configured = nzchar(as.character(p$password %||% "")),
         vendor_hint = as.character(p$vendor_hint %||% p$vendor %||% ""),
         enabled = !identical(p$enabled, FALSE))
  })
  bindings <- lapply(store$node_credentials, as.character)
  list(ok = TRUE, data = list(
    path = path,
    owner = cops_or_dash(info$uname, "unknown"),
    mode = if (is.null(info$mode)) "" else sprintf("%o", info$mode %% 512),
    profiles = profiles,
    node_credentials = bindings))
}

#' Create or update a credential profile.  `password` semantics:
#'   NULL/""   -> preserve the existing secret on update; error on create
#'   non-empty -> replace the stored secret
#' Returns the profile descriptor WITHOUT the password.
cops_bmc_creds_upsert <- function(actor, id, username, password = NULL,
                                  vendor_hint = "", enabled = TRUE,
                                  path = cops_bmc_creds_path(),
                                  setup_token = NULL) {
  if (!.cops_bmc_creds_authorized(actor, setup_token)) {
    return(.cops_bmc_creds_deny(actor, "upsert"))
  }
  id <- trimws(as.character(id)[1L] %||% "")
  username <- trimws(as.character(username)[1L] %||% "")
  if (!grepl("^[A-Za-z0-9._-]{1,64}$", id)) {
    return(cops_error("invalid_request",
                      "Profile id must be 1-64 chars of [A-Za-z0-9._-]"))
  }
  if (!grepl("^[A-Za-z0-9._ -]{1,32}$", username)) {
    return(cops_error("invalid_request",
                      "Username is not a safe BMC account name"))
  }
  store <- .cops_bmc_creds_read(path)
  if (!is.null(store$.error)) return(cops_error("io_error", store$.error))

  profiles <- store$profiles
  idx <- which(vapply(profiles, function(p)
    identical(as.character(p$id %||% ""), id), logical(1)))
  existing <- if (length(idx)) profiles[[idx[1]]] else NULL
  is_new <- is.null(existing)

  secret <- if (is.null(password)) NULL else as.character(password)[1L]
  if (!nzchar(cops_or_dash(secret, ""))) {
    if (is_new) {
      return(cops_error("invalid_request",
                        "A password is required when creating a profile"))
    }
    secret <- as.character(existing$password %||% "")  # preserve existing
  }
  rec <- list(id = id, username = username, password = secret,
              vendor_hint = as.character(vendor_hint)[1L] %||% "",
              enabled = isTRUE(enabled))
  if (is_new) profiles[[length(profiles) + 1L]] <- rec else
    profiles[[idx[1]]] <- rec
  store$profiles <- profiles

  wr <- .cops_bmc_creds_write(store, path)
  if (!isTRUE(wr$ok)) {
    .cops_bmc_creds_audit(actor, "upsert", id, "error")
    return(wr)
  }
  .cops_bmc_creds_audit(actor, if (is_new) "create" else "update", id, "ok")
  list(ok = TRUE, data = list(id = id, username = username,
                              configured = TRUE,
                              vendor_hint = rec$vendor_hint,
                              enabled = rec$enabled,
                              created = is_new))
}

#' Remove a profile and every asset binding that references it.
cops_bmc_creds_remove <- function(actor, id, path = cops_bmc_creds_path(),
                                    setup_token = NULL) {
  if (!.cops_bmc_creds_authorized(actor, setup_token)) {
    return(.cops_bmc_creds_deny(actor, "remove"))
  }
  id <- trimws(as.character(id)[1L] %||% "")
  store <- .cops_bmc_creds_read(path)
  if (!is.null(store$.error)) return(cops_error("io_error", store$.error))
  keep <- vapply(store$profiles, function(p)
    !identical(as.character(p$id %||% ""), id), logical(1))
  if (all(keep)) {
    return(cops_error("not_found", sprintf("profile '%s' not found", id)))
  }
  store$profiles <- store$profiles[keep]
  bound <- names(store$node_credentials)[
    vapply(store$node_credentials, function(v) identical(as.character(v), id),
           logical(1))]
  for (k in bound) store$node_credentials[[k]] <- NULL
  wr <- .cops_bmc_creds_write(store, path)
  if (!isTRUE(wr$ok)) {
    .cops_bmc_creds_audit(actor, "remove", id, "error")
    return(wr)
  }
  .cops_bmc_creds_audit(actor, "remove", id, "ok")
  list(ok = TRUE, data = list(id = id, unbound = bound))
}

#' Bind an asset/hostname to a credential profile (or unbind with
#' profile_id = "").  The asset key is stored exactly as supplied —
#' resolution against aliases happens at lookup time.
cops_bmc_creds_bind <- function(actor, asset, profile_id,
                                path = cops_bmc_creds_path(),
                                setup_token = NULL) {
  if (!.cops_bmc_creds_authorized(actor, setup_token)) {
    return(.cops_bmc_creds_deny(actor, "bind"))
  }
  asset <- trimws(as.character(asset)[1L] %||% "")
  profile_id <- trimws(as.character(profile_id)[1L] %||% "")
  if (!grepl("^[A-Za-z0-9._-]{1,128}$", asset)) {
    return(cops_error("invalid_request", "Invalid asset name"))
  }
  store <- .cops_bmc_creds_read(path)
  if (!is.null(store$.error)) return(cops_error("io_error", store$.error))
  if (nzchar(profile_id)) {
    known <- vapply(store$profiles, function(p)
      identical(as.character(p$id %||% ""), profile_id), logical(1))
    if (!any(known)) {
      return(cops_error("not_found",
                        sprintf("profile '%s' not found", profile_id)))
    }
    store$node_credentials[[asset]] <- profile_id
  } else {
    store$node_credentials[[asset]] <- NULL
  }
  wr <- .cops_bmc_creds_write(store, path)
  if (!isTRUE(wr$ok)) {
    .cops_bmc_creds_audit(actor, "bind", asset, "error")
    return(wr)
  }
  .cops_bmc_creds_audit(actor, "bind", asset, "ok")
  list(ok = TRUE, data = list(asset = asset,
                              profile = if (nzchar(profile_id)) profile_id else NULL))
}

#' READ-ONLY credential test: runs the allowlisted `chassis power status`
#' through the LANplus execution boundary.  Never mutates BMC state and
#' never returns the password.  Status vocabulary: reachable |
#' authentication_failed | unreachable | timeout | unavailable.
cops_bmc_creds_test <- function(actor, asset, runner = NULL,
                                timeout = 20, setup_token = NULL) {
  if (!.cops_bmc_creds_authorized(actor, setup_token)) {
    return(.cops_bmc_creds_deny(actor, "test"))
  }
  ep <- cops_oob_endpoint(asset)
  if (!isTRUE(ep$ok)) {
    .cops_bmc_creds_audit(actor, "test", asset, ep$error_code)
    return(list(ok = TRUE, data = list(
      status = "unavailable",
      detail = cops_or_dash(ep$message, "no verified BMC endpoint"))))
  }
  if (!isTRUE(ep$cred$ok)) {
    .cops_bmc_creds_audit(actor, "test", asset, "credential_missing")
    return(list(ok = TRUE, data = list(
      status = "unavailable",
      detail = cops_or_dash(ep$cred$message, "no credential profile bound"))))
  }
  res <- cops_oob_exec(ep, "power.status", timeout = timeout, runner = runner)
  status <- if (isTRUE(res$ok)) "reachable" else switch(
    cops_or_dash(res$error_code, "ipmi_command_failed"),
    lanplus_authentication_failed = "authentication_failed",
    lanplus_unreachable = "unreachable",
    operation_timeout = "timeout",
    "unavailable")
  .cops_bmc_creds_audit(actor, "test", asset, status)
  list(ok = TRUE, data = list(status = status,
                              bmc = ep$bmc_ip,
                              profile = cops_or_dash(ep$cred$profile, ""),
                              detail = if (isTRUE(res$ok))
                                "chassis power status succeeded"
                                else cops_or_dash(res$message, res$error_code)))
}
