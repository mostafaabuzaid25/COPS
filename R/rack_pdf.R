# =============================================================================
# rack_pdf.R — export rack layout to PDF from racks.csv using simple R plotting
# =============================================================================
#
# Direct coordinate calculation — no nested grid viewports.
# Landscape tabloid (17x11"), matching the wide live Rack View at eight racks
# per page in two balanced rows while keeping dense node labels readable. The
# color export mirrors the light operations UI; the monochrome export remains
# optimized for office printers.

library(grid)

COPS_PDF_THEME_COLOR <- list(
  bw          = FALSE,
  page_bg     = '#F3F6FA',
  panel_bg    = '#FFFFFF',
  header_bg   = '#E7EDF4',
  rack_bg     = '#FFFFFF',
  rack_border = '#AEBAC8',
  rack_shadow = '#D2DAE4',
  text        = '#111827',
  text_dim    = '#475569',
  text_mute   = '#7A8899',
  empty_bg    = '#F5F7FA',
  empty_alt   = '#EDF1F5',
  infra_bg    = '#D9DEE5',
  infra_border = '#B5C0CD',
  infra_text  = '#172033',
  infra_label = '#526174',
  network_accent  = '#56B4E9',
  storage_accent  = '#CC79A7',
  infra_accent    = '#7A8797',
  headnode_accent = '#D55E00',
  unknown_bg  = '#C5CDD7',
  slot_border = '#C6D0DB',
  badge_text  = '#FFFFFF'
)

COPS_PDF_THEME_BW <- list(
  bw          = TRUE,
  page_bg     = '#ffffff',
  panel_bg    = '#ffffff',
  header_bg   = '#eeeeee',
  rack_bg     = '#ffffff',
  rack_border = '#000000',
  rack_shadow = NA,
  text        = '#000000',
  text_dim    = '#666666',
  text_mute   = '#666666',
  empty_bg    = '#ffffff',
  empty_alt   = '#f5f5f5',
  infra_bg    = '#eeeeee',
  infra_border = '#000000',
  infra_text  = '#000000',
  infra_label = '#666666',
  network_accent  = NA,
  storage_accent  = NA,
  infra_accent    = NA,
  headnode_accent = NA,
  unknown_bg  = NA,
  slot_border = '#888888',
  badge_text  = '#000000'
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

COPS_PDF_RACKS_PER_PAGE <- 8L
COPS_PDF_GRID_COLS <- 4L
COPS_PDF_GRID_ROWS <- 2L

# Page dimensions in inches (landscape tabloid / ANSI B)
PAGE_W <- 17
PAGE_H <- 11

cops_pdf_is_bw <- function(theme) isTRUE(theme$bw)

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
  pdu_config <- cops_load_rack_pdu_config()
  for (rack_name in names(layout$racks)) {
    entry <- layout$racks[[rack_name]]
    slots <- cops_build_local_rack_slots(entry)
    racks[[rack_name]] <- list(
      rack = rack_name,
      height = entry$height,
      slots = slots,
      pdu_slots = cops_rack_pdu_slots(rack_name, entry$devices, pdu_config),
      server_count = entry$server_count,
      used_units = entry$used_units,
      free_units = entry$free_units
    )
  }
  racks
}

# Compact marker row used by the live-style export key.
cops_pdf_draw_marker_row <- function(x, y, w, title, labels, colours,
                                     theme = COPS_PDF_THEME_COLOR) {
  is_bw <- cops_pdf_is_bw(theme)
  font_size <- 3.65
  cursor <- x
  title_w <- 0.56
  grid.text(title,
    x = unit(cursor, 'inches'), y = unit(y, 'inches'), just = c('left', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 4, fontface = 'bold', col = theme$text_dim))
  cursor <- cursor + title_w

  for (i in seq_along(labels)) {
    label <- cops_rack_scalar(labels[[i]], '')
    if (!nzchar(label)) next
    item_w <- 0.12 + nchar(label) * font_size / 72 * 0.60
    if (cursor + item_w > x + w) break
    colour <- cops_rack_scalar(colours[[i]], theme$text_dim)
    grid.circle(
      x = unit(cursor + 0.025, 'inches'), y = unit(y, 'inches'),
      r = unit(0.025, 'inches'),
      gp = gpar(col = if (is_bw) '#333333' else colour,
                fill = if (is_bw) '#FFFFFF' else colour, lwd = 0.45))
    grid.text(label,
      x = unit(cursor + 0.065, 'inches'), y = unit(y, 'inches'),
      just = c('left', 'centre'),
      gp = gpar(fontfamily = 'mono', fontsize = font_size, col = theme$text_dim))
    cursor <- cursor + item_w
  }
  invisible(cursor)
}

cops_pdf_mode_description <- function(mode) {
  switch(mode,
    overview = 'Node · ON/OFF · power (W) · scheduler state · CPU · GPU · cluster',
    power_state = 'Node · power state · cluster',
    slurm = 'Node · scheduler state · cluster',
    health = 'Node · hardware health · cluster',
    temperature = 'Node · temperature (C) · cluster',
    power = 'Node · power (W) · cluster',
    cpu = 'Node · CPU utilization · cluster',
    gpu = 'Node · GPU utilization · cluster',
    'Node · selected metric · cluster')
}

# Draw the same compact type/cluster key used beneath the live rack canvas.
cops_pdf_draw_legend <- function(x, y, w, mode, theme = COPS_PDF_THEME_COLOR) {
  is_bw <- cops_pdf_is_bw(theme)

  grid.roundrect(
    x = unit(x, 'inches'), y = unit(y, 'inches'),
    width = unit(w, 'inches'), height = unit(0.52, 'inches'),
    just = c('left', 'bottom'), r = unit(0.035, 'inches'),
    gp = gpar(col = theme$rack_border, fill = theme$panel_bg, lwd = 0.35))

  mode_label <- toupper(gsub('_', ' ', mode, fixed = TRUE))
  grid.text(mode_label,
    x = unit(x + 0.13, 'inches'), y = unit(y + 0.40, 'inches'),
    just = c('left', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 4.3, fontface = 'bold',
              col = if (is_bw) theme$text else '#1464D2'))
  grid.text(cops_pdf_mode_description(mode),
    x = unit(x + 0.78, 'inches'), y = unit(y + 0.40, 'inches'),
    just = c('left', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 4.2, col = theme$text_dim))

  type_ids <- c('gpu', 'cpu', 'smp', 'headnode', 'storage', 'network',
                'switch', 'vertical_pdu', 'rack_pdu', 'infra')
  type_labels <- c('GPU', 'CPU', 'SMP', 'Head Node', 'Storage', 'Network',
                   'Switch', 'Vertical PDU', 'Rack PDU', 'Infra')
  type_colours <- lapply(type_ids, function(id) {
    if (is_bw) '#333333' else cops_profile_color(id)
  })
  cops_pdf_draw_marker_row(x + 0.13, y + 0.235, w - 0.26, 'TYPE',
                           type_labels, type_colours, theme)

  cluster_ids <- tryCatch(
    vapply(COPS_CLUSTERS_CFG$clusters, function(cluster) {
      cops_rack_scalar(cluster$name, '')
    }, ''),
    error = function(e) character())
  cluster_ids <- unique(c(cluster_ids[nzchar(cluster_ids)], 'unassigned'))
  cluster_labels <- vapply(cluster_ids, cops_pdf_cluster_label, '')
  cluster_colours <- lapply(cluster_ids, function(id) {
    if (is_bw) '#333333' else cops_cluster_color(id)
  })
  cops_pdf_draw_marker_row(x + 0.13, y + 0.085, w - 0.26, 'CLUSTER',
                           cluster_labels, cluster_colours, theme)
  invisible(NULL)
}

cops_pdf_fit_label <- function(text, max_chars) {
  text <- cops_rack_scalar(text, '')
  max_chars <- max(1L, as.integer(max_chars))
  if (nchar(text) <= max_chars) return(text)
  if (max_chars <= 2L) return(substr(text, 1L, max_chars))
  paste0(substr(text, 1L, max_chars - 1L), '~')
}

cops_pdf_chip_width <- function(text, font_size = 3.1, padding = 0.07) {
  padding + nchar(cops_rack_scalar(text, '')) * font_size / 72 * 0.62
}

cops_pdf_draw_chip <- function(x, y, text, fill, max_w, height, theme,
                               font_size = 3.1, text_col = NULL) {
  if (!is.finite(max_w) || max_w < 0.055 || !nzchar(cops_rack_scalar(text, ''))) return(0)
  is_bw <- cops_pdf_is_bw(theme)
  width <- min(max_w, max(0.10, cops_pdf_chip_width(text, font_size)))
  max_chars <- max(1L, floor((width - 0.06) / (font_size / 72 * 0.62)))
  label <- cops_pdf_fit_label(text, max_chars)
  chip_fill <- if (is_bw) '#FFFFFF' else fill
  chip_border <- if (is_bw) '#555555' else fill
  if (is.null(text_col)) text_col <- if (is_bw) theme$text else theme$badge_text
  grid.roundrect(
    x = unit(x, 'inches'), y = unit(y, 'inches'),
    width = unit(width, 'inches'), height = unit(height, 'inches'),
    just = c('left', 'centre'), r = unit(min(0.025, height / 3), 'inches'),
    gp = gpar(col = chip_border, fill = chip_fill, lwd = 0.25))
  grid.text(label,
    x = unit(x + width / 2, 'inches'), y = unit(y, 'inches'),
    gp = gpar(fontfamily = 'mono', fontsize = font_size, fontface = 'bold', col = text_col))
  width
}

cops_pdf_draw_pdu_rail <- function(pdu_slots, side, x, y_bottom, width, height,
                                   theme = COPS_PDF_THEME_COLOR) {
  is_bw <- cops_pdf_is_bw(theme)
  selected <- Filter(function(pdu) identical(pdu$side, side), pdu_slots %||% list())
  if (!length(selected)) return(invisible(NULL))
  bay_gap <- 0.012
  bay_w <- (width - bay_gap) / 2
  for (i in seq_along(selected)) {
    pdu <- selected[[i]]
    px <- x + (i - 1L) * (bay_w + bay_gap)
    device <- cops_rack_scalar(pdu$device, '')
    amps <- cops_rack_scalar(pdu$amps, '')
    configured <- nzchar(device)
    fill <- if (is_bw) '#FFFFFF' else if (configured) '#E8F2FF' else theme$empty_bg
    border <- if (configured && !is_bw) '#6EA8E8' else theme$rack_border
    grid.roundrect(
      x = unit(px, 'inches'), y = unit(y_bottom, 'inches'),
      width = unit(bay_w, 'inches'), height = unit(height, 'inches'),
      just = c('left', 'bottom'), r = unit(0.025, 'inches'),
      gp = gpar(col = border, fill = fill, lwd = 0.35,
                lty = if (configured) 1 else 3))
    label <- if (configured) device else sprintf('PDU %s', pdu$slot)
    if (nzchar(amps)) label <- paste0(label, '  ', amps, 'A')
    grid.text(cops_pdf_fit_label(label, 28L),
      x = unit(px + bay_w / 2, 'inches'),
      y = unit(y_bottom + height / 2, 'inches'), rot = 90,
      gp = gpar(fontfamily = 'mono', fontsize = 3.2,
                fontface = if (configured) 'bold' else 'plain',
                col = if (configured) theme$text_dim else theme$text_mute))
  }
  invisible(NULL)
}

# Draw a single rack at position (x, y) with given width and height in inches.
# Origin (0,0) is bottom-left of the page. The rack is drawn top-down from y.
cops_pdf_draw_rack <- function(rack, x, y, w, h, nodes, mode, theme = COPS_PDF_THEME_COLOR) {
  is_bw <- cops_pdf_is_bw(theme)
  slots <- rack$slots %||% list()
  height <- as.integer(cops_safe_num(rack$height, 42))
  if (!is.finite(height) || height < 1L) height <- 42L
  origin_slots <- Filter(function(slot) isTRUE(slot$is_origin), slots)

  header_h <- 0.27
  pad <- 0.055
  rail_w <- 0.18
  rail_gap <- 0.03
  body_top <- y - header_h - pad
  body_bottom <- y - h + pad
  body_h <- body_top - body_bottom

  # Live-style cabinet card and header.
  grid.roundrect(
    x = unit(x, 'inches'), y = unit(y - h, 'inches'),
    width = unit(w, 'inches'), height = unit(h, 'inches'),
    just = c('left', 'bottom'), r = unit(0.045, 'inches'),
    gp = gpar(col = theme$rack_border, fill = theme$panel_bg, lwd = 0.65))
  grid.rect(
    x = unit(x + 0.01, 'inches'), y = unit(y - header_h, 'inches'),
    width = unit(w - 0.02, 'inches'), height = unit(header_h - 0.01, 'inches'),
    just = c('left', 'bottom'),
    gp = gpar(col = NA, fill = theme$header_bg))
  grid.text(rack$rack,
    x = unit(x + 0.08, 'inches'), y = unit(y - header_h / 2, 'inches'),
    just = c('left', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 8.2, fontface = 'bold', col = theme$text))
  free_units <- as.integer(cops_safe_num(rack$free_units, 0))
  grid.text(sprintf('%dU FREE', free_units),
    x = unit(x + w - 0.07, 'inches'), y = unit(y - header_h / 2, 'inches'),
    just = c('right', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 5, fontface = 'bold', col = theme$text_mute))

  pdu_slots <- rack$pdu_slots %||% cops_rack_pdu_slots(rack$rack)
  cops_pdf_draw_pdu_rail(pdu_slots, 'left', x + pad, body_bottom, rail_w, body_h, theme)
  cops_pdf_draw_pdu_rail(pdu_slots, 'right', x + w - pad - rail_w, body_bottom, rail_w, body_h, theme)

  chassis_x <- x + pad + rail_w + rail_gap
  chassis_w <- w - 2 * (pad + rail_w + rail_gap)
  ru_w <- 0.16
  slot_x <- chassis_x + ru_w
  slot_w <- chassis_w - ru_w
  unit_h <- body_h / height
  grid.rect(
    x = unit(chassis_x, 'inches'), y = unit(body_bottom, 'inches'),
    width = unit(chassis_w, 'inches'), height = unit(body_h, 'inches'),
    just = c('left', 'bottom'),
    gp = gpar(col = theme$rack_border, fill = theme$rack_bg, lwd = 0.55))

  if (!length(origin_slots)) {
    grid.text('EMPTY CABINET',
      x = unit(chassis_x + chassis_w / 2, 'inches'),
      y = unit(body_bottom + body_h / 2, 'inches'),
      gp = gpar(fontfamily = 'mono', fontsize = 5, col = theme$text_mute))
    return(invisible(NULL))
  }

  cur_y <- body_top
  for (slot in origin_slots) {
    sh <- max(1L, as.integer(cops_safe_num(slot$height, 1)))
    slot_h <- unit_h * sh
    slot_top <- cur_y
    slot_bottom <- cur_y - slot_h
    ru <- as.integer(cops_safe_num(slot$ru, 1))
    kind <- cops_rack_scalar(slot$kind, 'unknown')
    device <- cops_rack_scalar(slot$device, '')
    is_server <- isTRUE(slot$is_server)

    for (offset in 0:(sh - 1L)) {
      ru_num <- ru - offset
      row_mid <- slot_top - (offset + 0.5) * unit_h
      grid.text(sprintf('U%02d', ru_num),
        x = unit(chassis_x + ru_w / 2, 'inches'), y = unit(row_mid, 'inches'),
        gp = gpar(fontfamily = 'mono', fontsize = 3.35, col = theme$text_mute))
    }

    if (identical(kind, 'empty')) {
      fill <- if ((ru %% 2L) == 0L) theme$empty_bg else theme$empty_alt
      grid.rect(
        x = unit(slot_x, 'inches'), y = unit(slot_bottom, 'inches'),
        width = unit(slot_w, 'inches'), height = unit(slot_h, 'inches'),
        just = c('left', 'bottom'),
        gp = gpar(col = theme$slot_border, fill = fill, lwd = 0.18))
      cur_y <- slot_bottom
      next
    }

    resolved <- if (nzchar(device)) tryCatch(cops_resolve_node(device, nodes), error = function(e) NULL) else NULL
    node <- if (!is.null(resolved)) nodes[[resolved]] else NULL
    node_type <- if (!is.null(node))
      cops_rack_scalar(node$profile %||% node$type, slot$node_class) else
      cops_rack_scalar(slot$node_class, kind)
    type_color <- if (is_bw) '#222222' else cops_profile_color(node_type)
    slot_fill <- if (is_server) {
      state <- cops_rack_node_operating_state(node)
      if (state %in% c('off', 'offline')) theme$unknown_bg else theme$infra_bg
    } else theme$infra_bg

    grid.rect(
      x = unit(slot_x, 'inches'), y = unit(slot_bottom, 'inches'),
      width = unit(slot_w, 'inches'), height = unit(slot_h, 'inches'),
      just = c('left', 'bottom'),
      gp = gpar(col = theme$infra_border, fill = slot_fill, lwd = 0.25))
    grid.rect(
      x = unit(slot_x, 'inches'), y = unit(slot_bottom, 'inches'),
      width = unit(1.35, 'pt'), height = unit(slot_h, 'inches'),
      just = c('left', 'bottom'), gp = gpar(col = NA, fill = type_color))

    mid_y <- (slot_top + slot_bottom) / 2
    chip_h <- max(0.04, min(0.085, slot_h - 0.008))
    chip_font <- if (slot_h < 0.10) 3.05 else 3.85
    chip_gap <- 0.018
    left <- slot_x + 0.045
    right <- slot_x + slot_w - 0.035
    cluster_raw <- cops_rack_scalar(slot$cluster, '')
    if (!nzchar(cluster_raw) && !is.null(node)) cluster_raw <- cops_rack_scalar(node$cluster, '')
    if (!nzchar(cluster_raw)) cluster_raw <- 'unassigned'
    cluster_text <- cops_pdf_cluster_label(cluster_raw)
    cluster_fill <- if (is_bw) '#FFFFFF' else cops_darken_color(cops_cluster_color(cluster_raw), 0.72)
    cluster_w <- min(0.78, cops_pdf_chip_width(cluster_text, chip_font))
    cluster_x <- right - cluster_w
    cops_pdf_draw_chip(cluster_x, mid_y, cluster_text, cluster_fill, cluster_w,
                       chip_h, theme, chip_font)

    name_limit <- min(1.15, max(0.45, (cluster_x - left) * 0.40))
    name_w <- cops_pdf_draw_chip(left, mid_y, device, type_color, name_limit,
                                 chip_h, theme, chip_font)
    cursor <- left + name_w + chip_gap
    value_right <- cluster_x - chip_gap

    if (is_server && identical(mode, 'overview')) {
      badges <- cops_overview_badges(node)$badges
      for (badge in badges) {
        available <- value_right - cursor
        if (available < 0.07) break
        badge_w <- cops_pdf_draw_chip(
          cursor, mid_y, badge$text, badge$colour, available,
          chip_h, theme, chip_font)
        if (badge_w <= 0) break
        cursor <- cursor + badge_w + chip_gap
      }
    } else if (is_server) {
      mv <- if (!is.null(node) && is.list(node$modes) && mode %in% names(node$modes))
        node$modes[[mode]] else NULL
      look <- tryCatch(cops_slot_appearance(mv, mode, node), error = function(e) NULL)
      label <- if (!is.null(look)) cops_rack_scalar(look$text, '') else ''
      if (nzchar(label) && value_right > cursor) {
        cops_pdf_draw_chip(cursor, mid_y, label, look$colour, value_right - cursor,
                           chip_h, theme, chip_font)
      }
    } else if (value_right > cursor) {
      kind_label <- toupper(gsub('_', ' ', kind, fixed = TRUE))
      cops_pdf_draw_chip(cursor, mid_y, kind_label, type_color, value_right - cursor,
                         chip_h, theme, chip_font)
    }

    cur_y <- slot_bottom
  }
  invisible(NULL)
}

# Draw one page
cops_pdf_draw_page <- function(page_racks, page_num, total_pages, nodes, mode, theme = COPS_PDF_THEME_COLOR) {
  is_bw <- cops_pdf_is_bw(theme)

  grid.newpage()
  grid.rect(gp = gpar(col = NA, fill = theme$page_bg))

  n <- length(page_racks)
  n_rows <- COPS_PDF_GRID_ROWS

  margin <- 0.18
  title_h <- 0.48
  legend_h <- 0.60
  footer_h <- 0.10
  gap <- 0.07

  avail_w <- PAGE_W - 2 * margin
  avail_h <- PAGE_H - 2 * margin - title_h - legend_h - footer_h
  cell_w <- avail_w / COPS_PDF_GRID_COLS
  cell_h <- avail_h / n_rows
  rack_w <- cell_w - gap
  rack_h <- cell_h - gap

  grid.roundrect(
    x = unit(margin, 'inches'), y = unit(PAGE_H - margin - title_h, 'inches'),
    width = unit(avail_w, 'inches'), height = unit(title_h, 'inches'),
    just = c('left', 'bottom'), r = unit(0.04, 'inches'),
    gp = gpar(col = theme$rack_border, fill = theme$panel_bg, lwd = 0.4))
  grid.rect(
    x = unit(margin, 'inches'), y = unit(PAGE_H - margin - title_h, 'inches'),
    width = unit(0.055, 'inches'), height = unit(title_h, 'inches'),
    just = c('left', 'bottom'), gp = gpar(col = NA, fill = if (is_bw) '#222222' else '#1F6FEB'))
  grid.text('COPS · RACK VIEW',
    x = unit(margin + 0.16, 'inches'),
    y = unit(PAGE_H - margin - 0.17, 'inches'),
    just = c('left', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 10, fontface = 'bold',
              col = theme$text))
  grid.text('Physical cabinet operations · eight cabinets per page',
    x = unit(margin + 0.16, 'inches'),
    y = unit(PAGE_H - margin - 0.34, 'inches'),
    just = c('left', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 4.5, col = theme$text_dim))

  mode_label <- toupper(gsub('_', ' ', mode, fixed = TRUE))
  badge_w <- max(0.55, 0.15 + nchar(mode_label) * 0.055)
  badge_x <- PAGE_W - margin - badge_w - 1.25
  grid.roundrect(
    x = unit(badge_x, 'inches'), y = unit(PAGE_H - margin - title_h / 2, 'inches'),
    width = unit(badge_w, 'inches'), height = unit(0.20, 'inches'),
    just = c('left', 'centre'), r = unit(0.10, 'inches'),
    gp = gpar(col = if (is_bw) '#333333' else '#75A9E8',
              fill = if (is_bw) '#FFFFFF' else '#E8F2FF', lwd = 0.45))
  grid.text(mode_label,
    x = unit(badge_x + badge_w / 2, 'inches'),
    y = unit(PAGE_H - margin - title_h / 2, 'inches'),
    gp = gpar(fontfamily = 'mono', fontsize = 4.5, fontface = 'bold',
              col = if (is_bw) theme$text else '#145DB5'))
  grid.text(sprintf('PAGE %d / %d', page_num, total_pages),
    x = unit(PAGE_W - margin - 0.14, 'inches'),
    y = unit(PAGE_H - margin - title_h / 2, 'inches'),
    just = c('right', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 5.2, fontface = 'bold', col = theme$text_dim))

  for (i in seq_len(n)) {
    row_idx <- ceiling(i / COPS_PDF_GRID_COLS)
    col_idx <- ((i - 1) %% COPS_PDF_GRID_COLS) + 1

    cell_x <- margin + (col_idx - 1) * cell_w
    content_top <- PAGE_H - margin - title_h
    cell_y_top <- content_top - (row_idx - 1) * cell_h

    rack_x <- cell_x + gap / 2
    rack_y_top <- cell_y_top - gap / 2

    cops_pdf_draw_rack(page_racks[[i]], rack_x, rack_y_top, rack_w, rack_h,
                         nodes, mode, theme = theme)
  }

  legend_y <- margin + footer_h
  cops_pdf_draw_legend(margin, legend_y, avail_w, mode, theme = theme)

  grid.text(sprintf('Generated %s · COPS Data Center Operations',
            format(Sys.time(), '%Y-%m-%d %H:%M %Z')),
    x = unit(margin, 'inches'),
    y = unit(margin / 2.2, 'inches'),
    just = c('left', 'centre'),
    gp = gpar(fontfamily = 'mono', fontsize = 5, col = theme$text_mute))
}

# Main export function
cops_export_racks_pdf <- function(data, mode, output_file, theme = COPS_PDF_THEME_COLOR) {
  csv_path <- COPS_CONFIG$racks_file
  if (!nzchar(csv_path) || !file.exists(csv_path)) {
    csv_path <- cops_site()$racks_file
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
      bg = theme$page_bg)
  on.exit(dev.off())

  for (page in seq_len(total_pages)) {
    lo <- (page - 1) * COPS_PDF_RACKS_PER_PAGE + 1
    hi <- min(page * COPS_PDF_RACKS_PER_PAGE, total_racks)
    page_racks <- racks[lo:hi]
    cops_pdf_draw_page(page_racks, page, total_pages, data$nodes, mode, theme = theme)
  }

  invisible(output_file)
}
