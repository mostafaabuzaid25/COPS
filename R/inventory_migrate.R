# inventory_migrate.R — shared export / import helpers for active and retired inventory.
#
# Active inventory (racks.csv) and retired-asset records are the two durable
# sources of truth that survive a fresh install. These helpers bundle them into
# one JSON file and write them back on import.

#' Export the active inventory and retired-asset archive as one JSON bundle.
#'
#' @param path  Optional file path; if supplied, the bundle is written there.
#' @return  Invisibly, the JSON string.
cops_inventory_export_bundle <- function(path = NULL) {
  racks <- cops_read_inventory()
  if (is.null(racks) || nrow(racks) == 0L) {
    racks <- as.data.frame(setNames(replicate(length(COPS_INVENTORY_COLUMNS),
                                              character(0), simplify = FALSE),
                                    COPS_INVENTORY_COLUMNS), stringsAsFactors = FALSE)
  }
  records <- cops_retired_records()
  out <- list(
    export_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    active = jsonlite::fromJSON(jsonlite::toJSON(racks, na = "null"), simplifyDataFrame = TRUE),
    retired = records
  )
  json <- jsonlite::toJSON(out, pretty = TRUE, auto_unbox = TRUE, null = "null", na = "null")
  if (!is.null(path) && nzchar(path)) {
    writeLines(as.character(json), path, useBytes = TRUE)
    Sys.chmod(path, mode = "0600")
  }
  invisible(as.character(json))
}

#' Import a JSON bundle of active and retired inventory.
#'
#' @param bundle   Path to the bundle, or a list already parsed from JSON.
#' @param actor    User importing the bundle (for provenance / audit).
#' @return  List with counts: active, retired_written, retired_skipped.
cops_inventory_import_bundle <- function(bundle, actor = "unknown") {
  if (is.character(bundle) && length(bundle) == 1L && nzchar(bundle)) {
    if (!file.exists(bundle)) stop("Bundle not found: ", bundle)
    data <- jsonlite::fromJSON(bundle, simplifyDataFrame = FALSE)
  } else if (is.list(bundle)) {
    data <- bundle
  } else {
    stop("Bundle must be a file path or a parsed list")
  }
  if (!is.list(data)) stop("Bundle is not a JSON object")

  active_written <- 0L
  if (is.list(data$active) && length(data$active) > 0L) {
    df <- jsonlite::fromJSON(jsonlite::toJSON(data$active, auto_unbox = TRUE,
                                               null = "null", na = "null"),
                             simplifyDataFrame = TRUE)
    if (!is.data.frame(df)) df <- as.data.frame(df, stringsAsFactors = FALSE)
    # Explicit migration is the ONLY place a legacy schema is folded into
    # the canonical one: `device` -> hostname, legacy `type` seeds blank
    # profile cells, and `compute` normalizes to `cpu`.  Runtime reads
    # never perform this rewrite.
    if (!"hostname" %in% names(df) && "device" %in% names(df))
      df$hostname <- df$device
    if ("type" %in% names(df)) {
      lt <- tolower(trimws(as.character(df$type)))
      lt[is.na(lt)] <- ""
      prof <- tolower(trimws(as.character(df$profile %||% "")))
      if (length(prof) != nrow(df)) prof <- rep("", nrow(df))
      prof[is.na(prof)] <- ""
      fill <- !nzchar(prof) & lt %in% names(COPS_TYPE_PROFILE)
      if (any(fill)) df$profile[fill] <- unname(COPS_TYPE_PROFILE[lt[fill]])
    }
    for (col in COPS_INVENTORY_COLUMNS) if (!(col %in% names(df))) df[[col]] <- ""
    df <- df[, COPS_INVENTORY_COLUMNS, drop = FALSE]
    df$profile[tolower(trimws(df$profile)) == "compute"] <- "cpu"

    dest <- COPS_RACKS_PATH
    if (file.exists(dest)) {
      backup <- paste0(dest, ".backup-", format(Sys.time(), "%Y%m%d%H%M%S"))
      if (!file.copy(dest, backup, overwrite = FALSE))
        stop("Could not back up existing active inventory: ", dest)
    }
    if (!cops_inventory_write(df, dest))
      stop("Could not write active inventory to: ", dest)
    active_written <- nrow(df)
  }

  retired_written <- 0L
  retired_skipped <- 0L
  if (is.list(data$retired) && length(data$retired) > 0L) {
    root <- cops_retired_root(create = TRUE)
    for (record in data$retired) {
      if (!is.list(record) || !nzchar(cops_retired_text(record$asset_name))) next
      path <- cops_retired_record_path(record$asset_name, root)
      if (file.exists(path)) {
        retired_skipped <- retired_skipped + 1L
        next
      }
      cops_retired_write_json(record, path, overwrite = FALSE)
      retired_written <- retired_written + 1L
    }
  }

  list(active = active_written, retired_written = retired_written,
       retired_skipped = retired_skipped)
}
