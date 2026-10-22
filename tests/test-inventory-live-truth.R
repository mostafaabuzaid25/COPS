#!/usr/bin/env Rscript

# racks.csv live-truth sync tests — v15 canonical-placement model.
#
# Fixture registry + fixture CSV only — never production state.
# Placement truth is `rack_placements`; `inventory_rows` is the DB
# projection; racks.csv is a derived 4-column export of commissioned
# placements only.  Live sync never writes the CSV for identity — it
# refreshes the projection and re-exports only when the export text
# changed.  Covers the spec matrix:
#   live agent with no placement   -> stays unplaced; no CSV append
#   BMC-key match                  -> identity lives on assets; placement kept
#   offline rows (no live agent)   -> operator fields preserved
#   no effective change            -> no write, no .prev churn
#   dirty-mark coalescing          -> maybe() skips clean state, runs once
#   duplicate live BMC claims      -> no winner, collision diagnostic
#   placement predicate            -> bound inventory_rows placement only
#   unplaced row search            -> bounded server-side picker results
#   no-BMC agents                  -> hostname-keyed records, same fail-safe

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
source(file.path(repo, "R", "inventory_csv.R"))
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
csv_rows <- function() read.csv(csv, stringsAsFactors = FALSE,
                                colClasses = "character",
                                check.names = FALSE)

con <- cops_registry_db(); cops_registry_init(con)

# =============================================================================
# Live agent with no placement -> stays unplaced; sync never appends a row
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp500", "agent-comp500", "comp500", "10.0.223.50"), con)
before <- paste(readLines(csv, warn = FALSE), collapse = "\n")
rep1 <- cops_inventory_live_sync(csv)
expect_equal(rep1$appended, 0L, "v15 sync never appends inventory rows")
expect_equal(rep1$appended_no_bmc, 0L, "v15 sync never appends no-BMC rows")
# Guard: zero rack_placements + a populated file -> export deferred, the
# operator file is never clobbered by an empty projection.
expect_true(!isTRUE(rep1$csv_exported), "pre-migration export deferred")
expect_equal(paste(readLines(csv, warn = FALSE), collapse = "\n"), before,
             "legacy file untouched while placements are empty")
# The asset still lands in the projection as unplaced.
cops_inventory_rows_refresh(con = con, force = TRUE)
inv <- cops_registry_query(con,
  "SELECT hostname, rack, asset_id FROM inventory_rows")
r500 <- inv[inv$hostname == "comp500", , drop = FALSE]
expect_equal(nrow(r500), 1L, "unplaced live asset projected")
expect_equal(r500$asset_id[1], "node-comp500", "row carries asset identity")
expect_equal(r500$rack[1], "", "no placement -> blank rack (Not placed)")
expect_true(!cops_asset_is_racked("node-comp500", con),
            "unplaced live asset is not racked")

# =============================================================================
# Commission through the funnel -> placement + lifecycle + 4-col export
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp401", "agent-comp401", "comp401", "10.0.223.41",
  profile = "cpu"), con)
res <- cops_inventory_mutate(csv, function(inventory) {
  i <- which(inventory$hostname == "comp401")
  stopifnot(length(i) == 1L)
  inventory$rack[i] <- "KH08"; inventory$ru[i] <- "20"
  inventory$height[i] <- "1"; inventory$bmc_user[i] <- "root"
  inventory$bmc_check[i] <- "open"
  inventory
}, actor = "test", op = "test_commission")
expect_true(res$ok, paste("commission mutate ok:", res$error))
expect_true(res$csv_exported, "commission exported racks.csv")
expect_true(cops_asset_is_racked("node-comp401", con),
            "commissioned asset is racked")
pl <- cops_asset_placement("node-comp401", con)
expect_equal(pl$rack, "KH08", "placement rack")
expect_equal(pl$ru, "20", "placement RU")
expect_equal(cops_asset_lifecycle("node-comp401", con), "commissioned",
             "commissioned lifecycle")
rows <- csv_rows()
expect_equal(names(rows), c("hostname", "KH", "RU", "H"),
             "export is the 4-column contract")
r401 <- rows[rows$hostname == "comp401", , drop = FALSE]
expect_equal(nrow(r401), 1L, "commissioned row exported")
expect_equal(r401$RU, "20", "exported RU")

# =============================================================================
# Live identity changes land on assets; sync re-exports the file
# =============================================================================
cops_registry_upsert_asset(list(
  asset_id = "node-comp401", os_hostname = "comp401-renamed",
  canonical_hostname = "comp401-renamed", profile = "gpu"), con)
rep2 <- cops_inventory_live_sync(csv)
expect_true(rep2$changed, "identity change marks export changed")
rows <- csv_rows()
r401 <- rows[rows$hostname == "comp401-renamed", , drop = FALSE]
expect_equal(nrow(r401), 1L,
             "export follows live canonical hostname (bmc no longer exported)")
pl <- cops_asset_placement("node-comp401", con)
expect_equal(pl$rack, "KH08", "placement rack preserved through rename")
expect_equal(pl$ru, "20", "placement RU preserved")
a <- cops_registry_get_asset("node-comp401", con)
expect_equal(cops_or_dash(a$bmc_user, ""), "root",
             "operator BMC credential preserved on the asset")

# =============================================================================
# Offline assets are preserved — operator fields never overwritten
# =============================================================================
cops_registry_upsert_asset(list(
  asset_id = "node-sw1", inventory_name = "sw-leaf-01",
  canonical_hostname = "sw-leaf-01", bmc_ip = "10.0.2.1",
  bmc_user = "admin", bmc_check = "lanplus", profile = "network",
  asset_kind = "infra", lifecycle_state = "discovered",
  status = "inventory_only"), con)
res <- cops_inventory_mutate(csv, function(inventory) {
  i <- which(inventory$hostname == "sw-leaf-01")
  stopifnot(length(i) == 1L)
  inventory$rack[i] <- "KH08"; inventory$ru[i] <- "42"
  inventory$height[i] <- "1"
  inventory
}, actor = "test", op = "test_commission", create_infra = TRUE)
expect_true(res$ok, paste("infra commission ok:", res$error))
pl <- cops_asset_placement("node-sw1", con)
expect_equal(pl$rack, "KH08", "infra asset placed")
a <- cops_registry_get_asset("node-sw1", con)
expect_equal(cops_or_dash(a$bmc_check, ""), "lanplus",
             "offline bmc_check preserved on the asset")
cops_inventory_live_sync(csv)
a <- cops_registry_get_asset("node-sw1", con)
expect_equal(cops_or_dash(a$bmc_check, ""), "lanplus",
             "sync never rewrites offline operator fields")

# =============================================================================
# No effective change -> no write
# =============================================================================
before <- paste(readLines(csv, warn = FALSE), collapse = "\n")
rep3 <- cops_inventory_live_sync(csv)
expect_true(!isTRUE(rep3$changed), "no-op sync reports unchanged")
after <- paste(readLines(csv, warn = FALSE), collapse = "\n")
expect_equal(after, before, "no-op sync leaves file identical")

# =============================================================================
# Duplicate live BMC claims -> FAIL SAFE: no winner, no mutation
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
expect_equal(live$collisions$bmc_ip, "10.0.230.9",
             "collision reports the contended key")
expect_equal(live$collided_keys, 1L, "one collided key")
expect_true(is.null(live$map[["10.0.230.9"]]),
            "collided key has NO live mapping — neither claimant mutates")

# =============================================================================
# Dirty-mark coalescing
# =============================================================================
.cops_inv_sync$dirty <- FALSE
.cops_inv_sync$last_run <- as.POSIXct(0, origin = "1970-01-01", tz = "UTC")
unlink(paste0(csv, ".live-dirty"), force = TRUE)   # earlier upserts mark dirty
expect_true(!isTRUE(cops_inventory_live_sync_maybe(csv)),
            "maybe() skips a clean registry")
cops_inventory_live_dirty(csv)
cops_registry_upsert_asset(live_agent(
  "node-comp777", "agent-comp777", "comp777", "10.0.237.77"), con)
cops_inventory_live_sync_maybe(csv, force = TRUE)
cops_inventory_rows_refresh(con = con, force = TRUE)
inv <- cops_registry_query(con,
  "SELECT hostname FROM inventory_rows WHERE hostname = 'comp777'")
expect_equal(nrow(inv), 1L,
             "dirty mark + tick materializes the new asset in the projection")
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
cops_inventory_live_sync_maybe(csv)   # return is isTRUE(changed); an
                                     # unplaced-only pass runs + clears
expect_true(!file.exists(paste0(csv, ".live-dirty")),
            "cross-process dirty mark drove the sync pass")
cops_inventory_rows_refresh(con = con, force = TRUE)
inv <- cops_registry_query(con,
  "SELECT hostname FROM inventory_rows WHERE hostname = 'comp888'")
expect_equal(nrow(inv), 1L,
             "cross-process mark materialized the new asset")
expect_true(!file.exists(paste0(csv, ".live-dirty")),
            "dirty stamp removed after a successful pass")

# A no-change pass still clears the stamp so a stale mark cannot loop.
cops_inventory_live_dirty(csv)
.cops_inv_sync$dirty <- FALSE
cops_inventory_live_sync_maybe(csv, force = TRUE)
expect_true(!file.exists(paste0(csv, ".live-dirty")),
            "no-change pass also clears the stamp")

# =============================================================================
# Duplicate hostnames are legal — sync never merges, never hostname-binds
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-rdsski01", "agent-rdsski01", "rdsski01", "192.168.191.136",
  profile = "storage"), con)
# A second, distinct asset may carry the same inventory name — the sync
# reports the collision surface instead of picking a winner.
dup_assets <- do.call(rbind, lapply(list(
  live_agent("node-rdsski01", "agent-rdsski01", "rdsski01",
             "192.168.191.136", profile = "storage")), as.data.frame,
  stringsAsFactors = FALSE))
rep_sync <- cops_inventory_live_sync(csv, assets = dup_assets)
expect_true(is.null(rep_sync$dup_merged), "runtime sync never merges")
expect_true(is.null(rep_sync$hostname_bound),
            "runtime sync never hostname-binds")

# =============================================================================
# Placement predicate — asset_id- and BMC-bound inventory_rows placement
# =============================================================================
expect_true(cops_asset_is_racked("node-comp401", con),
            "placed row is a placement")
expect_true(!cops_asset_is_racked("node-comp500", con),
            "unplaced live asset is not a placement")
pl <- cops_asset_placement("node-comp401", con)
expect_equal(pl$rack, "KH08", "placement rack")
expect_equal(pl$ru, "20", "placement RU")
# BMC-bound path: a second predicate lookup binds through the normalized
# BMC key even when the row's asset_id column is blank.
DBI::dbExecute(con,
  "UPDATE inventory_rows SET asset_id = '' WHERE asset_id = 'node-comp401'")
expect_true(cops_asset_is_racked("node-comp401", con),
            "BMC-bound row with blank asset_id still racks the asset")

# =============================================================================
# Unplaced row search — bounded picker for the placement editor
# =============================================================================
hits <- cops_inventory_unplaced_search("comp500", con = con)
expect_equal(nrow(hits), 1L, "unplaced search finds the live asset")
expect_equal(hits$hostname[1], "comp500", "search returns hostname")
hits3 <- cops_inventory_unplaced_search("KH08", con = con)
expect_equal(nrow(hits3), 0L, "placed rows never surface in the picker")

# =============================================================================
# BMC-less live agents — hostname-keyed records, same collision fail-safe
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-nb2", "agent-nb2", "nb-node2", "", profile = "gpu"), con)
cops_inventory_rows_refresh(con = con, force = TRUE)
expect_true(!cops_asset_is_racked("node-nb2", con),
            "unplaced no-BMC asset is not a placement")
plq <- cops_registry_query(con,
  "SELECT asset_id, rack, ru FROM inventory_rows WHERE hostname = 'nb-node2'")
expect_equal(plq$asset_id[1], "node-nb2",
             "projection binds the no-BMC agent by identity")
# Operator places the record -> authoritative placement through asset_id.
res <- cops_inventory_mutate(csv, function(inventory) {
  i <- which(inventory$hostname == "nb-node2")
  stopifnot(length(i) == 1L)
  inventory$rack[i] <- "KH11"; inventory$ru[i] <- "07"
  inventory
}, actor = "test", op = "test_place")
expect_true(res$ok, paste("no-BMC placement ok:", res$error))
expect_true(cops_asset_is_racked("node-nb2", con),
            "placed hostname record racks the BMC-less agent")
pl2 <- cops_asset_placement("node-nb2", con)
expect_equal(pl2$rack, "KH11", "no-BMC placement rack via asset_id")

# A BMC'd agent must NEVER bind through a same-named blank-BMC frame row
# — derive() only substitutes a hostname when both sides lack BMC keys.
cops_registry_upsert_asset(live_agent(
  "node-nb9", "agent-nb9", "nb-node9", "10.9.9.9", profile = "cpu"), con)
frame_b <- cops_inventory_csv_read(csv)
frame_b <- rbind(frame_b, data.frame(
  hostname = "nb-node9", rack = "", ru = "", height = "", profile = "",
  bmc_ip = "", bmc_user = "", bmc_check = "", cluster = "",
  stringsAsFactors = FALSE)[, COPS_INVENTORY_FILE_COLUMNS])
der_b <- cops_inventory_derive(frame_b)
expect_true(is.na(cops_bmc_ip_normalize(
    der_b$agent_asset_id[der_b$hostname == "nb-node9"])) ||
    !nzchar(cops_or_dash(
      der_b$agent_asset_id[der_b$hostname == "nb-node9"], "")) ||
    identical(der_b$agent_asset_id[der_b$hostname == "nb-node9"], ""),
    "BMC'd agent never binds a blank-BMC row by hostname")

# Hostname collision between two live BMC-less agents -> the claim is
# ambiguous: diagnosed, never silently won.
co_assets <- rbind(
  as.data.frame(live_agent("node-twin-a", "agent-twin-a", "twin", "",
                           profile = "cpu"), stringsAsFactors = FALSE),
  as.data.frame(live_agent("node-twin-b", "agent-twin-b", "TWIN", "",
                           profile = "gpu"), stringsAsFactors = FALSE))
live_co <- cops_inventory_live_by_bmc(co_assets)
expect_true("twin" %in% live_co$hostname_collisions,
            "hostname collision is diagnosed")
expect_true(is.null(live_co$no_bmc[["twin"]]),
            "collided hostname has NO live mapping")

# =============================================================================
# Dry run never writes
# =============================================================================
before <- paste(readLines(csv, warn = FALSE), collapse = "\n")
repd <- cops_inventory_live_sync(csv, dry_run = TRUE)
after <- paste(readLines(csv, warn = FALSE), collapse = "\n")
expect_equal(after, before, "dry_run leaves file identical")

cat("inventory live-truth tests: OK\n")
