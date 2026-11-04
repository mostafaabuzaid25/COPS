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
      aliases <- c(aliases, row$hostname, row$ssh_host)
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

cops_retired_write_json <- function(record, path, overwrite = FALSE) {
  if (file.exists(path) && !isTRUE(overwrite)) {
    stop("Asset is already retired: ", record$asset_name)
  }
  json <- jsonlite::toJSON(cops_retired_redact(record), auto_unbox = TRUE,
                           pretty = TRUE, null = "null", na = "null")
  tmp <- tempfile(pattern = paste0(".", basename(path), "."), tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(json, tmp, useBytes = TRUE)
  Sys.chmod(tmp, mode = "0600")
  if (!file.rename(tmp, path)) stop("Cannot atomically write retired asset record")
  Sys.chmod(path, mode = "0600")
  path
}

cops_retired_write_record <- function(record, root = NULL) {
  root <- cops_retired_root(root, create = TRUE)
  path <- cops_retired_record_path(record$asset_name, root)
  cops_retired_write_json(record, path, overwrite = FALSE)
}

cops_retired_record_location <- function(asset_id, root = NULL) {
  root <- cops_retired_root(root, create = FALSE)
  asset_id <- cops_retired_text(asset_id)
  if (!dir.exists(root) || !nzchar(asset_id)) return(NULL)
  paths <- sort(list.files(root, pattern = "\\.json$", full.names = TRUE))
  for (path in paths) {
    record <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
                       error = function(e) NULL)
    if (is.list(record) && identical(cops_retired_text(record$asset_id), asset_id)) {
      return(list(path = path, record = record))
    }
  }
  NULL
}

cops_retired_form_timestamp <- function(value) {
  value <- cops_retired_text(value)
  if (!nzchar(value)) stop("Retirement date is required")
  if (grepl("^[0-9]{4}-[0-9]{2}-[0-9]{2}$", value)) {
    parsed <- as.Date(value, format = "%Y-%m-%d")
    if (is.na(parsed)) stop("Retirement date is invalid")
    return(paste0(format(parsed, "%Y-%m-%d"), "T00:00:00Z"))
  }
  parsed <- suppressWarnings(as.POSIXct(
    value, tz = "UTC",
    tryFormats = c("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%S")
  ))
  if (is.na(parsed)) stop("Retirement date must use YYYY-MM-DD or an ISO timestamp")
  format(parsed, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

cops_retired_form_number <- function(value, label, minimum = 1L,
                                     maximum = 100L, default = "") {
  value <- cops_retired_text(value, default)
  if (!nzchar(value)) return("")
  parsed <- suppressWarnings(as.integer(value))
  if (is.na(parsed) || parsed < minimum || parsed > maximum) {
    stop(label, " must be between ", minimum, " and ", maximum)
  }
  as.character(parsed)
}

cops_retired_form_aliases <- function(value) {
  if (is.null(value) || !length(value)) return(character(0))
  raw <- paste(as.character(unlist(value, use.names = FALSE)), collapse = "\n")
  aliases <- trimws(unlist(strsplit(raw, "[,\\n]", perl = TRUE), use.names = FALSE))
  unique(aliases[nzchar(aliases)])
}

cops_retired_record_from_fields <- function(fields, actor = "", existing = NULL) {
  if (!is.list(fields)) stop("Retired asset fields are required")
  asset_name <- cops_retired_text(fields$asset_name)
  if (!grepl("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", asset_name)) {
    stop("Asset name must contain only letters, numbers, dots, underscores, and hyphens")
  }
  retired_at <- cops_retired_form_timestamp(fields$retired_at)
  rack <- cops_retired_text(fields$rack)
  ru <- cops_retired_form_number(fields$ru, "Rack unit", 1L, 100L)
  height <- cops_retired_form_number(fields$height, "Height", 1L, 100L, "1")
  cluster <- cops_retired_text(fields$cluster)
  profile <- tolower(cops_retired_text(fields$profile,
                             cops_retired_text(fields$type, "unknown")))
  aliases <- unique(c(asset_name, cops_retired_form_aliases(fields$aliases),
                      cops_retired_text(fields$ssh_host)))
  aliases <- aliases[nzchar(aliases)]

  row <- list(
    hostname = asset_name,
    rack = rack,
    ru = ru,
    height = height,
    cluster = cluster,
    ssh_host = cops_retired_text(fields$ssh_host),
    profile = profile,
    bmc_ip = cops_retired_text(fields$bmc_ip),
    bmc_user = cops_retired_text(fields$bmc_user),
    bmc_check = cops_retired_text(fields$bmc_check)
  )

  snapshot <- if (is.list(existing) && is.list(existing$snapshot)) existing$snapshot else list()
  snapshot$node <- asset_name
  snapshot$hostname <- asset_name
  snapshot$cluster <- cluster
  snapshot$profile <- profile
  snapshot$type <- NULL
  if (is.null(snapshot$collected_at)) snapshot$collected_at <- retired_at
  snapshot$location <- modifyList(
    if (is.list(snapshot$location)) snapshot$location else list(),
    list(rack = rack, rack_unit = ru, height = height)
  )
  snapshot$hardware <- modifyList(
    if (is.list(snapshot$hardware)) snapshot$hardware else list(),
    list(
      manufacturer = cops_retired_text(fields$manufacturer),
      model = cops_retired_text(fields$model),
      serial = cops_retired_text(fields$serial)
    )
  )
  snapshot$bmc <- modifyList(
    if (is.list(snapshot$bmc)) snapshot$bmc else list(),
    list(status = "archived", address = cops_retired_text(fields$bmc_ip))
  )

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  actor <- cops_retired_text(actor, "unknown")
  history <- if (is.list(existing) && is.list(existing$history)) existing$history else list()
  history[[length(history) + 1L]] <- list(
    changed_at = now,
    changed_by = actor,
    action = if (is.null(existing)) "legacy_record_created" else "retired_record_updated"
  )
  provenance <- if (is.list(existing) && is.list(existing$provenance)) {
    existing$provenance
  } else {
    list(origin = "legacy_manual", recorded_at = now, recorded_by = actor)
  }
  inventory_rows <- if (is.list(existing) && is.list(existing$inventory_rows) &&
                        length(existing$inventory_rows)) existing$inventory_rows else list(row)
  inventory_rows[[1L]] <- row

  list(
    schema_version = COPS_RETIRED_SCHEMA_VERSION,
    asset_id = if (is.list(existing)) cops_retired_text(existing$asset_id) else
      cops_retired_asset_id(asset_name),
    asset_name = asset_name,
    status = "retired",
    aliases = aliases,
    retirement = list(
      retired_at = retired_at,
      retired_by = cops_retired_text(fields$retired_by, actor),
      reason = cops_retired_text(fields$reason, "Legacy asset recorded after retirement")
    ),
    inventory_rows = inventory_rows,
    snapshot = snapshot,
    provenance = provenance,
    history = history
  )
}

cops_retired_assert_unique <- function(record, records, exclude_id = "") {
  aliases <- cops_retired_record_aliases(record)
  collision <- vapply(records, function(other) {
    if (identical(cops_retired_text(other$asset_id), cops_retired_text(exclude_id))) return(FALSE)
    any(aliases %in% cops_retired_record_aliases(other))
  }, logical(1))
  if (any(collision)) stop("An existing retired record already uses this asset name or alias")
  invisible(TRUE)
}

cops_retired_assert_not_active <- function(record, inventory_path = NULL,
                                           active_aliases = character(0)) {
  aliases <- cops_retired_record_aliases(record)
  active_aliases <- cops_retired_alias_key(active_aliases)
  if (length(active_aliases) && any(aliases %in% active_aliases)) {
    stop("This asset or alias still exists in the active COPS snapshot")
  }
  if (is.null(inventory_path) || !length(inventory_path) ||
      !file.exists(as.character(inventory_path[1L]))) return(invisible(TRUE))
  inventory <- cops_inventory_frame(as.character(inventory_path[1L]))
  if (is.null(inventory) || !nrow(inventory)) return(invisible(TRUE))
  collision <- any(vapply(aliases, function(alias) {
    length(cops_retired_inventory_rows(inventory, alias)) > 0L
  }, logical(1)))
  if (collision) stop("This asset or alias still exists in active inventory")
  invisible(TRUE)
}

cops_retired_create_legacy <- function(fields, actor = "", root = NULL,
                                       inventory_path = NULL,
                                       active_aliases = character(0)) {
  root <- cops_retired_root(root, create = TRUE)
  lock <- file.path(root, ".retire.lock")
  if (!dir.create(lock, showWarnings = FALSE)) stop("Another retirement update is in progress")
  on.exit(unlink(lock, recursive = TRUE), add = TRUE)
  record <- cops_retired_record_from_fields(fields, actor = actor)
  cops_retired_assert_unique(record, cops_retired_records(root))
  cops_retired_assert_not_active(record, inventory_path, active_aliases)
  path <- cops_retired_write_record(record, root)
  list(ok = TRUE, record = cops_retired_redact(record), path = path)
}

cops_retired_update <- function(asset_id, fields, actor = "", root = NULL,
                                inventory_path = NULL,
                                active_aliases = character(0)) {
  root <- cops_retired_root(root, create = TRUE)
  lock <- file.path(root, ".retire.lock")
  if (!dir.create(lock, showWarnings = FALSE)) stop("Another retirement update is in progress")
  on.exit(unlink(lock, recursive = TRUE), add = TRUE)
  located <- cops_retired_record_location(asset_id, root)
  if (is.null(located)) stop("Retired asset record was not found")
  record <- cops_retired_record_from_fields(fields, actor = actor, existing = located$record)
  cops_retired_assert_unique(record, cops_retired_records(root), exclude_id = asset_id)
  cops_retired_assert_not_active(record, inventory_path, active_aliases)
  path <- cops_retired_write_json(record, located$path, overwrite = TRUE)
  list(ok = TRUE, record = cops_retired_redact(record), path = path)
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
  identity_columns <- intersect(c("hostname", "device", "ssh_host"), names(frame))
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
    aliases <- c(key, node$node, node$hostname, node$ssh_host)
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
  identity_columns <- intersect(c("hostname", "ssh_host"), names(frame))
  which(vapply(seq_len(nrow(frame)), function(i) {
    aliases <- cops_retired_alias_key(unlist(frame[i, identity_columns, drop = FALSE], use.names = FALSE))
    key[1L] %in% aliases
  }, logical(1)))
}

#' Remove a retired asset's active-inventory rows. Prefers the targeted
#' per-asset mutation — one small transaction per bound asset — over the
#' frame-wide cops_inventory_mutate() reconcile, which loops every row
#' under one BEGIN IMMEDIATE and stalls behind collector write traffic.
#' inventory_rows is an asset-bound projection, so each matched row
#' resolves in one query; anything the fast path cannot account for
#' (stale projection, unprojected row, missing helper, a failed removal)
#' falls back to the frame filter so no matched row is left behind.
cops_retire_drop_rows <- function(inventory_path, hosts, bmc_ips,
                                  actor = "unknown") {
  frame_drop <- function() {
    cops_inventory_mutate(inventory_path, function(f) {
      nb <- vapply(f$bmc_ip, cops_bmc_ip_normalize, character(1))
      keep <- !(f$hostname %in% hosts | (!is.na(nb) & nb %in% bmc_ips))
      f[keep, , drop = FALSE]
    }, actor = actor, op = "inventory_retire")
  }
  if (!exists("cops_inventory_mutate_asset", mode = "function"))
    return(frame_drop())
  con <- tryCatch({ c <- cops_registry_db(); cops_registry_init(c); c },
                  error = function(e) NULL)
  if (is.null(con)) return(frame_drop())
  on.exit(cops_registry_close(con), add = TRUE)
  hs <- cops_retired_alias_key(hosts)
  bs <- vapply(bmc_ips, cops_bmc_ip_normalize, character(1))
  bs <- unique(bs[!is.na(bs) & nzchar(bs)])
  aids <- character(0)
  if (length(hs))
    aids <- c(aids, tryCatch(cops_registry_query(con, sprintf(
      "SELECT DISTINCT asset_id FROM inventory_rows
        WHERE lower(hostname) IN (%s)",
      paste(rep("?", length(hs)), collapse = ",")),
      as.list(hs))$asset_id, error = function(e) character(0)))
  if (length(bs))
    aids <- c(aids, tryCatch(cops_registry_query(con, sprintf(
      "SELECT DISTINCT asset_id FROM inventory_rows
        WHERE bmc_ip IN (%s)",
      paste(rep("?", length(bs)), collapse = ",")),
      as.list(bs))$asset_id, error = function(e) character(0)))
  aids <- unique(aids[!is.na(aids) & nzchar(aids)])
  if (!length(aids)) return(frame_drop())
  for (aid in aids) {
    r <- tryCatch(cops_inventory_mutate_asset(inventory_path,
                    asset_id = aid, remove = TRUE,
                    actor = actor, op = "inventory_retire"),
                  error = function(e) list(ok = FALSE))
    if (!isTRUE(r$ok)) return(frame_drop())
  }
  # Post-check: the projection must no longer carry any matched row —
  # export lag or an unprojected row falls back rather than linger.
  left <- tryCatch({
    f <- cops_inventory_frame_db(con)
    if (!nrow(f)) FALSE else {
      nb <- vapply(f$bmc_ip, cops_bmc_ip_normalize, character(1))
      any(f$hostname %in% hosts | (!is.na(nb) & nb %in% bmc_ips))
    }
  }, error = function(e) TRUE)
  if (isTRUE(left)) return(frame_drop())
  list(ok = TRUE)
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

  # The inventory write goes through cops_inventory_mutate — the one
  # serialized path (lock + live overlay + backup + atomic write).

  records <- cops_retired_records(root)
  if (cops_retired_is(node, records)) stop("Asset is already retired: ", node)

  inventory <- cops_inventory_frame(inventory_path)
  if (is.null(inventory)) stop("Active inventory is malformed")
  # Match the retiring node against inventory rows by every REAL name for
  # the asset: registry aliases/canonical names plus the snapshot's own
  # hostname — never naming-convention transforms.
  match_names <- cops_retired_alias_key(c(
    node, snapshot$hostname, snapshot$node))
  if (exists("cops_resolve_asset", mode = "function")) {
    res <- tryCatch(cops_resolve_asset(node), error = function(e) NULL)
    if (!is.null(res)) {
      a <- res$asset
      match_names <- cops_retired_alias_key(c(match_names,
        a$inventory_name, a$os_hostname, a$canonical_hostname,
        tryCatch(cops_registry_aliases_for(res$asset_id)$alias,
                 error = function(e) NULL)))
    }
  }
  matched <- integer(0)
  for (nm in match_names) {
    matched <- c(matched, cops_retired_inventory_rows(inventory, nm))
  }
  matched <- unique(matched)
  rows <- if (length(matched)) lapply(matched, function(i) as.list(inventory[i, , drop = FALSE])) else list()
  canonical <- if (length(rows)) cops_retired_text(rows[[1L]]$hostname, node) else node
  aliases <- unique(c(
    node, canonical,
    unlist(lapply(rows, function(row) c(row$hostname, row$ssh_host)), use.names = FALSE),
    snapshot$node, snapshot$hostname, snapshot$ssh_host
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
    drop_hosts <- vapply(rows, function(r) cops_retired_text(r$hostname),
                         character(1))
    drop_bmc <- vapply(rows, function(r) cops_retired_text(r$bmc_ip),
                       character(1))
    res <- cops_retire_drop_rows(inventory_path, drop_hosts, drop_bmc,
                                 actor = cops_retired_text(actor, "unknown"))
    if (!isTRUE(res$ok)) stop("Could not remove asset from active inventory")
  }
  # v15: retirement is a lifecycle transition — the registry asset is
  # decommissioned (cleared placement, never exported, never auto-placed),
  # not merely dropped from the frame.
  lifecycle_failed <- 0L
  if (exists("cops_asset_lifecycle_set", mode = "function")) {
    con <- tryCatch({ c <- cops_registry_db(); cops_registry_init(c); c },
                    error = function(e) NULL)
    if (!is.null(con)) {
      on.exit(cops_registry_close(con), add = TRUE)
      for (nm in match_names) {
        a <- tryCatch(cops_registry_query(con,
          "SELECT asset_id FROM assets WHERE
             lower(canonical_hostname) = lower(?) OR
             lower(inventory_name) = lower(?) OR
             lower(os_hostname) = lower(?)",
          list(nm, nm, nm)), error = function(e) NULL)
        if (!is.null(a) && nrow(a)) {
          for (aid in unique(a$asset_id))
            tryCatch(cops_asset_lifecycle_set(aid, "decommissioned",
              cops_retired_text(actor, "unknown"),
              cops_retired_text(reason, "retired"), con = con),
              error = function(e) {
                lifecycle_failed <<- lifecycle_failed + 1L
                cops_swallow_log("retire lifecycle decommission", e)
              })
        }
      }
      if (exists("cops_inventory_rows_refresh", mode = "function"))
        tryCatch(cops_inventory_rows_refresh(con = con, force = TRUE),
                 error = function(e)
                   cops_swallow_log("retire rows refresh", e))
    }
  }
  committed <- TRUE
  list(ok = TRUE, record = cops_retired_redact(record), path = path,
       removed_rows = length(matched),
       lifecycle_failed = lifecycle_failed)
}

cops_retired_node <- function(record) {
  node <- record$snapshot
  if (!is.list(node)) node <- list()
  row <- if (is.list(record$inventory_rows) && length(record$inventory_rows)) record$inventory_rows[[1L]] else list()
  node$node <- cops_retired_text(node$node, cops_retired_text(node$hostname, record$asset_name))
  node$hostname <- cops_retired_text(node$hostname, node$node)
  node$cluster <- cops_retired_text(node$cluster, cops_retired_text(row$cluster))
  node$profile <- cops_retired_text(node$profile,
    cops_retired_text(node$type, cops_retired_text(row$profile,
      cops_retired_text(row$type, "unknown"))))
  node$type <- NULL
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
