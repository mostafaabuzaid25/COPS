# =============================================================================
# rack_config.R — local rack layout loading (the COPS management node)
# =============================================================================
#
# The rack CSV lives on the COPS management node alongside the application and collectors.
# The frontend loads the layout locally and merges it with the backend's
# telemetry.  This is architecturally sound because the rack layout is
# static configuration, NOT infrastructure output — it does not come from
# Slurm or pdsh.
#
# The backend still precomputes all per-node mode values (temperature, power,
# CPU, GPU, Slurm, health).  This file only handles physical placement: which
# RU, which rack, device kind, and height.

RACK_KINDS <- c("server", "headnode", "network", "infrastructure", "storage",
                "switch", "pdu", "rack_pdu", "empty", "unknown")
RACK_DEFAULT_HEIGHT <- 42

#' Sort key that orders rack names by the first numeric run (low to high).
#' KH04, KH09, KH10, KH11, KH26 rather than KH04, KH09, KH10, KH11, KH26.
cops_rack_sort_key <- function(name) {
  x <- as.character(name)
  m <- regmatches(x, regexec("^(.*?)(\\d+)", x, perl = TRUE))[[1]]
  if (length(m) < 3) {
    text <- tolower(x)
    num <- 0L
  } else {
    text <- tolower(m[2])
    num <- suppressWarnings(as.integer(m[3]))
    if (is.na(num)) num <- 0L
  }
  sprintf("%s%010d", text, num)
}

cops_rack_text <- function(x, default = "") {
  if (is.null(x) || length(x) == 0 || is.na(x[1])) return(default)
  out <- trimws(as.character(x[1]))
  if (!nzchar(out) || toupper(out) == "NA") default else out
}

# Canonical inventory CSV schema: physical placement + hardware type +
# desired profile + BMC facts.  Identity columns (cluster and ssh_host)
# ssh_host) are derived live from the agent registry — the agent is the
# source of truth; profile is filled from the agent when the file leaves
# it blank and name-based classification covers non-agented rows.
COPS_INVENTORY_HEADER <- "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check"
COPS_INVENTORY_FILE_COLUMNS <- unlist(strsplit(COPS_INVENTORY_HEADER, ","))
COPS_INVENTORY_DERIVED <- c("cluster", "ssh_host")
COPS_INVENTORY_COLUMNS <- c(COPS_INVENTORY_FILE_COLUMNS,
                            COPS_INVENTORY_DERIVED)
#' Live agent linkage carried alongside the derived columns (never written
#' to the CSV — `cops_inventory_write` subsets to FILE_COLUMNS only).
COPS_INVENTORY_AGENT_COLS <- c("agent_id", "agent_asset_id", "agent_state")
# Display order matches the inventory table's body-cell order exactly.
# Reduced format: secondary fields fold into their primary cell (type under
# the asset name, RU/height into location, all three routes stacked, BMC
# user/check under the BMC address) so the table stays compact.
#' Profile -> rack kind.  `profile` is the single classification column —
#' it covers both agent roles and device roles (network, pdu, rack_pdu,
#' infrastructure) so every asset kind has a profile.
COPS_PROFILE_KIND <- c(cpu = "server", compute = "server", gpu = "server",
                       smp = "server", `vm-guest` = "server",
                       hypervisor = "server", generic = "server",
                       auto = "server", headnode = "headnode",
                       `cluster-head` = "headnode", `cluster-login` = "headnode",
                       management = "headnode", dtn = "headnode",
                       controller = "headnode", login = "headnode",
                       storage = "storage", rds = "storage",
                       network = "switch", switch = "switch",
                       pdu = "pdu", rack_pdu = "rack_pdu",
                       oob = "infrastructure", infrastructure = "infrastructure")

#' Legacy `type` column -> profile, used when a file still carries type and
#' the profile cell is blank (one-time migration fill).
COPS_TYPE_PROFILE <- c(cpu = "cpu", compute = "cpu", gpu = "gpu", smp = "smp",
                       storage = "storage", rds = "storage",
                       headnode = "management", switch = "network",
                       pdu = "pdu", rack_pdu = "rack_pdu",
                       infrastructure = "infrastructure", server = "cpu")

COPS_INVENTORY_DISPLAY <- c("HOSTNAME", "RACK", "RU", "HEIGHT",
                            "PROFILE", "BMC IP", "BMC USER", "BMC Check")

#' An agent counts as live for inventory writes only while it is not
#' offline — mirrors cops_agent_status_label's 3600s cutoff and never
#' treats enrollment-pending/revoked records as live.  Offline agents are
#' ignored entirely for CSV sync (display still shows their last data).
cops_inventory_agent_live <- function(a) {
  status <- tolower(cops_registry_str(a$status) %||% "")
  if (status %in% c("enrollment_pending", "inventory_only", "slurm_only",
                    "revoked", "offline")) {
    return(FALSE)
  }
  last_seen <- suppressWarnings(as.POSIXct(cops_registry_str(a$last_seen),
                                           format = "%Y-%m-%dT%H:%M:%SZ",
                                           tz = "UTC"))
  is.na(last_seen) ||
    as.numeric(difftime(Sys.time(), last_seen, units = "secs")) <= 3600
}

cops_inventory_frame <- function(path) {
  if (!nzchar(path) || !cops_fs_exists(path)) {
    return(as.data.frame(setNames(replicate(length(COPS_INVENTORY_COLUMNS),
      character(0), simplify = FALSE), COPS_INVENTORY_COLUMNS), stringsAsFactors = FALSE))
  }
  frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                             colClasses = "character", check.names = FALSE),
                    error = function(e) NULL)
  if (is.null(frame)) return(NULL)
  if (!"hostname" %in% names(frame) && "device" %in% names(frame)) frame$hostname <- frame$device
  # Snapshot the file columns before derivation so agent-written values can
  # be detected and persisted back (first-time migration overwrite).
  before <- frame
  before[is.na(before)] <- ""
  # Keep a legacy `type` column out of the written schema but let the sync
  # use it to seed blank profile cells during the one-time migration.
  # (data.frame subsetting drops custom attributes — attach afterwards.)
  file_type <- if ("type" %in% names(before)) as.character(before$type) else NULL
  for (column in COPS_INVENTORY_FILE_COLUMNS)
    if (!column %in% names(before)) before[[column]] <- ""
  before <- before[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  attr(before, "file_type") <- file_type
  # Configured identity columns (cluster/slurm_name/ssh_host) are not part
  # of the canonical file schema — import them into the registry before the
  # canonical rewrite strips them, so configured facts survive as locked
  # provenance rather than being lost.
  extras <- setdiff(names(frame), c(COPS_INVENTORY_FILE_COLUMNS,
                                    "device", "type"))
  attr(before, "file_extras") <- extras
  if (length(extras) && exists("cops_identity_import_inventory",
                             mode = "function")) {
    tryCatch(cops_identity_import_inventory(frame), error = function(e) NULL)
  }
  frame <- cops_inventory_derive(frame)
  synced <- tryCatch(cops_inventory_agent_sync(before, frame, path),
                     error = function(e) FALSE)
  if (isTRUE(synced)) {
    # Self-registration may have appended rows — re-read so callers see the
    # new record in the same load that created it.
    frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                               colClasses = "character", check.names = FALSE),
                      error = function(e) NULL)
    if (is.null(frame)) return(NULL)
    frame <- cops_inventory_derive(frame)
  }
  for (column in c(COPS_INVENTORY_COLUMNS, COPS_INVENTORY_AGENT_COLS))
    if (!column %in% names(frame)) frame[[column]] <- ""
  frame[, c(COPS_INVENTORY_COLUMNS, COPS_INVENTORY_AGENT_COLS), drop = FALSE]
}

#' Fabric-name convention without depending on api_client.R load order:
#' comp254 -> compt254 (same transform as cops_slurm_name).
cops_inventory_fabric_name <- function(name) {
  name <- trimws(as.character(name %||% ""))
  if (!nzchar(name)) return("")
  if (exists("cops_slurm_name", mode = "function")) {
    out <- tryCatch(cops_slurm_name(name), error = function(e) "")
    if (nzchar(out)) return(out)
  }
  m <- regmatches(name, regexec("^([a-zA-Z]+)([0-9].*)$", name, perl = TRUE))[[1]]
  if (length(m) == 3 && !grepl("t$", m[2])) paste0(m[2], "t", m[3]) else name
}

#' Populate the derived/live columns of an inventory frame.  The file only
#' carries hostname/rack/ru/height/profile/bmc_*; this fills cluster and
#' ssh_host live and lets a registered agent override
#' profile and supply routes.  Only assets with a real agent_id count —
#' phantom enrollment-pending placeholders must not drive classification.
#' Rows with no agent keep the file type/profile, falling back to
#' name-based classification so switches, PDUs and rack infrastructure are
#' never mistaken for managed nodes.
cops_inventory_derive <- function(frame) {
  if (is.null(frame) || !nrow(frame)) return(frame)
  for (col in c(COPS_INVENTORY_DERIVED, "profile",
                "agent_id", "agent_asset_id", "agent_state")) {
    if (!col %in% names(frame)) frame[[col]] <- ""
  }
  frame[is.na(frame)] <- ""

  # Registry lookup keyed by every name a live agent claims.
  amap <- list()
  assets <- tryCatch(
    if (exists("cops_registry_db", mode = "function")) {
      con <- cops_registry_db()
      on.exit(cops_registry_close(con))
      cops_registry_init(con)
      cops_registry_list_assets(con = con)
    } else NULL, error = function(e) NULL)
  if (!is.null(assets) && nrow(assets)) {
    live <- !is.na(assets$agent_id) & nzchar(assets$agent_id %||% "")
    assets <- assets[live, , drop = FALSE]
  }
  if (!is.null(assets) && nrow(assets)) {
    for (i in seq_len(nrow(assets))) {
      a <- as.list(assets[i, , drop = FALSE])
      for (nm in unique(tolower(c(cops_registry_str(a$inventory_name),
                                cops_registry_str(a$os_hostname),
                                cops_registry_str(a$slurm_name),
                                cops_registry_str(a$fqdn))))) {
        if (!is.na(nm) && nzchar(nm)) amap[[nm]] <- a
      }
    }
  }

  # Cells the agent actually wrote — only these may persist back to the
  # CSV (name-heuristic fills must not silently land in the source file).
  # Flags are set only for LIVE agents: offline nodes are ignored for
  # inventory writes entirely.
  agent_set <- list(profile = rep(FALSE, nrow(frame)),
                    hostname = rep(FALSE, nrow(frame)))
  matched_assets <- character(0)
  for (i in seq_len(nrow(frame))) {
    hn <- tolower(trimws(frame$hostname[i]))
    a <- amap[[hn]]
    if (!is.null(a)) {
      live <- cops_inventory_agent_live(a)
      matched_assets <- unique(c(matched_assets,
                                 cops_registry_str(a$asset_id)))
      frame$agent_id[i]       <- cops_registry_str(a$agent_id)
      frame$agent_asset_id[i] <- cops_registry_str(a$asset_id)
      frame$agent_state[i]    <-
        if (exists("cops_agent_status_label", mode = "function")) {
          tryCatch(cops_agent_status_label(a), error = function(e)
            cops_registry_str(a$status))
        } else cops_registry_str(a$status)
      # The inventory hostname must match the agent's own hostname — a row
      # matched only via an alias (Slurm/fabric name) is normalized.
      os_hn <- cops_registry_str(a$os_hostname)
      if (is.na(os_hn) || !nzchar(os_hn))
        os_hn <- cops_registry_str(a$inventory_name)
      if (live && !is.na(os_hn) && nzchar(os_hn) &&
          !identical(tolower(os_hn), hn)) {
        frame$hostname[i] <- os_hn
        agent_set$hostname[i] <- TRUE
      }
      # Agent is the source of truth: profile, cluster and routes silently
      # overwrite whatever the file carried.  `compute` normalizes to `cpu`
      # — the operator-facing role name.
      prof <- tolower(cops_registry_str(a$profile) %||% "")
      if (identical(prof, "compute")) prof <- "cpu"
      if (!is.na(prof) && nzchar(prof) && prof != "generic") {
        frame$profile[i] <- prof
        if (live) agent_set$profile[i] <- TRUE
      }
      cl <- cops_registry_str(a$cluster)
      if (!is.na(cl) && nzchar(cl)) frame$cluster[i] <- cl
      route <- cops_registry_str(a$slurm_name)
      if (is.na(route) || !nzchar(route)) route <- cops_registry_str(a$os_hostname)
      if (!is.na(route) && nzchar(route)) frame$ssh_host[i] <- route
    }
    # `profile` is the single classification field.  A legacy file's `type`
    # column can still seed a blank profile (one-time migration fill);
    # a hostname-derived kind is the last resort.
    legacy_type <- if ("type" %in% names(frame))
      tolower(trimws(frame$type[i])) else ""
    if (is.na(legacy_type)) legacy_type <- ""
    if (!nzchar(trimws(frame$profile[i]))) {
      frame$profile[i] <- if (nzchar(legacy_type) &&
                              legacy_type %in% names(COPS_TYPE_PROFILE)) {
        COPS_TYPE_PROFILE[[legacy_type]]
      } else {
        kind <- cops_kind_from_profile("", hn)
        if (kind %in% names(COPS_TYPE_PROFILE))
          COPS_TYPE_PROFILE[[kind]] else "cpu"
      }
    }
    if (identical(tolower(trimws(frame$profile[i])), "compute"))
      frame$profile[i] <- "cpu"
    # No agent route: fall back to the fabric-name convention
    # (comp254 -> compt254) so the SSH/console alias keeps resolving
    # pre-enrollment.
    fabric <- cops_inventory_fabric_name(frame$hostname[i])
    if (!nzchar(fabric)) fabric <- frame$hostname[i]
    if (!nzchar(trimws(frame$ssh_host[i])))
      frame$ssh_host[i] <- fabric
  }
  attr(frame, "agent_set") <- agent_set
  # `type` is fully removed — `profile` is the single classification field.
  frame$type <- NULL
  # Live agents that matched no inventory row — candidates for automatic
  # registration (a new record with basic node info) by the sync step.
  unmatched <- list()
  if (!is.null(assets) && nrow(assets)) {
    for (i in seq_len(nrow(assets))) {
      aid <- cops_registry_str(assets$asset_id[i])
      a <- as.list(assets[i, , drop = FALSE])
      if (!is.na(aid) && nzchar(aid) && !(aid %in% matched_assets) &&
          cops_inventory_agent_live(a)) {
        unmatched[[aid]] <- a
      }
    }
  }
  attr(frame, "agent_unmatched") <- unmatched
  frame
}

#' Persist agent-discovered inventory fields back to the CSV.
#'
#' First-time migration rule: when a live agent claims an inventory row, the
#' values it authoritatively reported (profile, hostname) overwrite the
#' on-disk record so racks.csv converges to current reality.  A live agent
#' whose names match no existing row self-registers: a new record carrying
#' its hostname and profile is appended (physical placement and BMC fields
#' stay blank for the operator to fill).  Physical placement
#' (rack/ru/height), hostname, and BMC fields of existing rows are
#' administrator-owned and never rewritten here.  Only rows the agent
#' actually set are patched; unrelated rows and non-agent heuristic fills
#' are preserved byte-for-byte.  The write is atomic (tmp + rename) and
#' no-ops when nothing changed.
cops_inventory_agent_sync <- function(before, after, path) {
  if (is.null(before) || is.null(after) ||
      !nzchar(path) || !cops_fs_exists(path)) {
    return(invisible(FALSE))
  }
  changed <- FALSE

  # One-time schema migration fills: `compute` normalizes to `cpu`, and a
  # legacy `type` column (kept on `before` as an attribute) seeds blank
  # profile cells before the column is dropped on write.
  is_compute <- tolower(before$profile) == "compute"
  if (any(is_compute)) {
    before$profile[is_compute] <- "cpu"
    changed <- TRUE
  }
  file_type <- attr(before, "file_type")
  if (!is.null(file_type)) {
    fill <- !nzchar(trimws(before$profile)) &
      tolower(trimws(file_type)) %in% names(COPS_TYPE_PROFILE)
    if (any(fill)) {
      before$profile[fill] <-
        unname(COPS_TYPE_PROFILE[tolower(trimws(file_type[fill]))])
    }
    # A legacy schema on disk is itself a change: rewrite canonically so
    # `type` never survives in the file even when nothing else changed.
    changed <- TRUE
  }
  # Non-canonical extra columns (legacy cluster/slurm_name/high_bw/low_bw)
  # are stripped on the same rewrite; their configured values were already
  # imported into the identity registry by cops_inventory_frame.
  if (length(attr(before, "file_extras"))) changed <- TRUE

  agent_set <- attr(after, "agent_set")
  if (!is.null(agent_set)) for (col in names(agent_set)) {
    idx <- which(agent_set[[col]] &
                 !is.na(after[[col]]) &
                 before[[col]] != after[[col]])
    if (length(idx)) {
      before[[col]][idx] <- after[[col]][idx]
      changed <- TRUE
    }
  }

  # Self-registration: an enrolled agent that matched no row gets an
  # initial record with basic node info.
  unmatched <- attr(after, "agent_unmatched") %||% list()
  existing <- tolower(trimws(as.character(before$hostname %||% character(0))))
  existing[is.na(existing)] <- ""
  for (a in unmatched) {
    # The record hostname is the agent's own hostname — not an alias.
    hostname <- cops_or_dash(a$os_hostname, "")
    if (!nzchar(hostname)) hostname <- cops_or_dash(a$inventory_name, "")
    if (!nzchar(hostname)) hostname <- cops_or_dash(a$slurm_name, "")
    if (!nzchar(hostname)) hostname <- cops_or_dash(a$fqdn, "")
    hostname <- sub("\\..*$", "", hostname)
    if (!nzchar(hostname) || tolower(hostname) %in% existing) next
    prof <- tolower(cops_or_dash(a$profile, ""))
    if (identical(prof, "compute")) prof <- "cpu"
    row <- as.data.frame(
      stats::setNames(rep(list(""), length(COPS_INVENTORY_FILE_COLUMNS)),
                      COPS_INVENTORY_FILE_COLUMNS),
      stringsAsFactors = FALSE, check.names = FALSE)
    row$hostname <- hostname
    if (nzchar(prof) && prof != "generic") row$profile <- prof
    before <- rbind(before[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE], row)
    existing <- c(existing, tolower(hostname))
    changed <- TRUE
  }
  if (changed) cops_inventory_write(before, path)
  invisible(changed)
}

cops_inventory_write <- function(frame, path) {
  if (is.null(frame)) return(FALSE)
  frame <- as.data.frame(frame, stringsAsFactors = FALSE, check.names = FALSE)
  for (col in COPS_INVENTORY_FILE_COLUMNS) if (!(col %in% names(frame))) frame[[col]] <- ""
  frame <- frame[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  tmp <- tempfile(pattern = ".racks.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.csv(frame, tmp, row.names = FALSE, quote = FALSE, na = "")
  file.rename(tmp, path)
}

cops_inventory_match <- function(frame, node) {
  if (is.null(frame) || !nrow(frame) || is.null(node) || !nzchar(node)) return(logical(nrow(frame)))
  (frame$hostname == node) | (frame$ssh_host == node)
}

#' Derive the internal rack kind from the asset profile and hostname.
#' Accepts canonical profile names plus legacy display/type tokens.
cops_kind_from_profile <- function(profile, device) {
  dev <- tolower(trimws(as.character(device[1])))
  tp  <- tolower(trimws(as.character(profile[1])))
  if (is.na(dev)) dev <- ""
  if (is.na(tp))  tp  <- ""
  token <- gsub("[[:space:]_-]+", "", tp)
  if (token %in% c("rackpdu", "rackmountpdu", "rackmountedpdu",
                   "horizontalpdu", "verticalpdu"))
    return(if (token == "verticalpdu") "pdu" else "rack_pdu")
  if (tp == "infra") return("infrastructure")
  kind_names <- gsub("_", "", names(COPS_PROFILE_KIND))
  hit <- which(kind_names == token)[1]
  if (!is.na(hit)) {
    kind <- unname(COPS_PROFILE_KIND[[hit]])
    if (kind != "server") return(kind)
  }
  if (grepl("cable-management|ipkvm|(^|-)300d($|-)|(^|-)600e($|-)", dev))
    return("infrastructure")
  if (grepl("pdu", dev)) return("pdu")
  if (grepl("sw|switch|leaf|s3048|ibsw", dev)) return("switch")
  if (grepl("head|hpcmaster|markov0|master", dev)) return("headnode")
  if (grepl("storage|rds|isilon|netapp", dev)) return("storage")
  "server"
}

#' Load racks.csv from the local filesystem.
#'
#' Returns a list with:
#'   configured  - TRUE if the file was found and parsed
#'   path        - the file path
#'   racks       - named list of rack entries, each with $rack, $height,
#'                 $devices (sorted by RU descending), $units (RU -> device),
#'                 $server_count, $used_units, $free_units
#'   device_rack - named list: device_name -> list(rack, ru, height)
#'   issues      - character vector of problems
cops_load_local_racks <- function(path) {
  if (!nzchar(path) || !cops_fs_exists(path)) {
    return(list(configured = FALSE, path = path, racks = list(),
                device_rack = list(), issues = character(0)))
  }

  all_lines <- readLines(path, warn = FALSE)
  all_lines <- trimws(all_lines)
  kept <- nzchar(all_lines) & !startsWith(all_lines, "#")
  line_numbers <- which(kept)
  lines <- all_lines[kept]
  if (length(lines) < 2) {
    return(list(configured = FALSE, path = path, racks = list(),
                device_rack = list(), issues = "no data rows"))
  }

  # Parse CSV
  parsed <- tryCatch(
    read.csv(text = paste(lines, collapse = "\n"),
             stringsAsFactors = FALSE, strip.white = TRUE),
    error = function(e) NULL)
  if (!is.null(parsed) && length(line_numbers) > 1) {
    parsed$line_no <- line_numbers[-1]
  }
  if (is.null(parsed)) {
    return(list(configured = FALSE, path = path, racks = list(),
                device_rack = list(), issues = "malformed CSV"))
  }

  # Canonical files may use `hostname` instead of `device`.  Unify on `device`.
  if ("hostname" %in% names(parsed) && !("device" %in% names(parsed))) {
    parsed$device <- parsed$hostname
  }

  # `profile` is the single classification column.  `kind` is the internal
  # rack kind derived from it; `node_class` carries the profile value for
  # downstream node records.  A legacy `type` column, if still present in
  # the file, seeds a blank profile first.
  if (!"profile" %in% names(parsed)) parsed$profile <- ""
  if ("type" %in% names(parsed)) {
    blank <- !nzchar(trimws(parsed$profile))
    lt <- tolower(trimws(as.character(parsed$type)))
    fill <- blank & lt %in% names(COPS_TYPE_PROFILE)
    parsed$profile[fill] <- unname(COPS_TYPE_PROFILE[lt[fill]])
    parsed$type <- NULL
  }
  if (!("kind" %in% names(parsed))) {
    parsed$kind <- apply(parsed[, c("profile", "device")], 1,
                         function(x) cops_kind_from_profile(x[1], x[2]))
  }
  if (!("node_class" %in% names(parsed))) {
    parsed$node_class <- tolower(trimws(parsed$profile))
  }

  required <- c("rack", "ru", "device", "kind")
  missing_cols <- setdiff(required, names(parsed))
  if (length(missing_cols) > 0) {
    return(list(configured = FALSE, path = path, racks = list(),
                device_rack = list(),
                issues = paste0("missing columns: ",
                                paste(missing_cols, collapse = ", "))))
  }

  # Add height column if missing
  if (!"height" %in% names(parsed)) parsed$height <- 1
  if (!"ru" %in% names(parsed)) parsed$ru <- NA
  parsed$height <- suppressWarnings(as.integer(parsed$height))
  parsed$ru <- suppressWarnings(as.integer(parsed$ru))
  parsed$height[is.na(parsed$height) | parsed$height < 1] <- 1

  # Add cluster and node_class columns if missing (optional)
  if (!"cluster" %in% names(parsed)) parsed$cluster <- ""
  if (!"node_class" %in% names(parsed)) parsed$node_class <- ""

  # Stable sort so rendering is correct regardless of bulk CSV line order.
  # Top-of-rack (largest RU) first, then downward.
  if (nrow(parsed) > 0) {
    ord <- order(parsed$rack, -parsed$ru, na.last = TRUE)
    parsed <- parsed[ord, , drop = FALSE]
    row.names(parsed) <- NULL
  }

  racks <- list()
  device_rack <- list()
  issues <- character(0)
  occupancy <- list()  # rack -> RU -> device (for overlap detection)
  seen_servers <- character(0)
  seen_keys <- character(0)  # dedup: rack|ru|device

  for (i in seq_len(nrow(parsed))) {
    rack <- cops_rack_text(parsed$rack[i])
    ru <- as.integer(parsed$ru[i])
    device <- cops_rack_text(parsed$device[i])
    kind <- tolower(cops_rack_text(parsed$kind[i], "unknown"))
    height <- as.integer(parsed$height[i])
    if (is.na(height) || height < 1) height <- 1
    line_no <- if (is.null(parsed$line_no)) i else as.integer(parsed$line_no[i])

    # Rows without a rack/RU are unplaced inventory (self-registered agents,
    # not-yet-racked records) — not layout errors.  They render under the
    # unracked list instead of invalidating the whole view.
    if (!nzchar(rack) || is.na(ru) || ru < 1) next

    # Reject duplicate entries (same rack+RU+device) so bulk edits fail closed.
    key <- paste(rack, ru, device, sep = "|")
    if (key %in% seen_keys) {
      issues <- c(issues, sprintf("line %d: duplicate entry for '%s' at %s U%d", line_no, device, rack, ru))
      next
    }
    seen_keys <- c(seen_keys, key)

    # Register the rack even if the row is a placeholder (kind=empty or
    # no device name) so newly added empty racks appear in the UI.
    if (kind == "empty" || !nzchar(device)) {
      if (is.null(racks[[rack]])) {
        racks[[rack]] <- list(rack = rack, height = RACK_DEFAULT_HEIGHT,
                              devices = list(), units = list())
      }
      next
    }
    if (!nzchar(device)) {
      issues <- c(issues, sprintf("line %d: empty device name at %s U%d", line_no, rack, ru))
      next
    }
    if (!(kind %in% RACK_KINDS)) {
      issues <- c(issues, sprintf("line %d: unknown kind '%s' for '%s'", line_no, kind, device))
      next
    }

    is_server <- kind %in% c("server", "headnode", "storage")
    is_zero_u <- identical(kind, "pdu")

    # TYPE=PDU means a vertical zero-U asset. TYPE=RACK_PDU is deliberately a
    # distinct kind: it consumes its configured height in the equipment
    # column and participates in the same overlap checks as other rack gear.
    # A vertical PDU's legacy RU remains only an ordering hint for bay mapping.
    occ <- occupancy[[rack]]
    overlap <- FALSE
    if (!is_zero_u && !is.null(occ)) {
      for (offset in 0:(height - 1)) {
        existing <- occ[[as.character(ru - offset)]]
        if (!is.null(existing)) {
          issues <- c(issues, sprintf(
            "line %d: '%s' at %s U%d (height %d) overlaps with '%s' at U%d",
            line_no, device, rack, ru, height, existing$device, existing$ru))
          overlap <- TRUE
          break
        }
      }
    }
    if (overlap) next

    dev <- list(device = device, ru = ru, height = height,
                kind = kind, is_server = is_server,
                cluster = cops_rack_text(parsed$cluster[i]),
                node_class = tolower(cops_rack_text(parsed$node_class[i])))

    if (is.null(racks[[rack]])) {
      racks[[rack]] <- list(rack = rack, height = RACK_DEFAULT_HEIGHT,
                            devices = list(), units = list())
    }
    racks[[rack]]$devices <- c(racks[[rack]]$devices, list(dev))
    if (!is_zero_u) {
      for (offset in 0:(height - 1)) {
        unit <- ru - offset
        racks[[rack]]$units[[as.character(unit)]] <- dev
        if (is.null(occupancy[[rack]])) occupancy[[rack]] <- list()
        occupancy[[rack]][[as.character(unit)]] <- dev
      }
    }

    # All racked devices are editable, not just servers.
    if (!(device %in% seen_servers)) {
      seen_servers <- c(seen_servers, device)
      device_rack[[device]] <- list(
        rack = rack, ru = ru, height = height,
        cluster = cops_rack_text(parsed$cluster[i]),
        node_class = tolower(cops_rack_text(parsed$node_class[i])))
    }
  }

  # If any format/overlap issue was found, do not expose the layout;
  # the operator must fix the CSV before the rack view updates.
  if (length(issues) > 0) {
    return(list(configured = FALSE, path = path, racks = list(),
                device_rack = list(), issues = issues))
  }

  # Sort devices by RU descending and compute counts
  for (rack_name in names(racks)) {
    entry <- racks[[rack_name]]
    devices <- entry$devices
    if (length(devices) > 0) {
      devices <- devices[order(-sapply(devices, function(d) d$ru))]
    }
    entry$devices <- devices
    entry$server_count <- if (length(devices) > 0) sum(sapply(devices, function(d) d$is_server)) else 0L
    entry$used_units <- length(entry$units)
    entry$free_units <- max(0, entry$height - entry$used_units)
    racks[[rack_name]] <- entry
  }

  # Sort racks by the numeric value in their names, low to high.
  if (length(racks) > 0) {
    ord <- order(sapply(racks, function(r) cops_rack_sort_key(r$rack)))
    racks <- racks[ord]
  }

  list(configured = length(racks) > 0, path = path,
       racks = racks, device_rack = device_rack, issues = issues)
}

#' Build rack slots (top-to-bottom) from a local rack entry.
#'
#' Mirrors Python's build_rack_view: every RU is represented, multi-RU devices
#' are marked so the frontend draws one tall box.
cops_build_local_rack_slots <- function(rack_entry) {
  height <- rack_entry$height
  units <- rack_entry$units
  slots <- list()
  for (ru in seq(height, 1, by = -1)) {
    dev <- units[[as.character(ru)]]
    if (is.null(dev)) {
      slots[[length(slots) + 1]] <- list(
        ru = ru, kind = "empty", device = NULL,
        is_server = FALSE, is_origin = TRUE, height = 1,
        cluster = NULL, node_class = NULL)
    } else {
      slots[[length(slots) + 1]] <- list(
        ru = ru, kind = dev$kind, device = dev$device,
        is_server = dev$is_server, height = dev$height,
        is_origin = ru == dev$ru,
        cluster = dev$cluster, node_class = dev$node_class)
    }
  }
  slots
}

#' Merge local rack layout into the backend's cluster snapshot.
#'
#' This adds/overwrites:
#'   data$racks      - rack objects with slots, ready for cops_render_rack
#'   data$unracked   - node names not in the rack layout
#'   data$meta$layout_configured, layout_path
#'   node$location   - for each racked node
cops_merge_local_racks <- function(data, local_layout) {
  if (!local_layout$configured) return(data)

  # Rack CSVs are maintained with legacy names (node01) while snapshot keys
  # are Slurm names (nodet01).  Build the reverse map once so both rack
  # lookups and the unracked calculation agree on identity.
  slurm_to_legacy <- list()
  for (node_name in names(data$nodes)) {
    legacy <- cops_legacy_name(node_name)
    if (!identical(legacy, node_name)) slurm_to_legacy[[node_name]] <- legacy
  }

  # Build rack view objects with slots
  rack_views <- list()
  pdu_config <- cops_load_rack_pdu_config()
  for (rack_name in names(local_layout$racks)) {
    entry <- local_layout$racks[[rack_name]]
    slots <- cops_build_local_rack_slots(entry)
    pdu_slots <- cops_rack_pdu_slots(rack_name, entry$devices, pdu_config)

    # Compute rack power from node data
    power_w <- 0
    power_known <- 0
    power_missing <- 0
    for (slot in slots) {
      # A multi-U device occupies one slot record per RU. Only its origin is a
      # physical server, otherwise rack totals multiply its draw by height.
      if (slot$is_server && isTRUE(slot$is_origin) && !is.null(slot$device)) {
        resolved <- cops_resolve_node(slot$device, data$nodes)
        node <- if (!is.null(resolved)) data$nodes[[resolved]] else NULL
        if (!is.null(node)) {
          pw <- node$bmc$power_w
          # power_w may be a structured object {value, status} or a plain number
          if (is.list(pw)) pw <- pw$value
          if (!is.null(pw) && is.numeric(pw)) {
            power_w <- power_w + pw
            power_known <- power_known + 1
          } else {
            power_missing <- power_missing + 1
          }
        } else {
          power_missing <- power_missing + 1
        }
      }
    }

    rack_views[[rack_name]] <- list(
      rack = rack_name,
      height = entry$height,
      slots = slots,
      pdu_slots = pdu_slots,
      server_count = entry$server_count,
      free_units = entry$free_units,
      power_w = if (power_known > 0) power_w else NULL,
      power_servers_reporting = power_known,
      power_servers_missing = power_missing
    )
  }
  data$racks <- rack_views

  # Ensure rack views are always rendered in human-numeric order (KH01, KH02, ..., KH10).
  if (length(data$racks) > 0) {
    ord <- order(sapply(data$racks, function(r) cops_rack_sort_key(r$rack)))
    data$racks <- data$racks[ord]
  }

  # Add location and apply node_class override to each node
  for (node_name in names(data$nodes)) {
    # Try both Slurm name and legacy name in the rack layout
    loc <- local_layout$device_rack[[node_name]]
    if (is.null(loc)) {
      legacy <- slurm_to_legacy[[node_name]]
      if (!is.null(legacy)) loc <- local_layout$device_rack[[legacy]]
    }
    if (!is.null(loc)) {
      data$nodes[[node_name]]$location <- list(
        rack = loc$rack, rack_unit = loc$ru, height = loc$height)
      # Apply the inventory profile override if set
      if (!is.null(loc$node_class) && nzchar(loc$node_class)) {
        data$nodes[[node_name]]$profile <- loc$node_class
        data$nodes[[node_name]]$node_profile <- loc$node_class
        data$nodes[[node_name]]$profile_source <- "operator_override"
        if (loc$node_class == "gpu") data$nodes[[node_name]]$has_gpu <- TRUE
        if (loc$node_class == "cpu") data$nodes[[node_name]]$has_gpu <- FALSE
      }
      # Cluster priority: live polled Slurm cluster wins; the rack CSV
      # cluster is only a static fallback for nodes without live data.
      live_cluster <- data$nodes[[node_name]]$cluster
      has_live <- !is.null(live_cluster) && is.character(live_cluster) &&
                  length(live_cluster) > 0 && nzchar(live_cluster[1])
      if (!has_live && !is.null(loc$cluster) && nzchar(loc$cluster) &&
          loc$cluster != "unassigned") {
        data$nodes[[node_name]]$cluster <- loc$cluster
      }
    } else {
      data$nodes[[node_name]]$location <- list(rack = NULL, rack_unit = NULL)
    }
  }

  # Compute unracked list (Slurm nodes not in rack layout).
  # The layout is keyed by legacy names, so compare on the legacy form.
  racked <- names(local_layout$device_rack)
  data$unracked <- Filter(function(node_name) {
    legacy <- slurm_to_legacy[[node_name]]
    if (is.null(legacy)) legacy <- node_name
    !(node_name %in% racked) && !(legacy %in% racked)
  }, names(data$nodes))

  # Update meta
  data$meta$layout_configured <- TRUE
  data$meta$layout_path <- local_layout$path

  # Remove backend rack-file issues since we handle racks locally
  issues <- if (is.null(data$issues)) list() else data$issues
  data$issues <- Filter(function(i) {
    !grepl("rack layout file not found", i, ignore.case = TRUE)
  }, issues)

  data
}

#' Data rows of a rack CSV, excluding the header.
#'
#' Callers used to iterate `for (ln in (header + 1):length(lines))`.  When the
#' file holds only a header — the documented fresh-install state — that
#' expression is `2:1`, which in R counts DOWN and yields `c(2, 1)`.  The body
#' then read `lines[2]` (NA) and `lines[1]` (the header), so every rewrite of a
#' header-only file either crashed with "missing value where TRUE/FALSE needed"
#' or silently appended an NA row plus a duplicate header.  Repeated edits are
#' what grew racks.csv to thousands of duplicated lines.
#'
#' Returns a character vector of data rows, empty when there are none, so
#' callers can iterate over values instead of computing index ranges.
cops_csv_data_rows <- function(lines, header) {
  if (length(lines) <= header) return(character(0))
  lines[(header + 1):length(lines)]
}
