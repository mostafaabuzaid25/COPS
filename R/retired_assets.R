# =============================================================================
# retired_assets.R — durable, read-only archive for retired inventory assets.
# =============================================================================
#
# Retirement is intentionally different from deleting a rack row.  A retired
# asset is removed from the active inventory and collection target set, while
# its last normalized node snapshot and canonical inventory row are preserved
# under <COPS_RETIRED_ASSETS_DIR>.  The archive contains no passwords, tokens,
# credential profiles, or private-key material.

COPS_RETIRED_SCHEMA_VERSION <- 1L

cops_retired_root <- function(root = NULL, create = FALSE) {
  if (is.null(root) || !length(root) || is.na(root[1L]) || !nzchar(as.character(root[1L]))) {
    site <- if (exists("cops_site", mode = "function")) tryCatch(cops_site(), error = function(e) list()) else list()
    root <- if (!is.null(site$retired_assets_dir) && nzchar(as.character(site$retired_assets_dir[1L]))) {
      as.character(site$retired_assets_dir[1L])
    } else {
      Sys.getenv("COPS_RETIRED_ASSETS_DIR", "/var/lib/cops/retired-assets")
    }
  }
  root <- suppressWarnings(normalizePath(as.character(root[1L]), mustWork = FALSE))
  if (is.na(root) || !nzchar(root) || identical(root, .Platform$file.sep)) {
    stop("Unsafe retired-assets directory")
  }
  site <- if (exists("cops_site", mode = "function")) tryCatch(cops_site(), error = function(e) list()) else list()
  blocked <- unique(Filter(nzchar, c(
    if (!is.null(site$app_dir)) as.character(site$app_dir[1L]) else "",
    if (!is.null(site$lib_dir)) as.character(site$lib_dir[1L]) else ""
  )))
  blocked <- suppressWarnings(vapply(blocked, normalizePath, "", mustWork = FALSE))
  if (root %in% blocked) stop("Retired-assets directory must be a dedicated child directory")
  if (isTRUE(create) && !dir.exists(root)) {
    if (!dir.create(root, recursive = TRUE, mode = "0700", showWarnings = FALSE)) {
      stop("Cannot create retired-assets directory: ", root)
    }
  }
  if (dir.exists(root)) Sys.chmod(root, mode = "0700")
  root
}

cops_retired_text <- function(x, default = "") {
  if (is.null(x) || !length(x)) return(default)
  value <- as.character(x[1L])
  if (is.na(value) || !nzchar(trimws(value))) default else trimws(value)
}

cops_retired_alias_key <- function(x) {
  x <- as.character(x)
  x <- trimws(tolower(x))
  unique(x[!is.na(x) & nzchar(x)])
}

cops_retired_record_aliases <- function(record) {
  aliases <- unlist(record$aliases, use.names = FALSE)
  aliases <- c(aliases, record$asset_name, record$snapshot$node, record$snapshot$hostname)
  rows <- record$inventory_rows
  if (is.list(rows) && length(rows)) {
    for (row in rows) {
      aliases <- c(aliases, row$hostname, row$high_bw, row$low_bw, row$ssh_host)
    }
  }
  cops_retired_alias_key(aliases)
}

cops_retired_asset_id <- function(asset_name) {
  key <- cops_retired_alias_key(asset_name)
  if (!length(key)) stop("Retired asset name is empty")
  digest::digest(paste0("cops-retired:", key[1L]), algo = "sha256", serialize = FALSE)
}

cops_retired_record_path <- function(asset_name, root = NULL) {
  root <- cops_retired_root(root, create = TRUE)
  key <- cops_retired_alias_key(asset_name)
  if (!length(key)) stop("Retired asset name is empty")
  slug <- gsub("[^a-z0-9._-]+", "-", key[1L], perl = TRUE)
  slug <- substr(gsub("(^-+|-+$)", "", slug), 1L, 80L)
  if (!nzchar(slug)) slug <- "asset"
  file.path(root, sprintf("%s--%s.json", slug, substr(cops_retired_asset_id(key[1L]), 1L, 12L)))
}

cops_retired_redact <- function(value) {
  if (!is.list(value)) return(value)
  nms <- names(value)
  if (is.null(nms)) return(lapply(value, cops_retired_redact))
  sensitive <- grepl(
    "(^|_)(password|passwd|secret|token|private[-_]?key|credential)(_|$)",
    nms, ignore.case = TRUE, perl = TRUE)
  value <- value[!sensitive]
  lapply(value, cops_retired_redact)
}

cops_retired_write_record <- function(record, root = NULL) {
  root <- cops_retired_root(root, create = TRUE)
  path <- cops_retired_record_path(record$asset_name, root)
  if (file.exists(path)) stop("Asset is already retired: ", record$asset_name)
  json <- jsonlite::toJSON(cops_retired_redact(record), auto_unbox = TRUE,
                           pretty = TRUE, null = "null", na = "null")
  tmp <- tempfile(pattern = paste0(".", basename(path), "."), tmpdir = root)
  on.exit(unlink(tmp), add = TRUE)
  writeLines(json, tmp, useBytes = TRUE)
  Sys.chmod(tmp, mode = "0600")
  if (!file.rename(tmp, path)) stop("Cannot atomically write retired asset record")
  Sys.chmod(path, mode = "0600")
  path
}

cops_retired_records <- function(root = NULL) {
  root <- cops_retired_root(root, create = FALSE)
  if (!dir.exists(root)) return(list())
  paths <- sort(list.files(root, pattern = "\\.json$", full.names = TRUE))
  records <- lapply(paths, function(path) {
    tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE), error = function(e) NULL)
  })
  records <- Filter(function(record) {
    is.list(record) && identical(as.integer(record$schema_version), COPS_RETIRED_SCHEMA_VERSION) &&
      nzchar(cops_retired_text(record$asset_id)) && nzchar(cops_retired_text(record$asset_name))
  }, records)
  if (!length(records)) return(list())
  names(records) <- vapply(records, function(record) cops_retired_text(record$asset_id), "")
  retired_at <- vapply(records, function(record) cops_retired_text(record$retirement$retired_at), "")
  records[order(retired_at, decreasing = TRUE)]
}

cops_retired_version <- function(root = NULL) {
  root <- cops_retired_root(root, create = FALSE)
  if (!dir.exists(root)) return("missing")
  files <- sort(list.files(root, pattern = "\\.json$", full.names = TRUE))
  if (!length(files)) return("empty")
  info <- file.info(files)
  paste(basename(files), as.numeric(info$mtime), info$size, collapse = "|")
}

cops_retired_is <- function(node, records = NULL, root = NULL) {
  key <- cops_retired_alias_key(node)
  if (!length(key)) return(FALSE)
  if (is.null(records)) records <- cops_retired_records(root)
  any(vapply(records, function(record) key[1L] %in% cops_retired_record_aliases(record), logical(1)))
}

cops_retired_filter_inventory <- function(frame, records = NULL, root = NULL) {
  if (is.null(frame) || !nrow(frame)) return(frame)
  if (is.null(records)) records <- cops_retired_records(root)
  if (!length(records)) return(frame)
  retired <- unique(unlist(lapply(records, cops_retired_record_aliases), use.names = FALSE))
  identity_columns <- intersect(c("hostname", "device", "high_bw", "low_bw", "ssh_host"), names(frame))
  if (!length(identity_columns)) return(frame)
  drop <- vapply(seq_len(nrow(frame)), function(i) {
    aliases <- cops_retired_alias_key(unlist(frame[i, identity_columns, drop = FALSE], use.names = FALSE))
    any(aliases %in% retired)
  }, logical(1))
  frame[!drop, , drop = FALSE]
}

cops_retired_filter_snapshot <- function(snapshot, records = NULL, root = NULL) {
  if (is.null(snapshot) || is.null(snapshot$nodes) || !length(snapshot$nodes)) return(snapshot)
  if (is.null(records)) records <- cops_retired_records(root)
  if (!length(records)) return(snapshot)
  keep <- vapply(names(snapshot$nodes), function(key) {
    node <- snapshot$nodes[[key]]
    aliases <- c(key, node$node, node$hostname, node$high_bw, node$low_bw, node$ssh_host)
    !any(vapply(aliases, cops_retired_is, logical(1), records = records))
  }, logical(1))
  snapshot$nodes <- snapshot$nodes[keep]
  if (is.null(snapshot$meta)) snapshot$meta <- list()
  snapshot$meta$node_count <- length(snapshot$nodes)
  snapshot
}

cops_retired_inventory_rows <- function(frame, node) {
  if (is.null(frame) || !nrow(frame)) return(integer(0))
  key <- cops_retired_alias_key(node)
  if (!length(key)) return(integer(0))
  identity_columns <- intersect(c("hostname", "high_bw", "low_bw", "ssh_host"), names(frame))
  which(vapply(seq_len(nrow(frame)), function(i) {
    aliases <- cops_retired_alias_key(unlist(frame[i, identity_columns, drop = FALSE], use.names = FALSE))
    key[1L] %in% aliases
  }, logical(1)))
}

cops_retire_asset <- function(node, inventory_path, snapshot = NULL, actor = "",
                              reason = "", root = NULL) {
  node <- cops_retired_text(node)
  if (!nzchar(node)) stop("Node is required")
  if (!nzchar(inventory_path) || !file.exists(inventory_path)) stop("Active inventory file was not found")
  root <- cops_retired_root(root, create = TRUE)

  archive_lock <- file.path(root, ".retire.lock")
  if (!dir.create(archive_lock, showWarnings = FALSE)) stop("Another retirement is in progress")
  on.exit(unlink(archive_lock, recursive = TRUE), add = TRUE)

  inventory_lock <- paste0(inventory_path, ".update.lock")
  if (!dir.create(inventory_lock, showWarnings = FALSE)) stop("Inventory is being updated; retry retirement in a moment")
  on.exit(unlink(inventory_lock, recursive = TRUE), add = TRUE)

  records <- cops_retired_records(root)
  if (cops_retired_is(node, records)) stop("Asset is already retired: ", node)

  inventory <- cops_inventory_frame(inventory_path)
  if (is.null(inventory)) stop("Active inventory is malformed")
  matched <- cops_retired_inventory_rows(inventory, node)
  rows <- if (length(matched)) lapply(matched, function(i) as.list(inventory[i, , drop = FALSE])) else list()
  canonical <- if (length(rows)) cops_retired_text(rows[[1L]]$hostname, node) else node
  aliases <- unique(c(
    node, canonical,
    unlist(lapply(rows, function(row) c(row$hostname, row$high_bw, row$low_bw, row$ssh_host)), use.names = FALSE),
    snapshot$node, snapshot$hostname, snapshot$high_bw, snapshot$low_bw, snapshot$ssh_host
  ))
  aliases <- as.character(aliases[!is.na(aliases) & nzchar(trimws(as.character(aliases)))])

  retired_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  record <- list(
    schema_version = COPS_RETIRED_SCHEMA_VERSION,
    asset_id = cops_retired_asset_id(canonical),
    asset_name = canonical,
    status = "retired",
    aliases = aliases,
    retirement = list(
      retired_at = retired_at,
      retired_by = cops_retired_text(actor, "unknown"),
      reason = cops_retired_text(reason, "No reason supplied")
    ),
    inventory_rows = rows,
    snapshot = if (is.list(snapshot)) snapshot else NULL
  )

  path <- cops_retired_write_record(record, root)
  committed <- FALSE
  on.exit(if (!committed && file.exists(path)) unlink(path), add = TRUE)
  if (length(matched)) {
    active <- inventory[-matched, , drop = FALSE]
    if (!cops_inventory_write(active, inventory_path)) stop("Could not remove asset from active inventory")
  }
  committed <- TRUE
  list(ok = TRUE, record = cops_retired_redact(record), path = path,
       removed_rows = length(matched))
}

cops_retired_node <- function(record) {
  node <- record$snapshot
  if (!is.list(node)) node <- list()
  row <- if (is.list(record$inventory_rows) && length(record$inventory_rows)) record$inventory_rows[[1L]] else list()
  node$node <- cops_retired_text(node$node, cops_retired_text(node$hostname, record$asset_name))
  node$hostname <- cops_retired_text(node$hostname, node$node)
  node$cluster <- cops_retired_text(node$cluster, cops_retired_text(row$cluster))
  node$type <- cops_retired_text(node$type, cops_retired_text(row$type, "unknown"))
  if (is.null(node$location)) {
    node$location <- list(rack = cops_retired_text(row$rack), rack_unit = cops_retired_text(row$ru),
                          height = cops_retired_text(row$height))
  }
  if (is.null(node$bmc)) node$bmc <- list(status = "archived", power_state = "unknown")
  if (is.null(node$ssh)) node$ssh <- list(status = "archived", state = "archived")
  if (is.null(node$slurm)) node$slurm <- list(status = "archived", state = "RETIRED", active_jobs = 0L)
  if (is.null(node$health)) node$health <- list(state = "RETIRED")
  if (is.null(node$jobs)) node$jobs <- list()
  if (is.null(node$hardware)) node$hardware <- list()
  if (is.null(node$inventory)) node$inventory <- list()
  if (is.null(node$gpu)) node$gpu <- list(status = "not_collected")
  if (is.null(node$sources)) node$sources <- list()
  for (source in c("ipmi", "ssh", "slurm")) {
    if (is.null(node$sources[[source]])) node$sources[[source]] <- list(state = "archived")
  }
  node$retirement <- record$retirement
  node
}
