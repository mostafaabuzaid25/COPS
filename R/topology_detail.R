# =============================================================================
# topology_detail.R — detailed component callout views for COPS hardware topology
# =============================================================================
#
# These functions render the zoomed component detail pages.  They are sourced
# after R/topology.R in app.R, so ksl_component_detail() here overrides the
# earlier minimal stub.  The detail pages are telemetry-aware: ksl_component_detail
# receives the static comp$data plus the live telemetry list for the selected node.
#
# Design rules:
#   - OS data is preferred and shown first.
#   - BMC data is used for sensors and hardware-only fields.
#   - Fake zeros / placeholders are avoided; missing values are "Unknown" or omitted.
#   - Each section shows the source of important values when available.
#   - The existing COPS dark theme and ksl_* helpers are reused.

# ---------------------------------------------------------------------------
# Common helpers
# ---------------------------------------------------------------------------

ksl_topo_value <- function(v, unit = "", digits = 0, default = "Unknown") {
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

ksl_topo_source_tag <- function(source) {
  src <- ksl_or_empty(source, "unknown")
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
  ksl_pill(toupper(src), kind)
}

ksl_topo_check <- function(label, ok, detail = "") {
  state <- if (isTRUE(ok)) "good" else if (isTRUE(!ok)) "warn" else "muted"
  icon <- if (isTRUE(ok)) "✓" else if (isTRUE(!ok)) "✗" else "?"
  ksl_kv(paste(icon, label), paste(if (nzchar(detail)) detail else if (isTRUE(ok)) "OK" else if (isTRUE(!ok)) "Check" else "Unknown",
                                    if (nzchar(detail)) "" else ""))
}

ksl_topo_health_list <- function(items) {
  if (length(items) == 0) return(NULL)
  shiny::div(class = "ksl-topo-health",
             do.call(shiny::tagList, lapply(items, function(i) {
               if (is.null(i)) return(NULL)
               i
             })))
}

#' Render a small SVG sparkline from a numeric vector.
ksl_sparkline_svg <- function(values, mode = "cpu", width = 280, height = 60, max = NULL) {
  values <- as.numeric(values)
  if (length(values) < 2 || all(!is.finite(values))) {
    return(shiny::tags$svg(viewBox = paste("0 0", width, height),
                           width = "100%", height = "100%",
                           class = "ksl-sparkline",
                           ksl_text(width / 2, height / 2, "No data", size = "10px", fill = "#8b949e")))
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
                           class = "ksl-sparkline",
                           ksl_text(width / 2, height / 2, "No data", size = "10px", fill = "#8b949e")))
  }
  d <- paste0("M", pts[[1]]$x, ",", pts[[1]]$y,
              paste(vapply(pts[-1], function(p) paste0(" L", p$x, ",", p$y), character(1)), collapse = ""))
  stroke <- tryCatch(ksl_metric_color(mode, if (is.null(max)) 1 else max(0, min(1, mean(v, na.rm = TRUE) / max))), error = function(e) "#58a6ff")
  shiny::tags$svg(viewBox = paste("0 0", width, height),
                  width = "100%", height = "100%",
                  class = "ksl-sparkline",
                  shiny::tags$path(d = d, fill = "none", stroke = stroke, "stroke-width" = 2, "stroke-linecap" = "round", "stroke-linejoin" = "round"))
}

# ---------------------------------------------------------------------------
# CPU detail
# ---------------------------------------------------------------------------

#' Find the live telemetry package matching a CPU socket index (1-based).
ksl_cpu_telemetry_package <- function(telemetry, socket_idx) {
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
ksl_cpu_heatmap_svg <- function(cores, width = 400, height = 220) {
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
        tryCatch(ksl_metric_color("cpu", c$usage_pct / 100), error = function(e) "#3fb950")
      } else "#30363d"
    } else "#161b22"
    stroke <- if (isTRUE(c$online)) "#8b949e" else "#f85149"
    text_col <- if (isTRUE(c$online) && is.finite(c$usage_pct) && c$usage_pct > 60) "#0b0b0b" else "#c9d1d9"

    tooltip <- sprintf("Physical Core %s\nLogical CPUs: %s\nUsage: %s\nFreq: %s\nOnline: %s",
                       ksl_or_dash(c$core_id, "?"),
                       if (length(c$logical_ids) > 0) paste(c$logical_ids, collapse = ", ") else "none",
                       if (is.finite(c$usage_pct)) paste0(round(c$usage_pct), "%") else "Unknown",
                       if (is.finite(c$freq_mhz)) paste0(round(c$freq_mhz), " MHz") else "Unknown",
                       if (isTRUE(c$online)) "Yes" else "No")

    children[[length(children) + 1L]] <- shiny::tags$g(class = "ksl-topo-heat-cell",
      shiny::tags$title(tooltip),
      ksl_rect(x, y, cell, cell, rx = 3, fill = fill, stroke = stroke, stroke_width = 1),
      if (cell >= 16) ksl_text(x + cell / 2, y + cell / 2 - 5, ksl_or_dash(c$core_id, "?"), size = sprintf("%dpx", max(8, round(cell * 0.3))), fill = text_col, weight = "bold") else NULL,
      if (cell >= 16 && is.finite(c$usage_pct)) ksl_text(x + cell / 2, y + cell / 2 + 8, paste0(round(c$usage_pct), "%"), size = sprintf("%dpx", max(7, round(cell * 0.22))), fill = text_col) else NULL
    )
  }
  do.call(shiny::tags$svg, c(list(viewBox = paste("0 0", width, height),
                                  width = "100%", height = "100%",
                                  preserveAspectRatio = "xMidYMid meet",
                                  class = "ksl-cpu-heatmap"), children))
}

ksl_detail_cpu <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  pkg <- ksl_cpu_telemetry_package(telemetry, ksl_or_num(d$socket_index, 1L))

  # Per-socket live data.
  pkg_usage <- if (!is.null(pkg) && is.finite(pkg$usage_pct)) pkg$usage_pct else ksl_or_num(d$utilization_pct, NA)
  pkg_freq <- if (!is.null(pkg) && is.finite(pkg$freq_mhz)) pkg$freq_mhz else ksl_or_num(d$current_mhz, NA)
  pkg_temp <- if (!is.null(pkg) && is.finite(pkg$temp_c)) pkg$temp_c else ksl_or_num(d$temperature_c, NA)
  pkg_power <- if (!is.null(pkg) && is.finite(pkg$power_w)) pkg$power_w else ksl_or_num(node$bmc$power_w, NA)

  # Base / current from inventory.
  physical <- ksl_or_num(d$physical_cores, NA)
  threads <- ksl_or_num(d$threads, NA)
  base_mhz <- ksl_or_num(d$max_mhz, NA)

  smt <- if (!is.null(telemetry$cpu$smt_enabled)) {
    isTRUE(telemetry$cpu$smt_enabled)
  } else if (is.finite(physical) && is.finite(threads) && physical > 0) {
    threads / physical > 1
  } else NA

  # Health checks.
  health <- list()
  if (is.finite(physical) && is.finite(threads) && physical > 0) {
    health[[length(health) + 1L]] <- ksl_topo_check(
      "Cores/threads match topology",
      isTRUE(threads %% physical == 0),
      if (isTRUE(threads %% physical == 0)) paste(threads / physical, "threads/core") else "Unexpected core/thread ratio"
    )
  }
  if (!is.null(pkg) && length(pkg$cores) > 0) {
    offline <- vapply(pkg$cores, function(c) isTRUE(c$online == FALSE), logical(1))
    if (any(offline)) {
      health[[length(health) + 1L]] <- ksl_topo_check(
        "All cores online", FALSE, paste(sum(offline), "core(s) offline"))
    } else {
      health[[length(health) + 1L]] <- ksl_topo_check("All cores online", TRUE)
    }
  } else {
    health[[length(health) + 1L]] <- ksl_topo_check("All cores online", NA)
  }
  # Temperature / frequency sanity.
  if (is.finite(pkg_temp) && pkg_temp > 95) {
    health[[length(health) + 1L]] <- ksl_topo_check("Thermal throttling", FALSE, paste0("Package temp ", round(pkg_temp), "°C"))
  } else if (is.finite(pkg_temp)) {
    health[[length(health) + 1L]] <- ksl_topo_check("Thermal throttling", TRUE)
  } else {
    health[[length(health) + 1L]] <- ksl_topo_check("Thermal throttling", NA)
  }
  if (is.finite(pkg_freq) && is.finite(base_mhz) && base_mhz > 0 && pkg_freq / base_mhz < 0.5) {
    health[[length(health) + 1L]] <- ksl_topo_check("Frequency normal", FALSE,
                                                     paste0("Current ", round(pkg_freq), " MHz vs base ", round(base_mhz), " MHz"))
  } else if (is.finite(pkg_freq)) {
    health[[length(health) + 1L]] <- ksl_topo_check("Frequency normal", TRUE)
  } else {
    health[[length(health) + 1L]] <- ksl_topo_check("Frequency normal", NA)
  }

  summary <- shiny::div(class = "ksl-topo-summary",
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_or_dash(physical)),
      shiny::div(class = "ksl-topo-summary-label", "Cores")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_or_dash(threads)),
      shiny::div(class = "ksl-topo-summary-label", "Threads")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(pkg_usage, "%", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Load")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(pkg_freq, "MHz", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Current")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(base_mhz, "MHz", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Base")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(pkg_temp, "C", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Temp")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(pkg_power, "W", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Power")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_pill(if (isTRUE(smt)) "SMT ON" else if (isFALSE(smt)) "SMT OFF" else "SMT Unknown", if (isTRUE(smt)) "warn" else "neutral")),
      shiny::div(class = "ksl-topo-summary-label", "Health"))
  )

  heatmap <- if (!is.null(pkg) && length(pkg$cores) > 0) {
    shiny::div(class = "ksl-topo-heatmap-wrap",
               shiny::div(class = "ksl-topo-section-title", "Per-core utilization"),
               ksl_cpu_heatmap_svg(pkg$cores))
  } else {
    shiny::div(class = "ksl-empty", "Live per-core data unavailable")
  }

  identity <- ksl_section("Identity",
    ksl_kv("Socket", ksl_or_dash(d$socket)),
    ksl_kv("Manufacturer", ksl_or_dash(d$manufacturer)),
    ksl_kv("Model", ksl_or_dash(ksl_cpu_clean_model(d$model))),
    ksl_kv("Family", ksl_or_dash(d$family)),
    ksl_kv("Architecture", ksl_or_dash(d$architecture)),
    ksl_kv("Microcode", ksl_or_dash(d$microcode))
  )

  topology_sec <- ksl_section("Topology",
    ksl_kv("Physical cores", ksl_or_dash(physical)),
    ksl_kv("Logical CPUs", ksl_or_dash(threads)),
    ksl_kv("Threads per core", if (is.finite(physical) && physical > 0) ksl_or_dash(threads / physical) else "Unknown"),
    ksl_kv("Hyper-Threading / SMT", if (isTRUE(smt)) "Enabled" else if (isFALSE(smt)) "Disabled" else "Unknown")
  )

  clock <- ksl_section("Clock",
    ksl_kv("Current average frequency", ksl_topo_value(pkg_freq, "MHz", 0)),
    ksl_kv("Base frequency", ksl_topo_value(base_mhz, "MHz", 0)),
    ksl_kv("Max frequency", ksl_topo_value(d$max_mhz, "MHz", 0)),
    ksl_kv("Scaling governor", ksl_or_dash(d$scaling_governor))
  )

  cache <- ksl_section("Cache",
    ksl_kv("L1d", ksl_or_dash(ksl_or_empty(d$cache_l1d, d$cache_l1))),
    ksl_kv("L1i", ksl_or_dash(ksl_or_empty(d$cache_l1i, d$cache_l1))),
    ksl_kv("L2", ksl_or_dash(d$cache_l2)),
    ksl_kv("L3", ksl_or_dash(d$cache_l3))
  )

  thermal <- ksl_section("Thermal / Power",
    ksl_kv("Package temperature", ksl_topo_value(pkg_temp, "C", 0)),
    ksl_kv("Package power", ksl_topo_value(pkg_power, "W", 0)),
    ksl_kv("Thermal throttle state", ksl_or_dash(d$thermal_throttle, "Unknown"))
  )

  history_panels <- if (!is.null(history) && !is.null(history$cpu)) {
    h <- history$cpu
    shiny::div(class = "ksl-topo-history",
      shiny::div(class = "ksl-topo-section-title", "Live history"),
      shiny::fluidRow(
        shiny::column(6, shiny::div(class = "ksl-topo-mini-chart",
          shiny::div("Package utilization %"),
          ksl_sparkline_svg(h$package_util_pct, "cpu", 280, 60, 100))),
        shiny::column(6, shiny::div(class = "ksl-topo-mini-chart",
          shiny::div("Package temperature °C"),
          ksl_sparkline_svg(h$package_temp_c, "temperature", 280, 60, 100)))
      ),
      shiny::fluidRow(
        shiny::column(6, shiny::div(class = "ksl-topo-mini-chart",
          shiny::div("Package power W"),
          ksl_sparkline_svg(h$package_power_w, "power", 280, 60, 500))),
        shiny::column(6, shiny::div(class = "ksl-topo-mini-chart",
          shiny::div("Package frequency MHz"),
          ksl_sparkline_svg(h$package_freq_mhz, "cpu", 280, 60, 4000)))
      )
    )
  } else NULL

  shiny::tagList(
    summary,
    ksl_section("Source", ksl_kv("Data source", ksl_topo_source_tag(d$source))),
    heatmap,
    identity,
    topology_sec,
    clock,
    cache,
    thermal,
    if (length(health) > 0) ksl_section("Health checks", ksl_topo_health_list(health)) else NULL,
    history_panels
  )
}

#' Clean duplicated vendor text from CPU model names.
ksl_cpu_clean_model <- function(model) {
  m <- ksl_or_empty(model, "")
  if (m == "") return(m)
  m <- gsub("\\s+", " ", m)
  m <- gsub("(?i)Intel\\s*\\(R\\)\\s*", "", m, perl = TRUE)
  m <- gsub("(?i)AMD\\s*\\(R\\)\\s*", "", m, perl = TRUE)
  m <- gsub("(?i)Advanced Micro Devices,\\s*Inc\\.", "AMD", m, perl = TRUE)
  trimws(m)
}

# ---------------------------------------------------------------------------
# DIMM / memory detail
# ---------------------------------------------------------------------------

ksl_dimm_state_pill <- function(m) {
  populated <- m$populated
  if (isTRUE(populated)) return(ksl_pill("Healthy", "good"))
  if (isFALSE(populated)) return(ksl_pill("Empty", "muted"))
  if (is.na(populated)) return(ksl_pill("Unknown", "muted"))
  ksl_pill("Unknown", "muted")
}

ksl_dimm_grid_svg <- function(dimms, width = 340, height = 160) {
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
      if (is.finite(ksl_or_num(m$size, 0)) && ksl_or_num(m$size, 0) > 0) "#a371f7" else "#f0883e"
    } else if (is.na(m$populated)) {
      "#6F7D90"
    } else {
      "#21262d"
    }
    stroke <- if (isTRUE(m$populated)) "#a371f7" else if (is.na(m$populated)) "#6F7D90" else "#30363d"
    size <- if (isTRUE(m$populated) && is.finite(ksl_or_num(m$size, 0))) {
      paste0(round(ksl_or_num(m$size, 0) / 1024, 1), " GB")
    } else if (isTRUE(m$populated)) "Populated" else if (is.na(m$populated)) "?" else "Empty"
    label <- ksl_or_dash(m$locator, as.character(i))
    tooltip <- paste0(label, "\n", size, "\n", ksl_or_dash(m$type, "Type unknown"), "\n", ksl_or_dash(m$speed, "Speed unknown"), "\n", ksl_or_dash(m$manufacturer))
    children[[length(children) + 1L]] <- shiny::tags$g(class = "ksl-topo-dimm-cell",
      shiny::tags$title(tooltip),
      ksl_rect(x, y, cell, cell, rx = 2, fill = fill, stroke = stroke, stroke_width = 1),
      if (cell >= 20) ksl_text(x + cell / 2, y + cell / 2 - 5, label, size = sprintf("%dpx", max(7, round(cell * 0.25))), fill = "#0b0b0b", weight = "bold") else NULL,
      if (cell >= 20) ksl_text(x + cell / 2, y + cell / 2 + 8, size, size = sprintf("%dpx", max(6, round(cell * 0.18))), fill = "#0b0b0b") else NULL
    )
  }
  do.call(shiny::tags$svg, c(list(viewBox = paste("0 0", width, height),
                                  width = "100%", height = "100%",
                                  preserveAspectRatio = "xMidYMid meet"), children))
}

ksl_detail_dimm <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  if (length(d) == 0) return(ksl_section("DIMMs", "No DIMMs"))
  all <- if (!is.null(node) && !is.null(node$inventory$memory)) node$inventory$memory else d
  populated <- all[vapply(all, function(m) isTRUE(m$populated), logical(1))]
  total_gb <- if (length(populated) > 0) sum(vapply(populated, function(m) ksl_or_num(m$size, 0) / 1024, numeric(1)), na.rm = TRUE) else 0
  n_pop <- length(populated)
  n_total <- length(all)

  ddr <- ksl_or_dash(unique(vapply(all, function(m) ksl_or_dash(m$type, ""), character(1)))[1], "Unknown")
  ecc <- ksl_or_dash(unique(vapply(all, function(m) ksl_or_dash(m$ecc, "")[1], character(1)))[1], "Unknown")

  # Health
  health <- list()
  if (n_pop > 0 && n_total > 0) {
    health[[length(health) + 1L]] <- ksl_topo_check("All slots populated", FALSE, paste0(n_pop, "/", n_total, " populated"))
  } else if (n_total > 0) {
    health[[length(health) + 1L]] <- ksl_topo_check("All slots populated", TRUE)
  }
  health[[length(health) + 1L]] <- ksl_topo_check("ECC enabled", !identical(tolower(ecc), "no") && !identical(tolower(ecc), "none"), ksl_or_dash(ecc))

  summary <- shiny::div(class = "ksl-topo-summary",
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", paste0(round(total_gb, 1), " GB")),
      shiny::div(class = "ksl-topo-summary-label", "Total")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", paste0(n_pop, "/", n_total)),
      shiny::div(class = "ksl-topo-summary-label", "Populated/Total")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_or_dash(ddr)),
      shiny::div(class = "ksl-topo-summary-label", "Type")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_or_dash(ecc)),
      shiny::div(class = "ksl-topo-summary-label", "ECC"))
  )

  table <- ksl_section("DIMM table",
    shiny::div(class = "ksl-topo-table",
      shiny::div(class = "ksl-topo-table-row ksl-topo-table-head",
        lapply(c("Slot", "Capacity", "Speed", "Voltage", "Rank", "ECC", "Type", "Health"),
               function(x) shiny::div(class = "ksl-topo-table-cell", x))),
      do.call(shiny::tagList, lapply(d, function(m) {
        size <- if (isTRUE(m$populated) && is.finite(ksl_or_num(m$size, 0))) paste0(round(ksl_or_num(m$size, 0) / 1024, 1), " GB") else if (isTRUE(m$populated)) "?" else "Empty"
        shiny::div(class = "ksl-topo-table-row",
          shiny::div(class = "ksl-topo-table-cell", ksl_or_dash(m$locator)),
          shiny::div(class = "ksl-topo-table-cell", size),
          shiny::div(class = "ksl-topo-table-cell", ksl_topo_value(ksl_or_num(if (is.finite(ksl_or_num(m$configured_speed, NA))) m$configured_speed else m$speed, NA), "MHz", 0, "—")),
          shiny::div(class = "ksl-topo-table-cell", ksl_or_dash(m$configured_voltage)),
          shiny::div(class = "ksl-topo-table-cell", ksl_or_dash(m$rank)),
          shiny::div(class = "ksl-topo-table-cell", ksl_or_dash(m$ecc)),
          shiny::div(class = "ksl-topo-table-cell", ksl_or_dash(m$type, if (isTRUE(m$populated)) "DDR" else "—")),
          shiny::div(class = "ksl-topo-table-cell", ksl_dimm_state_pill(m)))
      }))
    )
  )

  details <- ksl_section("Per-DIMM details",
    do.call(shiny::tagList, lapply(seq_along(d), function(i) {
      m <- d[[i]]
      size <- if (isTRUE(m$populated) && is.finite(ksl_or_num(m$size, 0))) paste0(round(ksl_or_num(m$size, 0) / 1024, 1), " GB") else if (isTRUE(m$populated)) "?" else "Empty"
      ksl_kv(paste0("Slot ", ksl_or_dash(m$locator, i)),
             paste(size, ksl_or_dash(m$manufacturer), ksl_or_dash(m$part_number), ksl_or_dash(m$serial), ksl_or_dash(m$bank)))
    }))
  )

  shiny::tagList(
    summary,
    ksl_section("Source", ksl_kv("Data source", ksl_topo_source_tag(d[[1]]$source))),
    shiny::div(class = "ksl-topo-heatmap-wrap",
               shiny::div(class = "ksl-topo-section-title", "DIMM socket layout"),
               ksl_dimm_grid_svg(d)),
    table,
    details,
    if (length(health) > 0) ksl_section("Health checks", ksl_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# Drive detail
# ---------------------------------------------------------------------------

ksl_drive_state_pill <- function(state) {
  st <- tolower(ksl_or_empty(state, "unknown"))
  if (st %in% c("running", "ok", "in_sync", "online", "active", "good")) return(ksl_pill(toupper(st), "good"))
  if (st %in% c("rebuilding", "degraded", "predictive", "foreign")) return(ksl_pill(toupper(st), "warn"))
  if (st %in% c("failed", "fault", "missing", "offline")) return(ksl_pill(toupper(st), "bad"))
  ksl_pill(toupper(st), "muted")
}

ksl_drive_detail <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  if (length(d) == 0) return(ksl_section("Drives", "No drives"))
  capacities <- vapply(d, function(x) {
    g <- ksl_or_num(x$size_gb, NA)
    if (is.finite(g)) return(g)
    ksl_size_to_gb(ksl_or_empty(x$size))
  }, numeric(1))
  total_gb <- if (any(is.finite(capacities))) sum(capacities, na.rm = TRUE) else 0
  n <- length(d)
  failed <- sum(vapply(d, function(x) tolower(ksl_or_empty(x$state, "")) %in% c("failed", "fault", "offline"), logical(1)))

  summary <- shiny::div(class = "ksl-topo-summary",
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", n),
      shiny::div(class = "ksl-topo-summary-label", "Drives")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", paste0(round(total_gb, 1), " TB")),
      shiny::div(class = "ksl-topo-summary-label", "Raw capacity")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_or_dash(unique(vapply(d, function(x) tolower(ksl_or_empty(x$media, "")), character(1)))[1], "Unknown")),
      shiny::div(class = "ksl-topo-summary-label", "Media")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", if (failed > 0) ksl_pill(paste(failed, "failed"), "bad") else ksl_pill("All healthy", "good")),
      shiny::div(class = "ksl-topo-summary-label", "Health"))
  )

  table <- ksl_section("Physical drives",
    do.call(shiny::tagList, lapply(seq_along(d), function(i) {
      drv <- d[[i]]
      gb <- ksl_or_num(drv$size_gb, NA)
      if (!is.finite(gb)) gb <- ksl_size_to_gb(ksl_or_empty(drv$size))
      cap <- if (is.finite(gb)) paste0(round(gb / 1024, 2), " TB") else ksl_or_dash(drv$size)
      ksl_kv(paste0("Bay ", ksl_or_dash(drv$bay, i)),
             paste(ksl_or_dash(drv$model), cap, ksl_or_dash(drv$protocol), ksl_drive_state_pill(drv$state)))
    }))
  )

  raids <- if (!is.null(node) && !is.null(node$inventory$raid_arrays) && length(node$inventory$raid_arrays) > 0) {
    ksl_section("Software RAID",
      do.call(shiny::tagList, lapply(node$inventory$raid_arrays, function(r) {
        ksl_kv(paste0(r$name, " (", toupper(r$level), ")"),
               paste(paste(r$devices, collapse = ", "), paste0(toupper(r$state))))
      }))
    )
  } else NULL

  health <- list()
  if (failed > 0) health[[length(health) + 1L]] <- ksl_topo_check("No failed drives", FALSE, paste(failed, "failed"))
  else health[[length(health) + 1L]] <- ksl_topo_check("No failed drives", TRUE)

  shiny::tagList(
    summary,
    ksl_section("Source", ksl_kv("Data source", ksl_topo_source_tag(d[[1]]$source))),
    table,
    raids,
    if (length(health) > 0) ksl_section("Health checks", ksl_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# PSU detail
# ---------------------------------------------------------------------------

ksl_detail_psu <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  all <- if (!is.null(node) && !is.null(node$inventory$psus)) node$inventory$psus else list()
  if (length(all) == 0) all <- list(d)

  idx <- ksl_or_num(d$index, 1L)
  pw <- ksl_or_num(d$power_w, NA)
  rated <- ksl_or_num(d$rated_w, NA)
  load_pct <- if (is.finite(pw) && is.finite(rated) && rated > 0) 100 * pw / rated else NA_real_
  voltage <- ksl_or_num(d$voltage_v, NA)
  current <- ksl_or_num(d$current_a, NA)

  # Peer context.
  peers <- do.call(shiny::tagList, lapply(all, function(p) {
    pidx <- ksl_or_num(p$index, 1L)
    ppw <- ksl_or_num(p$power_w, NA)
    active <- is.finite(ppw) && ppw > 0.1
    ksl_kv(paste0("PSU", pidx), paste(ksl_topo_value(ppw, "W", 1), if (active) ksl_pill("Online", "good") else ksl_pill("Standby", "muted")))
  }))

  # Redundancy.
  online_count <- sum(vapply(all, function(p) is.finite(ksl_or_num(p$power_w, 0)) && ksl_or_num(p$power_w, 0) > 0.1, logical(1)))
  redundancy <- if (length(all) > 1) {
    if (online_count >= length(all) - 1) ksl_pill("Full", "good") else if (online_count > 0) ksl_pill("Degraded", "warn") else ksl_pill("Lost", "bad")
  } else {
    ksl_pill("N/A", "muted")
  }

  health <- list()
  health[[length(health) + 1L]] <- ksl_topo_check("AC input present", is.finite(voltage) && voltage > 0)
  health[[length(health) + 1L]] <- ksl_topo_check("PSU output healthy", is.finite(pw) && pw > 0)
  if (is.finite(rated) && is.finite(pw)) {
    health[[length(health) + 1L]] <- ksl_topo_check("Load within capacity", pw <= rated, paste0(round(pw), " / ", round(rated), " W"))
  }
  if (length(all) > 1) {
    health[[length(health) + 1L]] <- ksl_topo_check("Redundancy maintained", online_count >= length(all) - 1,
                                                     paste0(online_count, "/", length(all), " online"))
  }

  summary <- shiny::div(class = "ksl-topo-summary",
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(pw, "W", 1)),
      shiny::div(class = "ksl-topo-summary-label", "Current")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(rated, "W", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Rated")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(load_pct, "%", 1)),
      shiny::div(class = "ksl-topo-summary-label", "Load")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(voltage, "V", 1)),
      shiny::div(class = "ksl-topo-summary-label", "Input")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(current, "A", 1)),
      shiny::div(class = "ksl-topo-summary-label", "Current")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", redundancy),
      shiny::div(class = "ksl-topo-summary-label", "Redundancy"))
  )

  details <- ksl_section("PSU details",
    ksl_kv("Index", ksl_or_dash(idx)),
    ksl_kv("Presence", if (isTRUE(d$present)) "Present" else if (isFALSE(d$present)) "Absent" else "Unknown"),
    ksl_kv("State", ksl_or_dash(d$state)),
    ksl_kv("Health", ksl_or_dash(d$health)),
    ksl_kv("Manufacturer", ksl_or_dash(d$manufacturer)),
    ksl_kv("Model", ksl_or_dash(d$model)),
    ksl_kv("Serial", ksl_or_dash(d$serial))
  )

  shiny::tagList(
    summary,
    ksl_section("Source", ksl_kv("Data source", ksl_topo_source_tag(d$source))),
    ksl_section("Peer context", peers),
    details,
    if (length(health) > 0) ksl_section("Health checks", ksl_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# NIC detail
# ---------------------------------------------------------------------------

ksl_detail_nic <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  all <- if (!is.null(node) && !is.null(node$inventory$nics)) node$inventory$nics else list()

  admin <- tolower(ksl_or_dash(d$admin_state, ksl_or_dash(d$state, "unknown")))
  carrier <- tolower(ksl_or_dash(d$carrier_state, if (isTRUE(d$link_detected)) "up" else "down"))
  speed_mbps <- ksl_or_num(d$speed, NA)
  duplex <- ksl_or_dash(d$duplex)
  mtu <- ksl_or_num(d$mtu, NA)

  # Live rates if telemetry is available.
  live <- if (!is.null(telemetry) && !is.null(telemetry$nics) && !is.null(telemetry$nics[[d$name]])) {
    telemetry$nics[[d$name]]
  } else list()
  rx_rate <- ksl_or_num(live$rx_rate_mbps, NA)
  tx_rate <- ksl_or_num(live$tx_rate_mbps, NA)
  rx_errors <- ksl_or_num(live$rx_errors, ksl_or_num(d$rx_errors, 0))
  tx_errors <- ksl_or_num(live$tx_errors, ksl_or_num(d$tx_errors, 0))

  summary <- shiny::div(class = "ksl-topo-summary",
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_pill(toupper(admin), if (admin == "up") "good" else if (admin == "down") "bad" else "muted")),
      shiny::div(class = "ksl-topo-summary-label", "Admin")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_pill(toupper(carrier), if (carrier == "up") "good" else if (carrier == "down") "warn" else "muted")),
      shiny::div(class = "ksl-topo-summary-label", "Carrier")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(speed_mbps, if (is.finite(speed_mbps) && speed_mbps >= 1000) "Gb/s" else "Mb/s", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Speed")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_or_dash(duplex, "—")),
      shiny::div(class = "ksl-topo-summary-label", "Duplex")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_or_dash(mtu, "—")),
      shiny::div(class = "ksl-topo-summary-label", "MTU")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_pill(if (isTRUE(d$is_uplink)) "Uplink" else "Downlink", if (isTRUE(d$is_uplink)) "good" else "neutral")),
      shiny::div(class = "ksl-topo-summary-label", "Role"))
  )

  cidr <- ksl_or_dash(d$ipv4)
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
    ksl_section("Live traffic",
      ksl_kv("RX rate", ksl_topo_value(rx_rate, "MB/s", 1)),
      ksl_kv("TX rate", ksl_topo_value(tx_rate, "MB/s", 1)),
      ksl_kv("RX errors", ksl_or_dash(rx_errors, "0")),
      ksl_kv("TX errors", ksl_or_dash(tx_errors, "0"))
    )
  } else NULL

  details <- ksl_section("NIC details",
    ksl_kv("Name", ksl_or_dash(d$name)),
    ksl_kv("MAC", ksl_or_dash(d$mac)),
    ksl_kv("Vendor", ksl_or_dash(d$vendor)),
    ksl_kv("Model", ksl_or_dash(d$model)),
    ksl_kv("Driver", ksl_or_dash(d$driver)),
    ksl_kv("Firmware", ksl_or_dash(d$firmware_version)),
    ksl_kv("Bus / PCI", ksl_or_dash(d$bus_info)),
    ksl_kv("IPv4", ksl_or_dash(d$ipv4)),
    ksl_kv("Network", ksl_or_dash(network)),
    ksl_kv("Gateway", ksl_or_dash(d$gateway))
  )

  health <- list()
  health[[length(health) + 1L]] <- ksl_topo_check("Admin up", tolower(admin) == "up")
  health[[length(health) + 1L]] <- ksl_topo_check("Carrier detected", tolower(carrier) == "up" || isTRUE(d$link_detected))
  health[[length(health) + 1L]] <- ksl_topo_check("Full duplex", tolower(duplex) == "full", ksl_or_dash(duplex))
  if (is.finite(speed_mbps) && speed_mbps > 0) {
    util_rx <- if (is.finite(rx_rate)) min(100, 100 * (rx_rate * 8) / speed_mbps) else NA
    util_tx <- if (is.finite(tx_rate)) min(100, 100 * (tx_rate * 8) / speed_mbps) else NA
    max_util <- max(util_rx, util_tx, na.rm = TRUE)
    health[[length(health) + 1L]] <- ksl_topo_check("Speed within capacity", is.na(max_util) || max_util < 95,
                                                     if (is.finite(max_util)) paste0(round(max_util), "% utilization") else "Unknown")
  }
  health[[length(health) + 1L]] <- ksl_topo_check("No RX errors", !is.finite(rx_errors) || rx_errors == 0, ksl_or_dash(rx_errors, "0"))
  health[[length(health) + 1L]] <- ksl_topo_check("No TX errors", !is.finite(tx_errors) || tx_errors == 0, ksl_or_dash(tx_errors, "0"))

  shiny::tagList(
    summary,
    ksl_section("Source", ksl_kv("Data source", ksl_topo_source_tag(d$source))),
    details,
    traffic,
    if (length(health) > 0) ksl_section("Health checks", ksl_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# Fan detail
# ---------------------------------------------------------------------------

ksl_detail_fan <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  all <- if (!is.null(node) && !is.null(node$inventory$fans)) {
    node$inventory$fans
  } else if (!is.null(node) && !is.null(node$bmc$fans)) {
    node$bmc$fans
  } else list()
  if (length(all) == 0) all <- list(d)

  rpm <- ksl_or_num(d$rpm, NA)
  target <- ksl_or_num(d$target_rpm, NA)
  pwm <- ksl_or_num(d$pwm_pct, NA)
  name <- ksl_or_dash(d$name)

  peers <- do.call(shiny::tagList, lapply(all, function(f) {
    fr <- ksl_or_num(f$rpm, NA)
    ksl_kv(ksl_or_dash(f$name), paste(ksl_topo_value(fr, "RPM", 0),
                                       if (is.finite(fr) && fr > 0) ksl_pill("Running", "good") else ksl_pill("Stopped", "bad")))
  }))

  summary <- shiny::div(class = "ksl-topo-summary",
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(rpm, "RPM", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Current")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(target, "RPM", 0)),
      shiny::div(class = "ksl-topo-summary-label", "Target")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_topo_value(pwm, "%", 0)),
      shiny::div(class = "ksl-topo-summary-label", "PWM")),
    shiny::div(class = "ksl-topo-summary-item",
      shiny::div(class = "ksl-topo-summary-value", ksl_pill(if (is.finite(rpm) && rpm > 0) "Running" else "Stopped",
                                                             if (is.finite(rpm) && rpm > 0) "good" else "warn")),
      shiny::div(class = "ksl-topo-summary-label", "State"))
  )

  health <- list()
  health[[length(health) + 1L]] <- ksl_topo_check("Fan running", is.finite(rpm) && rpm > 0)
  if (is.finite(rpm) && is.finite(target) && target > 0) {
    health[[length(health) + 1L]] <- ksl_topo_check("RPM within threshold", rpm > 0.5 * target && rpm < 1.5 * target,
                                                     paste0(round(rpm), " / ", round(target)))
  }
  if (length(all) > 1) {
    rpms <- vapply(all, function(f) ksl_or_num(f$rpm, NA), numeric(1))
    if (all(is.finite(rpms))) {
      avg <- mean(rpms)
      outlier <- any(abs(rpms - avg) / avg > 0.5)
      health[[length(health) + 1L]] <- ksl_topo_check("Fan group balanced", !outlier,
                                                       if (outlier) "Significant RPM spread" else "Balanced")
    }
  }

  shiny::tagList(
    summary,
    ksl_section("Source", ksl_kv("Data source", ksl_topo_source_tag(d$source))),
    ksl_section("Peer context", peers),
    ksl_section("Fan details",
      ksl_kv("Name", name),
      ksl_kv("Presence", ksl_or_dash(d$presence)),
      ksl_kv("Mode", ksl_or_dash(d$mode))
    ),
    if (length(health) > 0) ksl_section("Health checks", ksl_topo_health_list(health)) else NULL
  )
}

# ---------------------------------------------------------------------------
# GPU / chassis / airflow dispatch stubs (kept compatible)
# ---------------------------------------------------------------------------

ksl_detail_gpu <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  temp <- ksl_or_num(d$temperature_c, NA)
  util <- ksl_or_num(d$utilization_pct, NA)
  ksl_section("GPU",
    ksl_kv("Name", ksl_or_dash(d$name)),
    ksl_kv("Brand", ksl_or_dash(d$brand)),
    ksl_kv("PCI", ksl_or_dash(d$pci)),
    ksl_kv("UUID", ksl_or_dash(d$uuid)),
    ksl_kv("Temperature", ksl_topo_value(temp, "C", 0)),
    ksl_kv("Utilization", ksl_topo_value(util, "%", 0)),
    ksl_kv("Power", ksl_topo_value(d$power_w, "W", 1)),
    ksl_kv("Power limit", ksl_topo_value(d$power_limit_w, "W", 1)),
    ksl_kv("Memory", ksl_topo_value(d$memory_total_mb, "GB", 0)),
    ksl_kv("Source", ksl_topo_source_tag(d$source))
  )
}

ksl_detail_chassis <- function(d, node = NULL, telemetry = NULL, history = NULL) {
  sys <- if (is.null(d$system)) list() else d$system
  ksl_section("Chassis",
    ksl_kv("Manufacturer", ksl_or_dash(sys$manufacturer)),
    ksl_kv("Model", ksl_or_dash(sys$product_name)),
    ksl_kv("Serial", ksl_or_dash(sys$serial)),
    ksl_kv("Chassis", ksl_or_dash(sys$chassis)),
    ksl_kv("U height", ksl_or_dash(d$u)),
    ksl_kv("Power total", ksl_topo_value(d$power_total, "W", 0))
  )
}

ksl_detail_airflow <- function() {
  ksl_section("Airflow", ksl_kv("Direction", "Front intake → rear exhaust"))
}

# ---------------------------------------------------------------------------
# Main dispatcher
# ---------------------------------------------------------------------------

ksl_component_detail <- function(c, node = NULL, telemetry = NULL, history = NULL) {
  if (is.null(c) || is.null(c$type)) {
    return(shiny::div(class = "ksl-empty", "No details for this component."))
  }
  d <- if (is.null(c$data)) list() else c$data
  tryCatch(switch(c$type,
                  chassis = ksl_detail_chassis(d, node, telemetry, history),
                  title = ksl_detail_chassis(d, node, telemetry, history),
                  airflow = ksl_detail_airflow(),
                  cpu = ksl_detail_cpu(d, node, telemetry, history),
                  dimm = ksl_detail_dimm(d, node, telemetry, history),
                  drive = ksl_detail_drive(d, node, telemetry, history),
                  gpu = ksl_detail_gpu(d, node, telemetry, history),
                  nic = ksl_detail_nic(d, node, telemetry, history),
                  psu = ksl_detail_psu(d, node, telemetry, history),
                  fan = ksl_detail_fan(d, node, telemetry, history),
                  shiny::div(class = "ksl-empty", "No details for this component.")),
           error = function(e) {
             shiny::div(class = "ksl-empty", paste("Error rendering details:", conditionMessage(e)))
           })
}
