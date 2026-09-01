# =============================================================================
# rack_pdf.R — export rack layout to PDF from racks.csv using simple R plotting
# =============================================================================
#
# Direct coordinate calculation — no nested grid viewports.
# Landscape letter (11x8.5"), 10 racks per page (2 rows of 5).
# Black background, Slurm state color legend on each page.

library(grid)

COPS_PDF_THEME_COLOR <- list(
  page_bg     = "#000000",
  rack_bg     = "#0a0a0a",
  rack_border = "#333333",
  rack_shadow = "#1a1a1a",
  text        = "#f2f5f9",
  text_dim    = "#8b949e",
  text_mute   = "#6e7681",
  empty_bg    = "#111111",
  infra_bg    = "#1a1a1a",
  network_accent  = "#4a7fa8",
  storage_accent  = "#8a6da8",
  infra_accent    = "#55617a",
  headnode_accent = "#c9a227",
  unknown_bg  = "#2a2a2a",
  slot_border = "#000000"
)

# Slurm state colors (from rack_ui.R COPS_SLURM_COLOURS)
COPS_PDF_SLURM_COLORS <- list(
  IDLE       = "#2E7D4F",
  MIXED      = "#2F6E8F",
  "MIXED-"   = "#2F6E8F",
  ALLOCATED  = "#3A5FA8",
  DRAIN      = "#8A6D1F",
  DRAINING   = "#A5741B",
  DRAINED    = "#8A6D1F",
  DOWN       = "#B23434",
  FAIL       = "#8E2020",
  FAILING    = "#8E2020",
  RESERVED   = "#6A5A9A",
  COMPLETING = "#5A7A8A",
  UNKNOWN    = "#4A5160"
)

COPS_PDF_RACKS_PER_PAGE <- 10
COPS_PDF_GRID_COLS <- 5

# Page dimensions in inches (landscape letter)
PAGE_W <- 11
PAGE_H <- 8.5

cops_pdf_cluster_label <- function(cluster) {
  raw <- cops_rack_scalar(cluster, "")
  if (!nzchar(raw) || identical(tolower(raw), "unassigned")) return("UNASSIGNED")
  label <- cops_cluster_display(raw)
  if (nzchar(label)) label else toupper(raw)
}

cops_pdf_overview_slot <- function(node, cluster = NULL) {
  overview <- cops_overview_badges(node)
  labels <- vapply(overview$badges, function(badge) cops_rack_scalar(badge$text, ""), "")
  labels <- labels[nzchar(labels)]
  labels <- c(labels, cops_pdf_cluster_label(cluster))
  list(fill = overview$colour, text = paste(labels, collapse = " · "))
}

cops_pdf_build_slots <- function(csv_path) {
  layout <- cops_load_local_racks(csv_path)
  racks <- list()
  for (rack_name in names(layout$racks)) {
    entry <- layout$racks[[rack_name]]
    slots <- cops_build_local_rack_slots(entry)
    racks[[rack_name]] <- list(
      rack = rack_name,
      height = entry$height,
      slots = slots,
      server_count = entry$server_count,
      free_units = entry$free_units
    )
  }
  racks
}

# Draw the color legend at the bottom of the page, adapted to the mode
cops_pdf_draw_legend <- function(x, y, w, mode) {
  if (identical(mode, "overview")) {
    grid.text("OVERVIEW · ON/OFF · power (W) · scheduler state · CPU · GPU · cluster",
      x = unit(x, "inches"), y = unit(y + 0.06, "inches"),
      just = c("left", "centre"),
      gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                col = COPS_PDF_THEME_COLOR$text))
    return(invisible(NULL))
  }
  discrete_modes <- c("slurm", "health", "power_state")

  if (mode %in% discrete_modes) {
    # Discrete state legend
    pal <- switch(mode,
      slurm       = COPS_PDF_SLURM_COLORS,
      health      = list(HEALTHY="#2E7D4F", WARNING="#A5741B", CRITICAL="#B23434",
                         OFF="#1a1d24", "SSH UNAVAILABLE"="#7A4A8A",
                         "BMC UNAVAILABLE"="#6A5A9A", "GPU DRIVER ERROR"="#A03A6A",
                         "HARDWARE ALERT"="#8E2020", STALE="#5A6070", UNKNOWN="#4A5160"),

      power_state = list(ON="#2E7D4F", OFF="#1a1d24", UNKNOWN="#4A5160"),
      COPS_PDF_SLURM_COLORS)

    states <- names(pal)
    n <- length(states)
    item_w <- w / n
    swatch_w <- 0.08
    gap <- 0.02

    for (i in seq_len(n)) {
      state <- states[i]
      col <- pal[[state]]
      ix <- x + (i - 1) * item_w

      grid.rect(x = unit(ix, "inches"), y = unit(y, "inches"),
                width = unit(swatch_w, "inches"), height = unit(0.12, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = col, fill = col, lwd = 0.5))
      grid.text(state,
        x = unit(ix + swatch_w + gap, "inches"),
        y = unit(y + 0.06, "inches"),
        just = c("left", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                  col = col))
    }
  } else {
    # Continuous heat scale legend (temperature, power, cpu, gpu)
    maxv <- COPS_SCALE_MAX[[mode]]
    if (is.null(maxv)) maxv <- 100
    minv <- if (identical(mode, "temperature")) 18 else 0

    label_text <- switch(mode,
      temperature = "Temperature (C)",
      power       = "Power (W)",
      cpu         = "CPU",
      gpu         = "GPU",
      "Value")

    ticks <- seq(minv, maxv, length.out = 6)
    n <- length(ticks)
    # Reserve space for label on the left
    label_w <- 0.7
    scale_w <- w - label_w - 0.1
    item_w <- scale_w / n
    swatch_w <- item_w - 0.04

    # Label
    grid.text(label_text,
      x = unit(x, "inches"),
      y = unit(y + 0.06, "inches"),
      just = c("left", "centre"),
      gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                col = COPS_PDF_THEME_COLOR$text))

    for (i in seq_len(n)) {
      v <- ticks[i]
      frac <- (v - minv) / (maxv - minv)
      col <- cops_metric_color(mode, frac)
      ix <- x + label_w + (i - 1) * item_w

      grid.rect(x = unit(ix, "inches"), y = unit(y, "inches"),
                width = unit(swatch_w, "inches"), height = unit(0.12, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = col, fill = col, lwd = 0.5))
      grid.text(sprintf("%g", round(v)),
        x = unit(ix + swatch_w / 2, "inches"),
        y = unit(y + 0.16, "inches"),
        just = c("centre", "bottom"),
        gp = gpar(fontfamily = "mono", fontsize = 4, col = COPS_PDF_THEME_COLOR$text_dim))
    }

    # No-data swatch at the end
    nd_x <- x + label_w + n * item_w + 0.05
    grid.rect(x = unit(nd_x, "inches"), y = unit(y, "inches"),
              width = unit(0.08, "inches"), height = unit(0.12, "inches"),
              just = c("left", "bottom"),
              gp = gpar(col = "#333333", fill = "#2b3240", lwd = 0.5))
    grid.text("no data",
      x = unit(nd_x + 0.1, "inches"),
      y = unit(y + 0.06, "inches"),
      just = c("left", "centre"),
      gp = gpar(fontfamily = "mono", fontsize = 4, col = COPS_PDF_THEME_COLOR$text_dim))
  }
}

# Draw a single rack at position (x, y) with given width and height in inches.
# Origin (0,0) is bottom-left of the page. The rack is drawn top-down from y.
cops_pdf_draw_rack <- function(rack, x, y, w, h, nodes, mode) {
  slots <- rack$slots
  if (is.null(slots)) slots <- list()
  height <- rack$height
  if (is.null(height) || height < 1) height <- 42

  origin_slots <- Filter(function(s) isTRUE(s$is_origin), slots)
  n_slots <- length(origin_slots)

  # Header height
  hdr_h <- 0.16
  body_h <- h - hdr_h
  body_top <- y - hdr_h

  # Draw rack name only (no S/F counts)
  grid.text(rack$rack,
    x = unit(x + 0.02, "inches"), y = unit(y - hdr_h / 2, "inches"),
    just = c("left", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 8, fontface = "bold",
              col = COPS_PDF_THEME_COLOR$text))

  if (n_slots == 0) {
    grid.rect(x = unit(x, "inches"), y = unit(body_top - body_h, "inches"),
              width = unit(w, "inches"), height = unit(body_h, "inches"),
              just = c("left", "bottom"),
              gp = gpar(col = COPS_PDF_THEME_COLOR$rack_border, fill = COPS_PDF_THEME_COLOR$rack_bg, lwd = 0.8))
    grid.text("empty",
      x = unit(x + w / 2, "inches"), y = unit(body_top - body_h / 2, "inches"),
      gp = gpar(fontfamily = "mono", fontsize = 6, col = COPS_PDF_THEME_COLOR$text_dim))
    return()
  }

  # Rack frame
  grid.rect(x = unit(x, "inches"), y = unit(body_top - body_h, "inches"),
            width = unit(w, "inches"), height = unit(body_h, "inches"),
            just = c("left", "bottom"),
            gp = gpar(col = COPS_PDF_THEME_COLOR$rack_border, fill = COPS_PDF_THEME_COLOR$rack_bg, lwd = 0.8))

  # Inner shadow stripes
  grid.rect(x = unit(x, "inches"), y = unit(body_top - body_h, "inches"),
            width = unit(1.5, "pt"), height = unit(body_h, "inches"),
            just = c("left", "bottom"),
            gp = gpar(col = NA, fill = COPS_PDF_THEME_COLOR$rack_shadow))
  grid.rect(x = unit(x + w, "inches"), y = unit(body_top - body_h, "inches"),
            width = unit(1.5, "pt"), height = unit(body_h, "inches"),
            just = c("right", "bottom"),
            gp = gpar(col = NA, fill = COPS_PDF_THEME_COLOR$rack_shadow))

  # Column widths
  ru_w <- 0.18  # RU label column
  slot_w <- w - ru_w - 0.01

  # Each RU is equal height: divide by rack height (42U)
  unit_h <- body_h / height

  # Draw slots top-down
  cur_y <- body_top
  for (i in seq_len(n_slots)) {
    slot <- origin_slots[[i]]
    sh <- if (is.null(slot$height)) 1 else slot$height
    sh <- max(sh, 1)
    slot_h <- unit_h * sh
    slot_top <- cur_y
    slot_bottom <- cur_y - slot_h

    ru <- slot$ru
    bottom_ru <- ru - sh + 1
    kind <- slot$kind
    device <- if (is.null(slot$device)) "" else slot$device
    is_server <- isTRUE(slot$is_server)

    # RU label — show number for every RU the slot covers, at each RU's center
    for (u in seq_len(sh)) {
      ru_num <- ru - (u - 1)
      u_top <- slot_top - (u - 1) * unit_h
      u_bottom <- u_top - unit_h
      grid.text(sprintf("%d", ru_num),
        x = unit(x + ru_w / 2, "inches"),
        y = unit((u_top + u_bottom) / 2, "inches"),
        just = c("centre", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 4.5, col = COPS_PDF_THEME_COLOR$text_mute))
    }

    # Slot box position
    sx <- x + ru_w
    sy <- slot_bottom
    sw <- slot_w

    if (identical(kind, "empty")) {
      grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                width = unit(sw, "inches"), height = unit(slot_h, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = "#222222", fill = COPS_PDF_THEME_COLOR$empty_bg, lwd = 0.2))
    } else if (!is_server) {
      accent <- switch(kind,
        network = COPS_PDF_THEME_COLOR$network_accent,
        storage = COPS_PDF_THEME_COLOR$storage_accent,
        COPS_PDF_THEME_COLOR$infra_accent)
      grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                width = unit(sw, "inches"), height = unit(slot_h, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = COPS_PDF_THEME_COLOR$infra_bg, fill = COPS_PDF_THEME_COLOR$infra_bg, lwd = 0.2))
      # Accent stripe
      grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                width = unit(1.5, "pt"), height = unit(slot_h, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = NA, fill = accent))
      grid.text(device,
        x = unit(sx + 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("left", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                  col = COPS_PDF_THEME_COLOR$text_dim))
      grid.text(toupper(kind),
        x = unit(sx + sw - 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("right", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 4, col = COPS_PDF_THEME_COLOR$text_mute))
    } else {
      # Server: resolve node and use Slurm state color + text
      resolved <- if (nzchar(device)) tryCatch(
        cops_resolve_node(device, nodes), error = function(e) NULL) else NULL
      node <- if (!is.null(resolved)) nodes[[resolved]] else NULL
      if (identical(mode, "overview")) {
        summary <- cops_pdf_overview_slot(node, slot$cluster)
        fill <- summary$fill
        state_text <- summary$text
      } else {
        mv <- if (!is.null(node) && is.list(node$modes) && mode %in% names(node$modes))
          node$modes[[mode]] else NULL
        look <- tryCatch(cops_slot_appearance(mv, mode, node),
                         error = function(e) NULL)
        if (!is.null(look)) {
          fill <- look$colour
          state_text <- if (!is.null(look$text)) look$text else ""
        } else {
          fill <- COPS_PDF_THEME_COLOR$unknown_bg
          state_text <- ""
        }
      }

      # Headnode gets gold border accent
      if (identical(kind, "headnode")) {
        border_col <- COPS_PDF_THEME_COLOR$headnode_accent
        accent <- COPS_PDF_THEME_COLOR$headnode_accent
      } else {
        border_col <- "#333333"
        accent <- NULL
      }

      # Slot box with state color fill
      grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                width = unit(sw, "inches"), height = unit(slot_h, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = border_col, fill = fill, lwd = 0.4))

      # Left accent stripe for headnode
      if (!is.null(accent)) {
        grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                  width = unit(2, "pt"), height = unit(slot_h, "inches"),
                  just = c("left", "bottom"),
                  gp = gpar(col = NA, fill = accent))
      }

      # Device name (left, white)
      grid.text(device,
        x = unit(sx + 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("left", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                  col = COPS_PDF_THEME_COLOR$text))

      # State text (right, white on colored fill)
      grid.text(state_text,
        x = unit(sx + sw - 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("right", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                  col = COPS_PDF_THEME_COLOR$text))
    }

    cur_y <- slot_bottom
  }
}

# Draw one page
cops_pdf_draw_page <- function(page_racks, page_num, total_pages, nodes, mode) {
  grid.newpage()
  grid.rect(gp = gpar(col = NA, fill = COPS_PDF_THEME_COLOR$page_bg))

  n <- length(page_racks)
  n_rows <- ceiling(n / COPS_PDF_GRID_COLS)

  # Margins
  margin <- 0.25
  title_h <- 0.28
  legend_h <- 0.25
  footer_h <- 0.15
  gap <- 0.08  # gap between rack cells

  # Usable area (subtract title, legend, footer)
  avail_w <- PAGE_W - 2 * margin
  avail_h <- PAGE_H - 2 * margin - title_h - legend_h - footer_h

  # Cell dimensions
  cell_w <- avail_w / COPS_PDF_GRID_COLS
  cell_h <- avail_h / n_rows

  # Rack dimensions (with small padding inside cell)
  rack_w <- cell_w - gap
  rack_h <- cell_h - gap

  # Title bar
  grid.text("COPS HPC Operations Console - Rack Layout",
    x = unit(margin, "inches"),
    y = unit(PAGE_H - margin - title_h / 2, "inches"),
    just = c("left", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 11, fontface = "bold",
              col = COPS_PDF_THEME_COLOR$text))
  grid.text(sprintf("Page %d / %d  -  %s",
            page_num, total_pages,
            format(Sys.time(), "%Y-%m-%d %H:%M")),
    x = unit(PAGE_W - margin, "inches"),
    y = unit(PAGE_H - margin - title_h / 2, "inches"),
    just = c("right", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 7, col = COPS_PDF_THEME_COLOR$text_dim))
  grid.lines(x = unit(c(margin, PAGE_W - margin), "inches"),
             y = unit(PAGE_H - margin - title_h, "inches"),
             gp = gpar(col = COPS_PDF_THEME_COLOR$rack_border, lwd = 0.5))

  # Draw racks
  for (i in seq_len(n)) {
    row_idx <- ceiling(i / COPS_PDF_GRID_COLS)  # 1=top row
    col_idx <- ((i - 1) %% COPS_PDF_GRID_COLS) + 1

    cell_x <- margin + (col_idx - 1) * cell_w
    content_top <- PAGE_H - margin - title_h
    cell_y_top <- content_top - (row_idx - 1) * cell_h

    rack_x <- cell_x + gap / 2
    rack_y_top <- cell_y_top - gap / 2

    cops_pdf_draw_rack(page_racks[[i]], rack_x, rack_y_top, rack_w, rack_h, nodes, mode)
  }

  # Legend separator line
  legend_y <- margin + footer_h + 0.05
  grid.lines(x = unit(c(margin, PAGE_W - margin), "inches"),
             y = unit(legend_y + legend_h - 0.02, "inches"),
             gp = gpar(col = COPS_PDF_THEME_COLOR$rack_border, lwd = 0.3))

  # Color legend (adapted to mode)
  cops_pdf_draw_legend(margin, legend_y, avail_w, mode)

  # Footer
  grid.text(sprintf("Generated %s  -  COPS HPC Operations Console",
            format(Sys.time(), "%Y-%m-%d %H:%M")),
    x = unit(margin, "inches"),
    y = unit(margin / 2, "inches"),
    just = c("left", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 5, col = COPS_PDF_THEME_COLOR$text_mute))
}

# Main export function
cops_export_racks_pdf <- function(data, mode, output_file) {
  csv_path <- COPS_CONFIG$racks_file
  if (!nzchar(csv_path) || !file.exists(csv_path)) {
    csv_path <- file.path(getwd(), "config", "racks.csv")
  }
  if (!file.exists(csv_path)) {
    stop("Racks CSV file not found")
  }

  racks <- cops_pdf_build_slots(csv_path)
  if (length(racks) == 0) {
    stop("No racks found in CSV: ", csv_path)
  }

  total_racks <- length(racks)
  total_pages <- ceiling(total_racks / COPS_PDF_RACKS_PER_PAGE)

  pdf(output_file, width = PAGE_W, height = PAGE_H, paper = "special",
      bg = COPS_PDF_THEME_COLOR$page_bg)
  on.exit(dev.off())

  for (page in seq_len(total_pages)) {
    lo <- (page - 1) * COPS_PDF_RACKS_PER_PAGE + 1
    hi <- min(page * COPS_PDF_RACKS_PER_PAGE, total_racks)
    page_racks <- racks[lo:hi]
    cops_pdf_draw_page(page_racks, page, total_pages, data$nodes, mode)
  }

  invisible(output_file)
}

# =============================================================================
# Black-and-white export: white background, black lines, text labels
# No colored fills — saves ink when printing.
# =============================================================================

COPS_PDF_THEME_BW <- list(
  page_bg  = "#ffffff",
  rack_bg  = "#ffffff",
  border   = "#000000",
  text     = "#000000",
  text_dim = "#666666",
  empty_bg = "#ffffff"
)

# Draw a single rack in B/W
cops_pdf_bw_draw_rack <- function(rack, x, y, w, h, nodes, mode) {
  slots <- rack$slots
  if (is.null(slots)) slots <- list()
  height <- rack$height
  if (is.null(height) || height < 1) height <- 42

  origin_slots <- Filter(function(s) isTRUE(s$is_origin), slots)
  n_slots <- length(origin_slots)

  hdr_h <- 0.16
  body_h <- h - hdr_h
  body_top <- y - hdr_h

  # Rack name
  grid.text(rack$rack,
    x = unit(x + 0.02, "inches"), y = unit(y - hdr_h / 2, "inches"),
    just = c("left", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 8, fontface = "bold",
              col = COPS_PDF_THEME_BW$text))

  if (n_slots == 0) {
    grid.rect(x = unit(x, "inches"), y = unit(body_top - body_h, "inches"),
              width = unit(w, "inches"), height = unit(body_h, "inches"),
              just = c("left", "bottom"),
              gp = gpar(col = COPS_PDF_THEME_BW$border, fill = COPS_PDF_THEME_BW$rack_bg, lwd = 0.6))
    grid.text("empty",
      x = unit(x + w / 2, "inches"), y = unit(body_top - body_h / 2, "inches"),
      gp = gpar(fontfamily = "mono", fontsize = 6, col = COPS_PDF_THEME_BW$text_dim))
    return()
  }

  # Rack frame — thin black border, white fill
  grid.rect(x = unit(x, "inches"), y = unit(body_top - body_h, "inches"),
            width = unit(w, "inches"), height = unit(body_h, "inches"),
            just = c("left", "bottom"),
            gp = gpar(col = COPS_PDF_THEME_BW$border, fill = COPS_PDF_THEME_BW$rack_bg, lwd = 0.6))

  ru_w <- 0.18
  slot_w <- w - ru_w - 0.01
  unit_h <- body_h / height

  cur_y <- body_top
  for (i in seq_len(n_slots)) {
    slot <- origin_slots[[i]]
    sh <- if (is.null(slot$height)) 1 else slot$height
    sh <- max(sh, 1)
    slot_h <- unit_h * sh
    slot_top <- cur_y
    slot_bottom <- cur_y - slot_h

    ru <- slot$ru
    kind <- slot$kind
    device <- if (is.null(slot$device)) "" else slot$device
    is_server <- isTRUE(slot$is_server)

    # RU label
    for (u in seq_len(sh)) {
      ru_num <- ru - (u - 1)
      u_top <- slot_top - (u - 1) * unit_h
      u_bottom <- u_top - unit_h
      grid.text(sprintf("%d", ru_num),
        x = unit(x + ru_w / 2, "inches"),
        y = unit((u_top + u_bottom) / 2, "inches"),
        just = c("centre", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 4.5, col = COPS_PDF_THEME_BW$text_dim))
    }

    sx <- x + ru_w
    sy <- slot_bottom
    sw <- slot_w

    if (identical(kind, "empty")) {
      # Empty: just a thin border, no fill
      grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                width = unit(sw, "inches"), height = unit(slot_h, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = COPS_PDF_THEME_BW$border, fill = NA, lwd = 0.3))
    } else if (!is_server) {
      # Infrastructure: thin border, no fill, kind label
      grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                width = unit(sw, "inches"), height = unit(slot_h, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = COPS_PDF_THEME_BW$border, fill = NA, lwd = 0.3))
      grid.text(device,
        x = unit(sx + 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("left", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                  col = COPS_PDF_THEME_BW$text))
      grid.text(toupper(kind),
        x = unit(sx + sw - 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("right", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 4, col = COPS_PDF_THEME_BW$text_dim))
    } else {
      # Server: thin border, no fill, device name + state text
      resolved <- if (nzchar(device)) tryCatch(
        cops_resolve_node(device, nodes), error = function(e) NULL) else NULL
      node <- if (!is.null(resolved)) nodes[[resolved]] else NULL
      if (identical(mode, "overview")) {
        state_text <- cops_pdf_overview_slot(node, slot$cluster)$text
      } else {
        mv <- if (!is.null(node) && is.list(node$modes) && mode %in% names(node$modes))
          node$modes[[mode]] else NULL
        look <- tryCatch(cops_slot_appearance(mv, mode, node),
                         error = function(e) NULL)
        state_text <- if (!is.null(look) && !is.null(look$text)) look$text else ""
      }

      # Headnode: thicker border
      lwd_val <- if (identical(kind, "headnode")) 0.8 else 0.3
      grid.rect(x = unit(sx, "inches"), y = unit(sy, "inches"),
                width = unit(sw, "inches"), height = unit(slot_h, "inches"),
                just = c("left", "bottom"),
                gp = gpar(col = COPS_PDF_THEME_BW$border, fill = NA, lwd = lwd_val))

      # Device name (left)
      grid.text(device,
        x = unit(sx + 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("left", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = if (identical(mode, "overview")) 3 else 5, fontface = "bold",
                  col = COPS_PDF_THEME_BW$text))

      # State text (right) — replaces color with text
      grid.text(state_text,
        x = unit(sx + sw - 0.03, "inches"),
        y = unit((slot_top + slot_bottom) / 2, "inches"),
        just = c("right", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = if (identical(mode, "overview")) 3 else 5, fontface = "bold",
                  col = COPS_PDF_THEME_BW$text))
    }

    cur_y <- slot_bottom
  }
}

# B/W legend — text only, no color swatches
cops_pdf_bw_draw_legend <- function(x, y, w, mode) {
  if (identical(mode, "overview")) {
    grid.text("OVERVIEW · ON/OFF · power (W) · scheduler state · CPU · GPU · cluster",
      x = unit(x, "inches"), y = unit(y + 0.04, "inches"),
      just = c("left", "centre"),
      gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                col = COPS_PDF_THEME_BW$text))
    return(invisible(NULL))
  }
  discrete_modes <- c("slurm", "health", "power_state")

  if (mode %in% discrete_modes) {
    pal <- switch(mode,
      slurm       = COPS_PDF_SLURM_COLORS,
      health      = list(HEALTHY="#2E7D4F", WARNING="#A5741B", CRITICAL="#B23434",
                         OFF="#1a1d24", "SSH UNAVAILABLE"="#7A4A8A",
                         "BMC UNAVAILABLE"="#6A5A9A", "GPU DRIVER ERROR"="#A03A6A",
                         "HARDWARE ALERT"="#8E2020", STALE="#5A6070", UNKNOWN="#4A5160"),

      power_state = list(ON="#2E7D4F", OFF="#1a1d24", UNKNOWN="#4A5160"),
      COPS_PDF_SLURM_COLORS)
    states <- names(pal)
    n <- length(states)
    item_w <- w / n

    for (i in seq_len(n)) {
      state <- states[i]
      ix <- x + (i - 1) * item_w
      grid.text(state,
        x = unit(ix, "inches"),
        y = unit(y + 0.04, "inches"),
        just = c("left", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                  col = COPS_PDF_THEME_BW$text))
    }
  } else {
    maxv <- COPS_SCALE_MAX[[mode]]
    if (is.null(maxv)) maxv <- 100
    minv <- if (identical(mode, "temperature")) 18 else 0
    label_text <- switch(mode,
      temperature = "Temperature (C)", power = "Power (W)",
      cpu = "CPU", gpu = "GPU", "Value")
    ticks <- seq(minv, maxv, length.out = 6)
    n <- length(ticks)
    label_w <- 0.7
    scale_w <- w - label_w - 0.1
    item_w <- scale_w / n

    grid.text(label_text,
      x = unit(x, "inches"),
      y = unit(y + 0.04, "inches"),
      just = c("left", "centre"),
      gp = gpar(fontfamily = "mono", fontsize = 5, fontface = "bold",
                col = COPS_PDF_THEME_BW$text))

    for (i in seq_len(n)) {
      v <- ticks[i]
      ix <- x + label_w + (i - 1) * item_w
      grid.text(sprintf("%g", round(v)),
        x = unit(ix, "inches"),
        y = unit(y + 0.04, "inches"),
        just = c("left", "centre"),
        gp = gpar(fontfamily = "mono", fontsize = 4, col = COPS_PDF_THEME_BW$text_dim))
    }
  }
}

# B/W page
cops_pdf_bw_draw_page <- function(page_racks, page_num, total_pages, nodes, mode) {
  grid.newpage()

  n <- length(page_racks)
  n_rows <- ceiling(n / COPS_PDF_GRID_COLS)

  margin <- 0.25
  title_h <- 0.28
  legend_h <- 0.2
  footer_h <- 0.15
  gap <- 0.08

  avail_w <- PAGE_W - 2 * margin
  avail_h <- PAGE_H - 2 * margin - title_h - legend_h - footer_h
  cell_w <- avail_w / COPS_PDF_GRID_COLS
  cell_h <- avail_h / n_rows
  rack_w <- cell_w - gap
  rack_h <- cell_h - gap

  # Title
  grid.text("COPS HPC Operations Console - Rack Layout",
    x = unit(margin, "inches"),
    y = unit(PAGE_H - margin - title_h / 2, "inches"),
    just = c("left", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 11, fontface = "bold",
              col = COPS_PDF_THEME_BW$text))
  grid.text(sprintf("Page %d / %d  -  %s",
            page_num, total_pages,
            format(Sys.time(), "%Y-%m-%d %H:%M")),
    x = unit(PAGE_W - margin, "inches"),
    y = unit(PAGE_H - margin - title_h / 2, "inches"),
    just = c("right", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 7, col = COPS_PDF_THEME_BW$text_dim))
  grid.lines(x = unit(c(margin, PAGE_W - margin), "inches"),
             y = unit(PAGE_H - margin - title_h, "inches"),
             gp = gpar(col = COPS_PDF_THEME_BW$border, lwd = 0.5))

  # Racks
  for (i in seq_len(n)) {
    row_idx <- ceiling(i / COPS_PDF_GRID_COLS)
    col_idx <- ((i - 1) %% COPS_PDF_GRID_COLS) + 1
    cell_x <- margin + (col_idx - 1) * cell_w
    content_top <- PAGE_H - margin - title_h
    cell_y_top <- content_top - (row_idx - 1) * cell_h
    rack_x <- cell_x + gap / 2
    rack_y_top <- cell_y_top - gap / 2
    cops_pdf_bw_draw_rack(page_racks[[i]], rack_x, rack_y_top, rack_w, rack_h,
                         nodes, mode)
  }

  # Legend
  legend_y <- margin + footer_h + 0.03
  grid.lines(x = unit(c(margin, PAGE_W - margin), "inches"),
             y = unit(legend_y + legend_h - 0.02, "inches"),
             gp = gpar(col = COPS_PDF_THEME_BW$border, lwd = 0.3))
  cops_pdf_bw_draw_legend(margin, legend_y, avail_w, mode)

  # Footer
  grid.text(sprintf("Generated %s  -  COPS HPC Operations Console",
            format(Sys.time(), "%Y-%m-%d %H:%M")),
    x = unit(margin, "inches"),
    y = unit(margin / 2, "inches"),
    just = c("left", "centre"),
    gp = gpar(fontfamily = "mono", fontsize = 5, col = COPS_PDF_THEME_BW$text_dim))
}

# Main B/W export function
cops_export_racks_pdf_bw <- function(data, mode, output_file) {
  csv_path <- COPS_CONFIG$racks_file
  if (!nzchar(csv_path) || !file.exists(csv_path)) {
    csv_path <- file.path(getwd(), "config", "racks.csv")
  }
  if (!file.exists(csv_path)) {
    stop("Racks CSV file not found")
  }

  racks <- cops_pdf_build_slots(csv_path)
  if (length(racks) == 0) {
    stop("No racks found in CSV: ", csv_path)
  }

  total_racks <- length(racks)
  total_pages <- ceiling(total_racks / COPS_PDF_RACKS_PER_PAGE)

  pdf(output_file, width = PAGE_W, height = PAGE_H, paper = "special",
      bg = COPS_PDF_THEME_BW$page_bg)
  on.exit(dev.off())

  for (page in seq_len(total_pages)) {
    lo <- (page - 1) * COPS_PDF_RACKS_PER_PAGE + 1
    hi <- min(page * COPS_PDF_RACKS_PER_PAGE, total_racks)
    page_racks <- racks[lo:hi]
    cops_pdf_bw_draw_page(page_racks, page, total_pages, data$nodes, mode)
  }

  invisible(output_file)
}
