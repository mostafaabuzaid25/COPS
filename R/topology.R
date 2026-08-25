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
  m <- tolower(gsub("\\s+", "", as.character(model), perl = TRUE))
  if (length(m) == 0L || !nzchar(m)) return(1L)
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

ksl_text <- function(x, y, label, size = "10px", fill = "var(--ksl-text)",
                     anchor = "middle", weight = "normal", class = NULL) {
  args <- list(x = x, y = y, fill = fill, "font-size" = size,
               "font-weight" = weight, "text-anchor" = anchor,
               "dominant-baseline" = "middle", "font-family" = "sans-serif",
               label)
  if (!is.null(class)) args <- c(list(class = class), args)
  do.call(shiny::tags$text, args)
}

ksl_rect <- function(x, y, w, h, rx = 4, fill = "var(--ksl-bg-3)", stroke = "var(--ksl-border)",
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

  bg <- ksl_arc_path(cx, cy, r, 180, 0, 0, 1)

  val_angle <- 180 - pct * 180
  val_arc <- ksl_arc_path(cx, cy, r, 180, val_angle, 0, 1)

  ang <- (180 - pct * 180) * pi / 180
  nx <- cx + (r - 5) * cos(ang)
  ny <- cy - (r - 5) * sin(ang)

  if (!is.finite(pct)) color <- "var(--ksl-text-mute)"

  shiny::tags$g(class = "ksl-topo-gauge",
    shiny::tags$path(d = bg, fill = "none", stroke = "var(--ksl-bg-4)",
                     "stroke-width" = 14, "stroke-linecap" = "butt"),
    if (pct > 0) shiny::tags$path(d = val_arc, fill = "none", stroke = color,
                                  "stroke-width" = 8, "stroke-linecap" = "round") else NULL,
    if (pct >= 0) shiny::tags$line(x1 = cx, y1 = cy, x2 = nx, y2 = ny,
                                   stroke = color, "stroke-width" = 2.5,
                                   "stroke-linecap" = "round") else NULL,
    shiny::tags$circle(cx = cx, cy = cy, r = 4, fill = color),
    ksl_text(cx, cy + r * 0.25, v_str, size = "17px", fill = color,
             weight = "bold", class = "ksl-topo-value"),
    ksl_text(cx, cy - r - 16, label, size = "10px", fill = "var(--ksl-text-mute)",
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

ksl_cpu_heatmap_g <- function(cores, x, y, w, h, mode = "cpu") {
  n <- length(cores)
  if (n == 0) return(NULL)
  cols <- if (n <= 4) n else if (n <= 8) 4L else if (n <= 16) 8L else if (n <= 32) 8L else if (n <= 64) 8L else 16L
  rows <- as.integer(ceiling(n / cols))
  pad <- 4
  cell_w <- (w - 2 * pad - (cols - 1) * pad) / cols
  cell_h <- (h - 2 * pad - (rows - 1) * pad) / rows
  cell <- min(cell_w, cell_h)
  cell <- max(10, cell)
  grid_w <- cols * cell + (cols - 1) * pad
  grid_h <- rows * cell + (rows - 1) * pad
  ox <- (w - grid_w) / 2
  oy <- (h - grid_h) / 2

  children <- list()
  for (i in seq_along(cores)) {
    c <- cores[[i]]
    col <- (i - 1L) %% cols
    row <- (i - 1L) %/% cols
    cx <- ox + col * (cell + pad)
    cy <- oy + row * (cell + pad)
    fill <- if (isTRUE(c$online)) {
      if (is.finite(c$usage_pct)) {
        tryCatch(ksl_metric_color(mode, c$usage_pct / 100), error = function(e) "#3fb950")
      } else "#30363d"
    } else "#161b22"
    stroke <- if (isTRUE(c$online)) "#8b949e" else "#f85149"
    text_col <- if (isTRUE(c$online) && is.finite(c$usage_pct) && c$usage_pct > 60) "#0d1117" else "#c9d1d9"

    logical_ids <- if (length(c$logical_ids) > 0) paste(c$logical_ids, collapse = ", ") else "none"
    tooltip <- sprintf("Physical Core %s\nLogical CPUs: %s\nUsage: %s\nFreq: %s\nOnline: %s",
                       ksl_or_dash(c$core_id, "?"),
                       logical_ids,
                       if (is.finite(c$usage_pct)) paste0(round(c$usage_pct), "%") else "Unknown",
                       if (is.finite(c$freq_mhz)) paste0(round(c$freq_mhz), " MHz") else "Unknown",
                       if (isTRUE(c$online)) "Yes" else "No")

    children[[length(children) + 1L]] <- shiny::tags$g(class = "ksl-topo-heat-cell",
      shiny::tags$title(tooltip),
      ksl_rect(cx, cy, cell, cell, rx = 3, fill = fill, stroke = stroke, stroke_width = 1),
      if (cell >= 16) ksl_text(cx + cell / 2, cy + cell / 2 - 4, ksl_or_dash(c$core_id, "?"), size = sprintf("%dpx", max(8, round(cell * 0.3))), fill = text_col, weight = "bold") else NULL,
      if (cell >= 16 && is.finite(c$usage_pct)) ksl_text(cx + cell / 2, cy + cell / 2 + 7, paste0(round(c$usage_pct), "%"), size = sprintf("%dpx", max(7, round(cell * 0.22))), fill = text_col) else NULL
    )
  }

  do.call(shiny::tags$g, c(list(class = "ksl-cpu-heatmap",
                                transform = sprintf("translate(%s, %s)", x, y)), children))
}

ksl_cpu_block <- function(x, y, w, h, idx, temp, util_pct, model, cores, pkg = NULL) {
  color <- ksl_temp_color(temp)
  util_color <- ksl_cpu_util_color(util_pct)
  temp_str <- if (is.finite(temp)) paste0(round(temp), "°C") else "--"
  util_str <- if (is.finite(util_pct)) paste0(round(util_pct), "%") else "--"
  model_str <- ksl_topology_or(model, "")
  header_h <- 22
  header_y <- y + header_h / 2
  heat_h <- h - header_h - 12

  heat <- if (!is.null(pkg) && length(pkg$cores) > 0) {
    ksl_cpu_heatmap_g(pkg$cores, 0, header_h + 2, w, heat_h)
  } else {
    ksl_cpu_core_grid(0, header_h + 2, w, heat_h, cores, util_pct, temp)
  }

  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = color,
             stroke_width = 2, class = "ksl-topology-chassis"),
    ksl_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "#0d1117",
             stroke = "none"),
    ksl_text(x + 8, header_y, util_str, size = "9px", fill = util_color,
             anchor = "start", weight = "bold"),
    ksl_text(x + w - 8, header_y, temp_str, size = "9px", fill = color,
             anchor = "end"),
    ksl_text(x + w / 2, header_y, paste0("CPU", idx), size = "11px",
             fill = "#c9d1d9", weight = "bold"),
    if (nzchar(model_str)) ksl_text(x + w / 2, y + h - 8, model_str,
                                    size = "8px", fill = "#8b949e") else NULL,
    shiny::tags$g(transform = sprintf("translate(%s, %s)", x, y), heat)
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_find_cpu_pkg <- function(telemetry, socket_idx) {
  if (is.null(telemetry) || is.null(telemetry$cpu) || is.null(telemetry$cpu$packages)) return(NULL)
  pkgs <- telemetry$cpu$packages
  for (p in pkgs) {
    if (isTRUE(p$package_id == socket_idx - 1L)) return(p)
  }
  if (socket_idx <= length(pkgs)) return(pkgs[[socket_idx]])
  NULL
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
  header_h <- 18
  header_y <- y + header_h / 2
  ix <- x + w / 2
  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = color,
             stroke_width = 1.5, class = "ksl-topology-chassis"),
    ksl_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "#0d1117",
             stroke = "none"),
    ksl_text(x + 8, header_y, paste0("GPU", idx), size = "10px",
             fill = "#c9d1d9", weight = "bold", anchor = "start"),
    ksl_text(x + w - 8, header_y, val_str, size = "9px", fill = color,
             anchor = "end")
  )
  fan_y <- y + header_h + 12
  fan_space <- (w - 20) / max(fans, 1)
  fr <- min(8, fan_space / 2 - 4)
  for (i in seq_len(fans)) {
    cx <- x + 10 + (i - 1) * fan_space + fan_space / 2
    cy <- fan_y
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
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_fan_item <- function(x, y, w, h, idx, rpm) {
  color <- ksl_fan_color(rpm)
  val <- if (is.finite(rpm)) round(rpm) else NA
  val_str <- if (is.finite(val)) paste0("FAN", idx, " ", val, " RPM") else paste0("FAN", idx, " N/A")
  header_h <- 14
  r <- min((h - header_h - 16) / 2, w / 2 - 8, 14)
  pct <- if (is.finite(rpm)) min(rpm / 16000, 1) else 0
  bar_w <- (w - 16) * pct
  ix <- x + w / 2
  children <- list(
    ksl_rect(x, y, w, h, rx = 4, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topology-chassis"),
    ksl_text(ix, y + header_h / 2, val_str, size = "7px", fill = color,
             class = "ksl-topo-label"),
    if (r > 0) shiny::tags$circle(cx = ix, cy = y + header_h + 6 + r, r = r, fill = color,
                                  stroke = "#8b949e", "stroke-width" = 1) else NULL,
    if (r > 0) shiny::tags$line(
      x1 = ix - r + 2, y1 = y + header_h + 6 + r, x2 = ix + r - 2, y2 = y + header_h + 6 + r,
      stroke = "#0d1117", "stroke-width" = 2) else NULL,
    if (r > 0) shiny::tags$line(
      x1 = ix, y1 = y + header_h + 6 + 2, x2 = ix, y2 = y + header_h + 6 + 2 * r - 2,
      stroke = "#0d1117", "stroke-width" = 2) else NULL,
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
  header_h <- 18
  bolt_y <- y + header_h + (h - header_h) / 2
  bolt <- paste0("M", ix - 4, ",", bolt_y - 10,
                 " L", ix + 4, ",", bolt_y,
                 " L", ix,     ",", bolt_y,
                 " L", ix + 5, ",", bolt_y + 12,
                 " L", ix - 3, ",", bolt_y + 4,
                 " L", ix + 2, ",", bolt_y + 4, " Z")
  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = color,
             stroke_width = 1.5, class = "ksl-topology-chassis"),
    ksl_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "#0d1117",
             stroke = "none"),
    ksl_text(ix, y + header_h / 2, paste0("PSU", idx), size = "10px",
             fill = "#c9d1d9", weight = "bold", class = "ksl-topo-label"),
    shiny::tags$path(d = bolt, fill = color),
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
  header_h <- 18
  dw <- (w - 2 * pad) / cols - 4
  dh <- (h - 2 * pad - header_h - 6) / rows - 4
  if (dh < 8) dh <- 8

  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topology-chassis"),
    ksl_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "#0d1117",
             stroke = "none"),
    ksl_text(x + w / 2, y + header_h / 2, paste0("DRIVES (", count, ")"),
             size = "9px", fill = "#8b949e")
  )
  sx <- x + pad + (w - 2 * pad - cols * (dw + 4) + 4) / 2
  sy <- y + header_h + 3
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

ksl_dimm_socket <- function(x, y, w, h, dimms, label = "") {
  if (length(dimms) == 0) return(NULL)
  count <- length(dimms)
  cols <- if (count <= 8L) 2L else if (count <= 16L) 4L else 8L
  rows <- as.integer(ceiling(count / cols))
  pad <- 8
  header_h <- 18
  slot_w <- (w - 2 * pad) / cols - 2
  slot_h <- (h - 2 * pad - header_h - 6) / rows - 2
  if (slot_h < 8) slot_h <- 8

  children <- list(
    ksl_rect(x, y, w, h, rx = 6, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topology-chassis"),
    ksl_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "#0d1117",
             stroke = "none"),
    ksl_text(x + w / 2, y + header_h / 2,
             if (nzchar(label)) label else paste0("DIMMs (", count, ")"),
             size = "9px", fill = "#8b949e")
  )

  sx <- x + pad + (w - 2 * pad - cols * (slot_w + 2) + 2) / 2
  sy <- y + header_h + 3
  for (i in seq_along(dimms)) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    d <- dimms[[i]]
    fill <- if (isTRUE(d$populated)) "#a371f7" else if (is.na(d$populated)) "#6c757d" else "#30363d"
    children[[length(children) + 1L]] <- shiny::tags$rect(
      x = sx + c * (slot_w + 2), y = sy + r * (slot_h + 2),
      width = slot_w, height = slot_h, rx = 1,
      fill = fill, stroke = "#30363d", "stroke-width" = 1)
    if (isTRUE(d$populated) && slot_h >= 10 && is.finite(ksl_or_num(d$size, 0))) {
      children[[length(children) + 1L]] <- ksl_text(
        sx + c * (slot_w + 2) + slot_w / 2,
        sy + r * (slot_h + 2) + slot_h / 2,
        as.character(round(ksl_or_num(d$size, 0) / 1024, 1)),
        size = sprintf("%dpx", max(6L, round(slot_h * 0.4))),
        fill = "#0d1117", weight = "bold")
    }
  }
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

ksl_nic_card <- function(x, y, w, h, idx, nic) {
  name <- ksl_or_empty(nic$name)
  state <- ksl_or_empty(nic$link_state, ksl_or_empty(nic$state, "UNKNOWN"))
  is_up <- isTRUE(nic$is_uplink)
  ip <- ksl_or_empty(nic$ipv4, "")
  subnet <- ksl_or_empty(nic$subnet, ip)
  gateway <- ksl_or_empty(nic$gateway, "")
  mac <- ksl_or_empty(nic$mac)
  speed <- ksl_or_num(nic$speed, NA_real_)
  speed_str <- if (is.finite(speed)) {
    if (speed >= 1000) paste0(speed / 1000, " Gb/s") else paste0(speed, " Mb/s")
  } else toupper(state)
  header_h <- 18
  header_y <- y + header_h / 2
  stroke_col <- if (is_up) "#3fb950" else "#30363d"
  stroke_w <- if (is_up) 2 else 1
  cls <- if (is_up) "ksl-topo-zone ksl-topo-nic-uplink" else "ksl-topo-zone"

  children <- list(
    ksl_rect(x, y, w, h, rx = 4, fill = "#21262d", stroke = stroke_col,
             stroke_width = stroke_w, class = "ksl-topology-chassis"),
    ksl_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "#0d1117",
             stroke = "none"),
    ksl_text(x + 6, header_y, paste0("NIC", idx), size = "9px",
             fill = "#58a6ff", weight = "bold", anchor = "start"),
    if (is_up) ksl_text(x + w - 6, header_y, "●", size = "10px",
                        fill = "#3fb950", anchor = "end") else NULL,
    ksl_text(x + w - 6 - (if (is_up) 10 else 0), header_y,
             if (is_up) "UPLINK" else speed_str, size = "8px",
             fill = if (is_up) "#3fb950" else "#6c757d", anchor = "end"),
    ksl_text(x + w / 2, y + header_h + 8,
             if (nzchar(name)) name else "unknown", size = "8px",
             fill = "#8b949e"),
    ksl_text(x + w / 2, y + header_h + 18,
             if (nzchar(ip)) ip else "no IP", size = "7px",
             fill = "#c9d1d9"),
    if (nzchar(subnet) && !identical(subnet, ip)) ksl_text(
      x + w / 2, y + header_h + 28, subnet, size = "7px",
      fill = "#8b949e") else NULL,
    if (nzchar(gateway)) ksl_text(
      x + w / 2, y + header_h + (if (nzchar(subnet) && !identical(subnet, ip)) 38 else 28),
      paste0("GW ", gateway), size = "7px", fill = "#58a6ff") else NULL
  )
  do.call(shiny::tags$g, c(list(class = cls), children))
}

ksl_pcie_card <- function(x, y, w, h, idx, p) {
  children <- list(
    ksl_rect(x, y, w, h, rx = 4, fill = "#21262d", stroke = "#30363d",
             stroke_width = 1, class = "ksl-topo-zone"),
    ksl_text(x + w / 2, y + h / 2 - 6,
             ksl_vendor_short(ksl_or_empty(p$vendor)),
             size = "9px", fill = "#c9d1d9", weight = "bold"),
    ksl_text(x + w / 2, y + h / 2 + 8, ksl_or_empty(p$class),
             size = "8px", fill = "#8b949e"),
    ksl_text(x + w / 2, y + h / 2 + 18, ksl_or_empty(p$pci_address),
             size = "7px", fill = "#6c757d")
  )
  do.call(shiny::tags$g, c(list(class = "ksl-topo-zone"), children))
}

# Fan wall position: some servers (e.g. dense GPU chassis) place the fan wall
# immediately after the front drive bays rather than at the rear.  This is
# inferred from the model string and can be overridden via node$hardware$fan_wall.
ksl_fan_wall_position <- function(model, explicit = "") {
  if (nzchar(ksl_or_empty(explicit))) return(tolower(trimws(explicit)))
  m <- tolower(gsub("\\s+", "", as.character(model), perl = TRUE))
  if (grepl("xe9680|dgxa100|dgx2|esc4000|esc8000|ssg-", m)) return("front")
  if (grepl("r640|r650|r740xd2|hpc4-8g", m)) return("front")
  "rear"
}

ksl_nic_tooltip <- function(n) {
  parts <- c(ksl_or_empty(n$name))
  if (nzchar(ksl_or_empty(n$mac, ""))) parts <- c(parts, paste0("MAC: ", n$mac))
  if (nzchar(ksl_or_empty(n$ipv4, ""))) parts <- c(parts, paste0("IP: ", n$ipv4))
  if (nzchar(ksl_or_empty(n$subnet, ""))) parts <- c(parts, paste0("Subnet: ", n$subnet))
  if (nzchar(ksl_or_empty(n$gateway, ""))) parts <- c(parts, paste0("Gateway: ", n$gateway))
  if (nzchar(ksl_or_empty(n$link_state, ksl_or_empty(n$state, ""))))
    parts <- c(parts, paste0("State: ", ksl_or_empty(n$link_state, n$state)))
  speed <- ksl_or_num(n$speed, NA_real_)
  if (is.finite(speed)) {
    speed_txt <- if (speed >= 1000) paste0(speed / 1000, " Gb/s") else paste0(speed, " Mb/s")
    parts <- c(parts, paste0("Speed: ", speed_txt))
  }
  if (nzchar(ksl_or_empty(n$duplex))) parts <- c(parts, paste0("Duplex: ", n$duplex))
  if (isTRUE(n$link_detected)) parts <- c(parts, "Link: detected")
  if (nzchar(ksl_or_empty(n$driver))) parts <- c(parts, paste0("Driver: ", n$driver))
  if (nzchar(ksl_or_empty(n$bus_info))) parts <- c(parts, paste0("Bus: ", n$bus_info))
  if (nzchar(ksl_or_empty(n$firmware_version))) parts <- c(parts, paste0("FW: ", n$firmware_version))
  paste(parts, collapse = " | ")
}

ksl_build_layout <- function(node, telemetry = NULL) {
  if (is.null(node)) {
    return(list(W = 1000, H = 650, brand = "#6c757d", model = "unknown",
                components = list()))
  }
  inv <- ksl_normalize_inventory(node)
  model <- ksl_or_empty(inv$system$product_name,
                        ksl_or_empty(node$hardware$model, "Server"))
  u <- ksl_u_height(model)
  n_cpu <- length(inv$processors)
  n_gpu <- length(inv$gpus)
  n_dimm <- length(inv$memory)
  n_drive <- length(inv$drives)
  n_psu <- length(inv$psus)
  n_fan <- length(inv$fans)
  n_nics <- length(inv$nics)

  W <- if (n_gpu > 6L || n_psu > 4L || u >= 4L || n_nics > 16L) 1600L
       else if (u == 2L || n_gpu > 0L || n_dimm > 16L) 1200L
       else 1000L

  fan_pos <- ksl_fan_wall_position(model, ksl_or_empty(node$hardware$fan_wall, ""))

  drive_cols <- if (n_drive <= 4L) 1L else 2L
  drive_col_w <- 60
  drive_gap_x <- 6
  drive_bay_w <- max(70L, as.integer(drive_cols * drive_col_w + (drive_cols - 1L) * drive_gap_x + 16))

  ch_x <- 30
  ch_y <- 80
  pad <- 15
  left_in <- ch_x + pad
  fan_w <- 80
  fan_gap <- 4
  gpu_w <- 120
  gpu_h <- 70
  gpu_gap <- 15
  nic_w <- 90
  nic_h <- 62
  nic_gap <- 10
  psu_h <- 60
  dimm_w <- 140
  unit_gap <- 25

  if (identical(fan_pos, "front")) {
    fan_x <- left_in + drive_bay_w + 25
    cpu_start_x <- fan_x + fan_w + 25
  } else {
    cpu_start_x <- left_in + drive_bay_w + 25
    fan_x <- W - 125
  }
  right_bound <- if (identical(fan_pos, "front")) W - 45 else fan_x - 20

  per_row_gpu <- if (n_gpu > 0) max(1L, as.integer(floor((right_bound - cpu_start_x) / (gpu_w + gpu_gap)))) else 1L
  n_rows_gpu <- as.integer(ceiling(max(n_gpu, 1L) / per_row_gpu))

  manufacturer <- ksl_or_empty(inv$system$manufacturer,
                               ksl_or_empty(node$hardware$manufacturer, ""))
  brand <- ksl_brand_color(manufacturer, model)
  man_short <- ksl_vendor_short(manufacturer)
  model_label <- if (nzchar(man_short) && !identical(man_short, "Server")) {
    paste(man_short, model)
  } else {
    model
  }

  bmc <- if (is.null(node$bmc)) list() else node$bmc
  cpu_temps <- ksl_get_cpu_temps(bmc, max(n_cpu, 1L))
  cpu_util <- ksl_topology_num(node$os$cpu_pct, 0)
  pwr_total <- ksl_get_power(bmc)

  ch_w <- W - 60

  top_y <- ch_y + 55

  drive_h_per <- 32
  drive_row_gap <- 4
  drive_rows <- as.integer(ceiling(n_drive / drive_cols))
  drive_bay_h <- drive_rows * drive_h_per + (drive_rows - 1L) * drive_row_gap + 24

  per_row <- 2L
  rows <- as.integer(ceiling(max(n_cpu, 1L) / per_row))
  cpu_y0 <- top_y
  cpu_x0 <- cpu_start_x

  components <- list()

  components[[length(components) + 1L]] <- list(
    x = left_in, y = top_y, w = drive_bay_w, h = drive_bay_h,
    type = "drive", label = "Drives", idx = 0,
    data = inv$drives,
    tooltip = paste(n_drive, "drives"),
    children = ksl_drive_bay(left_in, top_y, drive_bay_w, drive_bay_h, n_drive))

  row_h <- 0
  max_cpu_y <- top_y
  for (i in seq_len(max(n_cpu, 1L))) {
    row <- (i - 1L) %/% per_row
    col <- (i - 1L) %% per_row
    p <- inv$processors[[i]]
    cores <- as.integer(ksl_or_num(p$physical_cores, 8))
    if (is.na(cores) || cores < 1) cores <- 8L
    dims <- ksl_cpu_block_dims(cores)
    cpu_w <- dims$w
    cpu_h <- dims$h
    dimm_h <- max(cpu_h, 150)
    unit_w <- cpu_w + dimm_w + unit_gap
    cpu_x <- cpu_x0 + col * (unit_w + unit_gap)
    cpu_y <- cpu_y0 + row * (dimm_h + 20)
    temp <- if (length(cpu_temps) >= i) cpu_temps[i] else NA_real_
    cpu_label <- if (nzchar(ksl_or_empty(p$model))) {
      paste(ksl_vendor_short(ksl_or_empty(p$manufacturer)), ksl_or_empty(p$model))
    } else {
      paste("CPU", i)
    }
    cpu_model <- if (nzchar(ksl_or_empty(p$model))) ksl_or_empty(p$model) else "CPU"
    pkg <- ksl_find_cpu_pkg(telemetry, i)

    components[[length(components) + 1L]] <- list(
      x = cpu_x, y = cpu_y, w = cpu_w, h = cpu_h, type = "cpu",
      label = cpu_label, idx = i,
      data = c(p, list(temperature_c = temp, utilization_pct = cpu_util,
                       socket_index = i)),
      tooltip = paste0(cpu_label, ": ", cores, " cores @ ",
                       ksl_or_num(p$current_mhz, NA), " MHz"),
      children = ksl_cpu_block(cpu_x, cpu_y, cpu_w, cpu_h, i, temp, cpu_util,
                               cpu_model, cores, pkg))

    if (n_dimm > 0 && n_cpu > 0) {
      per <- as.integer(ceiling(n_dimm / n_cpu))
      start <- (i - 1L) * per + 1L
      end <- min(i * per, n_dimm)
      if (start <= end) {
        socket_dimms <- inv$memory[start:end]
        dimm_x <- cpu_x + cpu_w + 12
        total_size <- sum(vapply(socket_dimms, function(d) ksl_or_num(d$size, 0), numeric(1)))
        dimm_label <- if (is.finite(total_size) && total_size > 0) {
          paste0(round(total_size / 1024, 1), " GB")
        } else {
          paste0(length(socket_dimms), " slots")
        }
        components[[length(components) + 1L]] <- list(
          x = dimm_x, y = cpu_y, w = dimm_w, h = dimm_h, type = "dimm",
          label = dimm_label, idx = i,
          data = socket_dimms,
          tooltip = paste0(length(socket_dimms), " DIMM slots for ",
                           ksl_or_empty(p$socket, paste0("CPU", i)), " (", dimm_label, ")"),
          children = ksl_dimm_socket(dimm_x, cpu_y, dimm_w, dimm_h, socket_dimms,
                                     paste0("P", i, " ", dimm_label)))
      }
    }
    row_h <- max(row_h, dimm_h)
    max_cpu_y <- max(max_cpu_y, cpu_y + dimm_h)
  }

  row_height <- rows * (row_h + 20)
  mid_y <- cpu_y0 + row_height + 20
  gpu_bottom <- mid_y

  if (n_gpu > 0) {
    for (i in seq_len(n_gpu)) {
      row <- (i - 1L) %/% per_row_gpu
      col <- (i - 1L) %% per_row_gpu
      gx <- cpu_start_x + col * (gpu_w + gpu_gap)
      gy <- mid_y + row * (gpu_h + gpu_gap)
      g <- inv$gpus[[i]]
      gname <- ksl_or_empty(g$name, paste0("GPU", i))
      gbrand <- ksl_vendor_short(ksl_or_empty(g$brand, ""))
      gpu_label <- if (nzchar(gbrand) && !identical(tolower(gbrand), tolower(gname))) {
        paste(gbrand, gname)
      } else {
        gname
      }
      components[[length(components) + 1L]] <- list(
        x = gx, y = gy, w = gpu_w, h = gpu_h, type = "gpu",
        label = gpu_label, idx = i,
        data = g,
        tooltip = paste0(gpu_label, " ", ksl_or_empty(g$pci)),
        children = ksl_gpu_block(gx, gy, gpu_w, gpu_h, i,
                                 ksl_or_num(g$temperature_c, NA_real_), fans = 3))
    }
    gpu_bottom <- mid_y + n_rows_gpu * (gpu_h + gpu_gap) - gpu_gap
  }

  nic_y <- if (n_gpu > 0) gpu_bottom + 20 else mid_y
  nic_bottom <- nic_y
  if (n_nics > 0) {
    nic_per_row <- max(1L, as.integer(floor((right_bound - cpu_start_x) / (nic_w + nic_gap))))
    n_nic_rows <- as.integer(ceiling(n_nics / nic_per_row))
    for (i in seq_len(n_nics)) {
      col <- (i - 1L) %% nic_per_row
      row <- (i - 1L) %/% nic_per_row
      nx <- cpu_start_x + col * (nic_w + nic_gap)
      ny <- nic_y + row * (nic_h + nic_gap)
      n <- inv$nics[[i]]
      components[[length(components) + 1L]] <- list(
        x = nx, y = ny, w = nic_w, h = nic_h, type = "nic",
        label = ksl_or_empty(n$name), idx = i,
        data = n,
        tooltip = ksl_nic_tooltip(n),
        children = ksl_nic_card(nx, ny, nic_w, nic_h, i, n))
    }
    nic_bottom <- nic_y + n_nic_rows * (nic_h + nic_gap) - nic_gap
  }

  psu_y <- nic_bottom + 25
  psu_w_max <- (right_bound - 15 - cpu_start_x - (n_psu - 1L) * 15) / max(n_psu, 1L)
  if (!is.finite(psu_w_max) || psu_w_max < 80) psu_w_max <- 80
  psu_w_max <- as.integer(psu_w_max)
  psu_total_w <- n_psu * psu_w_max + (n_psu - 1L) * 15
  psu_start_x <- cpu_start_x + (right_bound - 15 - cpu_start_x - psu_total_w) / 2
  for (i in seq_len(n_psu)) {
    p <- inv$psus[[i]]
    pw <- ksl_or_num(p$power_w, NA_real_)
    pv <- ksl_or_num(p$voltage_v, NA_real_)
    components[[length(components) + 1L]] <- list(
      x = psu_start_x + (i - 1L) * (psu_w_max + 15), y = psu_y, w = psu_w_max, h = psu_h,
      type = "psu", label = paste0("PSU", i), idx = i,
      data = p,
      tooltip = paste0("PSU", i, " ", if (is.finite(pw)) paste0(pw, "W") else ""),
      children = ksl_psu_block(psu_start_x + (i - 1L) * (psu_w_max + 15), psu_y,
                               psu_w_max, psu_h, i, pw, pv))
  }

  fan_top <- top_y
  fan_n <- max(n_fan, 1L)
  fan_bottom <- psu_y - 10
  fan_h <- if (fan_n > 0) (fan_bottom - fan_top - (fan_n - 1L) * fan_gap) / fan_n else 0
  if (fan_h < 20) fan_h <- 20
  for (i in seq_len(n_fan)) {
    f <- inv$fans[[i]]
    rpm <- ksl_or_num(f$rpm, NA_real_)
    fy <- fan_top + (i - 1L) * (fan_h + fan_gap)
    flabel <- ksl_or_empty(f$name, paste0("FAN", i))
    components[[length(components) + 1L]] <- list(
      x = fan_x, y = fy, w = fan_w, h = fan_h, type = "fan",
      label = flabel, idx = i,
      data = f,
      tooltip = paste0(flabel, " ", if (is.finite(rpm)) paste0(rpm, " RPM") else "N/A"),
      children = ksl_fan_item(fan_x, fy, fan_w, fan_h, i, rpm))
  }

  bottoms <- c(top_y + drive_bay_h, psu_y + psu_h + 10)
  if (n_cpu > 0) bottoms <- c(bottoms, max_cpu_y)
  if (n_gpu > 0) bottoms <- c(bottoms, gpu_bottom)
  if (n_nics > 0) bottoms <- c(bottoms, nic_bottom)
  H <- max(bottoms, ch_y + 400) + 40
  ch_h <- H - 110

  sys_info <- list(system = inv$system, u = u, power_total = pwr_total)

  base <- list(
    list(x = 0, y = 0, w = W, h = H, type = "chassis",
         label = "Chassis", idx = 0,
         data = sys_info,
         tooltip = paste(model_label, u, "U chassis"),
         children = ksl_rect(0, 0, W, H, rx = 0,
                             fill = "#0d1117", stroke = "none")),
    list(x = ch_x, y = ch_y, w = ch_w, h = ch_h, type = "chassis",
         label = model_label, idx = 0,
         data = sys_info,
         tooltip = paste(model_label, u, "U chassis"),
         children = ksl_rect(ch_x, ch_y, ch_w, ch_h, rx = 12,
                             fill = "#0d1117", stroke = brand,
                             stroke_width = 3, class = "ksl-topology-chassis")),
    list(x = W / 2 - 150, y = 18, w = 300, h = 40, type = "title",
         label = model_label, idx = 0,
         data = sys_info,
         tooltip = model_label,
         children = shiny::tagList(
           ksl_text(W / 2, 30, toupper(model_label), size = "15px",
                    fill = "#c9d1d9", weight = "bold"),
           ksl_text(W / 2, 48,
                    paste0("U", u, " · ", n_cpu, " CPU", if (n_cpu > 1L) "s" else "",
                           if (n_dimm > 0) paste0(" · ", n_dimm, " DIMM") else "",
                           if (n_gpu > 0) paste0(" · ", n_gpu, " GPU") else ""),
                    size = "9px", fill = "#8b949e")
         )),
    list(x = ch_x + 120, y = ch_y + 20, w = ch_w - 240, h = 20, type = "airflow",
         label = "Airflow", idx = 0,
         data = NULL,
         tooltip = "Front intake → rear exhaust",
         children = ksl_airflow(ch_x + 120, ch_y + 20, ch_w - 240))
  )

  components <- c(base, components)

  list(W = W, H = H, brand = brand, model = model_label, components = components,
       power_total = pwr_total)
}

ksl_server_svg <- function(layout) {
  if (is.null(layout) || is.null(layout$components)) {
    return(shiny::tags$svg())
  }
  comps <- lapply(seq_along(layout$components), function(i) {
    c <- layout$components[[i]]
    if (is.null(c) || is.null(c$children)) return(NULL)
    attrs <- list(
      class = paste("ksl-topo-component", c$type),
      `data-id` = as.character(i),
      `data-type` = ksl_or_empty(c$type, ""),
      `data-idx` = as.character(ksl_or_num(c$idx, 0)),
      `data-label` = ksl_or_empty(c$label, "")
    )
    children <- if (identical(c$type, "title")) c$children else {
      list(shiny::tags$title(as.character(c$tooltip)), c$children)
    }
    do.call(shiny::tags$g, c(attrs, children))
  })
  do.call(shiny::tags$svg,
          c(list(viewBox = paste("0 0", layout$W, layout$H),
                 width = "100%", height = "auto",
                 xmlns = "http://www.w3.org/2000/svg",
                 class = "ksl-topology-svg"),
            comps))
}

ksl_component_svg <- function(c) {
  if (is.null(c) || is.null(c$children)) {
    return(shiny::tags$svg())
  }
  margin <- 8
  x <- c$x - margin
  y <- c$y - margin
  w <- c$w + 2 * margin
  h <- c$h + 2 * margin
  shiny::tags$svg(viewBox = paste(x, y, w, h),
                  width = "100%", height = "100%",
                  preserveAspectRatio = "xMidYMid meet",
                  xmlns = "http://www.w3.org/2000/svg",
                  class = "ksl-topology-svg ksl-topology-zoom-svg",
                  c$children)
}

ksl_detail_airflow <- function() {
  ksl_section("Airflow", ksl_kv("Direction", "Front intake → rear exhaust"))
}

ksl_detail_chassis <- function(d) {
  sys <- if (is.null(d$system)) list() else d$system
  ksl_section("Chassis",
    ksl_kv("Manufacturer", ksl_or_dash(sys$manufacturer)),
    ksl_kv("Model", ksl_or_dash(sys$product_name)),
    ksl_kv("Serial", ksl_or_dash(sys$serial)),
    ksl_kv("Chassis", ksl_or_dash(sys$chassis)),
    ksl_kv("U height", ksl_or_dash(d$u)),
    ksl_kv("Power total", if (is.finite(d$power_total)) paste0(round(d$power_total), " W") else "--")
  )
}

ksl_detail_cpu <- function(d) {
  temp <- ksl_or_num(d$temperature_c, NA)
  util <- ksl_or_num(d$utilization_pct, NA)
  ksl_section("CPU",
    ksl_kv("Socket", ksl_or_dash(d$socket)),
    ksl_kv("Model", ksl_or_dash(d$model)),
    ksl_kv("Manufacturer", ksl_or_dash(d$manufacturer)),
    ksl_kv("Family", ksl_or_dash(d$family)),
    ksl_kv("Physical cores", ksl_or_dash(d$physical_cores)),
    ksl_kv("Threads", ksl_or_dash(d$threads)),
    ksl_kv("Max speed", if (is.finite(d$max_mhz)) paste0(d$max_mhz, " MHz") else "--"),
    ksl_kv("Current speed", if (is.finite(d$current_mhz)) paste0(d$current_mhz, " MHz") else "--"),
    ksl_kv("Temperature", if (is.finite(temp)) paste0(round(temp), "°C") else "--"),
    ksl_kv("Utilization", if (is.finite(util)) paste0(round(util), "%") else "--"),
    ksl_kv("Source", ksl_or_dash(d$source))
  )
}

ksl_detail_dimm <- function(d) {
  if (length(d) == 0) return(ksl_section("DIMMs", "No DIMMs"))
  rows <- lapply(seq_along(d), function(i) {
    m <- d[[i]]
    msize <- ksl_or_num(m$size, NA_real_)
    size <- if (isTRUE(m$populated) && is.finite(msize)) {
      paste0(round(msize / 1024, 1), " GB")
    } else if (is.na(m$populated)) {
      "unknown"
    } else {
      "empty"
    }
    ksl_kv(paste0("Slot ", ksl_or_dash(m$locator, i)),
           paste(size, ksl_or_dash(m$type), ksl_or_dash(m$manufacturer), ksl_or_dash(m$part_number)))
  })
  ksl_section("DIMMs", do.call(shiny::tagList, rows))
}

ksl_detail_drive <- function(d) {
  if (length(d) == 0) return(ksl_section("Drives", "No drives"))
  rows <- lapply(seq_along(d), function(i) {
    drv <- d[[i]]
    ksl_kv(paste0("Drive ", i),
           paste(ksl_or_dash(drv$name), ksl_or_dash(drv$model),
                 ksl_or_dash(drv$size), ksl_or_dash(drv$type),
                 ksl_or_dash(drv$state)))
  })
  ksl_section("Drives", do.call(shiny::tagList, rows))
}

ksl_detail_gpu <- function(d) {
  temp <- ksl_or_num(d$temperature_c, NA)
  util <- ksl_or_num(d$utilization_pct, NA)
  ksl_section("GPU",
    ksl_kv("Name", ksl_or_dash(d$name)),
    ksl_kv("Brand", ksl_or_dash(d$brand)),
    ksl_kv("PCI", ksl_or_dash(d$pci)),
    ksl_kv("UUID", ksl_or_dash(d$uuid)),
    ksl_kv("Temperature", if (is.finite(temp)) paste0(round(temp), "°C") else "--"),
    ksl_kv("Utilization", if (is.finite(util)) paste0(round(util), "%") else "--"),
    ksl_kv("Power", if (is.finite(d$power_w)) paste0(d$power_w, " W") else "--"),
    ksl_kv("Power limit", if (is.finite(d$power_limit_w)) paste0(d$power_limit_w, " W") else "--"),
    ksl_kv("Memory", if (is.finite(d$memory_total_mb)) paste0(round(d$memory_total_mb / 1024, 1), " GB") else "--")
  )
}

ksl_detail_nic <- function(d) {
  speed <- if (is.finite(d$speed)) {
    if (d$speed >= 1000) paste0(d$speed / 1000, " Gb/s") else paste0(d$speed, " Mb/s")
  } else "--"
  ksl_section("NIC",
    ksl_kv("Name", ksl_or_dash(d$name)),
    ksl_kv("MAC", ksl_or_dash(d$mac)),
    ksl_kv("Speed", speed),
    ksl_kv("Vendor", ksl_or_dash(d$vendor)),
    ksl_kv("Model", ksl_or_dash(d$model)),
    ksl_kv("Link state", ksl_or_dash(d$link_state)),
    ksl_kv("IPv4", ksl_or_dash(d$ipv4)),
    ksl_kv("Subnet", ksl_or_dash(d$subnet)),
    ksl_kv("Gateway", ksl_or_dash(d$gateway)),
    ksl_kv("MTU", ksl_or_dash(d$mtu)),
    ksl_kv("Is uplink", if (isTRUE(d$is_uplink)) "yes" else "no"),
    ksl_kv("Driver", ksl_or_dash(d$driver)),
    ksl_kv("Firmware", ksl_or_dash(d$firmware_version)),
    ksl_kv("Bus", ksl_or_dash(d$bus_info))
  )
}

ksl_detail_psu <- function(d) {
  ksl_section("PSU",
    ksl_kv("Index", ksl_or_dash(d$index)),
    ksl_kv("Current", if (is.finite(d$current_a)) paste0(d$current_a, " A") else "--"),
    ksl_kv("Voltage", if (is.finite(d$voltage_v)) paste0(d$voltage_v, " V") else "--"),
    ksl_kv("Power", if (is.finite(d$power_w)) paste0(d$power_w, " W") else "--"),
    ksl_kv("Source", ksl_or_dash(d$source))
  )
}

ksl_detail_fan <- function(d) {
  rpm <- ksl_or_num(d$rpm, NA)
  ksl_section("Fan",
    ksl_kv("Name", ksl_or_dash(d$name)),
    ksl_kv("RPM", if (is.finite(rpm)) paste0(round(rpm), " RPM") else "--"),
    ksl_kv("Source", ksl_or_dash(d$source))
  )
}

ksl_component_detail <- function(c) {
  if (is.null(c) || is.null(c$type)) {
    return(shiny::div(class = "ksl-empty", "No details for this component."))
  }
  d <- if (is.null(c$data)) list() else c$data
  switch(c$type,
         chassis = ksl_detail_chassis(d),
         title = ksl_detail_chassis(d),
         airflow = ksl_detail_airflow(),
         cpu = ksl_detail_cpu(d),
         dimm = ksl_detail_dimm(d),
         drive = ksl_detail_drive(d),
         gpu = ksl_detail_gpu(d),
         nic = ksl_detail_nic(d),
         psu = ksl_detail_psu(d),
         fan = ksl_detail_fan(d),
         shiny::div(class = "ksl-empty", "No details for this component."))
}

ksl_tab_topology <- function(node, telemetry = NULL) {
  has_data <- !is.null(node) && (!is.null(node$hardware) || !is.null(node$inventory) || !is.null(node$ssh$inventory))
  if (!has_data) {
    return(shiny::div(class = "ksl-empty",
                      shiny::strong("No hardware data for topology.")))
  }
  inv <- ksl_normalize_inventory(node)
  status_bar <- paste0(
    "CPU: ", length(inv$processors),
    " · DIMM: ", length(inv$memory),
    " · FAN: ", length(inv$fans),
    " · PSU: ", length(inv$psus),
    " · DRIVES: ", length(inv$drives),
    if (length(inv$gpus) > 0) paste0(" · GPU: ", length(inv$gpus)) else "",
    if (length(inv$nics) > 0) paste0(" · NIC: ", length(inv$nics)) else "")
  sources <- "SSH"
  if (!is.null(node$bmc) && length(node$bmc) > 0) sources <- paste(sources, "+ BMC")
  if (!is.null(node$racadm) && length(node$racadm) > 0) sources <- paste(sources, "+ RACADM")
  header <- shiny::div(class = "ksl-topology-header",
    shiny::strong(paste0(inv$system$manufacturer, " ", inv$system$product_name), class = "ksl-topology-title"),
    shiny::div(class = "ksl-topology-subtitle",
      paste0(inv$system$chassis, " · ", status_bar, " · Sources: ", sources)))
  shiny::div(class = "ksl-topology ksl-topology-fullscreen",
             header,
             shiny::div(class = "ksl-topology-canvas-wrap",
               shiny::div(class = "ksl-topology-canvas",
                          shiny::uiOutput("ksl_topology_main")),
               shiny::uiOutput("ksl_topo_callout")),
             shiny::tags$script(shiny::HTML("
               (function() {
                 if (window.__kslTopologyClickBound) return;
                 window.__kslTopologyClickBound = true;
                 document.addEventListener('click', function(e) {
                   var el = e.target.closest && e.target.closest('.ksl-topo-component');
                   if (!el) return;
                   var payload = {
                     id: el.getAttribute('data-id') || '',
                     type: el.getAttribute('data-type') || '',
                     idx: el.getAttribute('data-idx') || '',
                     label: el.getAttribute('data-label') || ''
                   };
                   if (window.Shiny) Shiny.setInputValue('ksl_topo_click', payload, {priority: 'event'});
                 });
               })();
             ")))
}

# ---------------------------------------------------------------------------
# Sensor dashboard tab
# ---------------------------------------------------------------------------

ksl_pct_color <- function(pct) {
  if (!is.finite(pct)) return("#6F7D90")
  # Continuous metrics use the selected temperature palette from the colour
  # scheme configuration.
  ksl_metric_color("temperature", pct)
}

ksl_gauge_svg <- function(value, max, label, unit = "") {
  color <- ksl_pct_color(value / max)
  value <- if (is.finite(value)) as.numeric(value) else 0
  max <- if (is.finite(max) && max > 0) as.numeric(max) else 1
  shiny::tags$svg(viewBox = "0 0 120 80", width = "100%", height = "auto",
                  preserveAspectRatio = "xMidYMid meet",
                  xmlns = "http://www.w3.org/2000/svg",
                  ksl_gauge(60, 38, 30, value, max, label, color, unit))
}

ksl_temp_bar <- function(value, max, label, status = NULL) {
  v <- ksl_or_num(value, NA)
  m <- if (is.finite(max) && max > 0) as.numeric(max) else 100
  pct <- if (is.finite(v)) max(0, min(v / m, 1)) else 0
  color <- ksl_pct_color(pct)
  v_str <- if (is.finite(v)) paste0(round(v), "°C") else "--"
  s <- if (!is.null(status) && nzchar(as.character(status))) paste0(" (", status, ")") else ""
  shiny::div(class = "ksl-temp",
    shiny::div(class = "ksl-temp-label", paste0(label, s, " — ", v_str)),
    shiny::div(class = "ksl-temp-track",
      shiny::div(class = "ksl-temp-fill", style = paste0("height:", round(pct * 100), "%; background-color:", color, ";"))),
    shiny::div(class = "ksl-temp-ticks",
      lapply(seq(0, 100, 25), function(i) shiny::div(class = "ksl-temp-tick", i))))
}

KSL_HW_TYPE_DEFAULTS <- c(
  CPU = "#0072B2", DIMM = "#9C36B5", GPU = "#009E73",
  NIC = "#56B4E9", FAN = "#3B82F6", PSU = "#F0E442",
  DRIVE = "#CC79A7", PCIe = "#E69F00"
)

KSL_HW_TYPE_COLOURS <- local({
  cfg <- KSL_CLUSTERS_CFG$colors$hardware_graph
  if (is.null(cfg) || !is.list(cfg) || length(cfg) == 0) return(KSL_HW_TYPE_DEFAULTS)
  res <- KSL_HW_TYPE_DEFAULTS
  for (nm in names(cfg)) {
    val <- cfg[[nm]]
    if (is.character(val) && length(val) > 0 && nzchar(as.character(val)[1]))
      res[[nm]] <- as.character(val)[1]
  }
  res
})

ksl_hardware_graph <- function(inv) {
  counts <- c(
    CPU = length(inv$processors),
    DIMM = length(inv$memory),
    GPU = length(inv$gpus),
    NIC = length(inv$nics),
    FAN = length(inv$fans),
    PSU = length(inv$psus),
    DRIVE = length(inv$drives),
    PCIe = length(inv$pcie)
  )
  counts <- counts[counts > 0]
  if (length(counts) == 0) return(shiny::div(class = "ksl-empty", "No hardware data"))
  mx <- max(counts, 1)
  shiny::div(class = "ksl-hw-graph",
    shiny::div(class = "ksl-hw-title", "Hardware summary"),
    lapply(names(counts), function(name) {
      n <- counts[[name]]
      pct <- n / mx
      color <- KSL_HW_TYPE_COLOURS[[name]]
      if (is.null(color)) color <- "var(--ksl-good)"
      shiny::div(class = "ksl-hw-row",
        shiny::div(class = "ksl-hw-label", name),
        shiny::div(class = "ksl-hw-bar-outer",
          shiny::div(class = "ksl-hw-bar",
                     style = sprintf("width:%.0f%%;background-color:%s;color:#0b1017;", pct * 100, color), n)))
    }))
}

ksl_tab_sensors <- function(node) {
  if (is.null(node)) return(shiny::div(class = "ksl-empty", "No node data"))
  inv <- ksl_normalize_inventory(node)
  bmc <- if (is.null(node$bmc)) list() else node$bmc

  # Fans (RPM gauges)
  fan_cards <- if (length(inv$fans) > 0) {
    fan_max <- max(20000, max(vapply(inv$fans, function(f) ksl_or_num(f$rpm, 0), numeric(1)), na.rm = TRUE))
    lapply(seq_along(inv$fans), function(i) {
      f <- inv$fans[[i]]
      name <- ksl_or_empty(f$name, paste0("FAN", i))
      rpm <- ksl_or_num(f$rpm, 0)
      status <- ksl_or_empty(f$status, "")
      shiny::div(class = "ksl-sensor-card",
        ksl_gauge_svg(rpm, fan_max, name, " RPM"),
        shiny::div(class = "ksl-sensor-status", toupper(status)))
    })
  } else {
    list(shiny::div(class = "ksl-empty", "No fan data"))
  }

  # Temperatures (thermometer bars)
  temp_cards <- if (length(bmc$temperatures) > 0) {
    tmax <- max(100, max(vapply(bmc$temperatures, function(t) ksl_or_num(t$value_c, ksl_or_num(t$value, 0)), numeric(1)), na.rm = TRUE))
    lapply(bmc$temperatures, function(t) {
      v <- ksl_or_num(t$value_c, ksl_or_num(t$value, 0))
      ksl_temp_bar(v, tmax, ksl_or_empty(t$name, "Temp"), ksl_or_empty(t$status, ""))
    })
  } else {
    list(shiny::div(class = "ksl-empty", "No temperature data"))
  }

  # Power (if present)
  power_card <- NULL
  if (is.finite(ksl_or_num(bmc$power_total, NA))) {
    p <- ksl_or_num(bmc$power_total, 0)
    power_card <- shiny::div(class = "ksl-sensor-card ksl-sensor-wide",
      shiny::div(class = "ksl-sensor-metric", "Total power"),
      shiny::div(class = "ksl-sensor-value", paste0(round(p), " W")))
  }

  shiny::div(class = "ksl-sensors",
    shiny::div(class = "ksl-sensor-section",
      shiny::div(class = "ksl-sensor-section-title", "Fans"),
      shiny::div(class = "ksl-sensor-grid", fan_cards)),
    if (length(temp_cards) > 0) shiny::div(class = "ksl-sensor-section",
      shiny::div(class = "ksl-sensor-section-title", "Temperatures"),
      shiny::div(class = "ksl-sensor-temps", temp_cards)) else NULL,
    if (!is.null(power_card)) power_card else NULL,
    ksl_hardware_graph(inv))
}
