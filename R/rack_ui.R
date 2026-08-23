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
  power_state  = "Power State"
)

# Merge a default named color vector with values from config/clusters.json$colors.
ksl_load_named_colors <- function(section, defaults) {
  cfg <- KSL_CLUSTERS_CFG$colors[[section]]
  if (is.null(cfg) || !is.list(cfg) || length(cfg) == 0) return(defaults)
  res <- defaults
  for (nm in names(cfg)) {
    val <- cfg[[nm]]
    if (is.character(val) && length(val) > 0 && nzchar(as.character(val)[1]))
      res[[nm]] <- as.character(val)[1]
  }
  res
}

# Node type color palette — used for the rack slot left border.
KSL_TYPE_DEFAULTS <- c(
  gpu           = "#009E73",
  cpu           = "#0072B2",
  smp           = "#0072B2",
  headnode      = "#D55E00",
  storage       = "#CC79A7",
  rds           = "#CC79A7",
  infrastructure = "#999999",
  network       = "#56B4E9",
  switch        = "#E69F00",
  pdu           = "#F0E442",
  custom        = "#999999",
  unknown       = "#6F7D90"
)
KSL_TYPE_COLOURS <- ksl_load_named_colors("hardware", KSL_TYPE_DEFAULTS)

#' Get the color for a cluster by its name (internal or display).
#' Reads user-configured colors from clusters.json first, then falls back
#' to the default palette, then to a hash-based color for unknown clusters.
ksl_cluster_color <- function(cluster_name, cfg = NULL) {
  if (is.null(cluster_name) || length(cluster_name) == 0) return("#6b7280")
  cluster_name <- as.character(cluster_name[1])
  if (is.na(cluster_name) || !nzchar(cluster_name) ||
      tolower(cluster_name) == "unassigned") return("#6b7280")
  # Case-insensitive lookup in user-configured clusters.json ONLY.
  # No hardcoded palette. No hash fallback. Config is the single source.
  if (is.null(cfg)) cfg <- KSL_CLUSTERS_CFG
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
  # For a newly entered cluster (not yet present in cfg), allocate the same
  # deterministic palette used by the configuration workflow.
  used <- if (!is.null(cfg$clusters) && length(cfg$clusters) > 0) {
    vapply(cfg$clusters, function(cl) {
      if (is.null(cl$color)) "" else as.character(cl$color)[1]
    }, "")
  } else character(0)
  available <- setdiff(KSL_CLUSTER_PALETTE, used)
  if (length(available) > 0) return(available[1])
  KSL_CLUSTER_PALETTE[(sum(utf8ToInt(id)) %% length(KSL_CLUSTER_PALETTE)) + 1L]
}

#' Get the color for a node type (gpu, cpu, headnode, storage, etc.).
#' Used for the left border bar on rack slots.
ksl_type_color <- function(node_type) {
  if (is.null(node_type) || length(node_type) == 0) return(KSL_TYPE_COLOURS[["unknown"]])
  node_type <- as.character(node_type[1])
  if (is.na(node_type) || !nzchar(node_type)) return(KSL_TYPE_COLOURS[["unknown"]])
  t <- tolower(node_type)
  if (t %in% names(KSL_TYPE_COLOURS)) return(KSL_TYPE_COLOURS[[t]])
  KSL_TYPE_COLOURS[["unknown"]]
}

#' Darken a hex colour by multiplying each channel by factor (0..1).
ksl_darken_colour <- function(col, factor = 0.7) {
  rgb <- tryCatch(col2rgb(col, alpha = FALSE), error = function(e) NULL)
  if (is.null(rgb)) return(col)
  rgb <- as.integer(pmin(255, pmax(0, rgb * factor)))
  grDevices::rgb(rgb[1], rgb[2], rgb[3], maxColorValue = 255)
}

# --- colour scales ----------------------------------------------------------

#' Continuous green -> amber -> red ramp for a 0..1 fraction.
ksl_heat_colour <- function(fraction) {
  if (is.na(fraction)) return("#6F7D90")
  fraction <- max(0, min(1, fraction))
  # Viridis-style perceptually-ordered scale for continuous metrics.
  stops <- list(
    list(p = 0.00, c = c(68, 1, 84)),      # #440154
    list(p = 0.25, c = c(59, 82, 139)),    # #3B528B
    list(p = 0.50, c = c(33, 145, 140)),   # #21918C
    list(p = 0.75, c = c(93, 200, 99)),    # #5DC863
    list(p = 1.00, c = c(253, 231, 37))    # #FDE725
  )
  for (i in seq_len(length(stops) - 1)) {
    lo <- stops[[i]]; hi <- stops[[i + 1]]
    if (fraction >= lo$p && fraction <= hi$p) {
      t <- if (hi$p == lo$p) 0 else (fraction - lo$p) / (hi$p - lo$p)
      rgb_v <- round(lo$c + t * (hi$c - lo$c))
      return(sprintf("#%02X%02X%02X", rgb_v[1], rgb_v[2], rgb_v[3]))
    }
  }
  "#FDE725"
}

KSL_SLURM_DEFAULTS <- c(
  IDLE = "#2FB344",
  MIXED = "#12B8A6",
  "MIXED-" = "#748FFC",
  PLANNED = "#748FFC",
  ALLOCATED = "#4DABF7",
  DRAIN = "#FFD43B",
  DRAINING = "#FF922B",
  DRAINED = "#8D6E63",
  DOWN = "#F03E3E",
  FAIL = "#B91C1C",
  FAILING = "#F06595",
  RESERVED = "#9C36B5",
  COMPLETING = "#22D3EE",
  UNKNOWN = "#7C8796",
  "NOT COLLECTED" = "#AAB4C2"
)

#' Slurm state colours. Text is always shown alongside (rule 15).
KSL_SLURM_COLOURS <- ksl_load_named_colors("slurm", KSL_SLURM_DEFAULTS)

#' Resolve a compound Slurm state label to the single state that should drive
#' colour and short text.  DOWN and FAIL/FAILING take precedence, then drain,
#' then RESERVE/PLANNED, then the base.  This means MIXED+DRAIN -> DRAIN and
#' DOWN+DRAIN -> DOWN, so the visible label is one state, not base+flag.
ksl_slurm_lookup <- function(label) {
  if (is.null(label) || !nzchar(as.character(label))) return("UNKNOWN")
  upper <- toupper(as.character(label))
  if (grepl("DOWN", upper)) return("DOWN")
  if (grepl("FAILING", upper)) return("FAILING")
  if (grepl("FAIL", upper)) return("FAIL")
  if (grepl("DRAINING", upper)) return("DRAINING")
  if (grepl("DRAINED", upper)) return("DRAINED")
  if (grepl("DRAIN", upper)) return("DRAIN")
  if (grepl("PLANNED", upper)) return("PLANNED")
  if (grepl("RESERVED", upper)) return("RESERVED")
  if (grepl("^MIXED-", upper)) return("PLANNED")
  base <- toupper(gsub("[+*].*$", "", label))
  if (nzchar(base) && base %in% names(KSL_SLURM_COLOURS)) return(base)
  flag <- toupper(gsub("[+*].*$", "", gsub("^[^+]*\\+", "", label)))
  if (nzchar(flag) && flag %in% names(KSL_SLURM_COLOURS)) return(flag)
  "UNKNOWN"
}

#' Colour for a compound Slurm state (global palette used by rack and node UI).
ksl_slurm_color <- function(label) {
  KSL_SLURM_COLOURS[[ksl_slurm_lookup(label)]]
}

#' 3-letter abbreviations for the rack/state pills so long labels fit in slots.
KSL_SLURM_ABBREVIATIONS <- list(
  IDLE = "IDL", MIXED = "MXD", "MIXED-" = "PLN", PLANNED = "PLN",
  ALLOCATED = "ALC",
  DRAIN = "DRN", DRAINING = "DRG", DRAINED = "DRD",
  DOWN = "DWN", FAIL = "FAL", FAILING = "FLG",
  RESERVED = "RSV", COMPLETING = "COM", UNKNOWN = "UNK",
  "NOT COLLECTED" = "N/C",
  OFF = "OFF", "NO DATA" = "N/D"
)

ksl_slurm_abbreviate <- function(state) {
  if (is.null(state) || !nzchar(as.character(state))) return("UNK")
  key <- toupper(as.character(state))
  ab <- KSL_SLURM_ABBREVIATIONS[[key]]
  if (!is.null(ab)) return(ab)
  toupper(substr(key, 1, 3))
}

KSL_HEALTH_DEFAULTS <- c(
  HEALTHY = "#2FB344", WARNING = "#F5A300", CRITICAL = "#F03E3E",
  OFF = "#121923",
  "SSH UNAVAILABLE" = "#9C36B5", "BMC UNAVAILABLE" = "#4DABF7",
  "GPU DRIVER ERROR" = "#F06595", "HARDWARE ALERT" = "#B91C1C",
  STALE = "#7C8796", UNKNOWN = "#6F7D90"
)

#' Health state colours (rule 16). Again, always paired with text.
KSL_HEALTH_COLOURS <- ksl_load_named_colors("health", KSL_HEALTH_DEFAULTS)

#' Upper bounds for the continuous scales. Configurable rather than magic
#' numbers scattered through the drawing code.
KSL_SCALE_MAX <- list(temperature = 45, power = 2000, cpu = 100, gpu = 100)

#' Pick a protocol badge for an uncollected slot.
#' Returns SSH if the node is SSH-reachable, BMC if the BMC has a
#' known power state, otherwise OFF.
ksl_slot_protocol_badge <- function(node) {
  if (is.null(node) || !is.list(node)) return("OFF")

  ssh <- node$ssh
  if (!is.null(ssh) && !is.null(ssh$status)) {
    if (identical(as.character(ssh$status)[1], "reachable")) return("SSH")
  }

  bmc <- node$bmc
  if (!is.null(bmc) && is.list(bmc)) {
    ps <- tolower(as.character(bmc$power_state)[1])
    st <- tolower(as.character(bmc$status)[1])
    if (identical(ps, "on") || identical(ps, "off") ||
        identical(st, "ok") || identical(st, "stale")) {
      return("BMC")
    }
  }

  "OFF"
}

#' Resolve a slot's fill colour and display text from the backend mode value.
ksl_slot_appearance <- function(mode_value, mode, node = NULL) {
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
      "not_collected"         = ksl_slot_protocol_badge(node),
      "stale"                 = paste("STALE", label),
      toupper(status))
    return(list(colour = "#343b48", text = text, unavailable = TRUE,
                stale = identical(status, "stale")))
  }

  if (identical(mode, "slurm")) {
    # Show one state, not base+flag.  The effective state (DOWN, DRAIN, etc.)
    # drives both the colour and the text, so MIXED+DRAIN renders as DRAIN.
    lookup <- ksl_slurm_lookup(label)
    colour <- ksl_slurm_color(label)
    return(list(colour = colour, text = ksl_slurm_abbreviate(lookup), unavailable = FALSE))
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
    colour <- if (pst == "on") "#27AE60"
              else if (pst == "off") "#1a1d24"
              else "#4A5160"
    return(list(colour = colour, text = toupper(label), unavailable = (pst == "off"),
                off = (pst == "off")))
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
    cluster_disp <- if (ksl_cluster_exists(slot$cluster)) ksl_cluster_display(slot$cluster) else ""
    cc_infra <- ksl_cluster_color(slot$cluster)
    cluster_tag <- if (nzchar(cluster_disp) && !is.null(slot$cluster) &&
                       nzchar(slot$cluster) && slot$cluster != "unassigned") {
      bg <- ksl_darken_colour(cc_infra)
      span(class = "ksl-slot-badge",
           style = sprintf("color:#fff;background:%s;border:1px solid %s;", bg, bg),
           cluster_disp)
    } else NULL
    type_colour <- ksl_type_color(slot$kind)
    # Infrastructure type is shown by a coloured left border and a coloured
    # node-name pill; the type label itself is removed to avoid duplication.
    infra_style <- sprintf("%s border-left: 4px solid %s;", style, type_colour)
    name_style <- sprintf("color:#fff;background:%s;padding:1px 5px;border-radius:2px;text-shadow:none;min-width:0;width:fit-content;max-width:100%%;flex:0 1 auto;", type_colour)
    return(div(class = "ksl-ru",
      div(class = "ksl-ru-label", ru_labels),
      div(class = paste("ksl-slot ksl-slot-infra", kindclass), style = infra_style,
        onclick = if (nzchar(device_name))
          sprintf("Shiny.setInputValue('node_click', '%s', {priority:'event'});",
                  ksl_js_string(device_name)) else NULL,
        div(class = "ksl-slot-name", style = name_style, slot$device),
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
  look <- ksl_slot_appearance(mode_value, mode, node)

  classes <- c("ksl-slot", "ksl-slot-server")
  if (identical(slot$kind, "headnode")) classes <- c(classes, "ksl-slot-headnode")
  if (isTRUE(look$unavailable)) classes <- c(classes, "ksl-slot-nodata")
  if (isTRUE(look$stale))       classes <- c(classes, "ksl-slot-stale")
  if (is.null(node))            classes <- c(classes, "ksl-slot-unknown")

  subtitle <- ksl_slot_subtitle(node, mode)
  # Cluster badge: small colored label, NOT a slot background or border
  cluster_disp <- if (ksl_cluster_exists(slot$cluster)) ksl_cluster_display(slot$cluster) else ""
  cc <- ksl_cluster_color(slot$cluster)
  cluster_badge <- if (nzchar(cluster_disp) && !is.null(slot$cluster) &&
                       nzchar(slot$cluster) && slot$cluster != "unassigned") {
    bg <- ksl_darken_colour(cc)
    span(class = "ksl-slot-badge",
         style = sprintf("color:#fff;background:%s;border:1px solid %s;", bg, bg),
         cluster_disp)
  } else NULL
  node_type <- if (!is.null(node) && !is.null(node$type)) node$type else slot$node_class
  type_colour <- ksl_type_color(node_type)
  # Hardware type is shown as a 4px left border (brand rule).  The node name
  # itself is white text inside a coloured pill so it is readable and the type
  # is instantly recognisable, like the Slurm state badge.
  slot_style <- sprintf("%s border-left-color:%s !important;", style, type_colour)
  name_style <- sprintf("color:#fff;background:%s;padding:1px 5px;border-radius:2px;text-shadow:none;min-width:0;width:fit-content;max-width:100%%;flex:0 1 auto;", type_colour)

  div(class = "ksl-ru",
    div(class = "ksl-ru-label", ru_labels),
    div(
      class = paste(classes, collapse = " "),
      style = slot_style,
      title = ksl_slot_tooltip(device_name, node, mode_value),
      onclick = sprintf("Shiny.setInputValue('node_click', '%s', {priority:'event'});",
                        ksl_js_string(device_name)),
      div(class = "ksl-slot-name", style = name_style, device_name),
      div(class = "ksl-slot-value",
          span(class = "ksl-slot-badge ksl-slot-state",
               style = sprintf("color:#fff;background:%s;border:1px solid %s;max-width:100%%;overflow:hidden;text-overflow:ellipsis;", look$colour, look$colour),
               look$text)),
      if (nzchar(subtitle)) div(class = "ksl-slot-sub", subtitle) else NULL,
      cluster_badge
    )
  )
}

#' Secondary line: context that helps without cluttering (job count, GPU count).
ksl_slot_subtitle <- function(node, mode) {
  if (is.null(node)) return("")
  if (identical(mode, "power_state")) {
    power <- tolower(ksl_or_dash(node$bmc$power_state, "unknown"))
    ssh_status <- ksl_or_dash(node$ssh$status, "not_attempted_power_unknown")
    if (identical(power, "on") && !identical(ssh_status, "reachable")) {
      return(paste("SSH", toupper(gsub("^ssh_|_", " ", ssh_status))))
    }
    if (identical(power, "off")) return("SSH NOT ATTEMPTED")
    return("")
  }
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
  if (mode %in% c("slurm", "health", "power_state")) {
    pal <- switch(mode,
      slurm       = KSL_SLURM_COLOURS,
      health      = KSL_HEALTH_COLOURS,
      power_state = c(ON = "#2E7D4F", OFF = "#1a1d24", UNKNOWN = "#4A5160"),
      KSL_SLURM_COLOURS)
    items <- lapply(names(pal), function(state) {
      label <- if (identical(mode, "slurm")) ksl_slurm_abbreviate(state) else state
      div(class = "ksl-legend-item",
        span(class = "ksl-legend-swatch",
             style = sprintf("background:%s;", pal[[state]])),
        span(label))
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
  if (is.null(maxv) || length(maxv) != 1 || !is.numeric(maxv)) return(NULL)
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
