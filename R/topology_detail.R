# =============================================================================
# topology_detail.R — detailed component callout views for COPS hardware topology
# =============================================================================
#
# These functions render the zoomed component detail pages.  They are sourced
# after R/topology.R in app.R, so cops_component_detail() here overrides the
# earlier minimal stub.  The detail pages are telemetry-aware: cops_component_detail
# receives the static comp$data plus the live telemetry list for the selected node.
#
# Design rules:
#   - OS data is preferred and shown first.
#   - BMC data is used for sensors and hardware-only fields.
#   - Fake zeros / placeholders are avoided; missing values are "Unknown" or omitted.
#   - Each section shows the source of important values when available.
#   - The existing COPS dark theme and cops_* helpers are reused.

# ---------------------------------------------------------------------------
# Common helpers
# ---------------------------------------------------------------------------

# Detail-panel sections are native horizontal scroll regions when a dense
# table outgrows the panel — tabindex makes that region keyboard-focusable
# (WCAG: scrollable content must be reachable) without extra wiring.
cops_topo_section <- function(title, ...) {
  cops_section(title, ..., tabindex = "0")
}

cops_topo_value <- function(v, unit = "", digits = 0, default = "Unknown") {
  if (!is.finite(v)) return(default)
  if (identical(unit, "C")) return(paste0(round(v, digits), "°C"))
  if (identical(unit, "%")) return(paste0(round(v, digits), "%"))
  if (identical(unit, "MHz")) return(paste0(round(v, digits), " MHz"))
  if (identical(unit, "GHz")) return(paste0(round(v, digits), " GHz"))
  if (identical(unit, "W")) return(paste0(round(v, digits), " W"))
  if (identical(unit, "A")) return(paste0(round(v, digits), " A"))
  if (identical(unit, "V")) return(paste0(round(v, digits), " V"))
  if (identical(unit, "MB/s")) return(paste0(round(v, digits), " MB/s"))
  if (identical(unit, "Gb/s")) return(paste0(round(v, digits), " Gb/s"))
  if (identical(unit, "MB")) return(paste0(round(v, digits), " MB"))
  if (identical(unit, "GB")) return(paste0(round(v, digits), " GB"))
  if (identical(unit, "RPM")) return(paste0(round(v, digits), " RPM"))
  paste0(round(v, digits), if (nzchar(unit)) paste0(" ", unit) else "")
}

cops_topo_source_tag <- function(source) {
  src <- cops_or_empty(source, "unknown")
  kind <- switch(tolower(src),
                 "ssh" = "good",
                 "os" = "good",
                 "bmc" = "warn",
                 "ipmi" = "warn",
                 "racadm" = "warn",
                 "dmidecode" = "neutral",
                 "lscpu" = "neutral",
                 "ethtool" = "neutral",
                 "smartctl" = "neutral",
                 "sensors" = "neutral",
                 "derived" = "muted",
                 "unknown" = "muted",
                 "muted")
  cops_pill(toupper(src), kind)
}

cops_topo_check <- function(label, ok, detail = "") {
  state <- if (isTRUE(ok)) "good" else if (isTRUE(!ok)) "warn" else "muted"
  icon <- if (isTRUE(ok)) "✓" else if (isTRUE(!ok)) "✗" else "?"
  cops_kv(paste(icon, label), paste(if (nzchar(detail)) detail else if (isTRUE(ok)) "OK" else if (isTRUE(!ok)) "Check" else "Unknown",
                                    if (nzchar(detail)) "" else ""))
}

cops_topo_health_list <- function(items) {
  if (length(items) == 0) return(NULL)
  shiny::div(class = "cops-topo-health",
             do.call(shiny::tagList, lapply(items, function(i) {
               if (is.null(i)) return(NULL)
               i
             })))
}

#' Render a small SVG sparkline from a numeric vector.
cops_sparkline_svg <- function(values, mode = "cpu", width = 280, height = 60, max = NULL) {
  values <- as.numeric(values)
  if (length(values) < 2 || all(!is.finite(values))) {
    return(shiny::tags$svg(viewBox = paste("0 0", width, height),
                           width = "100%", height = "100%",
                           class = "cops-sparkline",
                           cops_text(width / 2, height / 2, "No data", size = "10px", fill = "#8b949e")))
  }
  v <- values[is.finite(values)]
  if (length(v) == 0) return(shiny::tags$svg())
  lo <- if (is.null(max)) min(v, na.rm = TRUE) else 0
  hi <- if (is.null(max)) max(v, na.rm = TRUE) else max
  if (hi == lo) hi <- lo + 1
  pts <- lapply(seq_along(values), function(i) {
    x <- (i - 1) * (width / (length(values) - 1))
    y <- if (is.finite(values[i])) {
      height - ((values[i] - lo) / (hi - lo)) * (height - 4) - 2
    } else NA_real_
    list(x = x, y = y)
  })
  pts <- pts[vapply(pts, function(p) !is.na(p$y), logical(1))]
  if (length(pts) < 2) {
    return(shiny::tags$svg(viewBox = paste("0 0", width, height),
                           width = "100%", height = "100%",
                           class = "cops-sparkline",
                           cops_text(width / 2, height / 2, "No data", size = "10px", fill = "var(--cops-topo-text-dim)")))
  }
  d <- paste0("M", pts[[1]]$x, ",", pts[[1]]$y,
              paste(vapply(pts[-1], function(p) paste0(" L", p$x, ",", p$y), character(1)), collapse = ""))
  stroke <- tryCatch(cops_bar_color(if (is.null(max)) 1 else max(0, min(1, mean(v, na.rm = TRUE) / max))), error = function(e) "var(--cops-info)")
  shiny::tags$svg(viewBox = paste("0 0", width, height),
                  width = "100%", height = "100%",
                  class = "cops-sparkline",
                  shiny::tags$path(d = d, fill = "none", stroke = stroke, "stroke-width" = 2, "stroke-linecap" = "round", "stroke-linejoin" = "round"))
}

# ---------------------------------------------------------------------------
# CPU detail
# ---------------------------------------------------------------------------

#' Find the live telemetry package matching a CPU socket index (1-based).
cops_cpu_telemetry_package <- function(telemetry, socket_idx) {
  if (is.null(telemetry) || is.null(telemetry$cpu)) return(NULL)
  pkgs <- telemetry$cpu$packages
  if (is.null(pkgs)) return(NULL)
  # Try matching by package_id (0-based).
  for (p in pkgs) {
    if (isTRUE(p$package_id == socket_idx - 1L)) return(p)
  }
  # Fall back to the index in the package list.
  if (socket_idx <= length(pkgs)) return(pkgs[[socket_idx]])
  NULL
}

#' Render a per-physical-core utilization heat map for one CPU package.
cops_cpu_heatmap_svg <- function(cores, width = 400, height = 220) {
  n <- length(cores)
  if (n == 0) return(shiny::tags$svg())
  # Choose a compact grid.
  cols <- if (n <= 4) n else if (n <= 8) 4L else if (n <= 16) 8L else if (n <= 32) 8L else if (n <= 64) 8L else 16L
  rows <- as.integer(ceiling(n / cols))
  pad <- 4
  cell_w <- (width - 2 * pad - (cols - 1) * pad) / cols
  cell_h <- (height - 2 * pad - (rows - 1) * pad) / rows
  cell <- min(cell_w, cell_h)
  grid_w <- cols * cell + (cols - 1) * pad
  grid_h <- rows * cell + (rows - 1) * pad
  ox <- (width - grid_w) / 2
  oy <- (height - grid_h) / 2

  children <- list()
  for (i in seq_along(cores)) {
    c <- cores[[i]]
    col <- (i - 1L) %% cols
    row <- (i - 1L) %/% cols
    x <- ox + col * (cell + pad)
    y <- oy + row * (cell + pad)
    fill <- if (isTRUE(c$online)) {
      if (is.finite(c$usage_pct)) {
        tryCatch(cops_bar_color(c$usage_pct / 100), error = function(e) "var(--cops-good)")
      } else "var(--cops-topo-border)"
    } else "var(--cops-topo-surface)"
    stroke <- if (isTRUE(c$online)) "var(--cops-topo-text-dim)" else "var(--cops-bad)"
    text_col <- if (isTRUE(c$online) && is.finite(c$usage_pct) && c$usage_pct > 60) "var(--cops-text-invert)" else "var(--cops-contrast)"

    tooltip <- sprintf("Physical Core %s\nLogical CPUs: %s\nUsage: %s\nFreq: %s\nOnline: %s",
                       cops_or_dash(c$core_id, "?"),
                       if (length(c$logical_ids) > 0) paste(c$logical_ids, collapse = ", ") else "none",
                       if (is.finite(c$usage_pct)) paste0(round(c$usage_pct), "%") else "Unknown",
                       if (is.finite(c$freq_mhz)) paste0(round(c$freq_mhz), " MHz") else "Unknown",
                       if (isTRUE(c$online)) "Yes" else "No")

    children[[length(children) + 1L]] <- shiny::tags$g(class = "cops-topo-heat-cell",
      shiny::tags$title(tooltip),
      cops_rect(x, y, cell, cell, rx = 3, fill = fill, stroke = stroke, stroke_width = 1),
      if (cell >= 14 && is.finite(c$usage_pct)) cops_text(x + cell / 2, y + cell / 2 + 3, paste0(round(c$usage_pct), "%"), size = sprintf("%dpx", max(7, round(cell * 0.25))), fill = text_col, weight = "bold", max_width = cell - 2) else NULL
    )
  }
  do.call(shiny::tags$svg, c(list(viewBox = paste("0 0", width, height),
                                  width = "100%", height = "100%",
                                  preserveAspectRatio = "xMidYMid meet",
                                  class = "cops-cpu-heatmap"), children))
}

cops_detail_cpu <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  pkg <- cops_cpu_telemetry_package(telemetry, cops_or_num(d$socket_index, 1L))

  # Per-socket live data.
  pkg_usage <- if (!is.null(pkg) && is.finite(pkg$usage_pct)) pkg$usage_pct else cops_or_num(d$utilization_pct, NA)
  pkg_freq <- if (!is.null(pkg) && is.finite(pkg$freq_mhz)) pkg$freq_mhz else cops_or_num(d$current_mhz, NA)
  pkg_temp <- if (!is.null(pkg) && is.finite(pkg$temp_c)) pkg$temp_c else cops_or_num(d$temperature_c, NA)
  pkg_power <- if (!is.null(pkg) && is.finite(pkg$power_w)) pkg$power_w else cops_or_num(node$bmc$power_w, NA)

  # Base / current from inventory.
  physical <- cops_or_num(d$physical_cores, NA)
  threads <- cops_or_num(d$threads, NA)
  base_mhz <- cops_or_num(d$max_mhz, NA)

  smt <- if (!is.null(telemetry$cpu$smt_enabled)) {
    isTRUE(telemetry$cpu$smt_enabled)
  } else if (is.finite(physical) && is.finite(threads) && physical > 0) {
    threads / physical > 1
  } else NA

  # Health checks.
  health <- list()
  if (is.finite(physical) && is.finite(threads) && physical > 0) {
    health[[length(health) + 1L]] <- cops_topo_check(
      "Cores/threads match topology",
      isTRUE(threads %% physical == 0),
      if (isTRUE(threads %% physical == 0)) paste(threads / physical, "threads/core") else "Unexpected core/thread ratio"
    )
  }
  if (!is.null(pkg) && length(pkg$cores) > 0) {
    offline <- vapply(pkg$cores, function(c) isTRUE(c$online == FALSE), logical(1))
    if (any(offline)) {
      health[[length(health) + 1L]] <- cops_topo_check(
        "All cores online", FALSE, paste(sum(offline), "core(s) offline"))
    } else {
      health[[length(health) + 1L]] <- cops_topo_check("All cores online", TRUE)
    }
  } else {
    health[[length(health) + 1L]] <- cops_topo_check("All cores online", NA)
  }
  # Temperature / frequency sanity.
  if (is.finite(pkg_temp) && pkg_temp > 95) {
    health[[length(health) + 1L]] <- cops_topo_check("Thermal throttling", FALSE, paste0("Package temp ", round(pkg_temp), "°C"))
  } else if (is.finite(pkg_temp)) {
    health[[length(health) + 1L]] <- cops_topo_check("Thermal throttling", TRUE)
  } else {
    health[[length(health) + 1L]] <- cops_topo_check("Thermal throttling", NA)
  }
  if (is.finite(pkg_freq) && is.finite(base_mhz) && base_mhz > 0 && pkg_freq / base_mhz < 0.5) {
    health[[length(health) + 1L]] <- cops_topo_check("Frequency normal", FALSE,
                                                     paste0("Current ", round(pkg_freq), " MHz vs base ", round(base_mhz), " MHz"))
  } else if (is.finite(pkg_freq)) {
    health[[length(health) + 1L]] <- cops_topo_check("Frequency normal", TRUE)
  } else {
    health[[length(health) + 1L]] <- cops_topo_check("Frequency normal", NA)
  }

  summary <- shiny::div(class = "cops-topo-summary",
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_or_dash(physical)),
      shiny::div(class = "cops-topo-summary-label", "Cores")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_or_dash(threads)),
      shiny::div(class = "cops-topo-summary-label", "Threads")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(pkg_usage, "%", 0)),
      shiny::div(class = "cops-topo-summary-label", "Load")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(pkg_freq, "MHz", 0)),
      shiny::div(class = "cops-topo-summary-label", "Current")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(base_mhz, "MHz", 0)),
      shiny::div(class = "cops-topo-summary-label", "Base")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(pkg_temp, "C", 0)),
      shiny::div(class = "cops-topo-summary-label", "Temp")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(pkg_power, "W", 0)),
      shiny::div(class = "cops-topo-summary-label", "Power")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_pill(if (isTRUE(smt)) "SMT ON" else if (isFALSE(smt)) "SMT OFF" else "SMT Unknown", if (isTRUE(smt)) "warn" else "neutral")),
      shiny::div(class = "cops-topo-summary-label", "Health"))
  )

  identity_col <- shiny::div(class = "cops-detail-col",
    cops_kv("Socket", cops_or_dash(d$socket)),
    cops_kv("Manufacturer", cops_or_dash(d$manufacturer)),
    cops_kv("Model", cops_or_dash(cops_cpu_clean_model(d$model))),
    cops_kv("Family", cops_or_dash(d$family)),
    cops_kv("Architecture", cops_or_dash(d$architecture)),
    cops_kv("Microcode", cops_or_dash(d$microcode))
  )

  data_col <- shiny::div(class = "cops-detail-col",
    cops_kv("Physical cores", cops_or_dash(physical)),
    cops_kv("Logical CPUs", cops_or_dash(threads)),
    cops_kv("Threads per core", if (is.finite(physical) && physical > 0) cops_or_dash(threads / physical) else "Unknown"),
    cops_kv("Hyper-Threading / SMT", if (isTRUE(smt)) "Enabled" else if (isFALSE(smt)) "Disabled" else "Unknown"),
    cops_kv("Current avg frequency", cops_topo_value(pkg_freq, "MHz", 0)),
    cops_kv("Base frequency", cops_topo_value(base_mhz, "MHz", 0)),
    cops_kv("Max frequency", cops_topo_value(d$max_mhz, "MHz", 0)),
    cops_kv("Scaling governor", cops_or_dash(d$scaling_governor)),
    cops_kv("L1d", cops_or_dash(cops_or_empty(d$cache_l1d, d$cache_l1))),
    cops_kv("L1i", cops_or_dash(cops_or_empty(d$cache_l1i, d$cache_l1))),
    cops_kv("L2", cops_or_dash(d$cache_l2)),
    cops_kv("L3", cops_or_dash(d$cache_l3)),
    cops_kv("Package temperature", cops_topo_value(pkg_temp, "C", 0)),
    cops_kv("Package power", cops_topo_value(pkg_power, "W", 0)),
    cops_kv("Thermal throttle state", cops_or_dash(d$thermal_throttle, "Unknown"))
  )

  history_panels <- if (!is.null(history) && !is.null(history$cpu)) {
    h <- history$cpu
    shiny::div(class = "cops-topo-history",
      shiny::div(class = "cops-topo-section-title", "Live history"),
      shiny::fluidRow(
        shiny::column(6, shiny::div(class = "cops-topo-mini-chart",
          shiny::div("Package utilization %"),
          cops_sparkline_svg(h$package_util_pct, "cpu", 280, 60, 100))),
        shiny::column(6, shiny::div(class = "cops-topo-mini-chart",
          shiny::div("Package temperature °C"),
          cops_sparkline_svg(h$package_temp_c, "temperature", 280, 60, 100)))
      ),
      shiny::fluidRow(
        shiny::column(6, shiny::div(class = "cops-topo-mini-chart",
          shiny::div("Package power W"),
          cops_sparkline_svg(h$package_power_w, "power", 280, 60, 500))),
        shiny::column(6, shiny::div(class = "cops-topo-mini-chart",
          shiny::div("Package frequency MHz"),
          cops_sparkline_svg(h$package_freq_mhz, "cpu", 280, 60, 4000)))
      )
    )
  } else NULL

  shiny::tagList(
    summary,
    cops_topo_section("Source", cops_kv("Data source", cops_topo_source_tag(d$source))),
    shiny::div(class = "cops-topo-identity-row",
      shiny::fluidRow(
        shiny::column(6, identity_col),
        shiny::column(6, data_col)
      )
    ),
    if (length(health) > 0) cops_topo_section("Health checks", cops_topo_health_list(health)) else NULL,
    history_panels
  )
}

#' Clean duplicated vendor text from CPU model names.
cops_cpu_clean_model <- function(model) {
  m <- cops_or_empty(model, "")
  if (m == "") return(m)
  m <- gsub("\\s+", " ", m)
  m <- gsub("(?i)Intel\\s*\\(R\\)\\s*", "", m, perl = TRUE)
  m <- gsub("(?i)AMD\\s*\\(R\\)\\s*", "", m, perl = TRUE)
  m <- gsub("(?i)Advanced Micro Devices,\\s*Inc\\.", "AMD", m, perl = TRUE)
  m <- gsub("(?i)\\bCPU\\b\\s*", "", m, perl = TRUE)
  m <- gsub("(?i)\\s*@\\s*[0-9.]+\\s*(GHz|MHz)", "", m, perl = TRUE)
  trimws(m)
}

#' Extract the clock speed (e.g. "2.20 GHz") from a CPU model string.
cops_cpu_model_freq <- function(model) {
  m <- cops_or_empty(model, "")
  m <- regmatches(m, regexpr("[0-9.]+\\s*(GHz|MHz)", m, ignore.case = TRUE))
  if (length(m) == 0 || !nzchar(m[1])) return(NA_character_)
  m[1]
}

# ---------------------------------------------------------------------------
# DIMM / memory detail
# ---------------------------------------------------------------------------

cops_dimm_state_pill <- function(m) {
  populated <- m$populated
  if (isTRUE(populated)) return(cops_pill("Healthy", "good"))
  if (isFALSE(populated)) return(cops_pill("Empty", "muted"))
  if (is.na(populated)) return(cops_pill("Unknown", "muted"))
  cops_pill("Unknown", "muted")
}

cops_dimm_grid_svg <- function(dimms, width = 340, height = 160) {
  n <- length(dimms)
  if (n == 0) return(shiny::tags$svg())
  cols <- if (n <= 4) 2L else if (n <= 8) 4L else 8L
  rows <- as.integer(ceiling(n / cols))
  pad <- 6
  cell_w <- (width - 2 * pad - (cols - 1) * pad) / cols
  cell_h <- (height - 2 * pad - (rows - 1) * pad) / rows
  cell <- min(cell_w, cell_h)
  grid_w <- cols * cell + (cols - 1) * pad
  grid_h <- rows * cell + (rows - 1) * pad
  ox <- (width - grid_w) / 2
  oy <- (height - grid_h) / 2

  children <- list()
  for (i in seq_along(dimms)) {
    m <- dimms[[i]]
    col <- (i - 1L) %% cols
    row <- (i - 1L) %/% cols
    x <- ox + col * (cell + pad)
    y <- oy + row * (cell + pad)
    fill <- if (isTRUE(m$populated)) {
      if (is.finite(cops_or_num(m$size, 0)) && cops_or_num(m$size, 0) > 0) "#a371f7" else "#f0883e"
    } else if (is.na(m$populated)) {
      "#6F7D90"
    } else {
      "#21262d"
    }
    stroke <- if (isTRUE(m$populated)) "#a371f7" else if (is.na(m$populated)) "#6F7D90" else "#30363d"
    size <- if (isTRUE(m$populated) && is.finite(cops_or_num(m$size, 0))) {
      paste0(round(cops_or_num(m$size, 0) / 1024, 1), " GB")
    } else if (isTRUE(m$populated)) "Populated" else if (is.na(m$populated)) "?" else "Empty"
    label <- cops_or_dash(m$locator, as.character(i))
    tooltip <- paste0(label, "\n", size, "\n", cops_or_dash(m$type, "Type unknown"), "\n", cops_or_dash(m$speed, "Speed unknown"), "\n", cops_or_dash(m$manufacturer))
    children[[length(children) + 1L]] <- shiny::tags$g(class = "cops-topo-dimm-cell",
      shiny::tags$title(tooltip),
      cops_rect(x, y, cell, cell, rx = 2, fill = fill, stroke = stroke, stroke_width = 1),
      if (cell >= 20) cops_text(x + cell / 2, y + cell / 2 - 5, label, size = sprintf("%dpx", max(7, round(cell * 0.25))), fill = "#0b0b0b", weight = "bold") else NULL,
      if (cell >= 20) cops_text(x + cell / 2, y + cell / 2 + 8, size, size = sprintf("%dpx", max(6, round(cell * 0.18))), fill = "#0b0b0b") else NULL
    )
  }
  do.call(shiny::tags$svg, c(list(viewBox = paste("0 0", width, height),
                                  width = "100%", height = "100%",
                                  preserveAspectRatio = "xMidYMid meet"), children))
}

cops_detail_dimm <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  if (length(d) == 0) return(cops_topo_section("DIMMs", "No DIMMs"))
  all <- if (!is.null(node) && !is.null(node$inventory$memory)) node$inventory$memory else d
  populated <- all[vapply(all, function(m) isTRUE(m$populated), logical(1))]
  total_gb <- if (length(populated) > 0) sum(vapply(populated, function(m) cops_or_num(m$size, 0) / 1024, numeric(1)), na.rm = TRUE) else 0
  n_pop <- length(populated)
  n_total <- length(all)

  ddr <- cops_or_dash(unique(vapply(all, function(m) cops_or_dash(m$type, ""), character(1)))[1], "Unknown")
  ecc <- cops_or_dash(unique(vapply(all, function(m) cops_or_dash(m$ecc, "")[1], character(1)))[1], "Unknown")

  # Health
  health <- list()
  if (n_pop > 0 && n_total > 0) {
    health[[length(health) + 1L]] <- cops_topo_check("All slots populated", FALSE, paste0(n_pop, "/", n_total, " populated"))
  } else if (n_total > 0) {
    health[[length(health) + 1L]] <- cops_topo_check("All slots populated", TRUE)
  }
  health[[length(health) + 1L]] <- cops_topo_check("ECC enabled", !identical(tolower(ecc), "no") && !identical(tolower(ecc), "none"), cops_or_dash(ecc))

  summary <- shiny::div(class = "cops-topo-summary",
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", paste0(round(total_gb, 1), " GB")),
      shiny::div(class = "cops-topo-summary-label", "Total")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", paste0(n_pop, "/", n_total)),
      shiny::div(class = "cops-topo-summary-label", "Populated/Total")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_or_dash(ddr)),
      shiny::div(class = "cops-topo-summary-label", "Type")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_or_dash(ecc)),
      shiny::div(class = "cops-topo-summary-label", "ECC"))
  )

  table <- cops_topo_section("DIMM table",
    shiny::div(class = "cops-topo-table",
      shiny::div(class = "cops-topo-table-row cops-topo-table-head",
        lapply(c("Slot", "Capacity", "Speed", "Voltage", "Rank", "ECC", "Type", "Health"),
               function(x) shiny::div(class = "cops-topo-table-cell", x))),
      do.call(shiny::tagList, lapply(d, function(m) {
        size <- if (isTRUE(m$populated) && is.finite(cops_or_num(m$size, 0))) paste0(round(cops_or_num(m$size, 0) / 1024, 1), " GB") else if (isTRUE(m$populated)) "?" else "Empty"
        shiny::div(class = "cops-topo-table-row",
          shiny::div(class = "cops-topo-table-cell", cops_or_dash(m$locator)),
          shiny::div(class = "cops-topo-table-cell", size),
          shiny::div(class = "cops-topo-table-cell", cops_topo_value(cops_or_num(if (is.finite(cops_or_num(m$configured_speed, NA))) m$configured_speed else m$speed, NA), "MHz", 0, "—")),
          shiny::div(class = "cops-topo-table-cell", cops_or_dash(m$configured_voltage)),
          shiny::div(class = "cops-topo-table-cell", cops_or_dash(m$rank)),
          shiny::div(class = "cops-topo-table-cell", cops_or_dash(m$ecc)),
          shiny::div(class = "cops-topo-table-cell", cops_or_dash(m$type, if (isTRUE(m$populated)) "DDR" else "—")),
          shiny::div(class = "cops-topo-table-cell", cops_dimm_state_pill(m)))
      }))
    )
  )

  details <- cops_topo_section("Per-DIMM details",
    do.call(shiny::tagList, lapply(seq_along(d), function(i) {
      m <- d[[i]]
      size <- if (isTRUE(m$populated) && is.finite(cops_or_num(m$size, 0))) paste0(round(cops_or_num(m$size, 0) / 1024, 1), " GB") else if (isTRUE(m$populated)) "?" else "Empty"
      cops_kv(paste0("Slot ", cops_or_dash(m$locator, i)),
             paste(size, cops_or_dash(m$manufacturer), cops_or_dash(m$part_number), cops_or_dash(m$serial), cops_or_dash(m$bank)))
    }))
  )

  shiny::tagList(
    summary,
    cops_topo_section("Source", cops_kv("Data source", cops_topo_source_tag(d[[1]]$source))),
    shiny::div(class = "cops-topo-heatmap-wrap",
               shiny::div(class = "cops-topo-section-title", "DIMM socket layout"),
               cops_dimm_grid_svg(d)),
    table,
    details,
    if (length(health) > 0) cops_topo_section("Health checks", cops_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# Drive detail
# ---------------------------------------------------------------------------

cops_drive_state_pill <- function(state) {
  st <- tolower(cops_or_empty(state, "unknown"))
  if (st %in% c("running", "ok", "in_sync", "online", "active", "good")) return(cops_pill(toupper(st), "good"))
  if (st %in% c("rebuilding", "degraded", "predictive", "foreign")) return(cops_pill(toupper(st), "warn"))
  if (st %in% c("failed", "fault", "missing", "offline")) return(cops_pill(toupper(st), "bad"))
  cops_pill(toupper(st), "muted")
}

cops_drive_detail <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  if (length(d) == 0) return(cops_topo_section("Drives", "No drives"))
  capacities <- vapply(d, function(x) {
    g <- cops_or_num(x$size_gb, NA)
    if (is.finite(g)) return(g)
    cops_size_to_gb(cops_or_empty(x$size))
  }, numeric(1))
  total_gb <- if (any(is.finite(capacities))) sum(capacities, na.rm = TRUE) else 0
  n <- length(d)
  failed <- sum(vapply(d, function(x) tolower(cops_or_empty(x$state, "")) %in% c("failed", "fault", "offline"), logical(1)))

  summary <- shiny::div(class = "cops-topo-summary",
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", n),
      shiny::div(class = "cops-topo-summary-label", "Drives")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", paste0(round(total_gb, 1), " TB")),
      shiny::div(class = "cops-topo-summary-label", "Raw capacity")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_or_dash(unique(vapply(d, function(x) tolower(cops_or_empty(x$media, "")), character(1)))[1], "Unknown")),
      shiny::div(class = "cops-topo-summary-label", "Media")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", if (failed > 0) cops_pill(paste(failed, "failed"), "bad") else cops_pill("All healthy", "good")),
      shiny::div(class = "cops-topo-summary-label", "Health"))
  )

  table <- cops_topo_section("Physical drives",
    do.call(shiny::tagList, lapply(seq_along(d), function(i) {
      drv <- d[[i]]
      gb <- cops_or_num(drv$size_gb, NA)
      if (!is.finite(gb)) gb <- cops_size_to_gb(cops_or_empty(drv$size))
      cap <- if (is.finite(gb)) paste0(round(gb / 1024, 2), " TB") else cops_or_dash(drv$size)
      cops_kv(paste0("Bay ", cops_or_dash(drv$bay, i)),
             paste(cops_or_dash(drv$model), cap, cops_or_dash(drv$protocol), cops_drive_state_pill(drv$state)))
    }))
  )

  raids <- if (!is.null(node) && !is.null(node$inventory$raid_arrays) && length(node$inventory$raid_arrays) > 0) {
    cops_topo_section("Software RAID",
      do.call(shiny::tagList, lapply(node$inventory$raid_arrays, function(r) {
        cops_kv(paste0(r$name, " (", toupper(r$level), ")"),
               paste(paste(r$devices, collapse = ", "), paste0(toupper(r$state))))
      }))
    )
  } else NULL

  health <- list()
  if (failed > 0) health[[length(health) + 1L]] <- cops_topo_check("No failed drives", FALSE, paste(failed, "failed"))
  else health[[length(health) + 1L]] <- cops_topo_check("No failed drives", TRUE)

  shiny::tagList(
    summary,
    cops_topo_section("Source", cops_kv("Data source", cops_topo_source_tag(d[[1]]$source))),
    table,
    raids,
    if (length(health) > 0) cops_topo_section("Health checks", cops_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# PSU detail
# ---------------------------------------------------------------------------

cops_detail_psu <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  all <- if (!is.null(node) && !is.null(node$inventory$psus)) node$inventory$psus else list()
  if (length(all) == 0) all <- list(d)

  idx <- cops_or_num(d$index, 1L)
  pw <- cops_or_num(d$power_w, NA)
  rated <- cops_or_num(d$rated_w, NA)
  load_pct <- if (is.finite(pw) && is.finite(rated) && rated > 0) 100 * pw / rated else NA_real_
  voltage <- cops_or_num(d$voltage_v, NA)
  current <- cops_or_num(d$current_a, NA)
  temperature <- cops_or_num(d$temperature_c, NA)
  sensor_health <- tolower(cops_or_dash(d$health, "unknown"))

  # Peer context.
  peers <- do.call(shiny::tagList, lapply(all, function(p) {
    pidx <- cops_or_num(p$index, 1L)
    ppw <- cops_or_num(p$power_w, NA)
    active <- is.finite(ppw) && ppw > 0.1
    cops_kv(paste0("PSU", pidx), shiny::tagList(cops_topo_value(ppw, "W", 1), " ",
                                                if (active) cops_pill("Online", "good") else cops_pill("Standby", "muted")))
  }))

  # Redundancy.
  online_count <- sum(vapply(all, function(p) is.finite(cops_or_num(p$power_w, 0)) && cops_or_num(p$power_w, 0) > 0.1, logical(1)))
  redundancy <- if (length(all) > 1) {
    if (online_count >= length(all) - 1) cops_pill("Full", "good") else if (online_count > 0) cops_pill("Degraded", "warn") else cops_pill("Lost", "bad")
  } else {
    cops_pill("N/A", "muted")
  }

  health <- list()
  if (is.finite(voltage)) {
    health[[length(health) + 1L]] <- cops_topo_check("AC input present", voltage > 0)
  }
  health[[length(health) + 1L]] <- cops_topo_check("PSU output healthy", is.finite(pw) && pw > 0)
  if (sensor_health != "unknown") {
    health[[length(health) + 1L]] <- cops_topo_check(
      "BMC sensor health", sensor_health %in% c("ok", "healthy", "normal"),
      toupper(sensor_health))
  }
  if (is.finite(rated) && is.finite(pw)) {
    health[[length(health) + 1L]] <- cops_topo_check("Load within capacity", pw <= rated, paste0(round(pw), " / ", round(rated), " W"))
  }
  if (length(all) > 1) {
    health[[length(health) + 1L]] <- cops_topo_check("Redundancy maintained", online_count >= length(all) - 1,
                                                     paste0(online_count, "/", length(all), " online"))
  }

  summary <- shiny::div(class = "cops-topo-summary",
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(pw, "W", 1)),
      shiny::div(class = "cops-topo-summary-label", "Current")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(rated, "W", 0)),
      shiny::div(class = "cops-topo-summary-label", "Rated")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(load_pct, "%", 1)),
      shiny::div(class = "cops-topo-summary-label", "Load")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(voltage, "V", 1)),
      shiny::div(class = "cops-topo-summary-label", "Input")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(current, "A", 1)),
      shiny::div(class = "cops-topo-summary-label", "Current")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", redundancy),
      shiny::div(class = "cops-topo-summary-label", "Redundancy"))
  )

  details <- cops_topo_section("PSU details",
    cops_kv("Index", cops_or_dash(idx)),
    cops_kv("Presence", if (isTRUE(d$present)) "Present" else if (isFALSE(d$present)) "Absent" else "Unknown"),
    cops_kv("State", cops_or_dash(d$state)),
    cops_kv("Health", cops_or_dash(d$health)),
    cops_kv("Temperature", cops_topo_value(temperature, "C", 0)),
    cops_kv("Manufacturer", cops_or_dash(d$manufacturer)),
    cops_kv("Model", cops_or_dash(d$model)),
    cops_kv("Serial", cops_or_dash(d$serial))
  )

  shiny::tagList(
    summary,
    cops_topo_section("Source", cops_kv("Data source", cops_topo_source_tag(d$source))),
    cops_topo_section("Peer context", peers),
    details,
    if (length(health) > 0) cops_topo_section("Health checks", cops_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# NIC detail
# ---------------------------------------------------------------------------

cops_detail_nic <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  all <- if (!is.null(node) && !is.null(node$inventory$nics)) node$inventory$nics else list()

  admin <- tolower(cops_or_dash(d$admin_state, cops_or_dash(d$state, "unknown")))
  carrier <- tolower(cops_or_dash(d$carrier_state, if (isTRUE(d$link_detected)) "up" else "down"))
  speed_mbps <- cops_or_num(d$speed, NA)
  duplex <- cops_or_dash(d$duplex)
  mtu <- cops_or_num(d$mtu, NA)

  # Live rates if telemetry is available.
  live <- if (!is.null(telemetry) && !is.null(telemetry$nics) && !is.null(telemetry$nics[[d$name]])) {
    telemetry$nics[[d$name]]
  } else list()
  rx_rate <- cops_or_num(live$rx_rate_mbps, NA)
  tx_rate <- cops_or_num(live$tx_rate_mbps, NA)
  rx_errors <- cops_or_num(live$rx_errors, cops_or_num(d$rx_errors, 0))
  tx_errors <- cops_or_num(live$tx_errors, cops_or_num(d$tx_errors, 0))

  summary <- shiny::div(class = "cops-topo-summary",
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_pill(toupper(admin), if (admin == "up") "good" else if (admin == "down") "bad" else "muted")),
      shiny::div(class = "cops-topo-summary-label", "Admin")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_pill(toupper(carrier), if (carrier == "up") "good" else if (carrier == "down") "warn" else "muted")),
      shiny::div(class = "cops-topo-summary-label", "Carrier")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(speed_mbps, if (is.finite(speed_mbps) && speed_mbps >= 1000) "Gb/s" else "Mb/s", 0)),
      shiny::div(class = "cops-topo-summary-label", "Speed")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_or_dash(duplex, "—")),
      shiny::div(class = "cops-topo-summary-label", "Duplex")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_or_dash(mtu, "—")),
      shiny::div(class = "cops-topo-summary-label", "MTU")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_pill(if (isTRUE(d$is_uplink)) "Uplink" else "Downlink", if (isTRUE(d$is_uplink)) "good" else "neutral")),
      shiny::div(class = "cops-topo-summary-label", "Role"))
  )

  cidr <- cops_or_dash(d$ipv4)
  network <- if (nzchar(cidr) && grepl("/", cidr, fixed = TRUE)) {
    tryCatch({
      parts <- strsplit(cidr, "/", fixed = TRUE)[[1]]
      ip <- parts[1]
      plen <- as.integer(parts[2])
      i <- numeric_version(ip)
      # Naive IPv4 network calc; if this fails, keep raw.
      cidr
    }, error = function(e) cidr)
  } else cidr

  traffic <- if (is.finite(rx_rate) || is.finite(tx_rate)) {
    cops_topo_section("Live traffic",
      cops_kv("RX rate", cops_topo_value(rx_rate, "MB/s", 1)),
      cops_kv("TX rate", cops_topo_value(tx_rate, "MB/s", 1)),
      cops_kv("RX errors", cops_or_dash(rx_errors, "0")),
      cops_kv("TX errors", cops_or_dash(tx_errors, "0"))
    )
  } else NULL

  details <- cops_topo_section("NIC details",
    cops_kv("Name", cops_or_dash(d$name)),
    cops_kv("MAC", cops_or_dash(d$mac)),
    cops_kv("Vendor", cops_or_dash(d$vendor)),
    cops_kv("Model", cops_or_dash(d$model)),
    cops_kv("Driver", cops_or_dash(d$driver)),
    cops_kv("Firmware", cops_or_dash(d$firmware_version)),
    cops_kv("Bus / PCI", cops_or_dash(d$bus_info)),
    cops_kv("Speed", if (is.finite(speed_mbps)) paste0(if (speed_mbps >= 1000) speed_mbps / 1000 else speed_mbps, " ", if (speed_mbps >= 1000) "Gb/s" else "Mb/s") else "—"),
    cops_kv("Duplex", cops_or_dash(duplex, "—")),
    cops_kv("IPv4", cops_or_dash(d$ipv4)),
    cops_kv("Network", cops_or_dash(network)),
    cops_kv("Gateway", cops_or_dash(d$gateway))
  )

  health <- list()
  health[[length(health) + 1L]] <- cops_topo_check("Admin up", tolower(admin) == "up")
  health[[length(health) + 1L]] <- cops_topo_check("Carrier detected", tolower(carrier) == "up" || isTRUE(d$link_detected))
  health[[length(health) + 1L]] <- cops_topo_check("Full duplex", tolower(duplex) == "full", cops_or_dash(duplex))
  if (is.finite(speed_mbps) && speed_mbps > 0) {
    util_rx <- if (is.finite(rx_rate)) min(100, 100 * (rx_rate * 8) / speed_mbps) else NA
    util_tx <- if (is.finite(tx_rate)) min(100, 100 * (tx_rate * 8) / speed_mbps) else NA
    max_util <- max(util_rx, util_tx, na.rm = TRUE)
    health[[length(health) + 1L]] <- cops_topo_check("Speed within capacity", is.na(max_util) || max_util < 95,
                                                     if (is.finite(max_util)) paste0(round(max_util), "% utilization") else "Unknown")
  }
  health[[length(health) + 1L]] <- cops_topo_check("No RX errors", !is.finite(rx_errors) || rx_errors == 0, cops_or_dash(rx_errors, "0"))
  health[[length(health) + 1L]] <- cops_topo_check("No TX errors", !is.finite(tx_errors) || tx_errors == 0, cops_or_dash(tx_errors, "0"))

  shiny::tagList(
    summary,
    cops_topo_section("Source", cops_kv("Data source", cops_topo_source_tag(d$source))),
    details,
    traffic,
    if (length(health) > 0) cops_topo_section("Health checks", cops_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# Fan detail
# ---------------------------------------------------------------------------

cops_detail_fan <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  all <- if (!is.null(node) && !is.null(node$inventory$fans)) {
    node$inventory$fans
  } else if (!is.null(node) && !is.null(node$bmc$fans)) {
    node$bmc$fans
  } else list()
  if (length(all) == 0) all <- list(d)

  rpm <- cops_or_num(d$rpm, NA)
  target <- cops_or_num(d$target_rpm, NA)
  pwm <- cops_or_num(d$pwm_pct, NA)
  name <- cops_or_dash(d$name)

  peers <- do.call(shiny::tagList, lapply(all, function(f) {
    fr <- cops_or_num(f$rpm, NA)
    cops_kv(cops_or_dash(f$name), shiny::tagList(cops_topo_value(fr, "RPM", 0), " ",
                                                if (is.finite(fr) && fr > 0) cops_pill("Running", "good") else cops_pill("Stopped", "bad")))
  }))

  summary <- shiny::div(class = "cops-topo-summary",
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(rpm, "RPM", 0)),
      shiny::div(class = "cops-topo-summary-label", "Current")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(target, "RPM", 0)),
      shiny::div(class = "cops-topo-summary-label", "Target")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_topo_value(pwm, "%", 0)),
      shiny::div(class = "cops-topo-summary-label", "PWM")),
    shiny::div(class = "cops-topo-summary-item",
      shiny::div(class = "cops-topo-summary-value", cops_pill(if (is.finite(rpm) && rpm > 0) "Running" else "Stopped",
                                                             if (is.finite(rpm) && rpm > 0) "good" else "warn")),
      shiny::div(class = "cops-topo-summary-label", "State"))
  )

  health <- list()
  health[[length(health) + 1L]] <- cops_topo_check("Fan running", is.finite(rpm) && rpm > 0)
  if (is.finite(rpm) && is.finite(target) && target > 0) {
    health[[length(health) + 1L]] <- cops_topo_check("RPM within threshold", rpm > 0.5 * target && rpm < 1.5 * target,
                                                     paste0(round(rpm), " / ", round(target)))
  }
  if (length(all) > 1) {
    rpms <- vapply(all, function(f) cops_or_num(f$rpm, NA), numeric(1))
    if (all(is.finite(rpms))) {
      avg <- mean(rpms)
      outlier <- any(abs(rpms - avg) / avg > 0.5)
      health[[length(health) + 1L]] <- cops_topo_check("Fan group balanced", !outlier,
                                                       if (outlier) "Significant RPM spread" else "Balanced")
    }
  }

  shiny::tagList(
    summary,
    cops_topo_section("Source", cops_kv("Data source", cops_topo_source_tag(d$source))),
    cops_topo_section("Peer context", peers),
    cops_topo_section("Fan details",
      cops_kv("Name", name),
      cops_kv("Presence", cops_or_dash(d$presence)),
      cops_kv("Mode", cops_or_dash(d$mode))
    ),
    if (length(health) > 0) cops_topo_section("Health checks", cops_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# GPU / chassis / airflow dispatch stubs (kept compatible)
# ---------------------------------------------------------------------------

cops_detail_gpu <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  temp <- cops_or_num(d$temperature_c, NA)
  util <- cops_or_num(d$utilization_pct, NA)
  cops_topo_section("GPU",
    cops_kv("Name", cops_or_dash(d$name)),
    cops_kv("Brand", cops_or_dash(d$brand)),
    cops_kv("PCI", cops_or_dash(d$pci)),
    cops_kv("UUID", cops_or_dash(d$uuid)),
    cops_kv("Temperature", cops_topo_value(temp, "C", 0)),
    cops_kv("Utilization", cops_topo_value(util, "%", 0)),
    cops_kv("Power", cops_topo_value(d$power_w, "W", 1)),
    cops_kv("Power limit", cops_topo_value(d$power_limit_w, "W", 1)),
    cops_kv("Memory", cops_topo_value(d$memory_total_mb, "GB", 0)),
    cops_kv("Source", cops_topo_source_tag(d$source))
  )
}

cops_detail_chassis <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  sys <- if (is.null(d$system)) list() else d$system
  cops_topo_section("Chassis",
    cops_kv("Manufacturer", cops_or_dash(sys$manufacturer)),
    cops_kv("Model", cops_or_dash(sys$product_name)),
    cops_kv("Serial", cops_or_dash(sys$serial)),
    cops_kv("Chassis", cops_or_dash(sys$chassis)),
    cops_kv("U height", cops_or_dash(d$u)),
    cops_kv("Power total", cops_topo_value(d$power_total, "W", 0))
  )
}

cops_detail_airflow <- function() {
  cops_topo_section("Airflow", cops_kv("Direction", "Front intake → rear exhaust"))
}

# ---------------------------------------------------------------------------
# Drive detail
# ---------------------------------------------------------------------------

cops_detail_drive <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  if (is.null(d) || length(d) == 0) {
    return(cops_topo_section("Drives", "No drives"))
  }
  sizes <- vapply(d, function(x) {
    n <- cops_or_num(x$size_gb, NA_real_)
    if (is.finite(n) && n > 0) return(n)
    s <- cops_or_dash(x$size, "")
    if (!nzchar(s)) return(NA_real_)
    n <- suppressWarnings(as.numeric(gsub("[^0-9.]", "", s)))
    if (length(n) == 1 && is.finite(n)) n else NA_real_
  }, 0)
  total <- if (any(is.finite(sizes))) sum(sizes, na.rm = TRUE) else NA_real_
  ssd <- sum(vapply(d, function(x) tolower(cops_or_dash(x$media, "")) == "ssd" || isTRUE(x$rota == 0), logical(1)), na.rm = TRUE)
  hdd <- sum(vapply(d, function(x) tolower(cops_or_dash(x$media, "")) == "hdd" || isTRUE(x$rota == 1), logical(1)), na.rm = TRUE)

  summary <- c(
    list(cops_kv("Installed drives", length(d))),
    if (is.finite(total) && total > 0) list(cops_kv("Raw capacity", sprintf("%.0f GB", total))) else NULL,
    if (ssd > 0) list(cops_kv("SSDs", ssd)) else NULL,
    if (hdd > 0) list(cops_kv("HDDs", hdd)) else NULL
  )
  summary <- Filter(Negate(is.null), summary)

  headers <- c("Name", "Model", "Vendor", "Media", "Size", "State", "Protocol", "Serial")
  header <- shiny::tags$thead(shiny::tags$tr(lapply(headers, shiny::tags$th)))
  body <- shiny::tags$tbody(lapply(d, function(x) {
    media <- cops_or_dash(x$media, "")
    if (!nzchar(media)) {
      media <- if (isTRUE(x$rota == 0)) "SSD" else if (isTRUE(x$rota == 1)) "HDD" else ""
    }
    protocol <- cops_or_dash(x$protocol, cops_or_dash(x$tran, ""))
    if (identical(tolower(protocol), "disk")) protocol <- ""
    size <- cops_or_dash(x$size, "")
    if (!nzchar(size) && is.finite(cops_or_num(x$size_gb, NA_real_))) {
      size <- sprintf("%.0f GB", x$size_gb)
    }
    shiny::tags$tr(
      shiny::tags$td(cops_or_dash(x$name, cops_or_dash(x$locator, "Drive"))),
      shiny::tags$td(cops_or_dash(x$model, "")),
      shiny::tags$td(cops_or_dash(x$vendor, "")),
      shiny::tags$td(media),
      shiny::tags$td(size),
      shiny::tags$td(cops_or_dash(x$state, "")),
      shiny::tags$td(protocol),
      shiny::tags$td(cops_or_dash(x$serial, ""))
    )
  }))
  table <- shiny::tags$table(class = "cops-table", header, body)

  do.call(cops_topo_section, c(list("Drives"), summary, list(table)))
}

# ---------------------------------------------------------------------------
# Main dispatcher
# ---------------------------------------------------------------------------

cops_component_detail <- function(c, node = NULL, telemetry = NULL, history = NULL) {
  if (is.null(c) || is.null(c$type)) {
    return(shiny::div(class = "cops-empty", "No details for this component."))
  }
  d <- if (is.null(c$data)) list() else c$data
  tryCatch(switch(c$type,
                  chassis = cops_detail_chassis(d, node, telemetry, history),
                  title = cops_detail_chassis(d, node, telemetry, history),
                  airflow = cops_detail_airflow(),
                  cpu = cops_detail_cpu(d, node, telemetry, history),
                  dimm = cops_detail_dimm(d, node, telemetry, history),
                  drive = cops_detail_drive(d, node, telemetry, history),
                  gpu = cops_detail_gpu(d, node, telemetry, history),
                  nic = cops_detail_nic(d, node, telemetry, history),
                  psu = cops_detail_psu(d, node, telemetry, history),
                  fan = cops_detail_fan(d, node, telemetry, history),
                  shiny::div(class = "cops-empty", "No details for this component.")),
           error = function(e) {
             shiny::div(class = "cops-empty", paste("Error rendering details:", conditionMessage(e)))
           })
}
