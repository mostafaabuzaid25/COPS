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
ksl_metric_span <- function(m, unit = NULL, digits = 1, na_text = "no data") {
  if (is.null(m)) return(span(class = "ksl-na", na_text))
  # Plain scalars (already-unwrapped values) are accepted for convenience.
  if (!is.list(m)) {
    return(span(class = "ksl-value", ksl_fmt_num(m, unit, digits)))
  }
  status <- if (is.null(m$status)) "unknown" else m$status
  if (identical(status, "ok")) {
    value <- m$value
    if (is.null(value)) return(span(class = "ksl-na", na_text))
    unit_use <- if (!is.null(unit)) unit else m$unit
    # The API stores memory in MB; ksl_fmt_num converts it to GB on display.
    if (identical(m$unit, "MB")) {
      unit_use <- "MB"
    }
    txt <- ksl_fmt_num(value, unit_use, digits)
    return(span(class = "ksl-value", txt))
  }
  label <- switch(status,
    "unsupported"           = "not supported",
    "not_collected"         = "not collected",
    "powered_off"           = "powered off",
    "bmc_unreachable"       = "BMC unreachable",
    "ssh_unreachable"       = "SSH unreachable",
    "unreachable"           = "unreachable",
    "authentication_failed" = "SSH auth failed",
    "host_key_error"        = "SSH host key error",
    "timeout"               = "timed out",
    "connection_refused"    = "SSH refused",
    "network_unreachable"   = "network unreachable",
    "dns_failure"           = "DNS failure",
    "service_error"         = "SSH service error",
    "driver_error"          = "driver error",
    status)
  detail <- if (!is.null(m$detail)) m$detail else NULL
  span(class = "ksl-na", title = detail, label)
}

ksl_fmt_num <- function(value, unit = NULL, digits = 1) {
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
ksl_metric_value <- function(m) {
  if (is.null(m)) return(NA_real_)
  if (is.list(m)) {
    if (!is.null(m$status) && !m$status %in% c("ok")) return(NA_real_)
    m <- m$value
  }
  value <- suppressWarnings(as.numeric(m)[1])
  if (!length(value) || !is.finite(value)) NA_real_ else value
}

# Horizontal meter for bounded quantities.  Text remains visible so the
# interface never relies on colour or bar length alone.
ksl_progress_metric <- function(m, unit = "percent", max_value = 100,
                                digits = 1, palette = "load") {
  value <- ksl_metric_value(m)
  if (!is.finite(value)) return(ksl_metric_span(m, unit, digits))
  pct <- max(0, min(100, value / max_value * 100))
  tone <- if (identical(palette, "activity")) "activity" else if (pct >= 90) {
    "bad"
  } else if (pct >= 75) "warn" else "good"
  div(class = "ksl-meter",
    div(class = "ksl-meter-head",
      span(class = "ksl-meter-value", ksl_fmt_num(value, unit, digits)),
      span(class = "ksl-meter-scale", sprintf("of %s", ksl_fmt_num(max_value, unit, 0)))),
    div(class = "ksl-meter-track", role = "progressbar",
        `aria-valuenow` = round(value, digits), `aria-valuemin` = 0,
        `aria-valuemax` = max_value,
      div(class = paste("ksl-meter-fill", paste0("ksl-meter-", tone)),
          style = sprintf("width: %.1f%%", pct))))
}

ksl_reading_kind <- function(value, warn, bad) {
  if (!is.finite(value)) return("muted")
  if (value >= bad) "bad" else if (value >= warn) "warn" else "good"
}

# Compact radial instrument used for live fan RPM. RPM limits vary by server,
# so the arc is a scale indicator, not a health assertion; zero is highlighted.
ksl_fan_gauge <- function(fan, scale_max = 24000) {
  rpm <- suppressWarnings(as.numeric(fan$rpm)[1])
  if (!length(rpm) || !is.finite(rpm)) rpm <- NA_real_
  pct <- if (is.finite(rpm)) max(0, min(100, rpm / scale_max * 100)) else 0
  kind <- if (!is.finite(rpm)) "muted" else if (rpm <= 0) "bad" else "activity"
  div(class = "ksl-gauge-card",
    div(class = paste("ksl-radial-gauge", paste0("ksl-gauge-", kind)),
        style = sprintf("--gauge-pct: %.1f", pct),
      div(class = "ksl-gauge-center",
        span(class = "ksl-gauge-value", if (is.finite(rpm)) format(round(rpm), big.mark = ",") else "—"),
        span(class = "ksl-gauge-unit", "RPM"))),
    div(class = "ksl-gauge-label", ksl_or_dash(fan$name, "Fan")))
}

ksl_progress_pair <- function(value, total, unit = NULL, digits = 0,
                              palette = "activity") {
  value_n <- suppressWarnings(as.numeric(value)[1])
  total_n <- suppressWarnings(as.numeric(total)[1])
  if (!is.finite(value_n) || !is.finite(total_n) || total_n <= 0)
    return(span(class = "ksl-na", "not available"))
  ksl_progress_metric(value_n, unit = unit, max_value = total_n,
                      digits = digits, palette = palette)
}

ksl_slurm_duration_seconds <- function(x) {
  value <- trimws(ksl_or_dash(x, ""))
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

ksl_job_runtime_meter <- function(runtime, time_limit = NULL, time_left = NULL,
                                  fallback_hours = as.numeric(Sys.getenv("KSL_JOB_RUNTIME_LIMIT_HOURS", "48"))) {
  elapsed <- ksl_slurm_duration_seconds(runtime)
  reserved_s <- ksl_slurm_duration_seconds(time_limit)
  dynamic_limit <- is.finite(reserved_s) && reserved_s > 0
  if (!is.finite(fallback_hours) || fallback_hours <= 0) fallback_hours <- 48
  limit_hours <- if (dynamic_limit) reserved_s / 3600 else fallback_hours
  if (!is.finite(elapsed)) return(ksl_or_dash(runtime))
  limit_s <- limit_hours * 3600
  pct <- elapsed / limit_s * 100
  tone <- if (pct >= 100) "bad" else if (pct >= 80) "warn" else "activity"
  div(class = "ksl-job-runtime",
    div(class = "ksl-job-runtime-text",
      span(ksl_or_dash(runtime)),
      if (pct >= 100) ksl_pill(sprintf("OVER %s", if (dynamic_limit) ksl_or_dash(time_limit) else sprintf("%dH", round(limit_hours))), "bad")
      else span(class = "ksl-muted", sprintf("%d%% of %s%s", round(pct),
        if (dynamic_limit) ksl_or_dash(time_limit) else sprintf("%dh", round(limit_hours)),
        if (dynamic_limit) " reserved" else " default"))),
    div(class = "ksl-meter-track", role = "progressbar",
        `aria-valuenow` = round(elapsed / 3600, 1), `aria-valuemin` = 0,
        `aria-valuemax` = limit_hours,
      div(class = paste("ksl-meter-fill", paste0("ksl-meter-", tone)),
          style = sprintf("width: %.1f%%", max(1, min(100, pct))))))
}

ksl_fmt_age <- function(seconds) {
  if (is.null(seconds) || !is.numeric(seconds)) return("?")
  if (seconds < 60) return(sprintf("%ds ago", round(seconds)))
  mins <- floor(seconds / 60); secs <- round(seconds %% 60)
  if (mins < 60) return(sprintf("%dm %02ds ago", mins, secs))
  sprintf("%dh %02dm ago", floor(mins / 60), mins %% 60)
}

ksl_or_dash <- function(x, dash = "\u2014") {
  if (is.null(x) || length(x) == 0) return(dash)
  if (is.character(x) && !nzchar(x[1])) return(dash)
  as.character(x[1])
}

#' Two-column definition row.
ksl_kv <- function(label, value) {
  div(class = "ksl-kv",
    div(class = "ksl-kv-key", label),
    div(class = "ksl-kv-val", value))
}

#' Two-column control row for the node drawer action sections.
#' Pairs a fixed-width label with a value/input in the second column.
ksl_control_row <- function(label, value) {
  div(class = "ksl-control-row",
    div(class = "ksl-control-label", label),
    div(class = "ksl-control-value", value))
}

#' Wrap a set of action buttons so they start at the second column.
ksl_control_actions <- function(...) {
  div(class = "ksl-control-actions",
    div(class = "ksl-action-row", ...))
}

ksl_section <- function(title, ...) {
  div(class = "ksl-section", div(class = "ksl-section-title", title), ...)
}

#' Status pill with text (never colour alone).
ksl_pill <- function(text, kind = "neutral", color = NULL) {
  style <- if (is.null(color)) "" else sprintf("background:%s;border-color:%s;color:#fff;", color, color)
  span(class = paste0("ksl-pill ksl-pill-", kind),
       style = if (nzchar(style)) style else NULL,
       text)
}

ksl_status_kind <- function(status) {
  if (is.null(status) || length(status) == 0 || is.na(status)) return("muted")
  switch(as.character(status),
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
    "authentication_failed" = "warn",
    "bad")
}

#' Compact source status used by the inventory table.
ksl_inventory_status <- function(source) {
  if (is.null(source) || !is.list(source)) return(list(label = "MISSING", kind = "muted"))
  status <- ksl_or_dash(source$status, ksl_or_dash(source$state, "missing"))
  if (!is.null(source$power_state)) {
    power <- tolower(ksl_or_dash(source$power_state, "unknown"))
    status <- switch(power, on = "POWER ON", off = "POWER OFF",
                     bmc_unreachable = "BMC UNREACHABLE", "POWER UNKNOWN")
  } else {
    status <- toupper(gsub("_", " ", status))
  }
  list(label = status, kind = ksl_status_kind(tolower(ksl_or_dash(source$status, source$state))))
}

# --- tab: Overview ----------------------------------------------------------

ksl_tab_overview <- function(node) {
  slurm <- if (is.null(node$slurm)) list() else node$slurm
  gpu <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  hw <- if (is.null(node$hardware)) list() else node$hardware
  os <- if (is.null(node$os)) list() else node$os
  health <- if (is.null(node$health)) list(state = "UNKNOWN", reasons = list()) else node$health
  sources <- if (is.null(node$sources)) list(ipmi = list(state = "missing"), ssh = list(state = "missing"), slurm = list(state = "missing")) else node$sources
  loc <- if (is.null(node$location) || is.null(node$location$rack)) {
    "unracked"
  } else sprintf("%s / U%s", node$location$rack, node$location$rack_unit)

  has_gpu <- isTRUE(node$has_gpu) && isTRUE(!is.null(gpu$status) && identical(gpu$status, "ok"))

  # Lifecycle / retirement: data not yet collected in COPS, so be explicit.
  retire_block <- ksl_ds_card(title = "Lifecycle & Retirement", compact = TRUE,
    ksl_ds_alert("No retirement assessment is available for this node. Lifecycle analysis is generated from the Data Center Report.", kind = "info")
  )

  gpu_card <- if (has_gpu) {
    ksl_ds_card(title = "GPU", compact = TRUE,
      ksl_ds_dl(
        ksl_ds_kv("GPU count", ksl_ds_default(gpu$count)),
        ksl_ds_kv("GPU model", ksl_ds_default(gpu$model)),
        ksl_ds_kv("Utilization",
          ksl_ds_progress(ksl_metric_value(gpu$utilization_pct), max_value = 100, unit = "percent")),
        ksl_ds_kv("Temperature (max)",
          ksl_ds_progress(suppressWarnings(as.numeric(gpu$temperature_max_c)[1]),
                          max_value = 100, unit = "C")),
        ksl_ds_kv("Power (total)",
          ksl_ds_progress(ksl_metric_value(gpu$power_total_w), max_value = 5000, unit = "W"))
      )
    )
  } else NULL

  identity_card <- ksl_ds_card(title = "Identity & Hardware", compact = TRUE,
    ksl_ds_dl(
      ksl_ds_kv("Node", node$node),
      ksl_ds_kv("Rack / RU", loc),
      ksl_ds_kv("Cluster", ksl_or_dash(node$cluster)),
      ksl_ds_kv("Type", ksl_or_dash(node$type)),
      if (!is.null(node$type_source) && nzchar(node$type_source))
        ksl_ds_kv("Type source", ksl_or_dash(node$type_source)) else NULL,
      if (!is.null(node$type_conflict))
        ksl_ds_kv("Type conflict", span(class = "ksl-ds-text-warn", node$type_conflict)) else NULL,
      ksl_ds_kv("Manufacturer", ksl_ds_default(hw$manufacturer)),
      ksl_ds_kv("Model", ksl_ds_default(hw$model)),
      ksl_ds_kv("Serial", ksl_ds_default(hw$serial)),
      ksl_ds_kv("BIOS version", ksl_ds_default(hw$bios_version))
    )
  )

  utilization_card <- ksl_ds_card(title = "Utilization", compact = TRUE,
    ksl_ds_dl(
      ksl_ds_kv("CPU usage",
        ksl_ds_progress(ksl_metric_value(os$cpu_pct), max_value = 100, unit = "percent", kind = "good")),
      ksl_ds_kv("Memory usage",
        ksl_ds_progress(ksl_metric_value(os$memory_pct), max_value = 100, unit = "percent", kind = "info")),
      ksl_ds_kv("Total RAM", ksl_metric_span(os$memory_total_mb, digits = 0)),
      ksl_ds_kv("Available RAM", ksl_metric_span(os$memory_available_mb, digits = 0)),
      ksl_ds_kv("CPU cores", ksl_metric_span(os$ncpu, digits = 0)),
      ksl_ds_kv("Load (1m)", ksl_metric_span(os$load_1, digits = 2)),
      ksl_ds_kv("Load (5m)", ksl_metric_span(os$load_5, digits = 2)),
      ksl_ds_kv("Load (15m)", ksl_metric_span(os$load_15, digits = 2)),
      ksl_ds_kv("Uptime", if (!is.null(os$uptime_s) && !is.null(os$uptime_s$value))
        ksl_fmt_uptime(os$uptime_s$value) else "\u2014"),
      ksl_ds_kv("CPU allocated", sprintf("%s / %s",
        ksl_or_dash(slurm$cpu_allocated), ksl_or_dash(slurm$cpu_total)))
    )
  )

  power_card <- ksl_ds_card(title = "Power", compact = TRUE,
    ksl_ds_dl(
      ksl_ds_kv("Server power",
        ksl_ds_progress(ksl_metric_value(bmc$power_w), max_value = 5000, unit = "W", kind = "good")),
      ksl_ds_kv("Power state", ksl_or_dash(bmc$power_state))
    )
  )

  thermal_card <- ksl_ds_card(title = "Thermal", compact = TRUE,
    ksl_ds_dl(
      ksl_ds_kv("Inlet temperature",
        ksl_ds_progress(ksl_metric_value(bmc$inlet_temp_c), max_value = 50, unit = "C", kind = "good")),
      ksl_ds_kv("CPU temp (max)",
        ksl_ds_progress(ksl_metric_value(bmc$cpu_temp_max_c), max_value = 100, unit = "C", kind = "good"))
    )
  )

  sources_card <- ksl_ds_card(title = "Data sources", compact = TRUE,
    ksl_ds_dl(
      ksl_ds_kv("BMC telemetry collected", ksl_or_dash(bmc$collected_at, "not collected")),
      ksl_ds_kv("IPMI source state", ksl_ds_pill_state(sources$ipmi$state)),
      ksl_ds_kv("SSH source state", ksl_ds_pill_state(sources$ssh$state)),
      ksl_ds_kv("Slurm source state", ksl_ds_pill_state(sources$slurm$state))
    )
  )

  tagList(
    div(class = "ksl-ds-drawer-body",
      ksl_ds_kpi_grid(
        ksl_ds_kpi("Health", toupper(ksl_or_dash(health$state, "UNKNOWN")),
                   kind = ksl_ds_state_kind(ksl_or_dash(health$state, ""))),
        ksl_ds_kpi("Power", toupper(ksl_or_dash(node$power, "UNKNOWN")),
                   note = ksl_or_dash(bmc$power_state), kind = ksl_ds_state_kind(tolower(ksl_or_dash(node$power, "")))),
        ksl_ds_kpi("Slurm", toupper(ksl_or_dash(ksl_slurm_lookup(slurm$state), "\u2014")),
                   kind = ksl_ds_state_kind(tolower(ksl_or_dash(ksl_slurm_lookup(slurm$state), "")))),
        ksl_ds_kpi("SSH", ksl_short_status(node$ssh$status, 22),
                   kind = ksl_ds_state_kind(tolower(ksl_or_dash(node$ssh$status, "")))),
        ksl_ds_kpi("BMC", toupper(ksl_or_dash(bmc$status, "UNKNOWN")),
                   kind = ksl_ds_state_kind(tolower(ksl_or_dash(bmc$status, "")))),
        if (length(slurm$active_jobs) > 0 && !is.null(slurm$active_jobs) && slurm$active_jobs[1] > 0)
          ksl_ds_kpi("Active jobs", as.integer(slurm$active_jobs[1]), kind = "info") else NULL,
        if (has_gpu) ksl_ds_kpi("GPU count", as.integer(gpu$count), kind = "info") else NULL
      ),
      retire_block,
      ksl_ds_grid(cols = 2, identity_card, utilization_card),
      if (!is.null(gpu_card)) ksl_ds_grid(cols = 1, gpu_card) else NULL,
      ksl_ds_grid(cols = 2, power_card, thermal_card),
      sources_card
    )
  )
}

# --- tab: Slurm -------------------------------------------------------------

ksl_tab_slurm <- function(node) {
  slurm <- node$slurm
  if (!identical(slurm$status, "ok")) {
    return(div(class = "ksl-empty",
               sprintf("Slurm data unavailable (%s)", ksl_or_dash(slurm$status))))
  }
  flags <- if (length(slurm$state_flags) > 0)
    paste(unlist(slurm$state_flags), collapse = ", ") else "\u2014"

  tagList(
    ksl_section("Scheduler state",
      ksl_kv("State", ksl_pill(ksl_slurm_abbreviate(ksl_slurm_lookup(slurm$state)),
                               ksl_status_kind(slurm$state))),
      ksl_kv("Base state", ksl_pill(ksl_slurm_abbreviate(slurm$state_base),
                                     ksl_status_kind(slurm$state_base))),
      ksl_kv("Flags", if (length(slurm$state_flags) > 0)
        tagList(lapply(unlist(slurm$state_flags), function(x) ksl_pill(x, "neutral"))) else NULL),
      ksl_kv("Reason", ksl_or_dash(slurm$reason)),
      if (!is.null(slurm$reason_set_by))
        ksl_kv("Reason set by", sprintf("%s at %s", slurm$reason_set_by,
                                        ksl_or_dash(slurm$reason_set_at)))
      else NULL,
      if (!is.null(slurm$safe_for_maintenance))
        ksl_kv("Maintenance", if (isTRUE(slurm$safe_for_maintenance))
          ksl_pill("DRAIN \u2014 SAFE FOR MAINTENANCE", "good")
          else ksl_pill("DRAINING \u2014 jobs still running", "warn"))
      else NULL,
      ksl_kv("Partitions", if (length(slurm$partitions) > 0)
        tagList(lapply(unlist(slurm$partitions), function(x) ksl_pill(x, "neutral"))) else NULL)
    ),
    ksl_section("Resources",
      ksl_kv("CPU allocated", ksl_progress_pair(slurm$cpu_allocated, slurm$cpu_total)),
      ksl_kv("CPU load", ksl_or_dash(slurm$cpu_load)),
      ksl_kv("Memory allocated", ksl_progress_pair(slurm$memory_allocated_mb,
        slurm$memory_total_mb, unit = "MB", digits = 0)),
      ksl_kv("Memory free (node)", ksl_fmt_num(slurm$memory_free_mb, "MB", 1)),
      ksl_kv("GRES", ksl_or_dash(slurm$gres)),
      ksl_kv("GPUs allocated", if (is.null(slurm$gpu_total))
        span(class = "ksl-na", "no GPUs on this node")
        else ksl_progress_pair(slurm$gpu_allocated, slurm$gpu_total))
    ),
    ksl_section("Activity",
      ksl_kv("Active jobs", ksl_pill(sprintf("%s ACTIVE", ksl_or_dash(slurm$active_jobs)),
                                      if (isTRUE(slurm$active_jobs > 0)) "neutral" else "muted")),
      ksl_kv("Active users", if (length(slurm$users) > 0)
        paste(unlist(slurm$users), collapse = ", ") else "\u2014"),
      ksl_kv("Slurm version", ksl_or_dash(slurm$slurm_version)),
      ksl_kv("Boot time", ksl_or_dash(slurm$boot_time)),
      ksl_kv("slurmd started", ksl_or_dash(slurm$slurmd_start_time)),
      ksl_kv("slurmd process", ksl_metric_span(node$os$slurmd))
    )
  )
}

# --- tab: Jobs --------------------------------------------------------------

#' Jobs table for the selected node (rule 20). Job IDs are clickable (rule 21).
ksl_jobs_table <- function(jobs) {
  if (is.null(jobs) || length(jobs) == 0) {
    return(div(class = "ksl-empty", "No running jobs on this node"))
  }
  rows <- lapply(jobs, function(j) {
    tags$tr(
      tags$td(tags$a(href = "#", class = "ksl-joblink",
        onclick = sprintf("Shiny.setInputValue('job_click','%s',{priority:'event'}); return false;",
                          ksl_js_string(ksl_or_dash(j$job_id))),
        ksl_or_dash(j$job_id))),
      tags$td(ksl_pill(ksl_or_dash(j$user), "neutral")),
      tags$td(ksl_pill(ksl_or_dash(j$account), "muted")),
      tags$td(class = "ksl-jobname", title = ksl_or_dash(j$name),
              ksl_truncate(ksl_or_dash(j$name), 40)),
      tags$td(ksl_pill(ksl_or_dash(j$state),
                       if (j$state %in% c("RUNNING", "COMPLETING")) "good" else "warn")),
      tags$td(ksl_job_runtime_meter(j$runtime, j$time_limit, j$time_left)),
      tags$td(ksl_or_dash(j$cpus)),
      tags$td(ksl_pill(ksl_or_dash(j$partition), "neutral")),
      tags$td(if (is.null(j$gres) || !nzchar(j$gres)) NULL else ksl_pill(j$gres, "neutral"))
    )
  })
  tags$table(class = "ksl-table",
    tags$thead(tags$tr(
      tags$th("Job ID"), tags$th("User"), tags$th("Account"), tags$th("Job Name"),
      tags$th("State"), tags$th("Runtime"), tags$th("CPUs"),
      tags$th("Partition"), tags$th("GRES"))),
    tags$tbody(rows))
}

ksl_truncate <- function(text, width) {
  text <- as.character(text)
  if (nchar(text) <= width) return(text)
  paste0(substr(text, 1, width - 1), "\u2026")
}

ksl_tab_jobs <- function(node) {
  jobs <- node$jobs
  summary_line <- if (length(jobs) > 0) {
    users <- unique(unlist(lapply(jobs, function(j) j$user)))
    sprintf("%d job%s from %d user%s", length(jobs),
            if (length(jobs) == 1) "" else "s",
            length(users), if (length(users) == 1) "" else "s")
  } else "No running jobs"
  tagList(
    ksl_section(summary_line, ksl_jobs_table(jobs))
  )
}

# --- tab: GPU ---------------------------------------------------------------

#' A labeled progress bar with the numeric value rendered as an overlay on
#' the track (not inside the fill), plus an optional status badge.
#'
#' This design ensures the value text is NEVER clipped regardless of fill
#' width: the text is a sibling of the fill, positioned absolutely on the
#' track.  The text uses a strong text-shadow for contrast against both the
#' colored fill and the dark track background.
ksl_gpu_bar <- function(label, value, max_value = 100, unit = "percent",
                        digits = 0, palette = "load", badge = NULL,
                        badge_kind = "neutral") {
  if (!is.finite(value)) {
    return(div(class = "ksl-gpu-metric",
      div(class = "ksl-gpu-metric-head",
        span(class = "ksl-gpu-metric-label", label),
        ksl_pill("NO DATA", "muted")),
      div(class = "ksl-gpu-bar-track ksl-gpu-bar-empty",
        span(class = "ksl-gpu-bar-text ksl-gpu-bar-text-muted", "—"))))
  }
  pct <- max(0, min(100, value / max_value * 100))
  tone <- if (identical(palette, "activity")) "activity" else if (pct >= 90) {
    "bad"
  } else if (pct >= 75) "warn" else "good"
  val_text <- ksl_fmt_num(value, unit, digits)
  max_text <- ksl_fmt_num(max_value, unit, 0)
  div(class = "ksl-gpu-metric",
    div(class = "ksl-gpu-metric-head",
      span(class = "ksl-gpu-metric-label", label),
      if (!is.null(badge)) ksl_pill(badge, badge_kind) else NULL),
    div(class = "ksl-gpu-bar-track", role = "progressbar",
        `aria-valuenow` = round(value, digits), `aria-valuemin` = 0,
        `aria-valuemax` = max_value,
      div(class = paste("ksl-gpu-bar-fill", paste0("ksl-meter-", tone)),
          style = sprintf("width: %.1f%%", pct)),
      span(class = "ksl-gpu-bar-text", val_text),
      span(class = "ksl-gpu-bar-max", max_text)))
}

#' Compact inline GPU bar for use inside ksl_kv (no label row — the ksl_kv
#' key already provides the label).  Renders just the bar track with value
#' text overlay and max label.
ksl_gpu_bar_inline <- function(value, max_value = 100, unit = "percent",
                               digits = 0, palette = "load") {
  if (!is.finite(value)) {
    return(div(class = "ksl-gpu-bar-track ksl-gpu-bar-empty",
      span(class = "ksl-gpu-bar-text ksl-gpu-bar-text-muted", "—")))
  }
  pct <- max(0, min(100, value / max_value * 100))
  tone <- if (identical(palette, "activity")) "activity" else if (pct >= 90) {
    "bad"
  } else if (pct >= 75) "warn" else "good"
  val_text <- ksl_fmt_num(value, unit, digits)
  max_text <- ksl_fmt_num(max_value, unit, 0)
  div(class = "ksl-gpu-bar-track", role = "progressbar",
      `aria-valuenow` = round(value, digits), `aria-valuemin` = 0,
      `aria-valuemax` = max_value,
    div(class = paste("ksl-gpu-bar-fill", paste0("ksl-meter-", tone)),
        style = sprintf("width: %.1f%%", pct)),
    span(class = "ksl-gpu-bar-text", val_text),
    span(class = "ksl-gpu-bar-max", max_text))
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
ksl_gpu_diagram <- function(d, util, mem_util, temp, fan, power, power_limit,
                            mem_used, mem_total, pstate) {
  util_pct <- if (is.finite(util)) max(0, min(100, util)) else 0
  mem_pct <- if (is.finite(mem_util)) max(0, min(100, mem_util)) else 0
  fan_pct <- if (is.finite(fan)) max(0, min(100, fan)) else 0
  temp_val <- if (is.finite(temp)) temp else NA

  # Die color based on utilization
  die_tone <- if (util_pct >= 90) "bad" else if (util_pct >= 75) "warn" else
    if (util_pct > 0) "good" else "muted"
  # Temp color
  temp_tone <- if (!is.finite(temp_val)) "muted"
    else if (temp_val >= 85) "bad" else if (temp_val >= 70) "warn" else "good"
  # Memory module color
  mem_tone <- if (mem_pct >= 90) "bad" else if (mem_pct >= 70) "warn" else
    if (mem_pct > 0) "neutral" else "muted"

  # Fan animation duration: faster spin = higher fan speed
  # 0% = stopped (no animation), 100% = 0.8s per rotation
  fan_duration <- if (fan_pct > 0) sprintf("%.1fs", 3.0 - (fan_pct / 100) * 2.2) else "0s"

  # Number of VRAM modules (typically 6-12 on server GPUs)
  n_vram <- 8

  div(class = "ksl-gpu-diagram",
    div(class = "ksl-gpu-diagram-label",
      sprintf("GPU %s  %s", ksl_or_dash(d$index), ksl_or_dash(d$brand))),
    div(class = "ksl-gpu-pcb",
      # VRAM modules around the die
      div(class = "ksl-gpu-vram-row",
        lapply(1:n_vram, function(i) {
          div(class = paste("ksl-gpu-vram-mod", paste0("ksl-diag-", mem_tone)),
              title = sprintf("VRAM: %s / %s MB (%.0f%%)",
                              ksl_fmt_num(mem_used, "MB", 0),
                              ksl_fmt_num(mem_total, "MB", 0), mem_pct))
        })
      ),
      # GPU die (center)
      div(class = paste("ksl-gpu-die", paste0("ksl-diag-", die_tone)),
          title = sprintf("Utilization: %.0f%%  Temp: %s  P-state: %s",
                          util_pct, ksl_fmt_num(temp_val, "C", 0), ksl_or_dash(pstate)),
        div(class = "ksl-gpu-die-label", "GPU"),
        div(class = "ksl-gpu-die-util", if (is.finite(util)) sprintf("%.0f%%", util) else "--"),
        div(class = paste("ksl-gpu-die-temp", paste0("ksl-diag-text-", temp_tone)),
            if (is.finite(temp_val)) sprintf("%sC", round(temp_val)) else "--")),
      # Fan
      div(class = "ksl-gpu-fan-wrap",
        title = sprintf("Fan: %s%%", if (is.finite(fan)) round(fan) else "--"),
        div(class = "ksl-gpu-fan",
            style = sprintf("--fan-duration: %s", fan_duration),
          div(class = "ksl-gpu-fan-blade"),
          div(class = "ksl-gpu-fan-blade ksl-gpu-fan-blade-2"),
          div(class = "ksl-gpu-fan-blade ksl-gpu-fan-blade-3"),
          div(class = "ksl-gpu-fan-hub"))),
      # Power connector
      div(class = paste("ksl-gpu-power-conn",
                        paste0("ksl-diag-",
                          if (is.finite(power) && is.finite(power_limit) && power_limit > 0 && power / power_limit >= 0.9) "bad"
                          else if (is.finite(power) && power > 0) "good" else "muted")),
          title = sprintf("Power: %s / %s W", ksl_fmt_num(power, "W", 0),
                          ksl_fmt_num(power_limit, "W", 0)),
        span(class = "ksl-gpu-power-label", "PWR")),
      # PCIe fingers
      div(class = "ksl-gpu-pcie", title = ksl_or_dash(d$pci, "PCIe slot"),
        lapply(1:5, function(i) div(class = "ksl-gpu-pcie-finger")))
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
ksl_cpu_diagram <- function(node) {
  os <- node$os
  hw <- node$hardware
  bmc <- node$bmc

  cpu_pct <- ksl_metric_value(os$cpu_pct)
  ncpu <- ksl_metric_value(os$ncpu)
  cpu_temp <- ksl_metric_value(bmc$cpu_temp_max_c)
  cpu_model <- ksl_or_dash(hw$cpu_model, "CPU")
  sockets <- suppressWarnings(as.numeric(ksl_or_dash(hw$cpu_sockets, "1")))
  if (!is.finite(sockets) || sockets < 1) sockets <- 1

  util_pct <- if (is.finite(cpu_pct)) max(0, min(100, cpu_pct)) else 0
  temp_val <- if (is.finite(cpu_temp)) cpu_temp else NA

  # Core color based on utilization
  core_tone <- if (util_pct >= 90) "bad" else if (util_pct >= 75) "warn" else
    if (util_pct > 0) "good" else "muted"
  temp_tone <- if (!is.finite(temp_val)) "muted"
    else if (temp_val >= 85) "bad" else if (temp_val >= 70) "warn" else "good"

  # Determine core grid layout
  total_cores <- if (is.finite(ncpu) && ncpu > 0) round(ncpu) else 8
  cores_per_socket <- max(1, round(total_cores / sockets))
  # Grid columns: aim for roughly square
  cols <- ceiling(sqrt(cores_per_socket))
  cols <- min(max(cols, 2), 8)

  div(class = "ksl-cpu-diagram",
    div(class = "ksl-cpu-diagram-label", cpu_model),
    div(class = "ksl-cpu-package",
      title = sprintf("CPU: %s  Cores: %d  Sockets: %d  Util: %.1f%%  Temp: %s",
                      cpu_model, total_cores, sockets, util_pct,
                      ksl_fmt_num(temp_val, "C", 0)),
      # CPU die area
      div(class = "ksl-cpu-die",
        div(class = "ksl-cpu-die-head",
          span(class = "ksl-cpu-die-title", "CPU"),
          span(class = paste("ksl-cpu-die-temp", paste0("ksl-diag-text-", temp_tone)),
               if (is.finite(temp_val)) sprintf("%sC", round(temp_val)) else "--")),
        # Core grid
        div(class = "ksl-cpu-core-grid",
            style = sprintf("grid-template-columns: repeat(%d, 1fr)", cols),
          lapply(seq_len(min(total_cores, 64)), function(i) {
            div(class = paste("ksl-cpu-core", paste0("ksl-diag-", core_tone)),
                title = sprintf("Core %d  Util: %.1f%%", i, util_pct),
              span(class = "ksl-cpu-core-num", i))
          })
        ),
        # Utilization bar at bottom of die
        div(class = "ksl-cpu-die-bar",
          div(class = paste("ksl-cpu-die-bar-fill", paste0("ksl-meter-", core_tone)),
              style = sprintf("width: %.1f%%", util_pct)),
          span(class = "ksl-cpu-die-bar-text",
               if (is.finite(cpu_pct)) sprintf("%.1f%%", cpu_pct) else "--"))
      )
    ),
    div(class = "ksl-cpu-diagram-info",
      ksl_pill(sprintf("%d cores", total_cores), "neutral"),
      ksl_pill(sprintf("%d socket%s", sockets, if (sockets > 1) "s" else ""), "muted"),
      if (is.finite(cpu_pct)) ksl_pill(
        if (util_pct >= 90) "PEAK" else if (util_pct >= 75) "HIGH"
        else if (util_pct > 0) "ACTIVE" else "IDLE",
        core_tone) else NULL,
      if (is.finite(temp_val)) ksl_pill(
        if (temp_val >= 85) "CRITICAL" else if (temp_val >= 70) "WARNING" else "NORMAL",
        temp_tone) else NULL
    )
  )
}

#' Derive a GPU status badge from utilization and state.
ksl_gpu_state_badge <- function(util, mem_util, pstate) {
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
ksl_tab_gpu <- function(node) {
  gpu <- node$gpu
  if (is.null(gpu) || !is.list(gpu)) gpu <- list(status = "not_collected")
  if (identical(gpu$status, "unsupported") || identical(gpu$status, "not_applicable")) {
    return(div(class = "ksl-empty",
      tagList(strong("CPU NODE"), br(),
              span(class = "ksl-muted", "No GPUs on this node."))))
  }
  if (!identical(gpu$status, "ok")) {
    status_label <- toupper(gsub("_", " ", ksl_or_dash(gpu$status)))
    return(div(class = "ksl-empty",
      tagList(
        ksl_pill(status_label, ksl_status_kind(gpu$status)), br(), br(),
        span(class = "ksl-muted",
          switch(gpu$status,
            "not_collected" = "GPU telemetry was not collected for this node. It may be unreachable or powered off.",
            "nvidia_smi_failed" = "Slurm advertises GPUs but nvidia-smi returned no data. The driver may be down.",
            "GPU data unavailable for this node.")))))
  }

  devices <- gpu$devices

  # Header with model info and driver/CUDA badges
  header_badges <- div(class = "ksl-gpu-header-badges",
    ksl_pill(sprintf("%s GPU", ksl_or_dash(gpu$count)), "neutral"),
    if (nzchar(ksl_or_dash(gpu$driver_version, "")))
      ksl_pill(sprintf("Driver %s", ksl_or_dash(gpu$driver_version)), "muted"),
    if (nzchar(ksl_or_dash(gpu$cuda_version, "")))
      ksl_pill(sprintf("CUDA %s", ksl_or_dash(gpu$cuda_version)), "muted"))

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
    pstate <- ksl_or_dash(d$pstate, "")
    state <- ksl_gpu_state_badge(util, mem_util, pstate)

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

    div(class = "ksl-gpu-card",
      div(class = "ksl-gpu-card-head",
        ksl_pill(sprintf("GPU %s", ksl_or_dash(d$index)), "neutral"),
        ksl_pill(ksl_or_dash(d$brand), "muted"),
        if (!is.null(d$pci) && nzchar(d$pci)) ksl_pill(d$pci, "muted") else NULL,
        ksl_pill(state$text, state$kind),
        if (nzchar(pstate)) ksl_pill(pstate,
          if (identical(pstate, "P0")) "good" else "neutral") else NULL),
      # Interactive GPU card diagram
      ksl_gpu_diagram(d, util, mem_util, temp, fan, power, power_limit,
                      mem_used, mem_total, pstate),
      div(class = "ksl-gpu-card-body",
        ksl_gpu_bar("Utilization", util, 100, "percent", 0, "activity",
                    badge = if (is.finite(util)) sprintf("%s%%", round(util)) else NULL,
                    badge_kind = if (is.finite(util)) {
                      if (util >= 90) "warn" else if (util > 0) "good" else "muted"
                    } else "muted"),
        ksl_gpu_bar("Memory", mem_util, 100, "percent", 0, "load",
                    badge = mem_badge$text, badge_kind = mem_badge$kind),
        ksl_gpu_bar("Temperature", temp, 100, "C", 0, "load",
                    badge = temp_badge$text, badge_kind = temp_badge$kind),
        ksl_gpu_bar("Power", power,
                    if (is.finite(power_limit) && power_limit > 0) power_limit else 500,
                    "W", 0, "activity",
                    badge = power_badge$text, badge_kind = power_badge$kind),
        ksl_gpu_bar("Fan Speed", fan, 100, "percent", 0, "activity",
                    badge = if (is.finite(fan)) sprintf("%s%%", round(fan)) else NULL,
                    badge_kind = "neutral"),
        # Memory detail row with badge
        div(class = "ksl-gpu-metric",
          div(class = "ksl-gpu-metric-head",
            span(class = "ksl-gpu-metric-label", "VRAM"),
            ksl_pill(sprintf("%s / %s MB",
                    ksl_fmt_num(mem_used, "", 0),
                    ksl_fmt_num(mem_total, "", 0)), "muted"))),
        # Clock speeds with badge
        div(class = "ksl-gpu-metric",
          div(class = "ksl-gpu-metric-head",
            span(class = "ksl-gpu-metric-label", "Clocks"),
            ksl_pill(sprintf("%s / %s MHz",
                    ksl_fmt_num(d$clock_gr_mhz, "", 0),
                    ksl_fmt_num(d$clock_mem_mhz, "", 0)), "muted"))),
        # UUID (small, muted)
        if (nzchar(ksl_or_dash(d$uuid, ""))) {
          div(class = "ksl-gpu-metric ksl-gpu-uuid",
            div(class = "ksl-gpu-metric-head",
              span(class = "ksl-gpu-metric-label", "UUID"),
              span(class = "ksl-gpu-uuid-text", ksl_or_dash(d$uuid))))
        } else NULL
      )
    )
  })

  # Aggregate section with progress bars
  agg_util <- ksl_metric_value(gpu$utilization_pct)
  agg_temp_max <- suppressWarnings(as.numeric(gpu$temperature_max_c)[1])
  agg_power <- ksl_metric_value(gpu$power_total_w)
  agg_util_max <- suppressWarnings(as.numeric(gpu$utilization_max_pct)[1])

  tagList(
    ksl_section(sprintf("%s \u00d7 %s", ksl_or_dash(gpu$count), ksl_or_dash(gpu$model)),
      header_badges),
    div(class = "ksl-gpu-card-grid", cards),
    ksl_section("Aggregates",
      ksl_gpu_bar("Mean Utilization", agg_util, 100, "percent", 1, "activity",
                  badge = if (is.finite(agg_util)) sprintf("%s%%", round(agg_util, 1)) else NULL,
                  badge_kind = "neutral"),
      ksl_gpu_bar("Max Utilization", agg_util_max, 100, "percent", 0, "activity",
                  badge = if (is.finite(agg_util_max)) sprintf("%s%%", round(agg_util_max)) else NULL,
                  badge_kind = "neutral"),
      ksl_gpu_bar("Max Temperature", agg_temp_max, 100, "C", 0, "load",
                  badge = if (is.finite(agg_temp_max)) {
                    if (agg_temp_max >= 85) "CRITICAL"
                    else if (agg_temp_max >= 70) "WARNING"
                    else "NORMAL"
                  } else NULL,
                  badge_kind = if (is.finite(agg_temp_max))
                    ksl_reading_kind(agg_temp_max, 70, 85) else "muted"),
      ksl_gpu_bar("Total Power", agg_power,
                  if (is.finite(agg_power) && agg_power > 0) max(agg_power * 1.2, 5000) else 5000,
                  "W", 0, "activity",
                  badge = if (is.finite(agg_power)) sprintf("%sW", round(agg_power)) else NULL,
                  badge_kind = "neutral")
    )
  )
}

# --- tab: Sensors -----------------------------------------------------------

ksl_tab_sensors <- function(node) {
  bmc <- node$bmc
  if (!ksl_or_dash(bmc$status, "") %in% c("ok")) {
    return(div(class = "ksl-empty", tagList(
      ksl_pill(toupper(gsub("_", " ", ksl_or_dash(bmc$status))),
               ksl_status_kind(bmc$status)), br(), br(),
      span(class = "ksl-muted", ksl_or_dash(bmc$detail, "")))))
  }
  # Temperature sensors
  temps <- bmc$temperatures
  temp_rows <- Filter(Negate(is.null), lapply(temps, function(t) {
    # Handle both "name" and legacy "sensor" key
    sname <- ksl_or_dash(t$name, ksl_or_dash(t$sensor, "Unknown"))
    value <- suppressWarnings(as.numeric(t$value_c)[1])
    if (!length(value) || !is.finite(value)) return(NULL)
    kind <- ksl_reading_kind(value, warn = 40, bad = 70)
    tags$tr(tags$td(sname),
            tags$td(ksl_pill(ksl_fmt_num(value, "C", 0), kind)))
  }))
  # Fan sensors
  fans <- bmc$fans
  fan_gauges <- if (!is.null(fans) && length(fans) > 0) Filter(Negate(is.null),
    lapply(fans, function(f) {
      rpm <- suppressWarnings(as.numeric(f$rpm)[1])
      if (!length(rpm) || !is.finite(rpm)) return(NULL)
      ksl_fan_gauge(f)
    })) else NULL
  # GPU temperatures (if GPU node)
  gpu_temp_rows <- NULL
  if (isTRUE(node$has_gpu) && !is.null(node$gpu$devices)) {
    gpu_temp_rows <- lapply(node$gpu$devices, function(d) {
      value <- suppressWarnings(as.numeric(d$temperature_c)[1])
      if (length(value) && is.finite(value)) {
        tags$tr(tags$td(sprintf("GPU %s (%s)", ksl_or_dash(d$index), ksl_or_dash(d$brand))),
                tags$td(ksl_pill(ksl_fmt_num(value, "C", 0),
                                 ksl_reading_kind(value, 70, 85))))
      } else NULL
    })
    gpu_temp_rows <- Filter(Negate(is.null), gpu_temp_rows)
  }
  all_temp_rows <- c(temp_rows, gpu_temp_rows)

  collected <- ksl_or_dash(bmc$collected_at, "")
  collected_time <- suppressWarnings(as.POSIXct(collected,
    format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
  age_s <- if (length(collected_time) && !is.na(collected_time))
    as.numeric(difftime(Sys.time(), collected_time, units = "secs")) else NA_real_
  fresh <- is.finite(age_s) && age_s <= 900
  freshness <- div(class = "ksl-sensor-freshness",
    ksl_pill(if (fresh) "LIVE" else "STALE", if (fresh) "good" else "warn"),
    span(class = "ksl-muted", if (is.finite(age_s))
      sprintf(" collected %s · %s", ksl_fmt_age(max(0, age_s)), collected)
      else " collection time unavailable"))

  tagList(
    freshness,
    if (length(all_temp_rows) > 0) ksl_section("Temperature sensors",
        tags$table(class = "ksl-table",
          tags$thead(tags$tr(tags$th("Sensor"), tags$th("Reading"))),
          tags$tbody(all_temp_rows))) else NULL,
    if (!is.null(fan_gauges) && length(fan_gauges) > 0) ksl_section("Fan sensors",
        div(class = "ksl-gauge-grid", fan_gauges)
      ) else NULL
  )
}

# --- tab: SEL / Hardware / placeholders ------------------------------------

#' Unimplemented tabs state that plainly rather than pretending to work
#' (rule 64.8/64.9).
ksl_tab_pending <- function(title, detail) {
  div(class = "ksl-empty", tagList(
    ksl_pill("NOT ENABLED", "muted"), br(), br(),
    strong(title), br(), span(class = "ksl-muted", detail)))
}

#' SEL tab placeholder — the actual content is loaded on demand via
#' Shiny server logic when the tab is opened. This prevents duplicate
#' requests and avoids polling every BMC on every node open.
ksl_sel_from_node <- function(node) {
  sel <- node$sel
  if (is.null(sel)) return(NULL)
  events <- ksl_sel_events(sel)
  list(ok = TRUE, data = list(
    status = if (is.null(sel$status)) "not_collected" else sel$status,
    events = events,
    entries = if (is.null(sel$entries)) length(events) else sel$entries,
    source = ksl_or_dash(sel$source),
    collected_at = ksl_or_dash(sel$collected_at),
    cached = TRUE))
}

ksl_tab_sel <- function(node) {
  uiOutput("sel_content")
}

#' Render the SEL content from a collected result.
ksl_render_sel <- function(result, node_name) {
  if (is.null(result) || !isTRUE(result$ok)) {
    err <- if (!is.null(result)) result$error else NULL
    status <- if (!is.null(err)) ksl_or_dash(err$status) else "unknown"
    msg <- if (!is.null(err)) ksl_or_dash(err$message) else "Collection failed"
    detail <- if (!is.null(err)) err$detail else NULL
    return(div(class = "ksl-sel-empty",
      div(class = "ksl-sel-empty-title", "SEL collection failed"),
      div(class = "ksl-sel-empty-sub", msg),
      if (!is.null(detail)) div(class = "ksl-sel-empty-sub", detail) else NULL))
  }

  data <- result$data
  if (is.null(data)) return(div(class = "ksl-sel-empty",
    div(class = "ksl-sel-empty-title", "No SEL data returned")))

  status <- data$status
  if (status == "unsupported") {
    return(div(class = "ksl-sel-empty",
      div(class = "ksl-sel-empty-title", "SEL not available"),
      div(class = "ksl-sel-empty-sub", ksl_or_dash(data$detail, "Out-of-band SEL is not supported for this node"))))
  }
  if (status == "ssh_unreachable" || status == "timeout") {
    return(div(class = "ksl-sel-empty",
      div(class = "ksl-sel-empty-title", "Node unreachable"),
      div(class = "ksl-sel-empty-sub", ksl_or_dash(data$detail, "Cannot reach node via SSH"))))
  }

  events <- if (is.null(data$events)) list() else data$events
  collected_at <- ksl_or_dash(data$collected_at)
  cached <- isTRUE(data$cached)
  entry_count <- if (is.null(data$entries)) length(events) else data$entries

  # Meta line with source and timestamp
  meta <- div(class = "ksl-sel-meta",
    if (cached) span(class = "ksl-cache-badge", "CACHED") else NULL,
    span(class = "ksl-sel-count", sprintf("%d event%s", entry_count,
      if (entry_count == 1) "" else "s")),
    if (nzchar(collected_at))
      span(class = "ksl-muted", sprintf("collected %s", collected_at))
    else NULL)

  # Action bar
  actions <- div(class = "ksl-sel-actions",
    actionButton("sel_refresh_btn", "Refresh", icon = icon("refresh"),
                 class = "btn btn-sm"),
    downloadButton("sel_export_btn", "Export CSV", class = "btn btn-sm"),
    actionButton("sel_clear_btn", "Clear SEL", icon = icon("trash"),
                 class = "btn btn-sm btn-danger")
  )

  # Events table — no summary cards, just the table with text labels
  if (length(events) == 0) {
    events_table <- div(class = "ksl-sel-empty",
      div(class = "ksl-sel-empty-title", "No events"),
      div(class = "ksl-sel-empty-sub", "The system event log is empty."))
  } else {
    rows <- lapply(events, function(e) {
      sev <- ksl_or_dash(e$severity, "Info")
      # Normalize "Informational" -> "Info" for display
      if (sev == "Informational") sev <- "Info"
      sev_kind <- switch(sev,
        "Critical" = "bad", "Warning" = "warn", "Recovered" = "good",
        "Info" = "neutral", "muted")
      ts <- if (is.null(e$timestamp)) "" else as.character(e$timestamp)
      desc <- if (is.null(e$description)) "" else as.character(e$description)
      sensor <- if (is.null(e$sensor)) "" else as.character(e$sensor)

      tags$tr(
        tags$td(class = "ksl-sel-sev",
          ksl_pill(sev, sev_kind)),
        tags$td(class = "ksl-sel-time", ts),
        tags$td(class = "ksl-sel-sensor", sensor),
        tags$td(class = "ksl-sel-desc", desc))
    })
    events_table <- div(class = "ksl-sel-table-wrap",
      tags$table(class = "ksl-sel-table",
        tags$thead(tags$tr(
          tags$th(class = "ksl-sel-sev", "Severity"),
          tags$th(class = "ksl-sel-time", "Time"),
          tags$th(class = "ksl-sel-sensor", "Sensor"),
          tags$th(class = "ksl-sel-desc", "Description"))),
        tags$tbody(rows)))
  }

  tagList(
    meta,
    actions,
    events_table
  )
}

ksl_tab_hardware <- function(node) {
  hw <- node$hardware
  if (!identical(hw$status, "ok")) {
    return(div(class = "ksl-empty",
               sprintf("Inventory unavailable (%s)", ksl_or_dash(hw$status))))
  }
  tagList(
    ksl_section("System",
      ksl_kv("Manufacturer", ksl_or_dash(hw$manufacturer)),
      ksl_kv("Model", ksl_or_dash(hw$model)),
      ksl_kv("Serial", ksl_or_dash(hw$serial)),
      ksl_kv("Board", ksl_or_dash(hw$board)),
      ksl_kv("BIOS", sprintf("%s (%s)", ksl_or_dash(hw$bios_version),
                             ksl_or_dash(hw$bios_date)))),
    ksl_section("CPU & OS",
      ksl_kv("CPU model", ksl_or_dash(hw$cpu_model)),
      ksl_kv("CPU vendor", ksl_or_dash(hw$cpu_vendor)),
      ksl_kv("Sockets", ksl_or_dash(hw$cpu_sockets)),
      ksl_kv("Logical CPUs", ksl_metric_span(node$os$ncpu, digits = 0)),
      ksl_kv("Kernel", ksl_or_dash(hw$kernel)),
      ksl_kv("OS", ksl_or_dash(hw$os_release)),
      ksl_kv("Uptime", if (is.null(node$os$uptime_s) || is.null(node$os$uptime_s$value)) "\u2014"
             else ksl_fmt_uptime(node$os$uptime_s$value))),
    ksl_section("Capabilities",
      if (isTRUE(node$has_gpu)) ksl_kv("DCGM available", if (isTRUE(hw$dcgm_available)) "yes" else "no"))
  )
}

ksl_tab_bios <- function(node) {
  hw <- node$hardware
  bmc <- node$bmc
  tagList(
    ksl_section("System Identification",
      ksl_kv("Manufacturer", ksl_or_dash(hw$manufacturer)),
      ksl_kv("Model", ksl_or_dash(hw$model)),
      ksl_kv("Serial", ksl_or_dash(hw$serial)),
      ksl_kv("UUID", ksl_or_dash(hw$uuid)),
      ksl_kv("Board", ksl_or_dash(hw$board)),
      ksl_kv("Board serial", ksl_or_dash(hw$board_serial)),
      ksl_kv("Board model", ksl_or_dash(hw$board_model)),
      ksl_kv("Board mfg date", ksl_or_dash(hw$board_mfg_date))
    ),
    ksl_section("Firmware",
      ksl_kv("BMC firmware", ksl_or_dash(hw$bmc_firmware)),
      ksl_kv("BIOS version", ksl_or_dash(hw$bios_version)),
      ksl_kv("BIOS date", ksl_or_dash(hw$bios_date)),
      ksl_kv("Kernel", ksl_or_dash(hw$kernel)),
      ksl_kv("OS release", ksl_or_dash(hw$os_release)),
      if (isTRUE(node$has_gpu)) ksl_kv("DCGM available", if (isTRUE(hw$dcgm_available)) "yes" else "no")
    ),
    ksl_section("Power Supplies",
      ksl_kv("PSU 1", ksl_or_dash(hw$ps1_info)),
      ksl_kv("PSU 2", ksl_or_dash(hw$ps2_info))
    )
  )
}

ksl_tab_console <- function(node) {
  pw <- ksl_power_label(node)
  slurm <- node$slurm
  st <- if (is.null(slurm$state)) "unknown" else slurm$state
  allowed <- ksl_node_power_control_allowed(node)
  is_head <- ksl_is_head_node(ksl_or_dash(node$hostname, ""))
  bmc_ip <- ksl_or_dash(node$bmc_ip, "")

  tagList(
    uiOutput("confirm_action_ui"),

    # --- Slurm maintenance -------------------------------------------------
    ksl_section("Slurm Maintenance",
      div(class = "ksl-control-grid",
        ksl_kv("Current Slurm state", ksl_pill(ksl_slurm_abbreviate(ksl_slurm_lookup(st)),
                                       ksl_status_kind(st), color = ksl_slurm_color(st))),
        ksl_kv("Reason", ksl_or_dash(slurm$reason)),
        if (!is_head) tagList(
          ksl_control_row("Drain reason",
            textInput("drain_reason", label = NULL, value = "maintenance", width = "300px")),
          ksl_control_actions(
            actionButton("maint_drain", "Drain node",
                         class = "btn btn-sm btn-warning"),
            actionButton("maint_resume", "Resume node",
                         class = "btn btn-sm btn-success"))
        ) else NULL,
        ksl_kv("", uiOutput("maint_action_output"))
      ),
      if (is_head) p(class = "ksl-muted",
        "Head/infrastructure node — Slurm drain/resume not applicable") else NULL
    ),

    # --- Graphical Console (noVNC iDRAC KVM) -------------------------------
    ksl_section("Graphical Console",
      p(class = "ksl-muted",
        "iDRAC KVM via noVNC. Requires admin role. A VNC password prompt will appear."),
      div(class = "ksl-control-grid",
        ksl_control_actions(
          if (nzchar(bmc_ip)) {
            tagList(
              actionButton("open_kvm", "Open KVM",
                           class = "btn btn-sm btn-info"),
              actionButton("open_idrac", "Open iDRAC",
                           class = "btn btn-sm btn-info")
            )
          } else span(class = "ksl-muted", "BMC IP not known")
        ),
        ksl_kv("Power State", ksl_pill(pw$text, pw$kind)),
        ksl_kv("Safety interlock", if (allowed)
          ksl_pill("DRAINED · POWER CONTROL ENABLED", "good")
          else ksl_pill("SCHEDULING ACTIVE · POWER CONTROL LOCKED", "bad")),
        ksl_kv("", uiOutput("power_action_output"))
      ),
      p(class = "ksl-muted",
        "Power ON / OFF / Reset buttons are inside the SOL console window. Approval is required before any command is executed.")
    ),

    # --- Serial / Shell ----------------------------------------------------
    ksl_section("Serial / Shell",
      p(class = "ksl-muted",
        "SOL serial console and SSH terminal. Requires admin role."),
      div(class = "ksl-control-grid",
        ksl_control_actions(
          actionButton("sol_open_window", "Open SOL",
                       class = "btn btn-sm btn-info"),
          actionButton("sol_open_ssh", "Open SSH Terminal",
                       class = "btn btn-sm btn-info")
        ),
        ksl_kv("", uiOutput("sol_console_ui"))
      )
    )
  )
}

ksl_node_power_control_allowed <- function(node) {
  name <- ksl_or_dash(node$hostname, "")
  if (ksl_is_head_node(name)) return(TRUE)
  st <- tolower(ksl_or_dash(node$slurm$state, ""))
  # Allow power control when the node is Slurm-drained, OR when it has no
  # currently running jobs. Head/infrastructure nodes are always allowed.
  drained <- nzchar(st) && grepl("(drain|drained|draining)", st)
  jobs <- suppressWarnings(as.integer(ksl_or_dash(node$slurm$active_jobs, "0")))
  if (is.na(jobs)) jobs <- 0L
  drained || jobs == 0L
}

ksl_tab_power <- function(node) {
  pw <- ksl_power_label(node)
  allowed <- ksl_node_power_control_allowed(node)
  slurm <- node$slurm
  st <- if (is.null(slurm$state)) "unknown" else slurm$state
  is_head <- ksl_is_head_node(ksl_or_dash(node$hostname, ""))
  tagList(
    ksl_section("IPMI Power State",
      ksl_kv("Power state", pw$text),
      ksl_kv("Last collected", ksl_or_dash(node$bmc$collected_at, "unknown"))
    ),
    ksl_section("Power Control",
      if (allowed) {
        tagList(
          actionButton("power_on",   "Power ON",  class = "btn btn-success btn-sm"),
          actionButton("power_off",  "Power OFF", class = "btn btn-danger btn-sm"),
          uiOutput("power_action_output")
        )
      } else {
        tagList(
          p(class = "ksl-error",
            icon("exclamation-triangle"),
            " Power ON / OFF are disabled. The node must be in a Slurm DRAIN state before IPMI power control is permitted."),
          uiOutput("power_action_output")
        )
      }
    ),
    ksl_section("Slurm Maintenance",
      ksl_kv("Current Slurm state", ksl_or_dash(st)),
      ksl_kv("Reason", ksl_or_dash(slurm$reason)),
      if (!is_head) tagList(
        actionButton("maint_drain", "Drain node",
                     class = "btn btn-sm btn-warning"),
        actionButton("maint_resume", "Resume node",
                     class = "btn btn-sm btn-success")
      ) else p(class = "ksl-muted", "Head/infrastructure node — Slurm drain/resume not applicable")
    )
  )
}

ksl_generate_names <- function(base) {
  if (!nzchar(base)) return(list(base = "", slurm = "", ipmi = ""))
  # Insert a trailing 't' into the leading non-digit prefix.
  m <- regexpr("[0-9]", base, perl = TRUE)
  if (m == -1) {
    slurm <- base
  } else {
    pos <- as.integer(m)
    prefix <- substr(base, 1, pos - 1)
    number <- substr(base, pos, nchar(base))
    slurm <- paste0(prefix, "t", number)
  }
  ipmi <- paste0("drac-", base)
  list(base = base, slurm = slurm, ipmi = ipmi)
}

# Shared type choices for commission and edit modals.
KSL_TYPE_CHOICES <- c(
  "GPU" = "gpu",
  "CPU" = "cpu",
  "SMP" = "smp",
  "HEADNODE" = "headnode",
  "SWITCH" = "switch",
  "PDU" = "pdu",
  "RDS" = "rds",
  "Other (custom)" = "custom")

# Build rack name choices from the loaded layout.
ksl_rack_choices <- function(layout) {
  racks <- if (!is.null(layout) && !is.null(layout$racks)) names(layout$racks) else character(0)
  if (length(racks) == 0) racks <- ""
  racks
}

ksl_commission_modal <- function(rack, ru, height, rack_choices = character(0)) {
  # Cluster dropdown: labels are display names (e.g. "Cluster A"), values are
  # internal names (e.g. "cluster-a").  This ensures the CSV stores the
  # internal cluster name, not the display name.
  cluster_opts <- c("unassigned" = "unassigned",
                    setNames(unname(KSL_CLUSTER_NAMES), names(KSL_CLUSTER_NAMES)))
  tagList(
    div(class = "ksl-commission",
      selectInput("commission_rack", "Rack",
                   choices = rack_choices,
                   selected = rack, width = "180px"),
      numericInput("commission_ru", "RU", value = ru, min = 1, width = "120px"),
      numericInput("commission_height", "Height (U)",
                   value = height, min = 1, step = 1, width = "120px"),
      selectInput("commission_cluster", "Cluster",
                   choices = cluster_opts,
                   selected = "unassigned", width = "180px"),
      selectInput("commission_type", "Type",
                   choices = KSL_TYPE_CHOICES,
                   selected = "gpu", width = "180px"),
      uiOutput("commission_custom_type"),
      textInput("commission_base", "Hostname",
                placeholder = "e.g. comp333", width = "240px"),
      uiOutput("commission_names"),
      uiOutput("commission_result")
    )
  )
}

ksl_edit_ru_modal <- function(node, rack, ru, height, kind = "server", cluster = "", node_class = "",
                              rack_choices = character(0)) {
  # Map kind+node_class to a single type value for the dropdown
  type_val <- if (nzchar(node_class) && node_class %in% unlist(KSL_TYPE_CHOICES)) {
    node_class
  } else if (identical(kind, "headnode")) {
    "headnode"
  } else if (identical(kind, "switch")) {
    "switch"
  } else if (identical(kind, "pdu")) {
    "pdu"
  } else if (identical(kind, "network")) {
    "network"
  } else if (identical(kind, "storage")) {
    "rds"
  } else if (identical(kind, "infrastructure")) {
    "infrastructure"
  } else if (nzchar(node_class)) {
    "custom"
  } else {
    "gpu"
  }
  # Cluster dropdown: labels are display names (e.g. "Cluster A"), values are
  # internal names (e.g. "cluster-a").  If the existing CSV value is a display
  # name (from the previous bug), resolve it to the internal name so the
  # dropdown selects correctly.
  cluster_opts <- c("unassigned" = "unassigned",
                    setNames(unname(KSL_CLUSTER_NAMES), names(KSL_CLUSTER_NAMES)))
  # Resolve existing cluster value to internal name for the selected= arg.
  cluster_sel <- "unassigned"
  if (nzchar(cluster) && cluster != "unassigned") {
    resolved <- ksl_cluster_internal(cluster)
    cluster_sel <- if (!is.null(resolved)) resolved else cluster
  }
  tagList(
    div(class = "ksl-commission",
      textInput("edit_node_name", "Hostname",
                value = node, width = "240px"),
      selectInput("edit_ru_rack", "Rack",
                   choices = rack_choices,
                   selected = rack, width = "180px"),
      numericInput("edit_ru_u", "RU",
                   value = if (ru > 0) ru else 1, min = 1, width = "120px"),
      numericInput("edit_ru_height", "Height (U)",
                   value = height, min = 1, step = 1, width = "120px"),
      selectInput("edit_ru_cluster", "Cluster",
                   choices = cluster_opts,
                   selected = cluster_sel,
                   width = "180px"),
      selectInput("edit_ru_type", "Type",
                   choices = KSL_TYPE_CHOICES,
                   selected = type_val, width = "180px"),
      uiOutput("edit_ru_custom_type"),
      uiOutput("edit_ru_result")
    )
  )
}

ksl_fmt_uptime <- function(seconds) {
  days <- floor(seconds / 86400)
  hours <- floor((seconds %% 86400) / 3600)
  sprintf("%d day%s %d hour%s", days, if (days == 1) "" else "s",
          hours, if (hours == 1) "" else "s")
}

# --- drawer shell -----------------------------------------------------------

#' Header line summarizing operational context (rule 77/79).
ksl_power_label <- function(node) {
  state <- tolower(ksl_or_dash(node$bmc$power_state, "unknown"))
  switch(state,
         "on"   = list(text = "POWER ON",  kind = "good"),
         "off"  = list(text = "POWER OFF", kind = "bad"),
         "rebooting" = list(text = "REBOOTING", kind = "warn"),
         "bmc_unreachable" = list(text = "BMC UNREACHABLE", kind = "warn"),
         list(text = "POWER UNKNOWN", kind = "warn"))
}

ksl_node_header <- function(node) {
  loc_info <- if (is.null(node$location)) list(rack = NULL, rack_unit = NULL) else node$location
  loc <- if (is.null(loc_info$rack)) "unracked"
         else sprintf("%s / U%s", loc_info$rack, loc_info$rack_unit)
  cluster <- ksl_cluster_display(ksl_or_dash(node$cluster, ""))
  pw <- ksl_power_label(node)
  slurm_state <- ksl_or_dash(ksl_slurm_lookup(node$slurm$state), "\u2014")

  div(class = "ksl-ds-drawer-head",
    div(class = "ksl-ds-drawer-title",
      node$node,
      if (nzchar(cluster)) span(style = "font-size:12px;color:#6f7b90;margin-left:8px;", cluster) else NULL,
      div(class = "ksl-ds-drawer-sub", loc)
    ),
    div(class = "ksl-ds-flex-row ksl-ds-drawer-badges",
      ksl_ds_pill(pw$text, ksl_ds_state_kind(tolower(as.character(pw$text)))),
      ksl_ds_pill_state(node$health$state),
      ksl_ds_pill_state(slurm_state, text = paste("SLURM", slurm_state)),
      ksl_ds_pill_state(tolower(ksl_or_dash(node$ssh$status, "")),
                        text = ksl_short_status(node$ssh$status, 18)),
      ksl_ds_pill_state(tolower(ksl_or_dash(node$bmc$status, "")),
                        text = ksl_short_status(node$bmc$status, 18)),
      if (length(node$slurm$active_jobs) > 0 && !is.null(node$slurm$active_jobs) && node$slurm$active_jobs[1] > 0)
        ksl_ds_pill(sprintf("%s JOBS", node$slurm$active_jobs[1]), "info") else NULL
    ),
    div(class = "ksl-ds-drawer-actions",
      actionButton("node_refresh", "REFRESH NODE", icon = icon("sync"),
                   class = "btn btn-xs btn-primary"),
      actionButton("edit_ru", "Edit layout", icon = icon("edit"),
                   class = "btn btn-xs btn-default"),
      if (!is.null(loc_info$rack))
        actionButton("remove_node", "Remove", icon = icon("trash"),
                     class = "btn btn-xs btn-danger") else NULL
    )
  )
}

#' Full node drawer with tabs (rule 17, plus Console listed as Phase 6).
ksl_node_drawer <- function(node, telemetry = NULL) {
  tabs <- list(
    tabPanel("Overview",    ksl_tab_overview(node)),
    tabPanel("Topology",    ksl_tab_topology(node, telemetry)),
    tabPanel("Slurm",       ksl_tab_slurm(node)),
    tabPanel("Hardware Group", ksl_tab_hardware_group(node)),
    tabPanel("Jobs",        ksl_tab_jobs(node)),
    tabPanel("SEL",         ksl_tab_sel(node)),
    tabPanel("BIOS/Hardware", ksl_tab_bios(node)),
    tabPanel("Maintenance", ksl_tab_console(node))
  )
  tagList(
    ksl_node_header(node),
    div(class = "ksl-ds-tabs",
      do.call(tabsetPanel, c(list(id = "node_tabs", type = "tabs"), tabs)))
  )
}

#' Hardware group tab for non-Slurm node groups.
ksl_tab_hardware_group <- function(node) {
  if (is.null(node$cluster) || !nzchar(as.character(node$cluster))) {
    return(div(class = "ksl-ds-empty", "No hardware group assigned."))
  }
  cfg <- ksl_load_clusters()
  cl <- NULL
  for (c in cfg$clusters) {
    if (!is.null(c$name) && tolower(c$name) == tolower(as.character(node$cluster))) {
      cl <- c
      break
    }
  }
  if (is.null(cl) || !isTRUE(tolower(cl$kind %||% "slurm") == "none")) {
    return(div(class = "ksl-ds-empty", "This node is not in a hardware group."))
  }
  color <- cl$color %||% "#2F6E8F"
  tagList(
    div(class = "ksl-ds-section",
      h4(cl$public_name %||% cl$name),
      p(strong("Group type: "), "Hardware (non-Slurm)"),
      p(strong("SSH username: "), ksl_or_dash(cl$ssh_username, "—")),
      p(strong("Node naming: "),
        sprintf("%s[number]%s", cl$naming$before %||% "", cl$naming$after %||% "")),
      div(class = "ksl-color-swatch",
          style = sprintf("display:inline-block; width:40px; height:24px; background:%s; border:1px solid #555; border-radius:3px;", color)),
      p(class = "ksl-muted", paste0("This group is polled directly via SSH from ", ksl_site()$mgmt, "."))
    )
  )
}
