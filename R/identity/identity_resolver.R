# R/identity/identity_resolver.R — canonical identity resolution.
#
# Single entry point every subsystem uses to map a user-supplied name
# (inventory hostname, UI selection, Slurm name, IP, alias) to a canonical
# asset.  Resolution order, strictest first:
#
#   1. asset_id direct hit
#   2. Agent Registry aliases (agent-reported + correlated)
#   3. authoritative Slurm identity aliases (already in the registry)
#   4. inventory aliases (racks.csv: hostname/ssh_host/slurm_name)
#   5. merged-snapshot keys
#
# There is no naming-convention tier: hostname strings are never transformed
# to guess identity.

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
  NULL
}

#' Inventory alias lookup across racks.csv identity columns.
cops_identity_inventory_lookup <- function(name, racks = NULL) {
  racks <- racks %||% tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !is.data.frame(racks) || nrow(racks) == 0L) return(NULL)
  lname <- tolower(name)
  for (col in c("hostname", "ssh_host", "slurm_name")) {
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

# ---------------------------------------------------------------------------
# Field resolvers used by runtime paths
# ---------------------------------------------------------------------------

#' Authoritative Slurm NodeName for an asset — scheduler fact only.
#'
#' Order: registry slurm_name -> slurm identity-map alias -> inventory
#' slurm_name column.  Returns the input unchanged when nothing is known —
#' names are never transformed to guess a Slurm name.
cops_identity_slurm_name <- function(name, nodes = NULL, racks = NULL) {
  res <- cops_resolve_asset(name, nodes = nodes, racks = racks)
  if (!is.null(res$asset)) {
    sn <- cops_registry_str(res$asset$slurm_name)
    if (!is.na(sn)) return(sn)
  }
  inv <- if (!is.null(res)) res$inventory else
    cops_identity_inventory_lookup(name, racks)
  sn <- as.character(inv$slurm_name %||% "")[1L]
  if (nzchar(sn) && !is.na(sn)) return(sn)
  name
}

#' Verified SSH route for an asset — never derived from a Slurm name.
#'
#' Order: registry ssh_host -> inventory ssh_host -> COMPAT
#' (canonical name as-is, logged).
cops_identity_ssh_host <- function(name, nodes = NULL, racks = NULL) {
  res <- cops_resolve_asset(name, nodes = nodes, racks = racks)
  if (!is.null(res$asset)) {
    sh <- cops_registry_str(res$asset$ssh_host)
    if (!is.na(sh)) return(sh)
  }
  inv <- if (!is.null(res)) res$inventory else
    cops_identity_inventory_lookup(name, racks)
  for (f in c("ssh_host", "hostname")) {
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
