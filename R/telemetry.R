# =============================================================================
# telemetry.R — lightweight live hardware telemetry path for COPS
# =============================================================================
#
# OS-first, targeted, per-node telemetry.  These functions are called on-demand
# from the Shiny session for the node currently shown in the node drawer so the
# topology detail pages can show live per-core CPU, NIC traffic, fan RPM, etc.
# without re-running the expensive full inventory sweep.
#
# They are designed to fail cleanly: a missing SSH session, a tool that is not
# installed, or a node that is unreachable must return NULL / partially-populated
# telemetry, never crash the UI.

# ---------------------------------------------------------------------------
# Remote target helpers
# ---------------------------------------------------------------------------

#' Return the agent-route name for a node record.  Telemetry goes to the
#' node's Target Agent, so the canonical hostname (which the registry maps
#' to verified agent aliases) is the authority — ssh_host is console
#' routing only and is deliberately not used here.
cops_telemetry_target <- function(node) {
  if (is.null(node)) return(NULL)
  target <- cops_or_empty(node$hostname, "")
  if (!nzchar(target)) target <- cops_or_empty(node$node, "")
  if (!nzchar(target)) return(NULL)
  target
}

# ---------------------------------------------------------------------------
# CPU telemetry: /proc/stat sampling with 1-second delta
# ---------------------------------------------------------------------------

COPS_TELEMETRY_CPU_SCRIPT <- paste(
  "export PATH=/usr/local/bin:/usr/bin:/usr/local/sbin:/usr/sbin:/bin:/sbin",
  "echo '___COPS_CPUSTAT1___'",
  "cat /proc/stat",
  "echo '___COPS_CPUFREQ___'",
  "for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do",
  "  [ -f \"$f\" ] && echo \"$f $(cat \"$f\" 2>/dev/null)\"",
  "done",
  "echo '___COPS_CPUTOPO___'",
  "for c in /sys/devices/system/cpu/cpu[0-9]*; do",
  "  [ -d \"$c\" ] || continue",
  "  id=$(basename \"$c\")",
  "  core=$(cat \"$c/topology/core_id\" 2>/dev/null)",
  "  pkg=$(cat \"$c/topology/physical_package_id\" 2>/dev/null)",
  "  sib=$(cat \"$c/topology/thread_siblings_list\" 2>/dev/null)",
  "  online=$(cat \"$c/online\" 2>/dev/null)",
  "  [ -z \"$online\" ] && online=1",
  "  printf '%s core=%s pkg=%s sib=%s online=%s\\n' \"$id\" \"$core\" \"$pkg\" \"$sib\" \"$online\"",
  "done",
  "echo '___COPS_NIC1___'",
  "for i in $(ls /sys/class/net 2>/dev/null | grep -v '^lo$'); do",
  "  printf '=== %s ===\\n' \"$i\"",
  "  ethtool -S \"$i\" 2>/dev/null | grep -E '^[[:space:]]*(rx_packets|rx_bytes|tx_packets|tx_bytes|rx_errors|tx_errors):' || true",
  "done",
  "sleep 1",
  "echo '___COPS_CPUSTAT2___'",
  "cat /proc/stat",
  "echo '___COPS_NIC2___'",
  "for i in $(ls /sys/class/net 2>/dev/null | grep -v '^lo$'); do",
  "  printf '=== %s ===\\n' \"$i\"",
  "  ethtool -S \"$i\" 2>/dev/null | grep -E '^[[:space:]]*(rx_packets|rx_bytes|tx_packets|tx_bytes|rx_errors|tx_errors):' || true",
  "done",
  sep = "\n"
)

#' Fetch live CPU telemetry from a node via the verified-HTTPS Target Agent
#' API.
#'
#' The agent on the node runs the same probe script locally and returns the
#' ___COPS_*___ marker text, so cops_telemetry_parse() consumes it unchanged.
#' Fail closed: the request only happens when the node resolves to an
#' enrolled agent identity (https), the CA bundle exists, and the management
#' client identity exists.  Anything else returns NULL and the UI shows
#' telemetry as unavailable — no plaintext HTTP, no SSH.
#'
#' @param node_or_target  A node list or a target hostname string.  The `user`
#'                        argument is retained for caller compatibility and is
#'                        no longer used.
cops_telemetry_fetch_cpu <- function(node_or_target, user = "root", timeout = 15) {
  target <- if (is.list(node_or_target) && !is.null(node_or_target$hostname)) {
    cops_telemetry_target(node_or_target)
  } else {
    as.character(node_or_target)[1]
  }
  if (is.null(target) || !nzchar(target)) return(NULL)
  target <- sub("^[^@]+@", "", target)
  # Route/trust gate: only an enrolled agent identity may be queried, and
  # only with full CA + management client verification.
  asset <- NULL
  if (exists("cops_registry_alias_lookup")) {
    hit <- tryCatch(cops_registry_alias_lookup(tolower(target)),
                    error = function(e) NULL)
    if (!is.null(hit) && exists("cops_registry_get_asset")) {
      asset <- tryCatch(cops_registry_get_asset(hit$asset_id),
                        error = function(e) NULL)
    }
  }
  if (is.null(asset) || !identical(cops_agent_scheme(asset), "https")) {
    return(NULL)
  }
  tls <- cops_agent_tls(asset)
  if (is.null(tls$ca) || is.null(tls$cert) || is.null(tls$key)) return(NULL)
  url <- cops_agent_url_for_host(target, "/telemetry", cops_agent_port())
  handle <- curl::new_handle(timeout = timeout, connecttimeout = 5,
                             cainfo = tls$ca,
                             sslcert = tls$cert, sslkey = tls$key)
  resp <- tryCatch(curl::curl_fetch_memory(url, handle = handle),
                   error = function(e) NULL)
  if (is.null(resp) || resp$status_code != 200L) return(NULL)
  text <- rawToChar(resp$content)
  Encoding(text) <- "UTF-8"
  text
}

#' Parse two /proc/stat snapshots into per-logical/per-physical CPU telemetry.
cops_telemetry_parse_cpu <- function(text, node = NULL, previous = NULL) {
  if (is.null(text) || !nzchar(text)) return(NULL)

  parts <- cops_telemetry_split_sections(text, c(
    "___COPS_CPUSTAT1___", "___COPS_CPUFREQ___",
    "___COPS_CPUTOPO___", "___COPS_CPUSTAT2___"
  ))

  stat1 <- cops_parse_proc_stat(parts[["___COPS_CPUSTAT1___"]])
  stat2 <- cops_parse_proc_stat(parts[["___COPS_CPUSTAT2___"]])

  # Compute per-logical utilization between the two snapshots.
  usage <- list()
  for (nm in names(stat2$cpus)) {
    a <- stat1$cpus[[nm]]
    b <- stat2$cpus[[nm]]
    if (is.null(a) || is.null(b)) next
    total1 <- sum(a[c("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal", "guest", "guest_nice")])
    total2 <- sum(b[c("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal", "guest", "guest_nice")])
    idle1 <- a["idle"] + a["iowait"]
    idle2 <- b["idle"] + b["iowait"]
    delta_total <- total2 - total1
    if (delta_total > 0) {
      usage[[nm]] <- max(0, min(100, 100 * (delta_total - (idle2 - idle1)) / delta_total))
    } else {
      usage[[nm]] <- 0
    }
  }

  freq <- cops_parse_cpu_freq(parts[["___COPS_CPUFREQ___"]])
  topo <- cops_parse_cpu_topo(parts[["___COPS_CPUTOPO___"]])

  # Map logical -> physical core.
  physical <- list()
  for (logical in names(topo$logical)) {
    t <- topo$logical[[logical]]
    if (is.null(t$core) || is.null(t$pkg)) next
    key <- paste(t$pkg, t$core, sep = ":")
    if (is.null(physical[[key]])) {
      physical[[key]] <- list(
        package_id = t$pkg,
        core_id = t$core,
        logical_ids = integer(0),
        usage_pct = numeric(0),
        freq_mhz = numeric(0),
        online = t$online
      )
    }
    physical[[key]]$logical_ids <- c(physical[[key]]$logical_ids, t$id)
    u <- usage[[paste0("cpu", t$id)]]
    if (!is.null(u)) physical[[key]]$usage_pct <- c(physical[[key]]$usage_pct, u)
    physical[[key]]$freq_mhz <- c(physical[[key]]$freq_mhz, cops_or_num(freq[[as.character(t$id)]], NA_real_))
    if (!t$online) physical[[key]]$online <- FALSE
  }

  packages <- list()
  for (key in names(physical)) {
    p <- physical[[key]]
    pid <- p$package_id
    pkg <- packages[[as.character(pid)]]
    if (is.null(pkg)) {
      pkg <- list(
        package_id = pid,
        cores = list(),
        usage_pct = numeric(0),
        freq_mhz = numeric(0)
      )
      packages[[as.character(pid)]] <- pkg
    }
    u <- if (length(p$usage_pct) > 0) mean(p$usage_pct, na.rm = TRUE) else NA_real_
    f <- if (length(p$freq_mhz) > 0 && any(is.finite(p$freq_mhz))) {
      mean(p$freq_mhz[is.finite(p$freq_mhz)], na.rm = TRUE)
    } else NA_real_
    pkg$cores <- c(pkg$cores, list(list(
      core_id = p$core_id,
      logical_ids = p$logical_ids,
      usage_pct = u,
      freq_mhz = f,
      online = p$online
    )))
    if (is.finite(u)) pkg$usage_pct <- c(pkg$usage_pct, u)
    if (is.finite(f)) pkg$freq_mhz <- c(pkg$freq_mhz, f)
    packages[[as.character(pid)]] <- pkg
  }

  # Package-level aggregates.
  package_list <- list()
  for (pid in names(packages)) {
    pkg <- packages[[pid]]
    pkg$usage_pct <- if (length(pkg$usage_pct) > 0) {
      mean(pkg$usage_pct, na.rm = TRUE)
    } else NA_real_
    pkg$freq_mhz <- if (length(pkg$freq_mhz) > 0) {
      mean(pkg$freq_mhz, na.rm = TRUE)
    } else NA_real_
    pkg$temp_c <- cops_telemetry_cpu_package_temp(node, pkg$package_id)
    pkg$power_w <- cops_telemetry_cpu_package_power(node, pkg$package_id)
    package_list[[length(package_list) + 1L]] <- pkg
  }

  # Whole-system aggregate from the first 'cpu' line.
  agg_usage <- NA_real_
  if (!is.null(stat1$total) && !is.null(stat2$total)) {
    total1 <- sum(stat1$total[c("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal", "guest", "guest_nice")])
    total2 <- sum(stat2$total[c("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal", "guest", "guest_nice")])
    idle1 <- stat1$total["idle"] + stat1$total["iowait"]
    idle2 <- stat2$total["idle"] + stat2$total["iowait"]
    delta <- total2 - total1
    if (delta > 0) agg_usage <- max(0, min(100, 100 * (delta - (idle2 - idle1)) / delta))
  }

  # Derive SMT state from topology: if any physical core has >1 logical CPU.
  smt <- any(vapply(physical, function(p) length(p$logical_ids) > 1, logical(1)))
  tpc <- if (length(physical) > 0) {
    max(vapply(physical, function(p) length(p$logical_ids), integer(1)))
  } else 1L

  physical_cores <- length(physical)
  logical_cores <- sum(vapply(physical, function(p) length(p$logical_ids), integer(1)))

  out <- list(
    status = "ok",
    source = "exporter",
    collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ"),
    aggregate = list(usage_pct = agg_usage, freq_mhz = NA_real_),
    smt_enabled = smt,
    threads_per_core = tpc,
    physical_cores = physical_cores,
    logical_cores = logical_cores,
    packages = package_list
  )

  # Append to history if previous telemetry exists.
  if (!is.null(previous) && !is.null(previous$cpu)) {
    out$history <- cops_telemetry_history(previous$history, previous$cpu, out, "cpu")
  } else {
    out$history <- list(
      package_util_pct = c(),
      package_freq_mhz = c(),
      package_temp_c = c(),
      package_power_w = c()
    )
  }
  # Append current package 0 (or the first package) metrics to history.
  first_pkg <- if (length(package_list) > 0) package_list[[1L]] else list()
  out$history$package_util_pct <- c(out$history$package_util_pct, cops_or_num(first_pkg$usage_pct, NA_real_))
  out$history$package_freq_mhz <- c(out$history$package_freq_mhz, cops_or_num(first_pkg$freq_mhz, NA_real_))
  out$history$package_temp_c <- c(out$history$package_temp_c, cops_or_num(first_pkg$temp_c, NA_real_))
  out$history$package_power_w <- c(out$history$package_power_w, cops_or_num(first_pkg$power_w, NA_real_))
  # Keep a bounded window.
  for (nm in names(out$history)) {
    v <- out$history[[nm]]
    if (length(v) > 60) v <- v[(length(v) - 59):length(v)]
    out$history[[nm]] <- v
  }

  out
}

#' Parse the ethtool -S output keyed by interface.
cops_parse_nic_stats <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  current <- NULL
  for (l in strsplit(txt, "\n", fixed = TRUE)[[1]]) {
    l <- trimws(l)
    if (!nzchar(l)) next
    if (grepl("^===\\s+(.+)\\s+===$", l)) {
      m <- regmatches(l, regexec("^===\\s+(.+)\\s+===$", l, perl = TRUE))[[1]]
      current <- if (length(m) >= 2) m[2] else NULL
      if (nzchar(current)) out[[current]] <- list()
      next
    }
    if (!is.null(current)) {
      m <- regmatches(l, regexec("^([a-z_]+):\\s*([0-9]+)", l, perl = TRUE))[[1]]
      if (length(m) == 3) {
        key <- m[2]
        val <- suppressWarnings(as.numeric(m[3]))
        if (is.finite(val)) out[[current]][[key]] <- val
      }
    }
  }
  out
}

#' Compute live NIC rates from two ethtool -S snapshots.
cops_telemetry_parse_nic <- function(text, interval = 1) {
  if (is.null(text) || !nzchar(text)) return(NULL)
  parts <- cops_telemetry_split_sections(text, c(
    "___COPS_CPUSTAT1___", "___COPS_CPUFREQ___", "___COPS_CPUTOPO___",
    "___COPS_NIC1___", "___COPS_CPUSTAT2___", "___COPS_NIC2___"
  ))
  n1 <- cops_parse_nic_stats(parts[["___COPS_NIC1___"]])
  n2 <- cops_parse_nic_stats(parts[["___COPS_NIC2___"]])
  if (length(n1) == 0 && length(n2) == 0) return(NULL)
  out <- list()
  for (nm in unique(c(names(n1), names(n2)))) {
    a <- if (!is.null(n1[[nm]])) n1[[nm]] else list()
    b <- if (!is.null(n2[[nm]])) n2[[nm]] else list()
    rx_b <- cops_or_num(b$rx_bytes, NA) - cops_or_num(a$rx_bytes, 0)
    tx_b <- cops_or_num(b$tx_bytes, NA) - cops_or_num(a$tx_bytes, 0)
    rx_p <- cops_or_num(b$rx_packets, NA) - cops_or_num(a$rx_packets, 0)
    tx_p <- cops_or_num(b$tx_packets, NA) - cops_or_num(a$tx_packets, 0)
    out[[nm]] <- list(
      rx_rate_mbps = if (is.finite(rx_b) && rx_b >= 0) (rx_b * 8) / 1e6 / interval else NA_real_,
      tx_rate_mbps = if (is.finite(tx_b) && tx_b >= 0) (tx_b * 8) / 1e6 / interval else NA_real_,
      rx_pps = if (is.finite(rx_p) && rx_p >= 0) rx_p / interval else NA_real_,
      tx_pps = if (is.finite(tx_p) && tx_p >= 0) tx_p / interval else NA_real_,
      rx_errors = cops_or_num(b$rx_errors, 0),
      tx_errors = cops_or_num(b$tx_errors, 0)
    )
  }
  out
}

#' Parse a combined CPU + NIC telemetry probe.
cops_telemetry_parse <- function(text, node = NULL, previous = NULL) {
  list(
    cpu = cops_telemetry_parse_cpu(text, node, if (!is.null(previous)) previous$cpu else NULL),
    nics = cops_telemetry_parse_nic(text)
  )
}

#' Split a telemetry probe output into named sections between fixed markers.
cops_telemetry_split_sections <- function(text, markers) {
  text <- trimws(text)
  out <- list()
  for (i in seq_along(markers)) {
    start <- regexpr(markers[i], text, fixed = TRUE)[1]
    if (start < 0) {
      out[[markers[i]]] <- ""
      next
    }
    from <- start + nchar(markers[i])
    next_m <- if (i < length(markers)) markers[i + 1L] else "$"
    if (next_m == "$") {
      to <- nchar(text)
    } else {
      p <- regexpr(next_m, substr(text, from, nchar(text)), fixed = TRUE)[1]
      if (p < 0) {
        to <- nchar(text)
      } else {
        to <- from + p - 2L
      }
    }
    out[[markers[i]]] <- trimws(substr(text, from, to))
  }
  out
}

#' Parse the aggregate + per-CPU lines of /proc/stat.
cops_parse_proc_stat <- function(txt) {
  out <- list(total = NULL, cpus = list())
  if (!nzchar(txt)) return(out)
  for (l in strsplit(txt, "\n", fixed = TRUE)[[1]]) {
    l <- trimws(l)
    if (!grepl("^cpu", l)) next
    f <- strsplit(l, "[[:space:]]+")[[1]]
    if (length(f) < 8) next
    vals <- suppressWarnings(as.numeric(f[2:11]))
    names(vals) <- c("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal", "guest", "guest_nice")
    vals[is.na(vals)] <- 0
    if (identical(f[1], "cpu")) {
      out$total <- vals
    } else {
      out$cpus[[f[1]]] <- vals
    }
  }
  out
}

#' Parse scaling_cur_freq output: id -> MHz.
cops_parse_cpu_freq <- function(txt) {
  out <- list()
  if (!nzchar(txt)) return(out)
  for (l in strsplit(txt, "\n", fixed = TRUE)[[1]]) {
    m <- regmatches(l, regexec("cpu([0-9]+).*scaling_cur_freq[^0-9]*([0-9]+)", l, perl = TRUE))[[1]]
    if (length(m) == 3) {
      id <- as.integer(m[2])
      khz <- as.numeric(m[3])
      out[[as.character(id)]] <- khz / 1000
    }
  }
  out
}

#' Parse CPU topology: logical id -> package, core, siblings, online.
cops_parse_cpu_topo <- function(txt) {
  out <- list(logical = list())
  if (!nzchar(txt)) return(out)
  for (l in strsplit(txt, "\n", fixed = TRUE)[[1]]) {
    l <- trimws(l)
    if (!nzchar(l)) next
    m <- regmatches(l, regexec("cpu([0-9]+).*core=([0-9-]+).*pkg=([0-9-]+).*sib=([^[:space:]]+).*online=([0-9]+)", l, perl = TRUE))[[1]]
    if (length(m) == 6) {
      id <- as.integer(m[2])
      out$logical[[as.character(id)]] <- list(
        id = id,
        core = as.integer(m[3]),
        pkg = as.integer(m[4]),
        siblings = m[5],
        online = as.logical(as.integer(m[6]))
      )
    }
  }
  out
}

#' Find a package-level temperature from BMC sensors.
cops_telemetry_cpu_package_temp <- function(node, package_id) {
  if (is.null(node) || is.null(node$bmc) || is.null(node$bmc$temperatures)) return(NA_real_)
  for (t in node$bmc$temperatures) {
    nm <- tolower(cops_or_empty(t$name, ""))
    if (nm == "") next
    if (grepl(paste0("cpu", package_id), nm, fixed = TRUE) ||
        grepl(paste0("package", package_id), nm, fixed = TRUE) ||
        grepl(paste0("cpu temp", package_id), nm, fixed = TRUE)) {
      if (is.finite(cops_or_num(t$value_c, NA_real_))) return(cops_or_num(t$value_c, NA_real_))
      return(cops_or_num(t$value, NA_real_))
    }
  }
  cops_or_num(node$bmc$cpu_temp_max_c, NA_real_)
}

#' Find a package-level power from BMC sensors.
cops_telemetry_cpu_package_power <- function(node, package_id) {
  if (is.null(node) || is.null(node$bmc)) return(NA_real_)
  p <- cops_or_num(node$bmc$power_w, NA_real_)
  if (is.finite(p) && !is.null(node$inventory$processors) &&
      length(node$inventory$processors) > 0) {
    # We do not have per-package power, so divide by socket count.
    p <- p / length(node$inventory$processors)
  }
  p
}

#' Carry forward telemetry history when a new sample arrives.
cops_telemetry_history <- function(history, old, new, kind) {
  if (is.null(history)) {
    history <- list()
  }
  # Preserve known sub-lists by name; default empty vectors for new fields.
  for (nm in c("package_util_pct", "package_freq_mhz", "package_temp_c", "package_power_w")) {
    if (is.null(history[[nm]])) history[[nm]] <- c()
  }
  history
}
