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

# Continuous blue-to-red palette used by the global rack thermal heatmap.
# Extra cold stops (deep blue, light blue, grey-white) give the lower
# temperature bands more visual contrast.
COPS_THERMAL_HEATMAP_PALETTE <- grDevices::colorRampPalette(
  c("#053061", "#2166ac", "#4393c3", "#92c5de", "#d1e5f0",
    "#f7f7f7", "#fddbc7", "#f4a582", "#d6604d", "#b2182b",
    "#67001f"))(101L)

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

#' Profile colours resolve through cops_profile_color() (R/color_scheme.R)
#' — the ONE profile->colour lookup; aliases normalize before lookup.

#' Darken a hex colour by multiplying each channel by factor (0..1).
cops_darken_color <- function(col, factor = 0.7) {
  rgb <- tryCatch(col2rgb(col, alpha = FALSE), error = function(e) NULL)
  if (is.null(rgb)) return(col)
  rgb <- as.integer(pmin(255, pmax(0, rgb * factor)))
  grDevices::rgb(rgb[1], rgb[2], rgb[3], maxColorValue = 255)
}

#' Foreground (text) colour for a coloured slot/badge fill.
#'
#' Generalizes the power-state luminance guard to every slot badge and
#' name pill: pick whichever of white / black yields the higher WCAG
#' contrast ratio against the fill, so warn-bright fills (amber fills with
#' white text used to land ~1.9:1) and mid-luminance fills (where neither
#' white nor a near-black token reaches 4.5:1) stay readable in both
#' themes.
cops_slot_text_color <- function(bg) {
  rgb <- tryCatch(col2rgb(bg, alpha = FALSE), error = function(e) NULL)
  if (is.null(rgb)) return("#fff")
  chan <- as.numeric(rgb) / 255
  lin <- ifelse(chan <= 0.04045, chan / 12.92, ((chan + 0.055) / 1.055)^2.4)
  lum <- sum(c(0.2126, 0.7152, 0.0722) * lin)
  white <- (1 + 0.05) / (lum + 0.05)
  dark  <- (lum + 0.05) / 0.05
  if (dark > white) "#000000" else "#ffffff"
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

# cops_rack_scalar() lives in utils.R — it is shared with the rack API and
# PDU-capacity reads, which load before this UI file.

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
  voltage <- if (nzchar(cops_or_dash(pdu$voltage, ""))) paste0(pdu$voltage, "V") else ""
  phase <- if (nzchar(cops_or_dash(pdu$phase, ""))) paste0(pdu$phase, "PH") else ""
  feed <- cops_or_dash(pdu$feed, "")
  device <- cops_or_dash(pdu$device, "")
  label <- cops_or_dash(pdu$label, sprintf("PDU %s", pdu$slot))
  conflicts <- cops_or_dash(pdu$conflict, character(0))

  # Live telemetry from the consolidated poll snapshot.  `live` is NULL
  # when the device was never polled; a present-but-unavailable snapshot
  # renders as `is-dead` so a managed card that stopped reporting reads
  # differently from an unconfigured or never-polled bay.
  live <- if (is.list(pdu$live)) pdu$live else NULL
  live_ok <- !is.null(live) &&
    (is.finite(live$watts) || is.finite(live$amps))
  live_dead <- !is.null(live) && !live_ok
  health_bad <- live_ok && nzchar(cops_or_dash(live$health, "")) &&
    !identical(tolower(live$health), "normal")
  tone <- if (live_ok && (health_bad ||
            (is.finite(live$util_pct) && live$util_pct >= 80))) "live-warn"
    else if (live_ok) "live"
    else if (live_dead) "dead"
    else if (is.finite(amps_number) && amps_number > 0) "standard"
    else "unknown"
  rating <- if (nzchar(amps)) paste0(amps, "A") else "AMP —"
  live_line <- ""
  if (live_ok) {
    live_line <- paste(Filter(nzchar, c(
      if (is.finite(live$amps)) sprintf("%.1fA", live$amps),
      if (is.finite(live$watts))
        sprintf("%.2fkW", live$watts / 1000),
      if (is.finite(live$util_pct))
        sprintf("%.0f%%", live$util_pct)
    )), collapse = " ")
  } else if (live_dead) {
    live_line <- "no live data"
  }

  detail <- paste(Filter(nzchar, c(
    sprintf("%s / vertical bay %s", pdu$rack, pdu$slot),
    if (nzchar(device)) paste("Device:", device)
    else if (length(conflicts)) "No authoritative owner"
    else "Unassigned bay",
    if (length(conflicts))
      paste("CONFLICT: bay claimed by", paste(conflicts, collapse = ", ")),
    if (nzchar(amps)) paste("Rating:", rating) else "Rated amperage not set",
    if (nzchar(voltage)) paste("Voltage:", voltage) else "",
    if (nzchar(phase)) paste("Phase:", phase) else "",
    if (nzchar(feed)) paste("Feed:", feed) else "",
    if (live_ok) paste0("Live: ", live_line, " — peak line load"),
    if (live_ok && live$modules > 1)
      sprintf("Modules: %d reporting through this card", live$modules),
    if (live_ok && live$outlets_total > 0)
      sprintf("Outlets: %d of %d on", live$outlets_on, live$outlets_total),
    if (live_ok && nzchar(cops_or_dash(live$health, "")))
      paste("Health:", live$health),
    if (!is.null(live) && nzchar(cops_or_dash(live$source, "")))
      paste("Source:", live$source),
    if (!is.null(live) && nzchar(cops_or_dash(live$age_label, "")))
      paste("Polled:", live$age_label),
    if (live_dead)
      paste0("No live data",
             if (length(live$transport_errors))
               paste0(" — last poll failed: ",
                      paste(live$transport_errors, collapse = "; "))
             else "")
  )), collapse = "\n")
  payload <- sprintf("%s|%s", cops_js_string(pdu$rack), as.integer(pdu$slot))
  tags$button(
    type = "button",
    class = paste("cops-vertical-pdu", paste0("is-", tone),
                  if (configured) "is-configured" else "is-empty",
                  if (length(conflicts)) "is-conflict"),
    title = detail,
    `aria-label` = gsub("\n", ". ", detail, fixed = TRUE),
    `data-cops-input` = "rack_pdu_slot_click",
    `data-cops-value` = payload,
    span(class = "cops-vertical-pdu-rating", rating),
    if (nzchar(live_line))
      span(class = "cops-vertical-pdu-live", live_line) else NULL,
    span(class = "cops-vertical-pdu-name", if (nzchar(device)) device else label),
    span(class = "cops-vertical-pdu-meta",
         paste(Filter(nzchar, c(feed, voltage, phase)), collapse = " ")),
    if (live_ok && is.finite(live$util_pct))
      span(class = "cops-vertical-pdu-load",
           span(style = sprintf("height:%.1f%%",
                                max(0, min(100, live$util_pct)))))
    else NULL,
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
cops_overview_badges <- function(node, state = NULL) {
  off_result <- list(badges = list(), colour = "#1a1d24")
  if (is.null(node) || !is.list(node)) {
    return(off_result)
  }
  operating_state <- if (is.null(state)) cops_rack_node_operating_state(node) else state
  if (!identical(operating_state, "on")) return(off_result)

  badges <- list()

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

  for (m in c("cpu", "gpu")) {
    mv <- if (!is.null(node$modes) && !is.null(node$modes[[m]])) node$modes[[m]] else NULL
    if (!is.list(mv) || !identical(cops_rack_scalar(mv$status), "ok") ||
        !is.numeric(mv$value) || !length(mv$value) || !is.finite(mv$value[[1L]])) next
    look <- cops_slot_appearance(mv, m, node)
    label <- cops_rack_scalar(mv$label, "")
    if (!nzchar(label) || isTRUE(look$unavailable)) next
    badges[[length(badges) + 1L]] <- list(
      text = label, colour = look$colour, kind = m)
  }
  list(badges = badges, colour = "#2E7D4F")
}

#' One status dot for an overview slot — the sole power/agent indicator:
#' green = agent healthy, yellow = agent action (updating, stale, warning,
#' certificate expiring, enrollment pending), red = node powered on but
#' agent offline/absent, black = powered off, muted = power state cannot
#' be determined (no positive evidence either way).
cops_overview_status_dot <- function(device_name, node, operating_state,
                                     agent_states = NULL) {
  if (is.null(node) || !is.list(node)) return(NULL)
  if (identical(operating_state, "off")) {
    return(span(class = "cops-rack-agent-dot off",
                title = "Node powered off"))
  }
  lab <- if (!is.null(agent_states)) agent_states[[device_name]] else NULL
  lab <- cops_or_dash(lab, "")
  if (nzchar(lab)) {
    # A fresh heartbeat proves the OS is running — live agent truth wins
    # over a stale/unknown OOB power probe ("off" above stays
    # authoritative: the BMC positively reports powered down).
    kind <- cops_agent_state_kind(lab)
    cls <- switch(kind,
      good    = "good",
      warn    = "warn",
      neutral = if (identical(tolower(lab), "enrollment pending")) "warn" else "bad",
      "bad")
    title <- switch(cls,
      good = "Agent healthy",
      warn = sprintf("Agent: %s", lab),
      sprintf("Agent %s - node powered on", tolower(lab)))
    return(span(class = paste("cops-rack-agent-dot", cls), title = title))
  }
  if (!identical(operating_state, "on")) {
    return(span(class = "cops-rack-agent-dot muted",
                title = "Node status unknown"))
  }
  span(class = "cops-rack-agent-dot bad",
       title = "Agent offline - node powered on")
}

#' Does a slot's device name match the rack search query?
#' Uses the same case-insensitive substring rule as cops_rack_filtered_names.
cops_rack_search_hit <- function(device_name, search) {
  query <- tolower(trimws(cops_or_dash(search, "")))
  device <- tolower(cops_or_dash(device_name, ""))
  nzchar(query) && nzchar(device) && grepl(query, device, fixed = TRUE)
}

cops_render_rack <- function(rack, nodes, mode = "overview", search = "",
                             agent_states = NULL) {
  if (is.null(rack)) return(div(class = "cops-empty", "No rack selected"))
  slots <- rack$slots
  if (is.null(slots) || length(slots) == 0) {
    return(div(class = "cops-empty", "Rack has no configured units"))
  }

  # The name→label map is rack-independent — page renders pass a shared
  # map in (one fleet scan per page, not per rack).  NULL keeps direct
  # callers working with a self-computed map.
  if (is.null(agent_states)) {
    agent_states <- if (exists("cops_agent_state_map", mode = "function"))
      cops_agent_state_map() else list()
  }
  rows <- lapply(slots, function(slot) {
    # Non-origin rows of a multi-RU device are skipped: the origin row is
    # drawn tall enough to cover them.
    if (!isTRUE(slot$is_origin)) return(NULL)
    cops_render_slot(slot, nodes, mode, rack$rack, search = search,
                     agent_states = agent_states)
  })
  rows <- Filter(Negate(is.null), rows)
  pdu_slots <- rack$pdu_slots %||% cops_rack_pdu_slots(rack$rack)
  rack_height <- as.integer(cops_safe_num(rack$height, RACK_DEFAULT_HEIGHT))

  # Vertical PDUs with no verified bay claim no slot — they are surfaced
  # explicitly so the operator can assign 1.1-1.4 instead of the device
  # silently disappearing from the rack.
  bay_required <- cops_or_dash(rack$pdu_bay_required, character(0))
  bay_notice <- if (length(bay_required)) {
    div(class = "cops-pdu-bay-required",
      span(class = "cops-pdu-bay-required-tag", "PDU BAY REQUIRED"),
      span(class = "cops-pdu-bay-required-list",
           paste(bay_required, collapse = ", ")),
      span(class = "cops-pdu-bay-required-hint",
           "unverified placement — assign bay 1.1-1.4"))
  }

  # Contested bays: every claimant is flagged — the bay has no
  # authoritative owner until an operator resolves the claim.
  bay_conflicts <- cops_or_dash(rack$pdu_bay_conflicts, character(0))
  conflict_notice <- if (length(bay_conflicts)) {
    div(class = "cops-pdu-bay-required cops-pdu-bay-conflict",
      span(class = "cops-pdu-bay-required-tag", "PDU BAY CONFLICT"),
      span(class = "cops-pdu-bay-required-list",
           paste(bay_conflicts, collapse = ", ")),
      span(class = "cops-pdu-bay-required-hint",
           "duplicate bay claim — no device owns this bay"))
  }

  div(class = "cops-rack-wrap",
    div(class = "cops-rack-header",
      div(class = "cops-rack-name", rack$rack),
      cops_rack_power_header_ui(rack)
    ),
    div(class = "cops-rack-chassis",
      cops_render_vertical_pdu_rail(pdu_slots, "left", rack_height),
      div(class = "cops-rack", rows),
      cops_render_vertical_pdu_rail(pdu_slots, "right", rack_height)
    ),
    bay_notice,
    conflict_notice
  )
}

# cops_rack_pdu_capacity_w() lives in rack_pdu.R — the rack API computes the
# same configured-rating figure without loading this UI file.

#' Always-visible rack-header draw summary (replaces the former info hover).
cops_rack_power_header_ui <- function(rack) {
  draw <- cops_safe_num(rack$power_w, NA_real_)
  reporting <- as.integer(cops_safe_num(rack$power_servers_reporting, 0))
  missing <- as.integer(cops_safe_num(rack$power_servers_missing, 0))
  expected <- reporting + missing
  if (!is.finite(draw) || reporting < 1L) {
    # Keep the coverage denominator visible even with zero reporters —
    # "DRAW — · 0/8" distinguishes sparse telemetry (no sensors reporting)
    # from a rack that carries no servers at all (0/0 hidden: the dash alone
    # already says there is nothing to report).
    return(div(class = "cops-rack-power-summary is-unavailable",
               span(class = "cops-rack-power-label", "DRAW —"),
               if (expected > 0L)
                 span(class = "cops-rack-power-coverage",
                      sprintf("0/%d reporting", expected))))
  }

  rated <- cops_rack_pdu_capacity_w(rack)
  scale <- if (is.finite(rated) && rated > 0) rated else COPS_RACK_POWER_REFERENCE_W
  scale_kind <- if (is.finite(rated) && rated > 0) "rated" else "reference"
  percent <- max(0, min(100, 100 * draw / scale))
  coverage <- if (expected > 0L) sprintf("%d/%d", reporting, expected) else ""
  live_modules <- sum(vapply(rack$pdu_slots %||% list(), function(pdu) {
    modules <- suppressWarnings(as.numeric(pdu$live$modules %||% NA_real_))
    if (is.finite(modules) && modules > 0) modules else 0
  }, numeric(1)))
  detail <- if (identical(scale_kind, "rated")) {
    sprintf("%.2f kW observed of %.1f kW rated PDU capacity%s",
            draw / 1000, scale / 1000,
            if (live_modules > 0)
              sprintf(" — %d PDU module%s reporting live",
                      live_modules, if (live_modules == 1) "" else "s")
            else "")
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
    expected <- as.integer(cops_safe_num(rack$power_servers_reporting, 0)) +
      as.integer(cops_safe_num(rack$power_servers_missing, 0))
    parts <- c(parts, if (expected > 0L)
      sprintf("power: no data (0/%d reporting)", expected)
      else "power: no data")
  }
  paste(parts, collapse = "  \u00b7  ")
}

cops_render_slot <- function(slot, nodes, mode, rack_name = "", search = "",
                             agent_states = NULL) {
  ru     <- slot$ru
  height <- if (is.null(slot$height)) 1 else slot$height
  style  <- sprintf("height:%dpx;", height * COPS_UNIT_PX)
  bottom <- ru - height + 1
  ru_numbers <- ru:bottom
  ru_labels <- lapply(ru_numbers, function(u) span(sprintf("U%02d", u)))

  # --- empty unit ---
  # Empty slots stay mouse-clickable (delegated rack_commission) but are
  # NOT tabbable — ~320 focus stops per rack page made keyboard traversal
  # unusable.  The workspace Commission toolbar button is the keyboard path.
  if (identical(slot$kind, "empty")) {
    payload <- sprintf("%s|%d|%d", cops_js_string(rack_name), ru, height)
    return(div(class = "cops-ru",
      div(class = "cops-ru-label", ru_labels),
      div(class = "cops-slot cops-slot-empty",
          style = style,
          title = "Click to commission this unit",
          `data-cops-input` = "rack_commission",
          `data-cops-value` = payload,
          icon("plus", `aria-hidden` = "true"))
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
      fg <- cops_slot_text_color(bg)
      span(class = "cops-slot-badge cops-slot-cluster",
           title = sprintf("Cluster: %s", cluster_disp),
           style = sprintf("color:%s;background:%s;border:1px solid %s;", fg, bg, bg),
           cluster_disp)
    } else NULL
    type_colour <- cops_profile_color(slot$kind)
    # Infrastructure type is shown by a coloured left border and a coloured
    # node-name pill; the type label itself is removed to avoid duplication.
    infra_style <- sprintf("%s border-left: 4px solid %s;", style, type_colour)
    name_style <- sprintf("color:%s;background:%s;padding:1px 5px;border-radius:2px;text-shadow:none;width:max-content;max-width:none;flex:0 0 auto;", cops_slot_text_color(type_colour), type_colour)
    hit_class <- if (cops_rack_search_hit(device_name, search)) " cops-slot-search-hit" else ""
    return(div(class = "cops-ru",
      div(class = "cops-ru-label", ru_labels),
      div(class = paste0("cops-slot cops-slot-infra ", kindclass, hit_class), style = infra_style,
        role = if (nzchar(device_name)) "button" else NULL,
        tabindex = if (nzchar(device_name)) "0" else NULL,
        `aria-label` = if (nzchar(device_name)) sprintf("%s %s", slot$kind, device_name) else NULL,
        `data-cops-input` = if (nzchar(device_name)) "node_click" else NULL,
        `data-cops-value` = if (nzchar(device_name)) device_name else NULL,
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
  slot_busy <- !is.null(node) && is.list(node$cops_busy) && length(node$cops_busy) > 0L

  cluster_raw <- cops_rack_scalar(slot$cluster, "")
  if (!nzchar(cluster_raw) && !is.null(node)) cluster_raw <- cops_rack_scalar(node$cluster, "")
  if (!nzchar(cluster_raw)) cluster_raw <- "unassigned"
  cluster_disp <- cops_cluster_display(cluster_raw)
  if (!nzchar(cluster_disp) || identical(tolower(cluster_raw), "unassigned")) {
    cluster_disp <- "UNASSIGNED"
  }
  cc <- cops_cluster_color(cluster_raw)
  bg <- cops_darken_color(cc)
  fg_cluster <- cops_slot_text_color(bg)
  cluster_badge <- span(class = "cops-slot-badge cops-slot-cluster",
       title = sprintf("Cluster: %s", cluster_disp),
       style = sprintf("color:%s;background:%s;border:1px solid %s;", fg_cluster, bg, bg),
       cluster_disp)
  node_profile <- if (!is.null(node) && !is.null(node$profile)) node$profile else
    if (!is.null(node) && !is.null(node$type)) node$type else slot$node_class
  type_colour <- cops_profile_color(node_profile)
  slot_style <- sprintf("%s border-left-color:%s !important;", style, type_colour)
  name_style <- sprintf("color:%s;background:%s;padding:1px 5px;border-radius:2px;text-shadow:none;width:max-content;max-width:none;flex:0 0 auto;", cops_slot_text_color(type_colour), type_colour)

  if (identical(mode, "overview")) {
    overview <- cops_overview_badges(node, operating_state)
    classes <- c("cops-slot", "cops-slot-server", "cops-slot-overview")
    if (identical(slot$kind, "head")) classes <- c(classes, "cops-slot-headnode")
    if (operating_state %in% c("off", "offline")) classes <- c(classes, "cops-slot-nodata")
    if (slot_busy) classes <- c(classes, "cops-slot-busy")
    if (cops_rack_search_hit(device_name, search)) classes <- c(classes, "cops-slot-search-hit")

    metric_spans <- lapply(overview$badges, function(b) {
      span(class = paste("cops-slot-badge cops-slot-state cops-slot-overview-metric",
                         paste0("is-", b$kind)),
           style = sprintf("color:%s;background:%s;border:1px solid %s;", cops_slot_text_color(b$colour), b$colour, b$colour),
           b$text)
    })
    tooltip <- cops_slot_tooltip(device_name, node, NULL, operating_state)

    return(div(class = "cops-ru",
      div(class = "cops-ru-label", ru_labels),
      div(
        class = paste(classes, collapse = " "),
        style = slot_style,
        role = "button",
        tabindex = "0",
        `aria-label` = tooltip,
        title = tooltip,
        `data-cops-input` = "node_click",
        `data-cops-value` = device_name,
        div(class = "cops-slot-name cops-slot-hostname", title = device_name,
            style = name_style, device_name,
            cops_overview_status_dot(device_name, node, operating_state,
                                     agent_states)),
        div(class = "cops-slot-value cops-slot-overview-values",
            metric_spans),
        if (slot_busy) span(class = "cops-slot-busy-dot",
                            title = "Action in progress") else NULL,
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
  if (identical(slot$kind, "head")) classes <- c(classes, "cops-slot-headnode")
  if (isTRUE(look$unavailable)) classes <- c(classes, "cops-slot-nodata")
  if (is.null(node))            classes <- c(classes, "cops-slot-unknown")
  if (slot_busy)                classes <- c(classes, "cops-slot-busy")
  if (cops_rack_search_hit(device_name, search)) classes <- c(classes, "cops-slot-search-hit")
  tooltip <- cops_slot_tooltip(device_name, node, mode_value, operating_state)

  div(class = "cops-ru",
    div(class = "cops-ru-label", ru_labels),
    div(
      class = paste(classes, collapse = " "),
      style = slot_style,
      role = "button",
      tabindex = "0",
      `aria-label` = tooltip,
      title = tooltip,
      `data-cops-input` = "node_click",
      `data-cops-value` = device_name,
      div(class = "cops-slot-name cops-slot-hostname", title = device_name,
          style = name_style, device_name),
      if (nzchar(cops_rack_scalar(look$text, ""))) {
        div(class = "cops-slot-value",
            span(class = "cops-slot-badge cops-slot-state",
                 style = sprintf("color:%s;background:%s;border:1px solid %s;max-width:100%%;overflow:hidden;text-overflow:ellipsis;", cops_slot_text_color(look$colour), look$colour, look$colour),
                 look$text))
      } else NULL,
      if (slot_busy) span(class = "cops-slot-busy-dot",
                          title = "Action in progress") else NULL,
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
cops_slot_tooltip <- function(device, node, mode_value, state = NULL) {
  if (is.null(node)) return(sprintf("%s — OFF (no current telemetry)", device))
  bits <- c(device)
  rack_state <- if (is.null(state)) cops_rack_node_operating_state(node) else state
  if (identical(rack_state, "off")) bits <- c(bits, "power: OFF (BMC)")
  if (identical(rack_state, "offline")) {
    bits <- c(bits, "power: OFF (offline; no positive BMC, SSH, or scheduler evidence)")
  }
  if (!is.null(node$profile)) bits <- c(bits, sprintf("profile: %s", node$profile))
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
    dot_key <- function(cls, label)
      span(class = "cops-overview-key-item",
           span(class = paste("cops-rack-agent-dot", cls),
                `aria-hidden` = "true"),
           label)
    return(div(class = "cops-legend cops-overview-key",
      span(class = "cops-overview-key-item", "Node"),
      dot_key("good", "Healthy"),
      dot_key("warn", "Agent action"),
      dot_key("bad", "Agent offline"),
      dot_key("off", "Off"),
      dot_key("muted", "Unknown"),
      lapply(c("Power W", "Scheduler", "CPU", "GPU", "Cluster"),
             function(field) span(class = "cops-overview-key-item", field))))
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
