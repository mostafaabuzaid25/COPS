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
  "compt999,RACK-01,22,1,CPU,cpu,10.0.1.99,root,lanplus",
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

frame <- cops_inventory_frame(csv)
expect(!is.null(frame) && nrow(frame) == 4L, "inventory frame loads")
expect_equal(frame$profile[frame$hostname == "comp340"], "gpu",
             "agent profile overwrites blank inventory profile in-frame")

# Hostname normalization: the row keyed by the Slurm alias adopts the
# agent's real os_hostname, in-frame and on disk.
on_disk <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
row999 <- on_disk[on_disk$hostname == "comp999", , drop = FALSE]
expect(nrow(row999) == 1L &&
         !any(on_disk$hostname == "compt999"),
       "row hostname normalizes to the agent os_hostname")
expect_equal(row999$profile, "gpu",
             "alias-matched row takes the agent profile")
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

# Self-registration: an enrolled agent with no inventory row gets an
# initial record appended (hostname + agent profile/type; placement blank).
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "node-selfreg1", agent_id = "agent-comp555",
  inventory_name = "comp555", os_hostname = "comp555",
  profile = "cpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

frame4 <- cops_inventory_frame(csv)
on_disk4 <- read.csv(csv, stringsAsFactors = FALSE, check.names = FALSE)
new_row <- on_disk4[on_disk4$hostname == "comp555", , drop = FALSE]
expect(nrow(new_row) == 1L, "enrolled agent self-registers an inventory row")
expect_equal(new_row$profile, "cpu", "self-registered row carries agent profile")
expect_equal(new_row$type, "cpu", "self-registered row carries derived type")
expect(!nzchar(trimws(new_row$rack %||% "")),
       "self-registered row leaves placement for the operator")
expect_equal(frame4$agent_asset_id[frame4$hostname == "comp555"],
             "node-selfreg1", "agent linkage carried on the frame")
expect(nzchar(frame4$agent_state[frame4$hostname == "comp555"]),
       "live agent state carried on the frame")

# Re-load: the appended row is now matched — no churn, no duplicate.
mtime2 <- file.info(csv)$mtime
Sys.sleep(0.05)
frame5 <- cops_inventory_frame(csv)
expect(identical(file.info(csv)$mtime, mtime2),
       "self-registered row is stable on reload")
expect_equal(sum(on_disk4$hostname == "comp555"), 1L,
             "no duplicate self-registration")

cat("inventory sync tests: OK\n")
