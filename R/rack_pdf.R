# =============================================================================
# rack_pdf.R — export rack layout to PDF using grid graphics
# =============================================================================
#
# Draws a physical rack elevation diagram for all racks, one per page,
# showing RU numbers, device names, types, and the current mode values.
# Uses base R grid graphics — no external PDF tools needed.

library(grid)

# Colour palette matching the web UI (dark theme adapted for print)
KSAL_PDF_COLORS <- list(
  bg          = "#ffffff",
  text        = "#1a1a1a",
  text_dim    = "#666666",
  border      = "#cccccc",
  border_dark = "#999999",
  empty_bg    = "#f5f5f5",
  server_bg   = "#e8f0fe",
  server_off  = "#f0f0f0",
  headnode_bg = "#fef3e8",
  network_bg  = "#e8f5f0",
  infra_bg    = "#f0e8f5",
  storage_bg  = "#f5f0e8",
  good        = "#2d8659",
  warn        = "#b8860b",
  bad         = "#c0392b",
  stale       = "#888888",
  nodata      = "#dddddd",
  unknown     = "#f0f0f0"
)

# Map mode value status to a fill colour for the slot box
ksl_pdf_slot_color <- function(slot, nodes, mode) {
  if (identical(slot$kind, "empty")) return(KSAL_PDF_COLORS$empty_bg)
  if (!isTRUE(slot$is_server)) {
    col <- switch(slot$kind,
      network = KSAL_PDF_COLORS$network_bg,
      infrastructure = KSAL_PDF_COLORS$infra_bg,
      storage = KSAL_PDF_COLORS$storage_bg,
      KSAL_PDF_COLORS$infra_bg)
    return(col)
  }
  # Server: try to get mode value
  device_name <- slot$device
  if (is.null(device_name) || !nzchar(device_name)) return(KSAL_PDF_COLORS$unknown)
  resolved <- tryCatch(ksl_resolve_node(device_name, nodes), error = function(e) NULL)
  node <- if (!is.null(resolved)) nodes[[resolved]] else NULL
  if (is.null(node)) return(KSAL_PDF_COLORS$unknown)
  mv <- if (is.list(node$modes) && mode %in% names(node$modes)) node$modes[[mode]] else NULL
  if (is.null(mv)) return(KSAL_PDF_COLORS$nodata)
  # Use the colour from ksl_slot_appearance if available
  look <- tryCatch(ksl_slot_appearance(mv, mode), error = function(e) NULL)
  if (!is.null(look) && !is.null(look$colour)) return(look$colour)
  KSAL_PDF_COLORS$nodata
}

# Get the text label for a slot in the given mode
ksl_pdf_slot_label <- function(slot, nodes, mode) {
  if (identical(slot$kind, "empty")) return("")
  device_name <- slot$device
  if (is.null(device_name) || !nzchar(device_name)) return("")
  if (!isTRUE(slot$is_server)) return(device_name)
  resolved <- tryCatch(ksl_resolve_node(device_name, nodes), error = function(e) NULL)
  node <- if (!is.null(resolved)) nodes[[resolved]] else NULL
  if (is.null(node)) return(device_name)
  mv <- if (is.list(node$modes) && mode %in% names(node$modes)) node$modes[[mode]] else NULL
  look <- tryCatch(ksl_slot_appearance(mv, mode), error = function(e) NULL)
  val_txt <- if (!is.null(look) && !is.null(look$text)) look$text else ""
  paste(device_name, val_txt)
}

# Draw a single rack on the current grid viewport
ksl_pdf_draw_rack <- function(rack, nodes, mode, rack_num, total_racks) {
  grid.newpage()
  # Page layout: title at top, rack diagram below
  pushViewport(viewport(layout = grid.layout(3, 1,
    heights = unit(c(0.6, 0.15, 1), c("inches", "inches", "null")))))

  # Title
  pushViewport(viewport(layout.pos.row = 1))
  title_text <- sprintf("Rack %s  (%d of %d)", rack$rack, rack_num, total_racks)
  server_count <- if (is.null(rack$server_count)) 0 else rack$server_count
  free_units <- if (is.null(rack$free_units)) 0 else rack$free_units
  sub_text <- sprintf("%d servers  \u00b7  %d free U  \u00b7  mode: %s",
                      server_count, free_units, mode)
  grid.text(title_text, x = unit(0.5, "inches"), just = "left",
            gp = gpar(fontsize = 16, fontface = "bold", col = KSAL_PDF_COLORS$text))
  grid.text(sub_text, x = unit(0.5, "inches"), y = unit(0.3, "inches"),
            just = "left", gp = gpar(fontsize = 10, col = KSAL_PDF_COLORS$text_dim))
  upViewport()

  # Column headers
  pushViewport(viewport(layout.pos.row = 2))
  grid.text("RU", x = unit(0.3, "inches"), just = "centre",
            gp = gpar(fontsize = 8, fontface = "bold", col = KSAL_PDF_COLORS$text_dim))
  grid.text("Device", x = unit(1.0, "inches"), just = "left",
            gp = gpar(fontsize = 8, fontface = "bold", col = KSAL_PDF_COLORS$text_dim))
  upViewport()

  # Rack diagram
  pushViewport(viewport(layout.pos.row = 3))
  height <- rack$height
  if (is.null(height) || height < 1) height <- 42
  slots <- rack$slots
  if (is.null(slots)) slots <- list()

  # Layout: RU label column + slot column
  ru_col_w <- unit(0.5, "inches")
  slot_col_w <- unit(1, "null")
  pushViewport(viewport(layout = grid.layout(height, 2,
    widths = unit.c(ru_col_w, slot_col_w)),
    default.units = "npc"))

  for (i in seq_along(slots)) {
    slot <- slots[[i]]
    ru <- slot$ru
    h <- if (is.null(slot$height)) 1 else slot$height
    # Grid layout is top-to-bottom, slots are already RU descending
    row_idx <- i

    # RU label
    pushViewport(viewport(layout.pos.row = row_idx, layout.pos.col = 1))
    grid.rect(gp = gpar(col = KSAL_PDF_COLORS$border, fill = KSAL_PDF_COLORS$bg))
    grid.text(sprintf("U%02d", ru), gp = gpar(fontsize = 7, col = KSAL_PDF_COLORS$text_dim))
    upViewport()

    # Slot box
    pushViewport(viewport(layout.pos.row = row_idx, layout.pos.col = 2))
    fill <- ksl_pdf_slot_color(slot, nodes, mode)
    label <- ksl_pdf_slot_label(slot, nodes, mode)
    kind_label <- if (identical(slot$kind, "empty")) "" else toupper(slot$kind)

    grid.rect(gp = gpar(col = KSAL_PDF_COLORS$border_dark, fill = fill, lwd = 0.5))

    if (!identical(slot$kind, "empty") && nzchar(label)) {
      # Split device name and value
      parts <- strsplit(label, " ", fixed = TRUE)[[1]]
      device_name <- parts[1]
      val_txt <- if (length(parts) > 1) paste(parts[-1], collapse = " ") else ""

      grid.text(device_name, x = unit(0.1, "inches"), just = "left",
                gp = gpar(fontsize = 7, col = KSAL_PDF_COLORS$text))
      if (nzchar(val_txt)) {
        grid.text(val_txt, x = unit(0.1, "inches"),
                  y = unit(0.3, "npc"), just = "left",
                  gp = gpar(fontsize = 6, col = KSAL_PDF_COLORS$text_dim))
      }
      if (nzchar(kind_label) && !isTRUE(slot$is_server)) {
        grid.text(kind_label, x = unit(1, "npc") - unit(0.1, "inches"),
                  just = "right", gp = gpar(fontsize = 6, col = KSAL_PDF_COLORS$text_dim))
      }
    } else if (identical(slot$kind, "empty")) {
      grid.text("+", gp = gpar(fontsize = 8, col = KSAL_PDF_COLORS$text_dim))
    }
    upViewport()
  }

  upViewport()  # rack diagram
  upViewport()  # page

  # Footer
  grid.text(sprintf("KSL HPC Operations Console  \u00b7  Generated %s",
                    format(Sys.time(), "%Y-%m-%d %H:%M")),
            x = unit(0.5, "npc"), y = unit(0.2, "inches"),
            gp = gpar(fontsize = 7, col = KSAL_PDF_COLORS$text_dim))
}

# Main export function: render all racks to a PDF file
ksl_export_racks_pdf <- function(data, mode, output_file) {
  if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
    stop("No rack data available")
  }
  racks <- data$racks
  nodes <- data$nodes
  total <- length(racks)
  pdf(output_file, width = 8.5, height = 11, paper = "letter")
  on.exit(dev.off())
  for (i in seq_len(total)) {
    rack <- racks[[i]]
    ksl_pdf_draw_rack(rack, nodes, mode, i, total)
  }
  invisible(output_file)
}
