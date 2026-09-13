#!/usr/bin/env Rscript

# Asset lifecycle tests: temporal history, reconciliation, active scope,
# kinded aliases, BMC map migration, and job idempotency/parent-child.

repo <- getwd()
tmp <- tempfile("cops-lifecycle-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_BASE = repo)

writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "node-a,KH03,4,1,cpu,,root,open",
  "node-b,KH03,5,1,cpu,,root,open"
), Sys.getenv("COPS_RACKS"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "identity_resolver.R"))
source(file.path(repo, "R", "identity", "identity_correlation.R"))
source(file.path(repo, "R", "identity", "identity_discovery.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "agent_store.R"))
source(file.path(repo, "R", "job_store.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                        ", expected ", deparse(expected),
                                        call. = FALSE)
}

con <- cops_registry_db(); cops_registry_init(con)

# --- B. Inventory history -----------------------------------------------------
racks <- cops_read_inventory(Sys.getenv("COPS_RACKS"))
n <- cops_inventory_reconcile(racks, actor = "tester", con = con)
expect(n == 2L, "reconcile applies both rows")

a <- cops_registry_get_asset(
  cops_registry_alias_lookup("node-a", con)$asset_id, con)
expect_equal(cops_registry_str(a$rack), "KH03", "rack applied")
expect_equal(cops_registry_str(a$ru), "4", "ru applied")
expect(isTRUE(as.integer(a$in_inventory) == 1L), "flagged in_inventory")

h <- cops_asset_history(a$asset_id, con)
expect(nrow(h) >= 1L && "commissioned" %in% h$change_type,
       "commission recorded in history")

# RU move keeps history
racks2 <- racks; racks2$ru[racks2$hostname == "node-a"] <- "8"
cops_inventory_reconcile(racks2, actor = "tester", con = con)
h <- cops_asset_history(a$asset_id, con)
expect("ru_moved" %in% h$change_type, "RU move recorded")
st <- cops_asset_state_at(a$asset_id,
  ts = h$valid_from[h$change_type == "commissioned"], con = con)
expect_equal(cops_registry_str(st$ru), "4", "time machine reconstructs old RU")

# Row removal -> out of inventory, history kept
cops_inventory_reconcile(racks2[racks2$hostname != "node-b", ],
                         actor = "tester", con = con)
b_id <- cops_registry_alias_lookup("node-b", con)$asset_id
b <- cops_registry_get_asset(b_id, con)
expect(isTRUE(as.integer(b$in_inventory) == 0L), "removed row out of inventory")
hb <- cops_asset_history(b_id, con)
expect("removed_from_inventory" %in% hb$change_type,
       "removal recorded historically")

# Ghost alert check must happen BEFORE node-b is recommissioned below.
ghost <- cops_registry_get_asset(b_id, con)
sc_ghost <- cops_asset_scope(ghost)
expect(!isTRUE(sc_ghost$alertable), "registry-only ghost is not alertable")
expect(!isTRUE(sc_ghost$observable_now), "ghost is not observable_now")

# Retire + recommission same physical asset
cops_asset_retire(a$asset_id, actor = "tester", con = con)
a <- cops_registry_get_asset(a$asset_id, con)
expect_equal(cops_registry_str(a$lifecycle_state), "retired", "retired")
cops_inventory_reconcile(racks, actor = "tester", con = con)
a2 <- cops_registry_get_asset(a$asset_id, con)
expect(identical(a2$asset_id, a$asset_id) &&
         cops_registry_str(a2$lifecycle_state) == "active",
       "recommission reuses durable asset_id")
expect("recommissioned" %in% cops_asset_history(a$asset_id, con)$change_type,
       "recommission recorded")

# --- A. Alert scope ------------------------------------------------------------
# (ghost scope asserted above while node-b was still removed)

# Current inventory asset with bound-but-offline agent IS alertable.
cops_registry_upsert_asset(list(asset_id = a$asset_id, agent_id = "ag-a",
                                status = "registered"), con)
a <- cops_registry_get_asset(a$asset_id, con)
sc <- cops_asset_scope(a)
expect(isTRUE(sc$alertable), "inventory asset with offline agent is alertable")

# Retired asset produces nothing even with a recent heartbeat.
cops_registry_upsert_asset(list(asset_id = a$asset_id,
    last_seen = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")),
  con)
cops_asset_retire(a$asset_id, actor = "tester", con = con)
sc <- cops_asset_scope(cops_registry_get_asset(a$asset_id, con))
expect(!isTRUE(sc$alertable), "retired asset is not alertable")

# Live agent not in racks.csv -> unplaced, not a conflict.
cops_registry_upsert_asset(list(
  asset_id = "rogue-1", agent_id = "ag-rogue", status = "registered",
  os_hostname = "rogue-node", in_inventory = 0L,
  last_seen = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")), con)
sc <- cops_asset_scope(cops_registry_get_asset("rogue-1", con))
expect(isTRUE(sc$unplaced) && isTRUE(sc$alertable),
       "live agent outside inventory is unplaced but observable")

# --- C. Aliases ----------------------------------------------------------------
cops_registry_add_alias(a$asset_id, "node-a.example.edu", "test",
                        "authoritative", con, kind = "fqdn")
als <- cops_registry_aliases_for(a$asset_id, con)
expect("fqdn" %in% als$kind, "kinded alias stored")
res <- cops_resolve_asset("node-a.example.edu", con = con)
expect_equal(res$asset_id, a$asset_id, "fqdn alias resolves asset")

# --- E. BMC map migration -------------------------------------------------------
m <- cops_bmc_map_migrate(
  bmc_map = c("node-b" = "10.0.0.55", "drac-unknown" = "10.0.0.99"),
  con = con)
expect(m >= 1L, "bmc map migration binds known entries")
b <- cops_registry_get_asset(b_id, con)
expect_equal(cops_registry_str(b$bmc_ip), "10.0.0.55",
             "migrated bmc_ip lands on the asset")
expect_equal(cops_resolve_bmc_ip("node-b"), "10.0.0.55",
             "runtime BMC resolution uses the asset relationship")

# --- F. Jobs: idempotency + parent/child -----------------------------------------
dir.create(dirname(cops_job_journal_path()), recursive = TRUE,
           showWarnings = FALSE)
j1 <- list(id = "j-1", job_id = "j-1", type = "agent", target = "node-a",
           command = "AGENT UPDATE", actor = "tester", status = "running",
           state = "running", progress = 0.3,
           idempotency_key = "agent.update:node-a:1.1.0",
           created_at = Sys.time(), started_at = Sys.time(),
           updated_at = Sys.time())
cops_job_journal_write(j1)
dup <- cops_job_active_find("agent.update:node-a:1.1.0")
expect_equal(dup$id, "j-1", "duplicate active request returns existing job")
expect(is.null(cops_job_active_find("agent.update:node-a:1.2.0")),
       "different version is not blocked")

# Terminal job frees the key.
j1$status <- "done"; j1$state <- "done"; j1$finished_at <- Sys.time()
cops_job_journal_write(j1)
expect(is.null(cops_job_active_find("agent.update:node-a:1.1.0")),
       "terminal job permits later retry")

# Parent/child rollup.
cops_job_journal_write(list(id = "p-1", type = "agent", target = "fleet",
  command = "UPDATE ALL", status = "running", state = "running",
  created_at = Sys.time(), started_at = Sys.time(), updated_at = Sys.time()))
cops_job_journal_write(list(id = "c-1", parent_job_id = "p-1",
  type = "agent", target = "node-a", status = "done", progress = 1,
  created_at = Sys.time(), started_at = Sys.time(), updated_at = Sys.time()))
cops_job_journal_write(list(id = "c-2", parent_job_id = "p-1",
  type = "agent", target = "node-b", status = "running", progress = 0.5,
  created_at = Sys.time(), started_at = Sys.time(), updated_at = Sys.time()))
kids <- cops_jobs_children("p-1")
expect(length(kids) == 2L, "parent/child linkage works")
roll <- cops_job_parent_rollup("p-1")
expect_equal(roll$done, 1L, "parent done count derived from children")
expect_equal(roll$status, "running", "parent stays running until all finish")
expect_equal(roll$progress, 0.75, "parent progress is mean of children")

cops_registry_close(con)
cat("asset lifecycle tests: OK\n")
