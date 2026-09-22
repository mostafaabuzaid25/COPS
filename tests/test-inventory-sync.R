#!/usr/bin/env Rscript

# racks.csv authority contract tests.
#
# racks.csv is version-controlled MANUAL DESIRED STATE:
#   * runtime reads/maintenance NEVER write it (no agent write-back, no
#     legacy-schema rewrite, no fact sync);
#   * agent-discovered profile/hostname show in the derived FRAME and in
#     the identity registry — never on disk;
#   * an agent matching no row stays UNPLACED/UNCOMMISSIONED until an
#     operator explicitly adds the row;
#   * reconcile still binds rows to registry assets (registry is runtime
#     state, not the tracked file).

repo <- getwd()
tmp <- tempfile("cops-inventory-sync-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
# Legacy 9-column file (with `type`) — must stay byte-identical on disk.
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
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "agent_store.R"))

# This CSV is the canonical inventory for this test process — the
# reconcile pass inside cops_inventory_frame(mutate=TRUE) only runs on the
# canonical path (helper/export CSVs are never reconciled).
COPS_RACKS_PATH <- csv

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

con <- cops_registry_db()
cops_registry_init(con)

# A live agent enrolled on comp340 reporting the gpu profile.
cops_registry_upsert_asset(list(
  asset_id = "node-sync0001", agent_id = "agent-comp340",
  inventory_name = "comp340", os_hostname = "comp340",
  profile = "gpu", status = "healthy",
  last_seen = cops_registry_now()), con)
# An OFFLINE agent — ignored entirely by inventory derivation.
cops_registry_upsert_asset(list(
  asset_id = "node-offline1", agent_id = "agent-dead99",
  inventory_name = "dead99", os_hostname = "dead99",
  profile = "gpu", status = "healthy",
  last_seen = format(Sys.time() - 7200, "%Y-%m-%dT%H:%M:%SZ",
                     tz = "UTC")), con)
# A live agent reachable only via its Slurm/fabric alias.
cops_registry_upsert_asset(list(
  asset_id = "node-alias001", agent_id = "agent-comp341",
  os_hostname = "comp999", slurm_name = "compt999",
  profile = "gpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

frame <- cops_inventory_frame(csv, mutate = TRUE)
expect(!is.null(frame) && nrow(frame) == 5L, "inventory frame loads")
expect(!("type" %in% names(frame)), "no type column on the frame")
expect_equal(frame$profile[frame$hostname == "comp340"], "gpu",
             "agent profile shows in the derived frame")

# THE CORE CONTRACT: the file on disk is byte-identical — maintenance is
# registry-side only.  Legacy `type`, `compute`, and blank profiles are
# NOT rewritten; that migration is an explicit operator operation.
expect_identical <- function(a, b, msg) expect(identical(a, b), msg)
expect_identical(readLines(csv, warn = FALSE), csv_lines,
                 "racks.csv is never rewritten by runtime maintenance")

on_disk <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
expect("type" %in% names(on_disk),
       "legacy type column is left on disk until explicit migration")
expect_equal(on_disk$profile[on_disk$hostname == "compt999"], "compute",
             "stale configured profile is NOT overwritten on disk")
expect(!any(on_disk$hostname == "comp999"),
       "row hostname is NOT normalized to the agent os_hostname on disk")

# Offline agent is ignored: no row created, nothing persisted.
expect(!any(on_disk$hostname == "dead99"),
       "offline agent does not self-register")
expect(!any(frame$agent_asset_id == "node-offline1"),
       "offline agent does not claim a row")

# Registry reconcile still binds rows to assets — registry is runtime state.
con <- cops_registry_db(); cops_registry_init(con)
a340 <- cops_registry_find_asset("inventory_name", "comp340", con)
cops_registry_close(con)
expect(length(a340) >= 1L &&
         isTRUE(as.integer(a340[[1]]$in_inventory) == 1L),
       "reconcile marks the row in-inventory in the registry")

# Idempotent read stability: repeated loads never touch the file.
mtime1 <- file.info(csv)$mtime
Sys.sleep(0.05)
frame2 <- cops_inventory_frame(csv, mutate = TRUE)
expect(identical(file.info(csv)$mtime, mtime1),
       "reload never rewrites racks.csv")

# NO self-registration: a live agent matching no inventory row stays
# UNPLACED in the registry and must NEVER append to racks.csv —
# commissioning is an explicit operator action.
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "node-selfreg1", agent_id = "agent-comp555",
  inventory_name = "comp555", os_hostname = "comp555",
  profile = "cpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

frame4 <- cops_inventory_frame(csv, mutate = TRUE)
expect_identical(readLines(csv, warn = FALSE), csv_lines,
                 "unmatched live agent never self-commissions into racks.csv")
con <- cops_registry_db(); cops_registry_init(con)
sc555 <- cops_asset_scope(cops_registry_get_asset("node-selfreg1", con))
cops_registry_close(con)
expect(isTRUE(sc555$unplaced) && !isTRUE(sc555$in_inventory),
       "unmatched agent is UNPLACED — registry-visible, not inventory")

# Explicit commissioning path: the operator adds the row, reconcile binds
# the same asset (alias match), and the file is then stable.
writeLines(c(csv_lines,
             "comp555,RACK-01,30,1,cpu,,root,open"), csv)
con <- cops_registry_db(); cops_registry_init(con)
cops_inventory_reconcile(
  read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE),
  actor = "operator", con = con)
a555 <- cops_registry_get_asset("node-selfreg1", con)
cops_registry_close(con)
expect(isTRUE(as.integer(a555$in_inventory) == 1L) &&
         identical(cops_registry_str(a555$rack), "RACK-01"),
       "explicit commissioning places the same durable asset")
mtime2 <- file.info(csv)$mtime
Sys.sleep(0.05)
frame5 <- cops_inventory_frame(csv, mutate = TRUE)
expect(identical(file.info(csv)$mtime, mtime2),
       "commissioned row is stable on reload")
expect_equal(sum(read.csv(csv, stringsAsFactors = FALSE)$hostname ==
                 "comp555"), 1L, "no duplicate inventory rows")

cat("inventory authority tests: OK\n")
