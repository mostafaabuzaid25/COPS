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
    # Boundary normalization — legacy tokens (compute/login/headnode/
    # switch/rack-pdu/…) fold through the one registry resolver.
    df$profile <- vapply(df$profile, cops_profile_normalize, character(1))

    dest <- COPS_RACKS_PATH
    res <- cops_inventory_mutate(dest, function(f) df,
                                 create_infra = TRUE,
                                 actor = "inventory-migrate",
                                 op = "inventory_migrate_import")
    if (!isTRUE(res$ok))
      stop("Could not write active inventory to: ", dest,
           " (", cops_or_dash(res$error, "write failed"), ")")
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

# ---------------------------------------------------------------------------
# One-time canonical profile migration for racks.csv
# ---------------------------------------------------------------------------
#
# Runs through cops_inventory_mutate() — the single locked/atomic inventory
# write path — and is fully idempotent: a second run converts nothing and
# reports zero changes.  Legacy tokens fold through cops_profile_normalize()
# (login -> cluster-login, headnode -> cluster-head, switch -> network,
# compute -> cpu, rack-pdu -> rack_pdu, verticalpdu -> pdu, …).
#
# `infrastructure` is deliberately NOT a blind fold: each row is resolved
# from authoritative evidence, in priority order —
#   1. config/snmp_assets.csv device_class (exact hostname/asset_id match)
#   2. config/rack_pdus.csv bay binding (device match -> vertical pdu)
#   3. identity registry physical_profile/profile (canonical infra value)
#   4. a bay-shaped ru cell ("1.N" -> vertical pdu)
# Unresolvable rows are preserved verbatim and flagged in the report —
# never silently reclassified, never dropped.
#
# `auto` is policy, never a stored profile: an `auto` cell is cleared to
# blank (unclassified) and flagged for review.

#' Evidence bundle for infrastructure-row resolution — gathered once from
#' the authoritative sources, then consulted per row.
cops_migrate_infra_evidence <- function(inv_path = "") {
  ev <- list(snmp = NULL, bays = NULL, registry = NULL)

  if (exists("cops_snmp_load_assets", mode = "function")) {
    ev$snmp <- tryCatch(cops_snmp_load_assets(), error = function(e) NULL)
  }

  if (exists("cops_load_rack_pdu_config", mode = "function")) {
    ev$bays <- tryCatch(cops_load_rack_pdu_config(),
                        error = function(e) NULL)
  }

  if (exists("cops_registry_list_assets", mode = "function") &&
      exists("cops_registry_db", mode = "function")) {
    ev$registry <- tryCatch({
      con <- cops_registry_db()
      on.exit(cops_registry_close(con))
      cops_registry_init(con)
      cops_registry_list_assets(con = con)
    }, error = function(e) NULL)
  }
  ev
}

#' Resolve a legacy `infrastructure`/`infra` row to the most specific
#' canonical profile from authoritative evidence.  Returns
#' list(profile = <canonical|NULL>, evidence = <what proved it>,
#'      reason = <why unresolved>).
#' Never guesses — NULL + reason means "flag for operator review".
cops_migrate_resolve_infra <- function(row, ev) {
  host <- tolower(trimws(cops_or_dash(row$hostname, "")))
  ru   <- trimws(cops_or_dash(row$ru, ""))
  hit <- function(prof, evidence)
    list(profile = prof, evidence = evidence, reason = "")
  flag <- function(reason)
    list(profile = NULL, evidence = "", reason = reason)

  # 1. SNMP device class — the authoritative infrastructure classifier.
  if (!is.null(ev$snmp) && nrow(ev$snmp) && nzchar(host) &&
      "device_class" %in% names(ev$snmp)) {
    s <- ev$snmp
    for (nm in names(s)) if (is.factor(s[[nm]])) s[[nm]] <- as.character(s[[nm]])
    m <- which(
      (if ("asset_id" %in% names(s))
        tolower(trimws(s$asset_id)) == host else FALSE) |
      (if ("hostname" %in% names(s))
        tolower(trimws(s$hostname)) == host else FALSE))
    if (length(m)) {
      cls <- tolower(trimws(cops_or_dash(s$device_class[m[1]], "")))
      bay <- if ("bay" %in% names(s))
        trimws(cops_or_dash(s$bay[m[1]], "")) else ""
      if (cls %in% c("switch", "router", "fabric"))
        return(hit("network", sprintf("snmp device_class=%s", cls)))
      if (cls == "ups")
        return(hit("ups", "snmp device_class=ups"))
      if (cls %in% c("environmental", "env", "rack_sensor"))
        return(hit("environmental", sprintf("snmp device_class=%s", cls)))
      if (cls == "cooling")
        return(hit("cooling", "snmp device_class=cooling"))
      if (cls == "oob")
        return(hit("oob", "snmp device_class=oob"))
      if (cls == "pdu") {
        # A PDU class alone does not pick the mount — geometry decides.
        if (grepl("^1\\.[1-4]$", bay) || grepl("^1\\.[1-4]$", ru))
          return(hit("pdu", "snmp device_class=pdu + vertical bay"))
        if (grepl("^[0-9]+$", ru))
          return(hit("rack_pdu", "snmp device_class=pdu + RU mount"))
        return(flag("snmp device_class=pdu but no bay/RU geometry — cannot choose pdu vs rack_pdu"))
      }
      # other_snmp / unknown class — recognized SNMP device, but the
      # class says nothing specific.
      return(flag(sprintf("snmp device_class=%s is not specific", cls)))
    }
  }

  # 2. Explicit vertical-PDU bay binding (rack_pdus.csv `device`).
  if (!is.null(ev$bays) && nrow(ev$bays) && nzchar(host) &&
      "device" %in% names(ev$bays)) {
    m <- which(tolower(trimws(ev$bays$device)) == host)
    if (length(m))
      return(hit("pdu", sprintf("rack_pdus bay binding %s",
                                cops_or_dash(ev$bays$slot[m[1]], ""))))
  }

  # 3. Registry physical_profile — a canonical infra value already on
  #    the asset record.
  if (!is.null(ev$registry) && nrow(ev$registry) && nzchar(host)) {
    r <- ev$registry
    for (nm in names(r)) if (is.factor(r[[nm]])) r[[nm]] <- as.character(r[[nm]])
    m <- which(
      (if ("inventory_name" %in% names(r))
        tolower(trimws(r$inventory_name)) == host else FALSE) |
      (if ("asset_id" %in% names(r))
        tolower(trimws(r$asset_id)) == host else FALSE))
    if (length(m)) {
      p <- cops_profile_normalize(cops_or_dash(
        if ("physical_profile" %in% names(r)) r$physical_profile[m[1]]
        else r$profile[m[1]], ""))
      if (nzchar(p) && p %in% COPS_PROFILE_KEYS &&
          cops_profile_is_infra(p))
        return(hit(p, sprintf("registry physical_profile=%s", p)))
    }
  }

  # 4. Bay-shaped ru ("1.N") is itself vertical-PDU placement evidence.
  if (grepl("^[0-9]+\\.[0-9]+$", ru))
    return(hit("pdu", sprintf("bay-shaped ru '%s'", ru)))

  flag("no authoritative evidence (snmp/bay/registry/placement)")
}

#' Canonical profile migration for a racks.csv — normalize every profile
#' cell; resolve `infrastructure` rows from evidence; flag what cannot be
#' safely resolved.  Idempotent; never changes row count or drops assets.
#'
#' @param path     Inventory CSV (defaults to the canonical racks file).
#' @param dry_run  TRUE = compute the report only, no write.
#' @param actor    Actor recorded in the mutation audit trail.
#' @return list(ok, changed, report) — report carries `conversions`
#'         (per-row old -> new), `conversion_counts` (grouped),
#'         `review` (rows needing an operator decision) and `validation`.
cops_inventory_migrate_profiles <- function(path = NULL, dry_run = FALSE,
                                            actor = "inventory-migrate") {
  canonical <- if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else ""
  if (!nzchar(cops_or_dash(canonical, "")))
    canonical <- tryCatch(cops_site()$racks_file, error = function(e) "")
  if (!nzchar(cops_or_dash(canonical, "")))
    canonical <- tryCatch(cops_config_file("racks.csv"),
                          error = function(e) "")
  if (is.null(path)) path <- canonical
  if (!nzchar(cops_or_dash(path, "")) || !file.exists(path))
    return(list(ok = FALSE, error = sprintf("inventory not found: %s",
                                            cops_or_dash(path, ""))))

  # Apply-mode is a FILE normalizer: it rewrites the profile column of the
  # file it is given (lock + .prev backup + atomic rename).  Under the
  # canonical model the live racks.csv is a derived 4-column export
  # (`hostname,KH,RU,H`) with no profile column and no profile authority —
  # writing it directly would be destroyed by the next outbox drain anyway.
  # Stored profiles migrate in the registry (schema v17) or via per-asset
  # profile assignment — so --apply on the canonical file is refused.
  if (!isTRUE(dry_run) && nzchar(cops_or_dash(canonical, "")) &&
      identical(normalizePath(path, mustWork = FALSE),
                normalizePath(canonical, mustWork = FALSE)))
    return(list(ok = FALSE,
                error = sprintf(
                  "%s is the derived canonical export — profiles live on registry assets (schema v17 migration / profile assignment), refusing to rewrite the file",
                  canonical)))

  ev <- cops_migrate_infra_evidence(path)
  state <- new.env()
  state$conversions <- list()
  state$review <- list()

  migrate_frame <- function(frame) {
    for (col in COPS_INVENTORY_FILE_COLUMNS)
      if (!col %in% names(frame)) frame[[col]] <- ""
    state$rows_total <- nrow(frame)
    frame[is.na(frame)] <- ""
    for (col in COPS_INVENTORY_FILE_COLUMNS)
      frame[[col]] <- as.character(frame[[col]])
    if (!nrow(frame)) return(frame[, COPS_INVENTORY_FILE_COLUMNS,
                                 drop = FALSE])

    for (i in seq_len(nrow(frame))) {
      raw <- as.character(frame$profile[i])
      tok <- tolower(trimws(raw))
      host <- cops_or_dash(frame$hostname[i], "")
      if (!nzchar(tok)) next   # unclassified stays blank — never invented

      norm <- cops_profile_normalize(raw)

      if (nzchar(norm) && norm %in% COPS_PROFILE_KEYS) {
        if (!identical(norm, tok)) {
          frame$profile[i] <- norm
          state$conversions[[length(state$conversions) + 1L]] <- list(
            hostname = host, from = tok, to = norm,
            evidence = "canonical alias")
        } else if (!identical(raw, norm)) {
          # Spelling-only fix (case/whitespace) — still a write.
          frame$profile[i] <- norm
          state$conversions[[length(state$conversions) + 1L]] <- list(
            hostname = host, from = raw, to = norm,
            evidence = "canonical spelling")
        }
        next
      }

      if (identical(norm, "auto")) {
        # `auto` is policy — never a resolved/stored asset profile.
        frame$profile[i] <- ""
        state$review[[length(state$review) + 1L]] <- list(
          hostname = host, from = tok, to = "",
          reason = "auto is a detection policy, not an asset profile — cleared; operator should assign a canonical profile")
        next
      }

      if (tok %in% COPS_PROFILE_UNRESOLVABLE) {
        res <- cops_migrate_resolve_infra(
          as.list(frame[i, , drop = FALSE]), ev)
        if (!is.null(res$profile)) {
          frame$profile[i] <- res$profile
          state$conversions[[length(state$conversions) + 1L]] <- list(
            hostname = host, from = tok, to = res$profile,
            evidence = res$evidence)
        } else {
          # Preserve the row + the raw value — flag for review.
          state$review[[length(state$review) + 1L]] <- list(
            hostname = host, from = tok, to = tok,
            reason = res$reason)
        }
        next
      }

      # Unknown non-canonical token — preserved verbatim (forward-compat),
      # surfaced for review.
      state$review[[length(state$review) + 1L]] <- list(
        hostname = host, from = tok, to = tok,
        reason = "unrecognized profile — not canonical, no alias")
    }
    frame[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  }

  mut_res <- NULL
  frame <- tryCatch(cops_inventory_csv_read(path),
                    error = function(e) NULL)
  if (is.null(frame)) {
    frame <- tryCatch(
      read.csv(path, stringsAsFactors = FALSE, colClasses = "character",
               check.names = FALSE, strip.white = TRUE),
      error = function(e) NULL)
  }
  if (is.null(frame))
    return(list(ok = FALSE, error = "unreadable inventory"))
  if (!is.data.frame(frame) || !("profile" %in% names(frame)))
    return(list(ok = FALSE,
                error = sprintf("%s has no profile column — nothing to migrate",
                                path)))
  migrated <- migrate_frame(frame)

  if (isTRUE(dry_run)) {
    # report-only — nothing written
  } else {
    # Locked backup + atomic rewrite of the legacy file itself.
    lock <- cops_inventory_lock(path, timeout_s = 10)
    if (is.null(lock))
      return(list(ok = FALSE, error = "inventory busy"))
    on.exit(cops_inventory_unlock(lock))
    changed <- !identical(
      vapply(frame$profile, as.character, character(1)),
      vapply(migrated$profile, as.character, character(1)))
    mut_res <- list(ok = TRUE, changed = changed, report = list())
    if (isTRUE(changed)) {
      file.copy(path, paste0(path, ".prev"), overwrite = TRUE)
      tmp <- tempfile("profiles-", tmpdir = dirname(path),
                      fileext = ".csv")
      ok_w <- tryCatch({
        write.csv(migrated[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE],
                  tmp, row.names = FALSE, quote = FALSE, na = "")
        TRUE
      }, error = function(e) FALSE)
      if (!isTRUE(ok_w) || !file.rename(tmp, path)) {
        unlink(tmp)
        return(list(ok = FALSE, error = sprintf("could not write %s", path)))
      }
      mut_res$report <- list(path = path, rows = nrow(migrated))
      tryCatch(cops_audit_log("inventory_profile_migrate",
               target = basename(path),
               result = sprintf("%d conversion(s), %d review row(s)",
                                length(state$conversions), length(state$review)),
               actor = actor, email = FALSE), error = function(e) NULL)
    }
  }

  conversions <- state$conversions
  grp <- table(vapply(conversions, function(c)
    sprintf("%s -> %s", c$from, c$to), character(1)))
  report <- list(
    path = path,
    rows_total = state$rows_total %||% 0L,
    dry_run = isTRUE(dry_run),
    conversions = conversions,
    conversion_counts = as.list(grp),
    review = state$review,
    validation = mut_res$report$validation %||% NULL)
  list(ok = TRUE,
       changed = if (!isTRUE(dry_run)) isTRUE(mut_res$changed) else
         length(conversions) > 0L,
       report = report)
}
