# R/collect.R — node telemetry (Target Agent API), OOB BMC (FreeIPMI), Slurm
#
# COPS runs on the COPS management node.  OS/workload telemetry is fetched
# over the per-node Target Agent HTTP(S) API (OS-native collectors only —
# the agent carries no IPMI path).  BMC hardware data — power,
# SDR/sensors, FRU, SEL, chassis, DCMI — is collected out-of-band by the
# management-side FreeIPMI collector (`cops_oob_collect_fleet`) against
# each asset's bound BMC endpoint over remote IPMI 2.0 LAN.  There is no
# SSH/pdsh fan-out.  A node whose agent is unreachable is recorded
# offline/stale — never retried over another transport.  Slurm is
# collected from the configured head nodes only.
#
# Collection order and rules:
#   1. The node sweep fetches each agent snapshot over the Agent API; the
#      payload carries the OS record ("ssh" domain).  The "ipmi" record
#      domain is owned by the OOB collector under oob_collection=enabled
#      (agent payloads may not overwrite it).  Those names are on-disk
#      record DOMAINS, not transports.
#   2. When the agent reports power == "off" the OS record is marked
#      "not_attempted_powered_off" — the agent is unreachable because the
#      node is off, which is honest unavailability, not a failed collect.
#   3. An unreachable agent yields explicit failed/offline records plus
#      preserved last-known facts — never a hidden transport fallback.
#   4. Slurm is collected independently when clusters are configured.
#   5. Each source has its own status, timestamp, max-age timeout, and storage.
#   6. A failure in one source never destroys data from another.

library(jsonlite)

# collect.R is intentionally used by several standalone entry points
# (full fetch, single-node refresh, and a telemetry child process), not only by
# app_sources.R.  Load the service discovery parser at this ownership boundary
# so raw agent-result processing cannot depend on a caller-specific source order.
if (!exists("cops_parse_service_discovery", mode = "function")) {
  .cops_service_parser_roots <- unique(c(
    Sys.getenv("COPS_BASE", ""),
    Sys.getenv("COPS_APP_DIR", ""),
    getwd()
  ))
  .cops_service_parser_roots <- .cops_service_parser_roots[
    nzchar(.cops_service_parser_roots)]
  .cops_service_parser_files <- file.path(
    .cops_service_parser_roots, "R", "service_catalog.R")
  .cops_service_parser_file <- .cops_service_parser_files[
    file.exists(.cops_service_parser_files)][1L]
  if (length(.cops_service_parser_file) == 1L &&
      !is.na(.cops_service_parser_file)) {
    sys.source(.cops_service_parser_file, envir = environment())
  }
  rm(.cops_service_parser_roots, .cops_service_parser_files,
     .cops_service_parser_file)
}
if (!exists("cops_parse_service_discovery", mode = "function")) {
  stop("collect.R could not load R/service_catalog.R")
}

site <- if (exists("cops_site")) cops_site() else list()
COPS_COLLECTION_DIR <- if (!is.null(site$collection_dir) && nzchar(as.character(site$collection_dir[1]))) as.character(site$collection_dir[1]) else Sys.getenv("COPS_COLLECTION_DIR", "/etc/cops-hpc-ops/collection")
COPS_STATE_DIR <- file.path(COPS_COLLECTION_DIR, "state")
COPS_IPMI_DIR <- file.path(COPS_COLLECTION_DIR, "ipmi")
COPS_SSH_DIR <- file.path(COPS_COLLECTION_DIR, "ssh")
COPS_SLURM_DIR <- file.path(COPS_COLLECTION_DIR, "slurm")
COPS_NODES_DIR <- file.path(COPS_COLLECTION_DIR, "nodes")
COPS_IB_DIR <- file.path(COPS_COLLECTION_DIR, "ib")
COPS_MERGED_DIR <- file.path(COPS_COLLECTION_DIR, "merged")
COPS_RACKS_PATH <- Sys.getenv("COPS_RACKS_FILE",
                             Sys.getenv("COPS_RACKS", "/opt/COPS/config/racks.csv"))
# Management-side BMC credential store path — used ONLY by the explicit
# OOB control plane (R/services/oob_service.R) for operator-triggered
# FreeIPMI OOB actions.  No telemetry/collection path reads it.
COPS_BMC_CREDS <- if (!is.null(site$bmc_creds_file) && nzchar(as.character(site$bmc_creds_file[1]))) as.character(site$bmc_creds_file[1]) else Sys.getenv("COPS_BMC_CREDS_FILE",
                                                                                                                                                          Sys.getenv("COPS_BMC_CREDS", "/etc/cops-hpc/bmc_creds.json"))

COPS_MAX_AGE_SECONDS <- suppressWarnings(as.numeric(Sys.getenv("COPS_COLLECTION_MAX_AGE_SECONDS", "300")))
if (is.na(COPS_MAX_AGE_SECONDS) || COPS_MAX_AGE_SECONDS < 1) COPS_MAX_AGE_SECONDS <- 300

# Power readings plus normalized BMC availability states.  Historical
# records may still carry "bmc_unreachable"/"redfish_unavailable" — the
# validators accept them, but no current producer emits them.
COPS_POWER_STATES <- c("on", "off", "unknown", "bmc_unreachable",
                      "redfish_unavailable", "unsupported", "not_supported",
                      "tool_missing", "device_missing", "permission_denied",
                      "timeout", "command_failed", "agent_offline",
                      "oob_not_configured", "hardware_unavailable")
cops_source_max_age <- function(source) {
  # The agent sweep runs on the slower node cadence; its freshness window must
  # exceed that interval or healthy live records appear STALE between runs.
  # "ssh" is still the agent-payload OS domain — same sweep, same window.
  # "ipmi" is now the OOB FreeIPMI sweep domain: it runs on the full-refresh
  # cadence (~15 min) and the fleet sweep itself takes ~15 min, rewriting
  # every record only at completion — the newest record legitimately ages
  # ~30 min inside a healthy steady state, plus another interval when a
  # sweep is killed and relaunched.  Its window must span interval +
  # duration + one missed cycle (≈3600s) or power/PSU data vanishes
  # fleet-wide every cycle.  Per-node failed records still report "failed"
  # immediately; the window governs only how old a COLLECTED record may be.
  # Slurm nominally runs on the fast cycle (~2 min) but a multi-cluster
  # collection itself takes ~2 min and interactive refresh requests defer
  # whole ticks — observed healthy start-to-start spacing reaches ~7 min.
  # The window must span interval + duration + one missed cycle (≈600s)
  # or drained nodes flip to scheduler_stale/scheduler_untrusted mid-gap
  # and power actions fail on nodes that are verifiably drained.
  defaults <- c(agent = 1200, ipmi = 3600, ssh = 1200, slurm = 600)
  fallback <- if (source %in% names(defaults)) defaults[[source]] else COPS_MAX_AGE_SECONDS
  value <- suppressWarnings(as.numeric(Sys.getenv(paste0("COPS_", toupper(source), "_MAX_AGE_SECONDS"),
                                                   as.character(fallback))))
  if (is.na(value) || value < 1) fallback else value
}

# ---------------------------------------------------------------------------
# Directory helpers
# ---------------------------------------------------------------------------

cops_ensure_collection_dirs <- function() {
  for (d in c(COPS_COLLECTION_DIR, COPS_STATE_DIR, COPS_IPMI_DIR, COPS_SSH_DIR,
               COPS_SLURM_DIR, COPS_NODES_DIR, COPS_MERGED_DIR, COPS_IB_DIR)) {
    dir.create(d, showWarnings = FALSE, recursive = TRUE)
  }
}

cops_write_json_atomic <- function(value, path) {
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = paste0(".", basename(path), "."), tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(jsonlite::toJSON(value, auto_unbox = TRUE, pretty = TRUE,
                              null = "null", na = "null"), tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("cannot atomically replace ", path)
}

#' Atomically write pre-serialized JSON text (used where the caller already
#' holds the serialized form and re-serializing would double the cost).
cops_write_text_atomic <- function(text, path) {
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = paste0(".", basename(path), "."), tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(text, tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("cannot atomically replace ", path)
  invisible(path)
}

# Collection writers share one directory lock regardless of whether they were
# started by the recurring daemon, the full-fetch UI, or a single-node drawer
# refresh. The lock contains the owning PID so an abandoned directory can be
# reclaimed without allowing two live publishers to overlap.
# Raised when a different live collector legitimately holds the lease.  UI and
# fetch code catch this class and report WAITING instead of a failed job.
cops_collection_busy_error <- function(lease = NULL, reason = "ok") {
  structure(class = c("cops_collection_busy", "error", "condition"),
            list(message = "collection already running",
                 lease = lease, lease_reason = reason))
}

# @param wait_sec  poll for the active lease to release before failing; the
#   merge critical section uses this so a Slurm publish can wait out an
#   in-progress node merge instead of erroring.
cops_collection_lock_acquire <- function(
    lock_dir = file.path(COPS_COLLECTION_DIR, ".collect.lock"),
    stale_hours = 6, source = "collection", run_id = NULL, wait_sec = 0,
    origin = cops_collection_origin()) {
  if (is.null(run_id)) run_id <- cops_collection_run_id()
  cops_ensure_collection_dirs()
  dir.create(dirname(lock_dir), showWarnings = FALSE, recursive = TRUE)
  deadline <- Sys.time() + wait_sec
  acquire <- function() {
    if (!dir.create(lock_dir, showWarnings = FALSE, recursive = FALSE)) return(FALSE)
    writeLines(as.character(Sys.getpid()), file.path(lock_dir, "pid"))
    cops_collection_lease_write(lock_dir, run_id = run_id, source = source,
                                origin = origin)
    TRUE
  }
  repeat {
    if (acquire()) return(lock_dir)
    st <- cops_collection_lease_status(lock_dir, legacy_stale_hours = stale_hours)
    if (st$active) {
      if (Sys.time() >= deadline) {
        stop(cops_collection_busy_error(st$lease, st$reason))
      }
      Sys.sleep(0.5)
      next
    }
    # stale or stuck lease — reclaim it; never kill the (possibly still
    # running) process, the filesystem boundary is what we own.
    unlink(lock_dir, recursive = TRUE)
    if (acquire()) return(lock_dir)
    if (Sys.time() >= deadline) stop(cops_collection_busy_error(st$lease, "reclaim_race"))
    Sys.sleep(0.5)
  }
}

cops_collection_lock_release <- function(lock_dir) {
  if (is.null(lock_dir) || !nzchar(lock_dir) || !cops_fs_dir_exists(lock_dir)) {
    return(invisible(FALSE))
  }
  owner_file <- file.path(lock_dir, "pid")
  owner <- suppressWarnings(as.integer(if (cops_fs_exists(owner_file))
    readLines(owner_file, warn = FALSE, n = 1) else NA_character_))
  mine <- !is.na(owner) && identical(owner, as.integer(Sys.getpid()))
  run_id <- .cops_collection_leases[[lock_dir]]
  lease <- cops_collection_lease_read(lock_dir)
  if (!is.null(lease) && !is.null(run_id) &&
      nzchar(cops_or_dash(lease$run_id, "")) && !identical(lease$run_id, run_id)) {
    mine <- FALSE  # lease was reclaimed by a newer owner
  }
  if (mine) {
    if (exists(lock_dir, envir = .cops_collection_leases, inherits = FALSE)) {
      rm(list = lock_dir, envir = .cops_collection_leases)
    }
    unlink(lock_dir, recursive = TRUE)
    return(invisible(TRUE))
  }
  invisible(FALSE)
}

cops_collection_run_id <- function(now = Sys.time(), pid = Sys.getpid()) {
  stamp <- format(as.POSIXct(now, tz = "UTC"), "%Y%m%dT%H%M%S", tz = "UTC")
  entropy <- sprintf("%08x", sample.int(.Machine$integer.max, 1L))
  sprintf("%s-%d-%s", stamp, as.integer(pid), entropy)
}

# ---------------------------------------------------------------------------
# Collection lease
# ---------------------------------------------------------------------------
# A lock directory alone proves nothing: PID existence is not ownership, and a
# recycled PID must never validate a dead collector's lock.  Each lock carries
# a lease.json naming the owning run, the process start time (from
# /proc/<pid>/stat, immune to PID reuse), the process identity, and a
# heartbeat the collector refreshes while it works.
#
# Lease states:
#   none    no lock directory
#   active  owner PID alive, start time matches, identity is a collector,
#           heartbeat fresh
#   stale   owner gone / PID reused / identity mismatch — safe to reclaim
#   stuck   owner alive but heartbeat aged out — explicit diagnostic state,
#           never silently keeps the UI in SYNC

COPS_COLLECTION_LEASE_TTL <- suppressWarnings(as.integer(
  Sys.getenv("COPS_COLLECTION_LEASE_TTL", "600")))
if (is.na(COPS_COLLECTION_LEASE_TTL) || COPS_COLLECTION_LEASE_TTL < 30) {
  COPS_COLLECTION_LEASE_TTL <- 600L
}

# run_id per lock dir for leases owned by THIS process.
.cops_collection_leases <- new.env(parent = emptyenv())

# Lease origin: which class of caller owns a collection lease.
#   "interactive" — operator-requested work (FETCH DATA, single-node drawer
#                   refresh, live SEL read)
#   "scheduled"   — the supervised background daemon cycle (bin/cops-refresh
#                   exports COPS_COLLECTION_ORIGIN=scheduled)
# Anything unset or unrecognized normalizes to "interactive" so a foreign or
# legacy lock can never silently masquerade as routine background work.  This
# follows the local Sys.getenv tuning-knob convention used elsewhere in this
# file (COPS_COLLECTION_LEASE_TTL, COPS_RAW_PARSE_WORKERS).
cops_collection_origin <- function(
    value = Sys.getenv("COPS_COLLECTION_ORIGIN", "interactive")) {
  if (is.null(value) || length(value) == 0L || is.na(value[1L])) {
    return("interactive")
  }
  if (identical(tolower(as.character(value)[1L]), "scheduled")) {
    "scheduled"
  } else {
    "interactive"
  }
}

# Field 22 of /proc/<pid>/stat (starttime in jiffies). comm may contain spaces
# or parens, so fields are parsed after the last ')'.
cops_proc_start_time <- function(pid) {
  stat <- tryCatch(readLines(file.path("/proc", as.character(pid), "stat"),
                             n = 1L, warn = FALSE), error = function(e) "")
  if (length(stat) == 0L || !nzchar(stat)) return(NA_character_)
  rest <- sub("^.*\\) ", "", stat)
  fields <- strsplit(rest, " ", fixed = TRUE)[[1L]]
  if (length(fields) < 20L) return(NA_character_)
  fields[20L]
}

cops_proc_identity <- function(pid) {
  comm <- tryCatch(readLines(file.path("/proc", as.character(pid), "comm"),
                             n = 1L, warn = FALSE), error = function(e) "")
  if (length(comm) && nzchar(comm[1L])) return(comm[1L])
  tryCatch({
    bytes <- readBin(file.path("/proc", as.character(pid), "cmdline"),
                     "raw", n = 4096)
    bytes <- bytes[bytes != as.raw(0)]
    if (length(bytes)) rawToChar(bytes) else ""
  }, error = function(e) "")
}

# Collector processes are Rscript/R running cops-collect/cops-fetch-missing,
# or mcparallel forked children (comm "R").  A live PID that is clearly not a
# collector (e.g. a daemon that reused the PID) fails this check.
cops_proc_is_collector <- function(identity) {
  identity <- tolower(cops_or_dash(identity, ""))
  if (!nzchar(identity)) return(TRUE)  # /proc unreadable — start-time check stands
  grepl("(^|[^a-z])(r|Rscript|Rterm)([^a-z]|$)|cops", identity, perl = TRUE)
}

cops_collection_lease_path <- function(lock_dir) file.path(lock_dir, "lease.json")

cops_collection_lease_write <- function(lock_dir, run_id, phase = "init",
                                        source = "collection",
                                        origin = cops_collection_origin()) {
  pid <- Sys.getpid()
  lease <- list(
    run_id = run_id,
    pid = pid,
    pid_start_time = cops_proc_start_time(pid),
    process = cops_proc_identity(pid),
    source = source,
    phase = phase,
    origin = cops_collection_origin(origin),
    hostname = cops_or_dash(Sys.info()[["nodename"]], ""),
    started_at = cops_timestamp(),
    heartbeat_at = cops_timestamp()
  )
  cops_write_json_atomic(lease, cops_collection_lease_path(lock_dir))
  .cops_collection_leases[[lock_dir]] <- run_id
  invisible(lease)
}

cops_collection_lease_read <- function(lock_dir) {
  path <- cops_collection_lease_path(lock_dir)
  if (!cops_fs_exists(path)) return(NULL)
  tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE), error = function(e) NULL)
}

.cops_lease_heartbeat_last <- new.env(parent = emptyenv())
COPS_LEASE_HEARTBEAT_MIN_INTERVAL <- 2

# Refresh heartbeat for leases owned by this process.  Called from the
# source-state/progress writers so long sweeps prove liveness continuously.
# Throttled per lock dir; a phase change always writes.
cops_collection_lease_heartbeat <- function(lock_dir = NULL, phase = NULL,
                                            force = FALSE) {
  dirs <- if (!is.null(lock_dir)) lock_dir else
    ls(.cops_collection_leases, all.names = TRUE)
  for (d in dirs) {
    if (!cops_fs_dir_exists(d)) next
    run_id <- .cops_collection_leases[[d]]
    lease <- cops_collection_lease_read(d)
    if (is.null(lease)) next
    if (!identical(as.integer(lease$pid), as.integer(Sys.getpid()))) next
    if (!is.null(run_id) && nzchar(cops_or_dash(lease$run_id, "")) &&
        !identical(lease$run_id, run_id)) next
    now <- as.numeric(Sys.time())
    last <- .cops_lease_heartbeat_last[[d]]
    phase_changed <- !is.null(phase) && !identical(lease$phase, phase)
    if (!force && !phase_changed && !is.null(last) &&
        (now - last) < COPS_LEASE_HEARTBEAT_MIN_INTERVAL) next
    if (!is.null(phase)) lease$phase <- phase
    lease$heartbeat_at <- cops_timestamp()
    tryCatch({
      cops_write_json_atomic(lease, cops_collection_lease_path(d))
      .cops_lease_heartbeat_last[[d]] <- now
    }, error = function(e) cops_swallow_log("lease heartbeat", e))
  }
  invisible(TRUE)
}

cops_collection_lease_status <- function(
    lock_dir = file.path(COPS_COLLECTION_DIR, ".collect.lock"),
    ttl = COPS_COLLECTION_LEASE_TTL,
    legacy_stale_hours = 6) {
  res <- function(state, reason, lease = NULL) {
    # origin is only meaningful while the lease is active; a legacy pid-only
    # lock (no lease.json) is treated as "interactive" so it still surfaces as
    # foreground SYNC rather than being silently ignored.
    list(state = state, active = identical(state, "active"),
         reason = reason, lease = lease, lock_dir = lock_dir,
         origin = if (!isTRUE(identical(state, "active"))) NULL
                  else cops_collection_origin(
                    if (is.list(lease)) lease$origin else NULL))
  }
  if (!cops_fs_dir_exists(lock_dir)) return(res("none", "no_lock"))

  lease <- cops_collection_lease_read(lock_dir)
  owner_file <- file.path(lock_dir, "pid")
  owner <- suppressWarnings(as.integer(
    if (cops_fs_exists(owner_file)) readLines(owner_file, warn = FALSE, n = 1L)
    else NA_character_))
  pid <- suppressWarnings(as.integer(lease$pid %||% NA_character_)[1L])
  if (is.na(pid)) pid <- owner
  if (is.na(pid) || !cops_fs_exists(file.path("/proc", as.character(pid)))) {
    return(res("stale", "owner_exited", lease))
  }

  if (is.null(lease)) {
    # Legacy pid-only lock (pre-lease writers).  Still requires the lock dir
    # itself to be fresh — an ancient dir with a recycled PID is stale.
    info <- file.info(lock_dir)
    age_h <- suppressWarnings(as.numeric(
      difftime(Sys.time(), info$mtime, units = "hours")))
    if (!is.na(age_h) && age_h > legacy_stale_hours) {
      return(res("stale", "legacy_lock_expired"))
    }
    return(res("active", "legacy_pid_only"))
  }

  recorded_start <- cops_or_dash(lease$pid_start_time, "")
  if (nzchar(recorded_start) && recorded_start != "NA") {
    live_start <- cops_proc_start_time(pid)
    if (!is.na(live_start) && !identical(live_start, recorded_start)) {
      return(res("stale", "pid_reused", lease))
    }
  }
  live_identity <- cops_proc_identity(pid)
  if (!cops_proc_is_collector(live_identity)) {
    return(res("stale", "pid_identity_mismatch", lease))
  }
  heartbeat <- cops_parse_timestamp(cops_or_dash(lease$heartbeat_at, ""))
  if (is.na(heartbeat)) {
    heartbeat <- suppressWarnings(file.info(cops_collection_lease_path(lock_dir))$mtime)
  }
  hb_age <- suppressWarnings(as.numeric(difftime(Sys.time(), heartbeat, units = "secs")))
  if (is.finite(hb_age) && hb_age > ttl) {
    return(res("stuck", "heartbeat_stale", lease))
  }
  res("active", "ok", lease)
}

# All lease dirs a UI/diagnostic should consult: node/full collection, the
# Slurm-only fast cycle, and the short merge publish window.
cops_collection_lock_dirs <- function() {
  file.path(COPS_COLLECTION_DIR,
            c(".collect.lock", ".collect.lock.slurm", ".collect.lock.merge"))
}

#' Aggregate lease view across every collection scope.
#' state: "none" | "active" | "stuck" | "stale" (worst non-active wins).
#' foreground: any ACTIVE lease whose origin is not "scheduled" — interactive
#'   work the operator is waiting on (drives the SYNC badge).
#' background: any ACTIVE lease whose origin is "scheduled" — routine daemon
#'   cycles; these surface as per-source RUNNING chips, never a global SYNC.
#' stuck: the aggregate state is "stuck".
cops_collection_status <- function(ttl = COPS_COLLECTION_LEASE_TTL) {
  leases <- lapply(cops_collection_lock_dirs(), cops_collection_lease_status,
                   ttl = ttl)
  names(leases) <- basename(cops_collection_lock_dirs())
  states <- vapply(leases, function(x) x$state, character(1))
  state <- if (any(states == "active")) "active"
           else if (any(states == "stuck")) "stuck"
           else if (any(states == "stale")) "stale" else "none"
  origins <- vapply(leases, function(x) {
    if (isTRUE(x$active)) cops_or_dash(x$origin, "interactive") else ""
  }, character(1))
  list(state = state, active = identical(state, "active"),
       foreground = any(origins != "" & origins != "scheduled"),
       background = any(origins == "scheduled"),
       stuck = identical(state, "stuck"),
       leases = leases)
}

#' Reduce the background-collection inputs to the badge state shown in the
#' app bar.  Pure decision helper so the SYNC/LIVE/STUCK contract stays
#' testable without a Shiny session:
#'   "sync"  an INTERACTIVE collection/publication is in flight (the operator
#'           is waiting on it: FETCH DATA, drawer refresh, live SEL read)
#'   "stuck" a live lease's heartbeat aged out — explicit diagnostic state
#'   "live"  no interactive work; routine scheduled cycles only surface as
#'           per-source RUNNING chips, never a global SYNC
#' The decision is purely lease-derived: a terminal fetch_status.json record
#' (done/failed) can never hold the badge in SYNC, and the caller separately
#' uses that record only to surface the transient done/failed detail.
cops_snapshot_badge_state <- function(fetch_active, coll,
                                      fetch_stuck = FALSE) {
  if (isTRUE(fetch_active) || isTRUE(coll$foreground)) return("sync")
  if (isTRUE(fetch_stuck) || isTRUE(coll$stuck) ||
      identical(coll$state, "stuck")) {
    return("stuck")
  }
  "live"
}

#' Attach last-known-good power evidence without presenting it as current.
#'
#' Current collection state remains authoritative.  A failed attempt is still
#' written as failed, while the last successful on/off observation is retained
#' in separately labeled fields for operator diagnosis and history.
cops_ipmi_with_last_known <- function(record, previous = NULL) {
  scalar <- function(value, default = "") {
    if (is.null(value) || length(value) == 0L || is.list(value)) return(default)
    value <- as.character(value[[1L]])
    if (is.na(value) || !nzchar(value)) default else value
  }
  current_power <- tolower(scalar(record$power, "unknown"))
  if (current_power %in% c("on", "off")) {
    # A successful reading is already current evidence. Do not duplicate it
    # into the historical fields shown only when the current attempt fails.
    record$last_known_power_state <- NULL
    record$last_known_power_at <- NULL
    return(record)
  }
  if (!is.null(previous) && is.list(previous)) {
    previous_power <- tolower(scalar(previous$last_known_power_state,
                                      scalar(previous$power, "")))
    previous_at <- scalar(previous$last_known_power_at,
                          scalar(previous$collected_at, ""))
    if (previous_power %in% c("on", "off")) {
      record$last_known_power_state <- previous_power
      record$last_known_power_at <- previous_at
    }
  }
  record
}

# Replace records for workers that never produced output with current, explicit
# failure evidence. Preserve last-known-good power only as historical context;
# it must never make an incomplete generation look healthy.
cops_write_missing_node_records <- function(hosts, reason = "worker_did_not_complete",
                                             collected_at = cops_timestamp()) {
  hosts <- unique(vapply(hosts, function(host) {
    valid <- cops_validate_node(host)
    if (is.null(valid)) "" else valid
  }, character(1)))
  hosts <- hosts[nzchar(hosts)]
  for (host in hosts) {
    ipmi_path <- file.path(COPS_IPMI_DIR, paste0(host, ".json"))
    previous_ipmi <- if (cops_fs_exists(ipmi_path)) tryCatch(
      jsonlite::fromJSON(ipmi_path, simplifyVector = FALSE), error = function(e) NULL) else NULL
    # Preserve the last known telemetry snapshot so rack power, thermal and FRU
    # data survive a partial or failed full cycle without being zeroed out. The
    # record is still explicitly marked failed so health rendering stays honest.
    preserve <- c("sdr", "sensors", "fru", "mc_info", "sel", "temperatures",
                  "bmc_ip", "bmc_user", "last_known_power_state",
                  "last_known_power_at", "collected_at")
    failed_ipmi <- list(
      hostname = host, state = "failed", power = "unknown",
      collected_at = collected_at, error = reason)
    if (!is.null(previous_ipmi) && is.list(previous_ipmi)) {
      for (field in preserve) {
        if (!is.null(previous_ipmi[[field]])) failed_ipmi[[field]] <- previous_ipmi[[field]]
      }
      if (nzchar(cops_or_dash(previous_ipmi$collected_at, ""))) {
        failed_ipmi$collected_at <- previous_ipmi$collected_at
      }
    }
    failed_ipmi <- cops_ipmi_with_last_known(failed_ipmi, previous_ipmi)
    cops_write_json_atomic(failed_ipmi, ipmi_path)
    cops_write_json_atomic(list(
      hostname = host, state = "failed", ssh_status = "service_error",
      reachable = FALSE, collected_at = collected_at, error = reason),
      file.path(COPS_SSH_DIR, paste0(host, ".json")))
  }
  invisible(hosts)
}

cops_timestamp <- function() format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

cops_parse_timestamp <- function(x) {
  if (is.null(x) || !nzchar(x)) return(as.POSIXct(NA))
  as.POSIXct(sub("Z$", "", x), format = "%Y-%m-%dT%H:%M:%S", tz = "UTC")
}

cops_record_state <- function(record, max_age = COPS_MAX_AGE_SECONDS,
                              now = Sys.time(), generation_start = NULL) {
  if (is.null(record)) return("missing")
  state <- if (is.null(record$state)) "missing" else as.character(record$state)[1]
  if (identical(state, "failed")) return("failed")
  if (!state %in% c("done", "collected")) return(state)

  limit <- suppressWarnings(as.numeric(max_age)[1])
  collected <- cops_parse_timestamp(cops_clean_scalar(record$collected_at))
  current <- as.POSIXct(now, tz = "UTC")
  if (!is.finite(limit) || limit < 1 || is.na(collected) || is.na(current)) {
    return("stale")
  }
  age <- as.numeric(difftime(current, collected, units = "secs"))
  # A large future timestamp is malformed clock evidence, not fresh data.
  if (!is.finite(age) || age < -60) return("stale")
  if (age <= limit) return("collected")
  # Fleet-wide agent sweeps can outlast the freshness window: a record
  # produced during the current collection generation is still the newest
  # evidence and must not be downgraded while that generation completes.
  # The generation itself must still be recent — when sweeps stop entirely
  # the window bound applies and everything goes stale honestly.
  if (!is.null(generation_start)) {
    gen_start <- suppressWarnings(tryCatch(as.POSIXct(generation_start, tz = "UTC"),
      error = function(e) as.POSIXct(NA, tz = "UTC")))
    gen_age <- if (is.na(gen_start)) Inf else
      as.numeric(difftime(current, gen_start, units = "secs"))
    if (!is.na(gen_start) && is.finite(gen_age) && gen_age <= limit * 3 &&
        collected >= gen_start - 30) return("collected")
  }
  "stale"
}

#' Start time of the current/most-recent agent sweep generation, parsed from
#' the run_id recorded in state/agent.json (format "YYYYMMDDTHHMMSS-pid-hex",
#' stamped in UTC when the lease was acquired).  NA when unavailable.
cops_agent_generation_start <- function() {
  states <- cops_read_source_states()
  rid <- cops_or_dash(states[["agent"]]$run_id, "")
  stamp <- sub("-.*$", "", rid)
  if (nchar(stamp) != 15L) return(as.POSIXct(NA_real_, origin = "1970-01-01", tz = "UTC"))
  suppressWarnings(as.POSIXct(strptime(stamp, "%Y%m%dT%H%M%S", tz = "UTC")))
}

# ---------------------------------------------------------------------------
# Source-state tracking
# ---------------------------------------------------------------------------

#' run_id of a collection lease owned by this process, or "" when none.
cops_collection_current_run_id <- function() {
  ids <- ls(.cops_collection_leases, all.names = TRUE)
  if (length(ids) == 0L) return("")
  cops_or_dash(.cops_collection_leases[[ids[1L]]], "")
}

cops_write_source_state <- function(source, state, current = 0, total = 0,
                                   nodes = 0, message = "") {
  cops_ensure_collection_dirs()
  path <- file.path(COPS_STATE_DIR, paste0(source, ".json"))
  status <- list(
    source = source,
    state = state,
    current = current,
    total = total,
    nodes = nodes,
    message = message,
    run_id = cops_collection_current_run_id(),
    updated_at = cops_timestamp()
  )
  cops_write_json_atomic(status, path)
  cops_collection_lease_heartbeat(phase = paste(source, state))
}

# Per-node loops call this hundreds of times.  Writing every call turns a fast
# in-memory pass into hundreds of atomic file replacements, so throttle to a
# UI-relevant cadence.  The final call of a loop must pass force = TRUE.
COPS_PROGRESS_MIN_INTERVAL <- 0.35
.cops_progress_last <- new.env(parent = emptyenv())

cops_write_source_progress <- function(source, state, current = 0, total = 0,
                                      nodes = 0, message = "", force = FALSE) {
  now <- as.numeric(Sys.time())
  last <- .cops_progress_last[[source]]
  if (!force && !is.null(last) && (now - last) < COPS_PROGRESS_MIN_INTERVAL) {
    return(invisible(FALSE))
  }
  .cops_progress_last[[source]] <- now
  cops_write_source_state(source, state, current = current, total = total,
                         nodes = nodes, message = message)
  invisible(TRUE)
}

cops_read_source_states <- function() {
  states <- list()
  if (!cops_fs_dir_exists(COPS_STATE_DIR)) return(states)
  for (f in list.files(COPS_STATE_DIR, pattern = "\\.json$", full.names = TRUE)) {
    key <- tools::file_path_sans_ext(basename(f))
    states[[key]] <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                              error = function(e) list(state = "unknown"))
  }
  states
}

cops_source_needs_refresh <- function(source, max_age = COPS_MAX_AGE_SECONDS) {
  states <- cops_read_source_states()
  st <- states[[source]]
  if (is.null(st) || is.null(st$state)) return(TRUE)
  if (identical(st$state, "not_configured")) return(FALSE)
  if (!st$state %in% c("done", "collected")) return(TRUE)
  if (is.null(st$updated_at)) return(TRUE)
  age <- as.numeric(difftime(Sys.time(), cops_parse_timestamp(st$updated_at), units = "secs"))
  if (is.na(age)) return(TRUE)
  age > max_age
}

# ---------------------------------------------------------------------------
# Live fetch-progress tracking (one-button "FETCH DATA" UI)
# ---------------------------------------------------------------------------

COPS_FETCH_PROGRESS_MIN_INTERVAL <- 0.15
COPS_FETCH_PROGRESS_EVENT_LIMIT <- 60L
.cops_fetch_progress <- new.env(parent = emptyenv())

cops_fetch_progress_path <- function(name) {
  dir <- .cops_fetch_progress$dir
  if (is.null(dir) || !nzchar(dir)) dir <- getwd()
  file.path(dir, "config", name)
}

# The FETCH DATA lock is always interactive work; its path is overridable so
# tests and the UI-verify fixture can sandbox it away from /run.
cops_fetch_lock_dir <- function() {
  Sys.getenv("COPS_FETCH_LOCK", "/run/cops-fetch-missing.lock")
}

cops_fetch_process_active <- function(lock_dir = cops_fetch_lock_dir()) {
  isTRUE(cops_collection_lease_status(lock_dir)$active)
}

#' Classify fetch_status.json for the UI waiter that owns `request_id`.
#'
#' The status file is shared across runs: a record only applies to the waiter
#' when its request_id matches the id the spawned collector was given.  A
#' foreign or stale record (a previous run's "done", a manual CLI fetch) must
#' never finish this job — that was the premature-DONE race where the waiter's
#' first poll ran before the spawned collector had acquired its lease.  A
#' missing/foreign record while no fetch lease is held means the collector
#' either is still booting or died before reporting.
#'
#' Returns list(kind, progress, detail) with kind in:
#'   starting | running | waiting | done | failed | stale_waiter | exited
cops_fetch_status_classify <- function(st, request_id, active,
                                       status_age = NA_real_, elapsed = 0,
                                       stale_after = 60) {
  ours <- nzchar(request_id) && is.list(st) &&
    identical(cops_clean_scalar(st$request_id, ""), request_id)
  if (!ours) {
    if (!isTRUE(active) && elapsed > stale_after) {
      return(list(kind = "exited", progress = 0,
                  detail = "Collection process exited before reporting"))
    }
    return(list(kind = "starting", progress = 0.02,
                detail = "Starting collection"))
  }
  state <- cops_clean_scalar(st$state, "running")
  detail <- cops_or_dash(st$message, "")
  if (!nzchar(detail)) detail <- "collecting..."
  if (identical(state, "waiting")) {
    # A waiter that died mid-queue leaves a stale "waiting" status behind.
    if (!isTRUE(active) && (is.na(status_age) || status_age > stale_after)) {
      return(list(kind = "stale_waiter", progress = 0,
                  detail = "Collection waiter exited before acquiring the collection lease"))
    }
    return(list(kind = "waiting", progress = 0.02, detail = detail))
  }
  if (state %in% c("done", "failed") && !isTRUE(active)) {
    return(list(kind = state, progress = 1, detail = detail))
  }
  current <- suppressWarnings(as.integer(st$current)[1])
  total <- suppressWarnings(as.integer(st$total)[1])
  if (any(is.na(c(current, total))) || total <= 0L) {
    current <- 0L
    total <- 5L
  }
  list(kind = "running", progress = min(current / total, 0.95),
       detail = detail)
}

cops_fetch_progress_reconcile <- function(
    progress,
    progress_path = cops_config_file("fetch_progress_summary.json"),
    status_path = cops_config_file("fetch_status.json"),
    snapshot_path = file.path(COPS_MERGED_DIR, "all.json"),
    lock_dir = cops_fetch_lock_dir(),
    stale_after = 15,
    now = Sys.time(),
    persist = TRUE) {
  if (is.null(progress)) return(NULL)
  state <- cops_clean_scalar(progress$state, "running")
  if (state %in% c("done", "failed") || cops_fetch_process_active(lock_dir)) return(progress)

  updated_epoch <- suppressWarnings(as.numeric(progress$updated_epoch)[1])
  if (!is.finite(updated_epoch)) {
    updated_time <- cops_parse_timestamp(cops_clean_scalar(progress$updated_at))
    updated_epoch <- suppressWarnings(as.numeric(updated_time))
  }
  age <- if (is.finite(updated_epoch)) as.numeric(now) - updated_epoch else Inf
  if (is.finite(age) && age < stale_after) return(progress)

  total <- suppressWarnings(as.integer(progress$total)[1])
  finished <- suppressWarnings(as.integer(progress$finished)[1])
  if (is.na(total)) total <- 0L
  if (is.na(finished)) finished <- 0L
  started <- cops_parse_timestamp(cops_clean_scalar(progress$started_at))
  snapshot_info <- if (cops_fs_exists(snapshot_path)) file.info(snapshot_path) else NULL
  snapshot_fresh <- !is.null(snapshot_info) && !is.na(snapshot_info$mtime) &&
    (is.na(started) || snapshot_info$mtime >= started)
  complete <- total > 0L && finished >= total && snapshot_fresh
  message <- if (complete) {
    "Collection complete — latest data-center snapshot is available"
  } else {
    "Collection process stopped before the snapshot completed"
  }

  progress$state <- if (complete) "done" else "failed"
  progress$phase <- if (complete) "Collection complete" else "Collection interrupted"
  progress$phase_key <- "complete"
  progress$phase_index <- 5L
  progress$active <- list()
  progress$pending <- max(0L, total - finished)
  if (is.null(progress$counts)) progress$counts <- list()
  progress$counts$active <- 0L
  progress$counts$pending <- progress$pending
  progress$eta_seconds <- NULL
  progress$message <- message
  progress$updated_at <- format(now, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  progress$updated_epoch <- as.numeric(now)
  events <- if (is.null(progress$events)) list() else progress$events
  events[[length(events) + 1L]] <- list(
    ts = progress$updated_at, node = "Pipeline",
    state = if (complete) "completed" else "failed", message = message)
  progress$events <- tail(events, 30L)

  owner_file <- file.path(lock_dir, "pid")
  owner <- suppressWarnings(as.integer(if (cops_fs_exists(owner_file)) {
    readLines(owner_file, n = 1, warn = FALSE)
  } else NA_character_))
  # A lock dir whose lease fails validation (dead owner, reused PID, stale
  # heartbeat) is reclaimed — never allowed to masquerade as a live fetch.
  if (cops_fs_dir_exists(lock_dir) &&
      !isTRUE(cops_collection_lease_status(lock_dir)$active)) {
    unlink(lock_dir, recursive = TRUE)
  }

  if (isTRUE(persist)) {
    cops_write_text_atomic(
      jsonlite::toJSON(progress, auto_unbox = TRUE, null = "null", na = "null"),
      progress_path)
    status <- if (cops_fs_exists(status_path)) {
      tryCatch(jsonlite::fromJSON(status_path, simplifyVector = FALSE), error = function(e) list())
    } else list()
    snapshot_nodes <- if (snapshot_fresh) {
      snapshot <- tryCatch(jsonlite::fromJSON(snapshot_path, simplifyVector = FALSE),
                           error = function(e) NULL)
      if (!is.null(snapshot$nodes)) length(snapshot$nodes) else total
    } else total
    status$state <- progress$state
    status$phase <- "complete"
    status$current <- if (complete) 5L else 0L
    status$total <- 5L
    status$nodes <- snapshot_nodes
    status$message <- message
    status$updated_at <- progress$updated_at
    cops_write_json_atomic(status, status_path)
  }
  progress
}

cops_fetch_phase_key <- function(phase = "", source = "") {
  phase <- tolower(cops_clean_scalar(phase))
  source <- tolower(cops_clean_scalar(source))
  if (grepl("complete|finished|done", phase)) return("complete")
  if (grepl("merge|snapshot", phase)) return("merge")
  if (source == "slurm" || grepl("slurm|scheduler", phase)) return("scheduler")
  if (source %in% c("ipmi", "ssh", "nodes") || grepl("node|ipmi|ssh|bmc|oob", phase)) return("nodes")
  "prepare"
}

cops_fetch_progress_init <- function(targets, dir = NULL, source = "all", phase = "pending") {
  if (is.null(targets) || length(targets) == 0) return(invisible(NULL))
  targets <- unique(as.character(targets))
  targets <- targets[nzchar(targets)]
  if (length(targets) == 0) return(invisible(NULL))
  now <- as.numeric(Sys.time())
  .cops_fetch_progress$enabled <- TRUE
  .cops_fetch_progress$dir <- if (is.null(dir)) getwd() else dir
  .cops_fetch_progress$run_id <- paste0(format(Sys.time(), "%Y%m%dT%H%M%OS3"), "-", Sys.getpid())
  .cops_fetch_progress$source <- source
  .cops_fetch_progress$phase <- phase
  .cops_fetch_progress$phase_key <- cops_fetch_phase_key(phase, source)
  .cops_fetch_progress$state <- "running"
  .cops_fetch_progress$total <- length(targets)
  .cops_fetch_progress$targets <- targets
  .cops_fetch_progress$nodes <- new.env(parent = emptyenv())
  .cops_fetch_progress$events <- list()
  .cops_fetch_progress$last_write <- NULL
  .cops_fetch_progress$started_epoch <- now
  .cops_fetch_progress$started_at <- cops_timestamp()
  .cops_fetch_progress$latest <- list(node = "", message = "")
  .cops_fetch_progress$message <- ""
  for (nm in .cops_fetch_progress$targets) {
    if (nzchar(nm)) {
      .cops_fetch_progress$nodes[[nm]] <- list(state = "pending", message = "", ts = cops_timestamp())
    }
  }
  cops_fetch_progress_write(force = TRUE)
  invisible(NULL)
}

cops_fetch_progress_set_phase <- function(phase, source = NULL, phase_key = NULL) {
  if (is.null(.cops_fetch_progress$enabled) || !.cops_fetch_progress$enabled) return(invisible(NULL))
  if (!is.null(source)) .cops_fetch_progress$source <- source
  previous <- .cops_fetch_progress$phase
  .cops_fetch_progress$phase <- phase
  .cops_fetch_progress$phase_key <- if (is.null(phase_key)) {
    cops_fetch_phase_key(phase, .cops_fetch_progress$source)
  } else phase_key
  if (!identical(previous, phase)) {
    .cops_fetch_progress$events[[length(.cops_fetch_progress$events) + 1L]] <- list(
      ts = cops_timestamp(), node = "Pipeline", state = "phase", message = phase)
  }
  cops_fetch_progress_write(force = TRUE)
  invisible(NULL)
}

cops_fetch_progress_set_state <- function(state = "running", message = "") {
  if (is.null(.cops_fetch_progress$enabled) || !.cops_fetch_progress$enabled) return(invisible(NULL))
  .cops_fetch_progress$state <- state
  .cops_fetch_progress$message <- message
  cops_fetch_progress_write(force = TRUE)
  invisible(NULL)
}

cops_fetch_progress_update <- function(node = NULL, nodes = NULL, state, message = "",
                                       phase = NULL, force = (state %in% c("collecting", "connecting", "queued")),
                                       record_events = TRUE) {
  if (is.null(.cops_fetch_progress$enabled) || !.cops_fetch_progress$enabled) return(invisible(NULL))
  if (!is.null(phase)) .cops_fetch_progress$phase <- phase
  now <- cops_timestamp()
  nms <- if (!is.null(nodes)) as.character(nodes) else if (!is.null(node) && nzchar(as.character(node))) as.character(node) else NULL
  if (is.null(nms) || length(nms) == 0) return(invisible(NULL))
  changed <- character(0)
  for (nm in nms) {
    if (!nzchar(nm)) next
    old <- .cops_fetch_progress$nodes[[nm]]
    if (!is.null(old) && identical(old$state, state) && identical(old$message, message)) next
    .cops_fetch_progress$nodes[[nm]] <- list(state = state, message = message, ts = now)
    changed <- c(changed, nm)
    if (isTRUE(record_events)) {
      .cops_fetch_progress$events[[length(.cops_fetch_progress$events) + 1L]] <- list(
        ts = now, node = nm, state = state, message = message)
    }
  }
  if (length(changed) > 0) {
    .cops_fetch_progress$latest <- list(
      node = changed[[length(changed)]],
      state = state,
      message = if (nzchar(message)) message else state
    )
  }
  ev <- .cops_fetch_progress$events
  if (length(ev) > COPS_FETCH_PROGRESS_EVENT_LIMIT) {
    ev <- tail(ev, COPS_FETCH_PROGRESS_EVENT_LIMIT)
  }
  .cops_fetch_progress$events <- ev
  if (length(changed) > 0 || isTRUE(force)) cops_fetch_progress_write(force = force)
  invisible(NULL)
}

cops_fetch_progress_done <- function(state = "done", message = "") {
  if (is.null(.cops_fetch_progress$enabled) || !.cops_fetch_progress$enabled) return(invisible(NULL))
  .cops_fetch_progress$state <- state
  .cops_fetch_progress$message <- message
  .cops_fetch_progress$phase <- if (identical(state, "done")) "Collection complete" else "Collection stopped"
  .cops_fetch_progress$phase_key <- "complete"
  cops_fetch_progress_write(force = TRUE)
  .cops_fetch_progress$enabled <- FALSE
  invisible(NULL)
}

cops_fetch_progress_snapshot <- function(now = as.numeric(Sys.time())) {
  if (is.null(.cops_fetch_progress$nodes)) return(NULL)

  active <- list()
  failed_workers <- list()
  counts <- list(completed = 0L, failed = 0L, timeout = 0L, unreachable = 0L)
  nms <- ls(.cops_fetch_progress$nodes)
  for (nm in nms) {
    rec <- .cops_fetch_progress$nodes[[nm]]
    if (rec$state %in% c("collecting", "connecting", "queued")) {
      active[[length(active) + 1L]] <- list(
        node = nm, state = rec$state, message = rec$message, ts = rec$ts)
    } else if (rec$state == "completed") {
      counts$completed <- counts$completed + 1L
    } else if (rec$state == "failed") {
      counts$failed <- counts$failed + 1L
      failed_workers[[length(failed_workers) + 1L]] <- list(
        node = nm, state = rec$state, message = rec$message, ts = rec$ts)
    } else if (rec$state == "timeout") {
      counts$timeout <- counts$timeout + 1L
      failed_workers[[length(failed_workers) + 1L]] <- list(
        node = nm, state = rec$state, message = rec$message, ts = rec$ts)
    } else if (rec$state == "unreachable") {
      counts$unreachable <- counts$unreachable + 1L
      failed_workers[[length(failed_workers) + 1L]] <- list(
        node = nm, state = rec$state, message = rec$message, ts = rec$ts)
    }
  }

  finished <- sum(unlist(counts), na.rm = TRUE)
  pending <- max(0L, .cops_fetch_progress$total - finished - length(active))
  started <- if (is.null(.cops_fetch_progress$started_epoch)) now else .cops_fetch_progress$started_epoch
  elapsed <- max(0, now - started)
  rate <- if (finished > 0L && elapsed > 0) finished / elapsed else 0
  eta <- if (rate > 0 && (pending + length(active)) > 0L) (pending + length(active)) / rate else NULL
  phase_order <- c(prepare = 1L, nodes = 2L, scheduler = 3L, merge = 4L, complete = 5L)
  phase_key <- cops_clean_scalar(.cops_fetch_progress$phase_key, "prepare")

  list(
    version = 2L,
    run_id = cops_clean_scalar(.cops_fetch_progress$run_id),
    state = if (is.null(.cops_fetch_progress$state)) "running" else .cops_fetch_progress$state,
    source = .cops_fetch_progress$source,
    phase = .cops_fetch_progress$phase,
    phase_key = phase_key,
    phase_index = if (phase_key %in% names(phase_order)) unname(phase_order[[phase_key]]) else 1L,
    phase_total = length(phase_order),
    total = .cops_fetch_progress$total,
    finished = finished,
    counts = c(counts, list(active = length(active), pending = pending)),
    active = as.list(active),
    failed_workers = failed_workers,
    pending = pending,
    latest = .cops_fetch_progress$latest,
    events = tail(.cops_fetch_progress$events, 30L),
    message = .cops_fetch_progress$message,
    started_at = .cops_fetch_progress$started_at,
    elapsed_seconds = round(elapsed, 1),
    rate_per_second = round(rate, 3),
    eta_seconds = if (is.null(eta)) NULL else round(eta),
    updated_at = cops_timestamp(),
    updated_epoch = now
  )
}

cops_fetch_progress_write <- function(force = FALSE) {
  now <- as.numeric(Sys.time())
  if (!force) {
    last <- .cops_fetch_progress$last_write
    if (!is.null(last) && (now - last) < COPS_FETCH_PROGRESS_MIN_INTERVAL) {
      return(invisible(FALSE))
    }
  }
  .cops_fetch_progress$last_write <- now
  summary <- cops_fetch_progress_snapshot(now)
  json <- jsonlite::toJSON(summary, auto_unbox = TRUE, null = "null", na = "null")
  cops_write_text_atomic(json, cops_fetch_progress_path("fetch_progress_summary.json"))
  # Per-node progress proves liveness — keep any lease this process owns fresh.
  cops_collection_lease_heartbeat(phase = cops_or_dash(.cops_fetch_progress$phase, ""))
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# Raw result processor — agent payload -> per-domain records
# ---------------------------------------------------------------------------

#' Fill the OS ("ssh" domain) record from parsed probe sections in an agent
#' payload.  "ssh" is the on-disk domain name; the probe ran locally on the
#' node inside the Target Agent — no SSH transport is involved.
cops_fill_ssh_record <- function(rec, sections, reported, status) {
  rec$reachable <- TRUE
  rec$ssh_status <- "reachable"
  rec$state <- "collected"
  rec$hostname_reported <- reported
  rec$os <- cops_parse_os_release(sections$os)
  rec$uptime <- cops_first_match("up ([^,]+)", sections$os, "")
  rec$hardware <- cops_parse_ssh_hardware(sections$hw)
  rec$filesystems <- cops_parse_filesystems(sections$fs)
  rec$gpu <- cops_parse_nvidia_smi(sections$gpu)
  rec$inventory <- cops_parse_ssh_inventory(sections$inventory)
  rec$services <- cops_parse_service_discovery(sections$services)
  rec$node_telemetry <- list(status = as.integer(status), raw = sections$detail)
  rec
}

cops_process_raw_node_file <- function(path, inventory_users = NULL) {
  raw <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
                  error = function(e) NULL)
  if (is.null(raw)) {
    return(list(host = tools::file_path_sans_ext(basename(path)),
                state = "failed", message = "corrupt raw node file"))
  }

  host <- cops_clean_scalar(raw$hostname)
  ipmi_raw <- if (!is.null(raw$ipmi)) raw$ipmi else list()
  ssh_raw <- if (!is.null(raw$ssh)) raw$ssh else list()

  # bmc_user is inventory metadata (racks.csv) — the collector never reads
  # a management-side credential file.
  if (is.null(inventory_users)) inventory_users <- cops_inventory_user_map()

  # ----- IPMI record ---------------------------------------------------------
  # Keep the raw legacy in-band marker before blanking: pre-migration
  # agents reported bmc_ip="local" / credential_profile="open" for local
  # `ipmitool -I open` collection on the node itself.  Current records
  # arrive from the OOB FreeIPMI collector with a real BMC IP.
  raw_bmc_ip <- cops_clean_scalar(ipmi_raw$bmc_ip)
  bmc_ip <- raw_bmc_ip
  if (!cops_validate_bmc_ipv4(bmc_ip)) bmc_ip <- ""
  profile_id <- cops_clean_scalar(ipmi_raw$credential_profile)
  power <- cops_clean_scalar(ipmi_raw$power)
  if (!nzchar(power)) power <- "unknown"

  bmc_user <- cops_clean_scalar(ipmi_raw$bmc_user)
  if (!nzchar(bmc_user) && host %in% names(inventory_users)) {
    bmc_user <- unname(inventory_users[[host]])
  }

  power_stdout <- if (nzchar(ipmi_raw$power_stdout_b64 %||% "")) {
    rawToChar(jsonlite::base64_dec(ipmi_raw$power_stdout_b64))
  } else ""
  power_stderr <- if (nzchar(ipmi_raw$power_stderr_b64 %||% "")) {
    rawToChar(jsonlite::base64_dec(ipmi_raw$power_stderr_b64))
  } else ""

  ipmi_rec <- list(
    hostname = host,
    bmc_ip = bmc_ip,
    bmc_user = bmc_user,
    power = power,
    collected_at = cops_clean_scalar(raw$collected_at),
    state = "unknown"
  )

  has_local_ipmi <- identical(raw_bmc_ip, "local") ||
    identical(profile_id, "open")

  if (!nzchar(bmc_ip) && !has_local_ipmi) {
    ipmi_rec$power <- "hardware_unavailable"
    ipmi_rec$state <- "missing_bmc"
    ipmi_rec$bmc_check <- "NO HARDWARE DATA"
  } else {
    ipmi_rec$power_status <- power
    ipmi_rec$raw_stdout <- power_stdout
    ipmi_rec$raw_stderr <- power_stderr

    if (power %in% c("on", "off")) {
      ipmi_rec$state <- "collected"
      # In-band provenance: the agent ran `ipmitool -I open` locally.
      ipmi_rec$bmc_check <- "ipmi_inband"

      read_b64 <- function(x) {
        if (nzchar(x %||% "")) rawToChar(jsonlite::base64_dec(x)) else ""
      }
      sdr_raw <- read_b64(ipmi_raw$sdr_stdout_b64)
      sensors_raw <- read_b64(ipmi_raw$sensors_stdout_b64)
      fru_raw <- read_b64(ipmi_raw$fru_stdout_b64)
      sel_raw <- read_b64(ipmi_raw$sel_stdout_b64)
      mc_raw <- read_b64(ipmi_raw$mc_info_stdout_b64)

      ipmi_rec$sdr <- list(
        status = as.integer(ipmi_raw$sdr_status %||% 255L),
        summary = cops_ipmi_sensor_summary(sdr_raw),
        raw = sdr_raw,
        fans = cops_ipmi_fans(sdr_raw))
      ipmi_rec$sensors <- list(
        status = as.integer(ipmi_raw$sensors_status %||% 255L),
        raw = sensors_raw,
        temperatures = cops_ipmi_temperatures(sensors_raw))
      ipmi_rec$fru <- list(
        status = as.integer(ipmi_raw$fru_status %||% 255L),
        raw = fru_raw,
        product_name = cops_first_match("Product Name\\s*:\\s*(.+)", fru_raw, ""))
      sel_lines <- if (nzchar(sel_raw)) strsplit(sel_raw, "\n", fixed = TRUE)[[1]] else character(0)
      ipmi_rec$sel <- list(
        status = as.integer(ipmi_raw$sel_status %||% 255L),
        raw = sel_raw,
        bounded = TRUE,
        window = 50L,
        count = length(grep("\\|", sel_lines)))
      ipmi_rec$mc_info <- list(
        status = as.integer(ipmi_raw$mc_info_status %||% 255L),
        raw = mc_raw,
        manufacturer = cops_first_match("Manufacturer Name\\s*:\\s*(.+)", mc_raw, ""),
        fw = cops_first_match("FW Revision\\s*:\\s*(.+)", mc_raw, ""))
      # Older exporters do not emit these sections; %||% keeps the parse safe.
      ipmi_rec$dcmi_power <- list(
        status = as.integer(ipmi_raw$dcmi_power_status %||% 255L),
        raw = read_b64(ipmi_raw$dcmi_power_stdout_b64 %||% ""))
      ipmi_rec$psu <- list(
        status = as.integer(ipmi_raw$psu_status %||% 255L),
        raw = read_b64(ipmi_raw$psu_stdout_b64 %||% ""))
    } else {
      ipmi_rec$state <- "failed"
      ipmi_rec$bmc_check <- power
    }
  }

  # The per-domain ipmi record is owned exclusively by the FreeIPMI
  # out-of-band collector — in-band IPMI is purged, so an agent payload
  # (which carries only the retired stub) is never written here under any
  # collection mode.  ipmi_rec above is still consumed below for power
  # state propagation into the ssh/merged records.

  # ----- SSH record ----------------------------------------------------------
  ssh_rec <- list(
    hostname = host,
    collected_at = cops_clean_scalar(raw$collected_at),
    state = "unknown",
    ssh_status = "unknown",
    power = power
  )

  ssh_stdout <- if (nzchar(ssh_raw$stdout_b64 %||% "")) {
    rawToChar(jsonlite::base64_dec(ssh_raw$stdout_b64))
  } else ""
  ssh_stderr <- if (nzchar(ssh_raw$stderr_b64 %||% "")) {
    rawToChar(jsonlite::base64_dec(ssh_raw$stderr_b64))
  } else ""
  ssh_status <- suppressWarnings(as.integer(ssh_raw$status))
  if (length(ssh_status) == 0L || is.na(ssh_status)) ssh_status <- -1L

  if (identical(power, "off")) {
    ssh_rec$reachable <- FALSE
    ssh_rec$ssh_status <- "not_attempted_powered_off"
    ssh_rec$state <- "collected"
  } else if (isTRUE(ssh_raw$skipped) && identical(ssh_raw$ssh_status, "not_attempted_power_unknown")) {
    ssh_rec$reachable <- FALSE
    ssh_rec$ssh_status <- "not_attempted_power_unknown"
    ssh_rec$state <- "failed"
  } else if (ssh_status == 0L && grepl("__COPS_HOST__", ssh_stdout, fixed = TRUE)) {
    sections <- cops_parse_probe_sections(ssh_stdout)
    reported <- if (!is.null(sections) && nzchar(sections$host %||% "")) {
      trimws(sections$host)
    } else {
      cops_clean_scalar(ssh_raw$target)
    }
    if (!nzchar(reported)) reported <- cops_clean_scalar(ssh_raw$target)
    ssh_rec <- cops_fill_ssh_record(ssh_rec, sections, reported, 0L)
  } else if (ssh_status == 0L) {
    ssh_rec$reachable <- FALSE
    ssh_rec$ssh_status <- "unreachable"
    if (nzchar(ssh_stderr)) ssh_rec$ssh_error <- ssh_stderr
    ssh_rec$state <- "failed"
  } else {
    ssh_rec$reachable <- FALSE
    ssh_rec$ssh_status <- cops_classify_agent_error(ssh_status, ssh_stderr)
    if (nzchar(ssh_stderr)) ssh_rec$ssh_error <- ssh_stderr
    ssh_rec$state <- "failed"
  }

  # Agent-native utilization block (CPU delta + memory-used percent with
  # honest cpu_status ok/warming_up/error) — carried beside the OS probe so
  # the merge can prefer it over Dell SDR text.  Absent on old agents.
  if (is.list(raw$utilization) && length(raw$utilization) > 0L) {
    ssh_rec$utilization <- raw$utilization
  }

  cops_write_json_atomic(ssh_rec, file.path(COPS_SSH_DIR, paste0(host, ".json")))

  # ----- live progress state -------------------------------------------------
  final_state <- "failed"
  final_message <- as.character(ssh_rec$ssh_status)

  if (identical(power, "off") || identical(ssh_rec$ssh_status, "not_attempted_powered_off")) {
    final_state <- "completed"
    final_message <- "Node powered off"
  } else if (identical(ssh_rec$ssh_status, "reachable")) {
    final_state <- "completed"
    final_message <- "Hardware data received"
  } else if (identical(ssh_rec$ssh_status, "timeout")) {
    final_state <- "timeout"
    final_message <- "Agent request timed out"
  } else if (identical(ssh_rec$ssh_status, "unreachable")) {
    final_state <- "unreachable"
    final_message <- "Agent unreachable"
  } else if (identical(ssh_rec$ssh_status, "not_attempted_power_unknown")) {
    final_state <- "unreachable"
    final_message <- "Power state unknown, agent unreachable"
  } else if (identical(ssh_rec$ssh_status, "authentication_failed")) {
    final_state <- "failed"
    final_message <- "Agent authentication failed"
  } else if (identical(ssh_rec$ssh_status, "host_key_error")) {
    final_state <- "failed"
    final_message <- "Agent TLS/identity error"
  } else if (identical(ssh_rec$ssh_status, "connection_refused")) {
    final_state <- "failed"
    final_message <- "Agent connection refused"
  } else if (identical(ssh_rec$ssh_status, "network_unreachable")) {
    final_state <- "unreachable"
    final_message <- "Network unreachable"
  } else if (identical(ssh_rec$ssh_status, "dns_failure")) {
    final_state <- "failed"
    final_message <- "DNS resolution failed"
  } else if (identical(ssh_rec$ssh_status, "service_error")) {
    final_state <- "failed"
    final_message <- "Agent service error"
  } else if (nzchar(final_message)) {
    final_state <- "failed"
  } else {
    final_message <- "Agent collection failed"
  }

  # final_state is derived from the agent fetch result itself — a missing or
  # failed in-band hardware section never overrides a successful OS probe.

  list(host = host, state = final_state, message = final_message)
}

cops_process_raw_node_batch <- function(paths, inventory_users = NULL) {
  if (length(paths) == 0L) return(list())
  configured <- suppressWarnings(as.integer(Sys.getenv("COPS_RAW_PARSE_WORKERS", "8")))
  if (is.na(configured) || configured < 1L) configured <- 1L
  workers <- min(length(paths), configured, 16L)

  process_one <- function(path) {
    tryCatch(
      cops_process_raw_node_file(path, inventory_users),
      error = function(e) list(
        host = tools::file_path_sans_ext(basename(path)),
        state = "failed",
        message = paste("Result processing failed:", conditionMessage(e))))
  }

  # Fork only worthwhile batches. Small arrivals stay in-process so the
  # 100 ms progress loop remains inexpensive, while large completed waves are
  # decoded and written concurrently instead of becoming a serial tail.
  if (workers < 2L || length(paths) < 4L) return(lapply(paths, process_one))
  parallel::mclapply(paths, process_one, mc.cores = workers,
                     mc.preschedule = TRUE, mc.silent = TRUE)
}

#' Named map hostname -> bmc_user from the external racks.csv authority.
#'
#' bmc_user is inventory metadata only (operator documentation).  No
#' credential file is read anywhere in the merge path — OOB credential
#' resolution happens inside the FreeIPMI exec boundary, which needs no
#' management-side credentials.
cops_inventory_user_map <- function(df = NULL) {
  if (is.null(df)) df <- tryCatch(cops_read_inventory(), error = function(e) NULL)
  users <- character(0)
  if (is.null(df) || !all(c("hostname", "bmc_user") %in% names(df))) return(users)
  vals <- vapply(df$bmc_user, cops_clean_scalar, "")
  stats::setNames(vals, df$hostname)
}

cops_collect_nodes <- function(racks = NULL) {
  cops_ensure_collection_dirs()
  run_id <- cops_collection_run_id()
  raw_dir <- file.path(COPS_COLLECTION_DIR, "raw", run_id)
  dir.create(raw_dir, showWarnings = FALSE, recursive = TRUE)
  # Raw files are transient, generation-scoped intermediates. A concurrent or
  # abandoned worker can no longer be mistaken for this run.
  on.exit(unlink(raw_dir, recursive = TRUE), add = TRUE)

  if (is.null(racks)) racks <- cops_read_inventory()
  inventory_users <- cops_inventory_user_map(racks)
  servers <- cops_inventory_servers(racks, require_bmc = FALSE)
  total <- nrow(servers)
  if (total == 0) {
    cops_write_source_state("agent", "done", total = 0, nodes = 0,
                           message = "no servers in inventory")
    cops_write_source_state("ipmi", "done", total = 0, nodes = 0,
                           message = "no servers in inventory")
    cops_write_source_state("ssh", "done", total = 0, nodes = 0,
                           message = "no servers in inventory")
    return(invisible(list(state = "done", processed = character(0), missing = character(0))))
  }

  cfg <- cops_load_clusters()
  workers <- cops_worker_count(cfg)

  tsv <- tempfile("cops-collect-input-", fileext = ".tsv")
  con <- file(tsv, "w")
  targets <- character(total)
  # Route authority is the identity registry: verified agent aliases plus
  # the canonical inventory hostname.  ssh_host is console routing only and
  # never feeds telemetry targets; no transformed/guessed names.  Route
  # state ("enrolled"/"pending"/"unknown") travels in the TSV so the
  # collector fails closed on non-enrolled nodes without any network I/O —
  # the agent API is verified-HTTPS-only.
  name_states <- character(0)
  if (exists("cops_registry_name_states")) {
    name_states <- tryCatch(cops_registry_name_states(),
                            error = function(e) character(0))
  }
  enrolled_statuses <- setdiff(unique(tolower(name_states)),
                               c("enrollment_pending", "inventory_only",
                                 "slurm_only", "retired"))
  for (i in seq_len(total)) {
    host <- cops_clean_scalar(servers$hostname[i])
    targets[i] <- host
    reg_names <- character(0)
    if (exists("cops_registry_canonical_names")) {
      reg_names <- tryCatch(cops_registry_canonical_names(host),
                            error = function(e) character(0))
    }
    target_cands <- unique(Filter(nzchar,
                                  as.character(c(reg_names, host))))
    agent_targets <- paste(target_cands, collapse = ",")
    cand_states <- tolower(name_states[tolower(target_cands)])
    cand_states <- cand_states[!is.na(cand_states)]
    route_state <- if (any(cand_states %in% enrolled_statuses)) "enrolled"
      else if ("enrollment_pending" %in% cand_states) "pending"
      else "unknown"
    node_profile <- if ("profile" %in% names(servers)) cops_clean_scalar(servers$profile[i]) else "cpu"
    writeLines(paste(c(host, agent_targets, node_profile, route_state),
                     collapse = "\t"), con)
  }
  close(con)

  cops_fetch_progress_set_phase(
    sprintf("Collecting node data via Target Agent API (%d workers)", workers),
    source = "nodes", phase_key = "nodes")

  timeout_config <- suppressWarnings(as.integer(Sys.getenv("COPS_NODE_COLLECTION_TIMEOUT", "")))
  timeout_secs <- if (is.na(timeout_config) || timeout_config < 60L) {
    min(7200L, max(900L, as.integer(ceiling(total / max(1L, workers)) * 360L + 60L)))
  } else {
    min(timeout_config, 21600L)
  }
  timeout_bin <- if (cops_fs_exists("/usr/bin/timeout")) "/usr/bin/timeout" else "timeout"

  # The Target Agent HTTP(S) API is the only managed-node collection
  # transport.  The legacy SSH/pdsh worker path is retired — unreachable
  # agents are recorded as offline, never retried over another transport.
  http_collector <- file.path(cops_site()$app_dir, "bin", "cops-collect-http")
  cmd <- paste(
    shQuote(timeout_bin), "--signal=TERM", "--kill-after=15s", shQuote(sprintf("%ds", timeout_secs)),
    shQuote(http_collector),
    shQuote(tsv),
    shQuote(raw_dir),
    shQuote(as.character(workers)),
    collapse = " ")

  t0 <- Sys.time()
  job <- parallel::mcparallel(exec_local_bash(cmd))

  json_known <- character(0)
  started_known <- character(0)
  missing_known <- character(0)
  processed_hosts <- character(0)
  ok_hosts <- character(0)
  timed_out <- FALSE
  job_result <- NULL
  repeat {
    polled <- suppressWarnings(parallel::mccollect(job, wait = FALSE, timeout = 0))
    if (!is.null(polled)) {
      job_result <- polled
      break
    }
    if (as.numeric(difftime(Sys.time(), t0, units = "secs")) > timeout_secs + 30L) {
      warning("cops_collect_nodes: timeout waiting for parallel")
      timed_out <- TRUE
      try(tools::pskill(job$pid, tools::SIGTERM), silent = TRUE)
      break
    }

    started_files <- list.files(raw_dir, pattern = "\\.started$", full.names = TRUE)
    started_new <- setdiff(started_files, started_known)
    if (length(started_new) > 0) {
      for (f in started_new) {
        marker <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
        if (!is.null(marker) && !is.null(marker$hostname)) {
          cops_fetch_progress_update(node = cops_clean_scalar(marker$hostname),
                                    state = "connecting",
                                    message = "Collector started")
        }
        file.remove(f)
        started_known <- c(started_known, f)
      }
    }

    json_files <- list.files(raw_dir, pattern = "\\.json$", full.names = TRUE)
    json_new <- setdiff(json_files, json_known)
    if (length(json_new) > 0) {
      results <- cops_process_raw_node_batch(json_new, inventory_users)
      for (i in seq_along(json_new)) {
        f <- json_new[[i]]
        res <- results[[i]]
        cops_fetch_progress_update(node = res$host, state = res$state,
                                  message = res$message)
        processed_hosts <- unique(c(processed_hosts, cops_clean_scalar(res$host)))
        ok_hosts <- unique(c(ok_hosts, cops_clean_scalar(res$host)))
        file.remove(f)
        json_known <- c(json_known, f)
      }
    }

    missing_files <- list.files(raw_dir, pattern = "\\.missing$", full.names = TRUE)
    missing_new <- setdiff(missing_files, missing_known)
    if (length(missing_new) > 0) {
      # The collector's .missing records carry a machine-readable error_code
      # (agent_unreachable, tls_verification_failed, enrollment_pending, …).
      # Each code becomes the failed-domain record reason so a node's
      # unavailability is explicit in the merged model — not just progress text.
      by_code <- list()
      for (f in missing_new) {
        rec <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                        error = function(e) NULL)
        if (!is.null(rec) && !is.null(rec$state)) {
          node <- sub("\\.missing$", "", basename(f))
          code <- cops_or_dash(rec$error_code,
                               cops_or_dash(rec$reason, "agent_unreachable"))
          cops_fetch_progress_update(
            node = node, state = "failed",
            message = sprintf("%s: %s",
              code,
              cops_or_dash(paste(unlist(rec$errors)[1:2], collapse = "; "), "")))
          processed_hosts <- unique(c(processed_hosts, node))
          by_code[[code]] <- unique(c(by_code[[code]], node))
        }
        file.remove(f)
        missing_known <- c(missing_known, f)
      }
      for (code in names(by_code)) {
        cops_write_missing_node_records(by_code[[code]], reason = code)
      }
    }

    if (length(started_new) > 0 || length(json_new) > 0 || length(missing_new) > 0) {
      # One atomic summary write per observed batch keeps the UI fluid without
      # doing hundreds of forced JSON replacements during a fast fan-out.
      cops_fetch_progress_write(force = TRUE)
    }

    Sys.sleep(0.1)
  }

  started_files <- list.files(raw_dir, pattern = "\\.started$", full.names = TRUE)
  started_new <- setdiff(started_files, started_known)
  for (f in started_new) {
    marker <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
    if (!is.null(marker) && !is.null(marker$hostname)) {
      cops_fetch_progress_update(node = cops_clean_scalar(marker$hostname),
                                state = "connecting",
                                message = "Collector started")
    }
    file.remove(f)
    started_known <- c(started_known, f)
  }

  json_files <- list.files(raw_dir, pattern = "\\.json$", full.names = TRUE)
  json_new <- setdiff(json_files, json_known)
  results <- cops_process_raw_node_batch(json_new, inventory_users)
  for (i in seq_along(json_new)) {
    f <- json_new[[i]]
    res <- results[[i]]
    cops_fetch_progress_update(node = res$host, state = res$state,
                              message = res$message)
    processed_hosts <- unique(c(processed_hosts, cops_clean_scalar(res$host)))
    ok_hosts <- unique(c(ok_hosts, cops_clean_scalar(res$host)))
    file.remove(f)
    json_known <- c(json_known, f)
  }

  missing_files <- list.files(raw_dir, pattern = "\\.missing$", full.names = TRUE)
  missing_new <- setdiff(missing_files, missing_known)
  {
    by_code <- list()
    for (f in missing_new) {
      rec <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                      error = function(e) NULL)
      if (!is.null(rec) && !is.null(rec$state)) {
        node <- sub("\\.missing$", "", basename(f))
        code <- cops_or_dash(rec$error_code,
                             cops_or_dash(rec$reason, "agent_unreachable"))
        cops_fetch_progress_update(
          node = node, state = "failed",
          message = sprintf("%s: %s",
            code,
            cops_or_dash(paste(unlist(rec$errors)[1:2], collapse = "; "), "")))
        processed_hosts <- unique(c(processed_hosts, node))
        by_code[[code]] <- unique(c(by_code[[code]], node))
      }
      file.remove(f)
      missing_known <- c(missing_known, f)
    }
    for (code in names(by_code)) {
      cops_write_missing_node_records(by_code[[code]], reason = code)
    }
  }

  if (length(started_new) > 0 || length(json_new) > 0 || length(missing_new) > 0) cops_fetch_progress_write(force = TRUE)

  result <- if (!is.null(job_result)) job_result else
    suppressWarnings(parallel::mccollect(job, wait = TRUE, timeout = 30))
  process_failed <- is.null(result) || !is.list(result) || length(result) == 0L ||
    inherits(result[[1L]], "try-error") || !is.list(result[[1L]]) ||
    is.null(result[[1L]]$status) || result[[1L]]$status != 0L
  if (process_failed && !timed_out) {
    detail <- if (is.list(result) && length(result) && is.list(result[[1L]])) {
      cops_or_dash(result[[1L]]$stderr)
    } else {
      "collector process did not return a valid result"
    }
    warning("cops_collect_nodes: agent sweep failed: ", detail)
  }

  missing_hosts <- setdiff(unique(targets[nzchar(targets)]), processed_hosts)

  # The Target Agent API is the only managed-node collection transport.
  # Agents that did not answer are reported as failed/missing evidence —
  # there is no SSH or out-of-band fallback.
  if (length(missing_hosts) > 0L) {
    cops_fetch_progress_update(
      node = "*", state = "running",
      message = sprintf("%d agent(s) unreachable (marked offline)",
                        length(missing_hosts)))
  }

  if (length(missing_hosts)) {
    reason <- if (timed_out) "collection_timeout" else "worker_did_not_complete"
    cops_write_missing_node_records(missing_hosts, reason = reason)
  }

  terminal <- c("completed", "failed", "timeout", "unreachable")
  for (h in targets) {
    if (!nzchar(h)) next
    rec <- .cops_fetch_progress$nodes[[h]]
    if (is.null(rec) || !(rec$state %in% terminal)) {
      cops_fetch_progress_update(node = h, state = "failed",
                                message = "Worker did not complete")
    }
  }
  cops_fetch_progress_write(force = TRUE)

  unreachable_hosts <- setdiff(processed_hosts, ok_hosts)
  # Zero collected records means the sweep produced only failure evidence —
  # report partial so cops_source_needs_refresh() retries promptly instead
  # of waiting out the full refresh cadence on a dead generation.
  final_state <- if (timed_out || length(missing_hosts) > 0L ||
                     (length(ok_hosts) == 0L && total > 0L)) "partial" else "done"
  final_message <- if (identical(final_state, "done")) {
    sprintf("agent sweep complete: %d collected, %d unreachable",
            length(ok_hosts), length(unreachable_hosts))
  } else {
    sprintf("incomplete generation: %d collected, %d unreachable, %d/%d agents produced records",
            length(ok_hosts), length(unreachable_hosts),
            length(processed_hosts), total)
  }
  # state/agent.json is the sweep marker — cops-refresh cadence and
  # cops_source_needs_refresh("agent") key off it.  The ipmi/ssh domain
  # states stay because one agent fetch refreshes both payload domains.
  cops_write_source_state("agent", final_state, current = length(processed_hosts),
                         total = total, nodes = length(processed_hosts), message = final_message)
  cops_write_source_state("ipmi", final_state, current = length(processed_hosts),
                         total = total, nodes = length(processed_hosts), message = final_message)
  cops_write_source_state("ssh", final_state, current = length(processed_hosts),
                         total = total, nodes = length(processed_hosts), message = final_message)

  invisible(list(state = final_state, processed = processed_hosts, missing = missing_hosts))
}

# ---------------------------------------------------------------------------
# Inventory helpers
# ---------------------------------------------------------------------------

cops_read_inventory <- function(path = COPS_RACKS_PATH) {
  # v15: the canonical racks.csv is a derived export — reads for the
  # canonical path come from the registry frame (assets ⋈
  # rack_placements), which also fills identity/derived columns live.
  canonical <- nzchar(path) && exists("COPS_RACKS_PATH") &&
    identical(normalizePath(path, mustWork = FALSE),
              normalizePath(COPS_RACKS_PATH, mustWork = FALSE))
  if (canonical &&
      exists("cops_inventory_frame_db", mode = "function") &&
      exists("cops_inventory_frame", mode = "function")) {
    df <- tryCatch(cops_inventory_frame(path), error = function(e) NULL)
    if (!is.null(df) && nrow(df)) {
      if (!"device" %in% names(df)) df$device <- df$hostname
      if ("profile" %in% names(df)) df$profile <- tolower(df$profile)
      if (exists("cops_retired_filter_inventory", mode = "function"))
        df <- cops_retired_filter_inventory(df)
      return(df)
    }
  }
  if (!cops_fs_exists(path)) return(NULL)
  df <- tryCatch(
    read.csv(path, stringsAsFactors = FALSE, strip.white = TRUE,
             na.strings = c("", "NA"), colClasses = "character"),
    error = function(e) NULL
  )
  if (is.null(df) || nrow(df) == 0) return(NULL)

  # Canonical column names include 'hostname'.  Support legacy 'device' as well.
  if ("hostname" %in% names(df) && !("device" %in% names(df))) df$device <- df$hostname
  if ("device" %in% names(df) && !("hostname" %in% names(df))) df$hostname <- df$device
  # 4-column export contract (hostname,KH,RU,H) — map KH/RU/H.  The
  # retired 5-column predecessor (…,bmc_ip) also parses for reads.
  if ("KH" %in% names(df) && !"rack" %in% names(df)) df$rack <- df$KH
  if ("RU" %in% names(df) && !"ru" %in% names(df)) df$ru <- df$RU
  if ("H" %in% names(df) && !"height" %in% names(df)) df$height <- df$H

  # Drop any row that literally repeats the header (case-insensitive header row in data).
  is_header <- tolower(trimws(df$hostname[1])) == "hostname" &&
               tolower(trimws(df$rack[1])) == "rack" &&
               tolower(trimws(df$ru[1])) == "ru"
  if (is_header) df <- df[-1, , drop = FALSE]

  # Derived identity columns come from the agent registry (primary source of
  # truth) plus name classification for non-agented infrastructure rows.
  if (exists("cops_inventory_derive", mode = "function")) {
    df <- tryCatch(cops_inventory_derive(df), error = function(e) df)
  }
  # Normalize profile to lower case for classification.
  if ("profile" %in% names(df)) df$profile <- tolower(df$profile)
  # Defense in depth: an archived asset is never a collection target, even if
  # a stale or manually restored CSV row temporarily still references it.
  if (exists("cops_retired_filter_inventory", mode = "function")) {
    df <- cops_retired_filter_inventory(df)
  }
  df
}

# SCALAR coerce: x[1] only — never apply to a column vector (recycles
# and collapses it; same contract as cops_or_dash).
cops_clean_scalar <- function(x, default = "") {
  if (is.null(x) || length(x) == 0 || is.na(x[1])) return(default)
  out <- trimws(as.character(x[1]))
  if (!nzchar(out) || toupper(out) == "NA") default else out
}

# Local fallbacks so collect.R can run standalone (bin/cops-collect) while
# still using the same names as inventory.R when sourced through app.R.
if (!exists("cops_or_empty", mode = "function")) {
  cops_or_empty <- function(x, default = "") {
    if (is.null(x) || length(x) == 0) return(default)
    if (is.list(x) && !is.null(x$value)) x <- x$value
    if (length(x) == 0 || is.na(x[1])) return(default)
    as.character(x[1])
  }
}
if (!exists("cops_or_num", mode = "function")) {
  cops_or_num <- function(x, default = NA_real_) {
    if (is.null(x) || length(x) == 0) return(default)
    if (is.list(x)) {
      value <- x[["value", exact = TRUE]]
      if (is.null(value)) return(default)
      x <- value
    }
    v <- suppressWarnings(as.numeric(x[1]))
    if (length(v) == 0 || is.na(v)) default else v
  }
}

cops_validate_bmc_ipv4 <- function(value) {
  value <- cops_clean_scalar(value)
  if (!nzchar(value) || identical(value, "0.0.0.0")) return(FALSE)
  octets <- strsplit(value, ".", fixed = TRUE)[[1L]]
  if (length(octets) != 4L || any(!grepl("^[0-9]{1,3}$", octets))) return(FALSE)
  numbers <- suppressWarnings(as.integer(octets))
  all(!is.na(numbers) & numbers >= 0L & numbers <= 255L)
}

cops_bmc_map_entries <- function(path = NULL) {
  if (is.null(path) || !nzchar(cops_clean_scalar(path))) {
    cfg <- cops_load_clusters()
    path <- if (!is.null(cfg$bmc_map_file) && nzchar(cops_clean_scalar(cfg$bmc_map_file))) {
      cops_clean_scalar(cfg$bmc_map_file)
    } else if (exists("cops_site", mode = "function")) {
      cops_clean_scalar(cops_site()$bmc_map_file)
    } else {
      Sys.getenv("COPS_BMC_MAP_FILE", "/opt/COPS/config/bmc_map.txt")
    }
  }
  if (!cops_fs_exists(path)) return(character(0))
  entries <- character(0)
  for (line in readLines(path, warn = FALSE)) {
    line <- trimws(line)
    if (!nzchar(line) || startsWith(line, "#")) next
    parts <- strsplit(line, ":", fixed = TRUE)[[1L]]
    if (length(parts) < 2L) next
    key <- tolower(trimws(parts[[1L]]))
    ip <- trimws(parts[[2L]])
    if (nzchar(key) && cops_validate_bmc_ipv4(ip)) entries[[key]] <- ip
  }
  entries
}

cops_inventory_servers <- function(df, require_bmc = TRUE) {
  if (is.null(df)) return(character(0))
  profile <- if ("profile" %in% names(df)) tolower(df$profile) else ""
  bmc <- if ("bmc_ip" %in% names(df)) vapply(df$bmc_ip, cops_clean_scalar, "") else rep("", nrow(df))
  # Managed = registry predicate (server/head/storage kinds + the `auto`
  # policy).  Legacy spellings resolve through cops_profile_normalize;
  # infrastructure profiles are never collected as servers.
  managed <- vapply(profile, cops_profile_is_managed, logical(1))
  # A row bound to a live registry agent is collectable even when its
  # profile is blank: `auto` (unresolved policy) is blanked from the
  # frame for display only — that display decision must not starve an
  # enrolled, heartbeating server of collection.  Infra/rack kinds stay
  # excluded even if an agent binding somehow attaches to them.
  if ("agent_asset_id" %in% names(df)) {
    bound <- !is.na(df$agent_asset_id) & nzchar(df$agent_asset_id)
    kind <- if ("asset_kind" %in% names(df))
      tolower(df$asset_kind) else rep("", nrow(df))
    kind[is.na(kind)] <- ""
    managed <- managed | (bound & !kind %in% c("infra", "rack"))
  }
  valid_hostname <- if ("hostname" %in% names(df)) {
    vapply(df$hostname, function(host) !is.null(cops_validate_node(host)),
           logical(1))
  } else {
    rep(FALSE, nrow(df))
  }
  # The canonical BMC map remains an accepted address source. Requiring the
  # denormalized racks.csv field alone silently removed previously monitored
  # controllers from collection whenever that field was blank or malformed.
  bmc_map <- cops_bmc_map_entries()
  for (i in which(managed & !vapply(bmc, cops_validate_bmc_ipv4, logical(1)))) {
    hostname <- cops_clean_scalar(df$hostname[i])
    resolved <- cops_resolve_bmc_ip(hostname, bmc_map = bmc_map)
    if (cops_validate_bmc_ipv4(resolved)) bmc[i] <- resolved
  }
  df$bmc_ip <- bmc
  # require_bmc keeps the historical IPMI/SSH scope.  The HTTP exporter path
  # passes require_bmc = FALSE so managed nodes without a configured BMC are
  # still collected over HTTP instead of being dropped before any probe runs.
  keep <- managed & valid_hostname & (!isTRUE(require_bmc) |
                       vapply(bmc, cops_validate_bmc_ipv4, logical(1)))
  df[keep, , drop = FALSE]
}

# ---------------------------------------------------------------------------
# BMC power/availability state normalization
# ---------------------------------------------------------------------------

# Power/availability states the BMC lanes can report.  "on"/"off" are
# power readings; the rest are normalized availability states — legacy
# agent in-band states (historical records only) plus the OOB
# `unreachable`/`authentication_failed`/`unsupported` vocabulary.
COPS_INBAND_STATES <- c("tool_missing", "device_missing", "permission_denied",
                        "timeout", "command_failed", "not_supported",
                        "unsupported", "oob_not_configured", "agent_offline",
                        "hardware_unavailable")

#' Normalize FreeIPMI/agent output into a power/availability state.
#'
#' Accepts raw `ipmipower --stat` text, a legacy `ipmitool chassis power
#' status` string (historical records), OR an availability state string
#' directly.
cops_ipmi_power_state <- function(out, err = "") {
  txt <- tolower(trimws(paste(out, err, collapse = " ")))
  if (grepl("chassis power is on|power is on", txt)) return("on")
  if (grepl("chassis power is off|power is off", txt)) return("off")
  # Agent-emitted normalized states pass through unchanged.
  for (state in COPS_INBAND_STATES) {
    if (grepl(paste0("(^|[^a-z_])", state, "([^a-z_]|$)"), txt)) return(state)
  }
  if (grepl("timed out|timeout", txt)) return("timeout")
  if (grepl("permission denied", txt)) return("permission_denied")
  if (grepl("could not open device|no such device|cannot open", txt)) {
    return("device_missing")
  }
  if (grepl("command not found|no such file", txt)) return("tool_missing")
  if (grepl("not supported|not implemented", txt)) return("not_supported")
  if (grepl("unable to establish|unreachable|no route|cannot connect|no response|error|fail", txt)) {
    return("command_failed")
  }
  "unknown"
}

#' Resolve the parallel fan-out for the agent sweep.
#'
#' Node collection fans out over HTTP(S) to the node agents.  The configured
#' `ipmi.max_workers` key keeps working — it is now purely the agent fan-out
#' knob (the UI labels it "Parallel workers").
cops_worker_count <- function(cfg = NULL) {
  if (is.null(cfg)) cfg <- cops_load_clusters()
  value <- suppressWarnings(as.integer(cfg$ipmi$max_workers)[1])
  if (length(value) == 0 || is.na(value) || value < 1L) value <- 24L
  max(1L, min(128L, value))
}

#' Resolve a node's BMC IP from the bmc_map file or inventory — METADATA
#' ONLY.  The returned address is documentation for operators and future
#' OOB providers; nothing in the runtime opens a connection to it.
#'
#' bmc_map.txt is commonly keyed by legacy names (node01); the hostname and
#' `drac-`-stripped aliases are also checked. Returns "" when no valid
#' mapped IPv4 address is found.
cops_resolve_bmc_ip <- function(hostname, bmc_map = NULL) {
  hostname <- cops_clean_scalar(hostname)
  # The migrated asset relationship wins: racks.csv bmc_ip was reconciled
  # into the registry, and bmc_map entries were attached as management
  # aliases by cops_bmc_map_migrate().
  if (exists("cops_resolve_asset")) {
    res <- tryCatch(cops_resolve_asset(hostname), error = function(e) NULL)
    a <- res$asset %||% NULL
    if (!is.null(a)) {
      ip <- cops_registry_str(a$bmc_ip)
      if (!is.na(ip) && cops_validate_bmc_ipv4(ip)) return(ip)
    }
  }
  if (is.null(bmc_map)) bmc_map <- cops_bmc_map_entries()
  # Exact-key fallback over the asset's real names/aliases only.
  base <- c(hostname)
  if (exists("cops_asset_name_candidates"))
    base <- tryCatch(cops_asset_name_candidates(hostname),
                     error = function(e) base)
  candidates <- unique(tolower(c(
    base, paste0("drac-", base),
    sub("^drac-", "", base, ignore.case = TRUE)
  )))
  candidates <- candidates[nzchar(candidates)]
  for (candidate in candidates) {
    ip <- unname(bmc_map[candidate])
    if (length(ip) == 1L && cops_validate_bmc_ipv4(ip)) return(ip)
  }
  ""
}


cops_ipmi_sensor_summary <- function(txt) {
  if (!nzchar(txt)) return(list())
  lines <- strsplit(txt, "\n")[[1]]
  lines <- trimws(lines[nzchar(lines)])
  list(
    sensor_count = length(lines),
    has_temp = any(grepl("temp|temperature|inlet|exhaust", lines, ignore.case = TRUE)),
    has_fan = any(grepl("fan", lines, ignore.case = TRUE)),
    has_psu = any(grepl("psu|power supply", lines, ignore.case = TRUE))
  )
}

cops_ipmi_temperatures <- function(txt) {
  # Accepts BOTH reading formats:
  #   sensor list          : "Inlet Temp | 24.000     | degrees C | ok | ..."
  #   sdr type temperature : "Inlet Temp | 04h | ok  |  7.1 | 24 degrees C"
  # In the sdr-type form field 2 is the hex sensor ID, so the reading is taken
  # from the field that carries "degrees".  No-reading/disabled rows are
  # skipped rather than recorded as zero.
  if (!nzchar(txt)) return(list())
  lines <- strsplit(txt, "\n")[[1]]
  lines <- trimws(lines[nzchar(lines)])
  temps <- list()
  for (l in lines) {
    if (grepl("temp|inlet|exhaust", l, ignore.case = TRUE)) {
      if (grepl("no reading|disabled|not readable", l, ignore.case = TRUE)) next
      fields <- trimws(strsplit(l, "|", fixed = TRUE)[[1]])
      if (length(fields) < 2 || !nzchar(fields[2]) || tolower(fields[2]) == "na") next
      reading <- if (grepl("^[0-9a-fA-F]+h$", fields[2])) {
        deg <- grep("degrees", fields, value = TRUE)
        if (length(deg)) deg[1] else ""
      } else fields[2]
      val <- cops_first_match("(-?\\d+(?:\\.\\d+)?)", reading, "")
      if (nzchar(val)) {
        name <- fields[1]
        temps[[length(temps) + 1]] <- list(name = name, value = as.numeric(val))
      }
    }
  }
  temps
}

cops_ipmi_fans <- function(txt) {
  if (!nzchar(txt)) return(list())
  lines <- trimws(strsplit(txt, "\n", fixed = TRUE)[[1]])
  fans <- list()
  for (line in lines[nzchar(lines)]) {
    fields <- trimws(strsplit(line, "|", fixed = TRUE)[[1]])
    if (length(fields) < 2 || !grepl("fan", fields[1], ignore.case = TRUE) ||
        !grepl("rpm", fields[2], ignore.case = TRUE)) next
    rpm <- suppressWarnings(as.numeric(cops_first_match("([0-9]+(?:\\.[0-9]+)?)", fields[2], "")))
    if (is.finite(rpm)) fans[[length(fans) + 1L]] <- list(name = fields[1], rpm = rpm)
  }
  fans
}

# ---------------------------------------------------------------------------
# Agent record classification
# ---------------------------------------------------------------------------

#' Classify a nonzero agent probe status (the agent ran the probe locally;
#' the error vocabulary is its own report, not a management-side transport).
cops_classify_agent_error <- function(status, err) {
  err <- tolower(err)
  if (grepl("permission denied|authentication failed|no supported authentication|auth", err)) return("authentication_failed")
  if (grepl("host key verification failed|remote host identification has changed|host key", err)) return("host_key_error")
  if (grepl("name or service not known|could not resolve hostname|dns|name resolution|temporary failure in name resolution|nxdomain|nodename nor servname provided|no such host is known", err)) return("dns_failure")
  if (grepl("no route to host|network is unreachable|no route|destination net unreachable|destination host unreachable", err)) return("network_unreachable")
  if (grepl("connection refused", err)) return("connection_refused")
  if (grepl("connection timed out|operation timed out|timeout", err)) return("timeout")
  if (status == 255) {
    if (grepl("no route", err)) return("network_unreachable")
    if (grepl("connection refused", err)) return("connection_refused")
    return("unreachable")
  }
  if (grepl("no route|network is unreachable", err)) return("network_unreachable")
  if (grepl("connection refused", err)) return("connection_refused")
  if (grepl("unreachable", err)) return("unreachable")
  "service_error"
}

cops_parse_probe_sections <- function(txt) {
  names <- c("host", "os", "hw", "fs", "gpu", "inventory", "services", "detail")
  markers <- paste0("__COPS_", toupper(names), "__")
  out <- setNames(as.list(rep("", length(names))), names)
  for (i in seq_along(names)) {
    start <- regexpr(markers[i], txt, fixed = TRUE)[1]
    if (start < 0) next
    from <- start + nchar(markers[i])
    remaining <- if (i < length(markers)) markers[(i + 1):length(markers)] else character(0)
    next_starts <- vapply(remaining, function(m) regexpr(m, txt, fixed = TRUE)[1], 0L)
    next_starts <- next_starts[next_starts > from]
    to <- if (length(next_starts)) min(next_starts) - 1L else nchar(txt)
    out[[names[i]]] <- trimws(substr(txt, from, to))
  }
  out
}

cops_parse_os_release <- function(txt) {
  if (!nzchar(txt)) return(list(name = "unknown", version = "unknown"))
  id <- cops_first_match('(?:^|\\n)ID="?([^"\\n]+)"?', txt, "unknown")
  version <- cops_first_match('(?:^|\\n)VERSION_ID="?([^"\\n]+)"?', txt, "unknown")
  list(name = id, version = version, raw = trimws(txt))
}

cops_parse_ssh_hardware <- function(txt) {
  parts <- strsplit(txt, "---", fixed = TRUE)[[1]]
  cpu_cores <- suppressWarnings(tryCatch(as.integer(trimws(parts[1])), error = function(e) NA))
  free_lines <- if (length(parts) >= 2) unlist(strsplit(parts[2], "\n")) else character(0)
  load <- if (length(parts) >= 3) trimws(parts[3]) else ""
  free_txt <- paste(free_lines, collapse = "\n")
  mem_line <- grep("^Mem:", trimws(free_lines), value = TRUE)
  mem_fields <- if (length(mem_line)) strsplit(trimws(mem_line[1]), "[[:space:]]+")[[1]] else character(0)
  mem_total <- suppressWarnings(if (length(mem_fields) >= 2) as.integer(mem_fields[2]) else NA_integer_)
  # `free -m`: Mem total used free shared buff/cache available.
  mem_available <- suppressWarnings(if (length(mem_fields) >= 7) as.integer(mem_fields[7])
                                    else if (length(mem_fields) >= 4) as.integer(mem_fields[4]) else NA_integer_)
  list(cpu_cores = cpu_cores,
       memory_mb = list(total = if (!is.na(mem_total)) as.character(mem_total) else "",
                        free = if (!is.na(mem_available)) as.character(mem_available) else "",
                        kind = "available"),
       loadavg = load)
}

cops_parse_node_detail <- function(txt) {
  field <- function(name) cops_first_match(paste0("(?m)^", name, "=([^\\n]*)"), txt, "")
  list(manufacturer = field("sys_vendor"), model = field("product_name"),
       serial = field("product_serial"), bios_version = field("bios_version"),
       board = field("board_name"), board_serial = field("board_serial"),
       kernel = field("kernel"))
}

#' Build a handle -> installed size map from dmidecode -t 7 cache records.
cops_parse_dmi_cache <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  blocks <- strsplit(txt, "(?m)^Handle", perl = TRUE)[[1]]
  for (b in blocks) {
    if (!nzchar(trimws(b))) next
    handle <- cops_first_match("^\\s*0x([0-9A-Fa-f]+)", b, "")
    if (!nzchar(handle)) next
    handle <- paste0("0x", tolower(handle))
    level <- cops_first_match("Level\\s+([0-9])", b, "")
    installed <- cops_inv_value(strsplit(b, "\n")[[1]], "Installed Size")
    if (nzchar(installed)) out[[handle]] <- installed
  }
  out
}

#' Parse /proc/mdstat into a list of arrays.
cops_parse_mdstat <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  lines <- strsplit(txt, "\n", fixed = TRUE)[[1]]
  i <- 1
  while (i <= length(lines)) {
    l <- trimws(lines[i])
    if (grepl("^Personalities", l) || grepl("^unused", l) || grepl("^$", l)) {
      i <- i + 1
      next
    }
    if (grepl("^(md[0-9]+)\\s*:", l)) {
      m <- regmatches(l, regexec("^(md[0-9]+)\\s*:\\s*(\\S+)\\s+(\\S+)\\s+(.*)$", l))[[1]]
      if (length(m) == 5) {
        devs <- unlist(strsplit(trimws(m[5]), "\\s+", perl = TRUE))
        out[[length(out) + 1L]] <- list(
          name = m[2],
          state = m[3],
          level = m[4],
          devices = gsub("\\[[0-9]+\\]$", "", devs, perl = TRUE)
        )
      }
    }
    i <- i + 1
  }
  out
}

# Extract an inventory subsection between marker headers.
cops_inv_sub <- function(txt, start_marker, end_markers) {
  s <- regexpr(start_marker, txt, fixed = TRUE)[1]
  if (s < 0) return("")
  from <- s + nchar(start_marker)
  ends <- vapply(c(end_markers, "$"), function(m) {
    if (m == "$") return(nchar(txt) + 1L)
    p <- regexpr(m, substr(txt, from, nchar(txt)), fixed = TRUE)[1]
    if (p < 0) return(nchar(txt) + 1L)
    from + p - 1L
  }, 0L)
  to <- min(ends[ends > from]) - 1L
  if (to < from) to <- from - 1L
  trimws(substr(txt, from, to))
}

cops_inv_value <- function(lines, key, default = "") {
  pat <- paste0("^\\s*\\Q", key, "\\E\\s*[:=]\\s*")
  m <- grep(pat, lines, value = TRUE, perl = TRUE)
  if (length(m) == 0) return(default)
  sub(paste0("^\\s*\\Q", key, "\\E\\s*[:=]\\s*"), "", trimws(m[1]), perl = TRUE)
}

cops_inv_mhz <- function(s) {
  if (!nzchar(s)) return(NA_real_)
  v <- suppressWarnings(as.numeric(gsub("[^0-9.]", "", s)))
  if (length(v) == 0 || is.na(v)) NA_real_ else v
}

cops_size_to_gb <- function(s) {
  if (!nzchar(s)) return(NA_real_)
  s <- gsub(",", "", s)
  m <- regmatches(s, regexec("^([0-9.]+)\\s*([KMGTPE]?)B?$", s, perl = TRUE))[[1]]
  if (length(m) < 3) return(NA_real_)
  n <- suppressWarnings(as.numeric(m[2]))
  if (is.na(n)) return(NA_real_)
  unit <- toupper(m[3])
  mult <- switch(unit, "K" = 1 / 1024 / 1024, "M" = 1 / 1024, "G" = 1, "T" = 1024, "P" = 1024 * 1024, "E" = 1024 * 1024 * 1024, 1)
  n * mult
}

cops_inv_mb <- function(s) {
  if (!nzchar(s) || grepl("No Module|Not Installed|none", s, ignore.case = TRUE)) return(NA_real_)
  # Strip commas, take first number, assume MB unless it contains GB.
  n <- suppressWarnings(as.numeric(gsub("[^0-9.]", "", s)))
  if (length(n) == 0 || is.na(n)) return(NA_real_)
  if (grepl("gb", s, ignore.case = TRUE)) n <- n * 1024
  as.integer(n)
}

# Parse `ip -j address` (or `ip -brief address` fallback) into an ifname-keyed
# list of link state and IP addresses. Loopback is deliberately dropped.
cops_parse_net_ip <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  txt <- trimws(txt)
  start <- regexpr("[", txt, fixed = TRUE)[1]
  if (start > 0) {
    ends <- gregexpr("]", txt, fixed = TRUE)[[1]]
    if (length(ends) > 0) {
      end <- max(ends)
      if (end > start) txt <- trimws(substr(txt, start, end))
    }
  }
  j <- tryCatch(jsonlite::fromJSON(txt, simplifyDataFrame = FALSE), error = function(e) NULL)
  if (is.list(j) && length(j) > 0 && is.list(j[[1]]) && !is.null(j[[1]]$ifname)) {
    for (iface in j) {
      nm <- cops_or_empty(iface$ifname, "")
      if (!nzchar(nm) || identical(nm, "lo")) next
      up <- is.character(iface$flags) && "UP" %in% iface$flags
      state <- cops_or_empty(iface$operstate, if (up) "UP" else "UNKNOWN")
      ipv4 <- character()
      ipv6 <- character()
      if (is.list(iface$addr_info)) {
        for (a in iface$addr_info) {
          fam <- cops_or_empty(a$family, "")
          local <- cops_or_empty(a$local, "")
          plen <- cops_or_num(a$prefixlen, NA_real_)
          if (!nzchar(local) || identical(local, "127.0.0.1")) next
          cidr <- if (is.finite(plen)) paste0(local, "/", plen) else local
          if (identical(fam, "inet")) {
            ipv4 <- c(ipv4, cidr)
          } else if (identical(fam, "inet6")) {
            if (!identical(local, "::1") && !grepl("^(fe80:|::1)", local, ignore.case = TRUE)) {
              ipv6 <- c(ipv6, cidr)
            }
          }
        }
      }
      out[[nm]] <- list(name = nm, mac = cops_or_empty(iface$address, ""),
                        state = state, ipv4 = ipv4, ipv6 = ipv6,
                        mtu = cops_or_num(iface$mtu, NA_real_))
    }
    return(out)
  }
  # Fallback: ip -brief address
  for (l in trimws(strsplit(txt, "\n")[[1]])) {
    if (!nzchar(l) || grepl("^lo[[:space:]]", l)) next
    f <- strsplit(l, "[[:space:]]+", perl = TRUE)[[1]]
    if (length(f) < 2) next
    nm <- f[1]
    st <- f[2]
    addrs <- if (length(f) > 2) f[3:length(f)] else character(0)
    out[[nm]] <- list(name = nm, mac = "", state = st,
                      ipv4 = grep(":", addrs, invert = TRUE, value = TRUE),
                      ipv6 = grep(":", addrs, value = TRUE),
                      mtu = NA_real_)
  }
  out
}

# Parse `ip -j route` (or `ip route` fallback) and return the default gateway
# device/gateway plus per-device subnets.
cops_parse_net_route <- function(txt) {
  out <- list(default_dev = "", default_gateway = "", routes = list())
  if (!nzchar(txt)) return(out)
  txt <- trimws(txt)
  start <- regexpr("[", txt, fixed = TRUE)[1]
  if (start > 0) {
    ends <- gregexpr("]", txt, fixed = TRUE)[[1]]
    if (length(ends) > 0) {
      end <- max(ends)
      if (end > start) txt <- trimws(substr(txt, start, end))
    }
  }
  j <- tryCatch(jsonlite::fromJSON(txt, simplifyDataFrame = FALSE), error = function(e) NULL)
  if (is.list(j) && length(j) > 0 && is.list(j[[1]]) && !is.null(j[[1]]$dst)) {
    best_metric <- Inf
    for (r in j) {
      dev <- cops_or_empty(r$dev, "")
      if (identical(dev, "lo")) next
      dst <- cops_or_empty(r$dst, "")
      if (identical(dst, "default")) {
        metric <- cops_or_num(r$metric, Inf)
        if (metric < best_metric) {
          best_metric <- metric
          out$default_dev <- dev
          out$default_gateway <- cops_or_empty(r$gateway, "")
        }
      } else if (grepl("/", dst, fixed = TRUE)) {
        if (is.null(out$routes[[dev]])) out$routes[[dev]] <- list()
        out$routes[[dev]][[length(out$routes[[dev]]) + 1L]] <- list(
          dst = dst, gateway = cops_or_empty(r$gateway, ""),
          prefsrc = cops_or_empty(r$prefsrc, ""))
      }
    }
    return(out)
  }
  # Fallback: plain `ip route` or `netstat -r`
  best_metric <- Inf
  for (l in trimws(strsplit(txt, "\n")[[1]])) {
    if (!nzchar(l)) next
    m <- regmatches(l, regexec("^default\\s+via\\s+(\\S+)\\s+dev\\s+(\\S+)", l))[[1]]
    if (length(m) == 3) {
      dev <- m[3]
      if (identical(dev, "lo")) next
      metric <- cops_or_num(
        regmatches(l, regexec("\\smetric\\s+([0-9]+)", l))[[1]][2], Inf)
      if (metric < best_metric) {
        best_metric <- metric
        out$default_gateway <- m[2]
        out$default_dev <- dev
      }
      next
    }
    m2 <- regmatches(l, regexec("(\\d+\\.\\d+\\.\\d+\\.\\d+/\\d+)\\s+dev\\s+(\\S+)", l))[[1]]
    if (length(m2) == 3) {
      dev <- m2[3]
      if (identical(dev, "lo")) next
      if (is.null(out$routes[[dev]])) out$routes[[dev]] <- list()
      out$routes[[dev]][[length(out$routes[[dev]]) + 1L]] <- list(
        dst = m2[2], gateway = "", prefsrc = "")
    }
  }
  out
}

# Parse `ethtool -i` and `ethtool` output for each interface.
cops_parse_net_ethtool <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  pat <- "(?m)^===\\s+(.+?)\\s+===[\\r\\n]+([\\s\\S]*?)(?=(?:^===\\s+.+?\\s+===)|\\Z)"
  m <- regmatches(txt, gregexpr(pat, txt, perl = TRUE))[[1]]
  if (length(m) == 0) return(out)
  for (block in m) {
    nm <- trimws(regmatches(block, regexec("^===\\s+(.+?)\\s+===", block, perl = TRUE))[[1]][2])
    if (!nzchar(nm) || identical(nm, "lo")) next
    body <- trimws(gsub("^===\\s+.+?\\s+===[\\r\\n]+", "", block, perl = TRUE))
    # The first part is ethtool -i output; the rest is ethtool output,
    # separated by a line of three dashes.
    parts <- strsplit(body, "(?m)^---\\s*$", perl = TRUE)[[1]]
    info <- list(name = nm, speed = NA_real_, duplex = "",
                 link_detected = NA, driver = "", firmware_version = "",
                 bus_info = "", model = "", vendor = "")
    if (length(parts) > 0) {
      for (l in trimws(strsplit(parts[1], "\n")[[1]])) {
        m1 <- regmatches(l, regexec("^([A-Za-z0-9_\\-]+):\\s*(.*)$", l))[[1]]
        if (length(m1) == 3) {
          key <- tolower(trimws(m1[2]))
          val <- trimws(m1[3])
          if (identical(key, "driver")) info$driver <- val
          else if (identical(key, "firmware-version")) info$firmware_version <- val
          else if (identical(key, "bus-info")) info$bus_info <- val
          else if (identical(key, "version")) info$driver_version <- val
        }
      }
    }
    if (length(parts) > 1) {
      for (l in trimws(strsplit(parts[2], "\n")[[1]])) {
        m2 <- regmatches(l, regexec("^(\\S[^:]+):\\s*(.*)$", l))[[1]]
        if (length(m2) == 3) {
          key <- tolower(trimws(m2[2]))
          val <- trimws(m2[3])
          if (identical(key, "speed")) {
            mb <- regmatches(val, regexec("([0-9]+)\\s*([GM])b/s", val, ignore.case = TRUE))[[1]]
            if (length(mb) == 3) {
              n <- as.numeric(mb[2])
              mult <- if (tolower(mb[3]) == "g") 1000 else 1
              info$speed <- n * mult
            }
          } else if (identical(key, "duplex")) {
            info$duplex <- val
          } else if (identical(key, "link detected")) {
            info$link_detected <- identical(tolower(val), "yes")
          } else if (identical(key, "supported ports")) {
            # bus-info from ethtool -i is enough; keep this for future use
          }
        }
      }
    }
    if (is.null(out[[nm]])) {
      out[[nm]] <- info
    } else {
      existing <- out[[nm]]
      if (is.finite(info$speed) && !is.finite(existing$speed)) existing$speed <- info$speed
      if (nzchar(info$duplex) && !nzchar(existing$duplex)) existing$duplex <- info$duplex
      if (!is.na(info$link_detected) && is.na(existing$link_detected)) existing$link_detected <- info$link_detected
      if (nzchar(info$driver) && !nzchar(existing$driver)) existing$driver <- info$driver
      if (nzchar(info$firmware_version) && !nzchar(existing$firmware_version)) existing$firmware_version <- info$firmware_version
      if (nzchar(info$bus_info) && !nzchar(existing$bus_info)) existing$bus_info <- info$bus_info
      if (nzchar(info$model) && !nzchar(existing$model)) existing$model <- info$model
      if (nzchar(info$vendor) && !nzchar(existing$vendor)) existing$vendor <- info$vendor
      out[[nm]] <- existing
    }
  }
  out
}

# Parse `ip -j -d link show` and return interface details.
cops_parse_net_link_json <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  txt <- trimws(txt)
  start <- regexpr("[", txt, fixed = TRUE)[1]
  if (start > 0) {
    ends <- gregexpr("]", txt, fixed = TRUE)[[1]]
    if (length(ends) > 0) {
      end <- max(ends)
      if (end > start) txt <- trimws(substr(txt, start, end))
    }
  }
  j <- tryCatch(jsonlite::fromJSON(txt, simplifyDataFrame = FALSE), error = function(e) NULL)
  if (!is.list(j) || length(j) == 0) return(out)
  for (iface in j) {
    nm <- cops_or_empty(iface$ifname, "")
    if (!nzchar(nm) || identical(nm, "lo")) next
    link_type <- ""
    parent <- ""
    master <- ""
    vlan_id <- NA_integer_
    linkinfo <- if (!is.null(iface$linkinfo)) iface$linkinfo else list()
    if (!is.null(linkinfo$info_kind)) link_type <- linkinfo$info_kind
    if (!is.null(iface$link)) parent <- cops_or_empty(iface$link, "")
    if (!is.null(iface$master)) master <- cops_or_empty(iface$master, "")
    if (identical(link_type, "vlan") && !is.null(linkinfo$info_data$vid)) {
      vlan_id <- suppressWarnings(as.integer(linkinfo$info_data$vid))
    }
    if (identical(link_type, "")) {
      if (nzchar(master)) link_type <- "slave"
      else if (grepl("\\.[0-9]+$", nm)) { link_type <- "vlan"; vlan_id <- suppressWarnings(as.integer(sub(".*\\.", "", nm))) }
      else link_type <- "ether"
    }
    out[[nm]] <- list(
      name = nm,
      type = link_type,
      parent = parent,
      master = master,
      vlan_id = if (is.finite(vlan_id)) vlan_id else NA_integer_,
      broadcast = cops_or_empty(iface$broadcast, ""),
      qdisc = cops_or_empty(iface$qdisc, ""),
      promiscuity = cops_or_num(iface$promiscuity, NA_real_),
      allmulti = cops_or_num(iface$allmulti, NA_real_),
      min_mtu = cops_or_num(iface$min_mtu, NA_real_),
      max_mtu = cops_or_num(iface$max_mtu, NA_real_)
    )
  }
  out
}

# Parse `bridge -j link` and `bridge -j vlan` output.
cops_parse_net_bridge <- function(txt) {
  out <- list(members = list(), vlans = list())
  if (!nzchar(txt)) return(out)
  parts <- strsplit(txt, "(?m)^---\\s*$", perl = TRUE)[[1]]
  for (i in seq_along(parts)) {
    p <- trimws(parts[i])
    if (!nzchar(p)) next
    start <- regexpr("[", p, fixed = TRUE)[1]
    if (start > 0) {
      ends <- gregexpr("]", p, fixed = TRUE)[[1]]
      if (length(ends) > 0) {
        end <- max(ends)
        if (end > start) p <- trimws(substr(p, start, end))
      }
    }
    j <- tryCatch(jsonlite::fromJSON(p, simplifyDataFrame = FALSE), error = function(e) NULL)
    if (!is.list(j) || length(j) == 0) next
    for (rec in j) {
      nm <- cops_or_empty(rec$ifname, "")
      if (!nzchar(nm)) next
      if (i == 1) {
        out$members[[nm]] <- list(
          ifname = nm,
          master = cops_or_empty(rec[["master", exact = TRUE]], ""),
          state = cops_or_empty(rec[["state", exact = TRUE]], ""))
      } else {
        # `bridge -j vlan` nests VLAN records below `vlans`. Using rec$vlan
        # partially matched that list and attempted as.numeric(list(...)),
        # aborting a whole fleet fetch on hosts with bridge VLANs.
        vlan_records <- rec[["vlans", exact = TRUE]]
        vlan_ids <- if (is.list(vlan_records)) {
          vapply(vlan_records, function(vlan) {
            cops_or_num(vlan[["vlan", exact = TRUE]], NA_real_)
          }, numeric(1))
        } else {
          cops_or_num(rec[["vlan", exact = TRUE]], NA_real_)
        }
        vlan_ids <- vlan_ids[is.finite(vlan_ids)]
        out$vlans[[nm]] <- list(ifname = nm, vlan = unname(vlan_ids))
      }
    }
  }
  out
}

# Parse `/proc/net/bonding/*` output.
cops_parse_net_bonding <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  blocks <- strsplit(txt, "(?m)^===\\s+(.+?)\\s+===", perl = TRUE)[[1]]
  for (k in seq(2, length(blocks), by = 2)) {
    if (k > length(blocks)) next
    nm <- trimws(blocks[k])
    body <- if (k + 1 <= length(blocks)) blocks[k + 1] else ""
    if (!nzchar(nm) || !nzchar(body)) next
    bond <- list(name = nm, mode = "", slaves = character(), active = "", mii_status = "")
    for (l in trimws(strsplit(body, "\n")[[1]])) {
      m <- regmatches(l, regexec("^Bonding Mode:\\s*(.+)$", l, perl = TRUE))[[1]]
      if (length(m) == 2) bond$mode <- m[2]
      m <- regmatches(l, regexec("^Currently Active Slave:\\s*(.+)$", l, perl = TRUE))[[1]]
      if (length(m) == 2) bond$active <- m[2]
      m <- regmatches(l, regexec("^MII Status:\\s*(.+)$", l, perl = TRUE))[[1]]
      if (length(m) == 2) bond$mii_status <- m[2]
      if (grepl("^Slave Interface:", l, perl = TRUE)) {
        slave <- trimws(sub("^Slave Interface:", "", l))
        if (nzchar(slave)) bond$slaves <- c(bond$slaves, slave)
      }
    }
    out[[nm]] <- bond
  }
  out
}

# Parse `/etc/resolv.conf` into a list of DNS servers and search domains.
cops_parse_net_resolv <- function(txt) {
  out <- list(dns = character(), search = character())
  if (!nzchar(txt)) return(out)
  for (l in trimws(strsplit(txt, "\n")[[1]])) {
    if (!nzchar(l) || startsWith(l, "#") || startsWith(l, ";")) next
    f <- strsplit(l, "[[:space:]]+", perl = TRUE)[[1]]
    if (length(f) < 2) next
    if (identical(f[1], "nameserver")) out$dns <- c(out$dns, f[2])
    else if (identical(f[1], "search")) out$search <- c(out$search, f[-1])
  }
  out
}

# Parse `lldpcli show neighbors -f json` output.
cops_parse_net_lldp <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  j <- tryCatch(jsonlite::fromJSON(txt, simplifyDataFrame = FALSE), error = function(e) NULL)
  if (!is.list(j) || is.null(j$lldp)) return(out)
  # Real `lldpcli show neighbors -f json` nests records under "interface":
  # a single neighbor-bearing NIC collapses to a named object while several
  # emit as an array of one-key objects.  Older flat payloads carry the
  # ifname -> record map directly under `lldp`.  Normalize all three.
  im <- j$lldp$interface
  if (is.null(im)) im <- j$lldp
  if (length(im) && (is.null(names(im)) || any(!nzchar(names(im))))) {
    flat <- list()
    for (entry in im) {
      if (is.list(entry) && length(names(entry)))
        flat[names(entry)] <- entry
    }
    im <- flat
  }
  for (iface in names(im)) {
    neighbors <- list()
    entry <- im[[iface]]
    if (!is.null(entry$chassis)) {
      for (ch in names(entry$chassis)) {
        nbr <- list(local_if = iface, remote_system = ch, age = cops_or_empty(entry$age, ""))
        chrec <- entry$chassis[[ch]]
        if (!is.null(chrec$id) && !is.null(chrec$id$type)) nbr$chassis_id <- chrec$id$type
        if (!is.null(entry$port) && !is.null(entry$port$id)) nbr$port_id <- entry$port$id$value
        neighbors[[length(neighbors) + 1L]] <- nbr
      }
    }
    if (length(neighbors) > 0) out[[iface]] <- neighbors
  }
  out
}

# Parse the `___NET_LLDPAD___` section — `lldptool -t -n -i <if> -V <tlv>`
# TLV dumps emitted when the node runs lldpad instead of lldpd (RHEL ships
# lldpad via fcoe-utils where lldpd is absent).  Layout: `=== <if> ===`
# blocks of `<Name> TLV` headers with tab-indented `key: value` pairs.
# Maps to the same {remote_system, port_id, chassis_id} peer shape
# cops_parse_net_lldp produces so downstream consumers stay identical.
cops_parse_net_lldpad <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  cur_if <- NULL; tlv <- NULL; tlv_name <- NULL
  flush_tlv <- function() NULL
  finalize <- function() {
    if (is.null(cur_if) || !length(tlv)) return()
    nbr <- list(local_if = cur_if)
    chassis <- cops_or_empty(tlv[["Chassis ID"]], "")
    if (nzchar(chassis)) nbr$chassis_id <- chassis
    sysname <- cops_or_empty(tlv[["System Name"]], "")
    if (nzchar(sysname)) nbr$remote_system <- sysname
    port <- cops_or_empty(tlv[["Port ID"]],
                          cops_or_empty(tlv[["Port Description"]], ""))
    if (nzchar(port)) nbr$port_id <- port
    if (length(nbr) > 1L)
      out[[cur_if]] <<- c(out[[cur_if]], list(nbr))
  }
  for (line in strsplit(txt, "\n", fixed = TRUE)[[1L]]) {
    m <- regmatches(line, regexec("^=== (.+) ===$", line))[[1L]]
    if (length(m) == 2L) {
      finalize(); cur_if <- m[2L]; tlv <- list(); next
    }
    h <- regmatches(line, regexec("^(.+?)\\s+TLV\\s*$", line))[[1L]]
    if (length(h) == 2L) { tlv_name <- h[2L]; next }
    # value lines: either "\tKey: value" (multi-subtype TLV dump) or a
    # bare "\tvalue" (single-TLV -V query output).  A bare MAC like
    # "4c:d9:…" has a colon but no "key " prefix — only split on ": ".
    if (grepl("^\\s+\\S", line) && !is.null(tlv_name)) {
      val <- trimws(line)
      kv <- regmatches(val, regexec("^[A-Za-z]+: (.*)$", val))[[1L]]
      if (length(kv) == 2L) val <- kv[2L]
      # keep the most identity-bearing value per TLV (e.g. Chassis ID may
      # carry several subtypes — first one wins)
      if (is.null(tlv[[tlv_name]])) tlv[[tlv_name]] <- val
      next
    }
  }
  finalize()
  out
}

# Parse the agent's `___NET_IB___` sysfs dump.  Layout: `=== <ibdev> ===`
# blocks carrying `node_guid=`, `net=` (netdev names under device/net/),
# and one `port=` line per port (guid/lid/sm_lid/state/phys_state/rate/
# link_layer).  Keyed by netdev name so it attaches to nics[] like lldp.
cops_parse_net_ib <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  dev <- ""; nets <- character(); node_guid <- ""
  for (line in strsplit(txt, "\n", fixed = TRUE)[[1]]) {
    line <- trimws(line)
    if (!nzchar(line)) next
    m <- regmatches(line, regexec("^=== (.+) ===$", line))[[1]]
    if (length(m) == 2) { dev <- m[2]; nets <- character(); node_guid <- ""; next }
    kv <- strsplit(line, " +", fixed = FALSE)[[1]]
    kv <- kv[nzchar(kv)]
    parts <- regmatches(kv, regexec("^([a-z_]+)=(.*)$", kv))
    parts <- Filter(function(p) length(p) == 3, parts)
    if (length(parts) == 0) next
    rec <- stats::setNames(lapply(parts, function(p) p[3]),
                           vapply(parts, function(p) p[2], character(1)))
    if (identical(names(rec), "node_guid")) { node_guid <- cops_or_empty(rec$node_guid); next }
    if (identical(names(rec), "net")) { nets <- c(nets, cops_or_empty(rec$net)); next }
    if (!is.null(rec$port)) {
      rec$dev <- dev
      rec$node_guid <- node_guid
      rec$lid <- sub("^0x", "", cops_or_empty(rec$lid), ignore.case = TRUE)
      rec$sm_lid <- sub("^0x", "", cops_or_empty(rec$sm_lid), ignore.case = TRUE)
      rec$state <- sub("^[0-9]+: *", "", cops_or_empty(rec$state))
      rec$rate <- sub(" Gb/sec.*$", "", cops_or_empty(rec$rate))
      for (nm in nets) out[[nm]] <- rec
      if (length(nets) == 0) out[[dev]] <- rec
    }
  }
  out
}

# Parse `ibnetdiscover` output into a fabric link map.  Only switch
# blocks are needed for node-side peer resolution: each `[p] "..."[pp]
# (portguid)` line inside `Switch <n> "S-<guid>" # "<name>"` is a
# switch-port -> CA-port edge.  CA blocks are captured for completeness
# so the artifact can describe CA<->CA and switch<->switch links too.
cops_parse_ib_discover <- function(txt) {
  out <- list(switches = list(), links = list())
  if (!nzchar(txt)) return(out)
  cur_guid <- ""; cur_name <- ""; cur_is_switch <- FALSE
  for (line in strsplit(txt, "\n", fixed = TRUE)[[1]]) {
    m <- regmatches(line, regexec('^Switch\\s+\\d+\\s+"S-([0-9a-fA-F]+)"\\s*#\\s*"([^"]*)"', line))[[1]]
    if (length(m) == 3) {
      cur_guid <- tolower(m[2]); cur_name <- m[3]; cur_is_switch <- TRUE
      out$switches[[cur_guid]] <- list(guid = cur_guid, name = cur_name)
      next
    }
    m <- regmatches(line, regexec('^(Ca|Hca)\\s+\\d+\\s+"H-([0-9a-fA-F]+)"\\s*#\\s*"([^"]*)"', line))[[1]]
    if (length(m) == 4) { cur_guid <- tolower(m[3]); cur_name <- m[4]; cur_is_switch <- FALSE; next }
    m <- regmatches(line, regexec('^\\[(\\d+)\\]\\s+"[^"]*"\\[(\\d+)\\]\\(([0-9a-fA-F]+)\\)\\s*#\\s*"([^"]*)"?', line))[[1]]
    if (length(m) == 5) {
      out$links[[length(out$links) + 1L]] <- list(
        from_guid = cur_guid, from_port = as.integer(m[2]),
        from_is_switch = cur_is_switch, from_name = cur_name,
        to_port_guid = tolower(m[4]), to_port = as.integer(m[3]),
        to_desc = m[5])
    }
  }
  out
}

# Fabric-map lookup: resolve a node's IB port GUID to the switch name +
# port it is cabled to, using the artifact written by bin/cops-ib-collect.
# Cached per fabric.json mtime — callers run this once per NIC at merge.
.cops_ib_fabric_cache <- new.env(parent = emptyenv())
cops_ib_fabric_peer <- function(port_guid) {
  guid <- tolower(gsub("[^0-9a-fA-F]", "", cops_or_empty(port_guid)))
  if (!nzchar(guid)) return(NULL)
  path <- file.path(COPS_IB_DIR, "fabric.json")
  if (!file.exists(path)) return(NULL)
  mt <- file.mtime(path)
  cached <- .cops_ib_fabric_cache$map
  if (is.null(cached) || !identical(.cops_ib_fabric_cache$mtime, mt)) {
    fabric <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
                       error = function(e) NULL)
    idx <- list()
    if (is.list(fabric) && is.list(fabric$links)) {
      for (ln in fabric$links) {
        if (!isTRUE(ln$from_is_switch)) next
        idx[[tolower(cops_or_empty(ln$to_port_guid))]] <- list(
          switch = cops_or_empty(ln$from_name), port = ln$from_port,
          guid = cops_or_empty(ln$from_guid))
      }
    }
    .cops_ib_fabric_cache$map <- idx
    .cops_ib_fabric_cache$mtime <- mt
    cached <- idx
  }
  cached[[guid]]
}

cops_parse_ssh_inventory <- function(txt) {
  if (is.null(txt) || !nzchar(as.character(txt)[1])) {
    return(list(system = list(), processors = list(), memory = list(),
                pcie = list(), drives = list(), nics = list(), source = "ssh"))
  }

  next_markers <- c("___LSCPU___", "___DMIDECODE_CPU___", "___DMIDECODE_CACHE___",
                    "___DMIDECODE_MEM___", "___DMIDECODE_SYSTEM___", "___LSPCI___",
                    "___LSBLK___", "___NET_ADDR___", "___NET_LINK___", "___NET_IP___",
                    "___NET_ROUTE___", "___NET_LINK_JSON___", "___NET_NEIGH___",
                    "___NET_BRIDGE___", "___NET_BONDING___", "___NET_NMCLI___",
                    "___NET_RESOLV___", "___NET_HOSTNAME_FQDN___", "___NET_LLDP___",
                    "___NET_LLDPAD___", "___NET_IB___",
                    "___NET_ETHTOOL___", "___NET_ETHTOOL_STATS___",
                    "___SENSORS___", "___MDSTAT___", "__COPS_DETAIL__")

  lscpu <- cops_inv_sub(txt, "___LSCPU___", next_markers[next_markers != "___LSCPU___"])
  dmi_cpu <- cops_inv_sub(txt, "___DMIDECODE_CPU___", next_markers[next_markers != "___DMIDECODE_CPU___"])
  dmi_cache <- cops_inv_sub(txt, "___DMIDECODE_CACHE___", next_markers[next_markers != "___DMIDECODE_CACHE___"])
  dmi_mem <- cops_inv_sub(txt, "___DMIDECODE_MEM___", next_markers[next_markers != "___DMIDECODE_MEM___"])
  dmi_sys <- cops_inv_sub(txt, "___DMIDECODE_SYSTEM___", next_markers[next_markers != "___DMIDECODE_SYSTEM___"])
  lspci <- cops_inv_sub(txt, "___LSPCI___", next_markers[next_markers != "___LSPCI___"])
  lsblk <- cops_inv_sub(txt, "___LSBLK___", next_markers[next_markers != "___LSBLK___"])
  net_addr <- cops_inv_sub(txt, "___NET_ADDR___", "___NET_LINK___")
  net_link <- cops_inv_sub(txt, "___NET_LINK___", "___NET_IP___")
  net_ip <- cops_inv_sub(txt, "___NET_IP___", "___NET_ROUTE___")
  net_route <- cops_inv_sub(txt, "___NET_ROUTE___", "___NET_LINK_JSON___")
  net_link_json <- cops_inv_sub(txt, "___NET_LINK_JSON___", "___NET_NEIGH___")
  net_neigh <- cops_inv_sub(txt, "___NET_NEIGH___", "___NET_BRIDGE___")
  net_bridge <- cops_inv_sub(txt, "___NET_BRIDGE___", "___NET_BONDING___")
  net_bonding <- cops_inv_sub(txt, "___NET_BONDING___", "___NET_NMCLI___")
  net_nmcli <- cops_inv_sub(txt, "___NET_NMCLI___", "___NET_RESOLV___")
  net_resolv <- cops_inv_sub(txt, "___NET_RESOLV___", "___NET_HOSTNAME_FQDN___")
  net_fqdn <- cops_inv_sub(txt, "___NET_HOSTNAME_FQDN___", "___NET_LLDP___")
  net_lldp <- cops_inv_sub(txt, "___NET_LLDP___", "___NET_LLDPAD___")
  net_lldpad <- cops_inv_sub(txt, "___NET_LLDPAD___", "___NET_IB___")
  net_ib <- cops_inv_sub(txt, "___NET_IB___", "___NET_ETHTOOL___")
  net_ethtool <- cops_inv_sub(txt, "___NET_ETHTOOL___", "___SENSORS___")
  sensors_txt <- cops_inv_sub(txt, "___SENSORS___", "___MDSTAT___")
  mdstat <- cops_inv_sub(txt, "___MDSTAT___", "__COPS_DETAIL__")

  # --- system (DMI types 0-3) ---
  system <- list()
  if (nzchar(dmi_sys)) {
    sys_blocks <- strsplit(dmi_sys, "(?m)^Handle", perl = TRUE)[[1]]
    for (b in sys_blocks) {
      if (!nzchar(trimws(b))) next
      b_lines <- strsplit(b, "\n")[[1]]
      b_lines <- trimws(b_lines)
      hdr <- paste(b_lines, collapse = " ")
      if (grepl("BIOS Information", hdr, ignore.case = TRUE)) {
        system$bios_vendor <- cops_inv_value(b_lines, "Vendor")
        system$bios_version <- cops_inv_value(b_lines, "Version")
        system$bios_release_date <- cops_inv_value(b_lines, "Release Date")
      } else if (grepl("System Information", hdr, ignore.case = TRUE)) {
        system$manufacturer <- cops_inv_value(b_lines, "Manufacturer")
        system$product_name <- cops_inv_value(b_lines, "Product Name")
        system$version <- cops_inv_value(b_lines, "Version")
        system$serial <- cops_inv_value(b_lines, "Serial Number")
        system$uuid <- cops_inv_value(b_lines, "UUID")
        system$sku <- cops_inv_value(b_lines, "SKU Number")
        system$family <- cops_inv_value(b_lines, "Family")
      } else if (grepl("Base Board Information", hdr, ignore.case = TRUE)) {
        system$baseboard_manufacturer <- cops_inv_value(b_lines, "Manufacturer")
        system$baseboard_product <- cops_inv_value(b_lines, "Product Name")
        system$baseboard_serial <- cops_inv_value(b_lines, "Serial Number")
      } else if (grepl("Chassis Information", hdr, ignore.case = TRUE)) {
        system$chassis_manufacturer <- cops_inv_value(b_lines, "Manufacturer")
        system$chassis_type <- cops_inv_value(b_lines, "Type")
        system$chassis_serial <- cops_inv_value(b_lines, "Serial Number")
      }
    }
  }

  # --- processors (DMI type 4) ---
  cache_by_handle <- cops_parse_dmi_cache(dmi_cache)
  processors <- list()
  if (nzchar(dmi_cpu)) {
    blocks <- strsplit(dmi_cpu, "(?m)^Handle", perl = TRUE)[[1]]
    for (b in blocks) {
      lines <- strsplit(b, "\n")[[1]]
      lines <- trimws(lines)
      if (length(lines) < 2) next
      socket <- cops_inv_value(lines, "Socket Designation")
      if (!nzchar(socket)) next
      status <- cops_inv_value(lines, "Status")
      if (grepl("Unpopulated|Disabled|Not", status, ignore.case = TRUE)) next
      l1h <- tolower(cops_inv_value(lines, "L1 Cache Handle"))
      l2h <- tolower(cops_inv_value(lines, "L2 Cache Handle"))
      l3h <- tolower(cops_inv_value(lines, "L3 Cache Handle"))
      processors[[length(processors) + 1L]] <- list(
        socket = socket,
        manufacturer = cops_inv_value(lines, "Manufacturer"),
        model = cops_inv_value(lines, "Version"),
        family = cops_inv_value(lines, "Family"),
        physical_cores = suppressWarnings(as.integer(cops_inv_value(lines, "Core Count"))),
        threads = suppressWarnings(as.integer(cops_inv_value(lines, "Thread Count"))),
        max_mhz = cops_inv_mhz(cops_inv_value(lines, "Max Speed")),
        current_mhz = cops_inv_mhz(cops_inv_value(lines, "Current Speed")),
        microcode = cops_inv_value(lines, "ID"),
        signature = cops_inv_value(lines, "Signature"),
        voltage = cops_inv_value(lines, "Voltage"),
        cache_l1 = if (nzchar(l1h)) cops_or_empty(cache_by_handle[[l1h]]) else "",
        cache_l2 = if (nzchar(l2h)) cops_or_empty(cache_by_handle[[l2h]]) else "",
        cache_l3 = if (nzchar(l3h)) cops_or_empty(cache_by_handle[[l3h]]) else ""
      )
    }
  }
  # If DMI yielded processors but lscpu has Architecture, patch it in.
  if (length(processors) > 0 && nzchar(lscpu)) {
    lsc <- strsplit(lscpu, "\n")[[1]]
    arch <- cops_inv_value(lsc, "Architecture")
    if (nzchar(arch)) {
      for (i in seq_along(processors)) {
        if (!nzchar(cops_or_empty(processors[[i]]$architecture))) processors[[i]]$architecture <- arch
      }
    }
  }

  # Fallback to lscpu summary if DMI CPU is empty.
  if (length(processors) == 0 && nzchar(lscpu)) {
    lsc <- strsplit(lscpu, "\n")[[1]]
    arch <- cops_inv_value(lsc, "Architecture")
    mdl <- cops_inv_value(lsc, "Model name")
    cores <- suppressWarnings(as.integer(cops_inv_value(lsc, "CPU(s)")))
    if (is.na(cores)) cores <- suppressWarnings(as.integer(cops_inv_value(lsc, "Core(s) per socket"))) *
      suppressWarnings(as.integer(cops_inv_value(lsc, "Socket(s)")))
    sockets <- suppressWarnings(as.integer(cops_inv_value(lsc, "Socket(s)")))
    if (is.na(sockets)) sockets <- 1L
    threads <- suppressWarnings(as.integer(cops_inv_value(lsc, "Thread(s) per core")))
    if (is.na(threads)) threads <- 1L
    speed <- cops_inv_mhz(cops_inv_value(lsc, "CPU MHz"))
    processors[[1L]] <- list(socket = "CPU0", manufacturer = "",
                             architecture = arch,
                             model = mdl, family = "",
                             physical_cores = if (is.na(cores)) 1L else cores,
                             threads = if (is.na(threads)) 1L else threads,
                             max_mhz = speed, current_mhz = speed,
                             cache_l1d = cops_inv_value(lsc, "L1d cache"),
                             cache_l1i = cops_inv_value(lsc, "L1i cache"),
                             cache_l2 = cops_inv_value(lsc, "L2 cache"),
                             cache_l3 = cops_inv_value(lsc, "L3 cache"))
  }

  # --- memory (DMI type 17) ---
  memory <- list()
  if (nzchar(dmi_mem)) {
    blocks <- strsplit(dmi_mem, "(?m)^Handle", perl = TRUE)[[1]]
    for (b in blocks) {
      lines <- strsplit(b, "\n")[[1]]
      lines <- trimws(lines)
      if (length(lines) < 2) next
      size <- cops_inv_value(lines, "Size")
      locator <- cops_inv_value(lines, "Locator")
      if (!nzchar(size) && !nzchar(locator)) next
      populated <- nzchar(size) && !grepl("No Module|Not Installed|none", size, ignore.case = TRUE)
      total_width <- suppressWarnings(as.integer(cops_inv_mhz(cops_inv_value(lines, "Total Width"))))
      data_width <- suppressWarnings(as.integer(cops_inv_mhz(cops_inv_value(lines, "Data Width"))))
      has_ecc <- if (is.finite(total_width) && is.finite(data_width) && total_width > data_width) TRUE else NA
      memory[[length(memory) + 1L]] <- list(
        locator = cops_inv_value(lines, "Locator"),
        bank = cops_inv_value(lines, "Bank Locator"),
        manufacturer = cops_inv_value(lines, "Manufacturer"),
        part_number = cops_inv_value(lines, "Part Number"),
        serial = cops_inv_value(lines, "Serial Number"),
        size = cops_inv_mb(size),
        speed = cops_inv_mhz(cops_inv_value(lines, "Speed")),
        configured_speed = cops_inv_mhz(cops_inv_value(lines, "Configured Memory Speed")),
        configured_voltage = cops_inv_value(lines, "Configured Voltage"),
        rank = cops_inv_value(lines, "Rank"),
        form_factor = cops_inv_value(lines, "Form Factor"),
        type = cops_inv_value(lines, "Type"),
        total_width = total_width,
        data_width = data_width,
        ecc = has_ecc,
        populated = populated
      )
    }
  }

  # --- PCIe ---
  pcie <- list()
  if (nzchar(lspci)) {
    tryCatch({
      df <- read.csv(text = lspci, header = FALSE, stringsAsFactors = FALSE,
                     quote = '"', comment.char = "", strip.white = TRUE)
      for (i in seq_len(nrow(df))) {
        row <- as.list(df[i, ])
        names(row) <- NULL
        if (nzchar(as.character(row[[1]]))) {
          pcie[[length(pcie) + 1L]] <- list(
            pci_address = as.character(row[[1]]),
            class = as.character(row[[2]]),
            vendor = as.character(row[[3]]),
            device = as.character(row[[4]]),
            slot = as.character(if (length(row) >= 5) row[[5]] else "")
          )
        }
      }
    }, error = function(e) NULL)
  }

  # --- drives ---
  cops_lsblk_drive <- function(d) {
    name <- as.character(if (!is.null(d$name)) d$name else "")
    sz <- as.character(if (!is.null(d$size)) d$size else "")
    model <- trimws(as.character(if (!is.null(d$model)) d$model else ""))
    type <- as.character(if (!is.null(d$type)) d$type else "disk")
    state <- as.character(if (!is.null(d$state)) d$state else "")
    rota <- if (!is.null(d$rota)) as.integer(d$rota) else NA_integer_
    tran <- as.character(if (!is.null(d$tran)) d$tran else "")
    serial <- as.character(if (!is.null(d$serial)) d$serial else "")
    vendor <- as.character(if (!is.null(d$vendor)) d$vendor else "")
    media <- if (identical(type, "rom")) "CD/DVD" else if (identical(tran, "nvme")) "NVMe" else if (identical(tran, "ata")) "SATA" else if (isTRUE(rota == 0)) "SSD" else if (isTRUE(rota == 1)) "HDD" else "Unknown"
    protocol <- if (identical(tran, "nvme")) "NVMe" else if (identical(tran, "sas")) "SAS" else if (identical(tran, "ata")) "SATA" else if (identical(tran, "usb")) "USB" else toupper(tran)
    list(name = name, size = sz, size_gb = cops_size_to_gb(sz),
         model = model, type = type, state = state,
         media = media, protocol = protocol, serial = serial,
         vendor = vendor, rota = rota, tran = tran)
  }

  drives <- list()
  if (nzchar(lsblk)) {
    if (grepl("^\\s*\\{", lsblk)) {
      tryCatch({
        j <- jsonlite::fromJSON(lsblk, simplifyDataFrame = FALSE)
        devs <- if (!is.null(j$blockdevices)) j$blockdevices else list()
        for (d in devs) {
          if (identical(as.character(d$type), "disk")) {
            drives[[length(drives) + 1L]] <- cops_lsblk_drive(d)
          }
        }
      }, error = function(e) NULL)
    } else {
      lns <- trimws(strsplit(lsblk, "\n")[[1]])
      lns <- lns[nzchar(lns)]
      # skip header
      if (length(lns) > 0 && grepl("^NAME", lns[1])) lns <- lns[-1]
      for (l in lns) {
        f <- strsplit(l, "[[:space:]]+", perl = TRUE)[[1]]
        name <- f[1]
        size <- if (length(f) >= 2) f[2] else ""
        type <- if (length(f) >= 4) f[4] else "disk"
        model <- if (length(f) >= 5) f[5] else ""
        state <- if (length(f) >= 6) f[6] else ""
        drives[[length(drives) + 1L]] <- list(name = name, size = size,
                                              size_gb = cops_size_to_gb(size),
                                              type = type, model = model,
                                              state = state, media = "Unknown",
                                              protocol = "Unknown", serial = "",
                                              vendor = "", rota = NA_integer_,
                                              tran = "")
      }
    }
  }

  # --- NICs ---
  nics <- list()
  if (nzchar(net_addr)) {
    for (l in trimws(strsplit(net_addr, "\n")[[1]])) {
      m <- regmatches(l, regexec("^([^=]+)=(.+)$", l))[[1]]
      if (length(m) == 3 && nzchar(m[2])) {
        nm <- trimws(m[2])
        if (identical(nm, "lo")) next
        nics[[length(nics) + 1L]] <- list(name = nm, mac = trimws(m[3]),
                                          speed = NA_real_, vendor = "", model = "")
      }
    }
  }
  if (nzchar(net_link)) {
    for (l in trimws(strsplit(net_link, "\n")[[1]])) {
      f <- strsplit(l, "[[:space:]]+")[[1]]
      if (length(f) < 2) next
      nm <- f[1]
      if (identical(nm, "lo")) next
      st <- f[2]
      existing <- vapply(nics, function(n) n$name, character(1))
      idx <- match(nm, existing)
      if (!is.na(idx)) {
        if (nzchar(st)) nics[[idx]]$state <- st
      } else {
        nics[[length(nics) + 1L]] <- list(name = nm, mac = "",
                                          speed = NA_real_, vendor = "", model = "", state = st)
      }
    }
  }

  ip_info <- cops_parse_net_ip(net_ip)
  route_info <- cops_parse_net_route(net_route)
  ethtool_info <- cops_parse_net_ethtool(net_ethtool)
  link_json <- cops_parse_net_link_json(net_link_json)
  bridge_info <- cops_parse_net_bridge(net_bridge)
  bonding_info <- cops_parse_net_bonding(net_bonding)
  lldp_info <- cops_parse_net_lldp(net_lldp)
  lldpad_info <- cops_parse_net_lldpad(net_lldpad)
  ib_info <- cops_parse_net_ib(net_ib)
  resolv <- cops_parse_net_resolv(net_resolv)
  fqdn <- cops_or_empty(net_fqdn, "")
  network <- list(
    fqdn = fqdn,
    dns = resolv$dns,
    search = resolv$search,
    neighbors = if (nzchar(net_neigh)) tryCatch(jsonlite::fromJSON(trimws(net_neigh), simplifyDataFrame = FALSE), error = function(e) list()) else list(),
    bridges = bridge_info,
    bonds = bonding_info,
    lldp = lldp_info,
    ib = ib_info,
    nmcli = net_nmcli
  )

  for (i in seq_along(nics)) {
    nm <- nics[[i]]$name
    info <- ip_info[[nm]]
    if (!is.null(info)) {
      if (nzchar(info$mac) && !nzchar(nics[[i]]$mac)) nics[[i]]$mac <- info$mac
      if (nzchar(info$state) && !nzchar(nics[[i]]$state)) nics[[i]]$state <- info$state
      if (length(info$ipv4) > 0) nics[[i]]$ipv4 <- info$ipv4
      if (length(info$ipv6) > 0) nics[[i]]$ipv6 <- info$ipv6
      nics[[i]]$mtu <- info$mtu
    }
    et <- ethtool_info[[nm]]
    if (!is.null(et)) {
      if (is.finite(et$speed) && !is.finite(nics[[i]]$speed)) nics[[i]]$speed <- et$speed
      if (nzchar(et$driver)) nics[[i]]$driver <- et$driver
      if (nzchar(et$bus_info)) nics[[i]]$bus_info <- et$bus_info
      if (nzchar(et$model)) nics[[i]]$model <- et$model
      if (nzchar(et$vendor)) nics[[i]]$vendor <- et$vendor
      if (nzchar(et$duplex)) nics[[i]]$duplex <- et$duplex
      if (!is.na(et$link_detected)) nics[[i]]$link_detected <- et$link_detected
      if (nzchar(et$firmware_version)) nics[[i]]$firmware_version <- et$firmware_version
      if (nzchar(info$state) && tolower(info$state) == "up") nics[[i]]$link_detected <- TRUE
    }
    lj <- link_json[[nm]]
    if (!is.null(lj)) {
      if (nzchar(lj$type)) nics[[i]]$link_type <- lj$type
      if (nzchar(lj$parent)) nics[[i]]$parent <- lj$parent
      if (nzchar(lj$master)) nics[[i]]$master <- lj$master
      if (is.finite(lj$vlan_id)) nics[[i]]$vlan_id <- lj$vlan_id
      if (nzchar(lj$qdisc)) nics[[i]]$qdisc <- lj$qdisc
      if (is.finite(lj$min_mtu) && !is.finite(nics[[i]]$mtu)) nics[[i]]$mtu <- lj$min_mtu
      if (is.finite(lj$max_mtu) && !is.finite(nics[[i]]$mtu)) nics[[i]]$mtu <- lj$max_mtu
    }
    br <- bridge_info$members[[nm]]
    if (!is.null(br) && nzchar(br$master)) nics[[i]]$bridge <- br$master
    bond <- bonding_info[[nm]]
    if (!is.null(bond)) {
      nics[[i]]$bond <- bond$name
      nics[[i]]$bond_mode <- bond$mode
      nics[[i]]$bond_slaves <- bond$slaves
      nics[[i]]$bond_active <- bond$active
      nics[[i]]$bond_state <- bond$mii_status
    }
    if (!is.null(lldp_info[[nm]])) nics[[i]]$lldp <- lldp_info[[nm]]
    # lldpad TLVs fill interfaces lldpd's JSON didn't cover — same peer
    # record shape, appended rather than merged so provenance stays flat.
    if (!is.null(lldpad_info[[nm]]))
      nics[[i]]$lldp <- c(nics[[i]]$lldp %||% list(), lldpad_info[[nm]])
    if (!is.null(ib_info[[nm]])) nics[[i]]$ib <- ib_info[[nm]]

    # VLAN ID fallback from interface name (e.g. eno1.177)
    if (!is.finite(nics[[i]]$vlan_id) && grepl("\\.[0-9]+$", nm, perl = TRUE)) {
      nics[[i]]$vlan_id <- suppressWarnings(as.integer(sub(".*\\.", "", nm)))
    }

    nics[[i]]$is_uplink <- identical(route_info$default_dev, nm)
    nics[[i]]$gateway <- if (nics[[i]]$is_uplink) route_info$default_gateway else ""
    subnet <- ""
    if (length(nics[[i]]$ipv4) > 0) {
      subnet <- nics[[i]]$ipv4[1]
    } else if (!is.null(route_info$routes[[nm]]) && length(route_info$routes[[nm]]) > 0) {
      subnet <- route_info$routes[[nm]][[1]]$dst
    }
    nics[[i]]$subnet <- subnet
  }

  list(system = system, processors = processors, memory = memory,
       pcie = pcie, drives = drives, nics = nics,
       network = network,
       sensors = sensors_txt,
       mdstat = mdstat, raid_arrays = cops_parse_mdstat(mdstat),
       source = "ssh")
}

cops_parse_filesystems <- function(txt) {
  lines <- strsplit(txt, "\n")[[1]]
  if (length(lines) < 2) return(list())
  lines <- trimws(lines)
  out <- list()
  for (l in lines[-1]) {
    f <- strsplit(l, "[[:space:]]+")[[1]]
    if (length(f) >= 6) {
      out[[length(out) + 1]] <- list(device = f[1], size = f[2], used = f[3],
                                       avail = f[4], percent = f[5], mount = f[6])
    }
  }
  out
}

cops_parse_nvidia_smi <- function(txt) {
  if (!nzchar(txt)) return(list(present = FALSE))
  lines <- strsplit(txt, "\n")[[1]]
  lines <- trimws(lines[nzchar(lines)])
  header <- grep("Driver Version", lines, value = TRUE, fixed = TRUE)
  driver <- if (length(header)) cops_first_match("Driver Version:[[:space:]]*([^[:space:]|]+)", header[1], "") else ""
  cuda <- if (length(header)) cops_first_match("CUDA Version:[[:space:]]*([^[:space:]|]+)", header[1], "") else ""
  lines <- lines[!grepl("Driver Version", lines, fixed = TRUE)]
  gpus <- list()
  for (l in lines) {
    f <- strsplit(l, ",", fixed = TRUE)[[1]]
    f <- trimws(f)
    if (length(f) >= 16) {
      gpus[[length(gpus) + 1]] <- list(
        index = suppressWarnings(as.integer(f[1])),
        name = f[2], brand = f[2], uuid = f[3], pci = f[4],
        driver_version = f[5],
        temperature_c = suppressWarnings(as.numeric(f[6])),
        utilization_pct = suppressWarnings(as.numeric(f[7])),
        utilization_memory_pct = suppressWarnings(as.numeric(f[8])),
        memory_total_mb = suppressWarnings(as.numeric(f[9])),
        memory_used_mb = suppressWarnings(as.numeric(f[10])),
        power_w = suppressWarnings(as.numeric(f[11])),
        power_limit_w = suppressWarnings(as.numeric(f[12])),
        fan_pct = suppressWarnings(as.numeric(f[13])),
        clock_gr_mhz = suppressWarnings(as.numeric(f[14])),
        clock_mem_mhz = suppressWarnings(as.numeric(f[15])),
        pstate = f[16]
      )
    } else if (length(f) >= 5) {
      # Backward-compatible parser for snapshots collected by older probes.
      gpus[[length(gpus) + 1]] <- list(
        index = length(gpus), name = f[1], brand = f[1],
        temperature_c = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[2]))),
        utilization_pct = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[3]))),
        memory_total_mb = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[4]))),
        memory_used_mb = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[5]))),
        power_w = if (length(f) >= 6) suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[6]))) else NA_real_
      )
    }
  }
  list(present = length(gpus) > 0, gpus = gpus,
       driver_version = if (nzchar(driver)) driver else if (length(gpus)) gpus[[1]]$driver_version else NULL,
       cuda_version = if (nzchar(cuda)) cuda else NULL)
}

cops_first_match <- function(pattern, txt, default = "") {
  if (!nzchar(txt)) return(default)
  m <- regmatches(txt, regexpr(pattern, txt, perl = TRUE))
  if (length(m) == 0 || length(m[[1]]) == 0) return(default)
  m <- m[[1]][1]
  if (is.na(m) || !nzchar(m)) return(default)
  sub(pattern, "\\1", m, perl = TRUE)
}

# Extract chassis-level power without mistaking an individual GPU, CPU, or
# PSU sensor for the server total. Vendors use several different SDR labels:
# NVIDIA DGX exposes PWR_SYSTEM while Dell commonly uses Pwr Consumption.
cops_parse_ipmi_server_power <- function(sdr_raw) {
  if (is.null(sdr_raw) || !length(sdr_raw)) return(NA_real_)
  sdr_raw <- as.character(sdr_raw)[1]
  if (is.na(sdr_raw) || !nzchar(sdr_raw)) return(NA_real_)

  patterns <- c(
    "(?im)^[[:space:]]*PWR_SYSTEM[[:space:]]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:Watts|W)\\b",
    "(?im)^[[:space:]]*Pwr Consumption[[:space:]]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:Watts|W)\\b",
    "(?im)^[[:space:]]*(?:Power Consumption|System Power|Total Power|System Level)[[:space:]]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:Watts|W)\\b",
    "(?im)^[[:space:]]*(?:Power|Watts)[^\\n|]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:Watts|W)\\b"
  )
  for (pattern in patterns) {
    value <- suppressWarnings(as.numeric(cops_first_match(pattern, sdr_raw, "")))
    # > 0, not >= 0: a powered-on node cannot draw 0 Watts — several BMCs
    # report a literal 0 when the power sensor is unreadable, and that
    # bogus zero must fall through to the DCMI reading rather than
    # surface as fact.
    if (length(value) == 1L && is.finite(value) && value > 0) return(value)
  }
  NA_real_
}

# `ipmi-dcmi --get-system-power-statistics` — most BMCs implement DCMI even
# when their SDR
# exposes no power sensor (e.g. Supermicro storage heads report only temps and
# fans). Wording varies across vendors; prefer the instantaneous reading and
# fall back to the sample-period average.
cops_parse_dcmi_power <- function(dcmi_raw) {
  if (is.null(dcmi_raw) || !length(dcmi_raw)) return(NA_real_)
  dcmi_raw <- as.character(dcmi_raw)[1]
  if (is.na(dcmi_raw) || !nzchar(dcmi_raw)) return(NA_real_)
  patterns <- c(
    "(?im)Instantaneous power reading[^0-9]*([0-9.]+)[[:space:]]*(?:Watts?|W)\\b",
    "(?im)Average power reading[^0-9]*([0-9.]+)[[:space:]]*(?:Watts?|W)\\b",
    "(?im)(?:Current|System) power[^0-9:]*:[^0-9]*([0-9.]+)[[:space:]]*(?:Watts?|W)\\b"
  )
  for (pattern in patterns) {
    value <- suppressWarnings(as.numeric(cops_first_match(pattern, dcmi_raw, "")))
    if (length(value) == 1L && is.finite(value) && value > 0) return(value)
  }
  NA_real_
}

# ---------------------------------------------------------------------------
# Slurm collector
# ---------------------------------------------------------------------------

COPS_SLURM_SECTIONS <- c(
  sinfo = "COPS_SINFO",
  scontrol = "COPS_SCONTROL",
  squeue = "COPS_SQUEUE",
  sacct = "COPS_SACCT",
  partitions = "COPS_PARTITIONS"
)

# Scheduler collection runs in a forked worker because ssh::ssh_exec_internal()
# cannot interrupt a transport that stops responding.  Remote coreutils timeout
# bounds each Slurm command; this parent-side deadline bounds the SSH transport
# and the complete cluster attempt as well.
cops_slurm_command_timeout <- function() {
  value <- suppressWarnings(as.integer(Sys.getenv(
    "COPS_SLURM_COMMAND_TIMEOUT_SECONDS", "45")))
  if (is.na(value) || value < 10L) value <- 45L
  min(value, 300L)
}

cops_slurm_cluster_timeout <- function(command_timeout = cops_slurm_command_timeout()) {
  value <- suppressWarnings(as.integer(Sys.getenv(
    "COPS_SLURM_CLUSTER_TIMEOUT_SECONDS", "")))
  fallback <- min(600L, max(90L, as.integer(command_timeout) *
                              length(COPS_SLURM_SECTIONS) + 30L))
  if (is.na(value) || value < 30L) fallback else min(value, 900L)
}

cops_validate_slurm_cluster_name <- function(name) {
  name <- cops_clean_scalar(name)
  if (!nzchar(name) || nchar(name, type = "bytes") > 128L ||
      !grepl("^[A-Za-z0-9][A-Za-z0-9._-]*$", name)) return(NULL)
  name
}

cops_slurm_result <- function(cluster, state, message = "", succeeded = character(0),
                              failed = character(0), timed_out = FALSE) {
  list(cluster = cops_clean_scalar(cluster), state = state, message = message,
       succeeded = unique(as.character(succeeded)), failed = unique(as.character(failed)),
       timed_out = isTRUE(timed_out))
}

cops_slurm_status_class <- function(status) {
  status <- suppressWarnings(as.integer(status)[1L])
  if (is.na(status)) return("missing_status")
  if (status %in% c(124L, 137L, 143L)) return("timeout")
  if (status == 127L) return("command_unavailable")
  if (status == 0L) "" else "command_failed"
}

# Parse both section bodies and their explicit command status.  Missing
# delimiters/status markers are failures, including a transport break or a
# parent-side kill midway through the response.
cops_parse_slurm_batch_output <- function(text, outer_status = 0L, stderr = "") {
  if (is.null(text)) text <- ""
  full <- paste(text, collapse = "\n")
  lines <- if (nzchar(full)) strsplit(full, "\n", fixed = TRUE)[[1L]] else character(0)
  pieces <- stats::setNames(as.list(rep("", length(COPS_SLURM_SECTIONS))),
                           names(COPS_SLURM_SECTIONS))
  statuses <- stats::setNames(rep(NA_integer_, length(COPS_SLURM_SECTIONS)),
                             names(COPS_SLURM_SECTIONS))
  body_section <- rep("", length(lines))
  start_tokens <- stats::setNames(
    names(COPS_SLURM_SECTIONS),
    paste0("---", unname(COPS_SLURM_SECTIONS), "_START---"))
  end_tokens <- stats::setNames(
    names(COPS_SLURM_SECTIONS),
    paste0("---", unname(COPS_SLURM_SECTIONS), "_END---"))
  current <- NULL

  for (line_index in seq_along(lines)) {
    line <- lines[[line_index]]
    start_index <- match(line, names(start_tokens), nomatch = 0L)
    if (start_index > 0L) {
      current <- unname(start_tokens[[start_index]])
      next
    }
    end_index <- match(line, names(end_tokens), nomatch = 0L)
    if (end_index > 0L) {
      end_match <- unname(end_tokens[[end_index]])
      if (identical(current, end_match)) current <- NULL
      next
    }
    if (startsWith(line, "---COPS_") && grepl("_STATUS=", line, fixed = TRUE)) {
      status_match <- regexec("^---(COPS_[A-Z]+)_STATUS=([0-9]+)---$", line)
      values <- regmatches(line, status_match)[[1L]]
      if (length(values) == 3L) {
        section <- names(COPS_SLURM_SECTIONS)[COPS_SLURM_SECTIONS == values[[2L]]]
        if (length(section)) statuses[[section[[1L]]]] <- suppressWarnings(as.integer(values[[3L]]))
        next
      }
    }
    if (!is.null(current)) body_section[[line_index]] <- current
  }
  for (name in names(pieces)) {
    pieces[[name]] <- paste(lines[body_section == name], collapse = "\n")
  }

  failed <- names(statuses)[is.na(statuses) | statuses != 0L]
  succeeded <- names(statuses)[!is.na(statuses) & statuses == 0L]
  outer <- suppressWarnings(as.integer(outer_status)[1L])
  list(pieces = pieces, statuses = statuses, failed = failed, succeeded = succeeded,
       complete = length(failed) == 0L && isTRUE(outer == 0L),
       outer_status = outer,
       stderr = cops_clean_scalar(stderr))
}

cops_write_slurm_attempt <- function(record, out_dir) {
  cops_write_json_atomic(record, file.path(out_dir, "last_attempt.json"))
  invisible(record)
}

#' Read one cluster's latest collection attempt state ("collected",
#' "partial", "failed", "missing" when never attempted, "unknown" on an
#' unreadable record).  UI surfaces use this so a failed/exporter-unreachable
#' cluster renders its real state instead of silently degrading to zeros.
cops_slurm_attempt_state <- function(cluster) {
  name <- cops_validate_slurm_cluster_name(cluster)
  if (is.null(name)) return(list(state = "unknown", message = ""))
  p <- file.path(COPS_SLURM_DIR, name, "last_attempt.json")
  if (!file.exists(p)) return(list(state = "missing", message = ""))
  rec <- tryCatch(jsonlite::fromJSON(p, simplifyVector = FALSE),
                  error = function(e) NULL)
  if (is.null(rec)) return(list(state = "unknown", message = ""))
  list(state = cops_or_dash(rec$state, "unknown"),
       message = cops_or_dash(rec$message, ""))
}

# Fetch the framed Slurm command batch from the exporter on a head/login
# node.  The exporter's GET /slurm emits the same ---COPS_<SECTION>_START---
# / _STATUS / _END_ markers the R-side parser expects, so the output feeds
# cops_parse_slurm_batch_output() unchanged.  Returns a list shaped like
# exec_remote() output plus `ok`, `message` and `timed_out`.
cops_slurm_exporter_batch <- function(host, port = NULL, timeout = 300L) {
  host <- sub("^[^@]+@", "", cops_or_dash(host, ""))
  if (!nzchar(host)) {
    return(list(ok = FALSE, message = "no exporter host configured",
                stdout = "", status = 127L, stderr = "", timed_out = FALSE))
  }
  if (is.null(port)) port <- cops_agent_port()
  url <- cops_agent_url_for_host(host, "/slurm", port)
  tls <- cops_agent_tls()
  # The R curl handle fails with "unknown option" on this host's libcurl;
  # the system curl binary is the reliable path.  GET /slurm returns a raw
  # framed body, not the {ok,data} JSON envelope.
  resp <- cops_curl_get_text(url, timeout = timeout,
                             ca = tls$ca, cert = tls$cert, key = tls$key)
  if (!isTRUE(resp$ok)) {
    msg <- cops_or_dash(resp$output, "unknown error")
    timed <- grepl("timed? ?out", msg, ignore.case = TRUE)
    status <- as.integer(resp$http_status %||% 0L)
    return(list(ok = FALSE,
                message = sprintf("exporter %s:%d %s: %s", host,
                                  as.integer(port),
                                  if (timed) "timed out"
                                  else if (status > 0L) sprintf("HTTP %d", status)
                                  else "unreachable",
                                  msg),
                stdout = resp$text, status = if (timed) 124L else if (status > 0L) status else 255L,
                stderr = msg, timed_out = timed))
  }
  list(ok = TRUE, stdout = resp$text, status = 0L, stderr = "", timed_out = FALSE)
}

#' Collect Slurm data from a single cluster. Designed to run in its own
#' worker process so each cluster gets an independent exporter-HTTP
#' request and a parent-enforced transport deadline.
cops_collect_one_slurm_cluster <- function(cl, i, total, keyfile = NULL) {
  name <- cops_validate_slurm_cluster_name(cl$name)
  if (is.null(name)) {
    return(cops_slurm_result(cops_clean_scalar(cl$name), "failed",
                             "invalid scheduler cluster name",
                             failed = names(COPS_SLURM_SECTIONS)))
  }
  login <- if (!is.null(cl$login_node)) cl$login_node else if (!is.null(cl$head_node)) cl$head_node else name
  out_dir <- file.path(COPS_SLURM_DIR, name)
  dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

  attempted_at <- cops_timestamp()

  # Slurm collection goes over the native exporter HTTP API: the exporter on
  # the head/login node runs the same framed command batch locally and
  # returns the delimited sections.  No SSH transport remains on this path —
  # an unreachable exporter yields an honest "failed" source state rather
  # than a silent fallback.
  port <- suppressWarnings(as.integer(cl$exporter_port %||% ""))
  if (is.null(port) || is.na(port) || port < 1L) port <- cops_agent_port()
  http_host <- sub("^[^@]+@", "", cops_or_dash(
    cl$exporter_host %||% login, ""))

  command_timeout <- cops_slurm_command_timeout()
  combined <- cops_slurm_exporter_batch(
    http_host, port = port,
    timeout = cops_slurm_cluster_timeout(command_timeout))
  if (!isTRUE(combined$ok)) {
    rec <- list(cluster = name,
                display_name = if (!is.null(cl$public_name)) cl$public_name else name,
                login_node = login, attempted_at = attempted_at, state = "failed",
                message = combined$message,
                transport = "exporter_http",
                failed_sections = unname(names(COPS_SLURM_SECTIONS)))
    cops_write_slurm_attempt(rec, out_dir)
    return(cops_slurm_result(name, "failed", rec$message,
                             failed = names(COPS_SLURM_SECTIONS),
                             timed_out = isTRUE(combined$timed_out)))
  }
  parsed <- cops_parse_slurm_batch_output(combined$stdout, combined$status, combined$stderr)
  pieces <- parsed$pieces
  state <- if (isTRUE(parsed$complete)) "collected" else if (length(parsed$succeeded)) "partial" else "failed"
  section_record <- function(name) {
    status <- parsed$statuses[[name]]
    list(status = if (is.na(status)) 1L else status,
         stdout = pieces[[name]],
         stderr = if (is.na(status) || status != 0L) parsed$stderr else "",
         stderr_class = cops_slurm_status_class(status))
  }

  rec <- list(
    cluster = name,
    display_name = if (!is.null(cl$public_name)) cl$public_name else name,
    login_node = login,
    attempted_at = attempted_at,
    collected_at = if (identical(state, "collected")) attempted_at else NULL,
    state = state,
    outer_status = parsed$outer_status,
    succeeded_sections = unname(parsed$succeeded),
    failed_sections = unname(parsed$failed),
    sinfo = section_record("sinfo"),
    scontrol = section_record("scontrol"),
    squeue = section_record("squeue"),
    sacct = section_record("sacct"),
    partitions = section_record("partitions")
  )

  # Always retain current attempt diagnostics.  Publish slurm.json only for a
  # complete generation so a failed/partial run cannot replace last-known-good
  # scheduler data or refresh its freshness timestamp.
  cops_write_slurm_attempt(rec, out_dir)
  if (identical(state, "collected")) {
    cops_write_json_atomic(rec, file.path(out_dir, "slurm.json"))
  }
  message <- if (identical(state, "collected")) "scheduler collection complete" else
    sprintf("scheduler collection %s: %s", state, paste(parsed$failed, collapse = ", "))
  cops_slurm_result(name, state, message, succeeded = parsed$succeeded,
                    failed = parsed$failed)
}


cops_slurm_collection_groups <- function(clusters) {
  groups <- if (is.null(clusters$clusters)) list() else clusters$clusters
  Filter(function(cluster) {
    kind <- tolower(cops_clean_scalar(cluster$kind, "slurm"))
    login <- cops_clean_scalar(
      if (!is.null(cluster$login_node)) cluster$login_node else cluster$head_node)
    !kind %in% c("none", "bare_metal", "bare metal", "baremetal") && nzchar(login)
  }, groups)
}

cops_slurm_timeout_record <- function(cl) {
  name <- cops_validate_slurm_cluster_name(cl$name)
  result_name <- cops_clean_scalar(cl$name)
  if (is.null(name)) {
    return(cops_slurm_result(result_name, "failed", "invalid scheduler cluster name",
                             failed = names(COPS_SLURM_SECTIONS), timed_out = TRUE))
  }
  login <- cops_clean_scalar(
    if (!is.null(cl$login_node)) cl$login_node else cl$head_node, name)
  out_dir <- file.path(COPS_SLURM_DIR, name)
  dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)
  attempted_at <- cops_timestamp()
  rec <- list(
    cluster = name,
    display_name = if (!is.null(cl$public_name)) cl$public_name else name,
    login_node = login,
    attempted_at = attempted_at,
    collected_at = NULL,
    state = "failed",
    message = "scheduler cluster attempt exceeded the local deadline",
    succeeded_sections = character(0),
    failed_sections = unname(names(COPS_SLURM_SECTIONS)),
    timed_out = TRUE
  )
  cops_write_slurm_attempt(rec, out_dir)
  cops_slurm_result(name, "failed", rec$message,
                    failed = names(COPS_SLURM_SECTIONS), timed_out = TRUE)
}

# Execute up to three cluster attempts concurrently and reap them without an
# unbounded mclapply wait.  Every unfinished child is terminated at the batch
# deadline, then represented by an explicit failed attempt record.
cops_collect_slurm_batch <- function(indices, groups, keyfile = NULL,
                                     worker_timeout = cops_slurm_cluster_timeout()) {
  indices <- as.integer(indices)
  worker_timeout <- suppressWarnings(as.numeric(worker_timeout)[1L])
  if (!is.finite(worker_timeout) || worker_timeout <= 0) worker_timeout <- cops_slurm_cluster_timeout()
  total <- length(groups)
  jobs <- lapply(indices, function(i) {
    parallel::mcparallel(
      cops_collect_one_slurm_cluster(groups[[i]], i, total, keyfile),
      silent = TRUE)
  })
  pids <- vapply(jobs, function(job) as.character(job$pid), character(1))
  pid_index <- stats::setNames(indices, pids)
  pending <- pids
  results <- stats::setNames(vector("list", length(indices)), as.character(indices))
  started <- Sys.time()

  while (length(pending)) {
    pending_jobs <- jobs[match(pending, pids)]
    ready <- suppressWarnings(parallel::mccollect(
      pending_jobs, wait = FALSE, timeout = 0))
    if (!is.null(ready) && length(ready)) {
      for (pid in intersect(names(ready), pending)) {
        idx <- pid_index[[pid]]
        value <- ready[[pid]]
        if (inherits(value, "try-error") || !is.list(value) ||
            is.null(value$state)) {
          value <- cops_slurm_result(
            cops_clean_scalar(groups[[idx]]$name), "failed",
            if (inherits(value, "try-error")) as.character(value) else
              "scheduler worker returned no valid result",
            failed = names(COPS_SLURM_SECTIONS))
        }
        results[[as.character(idx)]] <- value
        pending <- setdiff(pending, pid)
      }
    }
    if (!length(pending)) break

    elapsed <- as.numeric(difftime(Sys.time(), started, units = "secs"))
    if (is.finite(elapsed) && elapsed >= worker_timeout) {
      for (pid in pending) {
        suppressWarnings(try(tools::pskill(as.integer(pid), tools::SIGTERM), silent = TRUE))
      }
      Sys.sleep(0.05)
      for (pid in pending) {
        if (cops_fs_exists(file.path("/proc", pid))) {
          suppressWarnings(try(tools::pskill(as.integer(pid), tools::SIGKILL), silent = TRUE))
        }
        idx <- pid_index[[pid]]
        results[[as.character(idx)]] <- cops_slurm_timeout_record(groups[[idx]])
      }
      suppressWarnings(parallel::mccollect(
        jobs[match(pending, pids)], wait = FALSE, timeout = 0))
      pending <- character(0)
      break
    }
    Sys.sleep(0.05)
  }
  unname(results[as.character(indices)])
}

cops_collect_slurm <- function(clusters = NULL, keyfile = NULL,
                               worker_timeout = NULL) {
  cops_ensure_collection_dirs()
  t0 <- Sys.time()

  if (is.null(clusters)) clusters <- cops_load_clusters()
  clusters$clusters <- cops_slurm_collection_groups(clusters)
  if (length(clusters$clusters) == 0) {
    cops_write_source_state("slurm", "not_configured",
                           message = "no scheduler-backed groups configured")
    return(invisible(list(state = "not_configured", results = list())))
  }

  total <- length(clusters$clusters)
  # Run each cluster in a separate worker so connections are created after
  # the fork and never shared.  Cap at min(3, total) so we do not
  # oversubscribe the head-node agents.
  cops_write_source_state("slurm", "running", current = 0, total = total,
                         message = sprintf("collecting %d clusters in parallel", total))
  cores <- min(total, 3L)
  if (is.null(worker_timeout)) worker_timeout <- cops_slurm_cluster_timeout()
  results <- vector("list", total)
  batches <- split(seq_len(total), ceiling(seq_len(total) / cores))
  completed <- 0L
  for (indices in batches) {
    batch_results <- cops_collect_slurm_batch(
      indices, clusters$clusters, keyfile = keyfile,
      worker_timeout = worker_timeout)
    results[indices] <- batch_results
    completed <- completed + length(indices)
    states_so_far <- vapply(Filter(Negate(is.null), results), function(x) {
      cops_clean_scalar(x$state, "failed")
    }, character(1))
    interim_state <- if (length(states_so_far) && all(states_so_far == "collected"))
      "running" else "partial"
    cops_write_source_state(
      "slurm", interim_state, current = completed, total = total,
      nodes = sum(states_so_far == "collected"),
      message = sprintf("%d/%d scheduler clusters attempted", completed, total))
  }

  states <- vapply(results, function(x) cops_clean_scalar(x$state, "failed"), character(1))
  good <- sum(states == "collected")
  final_state <- if (good == total) "done" else if (any(states %in% c("collected", "partial")))
    "partial" else "failed"
  failed_names <- vapply(results[states != "collected"], function(x) {
    cops_clean_scalar(x$cluster, "unknown")
  }, character(1))
  detail <- if (identical(final_state, "done")) {
    sprintf("%d clusters", total)
  } else {
    sprintf("%d/%d complete; incomplete: %s", good, total,
            paste(failed_names, collapse = ", "))
  }
  elapsed <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
  cops_write_source_state("slurm", final_state, current = total, total = total,
                         nodes = good,
                         message = sprintf("%s in %.1fs", detail, elapsed))
  invisible(list(state = final_state, results = results, elapsed_seconds = elapsed))
}

cops_slurm_clusters_from_cache <- function() {
  files <- list.files(COPS_SLURM_DIR, pattern = "slurm\\.json$", recursive = TRUE,
                      full.names = TRUE)
  found <- list()
  for (f in files) {
    rec <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
    if (is.null(rec) || !nzchar(cops_clean_scalar(rec$cluster)) ||
        !nzchar(cops_clean_scalar(rec$login_node))) next
    found[[length(found) + 1L]] <- list(
      name = cops_clean_scalar(rec$cluster),
      public_name = cops_clean_scalar(rec$display_name, cops_clean_scalar(rec$cluster)),
      login_node = cops_clean_scalar(rec$login_node))
  }
  list(clusters = found)
}

#' Resolve a Slurm node name to the cluster that owns it.
#'
#' Tries the cached node->cluster map, then the inventory cluster column,
#' then falls back to matching the node prefix heuristically.
cops_node_cluster <- function(hostname, node_clusters = NULL, racks = NULL) {
  # Agent Registry cluster is authoritative when an agent/Slurm identity map
  # has correlated this asset (Target Agent architecture).
  if (exists("cops_identity_cluster")) {
    reg <- tryCatch(cops_identity_cluster(hostname, node_clusters, racks),
                    error = function(e) NULL)
    if (!is.null(reg) && nzchar(reg)) return(reg)
  }

  # Real name forms only — canonical + registry aliases/slurm names, never
  # transforms.
  names <- c(hostname)
  if (exists("cops_registry_canonical_names"))
    names <- c(names, tryCatch(cops_registry_canonical_names(hostname),
                             error = function(e) character(0)))
  if (exists("cops_resolve_asset")) {
    res <- tryCatch(cops_resolve_asset(hostname), error = function(e) NULL)
    a <- res$asset %||% NULL
    if (!is.null(a))
      names <- c(names, cops_registry_str(a$slurm_name),
                 cops_registry_str(a$slurm_hostname))
  }
  names <- unique(names[!is.na(names) & nzchar(names)])

  # Cached Slurm mapping is authoritative.
  if (!is.null(node_clusters) && length(node_clusters) > 0) {
    for (n in names) {
      if (n %in% names(node_clusters)) return(node_clusters[[n]])
    }
  }

  # Inventory cluster column.
  if (!is.null(racks) && is.data.frame(racks) && "cluster" %in% names(racks)) {
    matches <- which(tolower(racks$hostname) %in% tolower(names))
    if (length(matches) > 0) {
      cl <- cops_clean_scalar(racks$cluster[matches[1]])
      if (nzchar(cl)) return(cl)
    }
  }

  NULL
}


# ---------------------------------------------------------------------------
# Merge engine
# ---------------------------------------------------------------------------

cops_read_ipmi <- function(hostname) {
  f <- file.path(COPS_IPMI_DIR, paste0(hostname, ".json"))
  if (!cops_fs_exists(f)) return(NULL)
  tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
}

cops_read_ssh <- function(hostname) {
  f <- file.path(COPS_SSH_DIR, paste0(hostname, ".json"))
  if (!cops_fs_exists(f)) return(NULL)
  tryCatch({
    data <- jsonlite::fromJSON(f, simplifyVector = FALSE)
    # Strip ethtool_stats from legacy collection files.  This field is a raw
    # text dump of `ethtool -S` that was never parsed or consumed by any UI
    # or report, yet it accounted for ~1.8 MB per node (up to 70% of the
    # merged snapshot size on GPU nodes with many VFs).
    if (!is.null(data$inventory$ethtool_stats)) data$inventory$ethtool_stats <- NULL
    data
  }, error = function(e) NULL)
}


# Parse an scontrol show node block once instead of running a separate regex
# for every field.  This avoids re-scanning the raw block for each lookup.
cops_parse_slurm_block <- function(block) {
  if (!nzchar(block)) return(list())
  lines <- strsplit(block, "\n", fixed = TRUE)[[1]]
  keys <- character(0)
  vals <- character(0)
  for (line in lines) {
    line <- trimws(line)
    if (!nzchar(line)) next
    if (startsWith(line, "Reason=")) {
      keys <- c(keys, "Reason")
      vals <- c(vals, sub("^Reason=", "", line))
      next
    }
    m <- gregexpr("([[:alnum:]_]+)=([^[:space:]]+)", line, perl = TRUE)
    matches <- unlist(regmatches(line, m))
    if (is.null(matches) || length(matches) == 0) next
    for (tok in matches) {
      kv <- strsplit(tok, "=", fixed = TRUE)[[1]]
      if (length(kv) >= 2) {
        keys <- c(keys, kv[1])
        vals <- c(vals, paste(kv[-1], collapse = "="))
      }
    }
  }
  if (length(keys) == 0) return(list())
  out <- as.list(vals)
  names(out) <- keys
  out
}

cops_slurm_display_state <- function(state) {
  state <- toupper(cops_clean_scalar(state, "UNKNOWN"))
  sub("[+~-].*$", "", state)
}

# Read every cluster snapshot once and index all nodes/jobs. The previous
# implementation reparsed multi-megabyte scontrol output for every inventory
# row, making each merge and therefore each drawer update unnecessarily slow.
cops_build_slurm_index <- function() {
  files <- list.files(COPS_SLURM_DIR, pattern = "slurm\\.json$", recursive = TRUE,
                      full.names = TRUE)
  index <- list()
  for (f in files) {
    cluster <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
    if (is.null(cluster) || is.null(cluster$scontrol$stdout)) next
    jobs_by_node <- list()
    if (!is.null(cluster$squeue$stdout) && nzchar(cluster$squeue$stdout)) {
      for (line in strsplit(cluster$squeue$stdout, "\n", fixed = TRUE)[[1]]) {
        fields <- strsplit(line, "|", fixed = TRUE)[[1]]
        if (length(fields) == 14 && nzchar(fields[14])) {
          job <- list(job_id = fields[1], user = fields[2], account = fields[3],
                      name = fields[4], state = fields[5], runtime = fields[6],
                      time_limit = fields[7], time_left = fields[8],
                      cpus = suppressWarnings(as.integer(fields[9])),
                      partition = fields[10], gres = fields[11],
                      command = fields[12], work_dir = fields[13])
          node_name <- fields[14]
        } else if (length(fields) == 12 && nzchar(fields[12])) {
          job <- list(job_id = fields[1], user = fields[2], account = fields[3],
                      name = fields[4], state = fields[5], runtime = fields[6],
                      time_limit = fields[7], time_left = fields[8],
                      cpus = suppressWarnings(as.integer(fields[9])),
                      partition = fields[10], gres = fields[11])
          node_name <- fields[12]
        } else if (length(fields) == 10 && nzchar(fields[10])) {
          # Backward compatibility with snapshots collected before dynamic
          # Slurm reservation limits were added.
          job <- list(job_id = fields[1], user = fields[2], account = fields[3],
                      name = fields[4], state = fields[5], runtime = fields[6],
                      cpus = suppressWarnings(as.integer(fields[7])),
                      partition = fields[8], gres = fields[9])
          node_name <- fields[10]
        } else next
        jobs_by_node[[node_name]] <- c(jobs_by_node[[node_name]], list(job))
      }
    }
    blocks <- strsplit(cluster$scontrol$stdout, "\\n[[:space:]]*\\n", perl = TRUE)[[1]]
    for (block in blocks) {
      name <- cops_first_match("NodeName=([^[:space:]]+)", block, "")
      if (!nzchar(name)) next
      fields <- cops_parse_slurm_block(block)
      state <- cops_or_empty(fields$State, "UNKNOWN")
      gres <- cops_or_empty(fields$Gres, "")
      gpu_total <- suppressWarnings(as.integer(cops_first_match("gpu:([0-9]+)", gres, NA_character_)))
      alloc_tres <- cops_or_empty(fields$AllocTRES, "")
      gpu_allocated <- suppressWarnings(as.integer(cops_first_match("gres/gpu=([0-9]+)", alloc_tres, NA_character_)))
      jobs <- jobs_by_node[[name]]
      users <- if (length(jobs)) unique(vapply(jobs, function(j) j$user, "")) else character(0)
      state_parts <- strsplit(state, "[+~-]", perl = TRUE)[[1]]
      state_flags <- if (length(state_parts) > 1) state_parts[-1] else character(0)
      # DYNAMIC_NORM is node-registration metadata, not an operational state.
      # Keep meaningful flags for diagnostics but present IDLE+DYNAMIC_NORM as IDLE.
      state_flags <- state_flags[!state_flags %in% c("DYNAMIC_NORM")]
      display_state <- cops_slurm_display_state(state)
      # scontrol reports the desired drain state with a base such as MIXED,
      # IDLE, or ALLOCATED (e.g. "MIXED+DRAIN"), but sinfo shows the effective
      # long state: "draining" while jobs are still running and "drained" once
      # they finish.  Preserve DOWN/FAIL precedence, then override to the
      # correct drain variant using the active job count.
      if (grepl("DRAIN", state) && !grepl("(DOWN|FAIL)", state)) {
        display_state <- if (length(jobs) > 0) "DRAINING" else "DRAINED"
        # Drop the DRAIN flag so the rendered label is one effective state.
        state_flags <- state_flags[!grepl("DRAIN", state_flags)]
      }
      reason <- cops_or_empty(fields$Reason, "")
      reason_set_by <- cops_first_match("\\[([^@]+)@[^]]+\\]", reason, "")
      reason_set_at <- cops_first_match("\\[[^@]+@([^]]+)\\]", reason, "")
      rec <- list(state = "collected", status = "ok", node_state = display_state,
                  state_raw = state, state_base = display_state,
                  state_flags = state_flags, reason = reason,
                  reason_set_by = reason_set_by, reason_set_at = reason_set_at,
                  safe_for_maintenance = grepl("DRAIN", state) && length(jobs) == 0,
                  cluster = cluster$cluster, collected_at = cluster$collected_at,
                  cpu_allocated = suppressWarnings(as.integer(cops_or_empty(fields$CPUAlloc, NA_character_))),
                  cpu_total = suppressWarnings(as.integer(cops_or_empty(fields$CPUTot, NA_character_))),
                  cpu_load = suppressWarnings(as.numeric(cops_or_empty(fields$CPULoad, NA_character_))),
                  memory_allocated_mb = suppressWarnings(as.numeric(cops_or_empty(fields$AllocMem, NA_character_))),
                  memory_total_mb = suppressWarnings(as.numeric(cops_or_empty(fields$RealMemory, NA_character_))),
                  memory_free_mb = suppressWarnings(as.numeric(cops_or_empty(fields$FreeMem, NA_character_))),
                  gres = gres, gpu_total = gpu_total, gpu_allocated = gpu_allocated,
                  partitions = strsplit(cops_or_empty(fields$Partitions, ""), ",", fixed = TRUE)[[1]],
                  slurm_version = cops_or_empty(fields$Version, ""),
                  boot_time = cops_or_empty(fields$BootTime, ""),
                  slurmd_start_time = cops_or_empty(fields$SlurmdStartTime, ""),
                  active_jobs = length(jobs), users = users, jobs = jobs, raw = block)
      keys <- c(name)
      if (exists("cops_registry_canonical_names"))
        keys <- c(keys, tryCatch(cops_registry_canonical_names(name),
                               error = function(e) character(0)))
      for (key in unique(keys)) index[[key]] <- rec
    }
  }
  index
}


cops_derive_node_metrics <- function(merged, slurm, ipmi_current, ssh_current, slurm_current) {
  # Live rack-mode metrics. These are built only from the source snapshots
  # collected above; unavailable values remain explicit rather than zero.
  metric_mode <- function(value, unit, source, collected_at, status = "ok",
                          source_state = "collected") {
    if (!identical(source_state, "collected")) {
      return(list(value = NULL, status = source_state, label = "", source = source,
                  collected_at = collected_at))
    }
    valid <- length(value) == 1 && is.numeric(value) && !is.na(value) && is.finite(value)
    if (!valid) return(list(value = NULL, status = "not_collected", label = "", source = source,
                            collected_at = collected_at))
    list(value = value, status = status,
         label = sprintf("%g %s", round(value, 1), unit), source = source,
         collected_at = collected_at)
  }
  ipmi_at <- merged$sources$ipmi$collected_at
  ssh_at <- merged$sources$ssh$collected_at
  metric_number <- function(x) suppressWarnings(as.numeric(gsub("[^0-9.-]", "", as.character(x)[1])))
  temps <- if (!is.null(merged$sensors$temperatures)) merged$sensors$temperatures else list()
  temp_values <- if (length(temps)) suppressWarnings(vapply(temps, function(x) as.numeric(x$value), 0)) else numeric(0)
  temp_names <- if (length(temps)) tolower(vapply(temps, function(x) cops_clean_scalar(x$name), "")) else character(0)
  pick_temp <- function(pattern) {
    hit <- which(grepl(pattern, temp_names) & is.finite(temp_values))
    if (length(hit)) temp_values[hit[1]] else NA_real_
  }
  inlet_temp <- pick_temp("inlet")
  if (is.na(inlet_temp)) inlet_temp <- pick_temp("exhaust|ambient")
  if (is.na(inlet_temp) && any(is.finite(temp_values))) inlet_temp <- max(temp_values[is.finite(temp_values)])
  cpu_hits <- which(grepl("cpu|processor", temp_names) & is.finite(temp_values))
  if (!length(cpu_hits)) {
    # Dell servers commonly expose CPU package sensors simply as "Temp".
    # Exclude environmental/GPU/VR/PDB readings before using that fallback.
    cpu_hits <- which(grepl("^temp(?:[[:space:]][0-9]+)?$", temp_names) &
                        !grepl("inlet|exhaust|ambient|gpu|pdb|vr", temp_names) &
                        is.finite(temp_values))
  }
  cpu_temp_max <- if (length(cpu_hits)) max(temp_values[cpu_hits]) else NA_real_
  sdr_raw <- if (!is.null(merged$sdr$raw)) merged$sdr$raw else ""
  server_power <- cops_parse_ipmi_server_power(sdr_raw)
  power_source <- "ipmi_sdr"
  # FreeIPMI OOB records carry a typed sensor list instead of raw text —
  # read the power/utilization readings directly from it when raw is absent.
  oob_sensors <- merged$sdr$sensors %||% list()
  oob_sensor_value <- function(pattern) {
    if (!length(oob_sensors)) return(NA_real_)
    hits <- which(grepl(pattern, tolower(vapply(oob_sensors,
      function(s) cops_or_dash(s$name, ""), character(1)))))
    vals <- suppressWarnings(vapply(oob_sensors[hits],
      function(s) as.numeric(s$reading), numeric(1)))
    vals <- vals[is.finite(vals)]
    if (length(vals)) max(vals) else NA_real_
  }
  if (!is.finite(server_power)) {
    sp <- oob_sensor_value("pwr consumption|consumption|power")
    if (is.finite(sp)) {
      server_power <- sp
      power_source <- "ipmi_sdr"
    }
  }
  if (!is.finite(server_power)) {
    # Typed DCMI reading from the OOB record, else the legacy raw stdout.
    dcmi_w <- suppressWarnings(as.numeric(
      cops_or_dash(if (is.list(merged$dcmi_power))
        merged$dcmi_power$current_power_w, NA_real_)))
    if (!is.finite(dcmi_w)) {
      dcmi_w <- cops_parse_dcmi_power(if (is.list(merged$dcmi_power)) merged$dcmi_power$raw else "")
    }
    if (is.finite(dcmi_w)) {
      server_power <- dcmi_w
      power_source <- "ipmi_dcmi"
    }
  }
  cpu_txt <- cops_first_match("(?im)^CPU Usage[^\\n|]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:percent|%)", sdr_raw, "")
  cpu_pct <- suppressWarnings(as.numeric(cpu_txt))
  if (!is.finite(cpu_pct)) cpu_pct <- oob_sensor_value("^cpu usage$")
  mem_txt <- cops_first_match("(?im)^MEM Usage[^\\n|]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:percent|%)", sdr_raw, "")
  mem_pct <- suppressWarnings(as.numeric(mem_txt))
  if (!is.finite(mem_pct)) mem_pct <- oob_sensor_value("^mem usage$")
  gpu_devices <- if (!is.null(merged$gpu$devices)) merged$gpu$devices else list()
  gpu_util <- if (length(gpu_devices)) {
    values <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$utilization_pct), 0))
    if (any(is.finite(values))) mean(values[is.finite(values)]) else NA_real_
  } else NA_real_
  ipmi_metric <- function(value, unit) {
    if (is.finite(value)) {
      list(value = value,
           status = if (ipmi_current) "ok" else as.character(merged$sources$ipmi$state),
           unit = unit)
    } else {
      list(value = NULL,
           status = if (ipmi_current) "not_collected" else as.character(merged$sources$ipmi$state),
           unit = unit)
    }
  }
  ssh_metric <- function(value, unit = NULL) {
    if (!ssh_current) return(list(value = NULL, status = merged$sources$ssh$state, unit = unit))
    if (is.finite(value)) list(value = value, status = "ok", unit = unit)
    else list(value = NULL, status = "not_collected", unit = unit)
  }
  # Agent-native utilization block: cpu_utilization_pct (a real /proc/stat
  # delta), memory_used_pct, sampled_at, warmup, and cpu_status
  # (ok/warming_up/error).  Preferred over IPMI SDR text — it works on
  # non-Dell hardware where "CPU Usage | ... percent" never appears, and it
  # reports warm-up/failure honestly instead of collapsing to a fake 0%.
  agent_util <- if (is.list(merged$utilization)) merged$utilization else NULL
  agent_sampled_at <- cops_or_dash(
    if (is.list(agent_util)) agent_util$sampled_at else NULL, ssh_at)
  agent_cpu <- suppressWarnings(as.numeric(
    if (is.list(agent_util)) agent_util$cpu_utilization_pct else NA_real_))
  if (!length(agent_cpu) || !is.finite(agent_cpu)) agent_cpu <- NA_real_
  agent_mem <- suppressWarnings(as.numeric(
    if (is.list(agent_util)) agent_util$memory_used_pct else NA_real_))
  if (!length(agent_mem) || !is.finite(agent_mem)) agent_mem <- NA_real_
  agent_cpu_status <- tolower(cops_or_dash(
    if (is.list(agent_util)) agent_util$cpu_status else NULL, ""))
  agent_warmup <- isTRUE(if (is.list(agent_util)) agent_util$warmup else FALSE)
  agent_metric <- function(value, unit, sampled_at = agent_sampled_at,
                           status = NULL) {
    # Mirrors ipmi_metric but credits the agent and stamps the evidence so
    # cops_metric_display() can age it into "stale" on its own clock.
    if (!ssh_current) {
      return(list(value = NULL, status = as.character(merged$sources$ssh$state),
                  unit = unit, source = "agent", collected_at = sampled_at))
    }
    if (!is.null(status)) {
      return(list(value = NULL, status = status, unit = unit,
                  source = "agent", collected_at = sampled_at))
    }
    if (is.finite(value)) {
      list(value = value, status = "ok", unit = unit,
           source = "agent", collected_at = sampled_at)
    } else {
      list(value = NULL, status = "not_collected", unit = unit,
           source = "agent", collected_at = sampled_at)
    }
  }
  merged$bmc$inlet_temp_c <- ipmi_metric(inlet_temp, "C")
  merged$bmc$cpu_temp_max_c <- ipmi_metric(cpu_temp_max, "C")
  merged$bmc$power_w <- ipmi_metric(server_power, "W")
  if (is.null(merged$os)) merged$os <- list()
  # Resolution order for cpu_pct/memory_pct:
  #   1. agent utilization block when the agent reports a usable reading on a
  #      current OS record;
  #   2. Dell IPMI SDR "CPU Usage"/"MEM Usage" text (older hardware);
  #   3. a stale agent reading (finite value on a stale OS record → "stale");
  #   4. the agent's own status (warming_up/error) when no number exists;
  #   5. the IPMI source state — never a coerced 0.
  cpu_agent_reading <- is.finite(agent_cpu) &&
    agent_cpu_status %in% c("ok", "")
  cpu_status_fallback <- if (agent_warmup ||
                             identical(agent_cpu_status, "warming_up")) "warming_up"
    else if (identical(agent_cpu_status, "error")) "error"
    else NULL
  merged$os$cpu_pct <- if (cpu_agent_reading && ssh_current) {
    agent_metric(agent_cpu, "percent")
  } else if (is.finite(cpu_pct)) {
    ipmi_metric(cpu_pct, "percent")
  } else if (cpu_agent_reading) {
    agent_metric(agent_cpu, "percent")
  } else if (!is.null(cpu_status_fallback)) {
    agent_metric(NA_real_, "percent", status = cpu_status_fallback)
  } else {
    ipmi_metric(cpu_pct, "percent")
  }
  hw_total <- metric_number(merged$hardware$memory_mb$total)
  hw_available_raw <- metric_number(merged$hardware$memory_mb$free)
  # Snapshots produced before the parser fix stored `used` in the legacy
  # `free` key. Convert them during merge; new snapshots mark it explicitly.
  hw_available <- if (identical(merged$hardware$memory_mb$kind, "available")) hw_available_raw
    else if (is.finite(hw_total) && is.finite(hw_available_raw)) max(0, hw_total - hw_available_raw)
    else NA_real_
  # A reported 0% is never an honest memory reading on a running host —
  # Dell's iDRAC publishes a dead "MEM Usage | 0 percent" SDR row while
  # the OS clearly uses memory.  When the free(1) counters collected
  # beside it exist, the counter-derived percentage is the truth (same
  # MemAvailable formula the agent reports), so OS counters outrank the
  # chassis sensor; an SDR value nothing disproves stays an honest report.
  mem_derived <- if (is.finite(hw_total) && hw_total > 0 &&
                     is.finite(hw_available))
    max(0, min(100, (1 - hw_available / hw_total) * 100)) else NA_real_
  merged$os$memory_pct <- if (is.finite(agent_mem) && agent_mem > 0 &&
                              ssh_current) {
    agent_metric(agent_mem, "percent")
  } else if (is.finite(mem_derived) && ssh_current) {
    ssh_metric(mem_derived, "percent")
  } else if (is.finite(mem_pct)) {
    ipmi_metric(mem_pct, "percent")
  } else if (is.finite(agent_mem)) {
    agent_metric(agent_mem, "percent")
  } else {
    ipmi_metric(mem_pct, "percent")
  }
  hw_cores <- metric_number(merged$hardware$cpu_cores)
  load_fields <- strsplit(cops_clean_scalar(merged$hardware$loadavg), "[[:space:]]+")[[1]]
  load_values <- suppressWarnings(as.numeric(head(load_fields, 3)))
  merged$os$memory_total_mb <- ssh_metric(hw_total, "MB")
  merged$os$memory_available_mb <- ssh_metric(hw_available, "MB")
  merged$os$ncpu <- ssh_metric(hw_cores)
  for (idx in seq_len(3)) {
    key <- c("load_1", "load_5", "load_15")[idx]
    merged$os[[key]] <- ssh_metric(if (length(load_values) >= idx) load_values[idx] else NA_real_)
  }
  if (length(gpu_devices)) {
    merged$gpu$utilization_pct <- gpu_util
    gpu_u <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$utilization_pct), 0))
    merged$gpu$utilization_max_pct <- if (any(is.finite(gpu_u))) max(gpu_u[is.finite(gpu_u)]) else NULL
    gpu_t <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$temperature_c), 0))
    merged$gpu$temperature_max_c <- if (any(is.finite(gpu_t))) max(gpu_t[is.finite(gpu_t)]) else NULL
    gpu_p <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$power_w), 0))
    merged$gpu$power_total_w <- if (any(is.finite(gpu_p))) sum(gpu_p[is.finite(gpu_p)]) else NULL
  }
  merged$modes$temperature <- metric_mode(inlet_temp, "C", "ipmi_sdr", ipmi_at,
                                           source_state = merged$sources$ipmi$state)
  merged$modes$power <- metric_mode(server_power, "W", power_source, ipmi_at,
                                    source_state = merged$sources$ipmi$state)
  merged$modes$gpu <- if (isTRUE(merged$has_gpu)) metric_mode(gpu_util, "%", "nvidia-smi", ssh_at,
                                                               source_state = merged$sources$ssh$state)
    else list(value = NULL, status = "not_applicable", label = "CPU NODE", source = "inventory", collected_at = ssh_at)
  # modes$cpu mirrors whichever evidence produced os$cpu_pct — "agent" for
  # the /proc/stat delta, "ipmi_sdr" for the SDR fallback — and propagates
  # warming_up/error/stale statuses through source_state.
  merged$modes$cpu <- if (identical(merged$os$cpu_pct$source, "agent")) {
    metric_mode(merged$os$cpu_pct$value, "%", "agent",
                merged$os$cpu_pct$collected_at,
                source_state = if (identical(merged$os$cpu_pct$status, "ok"))
                  "collected" else as.character(merged$os$cpu_pct$status))
  } else {
    metric_mode(cpu_pct, "%", "ipmi_sdr", ipmi_at,
                source_state = merged$sources$ipmi$state)
  }
  if (identical(merged$power, "off")) {
    for (mode_name in c("temperature", "power", "cpu", "gpu")) {
      merged$modes[[mode_name]] <- list(value = NULL, status = "off", label = "OFF",
                                        source = "ipmi", collected_at = ipmi_at)
    }
  }
  merged
}

#' Merge per-source node data into one node record and write to <COPS_COLLECTION_DIR>/nodes.
cops_merge_collection <- function() {
  cops_ensure_collection_dirs()
  # Publish is a short critical section shared by every collection scope;
  # a concurrent publisher is waited out, never an error for the caller.
  merge_lock <- cops_collection_lock_acquire(
    file.path(COPS_COLLECTION_DIR, ".collect.lock.merge"),
    source = "merge", wait_sec = 120)
  on.exit(cops_collection_lock_release(merge_lock), add = TRUE)
  cops_write_source_state("merge", "running", message = "merging sources")

  racks <- cops_read_inventory()
  if (is.null(racks)) return(invisible(NULL))
  slurm_index <- cops_build_slurm_index()
  # Hoisted out of the per-node loop: reading/parsing clusters.json once per
  # node (500+ times) dominated merge time.
  slurm_configured <- length(cops_load_clusters()$clusters) > 0
  # The agent sweep can outlast the per-record freshness window — records
  # from the current generation stay "collected" even when their age
  # exceeds cops_source_max_age() before the merge finishes reading them.
  agent_generation_start <- cops_agent_generation_start()

  all_nodes <- list()
  node_jsons <- list()
  infra_rows <- list()
  for (i in seq_len(nrow(racks))) {
    hostname <- cops_clean_scalar(racks$hostname[i])
    if (!nzchar(hostname)) next

    # Physical device class decides the provider: pdu/rack_pdu/network/
    # ups/environmental/… rows are infrastructure, not servers — they can
    # never land in the Agent payload domain even when a stale legacy
    # agent record exists.  They are collected into `infrastructure` and
    # resolved through cops_infra_resolve_asset()/SNMP instead.
    infra_class <- unname(COPS_INFRA_CLASS_MAP[
      cops_profile_normalize(cops_clean_scalar(
        if ("profile" %in% names(racks)) racks$profile[i] else ""))])
    # The registry's asset_kind is the authoritative device-class
    # discriminator: imported infra rows frequently carry a server-shaped
    # profile (cpu/gpu/blank), which would otherwise route them into the
    # agent + Slurm lanes they can never satisfy and inflate the
    # failed/missing counts fleet-wide.
    if ((!length(infra_class) || !nzchar(cops_or_dash(infra_class, ""))) &&
        "asset_kind" %in% names(racks) &&
        identical(cops_clean_scalar(racks$asset_kind[i]), "infra")) {
      infra_class <- "other_snmp"
    }
    if (length(infra_class) && nzchar(cops_or_dash(infra_class, ""))) {
      infra_rows[[hostname]] <- list(
        asset_id = hostname, hostname = hostname,
        device_class = infra_class,
        physical_profile = cops_profile_normalize(cops_clean_scalar(
          if ("profile" %in% names(racks)) racks$profile[i] else "")),
        rack = if ("rack" %in% names(racks)) cops_clean_scalar(racks$rack[i]) else "",
        ru = if ("ru" %in% names(racks)) cops_clean_scalar(racks$ru[i]) else "",
        management_ip = if ("bmc_ip" %in% names(racks))
          cops_clean_scalar(racks$bmc_ip[i]) else "")
      next
    }

    ipmi <- cops_read_ipmi(hostname)
    ssh <- cops_read_ssh(hostname)
    slurm <- slurm_index[[hostname]]

    # Start from rack inventory fields.
    merged <- list(
      hostname = hostname,
      rack = if ("rack" %in% names(racks)) cops_clean_scalar(racks$rack[i]) else "",
      ru = if ("ru" %in% names(racks)) cops_clean_scalar(racks$ru[i]) else "",
      profile = if ("profile" %in% names(racks)) toupper(cops_clean_scalar(racks$profile[i])) else "",
      cluster = if ("cluster" %in% names(racks)) cops_clean_scalar(racks$cluster[i]) else "",
      ssh_host = if ("ssh_host" %in% names(racks)) cops_clean_scalar(racks$ssh_host[i]) else "",
      bmc_ip = if ("bmc_ip" %in% names(racks)) cops_clean_scalar(racks$bmc_ip[i]) else "",
      bmc_user = if ("bmc_user" %in% names(racks)) cops_clean_scalar(racks$bmc_user[i]) else "",
      power = "unknown",
      ssh_status = "not_attempted_power_unknown",
      sources = list(
        ipmi = list(state = "missing"),
        ssh = list(state = "missing", status = "not_attempted_power_unknown"),
        slurm = list(state = if (!slurm_configured) "not_configured" else "missing")
      )
    )

    # Hardware domain ("ipmi" record — OOB FreeIPMI data, authoritative
    # for power state; legacy records may carry agent in-band data).
    if (!is.null(ipmi) && !is.null(ipmi$state)) {
      merged$sources$ipmi <- list(
        state = cops_record_state(ipmi, cops_source_max_age("ipmi"),
                                  generation_start = agent_generation_start),
        bmc_check = ipmi$bmc_check,
        bmc_ip = ipmi$bmc_ip,
        bmc_user = ipmi$bmc_user,
        power = ipmi$power,
        last_known_power_state = ipmi$last_known_power_state,
        last_known_power_at = ipmi$last_known_power_at,
        collected_at = ipmi$collected_at
      )
      if (!is.null(ipmi$power)) merged$power <- ipmi$power
      if (identical(merged$power, "unknown") &&
          !is.null(ipmi$last_known_power_state) &&
          tolower(cops_or_dash(ipmi$last_known_power_state, "")) %in% c("on", "off")) {
        merged$power <- ipmi$last_known_power_state
      }
      if (!is.null(ipmi$bmc_check)) merged$bmc_check <- ipmi$bmc_check
      if (!is.null(ipmi$bmc_ip) && nzchar(ipmi$bmc_ip)) {
        merged$ipmi_ip <- ipmi$bmc_ip
        merged$bmc_ip <- ipmi$bmc_ip
      }
      if (!is.null(ipmi$bmc_user) && nzchar(ipmi$bmc_user)) merged$bmc_user <- ipmi$bmc_user
      if (!is.null(ipmi$temperatures)) merged$temperatures <- ipmi$temperatures
      if (!is.null(ipmi$sdr)) merged$sdr <- ipmi$sdr
      if (!is.null(ipmi$sensors)) merged$sensors <- ipmi$sensors
      if (!is.null(ipmi$fru)) merged$fru <- ipmi$fru
      if (!is.null(ipmi$sel)) merged$sel <- ipmi$sel
      if (!is.null(ipmi$mc_info)) merged$mc_info <- ipmi$mc_info
      if (!is.null(ipmi$dcmi_power)) merged$dcmi_power <- ipmi$dcmi_power
      if (!is.null(ipmi$psu)) merged$psu <- ipmi$psu
    }

    # In-band fallback: the OOB ipmi domain is authoritative whenever it
    # collected.  Only when it did not (unreachable/failed/missing) may an
    # agent payload that ran local read-only IPMI fill power/DCMI gaps.
    if (!identical(merged$sources$ipmi$state, "collected")) {
      agent_node <- tryCatch({
        nf <- file.path(COPS_NODES_DIR, paste0(hostname, ".json"))
        if (cops_fs_exists(nf))
          jsonlite::fromJSON(nf, simplifyVector = FALSE) else NULL
      }, error = function(e) NULL)
      ag <- if (is.list(agent_node)) agent_node$ipmi else NULL
      ag_power <- tolower(cops_or_dash(if (is.list(ag)) ag$power else "", ""))
      if (ag_power %in% c("on", "off")) {
        if (identical(merged$power, "unknown")) merged$power <- ag_power
        merged$bmc_check <- cops_or_dash(merged$bmc_check, "ipmi_inband")
        if (is.null(merged$dcmi_power) && !is.null(ag$dcmi_power)) {
          merged$dcmi_power <- ag$dcmi_power
        }
      }
    }

    # OS domain ("ssh" record — produced by the node's agent).
    if (!is.null(ssh) && !is.null(ssh$state)) {
      merged$sources$ssh <- list(
        state = cops_record_state(ssh, cops_source_max_age("ssh"),
                                  generation_start = agent_generation_start),
        status = ssh$ssh_status,
        os = if (!is.null(ssh$os)) ssh$os else list(),
        hardware = if (!is.null(ssh$hardware)) ssh$hardware else list(),
        gpu = if (!is.null(ssh$gpu)) ssh$gpu else list(),
        collected_at = ssh$collected_at
      )
      merged$ssh_status <- ssh$ssh_status
      if (!is.null(ssh$os) && length(ssh$os) > 0) merged$os <- ssh$os
      if (!is.null(ssh$hardware) && length(ssh$hardware) > 0) merged$hardware <- ssh$hardware
      if (!is.null(ssh$node_telemetry$raw)) {
        detail_hw <- cops_parse_node_detail(ssh$node_telemetry$raw)
        if (is.null(merged$hardware)) merged$hardware <- list()
        for (field in names(detail_hw)) if (nzchar(detail_hw[[field]])) merged$hardware[[field]] <- detail_hw[[field]]
      }
      if (!is.null(ssh$gpu) && isTRUE(ssh$gpu$present)) merged$gpu <- ssh$gpu
      if (!is.null(ssh$inventory) && length(ssh$inventory) > 0) {
        inv <- c(ssh$inventory, list(source = "agent"))
        # Resolve each IB port's peer switch name/port from the fabric map
        # (bin/cops-ib-collect artifact) — same peer-evidence role LLDP
        # plays for Ethernet, keyed on the port GUID the agent reported.
        for (nic_i in seq_along(inv$nics)) {
          ib <- inv$nics[[nic_i]]$ib
          if (!is.list(ib) || !nzchar(cops_or_empty(ib$guid))) next
          peer <- cops_ib_fabric_peer(ib$guid)
          if (is.null(peer)) next
          ib$peer_switch <- peer$switch
          ib$peer_port <- peer$port
          ib$peer_guid <- peer$guid
          inv$nics[[nic_i]]$ib <- ib
        }
        merged$inventory <- inv
      }
      if (!is.null(ssh$inventory$network) && length(ssh$inventory$network) > 0) {
        merged$network <- ssh$inventory$network
      }
      if (!is.null(ssh$services)) merged$services <- ssh$services
      if (!is.null(ssh$node_telemetry)) merged$node_telemetry <- ssh$node_telemetry
      # Agent-native utilization block (cpu_utilization_pct, memory_used_pct,
      # sampled_at, warmup, cpu_status) — preferred over IPMI SDR text by
      # cops_derive_node_metrics(); absent on agents older than this contract.
      if (!is.null(ssh$utilization) && length(ssh$utilization) > 0L) {
        merged$utilization <- ssh$utilization
      }
    }

    # Slurm layer (placeholder; real parser will fold cluster data by hostname).
    if (!is.null(slurm) && !is.null(slurm$state)) {
      merged$sources$slurm <- list(state = cops_record_state(slurm, cops_source_max_age("slurm")), data = slurm,
                                   collected_at = slurm$collected_at)
      if (!is.null(slurm$cluster) && nzchar(cops_clean_scalar(slurm$cluster))) {
        merged$cluster <- cops_clean_scalar(slurm$cluster)
      }
    }

    ipmi_current <- identical(merged$sources$ipmi$state, "collected")
    ssh_current <- identical(merged$sources$ssh$state, "collected")
    slurm_current <- identical(merged$sources$slurm$state, "collected")

    # Normalized frontend contract.  Keep the raw independent source records
    # above, while exposing the established bmc/ssh/slurm/modes shape expected
    # by Rack View and Node Viewer.
    merged$node <- hostname
    merged$collected_at <- cops_timestamp()
    merged$bmc <- list(
      status = if (identical(merged$sources$ipmi$state, "collected")) "ok" else merged$sources$ipmi$state,
      power_state = merged$power,
      last_known_power_state = merged$sources$ipmi$last_known_power_state,
      last_known_power_at = merged$sources$ipmi$last_known_power_at,
      bmc_ip = merged$bmc_ip,
      collected_at = merged$sources$ipmi$collected_at
    )
    if (!is.null(merged$sensors$temperatures)) {
      merged$bmc$temperatures <- lapply(merged$sensors$temperatures, function(t) {
        list(name = t$name, value_c = t$value)
      })
    }
    if (!is.null(merged$sensors)) merged$bmc$sensors <- merged$sensors
    if (!is.null(merged$sdr)) merged$bmc$sdr <- merged$sdr
    if (!is.null(merged$sdr)) {
      merged$bmc$fans <- if (!is.null(merged$sdr$fans)) merged$sdr$fans
        else cops_ipmi_fans(cops_clean_scalar(merged$sdr$raw))
    }
    if (!is.null(merged$fru)) merged$bmc$fru <- merged$fru
    if (!is.null(merged$sel)) merged$bmc$sel <- merged$sel
    if (!is.null(merged$mc_info)) merged$bmc$mc_info <- merged$mc_info
    if (!is.null(merged$dcmi_power)) merged$bmc$dcmi_power <- merged$dcmi_power
    if (!is.null(merged$psu)) merged$bmc$psu <- merged$psu
    if (!is.null(merged$sel)) merged$sel <- merged$sel
    merged$ssh <- list(
      state = merged$sources$ssh$state,
      status = merged$ssh_status,
      collected_at = merged$sources$ssh$collected_at
    )
    # Rack colour needs to know about DRAIN/DRAINING/DRAINED flags, so the
    # displayed state includes those suffixes.  The base state is kept
    # separately for any code that wants the clean IDLE/MIXED/ALLOCATED label.
    slurm_state_label <- if (!is.null(slurm$node_state)) slurm$node_state else "UNKNOWN"
    if (!is.null(slurm$state_flags) && length(slurm$state_flags) > 0) {
      slurm_state_label <- paste(c(slurm$node_state, slurm$state_flags), collapse = "+")
    }
    merged$slurm <- list(
      state = slurm_state_label,
      state_base = slurm$state_base,
      state_flags = slurm$state_flags,
      status = if (!is.null(slurm$status)) slurm$status else merged$sources$slurm$state,
      reason = if (!is.null(slurm$reason)) slurm$reason else NULL,
      reason_set_by = slurm$reason_set_by, reason_set_at = slurm$reason_set_at,
      safe_for_maintenance = slurm$safe_for_maintenance,
      partitions = slurm$partitions,
      cpu_allocated = slurm$cpu_allocated, cpu_total = slurm$cpu_total,
      cpu_load = slurm$cpu_load,
      memory_allocated_mb = slurm$memory_allocated_mb,
      memory_total_mb = slurm$memory_total_mb,
      memory_free_mb = slurm$memory_free_mb,
      gres = slurm$gres, gpu_total = slurm$gpu_total,
      gpu_allocated = slurm$gpu_allocated,
      active_jobs = slurm$active_jobs, users = slurm$users,
      slurm_version = slurm$slurm_version,
      boot_time = slurm$boot_time, slurmd_start_time = slurm$slurmd_start_time,
      collected_at = slurm$collected_at,
      source_state = merged$sources$slurm$state)
    merged$jobs <- if (!is.null(slurm$jobs)) slurm$jobs else list()
    # Health contract under the agent architecture: power state and OS
    # telemetry both come from the node's agent.  A powered-on node whose
    # agent is unreachable is AGENT UNAVAILABLE — never a cue for a hidden
    # SSH/IPMI retry; a powered-off node reports OFF from the last-known
    # power state, and every source ages into STALE on its own clock.
    merged$health <- list(state = if (ssh_current && identical(merged$ssh_status, "reachable")) "HEALTHY"
      else if (ipmi_current && identical(merged$power, "off")) "OFF"
      else if (ipmi_current && identical(merged$power, "bmc_unreachable")) "HARDWARE UNAVAILABLE"
      else if (ipmi_current && identical(merged$power, "on")) "AGENT UNAVAILABLE"
      else if (any(vapply(merged$sources, function(x) identical(x$state, "stale"), logical(1)))) "STALE"
      else "UNKNOWN")
    power_mode_status <- if (!ipmi_current) merged$sources$ipmi$state
      else if (identical(merged$power, "bmc_unreachable")) "bmc_unreachable"
      else if (merged$power %in% c("on", "off")) "ok" else "not_collected"
    merged$modes <- list(
      power_state = list(value = NULL, status = power_mode_status,
                         label = merged$power, source = "agent",
                         collected_at = merged$sources$ipmi$collected_at),
      health = list(value = NULL, status = if (merged$health$state == "UNKNOWN") "not_collected" else "ok",
                    label = merged$health$state, source = "merged"),
      slurm = list(value = NULL, status = if (slurm_current) "ok" else merged$sources$slurm$state,
                   label = merged$slurm$state, source = "slurm")
    )
    if (!is.null(merged$fru)) {
      if (is.null(merged$hardware)) merged$hardware <- list()
      merged$hardware$model <- merged$fru$product_name
    }
    if (!is.null(ssh$os)) merged$os <- ssh$os
    if (!is.null(ssh$filesystems)) merged$filesystems <- ssh$filesystems
    if (!is.null(ssh$gpu)) {
      devices <- if (!is.null(ssh$gpu$gpus)) ssh$gpu$gpus else list()
      merged$gpu <- list(status = if (isTRUE(ssh$gpu$present)) "ok" else "not_applicable",
                         count = length(devices),
                         model = if (length(devices)) devices[[1]]$name else NULL,
                         driver_version = ssh$gpu$driver_version,
                         cuda_version = ssh$gpu$cuda_version,
                         devices = devices)
      merged$has_gpu <- isTRUE(ssh$gpu$present)
    }

    merged <- cops_derive_node_metrics(merged, slurm, ipmi_current, ssh_current, slurm_current)

    if (exists("cops_check_inventory_consistency", mode = "function")) {
      merged$consistency <- cops_check_inventory_consistency(merged)
    }
    all_nodes[[hostname]] <- merged
    # Serialize each node ONCE and reuse the string for both the per-node file
    # and the combined snapshot.  Re-serializing every record inside a second
    # toJSON(all_nodes) call doubled merge time (~86% of merge was toJSON).
    node_json <- jsonlite::toJSON(merged, auto_unbox = TRUE, pretty = TRUE,
                                  null = "null", na = "null")
    node_jsons[[hostname]] <- node_json
    node_file <- file.path(COPS_NODES_DIR, paste0(hostname, ".json"))
    cops_write_text_atomic(node_json, node_file)
  }

  # Infrastructure section: SNMP-collected devices (PDUs/switches/UPS…).
  # These live OUTSIDE `nodes` — an infra asset is never a server payload.
  # Each entry merges inventory facts with the latest SNMP snapshot so
  # history/alerts/reports see the same normalized record the drawer does.
  infrastructure <- list()
  if (exists("cops_snmp_load_assets", mode = "function")) {
    snmp_assets <- tryCatch(cops_snmp_load_assets(), error = function(e) NULL)
    if (!is.null(snmp_assets) && nrow(snmp_assets)) {
      for (i in seq_len(nrow(snmp_assets))) {
        a <- as.list(snmp_assets[i, , drop = FALSE])
        aid <- cops_or_dash(a$asset_id, a$hostname)
        if (!nzchar(aid)) next
        snap <- tryCatch(cops_snmp_read_snapshot(aid),
                         error = function(e) NULL)
        keys <- names(infra_rows)
        base_key <- keys[tolower(keys) %in%
                         tolower(c(a$hostname, aid))]
        base <- if (length(base_key)) infra_rows[[base_key[1L]]] else list()
        infrastructure[[aid]] <- modifyList(list(
          asset_id = aid, hostname = cops_or_dash(a$hostname, aid),
          device_class = cops_or_dash(a$device_class, "other_snmp"),
          physical_profile = "", rack = "", ru = "",
          management_ip = cops_or_dash(a$management_ip, ""),
          snmp_configured = TRUE,
          snmp_profile = cops_or_dash(a$snmp_profile, "generic"),
          source = "snmp", collector = "cops-snmp",
          quality = "unavailable", collected_at = "",
          events = list()), base)
        # The SNMP asset's own management_ip is the polled endpoint —
        # it wins over any inventory-carried address.
        if (nzchar(cops_or_dash(a$management_ip, "")))
          infrastructure[[aid]]$management_ip <- a$management_ip
        if (!is.null(snap)) {
          infrastructure[[aid]]$quality <- cops_or_dash(snap$quality,
                                                      "unavailable")
          infrastructure[[aid]]$collected_at <- cops_or_dash(
            snap$collected_at, "")
          infrastructure[[aid]]$snmp_profile <- cops_or_dash(
            snap$profile, infrastructure[[aid]]$snmp_profile)
          infrastructure[[aid]]$events <- snap$events %||% list()
          # Provenance follows the transports that produced data — SNMP,
          # the device web card (HTTP), or both after consolidation.
          infrastructure[[aid]]$source <- tolower(cops_or_dash(
            snap$source, "snmp"))
          infrastructure[[aid]]$collector <- cops_or_dash(
            snap$collector, "cops-snmp")
          # Metrics/tables/diagnostics ride the merged record so history,
          # alerts, and reports read the same normalized datapoints the
          # drawer renders — not just a quality flag.
          infrastructure[[aid]]$metrics <- snap$metrics %||% list()
          infrastructure[[aid]]$tables <- snap$tables %||% list()
          infrastructure[[aid]]$diagnostics <- snap$diagnostics %||%
            list()
        }
        for (k in keys[tolower(keys) %in% tolower(c(a$hostname, aid))])
          infra_rows[[k]] <- NULL
      }
    }
    # Infra inventory rows with no SNMP asset are still infrastructure —
    # quality=unavailable with snmp_configured=FALSE is the honest record.
    for (h in names(infra_rows)) {
      r <- infra_rows[[h]]
      infrastructure[[h]] <- modifyList(list(
        snmp_configured = FALSE, snmp_profile = "", source = "snmp",
        collector = "cops-snmp", quality = "unavailable",
        collected_at = "", events = list()), r)
    }
  }

  # Write the full merged snapshot by splicing the already-serialized node
  # records (identical output shape to toJSON on the full list).
  ts <- cops_timestamp()
  # Every publish gets an explicit generation identity.  It is embedded in the
  # JSON, the RDS companion, and a tiny generation.json commit marker written
  # last — readers version on generation_id, not fragile mtime/size pairs, so
  # a same-second same-size rewrite is still detected.
  generation_id <- sprintf("gen-%s", cops_collection_run_id())
  source_states <- cops_read_source_states()
  sources_meta <- lapply(source_states, function(s) {
    list(status = cops_or_dash(s$state, "unknown"),
         collected_at = cops_or_dash(s$updated_at, ""),
         generation_id = cops_or_dash(s$run_id, ""))
  })
  node_entries <- vapply(names(node_jsons), function(h) {
    sprintf("%s: %s", jsonlite::toJSON(h, auto_unbox = TRUE), node_jsons[[h]])
  }, character(1))
  infra_entries <- vapply(names(infrastructure), function(a) {
    sprintf("%s: %s", jsonlite::toJSON(a, auto_unbox = TRUE),
            jsonlite::toJSON(infrastructure[[a]], auto_unbox = TRUE,
                             null = "null"))
  }, character(1))
  meta <- list(node_count = length(node_jsons), generated_at = ts,
               generation_id = generation_id, sources = sources_meta,
               infrastructure_count = length(infrastructure))
  snapshot <- paste0(
    "{\n\"nodes\": {\n", paste(node_entries, collapse = ",\n"),
    "\n},\n\"infrastructure\": {\n",
    paste(infra_entries, collapse = ",\n"),
    "\n},\n\"generated_at\": ", jsonlite::toJSON(ts, auto_unbox = TRUE),
    ",\n\"generation_id\": ", jsonlite::toJSON(generation_id, auto_unbox = TRUE),
    ",\n\"meta\": ", jsonlite::toJSON(meta, auto_unbox = TRUE),
    "\n}")
  # Serialize the parsed object to a native RDS cache before publishing the
  # JSON.  The app reads the RDS first; writing it before all.json means the
  # reactive poller never sees a fresh JSON paired with a stale/missing RDS and
  # falls back to the multi-second jsonlite::fromJSON parse that caused 502s.
  # Uncompressed: gzip cost ~25% of read time for negligible disk savings.
  rds_path <- file.path(COPS_MERGED_DIR, "all.rds")
  rds_tmp <- paste0(rds_path, ".tmp")
  tryCatch({
    saveRDS(list(nodes = all_nodes,
                 infrastructure = infrastructure,
                 generated_at = ts,
                 generation_id = generation_id,
                 meta = meta),
            rds_tmp, compress = FALSE)
    file.rename(rds_tmp, rds_path)
  }, error = function(e) {
    # all.json below is still written unconditionally: it is the generation
    # commit marker and R/cache.R falls back to JSON when the RDS generation
    # mismatches, so the two-tier contract stays correct — but the stale RDS
    # must never be silent.
    cops_swallow_log("snapshot rds publish", e)
    unlink(rds_tmp)
  })

  # Hot-path projection: node records minus the heavyweight detail subtrees
  # that only lazy domain endpoints and detail drawers consume. The app
  # hydrates this for the fleet views (~5x smaller object graph than the
  # full snapshot); detail reads go through cops_cache_read_full().
  live_tmp <- paste0(file.path(COPS_MERGED_DIR, "live.rds"), ".tmp")
  tryCatch({
    saveRDS(list(nodes = cops_live_project_nodes(all_nodes),
                 infrastructure = infrastructure,
                 generated_at = ts,
                 generation_id = generation_id,
                 meta = meta),
            live_tmp, compress = FALSE)
    file.rename(live_tmp, file.path(COPS_MERGED_DIR, "live.rds"))
  }, error = function(e) {
    cops_swallow_log("live rds publish", e)
    unlink(live_tmp)
  })

  cops_write_text_atomic(snapshot, file.path(COPS_MERGED_DIR, "all.json"))

  # P8 dirty-set: hash each already-serialized node record and diff
  # against the previous generation's hash map.  Persisted artifacts:
  #   node_hashes.json — {version, hashes: {node: {hash, rack}}}
  #   dirty.json       — {generation_id, changed_asset_ids,
  #                       removed_asset_ids, changed_racks}
  # A missing/corrupt hash map marks EVERYTHING dirty — the full-rebuild
  # fallback is a property of the format, never a silent wrong answer.
  # Both files are written before the commit marker so readers only see
  # a dirty set belonging to a fully published generation.
  tryCatch({
    hash_path <- file.path(COPS_MERGED_DIR, "node_hashes.json")
    prev <- tryCatch(jsonlite::fromJSON(hash_path, simplifyVector = FALSE),
                     error = function(e) NULL)
    # v2 hashes are taken on the serialized JSON text (volatile keys
    # stripped); a v1 map's R-object digests can never match — treat it
    # as absent so the first post-upgrade publish marks all dirty once.
    prev_hashes <- if (is.list(prev) && is.list(prev$hashes) &&
                       identical(as.integer(prev$version %||% 0L), 2L))
      prev$hashes else NULL
    diff <- cops_dirty_diff(prev_hashes, node_jsons, all_nodes)
    changed <- diff$changed; removed <- diff$removed
    changed_racks <- diff$changed_racks; new_hashes <- diff$new_hashes
    cops_write_json_atomic(
      list(version = 2L, generation_id = generation_id, hashes = new_hashes),
      hash_path)
    cops_write_json_atomic(
      list(generation_id = generation_id,
           changed_asset_ids = changed,
           removed_asset_ids = removed,
           changed_racks = changed_racks,
           node_count = length(node_jsons)),
      file.path(COPS_MERGED_DIR, "dirty.json"))
  }, error = function(e) {
    # Dirty-set is a derivation aid — a failure must never block publish.
    if (exists("cops_diag_log", mode = "function"))
      tryCatch(cops_diag_log("dirty-set", conditionMessage(e)),
               error = function(e2) NULL)
  })

  # Commit marker last: a generation is only "published" once JSON+RDS exist.
  cops_write_json_atomic(
    list(generation_id = generation_id, generated_at = ts, sources = sources_meta),
    file.path(COPS_MERGED_DIR, "generation.json"))

  cops_write_source_state("merge", "done", nodes = length(all_nodes), message = "complete")
  cops_inventory_runtime_facts(all_nodes)
  invisible(list(generation_id = generation_id, nodes = length(all_nodes)))
}

#' Published generation id for a merged snapshot — a tiny commit-marker read,
#' cheap enough to poll every second.
cops_snapshot_generation <- function(path = file.path(COPS_MERGED_DIR, "all.json")) {
  gen_path <- file.path(dirname(path), "generation.json")
  if (!cops_fs_exists(gen_path)) return("")
  g <- tryCatch(jsonlite::fromJSON(gen_path, simplifyVector = FALSE),
                error = function(e) NULL)
  cops_or_dash(g$generation_id, "")
}

#' Dirty-set diff (P8, pure/testable): compare serialized per-node records
#' against the previous generation's {hash, rack} map.
#' Returns list(new_hashes, changed, removed, changed_racks).  A NULL or
#' malformed prev_hashes marks every node changed — the full-rebuild
#' fallback is a property of the format.
#' Fields carried only for lazy domain endpoints / detail drawers — the
#' fleet hot path never reads them.  Keep in sync with
#' cops_node_domain_payload() (routes_node_domains.R): any subtree served
#' by a domain route or detail drawer belongs here, never duplicated.
COPS_LIVE_STRIP_FIELDS <- c("sensors", "sdr", "sel", "filesystems",
  "node_telemetry", "fru", "mc_info", "dcmi_power", "psu", "topology",
  "storage", "hardware", "os", "services", "inventory", "network")

#' Per-node live projection — drops the heavyweight detail subtrees from a
#' merged node record.  Unknown fields are preserved (denylist, not
#' allowlist) so new display fields ride the hot path automatically.
cops_live_project_node <- function(nd) {
  if (!is.list(nd)) return(nd)
  nd[setdiff(names(nd), COPS_LIVE_STRIP_FIELDS)]
}

cops_live_project_nodes <- function(all_nodes) {
  if (!is.list(all_nodes)) return(all_nodes)
  lapply(all_nodes, cops_live_project_node)
}

#' Timestamp/provenance keys that change on every publish even when no real
#' telemetry changed — hashing them makes every node permanently "dirty".
COPS_DIRTY_VOLATILE_KEYS <- c("collected_at", "generated_at", "observed_at",
  "recorded_at", "fetched_at", "updated_at", "timestamp", "run_id",
  "generation_id")

#' Recursively strip volatile keys so the dirty hash reflects semantic
#' content.  Bounded depth keeps the walk cheap on deep records.
#' (Kept for callers/tests that still diff R objects — the hot path hashes
#' the serialized JSON via cops_dirty_strip_json instead.)
cops_dirty_clean <- function(x, depth = 0L) {
  if (!is.list(x) || depth > 6L) return(x)
  x <- x[setdiff(names(x), COPS_DIRTY_VOLATILE_KEYS)]
  lapply(x, cops_dirty_clean, depth = depth + 1L)
}

#' Strip volatile scalar keys from an already-serialized node record so the
#' dirty hash can be taken on the JSON text directly — hashing the parsed
#' R object re-serialized every record inside digest() (~80% of the old
#' incremental diff cost).  Two-stage: (1) node records are pretty-printed,
#' so volatile pairs almost always occupy a whole line — the anchored
#' pattern removes line+comma outright; (2) only when a `"key":` shape
#' survives (jsonlite inlines small objects, or a compact record sneaks
#' in) does the guarded pattern run: its alternatives consume exactly one
#' comma — `,"k":v`, `"k":v,`, or a lone pair — so stripped text is
#' byte-identical to a record that never carried the key.  `(?<!\\)`
#' keeps escaped quotes inside string VALUES from matching, and the value
#' alternation only consumes scalars — a volatile-named key holding an
#' object/array simply stays hashed (over-reporting dirt is the safe
#' direction).
cops_dirty_strip_json <- function(json) {
  txt <- as.character(json %||% "")
  txt <- gsub(.cops_dirty_line_pat, "", txt, perl = TRUE)
  if (grepl(.cops_dirty_key_pat, txt, perl = TRUE))
    txt <- gsub(.cops_dirty_full_pat, "", txt, perl = TRUE)
  txt
}

# Prebuilt patterns (see cops_dirty_strip_json).  Built once at source
# time — sprintf over the volatile-key list is not per-node work.
local({
  k <- paste(COPS_DIRTY_VOLATILE_KEYS, collapse = "|")
  v <- '("([^"\\\\]|\\\\.)*"|-?[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?|true|false|null)'
  .cops_dirty_line_pat <<- sprintf(
    '(?m)^[ \\t]*"(%s)"\\s*:\\s*(%s)\\s*,?[ \\t]*\\r?\\n?', k, v)
  .cops_dirty_key_pat <<- sprintf('"(%s)"\\s*:', k)
  .cops_dirty_full_pat <<- sprintf(paste0(
      ',\\s*(?<!\\\\)"(%s)"\\s*:\\s*%s',
      '|(?<!\\\\)"(%s)"\\s*:\\s*%s\\s*,',
      '|(?<!\\\\)"(%s)"\\s*:\\s*%s'),
      k, v, k, v, k, v)
})

cops_dirty_diff <- function(prev_hashes, node_jsons, all_nodes) {
  # Hash the already-serialized per-node JSON minus volatile keys.  The
  # hash input is the same text that lands in all.json, so equal content
  # produces an equal digest regardless of R-object serialization order.
  new_hashes <- lapply(names(node_jsons), function(h) list(
    hash = digest::digest(
      cops_dirty_strip_json(as.character(node_jsons[[h]])),
      algo = "xxhash64"),
    rack = cops_or_dash(all_nodes[[h]]$rack, "")))
  names(new_hashes) <- names(node_jsons)
  changed <- character(0); removed <- character(0)
  if (is.null(prev_hashes) || !is.list(prev_hashes)) {
    changed <- names(node_jsons)
  } else {
    for (h in names(node_jsons)) {
      p <- prev_hashes[[h]]
      if (is.null(p) || !identical(as.character(p$hash),
                                   new_hashes[[h]]$hash))
        changed <- c(changed, h)
    }
    removed <- setdiff(names(prev_hashes), names(node_jsons))
  }
  changed_racks <- sort(unique(Filter(nzchar, c(
    vapply(changed, function(h) new_hashes[[h]]$rack, character(1)),
    vapply(removed, function(h)
      cops_or_dash(prev_hashes[[h]]$rack, ""), character(1))))))
  list(new_hashes = new_hashes, changed = changed, removed = removed,
       changed_racks = changed_racks)
}


#' Per-source freshness map from the published generation marker.
#' Returns list(source -> list(status, collected_at, generation_id)).
cops_snapshot_sources <- function(path = file.path(COPS_MERGED_DIR, "all.json")) {
  gen_path <- file.path(dirname(path), "generation.json")
  if (!cops_fs_exists(gen_path)) return(list())
  g <- tryCatch(jsonlite::fromJSON(gen_path, simplifyVector = FALSE),
                error = function(e) NULL)
  if (!is.list(g$sources)) list() else g$sources
}

cops_fresh_age_label <- function(age) {
  if (!is.finite(age)) return("?")
  if (age < 90) return(sprintf("%ds", max(0L, round(age))))
  if (age < 5400) return(sprintf("%dm", round(age / 60)))
  sprintf("%.1fh", age / 3600)
}

#' Compact per-source freshness chips rendered next to the snapshot badge.
#' Only ever reports what the generation marker says — a stale source is
#' labelled STALE, never dressed up as current just to look green.
cops_source_freshness_ui <- function(snap = NULL) {
  srcs <- NULL
  if (is.list(snap) && is.list(snap$meta) && is.list(snap$meta$sources)) {
    srcs <- snap$meta$sources
  }
  if (is.null(srcs) || length(srcs) == 0L) srcs <- cops_snapshot_sources()
  if (length(srcs) == 0L) return(NULL)
  # One agent sweep refreshes the OS payload domain; a single Agent chip
  # reports it.  Slurm remains the independent fast source; the "ipmi"
  # domain is fed by the OOB collector (and legacy agent payloads under
  # shadow/disabled mode).
  disp <- c(agent = "Agent", slurm = "Slurm")
  chips <- lapply(names(disp), function(key) {
    s <- srcs[[key]]
    if (is.null(s)) return(NULL)
    status <- tolower(cops_or_dash(s$status, "unknown"))
    at <- cops_parse_timestamp(cops_or_dash(s$collected_at, ""))
    age <- if (is.na(at)) NA_real_ else as.numeric(difftime(Sys.time(), at, units = "secs"))
    max_age <- tryCatch(cops_source_max_age(key), error = function(e) NA_real_)
    cls <- if (status %in% c("running", "waiting")) "is-running"
           else if (status %in% c("failed", "stuck")) "is-bad"
           else if (identical(status, "not_configured")) "is-muted"
           else if (is.finite(age) && is.finite(max_age) && age > max_age) "is-stale"
           else "is-fresh"
    label <- if (status %in% c("running", "waiting")) toupper(status)
             else if (!is.finite(age)) status
             else cops_fresh_age_label(age)
    shiny::tags$span(class = paste("cops-src-fresh", cls),
              title = sprintf("%s: %s%s", disp[[key]], status,
                              if (is.finite(age)) sprintf(", %ds ago", round(age)) else ""),
              paste(disp[[key]], label))
  })
  chips <- Filter(Negate(is.null), chips)
  if (length(chips) == 0L) return(NULL)
  shiny::tags$span(class = "cops-src-fresh-row", chips)
}

# Record durable agent-discovered identity facts in the identity registry —
# NEVER in racks.csv.  racks.csv is version-controlled desired state that
# only an explicit administrator edit/migration may write; observed facts
# (agent-reported BMC address, check state) live in the registry's asset
# fields and provenance table where they are visible, sourced, and free.
# An agent matching no asset stays UNPLACED/UNCOMMISSIONED in the registry —
# this function never creates production inventory.
cops_inventory_runtime_facts <- function(nodes) {
  if (!length(nodes) ||
      !exists("cops_resolve_asset", mode = "function")) {
    return(invisible(FALSE))
  }
  for (hostname in names(nodes)) {
    node <- nodes[[hostname]]
    asset <- tryCatch(cops_resolve_asset(hostname)$asset,
                      error = function(e) NULL)
    if (is.null(asset)) next
    bmc_ip <- cops_clean_scalar(node$bmc_ip %||% node$ipmi_ip)
    if (nzchar(bmc_ip) && cops_validate_bmc_ipv4(bmc_ip) &&
        exists("cops_identity_merge_field", mode = "function")) {
      tryCatch(cops_identity_merge_field(asset$asset_id, "bmc_ip", bmc_ip,
                                         source = "agent"),
               error = function(e) {
                 cops_swallow_log("runtime bmc_ip merge", e); FALSE })
    }
    if (exists("cops_registry_provenance_set", mode = "function")) {
      for (f in c("bmc_user", "bmc_check")) {
        v <- cops_clean_scalar(node[[f]])
        if (nzchar(v)) {
          tryCatch(cops_registry_provenance_set(
            asset$asset_id, f, v, source = "agent",
            confidence = "discovered"), error = function(e) {
              cops_swallow_log("runtime provenance write", e); FALSE })
        }
      }
    }
  }
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# High-level dispatcher
# ---------------------------------------------------------------------------

#' Dispatch the independent collectors and then merge.
#'
#' The node sweep is a fan-out over the Target Agent HTTP(S) API; Slurm is an
#' independent scheduler source launched concurrently when both are due.  All
#' sources are joined before the single merged snapshot is published.
#'
#' @param sources  character vector with any of c("nodes", "slurm") — legacy
#'                 "ipmi"/"ssh"/"agent" spellings normalize to "nodes";
#'                 if NULL, both are attempted.
#' @param force    if TRUE, recollect even when a source is fresh.
cops_collect_all <- function(sources = NULL, force = FALSE, wait_sec = 0) {
  cops_ensure_collection_dirs()
  # Source vocabulary: "nodes" is the managed-node sweep — a fan-out over the
  # Target Agent HTTP(S) API (each agent produces OS-native telemetry only;
  # it carries no IPMI path).  "slurm" is the independent scheduler source.
  # BMC data comes from the management-side FreeIPMI OOB collector —
  # "ipmi"/"ssh" remain only as on-disk record domains and are normalized
  # here in case a stale internal caller still passes them.
  if (is.null(sources)) sources <- c("nodes", "slurm")
  sources <- unique(ifelse(sources %in% c("ipmi", "ssh", "agent"), "nodes", sources))

  # Per-scope leases: a Slurm-only fast cycle must never be starved by a long
  # node sweep, and vice versa.  Publication itself is serialized by a
  # short merge lease inside cops_merge_collection().
  slurm_only <- identical(sort(sources), "slurm")
  lock_dir <- cops_collection_lock_acquire(
    lock_dir = file.path(COPS_COLLECTION_DIR,
                         if (slurm_only) ".collect.lock.slurm" else ".collect.lock"),
    source = paste(sources, collapse = "+"), wait_sec = wait_sec)
  on.exit(cops_collection_lock_release(lock_dir), add = TRUE)

  # Inventory maintenance is registry-side only (extras import + reconcile)
  # — a WRITE path on the registry that must never be a read side-effect,
  # so it runs once here per node collection cycle, not inside
  # cops_inventory_frame().  racks.csv itself is desired state and is never
  # written by runtime code.
  if (!slurm_only &&
      exists("cops_inventory_maintenance", mode = "function")) {
    tryCatch(if (exists("cops_inventory_maintenance_routed", mode = "function"))
      cops_inventory_maintenance_routed() else cops_inventory_maintenance(),
      error = function(e)
      cops_swallow_log("inventory maintenance", e))
  }

  racks <- cops_read_inventory()
  clusters <- cops_load_clusters()
  if (is.null(clusters$clusters) || length(clusters$clusters) == 0) {
    clusters <- cops_slurm_clusters_from_cache()
  }

  nodes_requested <- "nodes" %in% sources
  slurm_requested <- "slurm" %in% sources
  # The agent sweep refreshes the hardware ("ipmi") and OS ("ssh") domains in
  # a single fetch; both domain state files are written together, so either
  # one marks sweep freshness.
  nodes_needed <- nodes_requested &&
    (force || cops_source_needs_refresh("agent", cops_source_max_age("ssh")))
  # The stale bound must not double as the re-poll trigger: with refresh
  # ticks slower than the slurm collection duration the record's
  # collected_at legitimately crosses cops_source_max_age("slurm") before
  # the next poll lands, so every node flips slurm$source_state to "stale"
  # for the in-flight collection and the power interlock denies DRAINED
  # nodes mid-cycle.  Re-poll well inside the window — site.yml may widen
  # it via slurm_poll_sec, but never past half the stale bound.
  slurm_poll_age <- suppressWarnings(as.numeric(tryCatch(
    cops_site()$slurm_poll_sec, error = function(e) NA))[1])
  if (!length(slurm_poll_age) || !is.finite(slurm_poll_age) ||
      slurm_poll_age < 30) {
    slurm_poll_age <- 120
  }
  slurm_poll_age <- min(slurm_poll_age, cops_source_max_age("slurm") / 2)
  slurm_needed <- slurm_requested &&
    (force || cops_source_needs_refresh("slurm", slurm_poll_age))
  node_work_needed <- nodes_needed

  # Scheduler queries use different hosts and files from node telemetry. Run
  # them alongside the agent API fan-out and reap them before merge. This
  # removes the scheduler tail (about 20-30 seconds on the live deployment)
  # without allowing concurrent writers to the merged snapshot.
  slurm_job <- NULL
  slurm_reaped <- FALSE
  slurm_outcome <- NULL
  if (slurm_needed && node_work_needed) {
    cops_fetch_progress_set_phase("Starting node and scheduler collectors", source = "all", phase_key = "nodes")
    slurm_job <- parallel::mcparallel(cops_collect_slurm(clusters), silent = TRUE)
    on.exit({
      if (!slurm_reaped && !is.null(slurm_job)) {
        suppressWarnings(parallel::mccollect(slurm_job, wait = TRUE))
      }
    }, add = TRUE)
  }

  node_result <- NULL
  if (node_work_needed) node_result <- cops_collect_nodes(racks)

  if (!is.null(slurm_job)) {
    cops_fetch_progress_set_phase("Finalizing scheduler data", source = "slurm", phase_key = "scheduler")
    slurm_result <- suppressWarnings(parallel::mccollect(slurm_job, wait = TRUE))
    slurm_reaped <- TRUE
    child <- if (is.list(slurm_result) && length(slurm_result) > 0L) slurm_result[[1L]] else NULL
    if (inherits(child, "try-error")) {
      warning("Slurm collection process failed: ", as.character(child))
      cops_write_source_state("slurm", "failed", message = as.character(child))
      slurm_outcome <- list(state = "failed", results = list())
    } else if (!is.list(child) || is.null(child$state)) {
      cops_write_source_state("slurm", "failed",
                              message = "scheduler collector returned no valid result")
      slurm_outcome <- list(state = "failed", results = list())
    } else {
      slurm_outcome <- child
    }
  } else if (slurm_needed) {
    cops_fetch_progress_set_phase("Collecting scheduler data", source = "slurm", phase_key = "scheduler")
    slurm_outcome <- cops_collect_slurm(clusters)
  }

  cops_fetch_progress_set_phase("Building merged data-center snapshot", source = "merge", phase_key = "merge")
  cops_merge_collection()
  if (!is.null(node_result) && !identical(node_result$state, "done")) {
    warning(sprintf("node collection %s: %d target(s) missing current evidence",
                    node_result$state, length(node_result$missing)))
  }
  if (isTRUE(slurm_needed) &&
      (is.null(slurm_outcome) || !slurm_outcome$state %in% c("done", "not_configured"))) {
    state <- if (is.null(slurm_outcome)) "failed" else cops_clean_scalar(slurm_outcome$state, "failed")
    warning(sprintf("scheduler collection %s; last-known-good scheduler data was preserved",
                    state))
  }
  invisible(list(node = node_result, slurm = slurm_outcome, merged = TRUE))
}

# ---------------------------------------------------------------------------
# Per-node SEL commands (used by bin/cops-collect sel ...)
# ---------------------------------------------------------------------------

#' Resolve a node's BMC/agent details from the canonical inventory.
#' bmc_ip/bmc_user are inventory METADATA — the runtime never opens a
#' network connection to the BMC.
cops_node_bmc_info <- function(node) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(NULL)
  racks <- cops_read_inventory()
  if (is.null(racks)) return(NULL)
  servers <- cops_inventory_servers(racks)
  if (nrow(servers) == 0L) return(NULL)
  match <- servers$hostname == node
  if ("ssh_host" %in% names(servers)) match <- match | servers$ssh_host == node
  if (!any(match)) return(NULL)
  i <- which(match)[1L]
  bmc_ip <- if ("bmc_ip" %in% names(servers)) cops_clean_scalar(servers$bmc_ip[i]) else ""
  if (!cops_validate_bmc_ipv4(bmc_ip)) bmc_ip <- cops_resolve_bmc_ip(node)
  bmc_user <- if ("bmc_user" %in% names(servers)) cops_clean_scalar(servers$bmc_user[i]) else ""
  ssh_host <- if ("ssh_host" %in% names(servers)) cops_clean_scalar(servers$ssh_host[i]) else ""
  list(hostname = node, bmc_ip = bmc_ip, bmc_user = bmc_user,
       ssh_host = ssh_host)
}

#' Return a cached SEL envelope from the merged snapshot, or NULL if missing.
cops_cached_sel <- function(node) {
  path <- file.path(COPS_MERGED_DIR, "all.json")
  if (!cops_fs_exists(path)) return(NULL)
  snap <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
                   error = function(e) NULL)
  if (is.null(snap) || is.null(snap$nodes) || is.null(snap$nodes[[node]]$sel))
    return(NULL)
  sel <- snap$nodes[[node]]$sel
  events <- if (!is.null(sel$events) && length(sel$events) > 0) sel$events
            else cops_parse_sel_raw(sel$raw)
  # Provenance rides the stored record (written by cops_sel_store_publish);
  # records predating the unified service were agent-collected by design.
  list(ok = TRUE, data = list(
    status = if (is.null(sel$status)) "ok" else sel$status,
    events = events,
    entries = if (is.null(sel$entries)) length(events) else sel$entries,
    source = cops_or_dash(sel$source, "snapshot"),
    source_type = cops_or_dash(sel$source_type, "agent"),
    transport = cops_or_dash(sel$transport, "local_ipmi"),
    source_label = cops_or_dash(sel$source_label, "AGENT"),
    collected_at = cops_or_dash(sel$collected_at, ""),
    cached = TRUE
  ))
}

#' Format a list of SEL events as a CSV string.
cops_sel_events_csv <- function(events) {
  csv_escape <- function(x) {
    x <- gsub('"', '""', x, fixed = TRUE)
    if (grepl('[,\r\n"]', x)) x <- paste0('"', x, '"')
    x
  }
  header <- "Severity,Time,Sensor,Description,State,Record ID"
  if (length(events) == 0L) return(paste0(header, "\n"))
  rows <- vapply(events, function(e) {
    paste(csv_escape(cops_or_dash(e$severity, "")),
          csv_escape(cops_or_dash(e$timestamp, "")),
          csv_escape(cops_or_dash(e$sensor, "")),
          csv_escape(cops_or_dash(e$description, "")),
          csv_escape(cops_or_dash(e$state, "")),
          csv_escape(cops_or_dash(e$record_id, "")),
          sep = ",")
  }, character(1))
  paste0(header, "\n", paste(rows, collapse = "\n"), "\n")
}
