#!/usr/bin/env Rscript

# racks.csv authority contract tests — v15 canonical-placement model.
#
# The REGISTRY is the canonical inventory:
#   * placement truth is `rack_placements`; `inventory_rows` is the DB
#     projection; racks.csv is a derived 4-column export;
#   * the ONLY binding between an inventory row and a live agent is the
#     normalized in-band BMC IP (or the projected asset_id) — never
#     hostname/alias/fqdn/slurm;
#   * live truth owns hostname / agent_bmc_ip / runtime profile — the
#     coalesced cops_inventory_live_sync pass re-exports the file only
#     when its content changes; it never appends rows;
#   * the operator owns rack / ru / height / bmc_user / bmc_check —
#     sync never touches them;
#   * offline/manual rows are preserved;
#   * a live agent with no placement is simply an unplaced asset —
#     "Not placed" is an absence of rack_placements, not a CSV row;
#   * runtime READS (cops_inventory_frame) never write the file — the
#     mutate funnel is the only writer.

repo <- getwd()
tmp <- tempfile("cops-inventory-sync-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
# Legacy 9-column file (with `type`) — canonical reads tolerate it;
# only the funnel/export path emits the 4-column contract.
csv_lines <- c(
  "hostname,rack,ru,height,type,profile,bmc_ip,bmc_user,bmc_check",
  "node340,RACK-01,24,1,CPU,,10.0.1.40,root,lanplus",
  "node341,RACK-01,23,1,CPU,cpu,10.0.1.41,root,lanplus",
  "node342,RACK-01,22,1,CPU,compute,10.0.1.99,root,lanplus",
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
source(file.path(repo, "R", "inventory_csv.R"))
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
  asset_id = "node-sync0001", agent_id = "agent-node340",
  inventory_name = "node340", os_hostname = "node340",
  canonical_hostname = "node340", agent_bmc_ip = "10.0.1.40",
  profile = "gpu", status = "healthy",
  last_seen = cops_registry_now()), con)
# An OFFLINE agent — stale last_seen, ignored by live diagnostics.
cops_registry_upsert_asset(list(
  asset_id = "node-offline1", agent_id = "agent-dead99",
  inventory_name = "dead99", os_hostname = "dead99",
  canonical_hostname = "dead99", agent_bmc_ip = "10.0.9.99",
  profile = "gpu", status = "healthy",
  last_seen = format(Sys.time() - 7200, "%Y-%m-%dT%H:%M:%SZ",
                     tz = "UTC")), con)
# A live agent bound by BMC key 10.0.1.99 — its canonical hostname is
# node342 at registration; the row binds by BMC key, never hostname.
cops_registry_upsert_asset(list(
  asset_id = "node-alias001", agent_id = "agent-node342",
  os_hostname = "node342", canonical_hostname = "node342",
  agent_bmc_ip = "10.0.1.99",
  profile = "gpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

# Seed placements into the registry — the funnel treats the frame as
# desired state; rows for unknown hostnames become infra assets.
seed <- cops_inventory_mutate(csv, function(f) cops_inventory_csv_read(csv),
                              actor = "test", op = "test_seed",
                              create_infra = TRUE)
stopifnot(isTRUE(seed$ok))

frame <- cops_inventory_frame(csv, mutate = TRUE)
expect(!is.null(frame) && nrow(frame) >= 5L, "inventory frame loads")
expect_equal(frame$profile[frame$hostname == "node340"], "gpu",
             "agent profile shows in the derived frame")
expect_equal(frame$agent_asset_id[frame$bmc_ip == "10.0.1.99"],
             "node-alias001",
             "BMC key binds the row regardless of hostname")
expect_equal(frame$hostname[frame$bmc_ip == "10.0.1.99"], "node342",
             "frame carries the live canonical hostname")
expect_equal(frame$rack[frame$hostname == "node342"], "RACK-01",
             "operator rack survives binding")

# THE CORE CONTRACT: reads/maintenance never write the file.
expect_identical <- function(a, b, msg) expect(identical(a, b), msg)
file_now <- paste(readLines(csv, warn = FALSE), collapse = "\n")
frame2 <- cops_inventory_frame(csv, mutate = TRUE)
expect_identical(paste(readLines(csv, warn = FALSE), collapse = "\n"),
                 file_now, "inventory reads never rewrite racks.csv")

# Offline agent is ignored: no placement, nothing mutated by reads.
expect(!cops_asset_is_racked("node-offline1"),
       "offline agent does not self-place")

# Lifecycle mirror still binds rows to assets (registry runtime state).
con <- cops_registry_db(); cops_registry_init(con)
a340 <- cops_registry_find_asset("inventory_name", "node340", con)
cops_registry_close(con)
expect(length(a340) >= 1L &&
       isTRUE(as.integer(a340[[1]]$in_inventory) == 1L),
       "lifecycle mirror marks the row in-inventory in the registry")

# Idempotent read stability: repeated loads never touch the file.
mtime1 <- file.info(csv)$mtime
Sys.sleep(0.05)
frame3 <- cops_inventory_frame(csv, mutate = TRUE)
expect(identical(file.info(csv)$mtime, mtime1),
       "reload never rewrites racks.csv")

# -----------------------------------------------------------------------------
# Live sync: refreshes the projection; re-exports ONLY the commissioned
# 4-column contract when the text actually changed.  No appends.
# -----------------------------------------------------------------------------
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "node-selfreg1", agent_id = "agent-node555",
  inventory_name = "node555", os_hostname = "node555",
  canonical_hostname = "node555", agent_bmc_ip = "10.0.5.55",
  profile = "cpu", status = "healthy",
  last_seen = cops_registry_now()), con)
cops_registry_close(con)

# The seed's funnel write already exported the 4-column contract.
on_disk <- read.csv(csv, stringsAsFactors = FALSE,
                    colClasses = "character", check.names = FALSE)
expect_equal(names(on_disk), c("hostname", "KH", "RU", "H"),
             "funnel export is the 4-column contract")

rep <- cops_inventory_live_sync(csv)
expect_equal(rep$appended, 0L, "v15 sync never appends rows")
expect_true(!isTRUE(rep$changed) || isTRUE(rep$csv_exported),
            "sync exports only when the text changed")
on_disk <- read.csv(csv, stringsAsFactors = FALSE,
                    colClasses = "character", check.names = FALSE)
expect_equal(names(on_disk), c("hostname", "KH", "RU", "H"),
             "export is the 4-column contract")
<<<<<<< live
expect(!any(on_disk$hostname == "node555"),
       "unplaced assets are NOT exported — no CSV append")
expect("bmc_ip" %in% names(on_disk) == FALSE,
       "no bmc_ip column in the external contract")
r342 <- on_disk[on_disk$hostname == "node342", , drop = FALSE]
=======
expect(!any(on_disk$hostname == "comp555"),
       "unplaced assets are NOT exported — no CSV append")
expect("bmc_ip" %in% names(on_disk) == FALSE,
       "no bmc_ip column in the external contract")
r342 <- on_disk[on_disk$hostname == "comp342", , drop = FALSE]
>>>>>>> invworktree
expect_equal(nrow(r342), 1L, "live hostname is the export truth")
expect_equal(r342$RU, "22", "operator RU preserved by sync")
r_sw <- on_disk[on_disk$hostname == "sw-leaf-01", , drop = FALSE]
expect_equal(r_sw$RU, "42", "offline infra placement exported")
expect(!any(on_disk$hostname == "pdu-01"),
       "unplaced infra row is not exported")

# No-change stability: a second sync is a no-op.
before <- paste(readLines(csv, warn = FALSE), collapse = "\n")
rep2 <- cops_inventory_live_sync(csv)
expect_true(!isTRUE(rep2$changed), "repeat sync is a no-op")
expect_identical(paste(readLines(csv, warn = FALSE), collapse = "\n"),
                 before, "no-op sync leaves the file identical")

# A live hostname change flows through the asset into the export.
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "node-alias001", os_hostname = "node999",
  canonical_hostname = "node999"), con)
cops_registry_close(con)
rep3 <- cops_inventory_live_sync(csv)
expect_true(rep3$changed, "live rename marks the export changed")
on_disk <- read.csv(csv, stringsAsFactors = FALSE,
                    colClasses = "character", check.names = FALSE)
<<<<<<< live
expect("node999" %in% on_disk$hostname,
       "export follows live canonical hostname")
expect_equal(on_disk$RU[on_disk$hostname == "node999"], "22",
=======
expect("comp999" %in% on_disk$hostname,
       "export follows live canonical hostname")
expect_equal(on_disk$RU[on_disk$hostname == "comp999"], "22",
>>>>>>> invworktree
             "operator RU preserved across rename")

# Placement truth: bound rows with rack+RU are placements.
cops_inventory_rows_refresh(csv, force = TRUE)
con <- cops_registry_db(); cops_registry_init(con)
expect(cops_asset_is_racked("node-alias001", con),
       "BMC-bound row with rack+RU is a placement")
expect(!cops_asset_is_racked("node-selfreg1", con),
       "unplaced live asset is not a placement")
cops_registry_close(con)

cat("inventory authority tests: OK\n")
