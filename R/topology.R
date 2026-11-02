# =============================================================================
# topology.R — server-inventory SVG for the Topology tab
# Pure SVG + CSS. No echarts / no plotly.
# =============================================================================

cops_topology_or <- function(x, y = "") {
  if (is.null(x) || length(x) == 0) return(y)
  if (is.list(x)) {
    value <- x[["value", exact = TRUE]]
    if (is.null(value)) return(y)
    x <- value
  }
  if (length(x) == 0 || is.list(x) || is.na(x[[1L]])) return(y)
  trimws(as.character(x[[1L]]))
}

cops_topology_num <- function(x, default = 0) {
  if (is.null(x) || length(x) == 0L) return(default)
  # Current snapshots encode measured values as {value,status,unit}. Missing
  # measurements therefore arrive as a list whose value is JSON null. Treat
  # that shape as unavailable instead of coercing the wrapper list itself.
  if (is.list(x)) {
    value <- x[["value", exact = TRUE]]
    if (is.null(value)) return(default)
    x <- value
  }
  if (length(x) == 0L || is.list(x)) return(default)
  v <- suppressWarnings(as.numeric(x[[1L]]))
  if (length(v) == 0L || is.na(v) || !is.finite(v)) default else v
}

cops_brand_color <- function(manufacturer, model = "") {
  man <- tolower(cops_topology_or(manufacturer, ""))
  mod <- tolower(cops_topology_or(model, ""))
  if (grepl("dell", man) || grepl("poweredge", mod)) return("#007DB8")
  if (grepl("supermicro", man) || grepl("supermicro|ssg-", mod)) return("#00A651")
  if (grepl("nvidia", man) || grepl("dgx", mod))     return("#76B900")
  if (grepl("asustek|asus", man) || grepl("esc4000", mod)) return("#00539B")
  "var(--cops-topo-muted)"
}

cops_u_height <- function(model) {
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

cops_sdr_numeric <- function(raw, pattern, default = NA_real_) {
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

cops_sdr_health <- function(raw, pattern, default = "") {
  if (is.null(raw) || !nzchar(as.character(raw[1]))) return(default)
  lines <- strsplit(as.character(raw[1]), "\n", fixed = TRUE)[[1]]
  hits <- grep(pattern, lines, perl = TRUE, value = TRUE)
  if (length(hits) == 0) return(default)
  parts <- trimws(strsplit(hits[1], "\\|", perl = TRUE)[[1]])
  if (length(parts) < 3L || !nzchar(parts[3])) default else tolower(parts[3])
}

cops_psu_info <- function(sdr_raw, psu_raw = "") {
  psus <- list()
  for (i in 1:12) {
    # Dell/iDRAC exposes 1-based Current/Voltage sensors. NVIDIA DGX A100
    # exposes 0-based PWR_PSU/TEMP_PSU/STATUS_PSU sensors instead.
    # Some iDRAC variants prefix the sensors with "PSU" (e.g. "PSU Current 1").
    sensor_idx <- i - 1L
    cur <- cops_sdr_numeric(sdr_raw, paste0("^Current ", i, "\\s*\\|"))
    vol <- cops_sdr_numeric(sdr_raw, paste0("^Voltage ", i, "\\s*\\|"))
    psu_cur <- cops_sdr_numeric(sdr_raw, paste0("^PSU Current ", i, "\\s*\\|"))
    psu_vol <- cops_sdr_numeric(sdr_raw, paste0("^PSU Voltage ", i, "\\s*\\|"))
    if (!is.finite(cur) && is.finite(psu_cur)) cur <- psu_cur
    if (!is.finite(vol) && is.finite(psu_vol)) vol <- psu_vol
    pwr <- cops_sdr_numeric(sdr_raw, paste0("^PWR_PSU", sensor_idx, "\\s*\\|"))
    temp <- cops_sdr_numeric(sdr_raw, paste0("^TEMP_PSU", sensor_idx, "\\s*\\|"))
    if (!is.finite(pwr) && is.finite(cur) && is.finite(vol)) pwr <- cur * vol

    statuses <- c(
      cops_sdr_health(sdr_raw, paste0("^Current ", i, "\\s*\\|")),
      cops_sdr_health(sdr_raw, paste0("^Voltage ", i, "\\s*\\|")),
      cops_sdr_health(sdr_raw, paste0("^PSU Current ", i, "\\s*\\|")),
      cops_sdr_health(sdr_raw, paste0("^PSU Voltage ", i, "\\s*\\|")),
      cops_sdr_health(sdr_raw, paste0("^PWR_PSU", sensor_idx, "\\s*\\|")),
      cops_sdr_health(sdr_raw, paste0("^TEMP_PSU", sensor_idx, "\\s*\\|")),
      cops_sdr_health(sdr_raw, paste0("^STATUS_PSU", sensor_idx, "\\s*\\|")))
    present <- any(is.finite(c(cur, vol, pwr, temp))) || any(nzchar(statuses))
    if (!present) break
    health <- cops_psu_health(statuses)
    state <- if (identical(health, "critical")) "fault"
      else if (is.finite(pwr) && pwr > 0.1) "online"
      else if (is.finite(pwr)) "standby" else "unknown"
    psus[[i]] <- list(
      current_a = cur, voltage_v = vol, power_w = pwr,
      temperature_c = temp, health = health, state = state, present = TRUE)
  }
  # Some platforms (e.g. Supermicro storage heads) expose no numeric PSU
  # sensors; `sdr type "power supply"` still reports PS1/PS2 presence and
  # health as discrete entries collected separately by the exporter.
  if (length(psus) == 0L && nzchar(cops_or_empty(psu_raw))) {
    lines <- strsplit(as.character(psu_raw[1]), "\n", fixed = TRUE)[[1]]
    hits <- grep("(?i)^\\s*(?:PS|PSU|Power Supply)[A-Z0-9]*\\s*Status\\s*\\|", lines,
                 perl = TRUE, value = TRUE)
    for (h in hits) {
      parts <- trimws(strsplit(h, "\\|", perl = TRUE)[[1]])
      if (length(parts) < 4L) next
      health_word <- tolower(parts[3])
      reading <- tolower(if (length(parts) >= 5L) parts[5] else parts[4])
      health <- cops_psu_health(health_word)
      psus[[length(psus) + 1L]] <- list(
        current_a = NA_real_, voltage_v = NA_real_, power_w = NA_real_,
        temperature_c = NA_real_, health = health,
        state = if (grepl("presence detected|fully redundant|enabled", reading))
          "online" else if (grepl("not present|absent|failed|lost", reading))
          "fault" else "unknown",
        present = grepl("presence detected|fully redundant|enabled", reading))
    }
  }
  if (length(psus) == 0) psus <- list(list(
    current_a = NA_real_, voltage_v = NA_real_, power_w = NA_real_,
    temperature_c = NA_real_, health = "unknown", state = "unknown",
    present = NA))
  psus
}

cops_fan_groups <- function(fans) {
  if (is.null(fans) || length(fans) == 0) return(NULL)
  groups <- list()
  extra <- 0L
  for (f in fans) {
    nm <- cops_topology_or(f$name, "")
    v <- suppressWarnings(as.numeric(cops_topology_or(f$rpm, NA)))
    m <- regmatches(nm, regexec("Fan([0-9]+)([A-Z])", nm, perl = TRUE))[[1]]
    if (length(m) >= 3) {
      idx <- as.integer(m[2])
      side <- m[3]
    } else {
      # Supermicro-style names: FAN1, FAN2, ... or lettered rotors FANA/FANB.
      up <- toupper(nm)
      m2 <- regmatches(up, regexec("FAN[^0-9A-Z]*([0-9]+)", up, perl = TRUE))[[1]]
      if (length(m2) >= 2) {
        idx <- as.integer(m2[2])
        side <- "A"
      } else {
        m3 <- regmatches(up, regexec("FAN[^0-9A-Z]*([A-Z])", up, perl = TRUE))[[1]]
        if (length(m3) >= 2) {
          idx <- 100L + match(m3[2], LETTERS)
        } else {
          idx <- 200L + (extra <- extra + 1L)
        }
        side <- "A"
      }
    }
    if (is.na(idx)) next
    key <- as.character(idx)
    if (is.null(groups[[key]])) groups[[key]] <- list(idx = idx, a = NA_real_, b = NA_real_, name = "")
    if (side == "A") {
      groups[[key]]$a <- v
      if (!nzchar(groups[[key]]$name)) groups[[key]]$name <- nm
    }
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

cops_temp_color <- function(c) {
  if (!is.finite(c)) return("var(--cops-topo-muted)")
  if (c >= 85) "var(--cops-bad)" else if (c >= 70) "var(--cops-warn)" else "var(--cops-good)"
}

cops_fan_color <- function(rpm) {
  if (!is.finite(rpm)) return("var(--cops-topo-muted)")
  if (rpm >= 14000) "var(--cops-bad)" else if (rpm >= 10000) "var(--cops-warn)" else "var(--cops-info)"
}

cops_mem_color <- function(gb) {
  if (!is.finite(gb)) return("var(--cops-topo-muted)")
  if (gb >= 900) "var(--cops-warn)" else "var(--cops-info)"
}

cops_cpu_util_color <- function(pct) {
  if (!is.finite(pct)) return("var(--cops-topo-muted)")
  if (pct >= 90) "var(--cops-bad)" else if (pct >= 50) "var(--cops-warn)" else "var(--cops-good)"
}

# ---------------------------------------------------------------------------
# Value extractors for live data
# ---------------------------------------------------------------------------

cops_first_cpu_temp <- function(bmc) {
  if (!is.null(bmc$cpu_temp_max_c)) {
    v <- cops_topology_num(bmc$cpu_temp_max_c, NA_real_)
    if (is.finite(v)) return(v)
  }
  if (!is.null(bmc$sdr) && !is.null(bmc$sdr$raw)) {
    v <- cops_sdr_numeric(bmc$sdr$raw, "^Temp\\s*\\|", NA_real_)
    if (is.finite(v)) return(v)
  }
  if (is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    v <- cops_topology_num(bmc$temperatures[[1]]$value_c, NA_real_)
    if (is.finite(v)) return(v)
  }
  NA_real_
}

cops_get_cpu_temps <- function(bmc, n_cpu) {
  vals <- numeric()
  if (!is.null(bmc$cpu_temp_max_c)) {
    v <- cops_topology_num(bmc$cpu_temp_max_c, NA_real_)
    if (is.finite(v)) vals <- c(vals, v)
  }
  if (length(vals) < n_cpu && is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    t <- suppressWarnings(as.numeric(sapply(bmc$temperatures, function(x) cops_topology_num(x$value_c, NA_real_))))
    t <- t[is.finite(t)]
    vals <- c(vals, t)
  }
  vals <- vals[seq_len(min(n_cpu, length(vals)))]
  if (length(vals) < n_cpu) {
    vals <- c(vals, rep(cops_first_cpu_temp(bmc), n_cpu - length(vals)))
  }
  vals
}

cops_get_power <- function(bmc) {
  if (!is.null(bmc$power_w)) {
    v <- cops_topology_num(bmc$power_w, NA_real_)
    if (is.finite(v)) return(v)
  }
  if (!is.null(bmc$sdr) && !is.null(bmc$sdr$raw)) {
    raw <- as.character(bmc$sdr$raw)[1]
    patterns <- c(
      "^PWR_SYSTEM\\s*\\|",
      "^Pwr Consumption\\s*\\|",
      "^(?:Power Consumption|System Power|Total Power|System Level)\\s*\\|"
    )
    for (pattern in patterns) {
      v <- cops_sdr_numeric(raw, pattern, NA_real_)
      if (is.finite(v)) return(v)
    }
  }
  NA_real_
}

cops_get_mem_gb <- function(node) {
  mb <- NA_real_
  if (!is.null(node$slurm$memory_real_mb)) mb <- cops_topology_num(node$slurm$memory_real_mb, NA_real_)
  if (is.na(mb) && !is.null(node$slurm$memory_mb)) mb <- cops_topology_num(node$slurm$memory_mb, NA_real_)
  if (is.na(mb) && !is.null(node$hardware$memory_total_mb)) mb <- cops_topology_num(node$hardware$memory_total_mb, NA_real_)
  if (is.na(mb) && !is.null(node$slurm$memory_total)) mb <- cops_topology_num(node$slurm$memory_total, NA_real_)
  if (length(mb) && is.finite(mb)) round(mb / 1024, 1) else NA_real_
}

cops_get_gpu_temps <- function(gp, n) {
  if (n <= 0) return(numeric())
  devs <- if (is.list(gp$devices)) gp$devices else list()
  vals <- suppressWarnings(as.numeric(sapply(devs, function(d) cops_topology_num(d$temperature_c, NA_real_))))
  vals <- vals[is.finite(vals)]
  if (length(vals) < n) vals <- c(vals, rep(NA_real_, n - length(vals)))
  vals[1:n]
}

cops_get_temp_values <- function(bmc) {
  if (is.list(bmc$temperatures) && length(bmc$temperatures) > 0) {
    v <- suppressWarnings(as.numeric(sapply(bmc$temperatures, function(t) cops_topology_num(t$value_c, NA_real_))))
    v <- v[is.finite(v)]
    return(v)
  }
  numeric()
}

# ---------------------------------------------------------------------------
# SVG primitives
# ---------------------------------------------------------------------------

cops_svg_truncate <- function(label, max_chars = 24) {
  if (is.null(label) || !nzchar(label)) return("")
  label <- as.character(label)[1]
  if (nchar(label) <= max_chars) return(label)
  paste0(substr(label, 1, max_chars - 1), "\u2026")
}

cops_text <- function(x, y, label, size = "10px", fill = "var(--cops-text)",
                     anchor = "middle", weight = "normal", class = NULL,
                     max_width = NULL) {
  label <- as.character(label)[1]
  text_length <- NULL
  if (nzchar(label) && !is.null(max_width)) {
    # Estimate avg char width in px from font-size string.
    px <- suppressWarnings(as.numeric(gsub("[^0-9.\\-]", "", size)))
    if (!is.na(px) && px > 0) {
      max_chars <- max(2, floor(as.numeric(max_width) / (px * 0.55)))
      label <- cops_svg_truncate(label, max_chars)
      # If a short (possibly truncated) label still looks too wide, scale it to fit.
      est_width <- nchar(label) * px * 0.55
      if (est_width > as.numeric(max_width) && nchar(label) <= 8) {
        text_length <- as.numeric(max_width)
      }
    }
  }
  if (!nzchar(label)) return(NULL)
  args <- list(x = x, y = y, fill = fill, "font-size" = size,
               "font-weight" = weight, "text-anchor" = anchor,
               "dominant-baseline" = "middle", "font-family" = "sans-serif",
               label)
  if (!is.null(class)) args <- c(list(class = class), args)
  if (!is.null(text_length)) {
    args <- c(args, list("textLength" = sprintf("%.1fpx", text_length),
                         "lengthAdjust" = "spacingAndGlyphs"))
  }
  do.call(shiny::tags$text, args)
}

cops_rect <- function(x, y, w, h, rx = 4, fill = "var(--cops-bg-3)", stroke = "var(--cops-border)",
                     stroke_width = 1, class = "") {
  shiny::tags$rect(x = x, y = y, width = w, height = h, rx = rx,
                   fill = fill, stroke = stroke, "stroke-width" = stroke_width,
                   class = class)
}

cops_arc_path <- function(cx, cy, r, start_deg, end_deg, large = 0, sweep = 1) {
  to_rad <- function(d) d * pi / 180
  x1 <- cx + r * cos(to_rad(start_deg))
  y1 <- cy - r * sin(to_rad(start_deg))
  x2 <- cx + r * cos(to_rad(end_deg))
  y2 <- cy - r * sin(to_rad(end_deg))
  sprintf("M %.2f %.2f A %.2f %.2f 0 %d %d %.2f %.2f", x1, y1, r, r, large, sweep, x2, y2)
}

cops_gauge <- function(cx, cy, r, value, max, label, color, unit = "") {
  pct <- if (is.finite(max) && max > 0 && is.finite(value)) max(0, min(value / max, 1)) else 0
  v <- if (is.finite(value)) round(value) else NA
  v_str <- if (is.finite(v)) as.character(v) else "--"
  if (nzchar(unit) && is.finite(v)) v_str <- paste0(v_str, unit)

  bg <- cops_arc_path(cx, cy, r, 180, 0, 0, 1)

  val_angle <- 180 - pct * 180
  val_arc <- cops_arc_path(cx, cy, r, 180, val_angle, 0, 1)

  ang <- (180 - pct * 180) * pi / 180
  nx <- cx + (r - 5) * cos(ang)
  ny <- cy - (r - 5) * sin(ang)

  if (!is.finite(pct)) color <- "var(--cops-text-mute)"

  shiny::tags$g(class = "cops-topo-gauge",
    shiny::tags$path(d = bg, fill = "none", stroke = "var(--cops-bg-4)",
                     "stroke-width" = 14, "stroke-linecap" = "butt"),
    if (pct > 0) shiny::tags$path(d = val_arc, fill = "none", stroke = color,
                                  "stroke-width" = 8, "stroke-linecap" = "round") else NULL,
    if (pct >= 0) shiny::tags$line(x1 = cx, y1 = cy, x2 = nx, y2 = ny,
                                   stroke = color, "stroke-width" = 2.5,
                                   "stroke-linecap" = "round") else NULL,
    shiny::tags$circle(cx = cx, cy = cy, r = 4, fill = color),
    cops_text(cx, cy + r * 0.25, v_str, size = "17px", fill = color,
             weight = "bold", class = "cops-topo-value", max_width = 2 * r - 10),
    cops_text(cx, cy - r - 16, label, size = "10px", fill = "var(--cops-text-mute)",
             class = "cops-topo-gauge-label", max_width = 2 * r - 10)
  )
}

# ---------------------------------------------------------------------------
# Component blocks
# ---------------------------------------------------------------------------

cops_cpu_block_dims <- function(cores) {
  if (!is.finite(cores) || cores <= 0) cores <- 8
  cols <- if (cores <= 8) 4L else if (cores <= 24) 6L else 8L
  rows <- as.integer(ceiling(cores / cols))
  cell <- 18
  gap <- 2
  w <- 20 + cols * (cell + gap) - gap
  h <- 50 + rows * (cell + gap) - gap
  list(w = w, h = h, cols = cols, rows = rows)
}

cops_cpu_core_grid <- function(x, y, w, h, cores, util_pct, temp_c) {
  if (!is.finite(cores) || cores <= 0) return(NULL)
  dims <- cops_cpu_block_dims(cores)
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

  fill <- cops_bar_color(util_pct / 100)
  stroke <- cops_temp_color(temp_c)
  children <- list()

  for (i in seq_len(min(cores, cols * rows))) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    cx <- sx + c * (cell + gap)
    cy <- sy + r * (cell + gap)
    children[[length(children) + 1L]] <- shiny::tags$rect(
      x = cx, y = cy, width = cell, height = cell, rx = 1,
      fill = fill, stroke = stroke, "stroke-width" = 0.5,
      class = "cops-topo-cpu-core")
  }
  do.call(shiny::tags$g, c(list(class = "cops-topo-cpu-grid"), children))
}

cops_cpu_heatmap_g <- function(cores, x, y, w, h, mode = "cpu") {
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
        tryCatch(cops_bar_color(c$usage_pct / 100), error = function(e) "var(--cops-good)")
      } else "var(--cops-net-border)"
    } else "var(--cops-net-surface)"
    stroke <- if (isTRUE(c$online)) "var(--cops-net-text-dim)" else "var(--cops-bad)"
    text_col <- if (isTRUE(c$online) && is.finite(c$usage_pct) && c$usage_pct > 60) "var(--cops-text-invert)" else "var(--cops-contrast)"

    logical_ids <- if (length(c$logical_ids) > 0) paste(c$logical_ids, collapse = ", ") else "none"
    tooltip <- sprintf("Physical Core %s\nLogical CPUs: %s\nUsage: %s\nFreq: %s\nOnline: %s",
                       cops_or_dash(c$core_id, "?"),
                       logical_ids,
                       if (is.finite(c$usage_pct)) paste0(round(c$usage_pct), "%") else "Unknown",
                       if (is.finite(c$freq_mhz)) paste0(round(c$freq_mhz), " MHz") else "Unknown",
                       if (isTRUE(c$online)) "Yes" else "No")

    children[[length(children) + 1L]] <- shiny::tags$g(class = "cops-topo-heat-cell",
      shiny::tags$title(tooltip),
      cops_rect(cx, cy, cell, cell, rx = 3, fill = fill, stroke = stroke, stroke_width = 1),
      if (cell >= 14 && is.finite(c$usage_pct)) cops_text(cx + cell / 2, cy + cell / 2 + 3, paste0(round(c$usage_pct), "%"), size = sprintf("%dpx", max(7, round(cell * 0.25))), fill = text_col, weight = "bold", max_width = cell - 2) else NULL
    )
  }

  do.call(shiny::tags$g, c(list(class = "cops-cpu-heatmap",
                                transform = sprintf("translate(%s, %s)", x, y)), children))
}

cops_cpu_block <- function(x, y, w, h, idx, temp, util_pct, model, cores, pkg = NULL) {
  color <- cops_temp_color(temp)
  util_color <- cops_bar_color(util_pct / 100)
  temp_str <- if (is.finite(temp)) paste0(round(temp), "°C") else "--"
  util_str <- if (is.finite(util_pct)) paste0(round(util_pct), "%") else "--"
  model_str <- cops_cpu_clean_model(cops_topology_or(model, ""))
  model_freq <- cops_cpu_model_freq(cops_topology_or(model, ""))
  header_h <- 22
  header_y <- y + header_h / 2
  heat_h <- h - header_h - 12

  heat <- if (!is.null(pkg) && length(pkg$cores) > 0) {
    cops_cpu_heatmap_g(pkg$cores, 0, header_h + 2, w, heat_h)
  } else {
    cops_cpu_core_grid(0, header_h + 2, w, heat_h, cores, util_pct, temp)
  }

  children <- list(
    cops_rect(x, y, w, h, rx = 6, fill = "var(--cops-topo-surface)", stroke = color,
             stroke_width = 2, class = "cops-topology-chassis"),
    cops_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "var(--cops-topo-inset)",
             stroke = "none"),
    cops_text(x + 8, header_y, util_str, size = "9px", fill = util_color,
             anchor = "start", weight = "bold", max_width = w / 3 - 4),
    cops_text(x + w - 8, header_y, temp_str, size = "9px", fill = color,
             anchor = "end", max_width = w / 3 - 4),
    cops_text(x + w / 2, header_y, paste0("CPU", idx), size = "11px",
             fill = "var(--cops-contrast)", weight = "bold"),
    if (nzchar(model_str)) cops_text(x + w / 2, y + h - 20, model_str,
                                    size = "8px", fill = "var(--cops-topo-text)",
                                    weight = "bold", max_width = w - 8) else NULL,
    if (nzchar(model_str)) cops_text(x + w / 2, y + h - 8,
             paste0("CPU", idx, if (is.na(model_freq)) "" else paste0(" · ", model_freq)),
             size = "8px", fill = "var(--cops-topo-text-dim)",
             max_width = w - 8) else NULL,
    shiny::tags$g(transform = sprintf("translate(%s, %s)", x, y), heat)
  )
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

cops_find_cpu_pkg <- function(telemetry, socket_idx) {
  if (is.null(telemetry) || is.null(telemetry$cpu) || is.null(telemetry$cpu$packages)) return(NULL)
  pkgs <- telemetry$cpu$packages
  for (p in pkgs) {
    if (isTRUE(p$package_id == socket_idx - 1L)) return(p)
  }
  if (socket_idx <= length(pkgs)) return(pkgs[[socket_idx]])
  NULL
}

cops_dimm_bank <- function(x, y, w, h, count, temp = NA_real_) {
  if (count <= 0) return(NULL)
  cols <- if (count <= 8) 2L else if (count <= 16) 4L else 8L
  rows <- as.integer(ceiling(count / cols))
  pad <- 8
  slot_w <- (w - 2 * pad) / cols - 2
  slot_h <- (h - 2 * pad - 20) / rows - 2

  children <- list(
    cops_rect(x, y, w, h, rx = 6, fill = "var(--cops-topo-surface)", stroke = "var(--cops-topo-border)",
             stroke_width = 1, class = "cops-topology-chassis"),
    cops_text(x + w / 2, y + h - 8, paste0("DIMMs (", count, ")"),
             size = "9px", fill = "var(--cops-topo-text-dim)")
  )
  if (is.finite(temp)) {
    children[[length(children) + 1L]] <- cops_text(
      x + w / 2, y + h - 20, paste0(round(temp), "°C"),
      size = "8px", fill = cops_temp_color(temp))
  }

  sx <- x + pad + (w - 2 * pad - cols * (slot_w + 2) + 2) / 2
  sy <- y + pad
  for (i in seq_len(count)) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    children[[length(children) + 1L]] <- shiny::tags$rect(
      x = sx + c * (slot_w + 2), y = sy + r * (slot_h + 2),
      width = slot_w, height = slot_h, rx = 1,
      fill = "var(--cops-topo-muted)", stroke = "var(--cops-topo-border)", "stroke-width" = 1)
  }
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

cops_gpu_block <- function(x, y, w, h, idx, temp, fans = 3) {
  color <- cops_temp_color(temp)
  val <- if (is.finite(temp)) round(temp) else NA
  val_str <- if (is.finite(val)) paste0(val, "°C") else "--"
  header_h <- 18
  header_y <- y + header_h / 2
  ix <- x + w / 2
  children <- list(
    cops_rect(x, y, w, h, rx = 6, fill = "var(--cops-topo-surface)", stroke = color,
             stroke_width = 1.5, class = "cops-topology-chassis"),
    cops_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "var(--cops-topo-inset)",
             stroke = "none"),
    cops_text(x + 8, header_y, paste0("GPU", idx), size = "10px",
             fill = "var(--cops-contrast)", weight = "bold", anchor = "start",
             max_width = w / 2 - 8),
    cops_text(x + w - 8, header_y, val_str, size = "9px", fill = color,
             anchor = "end", max_width = w / 2 - 8)
  )
  fan_y <- y + header_h + 12
  fan_space <- (w - 20) / max(fans, 1)
  fr <- min(8, fan_space / 2 - 4)
  for (i in seq_len(fans)) {
    cx <- x + 10 + (i - 1) * fan_space + fan_space / 2
    cy <- fan_y
    children[[length(children) + 1L]] <- shiny::tags$circle(
      cx = cx, cy = cy, r = fr, fill = "var(--cops-topo-border)", stroke = "var(--cops-topo-text-dim)",
      "stroke-width" = 1)
    children[[length(children) + 1L]] <- shiny::tags$line(
      x1 = cx - fr, y1 = cy, x2 = cx + fr, y2 = cy,
      stroke = "var(--cops-topo-inset)", "stroke-width" = 1)
    children[[length(children) + 1L]] <- shiny::tags$line(
      x1 = cx, y1 = cy - fr, x2 = cx, y2 = cy + fr,
      stroke = "var(--cops-topo-inset)", "stroke-width" = 1)
  }
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

cops_fan_item <- function(x, y, w, h, idx, rpm) {
  color <- cops_fan_color(rpm)
  val <- if (is.finite(rpm)) round(rpm) else NA
  val_str <- if (is.finite(val)) paste0("FAN", idx, " ", val, " RPM") else paste0("FAN", idx, " N/A")
  val_str <- cops_svg_truncate(val_str, max(8, floor(w / 6)))
  header_h <- 14
  r <- min((h - header_h - 16) / 2, w / 2 - 8, 14)
  pct <- if (is.finite(rpm)) min(rpm / 16000, 1) else 0
  bar_w <- (w - 16) * pct
  ix <- x + w / 2
  children <- list(
    cops_rect(x, y, w, h, rx = 4, fill = "var(--cops-topo-surface)", stroke = "var(--cops-topo-border)",
             stroke_width = 1, class = "cops-topology-chassis"),
    cops_text(ix, y + header_h / 2, val_str, size = "7px", fill = color,
             class = "cops-topo-label", max_width = w - 6),
    if (r > 0) shiny::tags$circle(cx = ix, cy = y + header_h + 6 + r, r = r, fill = color,
                                  stroke = "var(--cops-topo-text-dim)", "stroke-width" = 1) else NULL,
    if (r > 0) shiny::tags$line(
      x1 = ix - r + 2, y1 = y + header_h + 6 + r, x2 = ix + r - 2, y2 = y + header_h + 6 + r,
      stroke = "var(--cops-topo-inset)", "stroke-width" = 2) else NULL,
    if (r > 0) shiny::tags$line(
      x1 = ix, y1 = y + header_h + 6 + 2, x2 = ix, y2 = y + header_h + 6 + 2 * r - 2,
      stroke = "var(--cops-topo-inset)", "stroke-width" = 2) else NULL,
    shiny::tags$rect(x = x + 8, y = y + h - 8, width = w - 16, height = 4,
                     rx = 2, fill = "var(--cops-topo-border)"),
    if (bar_w > 0.5) shiny::tags$rect(x = x + 8, y = y + h - 8, width = bar_w,
                                      height = 4, rx = 2, fill = color) else NULL
  )
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

cops_psu_block <- function(x, y, w, h, idx, power_w, voltage_v,
                           current_a = NA_real_, temperature_c = NA_real_,
                           health = "unknown") {
  active <- is.finite(power_w) && power_w > 0.1
  health_key <- tolower(cops_topology_or(health, "unknown"))
  critical <- grepl("critical|fail|fault|^cr$|non-recoverable", health_key)
  warning <- grepl("warn|degrad|^nc$", health_key)
  color <- if (critical) "var(--cops-bad)"
    else if (warning) "var(--cops-warn)"
    else if (active) "var(--cops-good)" else "var(--cops-topo-muted)"
  v <- if (is.finite(voltage_v)) round(voltage_v, 1) else NA
  a <- if (is.finite(current_a)) round(current_a, 2) else NA
  t <- if (is.finite(temperature_c)) round(temperature_c) else NA
  primary <- if (is.finite(power_w)) sprintf("%.0fW", power_w)
    else if (is.finite(v)) sprintf("%.1fV", v) else "--"
  secondary <- if (is.finite(t)) sprintf("%dC", as.integer(t))
    else if (is.finite(v) && is.finite(a)) sprintf("%.0fV %.1fA", v, a)
    else if (is.finite(a)) sprintf("%.2fA", a)
    else if (health_key != "unknown") toupper(health_key) else "--"
  pct <- if (is.finite(power_w)) min(power_w / 1500, 1) else 0
  bar_w <- (w - 20) * pct
  ix <- x + w / 2
  header_h <- 18
  lcd_y <- y + header_h + 4
  lcd_h <- h - header_h - 10
  bolt_y <- y + header_h + (h - header_h) / 2
  bolt <- paste0("M", ix - 4, ",", bolt_y - 10,
                 " L", ix + 4, ",", bolt_y,
                 " L", ix,     ",", bolt_y,
                 " L", ix + 5, ",", bolt_y + 12,
                 " L", ix - 3, ",", bolt_y + 4,
                 " L", ix + 2, ",", bolt_y + 4, " Z")
  children <- list(
    cops_rect(x, y, w, h, rx = 6, fill = "var(--cops-topo-surface)", stroke = color,
             stroke_width = 1.5, class = "cops-topology-chassis"),
    cops_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "var(--cops-topo-inset)",
             stroke = "none"),
    cops_text(ix, y + header_h / 2, paste0("PSU", idx), size = "10px",
             fill = "var(--cops-topo-text)", weight = "bold", class = "cops-topo-label",
             max_width = w - 8),
    cops_rect(x + 4, lcd_y, w - 8, lcd_h, rx = 3, fill = "#0a0f14",
             stroke = "var(--cops-topo-border)", class = "cops-psu-lcd"),
    shiny::tags$path(d = bolt, fill = color),
    cops_text(x + 12, y + h - 26, primary, size = "12px", fill = "#39ff41",
             weight = "bold", class = "cops-psu-digital", anchor = "start"),
    cops_text(x + 12, y + h - 12, secondary, size = "12px", fill = "#39ff41",
             weight = "bold", class = "cops-psu-digital", anchor = "start"),
    shiny::tags$rect(x = x + 10, y = y + h - 6, width = w - 20, height = 5,
                     rx = 2, fill = "var(--cops-topo-border)"),
    if (bar_w > 0.5) shiny::tags$rect(x = x + 10, y = y + h - 6, width = bar_w,
                                      height = 5, rx = 2, fill = color) else NULL
  )
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

cops_drive_bay <- function(x, y, w, h, count) {
  if (count <= 0) return(NULL)
  cols <- if (count <= 4) 1L else 2L
  rows <- as.integer(ceiling(count / cols))
  pad <- 8
  header_h <- 18
  dw <- (w - 2 * pad) / cols - 4
  dh <- (h - 2 * pad - header_h - 6) / rows - 4
  if (dh < 8) dh <- 8

  children <- list(
    cops_rect(x, y, w, h, rx = 6, fill = "var(--cops-topo-surface)", stroke = "var(--cops-topo-border)",
             stroke_width = 1, class = "cops-topology-chassis"),
    cops_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "var(--cops-topo-inset)",
             stroke = "none"),
    cops_text(x + w / 2, y + header_h / 2, paste0("DRIVES (", count, ")"),
             size = "9px", fill = "var(--cops-topo-text-dim)",
             max_width = w - 8)
  )
  sx <- x + pad + (w - 2 * pad - cols * (dw + 4) + 4) / 2
  sy <- y + header_h + 3
  for (i in seq_len(count)) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    cx <- sx + c * (dw + 4)
    cy <- sy + r * (dh + 4)
    children <- c(children, list(
      cops_rect(cx, cy, dw, dh, rx = 2, fill = "var(--cops-topo-border)", stroke = "var(--cops-topo-text-dim)",
               stroke_width = 1),
      cops_text(cx + dw / 2, cy + dh / 2, as.character(i), size = "8px",
               fill = "var(--cops-topo-text)",
               max_width = dw - 4)
    ))
  }
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

cops_airflow <- function(x, y, w) {
  x2 <- x + w
  children <- list(
    shiny::tags$line(x1 = x, y1 = y, x2 = x2, y2 = y,
                     stroke = "var(--cops-info)", "stroke-width" = 2,
                     "stroke-linecap" = "round"),
    shiny::tags$path(d = sprintf("M %s %s L %s %s L %s %s Z", x2, y - 5, x2 + 8, y, x2, y + 5),
                     fill = "var(--cops-info)", stroke = "none"),
    cops_text(x + w / 2, y - 10, "Airflow", size = "9px", fill = "var(--cops-info)",
             weight = "bold", max_width = w - 8),
    cops_text(x + 6, y + 12, "FRONT / INTAKE", size = "7px", fill = "var(--cops-topo-text-dim)",
             anchor = "start", max_width = w / 2 - 10),
    cops_text(x2 - 6, y + 12, "REAR / EXHAUST", size = "7px", fill = "var(--cops-topo-text-dim)",
             anchor = "end", max_width = w / 2 - 10)
  )
  do.call(shiny::tags$g, c(list(class = "cops-topo-airflow"), children))
}

# ---------------------------------------------------------------------------
# Counts / layout
# ---------------------------------------------------------------------------

cops_server_counts <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  os <- if (is.null(node$os)) list() else node$os
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  m <- tolower(cops_topology_or(hw$model, ""))

  gpus <- 0L
  gpu_total <- cops_topology_num(sl$gpu_total, 0)
  if (gpu_total > 0) gpus <- as.integer(gpu_total)
  gpu_count <- cops_topology_num(gp$count, 0)
  if (gpus == 0L && gpu_count > 0) gpus <- as.integer(gpu_count)

  fan_groups <- cops_fan_groups(bmc$fans)
  n_fans <- if (!is.null(fan_groups)) length(fan_groups) else 6L

  sdr_raw <- if (is.null(bmc$sdr)) "" else bmc$sdr$raw
  psu_raw <- if (is.null(bmc$psu)) "" else cops_or_empty(bmc$psu$raw)
  psu_info <- cops_psu_info_typed(
    units = if (is.list(bmc$psu)) bmc$psu$units else NULL,
    sensors = if (is.list(bmc$sdr)) bmc$sdr$sensors else NULL,
    fru_devices = if (is.list(bmc$fru)) bmc$fru$devices else NULL)
  if (!length(psu_info)) psu_info <- cops_psu_info(sdr_raw, psu_raw)
  n_psu <- length(psu_info)

  # Fallback to model defaults when SDR has no live PSU data — including when
  # the discrete PSU-status scan found a genuinely present supply.
  if (n_psu == 1L && !isTRUE(psu_info[[1L]]$present) &&
      is.na(psu_info[[1L]]$current_a) &&
      is.na(psu_info[[1L]]$voltage_v) && is.na(psu_info[[1L]]$power_w)) {
    n_psu <- if (grepl("xe9680|dgxa100|dgx", m)) 6L
             else if (grepl("esc4000", m)) 4L
             else if (grepl("r430|r440|r450|r550|r650|r660|r760|r730|r740|r740xd|r750|r7525", m)) 2L
             else 1L
  }

  sockets <- 1L
  cpu_sockets <- cops_topology_num(hw$cpu_sockets, 0)
  if (cpu_sockets > 0) {
    sockets <- as.integer(cpu_sockets)
  } else if (nzchar(m)) {
    if (grepl("r730|r740|r740xd|r750|r760|r760xs|r760xa|r7525", m)) sockets <- 2L
    else if (grepl("r650|r660|r660xs", m)) sockets <- 2L
    else if (grepl("r550", m)) sockets <- 2L
    else if (grepl("xe9680|dgx|esc4000", m)) sockets <- 2L
  }

  cpu_cores <- cops_topology_num(hw$cpu_cores, 0L)
  ncpu <- cops_topology_num(os$ncpu, 0L)
  if (cpu_cores <= 0L) cpu_cores <- ncpu
  if (cpu_cores <= 0L) cpu_cores <- 8L
  cores_per_socket <- if (sockets > 0L) as.integer(round(cpu_cores / sockets)) else cpu_cores
  if (cores_per_socket <= 0L) cores_per_socket <- 1L

  dimms <- cops_topology_num(hw$dimm_count, 0L)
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

  drives <- cops_topology_num(hw$drive_count, 0L)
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

  list(u = cops_u_height(hw$model), cpus = sockets, dimms = dimms, drives = drives,
       n_fans = n_fans, fan_groups = fan_groups, psus = n_psu, psu_info = psu_info,
       gpus = gpus, cpu_cores = cpu_cores, cores_per_socket = cores_per_socket)
}

cops_dimm_socket <- function(x, y, w, h, dimms, label = "") {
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
    cops_rect(x, y, w, h, rx = 6, fill = "var(--cops-topo-surface)", stroke = "var(--cops-topo-border)",
             stroke_width = 1, class = "cops-topology-chassis"),
    cops_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "var(--cops-topo-inset)",
             stroke = "none"),
    cops_text(x + w / 2, y + header_h / 2,
             if (nzchar(label)) label else paste0("DIMMs (", count, ")"),
             size = "9px", fill = "var(--cops-topo-text-dim)",
             max_width = w - 8)
  )

  sx <- x + pad + (w - 2 * pad - cols * (slot_w + 2) + 2) / 2
  sy <- y + header_h + 3
  for (i in seq_along(dimms)) {
    r <- (i - 1L) %/% cols
    c <- (i - 1L) %% cols
    d <- dimms[[i]]
    fill <- if (isTRUE(d$populated)) "var(--cops-info)" else if (is.na(d$populated)) "var(--cops-topo-muted)" else "var(--cops-topo-border)"
    children[[length(children) + 1L]] <- shiny::tags$rect(
      x = sx + c * (slot_w + 2), y = sy + r * (slot_h + 2),
      width = slot_w, height = slot_h, rx = 1,
      fill = fill, stroke = "var(--cops-topo-border)", "stroke-width" = 1)
    if (isTRUE(d$populated) && slot_h >= 10 && is.finite(cops_or_num(d$size, 0))) {
      children[[length(children) + 1L]] <- cops_text(
        sx + c * (slot_w + 2) + slot_w / 2,
        sy + r * (slot_h + 2) + slot_h / 2,
        as.character(round(cops_or_num(d$size, 0) / 1024, 1)),
        size = sprintf("%dpx", max(6L, round(slot_h * 0.4))),
        fill = "var(--cops-topo-inset)", weight = "bold",
        max_width = slot_w - 2)
    }
  }
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

cops_nic_card <- function(x, y, w, h, idx, nic) {
  name <- cops_or_empty(nic$name)
  state <- cops_or_empty(nic$link_state, cops_or_empty(nic$state, "UNKNOWN"))
  is_up <- isTRUE(nic$is_uplink)
  ip <- cops_or_empty(nic$ipv4, "")
  subnet <- cops_or_empty(nic$subnet, ip)
  gateway <- cops_or_empty(nic$gateway, "")
  mac <- cops_or_empty(nic$mac)
  speed <- cops_or_num(nic$speed, NA_real_)
  speed_str <- if (is.finite(speed)) {
    if (speed >= 1000) paste0(speed / 1000, " Gb/s") else paste0(speed, " Mb/s")
  } else toupper(state)
  header_h <- 18
  header_y <- y + header_h / 2
  stroke_col <- if (is_up) "var(--cops-good)" else "var(--cops-topo-border)"
  stroke_w <- if (is_up) 2 else 1
  cls <- if (is_up) "cops-topo-zone cops-topo-nic-uplink" else "cops-topo-zone"

  children <- list(
    cops_rect(x, y, w, h, rx = 4, fill = "var(--cops-topo-surface)", stroke = stroke_col,
             stroke_width = stroke_w, class = "cops-topology-chassis"),
    cops_rect(x + 2, y + 2, w - 4, header_h - 4, rx = 3, fill = "var(--cops-topo-inset)",
             stroke = "none"),
    cops_text(x + 6, header_y, paste0("NIC", idx), size = "9px",
             fill = "var(--cops-info)", weight = "bold", anchor = "start"),
    if (is_up) cops_text(x + w - 6, header_y, "●", size = "10px",
                        fill = "var(--cops-good)", anchor = "end") else NULL,
    cops_text(x + w - 6 - (if (is_up) 10 else 0), header_y,
             if (is_up) "UPLINK" else speed_str, size = "8px",
             fill = if (is_up) "var(--cops-good)" else "var(--cops-topo-muted)", anchor = "end"),
    cops_text(x + w / 2, y + header_h + 8,
             if (nzchar(name)) name else "unknown", size = "8px",
             fill = "var(--cops-topo-text-dim)", max_width = w - 8),
    cops_text(x + w / 2, y + header_h + 18,
             if (nzchar(ip)) ip else "no IP", size = "7px",
             fill = "var(--cops-topo-text)", max_width = w - 8),
    if (nzchar(subnet) && !identical(subnet, ip)) cops_text(
      x + w / 2, y + header_h + 28, subnet, size = "7px",
      fill = "var(--cops-topo-text-dim)", max_width = w - 8) else NULL,
    if (nzchar(gateway)) cops_text(
      x + w / 2, y + header_h + (if (nzchar(subnet) && !identical(subnet, ip)) 38 else 28),
      paste0("GW ", gateway), size = "7px", fill = "var(--cops-info)",
      max_width = w - 8) else NULL
  )
  do.call(shiny::tags$g, c(list(class = cls), children))
}

cops_pcie_card <- function(x, y, w, h, idx, p) {
  children <- list(
    cops_rect(x, y, w, h, rx = 4, fill = "var(--cops-topo-surface)", stroke = "var(--cops-topo-border)",
             stroke_width = 1, class = "cops-topo-zone"),
    cops_text(x + w / 2, y + h / 2 - 6,
             cops_vendor_short(cops_or_empty(p$vendor)),
             size = "9px", fill = "var(--cops-topo-text)", weight = "bold",
             max_width = w - 8),
    cops_text(x + w / 2, y + h / 2 + 8, cops_or_empty(p$class),
             size = "8px", fill = "var(--cops-topo-text-dim)",
             max_width = w - 8),
    cops_text(x + w / 2, y + h / 2 + 18, cops_or_empty(p$pci_address),
             size = "7px", fill = "var(--cops-topo-muted)",
             max_width = w - 8)
  )
  do.call(shiny::tags$g, c(list(class = "cops-topo-zone"), children))
}

# Fan wall position: some servers (e.g. dense GPU chassis) place the fan wall
# immediately after the front drive bays rather than at the rear.  This is
# inferred from the model string and can be overridden via node$hardware$fan_wall.
cops_fan_wall_position <- function(model, explicit = "") {
  if (nzchar(cops_or_empty(explicit))) return(tolower(trimws(explicit)))
  m <- tolower(gsub("\\s+", "", as.character(model), perl = TRUE))
  if (grepl("xe9680|dgxa100|dgx2|esc4000|esc8000|ssg-", m)) return("front")
  if (grepl("r640|r650|r740xd2|hpc4-8g", m)) return("front")
  "rear"
}

cops_nic_tooltip <- function(n) {
  parts <- c(cops_or_empty(n$name))
  if (nzchar(cops_or_empty(n$mac, ""))) parts <- c(parts, paste0("MAC: ", n$mac))
  if (nzchar(cops_or_empty(n$ipv4, ""))) parts <- c(parts, paste0("IP: ", n$ipv4))
  if (nzchar(cops_or_empty(n$subnet, ""))) parts <- c(parts, paste0("Subnet: ", n$subnet))
  if (nzchar(cops_or_empty(n$gateway, ""))) parts <- c(parts, paste0("Gateway: ", n$gateway))
  if (nzchar(cops_or_empty(n$link_state, cops_or_empty(n$state, ""))))
    parts <- c(parts, paste0("State: ", cops_or_empty(n$link_state, n$state)))
  speed <- cops_or_num(n$speed, NA_real_)
  if (is.finite(speed)) {
    speed_txt <- if (speed >= 1000) paste0(speed / 1000, " Gb/s") else paste0(speed, " Mb/s")
    parts <- c(parts, paste0("Speed: ", speed_txt))
  }
  if (nzchar(cops_or_empty(n$duplex))) parts <- c(parts, paste0("Duplex: ", n$duplex))
  if (isTRUE(n$link_detected)) parts <- c(parts, "Link: detected")
  if (nzchar(cops_or_empty(n$driver))) parts <- c(parts, paste0("Driver: ", n$driver))
  if (nzchar(cops_or_empty(n$bus_info))) parts <- c(parts, paste0("Bus: ", n$bus_info))
  if (nzchar(cops_or_empty(n$firmware_version))) parts <- c(parts, paste0("FW: ", n$firmware_version))
  paste(parts, collapse = " | ")
}


cops_topology_layout_inventory <- function(inv, cap) {
layout_processors <- if (length(inv$processors) > 0) inv$processors else {
  n <- as.integer(cops_or_num(cap$processors$count, 1L))
  if (is.na(n) || n < 1L) n <- 1L
  lapply(seq_len(n), function(i) list(
    socket = sprintf("CPU%d", i - 1L),
    manufacturer = "",
    model = cops_or_empty(cap$processors$model, "CPU"),
    family = "",
    physical_cores = as.integer(cops_or_num(cap$processors$cores, 8L)),
    threads = as.integer(cops_or_num(cap$processors$cores, 8L)),
    max_mhz = NA_real_,
    current_mhz = NA_real_,
    source = "derived"))
}
layout_memory <- if (length(inv$memory) > 0) inv$memory else {
  n <- as.integer(cops_or_num(cap$memory$count, 0L))
  if (is.na(n) || n < 1L) n <- 0L
  per <- cops_or_num(cap$memory$per_mb, NA_real_)
  lapply(seq_len(n), function(i) list(
    locator = sprintf("DIMM%d", i), bank = "", manufacturer = "", part_number = "",
    size = per, speed = NA_real_, type = "", populated = NA,
    source = "derived"))
}
layout_drives <- if (length(inv$drives) > 0) inv$drives else {
  n <- as.integer(cops_or_num(cap$drives$count, 0L))
  if (is.na(n) || n < 1L) n <- 0L
  lapply(seq_len(n), function(i) list(
    name = paste0("sd", letters[i]), size = "", model = "",
    type = "disk", state = "", source = "derived"))
}
layout_psus <- if (length(inv$psus) > 0) inv$psus else {
  n <- as.integer(cops_or_num(cap$psus$count, 0L))
  if (is.na(n) || n < 1L) n <- 0L
  lapply(seq_len(n), function(i) list(
    index = i, current_a = NA_real_, voltage_v = NA_real_,
    power_w = NA_real_, temperature_c = NA_real_,
    health = "unknown", state = "unknown", present = NA,
    source = "derived"))
}
layout_fans <- if (length(inv$fans) > 0) inv$fans else {
  n <- as.integer(cops_or_num(cap$fans$count, 0L))
  if (is.na(n) || n < 1L) n <- 0L
  lapply(seq_len(n), function(i) list(
    index = i, name = paste0("FAN", i), rpm = NA_real_,
    source = "derived"))
}
layout_gpus <- if (length(inv$gpus) > 0) inv$gpus else {
  n <- as.integer(cops_or_num(cap$gpus$count, 0L))
  if (is.na(n) || n < 1L) n <- 0L
  lapply(seq_len(n), function(i) list(
    index = i, name = "", brand = "", pci = "", uuid = "",
    temperature_c = NA_real_, utilization_pct = NA_real_,
    power_w = NA_real_, power_limit_w = NA_real_,
    memory_total_mb = NA_real_, source = "derived"))
}
  list(processors = layout_processors, memory = layout_memory, drives = layout_drives,
       psus = layout_psus, fans = layout_fans, gpus = layout_gpus)
}


cops_topology_base_components <- function(W, H, ch_x, ch_y, ch_w, ch_h, u, n_cpu, n_dimm, n_gpu, model_label, brand, sys_info) {
base <- list(
  list(x = 0, y = 0, w = W, h = H, type = "chassis",
       label = "Chassis", idx = 0,
       data = sys_info,
       tooltip = paste(model_label, u, "U chassis"),
       children = cops_rect(0, 0, W, H, rx = 0,
                           fill = "var(--cops-topo-inset)", stroke = "none")),
  list(x = ch_x, y = ch_y, w = ch_w, h = ch_h, type = "chassis",
       label = model_label, idx = 0,
       data = sys_info,
       tooltip = paste(model_label, u, "U chassis"),
       children = cops_rect(ch_x, ch_y, ch_w, ch_h, rx = 12,
                           fill = "var(--cops-topo-inset)", stroke = brand,
                           stroke_width = 3, class = "cops-topology-chassis")),
  list(x = W / 2 - 150, y = 18, w = 300, h = 40, type = "title",
       label = model_label, idx = 0,
       data = sys_info,
       tooltip = model_label,
       children = shiny::tagList(
         cops_text(W / 2, 30, toupper(model_label), size = "15px",
                  fill = "var(--cops-topo-text)", weight = "bold", max_width = W - 20),
         cops_text(W / 2, 48,
                  paste0("U", u, " · ", n_cpu, " CPU", if (n_cpu > 1L) "s" else "",
                         if (n_dimm > 0) paste0(" · ", n_dimm, " DIMM") else "",
                         if (n_gpu > 0) paste0(" · ", n_gpu, " GPU") else ""),
                  size = "9px", fill = "var(--cops-topo-text-dim)", max_width = W - 20)
       )),
  list(x = ch_x + 120, y = ch_y + 20, w = ch_w - 240, h = 20, type = "airflow",
       label = "Airflow", idx = 0,
       data = NULL,
       tooltip = "Front intake → rear exhaust",
       children = cops_airflow(ch_x + 120, ch_y + 20, ch_w - 240))
)
}


cops_topology_cpu_dimm_components <- function(per_row, top_y, cpu_x0, cpu_y0, dimm_w,
                                               unit_gap, layout_processors, layout_memory,
                                               n_cpu, n_dimm, cpu_temps, cpu_util, telemetry) {
  components <- list()
row_h <- 0
max_cpu_y <- top_y
for (i in seq_len(max(n_cpu, 1L))) {
  row <- (i - 1L) %/% per_row
  col <- (i - 1L) %% per_row
  p <- layout_processors[[i]]
  cores <- as.integer(cops_or_num(p$physical_cores, 8))
  if (is.na(cores) || cores < 1) cores <- 8L
  dims <- cops_cpu_block_dims(cores)
  cpu_w <- dims$w
  cpu_h <- dims$h
  dimm_h <- max(cpu_h, 150)
  unit_w <- cpu_w + dimm_w + unit_gap
  cpu_x <- cpu_x0 + col * (unit_w + unit_gap)
  cpu_y <- cpu_y0 + row * (dimm_h + 20)
  temp <- if (length(cpu_temps) >= i) cpu_temps[i] else NA_real_
  cpu_label <- if (nzchar(cops_or_empty(p$model))) {
    paste(cops_vendor_short(cops_or_empty(p$manufacturer)), cops_or_empty(p$model))
  } else {
    paste("CPU", i)
  }
  cpu_model <- if (nzchar(cops_or_empty(p$model))) cops_or_empty(p$model) else "CPU"
  pkg <- cops_find_cpu_pkg(telemetry, i)

  components[[length(components) + 1L]] <- list(
    x = cpu_x, y = cpu_y, w = cpu_w, h = cpu_h, type = "cpu",
    label = cpu_label, idx = i,
    data = c(p, list(temperature_c = temp, utilization_pct = cpu_util,
                     socket_index = i)),
    tooltip = paste0(cpu_label, ": ", cores, " cores @ ",
                     cops_or_num(p$current_mhz, NA), " MHz"),
    children = cops_cpu_block(cpu_x, cpu_y, cpu_w, cpu_h, i, temp, cpu_util,
                             cpu_model, cores, pkg))

  if (n_dimm > 0 && n_cpu > 0) {
    per <- as.integer(ceiling(n_dimm / n_cpu))
    start <- (i - 1L) * per + 1L
    end <- min(i * per, n_dimm)
    if (start <= end) {
      socket_dimms <- layout_memory[start:end]
      dimm_x <- cpu_x + cpu_w + 12
      total_size <- sum(vapply(socket_dimms, function(d) cops_or_num(d$size, 0), numeric(1)))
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
                         cops_or_empty(p$socket, paste0("CPU", i)), " (", dimm_label, ")"),
        children = cops_dimm_socket(dimm_x, cpu_y, dimm_w, dimm_h, socket_dimms,
                                   paste0("P", i, " ", dimm_label)))
    }
  }
  row_h <- max(row_h, dimm_h)
  max_cpu_y <- max(max_cpu_y, cpu_y + dimm_h)
}
  list(components = components, row_h = row_h, max_cpu_y = max_cpu_y)
}


cops_topology_gpu_components <- function(components, n_gpu, per_row_gpu, n_rows_gpu, cpu_start_x,
                                         mid_y, gpu_w, gpu_h, gpu_gap, layout_gpus) {
  gpu_bottom <- mid_y
  if (n_gpu > 0) {
  for (i in seq_len(n_gpu)) {
    row <- (i - 1L) %/% per_row_gpu
    col <- (i - 1L) %% per_row_gpu
    gx <- cpu_start_x + col * (gpu_w + gpu_gap)
    gy <- mid_y + row * (gpu_h + gpu_gap)
    g <- layout_gpus[[i]]
    gname <- cops_or_empty(g$name, paste0("GPU", i))
    gbrand <- cops_vendor_short(cops_or_empty(g$brand, ""))
    gpu_label <- if (nzchar(gbrand) && !identical(tolower(gbrand), tolower(gname))) {
      paste(gbrand, gname)
    } else {
      gname
    }
    components[[length(components) + 1L]] <- list(
      x = gx, y = gy, w = gpu_w, h = gpu_h, type = "gpu",
      label = gpu_label, idx = i,
      data = g,
      tooltip = paste0(gpu_label, " ", cops_or_empty(g$pci)),
      children = cops_gpu_block(gx, gy, gpu_w, gpu_h, i,
                               cops_or_num(g$temperature_c, NA_real_), fans = 3))
  }
  gpu_bottom <- mid_y + n_rows_gpu * (gpu_h + gpu_gap) - gpu_gap
  }
  list(components = components, gpu_bottom = gpu_bottom)
}


cops_topology_nic_components <- function(components, n_nics, right_bound, cpu_start_x,
                                         nic_w, nic_h, nic_gap, nic_y, nics) {
  nic_per_row <- max(1L, as.integer(floor((right_bound - cpu_start_x) / (nic_w + nic_gap))))
  n_nic_rows <- as.integer(ceiling(n_nics / nic_per_row))
  nic_bottom <- nic_y
  if (n_nics > 0) {
  for (i in seq_len(n_nics)) {
    col <- (i - 1L) %% nic_per_row
    row <- (i - 1L) %/% nic_per_row
    nx <- cpu_start_x + col * (nic_w + nic_gap)
    ny <- nic_y + row * (nic_h + nic_gap)
    n <- nics[[i]]
    components[[length(components) + 1L]] <- list(
      x = nx, y = ny, w = nic_w, h = nic_h, type = "nic",
      label = cops_or_empty(n$name), idx = i,
      data = n,
      tooltip = cops_nic_tooltip(n),
      children = cops_nic_card(nx, ny, nic_w, nic_h, i, n))
  }
    nic_bottom <- nic_y + n_nic_rows * (nic_h + nic_gap) - nic_gap
  }
  list(components = components, nic_bottom = nic_bottom)
}


cops_topology_psu_components <- function(components, n_psu, right_bound, cpu_start_x,
                                                 psu_h, nic_bottom, layout_psus) {
  psu_y <- nic_bottom + 25
  psu_w_max <- (right_bound - 15 - cpu_start_x - (n_psu - 1L) * 15) / max(n_psu, 1L)
  if (!is.finite(psu_w_max) || psu_w_max < 80) psu_w_max <- 80
  psu_w_max <- as.integer(psu_w_max)
  psu_total_w <- n_psu * psu_w_max + (n_psu - 1L) * 15
  psu_start_x <- cpu_start_x + (right_bound - 15 - cpu_start_x - psu_total_w) / 2
  for (i in seq_len(n_psu)) {
    p <- layout_psus[[i]]
    pw <- cops_or_num(p$power_w, NA_real_)
    pv <- cops_or_num(p$voltage_v, NA_real_)
    pc <- cops_or_num(p$current_a, NA_real_)
    pt <- cops_or_num(p$temperature_c, NA_real_)
    ph <- cops_topology_or(p$health, "unknown")
    components[[length(components) + 1L]] <- list(
      x = psu_start_x + (i - 1L) * (psu_w_max + 15), y = psu_y, w = psu_w_max, h = psu_h,
      type = "psu", label = paste0("PSU", i), idx = i,
      data = p,
      tooltip = paste0("PSU", i,
        if (is.finite(pw)) paste0(" ", round(pw), "W") else "",
        if (is.finite(pv)) paste0(" ", round(pv, 1), "V") else "",
        if (is.finite(pc)) paste0(" ", round(pc, 2), "A") else "",
        if (is.finite(pt)) paste0(" ", round(pt), "C") else "",
        if (nzchar(ph) && ph != "unknown") paste0(" · ", toupper(ph)) else ""),
      children = cops_psu_block(psu_start_x + (i - 1L) * (psu_w_max + 15), psu_y,
                               psu_w_max, psu_h, i, pw, pv, pc, pt, ph))
  }
  list(components = components, psu_y = psu_y)
}

cops_topology_fan_components <- function(components, n_fan, top_y, psu_y, fan_gap, fan_w, fan_x, layout_fans) {
  fan_top <- top_y
  fan_n <- max(n_fan, 1L)
  fan_bottom <- psu_y - 10
  fan_h <- if (fan_n > 0) (fan_bottom - fan_top - (fan_n - 1L) * fan_gap) / fan_n else 0
  if (fan_h < 20) fan_h <- 20
for (i in seq_len(n_fan)) {
  f <- layout_fans[[i]]
  rpm <- cops_or_num(f$rpm, NA_real_)
  fy <- fan_top + (i - 1L) * (fan_h + fan_gap)
  flabel <- cops_or_empty(f$name, paste0("FAN", i))
  components[[length(components) + 1L]] <- list(
    x = fan_x, y = fy, w = fan_w, h = fan_h, type = "fan",
    label = flabel, idx = i,
    data = f,
    tooltip = paste0(flabel, " ", if (is.finite(rpm)) paste0(rpm, " RPM") else "N/A"),
    children = cops_fan_item(fan_x, fy, fan_w, fan_h, i, rpm))
  }
  components
}


cops_topology_drive_bay_component <- function(left_in, top_y, drive_bay_w, drive_bay_h, n_drive, layout_drives) {
  list(
    x = left_in, y = top_y, w = drive_bay_w, h = drive_bay_h,
    type = "drive", label = "Drives", idx = 0,
    data = layout_drives,
    tooltip = paste(n_drive, "drives"),
    children = cops_drive_bay(left_in, top_y, drive_bay_w, drive_bay_h, n_drive)
  )
}

cops_build_layout <- function(node, telemetry = NULL) {
  if (is.null(node)) {
    return(list(W = 1000, H = 650, brand = "var(--cops-topo-muted)", model = "unknown",
                components = list()))
  }
  inv <- cops_normalize_inventory(node)
  model <- cops_or_empty(inv$system$product_name,
                        cops_or_empty(node$hardware$model, "Server"))
  u <- cops_u_height(model)
  n_cpu <- length(inv$processors)
  n_gpu <- length(inv$gpus)
  n_dimm <- length(inv$memory)
  n_drive <- length(inv$drives)
  n_psu <- length(inv$psus)
  n_fan <- length(inv$fans)
  n_nics <- length(inv$nics)

  # Build layout collections from live data when available; otherwise use
  # derived capacity placeholders so the topology still renders a chassis.
  cap <- inv$capacity
  if (is.null(cap)) cap <- list()

  # Build layout collections from live data when available; otherwise use
  # derived capacity placeholders so the topology still renders a chassis.
  cap <- if (is.null(inv$capacity)) list() else inv$capacity
  layout <- cops_topology_layout_inventory(inv, cap)
  layout_processors <- layout$processors
  layout_memory <- layout$memory
  layout_drives <- layout$drives
  layout_psus <- layout$psus
  layout_fans <- layout$fans
  layout_gpus <- layout$gpus


  n_cpu <- length(layout_processors)
  n_dimm <- length(layout_memory)
  n_drive <- length(layout_drives)
  n_psu <- length(layout_psus)
  n_fan <- length(layout_fans)
  n_gpu <- length(layout_gpus)

  W <- if (n_gpu > 6L || n_psu > 4L || u >= 4L || n_nics > 16L) 1600L
       else if (u == 2L || n_gpu > 0L || n_dimm > 16L) 1200L
       else 1000L

  fan_pos <- cops_fan_wall_position(model, cops_or_empty(node$hardware$fan_wall, ""))

  drive_cols <- if (n_drive <= 4L) 1L
                else if (n_drive <= 12L) 2L
                else min(4L, as.integer(ceiling(n_drive / 8)))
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

  manufacturer <- cops_or_empty(inv$system$manufacturer,
                               cops_or_empty(node$hardware$manufacturer, ""))
  brand <- cops_brand_color(manufacturer, model)
  man_short <- cops_vendor_short(manufacturer)
  model_label <- if (nzchar(man_short) && !identical(man_short, "Server")) {
    paste(man_short, model)
  } else {
    model
  }

  bmc <- if (is.null(node$bmc)) list() else node$bmc
  cpu_temps <- cops_get_cpu_temps(bmc, max(n_cpu, 1L))
  # NA (not 0) for missing utilization — a CPU block paints "--"/muted rather
  # than claiming a real idle measurement.
  cpu_util <- cops_topology_num(node$os$cpu_pct, NA_real_)
  pwr_total <- cops_get_power(bmc)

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

  cpu_dimm <- cops_topology_cpu_dimm_components(per_row, top_y, cpu_x0, cpu_y0, dimm_w, unit_gap,
                                                layout_processors, layout_memory, n_cpu, n_dimm,
                                                cpu_temps, cpu_util, telemetry)
  # The drive bay anchors the left edge; cpu_dimm returns its own list, so
  # prepend the bay explicitly (assigning it first would discard it).
  components <- c(
    list(cops_topology_drive_bay_component(left_in, top_y, drive_bay_w, drive_bay_h, n_drive, layout_drives)),
    cpu_dimm$components)
  row_h <- cpu_dimm$row_h
  max_cpu_y <- cpu_dimm$max_cpu_y
  row_height <- rows * (row_h + 20)

  row_height <- rows * (row_h + 20)
  mid_y <- cpu_y0 + row_height + 20
  gpu_bottom <- mid_y

  gpu_comps <- cops_topology_gpu_components(components, n_gpu, per_row_gpu, n_rows_gpu, cpu_start_x,
                                            mid_y, gpu_w, gpu_h, gpu_gap, layout_gpus)
  components <- gpu_comps$components
  gpu_bottom <- gpu_comps$gpu_bottom

  nic_y <- if (n_gpu > 0) gpu_bottom + 20 else mid_y
  nic_bottom <- nic_y
  nic_y <- if (n_gpu > 0) gpu_bottom + 20 else mid_y
  nic_comps <- cops_topology_nic_components(components, n_nics, right_bound, cpu_start_x,
                                            nic_w, nic_h, nic_gap, nic_y, inv$nics)
  components <- nic_comps$components
  nic_bottom <- nic_comps$nic_bottom

  psu_comps <- cops_topology_psu_components(components, n_psu, right_bound, cpu_start_x,
                                            psu_h, nic_bottom, layout_psus)
  components <- psu_comps$components
  psu_y <- psu_comps$psu_y

  components <- cops_topology_fan_components(components, n_fan, top_y, psu_y, fan_gap, fan_w, fan_x, layout_fans)

  bottoms <- c(top_y + drive_bay_h, psu_y + psu_h + 10)
  if (n_cpu > 0) bottoms <- c(bottoms, max_cpu_y)
  if (n_gpu > 0) bottoms <- c(bottoms, gpu_bottom)
  if (n_nics > 0) bottoms <- c(bottoms, nic_bottom)
  H <- max(bottoms, ch_y + 400) + 40
  ch_h <- H - 110

  sys_info <- list(system = inv$system, u = u, power_total = pwr_total)

  base <- cops_topology_base_components(W, H, ch_x, ch_y, ch_w, ch_h, u, n_cpu, n_dimm, n_gpu,
                                        model_label, brand, sys_info)

  components <- c(base, components)

  list(W = W, H = H, brand = brand, model = model_label, components = components,
       power_total = pwr_total)
}

cops_server_svg <- function(layout, interactive = TRUE) {
  if (is.null(layout) || is.null(layout$components)) {
    return(shiny::tags$svg())
  }
  comps <- lapply(seq_along(layout$components), function(i) {
    c <- layout$components[[i]]
    if (is.null(c) || is.null(c$children)) return(NULL)
    attrs <- list(
      class = paste("cops-topo-component", c$type),
      tabindex = if (!isTRUE(interactive) || identical(c$type, "title")) NULL else "0",
      role = if (!isTRUE(interactive) || identical(c$type, "title")) NULL else "button",
      `aria-label` = if (!isTRUE(interactive) || identical(c$type, "title")) NULL else
        trimws(gsub("[[:space:]]+", " ",
          cops_or_empty(c$tooltip, cops_or_empty(c$label, c$type)))),
      `data-id` = as.character(i),
      `data-type` = cops_or_empty(c$type, ""),
      `data-idx` = as.character(cops_or_num(c$idx, 0)),
      `data-label` = cops_or_empty(c$label, "")
    )
    children <- if (identical(c$type, "title")) c$children else {
      list(shiny::tags$title(as.character(c$tooltip)), c$children)
    }
    do.call(shiny::tags$g, c(attrs, children))
  })
  do.call(shiny::tags$svg,
          c(list(viewBox = paste("0 0", layout$W, layout$H),
                 width = "100%",
                 # Authored width is the floor — below it the SVG stops
                 # shrinking and the canvas pans natively instead of
                 # squeezing the diagram.
                 style = sprintf("height:auto;min-width:%spx;", layout$W),
                 xmlns = "http://www.w3.org/2000/svg",
                 class = "cops-topology-svg"),
            comps))
}

#' Resolve the NIC component used when the network flow opens node topology.
#' Kept as a pure helper so drawer routing can be regression-tested without a
#' live Shiny session.
cops_topology_nic_component <- function(layout, interface_name) {
  if (is.null(layout) || !nzchar(cops_or_empty(interface_name, ""))) return(NULL)
  components <- layout$components
  if (is.null(components) || length(components) == 0L) return(NULL)
  match_index <- which(vapply(components, function(component) {
    if (is.null(component) || !identical(component$type, "nic")) return(FALSE)
    label <- cops_or_empty(component$label, cops_or_empty(component$data$name, ""))
    identical(tolower(label), tolower(interface_name))
  }, logical(1)))
  if (length(match_index) == 0L) NULL else components[[match_index[1]]]
}

cops_component_svg <- function(c) {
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
                  # Keep the authored width as a floor: below it the SVG
                  # stops shrinking and the canvas pans natively instead
                  # of squeezing the diagram.
                  style = sprintf("min-width:%spx;", w),
                  preserveAspectRatio = "xMidYMid meet",
                  xmlns = "http://www.w3.org/2000/svg",
                  class = "cops-topology-svg cops-topology-zoom-svg",
                  c$children)
}

cops_tab_topology <- function(node, telemetry = NULL, read_only = FALSE) {
  has_data <- !is.null(node) && (!is.null(node$hardware) || !is.null(node$inventory))
  if (!has_data) {
    return(shiny::div(class = "cops-empty",
                      shiny::strong("No hardware data for topology.")))
  }
  inv <- cops_normalize_inventory(node)
  cap <- if (is.null(inv$capacity)) list() else inv$capacity
  count_or_cap <- function(live, c) {
    n <- length(live)
    if (n > 0L) return(n)
    n <- as.integer(cops_or_num(c$count, 0L))
    if (n > 0L) paste0(n, "*") else 0L
  }
  status_bar <- paste0(
    "CPU: ", count_or_cap(inv$processors, cap$processors),
    " · DIMM: ", count_or_cap(inv$memory, cap$memory),
    " · FAN: ", count_or_cap(inv$fans, cap$fans),
    " · PSU: ", count_or_cap(inv$psus, cap$psus),
    " · DRIVES: ", count_or_cap(inv$drives, cap$drives),
    if (length(inv$gpus) > 0) paste0(" · GPU: ", length(inv$gpus)) else paste0(" · GPU: ", count_or_cap(inv$gpus, cap$gpus)),
    if (length(inv$nics) > 0) paste0(" · NIC: ", length(inv$nics)) else paste0(" · NIC: ", count_or_cap(inv$nics, cap$nics)))
  sources <- "SSH"
  if (!is.null(node$bmc) && length(node$bmc) > 0) sources <- paste(sources, "+ BMC")
  if (!is.null(node$racadm) && length(node$racadm) > 0) sources <- paste(sources, "+ RACADM")
  header <- shiny::div(class = "cops-topology-header",
    shiny::strong(paste0(inv$system$manufacturer, " ", inv$system$product_name), class = "cops-topology-title"),
    shiny::div(class = "cops-topology-subtitle",
      paste0(inv$system$chassis, " · ", status_bar, " · Sources: ", sources)))
  shiny::div(class = "cops-topology cops-topology-fullscreen",
             header,
             shiny::div(class = "cops-topology-canvas-wrap",
               shiny::div(class = "cops-topology-canvas",
                          role = "region", tabindex = "0",
                          `aria-label` = "Hardware topology canvas",
                          if (isTRUE(read_only)) {
                            cops_server_svg(cops_build_layout(node, telemetry), interactive = FALSE)
                          } else shiny::uiOutput("cops_topology_main")),
               if (!isTRUE(read_only)) shiny::uiOutput("cops_topo_callout") else NULL),
             if (!isTRUE(read_only)) shiny::tags$script(shiny::HTML("
               (function() {
                 if (window.__copsTopologyClickBound) return;
                 window.__copsTopologyClickBound = true;
                 function activateComponent(el) {
                   if (!el) return;
                   var payload = {
                     id: el.getAttribute('data-id') || '',
                     type: el.getAttribute('data-type') || '',
                     idx: el.getAttribute('data-idx') || '',
                     label: el.getAttribute('data-label') || ''
                   };
                   if (window.Shiny) Shiny.setInputValue('cops_topo_click', payload, {priority: 'event'});
                 }
                 document.addEventListener('click', function(e) {
                   activateComponent(e.target.closest && e.target.closest('.cops-topo-component'));
                 });
                 document.addEventListener('keydown', function(e) {
                   if (e.repeat || (e.key !== 'Enter' && e.key !== ' ')) return;
                   var el = e.target.closest && e.target.closest('.cops-topo-component');
                   if (!el || el.getAttribute('role') !== 'button') return;
                   e.preventDefault();
                   activateComponent(el);
                 });
               })();
             ")) else NULL)
}
