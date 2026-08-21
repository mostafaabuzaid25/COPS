# =============================================================================
# topology.R — top-down server chassis SVG dashboard with real-time sensor gauges
# No echarts; pure SVG + CSS.
# =============================================================================

ksl_topology_or <- function(x, y = "") {
  if (is.null(x) || length(x) == 0) return(y)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (length(x) == 0 || is.na(x[1])) return(y)
  trimws(as.character(x[1]))
}

ksl_topology_num <- function(x, default = 0) {
  if (is.null(x)) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  v <- suppressWarnings(as.numeric(x[1]))
  if (length(v) == 0 || is.na(v)) default else v
}

ksl_brand_color <- function(manufacturer, model = "") {
  man <- tolower(ksl_topology_or(manufacturer, ""))
  mod <- tolower(ksl_topology_or(model, ""))
  if (grepl("dell", man) || grepl("poweredge", mod)) return("#007DB8")
  if (grepl("supermicro", man) || grepl("supermicro|ssg-", mod)) return("#00A651")
  if (grepl("nvidia", man) || grepl("dgx", mod))     return("#76B900")
  if (grepl("asustek|asus", man) || grepl("esc4000", mod)) return("#00539B")
  "#6c757d"
}

ksl_u_height <- function(model) {
  m <- tolower(gsub("\\s+", "", model, perl = TRUE))
  if (grepl("r430|r440|r450|r550|r630|r650|r660|r660xs|r6725|c4140", m)) return(1L)
  if (grepl("r730|r740|r760|r760xs|r760xa|r750|r7525|r740xd", m)) return(2L)
  if (grepl("xe9680|esc4000|dgxa100|dgx", m)) return(4L)
  1L
}

# ---------------------------------------------------------------------------
# SDR / fan / PSU helpers
# ---------------------------------------------------------------------------

ksl_sdr_numeric <- function(raw, pattern, default = NA_real_) {
  if (is.null(raw) || !nzchar(as.character(raw[1]))) return(default)
  text <- as.character(raw[1])
  lines <- strsplit(text, "\n", fixed = TRUE)[[1]]
  hits <- grep(pattern, lines, perl = TRUE, value = TRUE)
  if (length(hits) == 0) return(default)
  parts <- strsplit(hits[1], "\\|", perl = TRUE)[[1]]
  if (length(parts) < 2) return(default)
  value <- trimws(parts[2])
  nums <- regmatches(value, gregexpr("[0-9]+\\.?[0-9]*", value, perl = TRUE))[[1]]
  if (length(nums) == 0) return(default)
  v <- suppressWarnings(as.numeric(nums[1]))
  if (length(v) && is.finite(v)) v else default
}

ksl_psu_info <- function(sdr_raw) {
  psus <- list()
  for (i in 1:6) {
    cur <- ksl_sdr_numeric(sdr_raw, paste0("^Current ", i, "\\s*\\|"))
    if (!is.finite(cur)) break
    vol <- ksl_sdr_numeric(sdr_raw, paste0("^Voltage ", i, "\\s*\\|"))
    pwr <- if (is.finite(cur) && is.finite(vol)) cur * vol else NA_real_
    psus[[i]] <- list(current_a = cur, voltage_v = vol, power_w = pwr)
  }
  if (length(psus) == 0) psus <- list(list(current_a = NA_real_, voltage_v = NA_real_, power_w = NA_real_))
  psus
}

ksl_fan_groups <- function(fans) {
  if (is.null(fans) || length(fans) == 0) return(NULL)
  groups <- list()
  for (f in fans) {
    nm <- ksl_topology_or(f$name, "")
    m <- regmatches(nm, regexec("Fan([0-9]+)([A-Z])", nm, perl = TRUE))[[1]]
    if (length(m) < 3) next
    idx <- as.integer(m[2])
    side <- m[3]
    if (is.na(idx)) next
    key <- as.character(idx)
    if (is.null(groups[[key]])) groups[[key]] <- list(idx = idx, a = NA_real_, b = NA_real_)
    v <- suppressWarnings(as.numeric(ksl_topology_or(f$rpm, NA)))
    if (side == "A") groups[[key]]$a <- v
    if (side == "B") groups[[key]]$b <- v
  }
  if (length(groups) == 0) return(NULL)
  keep <- !vapply(groups, is.null, logical(1))
  groups <- groups[keep]
  if (length(groups) == 0) return(NULL)
  groups[order(vapply(groups, function(g) g$idx, integer(1)))]
}

# ---------------------------------------------------------------------------
# Color + numeric helpers
# ---------------------------------------------------------------------------

ksl_temp_color <- function(c) {
  if (!is.finite(c)) return("#6c757d")
  if (c >= 85) "#f85149" else if (c >= 70) "#f0883e" else "#3fb950"
}

ksl_fan_color <- function(rpm) {
  if (!is.finite(rpm)) return("#6c757d")
  if (rpm >= 14000) "#f85149" else if (rpm >= 10000) "#f0883e" else "#58a6ff"
}

ksl_mem_color <- function(gb) {
  if (!is.finite(gb)) return("#6c757d")
  if (gb >= 900) "#f0883e" else "#a371f7"
}

# ---------------------------------------------------------------------------
# Value extractors for live data
# ---------------------------------------------------------------------------

ksl_first_cpu_temp <- function(bmc) {
  if (!is.null(bmc$cpu_temp_max_c)) {
    v <- suppressWarnings(as.numeric(bmc$cpu_temp_max_c[1]))
    if (length(v) && is.finite(v)) return(v)
  }
  if (!is.null(bmc$sdr) && !is.null(bmc$sdr$raw)) {
    v <- ksl_sdr_numeric(bmc$sdr$raw, "^Temp\\s*\\|", NA_real_)
    if (is.finite(v)) return(v)
  }
  if (is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    v <- suppressWarnings(as.numeric(bmc$temperatures[[1]]$value_c[1]))
    if (length(v) && is.finite(v)) return(v)
  }
  NA_real_
}

ksl_get_cpu_temps <- function(bmc, n_cpu) {
  vals <- numeric()
  if (!is.null(bmc$cpu_temp_max_c)) {
    v <- suppressWarnings(as.numeric(bmc$cpu_temp_max_c))
    v <- v[is.finite(v)]
    if (length(v) > 0) vals <- v
  }
  if (length(vals) < n_cpu && is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    t <- suppressWarnings(as.numeric(sapply(bmc$temperatures, function(x) x$value_c[1])))
    t <- t[is.finite(t)]
    vals <- c(vals, t)
  }
  vals <- vals[seq_len(min(n_cpu, length(vals)))]
  if (length(vals) < n_cpu) {
    vals <- c(vals, rep(ksl_first_cpu_temp(bmc), n_cpu - length(vals)))
  }
  vals
}

ksl_get_power <- function(bmc) {
  if (!is.null(bmc$power_w)) {
    v <- suppressWarnings(as.numeric(bmc$power_w[1]))
    if (length(v) && is.finite(v)) return(v)
  }
  if (!is.null(bmc$sdr) && !is.null(bmc$sdr$raw)) {
    v <- ksl_sdr_numeric(bmc$sdr$raw, "^Pwr Consumption\\s*\\|", NA_real_)
    if (is.finite(v)) return(v)
  }
  NA_real_
}

ksl_get_mem_gb <- function(node) {
  mb <- NA_real_
  if (!is.null(node$slurm$memory_real_mb)) mb <- suppressWarnings(as.numeric(node$slurm$memory_real_mb[1]))
  if (is.na(mb) && !is.null(node$slurm$memory_mb)) mb <- suppressWarnings(as.numeric(node$slurm$memory_mb[1]))
  if (is.na(mb) && !is.null(node$hardware$memory_total_mb)) mb <- suppressWarnings(as.numeric(node$hardware$memory_total_mb[1]))
  if (is.na(mb) && !is.null(node$slurm$memory_total)) mb <- suppressWarnings(as.numeric(node$slurm$memory_total[1]))
  if (length(mb) && is.finite(mb)) round(mb / 1024, 1) else NA_real_
}

ksl_get_gpu_temps <- function(gp, n) {
  if (n <= 0) return(numeric())
  devs <- if (is.list(gp$devices)) gp$devices else list()
  vals <- suppressWarnings(as.numeric(sapply(devs, function(d) d$temperature_c[1])))
  vals <- vals[is.finite(vals)]
  if (length(vals) < n) vals <- c(vals, rep(NA_real_, n - length(vals)))
  vals[1:n]
}

ksl_get_temp_values <- function(bmc) {
  if (is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    v <- suppressWarnings(as.numeric(sapply(bmc$temperatures, function(t) t$value_c[1])))
    v <- v[is.finite(v)]
    return(v)
  }
  numeric()
}

# ---------------------------------------------------------------------------
# SVG primitives
# ---------------------------------------------------------------------------

ksl_text <- function(x, y, label, size = "10px", fill = "#c9d1d9",
                     anchor = "middle", weight = "normal", class = NULL) {
  args <- list(x = x, y = y, fill = fill, "font-size" = size,
               "font-weight" = weight, "text-anchor" = anchor,
               "dominant-baseline" = "middle", "font-family" = "sans-serif",
               label)
  if (!is.null(class)) args <- c(list(class = class), args)
  do.call(shiny::tags$text, args)
}

ksl_rect <- function(x, y, w, h, rx = 4, fill = "#21262d", stroke = "#30363d",
                     stroke_width = 1, class = "") {
  shiny::tags$rect(x = x, y = y, width = w, height = h, rx = rx,
                   fill = fill, stroke = stroke, "stroke-width" = stroke_width,
                   class = class)
}

ksl_arc_path <- function(cx, cy, r, start_deg, end_deg, large = 0, sweep = 1) {
  to_rad <- function(d) d * pi / 180
  x1 <- cx + r * cos(to_rad(start_deg))
  y1 <- cy - r * sin(to_rad(start_deg))
  x2 <- cx + r * cos(to_rad(end_deg))
  y2 <- cy - r * sin(to_rad(end_deg))
  sprintf("M %.2f %.2f A %.2f %.2f 0 %d %d %.2f %.2f", x1, y1, r, r, large, sweep, x2, y2)
}

ksl_gauge <- function(cx, cy, r, value, max, label, color, unit = "") {
  pct <- if (max > 0 && is.finite(value) && is.finite(max)) max(0, min(value / max, 1)) else 0
  v <- if (is.finite(value)) round(value) else NA
  v_str <- if (is.finite(v)) as.character(v) else "--"
  if (nzchar(unit) && is.finite(v)) v_str <- paste0(v_str, unit)

  # Plotly-style semicircular arc from 180 (left, 0%) to 0 (right, 100%)
  # Three threshold bands: green 0-50%, yellow 50-75%, red 75-100%
  t2 <- 180 - 0.50 * 180
  t3 <- 180 - 0.75 * 180

  bg <- ksl_arc_path(cx, cy, r, 180, 0, 0, 1)
  green <- ksl_arc_path(cx, cy, r, 180, t2, 0, 1)
  yellow <- ksl_arc_path(cx, cy, r, t2, t3, 0, 1)
  red <- ksl_arc_path(cx, cy, r, t3, 0, 0, 1)

  # Value bar (same as the needle) from 180 to the current angle
  val_angle <- 180 - pct * 180
  val_arc <- ksl_arc_path(cx, cy, r, 180, val_angle, 0, 1)

  # Needle endpoint
  ang <- (180 - pct * 180) * pi / 180
  nx <- cx + (r - 5) * cos(ang)
  ny <- cy - (r - 5) * sin(ang)

  if (!is.finite(pct)) color <- "#6c757d"

  shiny::tags$g(class = "ksl-topo-gauge",
    # dark outer background ring
    shiny::tags$path(d = bg, fill = "none", stroke = "#161b22",
                     "stroke-width" = 14, "stroke-linecap" = "butt"),
    # threshold bands
    shiny::tags$path(d = green, fill = "none", stroke = "#3fb950",
                     "stroke-width" = 10, "stroke-linecap" = "butt"),
    shiny::tags$path(d = yellow, fill = "none", stroke = "#f0883e",
                     "stroke-width" = 10, "stroke-linecap" = "butt"),
    shiny::tags$path(d = red, fill = "none", stroke = "#f85149",
                     "stroke-width" = 10, "stroke-linecap" = "butt"),
    # value bar
    if (pct > 0) shiny::tags$path(d = val_arc, fill = "none", stroke = color,
                                  "stroke-width" = 8, "stroke-linecap" = "round") else NULL,
    # needle
    if (pct >= 0) shiny::tags$line(x1 = cx, y1 = cy, x2 = nx, y2 = ny,
                                   stroke = color, "stroke-width" = 2.5,
                                   "stroke-linecap" = "round") else NULL,
    # pivot
    shiny::tags$circle(cx = cx, cy = cy, r = 4, fill = color),
    # value number
    ksl_text(cx, cy + r * 0.25, v_str, size = "17px", fill = color,
             weight = "bold", class = "ksl-topo-value"),
    # label
    ksl_text(cx, cy - r - 16, label, size = "10px", fill = "#8b949e",
             class = "ksl-topo-gauge-label")
  )
}

ksl_cpu_block <- function(x, y, w, h, idx, temp) {
  color <- ksl_temp_color(temp)
  val <- if (is.finite(temp)) round(temp) else NA
  val_str <- if (is.finite(val)) paste0(val, "°C") else "--"
  pct <- if (is.finite(temp)) max(0, min(temp / 100, 1)) else 0
  bar_w <- (w - 20) * pct
  ix <- x + w / 2
  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = color,
             stroke_width = 1.5, class = "ksl-topology-chassis"),
    # small chip icon
    shiny::tags$rect(x = ix - 12, y = y + 12, width = 24, height = 24, rx = 2,
                     fill = "#0d1117", stroke = "#8b949e", "stroke-width" = 1),
    shiny::tags$line(x1 = ix - 12, y1 = y + 18, x2 = ix + 12, y2 = y + 18,
                     stroke = "#30363d", "stroke-width" = 1),
    shiny::tags$line(x1 = ix - 12, y1 = y + 22, x2 = ix + 12, y2 = y + 22,
                     stroke = "#30363d", "stroke-width" = 1),
    shiny::tags$line(x1 = ix - 12, y1 = y + 26, x2 = ix + 12, y2 = y + 26,
                     stroke = "#30363d", "stroke-width" = 1),
    ksl_text(ix, y + 50, paste0("CPU", idx), size = "11px", fill = "#c9d1d9",
             weight = "bold", class = "ksl-topo-label"),
    ksl_text(ix, y + 64, val_str, size = "9px", fill = color,
             class = "ksl-topo-value"),
    # temp progress bar
    shiny::tags$rect(x = x + 10, y = y + h - 14, width = w - 20, height = 6,
                     rx = 3, fill = "#30363d"),
    if (bar_w > 0.5) shiny::tags$rect(x = x + 10, y = y + h - 14, width = bar_w,
                                      height = 6, rx = 3, fill = color) else NULL
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_dimm_block <- function(x, y, w, h, count, temp = NA_real_) {
  slots <- min(as.integer(count), 16L)
  if (is.na(slots) || slots < 1) slots <- 1L
  sw <- min(12, (w - 12) / max(slots, 1) - 2)
  sh <- h - 42
  ix <- x + w / 2
  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topology-chassis")
  )
  sx <- x + (w - slots * (sw + 2) + 2) / 2
  sy <- y + 14
  for (i in seq_len(slots)) {
    children[[length(children) + 1]] <- shiny::tags$rect(
      x = sx + (i - 1) * (sw + 2), y = sy, width = sw, height = sh, rx = 1,
      fill = "#6c757d", stroke = "#30363d")
  }
  children[[length(children) + 1]] <- ksl_text(
    ix, y + h - 22, paste0("DIMMs (", count, ")"), size = "9px",
    fill = "#8b949e", class = "ksl-topo-label")
  if (is.finite(temp)) {
    children[[length(children) + 1]] <- ksl_text(
      ix, y + h - 10, paste0(round(temp), "°C"), size = "8px",
      fill = ksl_temp_color(temp), class = "ksl-topo-value")
  }
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_gpu_block <- function(x, y, w, h, idx, temp, fans = 3) {
  color <- ksl_temp_color(temp)
  val <- if (is.finite(temp)) round(temp) else NA
  val_str <- if (is.finite(val)) paste0(val, "°C") else "--"
  ix <- x + w / 2
  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = color,
             stroke_width = 1.5, class = "ksl-topology-chassis")
  )
  fr <- min(8, (w - 20) / max(fans * 2, 1) - 4)
  for (i in seq_len(fans)) {
    cx <- x + 15 + (i - 1) * (fr * 2 + 6) + fr
    cy <- y + 22
    children[[length(children) + 1]] <- shiny::tags$circle(
      cx = cx, cy = cy, r = fr, fill = "#30363d", stroke = "#8b949e",
      "stroke-width" = 1)
    children[[length(children) + 1]] <- shiny::tags$line(
      x1 = cx - fr, y1 = cy, x2 = cx + fr, y2 = cy,
      stroke = "#0d1117", "stroke-width" = 1)
    children[[length(children) + 1]] <- shiny::tags$line(
      x1 = cx, y1 = cy - fr, x2 = cx, y2 = cy + fr,
      stroke = "#0d1117", "stroke-width" = 1)
  }
  children[[length(children) + 1]] <- ksl_text(
    ix, y + h / 2 + 8, paste0("GPU", idx), size = "11px", fill = "#c9d1d9",
    weight = "bold", class = "ksl-topo-label")
  children[[length(children) + 1]] <- ksl_text(
    ix, y + h / 2 + 22, val_str, size = "9px", fill = color,
    class = "ksl-topo-value")
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_fan_item <- function(x, y, w, h, idx, rpm) {
  color <- ksl_fan_color(rpm)
  val <- if (is.finite(rpm)) round(rpm) else NA
  val_str <- if (is.finite(val)) paste0("FAN", idx, " ", val, " RPM") else paste0("FAN", idx, " N/A")
  r <- min(h / 2 - 10, w / 2 - 8, 14)
  pct <- if (is.finite(rpm)) min(rpm / 16000, 1) else 0
  bar_w <- (w - 16) * pct
  ix <- x + w / 2
  children <- list(
    ksl_rect(x, y, w, h, rx = 4, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topo-zone"),
    if (r > 0) shiny::tags$circle(cx = ix, cy = y + h / 2, r = r, fill = color,
                                  stroke = "#8b949e", "stroke-width" = 1) else NULL,
    if (r > 0) shiny::tags$line(
      x1 = ix - r + 2, y1 = y + h / 2, x2 = ix + r - 2, y2 = y + h / 2,
      stroke = "#0d1117", "stroke-width" = 2) else NULL,
    if (r > 0) shiny::tags$line(
      x1 = ix, y1 = y + h / 2 - r + 2, x2 = ix, y2 = y + h / 2 + r - 2,
      stroke = "#0d1117", "stroke-width" = 2) else NULL,
    ksl_text(ix, y + 9, val_str, size = "7px", fill = color,
             class = "ksl-topo-label"),
    # small horizontal bar
    shiny::tags$rect(x = x + 8, y = y + h - 8, width = w - 16, height = 4,
                     rx = 2, fill = "#30363d"),
    if (bar_w > 0.5) shiny::tags$rect(x = x + 8, y = y + h - 8, width = bar_w,
                                      height = 4, rx = 2, fill = color) else NULL
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_psu_block <- function(x, y, w, h, idx, power_w, voltage_v) {
  active <- is.finite(power_w) && power_w > 0.1
  color <- if (active) "#3fb950" else "#6c757d"
  p <- if (is.finite(power_w)) round(power_w) else NA
  p_str <- if (is.finite(p)) paste0(p, "W") else "--"
  v <- if (is.finite(voltage_v)) round(voltage_v, 1) else NA
  v_str <- if (is.finite(v)) paste0(v, "V") else "--"
  pct <- if (is.finite(power_w)) min(power_w / 1500, 1) else 0
  bar_w <- (w - 20) * pct
  ix <- x + w / 2
  # simple lightning bolt icon
  bolt <- paste0("M", ix - 4, ",", y + 26,
                 " L", ix + 4, ",", y + 36,
                 " L", ix,     ",", y + 36,
                 " L", ix + 5, ",", y + 48,
                 " L", ix - 3, ",", y + 40,
                 " L", ix + 2, ",", y + 40, " Z")
  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = color,
             stroke_width = 1.5, class = "ksl-topology-chassis"),
    shiny::tags$path(d = bolt, fill = color),
    ksl_text(ix, y + 16, paste0("PSU", idx), size = "10px", fill = "#c9d1d9",
             weight = "bold", class = "ksl-topo-label"),
    ksl_text(ix, y + h - 26, p_str, size = "11px", fill = "#c9d1d9",
             weight = "bold", class = "ksl-topo-value"),
    ksl_text(ix, y + h - 12, paste0("Input: ", v_str), size = "8px",
             fill = "#8b949e", class = "ksl-topo-label"),
    # power bar
    shiny::tags$rect(x = x + 10, y = y + h - 6, width = w - 20, height = 5,
                     rx = 2, fill = "#30363d"),
    if (bar_w > 0.5) shiny::tags$rect(x = x + 10, y = y + h - 6, width = bar_w,
                                      height = 5, rx = 2, fill = color) else NULL
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

# ---------------------------------------------------------------------------
# Counts / layout
# ---------------------------------------------------------------------------

ksl_server_counts <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  m <- tolower(ksl_topology_or(hw$model, ""))

  gpus <- if (isTRUE(sl$gpu_total > 0)) as.integer(sl$gpu_total) else 0L
  if (isTRUE(gp$count > 0) && gpus == 0L) gpus <- as.integer(gp$count)

  fan_groups <- ksl_fan_groups(bmc$fans)
  n_fans <- if (!is.null(fan_groups)) length(fan_groups) else 6L

  psu_info <- ksl_psu_info(if (is.null(bmc$sdr)) "" else bmc$sdr$raw)
  n_psu <- length(psu_info)

  cpus <- 1L
  dimms <- 8L
  drives <- 4L

  if (grepl("r430|r440|r450|r550|r650|r660|r660xs|r6725", m)) {
    cpus <- if (grepl("r550|r650|r660|r760", m)) 2L else 1L
    dimms <- if (cpus == 2) 16L else 8L
    n_fans <- if (grepl("r450", m)) 7L else n_fans
  } else if (grepl("r730|r740|r740xd|r750|r760xs|r760xa|r7525", m)) {
    cpus <- 2L
    dimms <- if (grepl("r760", m)) 24L else 16L
    drives <- if (grepl("r740xd|r750|r760xs", m)) 8L else 4L
    n_fans <- if (grepl("r760", m)) 6L else 7L
  } else if (grepl("xe9680|dgx|esc4000|c4140", m)) {
    cpus <- 2L
    dimms <- 32L
    drives <- if (grepl("xe9680|dgx", m)) 4L else 8L
    if (gpus == 0L) gpus <- if (grepl("c4140", m)) 4L else 8L
  }

  if (!is.null(hw$cpu_sockets) && is.numeric(hw$cpu_sockets) && hw$cpu_sockets > 0)
    cpus <- as.integer(hw$cpu_sockets)

  list(u = ksl_u_height(hw$model), cpus = cpus, dimms = dimms, drives = drives,
       fans = n_fans, fan_groups = fan_groups, psus = n_psu, psu_info = psu_info,
       gpus = gpus)
}

ksl_build_layout <- function(node) {
  W <- 1160
  H <- 720

  hw <- if (is.null(node$hardware)) list() else node$hardware
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  cts <- ksl_server_counts(node)

  brand <- ksl_brand_color(hw$manufacturer, hw$model)
  man <- ksl_topology_or(hw$manufacturer, "")
  mod <- ksl_topology_or(hw$model, "Server")
  model <- if (nzchar(man)) paste(man, mod) else mod

  n_cpu <- as.integer(cts$cpus)
  if (is.null(n_cpu) || is.na(n_cpu) || n_cpu < 1) n_cpu <- 1L
  n_gpu <- as.integer(cts$gpus)
  if (is.null(n_gpu) || is.na(n_gpu) || n_gpu < 1) n_gpu <- 0L
  n_gpu_show <- min(n_gpu, 4L)

  cpu_temps <- ksl_get_cpu_temps(bmc, n_cpu)
  gpu_temps <- ksl_get_gpu_temps(gp, n_gpu_show)
  pwr_total <- ksl_get_power(bmc)
  mem_gb <- ksl_get_mem_gb(node)

  fan_groups <- if (!is.null(cts$fan_groups)) cts$fan_groups else
                if (!is.null(bmc$fans)) ksl_fan_groups(bmc$fans) else list()
  if (is.null(fan_groups)) fan_groups <- list()

  temps <- ksl_get_temp_values(bmc)
  n_temps <- length(temps)
  n_fans <- length(fan_groups)
  critical <- as.integer(sum(temps >= 85, na.rm = TRUE))
  warning <- as.integer(sum(temps >= 70 & temps < 85, na.rm = TRUE))
  normal <- as.integer(n_temps - critical - warning + n_fans)
  total <- n_temps + n_fans
  overall <- if (critical > 0) "CRITICAL" else if (warning > 0) "WARNING" else "NORMAL"
  overall_color <- if (overall == "CRITICAL") "#f85149" else if (overall == "WARNING") "#f0883e" else "#3fb950"

  children <- list()

  # main svg backdrop
  children[[1]] <- ksl_rect(0, 0, W, H, rx = 0, fill = "#0d1117", stroke = "none")

  # main chassis box
  children <- c(children, list(
    ksl_rect(40, 40, 760, 520, rx = 12, fill = "#0d1117", stroke = brand,
             stroke_width = 3, class = "ksl-topology-chassis"),
    ksl_text(420, 70, toupper(model), size = "14px", fill = "#c9d1d9",
             weight = "bold", class = "ksl-topo-label"),
    ksl_text(420, 88, "REAL-TIME CHASSIS VIEW", size = "9px", fill = "#8b949e",
             class = "ksl-topo-label")
  ))

  # right-side sensor gauge panel
  children <- c(children, list(
    ksl_rect(840, 40, 300, 520, rx = 12, fill = "#161b22", stroke = brand,
             stroke_width = 2, class = "ksl-topology-chassis"),
    ksl_text(990, 70, "REAL-TIME SENSORS", size = "12px", fill = brand,
             weight = "bold", class = "ksl-topo-label"),
    ksl_text(990, 88, "GAUGE PANEL", size = "9px", fill = "#8b949e",
             class = "ksl-topo-label")
  ))

  # gauge specifications
  gauge_specs <- list()
  gauge_specs[[1]] <- list(
    label = if (n_cpu >= 2) "CPU1 Temp" else "CPU Package",
    value = if (length(cpu_temps) > 0) cpu_temps[1] else NA,
    max = 100,
    color = ksl_temp_color(if (length(cpu_temps) > 0) cpu_temps[1] else NA),
    unit = "°C")
  if (n_cpu >= 2) {
    gauge_specs[[2]] <- list(
      label = "CPU2 Temp",
      value = if (length(cpu_temps) > 1) cpu_temps[2] else cpu_temps[1],
      max = 100,
      color = ksl_temp_color(if (length(cpu_temps) > 1) cpu_temps[2] else cpu_temps[1]),
      unit = "°C")
  }
  if (n_gpu_show > 0) {
    idx <- length(gauge_specs) + 1
    gauge_specs[[idx]] <- list(
      label = "GPU1 Temp",
      value = if (length(gpu_temps) > 0) gpu_temps[1] else NA,
      max = 100,
      color = ksl_temp_color(if (length(gpu_temps) > 0) gpu_temps[1] else NA),
      unit = "°C")
  }
  idx <- length(gauge_specs) + 1
  gauge_specs[[idx]] <- list(
    label = "System Power",
    value = pwr_total,
    max = if (is.finite(pwr_total) && pwr_total > 0) max(1500, pwr_total * 1.2) else 1500,
    color = "#58a6ff",
    unit = "W")
  idx <- length(gauge_specs) + 1
  gauge_specs[[idx]] <- list(
    label = "Memory",
    value = mem_gb,
    max = if (is.finite(mem_gb) && mem_gb > 0) mem_gb else 256,
    color = ksl_mem_color(mem_gb),
    unit = "GB")

  # place gauges in the right panel, up to 2 per row
  g_r <- 36
  for (i in seq_along(gauge_specs)) {
    col <- (i - 1) %% 2
    row <- (i - 1) %/% 2
    cx <- 890 + col * 200
    cy <- 130 + row * 130
    g <- gauge_specs[[i]]
    children <- c(children, list(
      ksl_gauge(cx, cy, g_r, g$value, g$max, g$label, g$color, g$unit)))
  }

  # CPU / DIMM row
  cpu_y <- 120
  cpu_w <- 170
  cpu_h <- 90

  if (n_cpu == 2) {
    children <- c(children, list(
      ksl_cpu_block(70, cpu_y, cpu_w, cpu_h, 1, cpu_temps[1])))
    children <- c(children, list(
      ksl_dimm_block(260, cpu_y, 160, cpu_h, cts$dimms, NA_real_)))
    children <- c(children, list(
      ksl_cpu_block(440, cpu_y, cpu_w, cpu_h, 2,
                    if (length(cpu_temps) > 1) cpu_temps[2] else cpu_temps[1])))
  } else {
    children <- c(children, list(
      ksl_cpu_block(70, cpu_y, cpu_w, cpu_h, 1, cpu_temps[1])))
    children <- c(children, list(
      ksl_dimm_block(280, cpu_y, 300, cpu_h, cts$dimms, NA_real_)))
  }

  # GPU row, centered below CPUs
  if (n_gpu_show > 0) {
    gpu_y <- 240
    gpu_w <- 150
    gpu_h <- 80
    gpu_gap <- 20
    total_w <- n_gpu_show * gpu_w + (n_gpu_show - 1) * gpu_gap
    start_x <- 40 + (760 - total_w) / 2
    for (i in seq_len(n_gpu_show)) {
      temp <- if (length(gpu_temps) >= i) gpu_temps[i] else NA_real_
      children <- c(children, list(
        ksl_gpu_block(start_x + (i - 1) * (gpu_w + gpu_gap), gpu_y,
                      gpu_w, gpu_h, i, temp, fans = 3)))
    }
  }

  # Fan column on the right inside the chassis
  fan_x <- 670
  fan_w <- 80
  fan_top <- 120
  fan_bottom <- 440
  fan_n <- max(length(fan_groups), 1)
  fan_gap <- 6
  fan_h <- if (fan_n > 0) (fan_bottom - fan_top - (fan_n - 1) * fan_gap) / fan_n else 40
  fan_h <- max(fan_h, 30)
  for (i in seq_along(fan_groups)) {
    g <- fan_groups[[i]]
    rpm <- if (is.finite(g$a)) g$a else if (is.finite(g$b)) g$b else NA_real_
    children <- c(children, list(
      ksl_fan_item(fan_x, fan_top + (i - 1) * (fan_h + fan_gap),
                   fan_w, fan_h, g$idx, rpm)))
  }
  if (length(fan_groups) == 0) {
    children <- c(children, list(
      ksl_text(fan_x + fan_w / 2, fan_top + 30, "NO FANS", size = "9px",
               fill = "#6c757d", class = "ksl-topo-label")))
  }

  # PSU row at the bottom of the chassis
  psu_y <- 470
  psu_w <- 200
  psu_h <- 60
  psu_n <- max(min(2, length(cts$psu_info)), 1)
  psu_total_w <- psu_n * psu_w + (psu_n - 1) * 20
  psu_start_x <- 40 + (760 - psu_total_w) / 2
  for (i in seq_len(psu_n)) {
    p <- if (length(cts$psu_info) >= i) cts$psu_info[[i]] else
         list(current_a = NA_real_, voltage_v = NA_real_, power_w = NA_real_)
    children <- c(children, list(
      ksl_psu_block(psu_start_x + (i - 1) * (psu_w + 20), psu_y,
                    psu_w, psu_h, i, p$power_w, p$voltage_v)))
  }

  # bottom status bar
  sb_y <- 600
  children <- c(children, list(
    ksl_rect(40, sb_y, W - 80, 40, rx = 6, fill = "#161b22",
             stroke = "#30363d", stroke_width = 1, class = "ksl-topology-chassis"),
    shiny::tags$circle(cx = 70, cy = sb_y + 20, r = 6, fill = overall_color,
                       class = "ksl-topo-status-dot"),
    ksl_text(90, sb_y + 20, paste0("Overall: ", overall), size = "11px",
             fill = overall_color, anchor = "start", weight = "bold",
             class = "ksl-topo-label"),
    ksl_text(300, sb_y + 20, paste0("Sensors: ", total), size = "10px",
             fill = "#8b949e", class = "ksl-topo-label"),
    ksl_text(430, sb_y + 20, paste0("Critical: ", critical), size = "10px",
             fill = "#f85149", class = "ksl-topo-value"),
    ksl_text(550, sb_y + 20, paste0("Warning: ", warning), size = "10px",
             fill = "#f0883e", class = "ksl-topo-value"),
    ksl_text(670, sb_y + 20, paste0("Normal: ", normal), size = "10px",
             fill = "#3fb950", class = "ksl-topo-value"),
    ksl_text(W - 40, sb_y + 20, "LIVE", size = "10px", fill = brand,
             anchor = "end", weight = "bold", class = "ksl-topo-value")
  ))

  list(W = W, H = H, brand = brand, model = model, children = children,
       power_total = pwr_total)
}

ksl_server_svg <- function(layout) {
  do.call(shiny::tags$svg,
          c(list(viewBox = paste("0 0", layout$W, layout$H),
                 width = "100%", height = "auto",
                 preserveAspectRatio = "xMidYMid meet",
                 xmlns = "http://www.w3.org/2000/svg",
                 class = "ksl-topology-svg",
                 style = paste0("max-height:", layout$H, "px;")),
            layout$children))
}

ksl_tab_topology <- function(node) {
  if (is.null(node) || is.null(node$hardware)) {
    return(shiny::div(class = "ksl-empty",
                      shiny::strong("No hardware data for topology.")))
  }
  shiny::div(class = "ksl-topology-panel",
             ksl_server_svg(ksl_build_layout(node)))
}
