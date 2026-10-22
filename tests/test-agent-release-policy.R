#!/usr/bin/env Rscript

# Release policy tests — the single channel/ring/eligibility authority in
# R/services/agent_release_policy.R and its wiring through
# cops_svc_agent_update, Update-All, and the rollout engine.  Everything
# runs against a temp registry + fake wheel index; transports are mocked.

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
           COPS_BASE = repo)
writeLines('agent_update_all: "0"', file.path(tmp, "site.yml"))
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
                          match(asset_id, c("prod-cpu", "canary-cpu",
                                            "dev-gen", "prod-head",
                                            "prod-gpu", "prod-login")))))
}
add_asset("prod-cpu",   "cpu",           "production",  "automatic")
add_asset("canary-cpu", "cpu",           "canary",      "canary")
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
cops_registry_close(con)

# ===========================================================================
# Channel normalize + audience matrix
# ===========================================================================
expect_equal(cops_update_channel_normalize(" Canary "), "canary",
             "channel normalize trims/lowers")
expect_equal(cops_update_channel_normalize(""), "production",
             "blank channel is production")
expect_equal(cops_update_channel_normalize("bogus"), "production",
             "unknown channel is production")
expect_equal(cops_update_policy_normalize(" PINNED "), "pinned",
             "policy normalize trims/lowers")
expect_equal(cops_update_policy_normalize(""), "manual",
             "blank policy is manual")
mat <- expand.grid(
  rel = COPS_UPDATE_CHANNELS, ast = COPS_UPDATE_CHANNELS,
  stringsAsFactors = FALSE)
allowed <- c("production|production", "production|canary",
             "production|development", "canary|canary",
             "canary|development", "development|development")
for (i in seq_len(nrow(mat))) {
  key <- paste(mat$rel[i], mat$ast[i], sep = "|")
  expect(identical(cops_update_channel_allows(mat$rel[i], mat$ast[i]),
                   key %in% allowed),
         sprintf("audience lattice %s", key))
}

# ===========================================================================
# Fleet plan — eligibility, reasons, rings, override
# ===========================================================================
plan <- cops_update_fleet_plan("1.2.0", release_channel = "production",
                               mode = "fleet")
expect_equal(sort(plan$eligible$asset_id),
             c("canary-cpu", "dev-gen", "prod-cpu"),
             "production release reaches all channels")
expect_equal(sort(plan$excluded$reason),
             c("policy_manual", "policy_notify", "policy_pinned"),
             "manual/notify/pinned excluded from a fleet sweep")
expect_equal(plan$eligible$ring[plan$eligible$asset_id == "prod-cpu"],
             "ring2", "prod cpu lands in ring2")
expect_equal(plan$eligible$ring[plan$eligible$asset_id == "canary-cpu"],
             "ring1", "canary-channel server lands in ring1")
expect_equal(plan$eligible$ring[plan$eligible$asset_id == "dev-gen"],
             "ring0", "unresolved/auto lands in the sacrificial ring0")
expect_equal(plan$counts$excluded, 3L, "excluded count matches")

plan <- cops_update_fleet_plan("1.2.1", release_channel = "canary",
                               mode = "fleet")
expect("prod-cpu" %in% plan$excluded$asset_id &&
       plan$excluded$reason[plan$excluded$asset_id == "prod-cpu"] ==
         "channel_mismatch",
       "canary release cannot reach a production asset")
plan <- cops_update_fleet_plan("1.2.1", release_channel = "canary",
                               mode = "fleet", override_channel = TRUE)
expect("prod-cpu" %in% plan$eligible$asset_id,
       "override_channel admits a mismatched production asset")
plan <- cops_update_fleet_plan("1.2.2", release_channel = "development",
                               mode = "fleet")
expect_equal(as.character(plan$eligible$asset_id), "dev-gen",
             "development release reaches only development assets")
expect_equal(cops_update_release_channel("1.2.2"), "development",
             "unregistered wheel reports the development channel")

mp <- cops_update_fleet_plan("1.2.0", release_channel = "production",
                             mode = "manual")
expect_equal(mp$eligible$ring[mp$eligible$asset_id == "prod-head"],
             "ring5", "cluster-head maps to ring5")
expect_equal(mp$eligible$ring[mp$eligible$asset_id == "prod-login"],
             "ring4", "cluster-login maps to ring4")

# ===========================================================================
# latest-per-channel resolution
# ===========================================================================
rv <- cops_agent_update_resolve_version("latest", "production")
expect(isTRUE(rv$ok) && identical(rv$version, "1.2.0") &&
       identical(rv$channel, "production"),
       "latest@production resolves the newest AVAILABLE production release")
rv <- cops_agent_update_resolve_version("latest", "canary")
expect(isTRUE(rv$ok) && identical(rv$version, "1.2.1"),
       "latest@canary resolves the canary release")
rv <- cops_agent_update_resolve_version("latest", "development")
expect(isTRUE(rv$ok) && identical(rv$version, "1.2.2") &&
       identical(rv$channel, "development"),
       "latest@development falls back to the newest wheel overall")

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

r <- cops_svc_agent_update("prod-cpu", desired_version = "1.2.1",
                           actor = "tester")
expect(!isTRUE(r$ok) && identical(r$data$error_code, "CHANNEL_MISMATCH"),
       "canary release refused on a production asset")
con <- cops_registry_db(); cops_registry_init(con)
n <- cops_registry_query(con,
  "SELECT COUNT(*) AS n FROM update_jobs WHERE asset_id='prod-cpu'")$n[1]
expect_equal(as.integer(n), 0L, "refused dispatch creates no update job")

r <- cops_svc_agent_update("prod-cpu", desired_version = "1.2.1",
                           actor = "tester", override_channel = TRUE)
expect(isTRUE(r$ok), "explicit override dispatches the canary release")
j <- cops_registry_query(con,
  "SELECT channel, channel_override FROM update_jobs WHERE job_id = ?",
  list(r$data$job_id))
expect_equal(j$channel[1], "canary",
             "job records the release channel, not the request channel")
expect_equal(as.integer(j$channel_override[1]), 1L,
             "channel_override persisted on the job row")
expect_equal(cops_registry_get_asset("prod-cpu")$update_channel,
             "production",
             "a dispatch never rewrites the operator-owned update_channel")
aud <- paste(readLines(Sys.getenv("COPS_AUDIT_LOG"), warn = FALSE),
             collapse = "\n")
expect(grepl("agent.update.channel_override", aud, fixed = TRUE),
       "channel override is audited")
expect(grepl('"result":"dispatched"', aud, fixed = TRUE) ||
       grepl("dispatched", aud, fixed = TRUE),
       "audit entry records the outcome")

r <- cops_svc_agent_update("prod-gpu", desired_version = "1.2.0",
                           actor = "tester")
expect(!isTRUE(r$ok) && identical(r$data$error_code, "POLICY_PINNED"),
       "pinned asset refuses update in manual mode")
n <- cops_registry_query(con,
  "SELECT COUNT(*) AS n FROM update_jobs WHERE asset_id='prod-gpu'")$n[1]
expect_equal(as.integer(n), 0L, "pinned refusal creates no update job")

# ===========================================================================
# Rollout targets + engine gate
# ===========================================================================
targets <- cops_agent_rollout_targets()
expect_equal(nrow(targets), 2L, "one rollout target per registered channel")
expect_equal(targets$version[targets$channel == "production"], "1.2.0",
             "production rollout target is the newest AVAILABLE release")
expect_equal(targets$version[targets$channel == "canary"], "1.2.1",
             "canary rollout target is the canary release")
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
  parameters = list(version = "1.2.0", channel = "production"),
  actor = "tester", job_id = "job-updall-1", checkpoint = NULL,
  progress = function(...) invisible(NULL),
  checkpoint_save = function(...) invisible(NULL),
  set_stage = function(...) invisible(NULL),
  emit = function(...) invisible(NULL),
  cancelled = function() FALSE)
res <- cops_job_run_agent_update_all(jc)
cops_svc_agent_update <- .cops_svc_update_real
expect_equal(length(calls), 3L,
             "update_all dispatches exactly the eligible assets")
expect_equal(sort(calls), c("canary-cpu", "dev-gen", "prod-cpu"),
             "update_all dispatches the planned eligible set")
expect_equal(res$result$skipped, 3L, "skipped count comes from the plan")
expect_equal(res$result$by_reason$policy_manual, 1L)
expect_equal(res$result$by_reason$policy_pinned, 1L)
expect_equal(res$result$by_reason$policy_notify, 1L)

cops_registry_close(con)
cat("agent release policy tests: OK\n")
