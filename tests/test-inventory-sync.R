#!/usr/bin/env Rscript

# Agent-discovery -> racks.csv synchronization tests.
# When a live agent claims an inventory row, the fields it authoritatively
# reports (profile, and the type derived from that profile) are persisted
# back to racks.csv.  Physical placement and BMC fields stay
# administrator-owned; unrelated rows are preserved.

repo <- getwd()
tmp <- tempfile("cops-inventory-sync-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
writeLines(c(
  "hostname,rack,ru,height,type,profile,bmc_ip,bmc_user,bmc_check",
  "comp340,RACK-01,24,1,CPU,,10.0.1.40,root,lanplus",
  "comp341,RACK-01,23,1,CPU,cpu,10.0.1.41,root,lanplus",
  "sw-leaf-01,RACK-01,42,1,switch,oob,10.0.2.1,admin,lanplus"
), csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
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
  profile = "gpu", status = "healthy"), con)
cops_registry_close(con)

frame <- cops_inventory_frame(csv)
expect(!is.null(frame) && nrow(frame) == 3L, "inventory frame loads")
expect_equal(frame$profile[frame$hostname == "comp340"], "gpu",
             "agent profile overwrites blank inventory profile in-frame")

# The derived value must have been written back to the CSV on load.
on_disk <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
row340 <- on_disk[on_disk$hostname == "comp340", , drop = FALSE]
expect_equal(row340$profile, "gpu",
             "agent-discovered profile persisted to racks.csv")
expect_equal(row340$type, "gpu",
             "agent-derived type persisted to racks.csv")
expect_equal(row340$rack, "RACK-01",
             "physical placement untouched")
expect_equal(as.character(row340$ru), "24",
             "physical RU untouched")
expect_equal(row340$bmc_ip, "10.0.1.40",
             "BMC fields untouched")

# Unrelated rows must be preserved exactly.
row341 <- on_disk[on_disk$hostname == "comp341", , drop = FALSE]
expect_equal(row341$profile, "cpu", "unclaimed row keeps file profile")
rowsw <- on_disk[on_disk$hostname == "sw-leaf-01", , drop = FALSE]
expect_equal(rowsw$type, "switch", "non-agent row type preserved")
expect_equal(rowsw$profile, "oob", "non-agent row profile preserved")
expect_equal(ncol(on_disk), 9L, "canonical header columns preserved")
expect_equal(names(on_disk)[1], "hostname", "header order preserved")

# Idempotent: a second load sees no diff and must not rewrite.
mtime1 <- file.info(csv)$mtime
Sys.sleep(0.05)
frame2 <- cops_inventory_frame(csv)
expect(identical(file.info(csv)$mtime, mtime1),
       "second load does not rewrite an already-synced file")

# A stale file value loses to the agent too (first-time migration).
writeLines(c(
  "hostname,rack,ru,height,type,profile,bmc_ip,bmc_user,bmc_check",
  "comp340,RACK-01,24,1,CPU,cpu,10.0.1.40,root,lanplus"
), csv)
frame3 <- cops_inventory_frame(csv)
on_disk3 <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
expect_equal(on_disk3$profile[1], "gpu",
             "stale configured profile overwritten by agent on migration")
expect_equal(on_disk3$type[1], "gpu",
             "stale configured type overwritten by agent on migration")

cat("inventory sync tests: OK\n")
