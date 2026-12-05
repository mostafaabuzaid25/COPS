# =============================================================================
# oob_collect_service.R — centralized out-of-band BMC collection
# =============================================================================
#
# This is the management-side collector that is the ONLY source of BMC
# data — in-band IPMI is purged.  Every record originates from an explicit
# remote BMC session:
#
#   asset -> canonical BMC binding -> credential profile -> CopsFreeIpmiAdapter
#         -> out-of-band management network -> target BMC
#
# Nothing here routes through a managed node, its OS, Slurm, or a Target
# Agent.  The Target Agent continues to serve OS/workload telemetry; BMC
# sensor/SEL/FRU/power data comes ONLY from this service (historical
# in-band records keep their provenance but are never re-collected).
#
# Collection is strictly read-only: the requested op set is intersected with
# COPS_FREEIPMI_READ_OPS before any exec, so a scheduled sweep can never
# reach a mutating capability (power on/off/cycle/reset, SEL clear, SOL).
# Control operations live behind cops_oob_exec()'s separately authorized
# plane.
#
# Reliability contract:
#   * bounded worker concurrency (default 8, capped 32)
#   * per-BMC serialization — one BMC is never probed twice concurrently
#   * per-BMC min-interval rate limiting + a global min-interval
#   * session + per-op timeouts, limited retries with jitter (adapter level)
#   * circuit breakers per endpoint (persisted failure counters + cooldown)
#   * no-overlap lease; partial completion is a first-class result
#   * stale preservation — a failed refresh keeps the last good record and
#     marks it stale, with its original collection timestamp
#   * cancellation via a flag file or injected predicate

#' Collection mode resolution.  `enabled` (default): OOB collection is
#' authoritative for BMC data — the only path; in-band is purged.
#' `shadow`: collect OOB records under a parallel provenance (canary/
#' compare window).  `disabled`: no OOB collection runs — BMC data goes
#' stale; nothing replaces it.
cops_oob_collection_mode <- function() {
  v <- tolower(cops_or_dash(as.character(cops_site()$oob_collection)[1L] %||%
                            "", "enabled"))
  if (!v %in% c("enabled", "shadow", "disabled")) return("enabled")
  v
}

cops_oob_collection_enabled <- function() {
  cops_oob_collection_mode() != "disabled"
}

#' Tunables for the fleet sweep — all site.yml-overridable.
cops_oob_collection_config <- function() {
  site <- tryCatch(cops_site(), error = function(e) list())
  int <- function(v, d, lo, hi) {
    n <- suppressWarnings(as.integer(cops_or_dash(v, "")))
    if (is.na(n)) n <- d
    max(lo, min(hi, n))
  }
  list(
    mode                 = cops_oob_collection_mode(),
    workers              = int(site$oob_collection_workers, 8L, 1L, 32L),
    timeout_sec          = int(site$oob_collection_timeout_sec, 25L, 3L, 120L),
    retries              = int(site$oob_collection_retries, 2L, 0L, 5L),
    rate_limit_bmc_sec   = int(site$oob_collection_rate_bmc_sec, 60L, 0L,
                               86400L),
    rate_limit_global_ms = int(site$oob_collection_rate_global_ms, 50L, 0L,
                               60000L),
    circuit_failures     = int(site$oob_collection_circuit_failures, 4L,
                               1L, 100L),
    circuit_cooldown_sec = int(site$oob_collection_circuit_cooldown_sec,
                               900L, 30L, 86400L),
    stale_after_sec      = int(site$oob_collection_stale_sec, 1800L, 60L,
                               604800L),
    sel_window           = int(site$oob_collection_sel_window, 50L, 1L, 512L)
  )
}

# --- canonical BMC bindings ---------------------------------------------------

#' Resolve the canonical BMC binding for ONE asset.  Returns a typed binding:
#'   asset_id, hostname, bmc_ip, bmc_port, credential_profile, protocol,
#'   privilege, cipher_suite, vendor_hint, enabled, mapped, has_credential,
#'   cred{...}, last_success, last_attempt, status, capabilities
#' Endpoint + credential resolution reuse the verified cops_oob_endpoint()
#' precedence (registry bmc_ip_assigned -> inventory bmc_ip -> exact-key
#' bmc_map) — there is exactly one route authority.  Agent-reported
#' agent_bmc_ip is diagnostic metadata only, never a binding source:
#' a node-supplied address must never silently route IPMI traffic.
cops_bmc_binding <- function(node, creds_path = NULL, state = NULL) {
  if (is.list(node)) node <- cops_or_dash(node$hostname, node$node)
  ep <- tryCatch(cops_oob_endpoint(node), error = function(e) NULL)
  binding <- list(
    asset_id           = cops_or_dash(ep$asset_id, ""),
    hostname           = cops_or_dash(ep$hostname, node),
    bmc_ip             = cops_or_dash(ep$bmc_ip, ""),
    bmc_port           = 623L,
    protocol           = "ipmi20",
    privilege          = "user",
    cipher_suite       = "",
    vendor_hint        = "",
    enabled            = TRUE,
    mapped             = isTRUE(ep$ok),
    credential_profile = "",
    has_credential     = FALSE)
  if (!isTRUE(ep$ok)) {
    binding$status <- "bmc_not_mapped"
    binding$status_label <- "Not mapped"
    return(binding)
  }
  cred <- tryCatch(cops_oob_credential_lookup(node, creds_path),
                   error = function(e)
                     list(ok = FALSE, error_code = "credential_missing",
                          message = conditionMessage(e)))
  binding$has_credential <- isTRUE(cred$ok)
  if (isTRUE(cred$ok)) {
    binding$credential_profile <- cops_or_dash(cred$profile, "")
  }
  # Optional per-asset overrides from the node_credentials binding entry:
  # deployments may carry {profile, port, protocol, privilege, cipher_suite,
  # enabled} objects instead of a bare profile id string.
  ov <- .cops_bmc_binding_overrides(node, creds_path)
  for (f in c("bmc_port", "protocol", "privilege", "cipher_suite",
              "enabled")) {
    if (!is.null(ov[[f]])) binding[[f]] <- ov[[f]]
  }
  if (isTRUE(cred$ok)) binding$vendor_hint <- cops_or_dash(cred$vendor_hint, "")
  if (!isTRUE(binding$enabled)) {
    binding$status <- "disabled"
    binding$status_label <- "Disabled"
    return(binding)
  }
  if (!binding$has_credential) {
    binding$status <- "credential_missing"
    binding$status_label <- "Missing credential profile"
    return(binding)
  }
  # Persisted per-binding contact state (last success/attempt, breaker).
  st <- if (!is.null(state)) state[[binding$asset_id %||% binding$hostname]]
  if (!is.null(st)) {
    binding$last_success <- cops_or_dash(st$last_success, "")
    binding$last_attempt <- cops_or_dash(st$last_attempt, "")
    binding$status <- cops_or_dash(st$status, "ready")
    binding$capabilities <- st$capabilities %||% list()
    binding$fail_count <- as.integer(st$fail_count %||% 0L)
    binding$circuit_open_until <- as.numeric(st$circuit_open_until %||% 0)
  } else {
    binding$status <- "ready"
    binding$fail_count <- 0L
    binding$circuit_open_until <- 0
  }
  binding
}

#' Per-asset override object inside node_credentials — a binding entry may be
#' a bare profile id OR {profile: "...", port:, protocol:, privilege:,
#' cipher_suite:, enabled:}.
.cops_bmc_binding_overrides <- function(node, creds_path = NULL) {
  out <- list()
  if (is.null(creds_path)) {
    creds_path <- tryCatch(cops_site()$bmc_creds_file, error = function(e) "")
    if (!nzchar(cops_or_dash(creds_path, ""))) {
      creds_path <- Sys.getenv("COPS_BMC_CREDS_FILE", "")
    }
  }
  if (!nzchar(cops_or_dash(creds_path, "")) || !file.exists(creds_path)) {
    return(out)
  }
  cfg <- tryCatch(jsonlite::fromJSON(creds_path, simplifyVector = FALSE),
                  error = function(e) NULL)
  if (is.null(cfg)) return(out)
  keys <- unique(tolower(c(tryCatch(cops_asset_name_candidates(node),
                                    error = function(e) node), node)))
  entry <- NULL
  for (k in keys) {
    v <- (cfg$node_credentials %||% list())[[k]]
    if (!is.null(v)) { entry <- v; break }
  }
  if (!is.list(entry)) return(out)
  if (nzchar(cops_or_dash(entry$port, ""))) {
    out$bmc_port <- suppressWarnings(as.integer(entry$port))
  }
  if (nzchar(cops_or_dash(entry$protocol, ""))) {
    p <- tolower(as.character(entry$protocol)[1L])
    if (p %in% c("ipmi20", "ipmi15", "ipmi_20", "ipmi_15", "lan")) {
      out$protocol <- if (p %in% c("ipmi15", "ipmi_15", "lan")) "ipmi15" else "ipmi20"
    }
  }
  if (nzchar(cops_or_dash(entry$privilege, ""))) {
    pr <- tolower(as.character(entry$privilege)[1L])
    if (pr %in% c("user", "operator", "admin")) out$privilege <- pr
  }
  if (nzchar(cops_or_dash(entry$cipher_suite, ""))) {
    out$cipher_suite <- as.character(entry$cipher_suite)[1L]
  }
  if (!is.null(entry$enabled)) out$enabled <- isTRUE(entry$enabled)
  out
}

#' Resolve credential material for a binding — called by the collector right
#' before exec so the secret's R-memory lifetime stays minimal.
cops_bmc_binding_credential <- function(binding, creds_path = NULL) {
  if (!isTRUE(binding$has_credential)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = "no credential profile is bound to this asset"))
  }
  cops_oob_credential_lookup(binding$hostname, creds_path)
}

#' Enumerate the fleet's canonical BMC bindings.  Scope = managed servers
#' from the authoritative inventory (same predicate as the node sweep).
#' Returns a named list keyed by inventory hostname.
cops_bmc_bindings_fleet <- function(racks = NULL, creds_path = NULL) {
  if (is.null(racks)) racks <- tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !nrow(racks)) return(list())
  servers <- tryCatch(cops_inventory_servers(racks, require_bmc = FALSE),
                      error = function(e) NULL)
  if (is.null(servers) || !nrow(servers)) return(list())
  state <- cops_bmc_state_read()
  out <- list()
  for (i in seq_len(nrow(servers))) {
    host <- cops_clean_scalar(servers$hostname[i])
    if (!nzchar(host)) next
    b <- cops_bmc_binding(host, creds_path = creds_path, state = state)
    out[[host]] <- b
  }
  out
}

#' Fleet coverage summary for the Collection UI + sanity checks.
cops_bmc_coverage <- function(bindings = NULL, creds_path = NULL) {
  if (is.null(bindings)) {
    bindings <- cops_bmc_bindings_fleet(creds_path = creds_path)
  }
  n <- length(bindings)
  tally <- function(pred) {
    sum(vapply(bindings, function(b) isTRUE(pred(b)), logical(1)))
  }
  mapped <- tally(function(b) isTRUE(b$mapped) &&
                    nzchar(cops_or_dash(b$bmc_ip, "")))
  credentialed <- tally(function(b) isTRUE(b$has_credential))
  disabled <- tally(function(b) identical(b$status, "disabled"))
  reachable <- tally(function(b) identical(b$status, "reachable") ||
                       identical(b$status, "collected"))
  list(
    total        = n,
    mapped       = mapped,
    unmapped     = n - mapped,
    credentialed = credentialed,
    credential_missing = mapped - credentialed,
    disabled     = disabled,
    collectable  = tally(function(b) isTRUE(b$mapped) &&
                           isTRUE(b$has_credential) &&
                           isTRUE(b$enabled)),
    reachable    = reachable,
    ipmi20       = tally(function(b) identical(b$protocol, "ipmi20")),
    ipmi15       = tally(function(b) identical(b$protocol, "ipmi15"))
  )
}

# --- binding state store ------------------------------------------------------

#' Path of the per-binding contact/circuit state file.
cops_bmc_state_path <- function(collection_dir = NULL) {
  dir <- cops_or_dash(collection_dir,
                      tryCatch(COPS_COLLECTION_DIR, error = function(e) ""))
  if (!nzchar(dir)) dir <- cops_or_dash(cops_site()$collection_dir, tempdir())
  file.path(dir, "oob", "bindings-state.json")
}

cops_bmc_state_read <- function(collection_dir = NULL) {
  p <- cops_bmc_state_path(collection_dir)
  if (!file.exists(p)) return(list())
  tryCatch(jsonlite::fromJSON(p, simplifyVector = FALSE),
           error = function(e) list())
}

#' Persist per-binding contact state: last_attempt, last_success,
#' normalized status, capabilities, consecutive-failure count and the
#' circuit-breaker cooldown.  Atomic write.
cops_bmc_state_write <- function(asset_key, patch, collection_dir = NULL) {
  p <- cops_bmc_state_path(collection_dir)
  dir.create(dirname(p), showWarnings = FALSE, recursive = TRUE)
  state <- cops_bmc_state_read(collection_dir)
  cur <- state[[asset_key]] %||% list()
  for (nm in names(patch)) cur[[nm]] <- patch[[nm]]
  cur$updated_at <- cops_timestamp()
  state[[asset_key]] <- cur
  cops_write_json_atomic(state, p)
  invisible(cur)
}

#' TRUE when this endpoint's circuit breaker is currently open.
cops_bmc_circuit_open <- function(binding, cfg = NULL, now = Sys.time()) {
  until <- as.numeric(binding$circuit_open_until %||% 0)
  is.finite(until) && until > as.numeric(now)
}

#' Record an outcome against the breaker; opens the circuit after
#' `circuit_failures` consecutive failures.
.cops_bmc_breaker_update <- function(binding, ok, cfg, collection_dir) {
  key <- cops_or_dash(binding$asset_id, binding$hostname)
  if (!nzchar(key)) key <- binding$hostname
  if (isTRUE(ok)) {
    cops_bmc_state_write(key, list(
      last_success = cops_timestamp(), last_attempt = cops_timestamp(),
      status = "reachable", fail_count = 0L, circuit_open_until = 0),
      collection_dir)
    return(invisible(NULL))
  }
  fails <- as.integer(binding$fail_count %||% 0L) + 1L
  patch <- list(last_attempt = cops_timestamp(), fail_count = fails,
                status = cops_or_dash(binding$last_error_code,
                                      "unreachable"))
  if (fails >= cfg$circuit_failures) {
    patch$circuit_open_until <- as.numeric(Sys.time()) +
      cfg$circuit_cooldown_sec
    patch$status <- "unreachable"
  }
  cops_bmc_state_write(key, patch, collection_dir)
  invisible(NULL)
}

# --- per-asset collection -----------------------------------------------------

#' Collect all read-only capability data for ONE asset through FreeIPMI.
#' Returns a typed result:
#'   { ok, asset, identity, chassis, sensors, fru, sel, dcmi_power,
#'     failure_code, duration_ms, capabilities, driver, stale }
#' A partial failure (one op fails) degrades that section honestly while
#' keeping the others — the asset is "partially available", not failed.
cops_oob_collect_asset <- function(binding, creds_path = NULL,
                                   ops = COPS_FREEIPMI_READ_OPS,
                                   timeout = 25, retries = 2,
                                   runner = NULL, conf_dir = NULL) {
  # Hard read-only guarantee — scheduled/interactive collection can never
  # reach a control capability no matter what a caller requested.
  ops <- intersect(ops, COPS_FREEIPMI_READ_OPS)
  res <- list(asset = cops_or_dash(binding$hostname, ""),
              binding = binding[c("asset_id", "hostname", "bmc_ip",
                                  "protocol", "credential_profile")],
              ok = FALSE, failure_code = "", sections = list(),
              capabilities = character(0), duration_ms = 0)
  if (!isTRUE(binding$enabled)) {
    res$failure_code <- "bmc_not_mapped"
    return(res)
  }
  ep <- cops_freeipmi_validate_endpoint(binding)
  if (!isTRUE(ep$ok)) {
    res$failure_code <- ep$reason_code
    res$message <- ep$message
    return(res)
  }
  cred <- cops_bmc_binding_credential(binding, creds_path)
  if (!isTRUE(cred$ok)) {
    res$failure_code <- "credential_missing"
    res$message <- cred$message
    return(res)
  }
  t0 <- proc.time()[["elapsed"]]
  hard_fail <- ""
  partial <- FALSE
  for (op in ops) {
    r <- cops_freeipmi_collect(binding, cred, op, timeout = timeout,
                               runner = runner, conf_dir = conf_dir)
    if (isTRUE(r$ok)) {
      res$sections[[op]] <- r$data
      res$capabilities <- union(res$capabilities, op)
      # salvaged mid-iteration output is real but incomplete — the section
      # is honest data and the asset is still marked partial.
      if (isTRUE(r$partial_output)) partial <- TRUE
    } else {
      code <- cops_or_dash(r$error_code, "unknown_failure")
      # Terminal failures for the whole asset — no point continuing after
      # auth/privilege/endpoint rejection.
      if (code %in% c("authentication_failed", "insufficient_privilege",
                      "unreachable", "connection_timeout", "bmc_busy",
                      "ipmi_2_0_unavailable", "unsupported_cipher_suite",
                      "bmc_not_mapped", "credential_missing")) {
        hard_fail <- code
        res$message <- r$message
        break
      }
      # unsupported_capability / parse_failure / protocol_error degrade the
      # section only — e.g. no DCMI on a non-DCMI BMC.
      res$sections[[op]] <- list(error = code,
                                 message = cops_or_dash(r$message, ""))
      partial <- TRUE
    }
  }
  res$duration_ms <- round((proc.time()[["elapsed"]] - t0) * 1000)
  res$driver <- ep$driver
  if (nzchar(hard_fail)) {
    res$failure_code <- hard_fail
    res$ok <- length(res$capabilities) > 0L
    if (res$ok) res$partial <- TRUE
    return(res)
  }
  # "collected" requires at least one section of real data — an asset whose
  # ops all soft-failed carries error stubs only and is a failure, not a
  # partial success.
  res$ok <- length(res$capabilities) > 0L
  res$partial <- partial && res$ok
  if (!res$ok) {
    first_err <- ""
    for (op in names(res$sections)) {
      e <- res$sections[[op]]$error
      if (nzchar(cops_or_dash(e, ""))) { first_err <- e; break }
    }
    res$failure_code <- cops_or_dash(first_err, "unknown_failure")
  } else {
    res$failure_code <- if (partial) "partial_response" else ""
  }
  res
}

#' Keep power history only when the previous record proves OOB provenance.
#' Legacy agent/in-band records must never become stale BMC evidence.
cops_oob_with_last_known_power <- function(record, previous = NULL) {
  scalar <- function(value, default = "") {
    if (is.null(value) || length(value) == 0L || is.list(value)) return(default)
    value <- as.character(value[[1L]])
    if (is.na(value) || !nzchar(value)) default else value
  }
  current <- tolower(scalar(record$power, "unknown"))
  if (current %in% c("on", "off")) {
    record$last_known_power_state <- NULL
    record$last_known_power_at <- NULL
    return(record)
  }
  if (!is.list(previous)) return(record)
  has_oob_provenance <-
    identical(scalar(previous$transport), "freeipmi_oob") ||
    identical(scalar(previous$bmc_check), "freeipmi_oob")
  if (!has_oob_provenance) return(record)

  previous_power <- tolower(scalar(previous$last_known_power_state, ""))
  previous_at <- scalar(previous$last_known_power_at, "")
  if (!previous_power %in% c("on", "off") &&
      identical(scalar(previous$state), "collected")) {
    previous_power <- tolower(scalar(previous$power, ""))
    previous_at <- scalar(previous$collected_at, "")
  }
  if (previous_power %in% c("on", "off")) {
    record$last_known_power_state <- previous_power
    record$last_known_power_at <- previous_at
  }
  record
}

#' Convert a per-asset collect result into the stored collection record.
#' The record shape deliberately matches the legacy per-domain ipmi record
#' (power/sdr/sensors/fru/sel/mc_info/dcmi_power) so the merge, drawers and
#' read models keep working — with explicit OOB provenance.
cops_oob_asset_record <- function(res, previous = NULL) {
  now <- cops_timestamp()
  secs <- res$sections %||% list()
  chassis <- secs$chassis %||% list()
  info <- secs$bmc_info %||% list()
  sensors <- secs$sensors %||% secs$sdr %||% list()
  fru <- secs$fru %||% list()
  sel <- secs$sel %||% list()
  dcmi <- secs$dcmi_power %||% list()
  power_status <- secs$power_status %||% list()

  power <- cops_or_dash(power_status$power, chassis$power %||% "unknown")
  rec <- list(
    hostname = res$asset,
    bmc_ip = cops_or_dash(res$binding$bmc_ip, ""),
    bmc_user = "",
    power = power,
    power_status = power,
    collected_at = now,
    state = if (isTRUE(res$ok)) "collected" else "failed",
    # FreeIPMI OOB provenance — distinguishable from the legacy
    # "ipmi_inband" marker on historical records (never produced again).
    bmc_check = "freeipmi_oob",
    transport = "freeipmi_oob",
    collection_driver = cops_or_dash(res$driver, "LAN_2_0"),
    credential_profile = cops_or_dash(res$binding$credential_profile, ""),
    oob_capabilities = as.list(res$capabilities %||% character(0)),
    collection_ms = res$duration_ms %||% 0,
    sdr = list(status = if (!is.null(sensors$sensors)) 0L else 255L,
               raw = "",
               fans = sensors$fans %||% list(),
               sensors = sensors$sensors %||% list()),
    sensors = list(status = if (!is.null(sensors$sensors)) 0L else 255L,
                   raw = "",
                   temperatures = sensors$temperatures %||% list()),
    fru = list(status = if (!is.null(fru$devices)) 0L else 255L,
               product_name = cops_or_dash(fru$product_name, ""),
               devices = fru$devices %||% list()),
    sel = list(status = if (!is.null(sel$events)) 0L else 255L,
               raw = cops_or_dash(sel$raw, ""),
               partial = isTRUE(sel$partial > 0L) || isTRUE(sel$partial_output),
               bounded = TRUE,
               count = length(sel$events %||% list()),
               events = sel$events %||% list()),
    mc_info = list(status = if (!is.null(info$device_id) ||
                              nzchar(cops_or_dash(info$manufacturer_name, "")))
                     0L else 255L,
                   manufacturer = cops_or_dash(info$manufacturer_name, ""),
                   fw = cops_or_dash(info$firmware_revision, ""),
                   device_id = cops_or_dash(info$device_id, ""),
                   ipmi_version = cops_or_dash(info$ipmi_version, "")),
    dcmi_power = list(status = if (!is.null(dcmi$current_power_w) &&
                                 is.finite(dcmi$current_power_w)) 0L else 255L,
                      current_power_w = dcmi$current_power_w %||% NA_real_,
                      min_power_w = dcmi$min_power_w %||% NA_real_,
                      max_power_w = dcmi$max_power_w %||% NA_real_,
                      average_power_w = dcmi$average_power_w %||% NA_real_),
    psu = list(status = if (length(sensors$sensors)) 0L else 255L,
               raw = "",
               units = if (exists("cops_psu_info_typed", mode = "function"))
                 cops_psu_info_typed(sensors = sensors$sensors,
                                     fru_devices = fru$devices)
                 else list())
  )
  if (!isTRUE(res$ok)) {
    rec$state <- "failed"
    rec$bmc_check <- cops_or_dash(res$failure_code, "unknown_failure")
    rec$partial <- isTRUE(res$partial)
  }
  if (isTRUE(res$partial)) rec$partial <- TRUE
  # Preserve staleness only from a previous record marked as management-side
  # FreeIPMI. Do not promote an old agent/in-band reading into OOB history.
  previous_is_oob <- is.list(previous) &&
    (identical(cops_or_dash(previous$transport, ""), "freeipmi_oob") ||
     identical(cops_or_dash(previous$bmc_check, ""), "freeipmi_oob"))
  previous_good_at <- if (isTRUE(previous_is_oob)) {
    if (identical(cops_or_dash(previous$state, ""), "collected")) {
      cops_or_dash(previous$collected_at, "")
    } else {
      cops_or_dash(previous$last_good_collected_at, "")
    }
  } else ""
  if (nzchar(previous_good_at) && !isTRUE(res$ok)) {
    rec$stale <- TRUE
    rec$last_good_collected_at <- previous_good_at
  }
  cops_oob_with_last_known_power(rec, previous)
}

# --- fleet sweep --------------------------------------------------------------

#' Operator-facing status aggregate for the Collection surface: FreeIPMI
#' dependency health, binding/credential coverage, the last sweep's outcome
#' grouped by normalized reason, staleness, and the configured limits.
#' Pure read — never contacts a BMC.
cops_oob_collection_status <- function(bindings = NULL, creds_path = NULL,
                                       collection_dir = NULL) {
  cfg <- cops_oob_collection_config()
  dep <- tryCatch(cops_freeipmi_detect(), error = function(e)
    list(ok = FALSE, version = "", missing = character(0),
         pinned_ok = FALSE))
  if (is.null(bindings)) {
    bindings <- cops_bmc_bindings_fleet(creds_path = creds_path)
  }
  cov <- cops_bmc_coverage(bindings)
  cdir <- cops_or_dash(collection_dir,
                       tryCatch(COPS_COLLECTION_DIR, error = function(e) ""))
  last <- list()
  lp <- file.path(cdir, "oob", "last-run.json")
  if (file.exists(lp)) {
    last <- tryCatch(jsonlite::fromJSON(lp, simplifyVector = FALSE),
                     error = function(e) list())
  }
  # failures grouped by normalized reason + stale asset names
  by_reason <- list()
  stale <- character(0)
  for (nm in names(bindings)) {
    b <- bindings[[nm]]
    st <- cops_or_dash(b$status, "")
    if (st %in% c("ready", "reachable", "collected") || !nzchar(st)) next
    by_reason[[st]] <- (by_reason[[st]] %||% 0L) + 1L
    last_ok <- .cops_oob_ts(b$last_success)
    last_at <- .cops_oob_ts(b$last_attempt)
    if (is.finite(last_at) && (!is.finite(last_ok) ||
        last_at - last_ok > cfg$stale_after_sec)) {
      stale <- c(stale, nm)
    }
  }
  list(
    mode = cfg$mode,
    freeipmi = dep,
    coverage = cov,
    last_run = last,
    failures_by_reason = by_reason,
    stale_assets = stale,
    workers = cfg$workers,
    timeout_sec = cfg$timeout_sec,
    rate_limit_bmc_sec = cfg$rate_limit_bmc_sec,
    rate_limit_global_ms = cfg$rate_limit_global_ms,
    circuit_failures = cfg$circuit_failures,
    protocol_coverage = list(ipmi20 = cov$ipmi20, ipmi15 = cov$ipmi15))
}

#' Parse a stored timestamp tolerantly — accepts the canonical
#' "%Y-%m-%dT%H:%M:%SZ", no-zone ISO, and "%Y-%m-%d %H:%M:%S" shapes.
.cops_oob_ts <- function(x) {
  v <- cops_or_dash(x, "")
  if (!nzchar(v)) return(NA_real_)
  v <- sub("Z$", "", v)
  suppressWarnings(tryCatch(as.numeric(as.POSIXct(v, tz = "UTC",
    tryFormats = c("%Y-%m-%dT%H:%M:%OS", "%Y-%m-%d %H:%M:%S"))),
    error = function(e) NA_real_))
}

#' Cancellation check: a flag file or an injected predicate.
.cops_oob_cancelled <- function(cancel_file = NULL, cancel_fn = NULL) {
  if (is.function(cancel_fn) && isTRUE(cancel_fn())) return(TRUE)
  nzchar(cops_or_dash(cancel_file, "")) && file.exists(cancel_file)
}

#' Collect the fleet out-of-band.  Returns a typed job result:
#'   { ok, run_id, total, collected, partial, failed, skipped,
#'     cancelled, results{asset -> {code,ms}}, duration_ms }
#' `worker_fn` is injectable: signature (binding, creds_path, cfg) -> res
#' (default cops_oob_collect_asset) — tests substitute fixtures.
#' `pool_fn` is injectable for the concurrency strategy; default is a
#' bounded fork pool (mcparallel) with sequential fallback.
cops_oob_collect_fleet <- function(bindings = NULL, creds_path = NULL,
                                   collection_dir = NULL, cfg = NULL,
                                   run_id = NULL, origin = "scheduled",
                                   cancel_file = NULL, cancel_fn = NULL,
                                   worker_fn = NULL, pool_fn = NULL,
                                   write_records = TRUE) {
  if (is.null(cfg)) cfg <- cops_oob_collection_config()
  if (is.null(run_id)) run_id <- cops_collection_run_id()
  if (is.null(bindings)) {
    bindings <- cops_bmc_bindings_fleet(creds_path = creds_path)
  }
  if (is.null(worker_fn)) {
    worker_fn <- function(binding, creds_path, cfg) {
      cops_oob_collect_asset(binding, creds_path = creds_path,
                             timeout = cfg$timeout_sec,
                             retries = cfg$retries)
    }
  }
  cdir <- cops_or_dash(collection_dir,
                       tryCatch(COPS_COLLECTION_DIR, error = function(e) ""))
  ipmi_dir <- file.path(cdir, "ipmi")
  oob_dir <- file.path(cdir, "oob")
  dir.create(oob_dir, showWarnings = FALSE, recursive = TRUE)

  # --- classify the fleet before any network I/O ----------------------------
  now <- as.numeric(Sys.time())
  todo <- list()
  results <- list()
  for (nm in names(bindings)) {
    b <- bindings[[nm]]
    key <- cops_or_dash(b$asset_id, nm)
    if (!isTRUE(b$mapped) || !nzchar(cops_or_dash(b$bmc_ip, ""))) {
      results[[key]] <- list(code = "bmc_not_mapped", ms = 0)
      next
    }
    if (!isTRUE(b$enabled)) {
      results[[key]] <- list(code = "bmc_disabled", ms = 0)
      next
    }
    if (!isTRUE(b$has_credential)) {
      results[[key]] <- list(code = "credential_missing", ms = 0)
      next
    }
    if (cops_bmc_circuit_open(b, cfg)) {
      results[[key]] <- list(code = "circuit_open", ms = 0)
      next
    }
    # Per-BMC rate limit — last_attempt closer than the configured floor
    # defers the endpoint to the next cycle rather than hammering it.
    last_attempt <- .cops_oob_ts(b$last_attempt)
    if (is.finite(last_attempt) &&
        (now - last_attempt) < cfg$rate_limit_bmc_sec) {
      results[[key]] <- list(code = "rate_limited", ms = 0)
      next
    }
    todo[[length(todo) + 1L]] <- b
  }

  # --- bounded-concurrency sweep ---------------------------------------------
  cancelled <- FALSE
  if (length(todo)) {
    # The cancellation check wraps run_one so EVERY pool strategy —
    # injected or built-in — honors it before each target's exec.
    run_one <- function(b) {
      if (.cops_oob_cancelled(cancel_file, cancel_fn)) {
        return(list(ok = FALSE, failure_code = "collection_cancelled",
                    duration_ms = 0))
      }
      worker_fn(b, creds_path, cfg)
    }
    if (!is.null(pool_fn)) {
      # Injected pool (tests/custom executors): pool_fn(todo, run_one, cfg)
      # -> named list asset_key -> worker result.  Cancellation between
      # elements is the pool's responsibility; results are folded exactly
      # like the built-in paths.
      pooled <- tryCatch(pool_fn(todo, run_one, cfg),
                         error = function(e) structure(
                           list(), pool_error = conditionMessage(e)))
      for (b in todo) {
        k <- cops_or_dash(b$asset_id, b$hostname)
        v <- pooled[[k]]
        if (is.list(v) &&
            identical(cops_or_dash(v$failure_code, ""), "collection_cancelled")) {
          cancelled <- TRUE
        }
        if (is.list(v)) {
          results[[k]] <- list(
            code = if (isTRUE(v$ok))
              (if (isTRUE(v$partial)) "partial_response" else "ok")
              else cops_or_dash(v$failure_code, "unknown_failure"),
            ms = v$duration_ms %||% 0, res = v)
        } else {
          results[[k]] <- list(code = "unknown_failure", ms = 0)
        }
      }
    } else if (length(todo) > 1L &&
        exists("mcparallel", where = asNamespace("parallel"))) {
      # Bounded fork pool — each BMC serialized internally by the adapter.
      jobs <- list()
      idx <- 1L
      pending <- seq_along(todo)
      while ((length(pending) || length(jobs)) && !cancelled) {
        while (length(pending) && length(jobs) < cfg$workers) {
          i <- pending[1L]; pending <- pending[-1L]
          b <- todo[[i]]
          if (cfg$rate_limit_global_ms > 0 &&
              length(jobs)) Sys.sleep(cfg$rate_limit_global_ms / 1000)
          jobs[[length(jobs) + 1L]] <- list(
            key = cops_or_dash(b$asset_id, b$hostname),
            deadline = Sys.time() + cfg$timeout_sec * 4L,
            job = parallel::mcparallel(run_one(b), silent = TRUE))
        }
        if (!length(jobs)) break
        # Wait on the head job — its result is consumed by this collect and
        # must be folded below; a separate mccollect(wait=FALSE) on the same
        # handle would return NULL forever (results are single-consumption)
        # and pin the sweep in an infinite loop.
        waited <- tryCatch(
          parallel::mccollect(jobs[[1L]]$job, wait = TRUE,
                              timeout = cfg$timeout_sec * 4L),
          error = function(e) NULL)
        # Reap all finished jobs this round
        kept <- list()
        for (j in seq_along(jobs)) {
          r <- if (j == 1L) waited else
            tryCatch(parallel::mccollect(jobs[[j]]$job, wait = FALSE),
                     error = function(e) NULL)
          if (is.null(r)) {
            # Past its deadline: kill the wedged child so one stuck BMC can
            # never pin the whole sweep — bounded drain is guaranteed.
            if (Sys.time() > jobs[[j]]$deadline) {
              tryCatch(parallel::mckill(jobs[[j]]$job, tools::SIGKILL),
                       error = function(e) NULL)
              tryCatch(parallel::mccollect(jobs[[j]]$job, wait = FALSE),
                       error = function(e) NULL)
              results[[jobs[[j]]$key]] <- list(
                code = "collection_timeout", ms = 0,
                res = list(ok = FALSE, failure_code = "collection_timeout",
                           duration_ms = 0))
            } else {
              kept[[length(kept) + 1L]] <- jobs[[j]]
            }
            next
          }
          k <- jobs[[j]]$key
          v <- r[[1]]
          results[[k]] <- if (is.list(v) && !inherits(v, "try-error")) {
            list(code = if (isTRUE(v$ok))
              (if (isTRUE(v$partial)) "partial_response" else "ok")
              else cops_or_dash(v$failure_code, "unknown_failure"),
              ms = v$duration_ms %||% 0, res = v)
          } else {
            list(code = "unknown_failure", ms = 0)
          }
        }
        jobs <- kept
        cancelled <- .cops_oob_cancelled(cancel_file, cancel_fn)
      }
      # Cancel: kill outstanding jobs and mark remaining targets cancelled.
      if (cancelled && length(jobs)) {
        for (j in jobs) try(parallel::mccollect(j$job, wait = FALSE),
                            silent = TRUE)
        for (j in jobs) results[[j$key]] <- list(code = "collection_cancelled",
                                                 ms = 0)
      }
      for (i in pending) {
        results[[cops_or_dash(todo[[i]]$asset_id,
                              todo[[i]]$hostname)]] <-
          list(code = "collection_cancelled", ms = 0)
      }
    } else {
      # Sequential/injected-pool fallback — still bounded, still honest.
      for (b in todo) {
        if (.cops_oob_cancelled(cancel_file, cancel_fn)) {
          cancelled <- TRUE
          results[[cops_or_dash(b$asset_id, b$hostname)]] <-
            list(code = "collection_cancelled", ms = 0)
          next
        }
        if (cfg$rate_limit_global_ms > 0) {
          Sys.sleep(cfg$rate_limit_global_ms / 1000)
        }
        v <- tryCatch(run_one(b), error = function(e)
          list(ok = FALSE, failure_code = "unknown_failure",
               duration_ms = 0, message = conditionMessage(e)))
        results[[cops_or_dash(b$asset_id, b$hostname)]] <- list(
          code = if (isTRUE(v$ok))
            (if (isTRUE(v$partial)) "partial_response" else "ok")
            else cops_or_dash(v$failure_code, "unknown_failure"),
          ms = v$duration_ms %||% 0, res = v)
      }
    }
  }

  # --- persist per-asset records + breaker state ------------------------------
  started_summary <- list()
  counts <- c(ok = 0L, partial = 0L, failed = 0L, skipped = 0L)
  for (nm in names(bindings)) {
    b <- bindings[[nm]]
    key <- cops_or_dash(b$asset_id, nm)
    r <- results[[key]]
    if (is.null(r)) next
    res <- r$res
    if (is.null(res)) {
      # pre-network classification (unmapped/credential/breaker/rate)
      counts[["skipped"]] <- counts[["skipped"]] + 1L
      cops_bmc_state_write(key, list(
        last_attempt = cops_timestamp(), status = r$code), cdir)
      next
    }
    prev <- NULL
    ipmi_path <- file.path(ipmi_dir, paste0(b$hostname, ".json"))
    if (write_records && file.exists(ipmi_path)) {
      prev <- tryCatch(jsonlite::fromJSON(ipmi_path, simplifyVector = FALSE),
                       error = function(e) NULL)
    }
    if (isTRUE(res$ok)) {
      counts[[if (isTRUE(res$partial)) "partial" else "ok"]] <-
        counts[[if (isTRUE(res$partial)) "partial" else "ok"]] + 1L
    } else {
      counts[["failed"]] <- counts[["failed"]] + 1L
    }
    b$last_error_code <- r$code
    .cops_bmc_breaker_update(b, isTRUE(res$ok), cfg, cdir)
    if (write_records) {
      rec <- cops_oob_asset_record(res, previous = prev)
      cops_write_json_atomic(rec, ipmi_path)
    }
    results[[key]] <- list(code = r$code, ms = r$ms)
  }

  summary <- list(
    ok = TRUE,
    run_id = run_id,
    origin = origin,
    mode = cfg$mode,
    total = length(bindings),
    collected = counts[["ok"]],
    partial = counts[["partial"]],
    failed = counts[["failed"]],
    skipped = counts[["skipped"]],
    cancelled = cancelled,
    results = results,
    finished_at = cops_timestamp())
  if (write_records) {
    cops_write_json_atomic(summary, file.path(oob_dir, "last-run.json"))
  }
  summary
}
