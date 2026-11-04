# =============================================================================
# node_ui.R — clickable node drawer (project rules 17-21)
# =============================================================================
#
# Tabs keep the detail digestible rather than one giant page (rule 17).
# Every value shows its provenance and states plainly when it is unavailable.

#' Format a metric envelope (value/status/source/collected_at) for display.
#'
#' Returns a UI element, not a bare string, so unavailable and stale values can
#' be styled distinctly from real readings.
cops_metric_span <- function(m, unit = NULL, digits = 1, na_text = "no data") {
  if (is.null(m)) return(span(class = "cops-na", na_text))
  # Plain scalars (already-unwrapped values) are accepted for convenience.
  if (!is.list(m)) {
    return(span(class = "cops-value", cops_fmt_num(m, unit, digits)))
  }
  status <- if (is.null(m$status)) "unknown" else m$status
  if (identical(status, "ok")) {
    value <- m$value
    if (is.null(value)) return(span(class = "cops-na", na_text))
    unit_use <- if (!is.null(unit)) unit else m$unit
    # The API stores memory in MB; cops_fmt_num converts it to GB on display.
    if (identical(m$unit, "MB")) {
      unit_use <- "MB"
    }
    txt <- cops_fmt_num(value, unit_use, digits)
    return(span(class = "cops-value", txt))
  }
  label <- switch(status,
    "unsupported"           = "not supported",
    "not_collected"         = "not collected",
    "powered_off"           = "powered off",
    "bmc_unreachable"       = "hardware unavailable",
    "ssh_unreachable"       = "agent unreachable",
    "unreachable"           = "unreachable",
    "authentication_failed" = "agent auth failed",
    "host_key_error"        = "agent TLS error",
    "timeout"               = "timed out",
    "connection_refused"    = "agent refused",
    "network_unreachable"   = "network unreachable",
    "dns_failure"           = "DNS failure",
    "service_error"         = "agent error",
    "driver_error"          = "driver error",
    status)
  detail <- if (!is.null(m$detail)) m$detail else NULL
  span(class = "cops-na", title = detail, label)
}

cops_fmt_num <- function(value, unit = NULL, digits = 1) {
  if (is.null(value)) return("no data")
  # Accept a normalized metric envelope where a scalar is expected. Some
  # fields (for example average power) use this shape while related fields
  # are raw numbers; passing the list to as.character() creates a vector that
  # htmltools cannot render as one text node.
  if (is.list(value)) {
    if (is.null(value$value)) return("no data")
    if (is.null(unit) && !is.null(value$unit)) unit <- value$unit
    value <- value$value
  }
  if (length(value) == 0 || is.na(value[1])) return("no data")
  value <- value[1]
  if (is.numeric(value)) {
    # Memory is collected in MB; display it in GB for readability.
    if (!is.null(unit) && identical(unit, "MB")) {
      value <- value / 1024
      unit <- "GB"
      if (digits < 1) digits <- 1
    }
    # Show whole numbers without a trailing ".0" even when digits > 0.
    if (value == round(value)) {
      txt <- format(round(value), big.mark = ",")
    } else {
      txt <- formatC(value, format = "f", digits = digits, big.mark = ",")
    }
  } else {
    txt <- as.character(value)
  }
  if (!is.null(unit) && nzchar(unit)) {
    unit_txt <- switch(unit,
                       percent = "%",
                       C = " \u00b0C",
                       W = " W",
                       MB = " MB",
                       GB = " GB",
                       A = " A",
                       V = " V",
                       RPM = " RPM",
                       MHz = " MHz",
                       seconds = " s",
                       unit)
    txt <- paste0(txt, unit_txt)
  }
  txt
}

# Extract a numeric value without turning missing/error metric envelopes into
# zeroes.  The visual meters below are therefore only drawn for real readings.
# Delegates to cops_metric_finite() (utils.R) — the single interpretation of a
# metric envelope shared with rack power aggregation and the rack API.
cops_metric_value <- function(m) cops_metric_finite(m)

#' Normalize a metric envelope into a display contract: list(value, status,
#' label).  `status` is one of:
#'   "ok"         — a finite reading on fresh evidence;
#'   "stale"      — evidence exists but its collected_at/sampled_at stamp is
#'                  older than the freshness window (default: the OS record's
#'                  cops_source_max_age, so a metric ages with its source);
#'   "warming_up" — the collector is between samples (first /proc/stat read);
#'   "error"      — the collector reported a failure;
#'   "null"       — nothing was collected (missing/not_collected/not attempted).
#' A non-ok status never fabricates a value: renderers must show `label`
#' ("--" / "WARMUP" / "STALE" / "ERROR"), never a fake 0.
cops_metric_display <- function(entry, now = Sys.time(), stale_after = NULL) {
  out <- function(value = NULL, status = "null", label = "--") {
    list(value = value, status = status, label = label)
  }
  if (is.null(entry)) return(out())
  # Bare scalar convenience — an ok reading without provenance.
  if (!is.list(entry)) {
    v <- suppressWarnings(as.numeric(entry[1L]))
    if (!is.finite(v)) return(out())
    return(out(v, "ok", cops_fmt_num(v)))
  }
  status <- tolower(cops_or_dash(entry$status, "ok"))
  raw_v <- suppressWarnings(as.numeric(
    if (is.null(entry$value)) NA_real_ else entry$value[1L]))
  if (!length(raw_v)) raw_v <- NA_real_

  # Freshness: an "ok" reading whose evidence stamp exceeds the window is
  # stale, not current — the number survives for context but flagged.
  if (identical(status, "ok") || identical(status, "collected")) {
    stamp <- cops_or_dash(entry$sampled_at, cops_or_dash(entry$collected_at, ""))
    if (nzchar(stamp)) {
      if (is.null(stale_after)) {
        stale_after <- tryCatch(
          if (exists("cops_source_max_age", mode = "function"))
            cops_source_max_age("ssh") else 1200,
          error = function(e) 1200)
      }
      t <- suppressWarnings(as.POSIXct(stamp, tz = "UTC",
        tryFormats = c("%Y-%m-%dT%H:%M:%OSZ", "%Y-%m-%dT%H:%M:%SZ",
                       "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%S")))
      age <- if (is.na(t)) NA_real_ else as.numeric(
        difftime(as.POSIXct(now, tz = "UTC"), t, units = "secs"))
      if (is.finite(age) && is.finite(stale_after) && stale_after > 0 &&
          age > stale_after) {
        status <- "stale"
      }
    }
  }

  if (status %in% c("warming_up", "warmup")) {
    return(out(NULL, "warming_up", "WARMUP"))
  }
  if (status %in% c("error", "failed", "service_error", "backend_failure")) {
    return(out(NULL, "error", "ERROR"))
  }
  if (identical(status, "stale")) {
    return(out(if (is.finite(raw_v)) raw_v else NULL, "stale", "STALE"))
  }
  if (status %in% c("ok", "collected")) {
    if (!is.finite(raw_v)) return(out())
    return(out(raw_v, "ok", cops_fmt_num(raw_v, entry$unit)))
  }
  out(NULL, "null", "--")
}

#' Bounded progress meter honoring cops_metric_display() — non-ok statuses
#' render the status label, never a zero-filled bar.
cops_metric_progress <- function(entry, max_value = 100, unit = "percent",
                                 mode = "cpu", digits = 1) {
  d <- cops_metric_display(entry)
  if (!identical(d$status, "ok")) {
    return(span(class = "cops-ds-na", d$label))
  }
  cops_ds_progress(d$value, max_value = max_value, unit = unit, mode = mode,
                   digits = digits)
}

# Horizontal meter for bounded quantities.  Text remains visible so the
# interface never relies on colour or bar length alone.
cops_progress_metric <- function(m, unit = "percent", max_value = 100,
                                digits = 1, palette = "load") {
  value <- cops_metric_value(m)
  if (!is.finite(value)) return(cops_metric_span(m, unit, digits))
  pct <- max(0, min(100, value / max_value * 100))
  tone <- if (identical(palette, "activity")) "activity" else if (pct >= 90) {
    "bad"
  } else if (pct >= 75) "warn" else "good"
  fill_style <- sprintf("width: %.1f%%;", pct)
  fill_style <- paste0(fill_style, cops_progress_fill_style(pct / 100))
  div(class = "cops-meter",
    div(class = "cops-meter-head",
      span(class = "cops-meter-value", cops_fmt_num(value, unit, digits)),
      span(class = "cops-meter-scale", sprintf("of %s", cops_fmt_num(max_value, unit, 0)))),
    div(class = "cops-meter-track", role = "progressbar",
        `aria-valuenow` = round(value, digits), `aria-valuemin` = 0,
        `aria-valuemax` = max_value,
      div(class = paste("cops-meter-fill", paste0("cops-meter-", tone)),
          style = fill_style)))
}

cops_reading_kind <- function(value, warn, bad) {
  if (!is.finite(value)) return("muted")
  if (value >= bad) "bad" else if (value >= warn) "warn" else "good"
}

cops_progress_pair <- function(value, total, unit = NULL, digits = 0,
                              palette = "load") {
  value_n <- suppressWarnings(as.numeric(value)[1])
  total_n <- suppressWarnings(as.numeric(total)[1])
  if (!is.finite(value_n) || !is.finite(total_n) || total_n <= 0)
    return(span(class = "cops-na", "not available"))
  cops_progress_metric(value_n, unit = unit, max_value = total_n,
                      digits = digits, palette = palette)
}

cops_slurm_duration_seconds <- function(x) {
  value <- trimws(cops_or_dash(x, ""))
  if (!nzchar(value) || value %in% c("UNLIMITED", "INVALID", "N/A")) return(NA_real_)
  days <- 0
  if (grepl("-", value, fixed = TRUE)) {
    pieces <- strsplit(value, "-", fixed = TRUE)[[1]]
    days <- suppressWarnings(as.numeric(pieces[1]))
    value <- pieces[length(pieces)]
  }
  fields <- suppressWarnings(as.numeric(strsplit(value, ":", fixed = TRUE)[[1]]))
  if (!length(fields) || any(!is.finite(fields)) || !is.finite(days)) return(NA_real_)
  hms <- switch(as.character(length(fields)),
    "3" = fields[1] * 3600 + fields[2] * 60 + fields[3],
    "2" = fields[1] * 60 + fields[2], fields[1])
  days * 86400 + hms
}

cops_job_runtime_meter <- function(runtime, time_limit = NULL, time_left = NULL,
                                  fallback_hours = as.numeric(Sys.getenv("COPS_JOB_RUNTIME_LIMIT_HOURS", "48"))) {
  elapsed <- cops_slurm_duration_seconds(runtime)
  reserved_s <- cops_slurm_duration_seconds(time_limit)
  dynamic_limit <- is.finite(reserved_s) && reserved_s > 0
  if (!is.finite(fallback_hours) || fallback_hours <= 0) fallback_hours <- 48
  limit_hours <- if (dynamic_limit) reserved_s / 3600 else fallback_hours
  if (!is.finite(elapsed)) return(cops_or_dash(runtime))
  limit_s <- limit_hours * 3600
  pct <- elapsed / limit_s * 100
  tone <- if (pct >= 100) "bad" else if (pct >= 80) "warn" else "activity"
  div(class = "cops-job-runtime",
    div(class = "cops-job-runtime-text",
      span(cops_or_dash(runtime)),
      if (pct >= 100) cops_pill(sprintf("OVER %s", if (dynamic_limit) cops_or_dash(time_limit) else sprintf("%dH", round(limit_hours))), "bad")
      else span(class = "cops-muted", sprintf("%d%% of %s%s", round(pct),
        if (dynamic_limit) cops_or_dash(time_limit) else sprintf("%dh", round(limit_hours)),
        if (dynamic_limit) " reserved" else " default"))),
    div(class = "cops-meter-track", role = "progressbar",
        `aria-valuenow` = round(elapsed / 3600, 1), `aria-valuemin` = 0,
        `aria-valuemax` = limit_hours,
      div(class = paste("cops-meter-fill", paste0("cops-meter-", tone)),
          style = sprintf("width: %.1f%%", max(1, min(100, pct))))))
}

#' Vectorized runtime meter HTML for the jobs table.
#'
#' Produces the same markup as `as.character(cops_job_runtime_meter(...))` per
#' row without building an htmltools tag tree per job.
cops_job_runtime_meter_html <- function(runtime, time_limit, time_left = NULL,
                                        fallback_hours = as.numeric(Sys.getenv("COPS_JOB_RUNTIME_LIMIT_HOURS", "48"))) {
  if (!is.finite(fallback_hours) || fallback_hours <= 0) fallback_hours <- 48
  n <- length(runtime)
  if (is.null(time_limit)) time_limit <- rep("", n)
  elapsed <- vapply(seq_len(n), function(i) cops_slurm_duration_seconds(runtime[[i]]), numeric(1))
  reserved_s <- vapply(seq_len(n), function(i) cops_slurm_duration_seconds(time_limit[[i]]), numeric(1))
  dynamic_limit <- is.finite(reserved_s) & reserved_s > 0
  limit_hours <- ifelse(dynamic_limit, reserved_s / 3600, fallback_hours)
  pct <- elapsed / (limit_hours * 3600) * 100
  tone <- ifelse(pct >= 100, "bad", ifelse(pct >= 80, "warn", "activity"))
  esc <- function(v) htmltools::htmlEscape(as.character(v))
  runtime_disp <- vapply(seq_len(n), function(i) cops_or_dash(runtime[[i]]), character(1))
  limit_disp <- vapply(seq_len(n), function(i) cops_or_dash(time_limit[[i]]), character(1))
  lim_text <- ifelse(dynamic_limit, limit_disp, sprintf("%dh", round(limit_hours)))
  inner <- ifelse(
    pct >= 100,
    paste0('<span class="cops-pill cops-pill-bad">OVER ',
           esc(ifelse(dynamic_limit, limit_disp, sprintf("%dH", round(limit_hours)))), '</span>'),
    paste0('<span class="cops-muted">', sprintf("%d%% of ", round(pct)), esc(lim_text),
           ifelse(dynamic_limit, " reserved", " default"), '</span>'))
  width <- sprintf("%.1f", pmax(1, pmin(100, pct)))
  meter <- paste0(
    '<div class="cops-job-runtime">\n  <div class="cops-job-runtime-text">\n    <span>', esc(runtime_disp),
    '</span>\n    ', inner, '\n  </div>\n  <div class="cops-meter-track" role="progressbar" aria-valuenow="',
    as.character(round(elapsed / 3600, 1)), '" aria-valuemin="0" aria-valuemax="', as.character(limit_hours),
    '">\n    <div class="cops-meter-fill cops-meter-', tone, '" style="width: ', width, '%"></div>\n  </div>\n</div>')
  ifelse(is.finite(elapsed), meter, as.character(runtime_disp))
}

cops_fmt_age <- function(seconds) {
  if (is.null(seconds) || !is.numeric(seconds)) return("?")
  if (seconds < 60) return(sprintf("%ds ago", round(seconds)))
  mins <- floor(seconds / 60); secs <- round(seconds %% 60)
  if (mins < 60) return(sprintf("%dm %02ds ago", mins, secs))
  sprintf("%dh %02dm ago", floor(mins / 60), mins %% 60)
}

#' Two-column definition row.
cops_kv <- function(label, value) {
  div(class = "cops-kv",
    div(class = "cops-kv-key", label),
    div(class = "cops-kv-val", value))
}

#' Two-column control row for the node drawer action sections.
#' Pairs a fixed-width label with a value/input in the second column.
cops_control_row <- function(label, value) {
  div(class = "cops-control-row",
    div(class = "cops-control-label", label),
    div(class = "cops-control-value", value))
}

#' Wrap a set of action buttons so they start at the second column.
cops_control_actions <- function(...) {
  div(class = "cops-control-actions",
    div(class = "cops-action-row", ...))
}

# cops_action_button lives in R/ui_components.R (design-system helpers) so
# every surface — and lightweight unit fixtures — share one definition.

cops_section <- function(title, ...) {
  div(class = "cops-section", div(class = "cops-section-title", title), ...)
}

#' Status pill with text (never colour alone).
cops_pill <- function(text, kind = "neutral", color = NULL, ...) {
  style <- if (is.null(color)) "" else sprintf("background:%s;border-color:%s;color:#fff;", color, color)
  span(class = paste0("cops-pill cops-pill-", kind),
       style = if (nzchar(style)) style else NULL,
       ...,
       text)
}

#' Vectorized pill HTML for large table cells.
#'
#' Produces the same markup as `as.character(cops_pill(text, kind))` for
#' unstyled pills without building an htmltools tag object per cell —
#' important when rendering thousands of DT cells.
cops_pill_html <- function(text, kind = "neutral") {
  kind <- ifelse(is.na(kind) | !nzchar(kind), "neutral", as.character(kind))
  paste0('<span class="cops-pill cops-pill-', kind, '">',
         htmltools::htmlEscape(as.character(text)), '</span>')
}

COPS_STATUS_KIND <- c(
  "ok" = "good", "collected" = "good", "COLLECTED" = "good",
  "reachable" = "good", "REACHABLE" = "good", "HEALTHY" = "good",
  "WARNING" = "warn",
  "DRAIN" = "warn", "DRAINING" = "warn", "DRAINED" = "warn",
  "CRITICAL" = "bad", "DOWN" = "bad", "FAIL" = "bad",
  "MIXED" = "good", "ALLOCATED" = "good", "IDLE" = "good",
  "OFF" = "muted",
  "unsupported" = "muted", "not_collected" = "muted",
  "powered_off" = "muted",
  "not_attempted_powered_off" = "muted",
  "not_attempted_power_unknown" = "muted",
  "bmc_unreachable" = "warn",
  "ssh_unreachable" = "warn", "timeout" = "warn",
  "authentication_failed" = "warn")

cops_status_kind_vec <- function(status) {
  s <- as.character(status)
  out <- unname(COPS_STATUS_KIND[s])
  out[is.na(s) | !nzchar(s)] <- "muted"
  out[is.na(out)] <- "bad"
  out
}

cops_status_kind <- function(status) {
  if (is.null(status) || length(status) == 0 || is.na(status)) return("muted")
  cops_status_kind_vec(as.character(status)[1L])
}

#' Compact source status used by the inventory table.
cops_inventory_status <- function(source) {
  if (is.null(source) || !is.list(source)) return(list(label = "MISSING", kind = "muted"))
  status <- cops_or_dash(source$status, cops_or_dash(source$state, "missing"))
  if (!is.null(source$power_state)) {
    power <- tolower(cops_or_dash(source$power_state, "unknown"))
    status <- switch(power, on = "POWER ON", off = "POWER OFF",
                     bmc_unreachable = "BMC UNREACHABLE", "POWER UNKNOWN")
  } else {
    status <- cops_display_label(gsub("_", " ", status))
  }
  list(label = status, kind = cops_status_kind(tolower(cops_or_dash(source$status, source$state))))
}

# --- tab: Overview ----------------------------------------------------------

cops_tab_overview <- function(node, agent_detail = NULL) {
  slurm <- if (is.null(node$slurm)) list() else node$slurm
  gpu <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  hw <- if (is.null(node$hardware)) list() else node$hardware
  os <- if (is.null(node$os)) list() else node$os
  power_cap <- cops_bmc_power_cap(bmc)
  sources <- if (is.null(node$sources)) list(ipmi = list(state = "missing"), ssh = list(state = "missing"), slurm = list(state = "missing")) else node$sources
  loc <- if (is.null(node$location) || is.null(node$location$rack)) {
    "not placed"
  } else sprintf("%s / U%s", node$location$rack, node$location$rack_unit)

  slurm_applicable <- cops_slurm_applicable(node) &&
    !(cops_profile_normalize(
        cops_or_dash(agent_detail$asset$profile, "")) %in%
        c("storage", "management"))

  has_gpu <- isTRUE(node$has_gpu) && isTRUE(!is.null(gpu$status) && identical(gpu$status, "ok"))

  # Per-group provenance: OS/hardware/GPU telemetry arrives over the node
  # agent (ssh source), power/thermal over the OOB BMC path (ipmi
  # source).  Stamps carry the collector's own timestamps — a missing
  # read is "not collected", never implied fresh.
  src_state <- function(key) cops_or_dash(sources[[key]]$state, "")
  src_at <- function(key) cops_or_dash(sources[[key]]$collected_at, "")
  agent_stamp <- cops_source_stamp("Agent", src_at("ssh"),
    stale = identical(src_state("ssh"), "stale"))
  bmc_stamp <- cops_source_stamp("BMC \u00b7 OOB", src_at("ipmi"),
    stale = identical(src_state("ipmi"), "stale"))

  gpu_card <- if (has_gpu) {
    cops_ds_card(title = "GPU", stamp = agent_stamp, compact = TRUE,
      cops_ds_dl(
        cops_ds_kv("GPU count", cops_ds_default(gpu$count)),
        cops_ds_kv("GPU model", cops_ds_default(gpu$model)),
        cops_ds_kv("Utilization",
          cops_ds_progress(cops_metric_value(gpu$utilization_pct), max_value = 100, unit = "percent", mode = "gpu")),
        cops_ds_kv("Temperature (max)",
          cops_ds_progress(suppressWarnings(as.numeric(gpu$temperature_max_c)[1]),
                          max_value = 100, unit = "C", mode = "temperature")),
        cops_ds_kv("Power (total)",
          cops_ds_progress(cops_metric_value(gpu$power_total_w), max_value = 5000, unit = "W", mode = "power"))
      )
    )
  } else NULL

  identity_card <- cops_ds_card(title = "Identity & Hardware", stamp = agent_stamp, compact = TRUE,
    cops_ds_dl(
      cops_ds_kv("Node", node$node),
      cops_ds_kv("Rack / RU", loc),
      if (isTRUE(slurm_applicable)) cops_ds_kv("Cluster", cops_or_dash(node$cluster)) else NULL,
      cops_ds_kv("Profile", cops_or_dash(node$profile %||% node$type)),
      if (!is.null(node$profile_source) && nzchar(node$profile_source))
        cops_ds_kv("Profile source", cops_or_dash(node$profile_source)) else NULL,
      if (!is.null(node$type_conflict))
        cops_ds_kv("Profile conflict", span(class = "cops-ds-text-warn", node$type_conflict)) else NULL,
      if (!is.null(os$name) && nzchar(os$name)) {
        os_label <- if (!is.null(os$version) && nzchar(os$version)) paste(os$name, os$version) else os$name
        cops_ds_kv("OS", os_label)
      } else NULL,
      cops_ds_kv("Kernel", cops_or_dash(hw$kernel, "unknown")),
      cops_ds_kv("Manufacturer", cops_ds_default(hw$manufacturer)),
      cops_ds_kv("Model", cops_ds_default(hw$model)),
      cops_ds_kv("Serial", cops_ds_default(hw$serial)),
      cops_ds_kv("BIOS version", cops_ds_default(hw$bios_version))
    )
  )

  utilization_card <- cops_ds_card(title = "Utilization", stamp = agent_stamp, compact = TRUE,
    cops_ds_dl(
      cops_ds_kv("CPU usage",
        cops_metric_progress(os$cpu_pct, max_value = 100, unit = "percent", mode = "cpu")),
      cops_ds_kv("Memory usage",
        cops_metric_progress(os$memory_pct, max_value = 100, unit = "percent", mode = "memory")),
      cops_ds_kv("Total RAM", cops_metric_span(os$memory_total_mb, digits = 0)),
      cops_ds_kv("Available RAM", cops_metric_span(os$memory_available_mb, digits = 0)),
      cops_ds_kv("CPU cores", cops_metric_span(os$ncpu, digits = 0)),
      cops_ds_kv("Load (1m)", cops_metric_span(os$load_1, digits = 2)),
      cops_ds_kv("Load (5m)", cops_metric_span(os$load_5, digits = 2)),
      cops_ds_kv("Load (15m)", cops_metric_span(os$load_15, digits = 2)),
      cops_ds_kv("Uptime", if (!is.null(os$uptime_s) && !is.null(os$uptime_s$value))
        cops_fmt_uptime(os$uptime_s$value) else "\u2014"),
      if (isTRUE(slurm_applicable)) cops_ds_kv("CPU allocated", sprintf("%s / %s",
        cops_or_dash(slurm$cpu_allocated), cops_or_dash(slurm$cpu_total))) else NULL
    )
  )

  power_max <- if (is.finite(power_cap) && power_cap > 0) power_cap else COPS_SCALE_MAX$power
  power_card <- cops_ds_card(title = "Power", stamp = bmc_stamp, compact = TRUE,
    cops_ds_dl(
      cops_ds_kv("Server power",
        cops_ds_progress(cops_metric_value(bmc$power_w), max_value = power_max, unit = "W", mode = "power")),
      cops_ds_kv("Power state", cops_or_dash(bmc$power_state))
    )
  )

  thermal_card <- cops_ds_card(title = "Thermal", stamp = bmc_stamp, compact = TRUE,
    cops_ds_dl(
      cops_ds_kv("Inlet temperature",
        cops_ds_progress(cops_metric_value(bmc$inlet_temp_c), max_value = 50, unit = "C", mode = "temperature")),
      cops_ds_kv("CPU temp (max)",
        cops_ds_progress(cops_metric_value(bmc$cpu_temp_max_c), max_value = 100, unit = "C", mode = "temperature"))
    )
  )

  # The drawer header carries the status strip (health, power, Slurm,
  # agent, BMC, jobs) — repeating it as cards would state the same facts
  # twice.  Provenance rides on each card header instead.
  tagList(
    div(class = "cops-ds-drawer-body",
      cops_ds_grid(cols = 2, identity_card, utilization_card),
      if (!is.null(gpu_card)) cops_ds_grid(cols = 1, gpu_card) else NULL,
      cops_ds_grid(cols = 2, power_card, thermal_card)
    )
  )
}

# --- tab: Slurm -------------------------------------------------------------

#' Cluster summary tab for head/controller-profile agents — queries the
#' node's own agent for scheduler-wide state (name, version, job-state
#' rollup, node/partition counts) instead of per-node drain state.
cops_tab_cluster_summary <- function(node, detail = NULL) {
  asset <- detail$asset %||% NULL
  if (is.null(asset)) {
    return(div(class = "cops-ds-empty",
               "No agent registered for this node."))
  }
  tls <- cops_agent_tls(asset)
  get <- function(path) {
    url <- cops_agent_url(asset, path)
    if (is.null(url)) return(NULL)
    res <- tryCatch(cops_curl_get_json(
      url, ca = tls$ca, cert = tls$cert, key = tls$key),
      error = function(e) NULL)
    # cops_curl_get_json already unwraps the {ok,data} envelope into
    # res$output — a second $data unwrap would always yield NULL.
    if (!isTRUE(res$ok)) NULL else res$output
  }
  cname <- get("/api/v1/slurm/cluster_name")
  health <- get("/api/v1/slurm/health")
  jobs <- get("/api/v1/slurm/jobs")
  nodes <- get("/api/v1/slurm/nodes")
  parts <- get("/api/v1/slurm/partitions")
  if (is.null(health) && is.null(cname)) {
    return(div(class = "cops-ds-empty",
               "Cluster summary unavailable — agent did not answer slurm endpoints."))
  }
  job_states <- jobs$jobs %||% jobs %||% list()
  if (is.data.frame(job_states)) job_states <- split(job_states, seq_len(nrow(job_states)))
  state_of <- function(j) tolower(cops_or_dash(j$state %||% j$job_state, ""))
  counts <- table(vapply(job_states, state_of, character(1)))
  node_rows <- nodes$nodes %||% nodes %||% list()
  if (is.data.frame(node_rows)) node_rows <- split(node_rows, seq_len(nrow(node_rows)))
  part_rows <- parts$partitions %||% parts %||% list()
  if (is.data.frame(part_rows)) part_rows <- split(part_rows, seq_len(nrow(part_rows)))
  tagList(
    cops_ds_kpi_grid(
      cops_ds_kpi("Cluster", cops_or_dash(
        cname$cluster_name %||% cname$name %||% node$cluster, "—"),
        kind = "info"),
      cops_ds_kpi("Slurm", cops_or_dash(
        health$version %||% health$slurm_version %||% health$status),
        kind = cops_ds_state_kind(tolower(cops_or_dash(health$status, "")))),
      cops_ds_kpi("Nodes", length(node_rows), kind = "info"),
      cops_ds_kpi("Partitions", length(part_rows), kind = "info"),
      cops_ds_kpi("Jobs", length(job_states), kind = "info")),
    cops_ds_card(title = "Job states", compact = TRUE,
      if (length(counts)) {
        div(class = "cops-ds-flex-row",
            lapply(names(counts), function(s)
              cops_ds_pill(sprintf("%s: %d", toupper(s), counts[[s]]),
                           cops_ds_state_kind(s))))
      } else span(class = "cops-muted", "No jobs reported.")),
    cops_ds_card(title = "Partitions", compact = TRUE,
      if (length(part_rows)) {
        tagList(lapply(part_rows, function(p) {
          nm <- cops_or_dash(p$name %||% p$partition, "?")
          st <- cops_or_dash(p$state %||% p$availability, "")
          div(class = "cops-ds-flex-row",
              tags$code(nm), cops_ds_pill_state(st))
        }))
      } else span(class = "cops-muted", "No partitions reported.")))
}

cops_tab_slurm <- function(node) {
  slurm <- node$slurm
  if (!identical(slurm$status, "ok")) {
    return(cops_ds_empty(
               sprintf("Slurm data unavailable (%s)", cops_or_dash(slurm$status))))
  }
  flags <- if (length(slurm$state_flags) > 0)
    paste(unlist(slurm$state_flags), collapse = ", ") else "\u2014"

  tagList(
    cops_section("Scheduler state",
      cops_kv("State", cops_pill(cops_slurm_abbreviate(cops_slurm_lookup(slurm$state)),
                               cops_status_kind(slurm$state))),
      cops_kv("Base state", cops_pill(cops_slurm_abbreviate(slurm$state_base),
                                     cops_status_kind(slurm$state_base))),
      cops_kv("Flags", if (length(slurm$state_flags) > 0)
        tagList(lapply(unlist(slurm$state_flags), function(x) cops_pill(x, "neutral"))) else NULL),
      cops_kv("Reason", cops_or_dash(slurm$reason)),
      if (!is.null(slurm$reason_set_by))
        cops_kv("Reason set by", sprintf("%s at %s", slurm$reason_set_by,
                                        cops_or_dash(slurm$reason_set_at)))
      else NULL,
      if (!is.null(slurm$safe_for_maintenance))
        cops_kv("Maintenance", if (isTRUE(slurm$safe_for_maintenance))
          cops_pill("DRAIN \u2014 SAFE FOR MAINTENANCE", "good")
          else cops_pill("DRAINING \u2014 jobs still running", "warn"))
      else NULL,
      cops_kv("Partitions", if (length(slurm$partitions) > 0)
        tagList(lapply(unlist(slurm$partitions), function(x) cops_pill(x, "neutral"))) else NULL)
    ),
    cops_section("Resources",
      cops_kv("CPU allocated", cops_progress_pair(slurm$cpu_allocated, slurm$cpu_total)),
      cops_kv("CPU load", cops_or_dash(slurm$cpu_load)),
      cops_kv("Memory allocated", cops_progress_pair(slurm$memory_allocated_mb,
        slurm$memory_total_mb, unit = "MB", digits = 0)),
      cops_kv("Memory free (node)", cops_fmt_num(slurm$memory_free_mb, "MB", 1)),
      cops_kv("GRES", cops_or_dash(slurm$gres)),
      cops_kv("GPUs allocated", if (is.null(slurm$gpu_total))
        span(class = "cops-na", "no GPUs on this node")
        else cops_progress_pair(slurm$gpu_allocated, slurm$gpu_total))
    ),
    cops_section("Activity",
      cops_kv("Active jobs", cops_pill(sprintf("%s ACTIVE", cops_or_dash(slurm$active_jobs)),
                                      if (isTRUE(slurm$active_jobs > 0)) "neutral" else "muted")),
      cops_kv("Active users", if (length(slurm$users) > 0)
        paste(unlist(slurm$users), collapse = ", ") else "\u2014"),
      cops_kv("Slurm version", cops_or_dash(slurm$slurm_version)),
      cops_kv("Boot time", cops_or_dash(slurm$boot_time)),
      cops_kv("slurmd started", cops_or_dash(slurm$slurmd_start_time)),
      cops_kv("slurmd process", cops_metric_span(node$os$slurmd))
    )
  )
}

# --- tab: Jobs --------------------------------------------------------------

#' Jobs table for the selected node (rule 20). Job IDs are clickable (rule 21).
cops_jobs_table <- function(jobs) {
  if (is.null(jobs) || length(jobs) == 0) {
    return(cops_ds_empty("No running jobs on this node"))
  }
  rows <- lapply(jobs, function(j) {
    tags$tr(
      tags$td(tags$a(href = "#", class = "cops-joblink",
        onclick = sprintf("Shiny.setInputValue('job_click','%s',{priority:'event'}); return false;",
                          cops_js_string(cops_or_dash(j$job_id))),
        cops_or_dash(j$job_id))),
      tags$td(cops_pill(cops_or_dash(j$user), "neutral")),
      tags$td(cops_pill(cops_or_dash(j$account), "muted")),
      tags$td(class = "cops-jobname", title = cops_or_dash(j$name),
              cops_truncate(cops_or_dash(j$name), 40)),
      tags$td(cops_pill(cops_or_dash(j$state),
                       if (j$state %in% c("RUNNING", "COMPLETING")) "good" else "warn")),
      tags$td(cops_job_runtime_meter(j$runtime, j$time_limit, j$time_left)),
      tags$td(cops_or_dash(j$cpus)),
      tags$td(cops_pill(cops_or_dash(j$partition), "neutral")),
      tags$td(if (is.null(j$gres) || !nzchar(j$gres)) NULL else cops_pill(j$gres, "neutral"))
    )
  })
  tags$table(class = "cops-table",
    tags$thead(tags$tr(
      tags$th("Job ID"), tags$th("User"), tags$th("Account"), tags$th("Job Name"),
      tags$th("State"), tags$th("Runtime"), tags$th("CPUs"),
      tags$th("Partition"), tags$th("GRES"))),
    tags$tbody(rows))
}

cops_truncate <- function(text, width) {
  text <- as.character(text)
  if (nchar(text) <= width) return(text)
  paste0(substr(text, 1, width - 1), "\u2026")
}

cops_tab_jobs <- function(node) {
  jobs <- node$jobs
  summary_line <- if (length(jobs) > 0) {
    users <- unique(unlist(lapply(jobs, function(j) j$user)))
    sprintf("%d job%s from %d user%s", length(jobs),
            if (length(jobs) == 1) "" else "s",
            length(users), if (length(users) == 1) "" else "s")
  } else "No running jobs"
  tagList(
    cops_section(summary_line, cops_jobs_table(jobs))
  )
}

# --- tab: GPU ---------------------------------------------------------------
#' the track (not inside the fill), plus an optional status badge.
#'
#' This design ensures the value text is NEVER clipped regardless of fill
#' width: the text is a sibling of the fill, positioned absolutely on the
#' track.  The text uses a strong text-shadow for contrast against both the
#' colored fill and the dark track background.
cops_gpu_bar <- function(label, value, max_value = 100, unit = "percent",
                        digits = 0, palette = "load", badge = NULL,
                        badge_kind = "neutral") {
  if (!is.finite(value)) {
    return(div(class = "cops-gpu-metric",
      div(class = "cops-gpu-metric-head",
        span(class = "cops-gpu-metric-label", label),
        cops_pill("NO DATA", "muted")),
      div(class = "cops-gpu-bar-track cops-gpu-bar-empty",
        span(class = "cops-gpu-bar-text cops-gpu-bar-text-muted", "—"))))
  }
  pct <- max(0, min(100, value / max_value * 100))
  tone <- if (identical(palette, "activity")) "activity" else if (pct >= 90) {
    "bad"
  } else if (pct >= 75) "warn" else "good"
  val_text <- cops_fmt_num(value, unit, digits)
  max_text <- cops_fmt_num(max_value, unit, 0)
  fill_style <- sprintf("width: %.1f%%;", pct)
  fill_style <- paste0(fill_style, cops_progress_fill_style(pct / 100))
  div(class = "cops-gpu-metric",
    div(class = "cops-gpu-metric-head",
      span(class = "cops-gpu-metric-label", label),
      if (!is.null(badge)) cops_pill(badge, badge_kind) else NULL),
    div(class = "cops-gpu-bar-track", role = "progressbar",
        `aria-valuenow` = round(value, digits), `aria-valuemin` = 0,
        `aria-valuemax` = max_value,
      div(class = paste("cops-gpu-bar-fill", paste0("cops-meter-", tone)),
          style = fill_style),
      span(class = "cops-gpu-bar-text", val_text),
      span(class = "cops-gpu-bar-max", max_text)))
}

#' Compact inline GPU bar for use inside cops_kv (no label row — the cops_kv
#' key already provides the label).  Renders just the bar track with value
#' text overlay and max label.
cops_gpu_bar_inline <- function(value, max_value = 100, unit = "percent",
                               digits = 0, palette = "load") {
  if (!is.finite(value)) {
    return(div(class = "cops-gpu-bar-track cops-gpu-bar-empty",
      span(class = "cops-gpu-bar-text cops-gpu-bar-text-muted", "—")))
  }
  pct <- max(0, min(100, value / max_value * 100))
  tone <- if (identical(palette, "activity")) "activity" else if (pct >= 90) {
    "bad"
  } else if (pct >= 75) "warn" else "good"
  val_text <- cops_fmt_num(value, unit, digits)
  max_text <- cops_fmt_num(max_value, unit, 0)
  fill_style <- sprintf("width: %.1f%%;", pct)
  fill_style <- paste0(fill_style, cops_progress_fill_style(pct / 100))
  div(class = "cops-gpu-bar-track", role = "progressbar",
      `aria-valuenow` = round(value, digits), `aria-valuemin` = 0,
      `aria-valuemax` = max_value,
    div(class = paste("cops-gpu-bar-fill", paste0("cops-meter-", tone)),
        style = fill_style),
    span(class = "cops-gpu-bar-text", val_text),
    span(class = "cops-gpu-bar-max", max_text))
}

#' Build a visual GPU card diagram (top-down PCB view).
#'
#' Renders a CSS-based diagram showing:
#'   - GPU die in the center (colored by utilization, shows temp)
#'   - VRAM modules around the die (colored by memory usage)
#'   - Fan indicator (animated rotation based on fan speed)
#'   - PCIe gold fingers at the bottom
#'   - Power connector
#'
#' All components have hover tooltips with live values.
cops_gpu_diagram <- function(d, util, mem_util, temp, fan, power, power_limit,
                            mem_used, mem_total, pstate) {
  # Non-finite readings stay NA so tones mute and tooltips print "--"
  # rather than claiming a 0% measurement.
  util_pct <- if (is.finite(util)) max(0, min(100, util)) else NA_real_
  mem_pct <- if (is.finite(mem_util)) max(0, min(100, mem_util)) else NA_real_
  fan_pct <- if (is.finite(fan)) max(0, min(100, fan)) else NA_real_
  temp_val <- if (is.finite(temp)) temp else NA

  # Die color based on utilization
  die_tone <- if (!is.finite(util_pct)) "muted"
    else if (util_pct >= 90) "bad" else if (util_pct >= 75) "warn" else
    if (util_pct > 0) "good" else "muted"
  # Temp color
  temp_tone <- if (!is.finite(temp_val)) "muted"
    else if (temp_val >= 85) "bad" else if (temp_val >= 70) "warn" else "good"
  # Memory module color
  mem_tone <- if (!is.finite(mem_pct)) "muted"
    else if (mem_pct >= 90) "bad" else if (mem_pct >= 70) "warn" else
    if (mem_pct > 0) "neutral" else "muted"

  # Fan animation duration: faster spin = higher fan speed
  # 0% = stopped (no animation), 100% = 0.8s per rotation
  fan_duration <- if (is.finite(fan_pct) && fan_pct > 0)
    sprintf("%.1fs", 3.0 - (fan_pct / 100) * 2.2) else "0s"

  # Number of VRAM modules (typically 6-12 on server GPUs)
  n_vram <- 8

  div(class = "cops-gpu-diagram",
    div(class = "cops-gpu-diagram-label",
      sprintf("GPU %s  %s", cops_or_dash(d$index), cops_or_dash(d$brand))),
    div(class = "cops-gpu-pcb",
      # VRAM modules around the die
      div(class = "cops-gpu-vram-row",
        lapply(1:n_vram, function(i) {
          div(class = paste("cops-gpu-vram-mod", paste0("cops-diag-", mem_tone)),
              title = sprintf("VRAM: %s / %s MB (%s)",
                              cops_fmt_num(mem_used, "MB", 0),
                              cops_fmt_num(mem_total, "MB", 0),
                              if (is.finite(mem_pct)) sprintf("%.0f%%", mem_pct) else "--"))
        })
      ),
      # GPU die (center)
      div(class = paste("cops-gpu-die", paste0("cops-diag-", die_tone)),
          title = sprintf("Utilization: %s  Temp: %s  P-state: %s",
                          if (is.finite(util_pct)) sprintf("%.0f%%", util_pct) else "--",
                          cops_fmt_num(temp_val, "C", 0), cops_or_dash(pstate)),
        div(class = "cops-gpu-die-label", "GPU"),
        div(class = "cops-gpu-die-util", if (is.finite(util)) sprintf("%.0f%%", util) else "--"),
        div(class = paste("cops-gpu-die-temp", paste0("cops-diag-text-", temp_tone)),
            if (is.finite(temp_val)) sprintf("%sC", round(temp_val)) else "--")),
      # Fan
      div(class = "cops-gpu-fan-wrap",
        title = sprintf("Fan: %s%%", if (is.finite(fan)) round(fan) else "--"),
        div(class = "cops-gpu-fan",
            style = sprintf("--fan-duration: %s", fan_duration),
          div(class = "cops-gpu-fan-blade"),
          div(class = "cops-gpu-fan-blade cops-gpu-fan-blade-2"),
          div(class = "cops-gpu-fan-blade cops-gpu-fan-blade-3"),
          div(class = "cops-gpu-fan-hub"))),
      # Power connector
      div(class = paste("cops-gpu-power-conn",
                        paste0("cops-diag-",
                          if (is.finite(power) && is.finite(power_limit) && power_limit > 0 && power / power_limit >= 0.9) "bad"
                          else if (is.finite(power) && power > 0) "good" else "muted")),
          title = sprintf("Power: %s / %s W", cops_fmt_num(power, "W", 0),
                          cops_fmt_num(power_limit, "W", 0)),
        span(class = "cops-gpu-power-label", "PWR")),
      # PCIe fingers
      div(class = "cops-gpu-pcie", title = cops_or_dash(d$pci, "PCIe slot"),
        lapply(1:5, function(i) div(class = "cops-gpu-pcie-finger")))
    )
  )
}

#' Build a visual CPU diagram showing cores as a grid.
#'
#' Renders a CSS-based CPU package view with:
#'   - CPU die area with core grid (colored by utilization)
#'   - Temperature indicator
#'   - Model name and core count
#'
#' Since per-core utilization isn't collected, all cores reflect the
#' overall CPU percentage. The diagram is still useful for visualizing
#' the CPU as a component and showing load at a glance.
cops_cpu_diagram <- function(node) {
  os <- node$os
  hw <- node$hardware
  bmc <- node$bmc

  # Honest display contract: only an "ok" reading fills the die/bar; every
  # other status (null/stale/error/warming_up) renders its label, never 0%.
  cpu_disp <- cops_metric_display(os$cpu_pct)
  cpu_pct <- if (identical(cpu_disp$status, "ok")) cpu_disp$value else NA_real_
  ncpu <- cops_metric_value(os$ncpu)
  cpu_temp <- cops_metric_value(bmc$cpu_temp_max_c)
  cpu_model <- cops_or_dash(hw$cpu_model, "CPU")
  sockets <- suppressWarnings(as.numeric(cops_or_dash(hw$cpu_sockets, "1")))
  if (!is.finite(sockets) || sockets < 1) sockets <- 1

  util_pct <- if (is.finite(cpu_pct)) max(0, min(100, cpu_pct)) else NA_real_
  util_str <- if (is.finite(util_pct)) sprintf("%.1f%%", util_pct) else cpu_disp$label
  temp_val <- if (is.finite(cpu_temp)) cpu_temp else NA

  # Core color based on utilization — missing evidence mutes, it never reads
  # as a real idle measurement.
  core_tone <- if (!is.finite(util_pct)) "muted"
    else if (util_pct >= 90) "bad" else if (util_pct >= 75) "warn" else
    if (util_pct > 0) "good" else "muted"
  temp_tone <- if (!is.finite(temp_val)) "muted"
    else if (temp_val >= 85) "bad" else if (temp_val >= 70) "warn" else "good"

  # Determine core grid layout
  total_cores <- if (is.finite(ncpu) && ncpu > 0) round(ncpu) else 8
  cores_per_socket <- max(1, round(total_cores / sockets))
  # Grid columns: aim for roughly square
  cols <- ceiling(sqrt(cores_per_socket))
  cols <- min(max(cols, 2), 8)

  div(class = "cops-cpu-diagram",
    div(class = "cops-cpu-diagram-label", cpu_model),
    div(class = "cops-cpu-package",
      title = sprintf("CPU: %s  Cores: %d  Sockets: %d  Util: %s  Temp: %s",
                      cpu_model, total_cores, sockets, util_str,
                      cops_fmt_num(temp_val, "C", 0)),
      # CPU die area
      div(class = "cops-cpu-die",
        div(class = "cops-cpu-die-head",
          span(class = "cops-cpu-die-title", "CPU"),
          span(class = paste("cops-cpu-die-temp", paste0("cops-diag-text-", temp_tone)),
               if (is.finite(temp_val)) sprintf("%sC", round(temp_val)) else "--")),
        # Core grid
        div(class = "cops-cpu-core-grid",
            style = sprintf("grid-template-columns: repeat(%d, 1fr)", cols),
          lapply(seq_len(min(total_cores, 64)), function(i) {
            div(class = paste("cops-cpu-core", paste0("cops-diag-", core_tone)),
                title = sprintf("Core %d  Util: %s", i, util_str),
              span(class = "cops-cpu-core-num", i))
          })
        ),
        # Utilization bar at bottom of die — empty track with the status
        # label when no real reading exists.
        div(class = "cops-cpu-die-bar",
          div(class = paste("cops-cpu-die-bar-fill", paste0("cops-meter-", core_tone)),
              style = sprintf("width: %.1f%%;%s",
                              if (is.finite(util_pct)) util_pct else 0,
                              cops_progress_fill_style(
                                if (is.finite(util_pct)) util_pct / 100 else NA_real_))),
          span(class = "cops-cpu-die-bar-text", util_str))
      )
    ),
    div(class = "cops-cpu-diagram-info",
      cops_pill(sprintf("%d cores", total_cores), "neutral"),
      cops_pill(sprintf("%d socket%s", sockets, if (sockets > 1) "s" else ""), "muted"),
      if (is.finite(cpu_pct)) cops_pill(
        if (util_pct >= 90) "PEAK" else if (util_pct >= 75) "HIGH"
        else if (util_pct > 0) "ACTIVE" else "IDLE",
        core_tone)
      else if (cpu_disp$status %in% c("warming_up", "stale", "error"))
        cops_pill(cpu_disp$label, "muted")
      else NULL,
      if (is.finite(temp_val)) cops_pill(
        if (temp_val >= 85) "CRITICAL" else if (temp_val >= 70) "WARNING" else "NORMAL",
        temp_tone) else NULL
    )
  )
}

#' Derive a GPU status badge from utilization and state.
cops_gpu_state_badge <- function(util, mem_util, pstate) {
  if (is.finite(util) && util > 0) {
    return(list(text = "BUSY", kind = "good"))
  }
  if (is.finite(mem_util) && mem_util > 0) {
    return(list(text = "ACTIVE", kind = "neutral"))
  }
  if (!is.null(pstate) && nzchar(pstate) && !identical(pstate, "P0")) {
    return(list(text = "IDLE", kind = "muted"))
  }
  list(text = "AVAILABLE", kind = "good")
}

#' Per-GPU detail card with progress bars and badges.
cops_tab_gpu <- function(node) {
  gpu <- node$gpu
  if (is.null(gpu) || !is.list(gpu)) gpu <- list(status = "not_collected")
  if (identical(gpu$status, "unsupported") || identical(gpu$status, "not_applicable")) {
    return(cops_ds_empty(
      tagList(strong("CPU NODE"), br(),
              span(class = "cops-muted", "No GPUs on this node."))))
  }
  if (!identical(gpu$status, "ok")) {
    status_label <- toupper(gsub("_", " ", cops_or_dash(gpu$status)))
    return(cops_ds_empty(
      tagList(
        cops_pill(status_label, cops_status_kind(gpu$status)), br(), br(),
        span(class = "cops-muted",
          switch(gpu$status,
            "not_collected" = "GPU telemetry was not collected for this node. It may be unreachable or powered off.",
            "nvidia_smi_failed" = "Slurm advertises GPUs but nvidia-smi returned no data. The driver may be down.",
            "GPU data unavailable for this node.")))))
  }

  devices <- gpu$devices

  # Header with model info and driver/CUDA badges
  header_badges <- div(class = "cops-gpu-header-badges",
    cops_pill(sprintf("%s GPU", cops_or_dash(gpu$count)), "neutral"),
    if (nzchar(cops_or_dash(gpu$driver_version, "")))
      cops_pill(sprintf("Driver %s", cops_or_dash(gpu$driver_version)), "muted"),
    if (nzchar(cops_or_dash(gpu$cuda_version, "")))
      cops_pill(sprintf("CUDA %s", cops_or_dash(gpu$cuda_version)), "muted"))

  # Per-GPU cards with progress bars
  cards <- lapply(devices, function(d) {
    util <- suppressWarnings(as.numeric(d$utilization_pct)[1])
    mem_util <- suppressWarnings(as.numeric(d$utilization_memory_pct)[1])
    temp <- suppressWarnings(as.numeric(d$temperature_c)[1])
    power <- suppressWarnings(as.numeric(d$power_w)[1])
    power_limit <- suppressWarnings(as.numeric(d$power_limit_w)[1])
    fan <- suppressWarnings(as.numeric(d$fan_pct)[1])
    mem_used <- suppressWarnings(as.numeric(d$memory_used_mb)[1])
    mem_total <- suppressWarnings(as.numeric(d$memory_total_mb)[1])
    pstate <- cops_or_dash(d$pstate, "")
    state <- cops_gpu_state_badge(util, mem_util, pstate)

    # Temperature badge
    temp_badge <- if (is.finite(temp)) {
      if (temp >= 85) list(text = "CRITICAL", kind = "bad")
      else if (temp >= 70) list(text = "WARNING", kind = "warn")
      else list(text = "NORMAL", kind = "good")
    } else NULL

    # Power badge
    power_badge <- if (is.finite(power) && is.finite(power_limit) && power_limit > 0) {
      pr <- power / power_limit
      if (pr >= 0.9) list(text = "PEAK", kind = "bad")
      else if (pr >= 0.7) list(text = "HIGH", kind = "warn")
      else if (power > 0) list(text = "ACTIVE", kind = "good")
      else list(text = "STANDBY", kind = "muted")
    } else NULL

    # Memory badge
    mem_badge <- if (is.finite(mem_util)) {
      if (mem_util >= 90) list(text = "NEAR FULL", kind = "bad")
      else if (mem_util >= 70) list(text = "HIGH", kind = "warn")
      else if (mem_util > 0) list(text = "IN USE", kind = "neutral")
      else list(text = "FREE", kind = "good")
    } else NULL

    div(class = "cops-gpu-card",
      div(class = "cops-gpu-card-head",
        cops_pill(sprintf("GPU %s", cops_or_dash(d$index)), "neutral"),
        cops_pill(cops_or_dash(d$brand), "muted"),
        if (!is.null(d$pci) && nzchar(d$pci)) cops_pill(d$pci, "muted") else NULL,
        cops_pill(state$text, state$kind),
        if (nzchar(pstate)) cops_pill(pstate,
          if (identical(pstate, "P0")) "good" else "neutral") else NULL),
      # Interactive GPU card diagram
      cops_gpu_diagram(d, util, mem_util, temp, fan, power, power_limit,
                      mem_used, mem_total, pstate),
      div(class = "cops-gpu-card-body",
        cops_gpu_bar("Utilization", util, 100, "percent", 0, "load",
                    badge = if (is.finite(util)) sprintf("%s%%", round(util)) else NULL,
                    badge_kind = if (is.finite(util)) {
                      if (util >= 90) "warn" else if (util > 0) "good" else "muted"
                    } else "muted"),
        cops_gpu_bar("Memory", mem_util, 100, "percent", 0, "load",
                    badge = mem_badge$text, badge_kind = mem_badge$kind),
        cops_gpu_bar("Temperature", temp, 100, "C", 0, "load",
                    badge = temp_badge$text, badge_kind = temp_badge$kind),
        cops_gpu_bar("Power", power,
                    if (is.finite(power_limit) && power_limit > 0) power_limit else 500,
                    "W", 0, "load",
                    badge = power_badge$text, badge_kind = power_badge$kind),
        cops_gpu_bar("Fan Speed", fan, 100, "percent", 0, "activity",
                    badge = if (is.finite(fan)) sprintf("%s%%", round(fan)) else NULL,
                    badge_kind = "neutral"),
        # Memory detail row with badge
        div(class = "cops-gpu-metric",
          div(class = "cops-gpu-metric-head",
            span(class = "cops-gpu-metric-label", "VRAM"),
            cops_pill(sprintf("%s / %s MB",
                    cops_fmt_num(mem_used, "", 0),
                    cops_fmt_num(mem_total, "", 0)), "muted"))),
        # Clock speeds with badge
        div(class = "cops-gpu-metric",
          div(class = "cops-gpu-metric-head",
            span(class = "cops-gpu-metric-label", "Clocks"),
            cops_pill(sprintf("%s / %s MHz",
                    cops_fmt_num(d$clock_gr_mhz, "", 0),
                    cops_fmt_num(d$clock_mem_mhz, "", 0)), "muted"))),
        # UUID (small, muted)
        if (nzchar(cops_or_dash(d$uuid, ""))) {
          div(class = "cops-gpu-metric cops-gpu-uuid",
            div(class = "cops-gpu-metric-head",
              span(class = "cops-gpu-metric-label", "UUID"),
              span(class = "cops-gpu-uuid-text", cops_or_dash(d$uuid))))
        } else NULL
      )
    )
  })

  # Aggregate section with progress bars
  agg_util <- cops_metric_value(gpu$utilization_pct)
  agg_temp_max <- suppressWarnings(as.numeric(gpu$temperature_max_c)[1])
  agg_power <- cops_metric_value(gpu$power_total_w)
  agg_util_max <- suppressWarnings(as.numeric(gpu$utilization_max_pct)[1])

  tagList(
    cops_section(sprintf("%s \u00d7 %s", cops_or_dash(gpu$count), cops_or_dash(gpu$model)),
      header_badges),
    div(class = "cops-gpu-card-grid", cards),
    cops_section("Aggregates",
      cops_gpu_bar("Mean Utilization", agg_util, 100, "percent", 1, "activity",
                  badge = if (is.finite(agg_util)) sprintf("%s%%", round(agg_util, 1)) else NULL,
                  badge_kind = "neutral"),
      cops_gpu_bar("Max Utilization", agg_util_max, 100, "percent", 0, "activity",
                  badge = if (is.finite(agg_util_max)) sprintf("%s%%", round(agg_util_max)) else NULL,
                  badge_kind = "neutral"),
      cops_gpu_bar("Max Temperature", agg_temp_max, 100, "C", 0, "load",
                  badge = if (is.finite(agg_temp_max)) {
                    if (agg_temp_max >= 85) "CRITICAL"
                    else if (agg_temp_max >= 70) "WARNING"
                    else "NORMAL"
                  } else NULL,
                  badge_kind = if (is.finite(agg_temp_max))
                    cops_reading_kind(agg_temp_max, 70, 85) else "muted"),
      cops_gpu_bar("Total Power", agg_power,
                  if (is.finite(agg_power) && agg_power > 0) max(agg_power * 1.2, 5000) else 5000,
                  "W", 0, "load",
                  badge = if (is.finite(agg_power)) sprintf("%sW", round(agg_power)) else NULL,
                  badge_kind = "neutral")
    )
  )
}

# --- tab: SEL / Hardware / placeholders ------------------------------------

#' Unimplemented tabs state that plainly rather than pretending to work
#' (rule 64.8/64.9).
cops_tab_pending <- function(title, detail) {
  cops_ds_empty(tagList(
    cops_pill("NOT ENABLED", "muted"), br(), br(),
    strong(title), br(), span(class = "cops-muted", detail)))
}

#' SEL tab placeholder — the actual content is loaded on demand via
#' Shiny server logic when the tab is opened. This prevents duplicate
#' requests and avoids polling every BMC on every node open.
cops_sel_from_node <- function(node) {
  sel <- node$sel
  if (is.null(sel)) return(NULL)
  events <- cops_sel_events(sel)
  # Provenance rides the stored record; records predating the unified SEL
  # service were agent-collected by design.
  list(ok = TRUE, data = list(
    status = if (is.null(sel$status)) "not_collected" else sel$status,
    events = events,
    entries = if (is.null(sel$entries)) length(events) else sel$entries,
    source = cops_or_dash(sel$source),
    source_type = cops_or_dash(sel$source_type, "agent"),
    transport = cops_or_dash(sel$transport, "local_ipmi"),
    source_label = cops_or_dash(sel$source_label, "AGENT"),
    collected_at = cops_or_dash(sel$collected_at),
    cached = TRUE))
}

cops_tab_sel <- function(node) {
  uiOutput("sel_content")
}

#' SEL provenance badge — which source served the current result.  The
#' unified SEL service stamps source_type/transport/source_label on every
#' read; an OOB fallback is honestly labelled (FreeIPMI) while the event
#' table and controls stay identical regardless of transport.
cops_sel_source_badge <- function(result) {
  data <- if (is.list(result)) result$data else NULL
  if (is.null(data)) return(NULL)
  src <- cops_or_dash(data$source_type, "")
  if (!nzchar(src)) return(NULL)
  label <- switch(src,
    agent = "SOURCE: AGENT",
    oob   = "SOURCE: OOB FREEIPMI",
    toupper(paste("SOURCE:", src)))
  kind <- if (identical(src, "oob")) "warn" else "info"
  detail <- cops_or_dash(data$source_label, cops_or_dash(data$transport, ""))
  div(class = "cops-control-row",
    div(class = "cops-control-label", "SEL Source"),
    div(class = "cops-control-value",
      tagList(
        cops_pill(label, kind),
        if (nzchar(detail))
          span(class = "cops-muted", style = "margin-left:8px;", detail)
        else NULL)))
}

#' Render the SEL content from a collected result.  This is the canonical
#' per-node SEL surface — the action bar always renders (refresh is the
#' retry path for every failure state); the result area below it reports
#' the current state honestly.
cops_render_sel <- function(result, node_name, read_only = FALSE, busy = FALSE) {
  actions <- if (isTRUE(read_only)) {
    div(class = "cops-note", "Archived SEL evidence from the final active snapshot. Controls are disabled for retired assets.")
  } else {
    refresh_btn <- cops_action_button("sel_refresh_btn",
      if (busy) "Collecting" else "Refresh", icon = icon("refresh"),
      class = "btn btn-sm")
    clear_btn <- cops_action_button("sel_clear_btn", "Clear SEL", icon = icon("trash"),
                   class = "btn btn-sm btn-danger")
    if (busy) {
      refresh_btn <- tagAppendAttributes(refresh_btn, disabled = "disabled")
      clear_btn <- tagAppendAttributes(clear_btn, disabled = "disabled")
    }
    div(class = "cops-sel-actions",
      refresh_btn,
      downloadButton("sel_export_btn", "Export CSV", class = "btn btn-sm"),
      clear_btn,
      if (busy) span(class = "cops-act-spin",
                     icon("circle-notch", class = "fa-spin")) else NULL
    )
  }

  if (is.null(result)) {
    return(tagList(actions, div(class = "cops-sel-empty",
      div(class = "cops-sel-empty-title", "SEL not loaded"),
      div(class = "cops-sel-empty-sub", "Press Refresh to read the system event log."))))
  }
  if (!isTRUE(result$ok)) {
    err <- result$error
    st <- if (!is.null(err)) cops_or_dash(err$status) else ""
    msg <- if (!is.null(err)) cops_or_dash(err$message) else "Collection failed"
    detail <- if (!is.null(err)) err$detail else NULL
    # A clear that executed without a verified outcome is reported
    # distinctly — never as SEL EMPTY, never as success.
    title <- switch(st,
      sel_clear_unverified = "CLEAR SENT — VERIFICATION FAILED",
      sel_clear_failed = "SEL CLEAR FAILED",
      sel_unavailable = "SEL UNAVAILABLE",
      "SEL collection failed")
    return(tagList(actions, div(class = "cops-sel-empty",
      div(class = "cops-sel-empty-title", title),
      div(class = "cops-sel-empty-sub", msg),
      if (!is.null(detail)) div(class = "cops-sel-empty-sub", detail) else NULL)))
  }

  data <- result$data
  if (is.null(data)) return(tagList(actions, div(class = "cops-sel-empty",
    div(class = "cops-sel-empty-title", "No SEL data returned"))))

  status <- data$status
  if (status == "unsupported") {
    return(tagList(actions, div(class = "cops-sel-empty",
      div(class = "cops-sel-empty-title", "SEL not available"),
      div(class = "cops-sel-empty-sub", cops_or_dash(data$detail, "Out-of-band SEL is not supported for this node")))))
  }
  if (status == "ssh_unreachable" || status == "timeout") {
    return(tagList(actions, div(class = "cops-sel-empty",
      div(class = "cops-sel-empty-title", "Node unreachable"),
      div(class = "cops-sel-empty-sub", cops_or_dash(data$detail, "Cannot reach the node agent")))))
  }

  events <- if (is.null(data$events)) list() else data$events
  collected_at <- cops_or_dash(data$collected_at)
  cached <- isTRUE(data$cached)
  entry_count <- if (is.null(data$entries)) length(events) else data$entries

  # A clear that executed but could not be verified keeps the previous
  # events — the record is marked, never presented as a proven-empty SEL.
  state_note <- if (identical(data$sel_state, "unknown_after_clear"))
    div(class = "cops-sel-empty",
      div(class = "cops-sel-empty-title",
          "CLEAR SENT — VERIFICATION FAILED"),
      div(class = "cops-sel-empty-sub",
          paste("The log state after the clear is unknown. The events below",
                "are the last known contents — press REFRESH SEL to",
                "reconcile.")))
  else NULL

  # Meta line with source and timestamp
  meta <- div(class = "cops-sel-meta",
    if (cached) span(class = "cops-cache-badge", "CACHED") else NULL,
    span(class = "cops-sel-count", sprintf("%d event%s", entry_count,
      if (entry_count == 1) "" else "s")),
    if (nzchar(collected_at))
      span(class = "cops-muted", sprintf("collected %s", collected_at))
    else NULL)

  # Events table — no summary cards, just the table with text labels
  if (length(events) == 0) {
    events_table <- div(class = "cops-sel-empty",
      div(class = "cops-sel-empty-title", "No events"),
      div(class = "cops-sel-empty-sub", "The system event log is empty."))
  } else {
    rows <- lapply(events, function(e) {
      sev <- cops_or_dash(e$severity, "Info")
      # Normalize "Informational" -> "Info" for display
      if (sev == "Informational") sev <- "Info"
      sev_kind <- switch(sev,
        "Critical" = "bad", "Warning" = "warn", "Recovered" = "good",
        "Info" = "neutral", "muted")
      ts <- if (is.null(e$timestamp)) "" else as.character(e$timestamp)
      desc <- if (is.null(e$description)) "" else as.character(e$description)
      sensor <- if (is.null(e$sensor)) "" else as.character(e$sensor)

      tags$tr(
        tags$td(class = "cops-sel-sev",
          cops_pill(sev, sev_kind)),
        tags$td(class = "cops-sel-time", ts),
        tags$td(class = "cops-sel-sensor", sensor),
        tags$td(class = "cops-sel-desc", desc))
    })
    events_table <- div(class = "cops-sel-table-wrap",
      tags$table(class = "cops-sel-table",
        tags$thead(tags$tr(
          tags$th(class = "cops-sel-sev", "Severity"),
          tags$th(class = "cops-sel-time", "Time"),
          tags$th(class = "cops-sel-sensor", "Sensor"),
          tags$th(class = "cops-sel-desc", "Description"))),
        tags$tbody(rows)))
  }

  tagList(
    meta,
    actions,
    state_note,
    events_table
  )
}

cops_tab_hardware <- function(node) {
  hw <- node$hardware
  if (!identical(hw$status, "ok")) {
    return(cops_ds_empty(
               sprintf("Inventory unavailable (%s)", cops_or_dash(hw$status))))
  }
  tagList(
    cops_section("System",
      cops_kv("Manufacturer", cops_or_dash(hw$manufacturer)),
      cops_kv("Model", cops_or_dash(hw$model)),
      cops_kv("Serial", cops_or_dash(hw$serial)),
      cops_kv("Board", cops_or_dash(hw$board)),
      cops_kv("BIOS", sprintf("%s (%s)", cops_or_dash(hw$bios_version),
                             cops_or_dash(hw$bios_date)))),
    cops_section("CPU & OS",
      cops_kv("CPU model", cops_or_dash(hw$cpu_model)),
      cops_kv("CPU vendor", cops_or_dash(hw$cpu_vendor)),
      cops_kv("Sockets", cops_or_dash(hw$cpu_sockets)),
      cops_kv("Logical CPUs", cops_metric_span(node$os$ncpu, digits = 0)),
      cops_kv("Kernel", cops_or_dash(hw$kernel)),
      cops_kv("OS", cops_or_dash(hw$os_release)),
      cops_kv("Uptime", if (is.null(node$os$uptime_s) || is.null(node$os$uptime_s$value)) "\u2014"
             else cops_fmt_uptime(node$os$uptime_s$value))),
    cops_section("Capabilities",
      if (isTRUE(node$has_gpu)) cops_kv("DCGM available", if (isTRUE(hw$dcgm_available)) "yes" else "no"))
  )
}

cops_tab_bios <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  if (length(hw) == 0) {
    return(cops_ds_empty("No hardware inventory for this node."))
  }
  tagList(
    cops_section("System Identification",
      cops_kv("Manufacturer", cops_or_dash(hw$manufacturer)),
      cops_kv("Model", cops_or_dash(hw$model)),
      cops_kv("Serial", cops_or_dash(hw$serial)),
      cops_kv("UUID", cops_or_dash(hw$uuid)),
      cops_kv("Board", cops_or_dash(hw$board)),
      cops_kv("Board serial", cops_or_dash(hw$board_serial)),
      cops_kv("Board model", cops_or_dash(hw$board_model)),
      cops_kv("Board mfg date", cops_or_dash(hw$board_mfg_date))
    ),
    cops_section("Firmware",
      cops_kv("BMC firmware", cops_or_dash(hw$bmc_firmware)),
      cops_kv("BIOS version", cops_or_dash(hw$bios_version)),
      cops_kv("BIOS date", cops_or_dash(hw$bios_date)),
      cops_kv("Kernel", cops_or_dash(hw$kernel)),
      cops_kv("OS release", cops_or_dash(hw$os_release)),
      if (isTRUE(node$has_gpu)) cops_kv("DCGM available", if (isTRUE(hw$dcgm_available)) "yes" else "no")
    ),
    cops_section("Power Supplies",
      cops_kv("PSU 1", cops_or_dash(hw$ps1_info)),
      cops_kv("PSU 2", cops_or_dash(hw$ps2_info))
    )
  )
}

cops_tab_console <- function(node, agent_detail = NULL, actor = "") {
  pw <- cops_power_label(node)
  slurm <- node$slurm
  st <- if (is.null(slurm$state)) "unknown" else slurm$state
  is_head <- cops_is_head_node(cops_or_dash(node$hostname, ""))
  bmc_ip <- cops_or_dash(node$bmc_ip, "")
  busy <- if (is.list(node$cops_busy)) node$cops_busy else list()
  maint_busy <- isTRUE(busy$slurm)
  # OOB control plane: explicit capabilities, never inferred from names.
  oob <- tryCatch(cops_oob_capabilities(node, actor = actor),
                  error = function(e) NULL)
  oob_profile <- cops_profile_normalize(cops_or_dash(
    agent_detail$asset$profile, cops_or_dash(node$profile, "")))
  # Physical server classes can carry a BMC; PDUs and VM guests cannot.
  # Guest status comes from virt discovery evidence (profile/virt
  # separation), not a retired `vm-guest` profile label.
  virt_ev <- tryCatch(jsonlite::fromJSON(
    cops_or_dash(agent_detail$asset$virt_json, "{}")),
    error = function(e) list())
  is_guest_ev <- isTRUE(virt_ev$is_guest) ||
    tolower(cops_or_dash(virt_ev$type %||% virt_ev$hypervisor_type,
                         "")) %in%
      c("kvm", "qemu", "xen", "vmware", "hyper-v", "openstack",
        "virtualbox", "parallels", "bhyve", "virt")
  oob_eligible <- !(oob_profile %in% c("pdu", "rack_pdu") || is_guest_ev)
  # oob.view gates the whole section (viewer role holds it); empty/NULL
  # actor is the test-harness path and stays visible.
  oob_view <- is.null(actor) || !nzchar(actor) ||
    isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$oob.view),
                    error = function(e) FALSE))
  oob_on <- is.list(oob) && isTRUE(oob$available)
  oob_caps <- if (is.list(oob)) oob$caps %||% character(0) else character(0)
  oob_detail <- if (is.list(oob)) oob$caps_detail %||% list() else list()
  oob_cap_reason <- function(cap) {
    d <- oob_detail[[cap]]
    if (is.null(d)) return("capability not registered")
    if (isTRUE(d$available)) return("")
    switch(d$reason,
      endpoint_missing      = "BMC address missing",
      vnc_not_configured    = "VNC not configured on the bound credential profile",
      vnc_disabled          = "VNC disabled in the credential profile",
      vnc_port_missing      = "VNC port missing",
      vnc_password_missing  = "VNC password not configured",
      vnc_client_missing    = "VNC client not installed",
      # Deprecated KVM reason codes — resolve to their VNC equivalents for
      # any session that still carries them.
      kvm_unsupported       = "VNC not configured on the bound credential profile",
      kvm_provider_not_implemented = "VNC is a native console — configure VNC on the credential profile",
      provider_missing      = "embedded console runtime not installed",
      credential_missing    = "BMC credential missing",
      permission_denied     = "not permitted for your role",
      cops_or_dash(d$reason, "unavailable"))
  }
  # OOB power runs the same Slurm interlock with the OOB transport check.
  # The UI-level verdict also honors the Time Machine gate that the
  # dispatch wrapper (cops_power_decision) enforces server-side.
  tm_active <- isTRUE(cops_cache_time_machine_active())
  oob_pwr_decision <- if (oob_on)
    tryCatch(cops_power_interlock(node, oob = TRUE),
             error = function(e) NULL) else NULL
  oob_pwr_allowed <- oob_on && !tm_active && isTRUE(oob_pwr_decision$allowed)
  pwr_lock_reason <- if (!oob_on) "oob unavailable"
    else if (tm_active) "time machine active"
    else cops_or_dash(oob_pwr_decision$reason, "unavailable")
  # Capability pill + disabled control with the reason — the feature is
  # never silently hidden (rule: user-facing capability must have UI).
  oob_btn <- function(btn, enable) {
    if (isTRUE(enable)) btn else
      tagAppendAttributes(btn, disabled = "disabled")
  }
  oob_cap_row <- function(label, cap, btn = NULL) {
    avail <- cap %in% oob_caps
    reason <- oob_cap_reason(cap)
    if (!is.null(btn) && !avail)
      btn <- tagAppendAttributes(btn, disabled = "disabled")
    cops_control_row(label,
      tagList(
        if (!is.null(btn)) btn else NULL,
        span(class = "cops-muted",
             style = if (is.null(btn)) NULL else "margin-left:8px;",
             if (avail) "Available" else paste0("unavailable — ", reason))))
  }

  drain_btn <- cops_action_button("maint_drain", "Drain node",
                            class = "btn btn-sm btn-warning")
  resume_btn <- cops_action_button("maint_resume", "Resume node",
                             class = "btn btn-sm btn-success")
  if (maint_busy) {
    drain_btn <- tagAppendAttributes(drain_btn, disabled = "disabled")
    resume_btn <- tagAppendAttributes(resume_btn, disabled = "disabled")
  }

  tagList(
    # Confirmations are overlay modals (cops_browser_confirm via
    # pending_action) — never an inline card that reflows the drawer.

    # --- Slurm maintenance -------------------------------------------------
    cops_section("Slurm Maintenance",
      div(class = "cops-control-grid",
        cops_kv("Current Slurm state", cops_pill(cops_slurm_abbreviate(cops_slurm_lookup(st)),
                                       cops_status_kind(st), color = cops_slurm_color(st))),
        cops_kv("Reason", cops_or_dash(slurm$reason)),
        if (!is_head) tagList(
          cops_control_row("Drain reason",
            textInput("drain_reason", label = NULL, value = "maintenance", width = "300px")),
          cops_control_actions(
            drain_btn, resume_btn,
            if (maint_busy) tags$span(class = "cops-ds-spinner info",
                                      style = "width:14px;height:14px;margin-left:6px;",
                                      `aria-hidden` = "true") else NULL)
        ) else NULL,
        cops_kv("", uiOutput("maint_action_output"))
      ),
      if (is_head) p(class = "cops-muted",
        "Head/infrastructure node — Slurm drain/resume not applicable") else NULL
    ),

    # --- Out-of-band management (BMC endpoint: web/VNC console + FreeIPMI) --
    # The section is always rendered for OOB-eligible server classes; each
    # capability shows its own availability and reason rather than hiding.
    # Power has ONE canonical surface: the FreeIPMI OOB control below.  SEL
    # lives in the Node SEL tab / Hardware Issues — never duplicated here.
    if (oob_eligible && oob_view) {
      # Facts the operator reads first — target, credential state,
      # reachability, freshness and the actions actually available —
      # before any provider/transport explanation.  Capability detail
      # keeps its per-action reason; provider and endpoint provenance
      # collapse into Connection details.
      oob_cap_labels <- c(
        "bmc.web.open" = "BMC web", "bmc.vnc.open" = "VNC console",
        "sol.open" = "Serial console", "power.status" = "Power status",
        "power.on" = "Power on", "power.off" = "Power off",
        "power.reset" = "Power reset", "power.cycle" = "Power cycle",
        "sel.list" = "SEL read", "sel.clear" = "SEL clear")
      oob_mut_caps <- c("power.on", "power.off", "power.reset", "power.cycle")
      cap_ready <- function(cap) cap %in% oob_caps &&
        (!(cap %in% oob_mut_caps) || oob_pwr_allowed)
      avail_actions <- unname(oob_cap_labels[
        vapply(names(oob_cap_labels), cap_ready, logical(1))])
      bmc_checked <- cops_or_dash(node$bmc$collected_at, "")
      cops_section("Out-of-Band Management",
        if (is.null(oob)) {
          div(class = "cops-muted", "OOB provider is disabled on this deployment.")
        } else {
          tagList(
            div(class = "cops-control-grid",
              cops_kv("Target BMC",
                if (oob_on)
                  tagList(
                    span(class = "cops-ds-value-mono", oob$bmc),
                    if (nzchar(cops_or_dash(oob$cred_profile, "")))
                      cops_agent_prov_badge("credential bound", "verified"))
                else
                  tagList(cops_pill("NOT CONFIGURED", "muted"),
                          span(class = "cops-muted", style = "margin-left:8px;",
                               cops_or_dash(oob$error_code,
                                            "no verified BMC address")))),
              cops_kv("Credential",
                if (isTRUE(oob$cred$ok)) cops_pill("CONFIGURED", "good")
                else cops_pill("NOT CONFIGURED", "muted")),
              # Reachability is not probed at render — UNKNOWN is the
              # honest state, distinct from a failed read.
              cops_kv("Reachability", cops_pill("UNKNOWN", "muted")),
              cops_kv("Last checked",
                if (nzchar(bmc_checked))
                  span(class = "cops-ds-value-mono", bmc_checked)
                else "not collected"),
              cops_kv("Available actions",
                if (length(avail_actions))
                  paste(avail_actions, collapse = " \u00b7 ") else "none"),

              # --- Console surface — generic BMC Web navigation, the real
              # VNC console, and the FreeIPMI SOL payload, each with its own
              # availability reason.  VNC is reported separately from BMC
              # reachability: a bound password never marks it reachable.
              oob_cap_row("BMC Web", "bmc.web.open",
                cops_action_button("oob_bmc_open", "OPEN BMC",
                                   class = "btn btn-sm btn-info")),
              oob_cap_row("VNC", "bmc.vnc.open",
                cops_action_button("oob_vnc_console", "VNC CONSOLE",
                                   class = "btn btn-sm btn-info")),
              oob_cap_row("SOL", "sol.open",
                cops_action_button("sol_open_window", "SERIAL CONSOLE",
                                   class = "btn btn-sm btn-default")),

              # --- Power control: the single canonical surface — OOB FreeIPMI,
              # behind the Slurm drain interlock.  No OS lifecycle buttons here.
              cops_kv("Power State", cops_pill(pw$text, pw$kind)),
              cops_kv("Safety interlock", if (isTRUE(oob_pwr_allowed))
                cops_pill(
                  if (identical(oob_pwr_decision$reason, "dead_node_recovery"))
                    "RECOVERY · STALE SCHEDULER EVIDENCE" else
                    "DRAINED · POWER CONTROL ENABLED",
                  if (identical(oob_pwr_decision$reason, "dead_node_recovery"))
                    "warn" else "good")
                else cops_pill(
                  paste0("LOCKED \u00b7 ", cops_humanize_id(pwr_lock_reason)),
                  "bad")),
              cops_control_row("Power Control",
                tagList(
                  cops_control_actions(
                    oob_btn(cops_action_button("oob_power_stat", "STATUS",
                                               class = "btn btn-sm btn-default"),
                            "power.status" %in% oob_caps),
                    oob_btn(cops_action_button("oob_power_on", "ON",
                                               class = "btn btn-sm btn-success"),
                            "power.on" %in% oob_caps && oob_pwr_allowed),
                    oob_btn(cops_action_button("oob_power_off", "OFF",
                                               class = "btn btn-sm btn-danger"),
                            "power.off" %in% oob_caps && oob_pwr_allowed),
                    oob_btn(cops_action_button("oob_power_reset", "RESET",
                                               class = "btn btn-sm btn-warning"),
                            "power.reset" %in% oob_caps && oob_pwr_allowed),
                    oob_btn(cops_action_button("oob_power_cycle", "CYCLE",
                                               class = "btn btn-sm btn-warning"),
                            "power.cycle" %in% oob_caps && oob_pwr_allowed)),
                  span(class = "cops-muted",
                    if (!"power.status" %in% oob_caps)
                      paste0("unavailable — ", oob_cap_reason("power.status"))
                    else if (!oob_pwr_allowed &&
                             any(grepl("^power\\.(on|off|reset|cycle)$", oob_caps)))
                      paste0("power mutations locked — ",
                             cops_humanize_id(pwr_lock_reason))
                    else ""))),
              cops_kv("", uiOutput("oob_action_output")),
              cops_kv("", uiOutput("power_action_output"))),

            # Provider/transport provenance — expandable so the facts and
            # actions stay first.
            cops_disclosure("Connection details",
              tagList(
                p(class = "cops-muted",
                  "Explicit operator actions against the verified BMC endpoint. OPEN BMC and VNC CONSOLE open inside the COPS noVNC console (VNC uses a real native VNC client on the management host); SERIAL CONSOLE and POWER run through the FreeIPMI provider. OOB is a control plane only — it never feeds telemetry and never runs automatically. SEL read/clear lives in the SEL tab."),
                div(class = "cops-control-grid",
                  cops_kv("Provider", cops_pill("FreeIPMI", "info")),
                  cops_kv("Vendor",
                    if (oob_on)
                      tagList(
                        cops_pill(toupper(cops_or_dash(oob$vendor, "unknown")), "info"),
                        if (nzchar(cops_or_dash(oob$bmc_product, "")))
                          span(class = "cops-muted", style = "margin-left:8px;",
                               oob$bmc_product))
                    else cops_pill("UNKNOWN", "muted")),
                  cops_kv("Credential Profile",
                    if (nzchar(cops_or_dash(oob$cred_profile, "")))
                      cops_or_dash(oob$cred_profile) else "—"),
                  cops_kv("Agent", cops_pill(toupper(cops_or_dash(oob$agent, "unknown")),
                                             cops_agent_state_kind(oob$agent))),
                  cops_kv("VNC Endpoint",
                    if (isTRUE(oob$vnc$available) || nzchar(cops_or_dash(oob$vnc$endpoint, "")))
                      tagList(span(class = "cops-ds-value-mono", oob$vnc$endpoint))
                    else "—"),
                  cops_kv("VNC Reachability", cops_pill("UNKNOWN", "muted")),
                  # Canonical BMC assignment (schema v16): assigned-first —
                  # the operator's bmc_ip_assigned is truth; the agent-reported
                  # address renders as detected metadata.  asset:bmc:manage
                  # holders get an inline assign control (the service re-checks).
                  if (!is.null(agent_detail$asset)) {
                    asg <- cops_or_dash(agent_detail$asset$bmc_ip_assigned, "")
                    rep <- cops_or_dash(agent_detail$asset$agent_bmc_ip, "")
                    ver <- nzchar(cops_or_dash(
                      agent_detail$asset$bmc_ip_verified_at, ""))
                    can_assign <- is.null(actor) || !nzchar(actor) ||
                      isTRUE(tryCatch(
                        cops_is_permitted(actor,
                                          COPS_PERMISSIONS$asset.bmc.manage),
                        error = function(e) FALSE))
                    tagList(
                      cops_kv("BMC Assignment",
                        tagList(
                          if (nzchar(asg))
                            tagList(
                              span(class = "cops-ds-value-mono", asg),
                              if (ver)
                                cops_agent_prov_badge("agent verified", "verified")
                              else
                                cops_agent_prov_badge("assigned", "provisioned"))
                          else cops_pill("UNASSIGNED", "muted"),
                          if (nzchar(rep) && !identical(rep, asg))
                            span(class = "cops-muted", style = "margin-left:8px;",
                                 sprintf("agent reports %s", rep)))),
                      if (can_assign)
                        cops_control_row("Assign BMC",
                          tagList(
                            textInput("oob_bmc_assign_ip", label = NULL,
                                      value = asg,
                                      placeholder = "operator BMC address — blank clears",
                                      width = "220px"),
                            cops_control_actions(
                              cops_action_button("oob_bmc_assign_save", "SAVE",
                                                 class = "btn btn-sm btn-success")),
                            span(class = "cops-muted", style = "margin-left:8px;",
                                 "canonical assignment — audited"))))
                  } else NULL))))
        }
      )
    } else NULL,

    # --- Shell -------------------------------------------------------------
    cops_section("Shell",
      p(class = "cops-muted",
        if (oob_on && "sol.open" %in% oob_caps)
          "SSH terminal (interactive shell). The SOL serial console is available in the Out-of-Band section above — it runs through the FreeIPMI provider as an explicit, audited console session."
        else
          "SSH terminal. Requires admin role."),
      div(class = "cops-control-grid",
        if (!is.null(agent_detail) &&
            nzchar(cops_or_dash(agent_detail$asset$ssh_host, ""))) {
          a <- agent_detail$asset
          cops_kv("Agent address", tagList(
            span(class = "cops-ds-value-mono",
                 sprintf("%s:%s", a$ssh_host,
                         cops_or_dash(a$ssh_port, "3835"))),
            cops_agent_prov_badge("agent+cops-validation", "verified")))
        } else NULL,
        cops_control_actions(
          cops_action_button("sol_open_ssh", "Open SSH Terminal",
                       class = "btn btn-sm btn-info")
        ),
        cops_kv("", uiOutput("sol_console_ui"))
      )
    )
  )
}

# Shared profile choices for commission and edit modals — derived from the
# canonical registry (COPS_PROFILE_KEYS order IS the selector order; no
# categories, no `auto` — auto is a policy, never a stored profile).
# "Other (custom)" is the documented free-text escape for devices outside
# the canonical set; unknown tokens are preserved, never reclassified.
COPS_PROFILE_CHOICES <- c(
  stats::setNames(COPS_PROFILE_KEYS,
                  vapply(COPS_PROFILE_KEYS, cops_profile_label,
                         character(1))),
  "Other (custom)" = "custom")

# Build rack name choices from the loaded layout.
cops_rack_choices <- function(layout) {
  racks <- if (!is.null(layout) && !is.null(layout$racks)) names(layout$racks) else character(0)
  if (length(racks) == 0) racks <- ""
  racks
}

cops_commission_modal <- function(rack, ru, height, rack_choices = character(0)) {
  # Placement editor: search finds canonical inventory rows that are Not
  # placed (server-side, bounded) — selecting one fills its live hostname.
  # A manual hostname/BMC still adds an offline/non-agent row.
  tagList(
    div(class = "cops-commission",
      div(class = "cops-commission-source",
        textInput("commission_row_search", "Place an existing row",
                  placeholder = "Search hostname / assigned or detected BMC…",
                  width = "100%"),
        uiOutput("commission_row_pick")),
      fluidRow(
        column(4, selectInput("commission_rack", "Rack",
                 choices = rack_choices, selected = rack, width = "100%")),
        column(4, numericInput("commission_ru", "RU", value = ru, min = 1,
                 width = "100%")),
        column(4, numericInput("commission_height", "Height (U)",
                 value = height, min = 1, step = 1, width = "100%"))
      ),
      uiOutput("commission_fit_msg"),
      fluidRow(
        column(12, selectInput("commission_profile", "Profile",
                 choices = COPS_PROFILE_CHOICES, selected = "gpu",
                 width = "100%"))
      ),
      uiOutput("commission_custom_profile"),
      textInput("commission_base", "Hostname", value = "",
                placeholder = "e.g. comp333", width = "100%"),
      uiOutput("commission_base_msg"),
      uiOutput("commission_names"),
      div(class = "cops-commission-note",
          "Remaining fields match Add Inventory Entry. Blank SSH-HOST",
          " auto-fills from the hostname. BMC IP is the canonical operator",
          " assignment (audited, preserved across heartbeats); the agent's",
          " detected address stays separate metadata."),
      textInput("commission_ssh_host", "SSH Host", value = "",
                placeholder = "defaults to hostname", width = "100%"),
      fluidRow(
        column(4, textInput("commission_bmc_ip", "BMC IP (assign)", value = "",
                            placeholder = "e.g. 10.0.0.1")),
        column(4, textInput("commission_bmc_user", "BMC User", value = "",
                            placeholder = "e.g. root")),
        column(4, textInput("commission_bmc_check", "BMC Check", value = "",
                            placeholder = "e.g. freeipmi_oob"))
      ),
      uiOutput("commission_bmc_ip_msg"),
      uiOutput("commission_result")
    )
  )
}

cops_edit_ru_modal <- function(node, rack, ru, height, kind = "server", node_class = "",
                              rack_choices = character(0),
                              group = "", group_choices = character(0)) {
  # Map the stored profile (node_class) to a dropdown selection — resolve
  # legacy tokens through the one normalizer; unknown values get the
  # "custom" free-text escape, never a silent reclassification.
  prof_norm <- cops_profile_normalize(node_class)
  prof_val <- if (nzchar(prof_norm) &&
                  prof_norm %in% unlist(COPS_PROFILE_CHOICES)) {
    prof_norm
  } else if (nzchar(node_class)) {
    "custom"
  } else {
    "gpu"
  }
  # Group assignment is operator-owned — the picker offers configured
  # groups plus a custom escape; it writes the registry's cluster field,
  # which collectors only fill when empty (assignment survives refresh).
  grp_val <- if (nzchar(group) && group %in% group_choices) group
             else if (nzchar(group)) "custom" else ""
  tagList(
    div(class = "cops-commission",
      textInput("edit_node_name", "Hostname",
                value = node, width = "240px"),
      selectInput("edit_ru_rack", "Rack",
                   choices = rack_choices,
                   selected = rack, width = "180px"),
      uiOutput("edit_ru_u_ui"),
      numericInput("edit_ru_height", "Height (U)",
                   value = height, min = 1, step = 1, width = "120px"),
      selectInput("edit_ru_profile", "Profile",
                   choices = COPS_PROFILE_CHOICES,
                   selected = prof_val, width = "180px"),
      uiOutput("edit_ru_custom_profile"),
      selectInput("edit_ru_group", "Group",
                   choices = c("(none)" = "", group_choices,
                               "Custom…" = "custom"),
                   selected = grp_val, width = "180px"),
      uiOutput("edit_ru_custom_group"),
      uiOutput("edit_ru_result")
    )
  )
}

cops_fmt_uptime <- function(seconds) {
  days <- floor(seconds / 86400)
  hours <- floor((seconds %% 86400) / 3600)
  sprintf("%d day%s %d hour%s", days, if (days == 1) "" else "s",
          hours, if (hours == 1) "" else "s")
}

cops_bmc_power_cap <- function(bmc) {
  # FreeIPMI OOB typed path: FRU nameplate wattage is the honest cap —
  # "RDNT" units are redundant so a single unit must carry the chassis
  # (cap = max unit rating); non-redundant units sum.
  tp <- cops_psu_info_typed(
    units = if (is.list(bmc$psu)) bmc$psu$units else NULL,
    sensors = if (is.list(bmc$sdr)) bmc$sdr$sensors else NULL,
    fru_devices = if (is.list(bmc$fru)) bmc$fru$devices else NULL)
  if (length(tp)) {
    rated <- suppressWarnings(vapply(tp, function(p)
      as.numeric(p$rated_w %||% NA), numeric(1)))
    rated <- rated[is.finite(rated)]
    if (length(rated)) {
      redundant <- any(grepl("rdnt|redundant", vapply(tp,
        function(p) cops_or_dash(p$model, ""), character(1)),
        ignore.case = TRUE))
      return(if (redundant) max(rated) else sum(rated))
    }
    powers <- suppressWarnings(vapply(tp, function(p)
      as.numeric(p$power_w %||% NA), numeric(1)))
    powers <- powers[is.finite(powers)]
    if (length(powers) > 1L) return(sum(powers))
  }
  sdr <- if (is.null(bmc$sdr) || !is.list(bmc$sdr)) list() else bmc$sdr
  raw <- if (!is.null(sdr$raw)) as.character(sdr$raw) else ""
  if (!nzchar(raw)) return(NA_real_)
  if (!exists("cops_psu_info", mode = "function")) return(NA_real_)
  psus <- cops_psu_info(raw)
  n <- length(psus)
  if (n == 0L) return(NA_real_)
  powers <- vapply(psus, function(p) cops_or_num(p$power_w, NA_real_), 0)
  if (!any(is.finite(powers))) return(NA_real_)
  # If only one PSU candidate and SDR does not explicitly mention psu/power supply,
  # the "Current 1/Voltage 1" pair is likely a chassis rail, not a per-PSU cap.
  has_psu <- isTRUE(sdr$has_psu) || grepl("(?i)psu|power supply", raw, perl = TRUE)
  if (n <= 1L && !has_psu) return(NA_real_)
  sum(powers, na.rm = TRUE)
}

cops_slurm_applicable <- function(node) {
  cl <- cops_or_dash(node$cluster, "")
  if (!nzchar(cl)) return(FALSE)
  cfg <- cops_load_clusters()
  if (is.null(cfg$clusters)) return(FALSE)
  for (c in cfg$clusters) {
    if (tolower(cops_or_dash(c$name, "")) == tolower(cl)) {
      return(identical(tolower(cops_or_dash(c$kind, "slurm")), "slurm"))
    }
  }
  FALSE
}

# --- drawer shell -----------------------------------------------------------

#' Header line summarizing operational context (rule 77/79).
cops_power_label <- function(node) {
  state <- tolower(cops_or_dash(node$bmc$power_state, "unknown"))
  switch(state,
         "on"   = list(text = "POWER ON",  kind = "good"),
         "off"  = list(text = "POWER OFF", kind = "bad"),
         "rebooting" = list(text = "REBOOTING", kind = "warn"),
         "bmc_unreachable" = list(text = "BMC UNREACHABLE", kind = "warn"),
         # Out-of-band BMC availability vocabulary — distinct from power
         # readings.  Collection happens over remote FreeIPMI LAN; failure
         # states describe the BMC path, never a local IPMI device.
         "agent_offline" = list(text = "AGENT OFFLINE", kind = "warn"),
         "hardware_unavailable" = list(text = "HARDWARE UNAVAILABLE", kind = "warn"),
         "oob_not_configured" = list(text = "NO BMC BINDING", kind = "warn"),
         "bmc_not_mapped" = list(text = "BMC NOT MAPPED", kind = "warn"),
         "credential_missing" = list(text = "MISSING CREDENTIAL PROFILE", kind = "warn"),
         "authentication_failed" = list(text = "BMC AUTHENTICATION FAILED", kind = "warn"),
         "insufficient_privilege" = list(text = "BMC PRIVILEGE INSUFFICIENT", kind = "warn"),
         "connection_timeout" = list(text = "BMC TIMEOUT", kind = "warn"),
         "bmc_busy" = list(text = "BMC BUSY", kind = "warn"),
         "unsupported_capability" = list(text = "BMC CAPABILITY UNSUPPORTED", kind = "warn"),
         "partial_response" = list(text = "BMC PARTIALLY AVAILABLE", kind = "warn"),
         "tool_missing" = list(text = "FREEIPMI MISSING", kind = "warn"),
         "device_missing" = list(text = "BMC PATH UNAVAILABLE", kind = "warn"),
         "permission_denied" = list(text = "BMC PERMISSION DENIED", kind = "warn"),
         "not_supported" = list(text = "BMC UNSUPPORTED", kind = "warn"),
         "unsupported" = list(text = "HARDWARE UNSUPPORTED", kind = "warn"),
         "timeout" = list(text = "BMC TIMEOUT", kind = "warn"),
         "command_failed" = list(text = "BMC QUERY FAILED", kind = "warn"),
         "stale" = list(text = "BMC DATA STALE", kind = "warn"),
         list(text = "POWER STATE UNAVAILABLE", kind = "warn"))
}

cops_node_header <- function(node, retired = FALSE, agent = NULL) {
  loc_info <- if (is.null(node$location)) list(rack = NULL, rack_unit = NULL) else node$location
  loc <- if (is.null(loc_info$rack)) "not placed"
         else sprintf("%s / U%s", loc_info$rack, loc_info$rack_unit)
  cluster <- cops_cluster_display(cops_or_dash(node$cluster, ""))
  cluster_raw <- cops_or_dash(node$cluster, "")
  cluster_color <- if (cops_cluster_exists(cluster_raw)) cops_cluster_color(cluster_raw) else "#6f7b90"
  pw <- cops_power_label(node)
  slurm_applicable <- cops_slurm_applicable(node)
  slurm_state <- cops_or_dash(cops_slurm_lookup(node$slurm$state), "\u2014")
  timestamps <- unlist(c(node$slurm$collected_at, node$ssh$collected_at,
                         node$bmc$collected_at), use.names = FALSE)
  timestamps <- timestamps[!is.na(timestamps) & nzchar(as.character(timestamps))]
  freshest <- if (length(timestamps)) max(as.character(timestamps)) else "not collected"

  div(class = "cops-ds-drawer-head cops-node-hero",
    div(class = "cops-node-hero-identity",
      div(class = "cops-node-hero-icon", icon("server")),
      div(
        div(class = "cops-node-eyebrow", "NODE OPERATIONS WORKSPACE"),
        div(class = "cops-ds-drawer-title",
          node$node,
          if (nzchar(cluster) && isTRUE(slurm_applicable)) span(class = "cops-node-cluster-label",
            style = sprintf("--node-cluster-color:%s;", cluster_color), cluster) else NULL),
        div(class = "cops-ds-drawer-sub",
          span(icon("location-dot"), loc),
          span(icon("microchip"), toupper(cops_or_dash(node$profile %||% node$type, "unknown profile"))),
          span(icon("clock"), paste("freshest source", freshest)))
      )),
    div(class = "cops-node-hero-status",
      div(class = "cops-ds-flex-row cops-ds-drawer-badges",
        if (isTRUE(retired)) cops_ds_pill("RETIRED ASSET", "muted") else NULL,
        cops_ds_pill(pw$text, cops_ds_state_kind(tolower(as.character(pw$text)))),
        cops_ds_pill_state(node$health$state),
        if (isTRUE(slurm_applicable))
          cops_ds_pill_state(slurm_state, text = paste("SLURM", slurm_state)) else NULL,
        cops_ds_pill_state(tolower(cops_or_dash(node$ssh$status, "")),
                          text = paste("AGENT", cops_short_status(node$ssh$status, 18))),
        cops_ds_pill_state(tolower(cops_or_dash(node$bmc$status, "")),
                          text = paste("BMC", cops_short_status(node$bmc$status, 18))),
        if (!is.null(agent) && exists("cops_agent_pill", mode = "function"))
          cops_agent_pill(cops_agent_status_label(agent$asset)) else NULL,
        if (isTRUE(slurm_applicable) &&
            length(node$slurm$active_jobs) > 0 && !is.null(node$slurm$active_jobs) && node$slurm$active_jobs[1] > 0)
          cops_ds_pill(sprintf("%s JOBS", node$slurm$active_jobs[1]), "info") else NULL),
      if (!isTRUE(retired)) {
        busy <- if (is.list(node$cops_busy)) node$cops_busy else list()
        refresh_busy <- isTRUE(busy$refresh)
        refresh_btn <- cops_action_button("node_refresh",
          if (refresh_busy) "REFRESHING" else "REFRESH NODE", icon = icon("sync"),
          class = "btn btn-xs btn-primary")
        if (refresh_busy) refresh_btn <- tagAppendAttributes(refresh_btn, disabled = "disabled")
        div(class = "cops-ds-drawer-actions",
          refresh_btn,
          if (refresh_busy)
            span(class = "cops-act-spin", icon("circle-notch", class = "fa-spin")) else NULL,
          cops_menu("Manage", icon = icon("gear"),
            trigger_class = "btn btn-xs btn-default",
            menu_label = "Node management actions",
            actionButton("edit_ru", "Edit layout", icon = icon("edit"),
                         class = "btn btn-xs btn-default"),
            cops_action_button("retire_node", "Retire asset", icon = icon("archive"),
                         class = "btn btn-xs btn-danger")))
      } else NULL),
    div(class = "cops-node-hero-accent")
  )
}

#' Read-only provenance panel appended to an archived node drawer.
cops_tab_retirement <- function(record) {
  retirement <- if (is.list(record$retirement)) record$retirement else list()
  rows <- if (is.list(record$inventory_rows)) record$inventory_rows else list()
  row <- if (length(rows)) rows[[1L]] else list()
  tagList(
    div(class = "cops-banner cops-banner-warn",
      strong("Read-only retired asset. "),
      "This record is excluded from active inventory, collection, topology, health totals, and operational actions."),
    cops_section("Retirement record",
      cops_kv("Status", cops_pill("RETIRED", "muted")),
      cops_kv("Retired at", cops_or_dash(retirement$retired_at, "unknown")),
      cops_kv("Retired by", cops_or_dash(retirement$retired_by, "unknown")),
      cops_kv("Reason", cops_or_dash(retirement$reason, "No reason supplied")),
      cops_kv("Asset ID", cops_or_dash(record$asset_id, "unknown"))
    ),
    cops_section("Final inventory assignment",
      cops_kv("Hostname", cops_or_dash(row$hostname, record$asset_name)),
      cops_kv("Rack / RU", sprintf("%s / U%s", cops_or_dash(row$rack, "—"), cops_or_dash(row$ru, "—"))),
      cops_kv("Height", if (nzchar(cops_or_dash(row$height, ""))) paste0(row$height, "U") else "—"),
      cops_kv("Cluster", cops_or_dash(row$cluster, "—")),
      cops_kv("Profile", cops_or_dash(row$profile %||% row$type, "—")),
      cops_kv("SSH host", cops_or_dash(row$ssh_host, "—")),
      cops_kv("BMC IP", cops_or_dash(row$bmc_ip, "—"))
    )
  )
}

#' Read-only systemd inventory from the most recent agent sweep.
cops_tab_services <- function(node) {
  discovery <- node[["services"]] %||% list(status = "UNKNOWN", services = list())
  services <- discovery[["services"]] %||% list()
  source_state <- toupper(cops_or_dash(discovery[["status"]], "UNKNOWN"))
  sources <- node[["sources"]] %||% list()
  checked <- cops_or_dash((sources[["ssh"]] %||% list())[["collected_at"]],
                          (node[["ssh"]] %||% list())[["collected_at"]])
  if (!length(services)) {
    return(tagList(
      div(class = "cops-banner cops-banner-info",
        strong("Read-only service inventory. "),
        "Service discovery is collected during the agent node sweep; rule monitoring uses a separate lightweight watched-service cache."),
      cops_ds_empty(paste0("No discovered services are available (", source_state, ")."))))
  }
  normalized <- lapply(services, function(service) {
    state <- toupper(cops_or_dash(service[["normalized_state"]], ""))
    if (!nzchar(state) && exists("cops_service_normalize_state", mode = "function")) {
      state <- cops_service_normalize_state(service[["load_state"]], service[["active_state"]],
        service[["sub_state"]], service[["unit_file_state"]], service[["result"]])
    }
    list(name = cops_or_dash(service[["service_name"]], "unknown.service"),
      state = cops_or_dash(state, "UNKNOWN"),
      active = cops_or_dash(service[["active_state"]], "—"),
      sub = cops_or_dash(service[["sub_state"]], "—"),
      load = cops_or_dash(service[["load_state"]], "—"),
      enabled = cops_or_dash(service[["unit_file_state"]], "—"),
      result = cops_or_dash(service[["result"]], "—"))
  })
  normalized <- normalized[order(vapply(normalized, function(row) row$name, ""))]
  rows <- lapply(normalized, function(row) tags$tr(
    tags$td(tags$code(row$name)),
    tags$td(cops_ds_pill(row$state, cops_status_kind(row$state))),
    tags$td(row$active), tags$td(row$sub), tags$td(row$load),
    tags$td(row$enabled), tags$td(cops_humanize_id(
      cops_or_dash(row$result, "—")))))
  tagList(
    div(class = "cops-banner cops-banner-info",
      strong("Read-only service inventory. "),
      paste0(length(normalized), " units discovered; last agent sweep ", cops_or_dash(checked, "unknown"), ".")),
    div(class = "cops-table-wrap",
      tags$table(class = "table table-condensed cops-ds-table cops-node-services-table",
        tags$thead(tags$tr(tags$th("Service"), tags$th("State"), tags$th("Active State"),
          tags$th("Sub State"), tags$th("Load State"), tags$th("Unit file"), tags$th("Result"))),
        tags$tbody(rows))))
}

#' Stable slug for a drawer tab value — used for lazy-body output ids.
cops_node_tab_slug <- function(value) {
  gsub("_+", "_", tolower(gsub("[^a-z0-9]+", "_", tolower(value))))
}

#' Drawer tab descriptors (P7 lazy loading).  Computes ONLY the cheap
#' per-node context (agent lookup + profile-driven visibility) and returns
#' a build closure per tab — no tab body is rendered until the closure is
#' invoked, so opening the drawer never calculates hidden tabs.
#'
#' Returns list(agent_detail = <registry asset or NULL>,
#'             tabs = list of list(value, icon, slug, build)).
cops_node_tab_specs <- function(node, telemetry = NULL, retired = FALSE,
                                retirement_record = NULL, actor = "") {
  slurm_applicable <- cops_slurm_applicable(node)
  agent_detail <- if (!isTRUE(retired) &&
                      exists("cops_agent_for_node", mode = "function")) {
    tryCatch(cops_agent_for_node(node$node), error = function(e) NULL)
  } else NULL
  agent_profile <- cops_profile_normalize(
    cops_or_dash(agent_detail$asset$profile, ""))
  is_vm_host_evidence <- function(a) {
    # Confirmed hypervisor operation from the agent's virt discovery
    # record (hv_active/kind=host), with a legacy-virt fallback: an old
    # agent's virt_json may carry only type/host marks, so a profile
    # value alone never qualifies.
    v <- tryCatch(jsonlite::fromJSON(cops_or_dash(a$virt_json, "{}")),
                  error = function(e) list())
    isTRUE(v$hv_active) || identical(tolower(cops_or_dash(v$kind, "")),
                                   "host") ||
      # Pre-v17 stored profile or a locked legacy pin — transition path
      # until the agent re-detects under detector schema v4.
      identical(tolower(cops_or_dash(a$profile, "")), "hypervisor")
  }
  # Profile-driven surfaces: non-scheduler roles never get Slurm tabs;
  # head/controller nodes get the cluster summary instead.
  non_slurm <- agent_profile %in% c("storage", "management",
                                    "oob", "dtn")
  slurm_tabs <- isTRUE(slurm_applicable) && !non_slurm
  is_head <- agent_profile %in% c("cluster-head", "controller")
  spec <- function(value, icon_name, build)
    list(value = value, icon = icon_name,
         slug = cops_node_tab_slug(value), build = build)
  tabs <- Filter(Negate(is.null), list(
    spec("Overview", "gauge-high",
         function() cops_tab_overview(node, agent_detail)),
    spec("Agent", "satellite-dish",
         function() cops_tab_agent(node, agent_detail, actor = actor)),
    if (is_head)
      spec("Cluster", "layer-group",
           function() cops_tab_cluster_summary(node, agent_detail))
    else NULL,
    if (identical(agent_profile, "cluster-login"))
      spec("Activity", "users",
           function() cops_tab_activity(
             node, agent_detail,
             permitted = cops_is_permitted(
               actor, COPS_PERMISSIONS$user.activity.read)))
    else NULL,
    # VM surface keys on CONFIRMED virt-host evidence, not a profile —
    # a hypervisor host may carry any operational role.
    if (isTRUE(is_vm_host_evidence(agent_detail$asset)))
      spec("Virtual Machines", "layer-group",
           function() cops_tab_vms(
             node, agent_detail,
             permitted = cops_is_permitted(actor, COPS_PERMISSIONS$vm.read)))
    else NULL,
    if (!isTRUE(retired))
      spec("History", "clock-rotate-left", function() cops_tab_history(node))
    else NULL,
    spec("Topology", "network-wired",
         function() cops_tab_topology(node, telemetry, read_only = retired)),
    if (isTRUE(slurm_tabs))
      spec("Cluster / Groups", "layer-group", function() cops_tab_slurm(node))
    else
      spec("Group", "layer-group", function() cops_tab_hardware_group(node)),
    if (isTRUE(slurm_tabs))
      spec("Jobs", "briefcase", function() cops_tab_jobs(node))
    else NULL,
    spec("Services", "gears", function() cops_tab_services(node)),
    spec("SEL", "list", function() {
      if (isTRUE(retired)) {
        result <- cops_sel_from_node(node)
        if (is.null(result))
          return(cops_ds_empty(
                     "No archived SEL evidence in the final snapshot."))
        cops_render_sel(result, node$node, read_only = TRUE)
      } else cops_tab_sel(node)
    }),
    if (isTRUE(retired))
      spec("Retirement", "archive",
           function() cops_tab_retirement(retirement_record))
    else
      spec("Maintenance", "screwdriver-wrench",
           function() cops_tab_console(node, agent_detail, actor = actor))
  ))
  list(agent_detail = agent_detail, tabs = tabs)
}

#' Full node drawer with tabs (rule 17, plus Console listed as Phase 6).
#'
#' The Agent surface is a normal drawer tab, not a separate drawer — the
#' registry asset is resolved once here and shared by the Agent, Activity
#' and Virtual Machines tabs (profile-driven visibility).
#'
#' lazy = TRUE emits an empty uiOutput + skeleton per tab instead of the
#' rendered body; app_server fills each body on first activation
#' (load-once per drawer session).  lazy = FALSE keeps the historical
#' eager render used by tests and the static retired-asset modal.
cops_node_drawer <- function(node, telemetry = NULL, selected_tab = "Overview",
                             retired = FALSE, retirement_record = NULL,
                             actor = "", lazy = FALSE, lazy_prefix = "node_lazy_") {
  spec <- cops_node_tab_specs(node, telemetry, retired = retired,
                              retirement_record = retirement_record,
                              actor = actor)
  # selected_tab may name a tab this node's spec doesn't have — a stale
  # node_active_tab carried from another node, or a ?nodeTab= deep link
  # pointing at a conditional tab.  An unmatched `selected` renders the
  # strip with no active pane; fall back to Overview instead.
  if (!selected_tab %in% vapply(spec$tabs, `[[`, "", "value"))
    selected_tab <- "Overview"
  node_tab <- function(sp) {
    # lazy: the SELECTED tab renders eagerly (it is not a hidden tab);
    # every other pane is a placeholder filled on first activation.
    body <- if (isTRUE(lazy) && !identical(sp$value, selected_tab)) {
      tagList(
        uiOutput(paste0(lazy_prefix, sp$slug),
                 class = paste0("cops-tab-lazy-", sp$slug)),
        div(class = "cops-tab-loading",
            div(class = "cops-spinner"), span("Loading…")))
    } else sp$build()
    tabPanel(title = tagList(icon(sp$icon), span(sp$value)), value = sp$value,
             div(class = "cops-node-tab-pane", body))
  }
  tabs <- lapply(spec$tabs, node_tab)
  tagList(
    # The drawer re-renders in place on node_data updates (e.g. REFRESH
    # completion): the swap drops whichever child held focus, and the
    # Bootstrap modal's Escape-to-close binding lives on the modal element —
    # unreachable once focus falls to <body>.  Refocus the modal container
    # when focus was lost outside it (never steals focus from an in-modal
    # input).
    tags$script(HTML(paste0(
      "(function(){var m=document.getElementById('shiny-modal');",
      "if(m&&!m.contains(document.activeElement))m.focus();})();"))),
    # Report drawer dismissal once: without it, server-side drawer state
    # (node_data/current_node) survives close, the uiOutput keeps the
    # stale render cached, and the NEXT open's bind receives the old
    # node's DOM — replaced by the fresh render mid-interaction (eaten
    # clicks, dropped element state).
    tags$script(HTML(paste0(
      "(function(){if(window.__copsNodeDrawerDismissBound)return;",
      "window.__copsNodeDrawerDismissBound=true;",
      "if(!window.jQuery||!window.Shiny)return;",
      "jQuery(document).on('hidden.bs.modal',function(e){",
      "var m=e.target;",
      "if(!(m&&m.querySelector&&m.querySelector('#node_drawer_live')))return;",
      "var w=m.querySelector('[data-cops-drawer-node]');",
      "Shiny.setInputValue('cops_node_drawer_dismissed',",
      "{node:w?w.getAttribute('data-cops-drawer-node'):'',nonce:Math.random()},",
      "{priority:'event'});});})();"))),
    # Tab-strip usability: the horizontal-scroll tabset can open with the
    # active tab offscreen (deep-linked selected_tab), and Bootstrap
    # nav-tabs have no arrow-key contract.  Keep the active tab onscreen
    # on bind + after every activation, and give the strip the tablist
    # Left/Right roving pattern (focus + activate).
    tags$script(HTML(paste0(
      "(function(){",
      "function scrollActive(){var a=document.querySelector(",
      "'.cops-node-tabs .nav-tabs > li.active > a');",
      "if(a&&a.scrollIntoView)a.scrollIntoView({block:'nearest',inline:'nearest'});}",
      "if(window.requestAnimationFrame)requestAnimationFrame(scrollActive);",
      "else setTimeout(scrollActive,0);",
      "if(window.__copsNodeTabNavBound)return;",
      "window.__copsNodeTabNavBound=true;",
      "document.addEventListener('click',function(e){",
      "var a=e.target&&e.target.closest?e.target.closest(",
      "'.cops-node-tabs .nav-tabs > li > a'):null;",
      "if(a)setTimeout(scrollActive,50);});",
      "document.addEventListener('shown.bs.tab',function(e){",
      "if(e.target&&e.target.closest&&e.target.closest('.cops-node-tabs'))",
      "scrollActive();});",
      "document.addEventListener('keydown',function(e){",
      "if(e.key!=='ArrowRight'&&e.key!=='ArrowLeft')return;",
      "var a=e.target&&e.target.closest?e.target.closest(",
      "'.cops-node-tabs .nav-tabs > li > a'):null;",
      "if(!a)return;",
      "var ul=a.closest('ul');if(!ul)return;",
      "var lis=ul.querySelectorAll(':scope > li');",
      "var arr=Array.prototype.slice.call(lis);",
      "var idx=arr.indexOf(a.parentNode);if(idx<0)return;",
      "var n=arr.length;if(n<2)return;",
      "var nx=arr[(idx+(e.key==='ArrowRight'?1:-1)+n)%n];",
      "var link=nx&&nx.querySelector('a');if(!link)return;",
      "e.preventDefault();link.focus();link.click();});})();"))),
    div(class = "cops-node-workspace",
      cops_node_header(node, retired = retired, agent = spec$agent_detail),
      div(class = "cops-ds-tabs cops-node-tabs",
        do.call(tabsetPanel, c(list(id = "node_tabs", type = "tabs", selected = selected_tab), tabs))))
  )
}

#' Hardware group tab for non-Slurm node groups.
cops_tab_hardware_group <- function(node) {
  if (is.null(node$cluster) || !nzchar(as.character(node$cluster))) {
    return(div(class = "cops-ds-empty", "No hardware group assigned."))
  }
  cfg <- cops_load_clusters()
  cl <- NULL
  for (c in cfg$clusters) {
    if (!is.null(c$name) && tolower(c$name) == tolower(as.character(node$cluster))) {
      cl <- c
      break
    }
  }
  if (is.null(cl) || !isTRUE(tolower(cl$kind %||% "slurm") == "none")) {
    return(div(class = "cops-ds-empty", "This node is not in a hardware group."))
  }
  color <- cl$color %||% "#2F6E8F"
  tagList(
    div(class = "cops-ds-section",
      h4(cl$public_name %||% cl$name),
      p(strong("Group type: "), "Hardware (non-Slurm)"),
      div(class = "cops-color-swatch",
          style = sprintf("display:inline-block; width:40px; height:24px; background:%s; border:1px solid #555; border-radius:3px;", color)),
      p(class = "cops-muted", "Nodes in this group are managed through enrolled Target Agents.")
    )
  )
}
