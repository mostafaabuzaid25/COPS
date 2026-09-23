#!/usr/bin/env Rscript

# racks.csv live-truth sync tests (BMC-key inventory model).
#
# Fixture registry + fixture CSV only — never production state.
# Covers the spec matrix:
#   live agent absent from CSV   -> appended row, blank placement
#   BMC key match                -> hostname/profile hydrate; placement kept
#   offline rows (no live agent) -> preserved byte-for-byte
#   no effective change          -> no write, no .prev churn
#   dirty-mark coalescing        -> maybe() skips clean state, runs once
#   duplicate live BMC claims    -> freshest wins, collision diagnostic
#   placement predicate          -> BMC-bound inventory_rows placement only
#   unplaced row search          -> bounded server-side picker results

repo <- getwd()
tmp <- tempfile("cops-inv-live-truth-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "old-comp401,KH08,20,1,cpu,10.0.223.41,root,open",
  "comp403,KH08,22,1,cpu,,root,open",
  "sw-leaf-01,KH08,42,1,network,10.0.2.1,admin,lanplus",
  "pdu-7,,,,pdu,10.0.9.7,admin,snmp"), csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "inventory_validator.R"))
source(file.path(repo, "R", "inventory_live_sync.R"))

COPS_RACKS_PATH <- csv

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}
live_agent <- function(asset_id, agent_id, host, bmc = "",
                       profile = "cpu", last_seen = NULL) {
  list(asset_id = asset_id, agent_id = agent_id,
       os_hostname = host, canonical_hostname = host,
       agent_bmc_ip = bmc,
       bmc_ip_source = if (nzchar(bmc)) "ipmi_inband:lan_print" else "",
       profile = profile, detected_profile = profile,
       profile_mode = "auto", status = "healthy",
       last_seen = last_seen %||% cops_registry_now())
}
csv_rows <- function() read.csv(csv, stringsAsFactors = FALSE, colClasses = "character",
                                check.names = FALSE)

con <- cops_registry_db(); cops_registry_init(con)

# =============================================================================
# Live agent absent from CSV -> appended with blank placement
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp500", "agent-comp500", "comp500", "10.0.223.50"), con)
rep1 <- cops_inventory_live_sync(csv)
expect_true(rep1$changed, "append marks file changed")
expect_equal(rep1$appended, 1L, "one row appended")
rows <- csv_rows()
new <- rows[rows$bmc_ip == "10.0.223.50", , drop = FALSE]
expect_equal(nrow(new), 1L, "appended row exists in CSV")
expect_equal(new$hostname, "comp500", "appended hostname from agent")
expect_equal(new$rack, "", "appended row has blank placement (Not placed)")
expect_equal(new$profile, "cpu", "appended profile from agent")

# =============================================================================
# BMC-key match -> live identity hydrates; operator fields untouched
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp401", "agent-comp401", "comp401", "10.0.223.41",
  profile = "gpu"), con)
rep2 <- cops_inventory_live_sync(csv)
expect_equal(rep2$matched, 2L, "two live rows matched by BMC key")
expect_equal(rep2$hostname_updated, 1L, "stale hostname replaced")
expect_equal(rep2$profile_updated, 1L, "profile hydrated from agent")
rows <- csv_rows()
r401 <- rows[rows$bmc_ip == "10.0.223.41", , drop = FALSE]
expect_equal(r401$hostname, "comp401", "hostname = live truth")
expect_equal(r401$profile, "gpu", "profile = live truth")
expect_equal(r401$rack, "KH08", "rack preserved (operator-owned)")
expect_equal(r401$ru, "20", "RU preserved")
expect_equal(r401$bmc_user, "root", "bmc_user preserved")

# =============================================================================
# Offline rows preserved byte-for-byte
# =============================================================================
r_sw <- rows[rows$hostname == "sw-leaf-01", , drop = FALSE]
expect_equal(r_sw$bmc_ip, "10.0.2.1", "offline BMC row untouched")
expect_equal(r_sw$profile, "network", "offline profile untouched")
r403 <- rows[rows$hostname == "comp403", , drop = FALSE]
expect_equal(r403$bmc_ip, "", "blank-BMC offline row untouched")

# =============================================================================
# No effective change -> no write
# =============================================================================
before <- paste(readLines(csv, warn = FALSE), collapse = "\n")
rep3 <- cops_inventory_live_sync(csv)
expect_true(!isTRUE(rep3$changed), "no-op sync reports unchanged")
after <- paste(readLines(csv, warn = FALSE), collapse = "\n")
expect_equal(after, before, "no-op sync leaves file identical")

# =============================================================================
# Live hostname change -> row follows live truth
# =============================================================================
cops_registry_upsert_asset(list(
  asset_id = "node-comp401", os_hostname = "comp401-renamed",
  canonical_hostname = "comp401-renamed"), con)
rep4 <- cops_inventory_live_sync(csv)
expect_equal(rep4$hostname_updated, 1L, "rename hydrates")
rows <- csv_rows()
expect_true("comp401-renamed" %in% rows$hostname, "CSV follows live hostname")

# =============================================================================
# Duplicate live BMC claims -> freshest wins, collision reported
# =============================================================================
new_t <- cops_registry_now()
old_t <- format(as.POSIXct(new_t, tz = "UTC",
                           format = "%Y-%m-%dT%H:%M:%SZ") - 60,
                "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
cops_registry_upsert_asset(live_agent(
  "node-dup-old", "agent-dup-old", "dup-old", "10.0.230.9",
  last_seen = old_t), con)
cops_registry_upsert_asset(live_agent(
  "node-dup-new", "agent-dup-new", "dup-new", "10.0.230.9",
  last_seen = new_t), con)
live <- cops_inventory_live_by_bmc()
expect_true(!is.null(live$collisions), "BMC collision detected")
expect_equal(live$collisions$kept, "node-dup-new",
             "freshest heartbeat wins the BMC key")

# =============================================================================
# Dirty-mark coalescing
# =============================================================================
.cops_inv_sync$dirty <- FALSE
.cops_inv_sync$last_run <- as.POSIXct(0, origin = "1970-01-01", tz = "UTC")
unlink(paste0(csv, ".live-dirty"), force = TRUE)   # earlier upserts mark dirty
expect_true(!isTRUE(cops_inventory_live_sync_maybe(csv)),
            "maybe() skips a clean registry")
cops_inventory_live_dirty()
cops_registry_upsert_asset(live_agent(
  "node-comp777", "agent-comp777", "comp777", "10.0.237.77"), con)
cops_inventory_live_sync_maybe(csv, force = TRUE)
rows <- csv_rows()
expect_true("comp777" %in% rows$hostname,
            "dirty mark + tick materializes the new live row")
expect_true(!isTRUE(.cops_inv_sync$dirty), "dirty cleared after pass")

# Cross-process durability: the dirty mark must survive into a fresh
# process image (production heartbeats are marked by the edge hot path
# and drained by a different cops-collect process than the maintenance
# tick).  Simulate the boundary by wiping the in-memory state — the
# stamp file beside racks.csv must still drive the pass.
cops_registry_upsert_asset(live_agent(
  "node-comp888", "agent-comp888", "comp888", "10.0.237.88"), con)
cops_inventory_live_dirty(csv)
.cops_inv_sync$dirty <- FALSE            # new process image
.cops_inv_sync$last_run <- as.POSIXct(0, origin = "1970-01-01", tz = "UTC")
expect_true(cops_inventory_live_dirty_pending(csv),
            "durable dirty mark pending without memory state")
expect_true(isTRUE(cops_inventory_live_sync_maybe(csv)),
            "cross-process dirty mark drives the sync pass")
rows <- csv_rows()
expect_true("comp888" %in% rows$hostname,
            "cross-process mark materialized the new live row")
expect_true(!file.exists(paste0(csv, ".live-dirty")),
            "dirty stamp removed after a successful pass")

# A failed pass keeps the durable mark for retry (simulate by pointing
# maybe() at a path whose directory cannot be written is hard in a
# fixture — instead prove a clean stamp + unchanged content clears the
# mark so a stale stamp cannot loop forever).
cops_inventory_live_dirty(csv)
.cops_inv_sync$dirty <- FALSE
expect_true(!isTRUE(cops_inventory_live_sync_maybe(csv)),
            "unchanged content reports no write")
expect_true(!file.exists(paste0(csv, ".live-dirty")),
            "no-change pass also clears the stamp")

# =============================================================================
# Duplicate-hostname heal — blank-BMC operator row + stale appended row
# sharing one hostname would break the inventory_rows UNIQUE index.
# =============================================================================
dupcsv <- file.path(tmp, "racks-dup.csv")
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "rdsski01,KH22,16,4,storage,,root,ipmi",
  "unrelated-a,KH01,01,1,cpu,10.0.0.1,root,ipmi",
  "rdsski01,,,,hypervisor,192.168.191.136,,",
  "unrelated-b,KH02,02,1,cpu,10.0.0.2,root,ipmi",
  "hpctransfer1,KH10,26,1,dtn,,root,ipmi",
  "hpctransfer1,,,,hypervisor,192.168.191.206,,",
  "unrelated-c,KH03,03,1,cpu,10.0.0.3,root,ipmi",
  "cobind01,KH30,05,2,cpu,,root,ipmi"), dupcsv)
cops_registry_upsert_asset(live_agent(
  "node-rdsski01", "agent-rdsski01", "rdsski01", "192.168.191.136",
  profile = "storage"), con)
cops_registry_upsert_asset(live_agent(
  "node-hpctransfer1", "agent-hpctransfer1", "hpctransfer1",
  "192.168.191.206", profile = "hypervisor"), con)
cops_registry_upsert_asset(live_agent(
  "node-cobind01", "agent-cobind01", "cobind01", "10.0.0.50",
  profile = "cpu"), con)
# Scoped asset set — earlier registry agents must not leak into appends.
dup_assets <- do.call(rbind, lapply(list(
  live_agent("node-rdsski01", "agent-rdsski01", "rdsski01",
             "192.168.191.136", profile = "storage"),
  live_agent("node-hpctransfer1", "agent-hpctransfer1", "hpctransfer1",
             "192.168.191.206", profile = "hypervisor"),
  live_agent("node-cobind01", "agent-cobind01", "cobind01",
             "10.0.0.50", profile = "cpu")), as.data.frame,
  stringsAsFactors = FALSE))
repd2 <- cops_inventory_live_sync(dupcsv, assets = dup_assets)
expect_equal(sort(repd2$dup_merged), sort(c("rdsski01", "hpctransfer1")),
             "both dup hostnames merged")
expect_equal(repd2$hostname_bound, "cobind01",
             "blank-BMC singleton row bound by hostname")
expect_equal(nrow(drows_all <- read.csv(dupcsv, stringsAsFactors = FALSE,
             colClasses = "character", check.names = FALSE)), 6L,
             "two dup rows dropped, all singletons preserved")
# Unrelated rows must be byte-identical — a shrinking frame must never
# shift later merge indices onto the wrong rows.
for (u in c("unrelated-a", "unrelated-b", "unrelated-c")) {
  r <- drows_all[drows_all$hostname == u, ]
  expect_equal(nrow(r), 1L, paste(u, "row preserved"))
}
expect_equal(drows_all$bmc_ip[drows_all$hostname == "unrelated-a"],
             "10.0.0.1", "unrelated-a bmc untouched")
drows <- read.csv(dupcsv, stringsAsFactors = FALSE, colClasses = "character",
                  check.names = FALSE)
expect_equal(sum(tolower(drows$hostname) == "rdsski01"), 1L,
             "one rdsski01 row remains")
surv <- drows[drows$hostname == "rdsski01", ]
expect_equal(surv$rack, "KH22", "placement carried onto live survivor")
expect_equal(surv$ru, "16", "RU carried onto live survivor")
expect_equal(surv$bmc_ip, "192.168.191.136", "survivor keeps live BMC key")
hb <- drows[drows$hostname == "hpctransfer1", ]
expect_equal(nrow(hb), 1L, "no duplicate hpctransfer1 row")
expect_equal(hb$bmc_ip, "192.168.191.206",
             "live BMC written into operator row")
expect_equal(hb$rack, "KH10", "operator rack preserved on dup merge")
expect_equal(hb$ru, "26", "operator RU preserved on dup merge")
cb <- drows[drows$hostname == "cobind01", ]
expect_equal(cb$bmc_ip, "10.0.0.50", "hostname-bind writes live BMC")
expect_equal(cb$rack, "KH30", "hostname-bind keeps operator placement")
# Projection must succeed — a surviving dup would trip the UNIQUE index.
cops_inventory_rows_refresh(dupcsv, con = con, force = TRUE)

# =============================================================================
# Placement predicate — BMC-bound inventory_rows placement only
# =============================================================================
cops_inventory_rows_refresh(csv, con = con, force = TRUE)
expect_true(cops_asset_is_racked("node-comp401", con),
            "BMC-bound row with rack+RU is a placement")
expect_true(!cops_asset_is_racked("node-comp500", con),
            "appended blank-placement row is not a placement")
pl <- cops_asset_placement("node-comp401", con)
expect_equal(pl$rack, "KH08", "placement rack via BMC key")
expect_equal(pl$ru, "20", "placement RU via BMC key")

# =============================================================================
# Unplaced row search — bounded picker for the placement editor
# =============================================================================
hits <- cops_inventory_unplaced_search("comp500", con = con)
expect_equal(nrow(hits), 1L, "unplaced search finds the appended row")
expect_equal(hits$hostname[1], "comp500", "search returns hostname")
hits2 <- cops_inventory_unplaced_search("10.0.9.7", con = con)
expect_equal(hits2$hostname[1], "pdu-7", "BMC search finds unplaced PDU row")
hits3 <- cops_inventory_unplaced_search("KH08", con = con)
expect_equal(nrow(hits3), 0L, "placed rows never surface in the picker")

# =============================================================================
# Dry run never writes
# =============================================================================
before <- paste(readLines(csv, warn = FALSE), collapse = "\n")
repd <- cops_inventory_live_sync(csv, dry_run = TRUE)
after <- paste(readLines(csv, warn = FALSE), collapse = "\n")
expect_equal(after, before, "dry_run leaves file identical")

cat("inventory live-truth tests: OK\n")
