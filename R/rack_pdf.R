# =============================================================================
# rack_pdf.R — export rack layout to PDF matching the website design
# =============================================================================
#
# Draws a physical rack elevation diagram for all racks, one per page,
# matching the dark-theme web UI: dark background, colored server slots,
# RU labels on the left, infrastructure with accent borders, multi-U
# devices drawn as one tall box.

library(grid)

# --- colours matching the web UI (dark theme) -------------------------------

KSAL_PDF <- list(
  page_bg     = "#0d1117",
  rack_bg     = "#0e1116",
  rack_border = "#39414f",
  rack_shadow = "#232a35",
  text        = "#f2f5f9",
  text_dim    = "#8b949e",
  text_mute   = "#6e7681",
  empty_bg    = "#14171d",
  empty_bg2   = "#171b22",
  infra_bg    = "#232936",
  infra_border= "#333c4c",
  network_accent  = "#4a7fa8",
  storage_accent  = "#8a6da8",
  infra_accent    = "#55617a",
  headnode_accent = "#c9a227",
  nodata_bg   = "#2b3240",
  nodata_bg2  = "#333b4a",
  unknown_bg  = "#3a4150",
  slot_border = "#0b0e13"
)

# Draw a hatched pattern (diagonal lines) for empty/nodata slots
ksl_pdf_hatch <- function(vp, col1, col2, line_spacing = 4) {
  w <- convertWidth(unit(1, "npc"), "mm", valueOnly = TRUE)
  h <- convertHeight(unit(1, "npc"), "mm", valueOnly = TRUE)
  # Fill base
  grid.rect(gp = gpar(col = NA, fill = col1))
  # Diagonal lines
  n <- ceiling((w + h) / line_spacing)
  for (i in seq_len(n)) {
    x_offset <- i * line_spacing - h
    if (x_offset < 0) {
      grid.lines(x = unit(c(0, -x_offset), "mm"), y = unit(c(-x_offset, 0), "mm"),
                 gp = gpar(col = col2, lwd = 0.3))
    } else if (x_offset > w) {
      grid.lines(x = unit(c(x_offset - h, w), "mm"), y = unit(c(0, w - x_offset + h), "mm"),
                 gp = gpar(col = col2, lwd = 0.3))
    } else {
      grid.lines(x = unit(c(x_offset, x_offset + h), "mm"), y = unit(c(0, h), "mm"),
                 gp = gpar(col = col2, lwd = 0.3))
    }
  }
}

# Get slot appearance (colour, text, subtitle) — reuses ksl_slot_appearance
ksl_pdf_slot_info <- function(slot, nodes, mode) {
  if (identical(slot$kind, "empty")) {
    return(list(colour = KSAL_PDF$empty_bg, text = "", subtitle = "",
                kind_label = "", is_empty = TRUE, unavailable = FALSE))
  }

  if (!isTRUE(slot$is_server)) {
    kind_label <- toupper(slot$kind)
    accent <- switch(slot$kind,
      network = KSAL_PDF$network_accent,
      storage = KSAL_PDF$storage_accent,
      KSAL_PDF$infra_accent)
    return(list(colour = KSAL_PDF$infra_bg, text = slot$device,
                subtitle = "", kind_label = kind_label,
                is_empty = FALSE, unavailable = FALSE,
                accent = accent))
  }

  device_name <- slot$device
  if (is.null(device_name) || !nzchar(device_name)) {
    return(list(colour = KSAL_PDF$unknown_bg, text = "NO DATA", subtitle = "",
                kind_label = "", is_empty = FALSE, unavailable = TRUE))
  }

  resolved <- tryCatch(ksl_resolve_node(device_name, nodes), error = function(e) NULL)
  node <- if (!is.null(resolved)) nodes[[resolved]] else NULL

  if (is.null(node)) {
    accent <- if (identical(slot$kind, "headnode")) KSAL_PDF$headnode_accent else NULL
    return(list(colour = KSAL_PDF$unknown_bg, text = device_name,
                subtitle = "no telemetry", kind_label = "",
                is_empty = FALSE, unavailable = TRUE, accent = accent))
  }

  mv <- if (is.list(node$modes) && mode %in% names(node$modes)) node$modes[[mode]] else NULL
  look <- tryCatch(ksl_slot_appearance(mv, mode), error = function(e) NULL)
  if (is.null(look)) look <- list(colour = KSAL_PDF$nodata_bg, text = "NO DATA", unavailable = TRUE)

  subtitle <- tryCatch(ksl_slot_subtitle(node, mode), error = function(e) "")
  accent <- if (identical(slot$kind, "headnode")) KSAL_PDF$headnode_accent else NULL

  list(colour = look$colour, text = device_name,
       value_text = if (!is.null(look$text)) look$text else "",
       subtitle = subtitle, kind_label = "",
       is_empty = FALSE,
       unavailable = isTRUE(look$unavailable),
       stale = isTRUE(look$stale),
       off = isTRUE(look$off),
       accent = accent)
}

# Draw a single rack on the current page
ksl_pdf_draw_rack <- function(rack, nodes, mode, rack_num, total_racks) {
  grid.newpage()

  # Fill page with dark background
  grid.rect(gp = gpar(col = NA, fill = KSAL_PDF$page_bg))

  # Page layout: title bar, rack diagram, footer
  pushViewport(viewport(layout = grid.layout(3, 1,
    heights = unit.c(unit(0.7, "inches"), unit(1, "null"), unit(0.3, "inches")))))

  # --- title bar ---
  pushViewport(viewport(layout.pos.row = 1))
  grid.text(sprintf("Rack %s", rack$rack),
            x = unit(0.4, "inches"), y = unit(0.5, "npc"),
            just = c("left", "centre"),
            gp = gpar(fontfamily = "mono", fontsize = 18, fontface = "bold",
                      col = KSAL_PDF$text, cex = 1))

  # Summary line
  summary_parts <- c()
  server_count <- if (is.null(rack$server_count)) 0 else rack$server_count
  summary_parts <- c(summary_parts, sprintf("%d servers", server_count))
  free_units <- if (is.null(rack$free_units)) 0 else rack$free_units
  summary_parts <- c(summary_parts, sprintf("%d free U", free_units))
  if (!is.null(rack$power_w) && is.numeric(rack$power_w)) {
    pw_txt <- sprintf("%.2f kW", rack$power_w / 1000)
    missing <- rack$power_servers_missing
    if (!is.null(missing) && missing > 0) {
      pw_txt <- sprintf("%s (%d/%d reporting)", pw_txt,
                        as.integer(rack$power_servers_reporting),
                        as.integer(rack$power_servers_reporting) + as.integer(missing))
    }
    summary_parts <- c(summary_parts, pw_txt)
  }
  summary_parts <- c(summary_parts, sprintf("mode: %s", mode))
  summary_parts <- c(summary_parts, sprintf("%d / %d", rack_num, total_racks))

  grid.text(paste(summary_parts, collapse = "  \u00b7  "),
            x = unit(0.4, "inches"), y = unit(0.15, "npc"),
            just = c("left", "centre"),
            gp = gpar(fontfamily = "mono", fontsize = 9, col = KSAL_PDF$text_dim))

  # Separator line
  grid.lines(y = unit(0, "npc"), gp = gpar(col = KSAL_PDF$rack_border, lwd = 1))
  upViewport()

  # --- rack diagram ---
  pushViewport(viewport(layout.pos.row = 2,
                        x = unit(0.4, "inches"),
                        width = unit(1, "npc") - unit(0.8, "inches"),
                        just = c("left", "centre")))

  slots <- rack$slots
  if (is.null(slots)) slots <- list()
  height <- rack$height
  if (is.null(height) || height < 1) height <- 42

  # Only draw origin slots (multi-U devices span from origin)
  origin_slots <- Filter(function(s) isTRUE(s$is_origin), slots)
  n_slots <- length(origin_slots)

  if (n_slots == 0) {
    grid.text("Rack has no configured units",
              gp = gpar(col = KSAL_PDF$text_dim, fontsize = 12))
    upViewport()
    upViewport()
    return()
  }

  # Layout: RU label column (0.5") + slot column (rest)
  # Each row height is proportional to the slot's U height
  slot_heights <- sapply(origin_slots, function(s) {
    h <- if (is.null(s$height)) 1 else s$height
    max(h, 1)
  })

  pushViewport(viewport(
    layout = grid.layout(n_slots, 2,
      widths = unit.c(unit(0.5, "inches"), unit(1, "null")),
      heights = unit(slot_heights, rep("null", n_slots))),
    gp = gpar(fill = KSAL_PDF$rack_bg)))

  # Draw rack border (outer frame)
  grid.rect(gp = gpar(col = KSAL_PDF$rack_border, fill = KSAL_PDF$rack_bg,
                      lwd = 2))

  # Inner shadow effect (left and right dark stripes)
  pushViewport(viewport(x = unit(0, "npc"), width = unit(3, "pt"),
                        just = c("left", "centre")))
  grid.rect(gp = gpar(col = NA, fill = KSAL_PDF$rack_shadow))
  upViewport()
  pushViewport(viewport(x = unit(1, "npc"), width = unit(3, "pt"),
                        just = c("right", "centre")))
  grid.rect(gp = gpar(col = NA, fill = KSAL_PDF$rack_shadow))
  upViewport()

  for (i in seq_len(n_slots)) {
    slot <- origin_slots[[i]]
    info <- ksl_pdf_slot_info(slot, nodes, mode)
    h <- if (is.null(slot$height)) 1 else slot$height
    ru <- slot$ru
    bottom_ru <- ru - h + 1

    # RU label(s)
    pushViewport(viewport(layout.pos.row = i, layout.pos.col = 1))
    if (h > 1) {
      # Multi-U: show top and bottom RU
      grid.text(sprintf("U%02d", ru),
                y = unit(1, "npc") - unit(2, "pt"),
                just = c("centre", "top"),
                gp = gpar(fontfamily = "mono", fontsize = 7, col = KSAL_PDF$text_mute))
      grid.text(sprintf("U%02d", bottom_ru),
                y = unit(2, "pt"),
                just = c("centre", "bottom"),
                gp = gpar(fontfamily = "mono", fontsize = 7, col = KSAL_PDF$text_mute))
    } else {
      grid.text(sprintf("U%02d", ru),
                gp = gpar(fontfamily = "mono", fontsize = 7, col = KSAL_PDF$text_mute))
    }
    upViewport()

    # Slot box
    pushViewport(viewport(layout.pos.row = i, layout.pos.col = 2))

    if (info$is_empty) {
      # Empty: hatched diagonal pattern
      ksl_pdf_hatch(current.viewport(), KSAL_PDF$empty_bg, KSAL_PDF$empty_bg2)
      grid.rect(gp = gpar(col = "#1a1e26", fill = NA, lwd = 0.5))
      grid.text("+", gp = gpar(col = KSAL_PDF$text_mute, fontsize = 8))
    } else if (isTRUE(info$unavailable) && !isTRUE(info$off)) {
      # No data: hatched pattern with text
      ksl_pdf_hatch(current.viewport(), KSAL_PDF$nodata_bg, KSAL_PDF$nodata_bg2)
      grid.rect(gp = gpar(col = KSAL_PDF$slot_border, fill = NA, lwd = 0.5))
      # Left accent for headnode
      if (!is.null(info$accent)) {
        pushViewport(viewport(x = unit(0, "npc"), width = unit(3, "pt"),
                              just = c("left", "centre")))
        grid.rect(gp = gpar(col = NA, fill = info$accent))
        upViewport()
      }
      grid.text(info$text, x = unit(0.1, "inches"), just = c("left", "centre"),
                gp = gpar(fontfamily = "mono", fontsize = 7, fontface = "bold",
                          col = KSAL_PDF$text_dim))
      if (!is.null(info$value_text) && nzchar(info$value_text) && info$value_text != "NO DATA") {
        grid.text(info$value_text, x = unit(1, "npc") - unit(0.1, "inches"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 6,
                            col = KSAL_PDF$text_mute))
      } else if (nzchar(info$subtitle)) {
        grid.text(info$subtitle, x = unit(1, "npc") - unit(0.1, "inches"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 6,
                            col = KSAL_PDF$text_mute))
      }
    } else {
      # Server or infrastructure: solid fill
      fill <- info$colour
      grid.rect(gp = gpar(col = KSAL_PDF$slot_border, fill = fill, lwd = 0.5))

      # Left accent border (headnode, network, storage, infra)
      if (!is.null(info$accent)) {
        pushViewport(viewport(x = unit(0, "npc"), width = unit(3, "pt"),
                              just = c("left", "centre")))
        grid.rect(gp = gpar(col = NA, fill = info$accent))
        upViewport()
      }

      # Stale outline
      if (isTRUE(info$stale)) {
        grid.rect(gp = gpar(col = "#b8860b", fill = NA, lwd = 0.5, lty = "dashed"))
      }

      # Device name (left)
      text_col <- if (isTRUE(info$off)) KSAL_PDF$text_dim else KSAL_PDF$text
      grid.text(info$text, x = unit(0.1, "inches"), y = unit(0.65, "npc"),
                just = c("left", "centre"),
                gp = gpar(fontfamily = "mono", fontsize = 7, fontface = "bold",
                          col = text_col))

      # Value (right of name or far right)
      val_txt <- if (!is.null(info$value_text)) info$value_text else ""
      if (nzchar(val_txt)) {
        grid.text(val_txt, x = unit(1, "npc") - unit(0.1, "inches"),
                  y = unit(0.65, "npc"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 7, fontface = "bold",
                            col = text_col))
      }

      # Subtitle (bottom right)
      if (nzchar(info$subtitle)) {
        grid.text(info$subtitle, x = unit(1, "npc") - unit(0.1, "inches"),
                  y = unit(0.25, "npc"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 6,
                            col = KSAL_PDF$text_dim))
      }

      # Kind label for infrastructure (bottom right)
      if (nzchar(info$kind_label)) {
        grid.text(info$kind_label, x = unit(1, "npc") - unit(0.1, "inches"),
                  y = unit(0.25, "npc"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 6,
                            col = KSAL_PDF$text_mute))
      }
    }

    upViewport()  # slot box
  }

  upViewport()  # rack diagram
  upViewport()  # page layout

  # --- footer ---
  pushViewport(viewport(layout.pos.row = 3))
  grid.text(sprintf("KSL HPC Operations Console  \u00b7  Generated %s  \u00b7  Mode: %s",
                    format(Sys.time(), "%Y-%m-%d %H:%M"), mode),
            gp = gpar(fontfamily = "mono", fontsize = 7, col = KSAL_PDF$text_mute))
  upViewport()
}

# Main export function: render all racks to a PDF file
ksl_export_racks_pdf <- function(data, mode, output_file) {
  if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
    stop("No rack data available")
  }
  racks <- data$racks
  nodes <- data$nodes
  total <- length(racks)
  pdf(output_file, width = 8.5, height = 11, paper = "letter",
      bg = KSAL_PDF$page_bg)
  on.exit(dev.off())
  for (i in seq_len(total)) {
    rack <- racks[[i]]
    ksl_pdf_draw_rack(rack, nodes, mode, i, total)
  }
  invisible(output_file)
}
