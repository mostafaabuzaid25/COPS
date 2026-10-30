#!/usr/bin/env Rscript

# Targeted single-asset mutation tests — cops_inventory_mutate_asset()
# is the fast path of the canonical write service.  Same invariants as
# cops_inventory_mutate(): single lock, one transaction, placement
# truth in rack_placements, durable CSV outbox, targeted projection
# upsert, lifecycle/history parity, expected-revision conflicts.
#
# Fixture paths only — temp CSV + temp registry + temp audit log; never
# production state.

repo <- getwd()
tmp <- tempfile("cops-inv-fast-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "off001,KH01,10,1,cpu,10.0.0.10,root,open",
  "off002,KH01,12,2,storage,,,",
  "live001,KH02,20,1,cpu,10.0.0.20,root,open"), csv)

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
source(file.path(repo, "R", "inventory_edit.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))

COPS_RACKS_PATH <- csv

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)
expect_false <- function(x, message) expect(!isTRUE(x), message)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}

con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "as-live001", agent_id = "agent-live001",
  os_hostname = "live001", canonical_hostname = "live001",
  agent_bmc_ip = "10.0.0.20", profile = "cpu", status = "healthy",
  last_seen = cops_registry_now()), con)

# Seed the three file rows into the registry — same fixture bootstrap as
# test-inventory-edit.R (funnel seeds agent-less infra assets).
seed <- cops_inventory_mutate(csv, function(f) cops_inventory_csv_read(csv),
                              actor = "test", op = "test_seed",
                              create_infra = TRUE)
expect_true(seed$ok, "seed mutation succeeds")
aid_of <- function(hn) {
  r <- cops_registry_query(con,
    "SELECT asset_id FROM assets WHERE inventory_name = ? OR
           canonical_hostname = ? OR os_hostname = ?",
    list(hn, hn, hn))
  if (nrow(r)) r$asset_id[1] else NA_character_
}
placement_of <- function(aid)
  cops_registry_query(con,
    "SELECT rack, ru, height FROM rack_placements WHERE asset_id = ?",
    list(aid))
proj_of <- function(aid)
  cops_registry_query(con,
    "SELECT hostname, rack, ru, height, bmc_ip, asset_id
       FROM inventory_rows WHERE asset_id = ?", list(aid))

# =============================================================================
# 1. Hostname-bound targeted placement write — placement, projection, export.
# =============================================================================
aid <- aid_of("off001")
res <- cops_inventory_mutate_asset(csv,
  hostname = "off001",
  row = list(hostname = "off001", rack = "KH09", ru = "30", height = "2",
             profile = "gpu", bmc_ip = "10.0.0.10", bmc_user = "admin",
             bmc_check = "closed"),
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, paste("targeted save ok:", cops_or_dash(res$error, "")))
expect_true(res$csv_exported, "export drained")
expect_equal(res$asset_id, aid, "returns canonical asset_id")
expect_equal(res$placement$rack, "KH09", "returns placement")
expect_true(nzchar(cops_or_dash(res$revision, "")), "returns revision")
expect_true(!is.null(res$timings_ms), "timings instrumented")
pl <- placement_of(aid)
expect_equal(pl$rack, "KH09", "rack_placements written")
expect_equal(pl$ru, 30L, "ru written")
expect_equal(pl$height, 2L, "height written")
pj <- proj_of(aid)
expect_equal(pj$rack, "KH09", "projection row updated")
expect_equal(pj$ru, "30", "projection ru")
a <- cops_registry_get_asset(aid, con)
expect_equal(cops_or_dash(a$profile, ""), "gpu", "profile write-through")
expect_equal(cops_or_dash(a$bmc_user, ""), "admin", "bmc_user write-through")
expect_equal(cops_or_dash(a$lifecycle_state, ""), "commissioned",
             "lifecycle commissioned")
frame <- cops_inventory_csv_read(csv)
r <- frame[frame$hostname == "off001", ]
expect_equal(r$rack, "KH09", "racks.csv export carries new rack")
expect_equal(r$ru, "30", "racks.csv export carries new ru")

# =============================================================================
# 2. Expected-value check — the revision contract.
# =============================================================================
cur <- .cops_inventory_record(con, aid)
res <- cops_inventory_mutate_asset(csv,
  asset_id = aid,
  row = list(hostname = "off001", rack = "KH09", ru = "30", height = "2",
             profile = "gpu"),
  expected = list(rack = "KH01", ru = "10"),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "stale expected values refuse the write")
expect_true(startsWith(res$error, "CONFLICT: row changed since opened"),
            paste("conflict prefix, got:", res$error))
pl <- placement_of(aid)
expect_equal(pl$rack, "KH09", "conflict leaves placement untouched")

res <- cops_inventory_mutate_asset(csv,
  asset_id = aid,
  row = list(hostname = "off001", rack = "KH09", ru = "30", height = "2",
             profile = "gpu"),
  expected = list(rack = "KH09", ru = "30"),
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, "matching expected values write")

# =============================================================================
# 3. must_create — the add-path duplicate contract; create_infra seeds.
# =============================================================================
res <- cops_inventory_mutate_asset(csv,
  hostname = "OFF001", must_create = TRUE,
  row = list(hostname = "OFF001", rack = "KH01", ru = "5"),
  actor = "test", op = "inventory_row_save", create_infra = TRUE)
expect_false(res$ok, "duplicate hostname refused (case-insensitive)")
expect_equal(res$error, "CONFLICT: hostname already exists",
             "duplicate contract message")

res <- cops_inventory_mutate_asset(csv,
  hostname = "new-node-01", must_create = TRUE,
  row = list(hostname = "new-node-01", rack = "KH03", ru = "7",
             height = "1", profile = "cpu", bmc_ip = "10.0.9.9",
             bmc_user = "root", bmc_check = "open"),
  actor = "test", op = "inventory_row_save", create_infra = TRUE)
expect_true(res$ok, "fresh row seeds an agent-less asset")
a_new <- cops_registry_get_asset(res$asset_id, con)
expect_equal(cops_or_dash(a_new$asset_kind, ""), "infra",
             "created asset is infra kind")
expect_equal(cops_or_dash(a_new$inventory_name, ""), "new-node-01",
             "inventory name recorded")
frame <- cops_inventory_csv_read(csv)
expect_true("new-node-01" %in% frame$hostname, "export gained the row")

# =============================================================================
# 4. Rename semantics — infra renames; server rename refused.
# =============================================================================
res <- cops_inventory_mutate_asset(csv,
  hostname = "new-node-01",
  row = list(hostname = "renamed-01", rack = "KH03", ru = "7",
             height = "1", profile = "cpu"),
  actor = "test", op = "inventory_edit_ru")
expect_true(res$ok, "infra rename allowed")
a_new <- cops_registry_get_asset(res$asset_id, con)
expect_equal(cops_or_dash(a_new$canonical_hostname, ""), "renamed-01",
             "canonical renamed")

res <- cops_inventory_mutate_asset(csv,
  hostname = "live001",
  row = list(hostname = "live-renamed", rack = "KH02", ru = "20",
             height = "1", profile = "cpu"),
  actor = "test", op = "inventory_edit_ru")
expect_false(res$ok, "server rename refused")
expect_true(grepl("agent-owned", res$error),
            paste("agent-owned message, got:", res$error))

# Rename into a claimed hostname conflicts.
res <- cops_inventory_mutate_asset(csv,
  hostname = "renamed-01",
  row = list(hostname = "off002", rack = "KH03", ru = "7"),
  actor = "test", op = "inventory_edit_ru")
expect_false(res$ok, "rename into claimed hostname refused")
expect_true(startsWith(res$error, "CONFLICT"), "conflict prefix")

# =============================================================================
# 5. BMC discipline — clash across assets; agent-reported conflict.
# =============================================================================
res <- cops_inventory_mutate_asset(csv,
  hostname = "off002",
  row = list(hostname = "off002", rack = "KH01", ru = "12", height = "2",
             profile = "storage", bmc_ip = "10.0.0.20"),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "BMC claimed by another asset refused")
expect_true(grepl("already claimed", res$error),
            paste("claim message, got:", res$error))

res <- cops_inventory_mutate_asset(csv,
  asset_id = "as-live001",
  row = list(hostname = "live001", rack = "KH02", ru = "20", height = "1",
             profile = "cpu", bmc_ip = "10.9.9.9"),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "row cell cannot contradict agent-reported BMC")
expect_true(grepl("conflicts with the agent-reported|conflicts with agent",
                  res$error), paste("agent-BMC message, got:", res$error))

# Explicit blank clears the operator assignment, never the agent fact.
res <- cops_inventory_mutate_asset(csv,
  hostname = "off001",
  row = list(hostname = "off001", rack = "KH09", ru = "30", height = "2",
             profile = "gpu", bmc_ip = ""),
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, "blank bmc cell accepted")
a <- cops_registry_get_asset(aid, con)
expect_equal(cops_or_dash(a$bmc_ip_assigned, ""), "",
             "operator assignment cleared")

# =============================================================================
# 6. Placement validation — overlap, parked lifecycle, rack capacity.
# =============================================================================
res <- cops_inventory_mutate_asset(csv,
  hostname = "off002",
  row = list(hostname = "off002", rack = "KH09", ru = "30", height = "1",
             profile = "storage"),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "RU overlap refused")
expect_true(grepl("overlaps", res$error), paste("overlap msg:", res$error))

cops_registry_upsert_asset(list(
  asset_id = "as-parked", canonical_hostname = "parked001",
  inventory_name = "parked001", asset_kind = "infra",
  lifecycle_state = "retired", status = "inventory_only"), con)
res <- cops_inventory_mutate_asset(csv,
  hostname = "parked001",
  row = list(hostname = "parked001", rack = "KH05", ru = "1",
             height = "1", profile = "cpu"),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "parked lifecycle refuses placement")
expect_true(grepl("recommission", res$error),
            paste("parked message, got:", res$error))

cops_registry_exec(con,
  "INSERT OR REPLACE INTO racks (rack, height, created_at, updated_at)
   VALUES ('KHCAP', 4, ?, ?)",
  list(cops_registry_now(), cops_registry_now()))
res <- cops_inventory_mutate_asset(csv,
  hostname = "off002",
  row = list(hostname = "off002", rack = "KHCAP", ru = "40",
             height = "1", profile = "storage"),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "placement beyond registered rack height refused")
expect_true(grepl("exceeds registered", res$error),
            paste("capacity message, got:", res$error))
res <- cops_inventory_mutate_asset(csv,
  hostname = "off002",
  row = list(hostname = "off002", rack = "KHCAP", ru = "4",
             height = "1", profile = "storage"),
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, "placement within registered height accepted")

# =============================================================================
# 7. Unplace + remove semantics.
# =============================================================================
res <- cops_inventory_mutate_asset(csv,
  hostname = "off002",
  row = list(hostname = "off002", rack = "", ru = "",
             profile = "storage"),
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, "blank placement unplaces")
expect_equal(nrow(placement_of(aid_of("off002"))), 0L,
             "placement deleted")
a2 <- cops_registry_get_asset(aid_of("off002"), con)
expect_equal(cops_or_dash(a2$lifecycle_state, ""), "discovered",
             "unplaced asset discovered")

res <- cops_inventory_mutate_asset(csv,
  hostname = "live001", remove = TRUE,
  actor = "test", op = "inventory_row_delete")
expect_true(res$ok, "live row removal ok")
a_live <- cops_registry_get_asset("as-live001", con)
expect_equal(cops_or_dash(a_live$lifecycle_state, ""), "discovered",
             "server+agent removal -> discovered, never decommissioned")
expect_equal(nrow(placement_of("as-live001")), 0L,
             "removal cleared placement")
frame <- cops_inventory_csv_read(csv)
expect_false("live001" %in% frame$hostname, "export dropped removed row")

res <- cops_inventory_mutate_asset(csv,
  hostname = "renamed-01", remove = TRUE,
  actor = "test", op = "inventory_row_delete")
expect_true(res$ok, "infra removal ok")
a_infra <- cops_registry_get_asset(res$asset_id, con)
expect_equal(cops_or_dash(a_infra$lifecycle_state, ""), "decommissioned",
             "infra removal -> decommissioned")

# =============================================================================
# 8. Live-bound save — identity fields re-assert from the record;
#    gained/lost live claims conflict.
# =============================================================================
live_keys <- cops_inventory_live_keys()
live_hosts <- cops_inventory_live_hosts()
res <- cops_inventory_mutate_asset(csv,
  hostname = "live001", bmc_ip = "10.0.0.20",
  row = list(hostname = "spoofed", rack = "KH11", ru = "5", height = "3",
             profile = "storage", bmc_ip = "9.9.9.9",
             bmc_user = "operator-set", bmc_check = "closed"),
  live_bound = TRUE,
  expected = list(rack = "", ru = "", height = "",
                  bmc_user = "operator-set"),
  expected_fields = c("rack", "ru", "height"),
  live_keys = live_keys, live_hosts = live_hosts,
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, "live-bound save ok")
a_live <- cops_registry_get_asset("as-live001", con)
expect_equal(cops_or_dash(a_live$canonical_hostname, ""), "live001",
             "live hostname re-asserted, staged rename discarded")
expect_equal(cops_or_dash(a_live$profile, ""), "cpu",
             "live profile re-asserted")
expect_equal(cops_or_dash(a_live$bmc_user, ""), "operator-set",
             "operator credential field written")
expect_equal(cops_or_dash(a_live$bmc_check, ""), "closed",
             "operator bmc_check written")
pl <- placement_of("as-live001")
expect_equal(pl$rack, "KH11", "live placement written")

# Lost live claim -> CONFLICT.
res <- cops_inventory_mutate_asset(csv,
  hostname = "live001",
  row = list(hostname = "live001", rack = "KH11", ru = "5", height = "3",
             profile = "cpu"),
  live_bound = TRUE, live_keys = character(0),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "live-bound row that lost its claim refuses")
expect_true(grepl("no longer live-bound", res$error),
            paste("lost-claim message, got:", res$error))

# Gained live claim on an offline-snapshot row -> CONFLICT.
res <- cops_inventory_mutate_asset(csv,
  hostname = "live001",
  row = list(hostname = "live001", rack = "KH11", ru = "5", height = "3",
             profile = "cpu"),
  live_bound = FALSE, live_keys = live_keys,
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "offline snapshot of live row refuses")
expect_true(grepl("became live-bound", res$error),
            paste("gained-claim message, got:", res$error))

# =============================================================================
# 9. missing_conflict — the edit-path "row removed" contract.
# =============================================================================
res <- cops_inventory_mutate_asset(csv,
  hostname = "ghost-node",
  row = list(hostname = "ghost-node", rack = "KH01", ru = "1"),
  missing_conflict = TRUE,
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "missing edit target refused")
expect_true(startsWith(res$error, "CONFLICT: row removed"),
            paste("removed-row conflict, got:", res$error))

# =============================================================================
# 10. Projection dedupe fallback — colliding normalized BMC forces a full
#     refresh without a failed unique-index write.
# =============================================================================
cops_registry_upsert_asset(list(
  asset_id = "as-col-a", canonical_hostname = "col-a",
  inventory_name = "col-a", asset_kind = "infra",
  bmc_ip = "10.1.1.1", bmc_ip_assigned = "10.1.1.1",
  lifecycle_state = "commissioned", status = "inventory_only"), con)
cops_registry_upsert_asset(list(
  asset_id = "as-col-b", canonical_hostname = "col-b",
  inventory_name = "col-b", asset_kind = "infra",
  bmc_ip = "10.1.1.1", bmc_ip_assigned = "10.1.1.1",
  lifecycle_state = "commissioned", status = "inventory_only"), con)
.cops_placement_set_tx(con, "as-col-a", "KH07", 1, 1, "t", "t",
                       cops_registry_now(), queue_event = FALSE)
.cops_placement_set_tx(con, "as-col-b", "KH07", 2, 1, "t", "t",
                       cops_registry_now(), queue_event = FALSE)
cops_inventory_rows_refresh(con = con, force = TRUE)
res <- cops_inventory_mutate_asset(csv,
  asset_id = "as-col-a",
  row = list(hostname = "col-a", rack = "KH07", ru = "1", height = "1",
             profile = "cpu"),
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, "collision case still commits via full-refresh fallback")

# =============================================================================
# 11. asset_id-direct resolution + strict_bmc.
# =============================================================================
res <- cops_inventory_mutate_asset(csv,
  asset_id = aid,
  row = list(hostname = "off001", rack = "KH09", ru = "30", height = "2",
             profile = "gpu"),
  actor = "test", op = "inventory_row_save")
expect_true(res$ok, "asset_id-direct write ok")

res <- cops_inventory_mutate_asset(csv,
  hostname = "off001", strict_bmc = TRUE,
  row = list(hostname = "off001", rack = "KH09", ru = "30", height = "2",
             profile = "gpu", bmc_ip = "not-an-ip"),
  actor = "test", op = "inventory_commission")
expect_false(res$ok, "strict_bmc refuses invalid text")
expect_true(grepl("not a valid BMC IP", res$error),
            paste("strict message, got:", res$error))

# Unmatched without create_infra.
res <- cops_inventory_mutate_asset(csv,
  hostname = "ghost2",
  row = list(hostname = "ghost2", rack = "KH01", ru = "1"),
  actor = "test", op = "inventory_row_save")
expect_false(res$ok, "unmatched target refused without create_infra")
expect_true(grepl("unmatched:", res$error), paste("unmatched:", res$error))

cat("inventory fast-path mutation tests: OK\n")
