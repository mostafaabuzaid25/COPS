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
    "ssh_unreachable"       = "SSH unreachable",
    "authentication_failed" = "SSH auth failed",
    "host_key_error"        = "SSH host key error",
    "timeout"               = "timed out",
    "driver_error"          = "driver error",
    "bmc_unreachable"       = "BMC unreachable",
    status)
  detail <- if (!is.null(m$detail)) m$detail else NULL
  span(class = "ksl-na", title = detail, label)
}

ksl_fmt_num <- function(value, unit = NULL, digits = 1) {
  if (is.null(value)) return("no data")
  if (is.numeric(value)) {
    txt <- if (value == round(value) && digits == 0) {
      format(round(value), big.mark = ",")
    } else {
      formatC(value, format = "f", digits = digits, big.mark = ",")
    }
  } else {
    txt <- as.character(value)
  }
  if (!is.null(unit) && nzchar(unit)) {
    unit_txt <- switch(unit, percent = "%", C = " \u00b0C", W = " W",
                       MB = " MB", seconds = " s", unit)
    txt <- paste0(txt, unit_txt)
  }
  txt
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
  switch(as.character(status),
    "ok" = "good", "HEALTHY" = "good",
    "WARNING" = "warn", "stale" = "warn", "STALE" = "warn",
    "CRITICAL" = "bad", "DOWN" = "bad", "FAIL" = "bad",
    "unsupported" = "muted", "not_collected" = "muted",
    "bad")
}

# --- tab: Overview ----------------------------------------------------------

ksl_tab_overview <- function(node) {
  slurm <- node$slurm; gpu <- node$gpu; bmc <- node$bmc
  hw <- node$hardware; os <- node$os
  health <- node$health

  gpu_block <- if (identical(gpu$status, "ok")) {
    tagList(
      ksl_kv("GPU count", ksl_or_dash(gpu$count)),
      ksl_kv("GPU model", ksl_or_dash(gpu$model)),
      ksl_kv("GPU utilization", ksl_metric_span(list(status = "ok",
        value = gpu$utilization_pct, unit = "percent"), digits = 1)),
      ksl_kv("GPU temp (max)", ksl_metric_span(list(status = "ok",
        value = gpu$temperature_max_c, unit = "C"), digits = 0)),
      ksl_kv("GPU power (total)", ksl_metric_span(list(status = "ok",
        value = gpu$power_total_w, unit = "W"), digits = 0))
    )
  } else {
    ksl_kv("GPU", span(class = "ksl-na", title = ksl_or_dash(gpu$detail, ""),
      if (identical(gpu$status, "unsupported")) "CPU node \u2014 no GPUs"
      else sprintf("%s", toupper(gsub("_", " ", ksl_or_dash(gpu$status))))))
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
    ),
    ksl_section("Location & Identity",
      ksl_kv("Node", node$node),
      ksl_kv("Rack / RU", if (is.null(node$location$rack)) {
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
      ksl_kv("CPU", ksl_metric_span(os$cpu_pct, digits = 1)),
      ksl_kv("Memory", ksl_metric_span(os$memory_pct, digits = 1)),
      ksl_kv("Load (1m)", ksl_metric_span(os$load_1, digits = 2)),
      ksl_kv("CPU allocated", sprintf("%s / %s",
        ksl_or_dash(slurm$cpu_allocated), ksl_or_dash(slurm$cpu_total))),
      gpu_block
    ),
    ksl_section("Power & Thermal",
      ksl_kv("Server power", ksl_metric_span(bmc$power_w, digits = 0)),
      ksl_kv("Power state", ksl_or_dash(bmc$power_state)),
      ksl_kv("Inlet temperature", ksl_metric_span(bmc$inlet_temp_c, digits = 0)),
      ksl_kv("CPU temp (max)", ksl_metric_span(list(status = "ok",
        value = bmc$cpu_temp_max_c, unit = "C"), digits = 0)),
      if (!is.null(bmc$limitation))
        div(class = "ksl-note", sprintf("Note: %s", bmc$limitation)) else NULL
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
      ksl_kv("Base state", ksl_or_dash(slurm$state_base)),
      ksl_kv("Flags", flags),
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
        paste(unlist(slurm$partitions), collapse = ", ") else "\u2014")
    ),
    ksl_section("Resources",
      ksl_kv("CPU allocated", sprintf("%s / %s", ksl_or_dash(slurm$cpu_allocated),
                                      ksl_or_dash(slurm$cpu_total))),
      ksl_kv("CPU load", ksl_or_dash(slurm$cpu_load)),
      ksl_kv("Memory allocated", sprintf("%s / %s MB",
        ksl_or_dash(slurm$memory_allocated_mb), ksl_or_dash(slurm$memory_total_mb))),
      ksl_kv("Memory free (node)", ksl_or_dash(slurm$memory_free_mb)),
      ksl_kv("GRES", ksl_or_dash(slurm$gres)),
      ksl_kv("GPUs allocated", if (is.null(slurm$gpu_total))
        span(class = "ksl-na", "no GPUs on this node")
        else sprintf("%s / %s", ksl_or_dash(slurm$gpu_allocated),
                     ksl_or_dash(slurm$gpu_total)))
    ),
    ksl_section("Activity",
      ksl_kv("Active jobs", ksl_or_dash(slurm$active_jobs)),
      ksl_kv("Active users", if (length(slurm$users) > 0)
        paste(unlist(slurm$users), collapse = ", ") else "\u2014"),
      ksl_kv("Slurm version", ksl_or_dash(slurm$slurm_version)),
      ksl_kv("Boot time", ksl_or_dash(slurm$boot_time)),
      ksl_kv("slurmd started", ksl_or_dash(slurm$slurmd_start_time)),
      ksl_kv("slurmd process", ksl_metric_span(node$os$slurmd))
    ),
    div(class = "ksl-note",
        "Drain and Resume are Phase 2 and intentionally not enabled yet.")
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
      tags$td(ksl_or_dash(j$user)),
      tags$td(ksl_or_dash(j$account)),
      tags$td(class = "ksl-jobname", title = ksl_or_dash(j$name),
              ksl_truncate(ksl_or_dash(j$name), 40)),
      tags$td(ksl_or_dash(j$state)),
      tags$td(ksl_or_dash(j$runtime)),
      tags$td(ksl_or_dash(j$cpus)),
      tags$td(ksl_or_dash(j$partition)),
      tags$td(if (is.null(j$gres)) "\u2014" else j$gres)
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
    ksl_section(summary_line, ksl_jobs_table(jobs)),
    div(class = "ksl-note",
        "Job command lines and working directories are withheld by default and ",
        "require elevated role (Phase 2 RBAC).")
  )
}

# --- tab: GPU ---------------------------------------------------------------

#' Per-GPU detail (rule 14: clicking a node exposes each GPU separately).
ksl_tab_gpu <- function(node) {
  gpu <- node$gpu
  if (identical(gpu$status, "unsupported")) {
    return(div(class = "ksl-empty",
      tagList(strong("CPU NODE"), br(),
              span(class = "ksl-muted", ksl_or_dash(gpu$detail, "")))))
  }
  if (!identical(gpu$status, "ok")) {
    return(div(class = "ksl-empty",
      tagList(
        ksl_pill(toupper(gsub("_", " ", ksl_or_dash(gpu$status))),
                 ksl_status_kind(gpu$status)), br(), br(),
        span(class = "ksl-muted", ksl_or_dash(gpu$detail, "")),
        if (identical(gpu$status, "driver_error"))
          div(class = "ksl-note",
              "nvidia-smi is present but cannot reach the driver. This is ",
              "reported as a driver error, not as 'no GPUs'.")
        else NULL)))
  }

  devices <- gpu$devices
  rows <- lapply(devices, function(d) {
    tags$tr(
      tags$td(ksl_or_dash(d$index)),
      tags$td(ksl_or_dash(d$name)),
      tags$td(ksl_fmt_num(d$utilization_pct, "percent", 0)),
      tags$td(ksl_fmt_num(d$temperature_c, "C", 0)),
      tags$td(sprintf("%s / %s", ksl_fmt_num(d$power_w, NULL, 0),
                      ksl_fmt_num(d$power_limit_w, "W", 0))),
      tags$td(sprintf("%s / %s", ksl_fmt_num(d$memory_used_mb, NULL, 0),
                      ksl_fmt_num(d$memory_total_mb, "MB", 0))),
      tags$td(if (is.null(d$ecc_uncorrected)) span(class = "ksl-na", "n/a")
              else if (d$ecc_uncorrected > 0)
                span(class = "ksl-warn-text", d$ecc_uncorrected)
              else "0")
    )
  })
  tagList(
    # %s throughout: ksl_or_dash() returns a character (possibly an em dash),
    # so %d would fail whenever a field is missing.
    ksl_section(sprintf("%s \u00d7 %s  \u00b7  driver %s",
                        ksl_or_dash(gpu$count), ksl_or_dash(gpu$model),
                        ksl_or_dash(gpu$driver_version)),
      tags$table(class = "ksl-table",
        tags$thead(tags$tr(
          tags$th("GPU"), tags$th("Model"), tags$th("Util"), tags$th("Temp"),
          tags$th("Power / Limit"), tags$th("Memory"), tags$th("ECC uncorr."))),
        tags$tbody(rows))
    ),
    ksl_section("Aggregates",
      ksl_kv("Mean utilization", ksl_fmt_num(gpu$utilization_pct, "percent", 1)),
      ksl_kv("Max utilization", ksl_fmt_num(gpu$utilization_max_pct, "percent", 0)),
      ksl_kv("Max temperature", ksl_fmt_num(gpu$temperature_max_c, "C", 0)),
      ksl_kv("Total GPU power", ksl_fmt_num(gpu$power_total_w, "W", 0)),
      div(class = "ksl-note",
          "GPU power is measured by nvidia-smi and is a subset of whole-server ",
          "power shown on the Overview tab. They are different quantities.")
    )
  )
}

# --- tab: Sensors -----------------------------------------------------------

ksl_tab_sensors <- function(node) {
  bmc <- node$bmc
  if (!identical(bmc$status, "ok")) {
    return(div(class = "ksl-empty", tagList(
      ksl_pill(toupper(gsub("_", " ", ksl_or_dash(bmc$status))),
               ksl_status_kind(bmc$status)), br(), br(),
      span(class = "ksl-muted", ksl_or_dash(bmc$detail, "")))))
  }
  temps <- bmc$temperatures
  rows <- lapply(temps, function(t) {
    tags$tr(tags$td(ksl_or_dash(t$sensor)),
            tags$td(ksl_fmt_num(t$value_c, "C", 0)),
            tags$td(ksl_or_dash(t$state)))
  })
  tagList(
    ksl_section("Temperature sensors (in-band IPMI)",
      if (length(rows) > 0)
        tags$table(class = "ksl-table",
          tags$thead(tags$tr(tags$th("Sensor"), tags$th("Reading"),
                             tags$th("State"))),
          tags$tbody(rows))
      else div(class = "ksl-empty", "No temperature sensors reported")
    ),
    ksl_section("Power",
      ksl_kv("Server power (DCMI)", ksl_metric_span(bmc$power_w, digits = 0)),
      ksl_kv("Average power", ksl_fmt_num(bmc$power_avg_w, "W", 0)),
      ksl_kv("Power state", ksl_or_dash(bmc$power_state)),
      ksl_kv("Power supplies reporting", ksl_or_dash(bmc$psu_reported)),
      ksl_kv("BMC address", ksl_or_dash(bmc$bmc_ip))
    ),
    div(class = "ksl-note", strong("Access: in-band. "), bmc$limitation,
        " Out-of-band Redfish/IPMI is not reachable from hpcmaster1 yet, so ",
        "these sensors are unavailable when the node's OS is down.")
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

ksl_tab_sel <- function(node) {
  bmc <- node$bmc
  count <- if (identical(bmc$status, "ok")) bmc$sel_entries else NULL
  tagList(
    ksl_section("System Event Log",
      ksl_kv("Entries", if (is.null(count)) span(class = "ksl-na", "unknown")
             else count),
      div(class = "ksl-note",
        "Only the SEL entry count is collected by the cluster-wide probe. ",
        "Severity breakdown and the full event list are Phase 4. ",
        "Entry count alone is not treated as a fault: every node here carries ",
        "at least one benign SEL record.")),
    ksl_tab_pending("SEL detail viewer",
      "Requires the on-demand SEL probe (Phase 4). SEL Clear stays disabled.")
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
      ksl_kv("Uptime", if (is.null(node$os$uptime_s$value)) "\u2014"
             else ksl_fmt_uptime(node$os$uptime_s$value))),
    ksl_section("Capabilities",
      ksl_kv("DCGM available", if (isTRUE(hw$dcgm_available)) "yes" else "no"),
      div(class = "ksl-note",
          "Missing dcgmi or racadm is a missing optional tool, not a hardware ",
          "fault."))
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
ksl_node_header <- function(node) {
  loc <- if (is.null(node$location$rack)) "unracked"
         else sprintf("%s / U%s", node$location$rack, node$location$rack_unit)
  div(class = "ksl-drawer-head",
    div(class = "ksl-drawer-title", node$node),
    div(class = "ksl-drawer-sub", loc),
    div(class = "ksl-drawer-pills",
      ksl_pill(ksl_or_dash(node$health$state), ksl_status_kind(node$health$state)),
      ksl_pill(sprintf("SLURM %s", ksl_or_dash(node$slurm$state)),
               ksl_status_kind(node$slurm$state)),
      ksl_pill(sprintf("SSH %s", toupper(ksl_or_dash(node$ssh$status))),
               ksl_status_kind(node$ssh$status)),
      if (!is.null(node$slurm$active_jobs))
        ksl_pill(sprintf("%s JOBS", node$slurm$active_jobs), "neutral") else NULL
    ))
}

#' Full node drawer with tabs (rule 17, plus Console listed as Phase 6).
ksl_node_drawer <- function(node) {
  tagList(
    ksl_node_header(node),
    tabsetPanel(id = "node_tabs", type = "tabs",
      tabPanel("Overview", ksl_tab_overview(node)),
      tabPanel("Slurm",    ksl_tab_slurm(node)),
      tabPanel("Jobs",     ksl_tab_jobs(node)),
      tabPanel("GPU",      ksl_tab_gpu(node)),
      tabPanel("Sensors",  ksl_tab_sensors(node)),
      tabPanel("SEL",      ksl_tab_sel(node)),
      tabPanel("BIOS",     ksl_tab_pending("BIOS inventory and compliance",
        "Phase 5. Requires out-of-band Redfish access, which is not reachable from hpcmaster1 yet.")),
      tabPanel("Hardware", ksl_tab_hardware(node)),
      tabPanel("Console",  ksl_tab_pending("Remote console (SSH / SOL / vendor)",
        paste("Phase 6. SOL and vendor consoles need out-of-band BMC access,",
              "which is not currently routable from hpcmaster1. An SSH console",
              "requires the WebSocket console service on hpcmaster1."))),
      tabPanel("Maintenance", ksl_tab_pending("Maintenance workflow",
        "Phase 2. Drain and Resume with confirmation, validation, audit and post-action state verification."))
    )
  )
}
