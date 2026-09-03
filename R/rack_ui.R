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
#   * Colour is NEVER the only signal: every available value has a text label.
#     Unavailable metrics are omitted instead of showing failure clutter or a
#     fake zero.
#   * All values and labels come pre-computed from the backend `modes` field;
#     this file decides appearance only, never what a metric means.

RACK_MODE_LABELS <- c(
  overview     = "Overview",
  temperature  = "Thermal",
  power        = "Power Draw",
  cpu          = "CPU",
  gpu          = "GPU",
  slurm        = "Scheduler",
  health       = "Health",
  power_state  = "Power State"
)

# Visual reference used only when a rack has observed draw but no complete PDU
# electrical rating. It is shown as a reference (not reported as capacity).
COPS_RACK_POWER_REFERENCE_W <- 30000

# Continuous blue-to-red palette used by the rack thermal heatmap overlay.
COPS_THERMAL_HEATMAP_PALETTE <- grDevices::colorRampPalette(
  c("#2166ac", "#92c5de", "#ffffbf", "#f4a582", "#b2182b"))(101L)

#' Map a temperature fraction to a blue-to-red heatmap colour.
cops_thermal_heatmap_color <- function(frac) {
  if (!is.finite(frac)) frac <- 0
  frac <- max(0, min(1, frac))
  idx <- max(1L, min(101L, floor(frac * 100) + 1L))
  COPS_THERMAL_HEATMAP_PALETTE[idx]
}

# Node type colour vector is now loaded from R/color_scheme.R

#' Get the color for a cluster by its name (internal or display).
#' Reads user-configured colors from clusters.json first, then falls back
#' to the default palette, then to a hash-based color for unknown clusters.
cops_cluster_cfg_by_name <- function(cluster_name, cfg = NULL) {
  if (is.null(cluster_name) || length(cluster_name) == 0) return(NULL)
  cluster_name <- as.character(cluster_name[1])
  if (is.na(cluster_name) || !nzchar(cluster_name)) return(NULL)
  if (is.null(cfg)) cfg <- COPS_CLUSTERS_CFG
  id <- tolower(cluster_name)
  for (cl in cfg$clusters) {
    if (!is.null(cl$name) && tolower(cl$name) == id) return(cl)
  }
  NULL
}

cops_cluster_color <- function(cluster_name, cfg = NULL) {
  if (is.null(cluster_name) || length(cluster_name) == 0) return("#6b7280")
  cluster_name <- as.character(cluster_name[1])
  if (is.na(cluster_name) || !nzchar(cluster_name) ||
      tolower(cluster_name) == "unassigned") return("#6b7280")
  # Case-insensitive lookup in user-configured clusters.json ONLY.
  # No hardcoded palette. No hash fallback. Config is the single source.
  if (is.null(cfg)) cfg <- COPS_CLUSTERS_CFG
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
  available <- setdiff(COPS_CLUSTER_PALETTE, used)
  if (length(available) > 0) return(available[1])
  COPS_CLUSTER_PALETTE[(sum(utf8ToInt(id)) %% length(COPS_CLUSTER_PALETTE)) + 1L]
}

#' Get the color for a node type (gpu, cpu, headnode, storage, etc.).
#' Used for the left border bar on rack slots.
cops_type_color <- function(node_type) {
  if (is.null(node_type) || length(node_type) == 0) return(COPS_TYPE_COLOURS[["unknown"]])
  node_type <- as.character(node_type[1])
  if (is.na(node_type) || !nzchar(node_type)) return(COPS_TYPE_COLOURS[["unknown"]])
  t <- tolower(node_type)
  if (t %in% names(COPS_TYPE_COLOURS)) return(COPS_TYPE_COLOURS[[t]])
  COPS_TYPE_COLOURS[["unknown"]]
}

#' Darken a hex colour by multiplying each channel by factor (0..1).
cops_darken_color <- function(col, factor = 0.7) {
  rgb <- tryCatch(col2rgb(col, alpha = FALSE), error = function(e) NULL)
  if (is.null(rgb)) return(col)
  rgb <- as.integer(pmin(255, pmax(0, rgb * factor)))
  grDevices::rgb(rgb[1], rgb[2], rgb[3], maxColorValue = 255)
}

# Continuous metric and Slurm colours are now in R/color_scheme.R

#' Slurm state colours. Text is always shown alongside (rule 15).
COPS_SLURM_COLOURS <- cops_load_named_colors("slurm", COPS_SLURM_DEFAULTS)

#' Resolve a compound Slurm state label to the single state that should drive
#' colour and short text.  DOWN and FAIL/FAILING take precedence, then drain,
#' then RESERVE/PLANNED, then the base.  This means MIXED+DRAIN -> DRAIN and
#' DOWN+DRAIN -> DOWN, so the visible label is one state, not base+flag.
cops_slurm_lookup <- function(label) {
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
  if (nzchar(base) && base %in% names(COPS_SLURM_COLOURS)) return(base)
  flag <- toupper(gsub("[+*].*$", "", gsub("^[^+]*\\+", "", label)))
  if (nzchar(flag) && flag %in% names(COPS_SLURM_COLOURS)) return(flag)
  "UNKNOWN"
}

#' Colour for a compound Slurm state (global palette used by rack and node UI).
cops_slurm_color <- function(label) {
  COPS_SLURM_COLOURS[[cops_slurm_lookup(label)]]
}

#' 3-letter abbreviations for the rack/state pills so long labels fit in slots.
COPS_SLURM_ABBREVIATIONS <- list(
  IDLE = "IDL", MIXED = "MXD", "MIXED-" = "PLN", PLANNED = "PLN",
  ALLOCATED = "ALC",
  DRAIN = "DRN", DRAINING = "DRG", DRAINED = "DRD",
  DOWN = "DWN", FAIL = "FAL", FAILING = "FLG",
  RESERVED = "RSV", COMPLETING = "COM", UNKNOWN = "UNK",
  "NOT COLLECTED" = "N/C",
  OFF = "OFF", "NO DATA" = "N/D"
)

cops_slurm_abbreviate <- function(state) {
  if (is.null(state) || !nzchar(as.character(state))) return("UNK")
  key <- toupper(as.character(state))
  ab <- COPS_SLURM_ABBREVIATIONS[[key]]
  if (!is.null(ab)) return(ab)
  toupper(substr(key, 1, 3))
}

# Health colours are now in R/color_scheme.R

#' Safely extract one scalar from a rack snapshot field.
#'
#' Collection metrics may be plain scalars or `{value,status,unit}` wrappers.
#' Rack rendering must never coerce a status/list wrapper into text or a
#' number because one malformed node otherwise aborts the complete rack page.
cops_rack_scalar <- function(value, default = "") {
  if (is.null(value) || length(value) == 0L) return(as.character(default))
  if (is.list(value)) {
    value <- value[["value", exact = TRUE]]
    if (is.null(value)) return(as.character(default))
  }
  if (is.list(value) || length(value) == 0L) return(as.character(default))
  scalar <- as.character(value[[1L]])
  if (is.na(scalar) || !nzchar(trimws(scalar))) as.character(default) else trimws(scalar)
}

#' Resolve the physical operating state used by every Rack View mode.
#'
#' A current BMC power result is authoritative. When BMC power is unavailable,
#' positive SSH or scheduler evidence prevents a live node being mislabeled
#' OFF. A node with no positive evidence and only failed/missing sources is
#' considered offline for the physical rack display. This display
#' classification is never used by the power-operation interlock.
cops_rack_node_operating_state <- function(node) {
  if (is.null(node) || !is.list(node)) return("offline")

  power <- tolower(cops_rack_scalar(node$bmc$power_state,
                                    cops_rack_scalar(node$power, "unknown")))
  if (identical(power, "off")) return("off")
  if (identical(power, "on")) return("on")

  ssh_status <- tolower(cops_rack_scalar(node$ssh$status,
                                         cops_rack_scalar(node$ssh_status, "")))
  # These failures still prove the operating system or TCP stack answered.
  if (ssh_status %in% c("reachable", "authentication_failed", "host_key_error",
                        "connection_refused")) return("on")

  slurm_state <- toupper(cops_rack_scalar(node$slurm$state, "UNKNOWN"))
  slurm_source <- tolower(cops_rack_scalar(node$slurm$source_state,
    cops_rack_scalar(node$sources$slurm$state, cops_rack_scalar(node$slurm$status, ""))))
  slurm_alive <- nzchar(slurm_state) &&
    !grepl("UNKNOWN|DOWN|FAIL|NOT_RESPONDING|POWER_DOWN", slurm_state) &&
    slurm_source %in% c("collected", "ok", "done")
  if (slurm_alive) return("on")

  bmc_status <- tolower(cops_rack_scalar(node$bmc$status,
                                         cops_rack_scalar(node$sources$ipmi$state, "")))
  if (identical(bmc_status, "ok") || identical(bmc_status, "collected")) {
    return("unknown")
  }

  no_ssh_evidence <- !nzchar(ssh_status) || ssh_status %in% c(
    "unreachable", "timeout", "network_unreachable", "dns_failure",
    "service_error", "not_attempted_power_unknown", "not_attempted_powered_off",
    "missing", "failed", "stale")
  slurm_offline <- !nzchar(slurm_state) ||
    grepl("UNKNOWN|DOWN|FAIL|NOT_RESPONDING|POWER_DOWN", slurm_state) ||
    !slurm_source %in% c("collected", "ok", "done")
  bmc_unavailable <- power %in% c("unknown", "bmc_unreachable", "") ||
    bmc_status %in% c("", "missing", "failed", "stale", "bmc_unreachable",
                      "missing_bmc", "not_configured")
  if (no_ssh_evidence && slurm_offline && bmc_unavailable) return("offline")
  "unknown"
}

#' Upper bounds for the continuous scales. Configurable rather than magic
#' numbers scattered through the drawing code.
COPS_SCALE_MAX <- list(temperature = 45, power = 2000, cpu = 100, gpu = 100)

#' Pick a protocol badge for an uncollected slot.
#' Returns SSH if the node is SSH-reachable, BMC if the BMC has a
#' known power state, otherwise OFF.
cops_slot_protocol_badge <- function(node) {
  if (is.null(node) || !is.list(node)) return("OFF")

  ssh <- node$ssh
  if (!is.null(ssh) && !is.null(ssh$status)) {
    if (identical(cops_rack_scalar(ssh$status), "reachable")) return("SSH")
  }

  bmc <- node$bmc
  if (!is.null(bmc) && is.list(bmc)) {
    ps <- tolower(cops_rack_scalar(bmc$power_state))
    st <- tolower(cops_rack_scalar(bmc$status))
    if (identical(ps, "on") || identical(ps, "off") ||
        identical(st, "ok")) {
      return("BMC")
    }
  }

  if (identical(cops_rack_node_operating_state(node), "on")) return("SLURM")

  "OFF"
}

#' Resolve the scheduler mode from the canonical node record.
#'
#' New snapshots include a convenience `modes$slurm` wrapper, but the
#' canonical scheduler observation remains `node$slurm`.  Sessions can briefly
#' encounter a mixed-version cache after a deployment or Time Machine switch;
#' requiring the wrapper in that situation made otherwise-current Slurm labels
#' disappear from every rack.  Prefer a valid wrapper, then rebuild it only
#' from a positively current canonical observation.  Missing/failed/unknown
#' scheduler evidence remains unavailable and is never presented as live.
cops_rack_slurm_mode <- function(node) {
  if (is.null(node) || !is.list(node)) return(NULL)

  wrapped <- if (is.list(node$modes)) node$modes$slurm else NULL
  if (is.list(wrapped) && identical(tolower(cops_rack_scalar(wrapped$status)), "ok") &&
      nzchar(cops_rack_scalar(wrapped$label))) return(wrapped)

  slurm <- if (is.list(node$slurm)) node$slurm else list()
  state <- toupper(cops_rack_scalar(slurm$state))
  status <- tolower(cops_rack_scalar(slurm$status))
  source_state <- tolower(cops_rack_scalar(
    slurm$source_state,
    cops_rack_scalar(node$sources$slurm$state, status)
  ))
  current <- status %in% c("ok", "collected", "done") ||
    source_state %in% c("ok", "collected", "done")
  unavailable <- !nzchar(state) || grepl("^(UNKNOWN|NOT[ _]COLLECTED|NO[ _]DATA)$", state)
  if (!current || unavailable) return(wrapped)

  list(value = NULL, status = "ok", label = state, source = "slurm",
       collected_at = slurm$collected_at)
}

#' Resolve a slot's fill colour and display text from the backend mode value.
cops_slot_appearance <- function(mode_value, mode, node = NULL) {
  operating_state <- cops_rack_node_operating_state(node)
  if (operating_state %in% c("off", "offline")) {
    return(list(colour = "#1a1d24",
                text = if (identical(mode, "power_state")) "OFF" else "",
                unavailable = TRUE,
                off = TRUE, inferred_offline = identical(operating_state, "offline")))
  }
  if (is.null(mode_value) || !is.list(mode_value)) {
    return(list(colour = "#3a4150", text = "", unavailable = TRUE))
  }

  status <- if (is.null(mode_value$status)) "unknown" else as.character(mode_value$status)
  if (length(status) > 1) status <- status[1]
  label  <- if (is.null(mode_value$label)) "" else as.character(mode_value$label)
  if (length(label) > 1) label <- paste(label, collapse = " ")

  # OFF nodes: dark background with clear OFF label
  if (identical(status, "off")) {
    return(list(colour = "#1a1d24",
                text = if (identical(mode, "power_state")) "OFF" else "",
                unavailable = TRUE, off = TRUE))
  }

  # not_applicable (e.g. GPU on CPU nodes)
  if (identical(status, "not_applicable")) {
    return(list(colour = "#2a2f3a", text = "", unavailable = TRUE))
  }

  # Unavailable metrics retain neutral styling and diagnostic tooltip detail,
  # but do not add MISSING/FAILED/error badges to the physical rack.
  if (!identical(status, "ok")) {
    return(list(colour = "#343b48", text = "", unavailable = TRUE))
  }

  if (identical(mode, "bare_metal")) {
    if (is.null(node) || is.null(node$cluster) || !nzchar(as.character(node$cluster))) {
      return(list(colour = "#6b7280", text = "—", unavailable = TRUE))
    }
    cl <- cops_cluster_cfg_by_name(node$cluster)
    if (is.null(cl) || tolower(cl$kind %||% "slurm") == "slurm") {
      return(list(colour = "#6b7280", text = "—", unavailable = TRUE))
    }
    colour <- cops_cluster_color(node$cluster)
    text <- cops_cluster_display(node$cluster)
    if (!nzchar(text)) text <- "—"
    return(list(colour = colour, text = text, unavailable = FALSE))
  }
  if (identical(mode, "slurm")) {
    # Show one state, not base+flag.  The effective state (DOWN, DRAIN, etc.)
    # drives both the colour and the text, so MIXED+DRAIN renders as DRAIN.
    lookup <- cops_slurm_lookup(label)
    colour <- cops_slurm_color(label)
    return(list(colour = colour, text = cops_slurm_abbreviate(lookup), unavailable = FALSE))
  }
  if (identical(mode, "health")) {
    colour <- COPS_HEALTH_COLOURS[["UNKNOWN"]]
    if (nzchar(label) && (label %in% names(COPS_HEALTH_COLOURS))) {
      colour <- COPS_HEALTH_COLOURS[[label]]
    }
    return(list(colour = colour, text = if (nzchar(label)) label else "UNKNOWN",
                unavailable = FALSE))
  }
  if (identical(mode, "power_state")) {
    pst <- tolower(label)
    colour <- cops_power_state_color(pst)
    return(list(colour = colour, text = toupper(label), unavailable = (pst == "off"),
                off = (pst == "off")))
  }
  value <- mode_value$value
  if (is.null(value) || !is.numeric(value)) {
    return(list(colour = "#343b48", text = "", unavailable = TRUE))
  }
  maxv <- COPS_SCALE_MAX[[mode]]
  if (is.null(maxv)) maxv <- 100
  minv <- if (identical(mode, "temperature")) 18 else 0
  frac <- (value - minv) / (maxv - minv)
  list(colour = cops_metric_color(mode, frac), text = label, unavailable = FALSE)
}

# --- rendering --------------------------------------------------------------

COPS_UNIT_PX <- 17  # pixel height of one rack unit

#' Escape a string for safe inclusion in a JS string literal.
cops_js_string <- function(x) {
  x <- gsub("\\\\", "\\\\\\\\", as.character(x))
  x <- gsub("'", "\\\\'", x)
  gsub("[\r\n]", "", x)
}

cops_render_vertical_pdu <- function(pdu) {
  configured <- any(nzchar(vapply(
    pdu[c("device", "amps", "voltage", "phase", "feed", "label")],
    cops_or_dash, "", dash = ""
  )))
  amps <- cops_or_dash(pdu$amps, "")
  amps_number <- suppressWarnings(as.numeric(amps))
  tone <- if (is.finite(amps_number) && amps_number >= 60) "high" else
    if (is.finite(amps_number) && amps_number > 0) "standard" else "unknown"
  rating <- if (nzchar(amps)) paste0(amps, "A") else "AMP —"
  voltage <- if (nzchar(cops_or_dash(pdu$voltage, ""))) paste0(pdu$voltage, "V") else ""
  phase <- if (nzchar(cops_or_dash(pdu$phase, ""))) paste0(pdu$phase, "PH") else ""
  feed <- cops_or_dash(pdu$feed, "")
  device <- cops_or_dash(pdu$device, "")
  label <- cops_or_dash(pdu$label, sprintf("PDU %s", pdu$slot))
  detail <- paste(Filter(nzchar, c(
    sprintf("%s / vertical bay %s", pdu$rack, pdu$slot),
    if (nzchar(device)) paste("Device:", device) else "Unassigned bay",
    if (nzchar(amps)) paste("Rating:", rating) else "Rated amperage not set",
    if (nzchar(voltage)) paste("Voltage:", voltage) else "",
    if (nzchar(phase)) paste("Phase:", phase) else "",
    if (nzchar(feed)) paste("Feed:", feed) else ""
  )), collapse = "\n")
  payload <- sprintf("%s|%s", cops_js_string(pdu$rack), as.integer(pdu$slot))
  tags$button(
    type = "button",
    class = paste("cops-vertical-pdu", paste0("is-", tone),
                  if (configured) "is-configured" else "is-empty"),
    title = detail,
    `aria-label` = gsub("\n", ". ", detail, fixed = TRUE),
    onclick = sprintf("Shiny.setInputValue('rack_pdu_slot_click','%s',{priority:'event'});", payload),
    span(class = "cops-vertical-pdu-rating", rating),
    span(class = "cops-vertical-pdu-name", if (nzchar(device)) device else label),
    span(class = "cops-vertical-pdu-meta",
         paste(Filter(nzchar, c(feed, voltage, phase)), collapse = " ")),
    if (!configured) shiny::icon("plus") else NULL
  )
}

cops_render_vertical_pdu_rail <- function(pdu_slots, side, rack_height) {
  selected <- Filter(function(pdu) identical(pdu$side, side), pdu_slots %||% list())
  div(class = paste("cops-vertical-pdu-rail", paste0("is-", side)),
      style = sprintf("--cops-pdu-rail-height:%dpx;", rack_height * COPS_UNIT_PX + 8L),
      lapply(selected, cops_render_vertical_pdu))
}

#' Render one rack as HTML.
#'
#' @param rack   Backend rack object (slots, height, power_w, ...).
#' @param nodes  Named list of normalized node objects.
#' @param mode   Active rack mode.
cops_overview_badges <- function(node) {
  off_result <- list(
    badges = list(list(text = "OFF", colour = "#1a1d24", kind = "power-state")),
    colour = "#1a1d24")
  if (is.null(node) || !is.list(node)) {
    return(off_result)
  }
  operating_state <- cops_rack_node_operating_state(node)
  if (!identical(operating_state, "on")) return(off_result)

  badges <- list(list(text = "ON", colour = "#2E7D4F", kind = "power-state"))

  power <- if (!is.null(node$modes)) node$modes$power else NULL
  if (is.list(power) && identical(cops_rack_scalar(power$status), "ok") &&
      is.numeric(power$value) && length(power$value) && is.finite(power$value[[1L]])) {
    look <- cops_slot_appearance(power, "power", node)
    if (!isTRUE(look$unavailable)) {
      watts <- format(round(as.numeric(power$value[[1L]])), trim = TRUE, scientific = FALSE)
      badges[[length(badges) + 1L]] <- list(
        text = paste0(watts, "W"), colour = look$colour, kind = "power")
    }
  }

  scheduler <- cops_rack_slurm_mode(node)
  if (is.list(scheduler) && identical(cops_rack_scalar(scheduler$status), "ok")) {
    look <- cops_slot_appearance(scheduler, "slurm", node)
    if (!isTRUE(look$unavailable) && nzchar(cops_rack_scalar(look$text, ""))) {
      badges[[length(badges) + 1L]] <- list(
        text = look$text, colour = look$colour, kind = "slurm")
    }
  }

  specs <- list(
    list(mode = "cpu", prefix = "CPU"),
    list(mode = "gpu", prefix = "GPU")
  )
  for (spec in specs) {
    m <- spec$mode
    mv <- if (!is.null(node$modes) && !is.null(node$modes[[m]])) node$modes[[m]] else NULL
    if (!is.list(mv) || !identical(cops_rack_scalar(mv$status), "ok") ||
        !is.numeric(mv$value) || !length(mv$value) || !is.finite(mv$value[[1L]])) next
    look <- cops_slot_appearance(mv, m, node)
    label <- cops_rack_scalar(mv$label, "")
    if (!nzchar(label) || isTRUE(look$unavailable)) next
    badges[[length(badges) + 1L]] <- list(
      text = paste(spec$prefix, label), colour = look$colour, kind = m)
  }
  list(badges = badges, colour = "#2E7D4F")
}

cops_rack_thermal_overlay <- function(slots, nodes, rack_height) {
  dots <- lapply(slots, function(slot) {
    if (!isTRUE(slot$is_origin) || !isTRUE(slot$is_server)) return(NULL)
    device_name <- if (!is.null(slot$device) && is.character(slot$device) && length(slot$device) == 1) slot$device else ""
    resolved_name <- cops_resolve_node(device_name, nodes)
    node <- if (!is.null(resolved_name)) nodes[[resolved_name]] else NULL
    mode_value <- if (!is.null(node) && is.list(node$modes) && "temperature" %in% names(node$modes)) {
      node$modes$temperature
    } else NULL
    value <- if (is.list(mode_value) &&
                 identical(cops_rack_scalar(mode_value$status), "ok") &&
                 is.numeric(mode_value$value) && length(mode_value$value)) {
      suppressWarnings(as.numeric(mode_value$value[1L]))
    } else NA_real_
    frac <- if (is.finite(value)) max(0, min(1, (value - 18) / (45 - 18))) else 0
    col <- cops_thermal_heatmap_color(frac)
    rgb <- grDevices::col2rgb(col)[, 1L]
    alpha <- 0.2 + 0.6 * frac
    size <- 20 + 60 * frac
    pct <- 100 * (rack_height - slot$ru + slot$height / 2) / rack_height
    center <- sprintf("rgba(%d,%d,%d,%.2f)", rgb[1L], rgb[2L], rgb[3L], alpha)
    edge   <- sprintf("rgba(%d,%d,%d,0)", rgb[1L], rgb[2L], rgb[3L])
    style <- sprintf("position:absolute;top:%.2f%%;left:50%%;transform:translate(-50%%,-50%%);width:%.2f%%;height:0;padding-bottom:%.2f%%;border-radius:50%%;background:radial-gradient(circle,%s 0%%,%s 70%%);mix-blend-mode:screen;pointer-events:none;", pct, size, size, center, edge)
    div(style = style)
  })
  dots <- Filter(Negate(is.null), dots)
  if (length(dots) < 2L) return(NULL)
  div(class = "cops-rack-thermal-overlay",
      style = "position:absolute;inset:0;z-index:1;pointer-events:none;",
      dots)
}

cops_rack_hai_value <- function(node, mode) {
  mv <- if (!is.null(node) && is.list(node$modes) && mode %in% names(node$modes)) {
    node$modes[[mode]]
  } else NULL
  if (is.list(mv) && identical(cops_rack_scalar(mv$status), "ok") &&
      is.numeric(mv$value) && length(mv$value) && is.finite(mv$value[[1L]])) {
    as.numeric(mv$value[[1L]])
  } else NA_real_
}

cops_rack_thermal_hai <- function(rack, nodes) {
  slots <- rack$slots %||% list()
  server_slots <- Filter(function(s) isTRUE(s$is_origin) && isTRUE(s$is_server), slots)
  if (length(server_slots) == 0) return(NULL)
  node_names <- vapply(server_slots, function(s) {
    d <- if (!is.null(s$device) && is.character(s$device) && length(s$device) == 1) s$device[1L] else ""
    r <- cops_resolve_node(d, nodes)
    if (is.null(r)) "" else r
  }, character(1))
  valid <- nzchar(node_names)
  if (!any(valid)) return(NULL)
  uniq <- unique(node_names[valid])
  trend <- tryCatch(cops_snapshot_node_trend(uniq), error = function(e) data.frame())
  vals <- data.frame(
    i = seq_along(server_slots),
    ru = vapply(server_slots, function(s) as.integer(cops_or_dash(s$ru, 0L)), integer(1)),
    height = vapply(server_slots, function(s) as.integer(cops_or_dash(s$height, 1L)), integer(1)),
    node = node_names,
    T = NA_real_,
    load = NA_real_,
    power = NA_real_,
    gpu = NA_real_,
    dTdt = 0,
    stringsAsFactors = FALSE
  )
  for (i in seq_len(nrow(vals))) {
    if (!nzchar(vals$node[i])) next
    node <- nodes[[vals$node[i]]]
    vals$T[i] <- cops_rack_hai_value(node, "temperature")
    vals$load[i] <- cops_rack_hai_value(node, "cpu")
    vals$gpu[i] <- cops_rack_hai_value(node, "gpu")
    vals$power[i] <- cops_rack_hai_value(node, "power")
    if (!is.finite(vals$load[i]) && is.finite(vals$gpu[i])) vals$load[i] <- vals$gpu[i]
  }
  if (nrow(trend)) {
    latest <- trend[trend$rank == 1L, , drop = FALSE]
    prev <- trend[trend$rank == 2L, , drop = FALSE]
    for (i in seq_len(nrow(vals))) {
      nm <- vals$node[i]
      if (!nzchar(nm)) next
      l <- latest[latest$node == nm, , drop = FALSE]
      if (nrow(l)) {
        if (!is.finite(vals$T[i])) vals$T[i] <- l$inlet_temp_c[1L]
        if (!is.finite(vals$load[i])) vals$load[i] <- l$cpu_pct[1L]
        if (!is.finite(vals$gpu[i])) vals$gpu[i] <- l$gpu_util_pct[1L]
        if (!is.finite(vals$power[i])) vals$power[i] <- l$power_w[1L]
      }
      p <- prev[prev$node == nm, , drop = FALSE]
      if (nrow(l) && nrow(p)) {
        dt_min <- (l$observed_epoch[1L] - p$observed_epoch[1L]) / 60
        if (is.finite(dt_min) && dt_min > 0) {
          vals$dTdt[i] <- (l$inlet_temp_c[1L] - p$inlet_temp_c[1L]) / dt_min
        }
      }
    }
  }
  T_supply <- if (any(is.finite(vals$T))) min(vals$T[is.finite(vals$T)]) else 18
  vals$T <- pmax(vals$T, T_supply, na.rm = TRUE)
  vals$T_below <- T_supply
  for (i in seq_len(nrow(vals))) {
    below_ru <- vals$ru[i] - vals$height[i]
    below_idx <- which(vals$ru == below_ru & vals$i != vals$i[i] & nzchar(vals$node))
    if (length(below_idx)) vals$T_below[i] <- vals$T[below_idx[1L]]
  }
  w1 <- 1.0; w2 <- 2.0; w3 <- 0.5; w4 <- 0.1; w5 <- 0.0005
  vals$Load_i <- pmax(vals$load, vals$gpu, 0, na.rm = TRUE)
  vals$Power_i <- pmax(vals$power, 0, na.rm = TRUE)
  vals$HAI <- with(vals,
    w1 * (T - T_supply) +
      w2 * dTdt +
      w3 * (T - T_below) +
      w4 * Load_i +
      w5 * Power_i)
  vals$T_future <- with(vals, T + dTdt * 30)
  vals$prob <- pmin(100, pmax(0, 50 + 5 * (vals$T_future - 28), na.rm = TRUE))
  vals$class <- with(vals, ifelse(
    T_future > 28 & dTdt > 0.05 & HAI > 10,
    "hotspot",
    ifelse(
      dTdt > 0.2 & HAI > 5,
      "accumulating",
      ifelse(
        T > 27 & HAI > 3,
        "current",
        "ok"
      )
    )
  ))
  vals$class[is.na(vals$class)] <- "ok"
  vals$prob[!is.finite(vals$prob)] <- 0
  vals$T_future[!is.finite(vals$T_future)] <- vals$T[!is.finite(vals$T_future)]
  vals[order(vals$ru), , drop = FALSE]
}

cops_rack_thermal_hai_ui <- function(rack, nodes) {
  vals <- cops_rack_thermal_hai(rack, nodes)
  if (is.null(vals) || !nrow(vals)) return(NULL)
  alerts <- vals[!is.na(vals$class) & vals$class != "ok", , drop = FALSE]
  if (!nrow(alerts)) return(NULL)
  alerts <- alerts[order(alerts$ru), , drop = FALSE]
  groups <- list()
  current <- NULL
  for (i in seq_len(nrow(alerts))) {
    row <- alerts[i, , drop = FALSE]
    row_class <- as.character(row$class)
    if (is.na(row_class)) next
    if (is.null(current) ||
        is.na(current$class) ||
        current$class != row_class ||
        is.na(as.integer(row$ru)) ||
        as.integer(row$ru) != current$ru_next) {
      if (!is.null(current)) groups[[length(groups) + 1]] <- current
      current <- list(
        class = row_class,
        min_ru = as.integer(row$ru - row$height + 1),
        max_ru = as.integer(row$ru),
        ru_next = as.integer(row$ru + 1),
        T = as.numeric(row$T),
        dTdt = as.numeric(row$dTdt),
        prob = as.numeric(row$prob),
        HAI = as.numeric(row$HAI)
      )
    } else {
      current$max_ru <- as.integer(row$ru)
      current$ru_next <- as.integer(row$ru + 1)
      current$T <- max(current$T, as.numeric(row$T), na.rm = TRUE)
      current$dTdt <- max(current$dTdt, as.numeric(row$dTdt), na.rm = TRUE)
      current$prob <- max(current$prob, as.numeric(row$prob), na.rm = TRUE)
      current$HAI <- max(current$HAI, as.numeric(row$HAI), na.rm = TRUE)
    }
  }
  if (!is.null(current)) groups[[length(groups) + 1]] <- current
  class_label <- c(hotspot = "Predicted hotspot", accumulating = "Accumulating heat", current = "Current heat")
  class_color <- c(hotspot = "#b2182b", accumulating = "#f4a582", current = "#f4d35e")
  items <- lapply(groups, function(g) {
    label <- class_label[[g$class]]
    extra <- switch(g$class,
      hotspot = sprintf("%d%%", round(g$prob)),
      accumulating = sprintf("+%.1f°C/min", g$dTdt),
      current = sprintf("%.0f°C", g$T),
      ""
    )
    div(class = "cops-rack-prediction-item",
        style = sprintf("margin:3px 0;padding:4px 6px;border-radius:4px;background:%s22;border-left:3px solid %s;color:%s;font-size:10px;line-height:1.3;",
                        class_color[[g$class]], class_color[[g$class]], class_color[[g$class]]),
        div(style = "font-weight:600;", label),
        div(sprintf("RU %d-%d", g$min_ru, g$max_ru)),
        div(style = "opacity:0.9;", extra))
  })
  div(class = "cops-rack-prediction-strip", style = "min-width:0;overflow:hidden;padding:4px 0;",
      div(style = "font-size:10px;font-weight:600;color:#555;margin-bottom:4px;", "Predictions"),
      items)
}

cops_render_rack <- function(rack, nodes, mode = "overview") {
  if (is.null(rack)) return(div(class = "cops-empty", "No rack selected"))
  slots <- rack$slots
  if (is.null(slots) || length(slots) == 0) {
    return(div(class = "cops-empty", "Rack has no configured units"))
  }

  rows <- lapply(slots, function(slot) {
    # Non-origin rows of a multi-RU device are skipped: the origin row is
    # drawn tall enough to cover them.
    if (!isTRUE(slot$is_origin)) return(NULL)
    cops_render_slot(slot, nodes, mode, rack$rack)
  })
  rows <- Filter(Negate(is.null), rows)
  pdu_slots <- rack$pdu_slots %||% cops_rack_pdu_slots(rack$rack)
  rack_height <- as.integer(cops_safe_num(rack$height, RACK_DEFAULT_HEIGHT))

  if (identical(mode, "temperature")) {
    thermal_overlay <- cops_rack_thermal_overlay(slots, nodes, rack_height)
    prediction_strip <- cops_rack_thermal_hai_ui(rack, nodes)
    rack_style <- "position:relative;overflow:hidden;"
    chassis_style <- if (!is.null(prediction_strip)) "grid-template-columns: 30px minmax(0, 1fr) 30px 120px;" else NULL
  } else {
    thermal_overlay <- NULL
    prediction_strip <- NULL
    rack_style <- ""
    chassis_style <- NULL
  }

  div(class = "cops-rack-wrap",
    div(class = "cops-rack-header",
      div(class = "cops-rack-name", rack$rack),
      cops_rack_power_header_ui(rack)
    ),
    div(class = "cops-rack-chassis", style = chassis_style,
      cops_render_vertical_pdu_rail(pdu_slots, "left", rack_height),
      div(class = "cops-rack", style = rack_style, rows, thermal_overlay),
      cops_render_vertical_pdu_rail(pdu_slots, "right", rack_height),
      if (!is.null(prediction_strip)) prediction_strip else NULL
    )
  )
}

#' Sum configured PDU apparent-power ratings for a rack.
#'
#' A rating is used only when current, voltage, and phase are all explicit.
#' Missing electrical evidence is never silently filled with a site default.
cops_rack_pdu_capacity_w <- function(rack) {
  slots <- rack$pdu_slots %||% list()
  if (!length(slots)) return(NA_real_)
  ratings <- vapply(slots, function(pdu) {
    amps <- suppressWarnings(as.numeric(cops_rack_scalar(pdu$amps, "")))
    volts <- suppressWarnings(as.numeric(cops_rack_scalar(pdu$voltage, "")))
    phase <- cops_rack_scalar(pdu$phase, "")
    if (!is.finite(amps) || !is.finite(volts) || !(phase %in% c("1", "3"))) {
      return(NA_real_)
    }
    amps * volts * if (identical(phase, "3")) sqrt(3) else 1
  }, numeric(1))
  ratings <- ratings[is.finite(ratings) & ratings > 0]
  if (!length(ratings)) NA_real_ else sum(ratings)
}

#' Always-visible rack-header draw summary (replaces the former info hover).
cops_rack_power_header_ui <- function(rack) {
  draw <- cops_safe_num(rack$power_w, NA_real_)
  reporting <- as.integer(cops_safe_num(rack$power_servers_reporting, 0))
  missing <- as.integer(cops_safe_num(rack$power_servers_missing, 0))
  expected <- reporting + missing
  if (!is.finite(draw) || reporting < 1L) {
    return(div(class = "cops-rack-power-summary is-unavailable",
               span(class = "cops-rack-power-label", "DRAW —")))
  }

  rated <- cops_rack_pdu_capacity_w(rack)
  scale <- if (is.finite(rated) && rated > 0) rated else COPS_RACK_POWER_REFERENCE_W
  scale_kind <- if (is.finite(rated) && rated > 0) "rated" else "reference"
  percent <- max(0, min(100, 100 * draw / scale))
  coverage <- if (expected > 0L) sprintf("%d/%d", reporting, expected) else ""
  detail <- if (identical(scale_kind, "rated")) {
    sprintf("%.2f kW observed of %.1f kW configured PDU rating", draw / 1000, scale / 1000)
  } else {
    sprintf("%.2f kW observed; %.0f kW visual reference because PDU capacity is incomplete",
            draw / 1000, scale / 1000)
  }

  div(class = paste("cops-rack-power-summary", paste0("is-", scale_kind)),
      `aria-label` = paste(detail, if (nzchar(coverage)) paste0("; ", coverage, " servers reporting") else ""),
    span(class = "cops-rack-power-reading",
         span(class = "cops-rack-power-label", "DRAW"),
         span(class = "cops-rack-power-value", sprintf("%.2f kW", draw / 1000))),
    div(class = "cops-rack-power-track", role = "progressbar",
        `aria-valuenow` = round(draw), `aria-valuemin` = 0, `aria-valuemax` = round(scale),
      div(class = "cops-rack-power-fill",
          style = sprintf("width:%.2f%%;%s", percent,
                          cops_progress_fill_style(percent / 100)))
    ),
    if (nzchar(coverage)) span(class = "cops-rack-power-coverage", coverage) else NULL
  )
}

#' Summary line under the rack name: total power with its coverage.
#'
#' Coverage matters: "12.8 kW" from 3 of 13 servers is not the rack total, and
#' presenting it as such would mislead capacity decisions (rules 12, 45).
cops_rack_summary_text <- function(rack) {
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

cops_render_slot <- function(slot, nodes, mode, rack_name = "") {
  ru     <- slot$ru
  height <- if (is.null(slot$height)) 1 else slot$height
  style  <- sprintf("height:%dpx;", height * COPS_UNIT_PX)
  bottom <- ru - height + 1
  ru_numbers <- ru:bottom
  ru_labels <- lapply(ru_numbers, function(u) span(sprintf("U%02d", u)))

  # --- empty unit ---
  if (identical(slot$kind, "empty")) {
    payload <- sprintf("%s|%d|%d", cops_js_string(rack_name), ru, height)
    return(div(class = "cops-ru",
      div(class = "cops-ru-label", ru_labels),
      div(class = "cops-slot cops-slot-empty",
          style = style,
          role = "button",
          tabindex = "0",
          `aria-label` = sprintf("Commission unit U%02d", ru),
          title = "Click to commission this unit (press Enter)",
          onclick = sprintf("Shiny.setInputValue('rack_commission','%s',{priority:'event'}); return false;", payload),
          onkeydown = "if(event.key==='Enter'||event.key===' '){event.preventDefault();this.click();}",
          icon("plus"))
    ))
  }

  # --- infrastructure: visually distinct but still clickable for editing ---
  if (!isTRUE(slot$is_server)) {
    kindclass <- paste0("cops-slot-", gsub("_", "-", slot$kind, fixed = TRUE))
    device_name <- if (!is.null(slot$device) && is.character(slot$device) && length(slot$device) == 1) slot$device else ""
    cluster_disp <- if (cops_cluster_exists(slot$cluster)) cops_cluster_display(slot$cluster) else ""
    cc_infra <- cops_cluster_color(slot$cluster)
    cluster_tag <- if (nzchar(cluster_disp) && !is.null(slot$cluster) &&
                       nzchar(slot$cluster) && slot$cluster != "unassigned") {
      bg <- cops_darken_color(cc_infra)
      span(class = "cops-slot-badge cops-slot-cluster",
           title = sprintf("Cluster: %s", cluster_disp),
           style = sprintf("color:#fff;background:%s;border:1px solid %s;", bg, bg),
           cluster_disp)
    } else NULL
    type_colour <- cops_type_color(slot$kind)
    # Infrastructure type is shown by a coloured left border and a coloured
    # node-name pill; the type label itself is removed to avoid duplication.
    infra_style <- sprintf("%s border-left: 4px solid %s;", style, type_colour)
    name_style <- sprintf("color:#fff;background:%s;padding:1px 5px;border-radius:2px;text-shadow:none;width:max-content;max-width:none;flex:0 0 auto;", type_colour)
    return(div(class = "cops-ru",
      div(class = "cops-ru-label", ru_labels),
      div(class = paste("cops-slot cops-slot-infra", kindclass), style = infra_style,
        role = if (nzchar(device_name)) "button" else NULL,
        tabindex = if (nzchar(device_name)) "0" else NULL,
        `aria-label` = if (nzchar(device_name)) sprintf("%s %s", slot$kind, device_name) else NULL,
        onclick = if (nzchar(device_name))
          sprintf("Shiny.setInputValue('node_click', '%s', {priority:'event'});",
                  cops_js_string(device_name)) else NULL,
        onkeydown = if (nzchar(device_name)) "if(event.key==='Enter'||event.key===' '){event.preventDefault();this.click();}" else NULL,
        div(class = "cops-slot-name cops-slot-hostname", title = device_name,
            style = name_style, slot$device),
        cluster_tag
      )
    ))
  }

  # --- server ---
  device_name <- if (!is.null(slot$device) && is.character(slot$device) && length(slot$device) == 1) slot$device else ""
  resolved_name <- cops_resolve_node(device_name, nodes)
  node <- if (!is.null(resolved_name)) nodes[[resolved_name]] else NULL
  operating_state <- if (!is.null(node)) cops_rack_node_operating_state(node) else "offline"

  cluster_raw <- cops_rack_scalar(slot$cluster, "")
  if (!nzchar(cluster_raw) && !is.null(node)) cluster_raw <- cops_rack_scalar(node$cluster, "")
  if (!nzchar(cluster_raw)) cluster_raw <- "unassigned"
  cluster_disp <- cops_cluster_display(cluster_raw)
  if (!nzchar(cluster_disp) || identical(tolower(cluster_raw), "unassigned")) {
    cluster_disp <- "UNASSIGNED"
  }
  cc <- cops_cluster_color(cluster_raw)
  bg <- cops_darken_color(cc)
  cluster_badge <- span(class = "cops-slot-badge cops-slot-cluster",
       title = sprintf("Cluster: %s", cluster_disp),
       style = sprintf("color:#fff;background:%s;border:1px solid %s;", bg, bg),
       cluster_disp)
  node_type <- if (!is.null(node) && !is.null(node$type)) node$type else slot$node_class
  type_colour <- cops_type_color(node_type)
  slot_style <- sprintf("%s border-left-color:%s !important;", style, type_colour)
  name_style <- sprintf("color:#fff;background:%s;padding:1px 5px;border-radius:2px;text-shadow:none;width:max-content;max-width:none;flex:0 0 auto;", type_colour)

  if (identical(mode, "overview")) {
    overview <- cops_overview_badges(node)
    classes <- c("cops-slot", "cops-slot-server", "cops-slot-overview")
    if (identical(slot$kind, "headnode")) classes <- c(classes, "cops-slot-headnode")
    if (operating_state %in% c("off", "offline")) classes <- c(classes, "cops-slot-nodata")

    metric_spans <- lapply(overview$badges, function(b) {
      span(class = paste("cops-slot-badge cops-slot-state cops-slot-overview-metric",
                         paste0("is-", b$kind)),
           style = sprintf("color:#fff;background:%s;border:1px solid %s;", b$colour, b$colour),
           b$text)
    })

    return(div(class = "cops-ru",
      div(class = "cops-ru-label", ru_labels),
      div(
        class = paste(classes, collapse = " "),
        style = slot_style,
        role = "button",
        tabindex = "0",
        `aria-label` = cops_slot_tooltip(device_name, node, NULL),
        title = cops_slot_tooltip(device_name, node, NULL),
        onclick = sprintf("Shiny.setInputValue('node_click', '%s', {priority:'event'});",
                          cops_js_string(device_name)),
        onkeydown = "if(event.key==='Enter'||event.key===' '){event.preventDefault();this.click();}",
        div(class = "cops-slot-name cops-slot-hostname", title = device_name,
            style = name_style, device_name),
        div(class = "cops-slot-value cops-slot-overview-values",
            metric_spans),
        cluster_badge
      )
    ))
  }

  mode_value <- if (identical(mode, "bare_metal") && !is.null(node)) {
    list(value = NULL, status = "ok",
         label = as.character(if (!is.null(node$cluster)) node$cluster else ""),
         source = "config")
  } else if (identical(mode, "slurm")) {
    cops_rack_slurm_mode(node)
  } else if (!is.null(node) && is.list(node$modes) && (mode %in% names(node$modes))) {
    node$modes[[mode]]
  } else NULL
  look <- cops_slot_appearance(mode_value, mode, node)

  classes <- c("cops-slot", "cops-slot-server")
  if (identical(slot$kind, "headnode")) classes <- c(classes, "cops-slot-headnode")
  if (isTRUE(look$unavailable)) classes <- c(classes, "cops-slot-nodata")
  if (is.null(node))            classes <- c(classes, "cops-slot-unknown")

  div(class = "cops-ru",
    div(class = "cops-ru-label", ru_labels),
    div(
      class = paste(classes, collapse = " "),
      style = slot_style,
      role = "button",
      tabindex = "0",
      `aria-label` = cops_slot_tooltip(device_name, node, mode_value),
      title = cops_slot_tooltip(device_name, node, mode_value),
      onclick = sprintf("Shiny.setInputValue('node_click', '%s', {priority:'event'});",
                        cops_js_string(device_name)),
      onkeydown = "if(event.key==='Enter'||event.key===' '){event.preventDefault();this.click();}",
      div(class = "cops-slot-name cops-slot-hostname", title = device_name,
          style = name_style, device_name),
      if (nzchar(cops_rack_scalar(look$text, ""))) {
        div(class = "cops-slot-value",
            span(class = "cops-slot-badge cops-slot-state",
                 style = sprintf("color:#fff;background:%s;border:1px solid %s;max-width:100%%;overflow:hidden;text-overflow:ellipsis;", look$colour, look$colour),
                 look$text))
      } else NULL,
      cluster_badge
    )
  )
}

#' Secondary line: context that helps without cluttering (job count, GPU count).
cops_slot_subtitle <- function(node, mode) {
  if (is.null(node)) return("")
  if (identical(mode, "power_state")) {
    power <- tolower(cops_or_dash(node$bmc$power_state, "unknown"))
    ssh_status <- cops_or_dash(node$ssh$status, "not_attempted_power_unknown")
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
cops_slot_tooltip <- function(device, node, mode_value) {
  if (is.null(node)) return(sprintf("%s — OFF (no current telemetry)", device))
  bits <- c(device)
  rack_state <- cops_rack_node_operating_state(node)
  if (identical(rack_state, "off")) bits <- c(bits, "power: OFF (BMC)")
  if (identical(rack_state, "offline")) {
    bits <- c(bits, "power: OFF (offline; no positive BMC, SSH, or scheduler evidence)")
  }
  if (!is.null(node$type)) bits <- c(bits, sprintf("type: %s", node$type))
  if (!is.null(node$slurm$state)) {
    st <- node$slurm$state
    base <- cops_or_dash(node$slurm$state_base, st)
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
  last_power <- cops_rack_scalar(node$bmc$last_known_power_state, "")
  last_power_at <- cops_rack_scalar(node$bmc$last_known_power_at, "")
  if (nzchar(last_power)) {
    bits <- c(bits, sprintf("last known BMC power: %s%s", toupper(last_power),
                            if (nzchar(last_power_at)) paste("at", last_power_at) else ""))
  }
  paste(bits, collapse = "\n")
}

# --- legend -----------------------------------------------------------------

#' Legend for the active mode. Explicitly names the metric being shown so
#' inlet temperature is never confused with GPU temperature (rule 11).
cops_render_legend <- function(mode) {
  if (identical(mode, "overview")) {
    fields <- c("Node", "ON / OFF", "Power W", "Scheduler", "CPU", "GPU", "Cluster")
    return(div(class = "cops-legend cops-overview-key",
      lapply(fields, function(field) span(class = "cops-overview-key-item", field))))
  }
  if (mode %in% c("slurm", "health", "power_state")) {
    pal <- switch(mode,
      slurm       = COPS_SLURM_COLOURS,
      health      = COPS_HEALTH_COLOURS,
      power_state = c(ON = "#2E7D4F", OFF = "#1a1d24", UNKNOWN = "#4A5160"),
      COPS_SLURM_COLOURS)
    items <- lapply(names(pal), function(state) {
      div(class = "cops-legend-item",
        span(class = "cops-legend-swatch",
             style = sprintf("background:%s;", pal[[state]])),
        span(state))
    })
    return(div(class = "cops-legend", items))
  }

  unit_text <- switch(mode,
    temperature = "Server inlet temperature from current BMC telemetry.",
    power       = "Whole-server power from current BMC telemetry.",
    cpu         = "CPU utilization from current OS telemetry.",
    gpu         = "Mean GPU utilization from current nvidia-smi telemetry.",
    "")
  maxv <- COPS_SCALE_MAX[[mode]]
  if (is.null(maxv) || length(maxv) != 1 || !is.numeric(maxv)) return(NULL)
  minv <- if (identical(mode, "temperature")) 18 else 0
  ticks <- seq(minv, maxv, length.out = 5)
  swatches <- lapply(ticks, function(v) {
    frac <- (v - minv) / (maxv - minv)
    div(class = "cops-legend-item",
      span(class = "cops-legend-swatch",
           style = sprintf("background:%s;", cops_metric_color(mode, frac))),
      span(sprintf("%g", round(v))))
  })
  div(class = "cops-legend",
    div(class = "cops-legend-scale", swatches),
    div(class = "cops-legend-note", unit_text)
  )
}
