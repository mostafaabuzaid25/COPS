# =============================================================================
# freeipmi_service.R — CopsFreeIpmiAdapter: the single FreeIPMI boundary
# =============================================================================
#
# GNU FreeIPMI is the ONLY supported IPMI implementation in COPS.  All
# out-of-band BMC communication — telemetry collection, SEL reads, and the
# operator-triggered control plane — funnels through cops_freeipmi_exec().
# Nothing else in the codebase may spawn an IPMI binary, and no code path may
# construct FreeIPMI argv outside this adapter.
#
# Transport guarantees enforced here:
#   * Only remote LAN sessions — drivers LAN_2_0 (preferred, IPMI 2.0) and LAN
#     (IPMI 1.5, documented compatibility fallback).  In-band drivers (KCS,
#     OPEN, SSIF, SUNBMC, USB…) and driver auto-probe can never be emitted:
#     the adapter builds argv itself and passes -D + --disable-auto-probe on
#     every inband-capable tool; the remote-only tools (ipmipower, ipmiconsole)
#     have no auto-probe — ipmipower still takes -D to pin LAN_2_0, ipmiconsole
#     takes neither flag.
#   * Every request targets an explicit BMC endpoint from a canonical binding —
#     localhost/loopback/link-local endpoints are rejected before any exec.
#   * Credentials travel ONLY in a per-execution freeipmi.conf (mode 0600,
#     owner-only temp dir).  Passwords/k_g never appear on argv, in env, in
#     logs, or in returned messages; conf files are deleted immediately.
#
# Failure taxonomy is normalized for operators: authentication_failed,
# insufficient_privilege, unreachable, connection_timeout, bmc_busy,
# ipmi_2_0_unavailable, unsupported_cipher_suite, unsupported_capability,
# protocol_error, parse_failure, rate_limited, collection_cancelled,
# partial_response, credential_missing, bmc_not_mapped, unknown_failure.

COPS_FREEIPMI_MIN_VERSION <- "1.4.0"

#' Tools the adapter knows how to drive.  Each op records the binary, the
#' fixed argument tail, whether it is a CONTROL operation (mutating: never
#' reachable from scheduled/read-only collection), and the minimum BMC
#' privilege the op needs.
COPS_FREEIPMI_OPS <- list(
  bmc_info        = list(tool = "bmc-info",
                         args = c("--interpret-oem-data"),
                         control = FALSE, privilege = "user"),
  chassis         = list(tool = "ipmi-chassis",
                         args = "--get-chassis-status",
                         control = FALSE, privilege = "user"),
  sensors         = list(tool = "ipmi-sensors",
                         args = c("--comma-separated-output",
                                  "--no-header-output",
                                  "--non-abbreviated-units",
                                  "--output-sensor-state",
                                  "--entity-sensor-names",
                                  "--interpret-oem-data"),
                         control = FALSE, privilege = "user",
                         accept_partial = TRUE),
  sdr             = list(tool = "ipmi-sensors",
                         args = c("--comma-separated-output",
                                  "--no-header-output",
                                  "--quiet-readings",
                                  "--entity-sensor-names"),
                         control = FALSE, privilege = "user",
                         accept_partial = TRUE),
  fru             = list(tool = "ipmi-fru",
                         args = character(0),
                         control = FALSE, privilege = "user",
                         accept_partial = TRUE),
  sel             = list(tool = "ipmi-sel",
                         args = c("--comma-separated-output",
                                  "--no-header-output",
                                  "--output-event-state",
                                  "--entity-sensor-names",
                                  "--interpret-oem-data"),
                         control = FALSE, privilege = "user",
                         accept_partial = TRUE),
  sel_info        = list(tool = "ipmi-sel",
                         args = "--info",
                         control = FALSE, privilege = "user"),
  sel_clear       = list(tool = "ipmi-sel",
                         args = "--clear",
                         control = TRUE, privilege = "operator"),
  dcmi_power      = list(tool = "ipmi-dcmi",
                         args = "--get-system-power-statistics",
                         control = FALSE, privilege = "user"),
  power_status    = list(tool = "ipmipower",
                         args = "--stat",
                         control = FALSE, privilege = "user"),
  power_on        = list(tool = "ipmipower", args = "--on",
                         control = TRUE, privilege = "operator"),
  power_off       = list(tool = "ipmipower", args = "--off",
                         control = TRUE, privilege = "operator"),
  power_cycle     = list(tool = "ipmipower", args = "--cycle",
                         control = TRUE, privilege = "operator"),
  power_reset     = list(tool = "ipmipower", args = "--reset",
                         control = TRUE, privilege = "operator"),
  sol_deactivate  = list(tool = "ipmiconsole",
                         args = c("--deactivate",
                                  "--dont-steal", "--serial-keepalive"),
                         control = TRUE, privilege = "operator")
)

#' Read-only ops the scheduled collector may request — the hard contract that
#' keeps collection incapable of mutating a BMC.  cops_oob_collect_fleet()
#' intersects its requested op set with this list unconditionally.
COPS_FREEIPMI_READ_OPS <- c("bmc_info", "chassis", "sensors", "sdr", "fru",
                            "sel", "sel_info", "dcmi_power", "power_status")

# --- dependency detection -----------------------------------------------------

#' Locate one FreeIPMI tool on PATH or in the standard sbin locations.
cops_freeipmi_bin <- function(tool) {
  found <- Sys.which(tool)
  if (nzchar(found)) return(unname(found))
  for (d in c("/usr/sbin", "/usr/local/sbin", "/sbin")) {
    p <- file.path(d, tool)
    if (file.exists(p) && file.access(p, 1L) == 0L) return(p)
  }
  ""
}

#' Probe the FreeIPMI install: binaries present + reported version.
#' runner is injectable for tests — signature (cmd, args) -> list(rc,out).
cops_freeipmi_detect <- function(runner = NULL) {
  if (is.null(runner)) {
    runner <- function(cmd, args) {
      out <- tryCatch(system2(cmd, args, stdout = TRUE, stderr = TRUE),
                      error = function(e) structure(conditionMessage(e),
                                                    status = 127L))
      list(rc = as.integer(attr(out, "status") %||% 0L),
           out = paste(out, collapse = "\n"))
    }
  }
  tools <- sort(unique(vapply(COPS_FREEIPMI_OPS, function(o) o$tool,
                              character(1))))
  present <- vapply(tools, function(t) nzchar(cops_freeipmi_bin(t)),
                    logical(1))
  version <- ""
  binfo <- cops_freeipmi_bin("bmc-info")
  if (nzchar(binfo)) {
    r <- runner(binfo, "--version")
    m <- regmatches(r$out, regexpr("[0-9]+\\.[0-9]+\\.[0-9]+", r$out))
    if (length(m) && nzchar(m[1])) version <- m[1]
  }
  pinned_ok <- if (nzchar(version)) {
    compareVersion(version, COPS_FREEIPMI_MIN_VERSION) >= 0
  } else FALSE
  list(ok = all(present) && nzchar(version),
       version = version,
       min_version = COPS_FREEIPMI_MIN_VERSION,
       pinned_ok = pinned_ok,
       tools = setNames(lapply(names(present), function(t)
         list(present = unname(present[t]),
              path = cops_freeipmi_bin(t))), names(present)),
       missing = names(present)[!present])
}

# --- endpoint + credential validation -----------------------------------------

#' TRUE when the host refers to a local interface — never a valid OOB target.
.cops_freeipmi_is_local <- function(host) {
  h <- tolower(trimws(cops_or_dash(host, "")))
  if (!nzchar(h)) return(TRUE)
  if (h %in% c("localhost", "localhost.localdomain", "::1", "0.0.0.0",
               "0::1", "local")) return(TRUE)
  if (grepl("^127\\.", h) || grepl("^fe80:", h) || grepl("^169\\.254\\.", h)) {
    return(TRUE)
  }
  FALSE
}

#' Validate a binding for out-of-band use.  `binding` fields:
#'   bmc_ip        remote BMC host/IP (required, non-local)
#'   bmc_port      RMCP port (default 623; FreeIPMI session tools cannot
#'                 address non-default ports — anything else fails closed
#'                 here with unsupported_capability rather than silently
#'                 ignoring the configured port)
#'   protocol      "ipmi20" (default, LAN_2_0) or "ipmi15" (LAN fallback)
#'   cipher_suite  optional RMCP+ cipher-suite-id policy
#'   privilege     BMC privilege level (default per-op minimum)
#'   enabled       FALSE marks the binding operator-disabled
#' Returns list(ok, reason_code, message, driver).
cops_freeipmi_validate_endpoint <- function(binding) {
  if (!is.list(binding) || isFALSE(binding$enabled)) {
    return(list(ok = FALSE, reason_code = "bmc_not_mapped",
                message = "BMC binding is missing or disabled"))
  }
  host <- cops_or_dash(binding$bmc_ip, "")
  if (!nzchar(host)) {
    return(list(ok = FALSE, reason_code = "bmc_not_mapped",
                message = "no BMC endpoint is bound to this asset"))
  }
  # The supported BMC binding contract is a literal canonical unicast IPv4
  # address — hostnames, IPv6, malformed/overflow octets, noncanonical
  # leading-zero octets, and non-unicast ranges all fail closed here before
  # any exec is constructed.
  octets <- strsplit(host, ".", fixed = TRUE)[[1L]]
  nums <- suppressWarnings(as.integer(octets))
  if (length(octets) != 4L || any(!grepl("^[0-9]{1,3}$", octets)) ||
      any(grepl("^0[0-9]", octets)) ||
      any(is.na(nums) | nums < 0L | nums > 255L)) {
    return(list(ok = FALSE, reason_code = "bmc_not_mapped",
            message = "BMC endpoint must be a literal IPv4 address — hostnames, IPv6, and malformed values are not supported"))
  }
  # No netmask is known here, so a .255 last octet is a legitimate host on
  # any prefix wider than /24 — only the all-ones broadcast is rejected.
  if (nums[1L] == 0L || nums[1L] == 127L || nums[1L] >= 224L ||
      (nums[1L] == 169L && nums[2L] == 254L) || all(nums == 255L)) {
    return(list(ok = FALSE, reason_code = "bmc_not_mapped",
            message = "BMC endpoint is not a unicast target — this-network, loopback, link-local, multicast/reserved, and broadcast ranges are not valid OOB endpoints"))
  }
  mgmt <- tryCatch(cops_or_dash(cops_site()$mgmt_ip, ""),
                   error = function(e) "")
  if (nzchar(mgmt) && identical(host, mgmt)) {
    return(list(ok = FALSE, reason_code = "bmc_not_mapped",
            message = "BMC endpoint matches the configured COPS management address — a BMC must be a distinct remote endpoint"))
  }
  if (.cops_freeipmi_is_local(host)) {
    return(list(ok = FALSE, reason_code = "bmc_not_mapped",
                message = "local/in-band IPMI endpoints are not permitted — every request must target a remote BMC"))
  }
  port <- suppressWarnings(as.integer(cops_or_dash(binding$bmc_port, "623")))
  if (is.na(port) || port < 1L || port > 65535L) {
    return(list(ok = FALSE, reason_code = "bmc_not_mapped",
                message = "BMC port is not a valid TCP/UDP port"))
  }
  if (port != 623L) {
    return(list(ok = FALSE, reason_code = "unsupported_capability",
                message = sprintf(
                  "non-default RMCP port %d is not supported by the FreeIPMI session tools", port)))
  }
  proto <- tolower(cops_or_dash(binding$protocol, "ipmi20"))
  driver <- switch(proto,
    ipmi20 = "LAN_2_0",
    ipmi15 = "LAN",
    "")
  if (!nzchar(driver)) {
    return(list(ok = FALSE, reason_code = "protocol_error",
                message = sprintf("unsupported BMC protocol policy: %s", proto)))
  }
  list(ok = TRUE, driver = driver, protocol = proto, port = port)
}

# --- per-execution config -----------------------------------------------------

#' Write a restrictive per-execution freeipmi.conf carrying the resolved
#' credential + session policy.  The file lives in a fresh 0700 dir; the
#' caller MUST cops_freeipmi_conf_destroy() it after the run.
#' Returns list(dir, file) or NULL on empty credential material.
cops_freeipmi_conf_write <- function(binding, cred, workdir = NULL) {
  dir.create(root <- file.path(
    if (nzchar(cops_or_dash(workdir, ""))) workdir else tempdir(),
    paste0("freeipmi-", format(Sys.time(), "%H%M%OS6"), "-",
           paste0(sample(c(letters, 0:9), 8, replace = TRUE), collapse = ""))),
    recursive = TRUE, showWarnings = FALSE)
  Sys.chmod(root, mode = "0700")
  conf <- file.path(root, "freeipmi.conf")
  lines <- c(
    sprintf("username %s", cred$username),
    sprintf("password %s", cred$password))
  if (nzchar(cops_or_dash(cred$k_g, ""))) {
    lines <- c(lines, sprintf("k_g %s", cred$k_g))
  }
  lines <- c(lines,
    sprintf("privilege-level %s", toupper(cops_or_dash(binding$privilege,
                                                      "user"))),
    sprintf("session-timeout %d", as.integer(binding$session_timeout_ms %||% 15000L)),
    sprintf("retransmission-timeout %d", as.integer(binding$retransmission_timeout_ms %||% 1000L)))
  if (nzchar(cops_or_dash(binding$cipher_suite, ""))) {
    lines <- c(lines, sprintf("cipher-suite-id %s", binding$cipher_suite))
  }
  writeLines(lines, conf)
  Sys.chmod(conf, mode = "0600")
  list(dir = root, file = conf)
}

#' Remove a per-execution config dir and everything in it.  Safe on NULL.
cops_freeipmi_conf_destroy <- function(conf) {
  if (is.list(conf) && nzchar(cops_or_dash(conf$dir, ""))) {
    unlink(conf$dir, recursive = TRUE, force = TRUE)
  }
  invisible(TRUE)
}

# --- the single execution boundary --------------------------------------------

#' Redact secret material from arbitrary text before it reaches logs,
#' messages, jobs or the browser.  The conf-file transport means argv/stderr
#' should never contain secrets; this is the belt to that suspenders.
cops_freeipmi_scrub <- function(text, secrets = character(0)) {
  txt <- cops_or_dash(text, "")
  for (s in secrets[nzchar(secrets)]) {
    txt <- gsub(s, "[redacted]", txt, fixed = TRUE, useBytes = FALSE)
  }
  gsub("(password|k_g|username)[[:space:]]+[^[:space:]\n]+",
       "\\1 [redacted]", txt, ignore.case = TRUE)
}

#' Classify a failed FreeIPMI run into the normalized failure vocabulary.
#' Only error text is inspected — never raw argv.
cops_freeipmi_classify <- function(rc, err_text) {
  err <- tolower(paste(err_text, collapse = " "))
  if (grepl("authentication|invalid user|username invalid|invalid password|password invalid|incorrect password|check username|k_g invalid|activation failed|password verification", err)) {
    return("authentication_failed")
  }
  if (grepl("privilege level insufficient|insufficient privilege|privilege level cannot|incorrect privilege", err)) {
    return("insufficient_privilege")
  }
  if (grepl("cipher suite|cipher suite id unavailable|check cipher", err)) {
    return("unsupported_cipher_suite")
  }
  if (grepl("ipmi 2\\.0 unavailable|lan_2_0.*unavailable|no ipmi 2\\.0", err)) {
    return("ipmi_2_0_unavailable")
  }
  if (grepl("timed out|timeout|no response|retransmission", err)) {
    return("connection_timeout")
  }
  if (grepl("bmc busy|busy.*bmc|rmcp.*busy|temporarily unavailable|session in use|sessions active", err)) {
    return("bmc_busy")
  }
  if (grepl("could not resolve|name or service|no route|unreachable|connection refused|cannot connect|device busy|network is unreachable|invalid hostname|unable to establish|failed to establish|cannot establish", err)) {
    return("unreachable")
  }
  if (grepl("already active|payload already", err)) return("bmc_busy")
  if (grepl("not supported|not implemented|command invalid|unsupported", err)) {
    return("unsupported_capability")
  }
  if (grepl("bad rmcp|protocol|invalid field|checksum|format", err)) {
    return("protocol_error")
  }
  "unknown_failure"
}

#' Run ONE FreeIPMI operation against an explicit remote endpoint.
#'
#' binding: validated binding fields (bmc_ip, bmc_port, protocol,
#'   cipher_suite, privilege, timeouts).
#' cred:    list(username=, password=, k_g=) — resolved by the caller from
#'   the protected credential store.  The secret exists in R memory only for
#'   the lifetime of this call; it is written to a 0600 conf, never argv.
#' op:      one of names(COPS_FREEIPMI_OPS).
#' runner:  injectable for tests — (tool, argv, timeout) -> list(rc, out, err).
#' retries: bounded retry count for transient failures (timeout/bmc_busy)
#'   with jittered backoff.  Authentication/privilege failures are NEVER
#'   retried — a bad credential must not be hammered.
cops_freeipmi_exec <- function(binding, cred, op, timeout = 20, retries = 2,
                               runner = NULL, conf_dir = NULL) {
  spec <- COPS_FREEIPMI_OPS[[op]]
  if (is.null(spec)) {
    return(list(ok = FALSE, error_code = "unsupported_capability",
                message = sprintf("operation %s is not a supported FreeIPMI capability", op),
                stdout = "", stderr = "", duration_ms = 0))
  }
  ep <- cops_freeipmi_validate_endpoint(binding)
  if (!isTRUE(ep$ok)) {
    return(list(ok = FALSE, error_code = ep$reason_code,
                message = ep$message, stdout = "", stderr = "",
                duration_ms = 0))
  }
  if (is.null(cred) || !isTRUE(cred$ok)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = cops_or_dash(cred$message, "no credential profile resolved"),
                stdout = "", stderr = "", duration_ms = 0))
  }
  # Least-privilege check: a read-only profile is NEVER silently escalated
  # to satisfy a control op.  The declared privilege must meet the op's
  # minimum or the request fails closed.
  priv_order <- c("user" = 1L, "operator" = 2L, "admin" = 3L)
  have_priv <- tolower(cops_or_dash(binding$privilege, spec$privilege))
  if (!(have_priv %in% names(priv_order))) have_priv <- spec$privilege
  if (isTRUE(spec$control) &&
      priv_order[[have_priv]] < priv_order[[spec$privilege]]) {
    return(list(ok = FALSE, error_code = "insufficient_privilege",
                message = sprintf(
                  "credential profile privilege '%s' cannot execute %s (requires %s) — refusing to escalate",
                  have_priv, op, spec$privilege),
                stdout = "", stderr = "", duration_ms = 0))
  }
  tool_path <- cops_freeipmi_bin(spec$tool)
  if (!nzchar(tool_path)) {
    return(list(ok = FALSE, error_code = "unknown_failure",
                message = sprintf("FreeIPMI tool '%s' is not installed", spec$tool),
                stdout = "", stderr = "", duration_ms = 0))
  }
  conf <- cops_freeipmi_conf_write(binding, cred, workdir = conf_dir)
  on.exit(cops_freeipmi_conf_destroy(conf), add = TRUE)
  secrets <- c(cred$password, cred$k_g)

  # -D/--disable-auto-probe exist only on inband-capable tools.  ipmipower
  # keeps -D (it selects the LAN protocol generation) but rejects
  # --disable-auto-probe; ipmiconsole accepts neither — it is remote-only
  # by design, so no inband driver can ever be selected.
  argv <- c("-h", binding$bmc_ip)
  if (!identical(spec$tool, "ipmiconsole")) {
    argv <- c(argv, "-D", ep$driver)
    if (!identical(spec$tool, "ipmipower"))
      argv <- c(argv, "--disable-auto-probe")
  }
  argv <- c(argv, "--config-file", conf$file, spec$args)
  if (is.null(runner)) {
    runner <- function(tool, argv, timeout) {
      out_f <- tempfile(); err_f <- tempfile()
      on.exit(unlink(c(out_f, err_f), force = TRUE), add = TRUE)
      rc <- tryCatch(
        system2("timeout", c("--signal=KILL", as.character(timeout),
                             tool, argv),
                stdout = out_f, stderr = err_f),
        error = function(e) 127L)
      list(rc = as.integer(rc),
           out = if (file.exists(out_f)) paste(readLines(out_f, warn = FALSE), collapse = "\n") else "",
           err = if (file.exists(err_f)) paste(readLines(err_f, warn = FALSE), collapse = "\n") else "")
    }
  }
  attempt <- 0L
  started <- proc.time()[["elapsed"]]
  last <- NULL
  repeat {
    attempt <- attempt + 1L
    last <- runner(tool_path, argv, timeout)
    if (last$rc == 0L) break
    code <- cops_freeipmi_classify(last$rc, paste(last$out, last$err))
    retryable <- code %in% c("connection_timeout", "bmc_busy")
    if (!retryable || attempt > retries) break
    Sys.sleep(stats::runif(1L, 0.25, 0.9) * attempt)  # jittered backoff
  }
  dur_ms <- round((proc.time()[["elapsed"]] - started) * 1000)
  out <- cops_freeipmi_scrub(last$out, secrets)
  err <- cops_freeipmi_scrub(last$err, secrets)
  if (last$rc == 0L) {
    return(list(ok = TRUE, stdout = out, stderr = err, exit_status = 0L,
                error_code = "", op = op, tool = spec$tool,
                driver = ep$driver, duration_ms = dur_ms,
                attempts = attempt))
  }
  # Classify the RAW tool output — the scrubber redacts the word after
  # "password"/"username" (FreeIPMI's own "password invalid" error becomes
  # "password [redacted]"), so classification must see the original text.
  code <- cops_freeipmi_classify(last$rc, paste(last$out, last$err))
  if (last$rc %in% c(124L, 137L)) code <- "connection_timeout"
  # Scrubbed stdout is returned even on failure — iteration tools
  # (ipmi-fru/-sensors/-sel) can die mid-list on one bad device while
  # carrying valid earlier rows; cops_freeipmi_collect decides per-op
  # whether that partial output is salvageable.
  list(ok = FALSE, error_code = code,
       message = if (nzchar(err)) err else cops_or_dash(out, "FreeIPMI operation failed"),
       stdout = out, stderr = err, exit_status = last$rc,
       op = op, tool = spec$tool, driver = ep$driver,
       duration_ms = dur_ms, attempts = attempt)
}

# --- typed parsers ------------------------------------------------------------

#' Parse `key : value` FreeIPMI output (bmc-info, ipmi-chassis --get-chassis-
#' status, ipmi-dcmi) into a named list.  Lines without a colon are skipped.
cops_freeipmi_parse_kv <- function(raw) {
  out <- list()
  for (ln in strsplit(cops_or_dash(raw, ""), "\n", fixed = TRUE)[[1]]) {
    m <- regexec("^\\s*([^:]+?)\\s*:\\s*(.*?)\\s*$", ln)
    g <- regmatches(ln, m)[[1]]
    if (length(g) == 3L && nzchar(g[2])) out[[g[2]]] <- g[3]
  }
  out
}

#' Parse FreeIPMI CSV rows into a data.frame of the given columns.  Quotes are
#' tolerated; malformed rows are dropped and counted in `partial`.
cops_freeipmi_parse_csv <- function(raw, cols) {
  txt <- cops_or_dash(raw, "")
  if (!nzchar(txt)) {
    return(list(rows = data.frame(), partial = 0L))
  }
  lines <- strsplit(txt, "\n", fixed = TRUE)[[1]]
  lines <- lines[nzchar(trimws(lines))]
  partial <- 0L
  rows <- lapply(lines, function(ln) {
    parts <- strsplit(ln, ",", fixed = TRUE)[[1]]
    parts <- gsub('^\\s*"?|"?\\s*$', "", parts)
    if (length(parts) < length(cols)) {
      partial <<- partial + 1L
      return(NULL)
    }
    as.data.frame(setNames(as.list(parts[seq_along(cols)]), cols),
                  stringsAsFactors = FALSE)
  })
  rows <- Filter(Negate(is.null), rows)
  list(rows = if (length(rows)) do.call(rbind, rows) else data.frame(),
       partial = partial)
}

#' Typed sensor/SDR rows from ipmi-sensors CSV.
#' Real FreeIPMI 1.6 column order (verified against captured output):
#'   ID, Name, Type, State, Reading, Units, Event
cops_freeipmi_parse_sensors <- function(raw, with_readings = TRUE) {
  cols <- c("record_id", "sensor_name", "sensor_type",
            "sensor_state", "sensor_reading", "sensor_units",
            "sensor_event")
  res <- cops_freeipmi_parse_csv(raw, cols)
  df <- res$rows
  sensors <- list()
  if (nrow(df)) {
    for (i in seq_len(nrow(df))) {
      r <- df[i, ]
      rd <- suppressWarnings(as.numeric(r$sensor_reading))
      sensors[[length(sensors) + 1L]] <- list(
        record_id = cops_or_dash(r$record_id, ""),
        name = cops_or_dash(r$sensor_name, ""),
        type = cops_or_dash(r$sensor_type, ""),
        reading = if (is.na(rd)) cops_or_dash(r$sensor_reading, "") else rd,
        units = cops_or_dash(r$sensor_units, ""),
        state = tolower(cops_or_dash(r$sensor_state, "")),
        event = cops_or_dash(r$sensor_event, ""))
    }
  }
  temperatures <- list()
  fans <- list()
  for (s in sensors) {
    val <- suppressWarnings(as.numeric(s$reading))
    if (is.na(val)) next
    grp <- tolower(s$type)
    if (grepl("temperature", grp) && grepl("degrees|degree|^c$|^C$",
        s$units, ignore.case = TRUE)) {
      temperatures[[length(temperatures) + 1L]] <- list(
        name = s$name, value = val, unit = "C", status = s$state)
    }
    if (grepl("fan", grp) || grepl("fan", tolower(s$name))) {
      fans[[length(fans) + 1L]] <- list(
        name = s$name, value = val, unit = cops_or_dash(s$units, "RPM"),
        status = s$state)
    }
  }
  list(sensors = sensors, temperatures = temperatures, fans = fans,
       partial = res$partial)
}

#' Typed SEL rows from ipmi-sel CSV.
#' Real FreeIPMI 1.6 column order (verified against captured output):
#'   ID, Date, Time, Name, Type, State, Event
cops_freeipmi_parse_sel <- function(raw) {
  cols <- c("record_id", "date", "time", "sensor_name",
            "sensor_type", "event_state", "event")
  res <- cops_freeipmi_parse_csv(raw, cols)
  df <- res$rows
  events <- list()
  if (nrow(df)) {
    for (i in seq_len(nrow(df))) {
      r <- df[i, ]
      severity <- "Info"
      ev_txt <- tolower(paste(r$event, r$event_state))
      if (grepl("non[- ]?critical|\\bnc\\b", ev_txt)) {
        severity <- "Warning"
      } else if (grepl("critical|fail|fatal|non-recoverable|nonrecoverable|nr\\b",
                ev_txt)) {
        severity <- "Critical"
      } else if (grepl("warn|non-critical|noncritical|nc\\b|assert|deassert",
                       ev_txt)) {
        severity <- "Warning"
      }
      date_txt <- cops_or_dash(r$date, "")
      time_txt <- cops_or_dash(r$time, "")
      ts_txt <- trimws(paste(if (identical(date_txt, "N/A")) "" else date_txt,
                             if (identical(time_txt, "N/A")) "" else time_txt))
      events[[length(events) + 1L]] <- list(
        record_id = cops_or_dash(r$record_id, ""),
        timestamp = ts_txt,
        sensor = cops_or_dash(r$sensor_name, ""),
        sensor_type = cops_or_dash(r$sensor_type, ""),
        description = cops_or_dash(r$event, ""),
        direction = cops_or_dash(r$event_state, ""),
        state = cops_or_dash(r$event_state, ""),
        severity = severity)
    }
  }
  # Legacy-shape raw lines for cops_parse_sel_raw consumers:
  # "id | date | time | sensor | event | state" — the six-field ipmitool
  # elist token stream the parser already accepts.
  legacy <- if (length(events)) {
    paste(vapply(events, function(e) {
      ts_parts <- strsplit(e$timestamp, "\\s+", perl = TRUE)[[1]]
      paste(e$record_id,
            if (length(ts_parts) >= 1L) ts_parts[1L] else "",
            if (length(ts_parts) >= 2L) paste(ts_parts[-1L], collapse = " ") else "",
            e$sensor, e$description, e$state, sep = " | ")
    }, character(1)), collapse = "\n")
  } else ""
  list(events = events, raw = legacy, partial = res$partial)
}

#' Typed FRU rows: ipmi-fru emits indented "Key: Value" lines beneath
#' "FRU Inventory Device: <name>" sections.
cops_freeipmi_parse_fru <- function(raw) {
  devices <- list()
  current <- NULL
  for (ln in strsplit(cops_or_dash(raw, ""), "\n", fixed = TRUE)[[1]]) {
    dm <- regexec("^FRU Inventory Device:\\s*(.+)$", ln)
    dg <- regmatches(ln, dm)[[1]]
    if (length(dg) == 2L) {
      current <- trimws(dg[2])
      devices[[current]] <- list(device = current, fields = list())
      next
    }
    m <- regexec("^\\s+(.+?):\\s*(.+?)\\s*$", ln)
    g <- regmatches(ln, m)[[1]]
    if (length(g) == 3L && !is.null(current)) {
      devices[[current]]$fields[[trimws(g[2])]] <- trimws(g[3])
    }
  }
  product <- ""
  for (d in devices) {
    f <- d$fields
    product <- cops_or_dash(f[["FRU Product Name"]] %||%
                            f[["Product Name"]] %||%
                            f[["FRU Board Product Name"]] %||%
                            f[["Board Product"]] %||% product, "")
    if (nzchar(product)) break
  }
  list(devices = unname(devices), product_name = product,
       device_count = length(devices))
}

#' Typed bmc-info result (device id, firmware, manufacturer, capabilities).
cops_freeipmi_parse_bmc_info <- function(raw) {
  kv <- cops_freeipmi_parse_kv(raw)
  pick <- function(...) {
    for (k in c(...)) if (!is.null(kv[[k]])) return(kv[[k]])
    ""
  }
  list(device_id = pick("Device ID"),
       device_revision = pick("Device Revision"),
       firmware_revision = pick("Firmware Revision", "Firmware revision"),
       ipmi_version = pick("IPMI Version", "IPMI version"),
       manufacturer_id = pick("Manufacturer ID"),
       manufacturer_name = pick("Manufacturer Name"),
       product_id = pick("Product ID"),
       guid = pick("GUID", "System GUID"),
       raw = cops_or_dash(raw, ""))
}

#' Typed chassis status (System Power, Power Overload, …).
cops_freeipmi_parse_chassis <- function(raw) {
  kv <- cops_freeipmi_parse_kv(raw)
  power <- tolower(cops_or_dash(kv[["System Power"]], "unknown"))
  list(power = if (power %in% c("on", "off")) power else "unknown",
       power_overload = cops_or_dash(kv[["Power Overload"]], ""),
       interlock = cops_or_dash(kv[["Interlock"]], ""),
       power_fault = cops_or_dash(kv[["Power Fault"]], ""),
       power_restore_policy = cops_or_dash(kv[["Power Restore Policy"]], ""),
       fields = kv)
}

#' Typed DCMI system-power statistics.
cops_freeipmi_parse_dcmi <- function(raw) {
  kv <- cops_freeipmi_parse_kv(raw)
  grab <- function(k) {
    v <- kv[[k]]
    if (is.null(v)) return(NA_real_)
    suppressWarnings(as.numeric(gsub("[^0-9.]+", "", v)))
  }
  grab_any <- function(...) {
    for (k in c(...)) {
      v <- grab(k)
      if (!is.na(v)) return(v)
    }
    NA_real_
  }
  list(current_power_w = grab_any("Current Power",
                                  "Current Power Reading"),
       min_power_w = grab_any("Minimum Power over Sampling Duration",
                              "Minimum Power over sampling duration"),
       max_power_w = grab_any("Maximum Power over Sampling Duration",
                              "Maximum Power over sampling duration"),
       average_power_w = grab_any("Average Power over Sampling Duration",
                                  "Average Power over sampling duration"),
       fields = kv)
}

#' Normalize discrete PSU status words to ok/warning/critical.
cops_psu_health <- function(statuses) {
  statuses <- tolower(trimws(statuses[nzchar(statuses)]))
  if (length(statuses) == 0L) return("unknown")
  if (any(grepl("^(cr|nr)$|critical|non-recoverable|fail|fault", statuses))) return("critical")
  if (any(grepl("^(nc|lnc|unc)$|warn|degrad", statuses))) return("warning")
  if (any(statuses %in% c("ok", "healthy", "normal"))) return("ok")
  statuses[[1L]]
}

#' Build the psu list shape from a FreeIPMI typed sensor list + FRU device
#' list (OOB records carry no raw sdr text).  `units` may instead be a
#' pre-shaped list (e.g. bmc$psu$units emitted by the OOB record) and is
#' returned as-is.  Entries match cops_psu_info() output plus `rated_w`
#' (FRU nameplate wattage) and `model` when the FRU reports them.
cops_psu_info_typed <- function(units = NULL, sensors = NULL,
                                fru_devices = NULL) {
  if (is.list(units) && length(units)) return(units)
  sensors <- if (is.list(sensors)) sensors else list()
  groups <- list()
  for (s in sensors) {
    if (!is.list(s)) next
    nm <- tolower(cops_or_dash(s$name, ""))
    m <- regmatches(nm, gregexpr(
      "power supply\\s*0*\\d+|psu\\s*0*\\d+|ps\\s*0*\\d+|(?:pwr|temp|status)_psu0*\\d+",
      nm, perl = TRUE))[[1]]
    if (!length(m)) next
    key <- sub(".*?0*(\\d+)$", "\\1", m[1])
    g <- groups[[key]] %||% list(statuses = character(0), present = NA)
    val <- suppressWarnings(as.numeric(s$reading))
    units_l <- tolower(cops_or_dash(s$units, ""))
    if (grepl("current", nm) && grepl("amp", units_l)) {
      g$current_a <- val
    } else if (grepl("voltage", nm) && grepl("volt", units_l)) {
      g$voltage_v <- val
    } else if (grepl("watt|^w$", units_l) && grepl("pwr|power", nm)) {
      g$power_w <- val
    } else if (grepl("temp", nm) && grepl("degree|^c$", units_l)) {
      g$temperature_c <- val
    } else if (grepl("presence|status|detect|lost", nm)) {
      ev <- tolower(paste(cops_or_dash(s$state, ""), cops_or_dash(s$event, "")))
      g$statuses <- c(g$statuses, ev)
      if (grepl("presence|detect", nm)) {
        g$present <- if (grepl("absent|not present|lost|deassert|critical|fail", ev))
          FALSE else TRUE
      }
      if (grepl("ac lost", nm) && !grepl("deassert|ok|nominal", ev)) {
        g$statuses <- c(g$statuses, "fault")
      }
    }
    groups[[key]] <- g
  }
  # FRU nameplate ratings — "PSU1 (ID 02h)" / "PWR SPLY,1500W,RDNT,DELTA".
  rated <- list(); models <- list()
  for (d in (if (is.list(fru_devices)) fru_devices else list())) {
    if (!is.list(d)) next
    dn <- tolower(cops_or_dash(d$device %||% d$name %||% d$product_name, ""))
    key <- sub(".*?(?:psu|ps)\\s*0*(\\d+).*", "\\1", dn)
    if (identical(key, dn) || !nzchar(key) || !grepl("\\d", key)) next
    fields <- d$fields %||% d
    pn <- cops_or_dash(fields[["FRU Product Name"]] %||% fields$product_name
                       %||% d$product_name, "")
    rw <- suppressWarnings(as.numeric(gsub("[^0-9.]", "",
      regmatches(pn, regexpr("\\d+\\s*w(?:atts)?\\b", pn,
                             ignore.case = TRUE)))))
    if (length(rw) && is.finite(rw)) rated[[key]] <- rw
    if (nzchar(pn)) models[[key]] <- pn
    mfr <- cops_or_dash(fields[["FRU Product Manufacturer Name"]] %||%
                        fields$manufacturer, "")
    if (nzchar(mfr)) models[[key]] <- paste(c(mfr, models[[key]]), collapse = " ")
  }
  keys <- unique(c(names(groups), names(rated)))
  if (!length(keys)) return(list())
  lapply(keys[order(as.numeric(keys))], function(key) {
    g <- groups[[key]] %||% list(statuses = character(0), present = NA)
    cur <- g$current_a %||% NA_real_; vol <- g$voltage_v %||% NA_real_
    pwr <- g$power_w %||% NA_real_; temp <- g$temperature_c %||% NA_real_
    if (!is.finite(pwr) && is.finite(cur) && is.finite(vol)) pwr <- cur * vol
    health <- cops_psu_health(g$statuses)
    present <- if (isTRUE(g$present) || identical(g$present, TRUE)) TRUE
      else if (identical(g$present, FALSE)) FALSE
      else any(is.finite(c(cur, vol, pwr, temp))) || NA
    state <- if (identical(health, "critical")) "fault"
      else if (is.finite(pwr) && pwr > 0.1) "online"
      else if (is.finite(pwr)) "standby" else "unknown"
    list(current_a = cur, voltage_v = vol, power_w = pwr,
         temperature_c = temp, health = health, state = state,
         present = present,
         rated_w = rated[[key]] %||% NA_real_,
         model = models[[key]] %||% "")
  })
}

#' Typed ipmipower status line "host: on|off".
cops_freeipmi_parse_power_status <- function(raw, host = "") {
  txt <- cops_or_dash(raw, "")
  m <- regmatches(txt, regexpr(":\\s*(on|off)\\b", tolower(txt), perl = TRUE))
  state <- "unknown"
  if (length(m) && nzchar(m[1])) state <- sub(":\\s*", "", m[1])
  list(host = host, power = state)
}

#' Normalize a typed op result into the record envelope used by the
#' collection writer — op-specific payload under `data`, status at top.
cops_freeipmi_collect <- function(binding, cred, op, timeout = 20,
                                  runner = NULL, conf_dir = NULL) {
  res <- cops_freeipmi_exec(binding, cred, op, timeout = timeout,
                            runner = runner, conf_dir = conf_dir)
  spec <- COPS_FREEIPMI_OPS[[op]] %||% list()
  if (!isTRUE(res$ok)) {
    # Iteration tools can exit non-zero partway through (e.g. one corrupt
    # FRU area kills ipmi-fru after emitting every good device).  When the
    # op opted into accept_partial and the failure is not a hard
    # auth/transport error, salvage whatever parsed non-empty.
    hard <- c("authentication_failed", "insufficient_privilege",
              "unreachable", "connection_timeout", "bmc_busy",
              "ipmi_2_0_unavailable", "unsupported_cipher_suite",
              "credential_missing", "bmc_not_mapped",
              "collection_cancelled", "rate_limited")
    if (isTRUE(spec$accept_partial) &&
        !(res$error_code %in% hard) &&
        nzchar(cops_or_dash(res$stdout, ""))) {
      salvaged <- switch(op,
        fru     = cops_freeipmi_parse_fru(res$stdout),
        sensors = cops_freeipmi_parse_sensors(res$stdout),
        sdr     = cops_freeipmi_parse_sensors(res$stdout,
                                            with_readings = FALSE),
        sel     = cops_freeipmi_parse_sel(res$stdout),
        NULL)
      if (length(salvaged) &&
          any(vapply(salvaged, function(x)
            (is.list(x) && length(x) > 0L) ||
            (is.atomic(x) && any(nzchar(cops_or_dash(x, "")))),
            logical(1)))) {
        salvaged$partial_output <- TRUE
        return(list(ok = TRUE, op = op, error_code = "", data = salvaged,
                    partial_output = TRUE,
                    duration_ms = res$duration_ms %||% 0,
                    driver = res$driver %||% ""))
      }
    }
    return(list(ok = FALSE, op = op, error_code = res$error_code,
                message = res$message, duration_ms = res$duration_ms %||% 0,
                data = NULL))
  }
  data <- switch(op,
    bmc_info     = cops_freeipmi_parse_bmc_info(res$stdout),
    chassis      = cops_freeipmi_parse_chassis(res$stdout),
    sensors      = cops_freeipmi_parse_sensors(res$stdout),
    sdr          = cops_freeipmi_parse_sensors(res$stdout,
                                               with_readings = FALSE),
    fru          = cops_freeipmi_parse_fru(res$stdout),
    sel          = cops_freeipmi_parse_sel(res$stdout),
    sel_info     = cops_freeipmi_parse_kv(res$stdout),
    dcmi_power   = cops_freeipmi_parse_dcmi(res$stdout),
    power_status = cops_freeipmi_parse_power_status(res$stdout,
                                                    binding$bmc_ip),
    # control ops return raw stdout for the caller's verification step
    list(raw = res$stdout))
  list(ok = TRUE, op = op, error_code = "", data = data,
       duration_ms = res$duration_ms %||% 0, driver = res$driver %||% "")
}
