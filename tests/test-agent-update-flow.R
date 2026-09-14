#!/usr/bin/env Rscript

# Agent update flow tests — multi-candidate dispatch routing, the manual
# SSH fallback path, and job reconciliation.  All transports are mocked:
# no HTTP, SSH, dnf, or privd call ever leaves the process.

repo <- getwd()
tmp <- tempfile("cops-agent-update-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_BASE = repo)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "auth_permissions.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "identity_resolver.R"))
source(file.path(repo, "R", "identity", "identity_correlation.R"))
source(file.path(repo, "R", "identity", "identity_discovery.R"))
source(file.path(repo, "R", "agent_store.R"))
source(file.path(repo, "R", "services", "agent_update_service.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

# Seed an asset whose first route candidate is a name the agent cert does
# not cover — the dispatch must fall through to a SAN'd name.
cops_registry_upsert_asset(list(
  asset_id = "node-upd1", inventory_name = "upd-short",
  os_hostname = "upd-node", fqdn = "upd-node.priv.example.edu",
  ssh_host = "upd-ssh", agent_id = "agent-upd1",
  certificate_serial = "0A1B", status = "healthy"))
asset <- cops_registry_get_asset("node-upd1")

# --- Route candidates ---------------------------------------------------------
cands <- cops_agent_route_candidates(asset)
expect_equal(cands[1], "upd-node.priv.example.edu",
             "fqdn leads the route candidates")
expect("upd-ssh" %in% cands && "upd-node" %in% cands &&
         "upd-short" %in% cands,
       "all registered names are candidates")
expect_equal(length(cands), length(unique(cands)),
             "candidates are deduplicated")

urls <- cops_agent_url_candidates(asset, "/api/update-agent",
                                  port = cops_updater_port())
expect(all(grepl("^https://", urls)),
       "enrolled (cert) asset gets https candidate URLs")
expect(grepl(":3837/api/update-agent$", urls[1]),
       "candidate URL carries updater port + path")
# Update dispatch targets only the updater :3837 candidates — an RPM-era
# node without cops-updater must NOT be handed to the retired privd/dnf
# path; dispatch failure routes it to the install.sh --migrate fallback.
expect(!any(grepl(":3835/api/v1/agent/actions", urls)),
       "no privd-era :3835 action endpoint survives in update dispatch")

# --- Multi-candidate dispatch --------------------------------------------------
env <- new.env()
env$tried <- character(0)
env$fail_first <- TRUE
cops_curl_post_json <- function(url, token, body, raw = FALSE, ca = NULL,
                                cert = NULL, key = NULL) {
  env$tried <- c(env$tried, url)
  if (env$fail_first && length(env$tried) == 1L) {
    # Transport failure on the first candidate (e.g. curl status 51).
    return(list(ok = FALSE, output = "curl: (51) SSL certificate verify failed"))
  }
  list(ok = TRUE,
       output = list(ok = TRUE,
                     data = list(accepted = TRUE, request_id = "rid-9")))
}
d <- cops_agent_dispatch_update(asset, "upd-job-1", "latest", "production")
expect(isTRUE(d$ok), "dispatch falls through to a working candidate")
expect(length(env$tried) >= 2, "dispatch retried after transport failure")
expect_equal(d$request_id, "rid-9", "agent request_id is returned")

env$fail_first <- FALSE
env$fail_all <- TRUE
cops_curl_post_json <- function(url, token, body, raw = FALSE, ca = NULL,
                                cert = NULL, key = NULL) {
  env$tried <- c(env$tried, url)
  if (isTRUE(env$fail_all)) {
    return(list(ok = FALSE, output = "curl: (7) connection refused"))
  }
  list(ok = TRUE, output = list(ok = TRUE,
                                data = list(accepted = TRUE)))
}
env$tried <- character(0)
d <- cops_agent_dispatch_update(asset, "upd-job-2", "latest", "production")
expect(!isTRUE(d$ok), "all-dead candidates fail the dispatch")
expect_equal(length(env$tried), length(urls),
             "every candidate was attempted before failing")
expect(grepl("curl", d$message), "the real transport error is reported")

# --- svc update: dispatch failure -> FAILED by default, manual only ------
# under the explicit COPS_AGENT_UPDATE_SSH_FALLBACK=1 gate.
env$manual_started <- FALSE
cops_agent_update_manual_start <- function(asset, job_id, desired_version) {
  env$manual_started <- list(asset_id = asset$asset_id, job_id = job_id,
                             desired_version = desired_version)
  TRUE
}
cops_is_permitted <- function(actor, perm, roles = NULL) TRUE

# Default (flag unset): a failed API dispatch settles FAILED with the
# diagnostic — the SSH installer must never run silently.  cops_site()
# caches into .GlobalEnv$COPS_SITE at source time, so each flag flip must
# drop the cache to be seen.
Sys.unsetenv("COPS_AGENT_UPDATE_SSH_FALLBACK")
if (exists("COPS_SITE", envir = .GlobalEnv))
  rm("COPS_SITE", envir = .GlobalEnv)
env$manual_started <- NULL
r <- cops_svc_agent_update("node-upd1", actor = "tester")
expect(!isTRUE(r$ok), "dispatch failure with fallback off is an error")
expect(is.null(env$manual_started),
       "no SSH installer runs when the fallback gate is off")
expect(grepl("SSH fallback disabled", r$error$message, fixed = TRUE),
       "the failure says SSH fallback is disabled and why")
con <- cops_registry_db(); cops_registry_init(con)
job <- cops_registry_query(con,
  "SELECT state, detail FROM update_jobs WHERE asset_id = 'node-upd1'
   ORDER BY created_at DESC LIMIT 1", list())
expect_equal(job$state[1], "FAILED",
             "the update job settles FAILED, not stuck or fake-success")
cops_registry_close(con)

# Explicit operator gate: COPS_AGENT_UPDATE_SSH_FALLBACK=1 re-enables the
# manual installer path for this dispatch.
Sys.setenv(COPS_AGENT_UPDATE_SSH_FALLBACK = "1")
if (exists("COPS_SITE", envir = .GlobalEnv))
  rm("COPS_SITE", envir = .GlobalEnv)
r <- cops_svc_agent_update("node-upd1", actor = "tester")
expect(isTRUE(r$ok), "update returns ok while manual fallback runs")
expect_equal(r$data$path, "manual", "fallback path is reported")
expect(isTRUE(env$manual_started$asset_id == "node-upd1"),
       "manual fallback was launched for the asset")
con <- cops_registry_db(); cops_registry_init(con)
job <- cops_registry_query(con,
  "SELECT state, detail FROM update_jobs WHERE job_id = ?",
  list(r$data$job_id))
cops_registry_close(con)
expect_equal(job$state[1], "DISPATCHED",
             "manual fallback job stays open until the worker finishes")
expect(grepl("manual", job$detail[1]), "job detail names the manual path")

# Identical in-flight update -> idempotent return of the existing job, not
# a duplicate and not a failure.
cops_agent_update_manual_start <- function(...) FALSE
r2 <- cops_svc_agent_update("node-upd1", actor = "tester")
expect(isTRUE(r2$ok) && isTRUE(r2$duplicate),
       "duplicate active request returns the existing job")
expect_equal(r2$data$job_id, r$data$job_id,
             "idempotent return carries the in-flight job id")

# A DIFFERENT desired version is a new operation — dispatch failure with no
# manual launch = failure.
r3 <- cops_svc_agent_update("node-upd1", desired_version = "9.9.9",
                            actor = "tester")
expect(!isTRUE(r3$ok), "no dispatch + no manual launch = failure")
expect(grepl("connection refused", r3$error$message),
       "failure carries the api dispatch error")

# --- Manual worker -------------------------------------------------------------
cops_agent_latest_published_version <- function() "1.1.0"
menv <- new.env()
menv$hosts <- character(0)
cops_agent_ssh_run <- function(host, remote) {
  menv$hosts <- c(menv$hosts, host)
  if (length(menv$hosts) == 1L) {
    return(structure("ssh: connect to host x port 22: refused",
                     status = 255L))
  }
  "[cops-install] done: cops-agent 1.1.0 agent=active"
}
cops_agent_get_first <- function(asset, path, timeout = 8L, query = "",
                                 port = NULL) {
  if (grepl("version", path)) {
    return(list(ok = TRUE, output = list(version = "1.1.0")))
  }
  list(ok = TRUE, output = list(status = "ok"))
}
m <- cops_agent_update_manual(asset, "upd-job-3",
                              desired_version = "1.1.0", verify_wait_s = 5L)
expect(isTRUE(m$ok), "manual update succeeds after a failed first host")
expect(grepl("1.1.0", m$message), "manual success reports the version")
expect(length(menv$hosts) >= 2, "manual update tried the next host")

# Healthy answer carrying the OLD version is not success — the agent
# answering mid-migrate still reports the pre-update build; the verify
# loop must keep waiting rather than crediting the job.
cops_agent_get_first <- function(asset, path, timeout = 8L, query = "",
                                 port = NULL) {
  if (grepl("version", path)) {
    return(list(ok = TRUE, output = list(version = "1.0.9")))
  }
  list(ok = TRUE, output = list(status = "ok"))
}
m <- cops_agent_update_manual(asset, "upd-job-3b",
                              desired_version = "1.1.0", verify_wait_s = 1L)
expect(!isTRUE(m$ok), "stale version answer is not a successful update")

# All hosts dead -> real error, never silent success.
cops_agent_ssh_run <- function(host, remote) {
  structure("ssh: connect timed out", status = 255L)
}
m <- cops_agent_update_manual(asset, "upd-job-4", verify_wait_s = 5L)
expect(!isTRUE(m$ok), "all-dead hosts fail the manual update")
expect(grepl("timed out|refused", m$message),
       "manual failure carries the ssh error")

# Install ok but agent never verifies -> failure, not success.
cops_agent_ssh_run <- function(host, remote) "[cops-install] done"
cops_agent_get_first <- function(...) list(ok = FALSE, output = "timeout")
m <- cops_agent_update_manual(asset, "upd-job-5", verify_wait_s = 1L)
expect(!isTRUE(m$ok), "unverified install is not success")
expect(grepl("did not answer verify", m$message),
       "unverified install says why it failed")

# --- Reconcile -----------------------------------------------------------------
con <- cops_registry_db(); cops_registry_init(con)
done <- cops_agent_update_jobs_reconcile()
cops_registry_close(con)
expect(is.numeric(done) || is.integer(done),
       "reconcile returns the swept asset count")

# Heartbeat-verified success: updater and the agent API are both dark, but a
# post-dispatch beat already carries the desired version -> SUCCESS.
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_exec(con,
  "INSERT INTO update_jobs (job_id, asset_id, requested_by,
    desired_version, channel, state, detail, created_at, dispatched_at)
   VALUES ('upd-hb-ok','node-upd1','t','1.1.0-0.dev9','production',
           'DISPATCHED','rid', datetime('now','-400 seconds'),
           datetime('now','-400 seconds'))", list())
cops_registry_upsert_asset(list(
  asset_id = "node-upd1", installed_version = "1.1.0-0.dev9",
  last_seen = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")),
  con)
cops_agent_get_first <- function(asset, path, timeout = 8L, query = "",
                                 port = NULL) {
  list(ok = FALSE, output = "curl: (7) connection refused")
}
cops_agent_update_jobs_refresh(
  cops_registry_get_asset("node-upd1", con), con = con)
j <- cops_registry_query(con,
  "SELECT state, detail FROM update_jobs WHERE job_id='upd-hb-ok'", list())
expect_equal(j$state[1], "SUCCESS",
             "post-dispatch heartbeat with desired version settles SUCCESS")
expect(grepl("heartbeat verified", j$detail[1]),
       "success detail names the heartbeat evidence")

# Wait-for-heartbeat: still beating the OLD version but the process
# restarted after dispatch (uptime < job age) -> update ran its course
# without taking -> manual fallback, not a silent timeout.
cops_registry_exec(con,
  "INSERT INTO update_jobs (job_id, asset_id, requested_by,
    desired_version, channel, state, detail, created_at, dispatched_at)
   VALUES ('upd-hb-old','node-upd1','t','1.1.0-0.dev9','production',
           'DISPATCHED','rid', datetime('now','-400 seconds'),
           datetime('now','-400 seconds'))", list())
cops_registry_upsert_asset(list(
  asset_id = "node-upd1", installed_version = "1.1.0-0.dev8",
  agent_uptime_s = "120",
  last_seen = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")),
  con)
env$manual_started <- NULL
cops_agent_update_manual_start <- function(asset, job_id, desired_version) {
  env$manual_started <- job_id; TRUE
}
cops_agent_update_jobs_refresh(
  cops_registry_get_asset("node-upd1", con), con = con)
j <- cops_registry_query(con,
  "SELECT state, channel FROM update_jobs WHERE job_id='upd-hb-old'",
  list())
expect_equal(env$manual_started, "upd-hb-old",
             "restarted agent still on old version triggers manual fallback")
expect_equal(j$channel[1], "manual",
             "job channel flipped to manual")

# Agent fully dark since dispatch (mid remove+install or dead): stays open
# until the beat gap exceeds the offline threshold — never an early FAILED.
cops_registry_exec(con,
  "INSERT INTO update_jobs (job_id, asset_id, requested_by,
    desired_version, channel, state, detail, created_at, dispatched_at)
   VALUES ('upd-hb-dark','node-upd1','t','1.1.0-0.dev9','production',
           'DISPATCHED','rid', datetime('now','-400 seconds'),
           datetime('now','-400 seconds'))", list())
cops_registry_upsert_asset(list(
  asset_id = "node-upd1",
  last_seen = format(Sys.time() - 3600, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")),
  con)
env$manual_started <- NULL
cops_agent_update_jobs_refresh(
  cops_registry_get_asset("node-upd1", con), con = con)
j <- cops_registry_query(con,
  "SELECT state FROM update_jobs WHERE job_id='upd-hb-dark'", list())
expect_equal(j$state[1], "DISPATCHED",
             "dark agent inside the offline window keeps the job open")
expect(is.null(env$manual_started),
       "no manual fallback while the agent may still be mid-transaction")
cops_registry_close(con)

# --- Packaging invariants ------------------------------------------------------
# The pip era: unit templates live in agent/cops_agent/units.py (single
# source, written by `cops-agent setup`/`cops-agent units`).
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
expect(grepl('AGENT_SPEC="cops-agent==$PIN_VER"', install_sh,
             fixed = TRUE) &&
       grepl('UPDATER_SPEC="cops-updater==$PIN_VER"', install_sh,
             fixed = TRUE),
       "install.sh must pin BOTH packages to the requested version")
expect(grepl("pip install --upgrade \"$AGENT_SPEC\" \"$UPDATER_SPEC\"",
             install_sh, fixed = TRUE),
       "install.sh must install both packages from the pip index")
expect(grepl("pip show cops-agent", install_sh, fixed = TRUE),
       "install.sh must verify the installed version after pip")
expect(grepl("enrollment preserved", install_sh, fixed = TRUE),
       "--upgrade must keep the existing enrollment")
expect(!grepl("cops-target-agent\\s*$|dnf install -y cops-target-agent",
              install_sh),
       "install.sh must not install the retired RPM")

# No active RPM packaging path may remain in the tree.
expect(!file.exists(file.path(repo, "packaging", "rpm",
                              "cops-target-agent.spec")),
       "the RPM spec must be deleted")

cat("agent update flow tests: OK\n")
