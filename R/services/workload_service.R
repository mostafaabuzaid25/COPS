# =============================================================================
# R/services/workload_service.R — login-node workload collection + reads
#
# The sweep is transport-only here: it asks each protected agent for
# /api/v1/agent/user-activity and /api/v1/processes (same API-first
# transport as cops_svc_agent_user_activity — never SSH), records samples,
# classifies, evaluates policies, and emits notifications.  Detection
# only — no process killing, suspension, migration, or scheduler
# mutation.
# =============================================================================

#' Fetch the two agent endpoints for one enrolled asset.  Returns
#' list(ok, user_activity, processes, error_code).  `fetch_fn` is the test
#' injection seam — signature fetch_fn(asset, path) -> parsed JSON list or
#' error condition object.
cops_workload_fetch <- function(asset, fetch_fn = NULL, timeout = 15L) {
  get_one <- function(path) {
    if (!is.null(fetch_fn)) {
      res <- tryCatch(fetch_fn(asset, path),
                      error = function(e) structure(
                        list(), class = "cops_fetch_error",
                        error_code = "fetch_error",
                        message = conditionMessage(e)))
      if (inherits(res, "cops_fetch_error") || !is.null(res$error_code))
        return(list(ok = FALSE, error_code = cops_or_dash(
          res$error_code, "fetch_error")))
      return(list(ok = TRUE, payload = res))
    }
    # Agents advertise several addresses (routes$agent); the listener may
    # not be bound on the first — walk every candidate, like the update
    # service does, instead of failing on the first refusal.
    urls <- if (exists("cops_agent_url_candidates"))
      cops_agent_url_candidates(asset, path) else cops_agent_url(asset, path)
    if (!length(urls) || is.null(urls))
      return(list(ok = FALSE, error_code = "no_route"))
    tls <- cops_agent_tls(asset)
    token <- if (exists("cops_agent_token")) {
      tryCatch(cops_or_dash(cops_agent_token(asset), ""),
               error = function(e) "")
    } else ""
    last_err <- "backend_unreachable"
    for (url in urls) {
      res <- tryCatch(cops_curl_get_json(url, token = token,
                                         timeout = timeout,
                                         ca = tls$ca, cert = tls$cert,
                                         key = tls$key),
                      error = function(e) structure(
                        list(), class = "cops_fetch_error",
                        message = conditionMessage(e)))
      # cops_curl_get_json wraps the endpoint body as {ok, output} — a
      # refused/failed call must fail the node, not register ok=1 with an
      # empty payload.
      if (!inherits(res, "cops_fetch_error") && !is.null(res) &&
          isTRUE(res$ok) && is.null(res$error_code))
        return(list(ok = TRUE, payload = res$output %||% list()))
      last_err <- cops_or_dash(res$error_code, "backend_unreachable")
    }
    list(ok = FALSE, error_code = last_err)
  }
  ua <- get_one("/api/v1/agent/user-activity")
  pr <- get_one("/api/v1/processes")
  list(ok = isTRUE(ua$ok) || isTRUE(pr$ok),
       user_activity = if (isTRUE(ua$ok)) ua$payload else NULL,
       processes = if (isTRUE(pr$ok)) pr$payload else NULL,
       error_code = if (!isTRUE(ua$ok) && !isTRUE(pr$ok))
         cops_or_dash(ua$error_code %||% pr$error_code,
                      "backend_unreachable") else "")
}

#' Normalize one merged-snapshot node record into the flat
#' load1/ncpu/memory_used_pct/gpu fields workload_samples stores.  The
#' cache nests metrics under os/hardware as {value,status,unit}
#' telemetry objects — NULL input returns NULL.
cops_workload_snapshot_normalize <- function(rec) {
  if (is.null(rec)) return(NULL)
  v <- function(x) if (is.list(x) && !is.null(x$value)) x$value else x
  num <- function(x) {
    nv <- suppressWarnings(as.numeric(x))
    if (length(nv) && is.finite(nv[1])) nv[1] else NA_real_
  }
  os <- rec$os %||% list()
  hw <- rec$hardware %||% list()
  mem_tot <- num(v(os$memory_total_mb) %||% hw$memory_mb)
  mem_avl <- num(v(os$memory_available_mb))
  mem_pct <- num(v(os$memory_pct))
  # A memory_pct of 0 while total/available exist is collector-broken —
  # derive the honest value from the counters instead.
  if (is.finite(mem_tot) && mem_tot > 0 && is.finite(mem_avl) &&
      (!is.finite(mem_pct) || mem_pct <= 0))
    mem_pct <- max(0, min(100, (1 - mem_avl / mem_tot) * 100))
  ncpu <- num(v(os$ncpu) %||% hw$cpu_cores)
  list(
    load1 = num(v(os$load_1) %||% v(os$loadavg)),
    ncpu = if (is.finite(ncpu)) as.integer(ncpu) else NA_integer_,
    memory_used_pct = mem_pct,
    gpu = rec$gpu %||% NULL)
}

#' Latest merged-snapshot record for `host` (load/ncpu/memory/gpu
#' context), normalized to the flat fields workload_samples stores.
#' Returns NULL without the cache module or without a match.
cops_workload_snapshot_node <- function(host) {
  if (!exists("cops_cache_read_live", mode = "function")) return(NULL)
  snap <- tryCatch(cops_cache_read_live(), error = function(e) NULL)
  nodes <- snap$nodes %||% NULL
  if (is.null(nodes)) return(NULL)
  rec <- if (!is.null(names(nodes)) && host %in% names(nodes)) {
    nodes[[host]]
  } else if (is.data.frame(nodes) && nrow(nodes)) {
    rn <- cops_or_dash(nodes$hostname %||% nodes$name %||% "", "")
    hit <- which(tolower(rn) == tolower(host))[1L]
    if (is.na(hit)) NULL else as.list(nodes[hit, , drop = FALSE])
  }
  cops_workload_snapshot_normalize(rec)
}

#' One sweep across the protected scope.  `fetch_fn` injects transport in
#' tests; `con`/`con_w` share connections when provided.  Returns a
#' summary — never throws for per-node failures (recorded as ok=0
#' samples).
cops_workload_sweep <- function(cfg = NULL, now = NULL, fetch_fn = NULL,
                                fleet = NULL, con_w = NULL) {
  loaded <- if (is.null(cfg)) cops_workload_policies() else
    list(ok = TRUE, cfg = cfg)
  if (!isTRUE(loaded$ok)) return(list(ok = FALSE, errors = loaded$errors))
  cfg <- loaded$cfg
  if (!isTRUE(cfg$enabled)) return(list(ok = TRUE, enabled = FALSE,
                                      nodes = 0L))
  own_w <- is.null(con_w)
  if (own_w) {
    con_w <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con_w), error = function(e) NULL),
            add = TRUE)
  }
  cops_workload_init_db(con_w)
  now <- now %||% Sys.time()
  collected_at <- format(now, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  scope <- cops_workload_scope(cfg, fleet)
  got <- 0L; failed <- 0L
  for (i in seq_len(nrow(scope))) {
    asset <- as.list(scope[i, , drop = FALSE])
    if (nrow(scope) && "os_hostname" %in% names(scope))
      asset$os_hostname <- scope$os_hostname[i]
    host <- asset$hostname
    if (!is.null(fleet) && nrow(fleet)) {
      # fetch_fn receives the real fleet row when available.
      hit <- fleet[cops_or_dash(fleet$asset_id, "") == asset$asset_id, ,
                   drop = FALSE]
      if (nrow(hit)) asset <- as.list(hit[1L, , drop = FALSE])
    }
    res <- tryCatch(cops_workload_fetch(asset, fetch_fn = fetch_fn),
                    error = function(e) list(ok = FALSE,
                      error_code = "fetch_error"))
    procs <- res$processes
    if (is.list(procs) && !is.data.frame(procs) && !is.null(procs$processes))
      procs <- procs$processes
    if (is.list(procs) && !is.data.frame(procs) && length(procs) &&
        is.list(procs[[1L]]))
      procs <- do.call(rbind, lapply(procs, function(p)
        as.data.frame(p, stringsAsFactors = FALSE)))
    cls <- if (isTRUE(res$ok) && is.data.frame(procs) && nrow(procs)) {
      cdf <- cops_workload_classify(procs, cfg)
      lapply(seq_len(nrow(cdf)), function(j)
        list(pid = suppressWarnings(as.integer(procs$pid[j])),
             classification = cdf$classification[j],
             confidence = cdf$confidence[j],
             workload = cdf$workload[j]))
    } else NULL
    sid <- cops_workload_record_sample(host, isTRUE(res$ok),
      res$user_activity, procs,
      snapshot_node = cops_workload_snapshot_node(host),
      con = con_w, error_code = cops_or_dash(res$error_code, ""),
      collected_at = collected_at, classifications = cls)
    if (isTRUE(res$ok)) got <- got + 1L else failed <- failed + 1L
  }
  ev <- cops_workload_evaluate(cfg, now = now, con_w = con_w,
                               fleet = fleet)
  # Fully-automatic notice templates promote+confirm+dispatch with zero
  # human clicks; everything else keeps the manual review path.  The
  # warning stack is optional at this boundary (the sweep also runs in
  # slim contexts that never source it).
  if (exists("cops_uwarn_auto_promote", mode = "function"))
    tryCatch(cops_uwarn_auto_promote(
               ev$transitions,
               max = cfg$notifications$max_events_per_cycle %||% 20L),
             error = function(e) {
               message("[COPS][workload] auto-promote failed: ",
                       conditionMessage(e)); NULL })
  notify <- tryCatch(cops_workload_notify(ev$transitions, cfg),
                     error = function(e) {
                       message("[COPS][workload] notify failed: ",
                               conditionMessage(e)); NULL })
  try(cops_workload_prune(cfg, con_w, now = now), silent = TRUE)
  list(ok = TRUE, enabled = TRUE, nodes = nrow(scope), reached = got,
       unreachable = failed, evaluated = ev$evaluated,
       skipped_stale = ev$skipped_stale,
       transitions = length(ev$transitions))
}

# --- Service boundary ------------------------------------------------------

.COPS_WORKLOAD_REVEAL_AUDIT <- new.env(parent = emptyenv())

#' TRUE when the actor may see usernames/PIDs; audits
#' "workload.users.view" at most once per actor+hour+process.
cops_workload_can_reveal <- function(actor) {
  reveal <- cops_is_permitted(actor, "user.activity.read") ||
    cops_is_permitted(actor, "workload.users.reveal")
  if (!reveal) return(FALSE)
  key <- sprintf("%s|%s", as.character(actor)[1L],
                 format(Sys.time(), "%Y%m%d%H", tz = "UTC"))
  if (!exists(key, envir = .COPS_WORKLOAD_REVEAL_AUDIT)) {
    assign(key, TRUE, envir = .COPS_WORKLOAD_REVEAL_AUDIT)
    tryCatch(cops_audit_log("workload.users.view", target = "workloads",
                            result = "ok", actor = actor, email = FALSE),
             error = function(e) NULL)
  }
  TRUE
}

cops_svc_workload_overview <- function(actor) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  reveal <- cops_workload_can_reveal(actor)
  con <- cops_workload_db()
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  cops_workload_init_db(con)
  latest <- cops_workload_scoped_latest(con = con)
  findings <- cops_workload_findings_page(
    con = con, params = list(limit = 50), reveal_users = reveal)
  open <- tryCatch(DBI::dbGetQuery(con, paste0(
    "SELECT state, COUNT(*) n FROM workload_findings ",
    "WHERE state IN ('pending','firing','recovering') GROUP BY state")),
    error = function(e) data.frame())
  counts <- setNames(as.list(rep(0L, 3)),
                     c("pending", "firing", "recovering"))
  if (nrow(open)) for (i in seq_len(nrow(open)))
    counts[[open$state[i]]] <- as.integer(open$n[i])
  list(ok = TRUE, data = list(
    nodes_monitored = nrow(latest[latest$ok == 1L, , drop = FALSE]),
    nodes_unreachable = nrow(latest[latest$ok == 0L, , drop = FALSE]),
    findings_pending = counts$pending,
    findings_firing = counts$firing,
    findings_recovering = counts$recovering,
    latest_findings = findings$rows,
    reveal = reveal), error = NULL)
}

cops_svc_workload_nodes <- function(actor) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  con <- cops_workload_db()
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  cops_workload_init_db(con)
  # Scope-filtered + deduped at the service boundary — one honest row per
  # protected node for every REST/UI consumer (no ghost hosts, no ties,
  # never-sampled nodes surface as no_sample).
  list(ok = TRUE,
       data = list(nodes = cops_workload_scoped_latest(con = con)),
       error = NULL)
}

cops_svc_workload_users <- function(actor, params = list()) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  reveal <- cops_workload_can_reveal(actor)
  con <- cops_workload_db()
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  cops_workload_init_db(con)
  page <- cops_workload_users_page(con = con, params = params,
                                   reveal_users = reveal)
  list(ok = TRUE, data = list(users = page$rows,
                              next_cursor = page$next_cursor,
                              has_more = page$has_more,
                              reveal = reveal), error = NULL)
}

cops_svc_workload_processes <- function(actor, params = list()) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  reveal <- cops_workload_can_reveal(actor)
  con <- cops_workload_db()
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  cops_workload_init_db(con)
  page <- cops_workload_processes_page(con = con, params = params,
                                       reveal_users = reveal)
  list(ok = TRUE, data = list(processes = page$rows,
                              next_cursor = page$next_cursor,
                              has_more = page$has_more,
                              reveal = reveal), error = NULL)
}

cops_svc_workload_findings <- function(actor, params = list()) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  reveal <- cops_workload_can_reveal(actor)
  con <- cops_workload_db()
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  cops_workload_init_db(con)
  page <- cops_workload_findings_page(con = con, params = params,
                                      reveal_users = reveal)
  list(ok = TRUE, data = list(findings = page$rows,
                              next_cursor = page$next_cursor,
                              has_more = page$has_more,
                              reveal = reveal), error = NULL)
}

cops_svc_workload_finding <- function(actor, finding_id) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  reveal <- cops_workload_can_reveal(actor)
  f <- cops_workload_finding(finding_id, reveal_users = reveal)
  if (is.null(f)) return(cops_error("not_found", "finding not found"))
  list(ok = TRUE, data = list(finding = f, reveal = reveal), error = NULL)
}

cops_svc_workload_trend <- function(actor, node, hours = 24L) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  if (!nzchar(cops_or_dash(node, "")))
    return(cops_error("invalid_request", "node is required"))
  list(ok = TRUE,
       data = list(trend = cops_workload_trend(node, hours)),
       error = NULL)
}

cops_svc_workload_policies <- function(actor) {
  if (!cops_is_permitted(actor, "workload.view"))
    return(cops_error("forbidden", "workload.view required"))
  loaded <- cops_workload_policies()
  list(ok = TRUE, data = list(policies = loaded$cfg,
                              valid = loaded$ok,
                              errors = loaded$errors,
                              path = loaded$path), error = NULL)
}

cops_svc_workload_policies_save <- function(cfg, actor) {
  if (!cops_is_permitted(actor, "workload.policy.manage"))
    return(cops_error("forbidden", "workload.policy.manage required"))
  res <- cops_workload_policies_save(cfg, actor = actor)
  if (!isTRUE(res$ok))
    return(cops_error("invalid_request",
                      paste(res$errors, collapse = "; ")))
  list(ok = TRUE, data = list(saved = TRUE, path = res$path), error = NULL)
}

cops_svc_workload_finding_ack <- function(finding_id, note, actor) {
  if (!cops_is_permitted(actor, "workload.finding.ack"))
    return(cops_error("forbidden", "workload.finding.ack required"))
  ok <- cops_workload_finding_ack(finding_id, actor, note)
  if (!ok) return(cops_error("not_found", "finding not found or closed"))
  tryCatch(cops_audit_log("workload.finding.ack", target = finding_id,
                          result = "ok", actor = actor, email = FALSE),
           error = function(e) NULL)
  list(ok = TRUE, data = list(acknowledged = TRUE), error = NULL)
}

cops_svc_workload_finding_suppress <- function(finding_id, until, actor) {
  if (!cops_is_permitted(actor, "workload.finding.suppress"))
    return(cops_error("forbidden", "workload.finding.suppress required"))
  ok <- cops_workload_finding_suppress(finding_id, actor, until)
  if (!ok) return(cops_error("invalid_request",
                           "finding not found/closed or bad until"))
  tryCatch(cops_audit_log("workload.finding.suppress",
                          target = finding_id, result = "ok",
                          actor = actor, email = FALSE),
           error = function(e) NULL)
  list(ok = TRUE, data = list(suppressed = TRUE), error = NULL)
}

cops_svc_workload_finding_unsuppress <- function(finding_id, actor) {
  if (!cops_is_permitted(actor, "workload.finding.suppress"))
    return(cops_error("forbidden", "workload.finding.suppress required"))
  ok <- cops_workload_finding_unsuppress(finding_id, actor)
  if (!ok) return(cops_error("not_found", "finding not suppressed"))
  list(ok = TRUE, data = list(unsuppressed = TRUE), error = NULL)
}
