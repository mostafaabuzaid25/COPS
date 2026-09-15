# =============================================================================
# migration_report.R — read-only interrupted-rollout analysis
# =============================================================================
#
# The Target Agent rollout was stopped midway, so the fleet may hold legacy
# agents, new pip agents, partially enrolled assets, stale aliases, old and
# new certificates, and registry rows created by interrupted attempts.
#
# This module is STRICTLY READ-ONLY: it never repairs, merges, renames, or
# resumes anything.  It classifies every registry asset, flags duplicate or
# suspect identities, and emits an operator-facing report with recommended
# actions.  All correlation is by immutable evidence (asset_id, enrolled
# certificate fingerprint, machine-id hash, product UUID, serial) — never
# by name similarity or naming-convention transforms.

# Migration lifecycle states (the assets.migration_state column records an
# operator's triage decision; the report computes these live).
COPS_MIGRATION_STATES <- c(
  "current",          # migration converged — nothing to do
  "not_installed",    # no agent record yet (inventory/slurm only)
  "pending",          # install/enrollment started, never completed
  "interrupted",      # evidence of a mid-flight stop
  "failed",           # a terminal failure state was recorded
  "retired",          # lifecycle retired — excluded from migration work
  "unknown")          # insufficient evidence to classify

# Report classifications (one per asset row).
COPS_MIGRATION_CLASSES <- c(
  "CLEAN",
  "RETIRED",
  "AGENT_NOT_INSTALLED",
  "LEGACY_NAME_ONLY",
  "AGENT_PARTIALLY_MIGRATED",
  "DUPLICATE_RECORD_SUSPECTED",
  "CERTIFICATE_MISMATCH",
  "AGENT_NOT_HEARTBEATING",
  "STRONG_MATCH_RENAME_AVAILABLE",
  "REQUIRES_OPERATOR_REVIEW")

# Heartbeats older than this many seconds mean the agent is not live.
COPS_MIGRATION_HEARTBEAT_TTL <- 900L

#' Normalize a registry scalar to a single trimmed string ("" when absent).
.cops_mig_str <- function(x) {
  f <- if (exists("cops_registry_str", mode = "function")) cops_registry_str
       else function(v) { v <- as.character(v); if (!length(v) || is.na(v)) NA_character_ else v }
  v <- tryCatch(f(x), error = function(e) NA_character_)
  if (length(v) == 0L || is.na(v) || !nzchar(v)) "" else trimws(v)
}

#' True when an immutable identity field is present and non-placeholder.
.cops_mig_has <- function(x) {
  v <- .cops_mig_str(x)
  nzchar(v) && !tolower(v) %in% c("unknown", "none", "null", "n/a", "-")
}

#' Seconds since a registry timestamp; Inf when unparseable/absent.
.cops_mig_age <- function(x, now = Sys.time()) {
  t <- if (exists("cops_registry_time", mode = "function"))
    tryCatch(cops_registry_time(x), error = function(e) as.POSIXct(NA))
  else suppressWarnings(as.POSIXct(as.character(x), tz = "UTC"))
  if (is.na(t)) Inf else as.numeric(difftime(now, t, units = "secs"))
}

#' Classify one asset's migration posture.
#'
#' @param asset   list row from the assets table.
#' @param aliases data.frame of that asset's alias rows (optional).
#' @param now     reference time for heartbeat freshness.
#' @return list(class, migration_state, recommendation, evidence)
cops_migration_classify <- function(asset, aliases = NULL,
                                    now = Sys.time(),
                                    heartbeat_ttl = COPS_MIGRATION_HEARTBEAT_TTL) {
  status  <- tolower(.cops_mig_str(asset$status))
  lifecycle <- tolower(.cops_mig_str(asset$lifecycle_state))
  inv_name  <- .cops_mig_str(asset$inventory_name)
  os_host   <- .cops_mig_str(asset$os_hostname)
  canon     <- .cops_mig_str(asset$canonical_hostname)
  agent_id  <- .cops_mig_str(asset$agent_id)
  cert_fp   <- .cops_mig_str(asset$certificate_fingerprint)
  cert_ser  <- .cops_mig_str(asset$certificate_serial)
  version   <- .cops_mig_str(asset$agent_version)
  installed <- .cops_mig_str(asset$installed_version)
  desired   <- .cops_mig_str(asset$desired_version)
  seen_age  <- .cops_mig_age(asset$last_seen, now)
  hb_live   <- is.finite(seen_age) && seen_age <= heartbeat_ttl
  stored_ms <- .cops_mig_str(asset$migration_state)

  out <- function(class, migration_state, recommendation, evidence = "") {
    list(class = class, migration_state = migration_state,
         recommendation = recommendation, evidence = evidence)
  }

  # Retired assets are out of scope for migration entirely.
  if (identical(lifecycle, "retired") || identical(status, "retired")) {
    return(out("RETIRED", "retired",
               "No action — retired tombstone preserved for history."))
  }

  # Terminal certificate failures beat every other signal.
  if (status %in% c("certificate_mismatch", "certificate_unknown")) {
    return(out("CERTIFICATE_MISMATCH", "failed",
               paste("Review certificate binding before any retry —",
                     "the enrolled fingerprint no longer matches the peer."),
               paste0("status=", status)))
  }

  # No agent identity at all: inventory/slurm-only record.
  if (!nzchar(agent_id) ||
      status %in% c("inventory_only", "slurm_only", "")) {
    return(out("AGENT_NOT_INSTALLED", "not_installed",
               "No action — asset has no agent; enroll when ready."))
  }

  # Enrollment started but never reached a registered state.
  if (identical(status, "enrollment_pending")) {
    if (nzchar(cert_fp) || nzchar(cert_ser)) {
      return(out("AGENT_PARTIALLY_MIGRATED", "interrupted",
                 paste("Certificate issued but enrollment never completed —",
                       "re-run enrollment on the node (idempotent: same asset)."),
                 "cert issued + enrollment_pending"))
    }
    return(out("AGENT_PARTIALLY_MIGRATED", "pending",
               paste("Agent record exists without enrollment —",
                     "resume enrollment on the node."),
               "agent_id present + enrollment_pending"))
  }

  # Registered but silent: rollout stopped between registration and
  # first (or sustained) heartbeat.
  if (status %in% c("registered", "healthy") && !hb_live) {
    return(out("AGENT_NOT_HEARTBEATING", "interrupted",
               paste("Registered without a live heartbeat — check the agent",
                       "service on the node, then verify heartbeat resumes",
                       "against the SAME asset_id."),
               sprintf("status=%s, last_seen %.0fs ago", status, seen_age)))
  }

  # Package present but an older agent_version is still reporting while a
  # newer desired_version is set — an interrupted update attempt.
  if (nzchar(desired) && nzchar(installed) &&
      !identical(installed, desired) &&
      status %in% c("registered", "healthy") && hb_live &&
      nzchar(version) && identical(version, installed)) {
    return(out("AGENT_PARTIALLY_MIGRATED", "interrupted",
               paste("Desired version is not installed — re-run the update",
                       "job for this asset."),
               sprintf("installed=%s desired=%s", installed, desired)))
  }

  # Live agent.  Now examine naming posture.
  if (status %in% c("registered", "healthy") && hb_live) {
    # Strong immutable evidence is present — a canonical rename of the
    # inventory record is safe to PROPOSE (never automatic).
    immutable <- .cops_mig_has(asset$machine_id_hash) ||
      .cops_mig_has(asset$product_uuid) || .cops_mig_has(asset$serial) ||
      nzchar(cert_fp)
    canon_eff <- if (nzchar(canon)) canon else os_host
    if (nzchar(inv_name) && nzchar(canon_eff) &&
        !identical(tolower(inv_name), tolower(canon_eff))) {
      if (immutable) {
        return(out("STRONG_MATCH_RENAME_AVAILABLE", "pending",
                   paste("Immutable evidence binds this agent to the",
                         "inventory row — operator may converge the",
                         "inventory name to the canonical OS hostname",
                         "(racks.csv row only; Slurm name is preserved)."),
                   sprintf("inventory=%s canonical=%s", inv_name, canon_eff)))
      }
      return(out("REQUIRES_OPERATOR_REVIEW", "unknown",
                 paste("Names differ but no immutable evidence binds the",
                       "agent to the inventory row — review before any",
                       "merge or rename."),
                 sprintf("inventory=%s canonical=%s", inv_name, canon_eff)))
    }
    # Same names across sources, but historical aliases exist — legal
    # multi-name fact, not an error.
    if (!is.null(aliases) && nrow(aliases)) {
      kinds <- unique(tolower(as.character(aliases$kind)))
      kinds <- kinds[nzchar(kinds) & !is.na(kinds)]
      legacy <- intersect(kinds, c("old_hostname", "slurm_nodename",
                                   "slurm_nodehostname"))
      if (length(legacy)) {
        return(out("LEGACY_NAME_ONLY", "current",
                   "No action — legacy names are preserved as aliases."))
      }
    }
    return(out("CLEAN", "current", "No action — migration converged."))
  }

  # Everything else is ambiguous — never auto-resolve.
  out("REQUIRES_OPERATOR_REVIEW", "unknown",
      "Insufficient or contradictory evidence — operator review required.",
      sprintf("status=%s agent_id=%s", status, agent_id))
}

#' Detect cross-asset duplicate/suspect identities.
#'
#' Two assets sharing an immutable identity value (agent_id, enrolled
#' certificate fingerprint, machine-id hash, product UUID, or serial)
#' are almost certainly the same physical machine recorded twice — a
#' classic interrupted-rollout artifact.  Returns a map
#' asset_id -> list(kind, fields, peers).
cops_migration_duplicates <- function(assets) {
  if (is.null(assets) || !nrow(assets)) return(list())
  imms <- c("agent_id", "certificate_fingerprint", "machine_id_hash",
            "product_uuid", "serial")
  out <- list()
  mark <- function(aid, field, value, peers) {
    cur <- out[[aid]]
    out[[aid]] <<- list(
      fields = unique(c(cur$fields, field)),
      peers = unique(c(cur$peers, peers)),
      values = unique(c(cur$values, paste0(field, "=", value))))
  }
  for (f in imms) {
    if (!f %in% names(assets)) next
    vals <- vapply(assets[[f]], .cops_mig_str, character(1))
    keep <- nzchar(vals)
    dup_vals <- unique(vals[keep][duplicated(vals[keep])])
    for (v in dup_vals) {
      ids <- assets$asset_id[keep & vals == v]
      ids <- unique(as.character(ids))
      for (id in ids) mark(id, f, v, setdiff(ids, id))
    }
  }
  out
}

#' Build the read-only migration report.
#'
#' One row per registry asset with every name source kept separate,
#' duplicate-identity findings, a classification, a migration state, and a
#' recommended operator action.  Never writes to the registry.
#'
#' @return data.frame (empty when the registry is unavailable/empty)
cops_migration_report <- function(con = NULL, now = Sys.time()) {
  own <- is.null(con)
  if (own) {
    if (!exists("cops_registry_db", mode = "function")) return(data.frame())
    con <- tryCatch(cops_registry_db(), error = function(e) NULL)
    if (is.null(con)) return(data.frame())
    tryCatch(cops_registry_init(con), error = function(e) NULL)
  }
  on.exit(if (own) tryCatch(cops_registry_close(con), error = function(e) NULL))

  assets <- tryCatch(cops_registry_list_assets(con = con),
                     error = function(e) NULL)
  if (is.null(assets) || !nrow(assets)) return(data.frame())

  als <- tryCatch(
    cops_registry_query(con,
      "SELECT asset_id, alias, kind, source, verified, active,
              first_seen, last_seen FROM aliases ORDER BY alias"),
    error = function(e) NULL)
  if (is.null(als)) als <- data.frame(asset_id = character(0))
  amap <- split(seq_len(nrow(als)), als$asset_id)

  dups <- cops_migration_duplicates(assets)

  rows <- vector("list", nrow(assets))
  for (i in seq_len(nrow(assets))) {
    a <- as.list(assets[i, , drop = FALSE])
    idx <- amap[[a$asset_id]]
    a_als <- if (length(idx)) als[idx, , drop = FALSE] else NULL
    cls <- cops_migration_classify(a, a_als, now = now)

    # Duplicate findings override per-asset classification — the same
    # machine recorded twice is the hallmark interrupted-rollout case.
    dup <- dups[[a$asset_id]]
    if (!is.null(dup)) {
      cls <- list(
        class = "DUPLICATE_RECORD_SUSPECTED",
        migration_state = "interrupted",
        recommendation = paste(
          "Multiple registry rows share immutable identity — review the",
          "evidence and merge only after operator approval; never",
          "auto-merge."),
        evidence = paste(dup$values, collapse = "; "))
    }

    active_al <- if (!is.null(a_als) && nrow(a_als))
      a_als$alias[a_als$active == 1L] else character(0)
    inactive_al <- if (!is.null(a_als) && nrow(a_als))
      a_als$alias[a_als$active == 0L] else character(0)

    rows[[i]] <- data.frame(
      asset_id = .cops_mig_str(a$asset_id),
      inventory_name = .cops_mig_str(a$inventory_name),
      canonical_hostname = .cops_mig_str(a$canonical_hostname),
      os_hostname = .cops_mig_str(a$os_hostname),
      fqdn = .cops_mig_str(a$fqdn),
      slurm_node_name = .cops_mig_str(a$slurm_name),
      slurm_node_hostname = .cops_mig_str(a$slurm_hostname),
      slurm_node_addr = .cops_mig_str(a$slurm_addr),
      agent_id = .cops_mig_str(a$agent_id),
      agent_version = .cops_mig_str(a$agent_version),
      installed_version = .cops_mig_str(a$installed_version),
      desired_version = .cops_mig_str(a$desired_version),
      certificate_fingerprint = .cops_mig_str(a$certificate_fingerprint),
      machine_id_hash = .cops_mig_str(a$machine_id_hash),
      product_uuid = .cops_mig_str(a$product_uuid),
      serial = .cops_mig_str(a$serial),
      lifecycle_state = .cops_mig_str(a$lifecycle_state),
      agent_state = .cops_mig_str(a$status),
      last_seen = .cops_mig_str(a$last_seen),
      active_aliases = paste(active_al, collapse = " "),
      inactive_aliases = paste(inactive_al, collapse = " "),
      migration_class = cls$class,
      migration_state = cls$migration_state,
      recommendation = cls$recommendation,
      evidence = cls$evidence,
      stringsAsFactors = FALSE, check.names = FALSE)
  }
  df <- do.call(rbind, rows)
  df[order(df$migration_class, df$inventory_name), , drop = FALSE]
}

#' asset_id -> classification map for UI columns/dots (single DB read).
cops_migration_class_map <- function(con = NULL, now = Sys.time()) {
  rep <- tryCatch(cops_migration_report(con = con, now = now),
                  error = function(e) NULL)
  if (is.null(rep) || !nrow(rep)) return(list())
  m <- list()
  for (i in seq_len(nrow(rep))) {
    m[[rep$asset_id[i]]] <- list(
      class = rep$migration_class[i],
      state = rep$migration_state[i],
      recommendation = rep$recommendation[i])
  }
  m
}

#' Summary counts by class — for banners/KPIs.
cops_migration_summary <- function(con = NULL, now = Sys.time()) {
  rep <- tryCatch(cops_migration_report(con = con, now = now),
                  error = function(e) NULL)
  if (is.null(rep) || !nrow(rep)) {
    return(list(total = 0L, by_class = list(), needs_review = 0L))
  }
  tab <- table(rep$migration_class)
  review <- sum(rep$migration_class %in%
    c("DUPLICATE_RECORD_SUSPECTED", "CERTIFICATE_MISMATCH",
      "AGENT_PARTIALLY_MIGRATED", "AGENT_NOT_HEARTBEATING",
      "REQUIRES_OPERATOR_REVIEW", "STRONG_MATCH_RENAME_AVAILABLE"))
  list(total = nrow(rep),
       by_class = as.list(tab),
       needs_review = review)
}

#' Pill kind for a migration class (UI).
cops_migration_class_kind <- function(class) {
  switch(tolower(class %||% ""),
    clean = "good",
    retired = "neutral",
    agent_not_installed = "neutral",
    legacy_name_only = "info",
    strong_match_rename_available = "info",
    agent_partially_migrated = "warn",
    agent_not_heartbeating = "warn",
    duplicate_record_suspected = "bad",
    certificate_mismatch = "bad",
    requires_operator_review = "warn",
    "neutral")
}
