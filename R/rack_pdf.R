# =============================================================================
# rack_pdf.R — export rack layout to PDF by generating a standalone HTML page
#              with all racks and printing it with wkhtmltopdf.
#              The HTML uses the same CSS and rendering logic as the web app,
#              so the PDF matches the website exactly.
# =============================================================================

# Generate a standalone HTML file with all racks rendered, then convert to PDF
ksl_export_racks_pdf <- function(data, mode, output_file) {
  if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
    stop("No rack data available")
  }

  # Ensure Shiny HTML helpers are available
  if (!exists("span", mode = "function")) library(shiny)

  # Read the web CSS
  css_file <- file.path(getwd(), "www", "styles.css")
  css <- if (file.exists(css_file)) paste(readLines(css_file, warn = FALSE), collapse = "\n") else ""

  # Render all racks as HTML (same functions as the web app)
  rack_html <- sapply(names(data$racks), function(rn) {
    as.character(ksl_render_rack(data$racks[[rn]], data$nodes, mode))
  })

  # Group racks into rows of 5 (flexbox for wkhtmltopdf compatibility)
  racks_per_row <- 5
  rows_html <- ""
  for (i in seq(1, length(rack_html), by = racks_per_row)) {
    end_idx <- min(i + racks_per_row - 1, length(rack_html))
    row_racks <- rack_html[i:end_idx]
    rows_html <- paste0(rows_html, '<div class="ksl-rack-row">',
                        paste(row_racks, collapse = "\n"), '</div>')
  }

  # Render legend
  legend_html <- as.character(ksl_render_legend(mode))

  # Build the full HTML page
  html <- sprintf('<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>KSL HPC Operations Console — Rack Layout</title>
<style>
%s

/* Print-specific overrides: force all racks visible, no pagination */
body { background: #0d1117 !important; margin: 0; padding: 0; }
.ksl-app, .ksl-tab-content, .ksl-toolbar { display: block !important; }
.ksl-rack-row {
  display: flex !important;
  gap: 8px !important;
  padding: 4px 8px !important;
  align-items: flex-start !important;
  page-break-inside: avoid;
  break-inside: avoid;
}
.ksl-rack-wrap { page-break-inside: avoid; break-inside: avoid; flex: 1 1 0; min-width: 0; max-width: none !important; }
.ksl-rack-name { font-size: 12px; }
.ksl-slot-name { font-size: 8px; min-width: 35px; }
.ksl-slot-value { font-size: 8px; }
.ksl-slot-sub { display: none; }
.ksl-slot-kind { font-size: 7px; }
.ksl-ru-label { font-size: 7px; flex: 0 0 18px; }
.ksl-ru-label span { line-height: 12px; }
.ksl-rack { padding: 2px 2px 2px 0; }
.ksl-slot { padding: 0 2px; }
.ksl-rack-header { padding: 3px 2px; margin-bottom: 3px; }
.ksl-page-title {
  font-family: var(--ksl-mono, monospace);
  font-size: 13px; font-weight: 700; color: #f2f5f9;
  padding: 6px 8px 3px; border-bottom: 1px solid #39414f;
}
.ksl-page-sub {
  font-family: var(--ksl-mono, monospace);
  font-size: 8px; color: #8b949e;
  padding: 2px 8px 4px;
}
/* Force racks to be compact for print */
.ksl-rack-wrap { max-width: none !important; min-width: 0 !important; }
/* Compact unit height for print: 2 rows of 5 racks per landscape page */
.ksl-ru-label span { line-height: 8px !important; }
.ksl-slot { height: auto !important; min-height: 8px !important; }
.ksl-rack { padding: 1px 1px 1px 0 !important; }
.ksl-rack-header { padding: 2px 2px !important; margin-bottom: 2px !important; }
.ksl-rack-name { font-size: 10px !important; }
.ksl-slot-name { font-size: 7px !important; min-width: 30px !important; }
.ksl-slot-value { font-size: 7px !important; }
.ksl-slot-kind { font-size: 6px !important; }
.ksl-ru-label { font-size: 6px !important; flex: 0 0 14px !important; }
.ksl-rack-row { padding: 2px 6px !important; gap: 6px !important; }

</style>
</head>
<body>
<div class="ksl-page-title">KSL HPC Operations Console — Rack Layout</div>
<div class="ksl-page-sub">Mode: %s &middot; %d racks &middot; Generated %s</div>
%s
%s
</body>
</html>',
    css,
    mode,
    length(data$racks),
    format(Sys.time(), "%%Y-%%m-%%d %%H:%%M"),
    rows_html,
    legend_html
  )

  # Write HTML to temp file
  html_file <- tempfile(fileext = ".html")
  writeLines(html, html_file)

  # Convert to PDF with wkhtmltopdf
  on.exit(unlink(html_file), add = TRUE)

  # Determine wkhtmltopdf path
  wkhtml <- Sys.which("wkhtmltopdf")
  if (!nzchar(wkhtml)) {
    # Fallback: use the R grid PDF method
    warning("wkhtmltopdf not found, falling back to grid PDF")
    return(ksl_export_racks_pdf_grid(data, mode, output_file))
  }

  cmd <- sprintf(
    '%s --orientation Landscape --page-size Letter --enable-javascript --javascript-delay 2000 --no-stop-slow-scripts --background --print-media-type --margin-top 8mm --margin-bottom 8mm --margin-left 8mm --margin-right 8mm %s %s 2>&1',
    shQuote(wkhtml), shQuote(html_file), shQuote(output_file)
  )
  res <- system(cmd, intern = TRUE)

  if (!file.exists(output_file)) {
    warning("wkhtmltopdf failed, falling back to grid PDF")
    return(ksl_export_racks_pdf_grid(data, mode, output_file))
  }

  invisible(output_file)
}

# Fallback: R grid-based PDF (the previous implementation)
ksl_export_racks_pdf_grid <- function(data, mode, output_file) {
  library(grid)

  KSAL_PDF <- list(
    page_bg = "#0d1117", rack_bg = "#0e1116", rack_border = "#39414f",
    text = "#f2f5f9", text_dim = "#8b949e", text_mute = "#6e7681"
  )

  racks <- data$racks
  nodes <- data$nodes
  total <- length(racks)
  per_page <- 10
  grid_cols <- 5
  total_pages <- ceiling(total / per_page)

  pdf(output_file, width = 11, height = 8.5, paper = "special",
      bg = KSAL_PDF$page_bg)
  on.exit(dev.off(), add = TRUE)

  for (page in seq_len(total_pages)) {
    lo <- (page - 1) * per_page + 1
    hi <- min(page * per_page, total)
    page_racks <- racks[lo:hi]
    n <- length(page_racks)
    n_rows <- ceiling(n / grid_cols)

    grid::grid.newpage()
    grid::grid.rect(gp = grid::gpar(col = NA, fill = KSAL_PDF$page_bg))

    grid::grid.text(sprintf("KSL HPC — Rack Layout (mode: %s)  Page %d/%d", mode, page, total_pages),
              gp = grid::gpar(fontfamily = "mono", fontsize = 10, col = KSAL_PDF$text))

    pushViewport(viewport(y = unit(0.5, "npc") - unit(0.3, "inches"),
                          height = unit(1, "npc") - unit(0.8, "inches"),
                          layout = grid.layout(n_rows, grid_cols)))
    for (i in seq_len(n)) {
      row_idx <- ceiling(i / grid_cols)
      col_idx <- ((i - 1) %% grid_cols) + 1
      pushViewport(viewport(layout.pos.row = row_idx, layout.pos.col = col_idx))
      grid::grid.text(page_racks[[i]]$rack,
                gp = grid::gpar(fontfamily = "mono", fontsize = 8, col = KSAL_PDF$text))
      upViewport()
    }
    upViewport()
  }

  invisible(output_file)
}
