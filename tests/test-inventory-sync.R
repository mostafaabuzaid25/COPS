#!/usr/bin/env Rscript

# Agent-discovery -> racks.csv synchronization tests.
# When a live agent claims an inventory row, the fields it authoritatively
# reports (profile, hostname) are persisted back to racks.csv.  `profile` is
# the single classification column — there is no `type` column anymore; a
# legacy file's `type` column seeds blank profiles once and is then dropped.
# Physical placement and BMC fields stay administrator-owned; unrelated
# rows are preserved.

repo <- getwd()
tmp <- tempfile("cops-inventory-sync-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
# Legacy 9-column file (with `type`) — exercising the migration path.
writeLines(c(
  "hostname,rack,ru,height,type,profile,bmc_ip,bmc_user,bmc_check",
  "comp340,RACK-01,24,1,CPU,,10.0.1.40,root,lanplus",
  "comp341,RACK-01,23,1,CPU,cpu,10.0.1.41,root,lanplus",
  "compt999,RACK-01,22,1,CPU,compute,10.0.1.99,root,lanplus",
  "sw-leaf-01,RACK-01,42,1,switch,,10.0.2.1,admin,lanplus",
  "pdu-01,RACK-01,,1,pdu,,,,"
), csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "agent_store.R"))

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
# An OFFLINE agent — must be ignored entirely for inventory writes.
cops_registry_upsert_asset(list(
  asset_id = "node-offline1", agent_id = "agent-dead99",
  inventory_name = "dead99", os_hostname = "dead99",
  profile = "gpu", status = "healthy",
  last_seen = format(Sys.time() - 7200, "%Y-%m-%dT%H:%M:%SZ",
                     tz = "UTC")), con)
# A live agent reachable only via its Slurm/fabric alias — the row's
# hostname must normalize to the agent's own hostname.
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
             "agent profile overwrites blank inventory profile in-frame")

# Schema migration: type column dropped, compute normalized to cpu, blank
# profiles filled from the legacy type value.
on_disk <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
expect(!("type" %in% names(on_disk)),
       "type column removed from racks.csv")
expect_equal(ncol(on_disk), 8L, "canonical 8-column schema")
expect_equal(on_disk$profile[on_disk$hostname == "comp999"], "gpu",
             "agent profile wins over legacy compute value")
expect_equal(on_disk$profile[on_disk$hostname == "sw-leaf-01"], "network",
             "blank profile filled from legacy switch type")
expect_equal(on_disk$profile[on_disk$hostname == "pdu-01"], "pdu",
             "blank profile filled from legacy pdu type")

# Hostname normalization: the row keyed by the Slurm alias adopts the
# agent's real os_hostname, in-frame and on disk.
row999 <- on_disk[on_disk$hostname == "comp999", , drop = FALSE]
expect(nrow(row999) == 1L &&
         !any(on_disk$hostname == "compt999"),
       "row hostname normalizes to the agent os_hostname")
expect_equal(row999$rack, "RACK-01",
             "alias-matched row keeps physical placement")

# Offline agent is ignored: no row created, nothing persisted.
expect(!any(on_disk$hostname == "dead99"),
       "offline agent does not self-register")
expect(!any(frame$agent_asset_id == "node-offline1"),
       "offline agent does not claim a row")

# The derived value must have been written back to the CSV on load.
row340 <- on_disk[on_disk$hostname == "comp340", , drop = FALSE]
expect_equal(row340$profile, "gpu",
             "agent-discovered profile persisted to racks.csv")
expect_equal(row340$rack, "RACK-01",
             "physical placement untouched")
expect_equal(as.character(row340$ru), "24",
             "physical RU untouched")
expect_equal(row340$bmc_ip, "10.0.1.40",
             "BMC fields untouched")

# Unrelated rows must be preserved exactly (minus the removed type column).
row341 <- on_disk[on_disk$hostname == "comp341", , drop = FALSE]
expect_equal(row341$profile, "cpu", "unclaimed row keeps file profile")
expect_equal(row341$rack, "RACK-01", "unclaimed row keeps placement")
expect_equal(names(on_disk)[1], "hostname", "header order preserved")

# Idempotent: a second load sees no diff and must not rewrite.
mtime1 <- file.info(csv)$mtime
Sys.sleep(0.05)
frame2 <- cops_inventory_frame(csv, mutate = TRUE)
expect(identical(file.info(csv)$mtime, mtime1),
       "second load does not rewrite an already-synced file")

# A stale file value loses to the agent too (first-time migration).
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "comp340,RACK-01,24,1,cpu,10.0.1.40,root,lanplus"
), csv)
frame3 <- cops_inventory_frame(csv, mutate = TRUE)
on_disk3 <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
expect_equal(on_disk3$profile[1], "gpu",
             "stale configured profile overwritten by agent on migration")
expect(!("type" %in% names(on_disk3)), "type stays absent")

# NO self-registration: a live agent matching no inventory row stays
# UNPLACED in the registry and must NEVER append to runtime racks.csv —
# commissioning is an explicit operator action.
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "node-selfreg1", agent_id = "agent-comp555",
  inventory_name = "comp555", os_hostname = "comp555",
  profile = "cpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

frame4 <- cops_inventory_frame(csv, mutate = TRUE)
on_disk4 <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
new_row <- on_disk4[on_disk4$hostname == "comp555", , drop = FALSE]
expect(nrow(new_row) == 0L,
       "unmatched live agent never self-commissions into racks.csv")
con <- cops_registry_db(); cops_registry_init(con)
sc555 <- cops_asset_scope(cops_registry_get_asset("node-selfreg1", con))
cops_registry_close(con)
expect(isTRUE(sc555$unplaced) && !isTRUE(sc555$in_inventory),
       "unmatched agent is UNPLACED — registry-visible, not inventory")

# Explicit commissioning path: the operator adds the row, reconcile binds
# the same asset (alias match), and the file is then stable.
writeLines(c(readLines(csv),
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

cat("inventory sync tests: OK\n")
