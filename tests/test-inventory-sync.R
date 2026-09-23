#!/usr/bin/env Rscript

# racks.csv authority contract tests — FINAL MODEL.
#
# racks.csv is the canonical CURRENT inventory:
#   * the ONLY binding between a CSV row and a live agent is the
#     normalized in-band BMC IP — never hostname/alias/fqdn/slurm;
#   * live truth owns hostname / bmc_ip / profile — the coalesced
#     cops_inventory_live_sync pass rewrites those fields on disk;
#   * the operator owns rack / ru / height / bmc_user / bmc_check —
#     sync never touches them;
#   * offline/manual rows are preserved byte-for-byte;
#   * a live agent with no row is APPENDED with blank placement —
#     "Not placed" is a row property, not a separate surface;
#   * runtime READS (cops_inventory_frame) never write the file — the
#     sync pass is the only writer.

repo <- getwd()
tmp <- tempfile("cops-inventory-sync-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
# Legacy 9-column file (with `type`) — canonical reads tolerate it;
# only the live-sync write path emits canonical columns.
csv_lines <- c(
  "hostname,rack,ru,height,type,profile,bmc_ip,bmc_user,bmc_check",
  "comp340,RACK-01,24,1,CPU,,10.0.1.40,root,lanplus",
  "comp341,RACK-01,23,1,CPU,cpu,10.0.1.41,root,lanplus",
  "compt999,RACK-01,22,1,CPU,compute,10.0.1.99,root,lanplus",
  "sw-leaf-01,RACK-01,42,1,switch,,10.0.2.1,admin,lanplus",
  "pdu-01,RACK-01,,1,pdu,,,,"
)
writeLines(csv_lines, csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "agent_store.R"))
source(file.path(repo, "R", "inventory_validator.R"))
source(file.path(repo, "R", "inventory_live_sync.R"))

COPS_RACKS_PATH <- csv

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

con <- cops_registry_db()
cops_registry_init(con)

# A live agent bound by BMC key 10.0.1.40, reporting the gpu profile.
cops_registry_upsert_asset(list(
  asset_id = "node-sync0001", agent_id = "agent-comp340",
  inventory_name = "comp340", os_hostname = "comp340",
  agent_bmc_ip = "10.0.1.40",
  profile = "gpu", status = "healthy",
  last_seen = cops_registry_now()), con)
# An OFFLINE agent — ignored entirely by inventory derivation/sync.
cops_registry_upsert_asset(list(
  asset_id = "node-offline1", agent_id = "agent-dead99",
  inventory_name = "dead99", os_hostname = "dead99",
  agent_bmc_ip = "10.0.9.99",
  profile = "gpu", status = "healthy",
  last_seen = format(Sys.time() - 7200, "%Y-%m-%dT%H:%M:%SZ",
                     tz = "UTC")), con)
# A live agent whose OS hostname differs from the CSV row — the BMC key
# (10.0.1.99) is still the binding; hostname is NOT a match criterion.
cops_registry_upsert_asset(list(
  asset_id = "node-alias001", agent_id = "agent-comp341",
  os_hostname = "comp999", agent_bmc_ip = "10.0.1.99",
  profile = "gpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

frame <- cops_inventory_frame(csv, mutate = TRUE)
expect(!is.null(frame) && nrow(frame) == 5L, "inventory frame loads")
expect(!("type" %in% names(frame)), "no type column on the frame")
expect_equal(frame$profile[frame$hostname == "comp340"], "gpu",
             "agent profile shows in the derived frame")
expect_equal(frame$agent_asset_id[frame$bmc_ip == "10.0.1.99"],
             "node-alias001",
             "BMC key binds the row regardless of hostname")
expect_equal(frame$hostname[frame$bmc_ip == "10.0.1.99"], "comp999",
             "derived frame carries the live hostname")

# THE CORE CONTRACT: reads/maintenance never write the file.
expect_identical <- function(a, b, msg) expect(identical(a, b), msg)
expect_identical(readLines(csv, warn = FALSE), csv_lines,
                 "inventory reads never rewrite racks.csv")

on_disk <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
expect("type" %in% names(on_disk),
       "legacy type column is left on disk until a write path runs")
expect_equal(on_disk$profile[on_disk$hostname == "compt999"], "compute",
             "stale configured profile is NOT overwritten by reads")
expect(!any(on_disk$hostname == "comp999"),
       "row hostname is NOT normalized by reads")

# Offline agent is ignored: no row, nothing persisted.
expect(!any(on_disk$hostname == "dead99"),
       "offline agent does not self-register")
expect(!any(frame$agent_asset_id == "node-offline1"),
       "offline agent does not claim a row")

# Lifecycle mirror still binds rows to assets (registry runtime state).
con <- cops_registry_db(); cops_registry_init(con)
a340 <- cops_registry_find_asset("inventory_name", "comp340", con)
cops_registry_close(con)
expect(length(a340) >= 1L &&
         isTRUE(as.integer(a340[[1]]$in_inventory) == 1L),
       "lifecycle mirror marks the row in-inventory in the registry")

# Idempotent read stability: repeated loads never touch the file.
mtime1 <- file.info(csv)$mtime
Sys.sleep(0.05)
frame2 <- cops_inventory_frame(csv, mutate = TRUE)
expect(identical(file.info(csv)$mtime, mtime1),
       "reload never rewrites racks.csv")

# -----------------------------------------------------------------------------
# Live sync (the ONLY writer): live hostname/profile hydrate by BMC key;
# operator fields preserved; unmatched live agents appended Not placed.
# -----------------------------------------------------------------------------
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "node-selfreg1", agent_id = "agent-comp555",
  inventory_name = "comp555", os_hostname = "comp555",
  agent_bmc_ip = "10.0.5.55",
  profile = "cpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

rep <- cops_inventory_live_sync(csv)
expect_true(rep$changed, "live sync rewrites live-owned fields")
expect_equal(rep$appended, 1L, "unmatched live agent appended")
on_disk <- read.csv(csv, stringsAsFactors = FALSE,
                    colClasses = "character", check.names = FALSE)
r999 <- on_disk[on_disk$bmc_ip == "10.0.1.99", , drop = FALSE]
expect_equal(r999$hostname, "comp999", "live hostname hydrates on disk")
expect_equal(r999$profile, "gpu", "live profile hydrates on disk")
expect_equal(r999$rack, "RACK-01", "operator rack preserved by sync")
expect_equal(r999$ru, "22", "operator RU preserved by sync")
expect_equal(r999$bmc_user, "root", "operator bmc_user preserved by sync")
new <- on_disk[on_disk$bmc_ip == "10.0.5.55", , drop = FALSE]
expect_equal(new$hostname, "comp555", "appended row carries agent hostname")
expect_equal(new$rack, "", "appended row is Not placed")
expect(!("type" %in% names(on_disk)),
       "sync writes canonical columns (legacy type dropped on write)")
r_sw <- on_disk[on_disk$hostname == "sw-leaf-01", , drop = FALSE]
expect_equal(r_sw$profile, "", "offline row profile untouched")
expect_equal(r_sw$bmc_user, "admin", "offline row creds untouched")

# No-change stability: a second sync is a no-op.
before <- paste(readLines(csv, warn = FALSE), collapse = "\n")
rep2 <- cops_inventory_live_sync(csv)
expect_true(!isTRUE(rep2$changed), "repeat sync is a no-op")
expect_identical(paste(readLines(csv, warn = FALSE), collapse = "\n"),
                 before, "no-op sync leaves the file identical")

# Placement truth: BMC-bound rows with rack+RU are placements.
cops_inventory_rows_refresh(csv, force = TRUE)
con <- cops_registry_db(); cops_registry_init(con)
expect(cops_asset_is_racked("node-alias001", con),
       "BMC-bound row with rack+RU is a placement")
expect(!cops_asset_is_racked("node-selfreg1", con),
       "appended blank-placement row is not a placement")
cops_registry_close(con)

cat("inventory authority tests: OK\n")
