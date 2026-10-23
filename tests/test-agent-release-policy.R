#!/usr/bin/env Rscript

# Release policy tests — the single production-channel eligibility
# authority in R/services/agent_release_policy.R and its wiring through
# cops_svc_agent_update, Update-All, and the rollout engine.  One
# channel: channel tokens normalize to production, the canary
# early-wave policy folds to automatic, and a stored legacy channel
# value is inert (eligibility never reads it).  Everything runs
# against a temp registry + fake wheel index; transports are mocked.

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
# legacy-cpu stores a canary channel/policy on purpose: the values are
# inert — eligibility never reads the channel, and the v18 migration
# folds the stored policy to automatic at init (no runtime special-case).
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
add_asset("legacy-cpu", "cpu",           "canary",      "canary")
add_asset("dev-gen",    "auto",          "development", "automatic")
add_asset("prod-head",  "cluster-head",  "production",  "manual")
add_asset("prod-gpu",   "gpu",           "production",  "pinned")
add_asset("prod-login", "cluster-login", "production",  "notify")

con <- cops_registry_db(); cops_registry_init(con)
cops_registry_exec(con,
  "INSERT INTO releases (version, channel, state, registered_at)
   VALUES ('1.2.0','production','AVAILABLE',datetime('now')),
          ('1.2.1','canary','AVAILABLE',datetime('now')),
          ('1.1.9','production','RETIRED',datetime('now'))", list())
# A legacy channel stamp survives an out-of-band write — the v18
# self-healing gate normalizes it on the next init.
cops_registry_init(con)
rel_ch <- cops_registry_query(con,
  "SELECT DISTINCT channel ch FROM releases")$ch
expect_equal(rel_ch, "production",
             "v18 self-heal normalizes legacy release channels")
cops_registry_close(con)

# ===========================================================================
# Channel + policy normalize — one channel, canary policy -> automatic
# ===========================================================================
expect_equal(cops_update_channel_normalize(" Canary "), "production",
             "legacy canary channel folds to production")
expect_equal(cops_update_channel_normalize(""), "production",
             "blank channel is production")
expect_equal(cops_update_channel_normalize("development"), "production",
             "legacy development channel folds to production")
expect_equal(COPS_UPDATE_CHANNELS, "production",
             "exactly one update channel exists")
expect(isTRUE(cops_update_channel_allows("canary", "production")),
       "channel allows is a constant-TRUE compat shim")
expect_equal(cops_update_release_channel("9.9.9"), "production",
             "release channel is always production")
expect_equal(cops_update_policy_normalize(" PINNED "), "pinned",
             "policy normalize trims/lowers")
expect_equal(cops_update_policy_normalize(""), "manual",
             "blank policy is manual")
expect_equal(cops_update_policy_normalize("canary"), "manual",
             "a stray canary token falls through to manual (no special case)")
expect(!"canary" %in% COPS_UPDATE_POLICIES,
       "canary is no longer a selectable policy")

# ===========================================================================
# Fleet plan — eligibility, reasons, rings (channel is inert)
#
# Merged semantics: "manual" (operator dispatch — single + Update-All)
# excludes only classes a dispatch cannot reach; the retired "fleet"
# token folds to it.  "rollout" (unattended sweep) keeps the policy
# exclusions — pinned/manual/notify/already_current.
# ===========================================================================
plan <- cops_update_fleet_plan("1.2.0", release_channel = "production",
                               mode = "fleet")
expect_equal(sort(plan$eligible$asset_id),
             c("dev-gen", "legacy-cpu", "prod-cpu", "prod-gpu",
               "prod-head", "prod-login"),
             "operator fleet sweep excludes no agent-bearing asset")
expect_equal(nrow(plan$excluded), 0L,
             "no policy exclusions on an operator dispatch")
expect_equal(plan$eligible$ring[plan$eligible$asset_id == "prod-cpu"],
             "ring2", "cpu lands in ring2")
expect_equal(plan$eligible$ring[plan$eligible$asset_id == "legacy-cpu"],
             "ring2", "a stored canary channel no longer buys an early ring")
expect_equal(plan$eligible$ring[plan$eligible$asset_id == "dev-gen"],
             "ring0", "unresolved/auto lands in the sacrificial ring0")
expect_equal(plan$counts$excluded, 0L, "excluded count matches")
expect(!"channel_mismatch" %in% plan$excluded$reason,
       "channel_mismatch is retired — one channel can never mismatch")

mp <- cops_update_fleet_plan("1.2.0", mode = "manual")
expect_equal(mp$eligible$ring[mp$eligible$asset_id == "prod-head"],
             "ring5", "cluster-head maps to ring5")
expect_equal(mp$eligible$ring[mp$eligible$asset_id == "prod-login"],
             "ring4", "cluster-login maps to ring4")

# Unattended rollout keeps the policy gate — the engine never updates a
# node the operator did not explicitly command.
rp <- cops_update_fleet_plan("1.2.0", mode = "rollout")
expect_equal(sort(rp$eligible$asset_id),
             c("dev-gen", "legacy-cpu", "prod-cpu"),
             "rollout sweep dispatches only automatic-policy assets")
expect_equal(sort(rp$excluded$reason),
             c("policy_manual", "policy_notify", "policy_pinned"),
             "rollout excludes manual/notify/pinned policies")

# ===========================================================================
# latest resolution — newest AVAILABLE registered release with a wheel
# ===========================================================================
rv <- cops_agent_update_resolve_version("latest")
expect(isTRUE(rv$ok) && identical(rv$version, "1.2.1") &&
       identical(rv$channel, "production"),
       "latest resolves the newest AVAILABLE production release")
rv <- cops_agent_update_resolve_version("latest", "canary")
expect(isTRUE(rv$ok) && identical(rv$version, "1.2.1"),
       "a legacy channel argument never steers resolution")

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
             "production",
             "the v18 self-heal rewrote the legacy channel on the asset")
expect_equal(cops_registry_get_asset("legacy-cpu")$update_policy,
             "automatic",
             "the v18 self-heal folded the canary policy to automatic")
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
dispatched <- 0L
.cops_dispatch_real <- cops_agent_dispatch_update
cops_agent_dispatch_update <- function(...) {
  dispatched <<- dispatched + 1L
  list(ok = TRUE, request_id = "rid-roll")
}
cops_agent_rollout_tick("1.1.9", "production")
expect_equal(dispatched, 0L, "RETIRED release never reaches the rollout engine")
cops_agent_dispatch_update <- .cops_dispatch_real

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
expect_equal(length(calls), 6L,
             "update_all dispatches every agent-bearing asset")
expect_equal(sort(calls),
             c("dev-gen", "legacy-cpu", "prod-cpu", "prod-gpu",
               "prod-head", "prod-login"),
             "update_all dispatches the full eligible set — no policy skips")
expect_equal(res$result$skipped, 0L,
             "skipped count comes from the plan — nothing excluded")

cops_registry_close(con)
cat("agent release policy tests: OK\n")
