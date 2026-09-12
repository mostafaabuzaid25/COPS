# R/identity/identity_resolver.R — canonical identity resolution.
#
# Single entry point every subsystem uses to map a user-supplied name
# (inventory hostname, UI selection, Slurm name, IP, alias) to a canonical
# asset.  Resolution order, strictest first:
#
#   1. asset_id direct hit
#   2. Agent Registry aliases (agent-reported + correlated)
#   3. authoritative Slurm identity aliases (already in the registry)
#   4. inventory aliases (racks.csv: hostname/high_bw/low_bw/ssh_host/slurm_name)
#   5. merged-snapshot keys
#   6. COMPATIBILITY naming-convention transforms (cops_slurm_name /
#      cops_legacy_name) — logged to compat_fallbacks so remaining
#      dependencies are measurable and the heuristics can later be removed.
#
# Naming-convention functions are never authoritative — they are a fallback
# for unmigrated nodes only, and every use is recorded.

if (!exists("%||%")) `%||%` <- function(a, b) if (is.null(a)) b else a

# ---------------------------------------------------------------------------
# Core resolution
# ---------------------------------------------------------------------------

#' Resolve a name to a canonical asset reference.
#'
#' @return list(asset_id, canonical_name, source, asset) or NULL.
#'   `canonical_name` is the inventory_name when known, else the input.
#'   `source` records which tier matched: "asset_id", "registry_alias",
#'   "inventory", "snapshot", "compat_transform".
cops_resolve_asset <- function(name, nodes = NULL, racks = NULL,
                               con = NULL) {
  name <- trimws(as.character(name %||% ""))[1L]
  if (!nzchar(name) || name == "NA") return(NULL)

  own <- is.null(con)
  con <- tryCatch({
    c <- if (is.null(con)) cops_registry_db() else con
    cops_registry_init(c); c
  }, error = function(e) NULL)
  on.exit(if (own && !is.null(con)) cops_registry_close(con))

  # 1. asset_id direct
  if (!is.null(con)) {
    asset <- tryCatch(cops_registry_get_asset(name, con),
                      error = function(e) NULL)
    if (!is.null(asset)) {
      return(list(asset_id = asset$asset_id,
                  canonical_name = cops_registry_str(asset$inventory_name) %||% name,
                  source = "asset_id", asset = asset))
    }
    # 2. registry aliases (agent-reported + slurm + validated inventory)
    hit <- tryCatch(cops_registry_alias_lookup(name, con),
                    error = function(e) NULL)
    if (!is.null(hit)) {
      asset <- tryCatch(cops_registry_get_asset(hit$asset_id, con),
                        error = function(e) NULL)
      return(list(asset_id = hit$asset_id,
                  canonical_name = cops_registry_str(
                    (asset %||% list())$inventory_name) %||% name,
                  source = "registry_alias", asset = asset))
    }
  }

  # 4. inventory aliases (racks.csv) — attach the registry asset when one
  # already exists under this inventory_name so discovered fields resolve.
  inv <- cops_identity_inventory_lookup(name, racks)
  if (!is.null(inv)) {
    asset <- NULL
    if (!is.null(con)) {
      rows <- tryCatch(
        cops_registry_find_asset("inventory_name",
                                 as.character(inv$hostname), con),
        error = function(e) NULL)
      if (length(rows)) asset <- rows[[1]]
    }
    return(list(asset_id = if (!is.null(asset)) asset$asset_id else NA_character_,
                canonical_name = inv$hostname,
                source = "inventory", asset = asset,
                inventory = inv))
  }

  # 5. merged-snapshot keys
  if (!is.null(nodes) && is.list(nodes) && name %in% names(nodes)) {
    return(list(asset_id = NA_character_, canonical_name = name,
                source = "snapshot", asset = NULL))
  }

  # 6. COMPATIBILITY ONLY — legacy transforms, logged.
  compat <- cops_identity_compat_resolve(name, nodes = nodes, racks = racks,
                                         con = con)
  if (!is.null(compat)) return(compat)
  NULL
}

#' Inventory alias lookup across racks.csv identity columns.
cops_identity_inventory_lookup <- function(name, racks = NULL) {
  racks <- racks %||% tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !is.data.frame(racks) || nrow(racks) == 0L) return(NULL)
  lname <- tolower(name)
  for (col in c("hostname", "high_bw", "low_bw", "ssh_host", "slurm_name")) {
    if (!col %in% names(racks)) next
    vals <- tolower(trimws(as.character(racks[[col]])))
    hit <- which(vals == lname & !is.na(vals) & nzchar(vals))[1L]
    if (!is.na(hit)) {
      row <- as.list(racks[hit, , drop = FALSE])
      row$hostname <- as.character(row$hostname %||% name)
      return(row)
    }
  }
  NULL
}

#' COMPATIBILITY-ONLY legacy transform resolution.
#'
#' Uses cops_slurm_name()/cops_legacy_name() ONLY to probe whether the
#' transformed form exists in inventory/snapshot — the transform output is
#' never trusted as an identity, only as a lookup key, and every hit is
#' recorded in compat_fallbacks.
cops_identity_compat_resolve <- function(name, nodes = NULL, racks = NULL,
                                         con = NULL) {
  candidates <- unique(c(name,
    tryCatch(cops_slurm_name(name), error = function(e) name),
    tryCatch(cops_legacy_name(name), error = function(e) name)))
  candidates <- setdiff(candidates[nzchar(candidates)], name)
  for (cand in candidates) {
    inv <- cops_identity_inventory_lookup(cand, racks)
    if (!is.null(inv)) {
      tryCatch(cops_registry_compat_hit("inventory_alias", name,
                                        inv$hostname, con),
               error = function(e) NULL)
      return(list(asset_id = NA_character_,
                  canonical_name = inv$hostname,
                  source = "compat_transform", asset = NULL,
                  inventory = inv))
    }
    if (!is.null(nodes) && is.list(nodes) && cand %in% names(nodes)) {
      tryCatch(cops_registry_compat_hit("snapshot_key", name, cand, con),
               error = function(e) NULL)
      return(list(asset_id = NA_character_, canonical_name = cand,
                  source = "compat_transform", asset = NULL))
    }
  }
  NULL
}

# ---------------------------------------------------------------------------
# Field resolvers used by runtime paths
# ---------------------------------------------------------------------------

#' Authoritative Slurm NodeName for an asset.
#'
#' Order: registry slurm_name -> slurm identity-map alias -> COMPAT
#' cops_slurm_name() transform (logged).
cops_identity_slurm_name <- function(name, nodes = NULL, racks = NULL) {
  res <- cops_resolve_asset(name, nodes = nodes, racks = racks)
  if (!is.null(res$asset)) {
    sn <- cops_registry_str(res$asset$slurm_name)
    if (!is.na(sn)) return(sn)
  }
  if (!is.null(res) && identical(res$source, "compat_transform")) {
    # Resolution itself was a transform hit; canonical is the slurm-side form
    # only when it matched a slurm_name column.
    inv <- res$inventory %||% list()
    sn <- as.character(inv$slurm_name %||% "")[1L]
    if (!is.na(sn) && nzchar(sn)) return(sn)
  }
  # COMPAT fallback — transform (this is what we're migrating away from).
  sn <- tryCatch(cops_slurm_name(name), error = function(e) name)
  if (!identical(sn, name)) {
    tryCatch(cops_registry_compat_hit("slurm_name", name, sn),
             error = function(e) NULL)
    message("cops-identity: slurm_name compat transform used for '", name,
            "' -> '", sn, "' (register an agent/Slurm identity map to "
            , "eliminate this fallback)")
  }
  sn
}

#' Verified SSH route for an asset — never derived from a Slurm name.
#'
#' Order: registry ssh_host -> inventory ssh_host -> high_bw -> COMPAT
#' (canonical name as-is, logged).
cops_identity_ssh_host <- function(name, nodes = NULL, racks = NULL) {
  res <- cops_resolve_asset(name, nodes = nodes, racks = racks)
  if (!is.null(res$asset)) {
    sh <- cops_registry_str(res$asset$ssh_host)
    if (!is.na(sh)) return(sh)
  }
  inv <- if (!is.null(res)) res$inventory else
    cops_identity_inventory_lookup(name, racks)
  for (f in c("ssh_host", "high_bw", "hostname")) {
    v <- as.character(inv[[f]] %||% "")[1L]
    if (nzchar(v) && !is.na(v)) return(v)
  }
  canon <- res$canonical_name %||% name
  canon
}

#' Authoritative cluster membership — no prefix guessing once discovery ran.
#'
#' Order: registry cluster -> slurm map cluster -> inventory cluster ->
#' COMPAT prefix heuristics (delegated to cops_node_cluster, logged there).
cops_identity_cluster <- function(name, node_clusters = NULL, racks = NULL) {
  res <- cops_resolve_asset(name, racks = racks)
  if (!is.null(res$asset)) {
    cl <- cops_registry_str(res$asset$cluster)
    if (!is.na(cl)) return(cl)
  }
  if (!is.null(res) && !is.null(res$inventory)) {
    cl <- as.character(res$inventory$cluster %||% "")[1L]
    if (nzchar(cl) && !is.na(cl)) return(cl)
  }
  NULL
}

# ---------------------------------------------------------------------------
# Bulk helpers
# ---------------------------------------------------------------------------

#' Register the verified ssh_host on an asset (COPS-side reachability result).
cops_identity_set_ssh_route <- function(asset_id, ssh_host, ssh_port = 22L,
                                        source = "agent+cops-validation") {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  cops_registry_upsert_asset(
    list(asset_id = asset_id, ssh_host = ssh_host,
         ssh_port = as.integer(ssh_port)), con)
  cops_registry_provenance_set(asset_id, "ssh_host", ssh_host, source,
                              "verified", con)
  cops_registry_add_alias(asset_id, ssh_host, source, "verified", con)
  invisible(asset_id)
}
