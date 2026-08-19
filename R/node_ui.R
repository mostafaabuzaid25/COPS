# =============================================================================
# node_ui.R — clickable node drawer (project rules 17-21)
# =============================================================================
#
# Tabs keep the detail digestible rather than one giant page (rule 17).
# Every value shows its provenance and states plainly when it is unavailable
# or stale; nothing is silently zero-filled (rules 44, 45).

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
  if (identical(status, "ok") || identical(status, "stale")) {
    value <- m$value
    if (is.null(value)) return(span(class = "ksl-na", na_text))
    unit_use <- if (!is.null(unit)) unit else m$unit
    # The API stores memory in MB; ksl_fmt_num converts it to GB on display.
    if (identical(m$unit, "MB")) {
      unit_use <- "MB"
    }
    txt <- ksl_fmt_num(value, unit_use, digits)
    if (identical(status, "stale")) {
      age <- if (!is.null(m$age_seconds)) ksl_fmt_age(m$age_seconds) else "?"
      return(tagList(
        span(class = "ksl-value ksl-value-stale", txt),
        span(class = "ksl-stale-badge", sprintf("STALE %s", age))
      ))
    }
    return(span(class = "ksl-value", txt))
  }
  label <- switch(status,
    "unsupported"           = "not supported",
    "not_collected"         = "not collected",
    "powered_off"           = "powered off",
    "bmc_unreachable"       = "BMC unreachable",
    "ssh_unreachable"       = "SSH unreachable",
    "authentication_failed" = "SSH auth failed",
    "host_key_error"        = "SSH host key error",
    "timeout"               = "timed out",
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
    if (!is.null(m$status) && !m$status %in% c("ok", "stale")) return(NA_real_)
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

ksl_section <- function(title, ...) {
  div(class = "ksl-section", div(class = "ksl-section-title", title), ...)
}

#' Status pill with text (never colour alone).
ksl_pill <- function(text, kind = "neutral") {
  span(class = paste0("ksl-pill ksl-pill-", kind), text)
}

ksl_status_kind <- function(status) {
  if (is.null(status) || length(status) == 0 || is.na(status)) return("muted")
  switch(as.character(status),
    "ok" = "good", "collected" = "good", "COLLECTED" = "good",
    "reachable" = "good", "REACHABLE" = "good", "HEALTHY" = "good",
    "WARNING" = "warn", "stale" = "warn", "STALE" = "warn",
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
  slurm <- node$slurm; gpu <- node$gpu; bmc <- node$bmc
  hw <- node$hardware; os <- node$os
  health <- node$health

  gpu_block <- if (isTRUE(node$has_gpu) && identical(gpu$status, "ok")) {
    tagList(
      ksl_kv("GPU count", ksl_or_dash(gpu$count)),
      ksl_kv("GPU model", ksl_or_dash(gpu$model)),
      ksl_kv("GPU utilization", ksl_progress_metric(gpu$utilization_pct,
        digits = 1, palette = "activity")),
      ksl_kv("GPU temp (max)", ksl_progress_metric(gpu$temperature_max_c,
        unit = "C", max_value = 100, digits = 0)),
      ksl_kv("GPU power (total)", ksl_progress_metric(gpu$power_total_w,
        unit = "W", max_value = 5000,
        digits = 0, palette = "activity"))
    )
  } else {
    NULL  # CPU-only nodes show no GPU fields in Overview
  }

  tagList(
    ksl_section("Status",
      ksl_kv("Health", tagList(
        ksl_pill(ksl_or_dash(health$state), ksl_status_kind(health$state)),
        if (length(health$reasons) > 0)
          div(class = "ksl-reasons",
              tags$ul(lapply(health$reasons, function(r) tags$li(r))))
        else NULL)),
      ksl_kv("Slurm state", tagList(
        ksl_pill(ksl_or_dash(slurm$state), ksl_status_kind(slurm$state)),
        if (!is.null(slurm$reason))
          span(class = "ksl-muted", sprintf(" %s", slurm$reason)) else NULL)),
      ksl_kv("SSH", ksl_pill(toupper(gsub("_", " ", ksl_or_dash(node$ssh$status))),
                             ksl_status_kind(node$ssh$status))),
      ksl_kv("BMC", tagList(
        ksl_pill(toupper(gsub("_", " ", ksl_or_dash(bmc$status))),
                 ksl_status_kind(bmc$status)),
        if (!is.null(bmc$access) && identical(bmc$access, "in_band"))
          span(class = "ksl-badge-inband", title = ksl_or_dash(bmc$limitation, ""),
               "IN-BAND") else NULL))
      ,ksl_kv("BMC telemetry collected", ksl_or_dash(bmc$collected_at, "not collected"))
      ,ksl_kv("IPMI source state", ksl_pill(toupper(ksl_or_dash(node$sources$ipmi$state)),
                                             ksl_status_kind(node$sources$ipmi$state)))
      ,ksl_kv("SSH source state", ksl_pill(toupper(ksl_or_dash(node$sources$ssh$state)),
                                            ksl_status_kind(node$sources$ssh$state)))
      ,ksl_kv("Slurm source state", ksl_pill(toupper(ksl_or_dash(node$sources$slurm$state)),
                                              ksl_status_kind(node$sources$slurm$state)))
    ),
    ksl_section("Location & Identity",
      ksl_kv("Node", node$node),
      ksl_kv("Rack / RU", if (is.null(node$location) || is.null(node$location$rack)) {
        span(class = "ksl-na", "not placed in rack layout")
      } else sprintf("%s / U%s", node$location$rack, node$location$rack_unit)),
      ksl_kv("Type", tagList(ksl_or_dash(node$type),
        span(class = "ksl-muted", sprintf(" (%s)", ksl_or_dash(node$type_source))))),
      if (!is.null(node$type_conflict))
        ksl_kv("Type conflict", span(class = "ksl-warn-text", node$type_conflict))
      else NULL,
      ksl_kv("Manufacturer", ksl_or_dash(hw$manufacturer)),
      ksl_kv("Model", ksl_or_dash(hw$model)),
      ksl_kv("Serial", ksl_or_dash(hw$serial)),
      ksl_kv("BIOS version", ksl_or_dash(hw$bios_version))
    ),
    ksl_section("Utilization",
      ksl_kv("CPU usage", ksl_progress_metric(os$cpu_pct, digits = 1)),
      ksl_kv("Memory usage", ksl_progress_metric(os$memory_pct, digits = 1)),
      ksl_kv("Total RAM", ksl_metric_span(os$memory_total_mb, digits = 0)),
      ksl_kv("Available RAM", ksl_metric_span(os$memory_available_mb, digits = 0)),
      ksl_kv("CPU cores", ksl_metric_span(os$ncpu, digits = 0)),
      ksl_kv("Load (1m)", ksl_metric_span(os$load_1, digits = 2)),
      ksl_kv("Load (5m)", ksl_metric_span(os$load_5, digits = 2)),
      ksl_kv("Load (15m)", ksl_metric_span(os$load_15, digits = 2)),
      ksl_kv("Uptime", if (!is.null(os$uptime_s) && !is.null(os$uptime_s$value))
        ksl_fmt_uptime(os$uptime_s$value) else ksl_or_dash(NULL)),
      ksl_kv("CPU allocated", sprintf("%s / %s",
        ksl_or_dash(slurm$cpu_allocated), ksl_or_dash(slurm$cpu_total))),
      gpu_block
    ),
    ksl_section("Power & Thermal",
      ksl_kv("Server power", ksl_progress_metric(bmc$power_w, unit = "W",
        max_value = 5000, digits = 0, palette = "activity")),
      ksl_kv("Power state", ksl_or_dash(bmc$power_state)),
      ksl_kv("Inlet temperature", ksl_progress_metric(bmc$inlet_temp_c,
        unit = "C", max_value = 50, digits = 0)),
      ksl_kv("CPU temp (max)", ksl_progress_metric(bmc$cpu_temp_max_c,
        unit = "C", max_value = 100, digits = 0))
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
      ksl_kv("State", ksl_pill(ksl_or_dash(slurm$state),
                               ksl_status_kind(slurm$state))),
      ksl_kv("Base state", ksl_pill(ksl_or_dash(slurm$state_base),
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

#' Per-GPU detail (rule 14: clicking a node exposes each GPU separately).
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
  rows <- lapply(devices, function(d) {
    util <- suppressWarnings(as.numeric(d$utilization_pct)[1])
    mem_util <- suppressWarnings(as.numeric(d$utilization_memory_pct)[1])
    temp <- suppressWarnings(as.numeric(d$temperature_c)[1])
    pstate <- ksl_or_dash(d$pstate, "")
    tags$tr(
      tags$td(ksl_pill(sprintf("GPU %s", ksl_or_dash(d$index)), "neutral")),
      tags$td(ksl_pill(ksl_or_dash(d$brand), "neutral"), title = ksl_or_dash(d$uuid)),
      tags$td(if (!is.null(d$pci) && nzchar(d$pci)) ksl_pill(d$pci, "muted") else NULL),
      tags$td(if (is.finite(util)) ksl_pill(ksl_fmt_num(util, "percent", 0),
        if (util >= 90) "warn" else if (util > 0) "good" else "muted") else NULL),
      tags$td(if (is.finite(mem_util)) ksl_pill(ksl_fmt_num(mem_util, "percent", 0),
        if (mem_util >= 90) "warn" else if (mem_util > 0) "neutral" else "muted") else NULL),
      tags$td(if (is.finite(temp)) ksl_pill(ksl_fmt_num(temp, "C", 0),
        ksl_reading_kind(temp, 70, 85)) else NULL),
      tags$td(sprintf("%s / %s", ksl_fmt_num(d$power_w, "W", 0),
                      ksl_fmt_num(d$power_limit_w, "W", 0))),
      tags$td(sprintf("%s / %s",
                      ksl_fmt_num(d$memory_used_mb, "MB", 1),
                      ksl_fmt_num(d$memory_total_mb, "MB", 1))),
      tags$td(if (is.finite(suppressWarnings(as.numeric(d$fan_pct)[1])))
        ksl_pill(ksl_fmt_num(d$fan_pct, "percent", 0), "neutral") else NULL),
      tags$td(sprintf("%s / %s",
                      ksl_fmt_num(d$clock_gr_mhz, "MHz", 0),
                      ksl_fmt_num(d$clock_mem_mhz, "MHz", 0))),
      tags$td(if (nzchar(pstate)) ksl_pill(pstate,
        if (identical(pstate, "P0")) "good" else "neutral") else NULL)
    )
  })
  tagList(
    ksl_section(sprintf("%s \u00d7 %s  \u00b7  driver %s  \u00b7  CUDA %s",
                        ksl_or_dash(gpu$count), ksl_or_dash(gpu$model),
                        ksl_or_dash(gpu$driver_version),
                        ksl_or_dash(gpu$cuda_version)),
      tags$table(class = "ksl-table",
        tags$thead(tags$tr(
          tags$th("GPU"), tags$th("Brand"), tags$th("PCI"), tags$th("GPU Util"),
          tags$th("Mem Util"), tags$th("Temp"), tags$th("Power / Limit"),
          tags$th("Memory"), tags$th("Fan"), tags$th("GR / Mem"), tags$th("P-state"))),
        tags$tbody(rows))
    ),
    ksl_section("Aggregates",
      ksl_kv("Mean utilization", ksl_progress_metric(gpu$utilization_pct,
        digits = 1, palette = "activity")),
      ksl_kv("Max utilization", if (is.finite(suppressWarnings(as.numeric(gpu$utilization_max_pct)[1])))
        ksl_pill(ksl_fmt_num(gpu$utilization_max_pct, "percent", 0), "neutral") else NULL),
      ksl_kv("Max temperature", if (is.finite(suppressWarnings(as.numeric(gpu$temperature_max_c)[1])))
        ksl_pill(ksl_fmt_num(gpu$temperature_max_c, "C", 0),
          ksl_reading_kind(as.numeric(gpu$temperature_max_c), 70, 85)) else NULL),
      ksl_kv("Total GPU power", ksl_fmt_num(gpu$power_total_w, "W", 0))
    )
  )
}

# --- tab: Sensors -----------------------------------------------------------

ksl_tab_sensors <- function(node) {
  bmc <- node$bmc
  if (!ksl_or_dash(bmc$status, "") %in% c("ok", "stale")) {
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
  events <- if (is.null(sel$events)) list() else sel$events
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
    if (cached) span(class = "ksl-stale-badge", "CACHED") else NULL,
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

  tagList(
    uiOutput("confirm_action_ui"),

    # --- Power control -----------------------------------------------------
    ksl_section("Power Control",
      ksl_kv("Power State", ksl_pill(pw$text, pw$kind)),
      ksl_kv("Safety interlock", if (allowed)
        ksl_pill("DRAINED · POWER CONTROL ENABLED", "good")
        else ksl_pill("SCHEDULING ACTIVE · POWER CONTROL LOCKED", "bad")),
      if (allowed) {
        tagList(
          actionButton("power_on",   "Power ON",  class = "btn btn-success btn-sm"),
          actionButton("power_off",  "Power OFF", class = "btn btn-danger btn-sm"),
          actionButton("power_reset", "Reset",    class = "btn btn-warning btn-sm")
        )
      } else {
        p(class = "ksl-error",
          icon("exclamation-triangle"),
          " Power ON / OFF / Reset are disabled. The node must be in a Slurm DRAIN state before IPMI power control is permitted.")
      },
      uiOutput("power_action_output")
    ),

    # --- Slurm maintenance -------------------------------------------------
    ksl_section("Slurm Maintenance",
      ksl_kv("Current Slurm state", ksl_pill(ksl_or_dash(st), ksl_status_kind(st))),
      ksl_kv("Reason", ksl_or_dash(slurm$reason)),
      textInput("drain_reason", "Drain reason", value = "maintenance", width = "300px"),
      actionButton("maint_drain", "Drain node",
                   class = "btn btn-sm btn-warning"),
      actionButton("maint_resume", "Resume node",
                   class = "btn btn-sm btn-success"),
      uiOutput("maint_action_output")
    ),

    # --- SOL console -------------------------------------------------------
    ksl_section("Serial-over-LAN Console",
      p(class = "ksl-muted",
        "SOL provides a text BMC console for a powered-on node. Requires admin role."),
      div(class = "ksl-sol-actions",
        actionButton("sol_open_window", "Open Terminal Window",
                     class = "btn btn-sm btn-info"),
        uiOutput("sol_console_ui")
      )
    )
  )
}

ksl_node_power_control_allowed <- function(node) {
  st <- tolower(ksl_or_dash(node$slurm$state, ""))
  # Allow power control only when Slurm has intentionally taken the node
  # out of the scheduling pool; this is a hard safety rule.  The full Slurm
  # state string may carry flags (e.g. IDLE+DRAIN, DOWN+DRAIN), so any
  # presence of a DRAIN/DRAINED/DRAINING base or flag is enough.
  nzchar(st) && grepl("(drain|drained|draining)", st)
}

ksl_tab_power <- function(node) {
  pw <- ksl_power_label(node)
  allowed <- ksl_node_power_control_allowed(node)
  slurm <- node$slurm
  st <- if (is.null(slurm$state)) "unknown" else slurm$state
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
      actionButton("maint_drain", "Drain node",
                   class = "btn btn-sm btn-warning"),
      actionButton("maint_resume", "Resume node",
                   class = "btn btn-sm btn-success")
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
  cluster_opts <- unique(c("unassigned", names(KSL_CLUSTER_NAMES)))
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
  # Cluster options: always include "unassigned" + configured cluster display names
  cluster_opts <- c("unassigned", names(KSL_CLUSTER_NAMES))
  cluster_opts <- unique(cluster_opts)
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
                   selected = if (nzchar(cluster)) cluster else "unassigned",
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
         "bmc_unreachable" = list(text = "BMC UNREACHABLE", kind = "warn"),
         list(text = "POWER UNKNOWN", kind = "warn"))
}

ksl_node_header <- function(node) {
  loc_info <- if (is.null(node$location)) list(rack = NULL, rack_unit = NULL) else node$location
  loc <- if (is.null(loc_info$rack)) "unracked"
         else sprintf("%s / U%s", loc_info$rack, loc_info$rack_unit)
  cluster <- ksl_cluster_display(ksl_or_dash(node$cluster, ""))
  cluster_color <- ksl_cluster_color(ksl_or_dash(node$cluster, ""))
  pw <- ksl_power_label(node)
  cluster_badge <- if (nzchar(cluster))
    span(class = "ksl-drawer-cluster-badge",
         style = sprintf("color:%s;border-color:%s;", cluster_color, cluster_color),
         cluster) else NULL
  div(class = "ksl-drawer-head",
    div(class = "ksl-drawer-title", node$node),
    cluster_badge,
    div(class = "ksl-drawer-sub", loc),
    div(class = "ksl-drawer-pills",
      ksl_pill(pw$text, pw$kind),
      ksl_pill(ksl_or_dash(node$health$state), ksl_status_kind(node$health$state)),
      ksl_pill(sprintf("SLURM %s", ksl_or_dash(node$slurm$state)),
               ksl_status_kind(node$slurm$state)),
      ksl_pill(sprintf("SSH %s", toupper(ksl_or_dash(node$ssh$status))),
               ksl_status_kind(node$ssh$status)),
      if (length(node$slurm$active_jobs) > 0 && !is.null(node$slurm$active_jobs))
        ksl_pill(sprintf("%s JOBS", node$slurm$active_jobs[1]), "neutral") else NULL,
      actionButton("edit_ru", "Edit layout", icon = icon("edit"),
                   class = "btn btn-xs btn-default"),
      if (!is.null(loc_info$rack))
        actionButton("remove_node", "Remove", icon = icon("trash"),
                     class = "btn btn-xs btn-danger") else NULL
    ))
}

#' Full node drawer with tabs (rule 17, plus Console listed as Phase 6).
ksl_node_drawer <- function(node) {
  tabs <- list(
    tabPanel("Overview",    ksl_tab_overview(node)),
    tabPanel("Slurm",       ksl_tab_slurm(node)),
    tabPanel("Jobs",        ksl_tab_jobs(node)),
    tabPanel("Sensors",     ksl_tab_sensors(node)),
    tabPanel("SEL",         ksl_tab_sel(node)),
    tabPanel("BIOS/Hardware", ksl_tab_bios(node)),
    tabPanel("Maintenance", ksl_tab_console(node))
  )
  # Only show the GPU tab for verified GPU nodes.
  if (isTRUE(node$has_gpu)) {
    tabs <- append(tabs, list(tabPanel("GPU", ksl_tab_gpu(node))), after = 3)
  }
  tagList(
    ksl_node_header(node),
    do.call(tabsetPanel, c(list(id = "node_tabs", type = "tabs"), tabs))
  )
}
