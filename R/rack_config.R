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

# Rack slot geometry classes — the registry's COPS_RACK_KINDS vocabulary
# (server/head/storage/network/device/pdu/rack_pdu/empty/unknown), not a
# second classification: kind is always derived FROM a canonical profile.
RACK_KINDS <- COPS_RACK_KINDS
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

#' Vectorized rack-cell text normalizer — one trimws call per column
#' instead of per row (the racks.csv bulk path uses only this form).
cops_rack_text_vec <- function(x, default = "") {
  if (is.null(x) || length(x) == 0L) return(rep(default, length(x)))
  out <- trimws(as.character(x))
  out[is.na(out) | !nzchar(out) | toupper(out) == "NA"] <- default
  out
}

# Canonical inventory frame columns: physical placement + hardware type +
# desired profile + BMC facts.  Identity columns (cluster and ssh_host)
# are derived live from the agent registry — the agent is the source of
# truth; profile is filled from the agent when the file leaves it blank
# and name-based classification covers non-agented rows.
#
# v15: these remain the DB-FRAME columns (what cops_inventory_frame /
# cops_inventory_frame_db produce and what cops_inventory_mutate hands
# the mutate closure).  The racks.csv export contract is the separate
# 4-column COPS_RACKS_CSV_COLUMNS (hostname,KH,RU,H) defined in
# R/inventory_csv.R; COPS_INVENTORY_HEADER below stays the legacy
# 8-column schema used by the validator and internal import paths —
# it is never the file contract.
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
                               "agent_profile",
                               # registry device-class discriminator — the
                               # merge routes infra rows by it, not by
                               # profile alone (see cops_merge_collection)
                               "asset_kind")
# Display order matches the inventory table's body-cell order exactly.
# Reduced format: secondary fields fold into their primary cell (type under
# the asset name, RU/height into location, all three routes stacked, BMC
# user/check under the BMC address) so the table stays compact.
#' Profile -> rack kind (`COPS_PROFILE_KIND`), agent runtime roles that
#' may update the file's physical `profile` cell
#' (`COPS_RUNTIME_PHYSICAL`), and profile -> SNMP device class
#' (`COPS_INFRA_CLASS_MAP`) all live in R/profile_registry.R — `profile`
#' is the single classification column covering agent roles and device
#' roles alike.
#' Agent runtime roles that describe a physical machine kind and may
#' therefore update the file's physical `profile` cell.  Runtime-only
#' COPS_RUNTIME_PHYSICAL and COPS_INFRA_CLASS_MAP live in
#' R/profile_registry.R — canonical keys only for the runtime-physical
#' set (never `auto` policy or alias tokens), infra classes derived from
#' each profile's `infra` attribute.

#' Legacy `type` column -> profile, used when a file still carries type and
#' the profile cell is blank (one-time migration fill).  Derived from the
#' profile registry — canonical keys pass through first, then legacy
#' aliases (login -> cluster-login, headnode -> cluster-head,
#' switch -> network) and import-tolerance spellings; duplicate names
#' share one target.
COPS_TYPE_PROFILE <- local({
  m <- c(setNames(COPS_PROFILE_KEYS, COPS_PROFILE_KEYS),
         COPS_PROFILE_ALIASES, COPS_PROFILE_IMPORT_SYNONYMS)
  m[!duplicated(names(m))]
})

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
  canonical <- nzchar(path) && exists("COPS_RACKS_PATH") &&
    identical(normalizePath(path, mustWork = FALSE),
              normalizePath(COPS_RACKS_PATH, mustWork = FALSE))
  # v15: the canonical inventory is the registry — build the frame from
  # assets ⋈ rack_placements (plus registered rack placeholders) whenever
  # the canonical path is requested and the registry is reachable.  The
  # CSV is never read for the canonical frame.
  if (canonical &&
      exists("cops_inventory_frame_db", mode = "function")) {
    frame <- tryCatch(cops_inventory_frame_db(), error = function(e) NULL)
    if (!is.null(frame)) {
      frame <- cops_inventory_derive(frame)
      for (column in c(COPS_INVENTORY_COLUMNS, COPS_INVENTORY_AGENT_COLS))
        if (!column %in% names(frame)) frame[[column]] <- ""
      return(frame[, c(COPS_INVENTORY_COLUMNS, COPS_INVENTORY_AGENT_COLS),
                   drop = FALSE])
    }
  }
  if (!nzchar(path) || !cops_fs_exists(path)) {
    return(as.data.frame(setNames(replicate(length(COPS_INVENTORY_COLUMNS),
      character(0), simplify = FALSE), COPS_INVENTORY_COLUMNS), stringsAsFactors = FALSE))
  }
  frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                             colClasses = "character", check.names = FALSE),
                    error = function(e) NULL)
  if (is.null(frame)) return(NULL)
  if (!"hostname" %in% names(frame) && "device" %in% names(frame)) frame$hostname <- frame$device
  # 4-column export contract (hostname,KH,RU,H) — map KH/RU/H.  The
  # retired 5-column form (…,bmc_ip) still maps here so legacy helper
  # files parse, but it is never a valid import artifact.
  if ("KH" %in% names(frame) && !"rack" %in% names(frame))
    frame$rack <- frame$KH
  if ("RU" %in% names(frame) && !"ru" %in% names(frame))
    frame$ru <- frame$RU
  if ("H" %in% names(frame) && !"height" %in% names(frame))
    frame$height <- frame$H
  # Configured identity columns (cluster/slurm_name/ssh_host) are not part
  # of the canonical file schema — import them into the registry so
  # configured facts survive as locked provenance.
  extras <- setdiff(names(frame), c(COPS_INVENTORY_FILE_COLUMNS,
                                    "device", "type", "KH", "RU", "H"))
  if (mutate && length(extras) &&
      exists("cops_identity_import_inventory", mode = "function")) {
    tryCatch(cops_identity_import_inventory(frame), error = function(e)
      cops_swallow_log("inventory identity import", e))
  }
  # racks.csv is the desired CURRENT inventory: reconcile it into the
  # registry (commission/placement/history/removal) during maintenance of
  # the canonical file.  Helper/export CSVs loaded by path are never
  # reconciled.  PRE-v15 databases only — post-v15 the DB is authority
  # and reconcile would be backwards.
  if (mutate && canonical &&
      exists("cops_inventory_reconcile", mode = "function") &&
      exists("cops_registry_db", mode = "function")) {
    v <- tryCatch({
      c <- cops_registry_db(); on.exit(cops_registry_close(c))
      cops_registry_init(c)
      as.integer(DBI::dbGetQuery(c, "PRAGMA user_version")[[1]])
    }, error = function(e) 0L)
    if (v < 15L)
      tryCatch(cops_inventory_reconcile(frame), error = function(e)
        cops_swallow_log("inventory reconcile", e))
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
  # racks.csv live-truth sync: coalesced BMC-key upsert of live agent
  # hostname/profile.  Replaces the identity reconciliation sweep — one
  # local pass per dirty mark + interval, never a fleet job.
  if (exists("cops_inventory_live_sync_maybe", mode = "function")) {
    tryCatch(cops_inventory_live_sync_maybe(path), error = function(e)
      cops_swallow_log("inventory live sync", e))
  }
  # Durable outbox drain (v16): any pending/failed csv_sync_events rows
  # — a funnel export that failed after its placement commit, a drained
  # import, a crashed writer — are retried here.  The automatic-pass
  # guard (allow_empty = FALSE) still applies: maintenance never writes
  # an empty placement set over a populated file.
  if (exists("cops_csv_sync_process", mode = "function")) {
    tryCatch(cops_csv_sync_process(path, allow_empty = FALSE),
             error = function(e) cops_swallow_log("csv sync drain", e))
  }
  # Durable outbox drain (v16): any pending/failed csv_sync_events rows
  # — a funnel export that failed after its placement commit, a drained
  # import, a crashed writer — are retried here.  The automatic-pass
  # guard (allow_empty = FALSE) still applies: maintenance never writes
  # an empty placement set over a populated file.
  if (exists("cops_csv_sync_process", mode = "function")) {
    tryCatch(cops_csv_sync_process(path, allow_empty = FALSE),
             error = function(e) NULL)
  }
}

#' Populate the derived/live columns of an inventory frame.  The file only
#' carries hostname/rack/ru/height/profile/bmc_*; this fills cluster and
#' ssh_host live and lets a registered agent override
#' profile and supply routes.  Only assets with a real agent_id count —
#' phantom enrollment-pending placeholders must not drive classification.
#' Rows with no agent keep the file type/profile, falling back to
#' name-based slot-geometry hints so network devices, PDUs and rack
#' devices are never mistaken for managed nodes.
cops_inventory_derive <- function(frame) {
  if (is.null(frame) || !nrow(frame)) return(frame)
  for (col in c(COPS_INVENTORY_DERIVED, "profile",
                COPS_INVENTORY_AGENT_COLS)) {
    if (!col %in% names(frame)) frame[[col]] <- ""
  }
  frame[is.na(frame)] <- ""

  # Registry lookup keyed by normalized agent-reported BMC IP — the one
  # inventory identity.  A CSV row binds a live agent exactly when its
  # normalized bmc_ip equals the agent's discovered agent_bmc_ip.
  # Exception: an agent that reports NO BMC address has no BMC identity
  # at all — it binds a row by canonical hostname, but only when the row
  # also carries no BMC key (no-BMC identity on both sides; hostname is
  # the record's only identity).  A row with a BMC key that matches no
  # agent stays unbound — hostname never substitutes for a missing BMC
  # match, and a BMC'd agent never hostname-binds.
  bmap <- list()
  hmap <- list()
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
      nb <- cops_bmc_ip_normalize(a$agent_bmc_ip)
      if (!is.na(nb)) {
        if (is.null(bmap[[nb]])) bmap[[nb]] <- a
        next
      }
      hn <- cops_registry_str(a$os_hostname)
      if (is.na(hn) || !nzchar(hn))
        hn <- cops_registry_str(a$inventory_name)
      if (!is.na(hn) && nzchar(hn)) {
        key <- tolower(trimws(hn))
        if (is.null(hmap[[key]])) hmap[[key]] <- a
      }
    }
  }

  for (i in seq_len(nrow(frame))) {
    hn <- tolower(trimws(frame$hostname[i]))
    nb <- cops_bmc_ip_normalize(frame$bmc_ip[i])
    a <- if (!is.na(nb)) bmap[[nb]]
         else if (nzchar(hn)) hmap[[hn]] else NULL
    if (!is.null(a)) {
      live <- cops_inventory_agent_live(a)
      frame$agent_id[i]       <- cops_registry_str(a$agent_id)
      frame$agent_asset_id[i] <- cops_registry_str(a$asset_id)
      frame$agent_state[i]    <-
        if (exists("cops_agent_status_label", mode = "function")) {
          tryCatch(cops_agent_status_label(a), error = function(e)
            cops_registry_str(a$status))
        } else cops_registry_str(a$status)
      # The row hostname is operator-authored desired state — a bound
      # agent's reported os_hostname never rewrites it.  Divergence stays
      # visible as canonical_hostname/os_hostname facts + aliases.
      # The agent's RUNTIME role is always exposed on `agent_profile`, but
      # only physical machine roles may overwrite the file's `profile`
      # cell — `oob`/fabric roles are deployment roles, not a rack class,
      # and must never turn a row into an RU-consuming device.
      # `auto` is policy, never a physical cell value.
      prof <- tolower(cops_registry_str(a$profile) %||% "")
      if (!is.na(prof) && nzchar(prof)) frame$agent_profile[i] <- prof
      prof <- cops_profile_normalize(prof)
      # `auto` (unresolved policy) and retired classifications are never
      # physical cell values — only canonical runtime roles overwrite.
      if (!is.na(prof) && nzchar(prof) &&
          prof %in% COPS_RUNTIME_PHYSICAL) {
        frame$profile[i] <- prof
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
    # anything else unclassified stays `generic` — hostname patterns never
    # infer a profile (cops-profile-contract rule 10).
    legacy_type <- if ("type" %in% names(frame))
      tolower(trimws(frame$type[i])) else ""
    if (is.na(legacy_type)) legacy_type <- ""
    # `profile` is the single classification field.  A legacy file's `type`
    # column can still seed a blank profile (one-time migration fill);
    # anything unresolvable stays `auto` — hostname patterns never infer a
    # profile and the retired `generic` floor is gone (profile/virt
    # separation).
    legacy_type <- if ("type" %in% names(frame))
      tolower(trimws(frame$type[i])) else ""
    if (is.na(legacy_type)) legacy_type <- ""
    if (!nzchar(trimws(frame$profile[i]))) {
      frame$profile[i] <- if (nzchar(legacy_type) &&
                              legacy_type %in% names(COPS_TYPE_PROFILE))
        COPS_TYPE_PROFILE[[legacy_type]] else "auto"
    }
    frame$profile[i] <- cops_profile_normalize(frame$profile[i])
    # `auto` is a policy token — a resolved asset never displays it.
    if (identical(frame$profile[i], "auto")) frame$profile[i] <- ""
    # No fabricated SSH name: ssh_host is a verified route populated by
    # the registry (agent enrollment / reachability check), never a
    # naming-convention guess.
  }
  # `type` is fully removed — `profile` is the single classification field.
  frame$type <- NULL
  # Unplaced agents are NOT appended to racks.csv — the v16 sync only
  # refreshes projections/exports; "Not placed" is blank rack/RU, never a
  # separate state.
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
  # Fixture isolation: a declared dev instance must never write into
  # production territory (no-op for production services).
  if (exists("cops_fixture_guard", mode = "function"))
    cops_fixture_guard(extra_paths = path)
  frame <- as.data.frame(frame, stringsAsFactors = FALSE, check.names = FALSE)
  for (col in COPS_INVENTORY_FILE_COLUMNS) if (!(col %in% names(frame))) frame[[col]] <- ""
  frame <- frame[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  # v15: an inventory write is a placement mutation, not a file write —
  # when the funnel is available it owns the whole path (DB transaction,
  # projection, CSV export).  create_infra=TRUE because the callers that
  # still use this shim are import/restore paths whose rows may not yet
  # have assets.
  if (exists("cops_inventory_mutate", mode = "function") &&
      exists("cops_inventory_frame_db", mode = "function")) {
    # v16: callers of this shim feed FILE-derived frames — the bmc_* cells
    # are user data, never registry writes, so they are carried forward
    # from the bound row (blank when unbound) inside the closure.
    res <- tryCatch(cops_inventory_mutate(path,
      function(f) cops_inventory_frame_strip_bmc(frame, f),
      actor = "inventory-write", op = "inventory_write",
      create_infra = TRUE, partial = TRUE), error = function(e)
        list(ok = FALSE, error = conditionMessage(e)))
    return(isTRUE(res$ok))
  }
  tmp <- tempfile(pattern = ".racks.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.csv(frame, tmp, row.names = FALSE, quote = FALSE, na = "")
  ok <- file.rename(tmp, path)
  # Keep the inventory_rows read model hot on writes — guarded because
  # read_models.R is not sourced in every collector context.
  if (ok && exists("cops_inventory_rows_refresh", mode = "function"))
    tryCatch(cops_inventory_rows_refresh(path), error = function(e)
      cops_swallow_log("inventory rows refresh", e))
  ok
}

cops_inventory_match <- function(frame, node) {
  n <- if (is.null(frame)) 0L else nrow(frame)
  if (!n || is.null(node) || !nzchar(node)) return(logical(n))
  # The canonical file frame carries no ssh_host column — a missing
  # column must contribute FALSE, never logical(0) (which collapses the
  # whole mask and makes `frame[!mask, ]` drop every row).
  hit <- rep(FALSE, n)
  for (col in c("hostname", "ssh_host")) {
    v <- frame[[col]]
    if (is.null(v)) next
    m <- as.character(v) == node
    m[is.na(m)] <- FALSE
    hit <- hit | m
  }
  hit
}

#' Derive the internal rack kind from the asset profile and hostname.
#' Profile tokens resolve through the registry (import-tolerance
#' spellings first, then the canonical kind); the hostname heuristics
#' below only ever pick a slot GEOMETRY for un-agented rows — never a
#' stored profile.
cops_kind_from_profile <- function(profile, device) {
  dev <- tolower(trimws(as.character(device[1])))
  tp  <- tolower(trimws(as.character(profile[1])))
  if (is.na(dev)) dev <- ""
  if (is.na(tp))  tp  <- ""
  for (cand in c(gsub("[[:space:]_-]+", "", tp), tp)) {
    if (cand %in% names(COPS_PROFILE_IMPORT_SYNONYMS)) {
      kind <- cops_profile_kind(
        unname(COPS_PROFILE_IMPORT_SYNONYMS[[cand]]))
      if (kind != "server") return(kind)
    }
  }
  kind <- cops_profile_kind(tp)
  if (kind != "server") return(kind)
  if (grepl("cable-management|ipkvm|(^|-)300d($|-)|(^|-)600e($|-)", dev))
    return("device")
  if (grepl("pdu", dev)) return("pdu")
  if (grepl("sw|switch|leaf|s3048|ibsw", dev)) return("network")
  if (grepl("head|hpcmaster|markov0|master", dev)) return("head")
  if (grepl("storage|rds|isilon|netapp", dev)) return("storage")
  "server"
}

#' Vectorized twin of cops_kind_from_profile() for the racks.csv loader.
#'
#' Identical decision order: import-synonym pass over the compacted token,
#' then the raw token (each only wins when it resolves to a non-"server"
#' kind), then the canonical profile kind, then the device-name geometry
#' heuristics in their original order.  Memoizing profile-kind lookups over
#' unique tokens and running the device regexes as vector grepl() calls
#' keeps a 10k-row layout load out of per-row scalar dispatch (~2s saved on
#' every cold rack build at fleet scale).
cops_kind_from_profile_vec <- function(profile, device) {
  tp <- tolower(trimws(as.character(profile)))
  tp[is.na(tp)] <- ""
  dev <- tolower(trimws(as.character(device)))
  dev[is.na(dev)] <- ""
  n <- length(tp)
  out <- rep(NA_character_, n)
  pending <- rep(TRUE, n)

  syn <- COPS_PROFILE_IMPORT_SYNONYMS
  syn_names <- names(syn)
  take <- function(mask, kinds) {
    use <- pending & mask & !is.na(kinds) & kinds != "server"
    out[use] <<- kinds[use]
    pending[use] <<- FALSE
  }
  # One scalar lookup per UNIQUE synonym target, not per row.
  syn_kind <- function(mask, tokens) {
    kinds <- rep(NA_character_, n)
    if (any(mask)) {
      target <- unname(syn[tokens[mask]])
      uniq <- unique(target)
      km <- stats::setNames(
        vapply(uniq, cops_profile_kind, character(1)), uniq)
      kinds[mask] <- unname(km[target])
    }
    kinds
  }
  tp_compact <- gsub("[[:space:]_-]+", "", tp)
  m <- tp_compact %in% syn_names
  take(m, syn_kind(m, tp_compact))
  m <- tp %in% syn_names
  take(m, syn_kind(m, tp))

  if (any(pending)) {
    uniq <- unique(tp[pending])
    km <- stats::setNames(vapply(uniq, cops_profile_kind, character(1)),
                          uniq)
    kp <- rep(NA_character_, n)
    kp[pending] <- unname(km[tp[pending]])
    take(rep(TRUE, n), kp)
  }

  rules <- c(
    "cable-management|ipkvm|(^|-)300d($|-)|(^|-)600e($|-)" = "device",
    "pdu"                                                 = "pdu",
    "sw|switch|leaf|s3048|ibsw"                           = "network",
    "head|hpcmaster|markov0|master"                       = "head",
    "storage|rds|isilon|netapp"                           = "storage")
  for (rx in names(rules)) {
    if (!any(pending)) break
    m <- pending & grepl(rx, dev)
    out[m] <- rules[[rx]]
    pending[m] <- FALSE
  }
  out[is.na(out) | pending] <- "server"
  out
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
  canonical <- nzchar(path) && exists("COPS_RACKS_PATH") &&
    identical(normalizePath(path, mustWork = FALSE),
              normalizePath(COPS_RACKS_PATH, mustWork = FALSE))
  db_frame <- NULL
  if (canonical &&
      exists("cops_inventory_frame_db", mode = "function")) {
    db_frame <- tryCatch(cops_inventory_frame_db(),
                         error = function(e) NULL)
  }
  if (!is.null(db_frame)) {
    # v15: rack geometry comes from the registry projection, not the CSV.
    if (!nrow(db_frame))
      return(list(configured = FALSE, path = path, racks = list(),
                  device_rack = list(), issues = "no data rows"))
    parsed <- data.frame(
      device = db_frame$hostname,
      rack = as.character(db_frame$rack),
      ru = as.character(db_frame$ru),
      height = suppressWarnings(as.integer(db_frame$height)),
      profile = as.character(db_frame$profile),
      bmc_ip = as.character(db_frame$bmc_ip),
      bmc_user = as.character(db_frame$bmc_user),
      bmc_check = as.character(db_frame$bmc_check),
      cluster = as.character(cops_or_dash(db_frame$cluster, "")),
      line_no = seq_len(nrow(db_frame)),
      stringsAsFactors = FALSE)
    parsed$kind <- cops_kind_from_profile_vec(parsed$profile,
                                              parsed$device)
    parsed$node_class <- tolower(trimws(parsed$profile))
    parsed$ru[is.na(parsed$ru)] <- ""
    parsed$height[is.na(parsed$height) | parsed$height < 1] <- 1
  } else {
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
  # 4-column export contract (hostname,KH,RU,H) — map KH/RU/H (the
  # retired 5-column predecessor also parses for read-only tooling).
  if ("KH" %in% names(parsed) && !"rack" %in% names(parsed))
    parsed$rack <- parsed$KH
  if ("RU" %in% names(parsed) && !"ru" %in% names(parsed))
    parsed$ru <- parsed$RU
  if ("H" %in% names(parsed) && !"height" %in% names(parsed))
    parsed$height <- parsed$H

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
    parsed$kind <- cops_kind_from_profile_vec(parsed$profile, parsed$device)
  }
  if (!("node_class" %in% names(parsed))) {
    parsed$node_class <- tolower(trimws(parsed$profile))
  }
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
  seen_servers <- new.env(parent = emptyenv())  # hash dedup: device
  seen_keys <- new.env(parent = emptyenv())     # hash dedup: rack|ru|device

  # Column vectors extracted once — a per-row scalar normalizer goes
  # through trimws()/sub() per scalar and dominated the parse at fleet
  # scale (~60% of a 10k-row load).  Elementwise semantics are identical.
  v_rack    <- cops_rack_text_vec(parsed$rack)
  v_ru      <- cops_rack_text_vec(parsed$ru)
  v_device  <- cops_rack_text_vec(parsed$device)
  v_kind    <- tolower(cops_rack_text_vec(parsed$kind, "unknown"))
  v_height  <- suppressWarnings(as.integer(parsed$height))
  v_cluster <- cops_rack_text_vec(parsed$cluster)
  v_nclass  <- tolower(cops_rack_text_vec(parsed$node_class))
  v_line_no <- if (is.null(parsed$line_no)) seq_len(nrow(parsed)) else
    suppressWarnings(as.integer(parsed$line_no))

  quarantine <- function(line_no, rack, ru, device, reason) {
    issues <<- c(issues, sprintf("line %d: %s", line_no, reason))
    bad_rows[[length(bad_rows) + 1L]] <<- list(
      line_no = line_no, rack = rack, ru = ru, device = device,
      reason = reason)
  }

  for (i in seq_len(nrow(parsed))) {
    rack <- v_rack[i]
    ru_raw <- v_ru[i]
    device <- v_device[i]
    kind <- v_kind[i]
    height <- v_height[i]
    if (is.na(height) || height < 1) height <- 1
    line_no <- v_line_no[i]

    # Rows without a rack/RU are unplaced inventory (self-registered agents,
    # not-yet-racked records) — not layout errors.  They render under the
    # not-placed list instead of invalidating the whole view.  A `pdu` row
    # with a rack but blank ru is NOT unplaced: it is an unverified bay
    # assignment (PDU_BAY_REQUIRED) and renders in the rack pending an
    # explicit operator choice.
    if (!nzchar(rack) || (!nzchar(ru_raw) && !identical(kind, "pdu"))) next

    # Reject duplicate entries (same rack+RU+device) — quarantined, the
    # rest of the layout still renders.
    key <- paste(rack, ru_raw, device, sep = "|")
    if (exists(key, envir = seen_keys, inherits = FALSE)) {
      quarantine(line_no, rack, ru_raw, device, sprintf(
        "duplicate entry for '%s' at %s %s", device, rack, ru_raw))
      next
    }
    assign(key, TRUE, envir = seen_keys)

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

    is_server <- kind %in% c("server", "head", "storage")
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
                cluster = v_cluster[i],
                node_class = v_nclass[i])

    if (is.null(racks[[rack]])) {
      racks[[rack]] <- list(rack = rack, height = RACK_DEFAULT_HEIGHT,
                            devices = list(), units = list(),
                            bay_conflicts = character(0))
    }
    racks[[rack]]$devices[[length(racks[[rack]]$devices) + 1L]] <- dev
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
    if (!exists(device, envir = seen_servers, inherits = FALSE)) {
      assign(device, TRUE, envir = seen_servers)
      device_rack[[device]] <- list(
        rack = rack, ru = ru, bay = bay, height = height,
        placement_status = dev$placement_status,
        cluster = v_cluster[i],
        node_class = v_nclass[i])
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
#'   NOT_PLACED            - snapshot node reports power, no rack device claims
#'                         it (member of data$not_placed, or not-placed-equivalent)
#'   NO_INVENTORY_ROW    - unclaimed reporter when data$not_placed is absent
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
  not_placed <- as.character(data$not_placed %||% character(0))
  for (key in names(nodes)) {
    node <- nodes[[key]]
    pw <- cops_power_draw_w(node)
    if (!is.finite(pw) || !is.null(claimed[[key]])) next
    node_rack <- cops_or_dash(node$location$rack %||% node$rack, "")
    res <- if (nzchar(node_rack) && !node_rack %in% layout_racks)
      "RACK_NOT_FOUND"
    else if (length(not_placed) && key %in% not_placed) "NOT_PLACED"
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
#'   data$not_placed   - node names not in the rack layout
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
  # cops_resolve_node.  Resolve every device once so location/not-placed use
  # the identical identity mapping: an alias-mapped node must not show as
  # not-placed while its draw already counts in the rack total.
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

  # Compute not-placed list (snapshot nodes with no rack placement).  Uses the
  # resolved map above, so a node claimed through a registry alias is racked
  # here exactly as it is in the power aggregate.
  data$not_placed <- Filter(function(node_name)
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
