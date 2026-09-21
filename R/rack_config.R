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
#' `agent_profile` exposes the agent's RUNTIME role so it stays visible
#' without ever colliding with the file's physical `profile` column.
COPS_INVENTORY_AGENT_COLS <- c("agent_id", "agent_asset_id", "agent_state",
                               "agent_profile")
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

#' Agent runtime roles that describe a physical machine kind and may
#' therefore update the file's physical `profile` cell.  Runtime-only
#' fabric roles (`oob`, and the device aliases that resolve onto it) are
#' agent deployment roles, not a rack class — they surface on
#' `agent_profile` only and can never overwrite physical placement.
COPS_RUNTIME_PHYSICAL <- names(COPS_PROFILE_KIND)[
  unname(COPS_PROFILE_KIND) %in% c("server", "headnode", "storage")]

#' Physical inventory profile -> SNMP device class.  A PDU is a PDU even
#' when no SNMP row exists yet — classification follows the physical
#' profile, never the presence (or absence) of a node-snapshot entry.
COPS_INFRA_CLASS_MAP <- c(
  pdu = "pdu", rack_pdu = "pdu", network = "switch", switch = "switch",
  router = "router", fabric = "fabric", ups = "ups",
  environmental = "environmental", env = "environmental",
  cooling = "cooling", rack_sensor = "rack_sensor",
  infrastructure = "other_snmp", oob = "other_snmp",
  other_snmp = "other_snmp")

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

#' Read an inventory CSV into a display frame.
#'
#' `mutate = FALSE` (the default) is a PURE READ: no registry imports, no
#' reconciliation — safe for UI/validation paths.  `mutate = TRUE` runs the
#' registry maintenance pass (extras import, reconcile); the refresh cycle
#' calls it via `cops_inventory_maintenance()` so registry side effects
#' happen exactly once per collection, not on every page render.
#'
#' racks.csv itself is NEVER written here.  It is version-controlled
#' desired state; the only writers are explicit administrator actions
#' (commission/edit/retire in the UI) and bin/cops-inventory-migrate.
cops_inventory_frame <- function(path, mutate = FALSE) {
  if (!nzchar(path) || !cops_fs_exists(path)) {
    return(as.data.frame(setNames(replicate(length(COPS_INVENTORY_COLUMNS),
      character(0), simplify = FALSE), COPS_INVENTORY_COLUMNS), stringsAsFactors = FALSE))
  }
  frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                             colClasses = "character", check.names = FALSE),
                    error = function(e) NULL)
  if (is.null(frame)) return(NULL)
  if (!"hostname" %in% names(frame) && "device" %in% names(frame)) frame$hostname <- frame$device
  # Configured identity columns (cluster/slurm_name/ssh_host) are not part
  # of the canonical file schema — import them into the registry so
  # configured facts survive as locked provenance.
  extras <- setdiff(names(frame), c(COPS_INVENTORY_FILE_COLUMNS,
                                    "device", "type"))
  if (mutate && length(extras) &&
      exists("cops_identity_import_inventory", mode = "function")) {
    tryCatch(cops_identity_import_inventory(frame), error = function(e) NULL)
  }
  # racks.csv is the desired CURRENT inventory: reconcile it into the
  # registry (commission/placement/history/removal) during maintenance of
  # the canonical file.  Helper/export CSVs loaded by path are never
  # reconciled.
  canonical <- exists("COPS_RACKS_PATH") &&
    identical(normalizePath(path, mustWork = FALSE),
              normalizePath(COPS_RACKS_PATH, mustWork = FALSE))
  if (mutate && canonical &&
      exists("cops_inventory_reconcile", mode = "function")) {
    tryCatch(cops_inventory_reconcile(frame), error = function(e) NULL)
  }
  frame <- cops_inventory_derive(frame)
  for (column in c(COPS_INVENTORY_COLUMNS, COPS_INVENTORY_AGENT_COLS))
    if (!column %in% names(frame)) frame[[column]] <- ""
  frame[, c(COPS_INVENTORY_COLUMNS, COPS_INVENTORY_AGENT_COLS), drop = FALSE]
}

#' Inventory maintenance pass — registry-side upkeep (extras import,
#' reconcile) plus the identity reconciliation sweep: live agents are
#' re-matched against the current racks.csv on every cycle (changed-only
#' by default; a full pass whenever the file's content revision moved —
#' the "on rack.csv reload" trigger).  Automatic writes are restricted to
#' identity fields via cops_inventory_identity_commit; rack/ru/height are
#' never touched here.
cops_inventory_maintenance <- function(path = NULL) {
  if (is.null(path)) {
    path <- if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else ""
  }
  if (!nzchar(path)) return(invisible(FALSE))
  invisible(cops_inventory_frame(path, mutate = TRUE))
  if (exists("cops_reconcile_fleet", mode = "function")) {
    rev <- tryCatch(cops_inventory_revision(path), error = function(e) "")
    full <- !identical(rev,
                       .cops_reconcile_env$inventory_rev %||% "")
    tryCatch(cops_reconcile_fleet(path = path, changed_only = !full),
             error = function(e) NULL)
    .cops_reconcile_env$inventory_rev <- rev
  }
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
                COPS_INVENTORY_AGENT_COLS)) {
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
      # The agent's RUNTIME role is always exposed on `agent_profile`, but
      # only physical machine roles may overwrite the file's `profile`
      # cell — `oob`/fabric roles are deployment roles, not a rack class,
      # and must never turn a row into RU-consuming "infrastructure".
      # `compute` normalizes to `cpu` — the operator-facing role name.
      prof <- tolower(cops_registry_str(a$profile) %||% "")
      if (!is.na(prof) && nzchar(prof)) frame$agent_profile[i] <- prof
      if (identical(prof, "compute")) prof <- "cpu"
      if (!is.na(prof) && nzchar(prof) && prof != "generic" &&
          prof %in% COPS_RUNTIME_PHYSICAL) {
        frame$profile[i] <- prof
        if (live) agent_set$profile[i] <- TRUE
      }
      cl <- cops_registry_str(a$cluster)
      if (!is.na(cl) && nzchar(cl)) frame$cluster[i] <- cl
      # ssh_host is a VERIFIED SSH route only — populated by the SSH
      # reachability check at enrollment/refresh, never derived from
      # slurm_name/os_hostname.
      route <- cops_registry_str(a$ssh_host)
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
    # No fabricated SSH name: ssh_host is a verified route populated by
    # the registry (agent enrollment / reachability check), never a
    # naming-convention guess.
  }
  attr(frame, "agent_set") <- agent_set
  # `type` is fully removed — `profile` is the single classification field.
  frame$type <- NULL
  # Agents matching no row stay UNPLACED in the registry — the sync step
  # never appends them to racks.csv (operator commissions explicitly).
  frame
}

# cops_inventory_agent_sync() was REMOVED: agent-discovered facts no longer
# write back to racks.csv.  racks.csv is version-controlled desired state —
# observed profile/hostname/BMC facts live in the identity registry (asset
# fields + provenance) and surface in display frames via
# cops_inventory_derive().  An agent matching no row stays UNPLACED in the
# registry until an administrator commissions it explicitly.  Legacy schema
# migration (`type` columns, extras) is the explicit bin/cops-inventory-migrate
# operation, never a refresh side effect.

cops_inventory_write <- function(frame, path) {
  if (is.null(frame)) return(FALSE)
  frame <- as.data.frame(frame, stringsAsFactors = FALSE, check.names = FALSE)
  for (col in COPS_INVENTORY_FILE_COLUMNS) if (!(col %in% names(frame))) frame[[col]] <- ""
  frame <- frame[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  tmp <- tempfile(pattern = ".racks.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.csv(frame, tmp, row.names = FALSE, quote = FALSE, na = "")
  ok <- file.rename(tmp, path)
  # Keep the inventory_rows read model hot on writes — guarded because
  # read_models.R is not sourced in every collector context.
  if (ok && exists("cops_inventory_rows_refresh", mode = "function"))
    tryCatch(cops_inventory_rows_refresh(path), error = function(e) NULL)
  ok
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

#' Parse the `ru` cell for a row of the given rack kind — the single
#' placement parser shared by the loader, validators and the UI form.
#'
#' RU stays CHARACTER in racks.csv.  A `pdu` (zero-U vertical) row names
#' its bay explicitly: exactly `1.1`, `1.2`, `1.3` or `1.4`.  Every other
#' kind takes a plain positive integer rack unit.  No bay is ever
#' auto-assigned.
#'
#' A `pdu` row with a BLANK ru is not an error and never auto-assigns a
#' bay: it is an unverified placement — `ok=TRUE`, `bay=""`,
#' `status="PDU_BAY_REQUIRED"`.  The device still renders in its rack so
#' the operator can pick a bay explicitly.
#'
#' Returns list(ok, ru (integer|NA), bay (""|"1.N"), status, error).
cops_parse_placement <- function(ru, kind = "server") {
  kind <- tolower(cops_or_dash(kind, ""))
  raw <- trimws(cops_or_dash(ru, ""))
  if (identical(kind, "pdu")) {
    if (grepl("^1\\.[1-4]$", raw)) {
      return(list(ok = TRUE, ru = NA_integer_, bay = raw,
                  status = "PLACED", error = ""))
    }
    if (!nzchar(raw)) {
      return(list(ok = TRUE, ru = NA_integer_, bay = "",
                  status = "PDU_BAY_REQUIRED", error = ""))
    }
    return(list(ok = FALSE, ru = NA_integer_, bay = "",
                status = "INVALID", error = sprintf(
      "vertical PDU placement must be a bay 1.1-1.4 (got '%s')", raw)))
  }
  if (!nzchar(raw)) {
    return(list(ok = FALSE, ru = NA_integer_, bay = "",
                status = "INVALID", error = "RU is blank"))
  }
  if (!grepl("^[0-9]+$", raw)) {
    return(list(ok = FALSE, ru = NA_integer_, bay = "",
                status = "INVALID", error = sprintf(
      "RU must be a positive integer (got '%s')", raw)))
  }
  n <- suppressWarnings(as.integer(raw))
  if (is.na(n) || n < 1L) {
    return(list(ok = FALSE, ru = NA_integer_, bay = "",
                status = "INVALID", error = sprintf(
      "RU must be a positive integer (got '%s')", raw)))
  }
  list(ok = TRUE, ru = n, bay = "", status = "PLACED", error = "")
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
#'   issues      - character vector of problems (bad rows are QUARANTINED —
#'                 valid racks still render)
#'   bad_rows    - data.frame of quarantined rows (line_no, rack, ru,
#'                 device, reason)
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

  # Add height column if missing.  `ru` stays CHARACTER — `1.1`-`1.4` are
  # the four vertical zero-U PDU bays, parsed centrally by
  # cops_parse_placement(); height remains a plain integer.
  if (!"height" %in% names(parsed)) parsed$height <- 1
  if (!"ru" %in% names(parsed)) parsed$ru <- ""
  parsed$ru <- as.character(parsed$ru)
  parsed$ru[is.na(parsed$ru)] <- ""
  parsed$height <- suppressWarnings(as.integer(parsed$height))
  parsed$height[is.na(parsed$height) | parsed$height < 1] <- 1

  # Add cluster and node_class columns if missing (optional)
  if (!"cluster" %in% names(parsed)) parsed$cluster <- ""
  if (!"node_class" %in% names(parsed)) parsed$node_class <- ""

  # Stable sort so rendering is correct regardless of bulk CSV line order.
  # Top-of-rack (largest RU) first, then downward.  Bay notation sorts by
  # its integer part (the rail position marker).
  if (nrow(parsed) > 0) {
    ru_sort <- suppressWarnings(as.integer(sub("\\..*$", "", parsed$ru)))
    ord <- order(parsed$rack, -ru_sort, na.last = TRUE)
    parsed <- parsed[ord, , drop = FALSE]
    row.names(parsed) <- NULL
  }

  racks <- list()
  device_rack <- list()
  issues <- character(0)
  bad_rows <- list()      # quarantined rows (line_no/rack/ru/device/reason)
  occupancy <- list()     # rack -> RU -> device (for overlap detection)
  bay_occupancy <- list() # rack -> bay -> device (vertical PDU bays)
  seen_servers <- character(0)
  seen_keys <- character(0)  # dedup: rack|ru|device

  quarantine <- function(line_no, rack, ru, device, reason) {
    issues <<- c(issues, sprintf("line %d: %s", line_no, reason))
    bad_rows[[length(bad_rows) + 1L]] <<- list(
      line_no = line_no, rack = rack, ru = ru, device = device,
      reason = reason)
  }

  for (i in seq_len(nrow(parsed))) {
    rack <- cops_rack_text(parsed$rack[i])
    ru_raw <- cops_rack_text(parsed$ru[i])
    device <- cops_rack_text(parsed$device[i])
    kind <- tolower(cops_rack_text(parsed$kind[i], "unknown"))
    height <- as.integer(parsed$height[i])
    if (is.na(height) || height < 1) height <- 1
    line_no <- if (is.null(parsed$line_no)) i else as.integer(parsed$line_no[i])

    # Rows without a rack/RU are unplaced inventory (self-registered agents,
    # not-yet-racked records) — not layout errors.  They render under the
    # unracked list instead of invalidating the whole view.  A `pdu` row
    # with a rack but blank ru is NOT unplaced: it is an unverified bay
    # assignment (PDU_BAY_REQUIRED) and renders in the rack pending an
    # explicit operator choice.
    if (!nzchar(rack) || (!nzchar(ru_raw) && !identical(kind, "pdu"))) next

    # Reject duplicate entries (same rack+RU+device) — quarantined, the
    # rest of the layout still renders.
    key <- paste(rack, ru_raw, device, sep = "|")
    if (key %in% seen_keys) {
      quarantine(line_no, rack, ru_raw, device, sprintf(
        "duplicate entry for '%s' at %s %s", device, rack, ru_raw))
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
    if (!(kind %in% RACK_KINDS)) {
      quarantine(line_no, rack, ru_raw, device, sprintf(
        "unknown kind '%s' for '%s'", kind, device))
      next
    }

    is_server <- kind %in% c("server", "headnode", "storage")
    is_zero_u <- identical(kind, "pdu")

    # Central placement parse: integer RU for RU-consuming kinds,
    # explicit bay 1.1-1.4 for vertical PDUs.  Invalid placement is
    # quarantined — never a whole-layout failure.
    place <- cops_parse_placement(ru_raw, kind)
    if (!isTRUE(place$ok)) {
      quarantine(line_no, rack, ru_raw, device, sprintf(
        "'%s': %s", device, place$error))
      next
    }
    ru <- place$ru
    bay <- place$bay
    bay_required <- identical(place$status, "PDU_BAY_REQUIRED")

    # TYPE=PDU means a vertical zero-U asset bound to an explicit bay.
    # TYPE=RACK_PDU is deliberately a distinct kind: it consumes its
    # configured height in the equipment column and participates in the
    # same overlap checks as other rack gear.
    occ <- occupancy[[rack]]
    overlap <- FALSE
    if (!is_zero_u && !is.null(occ)) {
      for (offset in 0:(height - 1)) {
        existing <- occ[[as.character(ru - offset)]]
        if (!is.null(existing)) {
          quarantine(line_no, rack, ru_raw, device, sprintf(
            "'%s' at %s U%d (height %d) overlaps with '%s' at U%d",
            device, rack, ru, height, existing$device, existing$ru))
          overlap <- TRUE
          break
        }
      }
    }
    if (overlap) next

    # Duplicate vertical-PDU bay claims: NO claimant wins — every device
    # claiming a contested rack+bay is marked PDU_BAY_CONFLICT and the bay
    # gets no authoritative owner (post-pass below, since all rows must be
    # seen first).  An unverified PDU (bay="") never collides — it holds
    # no bay at all.

    dev <- list(device = device, ru = ru, height = height,
                kind = kind, is_server = is_server, bay = bay,
                placement_status = if (bay_required)
                  "PDU_BAY_REQUIRED" else "PLACED",
                cluster = cops_rack_text(parsed$cluster[i]),
                node_class = tolower(cops_rack_text(parsed$node_class[i])))

    if (is.null(racks[[rack]])) {
      racks[[rack]] <- list(rack = rack, height = RACK_DEFAULT_HEIGHT,
                            devices = list(), units = list(),
                            bay_conflicts = character(0))
    }
    racks[[rack]]$devices <- c(racks[[rack]]$devices, list(dev))
    if (is_zero_u) {
      if (nzchar(bay)) {
        if (is.null(bay_occupancy[[rack]])) bay_occupancy[[rack]] <- list()
        bay_occupancy[[rack]][[bay]] <- c(bay_occupancy[[rack]][[bay]],
                                         device)
      }
    } else {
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
        rack = rack, ru = ru, bay = bay, height = height,
        placement_status = dev$placement_status,
        cluster = cops_rack_text(parsed$cluster[i]),
        node_class = tolower(cops_rack_text(parsed$node_class[i])))
    }
  }

  # Resolve contested PDU bays: when two or more PDUs claim the same
  # rack+bay, EVERY claimant is marked PDU_BAY_CONFLICT and the bay has no
  # authoritative owner.  The rack still renders; only the contested PDUs
  # are flagged — unrelated devices are untouched.
  for (rack_name in names(bay_occupancy)) {
    claims <- bay_occupancy[[rack_name]]
    for (bay_id in names(claims)) {
      claimants <- unique(claims[[bay_id]])
      if (length(claimants) < 2L) next
      entry <- racks[[rack_name]]
      if (is.null(entry)) next
      entry$bay_conflicts <- unique(c(
        entry$bay_conflicts %||% character(0), bay_id))
      for (j in seq_along(entry$devices)) {
        d <- entry$devices[[j]]
        if (d$device %in% claimants && identical(d$bay, bay_id)) {
          d$placement_status <- "PDU_BAY_CONFLICT"
          entry$devices[[j]] <- d
          if (!is.null(device_rack[[d$device]]))
            device_rack[[d$device]]$placement_status <- "PDU_BAY_CONFLICT"
        }
      }
      racks[[rack_name]] <- entry
      issues <- c(issues, sprintf(
        "rack %s PDU bay %s claimed by %d devices: %s",
        rack_name, bay_id, length(claimants),
        paste(claimants, collapse = ", ")))
    }
  }

  # Sort devices by RU descending (zero-U bay devices sort last) and
  # compute counts.
  for (rack_name in names(racks)) {
    entry <- racks[[rack_name]]
    devices <- entry$devices
    if (length(devices) > 0) {
      devices <- devices[order(-vapply(devices, function(d)
        cops_safe_num(d$ru, 0), numeric(1)))]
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

  bad_df <- if (length(bad_rows)) {
    data.frame(
      line_no = vapply(bad_rows, function(r) r$line_no, integer(1)),
      rack = vapply(bad_rows, function(r) r$rack, character(1)),
      ru = vapply(bad_rows, function(r) r$ru, character(1)),
      device = vapply(bad_rows, function(r) r$device, character(1)),
      reason = vapply(bad_rows, function(r) r$reason, character(1)),
      stringsAsFactors = FALSE)
  } else {
    data.frame(line_no = integer(0), rack = character(0),
               ru = character(0), device = character(0),
               reason = character(0), stringsAsFactors = FALSE)
  }

  # Bad rows are quarantined — valid racks still render; `issues` reports
  # every quarantined row so the operator sees exactly what was dropped.
  list(configured = length(racks) > 0, path = path,
       racks = racks, device_rack = device_rack, issues = issues,
       bad_rows = bad_df)
}

#' Read-only report of every vertical PDU (kind=pdu) in a racks.csv.
#'
#' Placement is never inferred: a PDU whose `ru` is not an explicit bay
#' (1.1-1.4) is reported PDU_BAY_REQUIRED — the operator must physically
#' confirm the bay and set it.  Returns a data.frame (device, rack, ru,
#' bay, placement_status) — the function performs NO writes.
cops_pdu_bay_report <- function(path) {
  layout <- cops_load_local_racks(path)
  rows <- list()
  for (rack_name in names(layout$racks)) {
    for (dev in layout$racks[[rack_name]]$devices %||% list()) {
      if (!identical(cops_or_dash(dev$kind, ""), "pdu")) next
      rows[[length(rows) + 1L]] <- list(
        device = cops_or_dash(dev$device, ""),
        rack = rack_name,
        bay = cops_or_dash(dev$bay, ""),
        placement_status = cops_or_dash(dev$placement_status, "PLACED"))
    }
  }
  if (!length(rows)) {
    return(list(configured = isTRUE(layout$configured), path = path,
                pdus = data.frame(
                  device = character(0), rack = character(0),
                  bay = character(0), placement_status = character(0),
                  stringsAsFactors = FALSE),
                bay_required = character(0), issues = layout$issues))
  }
  df <- data.frame(
    device = vapply(rows, function(r) r$device, character(1)),
    rack = vapply(rows, function(r) r$rack, character(1)),
    bay = vapply(rows, function(r) r$bay, character(1)),
    placement_status = vapply(rows, function(r) r$placement_status,
                              character(1)),
    stringsAsFactors = FALSE)
  list(configured = isTRUE(layout$configured), path = path, pdus = df,
       bay_required = df$device[df$placement_status == "PDU_BAY_REQUIRED"],
       issues = layout$issues)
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

#' Rack power aggregate over a rack's physical device list — the single
#' aggregation used by both the merged rack view and the rack API.
#'
#' `devices` holds ONE record per inventory row (the layout loader drops
#' quarantined/invalid placements before they reach the list), so a multi-U
#' device contributes exactly once — unlike per-RU slots there is no origin
#' bookkeeping here.  `resolve_key(nm, nodes)` maps a device name to its
#' snapshot KEY or NULL: the merge path passes cops_resolve_node(), the API
#' path passes its bulk index lookup — both already dedupe by key, so two
#' inventory rows that resolve to the same physical server contribute once
#' and count once in the denominator.
#'
#' Only finite, ok-status readings add watts (cops_power_draw_w); a missing
#' node, absent envelope, non-ok status, or NA/NaN/Inf value counts as
#' missing — never zero, and a bad reading can never poison the total.
#' Returns the exact fields the rack view/header consume.
cops_rack_power_aggregate <- function(devices, nodes, resolve_key) {
  # Doubles, not integers: the merged rack object has always carried
  # numeric (non-integer) counts and tests/UI read them through
  # as.integer()/cops_safe_num() — keep the published shape stable.
  total <- 0
  reporting <- 0
  missing <- 0
  seen <- new.env(parent = emptyenv())
  for (dev in devices %||% list()) {
    if (!isTRUE(dev$is_server)) next
    if (!nzchar(cops_or_dash(dev$device, ""))) next
    key <- resolve_key(dev$device, nodes)
    if (!is.null(key)) {
      if (!is.null(seen[[key]])) next   # one physical server, one contribution
      seen[[key]] <- TRUE
    }
    pw <- cops_power_draw_w(if (is.null(key)) NULL else nodes[[key]])
    if (is.finite(pw)) {
      total <- total + pw
      reporting <- reporting + 1
    } else {
      missing <- missing + 1
    }
  }
  list(power_w = if (reporting > 0) total else NULL,
       power_servers_reporting = reporting,
       power_servers_missing = missing)
}

#' Diagnostic power-contributor trace — one record per physical server
#' inventory row, plus one per power-reporting snapshot node that no rack
#' device claims.  Used by tests and headless audits to reconcile the rack
#' KPI ("N / M servers reporting") against per-rack aggregates and to name
#' exactly which identity step drops a reading.
#'
#' Records carry: node_key (snapshot key or ""), asset_id, hostname (the
#' inventory device name or the snapshot key for unclaimed nodes),
#' os_hostname, inventory_name, slurm_name, fqdn, bmc_ip, rack, ru,
#' power_w, power_status (the envelope's own status via
#' cops_power_draw_status), resolved_as (which canonical name form
#' matched), and resolution_status:
#'   OK                  - device resolved; finite ok-status reading
#'   INVALID_POWER       - device resolved; reading absent/non-finite/non-ok
#'   ALIAS_NOT_RESOLVED  - inventory device maps to no snapshot node
#'   DUPLICATE_IDENTITY  - a later device row resolves to an already-claimed
#'                         snapshot key (one physical server, two rows)
#'   UNRACKED            - snapshot node reports power, no rack device claims
#'                         it (member of data$unracked, or unracked-equivalent)
#'   NO_INVENTORY_ROW    - unclaimed reporter when data$unracked is absent
#'   RACK_NOT_FOUND      - reporter claims a rack name absent from the layout
#' Sort order is deterministic: rack, then RU (desc), then hostname — the
#' same presentation order the rack view uses.
#'
#' Best-effort registry enrichment for the trace — resolves any alias form
#' to its asset row.  Guarded so headless test rigs that skip
#' identity_registry.R still emit the core columns.
cops_power_contributor_asset <- function(name) {
  if (!exists("cops_registry_alias_lookup", mode = "function") ||
      !exists("cops_registry_get_asset", mode = "function")) return(NULL)
  tryCatch({
    al <- cops_registry_alias_lookup(tolower(cops_registry_str(name) %||% ""))
    if (is.null(al)) return(NULL)
    cops_registry_get_asset(al$asset_id)
  }, error = function(e) NULL)
}

#' Which canonical name form produced a resolution.  "node_key" when the
#' inventory name is itself a snapshot key; otherwise the assets-table field
#' whose value equals the resolved key (inventory_name/os_hostname/
#' slurm_name/fqdn), "agent_route" for a route-only alias, or "alias" when
#' the registry is unavailable and only cops_resolve_node() knows.
cops_power_contributor_source <- function(device, key, asset) {
  if (is.null(key)) return("unresolved")
  if (identical(device, key)) return("node_key")
  if (is.list(asset)) {
    for (f in c("inventory_name", "os_hostname", "slurm_name", "fqdn")) {
      v <- cops_registry_str(asset[[f]] %||% "")
      if (!is.na(v) && nzchar(v) && identical(tolower(v), tolower(key)))
        return(f)
    }
    return("agent_route")
  }
  "alias"
}

cops_power_contributors <- function(data, local_layout) {
  nodes <- if (is.list(data) && is.list(data$nodes)) data$nodes else list()
  layout_racks <- names(local_layout$racks %||% list())
  claimed <- new.env(parent = emptyenv())
  rows <- list()
  add_row <- function(...) rows[[length(rows) + 1L]] <<- list(...)

  for (rack_name in layout_racks) {
    entry <- local_layout$racks[[rack_name]]
    for (dev in entry$devices %||% list()) {
      if (!isTRUE(dev$is_server)) next
      device <- cops_or_dash(dev$device, "")
      if (!nzchar(device)) next
      key <- cops_resolve_node(device, nodes)
      node <- if (!is.null(key)) nodes[[key]] else NULL
      pw <- cops_power_draw_w(node)
      res <- if (is.null(key)) "ALIAS_NOT_RESOLVED"
        else if (!is.null(claimed[[key]])) "DUPLICATE_IDENTITY"
        else if (is.finite(pw)) "OK"
        else "INVALID_POWER"
      if (!is.null(key) && is.null(claimed[[key]])) claimed[[key]] <- TRUE
      asset <- cops_power_contributor_asset(device)
      add_row(node_key = cops_or_dash(key, ""),
              asset_id = cops_or_dash(
                if (!is.null(asset)) asset$asset_id
                else if (!is.null(node)) node$asset_id else "", ""),
              hostname = device,
              os_hostname = cops_or_dash(asset$os_hostname %||%
                (if (!is.null(node)) node$os_hostname else ""), ""),
              inventory_name = cops_or_dash(asset$inventory_name, ""),
              slurm_name = cops_or_dash(asset$slurm_name %||%
                (if (!is.null(node)) node$slurm_name else ""), ""),
              fqdn = cops_or_dash(asset$fqdn %||%
                (if (!is.null(node)) node$fqdn else ""), ""),
              bmc_ip = cops_or_dash(
                if (!is.null(node)) node$bmc_ip %||% node$ipmi_ip else
                  dev$bmc_ip, ""),
              rack = rack_name,
              ru = cops_safe_num(dev$ru, NA_integer_),
              power_w = pw, power_status = cops_power_draw_status(node),
              resolved_as = cops_power_contributor_source(device, key, asset),
              resolution_status = res)
    }
  }

  # Reverse pass: reporting snapshot nodes no racked device claimed.  These
  # are intentionally absent from the LIVE RACK POWER total (racked assets
  # only) but must be visible — a reporter that resolves nowhere is the
  # signature of a rack-mapping or alias gap.
  unracked <- as.character(data$unracked %||% character(0))
  for (key in names(nodes)) {
    node <- nodes[[key]]
    pw <- cops_power_draw_w(node)
    if (!is.finite(pw) || !is.null(claimed[[key]])) next
    node_rack <- cops_or_dash(node$location$rack %||% node$rack, "")
    res <- if (nzchar(node_rack) && !node_rack %in% layout_racks)
      "RACK_NOT_FOUND"
    else if (length(unracked) && key %in% unracked) "UNRACKED"
    else "NO_INVENTORY_ROW"
    asset <- cops_power_contributor_asset(key)
    add_row(node_key = key,
            asset_id = cops_or_dash(
              if (!is.null(asset)) asset$asset_id else node$asset_id, ""),
            hostname = cops_or_dash(node$hostname, key),
            os_hostname = cops_or_dash(asset$os_hostname %||%
              node$os_hostname, ""),
            inventory_name = cops_or_dash(asset$inventory_name, ""),
            slurm_name = cops_or_dash(asset$slurm_name %||%
              node$slurm_name, ""),
            fqdn = cops_or_dash(asset$fqdn %||% node$fqdn, ""),
            bmc_ip = cops_or_dash(node$bmc_ip %||% node$ipmi_ip, ""),
            rack = node_rack, ru = cops_safe_num(
              node$location$rack_unit %||% node$ru, NA_integer_),
            power_w = pw, power_status = cops_power_draw_status(node),
            resolved_as = "node_key",
            resolution_status = res)
  }

  if (length(rows)) {
    ord <- order(vapply(rows, function(r) cops_or_dash(r$rack, "\xff"), ""),
                 vapply(rows, function(r) -cops_safe_num(r$ru, 0), 0),
                 vapply(rows, function(r) tolower(r$hostname), ""))
    rows[ord]
  } else rows
}

#' Render the contributor trace as the deterministic audit table from the
#' live-data mapping spec: one line per row, fixed columns, no secrets.
cops_power_contributors_table <- function(rows) {
  hdr <- sprintf("%-12s %-8s %-6s %-18s %-6s %s",
                 "node", "power_w", "rack", "resolved_as",
                 "status", "asset_id")
  sep <- paste(rep("-", 72), collapse = "")
  lines <- c(hdr, sep)
  for (r in rows) {
    lines <- c(lines, sprintf("%-12s %-8s %-6s %-18s %-6s %s",
        substr(cops_or_dash(r$hostname, "?"), 1, 12),
        if (is.finite(r$power_w)) as.character(round(r$power_w)) else "-",
        if (nzchar(cops_or_dash(r$rack, ""))) r$rack else "-",
        substr(cops_or_dash(r$resolved_as, "?"), 1, 18),
        cops_or_dash(r$resolution_status, "?"),
        cops_or_dash(r$asset_id, "-")))
  }
  paste(lines, collapse = "\n")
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

  # Snapshot keys and racks.csv hostnames are both canonical names; alias
  # resolution (registry) covers any divergence — no name transforms.

  # Build rack view objects with slots
  rack_views <- list()
  pdu_config <- cops_load_rack_pdu_config()
  for (rack_name in names(local_layout$racks)) {
    entry <- local_layout$racks[[rack_name]]
    slots <- cops_build_local_rack_slots(entry)
    pdu_slots <- cops_rack_pdu_slots(rack_name, entry$devices, pdu_config)

    # Rack draw = one finite ok-status reading per physical server.  The
    # device list holds one record per inventory row, so a multi-U device is
    # counted exactly once — the old per-RU slot walk relied on is_origin to
    # avoid multiplying by height.  Non-finite/NA readings (which survive in
    # all.rds even though JSON nulls them out) count as missing — the old
    # is.numeric() gate let them sum the rack total into NA, which is what
    # blanked the DRAW header (regression).
    power <- cops_rack_power_aggregate(entry$devices, data$nodes,
                                       cops_resolve_node)

    # Vertical PDUs whose bay is unverified hold no slot — the view names
    # them so the UI can prompt for an explicit 1.1-1.4 assignment.
    pdu_bay_required <- vapply(
      Filter(function(d) identical(cops_or_dash(d$kind, ""), "pdu") &&
               identical(cops_or_dash(d$placement_status, "PLACED"),
                         "PDU_BAY_REQUIRED"),
             entry$devices %||% list()),
      function(d) cops_or_dash(d$device, ""), "")

    # Contested bays: every claimant is PDU_BAY_CONFLICT — surface the
    # names so the UI can flag the bay as having no authoritative owner.
    pdu_bay_conflicts <- vapply(
      Filter(function(d) identical(cops_or_dash(d$kind, ""), "pdu") &&
               identical(cops_or_dash(d$placement_status, "PLACED"),
                         "PDU_BAY_CONFLICT"),
             entry$devices %||% list()),
      function(d) cops_or_dash(d$device, ""), "")

    rack_views[[rack_name]] <- list(
      rack = rack_name,
      height = entry$height,
      slots = slots,
      pdu_slots = pdu_slots,
      pdu_bay_required = pdu_bay_required[nzchar(pdu_bay_required)],
      pdu_bay_conflicts = pdu_bay_conflicts[nzchar(pdu_bay_conflicts)],
      server_count = entry$server_count,
      free_units = entry$free_units,
      power_w = power$power_w,
      power_servers_reporting = power$power_servers_reporting,
      power_servers_missing = power$power_servers_missing
    )
  }
  data$racks <- rack_views

  # Ensure rack views are always rendered in human-numeric order (KH01, KH02, ..., KH10).
  if (length(data$racks) > 0) {
    ord <- order(sapply(data$racks, function(r) cops_rack_sort_key(r$rack)))
    data$racks <- data$racks[ord]
  }

  # Add location and apply node_class override to each node.  device_rack
  # is keyed by the INVENTORY device name while node_name is the SNAPSHOT
  # key — the same name-form divergence the power aggregate absorbs through
  # cops_resolve_node.  Resolve every device once so location/unracked use
  # the identical identity mapping: an alias-mapped node must not show as
  # unracked while its draw already counts in the rack total.
  resolved_location <- new.env(parent = emptyenv())
  for (dev_name in names(local_layout$device_rack)) {
    key <- cops_resolve_node(dev_name, data$nodes)
    if (!is.null(key) && is.null(resolved_location[[key]]))
      resolved_location[[key]] <- local_layout$device_rack[[dev_name]]
  }
  for (node_name in names(data$nodes)) {
    loc <- resolved_location[[node_name]]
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

  # Compute unracked list (snapshot nodes with no rack placement).  Uses the
  # resolved map above, so a node claimed through a registry alias is racked
  # here exactly as it is in the power aggregate.
  data$unracked <- Filter(function(node_name)
    is.null(resolved_location[[node_name]]), names(data$nodes))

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
