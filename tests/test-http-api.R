#!/usr/bin/env Rscript
# tests/test-http-api.R — in-process /api/v1 surface: auth, routing,
# pagination envelope, cursor errors, ETag/304, job events.
# Fixture data only — never touches production state.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "http_api.R"))) repo <- getwd()

tmp <- tempfile("cops-api-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = tmp,
           COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
           COPS_SUPERUSERS = "ops",
           COPS_JOB_DB = file.path(tmp, "jobs.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_COLLECTION_FILE = file.path(tmp, "collection", "merged",
                                            "all.json"),
           COPS_AUTH_MODE_FILE = file.path(tmp, "auth-mode.json"))
# The REST surface applies the auth-mode control-file policy: an explicit
# NORMAL file is the harness contract (a missing file is LOCKDOWN -> 503).
writeLines('{"version":1,"mode":"NORMAL"}', file.path(tmp, "auth-mode.json"))

for (f in c("utils.R", "site.R", "auth_config.R", "auth_storage.R",
            "auth_sessions.R", "auth_identity.R", "auth_permissions.R",
            "auth_mode.R", "auth_core.R", "identity/identity_registry.R",
            "pagination.R", "read_models.R", "http_api.R", "job_store.R",
            "jobs/engine.R", "jobs/chunks.R",
            "rack_pdu.R", "profile_registry.R", "rack_config.R", "agent_store.R", "cache.R",
            "read_cache.R",
            "api/routes_node_domains.R", "api/routes_workloads.R",
            "collect.R",
            "inventory_csv.R", "inventory_live_sync.R"))
  source(file.path(repo, "R", f))
cops_auth_init_db()

# The engine's worker kick must never spawn a real process under test.
cops_jobs_kick <- function() invisible(FALSE)
cops_start_background <- function(command, out, err, pidfile) FALSE
# Minimal node resolver for domain-route tests (api_client.R is not
# loaded in this harness — direct-hit semantics only).
if (!exists("cops_resolve_node"))
  cops_resolve_node <- function(name, nodes)
    if (!is.null(nodes[[name]])) name else NULL

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}
body_of <- function(resp)
  jsonlite::fromJSON(resp$content, simplifyVector = FALSE)

# --- session fixture: a live session row for "ops" (superuser) -----------
tok <- "test-token-http-api"
acon <- cops_auth_runtime_db()
ts  <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
exp <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
DBI::dbExecute(acon,
  "INSERT OR REPLACE INTO auth_sessions
     (session_id_hash, username, auth_method, created_at,
      last_activity_at, expires_at, status)
   VALUES (?,?,?,?,?,?,'ACTIVE')",
  list(as.character(openssl::sha256(tok)), "ops", "cas", ts, ts, exp))
cops_auth_db_close(acon)
# REST access-state parity: the sessioned account needs an ALLOWED
# user_access row — no row resolves the configured default (PENDING).
acon <- cops_auth_db()
DBI::dbExecute(acon,
  "INSERT INTO user_access (username, state, created_by, updated_by, previous_state) VALUES (?,?,?,?,?)",
  list("ops", "ALLOWED", "test", "test", ""))
cops_auth_db_close(acon)

api <- function(path, qs = "", method = "GET", token = tok, inm = "",
                body = NULL, idem_key = "") {
  req <- list(PATH_INFO = path, REQUEST_METHOD = method,
              QUERY_STRING = qs, REMOTE_ADDR = "127.0.0.1",
              HTTP_X_COPS_SESSION = token,
              HTTP_IF_NONE_MATCH = inm,
              HTTP_IDEMPOTENCY_KEY = idem_key)
  if (!is.null(body)) {
    raw <- charToRaw(as.character(
      jsonlite::toJSON(body, auto_unbox = TRUE)))
    req$rook.input <- list(read = function() raw)
  }
  cops_http_api(req)
}

# --- seed assets + a job with events ------------------------------------
con <- cops_registry_db(); cops_registry_init(con)
for (i in seq_len(60L))
  cops_registry_upsert_asset(list(
    asset_id = sprintf("asset-%03d", i),
    canonical_hostname = sprintf("node%03d", i),
    agent_id = sprintf("agent-%03d", i),
    profile = if (i %% 5L == 0L) "gpu" else "cpu",
    cluster = if (i %% 3L == 0L) "research" else "ui-test",
    update_policy = "manual",
    # BMC-key placement: assets 1-3 bind fixture inventory rows by
    # normalized in-band BMC IP (the only inventory identity).
    agent_bmc_ip = if (i %in% 1:4) sprintf("198.51.100.%d", i) else "",
    last_seen = if (i %% 7L == 0L) NA_character_ else ts,
    status = "healthy"), con)
# P3 fixtures: a not-placed offline asset (the old conflict-stamped row —
# identity conflict does not exist; it is just another unplaced agent), a
# retired asset, an updating asset, and a fat-payload asset proving the
# list endpoint stays a summary projection.
cops_registry_upsert_asset(list(
  asset_id = "asset-conflict", canonical_hostname = "conflict-a",
  agent_id = "agent-conflict", status = "healthy",
  last_seen = format(Sys.time() - 90000, "%Y-%m-%dT%H:%M:%OSZ",
                     tz = "UTC")), con)
cops_registry_upsert_asset(list(
  asset_id = "asset-retired", canonical_hostname = "retired01",
  agent_id = "agent-retired", status = "retired",
  lifecycle_state = "retired",
  last_seen = ts), con)
cops_registry_upsert_asset(list(
  asset_id = "asset-updating", canonical_hostname = "upd01",
  agent_id = "agent-upd01", status = "healthy",
  last_seen = ts,
  last_update_result = "INSTALLING"), con)
cops_registry_upsert_asset(list(
  asset_id = "asset-fat", canonical_hostname = "fat01",
  agent_id = "agent-fat01", status = "healthy",
  last_seen = ts,
  detection_json = paste(rep("x", 40000), collapse = ""),
  network_json = paste(rep("y", 40000), collapse = ""),
  routes_json = paste(rep("z", 40000), collapse = "")), con)
cops_registry_close(con)

# Fixture racks.csv -> inventory_rows read model.  COPS_RACKS_PATH is a
# collect.R global; the test assigns it directly (same pattern as
# test-inventory-sync.R).
racks_csv <- file.path(tmp, "racks.csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "node001,KH01,10,1,cpu,198.51.100.1,root,ok",
             "node002,KH01,11,1,cpu,198.51.100.2,root,",
             "node003,KH02,5,1,gpu,198.51.100.3,,",
             "node004,KH02,,1,,198.51.100.4,,"), racks_csv)
assign("COPS_RACKS_PATH", racks_csv, envir = .GlobalEnv)

# Rack-PDU bay config is deployment-owned state — pin it to an empty
# fixture so real config/rack_pdus.csv rows can't leak a rating into the
# KH02 "no configured capacity" contract below.
pdu_csv <- file.path(tmp, "rack_pdus.csv")
writeLines('"rack","slot","device","amps","voltage","phase","feed","label"',
           pdu_csv)
Sys.setenv(COPS_RACK_PDUS_FILE = pdu_csv)

# v15: rack_placements is placement truth — seed it through the mutation
# funnel (the CSV above is operator intent; the funnel applies it to the
# registry, refreshes the inventory_rows projection, and re-exports the
# 4-column contract file).
seed <- cops_inventory_mutate(
  racks_csv, function(f) cops_inventory_csv_read(racks_csv),
  actor = "fixture", op = "seed", create_infra = TRUE)
stopifnot(isTRUE(seed$ok))

# Merged-snapshot fixture for the rack power contract.  node001 reports an
# ok envelope; node002 carries a NON-FINITE plain reading — all.rds keeps
# NA_real_ alive even though the JSON copy serializes it as null (the P8
# RDS-first read path is what exposed this); node003 reports ok; node004
# reports watts but its blank ru keeps it quarantined out of the rack's
# placed device list, so it may appear on a placement row yet must never
# leak into the rack total.
write_power_snap <- function(gen, w1 = 245, w3 = 500) {
  now_iso <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  nodes <- list(
    node001 = list(hostname = "node001", rack = "KH01", power = "on",
                   bmc = list(status = "ok", power_state = "on",
                     power_w = list(value = w1, status = "ok", unit = "W",
                                    source = "ipmi_sdr",
                                    collected_at = now_iso))),
    node002 = list(hostname = "node002", rack = "KH01", power = "on",
                   bmc = list(status = "ok", power_state = "on",
                              power_w = NA_real_)),
    node003 = list(hostname = "node003", rack = "KH02", power = "on",
                   bmc = list(status = "ok", power_state = "on",
                     power_w = list(value = w3, status = "ok", unit = "W"))),
    node004 = list(hostname = "node004", rack = "KH02", power = "on",
                   bmc = list(status = "ok", power_state = "on",
                     power_w = list(value = 700, status = "ok", unit = "W"))))
  snap <- list(nodes = nodes, generation_id = gen,
               meta = list(generation_id = gen))
  cops_write_json_atomic(snap, file.path(COPS_MERGED_DIR, "all.json"))
  saveRDS(snap, file.path(COPS_MERGED_DIR, "all.rds"))
  cops_write_json_atomic(list(generation_id = gen),
                         file.path(COPS_MERGED_DIR, "generation.json"))
  invisible(TRUE)
}
dir.create(COPS_MERGED_DIR, recursive = TRUE, showWarnings = FALSE)
write_power_snap("gen-api-1")

jcon <- cops_job_db()
DBI::dbExecute(jcon,
  "INSERT INTO jobs (job_id, state, stage, created_at) VALUES (?,?,?,?)",
  list("job-001", "RUNNING", "FETCH", ts))
cops_job_event("job-001", "progress", "FETCH", "half done",
               list(pct = 50), con = jcon)
cops_job_event("job-001", "progress", "FETCH", "done",
               list(pct = 100), con = jcon)
cops_registry_close(jcon)

# --- non-API path falls through ------------------------------------------
expect(is.null(api("/")), "non-API path must fall through to the app page")
expect(is.null(api("/api")), "bare /api is not under /api/v1")

# --- auth: unauthenticated / wrong token ---------------------------------
expect_equal(api("/api/v1/assets", token = "")$status, 401L,
             "missing session -> 401")
expect_equal(api("/api/v1/assets", token = "bogus-token")$status, 401L,
             "unknown session -> 401")

# --- happy path: assets list ----------------------------------------------
r <- api("/api/v1/assets", "limit=25")
expect_equal(r$status, 200L, "authed assets -> 200")
b <- body_of(r)
expect(isTRUE(b$ok), "envelope ok=true")
expect_equal(length(b$data), 25L, "page limit honored")
expect(isTRUE(b$page$has_more), "has_more on first page")
expect(nzchar(b$page$next_cursor), "next_cursor emitted")
expect(nzchar(b$meta$request_id), "request_id in meta")
expect(grepl("total;dur=", r$headers[["Server-Timing"]]),
       "Server-Timing header present")
expect(identical(r$headers[["Cache-Control"]], "no-store"),
       "API responses are never cached")

# NULL fields serialize as null, not {}
expect(is.null(b$data[[1]]$bmc_ip) || !is.list(b$data[[1]]$bmc_ip),
       "NULL fields must not serialize as {}")

# --- cursor continuation covers all 60 rows once --------------------------
seen <- character(0); cur <- NULL; n <- 0L
repeat {
  rr <- api("/api/v1/assets",
            paste0("limit=25", if (!is.null(cur)) paste0("&cursor=", cur)))
  bb <- body_of(rr)
  seen <- c(seen, vapply(bb$data, function(x) x$asset_id, character(1)))
  n <- n + 1L
  if (!isTRUE(bb$page$has_more)) break
  cur <- utils::URLencode(bb$page$next_cursor, reserved = TRUE)
  expect(n < 10L, "asset sweep must terminate")
}
expect_equal(length(unique(seen)), 64L, "full sweep yields every row once")

# --- cursor failures -> 400 invalid_cursor, never 500 ---------------------
expect_equal(api("/api/v1/assets", "cursor=garbage!!")$status, 400L,
             "malformed cursor -> 400")
ok_cur <- body_of(api("/api/v1/assets", "limit=10"))$page$next_cursor
tampered <- paste0(substr(ok_cur, 1L, nchar(ok_cur) - 1L),
                   if (endsWith(ok_cur, "0")) "1" else "0")
expect_equal(api("/api/v1/assets",
                 paste0("cursor=", utils::URLencode(tampered,
                                                    reserved = TRUE)))$status,
             400L, "tampered cursor -> 400")

# --- routing: 404 / 405 ----------------------------------------------------
expect_equal(api("/api/v1/definitely-not-a-route")$status, 404L,
             "unknown route -> 404")
expect_equal(api("/api/v1/assets", method = "DELETE")$status, 405L,
             "wrong method -> 405")

# --- asset detail + filtered list -----------------------------------------
r <- api("/api/v1/assets/asset-001")
expect_equal(r$status, 200L, "asset detail 200")
expect_equal(body_of(r)$data$asset_id, "asset-001", "detail payload")
expect_equal(api("/api/v1/assets/does-not-exist")$status, 404L,
             "missing asset -> 404")
r <- api("/api/v1/assets", "placement=not_placed&limit=100")
b <- body_of(r)
np_ids <- vapply(b$data, function(x) x$asset_id, character(1))
expect_equal(length(b$data), 60L,
             "not-placed filter (60 loop - 3 placed + conflict/updating/fat)")
expect(!("asset-001" %in% np_ids) && ("asset-004" %in% np_ids),
       "placement derives from inventory_rows, not a stored flag")

# --- ETag / If-None-Match --------------------------------------------------
r1 <- api("/api/v1/assets", "limit=5")
et <- r1$headers[["ETag"]]
expect(nzchar(et %||% ""), "ETag header emitted")
r2 <- api("/api/v1/assets", "limit=5", inm = et)
expect_equal(r2$status, 304L, "matching If-None-Match -> 304")

# --- jobs list / detail / events ------------------------------------------
r <- api("/api/v1/jobs", "limit=10")
expect_equal(r$status, 200L, "jobs list 200")
expect(body_of(r)$data[[1]]$job_id == "job-001", "job row present")

r <- api("/api/v1/jobs/job-001")
expect_equal(r$status, 200L, "job detail 200")

r <- api("/api/v1/jobs/job-001/events", "after=0")
b <- body_of(r)
expect_equal(r$status, 200L, "job events 200")
expect_equal(length(b$data), 2L, "two emitted events")
expect_equal(b$data[[1]]$stage, "FETCH", "event stage")
expect(b$data[[1]]$data$pct == 50, "event payload decoded")
r2 <- api("/api/v1/jobs/job-001/events", "after=1")
expect_equal(length(body_of(r2)$data), 1L,
             "after= resumes the event stream")
expect_equal(api("/api/v1/jobs/no-such-job/events")$status, 404L,
             "events for unknown job -> 404")

# --- dashboard + metrics ---------------------------------------------------
r <- api("/api/v1/dashboard/summary")
expect_equal(r$status, 200L, "dashboard summary 200")
expect_equal(body_of(r)$data$assets$total, 63L,
             "summary asset total excludes retired lifecycle")

r <- api("/api/v1/metrics")
expect_equal(r$status, 200L, "metrics 200 for admin")
expect(body_of(r)$data$requests > 0, "metrics count requests")

# ===========================================================================
# P3: paginated table surfaces — filters, label SQL, fail-closed scope,
# bounded payloads, inventory read model, jobs q/type/parent.
# ===========================================================================

# --- scope=not-placed: retired excluded; no identity-conflict gating ---------
# Identity conflicts no longer exist (BMC-key model) — a "conflict"-stamped
# row is just a diagnostic label, never a scope gate.
b <- body_of(api("/api/v1/assets", "placement=not_placed&limit=250"))
np_scope <- vapply(b$data, function(x) x$asset_id, character(1))
expect("asset-conflict" %in% np_scope,
       "legacy-labeled asset has no gate — lists as not placed")
expect(!("asset-retired" %in% np_scope),
       "retired asset must not list as not placed")
expect("asset-updating" %in% np_scope,
       "live unplaced asset lists under placement=not_placed")
# Placement truth: not-placed derives from inventory_rows, never a stored
# flag — assets bound to valid rack+RU rows are excluded.
expect(!("asset-001" %in% np_scope) &&
       !("asset-002" %in% np_scope) &&
       !("asset-003" %in% np_scope),
       "placed assets (valid inventory_rows rack+RU) excluded")
expect("asset-004" %in% np_scope,
       "blank-RU row is not a placement — asset stays not placed")
expect_equal(length(np_scope), 60L,
             "not-placed = 60 loop + conflict + updating + fat - 3 placed")

# --- state filter speaks the UI label vocabulary ---------------------------
b <- body_of(api("/api/v1/assets",
                 paste0("state=", utils::URLencode("Updating",
                                                   reserved = TRUE))))
expect_equal(length(b$data), 1L, "state=Updating matches INSTALLING row")
expect_equal(b$data[[1]]$asset_id, "asset-updating",
             "state filter hits the right row")
# "Identity Conflict" is a retired label — the filter returns zero rows
# (the label can never be produced), never an error.
b <- body_of(api("/api/v1/assets",
                 paste0("state=", utils::URLencode("Identity Conflict",
                                                   reserved = TRUE))))
expect_equal(length(b$data), 0L,
             "retired Identity Conflict label matches nothing")

# --- profile / q filters -----------------------------------------------------
b <- body_of(api("/api/v1/assets", "profile=gpu&limit=250"))
# 12 loop assets (i%%5==0) + node003 reclassified gpu by the operator row
# (the v15 funnel writes the frame's profile back onto the bound asset).
expect_equal(length(b$data), 13L, "profile=gpu filter (60/5 + seed row)")
b <- body_of(api("/api/v1/assets", "q=upd01"))
expect_equal(length(b$data), 1L, "q matches canonical_hostname")
expect_equal(b$data[[1]]$asset_id, "asset-updating", "q hit")

# --- bounded list payload: fat JSON columns never leave the server ---------
r <- api("/api/v1/assets", "q=fat01")
expect_equal(r$status, 200L, "fat-asset query 200")
expect(nchar(r$content) < 20000L,
       "list rows are a summary projection — detection_json stays server-side")
expect(is.null(body_of(r)$data[[1]]$detection_json),
       "detection_json is not a list column")

# --- sort=state uses the materialized label --------------------------------
b <- body_of(api("/api/v1/assets", "sort=state&direction=asc&limit=250"))
labels <- vapply(b$data, function(x) x$state_label %||% "", character(1))
expect(all(labels == sort(labels)), "sort=state orders by the label")

# --- inventory list: record health / q / sort -------------------------------
b <- body_of(api("/api/v1/inventory", "limit=100"))
# v15: inventory_rows is the DB projection — every non-parked asset is a
# row (unplaced assets carry a blank rack), not just the placed four.
expect_equal(length(b$data), 63L,
             "inventory projection lists every non-parked asset")
b <- body_of(api("/api/v1/inventory", "record=complete_only"))
expect_equal(length(b$data), 3L,
             "complete_only keeps rack+ru+profile rows")
expect(all(vapply(b$data, function(x) isTRUE(x$complete), logical(1))),
       "complete flag materializes on rows")
b <- body_of(api("/api/v1/inventory", "record=incomplete_only&limit=250"))
expect_equal(length(b$data), 60L,
             "incomplete_only = every unplaced/incomplete row")
expect("node004" %in% vapply(b$data, function(x) x$hostname,
                             character(1)),
       "node004 (blank-RU row) is among the incomplete rows")
b <- body_of(api("/api/v1/inventory", "record=all"))
hosts <- vapply(b$data, function(x) x$hostname, character(1))
expect_equal(hosts, sort(hosts), "record=all sorts pure natural hostname")
b <- body_of(api("/api/v1/inventory", "q=KH01"))
expect_equal(length(b$data), 2L, "q=KH01 matches rack column")
b <- body_of(api("/api/v1/inventory", "sort=rack&direction=desc"))
expect_equal(b$data[[1]]$rack, "KH02", "sort=rack desc")

# --- inventory KPIs are whole-estate SQL aggregates ------------------------
cnt <- cops_inventory_counts()
expect_equal(cnt$managed, 63L, "KPI managed = all projection rows")
expect_equal(cnt$complete, 3L, "KPI complete = rack+ru+profile")
expect_equal(cnt$attention, 60L, "KPI attention = managed - complete")
expect_equal(cnt$racks, 2L, "KPI racks")

# --- jobs: q matches job_type, parent filter, children on detail -----------
jcon <- cops_job_db()
jt <- function(off) format(Sys.time() + off, "%Y-%m-%dT%H:%M:%OSZ",
                           tz = "UTC")
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, type, state, stage, ",
         "target, actor, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?,?,?)"),
  list("jp", "job-parent", "fleet.update", "update", "DONE", "COMPLETE",
       "fleet", "ops", jt(-100), jt(-90), jt(-80)))
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, state, target, ",
         "parent_job_id, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?)"),
  list("jc1", "job-child-1", "update", "DONE", "node001", "job-parent",
       jt(-95), jt(-85), jt(-75)))
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, state, target, ",
         "parent_job_id, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?)"),
  list("jc2", "job-child-2", "update", "RUNNING", "node002", "job-parent",
       jt(-94), jt(-84), jt(-74)))
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, job_type, type, state, stage, ",
         "target, actor, created_at, started_at, updated_at) ",
         "VALUES (?,?,?,?,?,?,?,?,?,?,?)"),
  list("ji", "job-install", "agent.install", "install", "DONE", "COMPLETE",
       "node003", "ops", jt(-70), jt(-60), jt(-50)))
cops_registry_close(jcon)

b <- body_of(api("/api/v1/jobs", "q=agent.install"))
expect_equal(length(b$data), 1L, "q=agent.install matches job_type")
expect_equal(b$data[[1]]$job_id, "job-install", "q hit is the install job")

b <- body_of(api("/api/v1/jobs", "type=update"))
expect_equal(length(b$data), 2L,
             "type=update matches COALESCE(job_type,type) — children only")

b <- body_of(api("/api/v1/jobs", "parent_job_id=job-parent"))
expect_equal(length(b$data), 2L, "parent_job_id filter")

b <- body_of(api("/api/v1/jobs", "state=RUNNING"))
expect(all(vapply(b$data, function(x)
  identical(x$state, "RUNNING"), logical(1))), "state filter")

# --- jobs named views: active / failed / history ---------------------------
eff_state <- function(x)
  tolower(if (nzchar(cops_or_dash(x$status, ""))) x$status else
        cops_or_dash(x$state, ""))
b <- body_of(api("/api/v1/jobs", "view=active&limit=100"))
expect(all(vapply(b$data, function(x)
  eff_state(x) %in% tolower(COPS_JOB_ACTIVE_STATES), logical(1))),
  "view=active returns only live-state rows")
expect("job-child-2" %in% vapply(b$data, function(x) x$job_id, character(1)),
       "view=active includes the RUNNING child")

b <- body_of(api("/api/v1/jobs", "view=history&limit=100"))
expect(all(vapply(b$data, function(x)
  eff_state(x) %in% tolower(COPS_JOB_TERMINAL_STATES), logical(1))),
  "view=history returns only terminal rows")
expect("job-parent" %in% vapply(b$data, function(x) x$job_id, character(1)),
       "view=history includes the DONE parent")

b <- body_of(api("/api/v1/jobs", "view=failed&limit=100"))
expect(all(vapply(b$data, function(x)
  eff_state(x) %in% c("failed", "timeout", "interrupted", "partial",
                      "unconfirmed", "rolled_back"), logical(1))),
  "view=failed returns only non-success terminal rows")

b <- body_of(api("/api/v1/jobs", "view=active&state=DONE&limit=100"))
expect_equal(length(b$data), 0L,
             "view ANDs with the explicit state filter")

b <- body_of(api("/api/v1/jobs", "view=bogus&limit=100"))
expect(length(b$data) > 0L, "unknown view is ignored, not a filter")

r <- api("/api/v1/jobs/job-parent")
expect_equal(r$status, 200L, "parent detail 200")
expect_equal(length(body_of(r)$data$children), 2L,
             "detail carries indexed children")
expect_equal(api("/api/v1/jobs/nope")$status, 404L,
             "unknown job detail -> 404")

# --- jobs sort=created is a keyset chain ------------------------------------
b <- body_of(api("/api/v1/jobs", "sort=created&limit=100"))
created <- vapply(b$data, function(x) x$created_at %||% "", character(1))
expect(all(created == sort(created, decreasing = TRUE)),
       "sort=created desc by default")
b <- body_of(api("/api/v1/jobs", "sort=created&direction=asc&limit=100"))
created <- vapply(b$data, function(x) x$created_at %||% "", character(1))
expect(all(created == sort(created)), "direction=asc honored")

# --- bounded sweep: 250-row cap enforced even under fat jobs ----------------
b <- body_of(api("/api/v1/jobs", "limit=500"))
expect_equal(as.integer(b$page$limit), 250L,
             "limit clamps at the 250 ceiling")

# --- job write surface: submit / cancel / retry / SSE stream ----------------
# POST submit on a same-path GET route must not 405 (dispatcher scans on).
r <- api("/api/v1/jobs", method = "POST",
         body = list(type = "collection.full",
                     parameters = list()),
         idem_key = "httpapi-idem-1")
expect_equal(r$status, 202L, "POST /jobs -> 202")
b <- body_of(r)
submitted_id <- b$data$job_id
expect(nzchar(submitted_id %||% ""), "submit returns job_id")
expect(grepl("/api/v1/jobs/", r$headers[["Location"]] %||% ""),
       "202 carries a Location header")

# Idempotent replay returns the same job_id rather than a duplicate.
r2 <- api("/api/v1/jobs", method = "POST",
          body = list(type = "collection.full",
                      parameters = list()),
          idem_key = "httpapi-idem-1")
expect_equal(r2$status, 200L, "idempotent replay -> 200 replay")
expect_equal(body_of(r2)$data$job_id, submitted_id,
             "replay returns the original job_id")

# Missing/unknown type -> 400; forbidden actor -> 403.
expect_equal(api("/api/v1/jobs", method = "POST",
                 body = list())$status, 400L,
             "type-less submit -> 400")
expect_equal(api("/api/v1/jobs", method = "POST",
                 body = list(type = "collection.full"),
                 token = "no-such-token")$status, 401L,
             "unauthenticated submit -> 401")

# Cancel a queued job, then cancel again -> terminal 409 on second attempt
# (cancel of cancelled job is a conflict under engine rules).
r <- api(sprintf("/api/v1/jobs/%s/cancel", submitted_id),
         method = "POST", body = list())
expect_equal(r$status, 200L, "cancel queued job -> 200")
expect_equal(body_of(r)$data$state %||% body_of(r)$data$status, "cancelled",
             "cancelled state lands")
r <- api(sprintf("/api/v1/jobs/%s/cancel", submitted_id),
         method = "POST", body = list())
expect_equal(r$status, 409L, "re-cancel terminal job -> 409")

# Retry a terminal job -> 202 with a fresh linked job_id.
r <- api(sprintf("/api/v1/jobs/%s/retry", submitted_id),
         method = "POST", body = list())
expect_equal(r$status, 202L, "retry terminal job -> 202")
retry_id <- body_of(r)$data$job_id
expect(nzchar(retry_id %||% ""), "retry returns new job_id")
expect(!identical(retry_id, submitted_id),
       "retry creates a distinct job")

# Retry on a still-queued job -> 409 (not terminal yet).
expect_equal(api(sprintf("/api/v1/jobs/%s/retry", retry_id),
                 method = "POST", body = list())$status,
             409L, "retry of queued job -> 409")

# Cancel/retry on unknown ids -> 404.
expect_equal(api("/api/v1/jobs/nope/cancel", method = "POST",
                 body = list())$status, 404L, "cancel unknown -> 404")
expect_equal(api("/api/v1/jobs/nope/retry", method = "POST",
                 body = list())$status, 404L, "retry unknown -> 404")

# GET on a write-only path is a path match with a method miss -> 405.
expect_equal(api(sprintf("/api/v1/jobs/%s/cancel", submitted_id))$status,
             405L, "GET cancel path -> 405 not 404")
# Wholly unknown path stays 404.
expect_equal(api("/api/v1/nope/path")$status, 404L,
             "unknown path -> 404")

# SSE stream endpoint returns framed deltas with correct headers.
r <- api(sprintf("/api/v1/jobs/%s/events/stream", submitted_id),
         "after=0")
expect_equal(r$status, 200L, "events/stream -> 200")
expect(grepl("text/event-stream", r$content_type %||% "",
             fixed = TRUE),
       "stream Content-Type is SSE")
expect(grepl("id:", r$content %||% ""), "stream frames carry event ids")
expect(grepl("retry:", r$content %||% "", fixed = TRUE),
       "stream emits a reconnect hint")
expect_equal(api("/api/v1/jobs/nope/events/stream")$status, 404L,
             "stream for unknown job -> 404")

# --- full-column sorting: every jobs sort key pages both directions ------
for (sk in c("user", "type", "target", "command", "status",
             "progress", "message")) {
  r1 <- api("/api/v1/jobs", sprintf("sort=%s&direction=asc&limit=10", sk))
  expect_equal(r1$status, 200L, sprintf("sort=%s asc -> 200", sk))
  r2 <- api("/api/v1/jobs", sprintf("sort=%s&direction=desc&limit=10", sk))
  expect_equal(r2$status, 200L, sprintf("sort=%s desc -> 200", sk))
}
# Asc/desc actually differ for a populated text sort.
b1 <- body_of(api("/api/v1/jobs", "sort=type&direction=asc&limit=200"))
b2 <- body_of(api("/api/v1/jobs", "sort=type&direction=desc&limit=200"))
if (length(b1$data) > 1L) {
  t1 <- vapply(b1$data, function(x) x$type %||% x$job_type %||% "",
               character(1))
  t2 <- vapply(b2$data, function(x) x$type %||% x$job_type %||% "",
               character(1))
  expect(all(t1 == sort(t1)), "sort=type asc orders ascending")
  expect(all(t2 == sort(t2, decreasing = TRUE)),
         "sort=type desc orders descending")
}

# --- record delete / clear-terminal (jobs:manage) -------------------------
# submitted_id is terminal (cancelled) -> single-record delete succeeds.
r <- api(sprintf("/api/v1/jobs/%s/delete", submitted_id),
         method = "POST", body = list())
expect_equal(r$status, 200L, "delete terminal job -> 200")
expect(isTRUE(body_of(r)$data$deleted), "delete returns deleted=true")
expect_equal(api(sprintf("/api/v1/jobs/%s", submitted_id))$status, 404L,
             "deleted job is gone")
# A queued (non-terminal) job cannot be deleted.
rq <- api("/api/v1/jobs", method = "POST",
          body = list(type = "collection.full", parameters = list()),
          idem_key = "httpapi-idem-queued")
queued_id <- body_of(rq)$data$job_id
expect_equal(api(sprintf("/api/v1/jobs/%s/delete", queued_id),
                 method = "POST", body = list())$status, 409L,
             "delete queued job -> 409")
# Bulk clear purges terminal rows but leaves the queued one.
r <- api("/api/v1/jobs/clear-terminal", method = "POST", body = list())
expect_equal(r$status, 200L, "clear-terminal -> 200")
expect(isTRUE(body_of(r)$data$purged >= 0), "clear returns purged count")
expect_equal(api(sprintf("/api/v1/jobs/%s", queued_id))$status, 200L,
             "queued job survives clear-terminal")
# GET on the write-only clear path resolves as a job-detail id -> 404.
expect_equal(api("/api/v1/jobs/clear-terminal")$status, 404L,
             "GET clear-terminal reads as unknown job id -> 404")

# --- P7 domain + rack-scoped routes ---------------------------------------
# Domain endpoint on an unknown/absent-snapshot node is a clean 404.
expect_equal(api("/api/v1/assets/ghost-node/hardware")$status, 404L,
             "domain read on unknown node -> 404")
# Domain whitelist: unknown domain segment does not match the route.
expect_equal(api("/api/v1/assets/ghost-node/notadomain")$status, 404L,
             "unknown domain -> 404 (route whitelist)")
# Per-asset jobs endpoint answers even with no rows.
rj <- api("/api/v1/assets/ghost-node/jobs")
expect_equal(rj$status, 200L, "asset jobs endpoint -> 200")
expect_equal(length(body_of(rj)$data), 0L, "asset jobs empty list")

# Rack-scoped reads ride inventory_rows — refreshed from the fixture
# racks.csv (COPS_RACKS_PATH assigned above) inside the handler.
rl <- api("/api/v1/racks")
expect_equal(rl$status, 200L, "racks list -> 200")
racks <- body_of(rl)$data
expect_equal(length(racks), 2L, "two racks returned")
r1 <- Filter(function(x) identical(x$rack, "KH01"), racks)[[1L]]
expect_equal(r1$asset_count, 2L, "KH01 asset_count = 2")
expect_equal(as.integer(r1$used_ru), 2L, "KH01 used_ru sums device heights")
expect_equal(r1$total_ru, 42L, "rack height defaults to 42U")
expect_equal(as.integer(r1$free_ru), 40L, "KH01 free_ru = 42 - used")

# --- rack power contract --------------------------------------------------
# The API must carry the SAME normalized draw the merged Rack View shows:
# watts from snapshot node envelopes, explicit missing counts, coverage, and
# never a fake zero.  node002's NA survives all.rds — it must count as
# missing, not poison the total (regression: is.numeric() passed NA through).
expect_equal(as.numeric(r1$power_w), 245, "KH01 power_w = node001's ok envelope only")
expect_equal(as.integer(r1$power_servers_reporting), 1L,
             "KH01 reporting = one ok reading")
expect_equal(as.integer(r1$power_servers_missing), 1L,
             "non-finite power_w counts as missing, never poisons the total")
expect_equal(as.numeric(r1$power_coverage), 50, "KH01 coverage = 1/2")
r2k <- Filter(function(x) identical(x$rack, "KH02"), racks)[[1L]]
expect_equal(as.numeric(r2k$power_w), 500, "KH02 power_w = node003 only")
expect_equal(as.integer(r2k$power_servers_reporting), 1L,
             "KH02 reporting = node003")
expect_equal(as.integer(r2k$power_servers_missing), 0L,
             "quarantined node004 is not a rack member — not missing")
expect_equal(as.numeric(r2k$power_coverage), 100, "KH02 coverage = 1/1")
expect(is.na(r2k$power_capacity_w) || is.null(r2k$power_capacity_w),
       "no configured PDU rating -> null capacity, never 0")

# Parity: the API's numbers must be identical to cops_merge_local_racks()
# on the same fixture — one interpretation of power everywhere.
local_layout <- cops_load_local_racks(racks_csv)
merged_view <- cops_merge_local_racks(cops_cache_read(), local_layout)
expect_equal(as.numeric(r1$power_w), merged_view$racks$KH01$power_w,
             "API power_w identical to merged rack view (KH01)")
expect_equal(as.numeric(r2k$power_w), merged_view$racks$KH02$power_w,
             "API power_w identical to merged rack view (KH02)")
expect_equal(as.integer(r1$power_servers_reporting),
             as.integer(merged_view$racks$KH01$power_servers_reporting),
             "API reporting identical to merged view")
expect_equal(as.integer(r1$power_servers_missing),
             as.integer(merged_view$racks$KH01$power_servers_missing),
             "API missing identical to merged view")

# Rack ETag: repeat with If-None-Match -> 304 without body rebuild.
etag <- rl$headers$ETag %||% rl$headers$etag %||% ""
expect(nzchar(etag), "racks list emits ETag")
if (nzchar(etag))
  expect_equal(api("/api/v1/racks", inm = etag)$status, 304L,
               "racks If-None-Match -> 304")

# Single-rack read is scoped — never the whole datacenter.
rd <- api("/api/v1/racks/KH02")
expect_equal(rd$status, 200L, "rack detail -> 200")
rdb <- body_of(rd)$data
# v15: node004's blank-RU row is not a placement — rack_placements
# requires an integer RU, so KH02 carries only node003's row.
expect_equal(length(rdb$placements), 1L, "KH02 has one placement row")
expect(all(vapply(rdb$placements, function(p)
  identical(p$rack, "KH02"), logical(1))),
  "rack detail returns only that rack's rows")
# Rack-level power block matches the list row exactly.
expect_equal(as.numeric(rdb$power_w), 500, "detail rack power = node003")
expect_equal(as.integer(rdb$power_servers_reporting), 1L,
             "detail reporting count")
expect_equal(as.integer(rdb$power_servers_missing), 0L,
             "detail missing count")
# Per-placement provenance: watts + state + status per row.
p3 <- Filter(function(p) identical(p$hostname, "node003"),
             rdb$placements)[[1L]]
expect(isTRUE(p3$is_server), "node003 is a server placement")
expect_equal(as.numeric(p3$power_w), 500, "placement carries node watts")
expect_equal(p3$power_state, "on", "placement carries node power state")
expect_equal(p3$power_status, "ok", "placement carries envelope status")
p4 <- Filter(function(p) identical(p$hostname, "node004"),
             rdb$placements)
expect(length(p4) == 0L,
       "blank-RU asset has no placement row — quarantined entirely")
expect_equal(api("/api/v1/racks/KH99")$status, 404L,
             "unknown rack -> 404")

# --- power-only publish invalidates the rack ETag --------------------------
# racks.csv unchanged, new merged generation -> the tag MUST move (the old
# inventory-revision-only seed would have wrongly answered 304).
write_power_snap("gen-api-2", w1 = 512)
r_after <- api("/api/v1/racks", inm = etag)
expect_equal(r_after$status, 200L,
             "power-only publish must not 304 on the rack list")
expect(!identical(r_after$headers$ETag, etag),
       "rack ETag tracks the merged generation, not just racks.csv")
r1b <- Filter(function(x) identical(x$rack, "KH01"),
              body_of(r_after)$data)[[1L]]
expect_equal(as.numeric(r1b$power_w), 512, "republished watts reach the rack list")

# --- P8 read cache (bounded LRU, generation-keyed) --------------------------
cops_read_cache_reset()
k <- "contract|gen1"
expect(is.null(cops_read_cache_get(k)), "cache miss before set")
cops_read_cache_set(k, list(a = 1))
expect_equal(cops_read_cache_get(k)$a, 1, "cache hit after set")
st <- cops_read_cache_stats()
expect(st$hit >= 1 && st$miss >= 1, "hit/miss counters advance")
# Entry bound: flooding past the cap evicts oldest.
lim <- cops_read_cache_limits()$max_entries
for (i in seq_len(lim + 20L))
  cops_read_cache_set(sprintf("flood|%d", i), i)
expect(length(.cops_read_cache$order) <= lim,
       "LRU bound holds under flood")

# --- v16: operator BMC assignment route -------------------------------------
r <- api("/api/v1/assets/asset-005/bmc", method = "POST",
         body = list(bmc_ip = "203.0.113.5", reason = "initial assign"))
expect_equal(r$status, 200L, "bmc assign accepted")
b <- body_of(r)$data
expect_equal(b$bmc_ip, "203.0.113.5", "assign returns normalized value")
expect_equal(b$code, "assigned", "assign returns code=assigned")
d <- body_of(api("/api/v1/assets/asset-005"))$data
expect_equal(d$bmc_ip_assigned, "203.0.113.5",
             "asset detail carries the assignment")
expect_equal(d$bmc_ip, "203.0.113.5",
             "effective bmc_ip is assigned-first")
r <- api("/api/v1/assets/asset-006/bmc", method = "POST",
         body = list(bmc_ip = "203.0.113.5"))
expect_equal(r$status, 409L, "duplicate assignment -> 409 conflict")
r <- api("/api/v1/assets/asset-005/bmc", method = "POST",
         body = list(bmc_ip = "not-an-ip"))
expect_equal(r$status, 400L, "malformed address -> 400")
r <- api("/api/v1/assets/nope/bmc", method = "POST",
         body = list(bmc_ip = "203.0.113.7"))
expect_equal(r$status, 404L, "unknown asset -> 404")
r <- api("/api/v1/assets/asset-005/bmc", method = "POST",
         body = list(bmc_ip = ""))
expect_equal(r$status, 200L, "blank clears the assignment")
d <- body_of(api("/api/v1/assets/asset-005"))$data
expect_equal(cops_or_dash(d$bmc_ip_assigned, ""), "",
             "detail shows the cleared assignment")
expect_equal(api("/api/v1/assets/asset-005/bmc")$status, 405L,
             "GET on the bmc route -> 405")

# --- v16: csv-sync outbox status --------------------------------------------
r <- api("/api/v1/inventory/csv-sync")
expect_equal(r$status, 200L, "csv-sync status reachable")
b <- body_of(r)$data
expect(all(c("pending", "failed", "processing", "done") %in% names(b)),
       "status carries the lifecycle counters")

# --- dirty-set diff (pure) -------------------------------------------------
# The dirty hash is taken on the serialized per-node JSON (the exact text
# that is published to all.json) with volatile timestamp keys stripped —
# the R node object only supplies the rack label.
nj <- list(n1 = '{"a":1}', n2 = '{"a":2}')
an <- list(n1 = list(rack = "KH01"), n2 = list(rack = "KH02"))
d0 <- cops_dirty_diff(NULL, nj, an)
expect_equal(sort(d0$changed), c("n1", "n2"),
             "missing hash map -> full rebuild fallback")
expect_equal(sort(d0$changed_racks), c("KH01", "KH02"),
             "fallback marks all racks dirty")
d1 <- cops_dirty_diff(d0$new_hashes, nj, an)
expect_equal(length(d1$changed), 0L, "unchanged generation -> empty dirty set")
nj_ts <- nj
nj_ts$n1 <- paste0('{"a":1,"collected_at":"2030-01-01T00:00:00Z",',
                   '"observed_at":1893456000,"generation_id":"gen-test"}')
d_ts <- cops_dirty_diff(d0$new_hashes, nj_ts, an)
expect_equal(length(d_ts$changed), 0L,
             "timestamp-only rewrite must not dirty a node")
nj_chg <- nj; nj_chg$n1 <- '{"a":1,"metric":9}'
d2 <- cops_dirty_diff(d0$new_hashes, nj_chg, an)
expect_equal(d2$changed, "n1", "only the changed node is dirty")
expect_equal(d2$changed_racks, "KH01", "only the changed rack recomputes")
nj2 <- nj; nj2$n1 <- NULL
d3 <- cops_dirty_diff(d0$new_hashes, nj2, an)
expect_equal(d3$removed, "n1", "removed node lands in removed_asset_ids")
expect("KH01" %in% d3$changed_racks, "removed node's rack is dirty")

cat("http api tests: OK\n")
