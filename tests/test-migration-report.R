#!/usr/bin/env Rscript

# Interrupted Target Agent rollout — read-only migration report tests.
#
# Covers the spec matrices:
#   §29 legacy naming   — node340t/node340 strong-match case, lookalike
#                         names with different immutable identity, recycled
#                         inactive aliases
#   §30 rollout fixtures A-H — legacy-only, half-installed, cert-issued-
#                         no-heartbeat, registered-no-heartbeat, duplicate
#                         agent_ids on one machine, version-drift,
#                         live-clean
#
# The report must NEVER write to the registry — a read-only snapshot that
# classifies and recommends; all merges/renames stay operator decisions.

repo <- getwd()
tmp <- tempfile("cops-migration-report-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_BASE = repo)

source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "migration_report.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

con <- cops_registry_db()
cops_registry_init(con)

# Schema v3 carries migration_state as a first-class asset column.
expect("migration_state" %in% ASSET_COLUMNS,
       "migration_state is a registry asset column")
dbcols <- DBI::dbGetQuery(con, "PRAGMA table_info(assets)")$name
expect("migration_state" %in% dbcols,
       "migration_state present in migrated schema")

mk <- function(...) cops_registry_upsert_asset(list(...), con)
fresh <- cops_registry_now()
stale <- format(Sys.time() - 7200, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")

# --- §30 fixtures ------------------------------------------------------------

# A) Legacy asset with no agent record.
mk(asset_id = "a-legacy", inventory_name = "node310t",
   status = "inventory_only", lifecycle_state = "active", in_inventory = 1)

# B) New package installed, setup never completed (agent_id, no cert).
mk(asset_id = "a-half", agent_id = "agent-zzz",
   status = "enrollment_pending", inventory_name = "node311t")

# C) Cert issued, service stopped before first heartbeat.
mk(asset_id = "a-cert", agent_id = "agent-cert",
   status = "enrollment_pending", certificate_fingerprint = "fp-cert",
   certificate_serial = "42", inventory_name = "node312t")

# D) Registered, heartbeat never arrived (and stays absent).
mk(asset_id = "a-nosig", agent_id = "agent-nosig", status = "registered",
   certificate_fingerprint = "fp-nosig", inventory_name = "node313t")

# §29 core case: Slurm/inventory say node340t, the agent's OS says node340,
# immutable evidence binds them → one asset, rename PROPOSAL only.
mk(asset_id = "a-live", agent_id = "agent-live", status = "healthy",
   os_hostname = "node340", canonical_hostname = "node340",
   inventory_name = "node340t", slurm_name = "node340t",
   certificate_fingerprint = "fp-live", machine_id_hash = "mid-live",
   product_uuid = "uuid-live", serial = "sn-live", last_seen = fresh)

# F) Two registry rows, same immutable machine (repeated interrupted setup).
mk(asset_id = "a-dup1", agent_id = "agent-d1", status = "healthy",
   machine_id_hash = "mid-same", serial = "sn-same", last_seen = fresh)
mk(asset_id = "a-dup2", agent_id = "agent-d2", status = "registered",
   machine_id_hash = "mid-same", serial = "sn-same",
   certificate_fingerprint = "fp-d2")

# G) Certificate binding broke (old cert still enrolled, new peer cert).
mk(asset_id = "a-mismatch", agent_id = "agent-mm",
   status = "certificate_mismatch", certificate_fingerprint = "fp-mm",
   inventory_name = "node314t")

# H) Live agent, names agree, one preserved legacy alias — converged.
mk(asset_id = "a-clean", agent_id = "agent-cl", status = "healthy",
   os_hostname = "node315t", canonical_hostname = "node315t",
   inventory_name = "node315t", serial = "sn-cl", last_seen = fresh)
cops_registry_add_alias("a-clean", "old315", source = "migration",
                        confidence = "authoritative", con = con,
                        kind = "old_hostname")

# Registered but last heartbeat is stale (rollout stopped mid-flight).
mk(asset_id = "a-stale", agent_id = "agent-stale", status = "healthy",
   certificate_fingerprint = "fp-stale", last_seen = stale,
   inventory_name = "node317t")

# Desired vs installed version drift on a live agent = interrupted update.
mk(asset_id = "a-drift", agent_id = "agent-drift", status = "healthy",
   agent_version = "1.0", installed_version = "1.0",
   desired_version = "1.1", certificate_fingerprint = "fp-drift",
   last_seen = fresh, inventory_name = "node318t")

# Retired tombstone — excluded from migration work.
mk(asset_id = "a-ret", agent_id = "agent-ret", status = "retired",
   lifecycle_state = "retired", inventory_name = "node316t")

# Lookalike names, different immutable identity — two assets, NO merge.
mk(asset_id = "a-look1", agent_id = "agent-l1", status = "healthy",
   os_hostname = "node320t", canonical_hostname = "node320t",
   machine_id_hash = "mid-one", serial = "sn-one", last_seen = fresh)
mk(asset_id = "a-look2", agent_id = "agent-l2", status = "healthy",
   os_hostname = "node320ta", canonical_hostname = "node320ta",
   machine_id_hash = "mid-two", serial = "sn-two", last_seen = fresh)

rep <- cops_migration_report(con)
expect(is.data.frame(rep) && nrow(rep) == 14L,
       "report returns one row per asset")
cls <- setNames(rep$migration_class, rep$asset_id)
st  <- setNames(rep$migration_state, rep$asset_id)

expect_equal(cls[["a-legacy"]], "AGENT_NOT_INSTALLED", "fixture A class")
expect_equal(st[["a-legacy"]], "not_installed", "fixture A state")
expect_equal(cls[["a-half"]], "AGENT_PARTIALLY_MIGRATED", "fixture B class")
expect_equal(st[["a-half"]], "pending", "fixture B state")
expect_equal(cls[["a-cert"]], "AGENT_PARTIALLY_MIGRATED", "fixture C class")
expect_equal(st[["a-cert"]], "interrupted", "fixture C state")
expect_equal(cls[["a-nosig"]], "AGENT_NOT_HEARTBEATING", "fixture D class")
expect_equal(cls[["a-stale"]], "AGENT_NOT_HEARTBEATING",
             "stale heartbeat class")
expect_equal(cls[["a-dup1"]], "DUPLICATE_RECORD_SUSPECTED", "fixture F row 1")
expect_equal(cls[["a-dup2"]], "DUPLICATE_RECORD_SUSPECTED", "fixture F row 2")
expect(grepl("mid-same", rep$evidence[rep$asset_id == "a-dup1"], fixed = TRUE),
       "duplicate evidence cites the shared immutable value")
expect_equal(cls[["a-mismatch"]], "CERTIFICATE_MISMATCH", "fixture G class")
expect_equal(st[["a-mismatch"]], "failed", "fixture G state")
expect_equal(cls[["a-clean"]], "LEGACY_NAME_ONLY", "fixture H class")
expect_equal(st[["a-clean"]], "current", "fixture H state")
expect_equal(cls[["a-drift"]], "AGENT_PARTIALLY_MIGRATED",
             "version drift class")
expect_equal(cls[["a-ret"]], "RETIRED", "retired tombstone class")

# §29: strong immutable match across name divergence → proposal, not action.
expect_equal(cls[["a-live"]], "STRONG_MATCH_RENAME_AVAILABLE",
             "node340/node340t strong-match class")
expect(grepl("node340t", rep$evidence[rep$asset_id == "a-live"], fixed = TRUE),
       "strong-match evidence names the inventory row")

# §29: lookalike names with different immutable identity → two clean assets.
expect_equal(cls[["a-look1"]], "CLEAN", "lookalike asset 1 stays clean")
expect_equal(cls[["a-look2"]], "CLEAN", "lookalike asset 2 stays clean")
expect(!"a-look2" %in% unlist(
  cops_migration_duplicates(
    rep[rep$asset_id == "a-look1", , drop = FALSE])),
  "name similarity alone creates no duplicate suspicion")

# Every spec column is present.
need_cols <- c("asset_id", "inventory_name", "canonical_hostname",
               "os_hostname", "fqdn", "slurm_node_name",
               "slurm_node_hostname", "slurm_node_addr", "agent_id",
               "certificate_fingerprint", "machine_id_hash", "product_uuid",
               "serial", "active_aliases", "inactive_aliases",
               "lifecycle_state", "agent_state", "migration_class",
               "migration_state", "recommendation")
expect(all(need_cols %in% names(rep)), "all spec report columns present")

# Inactive aliases are preserved for history, never bound automatically.
row_clean <- rep[rep$asset_id == "a-clean", , drop = FALSE]
expect(grepl("old315", row_clean$inactive_aliases, fixed = TRUE),
       "old_hostname alias lands in the inactive column")

# Read-only contract: nothing the report does writes migration_state.
expect(all(is.na(DBI::dbGetQuery(
  con, "SELECT migration_state FROM assets")$migration_state)),
  "report leaves migration_state unset — read-only")

# Duplicate detector: shared agent_id across rows is also caught.
mk(asset_id = "a-same1", agent_id = "agent-shared", status = "healthy",
   machine_id_hash = "mid-x1", serial = "sn-x1", last_seen = fresh)
mk(asset_id = "a-same2", agent_id = "agent-shared", status = "registered",
   machine_id_hash = "mid-x2", serial = "sn-x2")
dups <- cops_migration_duplicates(
  cops_registry_list_assets(con = con))
expect(all(c("a-same1", "a-same2") %in% names(dups)),
       "same agent_id on two assets is a duplicate suspect")

# Summary counts the operator queue (16 = 14 + the two shared-agent rows).
s <- cops_migration_summary(con)
expect_equal(s$total, 16L, "summary totals all assets")
expect(s$needs_review >= 8L, "summary counts the review queue")

# Class map feeds the fleet-table Migration column.
cm <- cops_migration_class_map(con)
expect_equal(cm[["a-live"]]$class, "STRONG_MATCH_RENAME_AVAILABLE",
             "class map carries per-asset classes")
expect(nzchar(cm[["a-dup1"]]$recommendation),
       "class map carries recommendations")

# Pill kinds stay inside the design-system vocabulary.
expect_equal(cops_migration_class_kind("CLEAN"), "good",
             "clean renders good")
expect_equal(cops_migration_class_kind("DUPLICATE_RECORD_SUSPECTED"),
             "bad", "duplicates render bad")
expect_equal(cops_migration_class_kind("bogus"), "neutral",
             "unknown classes render neutral")

# Empty registry → empty report, never an error.
db2 <- tempfile(fileext = ".sqlite")
Sys.setenv(COPS_AGENT_REGISTRY = db2)
con2 <- cops_registry_db(); cops_registry_init(con2)
rep2 <- cops_migration_report(con2)
expect(is.data.frame(rep2) && nrow(rep2) == 0L,
       "empty registry yields an empty report")
cops_registry_close(con2)

cops_registry_close(con)
cat("migration report tests: OK\n")
