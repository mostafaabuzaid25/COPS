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
#' matching node (offline/not-placed are 404, not errors).
cops_api_node_lookup <- function(id, data = NULL) {
  id <- as.character(id %||% "")[1L]
  if (!nzchar(id)) return(NULL)
  if (is.null(data)) data <- tryCatch(cops_cache_read_full(), error = function(e) NULL)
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
  # The frame serializes directly to array-of-objects — NA -> null,
  # identical wire shape to the old per-row list transform.
  cops_api_ok(ctx, rows)
}

#' GET /api/v1/assets/<id>/history — snapshot-history trend rows for one
#' node (metric series for the live-history tab).  Bounded by ?hours= and
#' ?limit=; an not-placed/offline node still returns its recorded history.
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
                        series = hist))
}

# --- racks -------------------------------------------------------------------

#' Snapshot-node index for rack power resolution — direct snapshot keys plus
#' ONE bulk alias query mapping every registered name (canonical/os/fqdn/
#' slurm/inventory) onto a snapshot key.  Resolving per-row through
#' cops_resolve_node() would turn the rack list into an N+1 registry walk at
#' fleet scale; this is a single indexed query plus an env lookup per row.
cops_api_rack_node_index <- function(nodes, con) {
  idx <- new.env(parent = emptyenv())
  for (k in names(nodes %||% list())) {
    kl <- tolower(k)
    if (nzchar(kl) && is.null(idx[[kl]])) idx[[kl]] <- k
  }
  rows <- tryCatch(DBI::dbGetQuery(con, paste0(
    "SELECT canonical_hostname, os_hostname, fqdn, slurm_name, ",
    "inventory_name FROM assets")), error = function(e) NULL)
  if (!is.null(rows) && nrow(rows)) {
    # Long-form candidate table (row, col, name) — one vectorized
    # tolower/trim pass instead of a per-row unlist() loop; the loop was
    # ~0.6ms/asset, i.e. ~6.7s of the cold /racks build at 10k assets.
    ncols <- ncol(rows)
    nm <- tolower(trimws(as.character(
      unlist(rows, use.names = FALSE, recursive = FALSE))))
    ok <- !is.na(nm) & nzchar(nm)
    long <- data.frame(
      row = rep(seq_len(nrow(rows)), ncols)[ok],
      col = rep(seq_len(ncols), each = nrow(rows))[ok],
      nm = nm[ok], stringsAsFactors = FALSE)
    # Same-name duplicates inside one row collapse; candidates keep
    # (row, col) order so the first-hit claim below is identical to the
    # old per-row unique() ordering.
    long <- long[!duplicated(paste(long$row, long$nm)), ]
    long <- long[order(long$row, long$col), ]
    by_row <- split(long$nm, long$row)
    for (cand in by_row) {
      # The asset's snapshot key is whichever of its own names is a key.
      target <- NULL
      for (cn in cand) {
        hit <- idx[[cn]]
        if (!is.null(hit)) { target <- hit; break }
      }
      if (is.null(target)) next
      for (cn in cand) if (is.null(idx[[cn]])) idx[[cn]] <- target
    }
  }
  idx
}

#' Resolver factory over the bulk index — the rack API's equivalent of the
#' merge path's cops_resolve_node() lookup.
cops_api_rack_resolver <- function(nodes, idx) {
  force(nodes); force(idx)
  function(nm) {
    key <- tolower(as.character(nm)[1L])
    if (length(key) == 0L || is.na(key) || !nzchar(key)) return(NULL)
    k <- idx[[key]]
    if (is.null(k)) NULL else nodes[[k]]
  }
}

#' Layout + power context shared by the rack list and detail handlers: the
#' operator-owned layout (device lists, PDU bays) and the resolver into the
#' active snapshot.  Computed inside the generation-keyed read cache so a
#' racks.csv revision or snapshot-generation change re-derives naturally.
cops_api_rack_context <- function(con) {
  data <- tryCatch(cops_cache_read(), error = function(e) NULL)
  nodes <- if (is.list(data) && is.list(data$nodes)) data$nodes else list()
  idx <- cops_api_rack_node_index(nodes, con)
  path <- if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else ""
  layout <- tryCatch(cops_load_local_racks(path), error = function(e) NULL)
  resolve_key <- function(nm, nodes) {
    k <- tolower(as.character(nm)[1L])
    if (length(k) == 0L || is.na(k) || !nzchar(k)) return(NULL)
    idx[[k]]
  }
  list(
    nodes = nodes,
    resolve = cops_api_rack_resolver(nodes, idx),
    resolve_key = resolve_key,
    layout = layout,
    pdu_config = tryCatch(cops_load_rack_pdu_config(), error = function(e) NULL),
    default_h = if (exists("RACK_DEFAULT_HEIGHT")) RACK_DEFAULT_HEIGHT else 42L)
}

#' Rack power block for API payloads — the same numbers the merged rack
#' view carries: watts aggregated over the layout's device list (quarantined
#' placements never reach it) plus the configured-PDU capacity figure.
#' Missing is explicit: power_w/coverage/capacity are NA -> null, never 0.
cops_api_rack_power_block <- function(rack_name, entry, rcx) {
  devices <- if (!is.null(entry)) entry$devices else list()
  power <- cops_rack_power_aggregate(devices, rcx$nodes, rcx$resolve_key)
  capacity <- NA_real_
  if (!is.null(entry) && exists("cops_rack_pdu_slots") &&
      exists("cops_rack_pdu_capacity_w")) {
    slots <- tryCatch(
      cops_rack_pdu_slots(rack_name, devices, rcx$pdu_config),
      error = function(e) list())
    capacity <- cops_rack_pdu_capacity_w(list(pdu_slots = slots))
  }
  reporting <- power$power_servers_reporting
  expected <- reporting + power$power_servers_missing
  list(power_w = if (is.null(power$power_w)) NA_real_ else power$power_w,
       power_servers_reporting = reporting,
       power_servers_missing = power$power_servers_missing,
       power_coverage = if (expected > 0L)
         round(100 * reporting / expected, 1) else NA_real_,
       power_capacity_w = capacity)
}

#' GET /api/v1/racks — per-rack summaries.  Placement/health counts come
#' from one GROUP BY over inventory_rows; draw totals come from the layout
#' device list resolved against the active snapshot via the shared
#' aggregate — identical numbers to the merged Rack View, never a per-node
#' fetch and never a second interpretation of power.
cops_api_racks_list <- function(params, actor, ctx, captures = list()) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  rev <- ctx_time("db", cops_inventory_rows_refresh(con = con))
  gen <- cops_etag_seed_snapshot()
  key <- sprintf("racks:list|%s|%s", rev, gen)
  rows <- cops_read_cache(key, function() {
    # One aggregate query: placement rows LEFT JOIN asset state on the
    # canonical BMC-derived key.  Online = live agent status; there is no
    # identity-conflict aggregation — that state machine is retired.
    agg <- ctx_time("db", DBI::dbGetQuery(con, paste0(
      "SELECT i.rack rack, COUNT(*) n, ",
      " SUM(CASE WHEN CAST(COALESCE(i.height,'0') AS INTEGER) > 0 ",
      "   THEN CAST(i.height AS INTEGER) ELSE 1 END) used_ru, ",
      " SUM(CASE WHEN COALESCE(a.status,'') IN ('active','healthy','online')",
      "   THEN 1 ELSE 0 END) online, ",
      " MAX(CAST(COALESCE(NULLIF(i.ru,''),'0') AS INTEGER) + ",
      "   CASE WHEN CAST(COALESCE(i.height,'0') AS INTEGER) > 0 ",
      "   THEN CAST(i.height AS INTEGER) ELSE 1 END - 1) top_ru ",
      "FROM inventory_rows i ",
      "LEFT JOIN assets a ON (a.asset_id = i.asset_id AND ",
      "  COALESCE(i.asset_id,'') != '') OR ",
      "  (COALESCE(i.asset_id,'') = '' AND ",
      "   COALESCE(i.bmc_ip,'') != '' AND ",
      "   COALESCE(a.agent_bmc_ip,'') != '' AND ",
      "   i.bmc_ip = a.agent_bmc_ip) ",
      "WHERE COALESCE(i.rack,'') != '' ",
      "GROUP BY i.rack ORDER BY i.rack")))
    rcx <- cops_api_rack_context(con)
    out <- lapply(seq_len(nrow(agg)), function(i) {
      a <- as.list(agg[i, , drop = FALSE])
      rk <- a$rack
      entry <- if (!is.null(rcx$layout) && isTRUE(rcx$layout$configured))
        rcx$layout$racks[[rk]] else NULL
      top <- suppressWarnings(as.integer(a$top_ru))
      h <- if (is.na(top) || top < rcx$default_h) rcx$default_h else top
      used_ru <- suppressWarnings(as.integer(a$used_ru))
      if (is.na(used_ru)) used_ru <- 0L
      c(list(rack = rk, asset_count = a$n, online = a$online,
             total_ru = h, used_ru = used_ru,
             free_ru = max(0L, h - used_ru)),
        cops_api_rack_power_block(rk, entry, rcx))
    })
    # Natural rack order (KH04 < KH10), matching the merged rack view.
    if (length(out))
      out <- out[order(vapply(out, function(r)
        cops_rack_sort_key(r$rack), character(1)))]
    unname(out)
  })
  cops_api_ok(ctx, rows, meta_extra = list(inventory_revision = rev,
                                           generation_id = gen))
}

#' GET /api/v1/racks/<rack> — one rack: config + placement rows +
#' lightweight asset cards (no full node objects).  Placement rows carry
#' per-node power provenance (power_state/power_w/power_status); the rack
#' block carries the shared aggregate totals — identical to the list row.
cops_api_rack_detail <- function(params, actor, ctx, captures) {
  rk <- captures[[1L]]
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  rev <- ctx_time("db", cops_inventory_rows_refresh(con = con))
  # rack = ? hits idx_inventory_rows_rack; COALESCE() would force a scan.
  rows <- ctx_time("db", DBI::dbGetQuery(con,
    paste0("SELECT i.asset_id, i.hostname, i.profile, i.rack, i.ru, ",
           "i.height, i.bmc_ip, i.cluster, i.updated_at, ",
           "a.status agent_status, ",
           "a.last_seen, a.agent_version ",
           "FROM inventory_rows i ",
           "LEFT JOIN assets a ON (a.asset_id = i.asset_id AND ",
           "  COALESCE(i.asset_id,'') != '') OR ",
           "  (COALESCE(i.asset_id,'') = '' AND ",
           "   COALESCE(i.bmc_ip,'') != '' AND ",
           "   COALESCE(a.agent_bmc_ip,'') != '' AND ",
           "   i.bmc_ip = a.agent_bmc_ip) ",
           "WHERE i.rack = ? ",
           "ORDER BY CAST(i.ru AS INTEGER)"), list(rk)))
  if (!nrow(rows))
    return(cops_api_error(ctx, 404L, "not_found", "unknown rack"))
  gen <- cops_etag_seed_snapshot()
  key <- sprintf("racks:detail|%s|%s|%s", rk, rev, gen)
  payload <- cops_read_cache(key, function() {
    rcx <- cops_api_rack_context(con)
    out <- lapply(seq_len(nrow(rows)), function(i) {
      row <- lapply(as.list(rows[i, , drop = FALSE]), function(v)
        if (length(v) == 0L || all(is.na(v))) NA else as.character(v))
      node <- rcx$resolve(row$hostname)
      kind <- cops_kind_from_profile(row$profile, row$hostname)
      row$is_server <- kind %in% c("server", "head", "storage")
      row$power_state <- cops_or_dash(
        if (!is.null(node)) node$bmc$power_state %||% node$power else NULL,
        "unknown")
      pw <- cops_power_draw_w(node)
      row$power_w <- if (is.finite(pw)) pw else NA_real_
      row$power_status <- cops_power_draw_status(node)
      row
    })
    entry <- if (!is.null(rcx$layout) && isTRUE(rcx$layout$configured))
      rcx$layout$racks[[rk]] else NULL
    c(list(rack = rk, placements = out),
      cops_api_rack_power_block(rk, entry, rcx))
  })
  cops_api_ok(ctx, payload, meta_extra = list(inventory_revision = rev,
                                              generation_id = gen))
}
