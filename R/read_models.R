# =============================================================================
# R/read_models.R — normalized read models + paginated API handlers
# =============================================================================
#
# racks.csv remains the operator-authored desired state; inventory_rows is
# its indexed SQLite projection (schema v9).  Refresh triggers:
#   - cops_inventory_write() / cops_inventory_identity_commit() post-write
#   - lazily on API read when the file revision changed (mtime+size gate,
#     sha256 on change — same-second/same-size rewrites still detected)
#
# Every list handler projects a summary row only (Part 10) — hardware,
# SEL, topology, aliases stay on detail endpoints.

# --- inventory read model ----------------------------------------------------

#' Cheap revision probe: mtime+size first, sha256 only when those moved.
#' Keeps the per-request freshness check subprocess-free; identical
#' content rewrites reuse the cached revision.
.cops_inv_rev_cache <- new.env(parent = emptyenv())

cops_inventory_revision_fast <- function(path) {
  fi <- if (nzchar(path %||% "") && file.exists(path))
    file.info(path) else NULL
  stamp <- if (is.null(fi)) "missing" else
    sprintf("%s:%s", fi$mtime, fi$size)
  c <- .cops_inv_rev_cache
  if (identical(c$stamp, stamp) && !is.null(c$rev)) return(c$rev)
  rev <- cops_inventory_revision(path)
  c$stamp <- stamp; c$rev <- rev
  rev
}

#' Rebuild inventory_rows from racks.csv inside one short transaction.
#' Safe to call on every write; a refresh that sees an unchanged revision
#' is a no-op.  Returns the stored revision.
cops_inventory_rows_refresh <- function(path = NULL, con = NULL,
                                        force = FALSE) {
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  rev <- cops_inventory_revision_fast(path)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cur <- tryCatch(DBI::dbGetQuery(con,
    "SELECT COALESCE(MAX(source_revision),'') r FROM inventory_rows")$r[1],
    error = function(e) "")
  if (!force && nzchar(rev) && identical(rev, cur)) return(invisible(rev))
  frame <- tryCatch(cops_inventory_frame(path), error = function(e) NULL)
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, "DELETE FROM inventory_rows")
    if (!is.null(frame) && nrow(frame)) {
      # Batch insert — one prepared statement, column-wise params
      # (single implicit execute-many), not per-row commits.
      now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
      colv <- function(nm) {
        v <- frame[[nm]]
        if (is.null(v)) rep("", nrow(frame)) else as.character(v)
      }
      DBI::dbExecute(con,
        "INSERT INTO inventory_rows
           (hostname, bmc_ip, rack, ru, height, profile, cluster,
            asset_id, source_revision, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        params = list(
          colv("hostname"), colv("bmc_ip"), colv("rack"), colv("ru"),
          colv("height"), colv("profile"), colv("cluster"),
          colv("agent_asset_id"),
          rep(rev, nrow(frame)), rep(now, nrow(frame))))
    }
  })
  invisible(rev)
}

cops_inventory_rows_revision <- function(ctx = NULL) {
  rev <- ctx_time("db", {
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    tryCatch(DBI::dbGetQuery(con,
      "SELECT COALESCE(MAX(source_revision),'') r FROM inventory_rows")$r[1],
      error = function(e) "")
  })
  if (!is.null(ctx)) ctx$inventory_revision <- rev
  rev
}

# --- assets list -------------------------------------------------------------

# Sort whitelist (Part 9): client-facing name -> materialized sort
# expression built on base columns.  Cursor values come back via the
# materialized _k aliases so COALESCE ordering stays consistent.
# Whitelisted sort map — exprs are RAW column references (NULLs preserved)
# so the pagination framework's NULLS LAST ordering applies; `nullable`
# flags the columns where NULL is a real value.  The hostname chain keeps
# its fallback COALESCE because asset_id makes it non-NULL by definition.
COPS_ASSET_SORTS <- list(
  hostname = list(expr = "COALESCE(canonical_hostname, os_hostname,
                                   inventory_name, asset_id)",
                  nullable = FALSE),
  last_seen = list(expr = "last_seen", nullable = TRUE),
  inventory_state = list(expr = "inventory_state", nullable = TRUE),
  identity_state = list(expr = "identity_state", nullable = TRUE),
  profile = list(expr = "profile", nullable = TRUE),
  rack = list(expr = "rack", nullable = TRUE),
  ru = list(expr = "CAST(ru AS INTEGER)", nullable = TRUE),
  lifecycle_state = list(expr = "lifecycle_state", nullable = TRUE)
)

cops_assets_where <- function(params) {
  wh <- character(0); pr <- list()
  add <- function(clause, ...) {
    vals <- list(...)
    wh <<- c(wh, clause); pr <<- c(pr, vals)
  }
  for (f in c("inventory_state", "identity_state", "profile",
              "desired_profile", "profile_mode", "lifecycle_state",
              "rack", "cluster")) {
    v <- params[[f]]
    if (!is.null(v) && nzchar(v))
      add(sprintf("COALESCE(%s,'') = ?", f), as.character(v)[1L])
  }
  if (!is.null(params$online)) {
    on <- tolower(as.character(params$online)[1L])
    cutoff <- format(Sys.time() - 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
    if (on %in% c("1", "true", "yes"))
      add("last_seen IS NOT NULL AND last_seen > ?", cutoff)
    else if (on %in% c("0", "false", "no"))
      add("(last_seen IS NULL OR last_seen <= ?)", cutoff)
  }
  if (!is.null(params$q) && nzchar(params$q)) {
    like <- paste0("%", gsub("([%_])", "\\\\\\1", params$q), "%")
    add(paste0("(canonical_hostname LIKE ? ESCAPE '\\' OR ",
               "os_hostname LIKE ? ESCAPE '\\' OR ",
               "inventory_name LIKE ? ESCAPE '\\' OR ",
               "bmc_ip LIKE ? ESCAPE '\\' OR ",
               "agent_bmc_ip LIKE ? ESCAPE '\\')"),
        like, like, like, like, like)
  }
  list(clause = paste(wh, collapse = " AND "), params = pr)
}

cops_api_assets_list <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  ctx_time("db", cops_inventory_rows_refresh(con = con))
  w <- cops_assets_where(params)
  sort_name <- cops_or_dash(params$sort, "hostname")
  if (!(sort_name %in% names(COPS_ASSET_SORTS)))
    sort_name <- "hostname"
  dir <- if (identical(tolower(cops_or_dash(params$direction, "asc")),
                     "desc")) "desc" else "asc"
  inner_where <- if (nzchar(w$clause)) paste0(" WHERE ", w$clause) else ""
  inner <- sprintf(
    paste0("SELECT asset_id, canonical_hostname, os_hostname, ",
           "inventory_name, bmc_ip, agent_bmc_ip, inventory_state, ",
           "identity_state, profile, desired_profile, profile_mode, ",
           "status AS agent_state, lifecycle_state, agent_version, ",
           "rack, ru, height, last_seen, last_reconciled_at, ",
           "%s AS _k1 FROM assets%s"),
    COPS_ASSET_SORTS[[sort_name]]$expr, inner_where)
  page <- ctx_time("db", cops_paginate(
    con, select = "*", from = sprintf("(%s)", inner),
    where = "", params = w$params,
    sort_exprs = c("_k1", "asset_id"), dirs = c(dir, "asc"),
    cursor_fields = c("_k1", "asset_id"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(COPS_ASSET_SORTS[[sort_name]]$nullable, FALSE)))
  rows <- lapply(seq_len(nrow(page$rows)), function(i) {
    r <- as.list(page$rows[i, , drop = FALSE])
    r$`_k1` <- NULL
    lapply(r, function(v) if (length(v) == 0L || all(is.na(v))) NA else v)
  })
  cops_api_ok(ctx, rows, page = list(
    limit = page$limit, has_more = page$has_more,
    next_cursor = if (is.na(page$next_cursor)) NULL else page$next_cursor))
}

cops_api_asset_detail <- function(params, actor, ctx, captures) {
  aid <- captures[[1L]]
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  a <- ctx_time("db", cops_registry_get_asset(aid, con))
  if (is.null(a))
    return(cops_api_error(ctx, 404L, "not_found", "unknown asset"))
  out <- ctx_time("db", {
    cols <- intersect(names(a), c(
      "asset_id", "agent_id", "canonical_hostname", "os_hostname", "fqdn",
      "inventory_name", "bmc_ip", "agent_bmc_ip", "bmc_ip_source",
      "bmc_ip_detected_at", "inventory_state", "identity_state", "profile",
      "detected_profile", "desired_profile", "profile_mode",
      "profile_source", "status", "lifecycle_state", "agent_version",
      "rack", "ru", "height", "cluster", "last_seen", "created_at",
      "updated_at", "last_reconciled_at", "canonical_id"))
    lapply(a[cols], function(v)
      if (length(v) == 0L || all(is.na(v))) NA else as.character(v))
  })
  if (is.null(out))
    return(cops_api_error(ctx, 404L, "not_found", "unknown asset"))
  cops_api_ok(ctx, out)
}

# --- inventory ---------------------------------------------------------------

cops_api_inventory_list <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  rev <- ctx_time("db", cops_inventory_rows_refresh(con = con))
  ctx$inventory_revision <- rev
  wh <- character(0); pr <- list()
  for (f in c("rack", "profile", "cluster")) {
    v <- params[[f]]
    if (!is.null(v) && nzchar(v)) {
      wh <- c(wh, sprintf("COALESCE(%s,'') = ?", f))
      pr <- c(pr, list(as.character(v)[1L]))
    }
  }
  if (!is.null(params$state) && nzchar(params$state)) {
    st <- as.character(params$state)[1L]
    if (identical(st, "conflict"))
      wh <- c(wh, paste0("hostname IN (SELECT canonical_hostname FROM ",
                         "assets WHERE identity_state='conflict')"))
    # other states are registry-side; inventory_rows stays desired-state
  }
  if (!is.null(params$q) && nzchar(params$q)) {
    like <- paste0("%", gsub("([%_])", "\\\\\\1", params$q), "%")
    wh <- c(wh, "(hostname LIKE ? ESCAPE '\\' OR bmc_ip LIKE ? ESCAPE '\\')")
    pr <- c(pr, list(like, like))
  }
  page <- ctx_time("db", cops_paginate(
    con,
    select = "row_id, asset_id, hostname, bmc_ip, rack, ru, height,
              profile, cluster, source_revision, updated_at",
    from = "inventory_rows",
    where = paste(wh, collapse = " AND "), params = pr,
    sort_exprs = c("hostname", "row_id"), dirs = c("asc", "asc"),
    cursor_fields = c("hostname", "row_id"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(TRUE, FALSE)))
  rows <- lapply(seq_len(nrow(page$rows)), function(i)
    lapply(as.list(page$rows[i, , drop = FALSE]), function(v)
      if (length(v) == 0L || all(is.na(v))) NA else v))
  cops_api_ok(ctx, rows, page = list(
    limit = page$limit, has_more = page$has_more,
    next_cursor = if (is.na(page$next_cursor)) NULL else page$next_cursor))
}

# --- jobs --------------------------------------------------------------------

cops_api_jobs_list <- function(params, actor, ctx, captures = list()) {
  con <- cops_job_db()
  on.exit(cops_registry_close(con))
  wh <- character(0); pr <- list()
  for (f in c("state", "status", "actor")) {
    v <- params[[f]]
    if (!is.null(v) && nzchar(v)) {
      wh <- c(wh, sprintf("COALESCE(%s,'') = ?", f))
      pr <- c(pr, list(as.character(v)[1L]))
    }
  }
  # `type` accepts either column spelling — job_type is the v2 field.
  if (!is.null(params$type) && nzchar(params$type)) {
    wh <- c(wh, "COALESCE(job_type, type, '') = ?")
    pr <- c(pr, list(as.character(params$type)[1L]))
  }
  if (!is.null(params$asset_id) && nzchar(params$asset_id)) {
    wh <- c(wh, "COALESCE(asset_id, target, '') = ?")
    pr <- c(pr, list(as.character(params$asset_id)[1L]))
  }
  if (!is.null(params$from) && nzchar(params$from)) {
    wh <- c(wh, "COALESCE(created_at,'') >= ?")
    pr <- c(pr, list(as.character(params$from)[1L]))
  }
  if (!is.null(params$to) && nzchar(params$to)) {
    wh <- c(wh, "COALESCE(created_at,'') <= ?")
    pr <- c(pr, list(as.character(params$to)[1L]))
  }
  page <- ctx_time("db", cops_paginate(
    con,
    select = "id, job_id, parent_job_id, job_type, type, target,
              asset_id, actor, status, state, stage, progress,
              progress_done, progress_total, message, error_code,
              created_at, started_at, updated_at, finished_at,
              completed_at",
    from = "jobs",
    where = paste(wh, collapse = " AND "), params = pr,
    sort_exprs = c("created_at", "id"), dirs = c("desc", "desc"),
    cursor_fields = c("created_at", "id"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(TRUE, FALSE)))
  rows <- lapply(seq_len(nrow(page$rows)), function(i)
    lapply(as.list(page$rows[i, , drop = FALSE]), function(v)
      if (length(v) == 0L || all(is.na(v))) NA else v))
  cops_api_ok(ctx, rows, page = list(
    limit = page$limit, has_more = page$has_more,
    next_cursor = if (is.na(page$next_cursor)) NULL else page$next_cursor))
}

cops_api_job_detail <- function(params, actor, ctx, captures) {
  jid <- captures[[1L]]
  con <- cops_job_db(); on.exit(cops_registry_close(con))
  j <- ctx_time("db", DBI::dbGetQuery(con,
    "SELECT * FROM jobs WHERE job_id = ? OR id = ? LIMIT 1",
    list(jid, jid)))
  if (!nrow(j))
    return(cops_api_error(ctx, 404L, "not_found", "unknown job"))
  out <- lapply(as.list(j[1, , drop = FALSE]), function(v)
    if (length(v) == 0L || all(is.na(v))) NA else v)
  # Sanitized log tail only — the full log is never bulk-sent.
  if (!is.null(out$log)) {
    lg <- cops_job_sanitize(as.character(out$log))
    lines <- tail(strsplit(lg, "\n", fixed = TRUE)[[1L]], 200L)
    out$log_tail <- paste(lines, collapse = "\n")
    out$log <- NULL
  }
  cops_api_ok(ctx, out)
}

cops_api_job_events <- function(params, actor, ctx, captures) {
  jid <- captures[[1L]]
  con <- cops_job_db(); on.exit(cops_registry_close(con))
  exists <- ctx_time("db", DBI::dbGetQuery(con,
    "SELECT 1 FROM jobs WHERE job_id = ? OR id = ? LIMIT 1",
    list(jid, jid)))
  if (!nrow(exists))
    return(cops_api_error(ctx, 404L, "not_found", "unknown job"))
  after <- suppressWarnings(as.integer(params$after %||% 0L)[1L])
  if (is.na(after) || after < 0L) after <- 0L
  ev <- ctx_time("db", cops_job_events_after(
    jid, after = after, limit = params$limit %||% 200L, con = con))
  rows <- lapply(seq_len(nrow(ev)), function(i) {
    r <- as.list(ev[i, , drop = FALSE])
    pl <- tryCatch(jsonlite::fromJSON(r$payload_json,
                                      simplifyVector = FALSE),
                   error = function(e) NULL)
    list(id = r$id, event = cops_or_dash(r$event_type, "progress"),
         stage = r$stage, message = r$message, data = pl,
         created_at = r$created_at)
  })
  last_id <- if (nrow(ev)) ev$id[nrow(ev)] else after
  cops_api_ok(ctx, rows, page = list(
    limit = as.integer(min(params$limit %||% 200L, 1000L)),
    has_more = nrow(ev) == min(params$limit %||% 200L, 1000L),
    next_cursor = as.character(last_id)))
}

# --- profile jobs + identity history -----------------------------------------

cops_api_profile_jobs <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  wh <- character(0); pr <- list()
  for (f in c("asset_id", "state", "desired_profile", "group_id")) {
    v <- params[[f]]
    if (!is.null(v) && nzchar(v)) {
      wh <- c(wh, sprintf("COALESCE(%s,'') = ?", f))
      pr <- c(pr, list(as.character(v)[1L]))
    }
  }
  if (!is.null(params$from) && nzchar(params$from)) {
    wh <- c(wh, "COALESCE(created_at,'') >= ?")
    pr <- c(pr, list(as.character(params$from)[1L]))
  }
  if (!is.null(params$to) && nzchar(params$to)) {
    wh <- c(wh, "COALESCE(created_at,'') <= ?")
    pr <- c(pr, list(as.character(params$to)[1L]))
  }
  page <- ctx_time("db", cops_paginate(
    con, select = "*", from = "profile_jobs",
    where = paste(wh, collapse = " AND "), params = pr,
    sort_exprs = c("created_at", "job_id"), dirs = c("desc", "desc"),
    cursor_fields = c("created_at", "job_id"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(TRUE, FALSE)))
  rows <- lapply(seq_len(nrow(page$rows)), function(i)
    lapply(as.list(page$rows[i, , drop = FALSE]), function(v)
      if (length(v) == 0L || all(is.na(v))) NA else v))
  cops_api_ok(ctx, rows, page = list(
    limit = page$limit, has_more = page$has_more,
    next_cursor = if (is.na(page$next_cursor)) NULL else page$next_cursor))
}

cops_api_identity_history <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  wh <- character(0); pr <- list()
  if (!is.null(params$asset_id) && nzchar(params$asset_id)) {
    wh <- c(wh, "asset_id = ?"); pr <- list(as.character(params$asset_id)[1L])
  }
  page <- ctx_time("db", cops_paginate(
    con, select = "id, asset_id, changed_at, field, old_value, new_value,
                   source, reason, job_id",
    from = "identity_history",
    where = paste(wh, collapse = " AND "), params = pr,
    sort_exprs = c("changed_at", "id"), dirs = c("desc", "desc"),
    cursor_fields = c("changed_at", "id"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(TRUE, FALSE)))
  rows <- lapply(seq_len(nrow(page$rows)), function(i)
    lapply(as.list(page$rows[i, , drop = FALSE]), function(v)
      if (length(v) == 0L || all(is.na(v))) NA else v))
  cops_api_ok(ctx, rows, page = list(
    limit = page$limit, has_more = page$has_more,
    next_cursor = if (is.na(page$next_cursor)) NULL else page$next_cursor))
}

cops_api_asset_identity_history <- function(params, actor, ctx, captures) {
  params$asset_id <- captures[[1L]]
  cops_api_identity_history(params, actor, ctx, captures)
}

# --- dashboard summary -------------------------------------------------------

cops_api_dashboard_summary <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  ctx_time("db", cops_inventory_rows_refresh(con = con))
  s <- ctx_time("db", {
    cutoff <- format(Sys.time() - 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
    inv <- DBI::dbGetQuery(con,
      "SELECT COALESCE(inventory_state,'') s, COUNT(*) n
         FROM assets WHERE COALESCE(lifecycle_state,'active') != 'retired'
         GROUP BY s")
    idc <- DBI::dbGetQuery(con,
      "SELECT COUNT(*) n FROM assets
        WHERE identity_state = 'conflict'")$n[1]
    online <- DBI::dbGetQuery(con, sprintf(
      "SELECT COUNT(*) n FROM assets
        WHERE last_seen IS NOT NULL AND last_seen > '%s'
          AND COALESCE(lifecycle_state,'active') != 'retired'",
      cutoff))$n[1]
    profs <- DBI::dbGetQuery(con,
      "SELECT COALESCE(profile,'') p, COUNT(*) n FROM assets
        WHERE COALESCE(lifecycle_state,'active') != 'retired'
        GROUP BY p")
    total <- sum(inv$n)
    racked <- sum(inv$n[inv$s == "racked"])
    unracked <- sum(inv$n[inv$s == "unracked"])
    jobs <- tryCatch({
      jc <- cops_job_db(); on.exit(cops_registry_close(jc), add = TRUE)
      DBI::dbGetQuery(jc,
        "SELECT COALESCE(state,status,'') s, COUNT(*) n FROM jobs
          WHERE COALESCE(state,status,'') IN
            ('queued','running','RUNNING','QUEUED','waiting')
          GROUP BY s")
    }, error = function(e) NULL)
    pstate <- DBI::dbGetQuery(con,
      "SELECT COALESCE(state,'') s, COUNT(*) n FROM profile_jobs
        WHERE state NOT IN ('PROFILE_COMPLETED','PROFILE_FAILED')
        GROUP BY s")
    list(
      assets = list(
        total = total, online = online, offline = max(0, total - online),
        racked = racked, unracked = unracked,
        identity_conflict = as.integer(idc)),
      profiles = as.list(stats::setNames(profs$n, profs$p)),
      jobs = list(
        active = if (is.null(jobs)) 0L else sum(jobs$n),
        profile_open = sum(pstate$n)))
  })
  cops_api_ok(ctx, s)
}

cops_api_metrics_route <- function(params, actor, ctx, captures = list()) {
  cops_api_ok(ctx, cops_api_metrics_snapshot())
}
