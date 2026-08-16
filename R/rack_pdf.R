# =============================================================================
# rack_pdf.R — export rack layout to PDF matching the website grid layout
# =============================================================================
#
# Landscape PDF, multiple racks per page in a grid, matching the web UI:
# dark background, colored server slots, RU labels, infrastructure accents,
# multi-U devices as one tall box. 4 pages for 27 racks (7 per page).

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

KSAL_PDF_RACKS_PER_PAGE <- 10  # 27 racks → 3 pages (10+10+7)
KSAL_PDF_GRID_COLS <- 5        # 5 columns per row in the grid

# Draw hatched diagonal pattern for empty/nodata slots
ksl_pdf_hatch <- function(col1, col2, line_spacing = 3) {
  w <- convertWidth(unit(1, "npc"), "mm", valueOnly = TRUE)
  h <- convertHeight(unit(1, "npc"), "mm", valueOnly = TRUE)
  grid.rect(gp = gpar(col = NA, fill = col1))
  n <- ceiling((w + h) / line_spacing)
  for (i in seq_len(n)) {
    x_offset <- i * line_spacing - h
    if (x_offset < 0) {
      grid.lines(x = unit(c(0, -x_offset), "mm"), y = unit(c(-x_offset, 0), "mm"),
                 gp = gpar(col = col2, lwd = 0.2))
    } else if (x_offset > w) {
      grid.lines(x = unit(c(x_offset - h, w), "mm"), y = unit(c(0, w - x_offset + h), "mm"),
                 gp = gpar(col = col2, lwd = 0.2))
    } else {
      grid.lines(x = unit(c(x_offset, x_offset + h), "mm"), y = unit(c(0, h), "mm"),
                 gp = gpar(col = col2, lwd = 0.2))
    }
  }
}

# Get slot appearance — reuses ksl_slot_appearance from rack_ui.R
ksl_pdf_slot_info <- function(slot, nodes, mode) {
  if (identical(slot$kind, "empty")) {
    return(list(colour = KSAL_PDF$empty_bg, text = "", value_text = "",
                subtitle = "", kind_label = "", is_empty = TRUE,
                unavailable = FALSE, off = FALSE, stale = FALSE, accent = NULL))
  }

  if (!isTRUE(slot$is_server)) {
    kind_label <- toupper(slot$kind)
    accent <- switch(slot$kind,
      network = KSAL_PDF$network_accent,
      storage = KSAL_PDF$storage_accent,
      KSAL_PDF$infra_accent)
    return(list(colour = KSAL_PDF$infra_bg, text = slot$device, value_text = "",
                subtitle = "", kind_label = kind_label,
                is_empty = FALSE, unavailable = FALSE,
                off = FALSE, stale = FALSE, accent = accent))
  }

  device_name <- slot$device
  if (is.null(device_name) || !nzchar(device_name)) {
    return(list(colour = KSAL_PDF$unknown_bg, text = "NO DATA", value_text = "",
                subtitle = "", kind_label = "", is_empty = FALSE,
                unavailable = TRUE, off = FALSE, stale = FALSE, accent = NULL))
  }

  resolved <- tryCatch(ksl_resolve_node(device_name, nodes), error = function(e) NULL)
  node <- if (!is.null(resolved)) nodes[[resolved]] else NULL

  if (is.null(node)) {
    accent <- if (identical(slot$kind, "headnode")) KSAL_PDF$headnode_accent else NULL
    return(list(colour = KSAL_PDF$unknown_bg, text = device_name, value_text = "",
                subtitle = "no telemetry", kind_label = "",
                is_empty = FALSE, unavailable = TRUE,
                off = FALSE, stale = FALSE, accent = accent))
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

# Draw a single rack inside a viewport (used in the grid)
ksl_pdf_draw_rack_in_vp <- function(rack, nodes, mode) {
  slots <- rack$slots
  if (is.null(slots)) slots <- list()
  height <- rack$height
  if (is.null(height) || height < 1) height <- 42

  # Only origin slots (multi-U devices span from origin)
  origin_slots <- Filter(function(s) isTRUE(s$is_origin), slots)
  n_slots <- length(origin_slots)

  if (n_slots == 0) {
    grid.text("empty", gp = gpar(col = KSAL_PDF$text_dim, fontsize = 8))
    return()
  }

  # Rack header
  pushViewport(viewport(layout = grid.layout(2, 1,
    heights = unit.c(unit(0.22, "inches"), unit(1, "null")))))

  pushViewport(viewport(layout.pos.row = 1))
  grid.text(rack$rack,
            x = unit(0, "npc"), just = c("left", "centre"),
            gp = gpar(fontfamily = "mono", fontsize = 10, fontface = "bold",
                      col = KSAL_PDF$text))
  # Summary
  sc <- if (is.null(rack$server_count)) 0 else rack$server_count
  fu <- if (is.null(rack$free_units)) 0 else rack$free_units
  grid.text(sprintf("%d srv \u00b7 %d free", sc, fu),
            x = unit(1, "npc"), just = c("right", "centre"),
            gp = gpar(fontfamily = "mono", fontsize = 6, col = KSAL_PDF$text_dim))
  upViewport()

  # Rack body: RU labels + slots
  pushViewport(viewport(layout.pos.row = 2))

  slot_heights <- sapply(origin_slots, function(s) {
    h <- if (is.null(s$height)) 1 else s$height
    max(h, 1)
  })

  pushViewport(viewport(
    layout = grid.layout(n_slots, 2,
      widths = unit.c(unit(0.28, "inches"), unit(1, "null")),
      heights = unit(slot_heights, rep("null", n_slots))),
    gp = gpar(fill = KSAL_PDF$rack_bg)))

  # Rack outer border + inner shadow
  grid.rect(gp = gpar(col = KSAL_PDF$rack_border, fill = KSAL_PDF$rack_bg, lwd = 1))
  pushViewport(viewport(x = unit(0, "npc"), width = unit(2, "pt"),
                        just = c("left", "centre")))
  grid.rect(gp = gpar(col = NA, fill = KSAL_PDF$rack_shadow))
  upViewport()
  pushViewport(viewport(x = unit(1, "npc"), width = unit(2, "pt"),
                        just = c("right", "centre")))
  grid.rect(gp = gpar(col = NA, fill = KSAL_PDF$rack_shadow))
  upViewport()

  for (i in seq_len(n_slots)) {
    slot <- origin_slots[[i]]
    info <- ksl_pdf_slot_info(slot, nodes, mode)
    h <- if (is.null(slot$height)) 1 else slot$height
    ru <- slot$ru
    bottom_ru <- ru - h + 1

    # RU label
    pushViewport(viewport(layout.pos.row = i, layout.pos.col = 1))
    if (h > 1) {
      grid.text(sprintf("U%02d", ru),
                y = unit(1, "npc") - unit(1, "pt"),
                just = c("centre", "top"),
                gp = gpar(fontfamily = "mono", fontsize = 5, col = KSAL_PDF$text_mute))
      grid.text(sprintf("U%02d", bottom_ru),
                y = unit(1, "pt"),
                just = c("centre", "bottom"),
                gp = gpar(fontfamily = "mono", fontsize = 5, col = KSAL_PDF$text_mute))
    } else {
      grid.text(sprintf("U%02d", ru),
                gp = gpar(fontfamily = "mono", fontsize = 5, col = KSAL_PDF$text_mute))
    }
    upViewport()

    # Slot box
    pushViewport(viewport(layout.pos.row = i, layout.pos.col = 2))

    if (info$is_empty) {
      ksl_pdf_hatch(KSAL_PDF$empty_bg, KSAL_PDF$empty_bg2)
      grid.rect(gp = gpar(col = "#1a1e26", fill = NA, lwd = 0.3))
    } else if (isTRUE(info$unavailable) && !isTRUE(info$off)) {
      ksl_pdf_hatch(KSAL_PDF$nodata_bg, KSAL_PDF$nodata_bg2)
      grid.rect(gp = gpar(col = KSAL_PDF$slot_border, fill = NA, lwd = 0.3))
      if (!is.null(info$accent)) {
        pushViewport(viewport(x = unit(0, "npc"), width = unit(2, "pt"),
                              just = c("left", "centre")))
        grid.rect(gp = gpar(col = NA, fill = info$accent))
        upViewport()
      }
      grid.text(info$text, x = unit(0.06, "inches"), just = c("left", "centre"),
                gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                          col = KSAL_PDF$text_dim))
      val <- if (!is.null(info$value_text) && nzchar(info$value_text) &&
                 info$value_text != "NO DATA") info$value_text
             else if (nzchar(info$subtitle)) info$subtitle else ""
      if (nzchar(val)) {
        grid.text(val, x = unit(1, "npc") - unit(0.06, "inches"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 4, col = KSAL_PDF$text_mute))
      }
    } else {
      grid.rect(gp = gpar(col = KSAL_PDF$slot_border, fill = info$colour, lwd = 0.3))
      if (!is.null(info$accent)) {
        pushViewport(viewport(x = unit(0, "npc"), width = unit(2, "pt"),
                              just = c("left", "centre")))
        grid.rect(gp = gpar(col = NA, fill = info$accent))
        upViewport()
      }
      if (isTRUE(info$stale)) {
        grid.rect(gp = gpar(col = "#b8860b", fill = NA, lwd = 0.3, lty = "dashed"))
      }
      text_col <- if (isTRUE(info$off)) KSAL_PDF$text_dim else KSAL_PDF$text
      grid.text(info$text, x = unit(0.06, "inches"), y = unit(0.62, "npc"),
                just = c("left", "centre"),
                gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                          col = text_col))
      val <- if (!is.null(info$value_text)) info$value_text else ""
      if (nzchar(val)) {
        grid.text(val, x = unit(1, "npc") - unit(0.06, "inches"),
                  y = unit(0.62, "npc"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                            col = text_col))
      }
      if (nzchar(info$kind_label)) {
        grid.text(info$kind_label, x = unit(1, "npc") - unit(0.06, "inches"),
                  y = unit(0.25, "npc"),
                  just = c("right", "centre"),
                  gp = gpar(fontfamily = "mono", fontsize = 4, col = KSAL_PDF$text_mute))
      }
    }
    upViewport()
  }
  upViewport()  # rack body
  upViewport()  # rack header+body
}

# Draw one page of the grid (up to KSAL_PDF_RACKS_PER_PAGE racks)
ksl_pdf_draw_page <- function(page_racks, nodes, mode, page_num, total_pages) {
  grid.newpage()
  grid.rect(gp = gpar(col = NA, fill = KSAL_PDF$page_bg))

  n <- length(page_racks)
  n_rows <- ceiling(n / KSAL_PDF_GRID_COLS)

  # Page layout: title bar + grid + footer
  pushViewport(viewport(layout = grid.layout(3, 1,
    heights = unit.c(unit(0.35, "inches"), unit(1, "null"), unit(0.22, "inches")))))

  # Title bar
  pushViewport(viewport(layout.pos.row = 1))
  grid.text("KSL HPC Operations Console \u2014 Rack Layout",
            x = unit(0.3, "inches"), just = c("left", "centre"),
            gp = gpar(fontfamily = "mono", fontsize = 12, fontface = "bold",
                      col = KSAL_PDF$text))
  grid.text(sprintf("Mode: %s  \u00b7  Page %d / %d  \u00b7  %s",
                    mode, page_num, total_pages,
                    format(Sys.time(), "%Y-%m-%d %H:%M")),
            x = unit(1, "npc") - unit(0.3, "inches"), just = c("right", "centre"),
            gp = gpar(fontfamily = "mono", fontsize = 8, col = KSAL_PDF$text_dim))
  grid.lines(y = unit(0, "npc"), gp = gpar(col = KSAL_PDF$rack_border, lwd = 0.5))
  upViewport()

  # Grid of racks
  pushViewport(viewport(layout.pos.row = 2,
                        x = unit(0.3, "inches"),
                        width = unit(1, "npc") - unit(0.6, "inches"),
                        just = c("left", "centre")))

  pushViewport(viewport(
    layout = grid.layout(n_rows, KSAL_PDF_GRID_COLS,
      widths = rep(unit(1, "null"), KSAL_PDF_GRID_COLS),
      heights = rep(unit(1, "null"), n_rows))))

  for (i in seq_len(n)) {
    row_idx <- ceiling(i / KSAL_PDF_GRID_COLS)
    col_idx <- ((i - 1) %% KSAL_PDF_GRID_COLS) + 1
    pushViewport(viewport(layout.pos.row = row_idx, layout.pos.col = col_idx))
    # Add small padding inside each grid cell
    pushViewport(viewport(x = unit(0.05, "inches"),
                          width = unit(1, "npc") - unit(0.1, "inches"),
                          just = c("left", "centre")))
    ksl_pdf_draw_rack_in_vp(page_racks[[i]], nodes, mode)
    upViewport()
    upViewport()
  }

  upViewport()  # grid
  upViewport()  # content area

  # Footer
  pushViewport(viewport(layout.pos.row = 3))
  grid.lines(y = unit(1, "npc"), gp = gpar(col = KSAL_PDF$rack_border, lwd = 0.5))
  grid.text(sprintf("Generated %s  \u00b7  %d racks total  \u00b7  KSL HPC Operations Console",
                    format(Sys.time(), "%Y-%m-%d %H:%M"),
                    # total racks passed via parent env
                    tryCatch(total_pages, error = function(e) 0)),
            x = unit(0.3, "inches"), just = c("left", "centre"),
            gp = gpar(fontfamily = "mono", fontsize = 6, col = KSAL_PDF$text_mute))
  upViewport()
}

# Main export function: render all racks to a landscape PDF
ksl_export_racks_pdf <- function(data, mode, output_file) {
  if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
    stop("No rack data available")
  }

  rack_list <- data$racks
  nodes <- data$nodes
  total_racks <- length(rack_list)
  total_pages <- ceiling(total_racks / KSAL_PDF_RACKS_PER_PAGE)

  # Landscape letter: 11 x 8.5 inches
  pdf(output_file, width = 11, height = 8.5, paper = "special",
      bg = KSAL_PDF$page_bg)
  on.exit(dev.off())

  for (page in seq_len(total_pages)) {
    lo <- (page - 1) * KSAL_PDF_RACKS_PER_PAGE + 1
    hi <- min(page * KSAL_PDF_RACKS_PER_PAGE, total_racks)
    page_racks <- rack_list[lo:hi]
    ksl_pdf_draw_page(page_racks, nodes, mode, page, total_pages)
  }

  invisible(output_file)
}
