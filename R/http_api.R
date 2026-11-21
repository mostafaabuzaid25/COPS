# =============================================================================
# R/http_api.R — browser-facing REST surface served in-process by Shiny
# =============================================================================
#
# app.R exposes `ui <- function(req)`; for requests under /api/v1/ this
# module returns an httpResponse instead of the app page.  Reads hit SQLite
# directly in-process — no Rscript/collector subprocess is spawned on a hot
# read path (spec Part 20), and the browser stays same-origin with the app
# so the existing tunnel/reverse-proxy/auth story is unchanged.
#
# Auth: X-COPS-Session (the same session token the app stores in
# localStorage).  Every route declares the capability it requires —
# authorization is server-side before a single row is read (Part 83).
# The REST surface applies the SAME policy as the browser restore path
# (cops_auth_session_context): auth-mode control file NORMAL (503
# otherwise), a live session row (401), an ALLOWED access state (403),
# then the route capability (403).
#
# Instrumentation (Part 1): every response carries Server-Timing with
# db/serialize/total; slow requests (COPS_API_SLOW_MS, default 500) log a
# JSONL line; per-route counters back /api/v1/metrics.

# --- instrumentation ---------------------------------------------------------

.cops_api_metrics <- new.env(parent = emptyenv())
.cops_api_metrics$routes <- new.env(parent = emptyenv())
.cops_api_metrics$requests <- 0L
.cops_api_metrics$slow <- 0L
.cops_api_metrics$bytes <- 0
.cops_api_metrics$errors <- 0L
.cops_api_metrics$started <- Sys.time()

cops_api_slow_ms <- function() {
  v <- suppressWarnings(as.numeric(Sys.getenv("COPS_API_SLOW_MS", "500")))
  if (is.na(v) || v < 1) 500 else v
}

cops_api_metrics_note <- function(route, ms, bytes, status) {
  m <- .cops_api_metrics
  m$requests <- m$requests + 1L
  m$bytes <- m$bytes + bytes
  if (status >= 400L) m$errors <- m$errors + 1L
  if (status == 429L) m$rate_limited <- (m$rate_limited %||% 0L) + 1L
  if (ms >= cops_api_slow_ms()) m$slow <- m$slow + 1L
  e <- if (exists(route, envir = m$routes)) get(route, envir = m$routes)
       else list(n = 0L, total_ms = 0, durs = numeric(0), errors = 0L)
  e$n <- e$n + 1L
  e$total_ms <- e$total_ms + ms
  if (status >= 400L) e$errors <- (e$errors %||% 0L) + 1L
  # Bounded ring for p50/p95/p99 — last 200 samples per route.
  e$durs <- utils::tail(c(e$durs, ms), 200L)
  assign(route, e, envir = m$routes)
  invisible(TRUE)
}

#' Metrics key for a matched route: the route TEMPLATE, never the concrete
#' path.  Keying on the raw path made the per-route table grow by one
#' 200-sample ring per distinct asset/job id (and per 404 probe path) —
#' unbounded memory for a long-lived process and a trivially triggerable
#' growth vector.  Capture groups collapse to `{id}`; alternations keep
#' their literal choices.
.cops_route_template <- function(pat) {
  t <- sub("\\$$", "", sub("^\\^", "", pat))
  t <- gsub("\\(([A-Za-z|_-]+)\\)", "{\\1}", t)
  gsub("\\([^()]*\\)", "{id}", t)
}

cops_api_metrics_snapshot <- function() {
  m <- .cops_api_metrics
  routes <- lapply(ls(m$routes), function(r) {
    e <- get(r, envir = m$routes)
    d <- sort(e$durs)
    q <- function(p) if (length(d)) d[max(1L, ceiling(length(d) * p))] else 0
    list(requests = e$n, errors = as.integer(e$errors %||% 0L),
         mean_ms = round(e$total_ms / max(1, e$n), 1),
         p50_ms = round(q(.50), 1), p95_ms = round(q(.95), 1),
         p99_ms = round(q(.99), 1))
  })
  names(routes) <- ls(m$routes)
  list(requests = m$requests, slow_requests = m$slow, errors = m$errors,
       rate_limited = as.integer(m$rate_limited %||% 0L),
       bytes_sent = m$bytes,
       uptime_s = round(as.numeric(difftime(Sys.time(), m$started,
                                            units = "secs")), 1),
       routes = routes)
}

cops_api_slow_log <- function(entry) {
  line <- tryCatch(as.character(
    jsonlite::toJSON(entry, auto_unbox = TRUE)), error = function(e) NULL)
  if (is.null(line)) return(invisible(FALSE))
  dir <- tryCatch(dirname(cops_registry_path()), error = function(e) "")
  if (!nzchar(dir) || !dir.exists(dir)) dir <- tempdir()
  tryCatch(cat(line, "\n", file = file.path(dir, "api-slow.log"),
               append = TRUE), error = function(e) NULL)
  invisible(TRUE)
}

# --- request plumbing --------------------------------------------------------

cops_request_id <- function() {
  sprintf("req-%s", substr(cops_registry_sha256(
    paste(runif(1L), Sys.time(), Sys.getpid())), 1L, 12L))
}

# --- request limits ----------------------------------------------------------
# Mutation routes (POST/PUT/PATCH/DELETE) carry JSON bodies; reads are
# bodiless GETs.  Three independent guards, all configured by env so a
# deployment can tighten without a code change:
#   COPS_API_MAX_BODY       bytes, default 1 MiB   -> 413
#   COPS_API_MUTATE_LIMIT   mutations per window   -> 429 (+Retry-After)
#   COPS_API_MUTATE_WINDOW  seconds, default 60

COPS_API_MUTATE_METHODS <- c("POST", "PUT", "PATCH", "DELETE")

cops_api_max_body_bytes <- function() {
  v <- suppressWarnings(as.numeric(
    Sys.getenv("COPS_API_MAX_BODY", "1048576")))
  if (is.na(v) || v < 1024) 1048576 else v
}

cops_api_mutate_rate <- function() {
  lim <- suppressWarnings(as.numeric(
    Sys.getenv("COPS_API_MUTATE_LIMIT", "120")))
  win <- suppressWarnings(as.numeric(
    Sys.getenv("COPS_API_MUTATE_WINDOW", "60")))
  list(limit = if (is.na(lim) || lim < 1) 120 else lim,
       window = if (is.na(win) || win < 1) 60 else win)
}

#' Header reader tolerant of Rook CGI naming: httpuv exposes request
#' headers as HTTP_* and also sets CONTENT_TYPE/CONTENT_LENGTH per CGI.
.cops_api_req_header <- function(req, key, default = "") {
  if (exists("cops_request_value", mode = "function"))
    return(cops_request_value(req, key, default))
  v <- tryCatch(req[[key]], error = function(e) NULL)
  if (is.null(v) || !length(v) || is.na(v[1L])) return(default)
  out <- as.character(v[1L])[1L]
  if (is.na(out)) default else out
}

.cops_api_content_length <- function(req) {
  cl <- suppressWarnings(as.numeric(c(
    .cops_api_req_header(req, "CONTENT_LENGTH"),
    .cops_api_req_header(req, "HTTP_CONTENT_LENGTH"))))
  cl <- cl[is.finite(cl)]
  if (length(cl)) max(cl) else NA_real_
}

#' Centralized mutation guard — runs after auth+authz, before the handler.
#' Returns an httpResponse to short-circuit, or NULL to proceed.
#' Rate limiting fails OPEN: a missing/broken auth-runtime DB must never
#' block legitimate mutations (authorization already ran).
cops_api_mutation_guard <- function(req, ctx, actor,
                                    rate_check = NULL) {
  limit <- cops_api_max_body_bytes()
  cl <- .cops_api_content_length(req)
  if (is.finite(cl) && cl > limit)
    return(cops_api_error(ctx, 413L, "payload_too_large", sprintf(
      "request body exceeds the %d-byte limit", limit)))
  ctype <- tolower(c(
    .cops_api_req_header(req, "CONTENT_TYPE"),
    .cops_api_req_header(req, "HTTP_CONTENT_TYPE")))
  ctype <- ctype[!is.na(ctype) & nzchar(ctype)]
  has_body <- is.finite(cl) && cl > 0
  if (length(ctype) && !startsWith(ctype[1L], "application/json") &&
      (has_body || !is.finite(cl)))
    return(cops_api_error(ctx, 415L, "unsupported_media_type",
                          "mutation bodies must be application/json"))
  rate <- cops_api_mutate_rate()
  checker <- rate_check %||%
    if (exists("cops_rate_limit_check", mode = "function"))
      cops_rate_limit_check else NULL
  if (is.null(checker)) return(NULL)
  ip <- if (exists("cops_request_source_ip", mode = "function"))
    cops_request_source_ip(req) else
    .cops_api_req_header(req, "REMOTE_ADDR", "unknown")
  res <- tryCatch(checker(
    c(paste0("api:mutate:user:",
             tolower(substr(cops_or_dash(actor, "unknown"), 1L, 64L))),
      paste0("api:mutate:ip:", substr(cops_or_dash(ip, "unknown"),
                                     1L, 64L))),
    rate$limit, rate$window), error = function(e) NULL)
  if (is.null(res) || isTRUE(res$allowed)) return(NULL)
  cops_api_respond(
    list(ok = FALSE, error = list(
      code = "rate_limited",
      message = sprintf("mutation rate limit exceeded (%d per %ds)",
                        rate$limit, rate$window))),
    ctx, status = 429L,
    extra_headers = list(`Retry-After` =
                           as.character(ceiling(rate$window))))
}

#' Percent-decode one query component.  utils::URLdecode turns a malformed
#' escape ("%zz", trailing "%") into a warning plus a NUL byte — surfaced
#' as a structured 400 instead of a 500 with a request id.
.cops_url_decode <- function(x) {
  out <- tryCatch(utils::URLdecode(gsub("+", " ", x, fixed = TRUE)),
                  warning = function(w) NULL, error = function(e) NULL)
  if (is.null(out) || length(out) != 1L || is.na(out))
    stop(structure(
      list(message = "malformed percent-encoding in query string",
           call = NULL),
      class = c("cops_bad_query", "error", "condition")))
  out
}

cops_query_params <- function(req) {
  qs <- req$QUERY_STRING %||% ""
  qs <- sub("^\\?", "", qs)
  if (!nzchar(qs)) return(list())
  out <- list()
  for (pair in strsplit(qs, "&", fixed = TRUE)[[1L]]) {
    kv <- strsplit(pair, "=", fixed = TRUE)[[1L]]
    if (!length(kv)) next
    k <- .cops_url_decode(kv[1L])
    v <- if (length(kv) > 1L)
      .cops_url_decode(paste(kv[-1L], collapse = "=")) else ""
    if (nzchar(k)) out[[k]] <- v
  }
  out
}

#' Authentication control mode as seen by the REST surface.  A missing
#' cops_auth_mode() (minimal harness) is LOCKDOWN — never permission.
cops_api_auth_mode <- function() {
  tryCatch(cops_auth_mode(), error = function(e) "LOCKDOWN")
}

#' Access-policy revalidation for an authenticated API actor.  Only a BAN
#' revokes sessions; an operator demoting a user to PENDING (or a removed
#' grant) leaves the session row ACTIVE.  The Shiny side re-checks policy
#' on its revalidation timer (cops_auth_session_context) — the REST
#' surface must apply the same decision per request.  An explicit
#' non-ALLOWED user_access row denies; NO row resolves the configured
#' default state (PENDING unless access_policy.default_state says
#' otherwise) — identical to cops_user_access_state_read on the browser
#' path, so a sessioned account with no access row is denied here exactly
#' as the 15 s timer would log it out.  Service principals carry no
#' access row.  Fails closed when the auth store is unreadable.
#'
#' Residual vs the browser timer (documented, not silently dropped): the
#' timer also re-checks Linux-account existence and ACTIVE password
#' state per 15 s.  REST skips the per-request getent/password reads —
#' managed revocation paths (ban, remove, password change) revoke the
#' shared session row itself, so REST dies with the browser; only an
#' OS-level account deletion with no browser open can outlive the row
#' until session expiry.
cops_api_access_state <- function(user) {
  if (exists("cops_is_service_principal", mode = "function") &&
      isTRUE(cops_is_service_principal(user))) return("ALLOWED")
  if (!exists("cops_auth_db", mode = "function")) return("UNAVAILABLE")
  tryCatch({
    con <- cops_auth_db()
    on.exit(cops_auth_db_close(con))
    if (exists("cops_user_access_state_read", mode = "function")) {
      # Canonical reader on the caller-owned connection.  linux_exists =
      # TRUE skips the getent — see the residual note above.
      return(toupper(cops_user_access_state_read(user, con,
                                               linux_exists = TRUE)))
    }
    # Minimal-harness fallback (auth_access.R not sourced): same row
    # semantics — an explicit state wins, no row falls back to the
    # configured default.
    r <- DBI::dbGetQuery(con,
      "SELECT state FROM user_access WHERE username = :u LIMIT 1",
      list(u = user))
    if (nrow(r)) return(toupper(cops_registry_str(r$state[1L])))
    if (exists("cops_auth_cfg", mode = "function"))
      return(toupper(cops_auth_cfg("access_policy", "default_state") %||%
                       "PENDING"))
    "PENDING"
  }, error = function(e) "UNAVAILABLE")
}

#' Resolve the request principal.  Returns list(actor=<username>) on
#' success, otherwise list(actor=NULL, status, code, message) describing
#' exactly why — so a paused service, a dead token and a revoked account
#' are three distinguishable answers, not one generic 401.
cops_api_authenticate <- function(req) {
  deny <- function(status, code, message)
    list(actor = NULL, status = status, code = code, message = message)
  mode <- cops_api_auth_mode()
  if (!identical(mode, "NORMAL"))
    return(deny(503L, "auth_unavailable", sprintf(
      "authentication control is in %s mode; the API is paused", mode)))
  tok <- req$HTTP_X_COPS_SESSION %||% ""
  if (!nzchar(tok))
    return(deny(401L, "unauthenticated", "X-COPS-Session missing or expired"))
  ip <- if (exists("cops_request_source_ip", mode = "function"))
    cops_request_source_ip(req) else .cops_api_req_header(req, "REMOTE_ADDR")
  row <- tryCatch(cops_session_validate(tok, source_ip = ip),
                  error = function(e) NULL)
  if (is.null(row))
    return(deny(401L, "unauthenticated", "X-COPS-Session missing or expired"))
  user <- cops_registry_str(row$username[1L])
  if (is.na(user) || !nzchar(user))
    return(deny(401L, "unauthenticated", "X-COPS-Session missing or expired"))
  state <- cops_api_access_state(user)
  if (!identical(state, "ALLOWED"))
    return(deny(403L, "access_denied", if (identical(state, "UNAVAILABLE"))
      "access policy store unavailable" else sprintf(
      "account access is %s; contact an administrator", state)))
  list(actor = user)
}

cops_actor_can <- function(actor, cap) {
  if (!nzchar(actor %||% "")) return(FALSE)
  caps <- tryCatch(cops_user_capabilities(actor), error = function(e) NULL)
  if (is.null(caps)) return(FALSE)
  "*" %in% caps || cap %in% caps
}

#' JSON response builder — envelope per Part 82 plus Server-Timing/ETag.
cops_api_respond <- function(body, ctx, etag = NULL, status = 200L,
                             extra_headers = list()) {
  t_ser <- proc.time()[["elapsed"]]
  txt <- as.character(jsonlite::toJSON(body, auto_unbox = TRUE,
                                       na = "null", digits = 10))
  ser_ms <- (proc.time()[["elapsed"]] - t_ser) * 1000
  total_ms <- (proc.time()[["elapsed"]] - ctx$t0) * 1000
  n_bytes <- nchar(txt, type = "bytes")
  hdrs <- c(list(
    `Cache-Control` = "no-store",
    `X-Content-Type-Options` = "nosniff",
    `Server-Timing` = sprintf(
      "db;dur=%.1f, serialize;dur=%.1f, total;dur=%.1f",
      ctx$db_ms, ser_ms, total_ms),
    `X-Request-Id` = ctx$request_id),
    if (!is.null(etag)) list(ETag = etag) else list(),
    extra_headers)
  cops_api_metrics_note(ctx$metrics_key %||% ctx$route, total_ms, n_bytes,
                        status)
  if (total_ms >= cops_api_slow_ms())
    cops_api_slow_log(list(request_id = ctx$request_id, route = ctx$route,
      method = ctx$method, duration_ms = round(total_ms, 1),
      db_ms = round(ctx$db_ms, 1), serialize_ms = round(ser_ms, 1),
      response_bytes = n_bytes, status = status))
  if (n_bytes > 5 * 1024 * 1024)
    warning("COPS API oversize response ", round(n_bytes / 1048576, 1),
            "MB on ", ctx$route)
  else if (n_bytes > 1 * 1024 * 1024)
    message("COPS API large response ", round(n_bytes / 1048576, 2),
            "MB on ", ctx$route)
  shiny::httpResponse(status = status, content_type = "application/json",
                      content = txt, headers = hdrs)
}

cops_api_error <- function(ctx, status, code, message) {
  cops_api_respond(list(ok = FALSE,
    error = list(code = code, message = message)), ctx, status = status)
}

cops_api_ok <- function(ctx, data, page = NULL, meta_extra = list()) {
  meta <- c(list(request_id = ctx$request_id,
                 generation_id = tryCatch(cops_snapshot_generation(),
                                          error = function(e) ""),
                 inventory_revision = ctx$inventory_revision),
            meta_extra)
  cops_api_respond(
    c(list(ok = TRUE, data = data),
      if (!is.null(page)) list(page = page) else list(),
      list(meta = meta)), ctx, etag = ctx$etag)
}

#' ETag helpers — change detectors are cheap SQL/reads, never full scans.
cops_assets_etag_seed <- function(ctx) {
  ctx_time("db", {
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    r <- DBI::dbGetQuery(con,
      "SELECT COUNT(*) n, COALESCE(MAX(updated_at),'') u FROM assets")
    sprintf("%s:%s", r$n[1], r$u[1])
  })
}

#' Time a chunk against the request's db budget.
ctx_time <- function(what, expr) {
  ctx <- .cops_current_ctx
  t <- proc.time()[["elapsed"]]
  out <- tryCatch(expr, error = function(e)
    stop(structure(list(message = conditionMessage(e),
                        call = conditionCall(e)),
                   class = unique(c(class(e), "cops_db_error",
                                    "error", "condition")))))
  el <- (proc.time()[["elapsed"]] - t) * 1000
  if (!is.null(ctx)) {
    if (identical(what, "db")) ctx$db_ms <- ctx$db_ms + el
    else ctx$other_ms <- ctx$other_ms + el
  }
  out
}

.cops_current_ctx <- NULL

#' ETag = sha256(route | sorted query | generation | inventory revision).
#' If-None-Match match -> 304 with the timing headers still attached.
cops_etag <- function(ctx, seed) {
  sprintf("\"%s\"", substr(cops_registry_sha256(paste(
    ctx$route, ctx$query_string, seed)), 1L, 32L))
}

# --- route table -------------------------------------------------------------
# Each entry: list(pattern = "^/api/v1/...$" with named captures via
# parentheses, method, capability, handler(params, actor, ctx)).
# Capability strings use the colon form checked by cops_actor_can().

#' Lazy handler reference: keeps this route table loadable without the
#' optional user-accountability route module, resolving the function at
#' dispatch time instead of table-build time.
cops_api_lazy <- function(fn_name) {
  force(fn_name)
  function(params, actor, ctx, captures) {
    fn <- get0(fn_name, mode = "function")
    # Missing module (deployment misconfiguration): an honest 501 names
    # the gap — NULL(...) would surface as an opaque dispatch 500.
    if (is.null(fn))
      return(cops_api_error(ctx, 501L, "not_implemented",
        sprintf("endpoint module unavailable (%s)", fn_name)))
    fn(params, actor, ctx, captures)
  }
}

cops_api_routes <- function() {
  list(
    list(pat = "^/api/v1/assets$", method = "GET",
         cap = "agent:read", handler = cops_api_assets_list),
    list(pat = "^/api/v1/assets/([A-Za-z0-9._:-]{1,96})$", method = "GET",
         cap = "agent:read", handler = cops_api_asset_detail),
    # v16: canonical operator BMC assignment (assets.bmc_ip_assigned).
    # The service re-enforces the capability so RBAC never depends on
    # the route table alone.
    list(pat = "^/api/v1/assets/([A-Za-z0-9._:-]{1,96})/bmc$",
         method = "POST", cap = "asset:bmc:manage",
         handler = cops_api_asset_bmc_assign),
    list(pat = "^/api/v1/assets/([A-Za-z0-9._:-]{1,96})/identity-history$",
         method = "GET", cap = "identity:read",
         handler = cops_api_asset_identity_history),
    # P7 lazy domain reads — one telemetry domain per request so a drawer
    # tab never pulls the whole node object.  The segment whitelist keeps
    # unknown domains a clean 404 at route level.
    list(pat = paste0("^/api/v1/assets/([A-Za-z0-9._:-]{1,96})/",
                      "(hardware|sensors|network|storage|gpu|sel|topology)$"),
         method = "GET", cap = "agent:read",
         handler = cops_api_asset_domain,
         etag = cops_etag_seed_snapshot),
    list(pat = "^/api/v1/assets/([A-Za-z0-9._:-]{1,96})/jobs$",
         method = "GET", cap = "jobs:view",
         handler = cops_api_asset_jobs,
         etag = cops_etag_seed_jobs_scope),
    list(pat = "^/api/v1/assets/([A-Za-z0-9._:-]{1,96})/history$",
         method = "GET", cap = "agent:read",
         handler = cops_api_asset_history,
         etag = cops_etag_seed_snapshot),
    # P7 rack-scoped reads — per-rack aggregates and one-rack placement
    # rows; never a full-datacenter derivation.
    # Authenticated landing: small registry/job/cache-meta aggregate for the
    # first Racks paint — never parses the fleet snapshot.
    list(pat = "^/api/v1/landing$", method = "GET",
         cap = "inventory:view", handler = cops_api_landing,
         etag = cops_etag_seed_racks),
    list(pat = "^/api/v1/racks$", method = "GET",
         cap = "inventory:view", handler = cops_api_racks_list,
         etag = cops_etag_seed_racks),
    list(pat = "^/api/v1/racks/([A-Za-z0-9._:-]{1,64})$", method = "GET",
         cap = "inventory:view", handler = cops_api_rack_detail,
         etag = cops_etag_seed_racks),
    list(pat = "^/api/v1/identity-history$", method = "GET",
         cap = "identity:read", handler = cops_api_identity_history),
    list(pat = "^/api/v1/inventory$", method = "GET",
         cap = "inventory:view", handler = cops_api_inventory_list),
    # v16 durable outbox: pending/failed csv_sync_events for the
    # canonical racks.csv path — drives the Active Inventory sync badge.
    list(pat = "^/api/v1/inventory/csv-sync$", method = "GET",
         cap = "inventory:view", handler = cops_api_inventory_csv_sync),
    list(pat = "^/api/v1/jobs$", method = "GET",
         cap = "jobs:view", handler = cops_api_jobs_list),
    # Standardized submission: POST /api/v1/jobs {type, parameters} ->
    # 202 + Location.  The per-type capability (spec §76) is checked
    # inside the handler against the type registry — route-level auth
    # only guarantees an authenticated operator.
    list(pat = "^/api/v1/jobs$", method = "POST",
         cap = "jobs:view", handler = cops_api_job_submit),
    # NOTE: no /jobs/<type> POST alias — a single-segment verb alias
    # would shadow GET /jobs/<id> for every lowercase id.
    list(pat = "^/api/v1/jobs/([A-Za-z0-9._:-]{1,96})$", method = "GET",
         cap = "jobs:details", handler = cops_api_job_detail),
    list(pat = "^/api/v1/jobs/([A-Za-z0-9._:-]{1,96})/events$",
         method = "GET", cap = "jobs:details", handler = cops_api_job_events),
    # SSE-format delta endpoint (spec §30): httpuv's request/response
    # model cannot hold a stream open, so this returns the events after
    # Last-Event-ID (or ?after=) framed as text/event-stream — the same
    # wire contract a fetch-stream client parses.  Live push rides the
    # authenticated Shiny WS channel (spec §39 option A); this endpoint +
    # the /events JSON route are the mandated fallback (§41).
    list(pat = "^/api/v1/jobs/([A-Za-z0-9._:-]{1,96})/events/stream$",
         method = "GET", cap = "jobs:details",
         handler = cops_api_job_events_stream),
    # Cancel/retry admit at jobs:view, then cops_api_job_action_guard
    # enforces the job TYPE's declared capability (jobs:manage for
    # unregistered rows) — the effective gate is always stricter than the
    # route annotation.
    list(pat = "^/api/v1/jobs/([A-Za-z0-9._:-]{1,96})/cancel$",
         method = "POST", cap = "jobs:view", handler = cops_api_job_cancel),
    list(pat = "^/api/v1/jobs/([A-Za-z0-9._:-]{1,96})/retry$",
         method = "POST", cap = "jobs:view", handler = cops_api_job_retry),
    # Record deletion — jobs:manage, terminal rows only.
    list(pat = "^/api/v1/jobs/([A-Za-z0-9._:-]{1,96})/delete$",
         method = "POST", cap = "jobs:view", handler = cops_api_job_delete),
    list(pat = "^/api/v1/jobs/clear-terminal$",
         method = "POST", cap = "jobs:manage", handler = cops_api_jobs_clear),
    list(pat = "^/api/v1/profile-jobs$", method = "GET",
         cap = "agent:read", handler = cops_api_profile_jobs),
    list(pat = "^/api/v1/dashboard/summary$", method = "GET",
         cap = "dashboard:view", handler = cops_api_dashboard_summary),
    # Login-node workload console (masked users without a reveal grant).
    list(pat = "^/api/v1/workloads/overview$", method = "GET",
         cap = "workload:view", handler = cops_api_workloads_overview),
    list(pat = "^/api/v1/workloads/nodes$", method = "GET",
         cap = "workload:view", handler = cops_api_workloads_nodes),
    list(pat = "^/api/v1/workloads/users$", method = "GET",
         cap = "workload:view", handler = cops_api_workloads_users),
    list(pat = "^/api/v1/workloads/processes$", method = "GET",
         cap = "workload:view", handler = cops_api_workloads_processes),
    list(pat = "^/api/v1/workloads/findings$", method = "GET",
         cap = "workload:view", handler = cops_api_workloads_findings),
    list(pat = "^/api/v1/workloads/trend$", method = "GET",
         cap = "workload:view", handler = cops_api_workloads_trend),
    list(pat = "^/api/v1/workloads/policies$", method = "GET",
         cap = "workload:view", handler = cops_api_workloads_policies),
    list(pat = "^/api/v1/workloads/policies$", method = "PUT",
         cap = "workload:policy:manage",
         handler = cops_api_workloads_policies_save),
    list(pat = "^/api/v1/workloads/findings/([A-Za-z0-9._:-]{1,96})$",
         method = "GET", cap = "workload:view",
         handler = cops_api_workloads_finding),
    list(pat = "^/api/v1/workloads/findings/([A-Za-z0-9._:-]{1,96})/ack$",
         method = "POST", cap = "workload:finding:ack",
         handler = cops_api_workloads_finding_ack),
    list(pat = "^/api/v1/workloads/findings/([A-Za-z0-9._:-]{1,96})/suppress$",
         method = "POST", cap = "workload:finding:suppress",
         handler = cops_api_workloads_finding_suppress),
    list(pat = "^/api/v1/workloads/findings/([A-Za-z0-9._:-]{1,96})/unsuppress$",
         method = "POST", cap = "workload:finding:suppress",
         handler = cops_api_workloads_finding_unsuppress),
    # --- user accountability / reputation / warnings ----------------------
    list(pat = "^/api/v1/users$", method = "GET",
         cap = "user:profile:view", handler = cops_api_lazy("cops_api_users_list")),
    list(pat = "^/api/v1/users/sync$", method = "POST",
         cap = "user:profile:manage", handler = cops_api_lazy("cops_api_users_sync")),
    list(pat = "^/api/v1/users/([A-Za-z0-9._:-]{1,96})$", method = "GET",
         cap = "user:profile:view", handler = cops_api_lazy("cops_api_users_get")),
    list(pat = "^/api/v1/users/([A-Za-z0-9._:-]{1,96})/credits$",
         method = "GET", cap = "user:profile:view",
         handler = cops_api_lazy("cops_api_users_credits")),
    list(pat = "^/api/v1/users/([A-Za-z0-9._:-]{1,96})/notices$",
         method = "GET", cap = "user:warning:history:view",
         handler = cops_api_lazy("cops_api_users_notices")),
    list(pat = "^/api/v1/users/([A-Za-z0-9._:-]{1,96})/verify-email$",
         method = "POST", cap = "user:profile:manage",
         handler = cops_api_lazy("cops_api_users_verify_email")),
    list(pat = "^/api/v1/users/([A-Za-z0-9._:-]{1,96})/credit-reset$",
         method = "POST", cap = "reputation:credit:reset",
         handler = cops_api_lazy("cops_api_users_credit_reset")),
    list(pat = "^/api/v1/incidents$", method = "GET",
         cap = "user:profile:view", handler = cops_api_lazy("cops_api_incidents_list")),
    list(pat = "^/api/v1/incidents/from-finding/([A-Za-z0-9._:-]{1,96})$",
         method = "POST", cap = "reputation:incident:review",
         handler = cops_api_lazy("cops_api_incidents_from_finding")),
    list(pat = "^/api/v1/incidents/([A-Za-z0-9._:-]{1,96})/confirm$",
         method = "POST", cap = "reputation:incident:review",
         handler = cops_api_lazy("cops_api_incidents_confirm")),
    list(pat = "^/api/v1/incidents/([A-Za-z0-9._:-]{1,96})/overturn$",
         method = "POST", cap = "reputation:incident:review",
         handler = cops_api_lazy("cops_api_incidents_overturn")),
    list(pat = "^/api/v1/incidents/([A-Za-z0-9._:-]{1,96})/resolve$",
         method = "POST", cap = "reputation:incident:review",
         handler = cops_api_lazy("cops_api_incidents_resolve")),
    list(pat = "^/api/v1/warnings/templates$", method = "GET",
         cap = "user:warning:view", handler = cops_api_lazy("cops_api_warn_templates")),
    list(pat = "^/api/v1/warnings/templates/([A-Za-z0-9._:-]{1,96})$",
         method = "PUT", cap = "user:warning:templates:manage",
         handler = cops_api_lazy("cops_api_warn_template_save")),
    list(pat = "^/api/v1/warnings/preview$", method = "POST",
         cap = "user:warning:view", handler = cops_api_lazy("cops_api_warn_preview")),
    list(pat = "^/api/v1/warnings/send$", method = "POST",
         cap = "user:warning:send", handler = cops_api_lazy("cops_api_warn_send")),
    list(pat = "^/api/v1/warnings/deliveries$", method = "GET",
         cap = "user:warning:history:view",
         handler = cops_api_lazy("cops_api_warn_deliveries")),
    list(pat = "^/api/v1/warnings/([A-Za-z0-9._:-]{1,96})/resend$",
         method = "POST", cap = "user:warning:send",
         handler = cops_api_lazy("cops_api_warn_resend")),
    # --- spec-named aliases: user-profiles + reputation trees --------------
    list(pat = "^/api/v1/user-profiles$", method = "GET",
         cap = "user:profile:view", handler = cops_api_lazy("cops_api_users_list")),
    list(pat = "^/api/v1/user-profiles/([A-Za-z0-9._:-]{1,96})$",
         method = "GET", cap = "user:profile:view",
         handler = cops_api_lazy("cops_api_users_get")),
    list(pat = "^/api/v1/user-profiles/([A-Za-z0-9._:-]{1,96})/activity$",
         method = "GET", cap = "user:profile:view",
         handler = cops_api_lazy("cops_api_users_activity")),
    list(pat = "^/api/v1/user-profiles/([A-Za-z0-9._:-]{1,96})/reputation$",
         method = "GET", cap = "user:profile:view",
         handler = cops_api_lazy("cops_api_users_reputation")),
    list(pat = "^/api/v1/reputation/incidents$", method = "GET",
         cap = "user:profile:view",
         handler = cops_api_lazy("cops_api_incidents_list")),
    list(pat = "^/api/v1/reputation/incidents/([A-Za-z0-9._:-]{1,96})/review$",
         method = "POST", cap = "reputation:incident:review",
         handler = cops_api_lazy("cops_api_incidents_review")),
    list(pat = "^/api/v1/reputation/incidents/([A-Za-z0-9._:-]{1,96})/appeal$",
         method = "POST", cap = "reputation:incident:appeal",
         handler = cops_api_lazy("cops_api_incidents_appeal")),
    list(pat = "^/api/v1/reputation/groups$", method = "GET",
         cap = "reputation:groups:view",
         handler = cops_api_lazy("cops_api_reputation_groups")),
    list(pat = "^/api/v1/reputation/policies$", method = "GET",
         cap = "user:profile:view",
         handler = cops_api_lazy("cops_api_reputation_policies")),
    # Read-only infrastructure-PKI status (certs/CA endpoint/DNS). Same
    # admin gate as /api/v1/metrics — status reads, never mutations.
    list(pat = "^/api/v1/pki/status$", method = "GET",
         cap = "config:admin", handler = cops_api_lazy("cops_api_pki_status")),
    list(pat = "^/api/v1/metrics$", method = "GET",
         cap = "config:admin", handler = cops_api_metrics_route)
  )
}

#' ui(req) hook — returns an httpResponse for /api/v1/* or NULL to fall
#' through to the app page.  Never throws: an unexpected handler error is
#' a JSON 500 with a request id, not a broken websocket handshake.
cops_http_api <- function(req) {
  path <- req$PATH_INFO %||% "/"
  if (!startsWith(path, "/api/")) return(NULL)
  ctx <- new.env(parent = emptyenv())
  ctx$t0 <- proc.time()[["elapsed"]]
  ctx$request_id <- cops_request_id()
  ctx$method <- req$REQUEST_METHOD %||% "GET"
  ctx$route <- paste(ctx$method, path)
  ctx$query_string <- req$QUERY_STRING %||% ""
  ctx$db_ms <- 0; ctx$other_ms <- 0
  ctx$inventory_revision <- ""
  ctx$etag <- NULL
  res <- tryCatch({
    .cops_current_ctx <- ctx
    cops_http_api_run(req, ctx)
  }, error = function(e) {
    if (inherits(e, "cops_invalid_cursor"))
      cops_api_error(ctx, 400L, "invalid_cursor", conditionMessage(e))
    else if (inherits(e, "cops_bad_query"))
      cops_api_error(ctx, 400L, "invalid_query", conditionMessage(e))
    else {
      warning("COPS API error on ", ctx$route, ": ", conditionMessage(e))
      cops_api_error(ctx, 500L, "internal_error",
                     paste0("request ", ctx$request_id))
    }
  }, finally = { .cops_current_ctx <- NULL })
  res
}

cops_http_api_run <- function(req, ctx) {
  path <- sub("/+$", "", req$PATH_INFO %||% "/")
  params <- cops_query_params(req)
  saw_path <- FALSE
  for (rt in cops_api_routes()) {
    m <- regmatches(path, regexec(rt$pat, path))[[1L]]
    if (!length(m)) next
    # A path may be registered for several methods — keep scanning on a
    # method mismatch so POST /jobs isn't shadowed by GET /jobs; 405 is
    # emitted only when NO method matches (below).
    if (!identical(ctx$method, rt$method)) { saw_path <- TRUE; next }
    ctx$metrics_key <- paste(rt$method, .cops_route_template(rt$pat))
    auth <- cops_api_authenticate(req)
    actor <- auth$actor
    if (is.null(actor)) {
      if (identical(auth$status, 503L))
        return(cops_api_respond(
          list(ok = FALSE, error = list(code = auth$code,
                                        message = auth$message)),
          ctx, status = 503L,
          extra_headers = list(`Retry-After` = "60")))
      return(cops_api_error(ctx, auth$status, auth$code, auth$message))
    }
    if (!cops_actor_can(actor, rt$cap))
      return(cops_api_error(ctx, 403L, "forbidden",
                            sprintf("requires %s", rt$cap)))
    ctx$actor <- actor
    ctx$req <- req
    if (rt$method %in% COPS_API_MUTATE_METHODS) {
      blocked <- cops_api_mutation_guard(req, ctx, actor)
      if (!is.null(blocked)) return(blocked)
    }
    captures <- if (length(m) > 1L) as.list(m[-1L]) else list()
    # ETag: 304 only when the route declares a seed fn and the client
    # sent a matching If-None-Match.
    rt_etag <- cops_route_etag(ctx, rt, params, captures)
    inm <- req$HTTP_IF_NONE_MATCH %||% ""
    if (!is.null(rt_etag) && nzchar(inm) && identical(trimws(inm), rt_etag))
      return(cops_api_respond(
        list(ok = TRUE, data = NULL,
             meta = list(request_id = ctx$request_id, not_modified = TRUE)),
        ctx, etag = rt_etag, status = 304L))
    ctx$etag <- rt_etag
    return(rt$handler(params, actor, ctx, captures))
  }
  # Unmatched paths share one metrics bucket — probing random paths must
  # not allocate per-path counters.
  ctx$metrics_key <- paste(ctx$method, if (saw_path) "<method-mismatch>"
                                       else "<unmatched>")
  if (saw_path)
    return(cops_api_error(ctx, 405L, "method_not_allowed",
                          sprintf("%s %s", ctx$method, path)))
  cops_api_error(ctx, 404L, "not_found", sprintf("%s %s", ctx$method, path))
}

cops_route_etag <- function(ctx, rt, params, captures) {
  # Per-route seed hook (P8): parameterized routes carry an `etag` fn in
  # the route entry; the legacy exact-path switch stays for the originals.
  seed_fn <- rt$etag
  if (is.null(seed_fn)) seed_fn <- switch(sub("^GET ", "", ctx$route),
    "/api/v1/assets" = function() cops_assets_etag_seed(ctx),
    "/api/v1/inventory" = function()
      paste(cops_assets_etag_seed(ctx),
            cops_inventory_rows_revision(ctx), sep = "|"),
    NULL)
  if (is.null(seed_fn)) return(NULL)
  cops_etag(ctx, tryCatch(seed_fn(), error = function(e) ""))
}

#' ETag seed helpers — each is a CHEAP revision read (commit marker or
#' MAX(...) aggregate), never the response body.  A 304 decision must not
#' serialize the payload first (spec §24).
cops_etag_seed_snapshot <- function() {
  # Merged-generation commit marker — a few-byte file read.  Uses the
  # ACTIVE path (Time Machine aware) to match cops_cache_read().
  cops_or_dash(cops_snapshot_generation(cops_cache_active_path()), "")
}

#' Rack reads join inventory_rows placement to snapshot-normalized power, so
#' BOTH inputs must invalidate the tag: seed = inventory revision + merged
#' generation.  The refresh runs first so a racks.csv rewrite is seen even
#' when this request is the first to notice it — a bare MAX() read could
#' otherwise answer 304 against a stale revision.
cops_etag_seed_racks <- function() {
  rev <- tryCatch(ctx_time("db", cops_inventory_rows_refresh()),
                  error = function(e) cops_inventory_rows_revision())
  paste(rev, cops_etag_seed_snapshot(), sep = "|")
}

cops_etag_seed_jobs_scope <- function() {
  ctx_time("db", {
    con <- cops_job_db()
    on.exit(cops_registry_close(con))
    r <- DBI::dbGetQuery(con,
      "SELECT COUNT(*) n, COALESCE(MAX(updated_at),'') u FROM jobs")
    sprintf("%s:%s", r$n[1], r$u[1])
  })
}
