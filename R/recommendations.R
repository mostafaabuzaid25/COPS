# =============================================================================
# recommendations.R — centralized, evidence-backed recommendation engine
#
# Generates actionable recommendations from the COPS snapshot.  Every
# recommendation is backed by an observed value; generic warnings are not
# invented.  The engine is intentionally conservative: each rule only fires
# when the required evidence is present in the cached data.
# =============================================================================

if (!exists("cops_safe_or", mode = "function")) {
  .utils_path <- "R/utils.R"
  if (!file.exists(.utils_path)) {
    .app_dir <- Sys.getenv("COPS_APP_DIR", "/opt/COPS")
    .utils_path <- file.path(.app_dir, "R", "utils.R")
  }
  source(.utils_path)
}

# ---------------------------------------------------------------------------
# Safe value extraction helpers (delegate to shared utils.R)
# ---------------------------------------------------------------------------

cops_rec_or <- function(x, default = NA_character_) cops_safe_or(x, default)
cops_rec_num <- function(x, default = NA_real_) cops_safe_num(x, default)

cops_rec_to_char <- function(x) {
  if (is.null(x)) return("")
  if (length(x) == 1 && is.atomic(x)) return(trimws(as.character(x)))
  paste(capture.output(print(x)), collapse = "; ")
}

# Best-effort ISO 8601 timestamp for a node.
cops_rec_ts <- function(node) {
  ts <- NA_character_
  candidates <- list(
    node$collected_at,
    node$bmc$collected_at,
    if (!is.null(node$sources)) node$sources$ipmi$collected_at else NULL,
    if (!is.null(node$sources)) node$sources$ssh$collected_at else NULL,
    if (!is.null(node$sources)) node$sources$slurm$collected_at else NULL
  )
  for (cand in candidates) {
    v <- cops_rec_or(cand, NA_character_)
    if (!is.na(v)) { ts <- v; break }
  }
  if (is.na(ts)) ts <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  ts
}

# Recommendation constructor.
cops_rec_make <- function(severity, category, hostname, finding,
                         evidence, recommendation, source, timestamp) {
  list(
    severity = severity,
    category = category,
    hostname = hostname,
    finding = finding,
    evidence = evidence,
    recommendation = recommendation,
    source = source,
    timestamp = timestamp
  )
}

# ---------------------------------------------------------------------------
# Individual recommendation rules (all snapshot-only, no collection)
# ---------------------------------------------------------------------------

cops_rec_power_off <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    pwr <- tolower(cops_rec_or(node$power, ""))
    if (pwr == "" && !is.null(node$bmc) && !is.null(node$bmc$power_state)) {
      pwr <- tolower(cops_rec_or(node$bmc$power_state, ""))
    }
    if (identical(pwr, "off")) {
      out[[length(out) + 1L]] <- cops_rec_make(
        severity = "CRITICAL",
        category = "power",
        hostname = nm,
        finding = "Node is powered off",
        evidence = sprintf("power=%s", cops_rec_or(node$power, cops_rec_or(node$bmc$power_state, "off"))),
        recommendation = "Verify intended power state; if unexpected, check BMC, PDU, and power cables.",
        source = if (!is.null(node$bmc$power_state)) "bmc" else "ssh",
        timestamp = cops_rec_ts(node)
      )
    }
  }
  out
}

cops_rec_ssh_unreachable_power_on <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    ssh <- tolower(cops_rec_or(node$ssh_status, ""))
    if (ssh == "") {
      ssh <- tolower(cops_rec_or(if (!is.null(node$ssh)) node$ssh$status else NULL, ""))
    }
    if (!identical(ssh, "unreachable")) next

    pwr <- tolower(cops_rec_or(node$power, ""))
    if (pwr == "" && !is.null(node$bmc) && !is.null(node$bmc$power_state)) {
      pwr <- tolower(cops_rec_or(node$bmc$power_state, ""))
    }
    if (!identical(pwr, "on")) next

    out[[length(out) + 1L]] <- cops_rec_make(
      severity = "CRITICAL",
      category = "network",
      hostname = nm,
      finding = "SSH unreachable while node reports power on",
      evidence = sprintf("power=%s ssh_status=%s", cops_rec_or(node$power, cops_rec_or(node$bmc$power_state, "on")), cops_rec_or(node$ssh_status, "unreachable")),
      recommendation = "Check network connectivity, host OS health, and firewall rules; consider a BMC console or power cycle if safe.",
      source = "ssh",
      timestamp = cops_rec_ts(node)
    )
  }
  out
}

cops_rec_filesystem_high <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    fs <- node$filesystems
    if (is.null(fs) || length(fs) == 0) next
    for (f in fs) {
      pct <- cops_rec_num(gsub("%", "", cops_rec_or(f$percent, "0")), 0)
      if (is.finite(pct) && pct > 90) {
        out[[length(out) + 1L]] <- cops_rec_make(
          severity = "HIGH",
          category = "storage",
          hostname = nm,
          finding = sprintf("Filesystem usage above 90%% on %s", cops_rec_or(f$mount, "unknown")),
          evidence = sprintf("mount=%s size=%s used=%s avail=%s percent=%s%%",
                              cops_rec_or(f$mount, ""), cops_rec_or(f$size, ""),
                              cops_rec_or(f$used, ""), cops_rec_or(f$avail, ""),
                              cops_rec_or(f$percent, "")),
          recommendation = "Free space or expand the filesystem; investigate large consumers.",
          source = "ssh",
          timestamp = cops_rec_ts(node)
        )
      }
    }
  }
  out
}

cops_rec_temperature_high <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]

    # CPU temperature — prefer BMC aggregate, fall back to per-socket max
    cpu_temp <- NA_real_
    if (!is.null(node$bmc) && !is.null(node$bmc$cpu_temp_max_c)) {
      cpu_temp <- cops_rec_num(node$bmc$cpu_temp_max_c, NA_real_)
    }
    if (is.na(cpu_temp) && !is.null(node$bmc$temperatures)) {
      vals <- unlist(lapply(node$bmc$temperatures, function(t) cops_rec_num(t$value_c, NA_real_)))
      vals <- vals[is.finite(vals)]
      if (length(vals) > 0) cpu_temp <- max(vals)
    }
    if (is.finite(cpu_temp) && cpu_temp > 90) {
      out[[length(out) + 1L]] <- cops_rec_make(
        severity = "HIGH",
        category = "thermal",
        hostname = nm,
        finding = sprintf("CPU temperature %.1f C exceeds 90 C", cpu_temp),
        evidence = sprintf("cpu_temp_max_c=%.1f C", cpu_temp),
        recommendation = "Inspect cooling, inlet airflow, and fan health; consider workload throttling or maintenance.",
        source = "bmc",
        timestamp = cops_rec_ts(node)
      )
    }

    # GPU temperature
    if (isTRUE(node$has_gpu) && !is.null(node$gpu) && length(node$gpu$devices) > 0) {
      for (i in seq_along(node$gpu$devices)) {
        g <- node$gpu$devices[[i]]
        t <- cops_rec_num(g$temperature_c, NA_real_)
        if (is.finite(t) && t > 90) {
          out[[length(out) + 1L]] <- cops_rec_make(
            severity = "HIGH",
            category = "thermal",
            hostname = nm,
            finding = sprintf("GPU %s temperature %.1f C exceeds 90 C",
                              cops_rec_or(g$index, as.character(i)), t),
            evidence = sprintf("gpu_index=%s temperature_c=%.1f C model=%s",
                                cops_rec_or(g$index, as.character(i)), t,
                                cops_rec_or(g$name, "")),
            recommendation = "Inspect GPU cooling and workload; verify fan/ducting if clustered.",
            source = "ssh",
            timestamp = cops_rec_ts(node)
          )
        }
      }
    }
  }
  out
}

cops_rec_bmc_unreachable_ssh_ok <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    ssh <- tolower(cops_rec_or(node$ssh_status, ""))
    if (ssh == "") ssh <- tolower(cops_rec_or(if (!is.null(node$ssh)) node$ssh$status else NULL, ""))
    if (!identical(ssh, "reachable")) next

    bmc_status <- ""
    if (!is.null(node$bmc) && !is.null(node$bmc$status)) {
      bmc_status <- tolower(cops_rec_or(node$bmc$status, ""))
    }
    # Also accept IPMI source reporting missing/failed as BMC unreachable.
    ipmi_state <- ""
    if (!is.null(node$sources) && !is.null(node$sources$ipmi) && !is.null(node$sources$ipmi$state)) {
      ipmi_state <- tolower(cops_rec_or(node$sources$ipmi$state, ""))
    }
    if (identical(bmc_status, "bmc_unreachable") || identical(ipmi_state, "failed") || identical(ipmi_state, "missing")) {
      out[[length(out) + 1L]] <- cops_rec_make(
        severity = if (identical(bmc_status, "bmc_unreachable")) "HIGH" else "MEDIUM",
        category = "BMC",
        hostname = nm,
        finding = "BMC unreachable while SSH works",
        evidence = sprintf("ssh_status=%s bmc.status=%s ipmi.state=%s bmc_ip=%s",
                            cops_rec_or(node$ssh_status, cops_rec_or(node$ssh$status, "")),
                            cops_rec_or(node$bmc$status, ""),
                            cops_rec_or(node$sources$ipmi$state, ""),
                            cops_rec_or(node$bmc_ip, "")),
        recommendation = "Check BMC network path, credentials, and BMC firmware; confirm dedicated / shared NIC configuration.",
        source = "bmc",
        timestamp = cops_rec_ts(node)
      )
    }
  }
  out
}

cops_rec_slurm_state_down_drain <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    if (is.null(node$slurm) || is.null(node$slurm$state)) next
    st <- toupper(cops_rec_or(node$slurm$state, ""))
    if (!grepl("DOWN|DRAIN|DRAINING", st)) next
    sev <- if (grepl("DOWN", st)) "HIGH" else "MEDIUM"
    out[[length(out) + 1L]] <- cops_rec_make(
      severity = sev,
      category = "Slurm",
      hostname = nm,
      finding = sprintf("Slurm state is %s", st),
      evidence = sprintf("slurm_state=%s reason=%s", st, cops_rec_or(node$slurm$reason, "none")),
      recommendation = "Review Slurm reason and node health; resume once the underlying issue is resolved.",
      source = "slurm",
      timestamp = cops_rec_ts(node)
    )
  }
  out
}

cops_rec_fan_not_ok <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    if (is.null(node$bmc)) next

    # First try structured fan list
    fans <- node$bmc$fans
    if (!is.null(fans) && length(fans) > 0) {
      for (f in fans) {
        rpm <- cops_rec_num(f$rpm, NA_real_)
        if (is.finite(rpm) && rpm <= 0) {
          out[[length(out) + 1L]] <- cops_rec_make(
            severity = "MEDIUM",
            category = "fan",
            hostname = nm,
            finding = sprintf("Fan %s reports zero or no RPM", cops_rec_or(f$name, "unknown")),
            evidence = sprintf("fan=%s rpm=%s", cops_rec_or(f$name, ""), cops_rec_or(f$rpm, "")),
            recommendation = "Inspect fan hardware, cabling, and BMC sensor thresholds; replace if failed.",
            source = "bmc",
            timestamp = cops_rec_ts(node)
          )
        }
      }
    }

    # Fall back to parsing SDR raw text for fan rows not ending in 'ok'.
    raw <- ""
    if (!is.null(node$bmc$sdr) && !is.null(node$bmc$sdr$raw)) {
      raw <- cops_rec_or(node$bmc$sdr$raw, "")
    } else if (!is.null(node$bmc$sensors) && !is.null(node$bmc$sensors$raw)) {
      raw <- cops_rec_or(node$bmc$sensors$raw, "")
    }
    if (!nzchar(raw)) next

    lines <- strsplit(raw, "\n", fixed = TRUE)[[1]]
    for (line in lines) {
      l <- trimws(line)
      if (!grepl("(?i)fan", l)) next
      parts <- strsplit(l, "|", fixed = TRUE)[[1]]
      if (length(parts) < 2) next
      status <- tolower(trimws(parts[length(parts)]))
      if (status != "" && !identical(status, "ok")) {
        fan_name <- trimws(parts[1])
        out[[length(out) + 1L]] <- cops_rec_make(
          severity = "MEDIUM",
          category = "fan",
          hostname = nm,
          finding = sprintf("Fan sensor '%s' is not OK", fan_name),
          evidence = sprintf("sdr_line=%s", l),
          recommendation = "Inspect fan hardware, cabling, and BMC sensor thresholds; replace if failed.",
          source = "bmc",
          timestamp = cops_rec_ts(node)
        )
      }
    }
  }
  out
}

cops_rec_missing_bmc_ip <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    bmc_ip <- cops_rec_or(node$bmc_ip, "")
    if (!nzchar(bmc_ip)) {
      out[[length(out) + 1L]] <- cops_rec_make(
        severity = "LOW",
        category = "BMC",
        hostname = nm,
        finding = "BMC IP is missing for node",
        evidence = "bmc_ip is empty or absent",
        recommendation = "Register the BMC IP in racks.csv or node configuration.",
        source = "config",
        timestamp = cops_rec_ts(node)
      )
    }
  }
  out
}

cops_rec_missing_serial_model <- function(data) {
  out <- list()
  if (is.null(data$nodes)) return(out)
  for (nm in names(data$nodes)) {
    node <- data$nodes[[nm]]
    hw <- if (!is.null(node$hardware)) node$hardware else list()
    inv <- if (!is.null(node$inventory) && !is.null(node$inventory$system)) node$inventory$system else list()

    serial <- cops_rec_or(hw$serial, cops_rec_or(inv$serial, ""))
    model <- cops_rec_or(hw$model, cops_rec_or(inv$product_name, ""))

    if (!nzchar(serial) || !nzchar(model)) {
      missing <- c(if (!nzchar(serial)) "serial" else NULL,
                   if (!nzchar(model)) "model" else NULL)
      out[[length(out) + 1L]] <- cops_rec_make(
        severity = "LOW",
        category = "data_quality",
        hostname = nm,
        finding = sprintf("Missing %s field(s)", paste(missing, collapse = "/")),
        evidence = sprintf("serial=%s model=%s", if (nzchar(serial)) serial else "MISSING", if (nzchar(model)) model else "MISSING"),
        recommendation = "Re-run SSH inventory collection or check DMI / FRU data source.",
        source = "inventory",
        timestamp = cops_rec_ts(node)
      )
    }
  }
  out
}

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

#' Build a list of recommendations from snapshot data.
#'
#' Each recommendation is a named list with:
#'   severity, category, hostname, finding, evidence, recommendation,
#'   source, timestamp.
cops_recommendations_build <- function(data) {
  if (is.null(data) || is.null(data$nodes)) return(list())

  recs <- c(
    cops_rec_power_off(data),
    cops_rec_ssh_unreachable_power_on(data),
    cops_rec_filesystem_high(data),
    cops_rec_temperature_high(data),
    cops_rec_bmc_unreachable_ssh_ok(data),
    cops_rec_slurm_state_down_drain(data),
    cops_rec_fan_not_ok(data),
    cops_rec_missing_bmc_ip(data),
    cops_rec_missing_serial_model(data)
  )

  # Sort by severity, then hostname.  Severity order is defined explicitly.
  sev_order <- c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL")
  if (length(recs) > 0) {
    sev <- sapply(recs, function(r) match(r$severity, sev_order))
    sev[is.na(sev)] <- length(sev_order) + 1L
    host <- sapply(recs, function(r) cops_rec_or(r$hostname, ""))
    ord <- order(sev, host, method = "radix")
    recs <- recs[ord]
  }
  recs
}

#' Convert recommendations to a plain data frame.
cops_recommendations_table <- function(recommendations) {
  if (length(recommendations) == 0) {
    return(data.frame(
      severity = character(0), category = character(0), hostname = character(0),
      finding = character(0), evidence = character(0), recommendation = character(0),
      source = character(0), timestamp = character(0),
      stringsAsFactors = FALSE
    ))
  }
  data.frame(
    severity = sapply(recommendations, function(r) cops_rec_or(r$severity, "")),
    category = sapply(recommendations, function(r) cops_rec_or(r$category, "")),
    hostname = sapply(recommendations, function(r) cops_rec_or(r$hostname, "")),
    finding = sapply(recommendations, function(r) cops_rec_or(r$finding, "")),
    evidence = sapply(recommendations, function(r) cops_rec_to_char(r$evidence)),
    recommendation = sapply(recommendations, function(r) cops_rec_or(r$recommendation, "")),
    source = sapply(recommendations, function(r) cops_rec_or(r$source, "")),
    timestamp = sapply(recommendations, function(r) cops_rec_or(r$timestamp, "")),
    stringsAsFactors = FALSE,
    check.names = FALSE
  )
}

# Simple HTML escaping.
cops_rec_escape <- function(x) {
  x <- as.character(x)
  x <- gsub("&", "&amp;", x, fixed = TRUE)
  x <- gsub("<", "&lt;", x, fixed = TRUE)
  x <- gsub(">", "&gt;", x, fixed = TRUE)
  x <- gsub('"', "&quot;", x, fixed = TRUE)
  x <- gsub("'", "&#39;", x, fixed = TRUE)
  x
}

#' Render recommendations as a single HTML string.
cops_recommendations_html <- function(recommendations) {
  df <- cops_recommendations_table(recommendations)
  if (nrow(df) == 0) {
    return("<p class='cops-report-empty'>No recommendations generated from current snapshot.</p>")
  }

  sev_colors <- c(
    CRITICAL = "#f85149",
    HIGH = "#f0883e",
    MEDIUM = "#d29922",
    LOW = "#79c0ff",
    INFORMATIONAL = "#8b949e"
  )

  rows <- character(nrow(df))
  for (i in seq_len(nrow(df))) {
    sev <- df$severity[i]
    color <- if (sev %in% names(sev_colors)) sev_colors[[sev]] else "#8b949e"
    rows[i] <- sprintf(
      "<tr><td><span style='color:%s; font-weight:bold;'>%s</span></td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>",
      color,
      cops_rec_escape(sev),
      cops_rec_escape(df$category[i]),
      cops_rec_escape(df$hostname[i]),
      cops_rec_escape(df$finding[i]),
      cops_rec_escape(df$evidence[i]),
      cops_rec_escape(df$recommendation[i]),
      cops_rec_escape(df$source[i])
    )
  }

  paste0(
    "<table class='cops-report-table'><thead><tr>",
    "<th>Severity</th><th>Category</th><th>Hostname</th><th>Finding</th>",
    "<th>Evidence</th><th>Recommendation</th><th>Source</th>",
    "</tr></thead><tbody>",
    paste(rows, collapse = ""),
    "</tbody></table>"
  )
}
