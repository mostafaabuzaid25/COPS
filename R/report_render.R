# report_render.R — render the self-contained R Markdown technical report

library(jsonlite)

if (!exists("cops_report_root", mode = "function")) {
  source("R/utils.R")
}
if (!exists("cops_public_report_publish_if_canonical", mode = "function")) {
  source("R/report_public.R")
}

cops_report_render <- function(data, output_file = NULL, version = "1.0.0") {
  app_dir <- if (exists("cops_site", mode = "function")) {
    cops_site()$app_dir
  } else Sys.getenv("COPS_APP_DIR", "/opt/COPS")

  reports_dir <- cops_report_root()
  if (is.null(output_file)) {
    output_file <- file.path(reports_dir,
      paste0("COPS_Data_Center_Report_", format(Sys.time(), "%Y-%m-%d_%H%M%S"), ".html"))
  }
  output_file <- suppressWarnings(normalizePath(as.character(output_file)[1L], mustWork = FALSE))
  if (is.na(output_file) || !nzchar(output_file)) stop("Report output file path is invalid")
  if (!cops_path_is_under(output_file, reports_dir) && !cops_path_is_under(output_file, tempdir())) {
    stop("Report output file must be under the reports directory or a temporary directory")
  }
  output_dir <- dirname(output_file)
  if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, mode = "0700")
  if (dir.exists(output_dir)) Sys.chmod(output_dir, "0700")

  if (!requireNamespace("rmarkdown", quietly = TRUE)) {
    warning("The rmarkdown package is required to generate the data center report.")
    return(invisible(NULL))
  }

  template <- file.path(app_dir, "reports", "datacenter_report.Rmd")
  if (!file.exists(template)) stop("Report template not found: ", template)

  if (!rmarkdown::pandoc_available()) {
    bundled_pandoc <- "/opt/quarto-1.10.18/bin/tools/x86_64/pandoc"
    if (file.exists(bundled_pandoc)) Sys.setenv(RSTUDIO_PANDOC = dirname(bundled_pandoc))
  }
  if (!rmarkdown::pandoc_available()) {
    warning("Pandoc is unavailable; the data center report cannot be rendered.")
    return(invisible(NULL))
  }

  generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  snapshot_file <- tempfile("cops-report-snapshot-", tmpdir = output_dir, fileext = ".json")
  jsonlite::write_json(data, snapshot_file, auto_unbox = TRUE, null = "null", na = "null", pretty = FALSE)
  Sys.chmod(snapshot_file, "0600")
  on.exit(unlink(snapshot_file, force = TRUE), add = TRUE)

  rendered <- tryCatch({
    rmarkdown::render(
      input = template,
      output_file = basename(output_file),
      output_dir = output_dir,
      params = list(data_path = snapshot_file, version = version,
                    generated_at = generated_at, repo_path = app_dir),
      envir = new.env(parent = globalenv()),
      quiet = TRUE,
      clean = TRUE
    )
  }, error = function(error) {
    warning("Data center report render failed: ", conditionMessage(error))
    NULL
  })

  if (is.null(rendered) || !file.exists(output_file)) return(invisible(NULL))
  Sys.chmod(output_file, "0644")
  invisible(output_file)
}

# The browser-facing download must not hold a Shiny HTTP request open while the
# complete R Markdown document is knitted. A current report is published to a
# stable cache path after full collection; the download handler only copies the
# already-complete file. Publishing through a sibling staging file keeps readers
# from ever seeing a partially rendered document.
cops_report_latest_path <- function() {
  file.path(cops_report_root(), "COPS_Data_Center_Report_Latest.html")
}

cops_report_html_valid <- function(path, min_bytes = 1024L) {
  if (is.null(path) || !length(path) || !file.exists(path)) return(FALSE)
  size <- suppressWarnings(file.info(path)$size[1L])
  if (!is.finite(size) || size < min_bytes) return(FALSE)
  prefix <- tryCatch(paste(readLines(path, n = 12L, warn = FALSE), collapse = "\n"),
                     error = function(error) "")
  grepl("<!DOCTYPE html|<html", prefix, ignore.case = TRUE)
}

cops_report_publish_latest <- function(data, version = "1.0.0", latest_file = NULL) {
  if (is.null(latest_file)) latest_file <- cops_report_latest_path()
  reports_dir <- cops_report_root()
  latest_file <- suppressWarnings(normalizePath(as.character(latest_file)[1L], mustWork = FALSE))
  if (is.na(latest_file) || !nzchar(latest_file)) stop("Report latest path is invalid")
  if (!cops_path_is_under(latest_file, reports_dir) && !cops_path_is_under(latest_file, tempdir())) {
    stop("Report latest path must be under the reports directory or a temporary directory")
  }
  output_dir <- dirname(latest_file)
  if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, mode = "0700")
  if (dir.exists(output_dir)) Sys.chmod(output_dir, "0700")
  staging <- tempfile("cops-datacenter-latest-", tmpdir = output_dir, fileext = ".html")
  on.exit(if (file.exists(staging)) unlink(staging, force = TRUE), add = TRUE)
  rendered <- cops_report_render(data, staging, version)
  if (is.null(rendered) || !cops_report_html_valid(staging)) {
    stop("Data center report pre-render did not produce a complete HTML document")
  }
  published <- file.rename(staging, latest_file)
  if (!isTRUE(published)) {
    published <- file.copy(staging, latest_file, overwrite = TRUE, copy.mode = TRUE)
  }
  if (!isTRUE(published) || !cops_report_html_valid(latest_file)) {
    stop("Could not publish the latest data center report")
  }
  Sys.chmod(latest_file, "0644")
  cops_public_report_publish_if_canonical(latest_file, reports_root = reports_dir)
  invisible(latest_file)
}
