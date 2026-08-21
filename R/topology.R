# =============================================================================
# topology.R — server-inventory SVG for the Topology tab
# Pure SVG + CSS. No echarts / no plotly.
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

ksl_cpu_util_color <- function(pct) {
  if (!is.finite(pct)) return("#6c757d")
  if (pct >= 90) "#f85149" else if (pct >= 50) "#f0883e" else "#3fb950"
}

# ---------------------------------------------------------------------------
# Value extractors for live data
# ---------------------------------------------------------------------------

ksl_first_cpu_temp <- function(bmc) {
  if (!is.null(bmc$cpu_temp_max_c)) {
    v <- ksl_topology_num(bmc$cpu_temp_max_c, NA_real_)
    if (is.finite(v)) return(v)
  }
  if (!is.null(bmc$sdr) && !is.null(bmc$sdr$raw)) {
    v <- ksl_sdr_numeric(bmc$sdr$raw, "^Temp\\s*\\|", NA_real_)
    if (is.finite(v)) return(v)
  }
  if (is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    v <- ksl_topology_num(bmc$temperatures[[1]]$value_c, NA_real_)
    if (is.finite(v)) return(v)
  }
  NA_real_
}

ksl_get_cpu_temps <- function(bmc, n_cpu) {
  vals <- numeric()
  if (!is.null(bmc$cpu_temp_max_c)) {
    v <- ksl_topology_num(bmc$cpu_temp_max_c, NA_real_)
    if (is.finite(v)) vals <- c(vals, v)
  }
  if (length(vals) < n_cpu && is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    t <- suppressWarnings(as.numeric(sapply(bmc$temperatures, function(x) ksl_topology_num(x$value_c, NA_real_))))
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
    v <- ksl_topology_num(bmc$power_w, NA_real_)
    if (is.finite(v)) return(v)
  }
  if (!is.null(bmc$sdr) && !is.null(bmc$sdr$raw)) {
    v <- ksl_sdr_numeric(bmc$sdr$raw, "^Pwr Consumption\\s*\\|", NA_real_)
    if (is.finite(v)) return(v)
  }
  NA_real_
}

ksl_get_mem_gb <- function(node) {
  mb <- NA_real_
  if (!is.null(node$slurm$memory_real_mb)) mb <- ksl_topology_num(node$slurm$memory_real_mb, NA_real_)
  if (is.na(mb) && !is.null(node$slurm$memory_mb)) mb <- ksl_topology_num(node$slurm$memory_mb, NA_real_)
  if (is.na(mb) && !is.null(node$hardware$memory_total_mb)) mb <- ksl_topology_num(node$hardware$memory_total_mb, NA_real_)
  if (is.na(mb) && !is.null(node$slurm$memory_total)) mb <- ksl_topology_num(node$slurm$memory_total, NA_real_)
  if (length(mb) && is.finite(mb)) round(mb / 1024, 1) else NA_real_
}

ksl_get_gpu_temps <- function(gp, n) {
  if (n <= 0) return(numeric())
  devs <- if (is.list(gp$devices)) gp$devices else list()
  vals <- suppressWarnings(as.numeric(sapply(devs, function(d) ksl_topology_num(d$temperature_c, NA_real_))))
  vals <- vals[is.finite(vals)]
  if (length(vals) < n) vals <- c(vals, rep(NA_real_, n - length(vals)))
  vals[1:n]
}

ksl_get_temp_values <- function(bmc) {
  if (is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    v <- suppressWarnings(as.numeric(sapply(bmc$temperatures, function(t) ksl_topology_num(t$value_c, NA_real_))))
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

  t2 <- 180 - 0.50 * 180
  t3 <- 180 - 0.75 * 180

  bg <- ksl_arc_path(cx, cy, r, 180, 0, 0, 1)
  green <- ksl_arc_path(cx, cy, r, 180, t2, 0, 1)
  yellow <- ksl_arc_path(cx, cy, r, t2, t3, 0, 1)
  red <- ksl_arc_path(cx, cy, r, t3, 0, 0, 1)

  val_angle <- 180 - pct * 180
  val_arc <- ksl_arc_path(cx, cy, r, 180, val_angle, 0, 1)

  ang <- (180 - pct * 180) * pi / 180
  nx <- cx + (r - 5) * cos(ang)
  ny <- cy - (r - 5) * sin(ang)

  if (!is.finite(pct)) color <- "#6c757d"

  shiny::tags$g(class = "ksl-topo-gauge",
    shiny::tags$path(d = bg, fill = "none", stroke = "#161b22",
                     "stroke-width" = 14, "stroke-linecap" = "butt"),
    shiny::tags$path(d = green, fill = "none", stroke = "#3fb950",
                     "stroke-width" = 10, "stroke-linecap" = "butt"),
    shiny::tags$path(d = yellow, fill = "none", stroke = "#f0883e",
                     "stroke-width" = 10, "stroke-linecap" = "butt"),
    shiny::tags$path(d = red, fill = "none", stroke = "#f85149",
                     "stroke-width" = 10, "stroke-linecap" = "butt"),
    if (pct > 0) shiny::tags$path(d = val_arc, fill = "none", stroke = color,
                                  "stroke-width" = 8, "stroke-linecap" = "round") else NULL,
    if (pct >= 0) shiny::tags$line(x1 = cx, y1 = cy, x2 = nx, y2 = ny,
                                   stroke = color, "stroke-width" = 2.5,
                                   "stroke-linecap" = "round") else NULL,
    shiny::tags$circle(cx = cx, cy = cy, r = 4, fill = color),
    ksl_text(cx, cy + r * 0.25, v_str, size = "17px", fill = color,
             weight = "bold", class = "ksl-topo-value"),
    ksl_text(cx, cy - r - 16, label, size = "10px", fill = "#8b949e",
             class = "ksl-topo-gauge-label")
  )
}

# ---------------------------------------------------------------------------
# Component blocks
# ---------------------------------------------------------------------------

ksl_cpu_block_dims <- function(cores) {
  if (!is.finite(cores) || cores <= 0) cores <- 8
  cols <- if (cores <= 8) 4L else if (cores <= 24) 6L else 8L
  rows <- as.integer(ceiling(cores / cols))
  cell <- 18
  gap <- 2
  w <- 20 + cols * (cell + gap) - gap
  h <- 50 + rows * (cell + gap) - gap
  list(w = w, h = h, cols = cols, rows = rows)
}

ksl_cpu_core_grid <- function(x, y, w, h, cores, util_pct, temp_c) {
  if (!is.finite(cores) || cores <= 0) return(NULL)
  dims <- ksl_cpu_block_dims(cores)
  cols <- dims$cols
  rows <- dims$rows
  gap <- 2
  cell_w <- (w - 16) / cols - gap
  cell_h <- (h - 4) / rows - gap
  cell <- min(18, cell_w, cell_h)
  cell <- max(8, cell)

  grid_w <- cols * (cell + gap) - gap
  grid_h <- rows * (cell + gap) - gap
  sx <- x + (w - grid_w) / 2
  sy <- y

  fill <- ksl_cpu_util_color(util_pct)
  stroke <- ksl_temp_color(temp_c)
  children <- list()

  for (i in seq_len(min(cores, cols * rows))) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    cx <- sx + c * (cell + gap)
    cy <- sy + r * (cell + gap)
    children[[length(children) + 1L]] <- shiny::tags$rect(
      x = cx, y = cy, width = cell, height = cell, rx = 1,
      fill = fill, stroke = stroke, "stroke-width" = 0.5,
      class = "ksl-topo-cpu-core")
    if (cell >= 10) {
      children[[length(children) + 1L]] <- ksl_text(
        cx + cell / 2, cy + cell / 2, as.character(i),
        size = sprintf("%dpx", max(7, round(cell * 0.45))),
        fill = "#0d1117", weight = "bold")
    }
  }
  do.call(shiny::tags$g, c(list(class = "ksl-topo-cpu-grid"), children))
}

ksl_cpu_block <- function(x, y, w, h, idx, temp, util_pct, model, cores) {
  color <- ksl_temp_color(temp)
  util_color <- ksl_cpu_util_color(util_pct)
  temp_str <- if (is.finite(temp)) paste0(round(temp), "°C") else "--"
  util_str <- if (is.finite(util_pct)) paste0(round(util_pct), "%") else "--"
  model_str <- ksl_topology_or(model, "CPU")

  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = color,
             stroke_width = 2, class = "ksl-topology-chassis"),
    ksl_text(x + 8, y + 13, util_str, size = "9px", fill = util_color,
             anchor = "start", weight = "bold"),
    ksl_text(x + w - 8, y + 13, temp_str, size = "9px", fill = color,
             anchor = "end"),
    ksl_text(x + w / 2, y + 13, paste0("CPU", idx), size = "11px",
             fill = "#c9d1d9", weight = "bold"),
    ksl_text(x + w / 2, y + 26, model_str, size = "8px", fill = "#8b949e"),
    ksl_cpu_core_grid(x + 6, y + 32, w - 12, h - 38, cores, util_pct, temp)
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_dimm_bank <- function(x, y, w, h, count, temp = NA_real_) {
  if (count <= 0) return(NULL)
  cols <- if (count <= 8) 2L else if (count <= 16) 4L else 8L
  rows <- as.integer(ceiling(count / cols))
  pad <- 8
  slot_w <- (w - 2 * pad) / cols - 2
  slot_h <- (h - 2 * pad - 20) / rows - 2

  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topology-chassis"),
    ksl_text(x + w / 2, y + h - 8, paste0("DIMMs (", count, ")"),
             size = "9px", fill = "#8b949e")
  )
  if (is.finite(temp)) {
    children[[length(children) + 1L]] <- ksl_text(
      x + w / 2, y + h - 20, paste0(round(temp), "°C"),
      size = "8px", fill = ksl_temp_color(temp))
  }

  sx <- x + pad + (w - 2 * pad - cols * (slot_w + 2) + 2) / 2
  sy <- y + pad
  for (i in seq_len(count)) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    children[[length(children) + 1L]] <- shiny::tags$rect(
      x = sx + c * (slot_w + 2), y = sy + r * (slot_h + 2),
      width = slot_w, height = slot_h, rx = 1,
      fill = "#6c757d", stroke = "#30363d", "stroke-width" = 1)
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
    children[[length(children) + 1L]] <- shiny::tags$circle(
      cx = cx, cy = cy, r = fr, fill = "#30363d", stroke = "#8b949e",
      "stroke-width" = 1)
    children[[length(children) + 1L]] <- shiny::tags$line(
      x1 = cx - fr, y1 = cy, x2 = cx + fr, y2 = cy,
      stroke = "#0d1117", "stroke-width" = 1)
    children[[length(children) + 1L]] <- shiny::tags$line(
      x1 = cx, y1 = cy - fr, x2 = cx, y2 = cy + fr,
      stroke = "#0d1117", "stroke-width" = 1)
  }
  children[[length(children) + 1L]] <- ksl_text(
    ix, y + h / 2 + 8, paste0("GPU", idx), size = "11px", fill = "#c9d1d9",
    weight = "bold", class = "ksl-topo-label")
  children[[length(children) + 1L]] <- ksl_text(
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
    shiny::tags$rect(x = x + 10, y = y + h - 6, width = w - 20, height = 5,
                     rx = 2, fill = "#30363d"),
    if (bar_w > 0.5) shiny::tags$rect(x = x + 10, y = y + h - 6, width = bar_w,
                                      height = 5, rx = 2, fill = color) else NULL
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_drive_bay <- function(x, y, w, h, count) {
  if (count <= 0) return(NULL)
  cols <- if (count <= 4) 1L else 2L
  rows <- as.integer(ceiling(count / cols))
  pad <- 8
  dw <- (w - 2 * pad) / cols - 4
  dh <- (h - 2 * pad - 20) / rows - 4

  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topology-chassis"),
    ksl_text(x + w / 2, y + h - 8, paste0("DRIVES (", count, ")"),
             size = "9px", fill = "#8b949e")
  )
  sx <- x + pad + (w - 2 * pad - cols * (dw + 4) + 4) / 2
  sy <- y + pad
  for (i in seq_len(count)) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    cx <- sx + c * (dw + 4)
    cy <- sy + r * (dh + 4)
    children <- c(children, list(
      ksl_rect(cx, cy, dw, dh, rx = 2, fill = "#30363d", stroke = "#8b949e",
               stroke_width = 1),
      ksl_text(cx + dw / 2, cy + dh / 2, as.character(i), size = "8px",
               fill = "#c9d1d9")
    ))
  }
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_airflow <- function(x, y, w) {
  x2 <- x + w
  children <- list(
    shiny::tags$line(x1 = x, y1 = y, x2 = x2, y2 = y,
                     stroke = "#58a6ff", "stroke-width" = 2,
                     "stroke-linecap" = "round"),
    shiny::tags$path(d = sprintf("M %s %s L %s %s L %s %s Z", x2, y - 5, x2 + 8, y, x2, y + 5),
                     fill = "#58a6ff", stroke = "none"),
    ksl_text(x + w / 2, y - 10, "Airflow", size = "9px", fill = "#58a6ff",
             weight = "bold"),
    ksl_text(x + 6, y + 12, "FRONT / INTAKE", size = "7px", fill = "#8b949e",
             anchor = "start"),
    ksl_text(x2 - 6, y + 12, "REAR / EXHAUST", size = "7px", fill = "#8b949e",
             anchor = "end")
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-airflow"), children))
}

# ---------------------------------------------------------------------------
# Counts / layout
# ---------------------------------------------------------------------------

ksl_server_counts <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  os <- if (is.null(node$os)) list() else node$os
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  m <- tolower(ksl_topology_or(hw$model, ""))

  gpus <- 0L
  if (!is.null(sl$gpu_total) && is.numeric(sl$gpu_total) && sl$gpu_total > 0)
    gpus <- as.integer(sl$gpu_total)
  if (gpus == 0L && !is.null(gp$count) && is.numeric(gp$count) && gp$count > 0)
    gpus <- as.integer(gp$count)

  fan_groups <- ksl_fan_groups(bmc$fans)
  n_fans <- if (!is.null(fan_groups)) length(fan_groups) else 6L

  sdr_raw <- if (is.null(bmc$sdr)) "" else bmc$sdr$raw
  psu_info <- ksl_psu_info(sdr_raw)
  n_psu <- length(psu_info)

  # Fallback to model defaults when SDR has no live PSU data.
  if (n_psu == 1L && is.na(psu_info[[1L]]$current_a) && is.na(psu_info[[1L]]$voltage_v)) {
    n_psu <- if (grepl("xe9680|dgxa100|dgx", m)) 6L
             else if (grepl("esc4000", m)) 4L
             else if (grepl("r430|r440|r450|r550|r650|r660|r760|r730|r740|r740xd|r750|r7525", m)) 2L
             else 1L
  }

  sockets <- 1L
  if (!is.null(hw$cpu_sockets) && is.numeric(hw$cpu_sockets) && hw$cpu_sockets > 0) {
    sockets <- as.integer(hw$cpu_sockets)
  } else if (nzchar(m)) {
    if (grepl("r730|r740|r740xd|r750|r760|r760xs|r760xa|r7525", m)) sockets <- 2L
    else if (grepl("r650|r660|r660xs", m)) sockets <- 2L
    else if (grepl("r550", m)) sockets <- 2L
    else if (grepl("xe9680|dgx|esc4000", m)) sockets <- 2L
  }

  cpu_cores <- ksl_topology_num(hw$cpu_cores, 0L)
  ncpu <- ksl_topology_num(os$ncpu, 0L)
  if (cpu_cores <= 0L) cpu_cores <- ncpu
  if (cpu_cores <= 0L) cpu_cores <- 8L
  cores_per_socket <- if (sockets > 0L) as.integer(round(cpu_cores / sockets)) else cpu_cores
  if (cores_per_socket <= 0L) cores_per_socket <- 1L

  dimms <- ksl_topology_num(hw$dimm_count, 0L)
  if (dimms <= 0L) {
    if (grepl("r430|r440|r450|r550|r650|r660|r660xs|r6725", m)) {
      dimms <- if (grepl("r550|r650|r660", m)) 16L else 8L
    } else if (grepl("r730|r740|r740xd|r750|r760xs|r760xa|r7525", m)) {
      dimms <- if (grepl("r760", m)) 24L else 16L
    } else if (grepl("xe9680|dgx|esc4000|c4140", m)) {
      dimms <- 32L
    } else {
      dimms <- 8L
    }
  }

  drives <- ksl_topology_num(hw$drive_count, 0L)
  if (drives <= 0L) {
    if (grepl("r430|r440|r450|r550|r650|r660|r6725", m)) {
      drives <- 4L
    } else if (grepl("r740xd|r750|r760xs", m)) {
      drives <- 8L
    } else if (grepl("xe9680|dgx", m)) {
      drives <- 4L
    } else if (grepl("esc4000|c4140", m)) {
      drives <- 8L
    } else {
      drives <- 4L
    }
  }

  list(u = ksl_u_height(hw$model), cpus = sockets, dimms = dimms, drives = drives,
       n_fans = n_fans, fan_groups = fan_groups, psus = n_psu, psu_info = psu_info,
       gpus = gpus, cpu_cores = cpu_cores, cores_per_socket = cores_per_socket)
}

ksl_build_layout <- function(node) {
  W <- 1000
  H <- 650

  hw <- if (is.null(node$hardware)) list() else node$hardware
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  gp <- if (is.null(node$gpu)) list() else node$gpu
  cts <- ksl_server_counts(node)

  brand <- ksl_brand_color(hw$manufacturer, hw$model)
  man <- ksl_topology_or(hw$manufacturer, "")
  mod <- ksl_topology_or(hw$model, "Server")
  model_label <- if (nzchar(man)) paste(man, mod) else mod

  n_cpu <- as.integer(cts$cpus)
  n_gpu <- as.integer(cts$gpus)
  n_dimm <- as.integer(cts$dimms)
  n_drive <- as.integer(cts$drives)
  n_psu <- as.integer(cts$psus)
  n_fan <- as.integer(cts$n_fans)
  fan_groups <- cts$fan_groups
  psu_info <- cts$psu_info

  cpu_temps <- ksl_get_cpu_temps(bmc, n_cpu)
  cpu_temp_max <- ksl_first_cpu_temp(bmc)
  cpu_util <- ksl_topology_num(node$os$cpu_pct, 0)
  cpu_model <- ksl_topology_or(hw$cpu_model, "")
  cpu_cores_per <- cts$cores_per_socket

  gpu_temps <- ksl_get_gpu_temps(gp, n_gpu)
  pwr_total <- ksl_get_power(bmc)
  mem_gb <- ksl_get_mem_gb(node)

  children <- list()
  children[[1L]] <- ksl_rect(0, 0, W, H, rx = 0, fill = "#0d1117", stroke = "none")

  ch_x <- 30
  ch_y <- 80
  ch_w <- W - 60
  ch_h <- H - 110

  children <- c(children, list(
    ksl_rect(ch_x, ch_y, ch_w, ch_h, rx = 12, fill = "#0d1117",
             stroke = brand, stroke_width = 3, class = "ksl-topology-chassis")
  ))

  children <- c(children, list(
    ksl_text(W / 2, 30, toupper(model_label), size = "15px",
             fill = "#c9d1d9", weight = "bold"),
    ksl_text(W / 2, 48,
             paste0("U", cts$u, " · ", n_cpu, " CPU", if (n_cpu > 1) "s" else "",
                    if (is.finite(mem_gb) && mem_gb > 0) paste0(" · ", mem_gb, " GB RAM") else ""),
             size = "9px", fill = "#8b949e")
  ))

  airflow_w <- ch_w - 240
  children <- c(children, list(
    ksl_airflow(ch_x + 120, ch_y + 20, airflow_w)
  ))

  pad <- 15
  top_y <- ch_y + 55
  left_in <- ch_x + pad

  fan_w <- 80
  fan_x <- ch_x + ch_w - fan_w - pad
  fan_top <- top_y
  fan_bottom <- ch_y + ch_h - 80
  fan_n <- max(n_fan, 1L)
  fan_h <- (fan_bottom - fan_top - (fan_n - 1L) * 4) / fan_n

  psu_y <- ch_y + ch_h - 70
  psu_h <- 60
  psu_w_max <- (fan_x - 10 - left_in - (n_psu - 1L) * 15) / max(n_psu, 1L)

  drive_cols <- if (n_drive <= 4L) 1L else 2L
  drive_col_w <- 60
  drive_gap_x <- 6
  drive_bay_w <- drive_cols * drive_col_w + (drive_cols - 1L) * drive_gap_x + 16
  drive_h_per <- 32
  drive_row_gap <- 4
  drive_rows <- as.integer(ceiling(n_drive / drive_cols))
  drive_bay_h <- drive_rows * drive_h_per + (drive_rows - 1L) * drive_row_gap + 24

  cpu_start_x <- left_in + drive_bay_w + 25

  cpu_dims <- ksl_cpu_block_dims(cpu_cores_per)
  cpu_w <- cpu_dims$w
  cpu_h <- cpu_dims$h

  dimm_w <- 140
  dimm_h <- max(cpu_h, 150)

  if (n_cpu == 1L) {
    cpu_x <- cpu_start_x
    cpu_y <- top_y
    children <- c(children, list(
      ksl_cpu_block(cpu_x, cpu_y, cpu_w, cpu_h, 1,
                    if (length(cpu_temps) > 0) cpu_temps[1L] else NA_real_,
                    cpu_util, cpu_model, cpu_cores_per)
    ))
    dimm_x <- cpu_x + cpu_w + 25
    dimm_y <- cpu_y
    children <- c(children, list(
      ksl_dimm_bank(dimm_x, dimm_y, dimm_w, dimm_h, n_dimm, cpu_temp_max)
    ))
  } else {
    cpu1_x <- cpu_start_x
    cpu2_x <- cpu_start_x + cpu_w + dimm_w + 25
    cpu_y <- top_y
    dimm_x <- cpu1_x + cpu_w + 25
    dimm_y <- cpu_y
    children <- c(children, list(
      ksl_cpu_block(cpu1_x, cpu_y, cpu_w, cpu_h, 1,
                    if (length(cpu_temps) > 0) cpu_temps[1L] else NA_real_,
                    cpu_util, cpu_model, cpu_cores_per),
      ksl_dimm_bank(dimm_x, dimm_y, dimm_w, dimm_h, n_dimm, cpu_temp_max),
      ksl_cpu_block(cpu2_x, cpu_y, cpu_w, cpu_h, 2,
                    if (length(cpu_temps) > 1L) cpu_temps[2L] else cpu_temps[1L],
                    cpu_util, cpu_model, cpu_cores_per)
    ))
  }

  if (n_gpu > 0L) {
    gpu_y <- top_y + dimm_h + 20
    gpu_w <- 120
    gpu_h <- 70
    gpu_gap <- 15
    gpu_max_x <- fan_x - 20
    per_row <- max(1L, as.integer(floor((gpu_max_x - cpu_start_x) / (gpu_w + gpu_gap))))
    for (i in seq_len(n_gpu)) {
      row <- (i - 1L) %/% per_row
      col <- (i - 1L) %% per_row
      gx <- cpu_start_x + col * (gpu_w + gpu_gap)
      gy <- gpu_y + row * (gpu_h + gpu_gap)
      temp <- if (length(gpu_temps) >= i) gpu_temps[i] else NA_real_
      children <- c(children, list(
        ksl_gpu_block(gx, gy, gpu_w, gpu_h, i, temp, fans = 3)
      ))
    }
  }

  if (!is.null(fan_groups) && length(fan_groups) > 0) {
    for (i in seq_along(fan_groups)) {
      g <- fan_groups[[i]]
      rpm <- if (is.finite(g$a)) g$a else if (is.finite(g$b)) g$b else NA_real_
      fy <- fan_top + (i - 1L) * (fan_h + 4)
      children <- c(children, list(
        ksl_fan_item(fan_x, fy, fan_w, fan_h, g$idx, rpm)
      ))
    }
  } else {
    children <- c(children, list(
      ksl_text(fan_x + fan_w / 2, fan_top + 20, "NO FANS",
               size = "9px", fill = "#6c757d")
    ))
  }

  if (n_psu > 0) {
    psu_total_w <- n_psu * psu_w_max + (n_psu - 1L) * 15
    psu_start_x <- cpu_start_x + (fan_x - 10 - cpu_start_x - psu_total_w) / 2
    for (i in seq_len(n_psu)) {
      p <- if (length(psu_info) >= i) psu_info[[i]] else
           list(current_a = NA_real_, voltage_v = NA_real_, power_w = NA_real_)
      children <- c(children, list(
        ksl_psu_block(psu_start_x + (i - 1L) * (psu_w_max + 15), psu_y,
                      psu_w_max, psu_h, i, p$power_w, p$voltage_v)
      ))
    }
  }

  children <- c(children, list(
    ksl_drive_bay(left_in, top_y, drive_bay_w, drive_bay_h, n_drive)
  ))

  sb_y <- ch_y + ch_h - 8
  children <- c(children, list(
    ksl_text(ch_x + 10, sb_y,
             paste0("CPU: ", n_cpu, " · CORES: ", cts$cpu_cores,
                    " · DIMM: ", n_dimm, " · FAN: ", n_fan,
                    " · PSU: ", n_psu, " · DRIVES: ", n_drive,
                    if (is.finite(pwr_total) && pwr_total > 0) paste0(" · POWER: ", round(pwr_total), "W") else ""),
             size = "9px", fill = "#8b949e", anchor = "start")
  ))

  list(W = W, H = H, brand = brand, model = model_label, children = children,
       power_total = pwr_total, memory_gb = mem_gb)
}

ksl_server_svg <- function(layout) {
  do.call(shiny::tags$svg,
          c(list(viewBox = paste("0 0", layout$W, layout$H),
                 width = "100%", height = "100%",
                 preserveAspectRatio = "xMidYMid meet",
                 xmlns = "http://www.w3.org/2000/svg",
                 class = "ksl-topology-svg"),
            layout$children))
}

ksl_tab_topology <- function(node) {
  if (is.null(node) || is.null(node$hardware)) {
    return(shiny::div(class = "ksl-empty",
                      shiny::strong("No hardware data for topology.")))
  }
  shiny::div(class = "ksl-topology ksl-topology-panel",
             ksl_server_svg(ksl_build_layout(node)))
}
