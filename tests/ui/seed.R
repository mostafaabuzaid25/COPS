#!/usr/bin/env Rscript
# cops-ui-verify seed — builds a deterministic fixture environment and prints
#   TOKEN=<raw session token>
# Requires the harness env vars already exported by bin/cops-ui-verify
# (COPS_AUTH_DB, COPS_AUTH_MODE_FILE, COPS_COLLECTION_DIR, COPS_RACKS,
#  COPS_CONFIG_DIR, COPS_CACHE_DIR, COPS_AGENT_REGISTRY, COPS_TEST_MODE=1,
#  COPS_SUPERUSERS=root).

args <- commandArgs(trailingOnly = TRUE)
base <- Sys.getenv("COPS_APP_DIR", "/opt/COPS")
setwd(base)

source("R/site.R")
source("R/utils.R")
source("R/auth.R")
source("R/auth_audit.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_sessions.R")
source("R/auth_access.R")
source("R/auth_password.R")
source("R/auth_rate_limit.R")
source("R/auth_mode.R")
source("R/auth_permissions.R")
source("R/auth_core.R")
source("R/job_store.R")

coll <- Sys.getenv("COPS_COLLECTION_DIR")
dir.create(file.path(coll, "merged"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "state"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "nodes"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "slurm"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "ipmi"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "ssh"), recursive = TRUE, showWarnings = FALSE)
dir.create(Sys.getenv("COPS_CONFIG_DIR"), recursive = TRUE, showWarnings = FALSE)
dir.create(Sys.getenv("COPS_CACHE_DIR"), recursive = TRUE, showWarnings = FALSE)

# --- Fixture inventory -------------------------------------------------------
# The filler racks make the page-1 rack strip wider than the .cops-rack-view-wrap
# scroller so the no-horizontal-overflow check exercises the intended
# in-panel scroll instead of passing vacuously on a tiny fleet.
rack_rows <- c(
  "comp340,KH03,4,1,cpu,192.0.2.40,root,open",
  "comp341,KH03,5,1,cpu,192.0.2.41,root,open",
  "gpu001,KH01,10,2,gpu,,,",
  # One verified vertical PDU (explicit bay) + one unverified (blank ru ->
  # PDU_BAY_REQUIRED notice) so the rack view exercises both placements.
  "pdu-kh03-a,KH03,1.1,0,pdu,,,",
  "pdu-kh03-b,KH03,,0,pdu,,,"
)
for (rk in 4:12) {
  for (d in 1:3) {
    rack_rows <- c(rack_rows,
                   sprintf("fill%02d%d,KH%02d,%d,1,cpu,,,", rk, d, rk, 10 + d * 5))
  }
}
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  rack_rows
), Sys.getenv("COPS_RACKS"))

# --- Fixture merged snapshot + generation marker -----------------------------
now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
node <- function(h, power = "on") list(
  hostname = h, rack = "KH03", ru = "4", profile = "CPU",
  cluster = "ui-test", power = power,
  # The drawer reads node$ssh$status — a bare ssh_status string would
  # partial-match node$ssh and crash the overview tab.  Production nodes
  # carry both the structured ssh object and the flat ssh_status field.
  ssh = list(state = "collected", status = "reachable", collected_at = now),
  ssh_status = "reachable", state = "collected",
  collected_at = now,
  sources = list(
    ipmi = list(state = "collected", collected_at = now),
    ssh = list(state = "collected", collected_at = now),
    slurm = list(state = "collected", collected_at = now)))
gen <- "gen-ui-fixture-0001"
nodes <- list(comp340 = node("comp340"), comp341 = node("comp341", "off"))
snapshot <- list(nodes = nodes, generated_at = now, generation_id = gen,
                 meta = list(node_count = length(nodes), generated_at = now,
                             generation_id = gen,
                             sources = list(
                               slurm = list(status = "done", collected_at = now,
                                            generation_id = "slurm-1"),
                               ssh = list(status = "done", collected_at = now,
                                          generation_id = "ssh-1"),
                               ipmi = list(status = "done", collected_at = now,
                                           generation_id = "ipmi-1"),
                               merge = list(status = "done", collected_at = now,
                                            generation_id = "merge-1"))))
jsonlite::write_json(snapshot, file.path(coll, "merged", "all.json"),
                     auto_unbox = TRUE, digits = NA)
saveRDS(snapshot, file.path(coll, "merged", "all.rds"))
jsonlite::write_json(snapshot[c("generation_id", "generated_at", "meta")],
                     file.path(coll, "merged", "generation.json"), auto_unbox = TRUE)

# --- Fixture Jobs journal ----------------------------------------------------
seed_job <- function(id, type, target, command, status, message,
                     progress = 0, parent = "", log = "") {
  t0 <- format(Sys.time() - 300, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  t1 <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cops_job_journal_write(list(
    id = id, job_id = id, parent_job_id = parent,
    type = type, target = target, command = command, actor = "root",
    status = status, progress = progress, message = message,
    created_at = t0, started_at = t0, updated_at = t1,
    finished_at = if (status %in% c("done", "failed", "cancelled", "timeout")) t1 else "",
    log = log))
}
seed_job("job-fetch-1", "fetch", "all", "FETCH DATA", "done",
         "Updated 533 nodes in 1.1 minutes", progress = 1,
         log = "collection complete")
seed_job("job-sel-1", "sel", "comp340", "SEL CLEAR", "failed",
         "SEL clear timed out", progress = 0.4,
         log = "ipmitool sel clear\nError: timeout")
seed_job("job-queue-1", "update", "fleet", "FLEET UPDATE", "queued",
         "Queued behind the running update", progress = 0)
seed_job("job-verify-1", "collection", "comp340", "REFRESH NODE", "verifying",
         "Verifying refreshed node state", progress = 0.9,
         log = "collector finished\nverifying merged snapshot")
seed_job("job-fleet-1", "update", "fleet", "FLEET UPDATE", "running",
         "Updating agents", progress = 0.5)
for (i in 1:3) {
  seed_job(sprintf("job-fleet-1-child%d", i), "update", sprintf("comp%03d", 340 + i),
           "AGENT UPDATE", if (i < 3) "done" else "running",
           sprintf("child %d", i), progress = if (i < 3) 1 else 0.4,
           parent = "job-fleet-1")
}

# --- Auth: real session for the harness user --------------------------------
cops_auth_init_db()
cops_user_allow("root", actor = "ui-seed", reason = "ui verification")
con <- cops_auth_db()
now_s <- cops_ts()
DBI::dbExecute(con, paste(
  "INSERT INTO password_credentials",
  "(username, password_hash, status, created_at, updated_at, password_changed_at)",
  "VALUES (:u, :p, 'ACTIVE', :t, :t, :t)"
), list(u = "root", p = cops_password_hash("UiVerify!23456"), t = now_s))
cops_auth_db_close(con)
tok <- cops_session_create("root", source_ip = "127.0.0.1", user_agent = "cops-ui-verify")
cat("TOKEN=", tok, "\n", sep = "")
