# =============================================================================
# rack_ui.R — physical 42U rack visualization (project rules 9, 10, 15, 16)
# =============================================================================
#
# Rendering principles enforced here:
#
#   * Every rack unit is drawn, including empty ones, so the rack reads like
#     the physical thing in the room (rule 9).
#   * Multi-RU devices are drawn as ONE tall box, not repeated rows. A 2U
#     R760xa that renders as two 1U boxes misrepresents the rack.
#   * Infrastructure (switches, PDUs) looks visibly different from compute.
#   * Colour is NEVER the only signal: every populated slot carries text
#     (rules 15, 16). Unavailable metrics show a reason, never a fake 0.
#   * All values and labels come pre-computed from the backend `modes` field;
#     this file decides appearance only, never what a metric means.

RACK_MODE_LABELS <- c(
  temperature  = "Temperature",
  power        = "Power",
  cpu          = "CPU",
  gpu          = "GPU",
  slurm        = "Slurm",
  health       = "Health",
  power_state  = "Power State",
  cluster      = "Cluster"
)

# Default cluster color palette — used as fallback when a cluster has no
# user-configured color in clusters.json. Keyed by display name.
KSL_CLUSTER_COLOURS_DEFAULT <- c(
  PIONEER  = "#2F6E8F",
  MARKOV02 = "#A5741B",
  unknown  = "#4A5160"
)

# Node type color palette — used for the left border bar on rack slots to
# indicate the node type (gpu, cpu, headnode, storage, network, etc.).
# This is distinct from cluster coloring, which is applied as a background
# shade.
KSL_TYPE_COLOURS <- c(
  gpu           = "#10b981",  # green — GPU compute
  cpu           = "#3b82f6",  # blue  — CPU compute
  headnode      = "#c9a227",  # gold  — Slurm head node
  storage       = "#8b5cf6",  # purple — storage / DTN
  infrastructure = "#6b7280", # gray  — infra / other
  network       = "#4a7fa8",  # steel — network switch
  switch        = "#4a7fa8",  # steel — switch (alias)
  pdu           = "#a16207",  # brown — PDU
  unknown       = "#4A5160"   # dark gray — unknown
)

#' Resolve a cluster name (internal or display) to its display name.
#' Used by the cluster mode color coding so colors key on display names.
ksl_cluster_mode_label <- function(label) {
  if (is.null(label) || !nzchar(label)) return("unknown")
  disp <- ksl_cluster_display(label)
  if (nzchar(disp)) disp else label
}

#' Get the color for a cluster by its name (internal or display).
#' Reads user-configured colors from clusters.json first, then falls back
#' to the default palette, then to a hash-based color for unknown clusters.
ksl_cluster_color <- function(cluster_name) {
  if (is.null(cluster_name) || !nzchar(cluster_name) || cluster_name == "unassigned")
    return("transparent")
  # Case-insensitive lookup in user-configured clusters.json
  cfg <- KSL_CLUSTERS_CFG
  id <- tolower(cluster_name)
  if (!is.null(cfg$clusters)) {
    for (cl in cfg$clusters) {
      if (!is.null(cl$name) && tolower(cl$name) == id &&
          !is.null(cl$color) && is.character(cl$color) &&
          length(cl$color) > 0 && nzchar(cl$color[1])) {
        return(cl$color[1])
      }
    }
  }
  # Fallback: default palette keyed by display name (case-insensitive)
  disp <- ksl_cluster_mode_label(cluster_name)
  if (!is.character(disp) || length(disp) == 0 || !nzchar(disp[1])) {
    return("#4a5568")
  }
  disp <- disp[1]
  disp_upper <- toupper(disp)
  if (disp_upper %in% names(KSL_CLUSTER_COLOURS_DEFAULT)) {
    return(KSL_CLUSTER_COLOURS_DEFAULT[[disp_upper]])
  }
  # Fallback: hash-based color for clusters not in the palette
  idx <- (sum(utf8ToInt(disp)) %% 10) + 1
  c("#4a9eff", "#f59e0b", "#10b981", "#ef4444", "#8b5cf6",
    "#ec4899", "#06b6d4", "#84cc16", "#f97316", "#6366f1")[idx]
}

#' Get the color for a node type (gpu, cpu, headnode, storage, etc.).
#' Used for the left border bar on rack slots.
ksl_type_color <- function(node_type) {
  if (is.null(node_type) || !nzchar(node_type)) return(KSL_TYPE_COLOURS[["unknown"]])
  t <- tolower(node_type)
  if (t %in% names(KSL_TYPE_COLOURS)) return(KSL_TYPE_COLOURS[[t]])
  KSL_TYPE_COLOURS[["unknown"]]
}

# --- colour scales ----------------------------------------------------------

#' Continuous green -> amber -> red ramp for a 0..1 fraction.
ksl_heat_colour <- function(fraction) {
  if (is.na(fraction)) return("#3a4150")
  fraction <- max(0, min(1, fraction))
  stops <- list(
    list(p = 0.00, c = c(46, 125, 79)),    # green
    list(p = 0.50, c = c(190, 160, 50)),   # amber
    list(p = 0.75, c = c(200, 110, 40)),   # orange
    list(p = 1.00, c = c(178, 52, 52))     # red
  )
  for (i in seq_len(length(stops) - 1)) {
    lo <- stops[[i]]; hi <- stops[[i + 1]]
    if (fraction >= lo$p && fraction <= hi$p) {
      t <- if (hi$p == lo$p) 0 else (fraction - lo$p) / (hi$p - lo$p)
      rgb_v <- round(lo$c + t * (hi$c - lo$c))
      return(sprintf("#%02X%02X%02X", rgb_v[1], rgb_v[2], rgb_v[3]))
    }
  }
  "#B23434"
}

#' Slurm state colours. Text is always shown alongside (rule 15).
KSL_SLURM_COLOURS <- c(
  IDLE = "#2E7D4F", MIXED = "#2F6E8F", "MIXED-" = "#2F6E8F",
  ALLOCATED = "#3A5FA8",
  DRAIN = "#8A6D1F", DRAINING = "#A5741B", DRAINED = "#8A6D1F",
  DOWN = "#B23434", FAIL = "#8E2020", FAILING = "#8E2020",
  RESERVED = "#6A5A9A", COMPLETING = "#5A7A8A",
  UNKNOWN = "#4A5160"
)

#' Health state colours (rule 16). Again, always paired with text.
KSL_HEALTH_COLOURS <- c(
  HEALTHY = "#2E7D4F", WARNING = "#A5741B", CRITICAL = "#B23434",
  OFF = "#1a1d24",
  "SSH UNAVAILABLE" = "#7A4A8A", "BMC UNAVAILABLE" = "#6A5A9A",
  "GPU DRIVER ERROR" = "#A03A6A", "HARDWARE ALERT" = "#8E2020",
  STALE = "#5A6070", UNKNOWN = "#4A5160"
)

#' Upper bounds for the continuous scales. Configurable rather than magic
#' numbers scattered through the drawing code.
KSL_SCALE_MAX <- list(temperature = 45, power = 2000, cpu = 100, gpu = 100)

#' Resolve a slot's fill colour and display text from the backend mode value.
ksl_slot_appearance <- function(mode_value, mode) {
  if (is.null(mode_value) || !is.list(mode_value)) {
    return(list(colour = "#3a4150", text = "NO DATA", unavailable = TRUE))
  }

  status <- if (is.null(mode_value$status)) "unknown" else as.character(mode_value$status)
  if (length(status) > 1) status <- status[1]
  label  <- if (is.null(mode_value$label)) "" else as.character(mode_value$label)
  if (length(label) > 1) label <- paste(label, collapse = " ")

  # OFF nodes: dark background with clear OFF label
  if (identical(status, "off")) {
    return(list(colour = "#1a1d24", text = "OFF", unavailable = TRUE, off = TRUE))
  }

  # not_applicable (e.g. GPU on CPU nodes)
  if (identical(status, "not_applicable")) {
    txt <- if (nzchar(label)) label else "N/A"
    return(list(colour = "#2a2f3a", text = txt, unavailable = TRUE))
  }

  # Unavailable metrics: distinct muted styling plus an explicit reason.
  if (!identical(status, "ok")) {
    text <- switch(status,
      "unsupported"           = if (nzchar(label)) label else "N/A",
      "ssh_unreachable"       = "SSH UNREACHABLE",
      "authentication_failed" = "SSH AUTH FAIL",
      "host_key_error"        = "SSH HOST KEY",
      "timeout"               = "TIMEOUT",
      "driver_error"          = "GPU DRIVER ERR",
      "bmc_unreachable"       = "BMC UNREACHABLE",
      "not_collected"         = "NOT COLLECTED",
      "stale"                 = paste("STALE", label),
      toupper(status))
    return(list(colour = "#343b48", text = text, unavailable = TRUE,
                stale = identical(status, "stale")))
  }

  if (identical(mode, "slurm")) {
    # Keep the full state symbol (e.g. MIXED-, DRAIN*) for the label text, but
    # look up the colour by the base state so all variants share one colour.
    base <- gsub("[-+*].*$", "", label)
    colour <- KSL_SLURM_COLOURS[["UNKNOWN"]]
    if (nzchar(base) && (base %in% names(KSL_SLURM_COLOURS))) {
      colour <- KSL_SLURM_COLOURS[[base]]
    }
    return(list(colour = colour, text = if (nzchar(label)) label else "UNKNOWN",
                unavailable = FALSE))
  }
  if (identical(mode, "health")) {
    colour <- KSL_HEALTH_COLOURS[["UNKNOWN"]]
    if (nzchar(label) && (label %in% names(KSL_HEALTH_COLOURS))) {
      colour <- KSL_HEALTH_COLOURS[[label]]
    }
    return(list(colour = colour, text = if (nzchar(label)) label else "UNKNOWN",
                unavailable = FALSE))
  }
  if (identical(mode, "power_state")) {
    pst <- tolower(label)
    colour <- if (pst == "on") "#2E7D4F"
              else if (pst == "off") "#1a1d24"
              else "#4A5160"
    return(list(colour = colour, text = toupper(label), unavailable = (pst == "off"),
                off = (pst == "off")))
  }
  if (identical(mode, "cluster")) {
    # Resolve to display name so colors key on display, not internal name
    disp <- ksl_cluster_mode_label(label)
    if (!is.character(disp) || length(disp) == 0) disp <- "unknown"
    disp <- disp[1]
    # Use ksl_cluster_color for case-insensitive config lookup
    colour <- ksl_cluster_color(label)
    if (colour == "transparent") colour <- "#4A5160"
    return(list(colour = colour, text = if (nzchar(disp)) disp else "unknown",
                unavailable = FALSE))
  }

  value <- mode_value$value
  if (is.null(value) || !is.numeric(value)) {
    return(list(colour = "#343b48", text = if (nzchar(label)) label else "N/A",
                unavailable = TRUE))
  }
  maxv <- KSL_SCALE_MAX[[mode]]
  if (is.null(maxv)) maxv <- 100
  minv <- if (identical(mode, "temperature")) 18 else 0
  frac <- (value - minv) / (maxv - minv)
  list(colour = ksl_heat_colour(frac), text = label, unavailable = FALSE)
}

# --- rendering --------------------------------------------------------------

KSL_UNIT_PX <- 17  # pixel height of one rack unit

#' Escape a string for safe inclusion in a JS string literal.
ksl_js_string <- function(x) {
  x <- gsub("\\\\", "\\\\\\\\", as.character(x))
  x <- gsub("'", "\\\\'", x)
  gsub("[\r\n]", "", x)
}

#' Render one rack as HTML.
#'
#' @param rack   Backend rack object (slots, height, power_w, ...).
#' @param nodes  Named list of normalized node objects.
#' @param mode   Active rack mode.
ksl_render_rack <- function(rack, nodes, mode = "slurm") {
  if (is.null(rack)) return(div(class = "ksl-empty", "No rack selected"))
  slots <- rack$slots
  if (is.null(slots) || length(slots) == 0) {
    return(div(class = "ksl-empty", "Rack has no configured units"))
  }

  rows <- lapply(slots, function(slot) {
    # Non-origin rows of a multi-RU device are skipped: the origin row is
    # drawn tall enough to cover them.
    if (!isTRUE(slot$is_origin)) return(NULL)
    ksl_render_slot(slot, nodes, mode, rack$rack)
  })
  rows <- Filter(Negate(is.null), rows)

  div(class = "ksl-rack-wrap",
    div(class = "ksl-rack-header",
      div(class = "ksl-rack-name",
          title = ksl_rack_summary_text(rack),
          rack$rack),
      div(class = "ksl-rack-info-btn",
          title = ksl_rack_summary_text(rack),
          onclick = "var m=this.parentNode.querySelector('.ksl-rack-meta'); m.classList.toggle('ksl-rack-meta-show'); return false;",
          "\u24d8")
    ),
    div(class = "ksl-rack-meta", ksl_rack_summary_text(rack)),
    div(class = "ksl-rack", rows)
  )
}

#' Summary line under the rack name: total power with its coverage.
#'
#' Coverage matters: "12.8 kW" from 3 of 13 servers is not the rack total, and
#' presenting it as such would mislead capacity decisions (rules 12, 45).
ksl_rack_summary_text <- function(rack) {
  parts <- c(sprintf("%s servers", if (is.null(rack$server_count)) "?" else rack$server_count))
  if (!is.null(rack$power_w) && is.numeric(rack$power_w)) {
    txt <- sprintf("%.2f kW", rack$power_w / 1000)
    missing <- rack$power_servers_missing
    if (!is.null(missing) && missing > 0) {
      txt <- sprintf("%s (%d of %d servers reporting)", txt,
                     as.integer(rack$power_servers_reporting),
                     as.integer(rack$power_servers_reporting) +
                       as.integer(missing))
    }
    parts <- c(parts, txt)
  } else {
    parts <- c(parts, "power: no data")
  }
  paste(parts, collapse = "  \u00b7  ")
}

ksl_render_slot <- function(slot, nodes, mode, rack_name = "") {
  ru     <- slot$ru
  height <- if (is.null(slot$height)) 1 else slot$height
  style  <- sprintf("height:%dpx;", height * KSL_UNIT_PX)
  bottom <- ru - height + 1
  ru_numbers <- ru:bottom
  ru_labels <- lapply(ru_numbers, function(u) span(sprintf("U%02d", u)))

  # --- empty unit ---
  if (identical(slot$kind, "empty")) {
    payload <- sprintf("%s|%d|%d", ksl_js_string(rack_name), ru, height)
    return(div(class = "ksl-ru",
      div(class = "ksl-ru-label", ru_labels),
      div(class = "ksl-slot ksl-slot-empty",
          style = style,
          title = "Click to commission this unit",
          onclick = sprintf("Shiny.setInputValue('rack_commission','%s',{priority:'event'}); return false;", payload),
          icon("plus"))
    ))
  }

  # --- infrastructure: visually distinct but still clickable for editing ---
  if (!isTRUE(slot$is_server)) {
    kindclass <- paste0("ksl-slot-", slot$kind)
    device_name <- if (!is.null(slot$device) && is.character(slot$device) && length(slot$device) == 1) slot$device else ""
    cluster_disp <- ksl_cluster_display(slot$cluster)
    cluster_tag <- if (nzchar(cluster_disp) && slot$cluster != "unassigned")
      div(class = "ksl-slot-cluster", cluster_disp) else NULL
    # Left border (3px) = node TYPE; right border (4px) = CLUSTER
    type_colour <- ksl_type_color(slot$kind)
    # Cluster color is NOT applied to slot backgrounds — node-state colors
    # remain independent. Cluster identity is shown via the cluster tag text
    # and the global cluster indicator line on non-Slurm tabs.
    infra_style <- sprintf("%sbackground:#232936;border-left:3px solid %s;",
                           style, type_colour)
    return(div(class = "ksl-ru",
      div(class = "ksl-ru-label", ru_labels),
      div(class = paste("ksl-slot ksl-slot-infra", kindclass), style = infra_style,
        onclick = if (nzchar(device_name))
          sprintf("Shiny.setInputValue('node_click', '%s', {priority:'event'});",
                  ksl_js_string(device_name)) else NULL,
        div(class = "ksl-slot-name", slot$device),
        div(class = "ksl-slot-kind", toupper(slot$kind)),
        cluster_tag
      )
    ))
  }

  # --- server ---
  device_name <- if (!is.null(slot$device) && is.character(slot$device) && length(slot$device) == 1) slot$device else ""
  # Rack CSVs use legacy names (comp349) while snapshot keys are Slurm names
  # (compt349); resolve so slots render live data instead of looking empty.
  resolved_name <- ksl_resolve_node(device_name, nodes)
  node <- if (!is.null(resolved_name)) nodes[[resolved_name]] else NULL
  mode_value <- if (!is.null(node) && is.list(node$modes) && (mode %in% names(node$modes))) {
    node$modes[[mode]]
  } else NULL
  look <- ksl_slot_appearance(mode_value, mode)

  classes <- c("ksl-slot", "ksl-slot-server")
  if (identical(slot$kind, "headnode")) classes <- c(classes, "ksl-slot-headnode")
  if (isTRUE(look$unavailable)) classes <- c(classes, "ksl-slot-nodata")
  if (isTRUE(look$stale))       classes <- c(classes, "ksl-slot-stale")
  if (is.null(node))            classes <- c(classes, "ksl-slot-unknown")

  subtitle <- ksl_slot_subtitle(node, mode)
  cluster_disp <- ksl_cluster_display(slot$cluster)
  cluster_tag <- if (nzchar(cluster_disp) && slot$cluster != "unassigned")
    div(class = "ksl-slot-cluster", cluster_disp) else NULL
  # Left border (3px) = node TYPE; right border (4px) = CLUSTER
  # Prefer the snapshot's detected type, fall back to the rack CSV kind.
  node_type <- if (!is.null(node) && !is.null(node$type)) node$type else slot$kind
  type_colour <- ksl_type_color(node_type)
  # Node-state color (look$colour) is independent from cluster color.
  # Cluster identity is shown via the cluster tag text and the global
  # cluster indicator line — NOT as a slot background shade or border.
  slot_style <- sprintf("%sbackground:%s;border-left:3px solid %s;",
                        style, look$colour, type_colour)

  div(class = "ksl-ru",
    div(class = "ksl-ru-label", ru_labels),
    div(
      class = paste(classes, collapse = " "),
      style = slot_style,
      title = ksl_slot_tooltip(device_name, node, mode_value),
      onclick = sprintf("Shiny.setInputValue('node_click', '%s', {priority:'event'});",
                        ksl_js_string(device_name)),
      div(class = "ksl-slot-name", device_name),
      div(class = "ksl-slot-value", look$text),
      if (nzchar(subtitle)) div(class = "ksl-slot-sub", subtitle) else NULL,
      cluster_tag
    )
  )
}

#' Secondary line: context that helps without cluttering (job count, GPU count).
ksl_slot_subtitle <- function(node, mode) {
  if (is.null(node)) return("")
  if (identical(mode, "slurm")) {
    jobs <- node$slurm$active_jobs
    users <- node$slurm$active_users
    if (!is.null(jobs) && is.numeric(jobs) && jobs > 0) {
      jobs <- as.integer(jobs)
      users <- if (is.null(users) || !is.numeric(users)) 0L else as.integer(users)
      return(sprintf("%d job%s / %d user%s", jobs, if (jobs == 1) "" else "s",
                     users, if (users == 1) "" else "s"))
    }
    return("")
  }
  if (identical(mode, "gpu")) {
    cnt <- node$gpu$count
    if (!is.null(cnt) && is.numeric(cnt) && cnt > 0) {
      return(sprintf("%d GPU", cnt))
    }
    return("")
  }
  ""
}

#' Hover tooltip: value provenance and timestamp (rule 44).
ksl_slot_tooltip <- function(device, node, mode_value) {
  if (is.null(node)) return(sprintf("%s — no telemetry", device))
  bits <- c(device)
  if (!is.null(node$type)) bits <- c(bits, sprintf("type: %s", node$type))
  if (!is.null(node$slurm$state)) {
    st <- node$slurm$state
    base <- ksl_or_dash(node$slurm$state_base, st)
    bits <- c(bits, sprintf("Slurm: %s (base: %s)", st, base))
    if (!is.null(node$slurm$state_flags) && length(node$slurm$state_flags) > 0) {
      bits <- c(bits, sprintf("flags: %s", paste(node$slurm$state_flags, collapse = ", ")))
    }
    # Explain the most common Slurm flag symbols on hover.
    if (grepl("[-]$", st))      bits <- c(bits, "'-' means planned power management (PLANNED)")
    if (grepl("[\\+]$", st))    bits <- c(bits, "'+' means planned power management (PLANNED)")
    if (grepl("[*]$", st))       bits <- c(bits, "'*' means the node is flagged for maintenance (PLANNED)")
  }
  if (!is.null(mode_value)) {
    if (!is.null(mode_value$source)) {
      bits <- c(bits, sprintf("source: %s", mode_value$source))
    }
    if (!is.null(mode_value$status)) {
      bits <- c(bits, sprintf("status: %s", mode_value$status))
    }
  }
  if (!is.null(node$collected_at)) {
    bits <- c(bits, sprintf("collected: %s", node$collected_at))
  }
  paste(bits, collapse = "\n")
}

# --- legend -----------------------------------------------------------------

#' Legend for the active mode. Explicitly names the metric being shown so
#' inlet temperature is never confused with GPU temperature (rule 11).
ksl_render_legend <- function(mode) {
  if (mode %in% c("slurm", "health", "cluster", "power_state")) {
    pal <- switch(mode,
      slurm       = KSL_SLURM_COLOURS,
      health      = KSL_HEALTH_COLOURS,
      cluster     = KSL_CLUSTER_COLOURS_DEFAULT,
      power_state = c(ON = "#2E7D4F", OFF = "#1a1d24", UNKNOWN = "#4A5160"),
      KSL_SLURM_COLOURS)
    items <- lapply(names(pal), function(state) {
      div(class = "ksl-legend-item",
        span(class = "ksl-legend-swatch",
             style = sprintf("background:%s;", pal[[state]])),
        span(state))
    })
    return(div(class = "ksl-legend", items))
  }

  unit_text <- switch(mode,
    temperature = "Server inlet temperature (BMC). Falls back to exhaust/CPU. Powered-off nodes show OFF.",
    power       = "Whole-server power (BMC DCMI). Powered-off nodes show OFF.",
    cpu         = "CPU utilization from /proc/stat via xdsh. Powered-off nodes show OFF.",
    gpu         = "Mean GPU utilization from nvidia-smi. CPU nodes show CPU NODE. Off nodes show OFF.",
    "")
  maxv <- KSL_SCALE_MAX[[mode]]
  minv <- if (identical(mode, "temperature")) 18 else 0
  ticks <- seq(minv, maxv, length.out = 5)
  swatches <- lapply(ticks, function(v) {
    frac <- (v - minv) / (maxv - minv)
    div(class = "ksl-legend-item",
      span(class = "ksl-legend-swatch",
           style = sprintf("background:%s;", ksl_heat_colour(frac))),
      span(sprintf("%g", round(v))))
  })
  div(class = "ksl-legend",
    div(class = "ksl-legend-scale", swatches),
    div(class = "ksl-legend-note", unit_text),
    div(class = "ksl-legend-item",
      span(class = "ksl-legend-swatch ksl-legend-nodata"),
      span("no data / not applicable"))
  )
}
