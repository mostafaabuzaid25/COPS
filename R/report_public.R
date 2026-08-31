# report_public.R -- publish only curated report artifacts to Shiny.
#
# Report rendering uses a private working directory which can contain RDS/JSON
# inputs, staging files, and historical exports.  That directory must never be
# registered with addResourcePath().  This module maintains a separate public
# directory containing only the four stable, validated report artifacts.

if (!exists("cops_report_root", mode = "function")) {
  source("R/utils.R")
}

cops_public_report_manifest <- function(reports_root = cops_report_root()) {
  reports_root <- suppressWarnings(normalizePath(reports_root, mustWork = FALSE))
  filenames <- c(
    "COPS_Data_Center_Report_Latest.html",
    "COPS_Data_Center_Report_Latest.pdf",
    "COPS_Network_Report_Latest.html",
    "COPS_Network_Report_Latest.pdf"
  )
  data.frame(
    filename = filenames,
    source = file.path(reports_root, filenames),
    content_type = c("text/html", "application/pdf", "text/html", "application/pdf"),
    stringsAsFactors = FALSE
  )
}

cops_public_report_path_within <- function(path, root) {
  path <- suppressWarnings(normalizePath(as.character(path)[1L], mustWork = FALSE))
  root <- suppressWarnings(normalizePath(as.character(root)[1L], mustWork = FALSE))
  if (is.na(path) || is.na(root) || !nzchar(path) || !nzchar(root)) return(FALSE)
  identical(path, root) || startsWith(path, paste0(root, .Platform$file.sep))
}

cops_public_report_is_symlink <- function(path) {
  link <- suppressWarnings(Sys.readlink(path))
  length(link) > 0L && !is.na(link[1L]) && nzchar(link[1L])
}

cops_public_report_direct_child <- function(path, root) {
  parent <- suppressWarnings(normalizePath(dirname(as.character(path)[1L]),
                                            mustWork = FALSE))
  root <- suppressWarnings(normalizePath(as.character(root)[1L], mustWork = FALSE))
  !is.na(parent) && !is.na(root) && identical(parent, root)
}

#' Return the dedicated report publication directory.
#'
#' The directory is deliberately required to be disjoint from the private
#' report workspace.  This prevents an operator typo from restoring the old
#' behavior where every file in that workspace was web-addressable.
cops_public_report_root <- function(public_root = NULL,
                                    reports_root = cops_report_root(),
                                    create = TRUE) {
  reports_root <- suppressWarnings(normalizePath(as.character(reports_root)[1L],
                                                  mustWork = FALSE))
  if (is.null(public_root) || !length(public_root) ||
      is.na(public_root[1L]) || !nzchar(as.character(public_root)[1L])) {
    cache_root <- if (exists("cops_site", mode = "function")) {
      tryCatch(as.character(cops_site()$cache_dir)[1L], error = function(error) "")
    } else ""
    if (is.na(cache_root) || !nzchar(cache_root)) cache_root <- dirname(reports_root)
    public_root <- file.path(cache_root, "public-reports")
  }
  raw_public_root <- path.expand(as.character(public_root)[1L])
  # normalizePath() resolves existing links. Reject the configured path before
  # normalization so allowlist cleanup can never recurse through a planted
  # directory symlink into an unrelated location.
  if (cops_public_report_is_symlink(raw_public_root)) {
    stop("Public reports directory must not be a symbolic link")
  }
  public_root <- suppressWarnings(normalizePath(raw_public_root, mustWork = FALSE))
  if (is.na(reports_root) || !nzchar(reports_root) ||
      is.na(public_root) || !nzchar(public_root)) {
    stop("Report publication paths are invalid")
  }
  if (cops_public_report_path_within(public_root, reports_root) ||
      cops_public_report_path_within(reports_root, public_root)) {
    stop("Public reports directory must not overlap the private reports directory")
  }
  if (isTRUE(create) && !dir.exists(public_root)) {
    if (!dir.create(public_root, recursive = TRUE, mode = "0700")) {
      stop("Could not create the public reports directory")
    }
  }
  if (isTRUE(create)) {
    if (cops_public_report_is_symlink(raw_public_root) ||
        !dir.exists(public_root) || !isTRUE(file.info(public_root)$isdir[1L])) {
      stop("Public reports path is not a trusted directory")
    }
    Sys.chmod(public_root, "0700")
  }
  public_root
}

cops_public_report_filename <- function(filename, reports_root = cops_report_root()) {
  filename <- as.character(filename)[1L]
  allowed <- cops_public_report_manifest(reports_root)$filename
  if (is.na(filename) || !nzchar(filename) || !identical(filename, basename(filename)) ||
      !(filename %in% allowed)) {
    stop("Report artifact is not in the public allowlist")
  }
  filename
}

cops_public_report_path <- function(filename,
                                    public_root = NULL,
                                    reports_root = cops_report_root(),
                                    must_exist = FALSE) {
  filename <- cops_public_report_filename(filename, reports_root)
  public_root <- cops_public_report_root(public_root, reports_root, create = !must_exist)
  path <- file.path(public_root, filename)
  if (isTRUE(must_exist) && !file.exists(path)) stop("Public report is unavailable")
  path
}

cops_public_report_valid <- function(path, filename = basename(path),
                                     min_bytes = 1024L,
                                     max_bytes = 256 * 1024 * 1024) {
  if (is.null(path) || !length(path) || !file.exists(path) ||
      cops_public_report_is_symlink(path)) return(FALSE)
  info <- suppressWarnings(file.info(path))
  if (!nrow(info) || isTRUE(info$isdir[1L]) || !is.finite(info$size[1L]) ||
      info$size[1L] < min_bytes || info$size[1L] > max_bytes) return(FALSE)
  filename <- tryCatch(cops_public_report_filename(filename),
                       error = function(error) "")
  if (!nzchar(filename)) return(FALSE)
  if (endsWith(tolower(filename), ".pdf")) {
    prefix <- tryCatch({
      con <- file(path, open = "rb")
      on.exit(close(con), add = TRUE)
      readBin(con, what = "raw", n = 5L)
    }, error = function(error) raw())
    return(identical(prefix, charToRaw("%PDF-")))
  }
  prefix <- tryCatch({
    con <- file(path, open = "rb")
    on.exit(close(con), add = TRUE)
    rawToChar(readBin(con, what = "raw", n = 4096L))
  }, error = function(error) "")
  grepl("<!doctype[[:space:]]+html|<html(?:[[:space:]>])", prefix,
        ignore.case = TRUE, perl = TRUE)
}

cops_public_report_is_canonical_source <- function(path,
                                                   reports_root = cops_report_root()) {
  if (is.null(path) || !length(path) || !file.exists(path) ||
      cops_public_report_is_symlink(path)) return(FALSE)
  filename <- basename(as.character(path)[1L])
  if (!filename %in% cops_public_report_manifest(reports_root)$filename) return(FALSE)
  actual <- suppressWarnings(normalizePath(path, mustWork = TRUE))
  expected <- suppressWarnings(normalizePath(file.path(reports_root, filename),
                                              mustWork = TRUE))
  identical(actual, expected) && cops_path_is_under(actual, reports_root)
}

#' Atomically copy one canonical latest report into the curated public root.
cops_public_report_publish <- function(source,
                                      public_root = NULL,
                                      reports_root = cops_report_root()) {
  if (!cops_public_report_is_canonical_source(source, reports_root)) {
    stop("Only canonical latest report artifacts can be published")
  }
  filename <- basename(source)
  if (!cops_public_report_valid(source, filename)) {
    stop("Report artifact failed public-file validation")
  }
  public_root <- cops_public_report_root(public_root, reports_root, create = TRUE)
  target <- cops_public_report_path(filename, public_root, reports_root)

  # Stage beside (not inside) the mapped directory.  Consequently even a
  # concurrent HTTP request can address only stable allowlisted filenames.
  staging_root <- file.path(dirname(public_root), ".cops-public-report-staging")
  if (!dir.exists(staging_root) &&
      !dir.create(staging_root, recursive = TRUE, mode = "0700")) {
    stop("Could not create report publication staging directory")
  }
  if (cops_public_report_is_symlink(staging_root) ||
      !isTRUE(file.info(staging_root)$isdir[1L])) {
    stop("Report publication staging path is not a trusted directory")
  }
  Sys.chmod(staging_root, "0700")
  staging <- tempfile("cops-report-public-", tmpdir = staging_root,
                      fileext = paste0(".", tools::file_ext(filename)))
  on.exit(if (file.exists(staging)) unlink(staging, force = TRUE), add = TRUE)
  copied <- file.copy(source, staging, overwrite = FALSE, copy.mode = FALSE,
                      copy.date = FALSE)
  if (!isTRUE(copied)) stop("Could not stage the public report artifact")
  Sys.chmod(staging, "0644")
  if (!cops_public_report_valid(staging, filename)) {
    stop("Staged report artifact failed validation")
  }

  # Never let overwrite semantics follow a link planted at the public name.
  if (cops_public_report_is_symlink(target)) unlink(target, force = TRUE)
  published <- file.rename(staging, target)
  if (!isTRUE(published) || !cops_public_report_valid(target, filename)) {
    stop("Could not atomically publish the report artifact")
  }
  Sys.chmod(target, "0644")
  invisible(target)
}

#' Publish current latest reports and remove every non-allowlisted web asset.
#'
#' Existing valid public reports are retained if a fresh render is unavailable,
#' matching the report center's documented last-known-good behavior.
cops_reports_build_public_site <- function(public_root = NULL,
                                           reports_root = cops_report_root()) {
  reports_root <- suppressWarnings(normalizePath(reports_root, mustWork = FALSE))
  public_root <- cops_public_report_root(public_root, reports_root, create = TRUE)
  manifest <- cops_public_report_manifest(reports_root)

  entries <- list.files(public_root, all.files = TRUE, no.. = TRUE,
                        full.names = TRUE)
  if (length(entries)) {
    unexpected <- entries[!(basename(entries) %in% manifest$filename)]
    for (entry in unexpected) {
      if (cops_public_report_direct_child(entry, public_root)) {
        unlink(entry, recursive = TRUE, force = TRUE)
      }
    }
  }

  for (index in seq_len(nrow(manifest))) {
    source <- manifest$source[index]
    filename <- manifest$filename[index]
    target <- file.path(public_root, filename)
    if (cops_public_report_is_symlink(target) ||
        (file.exists(target) && !cops_public_report_valid(target, filename))) {
      unlink(target, recursive = TRUE, force = TRUE)
    }
    if (cops_public_report_is_canonical_source(source, reports_root) &&
        cops_public_report_valid(source, filename)) {
      cops_public_report_publish(source, public_root, reports_root)
    }
  }
  public_root
}

# Called by the canonical publish functions. Custom/temp-path renders used by
# tests and authenticated downloads intentionally do not enter the public site.
cops_public_report_publish_if_canonical <- function(path,
                                                    public_root = NULL,
                                                    reports_root = cops_report_root()) {
  if (!cops_public_report_is_canonical_source(path, reports_root)) {
    return(invisible(FALSE))
  }
  cops_public_report_publish(path, public_root, reports_root)
  invisible(TRUE)
}
