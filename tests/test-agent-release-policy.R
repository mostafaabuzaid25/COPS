#!/usr/bin/env Rscript

# Release policy tests — the single production-channel eligibility
# authority in R/services/agent_release_policy.R and its wiring through
# cops_svc_agent_update, Update-All, and the rollout engine.  One
# channel: every channel token normalizes to production.  A stored
# foreign channel token is an operator pin — it never blocks an
# explicit single-asset dispatch, but the fleet sweep skips it as
# channel_mismatch.
# Everything runs against a temp registry + fake wheel index;
# transports are mocked.

repo <- getwd()
tmp <- tempfile("cops-release-policy-test-")
dir.create(tmp, recursive = TRUE)

repo_dir <- file.path(tmp, "agent-repo", "pypi", "packages")
dir.create(repo_dir, recursive = TRUE)
for (v in c("1.1.9", "1.2.0", "1.2.1", "1.2.2")) {
  file.create(file.path(
    repo_dir, sprintf("cops_agent-%s-py3-none-any.whl", v)))
}
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_AGENT_REPO_DIR = file.path(tmp, "agent-repo"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_BASE = repo)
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

iso <- function(secs_ago = 0) {
  format(Sys.time() - secs_ago, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

# --- Mock transport ----------------------------------------------------------
mock <- new.env()
mock_reset <- function() {
  mock$gets <- list(); mock$posts <- list()
  mock$get_calls <- character(0); mock$post_calls <- character(0)
}
mock_reset()
match_rule <- function(rules, url) {
  for (r in rules) if (grepl(r$pat, url, fixed = TRUE)) return(r$res)
  NULL
}
cops_curl_get_json <- function(url, token = "", timeout = 30L, ca = NULL,
                               cert = NULL, key = NULL, resolve = NULL) {
  mock$get_calls <- c(mock$get_calls, url)
  res <- match_rule(mock$gets, url)
  if (is.null(res)) return(list(ok = FALSE, output = "curl: (7) refused"))
  res
}
cops_curl_post_json <- function(url, token, body, raw = FALSE, ca = NULL,
                                cert = NULL, key = NULL, resolve = NULL) {
  mock$post_calls <- c(mock$post_calls, url)
  res <- match_rule(mock$posts, url)
  if (is.null(res)) return(list(ok = FALSE, output = "curl: (7) refused"))
  res
}
rule <- function(pat, res) list(pat = pat, res = res)
api_ok <- function(data) list(ok = TRUE, output = data)
api_err <- function(msg) list(ok = FALSE,
                              output = list(error = list(message = msg)))

# --- Fleet fixture ------------------------------------------------------------
# legacy-cpu + dev-gen store foreign channel tokens on purpose: the pin
# never blocks an explicit single-asset dispatch and nothing rewrites
# it, but the fleet sweep skips them as channel_mismatch.
add_asset <- function(asset_id, profile, channel, policy) {
  cops_registry_upsert_asset(list(
    asset_id = asset_id, inventory_name = asset_id,
    os_hostname = asset_id, profile = profile,
    agent_id = paste0("agent-", asset_id),
    certificate_serial = "0A1B",
    installed_version = "1.0.0", status = "healthy",
    update_channel = channel, update_policy = policy,
    last_seen = iso(),
    routes_json = sprintf('{"agent":["10.0.0.%d"]}',
                          match(asset_id, c("prod-cpu", "legacy-cpu",
                                            "dev-gen", "prod-head",
                                            "prod-gpu", "prod-login")))))
}
add_asset("prod-cpu",   "cpu",           "production",  "automatic")
add_asset("legacy-cpu", "cpu",           "development", "automatic")
add_asset("dev-gen",    "auto",          "development", "automatic")
add_asset("prod-head",  "cluster-head",  "production",  "manual")
add_asset("prod-gpu",   "gpu",           "production",  "pinned")
add_asset("prod-login", "cluster-login", "production",  "notify")

con <- cops_registry_db(); cops_registry_init(con)
cops_registry_exec(con,
  "INSERT INTO releases (version, channel, state, registered_at)
   VALUES ('1.2.0','production','AVAILABLE',datetime('now')),
          ('1.2.1','production','AVAILABLE',datetime('now')),
          ('1.1.9','production','RETIRED',datetime('now')),
          ('1.2.3','production','AVAILABLE',datetime('now'))", list())
cops_registry_close(con)

# ===========================================================================
# Channel + policy normalize — one channel, unknown policy -> manual
# ===========================================================================
expect_equal(cops_update_channel_normalize("anything"), "production",
             "any channel token folds to production")
expect_equal(cops_update_channel_normalize(""), "production",
             "blank channel is production")
expect_equal(COPS_UPDATE_CHANNELS, "production",
             "exactly one update channel exists")
expect(isTRUE(cops_update_channel_allows("x", "y")),
       "channel allows is a constant-TRUE compat shim")
expect_equal(cops_update_release_channel("9.9.9"), "production",
             "release channel is always production")
expect_equal(cops_update_policy_normalize(" PINNED "), "manual",
             "stored policy is inert — always manual")
expect_equal(cops_update_policy_normalize(""), "manual",
             "blank policy is manual")
expect_equal(cops_update_policy_normalize("legacy-x"), "manual",
             "any stored token resolves to manual")

# ===========================================================================
# Fleet plan — eligibility, reasons (policy is inert; channel pins gate
# the sweep)
#
# One semantics: operator dispatch (single + Update-All) excludes only
# classes a dispatch cannot reach plus stored-channel pins that differ
# from the release channel.  The retired "fleet"/"rollout" mode tokens
# fold to the same verdict.
# ===========================================================================
plan <- cops_update_fleet_plan("1.2.0", release_channel = "production",
                               mode = "fleet")
expect_equal(sort(plan$eligible$asset_id),
             c("prod-cpu", "prod-gpu", "prod-head", "prod-login"),
             "fleet sweep keeps every channel-matched agent-bearing asset")
expect_equal(sort(plan$excluded$asset_id), c("dev-gen", "legacy-cpu"),
             "assets pinned to a foreign channel are excluded")
expect_equal(unique(plan$excluded$reason), "channel_mismatch",
             "the skip reason names the channel pin")
expect(!"ring" %in% names(plan$eligible),
       "fleet plan rows carry no rollout ring")
expect_equal(plan$counts$excluded, 2L, "excluded count matches")
expect_equal(plan$counts$skipped_channel_mismatch, 2L,
             "channel mismatches are counted and reported")
expect_equal(as.integer(plan$counts$by_reason$channel_mismatch), 2L,
             "by_reason reports channel_mismatch explicitly")

mp <- cops_update_fleet_plan("1.2.0", mode = "manual")
expect_equal(sort(mp$eligible$asset_id), sort(plan$eligible$asset_id),
             "manual mode matches the fleet sweep eligibility")

# The retired "rollout" token folds to the same operator verdict — no
# unattended dispatch exists; updates are always manual.
rp <- cops_update_fleet_plan("1.2.0", mode = "rollout")
expect_equal(sort(rp$eligible$asset_id), sort(plan$eligible$asset_id),
             "the retired rollout token folds to the manual verdict")
expect_equal(nrow(rp$excluded), 2L,
             "channel pins still gate the folded rollout verdict")

# Unset/blank stored channel follows the release channel.
cops_registry_upsert_asset(list(
  asset_id = "chan-follow", inventory_name = "chan-follow",
  agent_id = "agent-follow", certificate_serial = "0A1B",
  installed_version = "1.0.0", status = "healthy",
  update_channel = "", last_seen = iso(),
  routes_json = '{"agent":["10.0.0.99"]}'))
fp <- cops_update_fleet_plan("1.2.0")
expect("chan-follow" %in% fp$eligible$asset_id,
       "a blank stored channel follows the release channel")
expect_equal(as.integer(fp$counts$skipped_channel_mismatch), 2L,
             "followers do not add to the mismatch count")

# ===========================================================================
# latest resolution — newest AVAILABLE registered release with a wheel
# ===========================================================================
rv <- cops_agent_update_resolve_version("latest")
expect(isTRUE(rv$ok) && identical(rv$version, "1.2.1") &&
       identical(rv$channel, "production"),
       "latest resolves the newest AVAILABLE production release")
rv <- cops_agent_update_resolve_version("latest", "legacy-x")
expect(isTRUE(rv$ok) && identical(rv$version, "1.2.1"),
       "a channel argument never steers resolution")

# ===========================================================================
# Single-asset service gate
# ===========================================================================
mock_reset()
mock$gets <- list(
  rule("/api/version", api_ok(list(version = "1.0.0",
                                   api_version = "v1"))),
  rule("/api/job-status", api_err("unknown request_id")))
mock$posts <- list(
  rule("/api/update-agent",
       api_ok(list(ok = TRUE, data = list(accepted = TRUE,
                                          request_id = "rid-x")))))

r <- cops_svc_agent_update("legacy-cpu", desired_version = "1.2.1",
                           actor = "tester")
expect(isTRUE(r$ok), "stored legacy channel never blocks a dispatch")
con <- cops_registry_db(); cops_registry_init(con)
j <- cops_registry_query(con,
  "SELECT channel FROM update_jobs WHERE job_id = ?",
  list(r$data$job_id))
expect_equal(j$channel[1], "production",
             "job records the production channel")
expect_equal(cops_registry_get_asset("legacy-cpu")$update_channel,
             "development",
             "the stored channel column is inert — dispatch never rewrites it")
r <- cops_svc_agent_update("prod-gpu", desired_version = "1.2.0",
                           actor = "tester")
expect(isTRUE(r$ok),
       "an explicit operator dispatch reaches even a pinned asset")
n <- cops_registry_query(con,
  "SELECT COUNT(*) AS n FROM update_jobs WHERE asset_id='prod-gpu'")$n[1]
expect_equal(as.integer(n), 1L,
             "operator dispatch creates the pinned asset's update job")

# ===========================================================================
# Rollout targets + engine gate — one production target
# ===========================================================================
targets <- cops_agent_rollout_targets()
expect_equal(nrow(targets), 1L, "one rollout target — the production row")
expect_equal(targets$version[1L], "1.2.1",
             "production rollout target is the newest AVAILABLE release")
expect(!exists("cops_agent_rollout_tick"),
       "no unattended dispatch function — updates are operator-driven")

# ===========================================================================
# update_all job handler — one eligibility authority, by_reason reporting
# ===========================================================================
calls <- character(0)
.cops_svc_update_real <- cops_svc_agent_update
cops_svc_agent_update <- function(asset_id, ...) {
  calls <<- c(calls, asset_id)
  list(ok = TRUE, data = list(job_id = sprintf("job-%s", asset_id)))
}
jc <- list(
  type = "agent.update_all",
  parameters = list(version = "1.2.0"),
  actor = "tester", job_id = "job-updall-1", checkpoint = NULL,
  progress = function(...) invisible(NULL),
  checkpoint_save = function(...) invisible(NULL),
  set_stage = function(...) invisible(NULL),
  emit = function(...) invisible(NULL),
  cancelled = function() FALSE)
res <- cops_job_run_agent_update_all(jc)
cops_svc_agent_update <- .cops_svc_update_real
expect_equal(length(calls), 5L,
             "update_all dispatches every eligible agent-bearing asset")
expect_equal(sort(calls),
             c("chan-follow", "prod-cpu", "prod-gpu",
               "prod-head", "prod-login"),
             "update_all dispatches the eligible set — channel pins skip")
expect_equal(res$result$skipped, 2L,
             "skipped count comes from the plan — channel pins excluded")

# ===========================================================================
# Rollout pause gate — durable flag halts FUTURE dispatch only; in-flight
# update jobs are never recalled.
# ===========================================================================
expect(!isTRUE(cops_agent_rollout_paused()$paused),
       "rollout starts unpaused")
pr <- cops_svc_agent_rollout_pause(TRUE, actor = "tester")
expect(isTRUE(pr$ok) && isTRUE(pr$data$paused),
       "pause service engages the durable flag")
pst <- cops_agent_rollout_paused()
expect(isTRUE(pst$paused) && identical(pst$paused_by, "tester"),
       "paused state reads back actor + flag")
expect(file.exists(cops_agent_rollout_pause_path()),
       "pause flag file persists beside the agent registry")

# In-flight jobs are untouched — pause never recalls dispatched work.
con <- cops_registry_db(); cops_registry_init(con)
open_jobs <- cops_registry_query(con,
  "SELECT job_id, state FROM update_jobs WHERE state = 'DISPATCHED'")
n_before <- cops_registry_query(con,
  "SELECT COUNT(*) AS n FROM update_jobs")$n[1]

# A paused single dispatch returns the structured paused result and
# creates NO update_jobs row.
r <- cops_svc_agent_update("prod-cpu", desired_version = "1.2.1",
                           actor = "tester")
expect(isTRUE(r$ok) && isTRUE(r$paused) &&
       identical(as.integer(r$dispatched), 0L),
       "paused dispatch reports paused + dispatched=0")
expect(is.null(r$data$job_id), "paused dispatch creates no job")
n_after <- cops_registry_query(con,
  "SELECT COUNT(*) AS n FROM update_jobs")$n[1]
expect_equal(as.integer(n_after), as.integer(n_before),
             "paused dispatch writes no update_jobs row")

# A paused Update-All never submits the sweep parent.
r <- cops_svc_agent_update_all("1.2.1", actor = "tester")
expect(isTRUE(r$ok) && isTRUE(r$paused) &&
       identical(r$data$state, "PAUSED"),
       "paused fleet submit reports PAUSED without a parent job")

# An engine-claimed update_all job under a paused rollout dispatches
# nothing and fails closed (no 'waiting' parent with zero children).
res2 <- cops_job_run_agent_update_all(jc)
expect(identical(res2$state, "failed") &&
       identical(res2$error_code, "ROLLOUT_PAUSED"),
       "paused sweep fails closed instead of waiting forever")
expect_equal(as.integer(res2$result$paused), 5L,
             "every eligible asset is counted paused, none dispatched")
expect_equal(as.integer(res2$result$dispatched), 0L,
             "paused sweep dispatches zero jobs")

# In-flight jobs still read DISPATCHED — unchanged by the pause.
still_open <- cops_registry_query(con,
  "SELECT job_id, state FROM update_jobs WHERE state = 'DISPATCHED'")
expect(nrow(still_open) >= nrow(open_jobs),
       "in-flight update jobs survive the pause untouched")

# Resume clears the flag and re-enables dispatch.
rr <- cops_svc_agent_rollout_pause(FALSE, actor = "tester")
expect(isTRUE(rr$ok) && !isTRUE(rr$data$paused),
       "resume service clears the flag")
expect(!isTRUE(cops_agent_rollout_paused()$paused),
       "paused state reads clear after resume")
r <- cops_svc_agent_update("prod-cpu", desired_version = "1.2.1",
                           actor = "tester")
expect(isTRUE(r$ok) && !isTRUE(r$paused %||% FALSE),
       "dispatch works again after resume")

# Pause/resume wrote audit entries.
audit_lines <- readLines(Sys.getenv("COPS_AUDIT_LOG"), warn = FALSE)
expect(any(grepl("agent_rollout_pause", audit_lines, fixed = TRUE)),
       "pause writes an audit entry")
expect(any(grepl("agent_rollout_resume", audit_lines, fixed = TRUE)),
       "resume writes an audit entry")

cops_registry_close(con)
cat("agent release policy tests: OK\n")
