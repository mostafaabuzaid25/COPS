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
# cops_inventory_revision / cops_inventory_revision_fast /
# cops_inventory_rows_refresh live in R/identity/identity_registry.R —
# the inventory_rows schema owner, sourced before every consumer
# (reconcile, read paths, API routes, headless collectors).

#' Active Inventory KPI aggregates — the header counters represent the
#' whole estate (spec Part 40), computed as one grouped scan over the
#' inventory_rows read model instead of the full CSV frame.
cops_inventory_counts <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  tryCatch(cops_inventory_rows_refresh(con = con), error = function(e)
    cops_swallow_log("inventory rows refresh", e))
  r <- tryCatch(DBI::dbGetQuery(con, paste0(
    "SELECT COUNT(*) managed, ",
    "SUM(CASE WHEN COALESCE(rack,'') != '' AND COALESCE(ru,'') != '' ",
    "         AND COALESCE(profile,'') != '' THEN 1 ELSE 0 END) complete, ",
    "COUNT(DISTINCT CASE WHEN COALESCE(rack,'') != '' THEN rack END) racks, ",
    "COUNT(DISTINCT CASE WHEN COALESCE(cluster,'') != '' ",
    "      AND cluster != '—' THEN cluster END) clusters ",
    "FROM inventory_rows")), error = function(e) NULL)
  if (is.null(r) || !nrow(r))
    return(list(managed = 0L, complete = 0L, attention = 0L,
                racks = 0L, clusters = 0L))
  .int0 <- function(x) { x <- suppressWarnings(as.integer(x));
    if (length(x) == 0L || is.na(x)) 0L else x }
  managed <- .int0(r$managed[1])
  complete <- .int0(r$complete[1])
  list(managed = managed, complete = complete,
       attention = max(0L, managed - complete),
       racks = .int0(r$racks[1]),
       clusters = .int0(r$clusters[1]))
}

#' Canonical placement counters — row properties on inventory_rows:
#' placed = rack+RU both set, not_placed = canonical row awaiting
#' placement.  There is no identity-conflict counter — identity
#' conflicts do not exist under the BMC-key model.
cops_inventory_placement_counts <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  tryCatch(cops_inventory_rows_refresh(con = con), error = function(e)
    cops_swallow_log("inventory rows refresh", e))
  r <- tryCatch(DBI::dbGetQuery(con, paste0(
    "SELECT SUM(CASE WHEN COALESCE(rack,'') != '' ",
    "                  AND COALESCE(ru,'') != '' THEN 1 ELSE 0 END) placed, ",
    "SUM(CASE WHEN COALESCE(rack,'') = '' ",
    "          OR COALESCE(ru,'') = '' THEN 1 ELSE 0 END) not_placed ",
    "FROM inventory_rows")), error = function(e) NULL)
  .int0 <- function(x) { x <- suppressWarnings(as.integer(x));
    if (length(x) == 0L || is.na(x)) 0L else x }
  list(placed = .int0(r$placed[1]),
       not_placed = .int0(r$not_placed[1]))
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

#' SQL literal quoting for the state-label CASE — the CASE embeds config
#' values (thresholds, resolved "latest") as literals because it is reused
#' across SELECT, WHERE and GROUP BY positions where one bound-param set
#' cannot be shared.  Values are deployment-controlled, never client input.
.cops_sql_quote <- function(x) {
  v <- cops_or_dash(as.character(x %||% ""), "")
  sprintf("'%s'", gsub("'", "''", v))
}

#' SQL port of cops_agent_status_label() + the cops_agent_fleet() scope
#' overlays ("Unplaced", "Retired / Inventory Present").  `col` maps a
#' logical column name to its SQL expression — for plain assets queries it
#' is the identity, for join queries it can emit COALESCE(a.x, a2.x).
#' The CASE precedence must mirror the R function EXACTLY — the JS table
#' filter sends these same label strings.
cops_state_label_case <- function(col = function(n) n) {
  th <- cops_agent_thresholds()
  fmt_cut <- function(s) .cops_sql_quote(
    format(Sys.time() - s, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  stale_cut <- fmt_cut(th$stale_sec)
  off_cut <- fmt_cut(th$offline_sec)
  cert_horizon <- .cops_sql_quote(format(Sys.time() + 30 * 86400,
    "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  latest <- .cops_sql_quote(tryCatch(cops_agent_latest_published(),
                                     error = function(e) ""))
  st <- col("status"); ls <- col("lifecycle_state")
  upd <- col("last_update_result"); cert <- col("certificate_expiry")
  seen <- col("last_seen"); dv <- col("desired_version")
  iv <- col("installed_version"); inv <- col("in_inventory")
  invp <- col("inventory_present")
  label <- paste0(
    "CASE",
    " WHEN ", st, " = 'retired' OR lower(COALESCE(", ls,
    ", 'active')) = 'retired'   THEN 'Retired'",
    " WHEN ", st, " = 'enrollment_pending' THEN 'Enrollment Pending'",
    " WHEN ", st, " IN ('inventory_only','slurm_only') THEN 'No Agent'",
    " WHEN COALESCE(", upd, ", '') IN",
    "   ('QUEUED','DISPATCHED','ACCEPTED','DOWNLOADING','INSTALLING',",
    "    'RESTARTING','VERIFYING') THEN 'Updating'",
    " WHEN COALESCE(", upd, ", '') IN ('FAILED','UNCONFIRMED','ROLLED_BACK')",
    "   THEN 'Update Failed'",
    " WHEN ", cert, " IS NOT NULL AND ", cert, " != '' AND ",
    cert, " < ", cert_horizon, " THEN 'Certificate Expiring'",
    " WHEN ", seen, " IS NOT NULL AND ", seen, " != '' AND ",
    seen, " < ", off_cut, " THEN 'Offline'",
    " WHEN ", seen, " IS NOT NULL AND ", seen, " != '' AND ",
    seen, " < ", stale_cut, " THEN 'Stale'",
    # desired_version 'latest' resolves against the published wheel set —
    # when nothing is published the want string is empty and the row is
    # never "Update Available" (matches cops_agent_status_label).
    " WHEN COALESCE(", dv, ", '') != ''",
    "   AND CASE WHEN ", dv, " = 'latest' THEN ", latest,
    "            ELSE 'x' END != ''",
    "   AND REPLACE(CASE WHEN ", dv, " = 'latest' THEN ", latest,
    "                    ELSE ", dv, " END, '-0.', '.')",
    "       != REPLACE(COALESCE(", iv, ", ''), '-0.', '.')",
    "   THEN 'Update Available'",
    " WHEN ", st, " = 'healthy' OR (", seen, " IS NOT NULL AND ",
    seen, " != '' AND ", seen, " >= ", stale_cut, ") THEN 'Healthy'",
    " ELSE 'Stale' END")
  live <- paste0("(", seen, " IS NOT NULL AND ", seen, " != '' AND ",
                 seen, " >= ", off_cut, ")")
  # in_inventory / inventory_present are TEXT columns ('0'/'1'); comparing
  # the raw value to integer 1 never matches under SQLite comparison rules
  # ('1' != 1) — every live placed asset would label 'Unplaced'. CAST first.
  unplaced <- paste0(live, " AND COALESCE(CAST(", inv,
                     " AS INTEGER), 0) != 1")
  paste0(
    "CASE",
    " WHEN ", unplaced, " AND (", label, ") NOT IN",
    "   ('Retired','Enrollment Pending','No Agent','Updating',",
    "    'Update Failed','Offline') THEN 'Unplaced'",
    # RIP checks lifecycle_state directly (not the label) — a status-only
    # 'retired' row does not qualify; mirrors cops_agent_fleet().
    " WHEN lower(COALESCE(", ls, ", '')) = 'retired'",
    "   AND COALESCE(CAST(", invp, " AS INTEGER), 0) = 1",
    "   THEN 'Retired / Inventory Present'",
    " ELSE ", label, " END")
}

#' Fleet state-label counts — the aggregate behind the Agents KPI row.
#' One grouped scan over the label CASE; no per-row hydration.
cops_fleet_label_counts <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  lbl <- cops_state_label_case()
  df <- tryCatch(DBI::dbGetQuery(con, sprintf(
    "SELECT %s AS lbl, COUNT(*) AS n FROM assets GROUP BY lbl", lbl)),
    error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(list(total = 0L, counts = list()))
  list(total = sum(df$n),
       counts = as.list(stats::setNames(df$n, df$lbl)))
}

# Sort whitelist (Part 9): client-facing name -> materialized sort
# expression built on base columns.  Cursor values come back via the
# materialized _k aliases so COALESCE ordering stays consistent.
# Whitelisted sort map — exprs are RAW column references (NULLs preserved)
# so the pagination framework's NULLS LAST ordering applies; `nullable`
# flags the columns where NULL is a real value.  The hostname chain keeps
# its fallback COALESCE because asset_id makes it non-NULL by definition.
COPS_ASSET_SORTS <- list(
  hostname = list(expr = "COALESCE(NULLIF(inventory_name,''),
                                   NULLIF(canonical_hostname,''),
                                   NULLIF(os_hostname,''), asset_id)",
                  nullable = FALSE),
  last_seen = list(expr = "last_seen", nullable = TRUE),
  profile = list(expr = "profile", nullable = TRUE),
  detected_profile = list(expr = "detected_profile", nullable = TRUE),
  profile_mode = list(expr = "profile_mode", nullable = TRUE),
  agent_version = list(expr = "agent_version", nullable = TRUE),
  rack = list(expr = "rack", nullable = TRUE),
  ru = list(expr = "CAST(ru AS INTEGER)", nullable = TRUE),
  lifecycle_state = list(expr = "lifecycle_state", nullable = TRUE),
  state = list(expr = "_state_label", nullable = FALSE)
)

#' Base-table WHERE for /api/v1/assets.  Placement vocabulary is
#' `placement=placed|not_placed`: a live agent (agent_id set) that is not
#' retired and has (or lacks) a valid inventory_rows placement per the
#' one authoritative predicate (cops_placement_exists_sql) — there is no
#' inventory_state/identity_state filter anymore.
cops_assets_where <- function(params) {
  wh <- character(0); pr <- list()
  add <- function(clause, ...) {
    vals <- list(...)
    wh <<- c(wh, clause); pr <<- c(pr, vals)
  }
  scope <- tolower(cops_or_dash(params$scope, ""))
  if (identical(scope, "agents")) {
    add("agent_id IS NOT NULL AND agent_id != ''")
  }
  plc <- tolower(cops_or_dash(params$placement, ""))
  if (identical(plc, "not_placed")) {
    add(paste0("agent_id IS NOT NULL AND agent_id != '' ",
               "AND COALESCE(lifecycle_state,'active') != 'retired' ",
               "AND NOT ", cops_placement_exists_sql("assets")))
  } else if (identical(plc, "placed")) {
    add(paste0("agent_id IS NOT NULL AND agent_id != '' ",
               "AND COALESCE(lifecycle_state,'active') != 'retired' ",
               "AND ", cops_placement_exists_sql("assets")))
  }
  for (f in c("profile",
              "desired_profile", "profile_mode", "lifecycle_state",
              "detected_profile", "update_policy", "update_channel",
              "rack", "cluster")) {
    v <- params[[f]]
    if (!is.null(v) && nzchar(v))
      add(sprintf("COALESCE(%s,'') = ?", f), as.character(v)[1L])
  }
  if (!is.null(params$installed_version) &&
      nzchar(params$installed_version))
    add("COALESCE(installed_version,'') = ?",
        as.character(params$installed_version)[1L])
  if (!is.null(params$desired_version) && nzchar(params$desired_version))
    add("COALESCE(desired_version,'') = ?",
        as.character(params$desired_version)[1L])
  if (!is.null(params$online)) {
    on <- tolower(as.character(params$online)[1L])
    cutoff <- format(Sys.time() - 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
    if (on %in% c("1", "true", "yes"))
      add("last_seen IS NOT NULL AND last_seen > ?", cutoff)
    else if (on %in% c("0", "false", "no"))
      add("(last_seen IS NULL OR last_seen <= ?)", cutoff)
  }
  q <- trimws(cops_or_dash(params$q, ""))
  if (nzchar(q)) {
    like <- paste0("%", gsub("([%_])", "\\\\\\1", q), "%")
    add(paste0("(canonical_hostname LIKE ? ESCAPE '\\' OR ",
               "os_hostname LIKE ? ESCAPE '\\' OR ",
               "inventory_name LIKE ? ESCAPE '\\' OR ",
               "fqdn LIKE ? ESCAPE '\\' OR ",
               "slurm_name LIKE ? ESCAPE '\\' OR ",
               "ssh_host LIKE ? ESCAPE '\\' OR ",
               "agent_id LIKE ? ESCAPE '\\' OR ",
               "asset_id LIKE ? ESCAPE '\\' OR ",
               "bmc_ip LIKE ? ESCAPE '\\' OR ",
               "bmc_ip_assigned LIKE ? ESCAPE '\\' OR ",
               "agent_bmc_ip LIKE ? ESCAPE '\\' OR ",
               "asset_id IN (SELECT asset_id FROM aliases ",
               "  WHERE alias LIKE ? ESCAPE '\\'))"),
        like, like, like, like, like, like, like, like, like, like,
        like, like)
  }
  list(clause = paste(wh, collapse = " AND "), params = pr)
}

cops_api_assets_list <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  ctx_time("db", cops_inventory_rows_refresh(con = con))
  w <- cops_assets_where(params)
  # The state filter matches the UI's label vocabulary — the SQL label
  # CASE is materialized in the inner query so display, filter and sort
  # all read the SAME computed value.
  state <- cops_or_dash(params$state %||% params$state_label, "")
  sort_name <- cops_or_dash(params$sort, "hostname")
  if (!(sort_name %in% names(COPS_ASSET_SORTS)))
    sort_name <- "hostname"
  dir <- if (identical(tolower(cops_or_dash(params$direction, "asc")),
                     "desc")) "desc" else "asc"
  lbl_case <- cops_state_label_case()
  inner_where <- if (nzchar(w$clause)) paste0(" WHERE ", w$clause) else ""
  inner1 <- sprintf(
    paste0("SELECT asset_id, agent_id, canonical_hostname, os_hostname, ",
           "inventory_name, fqdn, slurm_name, ssh_host, cluster, ",
           "bmc_ip, agent_bmc_ip, bmc_ip_source, ",
           "bmc_ip_assigned, bmc_ip_assigned_at, bmc_ip_assigned_by, ",
           "bmc_ip_verified_at, bmc_ip_detected_at, ",
           "profile, detected_profile, desired_profile, ",
           "profile_mode, profile_source, status AS agent_state, ",
           "lifecycle_state, agent_version, installed_version, ",
           "desired_version, update_channel, update_policy, ",
           "last_update_result, last_update_job, certificate_expiry, ",
           "certificate_serial, migration_state, in_inventory, ",
           "inventory_present, rack, ru, height, last_seen, ",
           "last_reconciled_at, canonical_id, created_at, updated_at, ",
           "(SELECT i.rack || ' / U' || i.ru FROM inventory_rows i ",
           "WHERE i.asset_id = assets.asset_id ",
           "AND COALESCE(TRIM(i.rack),'') != '' ",
           "AND COALESCE(TRIM(i.ru),'') != '' ",
           "ORDER BY i.row_id LIMIT 1) AS _inv_loc, ",
           "%s AS _state_label FROM assets%s"),
    lbl_case, inner_where)
  outer_where <- ""; outer_params <- list()
  if (nzchar(state)) {
    outer_where <- "_state_label = ?"
    outer_params <- list(state)
  }
  sort_entry <- COPS_ASSET_SORTS[[sort_name]]
  inner2 <- sprintf("SELECT *, %s AS _k1 FROM (%s)",
                    sort_entry$expr, inner1)
  page <- ctx_time("db", cops_paginate(
    con, select = "*", from = sprintf("(%s)", inner2),
    where = outer_where, params = c(w$params, outer_params),
    sort_exprs = c("_k1", "asset_id"), dirs = c(dir, "asc"),
    cursor_fields = c("_k1", "asset_id"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(sort_entry$nullable, FALSE)))
  # Vectorized row transform — the frame serializes directly to
  # array-of-objects via toJSON (NA -> null under na="null"), identical
  # wire shape to the old per-row lapply but ~10x cheaper at page size.
  rows <- page$rows
  rows$state_label <- rows$`_state_label`
  # One resolved LOCATION value (cops-ui-data-contract): the
  # authoritative inventory_rows placement wins, then the mirror;
  # no valid rack+RU renders "Unracked".
  inv_loc <- as.character(rows$`_inv_loc`)
  rk <- as.character(rows$rack); ru <- as.character(rows$ru)
  inv_ok <- !is.na(inv_loc) & nzchar(inv_loc)
  mir_ok <- !inv_ok & !is.na(rk) & nzchar(rk) & !is.na(ru) & nzchar(ru)
  rows$location <- ifelse(inv_ok, inv_loc,
    ifelse(mir_ok, paste0(rk, " / U", ru), "Unracked"))
  rows <- rows[, setdiff(names(rows),
                         c("_k1", "_state_label", "_inv_loc")),
               drop = FALSE]
  cops_api_ok(ctx, rows, page = list(
    limit = page$limit, has_more = page$has_more,
    next_cursor = if (is.na(page$next_cursor)) NULL else page$next_cursor),
    meta_extra = list(
      latest_published = tryCatch(cops_agent_latest_published(),
                                  error = function(e) "")))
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
      "bmc_ip_detected_at", "bmc_ip_assigned", "bmc_ip_assigned_at",
      "bmc_ip_assigned_by", "bmc_ip_verified_at", "profile",
      "detected_profile", "desired_profile", "profile_mode",
      "profile_source", "profile_previous", "detector_schema",
      "detection_json", "status", "lifecycle_state", "agent_version",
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

# Inventory sort whitelist — natural-hostname order comes from the stored
# hostname_nat key (zero-padded digit runs, written at refresh time) so SQL
# ORDER BY matches the historical UI order comp2 < comp10.
COPS_INVENTORY_SORTS <- list(
  hostname = list(expr = "hostname_nat", cursor = "hostname_nat",
                  nullable = FALSE),
  rack = list(expr = "rack", cursor = "rack", nullable = TRUE),
  ru = list(expr = "_ru_int", cursor = "_ru_int", nullable = TRUE),
  profile = list(expr = "profile", cursor = "profile", nullable = TRUE),
  cluster = list(expr = "cluster", cursor = "cluster", nullable = TRUE),
  agent_state = list(expr = "agent_state", cursor = "agent_state",
                     nullable = TRUE),
  updated_at = list(expr = "updated_at", cursor = "updated_at",
                    nullable = TRUE)
)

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
  # `state`/`identity_state` filters are retired — there is no identity
  # state machine under the BMC-key model.  `state` now accepts only the
  # placement vocabulary for backward callers mapping to `placement`.
  if (!is.null(params$state) && nzchar(params$state)) {
    st <- tolower(as.character(params$state)[1L])
    if (identical(st, "placed"))
      wh <- c(wh, "COALESCE(rack,'') != '' AND COALESCE(ru,'') != ''")
    else if (identical(st, "not_placed"))
      wh <- c(wh, "(COALESCE(rack,'') = '' OR COALESCE(ru,'') = '')")
  }
  # Record-health filter — the Active Inventory "Record health" select.
  # complete = physical placement + role (mirrors inv_frame semantics:
  # rack non-empty, ru present, profile non-empty).  BMC fields are
  # optional metadata and never gate completeness.
  rec <- cops_or_dash(params$record, "")
  if (identical(rec, "complete_only"))
    wh <- c(wh, "_complete = 1")
  else if (identical(rec, "incomplete_only"))
    wh <- c(wh, "_complete = 0")
  # Placement filter — canonical row property (rack+RU both set), the
  # same definition the KPIs and placement predicate use.
  plc <- cops_or_dash(params$placement, "")
  if (identical(plc, "placed"))
    wh <- c(wh, "COALESCE(rack,'') != '' AND COALESCE(ru,'') != ''")
  else if (identical(plc, "not_placed"))
    wh <- c(wh, "(COALESCE(rack,'') = '' OR COALESCE(ru,'') = '')")
  q <- trimws(cops_or_dash(params$q, ""))
  if (nzchar(q)) {
    like <- paste0("%", gsub("([%_])", "\\\\\\1", q), "%")
    wh <- c(wh, paste0("(hostname LIKE ? ESCAPE '\\' OR ",
                       "bmc_ip LIKE ? ESCAPE '\\' OR ",
                       "bmc_ip_assigned LIKE ? ESCAPE '\\' OR ",
                       "rack LIKE ? ESCAPE '\\' OR ",
                       "cluster LIKE ? ESCAPE '\\' OR ",
                       "profile LIKE ? ESCAPE '\\' OR ",
                       "asset_id LIKE ? ESCAPE '\\' OR ",
                       "agent_bmc_ip LIKE ? ESCAPE '\\')"))
    pr <- c(pr, list(like, like, like, like, like, like, like, like))
  }
  # inventory_rows joins the live registry on the projected asset_id —
  # itself BMC-derived at refresh; no hostname/alias fallback anywhere.
  inner <- paste0(
    "SELECT i.row_id, i.hostname, i.hostname_nat, i.bmc_ip, i.bmc_user, ",
    "i.bmc_check, i.rack, i.ru, CAST(NULLIF(i.ru,'') AS REAL) AS _ru_int, ",
    "i.height, i.profile, i.cluster, ",
    "i.source_revision, i.updated_at, ",
    "COALESCE(a.asset_id, i.asset_id) AS asset_id, ",
    "a.status AS agent_state, ",
    "a.agent_id AS agent_id, ",
    "a.agent_version AS agent_version, ",
    "a.last_seen AS agent_last_seen, ",
    # v16: agent_bmc_ip is ONLY the agent-reported detection (never the
    # assigned mirror); the operator assignment rides its own columns.
    "COALESCE(a.agent_bmc_ip,'') AS agent_bmc_ip, ",
    "COALESCE(a.bmc_ip_assigned,'') AS bmc_ip_assigned, ",
    "COALESCE(a.bmc_ip_assigned_by,'') AS bmc_ip_assigned_by, ",
    "COALESCE(a.bmc_ip_verified_at,'') AS bmc_ip_verified_at, ",
    "COALESCE(a.bmc_ip_detected_at,'') AS bmc_ip_detected_at, ",
    "a.profile AS agent_profile, ",
    "a.desired_profile AS desired_profile, ",
    "(CASE WHEN COALESCE(i.rack,'') != '' AND COALESCE(i.ru,'') != '' ",
    "      AND COALESCE(i.profile,'') != '' THEN 1 ELSE 0 END) ",
    "  AS _complete ",
    "FROM inventory_rows i ",
    "LEFT JOIN assets a ON a.asset_id = i.asset_id ",
    "  AND i.asset_id IS NOT NULL AND i.asset_id != ''")
  # Explicit sort param wins; without one the table's default order is
  # complete-records-first then natural hostname (the UI's "complete
  # first" record-health view).  record=all is the exception — the old
  # UI sorted that view on pure natural hostname.
  sort_name <- cops_or_dash(params$sort, "")
  if (nzchar(sort_name) && sort_name %in% names(COPS_INVENTORY_SORTS)) {
    se <- COPS_INVENTORY_SORTS[[sort_name]]
    dir <- if (identical(tolower(cops_or_dash(params$direction, "asc")),
                       "desc")) "desc" else "asc"
    sort_exprs <- c(se$expr, "hostname_nat", "row_id")
    dirs <- c(dir, "asc", "asc")
    cursor_fields <- c(se$cursor, "hostname_nat", "row_id")
    nulls <- c(se$nullable, FALSE, FALSE)
  } else if (identical(rec, "all")) {
    sort_exprs <- c("hostname_nat", "row_id")
    dirs <- c("asc", "asc")
    cursor_fields <- c("hostname_nat", "row_id")
    nulls <- c(FALSE, FALSE)
  } else {
    sort_exprs <- c("_complete", "hostname_nat", "row_id")
    dirs <- c("desc", "asc", "asc")
    cursor_fields <- c("_complete", "hostname_nat", "row_id")
    nulls <- c(FALSE, FALSE, FALSE)
  }
  page <- ctx_time("db", cops_paginate(
    con, select = "*", from = sprintf("(%s)", inner),
    where = paste(wh, collapse = " AND "), params = pr,
    sort_exprs = sort_exprs, dirs = dirs,
    cursor_fields = cursor_fields,
    cursor = params$cursor, limit = params$limit,
    null_sentinels = nulls))
  # Vectorized transform — the frame serializes directly to
  # array-of-objects via toJSON (NA -> null), identical wire shape to the
  # old per-row lapply but ~10x cheaper at page size.
  rows <- page$rows
  rows$complete <- !is.na(rows$`_complete`) & rows$`_complete` == 1
  rows <- rows[, setdiff(names(rows), c("_complete", "_ru_int")),
               drop = FALSE]
  cops_api_ok(ctx, rows, page = list(
    limit = page$limit, has_more = page$has_more,
    next_cursor = if (is.na(page$next_cursor)) NULL else page$next_cursor))
}

#' One inventory row by hostname — the edit modal resolves the operator's
#' pick server-side rather than trusting row values posted from the
#' browser.
cops_inventory_row_by_hostname <- function(hostname, con = NULL) {
  hostname <- cops_or_dash(as.character(hostname %||% "")[1L], "")
  if (!nzchar(hostname)) return(NULL)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_inventory_rows_refresh(con = con)
  # The row's live-binding key is the AGENT-reported bmc (agent_bmc_ip),
  # not the projected assigned-first bmc_ip — carry both so the edit
  # modal/snapshot can tell "operator assigned" from "agent detected".
  df <- tryCatch(cops_registry_query(con,
    paste0("SELECT i.hostname, i.rack, i.ru, i.height, i.profile, ",
           "i.bmc_ip, i.bmc_user, i.bmc_check, ",
           "COALESCE(a.asset_id, i.asset_id, '') AS asset_id, ",
           "COALESCE(a.agent_bmc_ip,'') AS agent_bmc_ip, ",
           "COALESCE(a.bmc_ip_assigned,'') AS bmc_ip_assigned, ",
           "COALESCE(a.bmc_ip_assigned_by,'') AS bmc_ip_assigned_by, ",
           "COALESCE(a.bmc_ip_verified_at,'') AS bmc_ip_verified_at, ",
           "COALESCE(a.agent_id,'') AS agent_id, ",
           "COALESCE(a.last_seen,'') AS agent_last_seen ",
           "FROM inventory_rows i ",
           "LEFT JOIN assets a ON a.asset_id = i.asset_id ",
           "WHERE i.hostname = ? LIMIT 1"),
    params = list(hostname)), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(NULL)
  as.list(df[1L, , drop = FALSE])
}

#' GET /api/v1/inventory/csv-sync — durable outbox status for the
#' canonical racks.csv path (pending/failed/processing counts, last
#' error, last successful drain).  Read-only.
cops_api_inventory_csv_sync <- function(params, actor, ctx,
                                      captures = list()) {
  st <- tryCatch(cops_csv_sync_status(NULL), error = function(e) NULL)
  if (is.null(st))
    return(cops_api_error(ctx, 503L, "unavailable",
                          "csv-sync status unavailable"))
  cops_api_ok(ctx, st)
}

#' POST /api/v1/assets/<id>/bmc — operator BMC assignment (v16).
#' Body: {"bmc_ip": "<address>", "reason": "<optional audit note>"};
#' a blank bmc_ip clears the assignment.  The route-level capability
#' (asset:bmc:manage) is re-checked inside the service so a
#' handler-registered-without-cap route can never bypass RBAC.
cops_api_asset_bmc_assign <- function(params, actor, ctx, captures) {
  aid <- captures[[1L]]
  body <- cops_api_body(ctx$req)
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          sprintf("malformed JSON body: %s",
                                  body$.__parse_error)))
  res <- tryCatch(cops_asset_bmc_assign(
    aid, body$bmc_ip, actor = actor,
    reason = cops_or_dash(body$reason, "")),
    error = function(e)
      list(ok = FALSE, code = "write_failed",
           error = conditionMessage(e)))
  if (!isTRUE(res$ok)) {
    status <- switch(cops_or_dash(res$code, ""),
      invalid_address = 400L, invalid_request = 400L,
      not_found = 404L, forbidden = 403L, conflict = 409L,
      unavailable = 503L, 500L)
    msg <- cops_or_dash(res$error, "assignment failed")
    if (!is.null(res$conflicts) && nrow(res$conflicts))
      msg <- sprintf("%s [%s]", msg, paste(sprintf(
        "%s via %s", res$conflicts$asset_id, res$conflicts$via),
        collapse = "; "))
    return(cops_api_error(ctx, status, cops_or_dash(res$code, "failed"),
                          msg))
  }
  cops_api_ok(ctx, list(asset_id = res$asset_id, bmc_ip = res$bmc_ip,
                      previous = res$previous, verified = res$verified,
                      code = res$code))
}

# --- jobs --------------------------------------------------------------------

# Job sort whitelist — the Jobs UI offers Started / Updated / Created.
# Each maps to a primary column plus a deterministic fallback chain ending
# at the rowid tiebreaker so equal timestamps never reorder between pages.
COPS_JOB_SORTS <- list(
  started = list(exprs = c("started_at", "updated_at", "id"),
                 dirs = c("desc", "desc", "desc"),
                 fields = c("started_at", "updated_at", "id"),
                 nulls = c(TRUE, TRUE, FALSE)),
  updated = list(exprs = c("updated_at", "id"),
                 dirs = c("desc", "desc"),
                 fields = c("updated_at", "id"),
                 nulls = c(TRUE, FALSE)),
  created = list(exprs = c("created_at", "id"),
                 dirs = c("desc", "desc"),
                 fields = c("created_at", "id"),
                 nulls = c(TRUE, FALSE)),
  # Text sorts COALESCE NULLs to '' so no NULLS LAST flag is needed; the
  # emitted cursor value ('' for NULL) equals the coerced sort key.
  # Multi-column coalesces carry a SELECT alias (c_user/c_type/c_status)
  # so the cursor extracts the exact expression value, never a raw leg.
  user = list(exprs = c("COALESCE(actor, requested_by, '')", "id"),
              dirs = c("asc", "asc"),
              fields = c("c_user", "id"),
              nulls = c(FALSE, FALSE)),
  # The Type column renders `type` first (job_type only when type is
  # NULL) — the sort key must match the displayed value.
  type = list(exprs = c("COALESCE(type, job_type, '')", "id"),
              dirs = c("asc", "asc"),
              fields = c("c_type", "id"),
              nulls = c(FALSE, FALSE)),
  target = list(exprs = c("COALESCE(target, '')", "id"),
                dirs = c("asc", "asc"),
                fields = c("target", "id"),
                nulls = c(FALSE, FALSE)),
  command = list(exprs = c("COALESCE(command, '')", "id"),
                 dirs = c("asc", "asc"),
                 fields = c("command", "id"),
                 nulls = c(FALSE, FALSE)),
  status = list(exprs = c("COALESCE(status, state, '')", "id"),
                dirs = c("asc", "asc"),
                fields = c("c_status", "id"),
                nulls = c(FALSE, FALSE)),
  # NULL progress coerces below 0 — sorts last under DESC (default),
  # first under ASC.
  progress = list(exprs = c("COALESCE(progress, -1)", "id"),
                  dirs = c("desc", "desc"),
                  fields = c("c_progress", "id"),
                  nulls = c(FALSE, FALSE)),
  message = list(exprs = c("COALESCE(message, '')", "id"),
                 dirs = c("asc", "asc"),
                 fields = c("message", "id"),
                 nulls = c(FALSE, FALSE))
)

cops_api_jobs_list <- function(params, actor, ctx, captures = list()) {
  con <- cops_job_db()
  on.exit(cops_registry_close(con))
  wh <- character(0); pr <- list()
  for (f in c("state", "status", "actor", "stage")) {
    v <- params[[f]]
    if (!is.null(v) && nzchar(v)) {
      wh <- c(wh, sprintf("COALESCE(%s,'') = ?", f))
      pr <- c(pr, list(as.character(v)[1L]))
    }
  }
  # Named views: active = live states, failed = non-success terminal,
  # history = every terminal state.  AND-ed with the status filter so a
  # view narrows rather than replaces a specific-state filter.
  view <- tolower(cops_or_dash(params$view, ""))
  if (view %in% c("active", "failed", "history")) {
    view_states <- switch(view,
      active  = tolower(COPS_JOB_ACTIVE_STATES),
      failed  = c("failed", "timeout", "interrupted", "partial",
                  "unconfirmed", "rolled_back"),
      history = tolower(COPS_JOB_TERMINAL_STATES))
    # status is the normalized vocabulary; rows written with only the
    # engine `state` spelling still resolve through the fallback.
    wh <- c(wh, sprintf(
      "LOWER(COALESCE(NULLIF(status,''), state, '')) IN (%s)",
      paste0("'", gsub("'", "''", view_states), "'", collapse = ",")))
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
  if (!is.null(params$parent_job_id) && nzchar(params$parent_job_id)) {
    wh <- c(wh, "COALESCE(parent_job_id,'') = ?")
    pr <- c(pr, list(as.character(params$parent_job_id)[1L]))
  }
  if (!is.null(params$from) && nzchar(params$from)) {
    wh <- c(wh, "COALESCE(created_at,'') >= ?")
    pr <- c(pr, list(as.character(params$from)[1L]))
  }
  if (!is.null(params$to) && nzchar(params$to)) {
    wh <- c(wh, "COALESCE(created_at,'') <= ?")
    pr <- c(pr, list(as.character(params$to)[1L]))
  }
  q <- trimws(cops_or_dash(params$q, ""))
  if (nzchar(q)) {
    like <- paste0("%", gsub("([%_])", "\\\\\\1", q), "%")
    wh <- c(wh, paste0("(COALESCE(target,'') LIKE ? ESCAPE '\\' OR ",
                       "COALESCE(command,'') LIKE ? ESCAPE '\\' OR ",
                       "COALESCE(message,'') LIKE ? ESCAPE '\\' OR ",
                       "COALESCE(actor,'') LIKE ? ESCAPE '\\' OR ",
                       "COALESCE(job_type, type, '') LIKE ? ESCAPE '\\' OR ",
                       "COALESCE(stage,'') LIKE ? ESCAPE '\\' OR ",
                       "COALESCE(job_id,'') LIKE ? ESCAPE '\\' OR ",
                       "COALESCE(id,'') LIKE ? ESCAPE '\\')"))
    pr <- c(pr, list(like, like, like, like, like, like, like, like))
  }
  sort_name <- cops_or_dash(params$sort, "started")
  if (!(sort_name %in% names(COPS_JOB_SORTS))) sort_name <- "started"
  se <- COPS_JOB_SORTS[[sort_name]]
  # Every sort spec is uniform-direction — normalize the whole chain to
  # the requested direction (the old gsub only converted desc->asc, so
  # asc-base sorts could never flip to desc).
  dirs <- rep(if (identical(tolower(cops_or_dash(params$direction, "")),
                            "asc")) "asc" else "desc", length(se$dirs))
  page <- ctx_time("db", cops_paginate(
    con,
    select = "id, job_id, parent_job_id, job_type, type, target,
              asset_id, actor, requested_by, status, state, stage,
              progress, progress_done, progress_total, message,
              error_code, exit_code, idempotency_key,
              created_at, started_at, updated_at, finished_at,
              completed_at,
              COALESCE(actor, requested_by, '') AS c_user,
              COALESCE(type, job_type, '') AS c_type,
              COALESCE(status, state, '') AS c_status,
              COALESCE(progress, -1) AS c_progress",
    from = "jobs",
    where = paste(wh, collapse = " AND "), params = pr,
    sort_exprs = se$exprs, dirs = dirs,
    cursor_fields = se$fields,
    cursor = params$cursor, limit = params$limit,
    null_sentinels = se$nulls))
  # The frame serializes directly to array-of-objects — NA -> null under
  # na="null", identical wire shape to a per-row list transform.
  cops_api_ok(ctx, page$rows, page = list(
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
  # Child jobs ride the detail payload — one indexed query on
  # parent_job_id instead of the old full-history scan.
  kids <- ctx_time("db", DBI::dbGetQuery(con,
    paste0("SELECT id, job_id, type, job_type, target, asset_id, actor, ",
           "status, state, stage, progress, message, created_at, ",
           "started_at, updated_at, finished_at FROM jobs ",
           "WHERE parent_job_id = ? OR parent_job_id = ? ",
           "ORDER BY started_at DESC, updated_at DESC LIMIT 250"),
    list(jid, jid)))
  # Kids serialize directly from the frame — an empty frame stays list()
  # so the wire shape ({}) matches the old per-row transform exactly.
  out$children <- if (nrow(kids)) kids else list()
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

# --- standardized job submission / lifecycle actions (P4) ---------------------

#' Parse a JSON request body via the Rook input stream.  Returns list()
#' for empty/missing bodies; malformed JSON is a 400 at the caller.
#' The read is capped at cops_api_max_body_bytes()+1 — a client that
#' understates Content-Length (or omits it) can never pull the session
#' into an unbounded body read.
cops_api_body <- function(req) {
  inp <- req$rook.input
  if (is.null(inp)) return(list())
  limit <- if (exists("cops_api_max_body_bytes", mode = "function"))
    cops_api_max_body_bytes() else 1048576
  # httpuv's rook.input$read(l) honors a byte limit; test doubles and
  # minimal Rook streams take no argument — fall back and check after.
  raw <- tryCatch(inp$read(limit + 1L), error = function(e) NULL)
  if (is.null(raw)) raw <- tryCatch(inp$read(), error = function(e) raw(0))
  if (!length(raw)) return(list())
  if (length(raw) > limit)
    return(structure(
      list(.__parse_error = sprintf(
        "request body exceeds the %d-byte limit", limit)),
      class = c("cops_bad_body")))
  txt <- tryCatch(rawToChar(raw), error = function(e) "")
  if (!nzchar(txt)) return(list())
  tryCatch(jsonlite::fromJSON(txt, simplifyVector = FALSE),
           error = function(e)
             structure(list(.__parse_error = conditionMessage(e)),
                       class = "cops_bad_body"))
}

#' POST /api/v1/jobs — authenticate + authorize (per-type capability) +
#' validate + INSERT queued + 202 + Location.  Remote I/O and target
#' enumeration never happen here (spec §62).
cops_api_job_submit <- function(params, actor, ctx, captures = list(),
                                type = NULL) {
  body <- cops_api_body(ctx$req)
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          sprintf("malformed JSON body: %s",
                                  body$.__parse_error)))
  jtype <- cops_or_dash(type, cops_or_dash(body$type, ""))
  if (!nzchar(jtype))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "job type required"))
  spec <- cops_job_type(jtype)
  if (is.null(spec))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          sprintf("unknown job type '%s'", jtype)))
  if (!cops_actor_can(actor, spec$cap))
    return(cops_api_error(ctx, 403L, "forbidden",
                          sprintf("%s requires %s", jtype, spec$cap)))
  idem <- cops_or_dash(ctx$req$HTTP_IDEMPOTENCY_KEY,
                       cops_or_dash(body$idempotency_key, ""))
  res <- cops_job_submit(
    jtype, parameters = body$parameters %||% list(), actor = actor,
    request_id = ctx$request_id, idempotency_key = idem,
    asset_id = cops_or_dash(body$asset_id, ""))
  if (!isTRUE(res$ok))
    return(cops_api_error(ctx, 400L, cops_or_dash(res$error, "submit_failed"),
                          cops_or_dash(res$message, "job refused")))
  cops_api_respond(
    list(ok = TRUE, data = list(job_id = res$job_id, state = res$state,
                                duplicate = isTRUE(res$duplicate)),
         meta = list(request_id = ctx$request_id)),
    ctx, status = if (isTRUE(res$duplicate)) 200L else 202L,
    extra_headers = list(Location = sprintf("/api/v1/jobs/%s",
                                            res$job_id)))
}

#' Shared guard for cancel/retry: the actor must hold the capability the
#' job's TYPE declares (viewing a job never implies mutating it).
cops_api_job_action_guard <- function(ctx, actor, jid) {
  con <- cops_job_db(); on.exit(cops_registry_close(con))
  row <- tryCatch(DBI::dbGetQuery(con,
    "SELECT id, job_type FROM jobs WHERE id = ? OR job_id = ? LIMIT 1",
    list(jid, jid)), error = function(e) NULL)
  if (is.null(row) || !nrow(row))
    return(list(err = cops_api_error(ctx, 404L, "not_found",
                                     "unknown job")))
  # The type's declared capability, or jobs:manage for legacy/mirror
  # rows — resolved by the shared engine rule (cops_job_action_cap).
  cap <- cops_job_action_cap(job_type = row$job_type[1L])
  if (!cops_actor_can(actor, cap))
    return(list(err = cops_api_error(ctx, 403L, "forbidden",
                                     sprintf("requires %s", cap))))
  list(row = row)
}

cops_api_job_cancel <- function(params, actor, ctx, captures) {
  jid <- captures[[1L]]
  g <- cops_api_job_action_guard(ctx, actor, jid)
  if (!is.null(g$err)) return(g$err)
  res <- cops_job_cancel(jid, actor = actor)
  if (!isTRUE(res$ok))
    return(cops_api_error(ctx, 409L, cops_or_dash(res$error, "cancel_failed"),
                          cops_or_dash(res$message, "cancel refused")))
  cops_api_ok(ctx, list(job_id = res$job_id, state = res$state))
}

cops_api_job_retry <- function(params, actor, ctx, captures) {
  jid <- captures[[1L]]
  g <- cops_api_job_action_guard(ctx, actor, jid)
  if (!is.null(g$err)) return(g$err)
  res <- cops_job_retry(jid, actor = actor)
  if (!isTRUE(res$ok))
    return(cops_api_error(ctx, 409L, cops_or_dash(res$error, "retry_failed"),
                          cops_or_dash(res$message, "retry refused")))
  cops_api_respond(
    list(ok = TRUE, data = list(job_id = res$job_id, state = res$state,
                                retry_of = jid),
         meta = list(request_id = ctx$request_id)),
    ctx, status = 202L,
    extra_headers = list(Location = sprintf("/api/v1/jobs/%s", res$job_id)))
}

#' POST /api/v1/jobs/<id>/delete — remove one terminal record (jobs +
#' events).  jobs:manage only; active rows are refused with 409.
cops_api_job_delete <- function(params, actor, ctx, captures) {
  if (!cops_actor_can(actor, "jobs:manage"))
    return(cops_api_error(ctx, 403L, "forbidden",
                          "jobs:manage capability required"))
  jid <- captures[[1L]]
  res <- cops_job_delete(jid, actor = actor)
  if (!isTRUE(res$ok)) {
    code <- if (identical(res$error, "not_found")) 404L else 409L
    return(cops_api_error(ctx, code, cops_or_dash(res$error, "delete_failed"),
                          cops_or_dash(res$message, "delete refused")))
  }
  cops_api_ok(ctx, list(job_id = res$job_id, deleted = TRUE))
}

#' POST /api/v1/jobs/clear-terminal — purge every terminal ledger record
#' in bounded batches.  jobs:manage only.
cops_api_jobs_clear <- function(params, actor, ctx, captures = list()) {
  if (!cops_actor_can(actor, "jobs:manage"))
    return(cops_api_error(ctx, 403L, "forbidden",
                          "jobs:manage capability required"))
  res <- cops_jobs_clear_terminal(actor = actor)
  if (!isTRUE(res$ok))
    return(cops_api_error(ctx, 500L, cops_or_dash(res$error, "clear_failed"),
                          cops_or_dash(res$message, "clear failed")))
  cops_api_ok(ctx, list(purged = res$purged))
}

#' GET /api/v1/jobs/<id>/events/stream — SSE-framed event delta.  httpuv
#' cannot keep a response open, so this returns the events since
#' Last-Event-ID (header or ?after=) in exact text/event-stream framing;
#' the browser client (cops-job-stream.js) applies it identically whether
#' it arrived via this fetch or the WS push channel.  A terminal job adds
#' a `complete` comment so clients know the stream is sealed.
cops_api_job_events_stream <- function(params, actor, ctx, captures) {
  jid <- captures[[1L]]
  con <- cops_job_db(); on.exit(cops_registry_close(con))
  j <- ctx_time("db", DBI::dbGetQuery(con,
    "SELECT state FROM jobs WHERE job_id = ? OR id = ? LIMIT 1",
    list(jid, jid)))
  if (!nrow(j))
    return(cops_api_error(ctx, 404L, "not_found", "unknown job"))
  after <- suppressWarnings(as.integer(
    cops_or_dash(ctx$req$HTTP_LAST_EVENT_ID,
                 cops_or_dash(params$after, "0")))[1L])
  if (is.na(after) || after < 0L) after <- 0L
  ev <- ctx_time("db", cops_job_events_after(
    jid, after = after, limit = 500L, con = con))
  chunks <- vapply(seq_len(nrow(ev)), function(i) {
    payload <- tryCatch(jsonlite::fromJSON(ev$payload_json[i],
                                           simplifyVector = FALSE),
                        error = function(e) NULL)
    data <- list(stage = cops_or_dash(ev$stage[i], ""),
                 message = cops_or_dash(ev$message[i], ""))
    if (!is.null(payload)) data <- c(data, payload)
    sprintf("id: %s\nevent: %s\ndata: %s\n\n",
            ev$id[i], cops_or_dash(ev$event_type[i], "progress"),
            as.character(jsonlite::toJSON(data, auto_unbox = TRUE)))
  }, character(1))
  terminal <- tolower(cops_or_dash(j$state[1L], "")) %in%
    COPS_JOB_TERMINAL_STATES
  body <- paste0(
    ": cops job event stream\n",
    "retry: 3000\n\n",
    paste(chunks, collapse = ""),
    if (terminal) ": complete\n\n" else "")
  total_ms <- (proc.time()[["elapsed"]] - ctx$t0) * 1000
  cops_api_metrics_note(ctx$route, total_ms, nchar(body, "bytes"), 200L)
  shiny::httpResponse(
    status = 200L, content_type = "text/event-stream", content = body,
    headers = list(`Cache-Control` = "no-cache",
                   `X-Accel-Buffering` = "no",
                   `X-Request-Id` = ctx$request_id,
                   `Server-Timing` = sprintf(
                     "db;dur=%.1f, total;dur=%.1f", ctx$db_ms, total_ms)))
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
  cops_api_ok(ctx, page$rows, page = list(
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
  cops_api_ok(ctx, page$rows, page = list(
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
    inv <- DBI::dbGetQuery(con, paste0(
      "SELECT CASE WHEN ", cops_placement_exists_sql("assets"),
      " THEN 'placed'",
      " WHEN agent_id IS NOT NULL AND agent_id != '' THEN 'not_placed'",
      " ELSE 'unbound' END s, COUNT(*) n
         FROM assets WHERE COALESCE(lifecycle_state,'active') != 'retired'
         GROUP BY s"))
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
    racked <- sum(inv$n[inv$s == "placed"])
    not_placed <- sum(inv$n[inv$s == "not_placed"])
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
        placed = racked, not_placed = not_placed),
      profiles = as.list(stats::setNames(profs$n, profs$p)),
      jobs = list(
        active = if (is.null(jobs)) 0L else sum(jobs$n),
        profile_open = sum(pstate$n)))
  })
  cops_api_ok(ctx, s)
}

#' Dependency health for the admin diagnostics surface — every probe is a
#' bounded indexed read or a file stat, each wrapped so a broken
#' dependency reports {status:"error"} instead of 500ing the route.
cops_api_health_probe <- function() {
  probe <- function(fn) {
    t <- proc.time()[["elapsed"]]
    res <- tryCatch(fn(), error = function(e)
      structure(list(detail = conditionMessage(e)),
                class = "cops_probe_err"))
    ms <- round((proc.time()[["elapsed"]] - t) * 1000, 1)
    if (inherits(res, "cops_probe_err"))
      return(list(status = "error", ms = ms, detail = res$detail))
    c(list(status = "ok", ms = ms), res)
  }
  list(
    registry_db = probe(function() {
      con <- cops_registry_db(); cops_registry_init(con)
      on.exit(cops_registry_close(con))
      r <- DBI::dbGetQuery(con, paste0(
        "SELECT COUNT(*) n, COALESCE(MAX(last_seen),'') last_hb ",
        "FROM assets"))
      list(assets = as.integer(r$n[1]), last_heartbeat = r$last_hb[1])
    }),
    auth_runtime_db = probe(function() {
      if (!exists("cops_auth_runtime_db", mode = "function"))
        return(list(detail = "not configured"))
      con <- cops_auth_runtime_db()
      on.exit(tryCatch(
        if (exists("cops_auth_db_close", mode = "function"))
          cops_auth_db_close(con) else DBI::dbDisconnect(con),
        error = function(e) NULL))
      DBI::dbGetQuery(con, "SELECT 1 AS ok")
      list()
    }),
    fleet_snapshot = probe(function() {
      if (!exists("cops_cache_active_path", mode = "function"))
        return(list(detail = "collector path unavailable"))
      p <- cops_cache_active_path()
      gen <- tryCatch(cops_snapshot_generation(p), error = function(e) "")
      info <- file.info(p)
      list(generation = gen,
           age_s = if (is.finite(info$mtime))
             round(as.numeric(difftime(Sys.time(), info$mtime,
                                       units = "secs")), 0) else NA,
           bytes = as.numeric(info$size %||% NA))
    }),
    notify_outbox = probe(function() {
      if (!exists("cops_notify_db", mode = "function"))
        return(list(detail = "notifications not configured"))
      con <- cops_notify_db()
      on.exit(tryCatch(
        if (exists("cops_notify_db_close", mode = "function"))
          cops_notify_db_close(con) else DBI::dbDisconnect(con),
        error = function(e) NULL))
      r <- DBI::dbGetQuery(con, paste0(
        "SELECT status, COUNT(*) n, MIN(created_at) oldest ",
        "FROM outbox GROUP BY status"))
      by <- as.list(stats::setNames(as.integer(r$n), r$status))
      oldest <- r$oldest[r$status %in% c("pending", "retry")]
      oldest <- sort(oldest[nzchar(oldest) & !is.na(oldest)])
      c(by, list(backlog_oldest =
        if (length(oldest)) oldest[1L] else ""))
    }))
}

#' Composed metrics+health payload — the single builder shared by the
#' /api/v1/metrics route and the in-process API Health config panel.
cops_api_metrics_payload <- function(ctx = NULL) {
  ctx_time_or <- function(what, expr) {
    if (is.null(ctx)) expr else ctx_time(what, expr)
  }
  snap <- cops_api_metrics_snapshot()
  # Job-engine counters (spec §61): queue depth, live workers, attempt
  # and timing aggregates — all indexed aggregates, no row scans.
  jcon <- tryCatch(cops_job_db(), error = function(e) NULL)
  jobs <- list()
  if (!is.null(jcon)) {
    jobs <- ctx_time_or("db", tryCatch({
      q <- function(sql, pr = list()) DBI::dbGetQuery(jcon, sql, pr)
      term <- paste0("'", COPS_JOB_TERMINAL_STATES, "'", collapse = ",")
      act  <- paste0("'", COPS_JOB_ACTIVE_STATES, "'", collapse = ",")
      cnt <- q(sprintf(paste0(
        "SELECT SUM(COALESCE(state,status)='queued') queued, ",
        "SUM(COALESCE(state,status)='running') running, ",
        "SUM(COALESCE(state,status)='waiting') waiting, ",
        "SUM(COALESCE(state,status)='cancelling') cancelling, ",
        "SUM(lower(COALESCE(state,status)) IN (%s)) terminal, ",
        "SUM(COALESCE(state,status)='failed') failed, ",
        "COUNT(*) total FROM jobs WHERE job_type IS NOT NULL ",
        "AND job_type != ''"), term))
      wk <- q("SELECT COUNT(*) n FROM job_workers")
      timing <- q(paste0(
        "SELECT AVG(queue_wait_ms) q_ms, AVG(exec_ms) e_ms ",
        "FROM jobs WHERE queue_wait_ms IS NOT NULL"))
      ev <- q("SELECT COUNT(*) n FROM job_events")
      list(
        jobs_queued = as.integer(cnt$queued %||% 0L),
        jobs_running = as.integer(cnt$running %||% 0L),
        jobs_waiting = as.integer(cnt$waiting %||% 0L),
        jobs_cancelling = as.integer(cnt$cancelling %||% 0L),
        jobs_terminal = as.integer(cnt$terminal %||% 0L),
        jobs_failed = as.integer(cnt$failed %||% 0L),
        jobs_total_engine = as.integer(cnt$total %||% 0L),
        worker_active = cops_workers_active(jcon),
        worker_capacity = cops_jobs_cfg()$worker_max_jobs,
        worker_rows = as.integer(wk$n %||% 0L),
        queue_wait_ms_avg = round(as.numeric(timing$q_ms %||% 0), 1),
        execution_ms_avg = round(as.numeric(timing$e_ms %||% 0), 1),
        events_written = as.integer(ev$n %||% 0L))
    }, error = function(e) list(error = conditionMessage(e))))
    tryCatch(DBI::dbDisconnect(jcon), error = function(e) NULL)
  }
  snap$jobs <- jobs
  # P8 read-cache counters (hit/miss/evict/bytes) — bounded in-process LRU.
  snap$read_cache <- if (exists("cops_read_cache_stats", mode = "function"))
    tryCatch(cops_read_cache_stats(), error = function(e) list())
  else list()
  # Dependency health + the active request limits (config:admin surface).
  snap$dependencies <- tryCatch(cops_api_health_probe(),
                                error = function(e) list())
  snap$limits <- list(
    max_body_bytes = cops_api_max_body_bytes(),
    mutate_rate = cops_api_mutate_rate(),
    slow_ms = cops_api_slow_ms())
  snap
}

cops_api_metrics_route <- function(params, actor, ctx, captures = list()) {
  cops_api_ok(ctx, cops_api_metrics_payload(ctx))
}

# --- bounded server-side reads used by the paginated UI ----------------------

#' Current profile state for a bounded set of asset_ids — the batch-apply
#' preview's "currently X" counts.  An indexed IN lookup replaces the old
#' full not-placed-table scan.
cops_assets_profile_state <- function(asset_ids, con = NULL) {
  ids <- unique(as.character(asset_ids %||% character(0)))
  ids <- ids[nzchar(ids)]
  if (!length(ids)) return(NULL)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  ph <- paste(rep("?", length(ids)), collapse = ",")
  tryCatch(cops_registry_query(con, sprintf(paste0(
    "SELECT asset_id, profile, desired_profile, profile_mode FROM assets ",
    "WHERE asset_id IN (%s)"), ph), params = as.list(ids)),
    error = function(e) NULL)
}

#' Cluster choices for the Agents filter — one DISTINCT scan.
cops_asset_clusters <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- tryCatch(cops_registry_query(con,
    "SELECT DISTINCT cluster FROM assets
      WHERE cluster IS NOT NULL AND cluster != '' ORDER BY cluster"),
    error = function(e) NULL)
  if (is.null(df)) character(0) else as.character(df$cluster)
}

#' Pending-enrollment rows for the Enrollment tab — bounded query, not a
#' fleet scan.  (This table is not one of the four hot surfaces; it is a
#' small status list by construction.)
cops_pending_assets <- function(limit = 250L, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  lim <- max(1L, min(500L, suppressWarnings(as.integer(limit)[1L])))
  tryCatch(cops_registry_query(con, sprintf(paste0(
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name, ",
    "cluster, created_at FROM assets ",
    "WHERE status = 'enrollment_pending' ORDER BY created_at DESC ",
    "LIMIT %d"), lim)), error = function(e) NULL)
}

#' Bounded asset picker choices for the Updates/Policy tabs —
#' "<host> — <asset_id>" labels keyed by asset_id.  The full fleet never
#' loads just to fill a dropdown.
cops_asset_picker_choices <- function(limit = 500L, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  lim <- max(1L, min(500L, suppressWarnings(as.integer(limit)[1L])))
  df <- tryCatch(cops_registry_query(con, sprintf(paste0(
    "SELECT asset_id, COALESCE(NULLIF(inventory_name,''), ",
    "canonical_hostname, os_hostname, agent_id, asset_id) AS nm FROM assets ",
    "ORDER BY nm LIMIT %d"), lim)), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(character(0))
  stats::setNames(as.character(df$asset_id), as.character(df$nm))
}

#' Lightweight authenticated-landing summary — the Racks landing page's
#' first data.  Registry aggregates + jobs + snapshot METADATA only; the
#' full fleet snapshot is never parsed here (power fields are populated
#' only when the process already holds a parsed snapshot for the current
#' generation — cops_cache_read_cached, never cops_cache_read).
cops_landing_summary <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))

  agg <- cops_registry_query(con, paste0(
    "SELECT COUNT(*) racks, SUM(n) assets, SUM(used_ru) used_ru, ",
    "SUM(top_ru) total_ru FROM (",
    " SELECT i.rack rack, COUNT(*) n,",
    "  SUM(CASE WHEN CAST(COALESCE(i.height,'0') AS INTEGER) > 0",
    "    THEN CAST(i.height AS INTEGER) ELSE 1 END) used_ru,",
    "  MAX(CAST(COALESCE(NULLIF(i.ru,''),'0') AS INTEGER) +",
    "    CASE WHEN CAST(COALESCE(i.height,'0') AS INTEGER) > 0",
    "    THEN CAST(i.height AS INTEGER) ELSE 1 END - 1) top_ru",
    " FROM inventory_rows i WHERE COALESCE(i.rack,'') != '' GROUP BY i.rack)"),
    list())
  not_placed <- cops_registry_query(con, paste0(
    "SELECT COUNT(*) n FROM assets WHERE COALESCE(lifecycle_state,'active')",
    " != 'retired' AND agent_id IS NOT NULL AND agent_id != ''",
    " AND NOT ", cops_placement_exists_sql("assets")), list())$n[1]
  installed <- cops_registry_query(con, paste0(
    "SELECT COUNT(*) n FROM assets WHERE COALESCE(lifecycle_state,'active')",
    " != 'retired'"), list())$n[1]
  jobs_active <- tryCatch({
    jc <- cops_job_db(); on.exit(cops_registry_close(jc), add = TRUE)
    DBI::dbGetQuery(jc, paste0(
      "SELECT COUNT(*) n FROM jobs WHERE COALESCE(state,status,'') IN",
      " ('queued','running','waiting','RUNNING','QUEUED','cancelling')"))$n[1]
  }, error = function(e) NA_integer_)

  info <- cops_cache_info()
  snap <- cops_cache_read_cached()
  power_w <- NA_real_; power_reporting <- NA_integer_
  powered_on <- NA_integer_; powered_off <- NA_integer_
  if (!is.null(snap) && is.list(snap$nodes)) {
    # Snapshot already parsed for this generation — scalar power totals are
    # a cheap walk of the shared object, no new parse.
    pw <- 0; rep <- 0L; on_ct <- 0L; off_ct <- 0L
    for (nd in snap$nodes) {
      w <- suppressWarnings(as.numeric(cops_or_dash(
        nd$power_w %||% nd$power$watts %||% nd$power, NA_real_)))
      if (is.finite(w) && w > 0) { pw <- pw + w; rep <- rep + 1L }
      st <- tolower(cops_or_dash(nd$bmc$power_state %||% nd$power_state, ""))
      if (st %in% c("on","powered_on","running")) on_ct <- on_ct + 1L
      else if (st %in% c("off","powered_off")) off_ct <- off_ct + 1L
    }
    power_w <- pw; power_reporting <- rep
    powered_on <- on_ct; powered_off <- off_ct
  }

  total_ru <- suppressWarnings(as.integer(agg$total_ru[1])); if (is.na(total_ru)) total_ru <- 0L
  used_ru  <- suppressWarnings(as.integer(agg$used_ru[1]));  if (is.na(used_ru)) used_ru <- 0L
  list(
    generation_id = cops_or_dash(info$generation, ""),
    snapshot_mtime = if (!is.null(info)) format(info$mtime, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC") else "",
    snapshot_cached = !is.null(snap),
    racks = suppressWarnings(as.integer(agg$racks[1])) %||% 0L,
    assets = as.integer(installed %||% 0L),
    used_ru = used_ru, total_ru = total_ru, free_ru = max(0L, total_ru - used_ru),
    not_placed = as.integer(not_placed %||% 0L),
    jobs_active = as.integer(jobs_active %||% 0L),
    power_w = power_w, power_reporting = power_reporting,
    powered_on = powered_on, powered_off = powered_off
  )
}

#' GET /api/v1/landing — bounded landing payload; capability-checked at the
#' route layer like every other read model.
cops_api_landing <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  cops_api_ok(ctx, cops_landing_summary(con))
}

#' Agent-registered asset picker — fleet card member select.  Same
#' label format as cops_asset_picker_choices, restricted to assets that
#' carry an agent identity.
cops_agent_member_choices <- function(limit = 500L, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  lim <- max(1L, min(500L, suppressWarnings(as.integer(limit)[1L])))
  df <- tryCatch(cops_registry_query(con, sprintf(paste0(
    "SELECT asset_id, COALESCE(NULLIF(inventory_name,''), ",
    "canonical_hostname, os_hostname, agent_id, asset_id) AS nm FROM assets ",
    "WHERE agent_id IS NOT NULL AND agent_id != '' ",
    "ORDER BY nm LIMIT %d"), lim)), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(character(0))
  stats::setNames(as.character(df$asset_id), as.character(df$nm))
}
