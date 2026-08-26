# report_render.R — render the COPS Data Center Report from a cached snapshot

library(jsonlite)

#' Render the Data Center Report to a timestamped HTML file.
#'
#' @param data COPS snapshot list (nodes, meta).
#' @param output_file Destination HTML file path.
#' @param version COPS version string.
#' @return The output file path on success, or NULL on failure (invisibly).
ksl_report_render <- function(data, output_file = NULL, version = "1.0.0") {
  if (is.null(output_file)) {
    output_file <- file.path(ksl_site()$reports_dir,
                             paste0("COPS_Data_Center_Report_",
                                    format(Sys.time(), "%Y-%m-%d_%H%M%S"),
                                    ".html"))
  }
  out_dir <- dirname(output_file)
  if (!dir.exists(out_dir)) dir.create(out_dir, recursive = TRUE, mode = "0700")

  # Check that Quarto is installed before attempting to render.
  quarto_ok <- tryCatch(
    suppressWarnings(system2("quarto", "--version", stdout = TRUE, stderr = FALSE)) != "",
    error = function(e) FALSE)
  if (!quarto_ok) {
    warning("Quarto is not installed or not in PATH. Install Quarto to generate reports.")
    return(invisible(NULL))
  }

  generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

  app_dir <- if (exists("ksl_site")) ksl_site()$app_dir else Sys.getenv("COPS_APP_DIR", "/opt/ksl-hpc-ops")
  src_qmd <- file.path(app_dir, "reports", "datacenter_report.qmd")
  if (!file.exists(src_qmd)) stop("Report template not found: ", src_qmd)

  repo <- app_dir

  # Write snapshot to a temp JSON file that the .qmd can read via params.
  tmp_json <- file.path(out_dir,
                        paste0("cops-report-data-", format(Sys.time(), "%Y%m%d%H%M%S"), ".json"))
  writeLines(jsonlite::toJSON(data, auto_unbox = TRUE, null = "null"),
             tmp_json, useBytes = TRUE)
  Sys.chmod(tmp_json, mode = "0600")
  on.exit(unlink(tmp_json, force = TRUE), add = TRUE)

  # Render to the reports/ directory; Quarto requires output names without paths.
  output_name <- basename(output_file)
  out_qmd_dir <- file.path(repo, "reports")

  ok <- tryCatch({
    cmd <- paste0("cd ", shQuote(out_qmd_dir),
                  " && quarto render ", shQuote("datacenter_report.qmd"),
                  " --to html -o ", shQuote(output_name),
                  " -P data_path:", shQuote(tmp_json),
                  " -P version:", shQuote(version),
                  " -P generated_at:", shQuote(generated_at),
                  " -P repo_path:", shQuote(repo))
    rc <- system(cmd, intern = FALSE, wait = TRUE)
    rendered <- file.path(out_qmd_dir, output_name)
    if (rc == 0 && file.exists(rendered)) {
      if (!identical(normalizePath(rendered), normalizePath(output_file))) {
        file.copy(rendered, output_file, overwrite = TRUE)
        unlink(rendered, force = TRUE)
      }
      file.exists(output_file)
    } else {
      FALSE
    }
  }, error = function(e) {
    warning("Quarto render failed: ", conditionMessage(e))
    FALSE
  })

  if (ok) {
    Sys.chmod(output_file, mode = "0644")
    invisible(output_file)
  } else {
    invisible(NULL)
  }
}
