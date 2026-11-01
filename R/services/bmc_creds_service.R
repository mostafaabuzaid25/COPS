# R/services/bmc_creds_service.R — protected BMC credential-profile store.
#
# Single implementation backing BOTH the Setup Wizard and
# Config > Infrastructure > BMC Credentials.  The store is the root-only
# JSON file resolved by cops_bmc_creds_path():
#
#   { "profiles": [ {id, username, password, vendor_hint, enabled,
#                    vnc: {enabled, port, password}} ],
#     "node_credentials": { "<asset/hostname>": "<profile_id>" } }
#
# The BMC/IPMI password and the VNC password are DISTINCT secrets: the BMC
# credential drives the FreeIPMI control plane (Power/SEL/SOL); the VNC
# credential is consumed only by the VNC console launcher.  Both are
# write-only and never leave this store except into the server-side
# process that needs them — never to the browser, API, logs, or audit.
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
  # Resolve the real target before staging the tempfile: an atomic
  # file.rename() onto a symlinked path replaces the LINK, silently
  # forking the store away from shared (NFS-backed) state.
  if (file.exists(path)) {
    resolved <- tryCatch(normalizePath(path, mustWork = FALSE),
                         error = function(e) path)
    if (nzchar(cops_or_dash(resolved, ""))) path <- resolved
  } else {
    rdir <- tryCatch(normalizePath(dirname(path), mustWork = FALSE),
                     error = function(e) dirname(path))
    if (nzchar(cops_or_dash(rdir, ""))) path <- file.path(rdir, basename(path))
  }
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

#' Normalize a stored profile's vnc block — always returns the descriptor
#' list(enabled, port, password_configured) and NEVER the secret itself.
cops_bmc_profile_vnc <- function(p) {
  v <- p$vnc %||% list()
  port <- suppressWarnings(as.integer(as.character(v$port %||% "")[1L]))
  list(enabled = isTRUE(v$enabled),
       port = if (is.na(port) || port < 1L || port > 65535L) NULL else port,
       password_configured = nzchar(as.character(v$password %||% "")))
}

#' List profiles and bindings for display — NEVER includes passwords.
#' Each profile reports configured = TRUE when a password is stored; the
#' vnc block reports enabled/port/password_configured — never the VNC
#' secret itself.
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
         enabled = !identical(p$enabled, FALSE),
         vnc = cops_bmc_profile_vnc(p))
  })
  bindings <- lapply(store$node_credentials, as.character)
  list(ok = TRUE, data = list(
    path = path,
    owner = cops_or_dash(info$uname, "unknown"),
    mode = if (is.null(info$mode)) "" else sprintf("%o", info$mode %% 512),
    profiles = profiles,
    node_credentials = bindings))
}

#' Documented site default VNC port — the BMC Credentials form pre-fills
#' it; a stored profile always carries an explicit port.
cops_bmc_vnc_default_port <- function() {
  v <- suppressWarnings(as.integer(tryCatch(
    cops_site()$vnc_default_port, error = function(e) NULL)[1L] %||% NA))
  if (is.na(v) || v < 1L || v > 65535L) 5901L else v
}

#' Validate a VNC port value: integer 1-65535.  NULL/blank -> NULL (preserve
#' on update / site default on create); a NON-EMPTY invalid value ->
#' NA_integer_ so the caller rejects it rather than silently defaulting.
.cops_bmc_vnc_port <- function(port) {
  raw <- as.character(port)[1L]
  if (is.null(raw) || is.na(raw) || !nzchar(trimws(raw))) return(NULL)
  p <- suppressWarnings(as.integer(trimws(raw)))
  if (is.na(p) || p < 1L || p > 65535L) return(NA_integer_)
  p
}

#' Create or update a credential profile.  `password` semantics:
#'   NULL/""   -> preserve the existing secret on update; error on create
#'   non-empty -> replace the stored secret
#' VNC block semantics (the VNC secret is independent of the BMC password):
#'   vnc_enabled  NULL -> preserve on update / FALSE on create
#'   vnc_port     NULL/"" -> preserve on update / site default on create
#'   vnc_password NULL/"" -> preserve on update; blank never clears
#'   A vnc block is stored whenever any vnc_* field is supplied or the
#'   profile already carries one; disabling VNC preserves the secret.
#' Returns the profile descriptor WITHOUT any secret.
cops_bmc_creds_upsert <- function(actor, id, username, password = NULL,
                                  vendor_hint = "", enabled = TRUE,
                                  vnc_enabled = NULL, vnc_port = NULL,
                                  vnc_password = NULL,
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

  # --- VNC block -------------------------------------------------------------
  old_vnc <- existing$vnc %||% list()
  vnc_supplied <- !is.null(vnc_enabled) || !is.null(vnc_port) ||
    !is.null(vnc_password) || !is.null(existing$vnc)
  vnc_rec <- NULL
  if (isTRUE(vnc_supplied)) {
    v_enabled <- if (is.null(vnc_enabled)) isTRUE(old_vnc$enabled)
                 else isTRUE(vnc_enabled)
    v_port <- .cops_bmc_vnc_port(vnc_port)
    if (identical(v_port, NA_integer_)) {
      return(cops_error("invalid_request",
                        "VNC port must be an integer between 1 and 65535"))
    }
    if (is.null(v_port)) {
      old_port <- suppressWarnings(
        as.integer(as.character(old_vnc$port %||% "")[1L] %||% NA))
      v_port <- if (!is.na(old_port) && old_port >= 1L && old_port <= 65535L)
        old_port else cops_bmc_vnc_default_port()
    }
    v_pass <- if (is.null(vnc_password)) NULL else as.character(vnc_password)[1L]
    if (!nzchar(cops_or_dash(v_pass, ""))) {
      # Blank on edit preserves the stored VNC secret; it is never cleared
      # implicitly — removing the profile removes the secret.
      v_pass <- as.character(old_vnc$password %||% "")
    }
    vnc_rec <- list(enabled = v_enabled, port = v_port,
                    password = cops_or_dash(v_pass, ""))
  }

  rec <- list(id = id, username = username, password = secret,
              vendor_hint = as.character(vendor_hint)[1L] %||% "",
              enabled = isTRUE(enabled))
  if (!is.null(vnc_rec)) rec$vnc <- vnc_rec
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
                              vnc = cops_bmc_profile_vnc(rec),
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

#' Bulk-bind every fleet asset whose inventory name or alias contains
#' `match` (case-insensitive substring) to one profile — a single store
#' write, not N calls.  `match` is required; an empty pattern would bind
#' the entire fleet and that must never happen by accident.
cops_bmc_creds_bind_all <- function(actor, profile_id, match,
                                    path = cops_bmc_creds_path(),
                                    setup_token = NULL) {
  if (!.cops_bmc_creds_authorized(actor, setup_token)) {
    return(.cops_bmc_creds_deny(actor, "bind_all"))
  }
  match <- trimws(as.character(match)[1L] %||% "")
  profile_id <- trimws(as.character(profile_id)[1L] %||% "")
  if (!nzchar(match) || nchar(match) < 2L) {
    return(cops_error("invalid_request",
                      "A match pattern of at least 2 characters is required"))
  }
  if (!nzchar(profile_id)) {
    return(cops_error("invalid_request",
                      "A credential profile is required for bind-all"))
  }
  store <- .cops_bmc_creds_read(path)
  if (!is.null(store$.error)) return(cops_error("io_error", store$.error))
  known <- vapply(store$profiles, function(p)
    identical(as.character(p$id %||% ""), profile_id), logical(1))
  if (!any(known)) {
    return(cops_error("not_found",
                      sprintf("profile '%s' not found", profile_id)))
  }
  # Fleet name universe: registry inventory names + aliases.  A backend
  # failure fails closed — binding to a wrong/expanded set is worse than
  # binding nothing.
  names <- tryCatch({
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con), add = TRUE)
    assets <- cops_registry_query(
      con, "SELECT DISTINCT inventory_name FROM assets
            WHERE inventory_name IS NOT NULL AND inventory_name != ''")
    als <- cops_registry_query(con, "SELECT DISTINCT alias FROM aliases")
    unique(c(as.character(assets$inventory_name),
             as.character(als$alias)))
  }, error = function(e) NULL)
  if (is.null(names)) {
    return(cops_error("io_error", "could not enumerate fleet assets"))
  }
  hit <- sort(unique(names[
    grepl(tolower(match), tolower(names), fixed = TRUE)]))
  if (!length(hit)) {
    return(cops_error("not_found",
                      sprintf("no fleet assets match '%s'", match)))
  }
  for (a in hit) store$node_credentials[[a]] <- profile_id
  wr <- .cops_bmc_creds_write(store, path)
  if (!isTRUE(wr$ok)) {
    .cops_bmc_creds_audit(actor, "bind_all", match, "error")
    return(wr)
  }
  .cops_bmc_creds_audit(actor, "bind_all", match, "ok")
  list(ok = TRUE, data = list(profile = profile_id, match = match,
                              bound = hit, count = length(hit)))
}

#' READ-ONLY credential test: runs the allowlisted `chassis power status`
#' through the FreeIPMI execution boundary.  Never mutates BMC state and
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
  # Verification is a non-mutating BMC identity request (bmc-info) — it
  # proves reachability + authentication without touching chassis state.
  res <- cops_oob_exec(ep, "bmc.info", timeout = timeout, runner = runner)
  status <- if (isTRUE(res$ok)) "reachable" else switch(
    cops_or_dash(res$error_code, "unknown_failure"),
    # normalized out-of-band failure taxonomy
    authentication_failed = "authentication_failed",
    insufficient_privilege = "authentication_failed",
    unsupported_cipher_suite = "unreachable",
    ipmi_2_0_unavailable = "unreachable",
    bmc_not_mapped = "unavailable",
    credential_missing = "unavailable",
    unreachable = "unreachable",
    connection_timeout = "timeout",
    bmc_busy = "timeout",
    # legacy aliases retained while the UI migrates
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

#' READ-ONLY VNC endpoint test: TCP connect to <verified BMC>:<configured
#' VNC port> and read the RFB server banner — a password is NEVER sent and
#' keyboard/mouse input is NEVER emitted.  Status vocabulary:
#' reachable | refused | timeout | protocol_unsupported |
#' vnc_not_configured | unavailable.  Injectable `connect` for tests.
cops_bmc_creds_test_vnc <- function(actor, asset, timeout = 5,
                                    connect = NULL, setup_token = NULL) {
  if (!.cops_bmc_creds_authorized(actor, setup_token)) {
    return(.cops_bmc_creds_deny(actor, "test_vnc"))
  }
  ep <- cops_oob_endpoint(asset)
  if (!isTRUE(ep$ok)) {
    .cops_bmc_creds_audit(actor, "test_vnc", asset,
                          cops_or_dash(ep$error_code, "unavailable"))
    return(list(ok = TRUE, data = list(
      status = "unavailable",
      detail = cops_or_dash(ep$message, "no verified BMC endpoint"))))
  }
  if (!exists("cops_oob_vnc_lookup", mode = "function")) {
    return(list(ok = TRUE, data = list(status = "vnc_not_configured",
                                       detail = "VNC is not configured")))
  }
  vnc <- cops_oob_vnc_lookup(asset)
  if (!isTRUE(vnc$ok) || !isTRUE(vnc$enabled)) {
    .cops_bmc_creds_audit(actor, "test_vnc", asset, "vnc_not_configured")
    return(list(ok = TRUE, data = list(
      status = "vnc_not_configured",
      detail = cops_or_dash(vnc$message, "VNC is not configured"))))
  }
  port <- suppressWarnings(as.integer(vnc$port))
  if (is.na(port) || port < 1L || port > 65535L) {
    .cops_bmc_creds_audit(actor, "test_vnc", asset, "vnc_not_configured")
    return(list(ok = TRUE, data = list(
      status = "vnc_not_configured", detail = "VNC port is not configured")))
  }
  if (is.null(connect)) {
    connect <- function(host, port, timeout) {
      con <- tryCatch(
        socketConnection(host = host, port = port, blocking = TRUE,
                         open = "rb", timeout = timeout),
        error = function(e) e)
      if (inherits(con, "error")) return(con)
      on.exit(close(con), add = TRUE)
      banner <- tryCatch(readBin(con, "raw", n = 12L),
                         error = function(e) raw(0))
      list(banner = banner)
    }
  }
  res <- tryCatch(connect(ep$bmc_ip, port, timeout), error = function(e) e)
  if (inherits(res, "error")) {
    msg <- tolower(conditionMessage(res))
    status <- if (grepl("refused", msg)) "refused"
      else if (grepl("timed? ?out|timeout", msg)) "timeout"
      else "unavailable"
    .cops_bmc_creds_audit(actor, "test_vnc", asset, status)
    return(list(ok = TRUE, data = list(
      status = status, bmc = ep$bmc_ip, port = port,
      detail = cops_or_dash(conditionMessage(res), "VNC endpoint test failed"))))
  }
  banner <- tryCatch(rawToChar(res$banner %||% raw(0)), error = function(e) "")
  status <- if (grepl("^RFB ", banner)) "reachable" else "protocol_unsupported"
  .cops_bmc_creds_audit(actor, "test_vnc", asset, status)
  list(ok = TRUE, data = list(
    status = status, bmc = ep$bmc_ip, port = port,
    detail = if (identical(status, "reachable"))
      sprintf("RFB handshake banner received (%s)", trimws(banner))
      else "endpoint answered but did not present an RFB handshake"))
}
