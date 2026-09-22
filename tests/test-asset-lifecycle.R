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
source(file.path(repo, "R", "profile_registry.R"))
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

# Retire: reconcile must NOT auto-recommission — explicit operation only.
cops_asset_retire(a$asset_id, actor = "tester", con = con)
a <- cops_registry_get_asset(a$asset_id, con)
expect_equal(cops_registry_str(a$lifecycle_state), "retired", "retired")
cops_inventory_reconcile(racks, actor = "tester", con = con)
a2 <- cops_registry_get_asset(a$asset_id, con)
expect(identical(a2$asset_id, a$asset_id) &&
         cops_registry_str(a2$lifecycle_state) == "retired",
       "retired asset stays retired through reconcile")
cops_asset_recommission(a$asset_id, actor = "tester", con = con)
a2 <- cops_registry_get_asset(a$asset_id, con)
expect(identical(a2$asset_id, a$asset_id) &&
         cops_registry_str(a2$lifecycle_state) == "active",
       "explicit recommission reuses durable asset_id")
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

# Central alert-scope exclusion set: parked (retired) assets contribute their
# names; alertable assets protect them.  Asset a is retired here, rogue-1 is
# live/alertable, node-b is an unobservable ghost — ghosts do NOT exclude.
excl <- cops_alert_excluded_names()
expect("node-a" %in% excl, "retired asset's names leave alert scope")
expect(!("rogue-node" %in% excl), "alertable asset's names stay in scope")
expect(!("node-b" %in% excl),
       "unobservable ghost must not suppress a same-named snapshot node")
excl_con <- cops_alert_excluded_names(con = con)
expect(identical(sort(excl), sort(excl_con)),
       "exclusion set is identical on a caller-supplied connection")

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

# --- G. Inventory ownership: an unmatched agent cannot self-commission ----
source(file.path(repo, "R", "rack_config.R"))
cops_agent_heartbeat(list(agent_id = "agent-new1", hostname = "node-new",
  addresses = list("10.9.9.9"), version = "1.0.0"))
new_asset <- cops_registry_get_asset(
  cops_registry_alias_lookup("node-new", con)$asset_id, con)
expect(!is.null(new_asset$asset_id), "unmatched agent registered")
csv_before <- readLines(Sys.getenv("COPS_RACKS"))
cops_inventory_frame(Sys.getenv("COPS_RACKS"))
csv_after <- readLines(Sys.getenv("COPS_RACKS"))
expect(identical(csv_before, csv_after),
       "unmatched live agent does NOT append to runtime racks.csv")
sc <- cops_asset_scope(cops_registry_get_asset(new_asset$asset_id, con))
expect(isTRUE(sc$unplaced), "unmatched live agent is UNPLACED")
expect(!isTRUE(sc$in_inventory), "unmatched agent not in_inventory")

# Explicit commissioning is the ONLY path into runtime inventory — the
# operator edits runtime racks.csv, reconcile commissions the asset.
cat("node-new,KH03,9,1,cpu,,root,open\n",
    file = Sys.getenv("COPS_RACKS"), append = TRUE)
cops_inventory_reconcile(cops_read_inventory(Sys.getenv("COPS_RACKS")),
                         actor = "operator", con = con)
sc2 <- cops_asset_scope(cops_registry_get_asset(new_asset$asset_id, con))
expect(isTRUE(sc2$in_inventory), "explicit commissioning works")

# --- H. compt340 -> comp340 regression (one asset, strong evidence) -------
racks340 <- data.frame(hostname = "compt340", rack = "KH03", ru = "4",
  height = "1", profile = "cpu", bmc_ip = "", bmc_user = "root",
  bmc_check = "open", stringsAsFactors = FALSE)
cops_inventory_reconcile(racks340, actor = "operator", con = con)
a340 <- cops_registry_get_asset(
  cops_registry_alias_lookup("compt340", con)$asset_id, con)
id340 <- a340$asset_id
# Strong identity evidence lands on the commissioned asset (BMC/serial
# discovery path) BEFORE the agent's OS hostname is known.
cops_registry_upsert_asset(list(asset_id = id340, serial = "SN340ABC",
  machine_id_hash = "mid-340", product_uuid = "pu-340"), con)
# The agent heartbeats first as comp340 (creates a stub), then correlates.
cops_agent_heartbeat(list(agent_id = "agent-340", hostname = "comp340",
  addresses = list("10.9.9.34"), version = "1.0.0"))
cops_correlate_agent_identity(list(
  agent_id = "agent-340", os = list(hostname = "comp340"),
  asset = list(machine_id_hash = "mid-340", serial = "SN340ABC",
               product_uuid = "pu-340"),
  agent = list(profile = "cpu")), con = con)
a340b <- cops_registry_get_asset(id340, con)
expect_equal(cops_registry_str(a340b$agent_id), "agent-340",
             "agent bound to the commissioned asset")
expect_equal(cops_registry_str(a340b$canonical_hostname), "comp340",
             "canonical hostname converges to agent OS name")
expect_equal(cops_registry_str(a340b$rack), "KH03", "placement kept")
expect_equal(cops_registry_str(a340b$ru), "4", "ru kept")
stub <- cops_registry_find_asset("os_hostname", "comp340", con)
stub <- stub[vapply(stub, function(x)
  !identical(x$asset_id, id340), logical(1))]
expect(length(stub) == 0L ||
         all(vapply(stub, function(x)
           cops_registry_str(x$status) == "merged", logical(1))),
       "no second live asset for comp340")
als340 <- cops_registry_aliases_for(id340, con)
expect("compt340" %in% tolower(als340$alias), "compt340 remains an alias")

# --- I. Alias ownership -----------------------------------------------------
cops_registry_upsert_asset(list(asset_id = "asset-x", status = "inventory_only"), con)
cops_registry_upsert_asset(list(asset_id = "asset-y", status = "inventory_only"), con)
cops_registry_add_alias("asset-x", "10.0.0.20", "agent-identity",
                        "authoritative", con, kind = "ip")
# Weak competing claim stays inactive; ownership does not jump.
cops_registry_add_alias("asset-y", "10.0.0.20", "heartbeat",
                        "discovered", con, kind = "ip", verified = 0L)
lk <- cops_registry_alias_lookup("10.0.0.20", con)
expect_equal(lk$asset_id, "asset-x", "weak claim cannot steal active alias")
yl <- cops_registry_aliases_for("asset-y", con)
expect(any(yl$alias == "10.0.0.20" & yl$active == 0L),
       "weak claim recorded inactive")
# Strong claim transfers ownership; history preserved on both sides.
cops_registry_add_alias("asset-y", "10.0.0.20", "agent-identity",
                        "authoritative", con, kind = "ip", verified = 1L)
lk2 <- cops_registry_alias_lookup("10.0.0.20", con)
expect_equal(lk2$asset_id, "asset-y", "strong verified claim transfers alias")
xh <- cops_asset_history("asset-x", con)
yh <- cops_asset_history("asset-y", con)
expect("alias_released" %in% xh$change_type, "release journaled")
expect("alias_transferred" %in% yh$change_type, "transfer journaled")
# Same-owner refresh is idempotent — no duplicate active rows.
cops_registry_add_alias("asset-y", "10.0.0.20", "heartbeat",
                        "authoritative", con, kind = "ip")
expect(sum(cops_registry_aliases_for("asset-y", con)$alias == "10.0.0.20" &
           cops_registry_aliases_for("asset-y", con)$active == 1L) <= 1L,
       "no duplicate active alias rows")

# --- J. Retirement ----------------------------------------------------------
cops_asset_retire(id340, actor = "operator", con = con)
r340 <- cops_registry_get_asset(id340, con)
expect_equal(cops_registry_str(r340$lifecycle_state), "retired", "retired")
# Reconcile with the row still present: no auto-recommission.
cops_inventory_reconcile(racks340, actor = "operator", con = con)
r340 <- cops_registry_get_asset(id340, con)
expect_equal(cops_registry_str(r340$lifecycle_state), "retired",
             "retired asset does not auto-recommission")
expect(isTRUE(as.integer(r340$in_inventory) == 0L),
       "retired asset stays out of in_inventory")
expect(isTRUE(as.integer(r340$inventory_present) == 1L),
       "retired-but-present inconsistency is detectable")
expect(isTRUE(cops_asset_scope(r340)$retired_in_inventory),
       "scope flags RETIRED/INVENTORY PRESENT")
# Heartbeat on a retired asset writes no active lifecycle history.
h_n <- nrow(cops_asset_history(id340, con))
cops_agent_heartbeat(list(agent_id = "agent-340", hostname = "comp340x",
  addresses = list("10.9.9.34"), version = "1.0.0"))
r340 <- cops_registry_get_asset(id340, con)
expect_equal(cops_registry_str(r340$lifecycle_state), "retired",
             "retired heartbeat does not reactivate")
h340 <- cops_asset_history(id340, con)
expect(!any(h340$lifecycle_state == "active" &
            h340$change_type == "hostname_changed" &
            seq_len(nrow(h340)) > h_n),
       "retired heartbeat writes no active lifecycle event")
# Explicit recommission only.
jid <- cops_asset_recommission(id340, actor = "operator", con = con)
expect(!is.null(jid), "explicit recommission returns a job id")
r340 <- cops_registry_get_asset(id340, con)
expect_equal(cops_registry_str(r340$lifecycle_state), "active",
             "recommission reactivates")

# --- K. Serial correlation + generic guard ----------------------------------
expect(!cops_serial_is_strong("To Be Filled By O.E.M."), "generic serial rejected")
expect(!cops_serial_is_strong("000000"), "zero serial rejected")
expect(cops_serial_is_strong("SN340ABC"), "real serial accepted")
racks_s <- data.frame(hostname = "node-ser", rack = "KH03", ru = "7",
  height = "1", profile = "cpu", bmc_ip = "", bmc_user = "root",
  bmc_check = "open", stringsAsFactors = FALSE)
cops_inventory_reconcile(racks_s, con = con)
sid <- cops_registry_alias_lookup("node-ser", con)$asset_id
cops_registry_upsert_asset(list(asset_id = sid, serial = "SN-SER-1"), con)
cops_correlate_agent_identity(list(
  agent_id = "agent-ser", os = list(hostname = "othername"),
  asset = list(serial = "SN-SER-1")), con = con)
expect_equal(cops_registry_str(cops_registry_get_asset(sid, con)$agent_id),
             "agent-ser", "serial correlates agent to commissioned asset")

# --- L. Temporal invariants ---------------------------------------------------
open_rows <- cops_registry_query(con,
  "SELECT asset_id, COUNT(*) n FROM asset_history
    WHERE valid_to IS NULL GROUP BY asset_id")
expect(all(open_rows$n == 1L), "exactly one open history row per asset")
h_n2 <- nrow(cops_asset_history(sid, con))
cops_inventory_reconcile(racks_s, con = con)
expect_equal(nrow(cops_asset_history(sid, con)), h_n2,
             "repeated reconcile is idempotent — no new history")
# Removal closes the open row.
racks_removed <- racks_s[racks_s$hostname != "node-ser", , drop = FALSE]
cops_inventory_reconcile(racks_removed, con = con)
srow <- cops_registry_get_asset(sid, con)
expect(isTRUE(as.integer(srow$in_inventory) == 0L), "removal flagged")
open_s <- cops_registry_query(con,
  "SELECT COUNT(*) n FROM asset_history
    WHERE asset_id = ? AND valid_to IS NULL", list(sid))$n
expect(open_s <= 1L, "no overlapping open history windows")

# --- M. Job log sanitization --------------------------------------------------
cops_job_journal_write(list(id = "j-sec", job_id = "j-sec", type = "test",
  target = "n", command = "T", status = "done", state = "done",
  message = "connect with token=abc123secrettoken failed",
  log = "Authorization: Bearer abc.def.ghi password=hunter2 repo-repo-deadbeef42",
  created_at = Sys.time(), started_at = Sys.time(),
  updated_at = Sys.time(), finished_at = Sys.time()))
jj <- cops_job_history(10L)
jsec <- Filter(function(j) identical(j$id, "j-sec"), jj)[[1]]
expect(!grepl("hunter2", jsec$log, fixed = TRUE), "password redacted")
expect(!grepl("abc.def.ghi", jsec$log, fixed = TRUE), "bearer redacted")
expect(!grepl("abc123secrettoken", jsec$message, fixed = TRUE),
       "token field redacted")
expect(!grepl("repo-deadbeef42", jsec$log, fixed = TRUE), "repo key redacted")
# Parent rollup: failed + timeout + cancelled children fail the parent.
cops_job_journal_write(list(id = "p-2", type = "agent", target = "fleet",
  command = "BULK", status = "running", state = "running",
  created_at = Sys.time(), started_at = Sys.time(), updated_at = Sys.time()))
for (k in c("done", "failed", "timeout", "cancelled"))
  cops_job_journal_write(list(id = paste0("k-", k), parent_job_id = "p-2",
    type = "agent", target = k, status = k, state = k, progress = 1,
    created_at = Sys.time(), started_at = Sys.time(),
    updated_at = Sys.time(), finished_at = Sys.time()))
roll2 <- cops_job_parent_rollup("p-2")
expect(!identical(roll2$status, "done"),
       "parent with failed/timeout/cancelled children is never DONE")

# --- M2. JSONL journal import into the SQLite job store -----------------------
jl <- cops_job_journal_path()
cat(jsonlite::toJSON(list(
    id = "j-legacy", job_id = "j-legacy", type = "agent", target = "node-a",
    command = "LEGACY", status = "done", state = "done", progress = 1,
    created_at = "2024-01-01T00:00:00Z", started_at = "2024-01-01T00:00:00Z",
    updated_at = "2024-01-01T00:00:01Z", finished_at = "2024-01-01T00:00:01Z"),
  auto_unbox = TRUE), "\n", file = jl, append = TRUE)
jcon <- cops_job_db()
DBI::dbExecute(jcon, "DELETE FROM job_meta WHERE key = 'jsonl_imported'")
cops_job_store_import_jsonl(jcon)
imp <- Filter(function(j) identical(j$id, "j-legacy"), cops_job_history(500L))
expect(length(imp) == 1L && identical(imp[[1]]$status, "done"),
       "legacy JSONL journal imports into the SQLite store")
expect(!file.exists(jl) && file.exists(paste0(jl, ".imported")),
       "imported JSONL journal is renamed, not deleted")
# Re-import is a no-op: the flag guards it even if the file reappears.
DBI::dbExecute(jcon, "INSERT OR REPLACE INTO jobs (id, status) VALUES ('j-legacy', 'imported-once')")
cops_job_store_import_jsonl(jcon)
imp2 <- Filter(function(j) identical(j$id, "j-legacy"), cops_job_history(500L))
expect(identical(imp2[[1]]$status, "imported-once"),
       "the jsonl_imported flag prevents a second import")
DBI::dbDisconnect(jcon)

# --- N. Fresh DB skips obsolete tables; old DBs keep them -------------------
db2 <- tempfile(fileext = ".sqlite")
con2 <- DBI::dbConnect(RSQLite::SQLite(), db2)
cops_registry_init(con2)
tbls <- DBI::dbListTables(con2)
expect(!"identity_conflicts" %in% tbls, "fresh DB: no identity_conflicts")
expect(!"compat_fallbacks" %in% tbls, "fresh DB: no compat_fallbacks")
# Simulated legacy DB keeps its tables through init.
DBI::dbExecute(con2, "CREATE TABLE identity_conflicts (id INTEGER)")
DBI::dbExecute(con2, "CREATE TABLE compat_fallbacks (id INTEGER)")
cops_registry_init(con2)
expect(all(c("identity_conflicts", "compat_fallbacks") %in%
           DBI::dbListTables(con2)),
       "existing obsolete tables preserved on upgrade")
DBI::dbDisconnect(con2)

cops_registry_close(con)
cat("asset lifecycle tests: OK\n")
