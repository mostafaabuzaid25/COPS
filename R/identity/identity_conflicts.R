# R/identity/identity_conflicts.R — surface identity disagreements.
#
# A conflict is recorded whenever a configured/locked value disagrees with
# an authoritative or higher-confidence discovered value.  Nothing is
# silently overwritten — the operator sees the conflict and resolves it.

if (!exists("%||%")) `%||%` <- function(a, b) if (is.null(a)) b else a

#' Record (or refresh) an identity conflict.
cops_identity_conflict_upsert <- function(asset_id, field, configured,
                                          discovered, source, con = NULL) {
  configured <- cops_registry_str(configured)
  discovered <- cops_registry_str(discovered)
  if (is.na(discovered) || identical(configured, discovered)) {
    return(invisible(FALSE))
  }
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  now <- cops_registry_now()
  cops_registry_exec(con,
    "INSERT INTO identity_conflicts
       (asset_id, field, configured_value, discovered_value, source,
        status, first_seen, last_seen)
     VALUES (?, ?, ?, ?, ?, 'open', ?, ?)
     ON CONFLICT(asset_id, field, configured_value, discovered_value)
     DO UPDATE SET last_seen = excluded.last_seen,
                   status = CASE WHEN identity_conflicts.status = 'resolved'
                                 THEN 'reopened' ELSE identity_conflicts.status
                             END",
    list(asset_id, field, configured, discovered, source, now, now))
  # Mark the asset so the fleet table can badge it.
  cops_registry_upsert_asset(
    list(asset_id = asset_id, status = "identity_conflict"), con)
  invisible(TRUE)
}

#' List conflicts (optionally filtered).
cops_identity_conflicts_list <- function(status = NULL, asset_id = NULL,
                                         con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  sql <- paste0(
    "SELECT c.*, a.inventory_name, a.os_hostname FROM identity_conflicts c ",
    "LEFT JOIN assets a ON a.asset_id = c.asset_id WHERE 1=1")
  params <- list()
  if (!is.null(status)) {
    sql <- paste0(sql, " AND c.status = ?"); params <- c(params, list(status))
  }
  if (!is.null(asset_id)) {
    sql <- paste0(sql, " AND c.asset_id = ?")
    params <- c(params, list(asset_id))
  }
  sql <- paste0(sql, " ORDER BY c.last_seen DESC")
  cops_registry_query(con, sql, params)
}

#' Resolve a conflict.
#'
#' @param resolution "accept_discovered" (write discovered value into the
#'   field), "keep_configured" (lock configured value), or "dismiss".
cops_identity_conflict_resolve <- function(id, resolution, actor = "",
                                           con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(
    con, "SELECT * FROM identity_conflicts WHERE id = ?", list(id))
  if (nrow(df) == 0L) return(FALSE)
  c <- as.list(df[1L, ])
  now <- cops_registry_now()
  if (identical(resolution, "accept_discovered")) {
    upd <- list(asset_id = c$asset_id)
    upd[[c$field]] <- c$discovered_value
    cops_registry_upsert_asset(upd, con)
    cops_registry_provenance_set(c$asset_id, c$field, c$discovered_value,
                                sprintf("conflict-resolution:%s", actor),
                                "authoritative", con)
  } else if (identical(resolution, "keep_configured")) {
    cops_registry_provenance_set(c$asset_id, c$field, c$configured_value,
                                sprintf("conflict-resolution:%s", actor),
                                "locked", con)
  }
  cops_registry_exec(con,
    "UPDATE identity_conflicts SET status = 'resolved', resolved_at = ?,
     resolution = ? WHERE id = ?",
    list(now, resolution, id))
  # Recompute asset status if no open conflicts remain.
  open <- cops_registry_query(con,
    "SELECT COUNT(*) n FROM identity_conflicts
     WHERE asset_id = ? AND status IN ('open','reopened')",
    list(c$asset_id))
  if (open$n[1L] == 0L) {
    cops_registry_upsert_asset(
      list(asset_id = c$asset_id, status = "registered"), con)
  }
  TRUE
}
