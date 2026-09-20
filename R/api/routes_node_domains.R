# =============================================================================
# routes_node_domains.R — P7 lazy domain endpoints + rack-scoped reads
# =============================================================================
#
# One node record carries every telemetry domain; the drawer used to compute
# ALL tabs on open.  These endpoints expose each domain as its own bounded
# read so a tab/dashboard can fetch exactly one domain:
#
#   GET /api/v1/assets/<id>/hardware|sensors|network|storage|gpu|sel|
#       jobs|history|topology
#
# Resolution accepts an asset_id OR any alias that cops_resolve_node()
# maps onto a snapshot node (hostname, fqdn, os_hostname, inventory name).
# Responses ride the snapshot cache (cops_cache_read) — generation-aware,
# so a publish invalidates naturally without explicit clears.
#
# Rack-scoped reads:
#   GET /api/v1/racks          -> per-rack summaries (aggregate SQL + rack
#                               config), never the whole datacenter
#   GET /api/v1/racks/<rack>   -> one rack's placement rows + light cards

#' Resolve an asset/node identifier to its snapshot node record.
#' Returns list(record, node_key) or NULL — NULL means the snapshot has no
#' matching node (offline/unracked are 404, not errors).
cops_api_node_lookup <- function(id, data = NULL) {
  id <- as.character(id %||% "")[1L]
  if (!nzchar(id)) return(NULL)
  if (is.null(data)) data <- tryCatch(cops_cache_read(), error = function(e) NULL)
  nodes <- if (is.list(data)) data$nodes else NULL
  if (is.null(nodes)) return(NULL)
  key <- cops_resolve_node(id, nodes)
  if (is.null(key)) return(NULL)
  list(record = nodes[[key]], node_key = key,
       generation_id = cops_or_dash(data$generation_id, ""))
}

#' Subtree extractor — keeps response shapes explicit instead of leaking
#' the whole node blob.  Missing subtrees return an empty list, not NULL,
#  so the client can distinguish "no data" from "endpoint broken".
cops_node_domain_payload <- function(domain, record) {
  pick <- function(...) {
    out <- list()
    for (nm in list(...)) if (!is.null(record[[nm]])) out[[nm]] <- record[[nm]]
    out
  }
  switch(domain,
    hardware = pick("hardware", "fru", "mc_info", "os"),
    sensors  = pick("sensors", "sdr", "dcmi_power", "power", "psu"),
    network  = pick("network", "node_telemetry"),
    storage  = pick("filesystems"),
    gpu      = pick("gpu", "has_gpu"),
    sel      = pick("sel"),
    topology = pick("network"),
    NULL)
}

#' GET /api/v1/assets/<id>/<domain> — one telemetry domain for one node.
cops_api_asset_domain <- function(params, actor, ctx, captures) {
  aid <- captures[[1L]]
  domain <- captures[[2L]]
  found <- cops_api_node_lookup(aid)
  if (is.null(found))
    return(cops_api_error(ctx, 404L, "not_found",
                          "node not present in current snapshot"))
  # Generation-keyed LRU — a publish makes this key unreachable, so no
  # explicit invalidation is needed.  Redaction: the domain allowlist in
  # cops_node_domain_payload() never carries credentials; free-text
  # messages pass through the job sanitizer where present.
  key <- sprintf("domain:%s|%s|%s", domain, found$node_key,
                 found$generation_id)
  payload <- cops_read_cache(key, function()
    cops_node_domain_payload(domain, found$record))
  if (exists("cops_job_sanitize", mode = "function") &&
        domain %in% c("sel", "jobs")) {
    payload <- tryCatch(cops_job_sanitize(payload), error = function(e) payload)
  }
  cops_api_ok(ctx, list(
    asset_id = aid, node = found$node_key, domain = domain,
    data = payload),
    meta_extra = list(generation_id = found$generation_id))
}

#' GET /api/v1/assets/<id>/jobs — engine + journal rows for one asset,
#' newest first, bounded.  Indexed on asset_id/target — not a scan.
cops_api_asset_jobs <- function(params, actor, ctx, captures) {
  aid <- captures[[1L]]
  con <- cops_job_db(); on.exit(cops_registry_close(con))
  lim <- cops_page_limit(params$limit)
  # UNION ALL of two indexed lookups — "a OR b" would scan the whole
  # jobs table.  Dedupe + final sort/limit in R over <= 2*lim rows.
  cols <- paste0("id, job_id, job_type, type, target, asset_id, actor, ",
                 "status, state, stage, progress, message, created_at, ",
                 "started_at, updated_at, finished_at")
  rows <- ctx_time("db", DBI::dbGetQuery(con, sprintf(
    paste0("SELECT %s FROM jobs WHERE asset_id = ? ",
           "UNION ALL ",
           "SELECT %s FROM jobs WHERE target = ? AND ",
           "  (asset_id IS NULL OR asset_id != ?)"), cols, cols),
    list(aid, aid, aid)))
  if (nrow(rows) > lim) {
    ord <- order(
      ifelse(is.na(rows$started_at) | rows$started_at == "",
             rows$created_at, rows$started_at),
      rows$id, decreasing = TRUE, na.last = TRUE)
    rows <- rows[ord, , drop = FALSE]
    rows <- rows[seq_len(min(lim, nrow(rows))), , drop = FALSE]
  }
  out <- lapply(seq_len(nrow(rows)), function(i)
    lapply(as.list(rows[i, , drop = FALSE]), function(v)
      if (length(v) == 0L || all(is.na(v))) NA else v))
  cops_api_ok(ctx, out)
}

#' GET /api/v1/assets/<id>/history — snapshot-history trend rows for one
#' node (metric series for the live-history tab).  Bounded by ?hours= and
#' ?limit=; an unracked/offline node still returns its recorded history.
cops_api_asset_history <- function(params, actor, ctx, captures) {
  aid <- captures[[1L]]
  found <- cops_api_node_lookup(aid)
  node_key <- if (is.null(found)) aid else found$node_key
  hours <- suppressWarnings(as.numeric(cops_or_dash(params$hours, "24")))
  if (!is.finite(hours) || hours <= 0) hours <- 24
  since <- as.integer(Sys.time()) - as.integer(hours * 3600)
  hist <- tryCatch(
    cops_snapshot_node_history(node_key, since,
                               limit = cops_page_limit(params$limit)),
    error = function(e) NULL)
  if (is.null(hist) || !nrow(hist))
    return(cops_api_ok(ctx, list(asset_id = aid, node = node_key,
                                 series = list())))
  cops_api_ok(ctx, list(asset_id = aid, node = node_key,
                        series = lapply(seq_len(nrow(hist)), function(i)
                          as.list(hist[i, , drop = FALSE]))))
}

# --- racks -------------------------------------------------------------------

#' Rack aggregate seed — inventory_rows gives per-rack counts with one
#' GROUP BY; rack config gives heights.  Never iterates asset objects.
cops_api_racks_list <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  rev <- ctx_time("db", cops_inventory_rows_refresh(con = con))
  # One aggregate query: placement rows LEFT JOIN asset state on asset_id,
  # falling back to canonical_hostname when the row is not yet correlated.
  # Online = live agent status; issues = identity/inventory conflicts.
  agg <- ctx_time("db", DBI::dbGetQuery(con, paste0(
    "SELECT i.rack rack, COUNT(*) n, ",
    " SUM(CASE WHEN CAST(COALESCE(i.height,'0') AS INTEGER) > 0 ",
    "   THEN CAST(i.height AS INTEGER) ELSE 1 END) used_ru, ",
    " SUM(CASE WHEN COALESCE(a.status,'') IN ('active','healthy','online')",
    "   THEN 1 ELSE 0 END) online, ",
    " SUM(CASE WHEN COALESCE(a.identity_state,'') = 'conflict' OR ",
    "   COALESCE(a.inventory_state,'') = 'conflict' ",
    "   THEN 1 ELSE 0 END) conflicts, ",
    " MAX(CAST(COALESCE(NULLIF(i.ru,''),'0') AS INTEGER) + ",
    "   CASE WHEN CAST(COALESCE(i.height,'0') AS INTEGER) > 0 ",
    "   THEN CAST(i.height AS INTEGER) ELSE 1 END - 1) top_ru ",
    "FROM inventory_rows i ",
    "LEFT JOIN assets a ON (a.asset_id = i.asset_id AND ",
    "  COALESCE(i.asset_id,'') != '') OR ",
    "  (COALESCE(i.asset_id,'') = '' AND ",
    "   a.canonical_hostname = i.hostname) ",
    "WHERE COALESCE(i.rack,'') != '' ",
    "GROUP BY i.rack ORDER BY i.rack")))
  default_h <- if (exists("RACK_DEFAULT_HEIGHT")) RACK_DEFAULT_HEIGHT else 42L
  rows <- lapply(seq_len(nrow(agg)), function(i) {
    rk <- agg$rack[i]
    top <- suppressWarnings(as.integer(agg$top_ru[i]))
    h <- if (is.na(top) || top < default_h) default_h else top
    used_ru <- suppressWarnings(as.integer(agg$used_ru[i]))
    if (is.na(used_ru)) used_ru <- 0L
    list(rack = rk, asset_count = agg$n[i], online = agg$online[i],
         conflicts = agg$conflicts[i],
         total_ru = h, used_ru = used_ru,
         free_ru = max(0L, h - used_ru))
  })
  cops_api_ok(ctx, rows, meta_extra = list(inventory_revision = rev))
}

#' GET /api/v1/racks/<rack> — one rack: config + placement rows +
#' lightweight asset cards (no full node objects).
cops_api_rack_detail <- function(params, actor, ctx, captures) {
  rk <- captures[[1L]]
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  # rack = ? hits idx_inventory_rows_rack; COALESCE() would force a scan.
  rows <- ctx_time("db", DBI::dbGetQuery(con,
    paste0("SELECT i.asset_id, i.hostname, i.profile, i.rack, i.ru, ",
           "i.height, i.bmc_ip, i.cluster, i.updated_at, ",
           "a.status agent_status, a.identity_state, a.inventory_state, ",
           "a.last_seen, a.agent_version ",
           "FROM inventory_rows i ",
           "LEFT JOIN assets a ON (a.asset_id = i.asset_id AND ",
           "  COALESCE(i.asset_id,'') != '') OR ",
           "  (COALESCE(i.asset_id,'') = '' AND ",
           "   a.canonical_hostname = i.hostname) ",
           "WHERE i.rack = ? ",
           "ORDER BY CAST(i.ru AS INTEGER)"), list(rk)))
  if (!nrow(rows))
    return(cops_api_error(ctx, 404L, "not_found", "unknown rack"))
  out <- lapply(seq_len(nrow(rows)), function(i)
    lapply(as.list(rows[i, , drop = FALSE]), function(v)
      if (length(v) == 0L || all(is.na(v))) NA else as.character(v)))
  cops_api_ok(ctx, list(rack = rk, placements = out))
}
