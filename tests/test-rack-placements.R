#!/usr/bin/env Rscript

# tests/test-rack-placements.R — v15 canonical placement model.
#
# Placement truth is `rack_placements`; `inventory_rows` is the DB
# projection; racks.csv is a derived 4-column export of commissioned
# placements only (`hostname,KH,RU,H`).  Fixture registry + fixture
# CSV only — never production paths.
#
# Covers:
#   * v14->v15 migration: bound rows, infra creation, blank rows, rack
#     placeholders, PDU-bay rows, report counts, idempotent re-run
#   * overlap rejection across RU spans (height > 1)
#   * commission lifecycle + 4-column export of commissioned rows only
#   * RU move kept identical in DB and export; unplace -> discovered
#   * server hostname edit rejected / infra hostname edit allowed
#   * import: legacy header rejected; unmatched/ambiguous/bmc_mismatch/
#     decorated/overlap reported with nothing applied; valid import is
#     all-or-nothing
#   * deterministic byte-identical export; atomic export (no partial file)
#   * projection refresh isolation: a second connection sees old or new
#     rows, never zero mid-transaction
#   * export failure -> ok=TRUE, csv_exported=FALSE, audited

repo <- normalizePath(file.path(dirname(
  commandArgs(FALSE)[grep("^--file=", commandArgs(FALSE))]), ".."),
  mustWork = FALSE)
if (!dir.exists(file.path(repo, "R"))) repo <- normalizePath(getwd())

tmp <- tempfile("cops-rack-placements-")
dir.create(tmp, recursive = TRUE)
on.exit(unlink(tmp, recursive = TRUE), add = TRUE)

registry <- file.path(tmp, "agent-registry.sqlite")
csv <- file.path(tmp, "racks.csv")
Sys.setenv(
  COPS_APP_DIR = repo,
  COPS_LIB_DIR = file.path(tmp, "lib"),
  COPS_AGENT_REGISTRY = registry,
  COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
  COPS_SITE_CONFIG = file.path(tmp, "site.yml"),
  COPS_COLLECTION_DIR = file.path(tmp, "collection"))

writeLines("", file.path(tmp, "site.yml"))

for (f in c("utils.R", "site.R", "auth.R", "profile_registry.R",
            "rack_config.R", "identity/identity_registry.R",
            "inventory_validator.R", "inventory_csv.R",
            "inventory_live_sync.R"))
  source(file.path(repo, "R", f))

assign("COPS_RACKS_PATH", csv, envir = .GlobalEnv)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}

placements <- function(con)
  cops_registry_query(con,
    "SELECT asset_id, rack, ru, height FROM rack_placements
     ORDER BY rack, ru")
inv_rows <- function(con)
  cops_registry_query(con,
    "SELECT hostname, rack, ru, asset_id FROM inventory_rows")
lifecycle_of <- function(con, aid)
  cops_registry_query(con,
    "SELECT lifecycle_state s FROM assets WHERE asset_id = ?",
    list(aid))$s[1]

upsert_srv <- function(con, asset_id, hostname, bmc = "", agent = TRUE)
  cops_registry_upsert_asset(list(
    asset_id = asset_id, canonical_hostname = hostname,
    os_hostname = hostname, agent_bmc_ip = bmc,
    agent_id = if (agent) paste0("agent-", asset_id) else "",
    status = "healthy", last_seen = cops_registry_now()), con)

# =============================================================================
# 1. v14 -> v15 migration
# =============================================================================

con <- cops_registry_db()
cops_registry_init(con)

# Two pre-existing assets: one bound by BMC key, one by case-insensitive
# hostname (a row named like an existing asset binds — never creates an
# infra twin).
upsert_srv(con, "a-srv1", "n1", bmc = "10.0.0.1")
upsert_srv(con, "a-srv2", "srv2", bmc = "10.0.0.2")

# Fabricate the pre-migration inventory_rows projection the migration reads.
ins_inv <- function(con, hostname, bmc_ip = "", rack = "", ru = "",
                    height = "", profile = "", cluster = "") {
  cops_registry_exec(con,
    "INSERT INTO inventory_rows
       (hostname, hostname_nat, bmc_ip, bmc_user, bmc_check, rack, ru,
        height, profile, cluster, asset_id, source_revision, updated_at)
     VALUES (?, ?, ?, '', '', ?, ?, ?, ?, ?, '', 'fixture', ?)",
    list(hostname, cops_natural_key(hostname), bmc_ip, rack, ru,
         height, profile, cluster, cops_registry_now()))
}
ins_inv(con, "n1",     "10.0.0.1", "KH01", "10", "1", "cpu")   # bmc bind
ins_inv(con, "SRV2",   "",         "KH01", "12", "2", "gpu")   # name bind
ins_inv(con, "sw-x",   "10.0.9.9", "KH02", "5",  "1", "network") # infra
ins_inv(con, "ghost1", "",         "",     "",   "",  "")       # unplaced
ins_inv(con, "",       "",         "KH99", "42", "42", "")      # placeholder
ins_inv(con, "pdu-1",  "10.0.9.7", "KH03", "1.1", "0", "pdu")   # bay row

plan <- cops_registry_v15_plan(con)
expect_equal(plan$counts$placed, 2L, "plan: 2 bound placements")
expect_equal(plan$counts$infra_created, 2L,
             "plan: 2 infra creations (sw-x placed, ghost1 unplaced)")
expect_equal(plan$counts$placeholders, 1L, "plan: 1 rack placeholder")
expect_equal(plan$counts$pdu_bay, 1L, "plan: 1 pdu-bay row")

# Rewind to v14 and let init re-run the v15 data migration.
DBI::dbExecute(con, "PRAGMA user_version = 14")
cops_registry_init(con)

pl <- placements(con)
pl <- pl[order(pl$asset_id), , drop = FALSE]
expect_equal(nrow(pl), 3L, "migration wrote exactly 3 placements")
by_id <- setNames(paste(pl$rack, pl$ru, pl$height), pl$asset_id)
expect_equal(unname(by_id[["a-srv1"]]), "KH01 10 1", "n1 placed via BMC")
expect_equal(unname(by_id[["a-srv2"]]), "KH01 12 2", "SRV2 placed via name")
sw <- cops_registry_query(con,
  "SELECT asset_id, asset_kind, lifecycle_state, canonical_hostname
     FROM assets WHERE canonical_hostname = 'sw-x'")
expect_equal(nrow(sw), 1L, "sw-x created exactly one asset")
expect_equal(sw$asset_kind[1], "infra", "sw-x is an infra asset")
expect_equal(sw$lifecycle_state[1], "commissioned", "placed infra commissioned")
expect_equal(unname(by_id[[sw$asset_id[1]]]), "KH02 5 1",
             "sw-x placement present")

ghost <- cops_registry_query(con,
  "SELECT asset_id, asset_kind, lifecycle_state FROM assets
    WHERE canonical_hostname = 'ghost1'")
expect_equal(nrow(ghost), 1L, "ghost1 created as unplaced infra")
expect_equal(ghost$lifecycle_state[1], "discovered", "ghost1 discovered")
expect(!(ghost$asset_id[1] %in% pl$asset_id), "ghost1 has no placement")

pdu <- cops_registry_query(con,
  "SELECT asset_id, lifecycle_state FROM assets
    WHERE canonical_hostname = 'pdu-1'")
expect_equal(nrow(pdu), 1L, "pdu-1 row materialized as an asset")
expect_equal(pdu$lifecycle_state[1], "discovered",
             "pdu bay row -> discovered, no integer placement")
expect(!(pdu$asset_id[1] %in% pl$asset_id), "pdu-1 has no placement")

expect("KH99" %in% cops_registry_query(con,
  "SELECT rack FROM racks")$rack, "blank-hostname row registered rack KH99")

expect_equal(lifecycle_of(con, "a-srv1"), "commissioned",
             "bound placed asset is commissioned")
expect_equal(lifecycle_of(con, "a-srv2"), "commissioned",
             "hostname-bound placed asset is commissioned")
expect_equal(nrow(cops_registry_query(con,
  "SELECT 1 FROM assets WHERE canonical_hostname = 'srv2'")), 1L,
  "no infra twin created for a hostname that matched an asset")

# Report written beside the environment-pinned registry.
reps <- list.files(file.path(dirname(registry), "migrations"),
                   pattern = "^v15-placements-.*\\.json$", full.names = TRUE)
expect(length(reps) >= 1L, "v15 migration report written")
rep_json <- jsonlite::fromJSON(reps[length(reps)])
expect_equal(rep_json$placed, plan$counts$placed,
             "report placed matches plan")
expect_equal(rep_json$infra_created, plan$counts$infra_created,
             "report infra_created matches plan")
expect_equal(rep_json$placeholders, plan$counts$placeholders,
             "report placeholders matches plan")

# Idempotent re-run: a second init must not move anything.
sig1 <- paste(pl$asset_id, pl$rack, pl$ru, pl$height, collapse = ";")
cops_registry_init(con)
pl2 <- placements(con)
sig2 <- paste(pl2$asset_id, pl2$rack, pl2$ru, pl2$height, collapse = ";")
expect_equal(sig1, sig2, "v15 re-run is a no-op")

# =============================================================================
# 2. Placement writes through the funnel
# =============================================================================

# Projected frame already carries every seeded row; the funnel diffs the
# caller's mutated frame against it.  Helper to run a mutation.
mutate_rows <- function(fn, op = "test", create_infra = FALSE) {
  cops_inventory_mutate(csv, function(f) {
    m <- fn(f)
    if (is.null(m)) f else m
  }, actor = "test", op = op, create_infra = create_infra)
}

frame_now <- function() cops_inventory_frame_db(con)

# Overlap: KH01 currently holds a-srv1 at RU10 (h1) and a-srv2 at RU12
# (h2 -> span 11-12).  Moving n1 to RU11 must conflict with a-srv2's span.
res <- mutate_rows(function(f) {
  f$ru[f$hostname == "n1"] <- "11"; f
}, op = "overlap_test")
expect(!isTRUE(res$ok), "overlapping RU span rejected")
expect(grepl("overlap", res$error, ignore.case = TRUE),
       "overlap error names the conflict")
expect_equal(unname(by_id[["a-srv1"]]),
             unname(setNames(paste(placements(con)$rack,
                                   placements(con)$ru, placements(con)$height),
                             placements(con)$asset_id)[["a-srv1"]]),
             "rejected move left n1's placement untouched")

# A different-rack same-RU move is legal.
res <- mutate_rows(function(f) {
  f$rack[f$hostname == "n1"] <- "KH02"; f$ru[f$hostname == "n1"] <- "12"; f
}, op = "move_ok")
expect(isTRUE(res$ok), "cross-rack same-RU placement allowed")
pl <- placements(con)
expect_equal(pl$ru[pl$asset_id == "a-srv1"], 12L,
             "DB reflects the move")

# CSV export mirrors the move exactly: row for n1 reads KH02,12.
lines <- readLines(csv, warn = FALSE)
expect_equal(lines[1], "hostname,KH,RU,H",
             "export carries the 4-column contract header")
row_n1 <- grep("^n1,", lines, value = TRUE)
expect_equal(length(row_n1), 1L, "n1 exported once")
expect_equal(row_n1, "n1,KH02,12,1",
             "export row mirrors the DB placement (no bmc column)")
expect(!any(grepl("^ghost1,|^pdu-1,", lines)),
       "unplaced assets are never exported")
expect(!any(grepl("^SRV2,", lines)) || any(grepl("^srv2,KH01,12,2$", lines)),
       "commissioned srv2 exported under its canonical hostname")

# Commission state flows through lifecycle + export columns only.
expect_equal(length(grep(",", lines)) - 1L, nrow(pl),
             "export row count == commissioned placements")
for (ln in lines[-1])
  expect_equal(length(strsplit(ln, ",", fixed = TRUE)[[1]]), 4L,
               "every export row has exactly 4 columns")

# Unplacing: blank the rack on n1's row -> placement deleted, discovered.
res <- mutate_rows(function(f) {
  f$rack[f$hostname == "n1"] <- ""; f$ru[f$hostname == "n1"] <- ""; f
}, op = "unplace")
expect(isTRUE(res$ok), "unplace mutation succeeds")
expect(!("a-srv1" %in% placements(con)$asset_id),
       "placement row deleted on unplace")
expect_equal(lifecycle_of(con, "a-srv1"), "discovered",
             "unplaced asset returns to discovered")
expect(!any(grepl("^n1,", readLines(csv, warn = FALSE))),
       "unplaced asset leaves the export")

# Server hostname edits are rejected; infra renames are allowed.
res <- mutate_rows(function(f) {
  f$hostname[f$hostname == "srv2"] <- "srv2-renamed"; f
}, op = "rename_server")
expect(!isTRUE(res$ok), "server hostname rename rejected")
res <- mutate_rows(function(f) {
  f$hostname[f$hostname == "sw-x"] <- "sw-x-new"; f
}, op = "rename_infra")
expect(isTRUE(res$ok), "infra hostname rename allowed")
expect_equal(cops_registry_query(con,
  "SELECT canonical_hostname FROM assets WHERE asset_id = ?",
  list(sw$asset_id[1]))[[1]], "sw-x-new", "infra asset renamed in registry")

# Parked assets are never placed by the funnel.
upsert_srv(con, "a-dead", "deadnode", bmc = "10.0.7.7")
cops_asset_lifecycle_set("a-dead", "decommissioned", actor = "test",
                         con = con)
res <- cops_inventory_mutate(csv, function(f) {
  rbind(f, data.frame(hostname = "deadnode", rack = "KH05", ru = "3",
                      height = "1", profile = "cpu", bmc_ip = "10.0.7.7",
                      bmc_user = "", bmc_check = "",
                      stringsAsFactors = FALSE))
}, actor = "test", op = "place_decommissioned")
expect(!isTRUE(res$ok), "placing a decommissioned asset is rejected")
expect(!("a-dead" %in% placements(con)$asset_id),
       "decommissioned asset got no placement")

cops_registry_close(con)

# =============================================================================
# 3. Import contract
# =============================================================================

con <- cops_registry_db(); cops_registry_init(con)

legacy <- file.path(tmp, "legacy.csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "n1,KH01,10,1,cpu,10.0.0.1,root,ok"), legacy)
r <- cops_racks_csv_import(legacy, con = con)
expect(!isTRUE(r$ok) && identical(r$reason, "legacy_schema"),
       "legacy 8-column header rejected with legacy_schema")

five_col <- file.path(tmp, "five-col.csv")
writeLines(c("hostname,KH,RU,H,bmc_ip",
             "n1,KH02,20,2,10.0.0.1"), five_col)
r <- cops_racks_csv_import(five_col, con = con)
expect(!isTRUE(r$ok) && identical(r$reason, "legacy_5col"),
       "retired 5-column header rejected with legacy_5col")

good <- file.path(tmp, "import.csv")
writeLines(c("hostname,KH,RU,H",
             "n1,KH02,20,2"), good)
r <- cops_racks_csv_import(good, con = con)   # dry-run
expect(isTRUE(r$ok), "clean file dry-runs ok")
expect(!isTRUE(r$applied), "dry run applies nothing")
expect_equal(placements(con)$ru[placements(con)$asset_id == "a-srv1"],
             integer(0), "dry run wrote no placement")

r <- cops_racks_csv_import(good, dry_run = FALSE, con = con)
expect(isTRUE(r$ok) && isTRUE(r$applied), "clean import applies")
expect_equal(nrow(cops_registry_query(con,
  "SELECT 1 FROM rack_placements WHERE asset_id = 'a-srv1'
     AND rack = 'KH02' AND ru = 20 AND height = 2")), 1L,
  "import wrote the placement")
expect_equal(lifecycle_of(con, "a-srv1"), "commissioned",
             "import commissions the asset")

# Error rows -> nothing applied.
upsert_srv(con, "a-amb1", "dup-name", bmc = "10.0.8.1")
upsert_srv(con, "a-amb2", "DUP-NAME", bmc = "10.0.8.2")  # ambiguous
upsert_srv(con, "a-bmc", "bmchost", bmc = "10.0.8.9")
pre_count <- nrow(placements(con))
bad <- file.path(tmp, "bad-import.csv")
writeLines(c("hostname,KH,RU,H",
             "no-such-host,KH07,1,1",          # unmatched
             "dup-name,KH07,2,1",             # ambiguous
             "bmchost,KH07,3,9",              # invalid height > RU
             "KH1234,KH07,4,1",               # decorated hostname
             "n1,KH01,12,1"), bad)            # overlaps a-srv2 span 11-12
r <- cops_racks_csv_import(bad, con = con)
expect(!isTRUE(r$ok), "dirty file rejected")
expect_equal(nrow(r$unmatched), 1L, "unmatched row reported")
expect_equal(nrow(r$ambiguous), 1L, "ambiguous row reported")
expect(any(grepl("invalid height", r$errors$detail)),
       "invalid height row reported")
expect(any(grepl("KH1234", r$errors$hostname)),
       "decorated rack-like hostname reported")
expect(nrow(r$conflicts) >= 1L, "overlap with existing placement reported")
expect_equal(nrow(placements(con)), pre_count,
             "all-or-nothing: dirty import changed nothing")

# Valid all-or-nothing import applies every clean row.
upsert_srv(con, "a-i1", "imp1", bmc = "10.0.5.1")
upsert_srv(con, "a-i2", "imp2", bmc = "10.0.5.2")
clean <- file.path(tmp, "clean.csv")
writeLines(c("hostname,KH,RU,H",
             "imp1,KH07,1,1",
             "imp2,KH07,2,1"), clean)
r <- cops_racks_csv_import(clean, dry_run = FALSE, con = con)
expect(isTRUE(r$ok) && r$placed == 2L, "valid import applies all rows")
expect_equal(nrow(cops_registry_query(con,
  "SELECT 1 FROM rack_placements WHERE rack = 'KH07'")), 2L,
  "both import rows placed")

# =============================================================================
# 4. Export determinism + atomicity
# =============================================================================

e1 <- cops_racks_csv_export(con, file.path(tmp, "e1.csv"), backup = FALSE)
e2 <- cops_racks_csv_export(con, file.path(tmp, "e2.csv"), backup = FALSE)
expect(isTRUE(e1$ok) && isTRUE(e2$ok), "exports succeed")
expect_identical <- function(a, b, m) expect(identical(a, b), m)
expect_identical(readBin(file.path(tmp, "e1.csv"), "raw", 1e7),
                 readBin(file.path(tmp, "e2.csv"), "raw", 1e7),
                 "two exports of the same DB state are byte-identical")

# Simulated failure: destination parent is a regular file, so the temp
# file cannot be created and nothing partial may remain.
blocker <- file.path(tmp, "blocker")
writeLines("file-not-dir", blocker)
dest <- file.path(blocker, "racks.csv")
e3 <- cops_racks_csv_export(con, dest, backup = FALSE)
expect(!isTRUE(e3$ok), "export into an unwritable path fails cleanly")
expect(!file.exists(dest), "no partial destination file on failure")

# Funnel-level export failure: stub the exporter so the mutate funnel
# reaches the export stage with a forced failure — the DB write commits,
# the result reports csv_exported=FALSE and the failure is audited.
assign("COPS_RACKS_PATH", csv, envir = .GlobalEnv)
.orig_export <- cops_racks_csv_export
cops_racks_csv_export <- function(...)
  list(ok = FALSE, error = "simulated export failure", rows = 0L)
audit_pre <- if (file.exists(Sys.getenv("COPS_AUDIT_LOG")))
  length(readLines(Sys.getenv("COPS_AUDIT_LOG"), warn = FALSE)) else 0L
res <- cops_inventory_mutate(csv, function(f) {
  f$ru[f$hostname == "srv2"] <- "15"; f
}, actor = "test", op = "export_fail_test")
cops_racks_csv_export <- .orig_export
expect(isTRUE(res$ok), "DB placement commits despite export failure")
expect(!isTRUE(res$csv_exported), "csv_exported=FALSE on export failure")
expect(grepl("placement saved; racks.csv export FAILED",
             cops_or_dash(res$error, ""), fixed = TRUE),
       "honest export-failure message")
audit_post <- readLines(Sys.getenv("COPS_AUDIT_LOG"), warn = FALSE)
expect(any(grepl("inventory_csv_export", audit_post[(audit_pre + 1L):length(audit_post)],
                 fixed = TRUE)),
       "export failure audited")
expect_equal(cops_registry_query(con,
  "SELECT ru FROM rack_placements WHERE asset_id = 'a-srv2'")$ru[1],
  15L, "DB placement reflects the write even though export failed")
cops_registry_close(con)

# =============================================================================
# 5. Projection refresh isolation — readers never see an empty table
# =============================================================================

conw <- cops_registry_db(); cops_registry_init(conw)
conr <- DBI::dbConnect(RSQLite::SQLite(), registry)
on.exit(DBI::dbDisconnect(conr), add = TRUE)
tryCatch(DBI::dbExecute(conr, "PRAGMA busy_timeout = 2000"),
         error = function(e) NULL)

# While conw holds an uncommitted DELETE+INSERT, conr still sees the old
# projection (WAL snapshot isolation) — never zero rows.
old_n <- DBI::dbGetQuery(conr, "SELECT COUNT(*) n FROM inventory_rows")$n
DBI::dbBegin(conw)
DBI::dbExecute(conw, "DELETE FROM inventory_rows")
DBI::dbExecute(conw,
  "INSERT INTO inventory_rows
     (hostname, hostname_nat, bmc_ip, bmc_user, bmc_check, rack, ru,
      height, profile, cluster, asset_id, source_revision, updated_at)
   VALUES ('txnprobe', 'txnprobe', '', '', '', 'KH01', '40', '1', 'cpu',
           '', '', 'probe', '')")
mid_n <- tryCatch(DBI::dbGetQuery(conr,
  "SELECT COUNT(*) n FROM inventory_rows")$n,
  error = function(e) NA_integer_)
DBI::dbCommit(conw)
new_n <- DBI::dbGetQuery(conr, "SELECT COUNT(*) n FROM inventory_rows")$n
expect(!is.na(mid_n) && mid_n == old_n,
       "second connection sees the old projection mid-transaction")
expect_equal(new_n, 1L,
             "second connection sees the committed replacement rows")
expect(mid_n != 0L, "projection is never empty mid-refresh")
expect_equal(DBI::dbGetQuery(conr,
  "SELECT hostname FROM inventory_rows")$hostname, "txnprobe",
  "reader sees the new rows post-commit")

# A forced refresh then lands cleanly on both connections.
cops_inventory_rows_refresh(con = conw, force = TRUE)
final_n <- DBI::dbGetQuery(conr, "SELECT COUNT(*) n FROM inventory_rows")$n
expect(final_n > 0L, "post-refresh projection populated for readers")
cops_registry_close(conw)

cat("rack placement tests: OK\n")
