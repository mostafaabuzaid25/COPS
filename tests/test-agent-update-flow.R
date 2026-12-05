#!/usr/bin/env Rscript

# Agent update flow tests — the reproducible update pipeline:
#   exact-version + release gate -> PREFLIGHT (endpoint/TLS/trust) ->
#   dispatch (verified endpoint only) -> reconcile (updater job record +
#   fresh-heartbeat evidence).  Every transport is mocked; no HTTP, SSH,
#   pip, or systemctl call ever leaves the process.
#
# Covers the ten required failure/success classes:
#   SUCCESS / REPLAY / LEGACY-NAME / SAN FAILURE / UNKNOWN CA /
#   INSTALL-OK-VERIFY-MISSING / PIP FAILURE / RESTART DELAY /
#   WRONG VERSION / STALE HEARTBEAT

repo <- getwd()
tmp <- tempfile("cops-agent-update-test-")
dir.create(tmp, recursive = TRUE)

# Fake package index — release gating needs exact wheel files.
repo_dir <- file.path(tmp, "agent-repo", "pypi", "packages")
dir.create(repo_dir, recursive = TRUE)
for (v in c("1.1.0.dev15", "1.1.0.dev16")) {
  file.create(file.path(
    repo_dir, sprintf("cops_agent-%s-py3-none-any.whl", v)))
}
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_AGENT_REPO_DIR = file.path(tmp, "agent-repo"),
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_BASE = repo)
# Hermetic site config — no keys required.
file.create(file.path(tmp, "site.yml"))
Sys.setenv(COPS_SITE_CONFIG = file.path(tmp, "site.yml"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "auth_permissions.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "identity_resolver.R"))
source(file.path(repo, "R", "identity", "identity_correlation.R"))
source(file.path(repo, "R", "identity", "identity_discovery.R"))
source(file.path(repo, "R", "job_store.R"))
source(file.path(repo, "R", "agent_store.R"))
source(file.path(repo, "R", "services", "agent_release_policy.R"))
source(file.path(repo, "R", "services", "agent_update_service.R"))
source(file.path(repo, "R", "jobs", "engine.R"))
source(file.path(repo, "R", "jobs", "chunks.R"))
source(file.path(repo, "R", "jobs", "handlers.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}
cops_is_permitted <- function(actor, perm, roles = NULL) TRUE

# --- Mock transport -------------------------------------------------------
# gets/posts map a URL SUBSTRING to a canned response (first match wins).
# Recorded calls let assertions prove which endpoint was used.
mock <- new.env()
mock_reset <- function() {
  mock$gets <- list(); mock$posts <- list()
  mock$get_calls <- character(0); mock$post_calls <- character(0)
  mock$post_bodies <- list()
  mock$resolves <- list()
  mock$get_timeouts <- numeric(0)
}
mock_reset()

match_rule <- function(rules, url) {
  for (r in rules) if (grepl(r$pat, url, fixed = TRUE)) return(r$res)
  NULL
}
cops_curl_get_json <- function(url, token = "", timeout = 30L, ca = NULL,
                               cert = NULL, key = NULL, resolve = NULL) {
  mock$get_calls <- c(mock$get_calls, url)
  mock$get_timeouts <- c(mock$get_timeouts, as.numeric(timeout))
  mock$resolves[[length(mock$resolves) + 1L]] <- resolve
  res <- match_rule(mock$gets, url)
  if (is.null(res)) {
    return(list(ok = FALSE, output = "curl: (7) connection refused"))
  }
  res
}
cops_curl_post_json <- function(url, token, body, raw = FALSE, ca = NULL,
                                cert = NULL, key = NULL, resolve = NULL) {
  mock$post_calls <- c(mock$post_calls, url)
  mock$post_bodies <- c(mock$post_bodies, list(body))
  mock$resolves[[length(mock$resolves) + 1L]] <- resolve
  res <- match_rule(mock$posts, url)
  if (is.null(res)) {
    return(list(ok = FALSE, output = "curl: (7) connection refused"))
  }
  res
}
rule <- function(pat, res) list(pat = pat, res = res)
api_ok <- function(data) list(ok = TRUE, output = data)
api_err <- function(msg) list(ok = FALSE,
                              output = list(error = list(message = msg)))
curl_err <- function(txt) list(ok = FALSE, output = txt)

iso <- function(secs_ago = 0) {
  format(Sys.time() - secs_ago, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

# --- Fixtures ---------------------------------------------------------------
# Enrolled dev15 asset: display alias "node340t" vs cert'd "node340" — the
# legacy-name class (no string transform is allowed).
cops_registry_upsert_asset(list(
  asset_id = "node-good", inventory_name = "node340t",
  os_hostname = "node340", fqdn = "node340.priv.example.edu",
  agent_id = "agent-good", certificate_serial = "0A1B",
  installed_version = "1.1.0.dev15", status = "healthy",
  update_policy = "automatic",
  last_seen = iso(), routes_json = '{"agent":["10.0.0.40"]}'))
# Alias-only asset: nothing the cert could cover is registered.
cops_registry_upsert_asset(list(
  asset_id = "node-alias", inventory_name = "ghost-node",
  agent_id = "agent-alias", certificate_serial = "0A1B",
  installed_version = "1.1.0.dev15", status = "healthy",
  update_policy = "automatic",
  last_seen = iso()))
# Enrolled asset whose updater distrusts the management CA.
cops_registry_upsert_asset(list(
  asset_id = "node-noca", os_hostname = "noca1",
  agent_id = "agent-noca", certificate_serial = "0A1B",
  installed_version = "1.1.0.dev14", status = "healthy",
  update_policy = "automatic",
  last_seen = iso()))

# ===========================================================================
# 1. Endpoint model — tls_server_name is separate from connect_address
# ===========================================================================
asset <- cops_registry_get_asset("node-good")
eps <- cops_agent_route_endpoints(asset, port = 3837L)
expect(length(eps) >= 4L, "identity + route + alias endpoints built")
expect_equal(eps[[1]]$tls_server_name, "node340",
             "OS hostname is the first TLS server name (cert identity)")
expect_equal(eps[[1]]$connect_address, "node340",
             "first endpoint connects by name")
ip_ep <- Filter(function(e) identical(e$connect_address, "10.0.0.40") &&
                identical(e$tls_server_name, "node340"), eps)
expect(length(ip_ep) == 1L, "name pinned to registered IP route exists")
expect_equal(ip_ep[[1]]$resolve$addr, "10.0.0.40",
             "--resolve pins TLS name to the connect IP")
alias_eps <- Filter(function(e) identical(e$source, "alias"), eps)
expect(length(alias_eps) >= 1L &&
       all(vapply(alias_eps, function(e) identical(
         e$tls_server_name, "node340t"), logical(1))),
       "display alias is a last-resort endpoint only")
expect_equal(eps[[length(eps)]]$source, "alias",
             "alias sorts strictly after verified endpoints")

ra <- cops_curl_resolve_args(list(host = "node340", port = 3837L,
                                  addr = "10.0.0.40"))
expect(length(ra) == 2L && grepl("--resolve", ra[1], fixed = TRUE) &&
       grepl("node340:3837:10.0.0.40", ra[2], fixed = TRUE),
       "--resolve arg preserves TLS name + connects to IP")
expect(length(cops_curl_resolve_args(NULL)) == 0L &&
       length(cops_curl_resolve_args(list(host = "a", port = 1L,
                                        addr = "a"))) == 0L,
       "no --resolve when name == address")

# ===========================================================================
# 2. Release gate — exact artifact + AVAILABLE state only
# ===========================================================================
g <- cops_agent_release_available("1.1.0.dev16")
expect(isTRUE(g$ok), "published wheel is deployable")
g <- cops_agent_release_available("9.9.9")
expect(!isTRUE(g$ok) && identical(g$error_code, "PACKAGE_RELEASE_UNAVAILABLE"),
       "missing wheel blocks deployment")
g <- cops_agent_release_available("latest")
expect(!isTRUE(g$ok) && identical(g$error_code, "INVALID_VERSION"),
       "literal 'latest' is not a deployable version")
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_exec(con,
  "INSERT INTO releases (version, channel, state, registered_at)
   VALUES ('1.1.0.dev16','production','RETIRED', datetime('now'))", list())
g <- cops_agent_release_available("1.1.0.dev16")
expect(!isTRUE(g$ok), "RETIRED release blocks deployment even with a wheel")
cops_registry_exec(con,
  "UPDATE releases SET state='AVAILABLE' WHERE version='1.1.0.dev16'", list())
cops_registry_close(con)
rv <- cops_agent_update_resolve_version("latest")
expect(isTRUE(rv$ok) && identical(rv$version, "1.1.0.dev16"),
       "'latest' resolves to the newest published wheel")

# ===========================================================================
# 3. SUCCESS — dev15 -> dev16 end to end
# ===========================================================================
mock_reset()
mock$gets <- list(
  rule("/api/version", api_ok(list(version = "1.1.0.dev15",
                                   api_version = "v1"))),
  rule("/api/job-status", api_err("unknown request_id")))
mock$posts <- list(
  rule("/api/update-agent",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-1")))))
r <- cops_svc_agent_update("node-good", desired_version = "1.1.0.dev16",
                           actor = "tester")
expect(isTRUE(r$ok), "update dispatches on a healthy asset")
expect_equal(r$data$desired_version, "1.1.0.dev16",
             "exact desired version recorded on the job")
job1 <- r$data$job_id
expect(any(grepl("node340", mock$get_calls)) &&
       !any(grepl("node340t", mock$get_calls)),
       "preflight used the cert'd OS hostname, never the display alias")
expect(any(grepl("/api/update-agent", mock$post_calls)),
       "dispatch POSTed to the updater update endpoint")
con <- cops_registry_db(); cops_registry_init(con)
j <- cops_registry_query(con,
  "SELECT state, request_id, parent_id, attempt FROM update_jobs
   WHERE job_id = ?", list(job1))
expect_equal(j$state[1], "DISPATCHED", "job reaches DISPATCHED")
expect_equal(j$request_id[1], job1, "request_id minted per attempt")
expect_equal(j$parent_id[1], job1, "first attempt is its own parent")
expect_equal(as.integer(j$attempt[1]), 1L, "attempt counter starts at 1")
pf <- cops_registry_query(con,
  "SELECT preflight_json FROM update_jobs WHERE job_id = ?", list(job1))
expect(nzchar(cops_or_dash(pf$preflight_json[1], "")),
       "preflight matrix is persisted on the job")

# Reconcile: updater reports success + agent API verifies + FRESH
# heartbeat carrying dev16 -> SUCCESS.
mock$gets <- list(
  rule("request_id=__preflight__", api_err("unknown request_id")),
  rule("/api/job-status",
       api_ok(list(job = list(state = "success", detail = "done")))),
  rule("/api/v1/agent/version", api_ok(list(version = "1.1.0.dev16"))),
  rule("/api/v1/agent/health", api_ok(list(status = "ok"))))
cops_registry_exec(con,
  sprintf("UPDATE update_jobs SET dispatched_at='%s' WHERE job_id='%s'",
          iso(120), job1), list())
cops_registry_upsert_asset(list(
  asset_id = "node-good", installed_version = "1.1.0.dev16",
  last_seen = iso()), con)
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state, detail, error_code FROM update_jobs WHERE job_id = ?",
  list(job1))
expect_equal(j$state[1], "COMPLETED",
             "fresh heartbeat + version + health settles COMPLETED")

# Regression: cops_registry_now() stamps dispatched_at with %OS3
# (fractional seconds, "…04.461Z").  A %S-only reader parses that as NA,
# leaving beat_after_dispatch FALSE forever and age = Inf — the job can
# never complete nor time out.  The reader must accept the fraction.
cops_registry_exec(con,
  sprintf(paste0("INSERT INTO update_jobs (job_id, asset_id, requested_by,",
    " desired_version, channel, state, created_at, dispatched_at) VALUES ",
    "('upd-frac','node-good','t','1.1.0.dev16','production','DISPATCHED',",
    " '%s','%s')"), iso(120), iso(120)), list())
cops_registry_exec(con,
  sprintf(paste0("UPDATE update_jobs SET dispatched_at='%s' ",
                 "WHERE job_id='upd-frac'"),
          format(Sys.time() - 120, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")),
  list())
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state, detail FROM update_jobs WHERE job_id = 'upd-frac'",
  list())
expect_equal(j$state[1], "COMPLETED",
             "fractional dispatched_at must not wedge HEARTBEAT_WAITING")
cops_registry_close(con)

# ===========================================================================
# 4. REPLAY — consumed request_id -> new attempt gets a NEW request_id
# ===========================================================================
mock_reset()
cops_registry_upsert_asset(list(
  asset_id = "node-good", installed_version = "1.1.0.dev15",
  last_seen = iso()))
mock$gets <- list(
  rule("/api/version", api_ok(list(version = "1.1.0.dev15",
                                   api_version = "v1"))),
  rule("/api/job-status", api_err("unknown request_id")))
mock$posts <- list(
  rule("/api/update-agent", api_err("duplicate request_id (replay)")))
r <- cops_svc_agent_update("node-good", desired_version = "1.1.0.dev16",
                           actor = "tester")
expect(!isTRUE(r$ok), "replay-refused dispatch fails the attempt")
expect_equal(r$data$error_code, "UPDATE_REPLAY",
             "replay classified as UPDATE_REPLAY")
con <- cops_registry_db(); cops_registry_init(con)
j <- cops_registry_query(con,
  "SELECT job_id, state, error_code FROM update_jobs
   WHERE asset_id='node-good' AND state='FAILED'
   ORDER BY created_at DESC LIMIT 1", list())
replay_job <- j$job_id[1]
cops_registry_close(con)

# Retry: mock accepts this time — attempt 2 must mint a NEW request_id.
mock$posts <- list(
  rule("/api/update-agent",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-2")))))
r2 <- cops_svc_agent_update_retry(replay_job, actor = "tester")
expect(isTRUE(r2$ok), "retry of a terminal failure dispatches again")
expect(r2$data$job_id != replay_job, "retry is a NEW job/attempt")
expect_equal(as.integer(r2$data$attempt), 2L, "attempt counter advanced")
expect_equal(r2$data$parent_id, replay_job,
             "retry links back to the first attempt")
con <- cops_registry_db(); cops_registry_init(con)
j2 <- cops_registry_query(con,
  "SELECT request_id FROM update_jobs WHERE job_id = ?",
  list(r2$data$job_id))
expect(j2$request_id[1] != replay_job,
       "retry minted a fresh request_id (replay protection intact)")
atts <- cops_agent_update_attempts(replay_job, con = con)
expect(nrow(atts) >= 2L, "attempt chain is queryable")
cops_registry_close(con)

# ===========================================================================
# 5. SAN FAILURE — no cert-valid route -> PREFLIGHT TLS_NAME_MISMATCH
# ===========================================================================
mock_reset()
mock$gets <- list(
  rule("", curl_err(paste0("curl: (51) SSL: no alternative certificate ",
                           "subject name matches target host name"))))
r <- cops_svc_agent_update("node-alias", desired_version = "1.1.0.dev16",
                           actor = "tester")
expect(!isTRUE(r$ok), "alias-only asset cannot pass preflight")
expect_equal(r$data$error_code, "TLS_NAME_MISMATCH",
             "SAN failure classified TLS_NAME_MISMATCH")
expect(length(mock$post_calls) == 0L,
       "preflight failure never reaches package dispatch")
con <- cops_registry_db(); cops_registry_init(con)
j <- cops_registry_query(con,
  "SELECT state, error_code FROM update_jobs
   WHERE asset_id='node-alias' ORDER BY created_at DESC LIMIT 1", list())
expect_equal(j$state[1], "FAILED", "preflight failure settles FAILED")
cops_registry_close(con)

# ===========================================================================
# 6. UNKNOWN MANAGEMENT CA -> TRUST_MIGRATION_REQUIRED, never SSH
# ===========================================================================
mock_reset()
mock$gets <- list(
  rule("", curl_err("curl: (56) OpenSSL SSL_read: tlsv1 alert unknown ca")))
r <- cops_svc_agent_update("node-noca", desired_version = "1.1.0.dev16",
                           actor = "tester")
expect(!isTRUE(r$ok), "CA-distrusting node fails preflight")
expect_equal(r$data$error_code, "TRUST_MIGRATION_REQUIRED",
             "unknown-CA classified TRUST_MIGRATION_REQUIRED")
expect(length(mock$post_calls) == 0L,
       "trust failure never reaches dispatch")

# ===========================================================================
# 7. INSTALL OK / VERIFY MISSING -> UNCONFIRMED, never DONE
# ===========================================================================
mock_reset()
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_exec(con,
  sprintf(paste0("INSERT INTO update_jobs (job_id, asset_id, requested_by,",
    " desired_version, channel, state, created_at, dispatched_at) VALUES ",
    "('upd-vfy','node-good','t','1.1.0.dev16','production','DISPATCHED',",
    " '%s','%s')"), iso(700), iso(700)), list())
mock$gets <- list(
  rule("/api/job-status",
       api_ok(list(job = list(state = "success", detail = "done")))),
  rule("/api/v1/agent/version", curl_err("curl: (28) timed out")),
  rule("/api/v1/agent/health", curl_err("curl: (28) timed out")))
# installed_version stays dev15 and last_seen predates dispatch -> the
# fresh-heartbeat evidence never arrives.
cops_registry_upsert_asset(list(
  asset_id = "node-good", installed_version = "1.1.0.dev15",
  last_seen = iso(3600)), con)
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state, error_code FROM update_jobs WHERE job_id='upd-vfy'", list())
expect_equal(j$state[1], "UNCONFIRMED",
             "install-ok + dark agent settles UNCONFIRMED, not DONE")
expect_equal(j$error_code[1], "AGENT_UNAVAILABLE",
             "missing verify classified AGENT_UNAVAILABLE")

# ===========================================================================
# 8. PIP FAILURE -> PIP_FAILED with the diagnostic preserved
# ===========================================================================
cops_registry_exec(con,
  sprintf(paste0("INSERT INTO update_jobs (job_id, asset_id, requested_by,",
    " desired_version, channel, state, created_at, dispatched_at) VALUES ",
    "('upd-pip','node-good','t','1.1.0.dev16','production','DISPATCHED',",
    " '%s','%s')"), iso(60), iso(60)), list())
mock$gets <- list(
  rule("/api/job-status",
       api_ok(list(job = list(state = "failed",
                              detail = "pip install failed: ERROR: No matching distribution")))))
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state, error_code, detail FROM update_jobs
   WHERE job_id='upd-pip'", list())
expect_equal(j$state[1], "FAILED", "pip failure settles FAILED")
expect_equal(j$error_code[1], "PIP_FAILED",
             "pip failure classified PIP_FAILED")
expect(grepl("No matching distribution", j$detail[1], fixed = TRUE),
       "exact pip diagnostic preserved in detail")

# ===========================================================================
# 9. WRONG VERSION — updater success but running != desired
# ===========================================================================
cops_registry_exec(con,
  sprintf(paste0("INSERT INTO update_jobs (job_id, asset_id, requested_by,",
    " desired_version, channel, state, created_at, dispatched_at) VALUES ",
    "('upd-wver','node-good','t','1.1.0.dev16','production','DISPATCHED',",
    " '%s','%s')"), iso(30), iso(30)), list())
mock$gets <- list(
  rule("/api/job-status",
       api_ok(list(job = list(state = "success", detail = "done")))),
  rule("/api/v1/agent/version", api_ok(list(version = "1.1.0.dev15"))),
  rule("/api/v1/agent/health", api_ok(list(status = "ok"))))
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state, error_code FROM update_jobs WHERE job_id='upd-wver'",
  list())
expect_equal(j$state[1], "FAILED",
             "reported success with wrong running version is FAILED")
expect_equal(j$error_code[1], "VERSION_MISMATCH",
             "version mismatch classified VERSION_MISMATCH")

# ===========================================================================
# 10. STALE HEARTBEAT — pre-update beat carrying the version is NOT proof
# ===========================================================================
cops_registry_exec(con,
  sprintf(paste0("INSERT INTO update_jobs (job_id, asset_id, requested_by,",
    " desired_version, channel, state, created_at, dispatched_at) VALUES ",
    "('upd-stale','node-good','t','1.1.0.dev16','production','DISPATCHED',",
    " '%s','%s')"), iso(950), iso(950)), list())
# installed_version claims dev16 but the beat is OLDER than dispatch.
cops_registry_upsert_asset(list(
  asset_id = "node-good", installed_version = "1.1.0.dev16",
  last_seen = iso(1200)), con)
mock$gets <- list(
  rule("/api/job-status",
       api_ok(list(job = list(state = "success", detail = "done")))),
  rule("/api/v1/agent/version", api_ok(list(version = "1.1.0.dev16"))),
  rule("/api/v1/agent/health", api_ok(list(status = "ok"))))
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state, error_code FROM update_jobs WHERE job_id='upd-stale'",
  list())
expect(j$state[1] != "COMPLETED",
       "stale pre-update heartbeat is never COMPLETED")
expect_equal(j$error_code[1], "HEARTBEAT_TIMEOUT",
             "missing fresh heartbeat classified HEARTBEAT_TIMEOUT")

# ===========================================================================
# 11. RESTART DELAY — temporary darkness is expected, then SUCCESS
# ===========================================================================
cops_registry_exec(con,
  sprintf(paste0("INSERT INTO update_jobs (job_id, asset_id, requested_by,",
    " desired_version, channel, state, created_at, dispatched_at) VALUES ",
    "('upd-rst','node-good','t','1.1.0.dev16','production','DISPATCHED',",
    " '%s','%s')"), iso(20), iso(20)), list())
mock$gets <- list(
  rule("/api/job-status",
       api_ok(list(job = list(state = "running",
                              detail = "restarting cops-agent")))))
cops_registry_upsert_asset(list(
  asset_id = "node-good", installed_version = "1.1.0.dev15",
  last_seen = iso(3600)), con)
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state FROM update_jobs WHERE job_id='upd-rst'", list())
expect_equal(j$state[1], "RESTARTING",
             "mid-restart maps to RESTARTING, never a premature failure")
# Agent comes back beating dev16 -> SUCCESS on the next pass.
cops_registry_upsert_asset(list(
  asset_id = "node-good", installed_version = "1.1.0.dev16",
  last_seen = iso()), con)
cops_agent_update_jobs_refresh(cops_registry_get_asset("node-good", con),
                               con = con)
j <- cops_registry_query(con,
  "SELECT state FROM update_jobs WHERE job_id='upd-rst'", list())
expect_equal(j$state[1], "COMPLETED",
             "post-restart fresh heartbeat completes the update")
cops_registry_close(con)

# ===========================================================================
# 12. Update-All submits ONE engine parent job — no feature gate, no
#     detached worker.  The idempotency key dedupes a repeated click.
# ===========================================================================
r <- cops_svc_agent_update_all("1.1.0.dev16", actor = "tester")
expect(isTRUE(r$ok), "Update-All submit accepted")
expect(identical(r$data$state, "DISPATCHING"),
       "Update-All reports DISPATCHING, not a finished tally")
gid <- r$data$group_id
expect(nzchar(cops_or_dash(gid, "")) && grepl("^job-", gid),
       "Update-All returns the engine job id as the group handle")
jcon <- cops_job_db()
jdf <- DBI::dbGetQuery(jcon,
  "SELECT job_type, state, idempotency_key FROM jobs WHERE id = ?",
  list(gid))
DBI::dbDisconnect(jcon)
expect(nrow(jdf) == 1L &&
       identical(jdf$job_type[1L], "agent.update_all") &&
       nzchar(cops_or_dash(jdf$idempotency_key[1L], "")),
       "the agent.update_all parent job carries its idempotency key")
r2 <- cops_svc_agent_update_all("1.1.0.dev16", actor = "tester")
expect(isTRUE(r2$ok) && isTRUE(r2$duplicate),
       "a second Update-All while in flight dedupes")
expect_equal(r2$data$group_id, gid, "dedup returns the live group")
st <- cops_svc_agent_update_all_status(gid, actor = "tester")
expect(isTRUE(st$ok) && identical(st$data$state, "DISPATCHING"),
       "engine parent polls as DISPATCHING")
expect(!exists("cops_agent_update_all_enabled", mode = "function"),
       "the Update-All feature gate is retired")
expect(!exists("cops_agent_update_all_run", mode = "function"),
       "the detached fleet worker is retired")

# ===========================================================================
# 13. Same-version — dispatch always reaches the node.  Management-side
# already_current was removed: heartbeat installed_version is metadata
# that survives on-disk corruption (a missing console script still
# reports the version), so only the node-side stager can distinguish
# ALREADY_CURRENT (healthy -> no pip) from REPAIRING (corrupt).
# ===========================================================================
cops_registry_upsert_asset(list(
  asset_id = "node-good", installed_version = "1.1.0.dev16",
  last_seen = iso()))
mock$gets <- list(
  rule("/api/version", api_ok(list(version = "1.1.0.dev16",
                                   api_version = "v1"))),
  rule("/api/job-status", api_err("unknown request_id")))
mock$posts <- list(
  rule("/api/update-agent",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-same")))))
r <- cops_svc_agent_update("node-good", desired_version = "1.1.0.dev16",
                           actor = "tester")
expect(isTRUE(r$ok) && !isTRUE(r$already_current),
       "same-version dispatch reaches the node — no metadata short-circuit")
expect(any(grepl("/api/update-agent", mock$post_calls)),
       "same-version still POSTs to the updater endpoint")

# ===========================================================================
# Retirement invariants — the fleet SSH lane must not come back
# ===========================================================================
expect(!file.exists(file.path(repo, "bin", "cops-agent-deploy")),
       "cops-agent-deploy is retired (no fleet SSH installer)")
svc_src <- paste(readLines(file.path(
  repo, "R", "services", "agent_update_service.R"), warn = FALSE),
  collapse = "\n")
expect(!grepl("cops_agent_update_manual|ssh_run|SSH_FALLBACK", svc_src),
       "no automatic SSH update/migrate fallback remains in the service")

# --- Packaging invariants ---------------------------------------------------
units_py <- paste(readLines(file.path(
  repo, "agent", "cops_agent", "units.py"), warn = FALSE),
  collapse = "\n")
expect(grepl("cops-updater.service", units_py, fixed = TRUE),
       "units.py must render a cops-updater.service unit")
expect(grepl("cops-agent.service", units_py, fixed = TRUE),
       "units.py must render a cops-agent.service unit")
expect(!grepl("User=cops-agent", units_py),
       "units must run as root (no User=cops-agent)")
expect(!grepl("privd", units_py),
       "no cops-privd unit may survive in the pip packaging")

install_sh <- paste(readLines(file.path(
  repo, "packaging", "agent-repo", "install.sh"), warn = FALSE),
  collapse = "\n")
expect(grepl("--upgrade", install_sh, fixed = TRUE),
       "install.sh must support the --upgrade in-place update mode")
expect(grepl("--migrate", install_sh, fixed = TRUE),
       "install.sh must support the --migrate RPM->pip transition")
expect(grepl("/usr/local/bin", install_sh, fixed = TRUE),
       "install.sh must put /usr/local/bin on PATH for console scripts")
expect(grepl('AGENT_SPEC="cops-agent==$PIN_VER"', install_sh,
             fixed = TRUE) &&
       grepl('UPDATER_SPEC="cops-updater"', install_sh, fixed = TRUE) &&
       !grepl('UPDATER_SPEC="cops-updater==', install_sh, fixed = TRUE),
       paste("install.sh must pin the agent to the requested version;",
             "the updater resolves the index's newest (independent",
             "versioning — pinning it to the agent's version is",
             "unsatisfiable, compt360 2026-12)"))
expect(grepl("pip install $_PIP_MODE", install_sh, fixed = TRUE) &&
       grepl('"$AGENT_SPEC" "$UPDATER_SPEC"', install_sh, fixed = TRUE),
       "install.sh must install both packages from the pip index")
expect(grepl('_PIP_MODE="--upgrade --force-reinstall"', install_sh,
             fixed = TRUE),
       "healthy installs take the normal upgrade mode")
expect(grepl('_PIP_MODE="--ignore-installed --no-deps --force-reinstall"',
             install_sh, fixed = TRUE),
       "corrupt installs take the --ignore-installed repair mode")
expect(grepl("pip show cops-agent", install_sh, fixed = TRUE),
       "install.sh must verify the installed version after pip")
expect(grepl("enrollment preserved", install_sh, fixed = TRUE),
       "--upgrade must keep the existing enrollment")
expect(!grepl("cops-target-agent\\s*$|dnf install -y cops-target-agent",
              install_sh),
       "install.sh must not install the retired RPM")
expect(!file.exists(file.path(repo, "packaging", "rpm",
                              "cops-target-agent.spec")),
       "the RPM spec must be deleted")

# ===========================================================================
# 14. Update-All engine handler — one fleet plan, operator semantics:
#     every agent-bearing asset dispatches (policy and installed_version
#     never exclude); only no-agent / status-ineligible rows skip.
# ===========================================================================
cops_registry_upsert_asset(list(
  asset_id = "node-two", os_hostname = "node341",
  agent_id = "agent-two", certificate_serial = "0A1B",
  installed_version = "1.1.0.dev15", status = "healthy",
  update_policy = "automatic",
  last_seen = iso()))
# Status with no live updater — the only surviving exclusion class.
cops_registry_upsert_asset(list(
  asset_id = "node-skip", inventory_name = "skipme",
  agent_id = "agent-skip",
  installed_version = "1.1.0.dev15", status = "inventory_only",
  last_seen = iso()))
# Ghost record — a cluster-level identity row that never enrolled: no
# installed build, never heartbeated, status 'stale'.  It must never be
# dispatched (the node-72956ae3 class: 'no agent route' on every sweep).
cops_registry_upsert_asset(list(
  asset_id = "node-ghost", agent_id = "cluster",
  status = "stale"))

calls <- character(0)
clean_flags <- logical(0)
.cops_svc_update_real <- cops_svc_agent_update
cops_svc_agent_update <- function(asset_id, ..., clean = FALSE) {
  calls <<- c(calls, asset_id)
  clean_flags <<- c(clean_flags, isTRUE(clean))
  list(ok = TRUE, data = list(job_id = sprintf("job-%s", asset_id)))
}
jc <- list(
  type = "agent.update_all",
  parameters = list(version = "1.1.0.dev16"),
  actor = "tester", job_id = "job-updall-1", checkpoint = NULL,
  progress = function(...) invisible(NULL),
  checkpoint_save = function(...) invisible(NULL),
  set_stage = function(...) invisible(NULL),
  emit = function(...) invisible(NULL),
  cancelled = function() FALSE)
res <- cops_job_run_agent_update_all(jc)
cops_svc_agent_update <- .cops_svc_update_real
expect(is.list(res) && identical(res$state, "waiting"),
       "the engine parent goes waiting on heartbeat-verified children")
expect(!"node-skip" %in% calls,
       "an inventory_only asset is never dispatched")
expect(!"node-ghost" %in% calls,
       "a never-enrolled ghost row is never dispatched")
expect(all(c("node-good", "node-two", "node-alias", "node-noca") %in%
             calls),
       "every agent-bearing asset dispatches — no policy/version skips")
expect(all(clean_flags),
       "Update-All dispatches a clean reprovision to every asset")
expect_equal(as.integer(res$result$skipped %||% 0L), 2L,
             "ineligible + never-enrolled classes are the only skips")
expect_equal(as.integer(res$result$by_reason$status_ineligible %||% 0L),
             1L, "the skip reason names the surviving exclusion class")
expect_equal(as.integer(res$result$by_reason$never_enrolled %||% 0L),
             1L, "ghost rows report never_enrolled, not a dispatch failure")

# A legacy upd-all-* journal row reports INTERRUPTED — the spawn path is
# gone, so a 'running' row can only be a dead worker.
jcon <- cops_job_db()
DBI::dbExecute(jcon,
  paste0("INSERT INTO jobs (id, job_id, type, target, command, actor, ",
         "status, progress, message) VALUES ('upd-all-legacy', ",
         "'upd-all-legacy', 'agent', 'fleet', ",
         "'AGENT UPDATE ALL -> 1.1.0.dev16', 'tester', 'running', 0.5, ",
         "'dispatching per-asset update jobs')"))
DBI::dbDisconnect(jcon)
st <- cops_svc_agent_update_all_status("upd-all-legacy", actor = "tester")
expect(isTRUE(st$ok) && identical(st$data$state, "INTERRUPTED"),
       "a legacy running row reports INTERRUPTED, never stale running")

# ===========================================================================
# Clean reprovision — Update All removes + reinstalls; set-profile is a
# clean reinstall that lands the new profile via `setup <profile>`.
# ===========================================================================
mock_reset()
mock$gets <- list(
  rule("/api/version", api_ok(list(version = "1.1.0.dev15",
                                   api_version = "v1"))),
  rule("/api/job-status", api_err("unknown request_id")))
mock$posts <- list(
  rule("/api/update-agent",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-c1")))))
seal_jobs <- function(aid) {
  con <- cops_registry_db(); cops_registry_init(con)
  cops_registry_exec(con,
    "UPDATE update_jobs SET state='COMPLETED' WHERE asset_id=?",
    list(aid))
  cops_registry_close(con)
}
seal_jobs("node-good")
r <- cops_svc_agent_update("node-good", desired_version = "1.1.0.dev16",
                           actor = "tester", clean = TRUE)
expect(isTRUE(r$ok), "clean update dispatches")
ub <- jsonlite::fromJSON(mock$post_bodies[[length(mock$post_bodies)]])
expect(isTRUE(ub$clean), "clean flag reaches the update dispatch body")
expect_equal(ub$desired_version, "1.1.0.dev16",
             "clean dispatch carries the exact version")
expect(is.null(ub$profile) || !nzchar(ub$profile),
       "no pending desired_profile -> no profile field")
seal_jobs("node-good")

# A diverging desired_profile rides the clean dispatch so the node
# reprovisions straight onto the operator's role.
cops_registry_upsert_asset(list(
  asset_id = "node-good", desired_profile = "gpu",
  profile = "cpu", profile_mode = "locked"))
r <- cops_svc_agent_update("node-good", desired_version = "1.1.0.dev16",
                           actor = "tester", clean = TRUE)
ub <- jsonlite::fromJSON(mock$post_bodies[[length(mock$post_bodies)]])
expect(isTRUE(r$ok) && isTRUE(ub$clean) &&
       identical(ub$profile, "gpu"),
       "pending desired_profile rides the clean update dispatch")
seal_jobs("node-good")
# desired_profile matching the effective profile is converged — not sent.
cops_registry_upsert_asset(list(
  asset_id = "node-good", desired_profile = "cpu",
  profile = "cpu", profile_mode = "locked"))
r <- cops_svc_agent_update("node-good", desired_version = "1.1.0.dev16",
                           actor = "tester", clean = TRUE)
ub <- jsonlite::fromJSON(mock$post_bodies[[length(mock$post_bodies)]])
expect(is.null(ub$profile) || !nzchar(ub$profile),
       "converged desired_profile is not re-dispatched")
seal_jobs("node-good")
# A default (non-clean) single update stays an in-place upgrade.
r <- cops_svc_agent_update("node-good", desired_version = "1.1.0.dev16",
                           actor = "tester")
ub <- jsonlite::fromJSON(mock$post_bodies[[length(mock$post_bodies)]])
expect(isTRUE(r$ok) && !isTRUE(ub$clean),
       "single Update stays an in-place upgrade (no clean flag)")
seal_jobs("node-good")

# set-profile = clean reprovision to the target profile.
asset <- cops_registry_get_asset("node-good")
mock$posts <- list(
  rule("/api/agent/set-profile",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-sp")))))
d <- cops_agent_dispatch_set_profile(asset, "gpu")
expect(isTRUE(d$ok), "set-profile dispatch accepted")
pb <- jsonlite::fromJSON(mock$post_bodies[[length(mock$post_bodies)]])
expect(isTRUE(pb$clean) && identical(pb$profile, "gpu"),
       "set-profile dispatch carries clean + target profile")
expect(nzchar(cops_or_dash(pb$desired_version, "")) &&
       grepl("^repo-", cops_or_dash(pb$repo_key, "")) &&
       grepl("^https?://", cops_or_dash(pb$server, "")),
       "reprovision carries reinstall version + edge + repo key")

# ===========================================================================
# Proven-path pin — every staged-update dispatch carries edge_ip so the
# node-side pip fetch dials the recorded index through the install-proven
# edge (stale pip-repo.conf/agent.yml can never strand the package).
# ===========================================================================
cops_registry_upsert_asset(list(
  asset_id = "node-edge", os_hostname = "edge1",
  agent_id = "agent-edge", certificate_serial = "0A1B",
  installed_version = "1.1.0.dev15", status = "healthy",
  update_policy = "automatic",
  last_seen = iso(),
  network_json = paste0('{"ok":true,"edge_ip":"192.0.2.10",',
                        '"mgmt_ip":"192.0.2.10"}')))
expect_equal(cops_agent_edge_ip(cops_registry_get_asset("node-edge")),
             "192.0.2.10", "edge_ip reads from heartbeat network_json")
expect_equal(cops_agent_edge_ip(list(network_json = NULL)), "",
             "no network facts -> no pin")
expect_equal(cops_agent_edge_ip(
               list(network_json = '{"edge_ip":"edge.example.edu"}')), "",
             "a non-IPv4 edge value is never sent as the pin")
seal_jobs("node-edge")
mock$gets <- list(
  rule("/api/version", api_ok(list(version = "1.1.0.dev15",
                                   api_version = "v1"))),
  rule("/api/job-status", api_err("unknown request_id")))
mock$posts <- list(
  rule("/api/update-agent",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-e1")))))
r <- cops_svc_agent_update("node-edge", desired_version = "1.1.0.dev16",
                           actor = "tester")
expect(isTRUE(r$ok), "edge-pinned asset update dispatches")
ub <- jsonlite::fromJSON(mock$post_bodies[[length(mock$post_bodies)]])
expect(identical(ub$edge_ip, "192.0.2.10") &&
       grepl("^repo-", cops_or_dash(ub$repo_key, "")) &&
       grepl("^https?://", cops_or_dash(ub$server, "")),
       "dispatch body carries edge_ip + repo_key + server")
mock$posts <- list(
  rule("/api/agent/set-profile",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-e2")))))
asset <- cops_registry_get_asset("node-edge")
d <- cops_agent_dispatch_set_profile(asset, "gpu")
expect(isTRUE(d$ok), "edge asset set-profile dispatch accepted")
pb <- jsonlite::fromJSON(mock$post_bodies[[length(mock$post_bodies)]])
expect(identical(pb$edge_ip, "192.0.2.10"),
       "set-profile reprovision carries edge_ip too")

# ===========================================================================
# 15. Parent/child ledger lifecycle — update children mirror into the
#     jobs table with parent_job_id = group_id, the terminal rollup seals
#     the parent, a purged mirror rebuilds from the authoritative
#     registry update_jobs, and a cancelling childless parent seals
#     'cancelled' instead of hanging.
# ===========================================================================
pgid <- "job-agent-update-all-tx"
jcon <- cops_job_db()
cops_engine_job_insert(jcon, list(id = pgid,
    job_type = "agent.update_all", actor = "tester"))
DBI::dbExecute(jcon, "UPDATE jobs SET state='waiting', status='running'
                     WHERE id = ?", list(pgid))
DBI::dbDisconnect(jcon)

jid1 <- cops_agent_update_job_create("node-good", "tester",
  desired_version = "1.1.0.dev16", group_id = pgid)
jid2 <- cops_agent_update_job_create("node-two", "tester",
  desired_version = "1.1.0.dev16", group_id = pgid)
cops_agent_update_job_state(jid1, "FAILED", "staged update failed",
                            error_code = "PACKAGE_NOT_FOUND")
cops_agent_update_job_state(jid2, "COMPLETED", "update verified")

jcon <- cops_job_db()
kids <- DBI::dbGetQuery(jcon,
  "SELECT id, parent_job_id, status, message FROM jobs
   WHERE parent_job_id = ?", list(pgid))
expect(nrow(kids) == 2L,
       "update children did not mirror into the jobs ledger")
expect(all(kids$id %in% c(jid1, jid2)),
       "mirrored child ids do not match the registry update_jobs ids")
expect(identical(sort(kids$status), c("done", "failed")),
       "child mirror status does not reflect registry states")
prow <- DBI::dbGetQuery(jcon,
  "SELECT state, status FROM jobs WHERE id = ?", list(pgid))
expect_equal(tolower(prow$state[1L]), "completed_with_errors",
             "mixed child outcomes did not seal parent partial")

# The production failure: children purged under a live parent — refresh
# rebuilds the mirror from registry update_jobs and re-seals correctly.
DBI::dbExecute(jcon, "DELETE FROM jobs WHERE parent_job_id = ?", list(pgid))
DBI::dbExecute(jcon, paste0("UPDATE jobs SET state='waiting', ",
  "status='running', progress=0, completed_at=NULL, finished_at=NULL, ",
  "message='waiting' WHERE id = ?"), list(pgid))
expect(nrow(DBI::dbGetQuery(jcon,
  "SELECT 1 FROM jobs WHERE parent_job_id = ?", list(pgid))) == 0L,
  "setup: mirror rows not deleted")
cops_jobs_parent_refresh(jcon, pgid)
kids2 <- DBI::dbGetQuery(jcon,
  "SELECT id, status, message FROM jobs WHERE parent_job_id = ?",
  list(pgid))
expect(nrow(kids2) == 2L,
       "purged mirror children were not rebuilt from the registry")
expect(identical(sort(kids2$status), c("done", "failed")),
       "rebuilt children carry wrong terminal status")
expect(any(grepl("PACKAGE_NOT_FOUND", kids2$message)),
       "rebuilt child lost its error_code detail")
prow <- DBI::dbGetQuery(jcon,
  "SELECT state FROM jobs WHERE id = ?", list(pgid))
expect_equal(tolower(prow$state[1L]), "completed_with_errors",
             "rebuilt rollup sealed the parent with the wrong state")
# Idempotent: a second resync writes the same rows again, no dupes.
n2 <- cops_agent_update_journal_sync(jcon, pgid)
expect_equal(n2, 2L, "resync returned wrong child count")
expect(nrow(DBI::dbGetQuery(jcon,
  "SELECT 1 FROM jobs WHERE parent_job_id = ?", list(pgid))) == 2L,
  "resync duplicated child rows")
DBI::dbDisconnect(jcon)

# A cancelling parent whose mirror rows were purged seals 'cancelled'
# (rebuilt children roll up under the cancel flag).
cgid <- "job-agent-update-all-tc"
jcon <- cops_job_db()
cops_engine_job_insert(jcon, list(id = cgid,
    job_type = "agent.update_all", actor = "tester"))
DBI::dbExecute(jcon, "UPDATE jobs SET state='waiting', status='running'
                     WHERE id = ?", list(cgid))
DBI::dbDisconnect(jcon)
jid3 <- cops_agent_update_job_create("node-good", "tester",
  desired_version = "1.1.0.dev16", group_id = cgid)
cops_agent_update_job_state(jid3, "FAILED", "dispatch failed")
jcon <- cops_job_db()
DBI::dbExecute(jcon, paste0("UPDATE jobs SET state='cancelling', ",
  "status='running', cancel_requested=1 WHERE id = ?"), list(cgid))
DBI::dbExecute(jcon, "DELETE FROM jobs WHERE parent_job_id = ?", list(cgid))
cops_jobs_parent_refresh(jcon, cgid)
prow <- DBI::dbGetQuery(jcon,
  "SELECT state FROM jobs WHERE id = ?", list(cgid))
expect_equal(tolower(prow$state[1L]), "cancelled",
             "cancelled parent did not seal after child rebuild")

# The operator sweep also keeps those rebuilt children when it runs:
# clear-terminal must not delete terminal children of a live parent.
DBI::dbExecute(jcon, "UPDATE jobs SET state='waiting', status='running',
                     cancel_requested=0, completed_at=NULL,
                     finished_at=NULL WHERE id = ?", list(pgid))
res <- cops_jobs_clear_terminal(actor = "tester")
expect(isTRUE(res$ok), "clear-terminal errored")
expect(nrow(DBI::dbGetQuery(jcon,
  "SELECT 1 FROM jobs WHERE parent_job_id = ?", list(pgid))) == 2L,
  "clear-terminal purged children of a still-active parent")
DBI::dbDisconnect(jcon)

# ===========================================================================
# 17. Interactive reconcile bounds — the Shiny/API serving path must
#     never stall on agent HTTP during a fleet fanout
# ===========================================================================
# An open job on an unreachable agent: interactive refresh probes once
# with the short timeout, then the asset cools off — later polls issue
# zero HTTP and still advance heartbeat-evidence transitions.
mock_reset()   # no rules -> every GET is a transport failure
con <- cops_registry_db(); cops_registry_init(con)
jid_d <- cops_agent_update_job_create("node-noca", "tester",
  desired_version = "1.1.0.dev99", group_id = "")
cops_registry_exec(con, sprintf(
  "UPDATE update_jobs SET dispatched_at='%s' WHERE job_id='%s'",
  iso(30), jid_d), list())
asset_dead <- cops_registry_get_asset("node-noca", con)
rm(list = ls(envir = .cops_agent_probe_cool),
   envir = .cops_agent_probe_cool)
cops_agent_update_jobs_refresh(asset_dead, con = con, interactive = TRUE)
expect(length(mock$get_calls) >= 1L,
       "interactive refresh probed the open job once")
expect(all(mock$get_timeouts <= 3L),
       "interactive probes use the short timeout")
expect(cops_agent_probe_cooling("node-noca"),
       "silent probe round did not cool the asset off")
# Cooled: evidence still runs, HTTP does not.
mock$get_calls <- character(0); mock$get_timeouts <- numeric(0)
cops_agent_update_jobs_refresh(asset_dead, con = con, interactive = TRUE)
expect(length(mock$get_calls) == 0L,
       "cooled asset re-probed agent HTTP on the serving path")
# Daemon mode is the authoritative reconciler — cooldown never applies
# and the full timeout stays.
mock$get_calls <- character(0); mock$get_timeouts <- numeric(0)
cops_agent_update_jobs_refresh(asset_dead, con = con)
expect(length(mock$get_calls) >= 1L &&
       all(mock$get_timeouts >= 8L),
       "daemon reconcile lost its full probe behavior")
# Contact clears the cooldown immediately.
mock_reset()
mock$gets <- list(
  rule("/api/job-status",
       api_ok(list(job = list(state = "running", stage = "INSTALLING")))))
rm(list = ls(envir = .cops_agent_probe_cool),
   envir = .cops_agent_probe_cool)
cops_agent_update_jobs_refresh(asset_dead, con = con, interactive = TRUE)
expect(!cops_agent_probe_cooling("node-noca"),
       "successful contact left the asset cooled")
# Evidence-first: a heartbeat-proved job completes with ZERO agent HTTP
# — even interactive, before any probe window.
mock_reset()
cops_registry_upsert_asset(list(
  asset_id = "node-hb", os_hostname = "hb1",
  agent_id = "agent-hb", certificate_serial = "0A1B",
  installed_version = "1.1.0.dev16", status = "healthy",
  last_seen = iso()), con)
cops_registry_exec(con, sprintf(paste0(
  "INSERT INTO update_jobs (job_id, asset_id, requested_by,",
  " desired_version, channel, state, created_at, dispatched_at) VALUES ",
  "('upd-hb-first','node-hb','t','1.1.0.dev16','production',",
  "'DISPATCHED','%s','%s')"), iso(120), iso(120)), list())
rm(list = ls(envir = .cops_agent_probe_cool),
   envir = .cops_agent_probe_cool)
cops_agent_update_jobs_refresh(
  cops_registry_get_asset("node-hb", con), con = con,
  interactive = TRUE)
expect(length(mock$get_calls) == 0L,
       "heartbeat-proved job still paid for agent HTTP")
j <- cops_registry_query(con,
  "SELECT state FROM update_jobs WHERE job_id = 'upd-hb-first'", list())
expect_equal(j$state[1], "COMPLETED",
             "evidence-first path did not complete the proved job")

# NA dispatched_at wedge: a job killed mid-PREFLIGHT never dispatched,
# so dispatched_at stays NA — %||% coalesces NULL only, age must fall
# back to created_at or no timeout branch can fire and the child (and
# its parent) can never resolve.
cops_registry_upsert_asset(list(
  asset_id = "node-wedge", os_hostname = "wedge1",
  agent_id = "agent-wedge", certificate_serial = "0A1B",
  installed_version = "1.1.0.dev23", status = "healthy",
  last_seen = iso(), agent_uptime_s = 400000), con)
cops_registry_exec(con, sprintf(paste0(
  "INSERT INTO update_jobs (job_id, asset_id, requested_by,",
  " desired_version, channel, state, created_at, dispatched_at) VALUES ",
  "('upd-wedge','node-wedge','t','1.1.0','production',",
  "'PREFLIGHT','%s',NULL)"), iso(5800)), list())
mock$gets <- list()   # agent probes fail -> evidence decides
cops_agent_update_jobs_refresh(
  cops_registry_get_asset("node-wedge", con), con = con)
j <- cops_registry_query(con,
  "SELECT state, error_code FROM update_jobs WHERE job_id = 'upd-wedge'",
  list())
expect_equal(j$state[1], "FAILED",
             "NA-dispatched_at job could not age out (still_old + age>900)")
expect_equal(j$error_code[1], "VERSION_MISMATCH",
             "wedged pre-dispatch job classified wrong")
cops_registry_close(con)

# Deferred parent rollup — the dispatching worker marks its parent so
# per-child mirror writes skip the refresh; the chunk flush replays it.
dgid <- "job-agent-update-all-defer"
jcon <- cops_job_db()
cops_engine_job_insert(jcon, list(id = dgid,
    job_type = "agent.update_all", actor = "tester"))
DBI::dbExecute(jcon,
  "UPDATE jobs SET state='waiting', status='running' WHERE id = ?",
  list(dgid))
DBI::dbDisconnect(jcon)
cops_jobs_parent_defer(dgid)
jid_d2 <- cops_agent_update_job_create("node-good", "tester",
  desired_version = "1.1.0.dev16", group_id = dgid)
cops_agent_update_job_state(jid_d2, "DISPATCHED", "")
jcon <- cops_job_db()
prow <- DBI::dbGetQuery(jcon,
  "SELECT progress_done, progress_total FROM jobs WHERE id = ?",
  list(dgid))
expect(is.na(prow$progress_total[1L]) || prow$progress_total[1L] == 0L,
       "deferred parent refreshed during the dispatch loop")
cops_jobs_parent_flush()
prow <- DBI::dbGetQuery(jcon,
  "SELECT progress_total FROM jobs WHERE id = ?", list(dgid))
expect_equal(as.integer(prow$progress_total[1L]), 1L,
             "chunk flush did not replay the deferred rollup")
expect(!cops_jobs_parent_is_deferred(dgid),
       "flush left the parent deferred")
# Terminal child written while deferred still seals the parent on flush.
cops_agent_update_job_state(jid_d2, "COMPLETED", "done")
cops_jobs_parent_flush()
prow <- DBI::dbGetQuery(jcon,
  "SELECT state FROM jobs WHERE id = ?", list(dgid))
expect_equal(tolower(prow$state[1L]), "completed",
             "deferred flush did not seal the terminal parent")
DBI::dbDisconnect(jcon)


# Retired helper: the synchronous 300s verify loop is gone — current
# serving/reconcile paths use cops_agent_update_jobs_refresh/reconcile.
expect(!exists("cops_agent_verify_update", mode = "function"),
       "retired synchronous verify helper is no longer defined")
svc_src <- readLines(file.path(repo, "R", "services",
                               "agent_update_service.R"), warn = FALSE)
expect(!any(grepl("cops_agent_verify_update", svc_src)),
       "zero references to the retired verify helper remain in the service")

# --- update_jobs retention ----------------------------------------------------
# Terminal rows older than the retention window purge; fresh terminal and
# OPEN rows (however old) survive — the reconcile hook never touches
# in-flight work.
rcon <- cops_registry_db(); cops_registry_init(rcon)
old_ts <- format(Sys.time() - 40 * 86400, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
new_ts <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
ins_uj <- function(job_id, state, ts) cops_registry_exec(rcon,
  "INSERT INTO update_jobs (job_id, asset_id, state, created_at, finished_at)
     VALUES (?, 'node-ret', ?, ?, ?)", list(job_id, state, ts, ts))
ins_uj("ret-old-done", "COMPLETED", old_ts)
ins_uj("ret-new-done", "COMPLETED", new_ts)
ins_uj("ret-old-open", "QUEUED", old_ts)
ins_uj("ret-old-unconf", "UNCONFIRMED", old_ts)
cops_update_jobs_retention(rcon, days = 30, batch = 10L)
gone <- function(job_id) nrow(cops_registry_query(rcon,
  "SELECT 1 FROM update_jobs WHERE job_id = ?", list(job_id))) == 0L
expect(gone("ret-old-done"), "old COMPLETED update_job not purged")
expect(gone("ret-old-unconf"), "old UNCONFIRMED update_job not purged")
expect(!gone("ret-new-done"), "fresh terminal update_job was purged")
expect(!gone("ret-old-open"), "open update_job was purged")
# Second call is throttled away — purged count is 0 without advancing time.
.cops_update_jobs_retention_last <- NULL  # reset for the direct second pass
n2 <- cops_update_jobs_retention(rcon, days = 30, batch = 10L)
expect_equal(as.integer(n2 %||% 0L), 0L,
             "retention pass purged rows it should have kept")
cops_registry_close(rcon)

cat("agent update flow tests: OK\n")
