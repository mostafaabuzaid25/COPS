# =============================================================================
# report.R — Data Center Report entry point.
#
# The actual report data preparation lives in R/report_data.R, rendering in
# R/report_render.R, and the R Markdown template in reports/datacenter_report.Rmd.
# This file is a thin shim used by the Shiny download handler.
# =============================================================================

if (!exists("cops_report_render", mode = "function")) {
  source("R/report_render.R")
}
if (!exists("cops_report_root", mode = "function")) {
  source("R/utils.R")
}
if (!exists("cops_public_report_publish_if_canonical", mode = "function")) {
  source("R/report_public.R")
}

# -----------------------------------------------------------------------------
# File writers
# -----------------------------------------------------------------------------

cops_report_download <- function(data, file, version = "1.0.0", cache_file = NULL) {
  if (is.null(cache_file)) cache_file <- cops_report_latest_path()
  reports_dir <- cops_report_root()
  cache_file <- suppressWarnings(normalizePath(as.character(cache_file)[1L], mustWork = FALSE))
  file <- suppressWarnings(normalizePath(as.character(file)[1L], mustWork = FALSE))
  if (is.na(cache_file) || (!cops_path_is_under(cache_file, reports_dir) && !cops_path_is_under(cache_file, tempdir()))) {
    stop("Report cache file must be under the reports directory or a temporary directory")
  }
  if (is.na(file) || (!cops_path_is_under(file, reports_dir) && !cops_path_is_under(file, tempdir()))) {
    stop("Report download destination is outside the allowed directories")
  }
  if (!cops_report_html_valid(cache_file)) {
    cache_file <- cops_report_publish_latest(data, version, cache_file)
  }
  copied <- file.copy(cache_file, file, overwrite = TRUE, copy.mode = TRUE)
  if (!isTRUE(copied) || !cops_report_html_valid(file)) {
    stop("The cached data center report could not be copied to the download")
  }
  invisible(file)
}

cops_report_pdf_latest_path <- function() {
  file.path(dirname(cops_report_latest_path()), "COPS_Data_Center_Report_Latest.pdf")
}

# pandoc 2.x writes zero-byte extracted media for `data:`-URI images during
# HTML -> LaTeX conversion.  Decode each embedded bitmap to a staging file
# and rewrite only the copy pandoc sees; returns list(file, media_dir).
cops_report_html_materialize_images <- function(html_file, output_dir = dirname(html_file)) {
  txt <- paste(readLines(html_file, warn = FALSE), collapse = "\n")
  pat <- "data:image/(png|x-png|jpe?g|gif);base64,([A-Za-z0-9+/=\\r\\n]+?)(?=[\"'\\s)])"
  m <- gregexpr(pat, txt, perl = TRUE)
  toks <- regmatches(txt, m)[[1L]]
  if (!length(toks)) return(list(file = html_file, media_dir = NULL))
  media_dir <- tempfile("cops-report-media-", tmpdir = output_dir)
  if (!dir.create(media_dir, recursive = TRUE, mode = "0700"))
    stop("Could not stage report images for PDF conversion")
  ext_map <- c(png = "png", `x-png` = "png", jpeg = "jpg", jpg = "jpg", gif = "gif")
  idx <- 0L
  repl <- vapply(toks, function(tok) {
    mime <- tolower(sub("^data:image/([^;]+);base64,.*$", "\\1", tok))
    b64 <- gsub("\\s", "", sub("^[^,]+,", "", tok))
    bytes <- tryCatch(jsonlite::base64_dec(b64), error = function(e) raw(0))
    if (!length(bytes)) return(tok)
    idx <<- idx + 1L
    f <- file.path(media_dir, sprintf("img-%03d.%s", idx, unname(ext_map[[mime]] %||% "png")))
    writeBin(bytes, f)
    f
  }, character(1), USE.NAMES = FALSE)
  regmatches(txt, m)[[1L]] <- repl
  out <- tempfile("cops-report-materialized-", tmpdir = output_dir, fileext = ".html")
  writeLines(txt, out, useBytes = TRUE)
  list(file = out, media_dir = media_dir)
}

cops_report_pdf_publish_latest <- function(html_file, version = "1.0.0", latest_file = NULL) {
  if (is.null(latest_file)) latest_file <- cops_report_pdf_latest_path()
  reports_dir <- cops_report_root()
  latest_file <- suppressWarnings(normalizePath(as.character(latest_file)[1L], mustWork = FALSE))
  html_file <- suppressWarnings(normalizePath(as.character(html_file)[1L], mustWork = FALSE))
  if (is.na(latest_file) || (!cops_path_is_under(latest_file, reports_dir) && !cops_path_is_under(latest_file, tempdir()))) {
    stop("PDF latest path must be under the reports directory or a temporary directory")
  }
  if (is.na(html_file) || (!cops_path_is_under(html_file, reports_dir) && !cops_path_is_under(html_file, tempdir()))) {
    stop("HTML source for PDF conversion must be under the reports directory or a temporary directory")
  }
  output_dir <- dirname(latest_file)
  if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, mode = "0700")
  if (dir.exists(output_dir)) Sys.chmod(output_dir, "0700")
  if (!file.exists(html_file)) stop("HTML report not found: ", html_file)
  if (!requireNamespace("rmarkdown", quietly = TRUE)) stop("The rmarkdown package is required")
  if (!rmarkdown::pandoc_available()) {
    bundled_pandoc <- "/opt/quarto-1.10.18/bin/tools/x86_64/pandoc"
    if (file.exists(bundled_pandoc)) Sys.setenv(RSTUDIO_PANDOC = dirname(bundled_pandoc))
  }
  if (!rmarkdown::pandoc_available()) stop("Pandoc is unavailable")
  staging <- tempfile("cops-datacenter-pdf-", tmpdir = output_dir, fileext = ".pdf")
  on.exit(if (file.exists(staging)) unlink(staging, force = TRUE), add = TRUE)
  # pandoc 2.x cannot decode `data:`-URI images for LaTeX/PDF output — it
  # extracts zero-byte media and pdflatex aborts with "reading image file
  # failed".  Feed it a materialized copy referencing real files; the
  # published HTML keeps its self-contained data: URIs untouched.
  materialized <- cops_report_html_materialize_images(html_file, output_dir)
  on.exit({
    if (!is.null(materialized$media_dir) && dir.exists(materialized$media_dir))
      unlink(materialized$media_dir, recursive = TRUE, force = TRUE)
    if (!identical(materialized$file, html_file) && file.exists(materialized$file))
      unlink(materialized$file, force = TRUE)
  }, add = TRUE)
  rmarkdown::pandoc_convert(materialized$file, to = "pdf", output = staging,
                            options = c("--pdf-engine=pdflatex", "--quiet"))
  if (!file.exists(staging) || file.info(staging)$size < 1024) {
    stop("PDF conversion did not produce a complete document")
  }
  published <- file.rename(staging, latest_file)
  if (!isTRUE(published)) {
    published <- file.copy(staging, latest_file, overwrite = TRUE, copy.mode = TRUE)
  }
  if (!isTRUE(published) || !file.exists(latest_file) || file.info(latest_file)$size < 1024) {
    stop("Could not publish the latest data center PDF")
  }
  Sys.chmod(latest_file, "0644")
  cops_public_report_publish_if_canonical(latest_file, reports_root = reports_dir)
  invisible(latest_file)
}

cops_report_pdf_download <- function(file, cache_file = NULL) {
  if (is.null(cache_file)) cache_file <- cops_report_pdf_latest_path()
  reports_dir <- cops_report_root()
  cache_file <- suppressWarnings(normalizePath(as.character(cache_file)[1L], mustWork = FALSE))
  file <- suppressWarnings(normalizePath(as.character(file)[1L], mustWork = FALSE))
  if (is.na(cache_file) || (!cops_path_is_under(cache_file, reports_dir) && !cops_path_is_under(cache_file, tempdir()))) {
    stop("PDF cache file must be under the reports directory or a temporary directory")
  }
  if (is.na(file) || (!cops_path_is_under(file, reports_dir) && !cops_path_is_under(file, tempdir()))) {
    stop("PDF download destination is outside the allowed directories")
  }
  if (is.null(cache_file) || !length(cache_file) || !file.exists(cache_file)) {
    stop("Data center PDF is not available")
  }
  copied <- file.copy(cache_file, file, overwrite = TRUE, copy.mode = TRUE)
  if (!isTRUE(copied) || !file.exists(file) || file.info(file)$size < 1024) {
    stop("The cached data center PDF could not be copied to the download")
  }
  invisible(file)
}
