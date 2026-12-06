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
  # Unrecognized top-level keys (e.g. a file-level `vnc` default block)
  # pass through untouched — a read-modify-write must never erase them.
  # c(cfg, list(...)) is NOT used to fill defaults: duplicated names
  # re-serialize as `name.N` under toJSON (make.unique), growing the
  # file by one full generation per write.  Strip any `.N` duplicate
  # keys produced by that older pattern and fill only missing keys.
  cfg[grepl("^(profiles|node_credentials|username|password)\\.[0-9]+$",
            names(cfg))] <- NULL
  cfg$profiles <- cfg$profiles %||% list()
  cfg$node_credentials <- cfg$node_credentials %||% list()
  cfg$username <- cfg$username %||% ""
  cfg$password <- cfg$password %||% ""
  cfg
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
  # node_credentials records: agent-provisioned entries are lists
  # {username, password, slot, ...}; legacy entries are profile-id
  # strings — surfaced separately so the migration state is visible.
  accounts <- list()
  legacy <- list()
  for (nm in names(store$node_credentials %||% list())) {
    v <- store$node_credentials[[nm]]
    if (is.list(v)) {
      accounts[[nm]] <- list(
        host = nm,
        username = as.character(v$username %||% ""),
        configured = nzchar(as.character(v$password %||% "")),
        source = as.character(v$source %||% "agent_provisioned"),
        slot = v$slot %||% NA,
        channel = v$channel %||% NA,
        provisioned_at = as.character(v$provisioned_at %||% ""),
        updated_at = as.character(v$updated_at %||% ""),
        vnc = if (is.list(v$vnc)) list(
          enabled = isTRUE(v$vnc$enabled),
          port = v$vnc$port %||% NA) else NULL)
    } else {
      legacy[[nm]] <- as.character(v)
    }
  }
  # Legacy profile catalog — read-only view; the profile mechanism is
  # retired and entries disappear as nodes land on the provisioned lane.
  profiles <- lapply(store$profiles, function(p) {
    list(id = as.character(p$id %||% ""),
         username = as.character(p$username %||% ""),
         configured = nzchar(as.character(p$password %||% "")),
         enabled = !identical(p$enabled, FALSE),
         vnc = cops_bmc_profile_vnc(p))
  })
  # Agent-reported provisioning status — the honest-negative lane:
  # nodes whose in-band provisioning FAILED (with the agent's reason
  # code) or succeeded before their credential was acknowledged.  Never
  # carries secret material.
  provision_status <- lapply(names(store$node_provision %||% list()),
    function(nm) {
      v <- store$node_provision[[nm]]
      list(host = nm,
           state = as.character(v$state %||% ""),
           reason = as.character(v$reason %||% ""),
           detail = as.character(v$detail %||% ""),
           attempted_at = as.character(v$attempted_at %||% ""),
           updated_at = as.character(v$updated_at %||% ""))
    })
  list(ok = TRUE, data = list(
    path = path,
    owner = cops_or_dash(info$uname, "unknown"),
    mode = if (is.null(info$mode)) "" else sprintf("%o", info$mode %% 512),
    accounts = unname(accounts),
    legacy_bindings = legacy,
    provision_status = unname(provision_status),
    profiles = profiles))
}

#' Store an agent-provisioned BMC account.  The agent creates the `cops`
#' user in-band (ipmi-config over /dev/ipmi*) and reports the generated
#' password inside its mTLS heartbeat; this write is the mgmt-side sink.
#'
#' node_credentials[<hostname>] := list(username, password, source,
#'   slot, channel, provisioned_at, updated_at) — a direct per-node
#'   credential record, no profile indirection.  Dedup: an identical
#'   incoming record is a no-op (heartbeats re-send the account every
#'   beat; the file is only touched on real change).
#'
#' Returns TRUE when the record was (or already is) stored; FALSE on a
#' write failure — callers log, never reject the heartbeat itself.
cops_bmc_creds_store_agent <- function(hostname, account,
                                      path = cops_bmc_creds_path()) {
  host <- as.character(hostname %||% "")[1L]
  user <- as.character(account$username %||% "")[1L]
  pass <- as.character(account$password %||% "")[1L]
  if (is.na(host) || is.na(user) || is.na(pass) ||
      !nzchar(host) || !nzchar(pass) || nchar(pass) > 64L) return(FALSE)
  if (!grepl("^[A-Za-z0-9._ -]{1,32}$", user) ||
      !grepl("^[A-Za-z0-9._-]{1,253}$", host)) return(FALSE)
  store <- .cops_bmc_creds_read(path)
  if (!is.null(store$.error)) return(FALSE)
  cur <- store$node_credentials[[host]]
  want <- list(username = user, password = pass,
               source = "agent_provisioned",
               # Credential-bound ack token — echoed verbatim to the
               # store and returned in bmc_account_stored so the agent
               # only stops re-sending when the record holding THIS
               # secret is the one that landed.
               account_id = as.character(account$account_id %||% ""),
               slot = suppressWarnings(as.integer(account$slot %||% NA)),
               channel = suppressWarnings(as.integer(account$channel %||% NA)),
               provisioned_at = as.character(account$provisioned_at %||% ""),
               updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ",
                                   tz = "UTC"))
  # Agent-provisioned VNC lane — the account record may carry a `vnc`
  # block from the in-band racadm provisioning step.  Sanitized the same
  # way an operator profile's block is; a beat that reports no vnc
  # preserves the stored block (the agent only drops it on a real
  # rotation, which arrives as a full record anyway).
  want$vnc <- .cops_bmc_vnc_sanitize(account$vnc)
  if (is.null(want$vnc) && is.list(cur) && is.list(cur$vnc))
    want$vnc <- cur$vnc
  # A legacy profile-id binding being superseded is preserved on the
  # record — the profile catalog stays in the store, so a failed
  # provisioned credential can be re-pointed by hand, and the lookup
  # falls back to it when the record's own secret is unusable.
  if (is.character(cur) && nzchar(cur)) want$superseded_profile <- cur
  if (is.list(cur) && is.null(want$superseded_profile) &&
      nzchar(cops_or_dash(cur$superseded_profile, "")))
    want$superseded_profile <- as.character(cur$superseded_profile)
  # Dedup covers account_id too: a record stored before the field
  # existed (id "") is rewritten so the ack token lands — otherwise the
  # agent would keep re-sending on every beat forever.
  if (is.list(cur) && identical(cur$username, want$username) &&
      identical(cur$password, want$password) &&
      identical(cops_or_dash(cur$account_id, ""),
                cops_or_dash(want$account_id, "")) &&
      identical(cur$vnc %||% NULL, want$vnc %||% NULL)) return(TRUE)
  store$node_credentials[[host]] <- want
  # A landed credential supersedes any recorded provisioning failure —
  # the node healed (driver loaded, slot freed); keeping the stale
  # negative would misreport the lane as broken.
  store$node_provision[[host]] <- NULL
  ok <- isTRUE(.cops_bmc_creds_write(store, path)$ok)
  if (ok && exists("cops_audit_log", mode = "function")) {
    # The file's own contract: every mutation emits an audit event —
    # deduped re-reports skip this; only real changes are recorded and
    # the secret is never logged.
    vnc_tag <- if (is.list(want$vnc)) {
      if (isTRUE(want$vnc$enabled)) "+vnc"
      else sprintf("+vnc-unprovisioned(%s)",
                   cops_or_dash(want$vnc$reason, "unknown"))
    } else ""
    .cops_bmc_creds_audit(
      "agent", "store_agent", host,
      paste0(if (nzchar(cops_or_dash(want$superseded_profile, "")))
        sprintf("supersedes profile %s", want$superseded_profile)
      else "provisioned", vnc_tag))
  }
  ok
}

#' Store an agent-reported provisioning STATUS (the heartbeat's
#' secret-free `bmc_provision` field) — the honest-negative companion to
#' cops_bmc_creds_store_agent.  Without it a node whose in-band
#' provisioning fails is indistinguishable from one that never ran the
#' lane: both showed "no account" and the migration panel read 0 with
#' no actionable signal.
#'
#' node_provision[<hostname>] := list(state, reason, attempted_at,
#'   updated_at) — never any secret material; the agent's status record
#'   is secret-free by construction and the keys written here are a
#' fixed allowlist.  `state` is provisioned|failed; `reason` is the
#' agent's machine-readable failure code (no_inband_device,
#' ipmi_config_missing, enumerate_failed, no_user_slot, commit_failed,
#' provision_error).
#' Deduped: identical re-reports don't touch the file.  A later
#' successful credential store clears the entry.
cops_bmc_creds_store_agent_status <- function(hostname, status,
                                             path = cops_bmc_creds_path()) {
  host <- as.character(hostname %||% "")[1L]
  state <- as.character(status$state %||% "")[1L]
  if (is.na(host) || !nzchar(host) ||
      !grepl("^[A-Za-z0-9._-]{1,253}$", host)) return(FALSE)
  if (!identical(state, "provisioned") && !identical(state, "failed"))
    return(FALSE)
  reason <- as.character(status$reason %||% "")[1L]
  if (is.na(reason)) reason <- ""
  if (nzchar(reason) && !grepl("^[a-z0-9_]{1,64}$", reason)) return(FALSE)
  # Sanitized exception signature for the catch-all reason — printable
  # ASCII, length-capped; never secret material (the password never
  # leaves the node's 0600 commit file).
  detail <- as.character(status$detail %||% "")[1L]
  detail <- iconv(detail, to = "UTF-8", sub = "?") # invalid bytes -> "?"
  detail <- if (is.na(detail)) "" else
    gsub("[^ -~]", " ", detail, useBytes = TRUE)
  detail <- substr(trimws(detail), 1L, 140L)
  want <- list(state = state,
               reason = reason,
               attempted_at = substr(as.character(
                 status$attempted_at %||% status$provisioned_at %||% "")[1L],
                 1L, 32L),
               updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ",
                                   tz = "UTC"))
  if (nzchar(detail)) want$detail <- detail
  store <- .cops_bmc_creds_read(path)
  if (!is.null(store$.error)) return(FALSE)
  cur <- (store$node_provision %||% list())[[host]]
  if (is.list(cur) && identical(cur$state, want$state) &&
      identical(cur$reason, want$reason) &&
      identical(cur$attempted_at, want$attempted_at)) return(TRUE)
  if (is.null(store$node_provision)) store$node_provision <- list()
  store$node_provision[[host]] <- want
  ok <- isTRUE(.cops_bmc_creds_write(store, path)$ok)
  if (ok && exists("cops_audit_log", mode = "function")) {
    .cops_bmc_creds_audit(
      "agent", "store_agent_status", host,
      sprintf("%s%s", state,
              if (nzchar(reason)) sprintf("(%s)", reason) else ""))
  }
  ok
}

#' Sanitize an agent-reported vnc block for the credential record.
#' Only the allowlisted keys survive; an enabled block without a valid
#' port AND password is structurally invalid and dropped (the lookup then
#' reports it absent, never a half-configured secret).
.cops_bmc_vnc_sanitize <- function(v) {
  if (!is.list(v)) return(NULL)
  enabled <- isTRUE(v$enabled)
  out <- list(enabled = enabled)
  reason <- as.character(v$reason %||% "")[1L]
  if (nzchar(cops_or_dash(reason, ""))) {
    out$reason <- substr(reason, 1L, 80L)
  }
  if (!enabled) return(out)
  port <- suppressWarnings(as.integer(as.character(v$port %||% "")[1L]))
  pass <- as.character(v$password %||% "")[1L]
  if (is.na(port) || port < 1L || port > 65535L ||
      is.na(pass) || !nzchar(pass) || nchar(pass) > 64L) return(NULL)
  out$port <- port
  out$password <- pass
  prov <- as.character(v$provider %||% "")[1L]
  if (grepl("^[a-z0-9_]{1,32}$", prov)) out$provider <- prov
  pat <- as.character(v$provisioned_at %||% "")[1L]
  if (grepl("^[0-9T:.-]{1,32}", pat)) out$provisioned_at <- pat
  out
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
