#!/usr/bin/env Rscript

# BMC-IP canonical identity reconciliation tests (Unracked Assets redesign).
#
# Fixture inventory + mock agents only — never production racks.csv.
# Covers the spec matrix:
#   live agent not in CSV      -> UNRACKED (observable, not failed)
#   BMC match                  -> RACKED, hostname authority, placement kept
#   blank hostname/BMC rows    -> identity fields completed
#   duplicate BMC claims       -> IDENTITY CONFLICT, fail closed, no writes
#   unracked -> commission     -> binds, leaves unracked view
#   desired-vs-effective       -> batch profile jobs, AUTO clears lock
#   atomic identity writes     -> hostname/bmc_ip only, validator-gated

repo <- getwd()
tmp <- tempfile("cops-identity-reconcile-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
csv_lines <- c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "old-comp401,KH08,20,1,cpu,10.0.223.41,root,open",
  ",KH08,21,1,cpu,10.0.223.42,root,open",
  "comp403,KH08,22,1,cpu,,root,open",
  "sw-leaf-01,KH08,42,1,network,10.0.2.1,admin,lanplus"
)
writeLines(csv_lines, csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "inventory_validator.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "services", "identity_reconcile.R"))
source(file.path(repo, "R", "services", "agent_update_service.R"))
source(file.path(repo, "R", "unracked_ui.R"))

COPS_RACKS_PATH <- csv

# --- test doubles -------------------------------------------------------------
# Capability backend: every actor is superuser inside the fixture.
cops_user_capabilities <- function(username) "*"
# Audit capture — assertions verify events fire; no auth DB needed.
.audit <- new.env(); .audit$events <- list()
cops_auth_audit_log <- function(event, actor = "", target_user = "",
                                result = "", source_ip = "", session_id = "",
                                reason = "", metadata = list()) {
  .audit$events[[length(.audit$events) + 1L]] <-
    list(event = event, actor = actor, result = result, metadata = metadata)
  invisible(TRUE)
}
audit_events <- function() vapply(.audit$events, `[[`, "", "event")
# Dispatch stub — no real agent HTTP during tests.
.dispatch <- new.env(); .dispatch$calls <- list()
cops_agent_dispatch_set_profile <- function(asset, profile) {
  .dispatch$calls[[length(.dispatch$calls) + 1L]] <-
    list(asset_id = asset$asset_id, profile = profile)
  list(ok = TRUE, request_id = sprintf("req-%d", length(.dispatch$calls)))
}

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}
live_agent <- function(asset_id, agent_id, host, bmc = "",
                       profile = "cpu", mode = "auto") {
  list(asset_id = asset_id, agent_id = agent_id,
       os_hostname = host, canonical_hostname = host,
       agent_bmc_ip = bmc, bmc_ip_source = if (nzchar(bmc))
         "ipmi_inband:lan_print" else "",
       profile = profile, detected_profile = profile,
       profile_mode = mode, status = "healthy",
       last_seen = cops_registry_now())
}
csv_rows <- function() read.csv(csv, stringsAsFactors = FALSE,
                                check.names = FALSE)

# =============================================================================
# BMC IP normalization
# =============================================================================
expect_equal(cops_bmc_ip_normalize(" 10.0.223.44 "), "10.0.223.44",
             "trims whitespace")
expect_equal(cops_bmc_ip_normalize("010.000.223.044"), "10.0.223.44",
             "IPv4 leading zeros canonicalize")
expect_true(is.na(cops_bmc_ip_normalize("10.0.223")), "short IPv4 rejected")
expect_true(is.na(cops_bmc_ip_normalize("10.0.223.256")), "octet >255 rejected")
expect_true(is.na(cops_bmc_ip_normalize("10.0.223.4x")), "junk rejected")
expect_true(is.na(cops_bmc_ip_normalize("0.0.0.0")), "unspecified rejected")
expect_true(is.na(cops_bmc_ip_normalize("127.0.0.1")), "loopback rejected")
expect_equal(cops_bmc_ip_normalize("FE80::1"), "fe80:0:0:0:0:0:0:1",
             "IPv6 compresses to canonical lowercase expansion")
expect_equal(cops_bmc_ip_normalize("[fe80::1]") %||% "", "fe80:0:0:0:0:0:0:1",
             "bracketed IPv6 accepted")
expect_equal(cops_bmc_ip_normalize("fe80:0:0:0:0:0:0:1"),
             cops_bmc_ip_normalize("FE80::1"), "IPv6 case/compress equal")
expect_true(is.na(cops_bmc_ip_normalize("::ffff:10.0.1.1")),
             "IPv4-mapped IPv6 rejected as identity")
expect_true(is.na(cops_bmc_ip_normalize("")), "empty rejected")
expect_true(is.na(cops_bmc_ip_normalize("not-an-ip")), "garbage rejected")
expect_true(is.na(cops_bmc_ip_normalize("::")), "unspecified v6 rejected")

con <- cops_registry_db(); cops_registry_init(con)

# =============================================================================
# §56 — live agent absent from racks.csv becomes UNRACKED
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp500", "agent-comp500", "comp500", "10.0.223.50"), con)
res <- cops_reconcile_asset_identity("node-comp500", path = csv, con = con)
a <- cops_registry_get_asset("node-comp500", con)
expect_equal(res$state, "unracked", "no CSV match -> unracked")
expect_equal(cops_registry_str(a$inventory_state), "unracked",
             "registry records unracked")
expect_equal(cops_registry_str(a$status), "healthy",
             "unracked agent is NOT marked failed")
expect(nzchar(cops_registry_str(a$agent_id)),
       "unracked agent keeps agent identity — stays manageable")
expect_equal(nrow(csv_rows()), 4L, "no CSV row created for unracked agent")
expect("unracked_detected" %in% audit_events(), "unracked_detected audited")

u <- cops_unracked_assets(con)
expect("node-comp500" %in% u$asset_id, "unracked table lists the agent")

# =============================================================================
# §57 — BMC-IP match binds + hostname authority + placement preserved
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp401", "agent-comp401", "comp401", "10.0.223.41"), con)
res <- cops_reconcile_asset_identity("node-comp401", path = csv, con = con)
a <- cops_registry_get_asset("node-comp401", con)
on_disk <- csv_rows()
expect_equal(res$state, "racked", "BMC match -> racked")
expect_equal(on_disk$hostname[on_disk$bmc_ip == "10.0.223.41"], "comp401",
             "agent hostname is authoritative — CSV identity corrected")
expect_equal(on_disk$rack[on_disk$bmc_ip == "10.0.223.41"], "KH08",
             "rack placement untouched")
expect_equal(as.character(on_disk$ru[on_disk$bmc_ip == "10.0.223.41"]), "20",
             "RU untouched")
expect_equal(cops_registry_str(a$canonical_id), "10.0.223.41",
             "canonical_id = normalized BMC IP")
expect(isTRUE(as.integer(a$in_inventory) == 1L), "bound in_inventory")
expect("hostname_corrected" %in% audit_events() ||
       "identity_reconciled" %in% audit_events(),
       "hostname correction audited")
h <- cops_identity_history("node-comp401", con = con)
expect(nrow(h) >= 1L && any(h$field == "hostname"),
       "identity_history records the hostname correction")
expect(nrow(cops_registry_query(con,
  "SELECT asset_id FROM assets WHERE canonical_id = '10.0.223.41'")) == 1L,
  "no duplicate asset for one BMC identity")

# =============================================================================
# §58 — blank hostname row is filled by the agent
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp402", "agent-comp402", "comp402", "10.0.223.42"), con)
res <- cops_reconcile_asset_identity("node-comp402", path = csv, con = con)
on_disk <- csv_rows()
expect_equal(res$state, "racked", "blank-hostname row binds by BMC")
expect_equal(on_disk$hostname[on_disk$bmc_ip == "10.0.223.42"], "comp402",
             "blank hostname filled from agent")

# =============================================================================
# §59 — hostname-only row completed with agent BMC IP
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-comp403", "agent-comp403", "comp403", "10.0.223.43"), con)
res <- cops_reconcile_asset_identity("node-comp403", path = csv, con = con)
on_disk <- csv_rows()
expect_equal(res$state, "racked", "hostname-only row completed -> racked")
expect_equal(on_disk$bmc_ip[on_disk$hostname == "comp403"], "10.0.223.43",
             "blank bmc_ip filled from agent identity")

# =============================================================================
# §60 — duplicate live BMC claims fail closed
# =============================================================================
cops_registry_upsert_asset(live_agent(
  "node-dupA", "agent-dupA", "dupa", "10.9.9.9"), con)
cops_registry_upsert_asset(live_agent(
  "node-dupB", "agent-dupB", "dupb", "10.9.9.9"), con)
r1 <- cops_reconcile_asset_identity("node-dupA", path = csv, con = con)
r2 <- cops_reconcile_asset_identity("node-dupB", path = csv, con = con)
a1 <- cops_registry_get_asset("node-dupA", con)
a2 <- cops_registry_get_asset("node-dupB", con)
expect_equal(r1$state, "identity_conflict", "duplicate BMC -> conflict (A)")
expect_equal(r2$state, "identity_conflict", "duplicate BMC -> conflict (B)")
expect_equal(cops_registry_str(a1$identity_state), "conflict", "A flagged")
expect_equal(cops_registry_str(a2$identity_state), "conflict", "B flagged")
expect(!any(csv_rows()$bmc_ip == "10.9.9.9"),
       "contested BMC never written to CSV")

# Duplicate BMC on two CSV rows also fails closed.
writeLines(c(csv_lines,
  "comp401x,KH08,25,1,cpu,10.0.223.41,root,open"), csv)
r <- cops_reconcile_asset_identity("node-comp401", path = csv, con = con)
expect_equal(r$state, "identity_conflict",
             "two rows claiming one BMC -> conflict")
expect_equal(sort(csv_rows()$hostname[csv_rows()$bmc_ip == "10.0.223.41"]),
             c("comp401x", "old-comp401"),
             "conflict does not mutate either row")
# Clear the duplicate row and re-reconcile — conflict resolves to racked
# (and the hostname correction lands once the path is unambiguous).
writeLines(csv_lines, csv)
r <- cops_reconcile_asset_identity("node-comp401", path = csv, con = con)
expect_equal(r$state, "racked", "conflict clears when CSV is fixed")
expect_equal(csv_rows()$hostname[csv_rows()$bmc_ip == "10.0.223.41"],
             "comp401", "hostname authority resumes after conflict clears")

# Conflicted assets are excluded from the Unracked table (not mixed with
# errors) — dupA/dupB carry identity_state=conflict.
u <- cops_unracked_assets(con)
expect(!any(c("node-dupA", "node-dupB") %in% u$asset_id),
       "identity conflicts do not list as unracked")

# =============================================================================
# §61 — commission flow: row appears, reconcile binds, unracked shrinks
# =============================================================================
u_before <- cops_unracked_assets(con)
expect("node-comp500" %in% u_before$asset_id, "comp500 unracked pre-commission")
writeLines(c(csv_lines,
  "comp500,KH08,24,1,cpu,10.0.223.50,root,open"), csv)
# The commission commit path writes the row then reconciles — same call the
# observer makes.
res <- cops_reconcile_asset_identity("node-comp500", path = csv, con = con)
a <- cops_registry_get_asset("node-comp500", con)
expect_equal(res$state, "racked", "commissioned agent binds to its row")
expect_equal(cops_registry_str(a$inventory_name), "comp500", "bound name")
expect_equal(cops_registry_str(a$rack), "KH08", "placement adopted")
u_after <- cops_unracked_assets(con)
expect(!("node-comp500" %in% u_after$asset_id),
       "commissioned asset leaves Unracked Assets")

# =============================================================================
# Atomic identity writer — lock, validate, identity-fields only
# =============================================================================
res <- cops_inventory_identity_commit(csv, list(
  list(match_bmc = "10.0.223.50", field = "rack", value = "EVIL")),
  actor = "test")
expect_equal(res$applied, 0L, "rack field edit refused — placement is operator-owned")
res <- cops_inventory_identity_commit(csv, list(
  list(match_bmc = "10.0.223.50", field = "hostname", value = "comp500")),
  actor = "test", expected_revision = "deadbeef")
expect_equal(res$error, "revision_mismatch",
             "stale revision aborts the write")
expect_equal(csv_rows()$hostname[csv_rows()$bmc_ip == "10.0.223.50"],
             "comp500", "aborted write leaves file untouched")
# Hostname correction through the commit path (simulates reconcile edit).
res <- cops_inventory_identity_commit(csv, list(
  list(match_bmc = "10.0.223.50", field = "hostname", value = "comp500-new")),
  actor = "test")
expect(isTRUE(res$ok) && res$applied == 1L, "identity commit applies")
expect_equal(csv_rows()$hostname[csv_rows()$bmc_ip == "10.0.223.50"],
             "comp500-new", "committed hostname landed atomically")
# restore
invisible(cops_inventory_identity_commit(csv, list(
  list(match_bmc = "10.0.223.50", field = "hostname", value = "comp500")),
  actor = "test"))

# =============================================================================
# §42/§66-§67 — profile desired-state + commission semantics
# =============================================================================
# Unracked agent with a manual (locked) desired profile.
cops_registry_upsert_asset(live_agent(
  "node-comp510", "agent-comp510", "comp510", "10.0.223.60",
  profile = "cpu", mode = "locked"), con)
cops_registry_upsert_asset(list(
  asset_id = "node-comp510", desired_profile = "storage"), con)
invisible(cops_reconcile_asset_identity("node-comp510", path = csv, con = con))
pre <- unracked_prefill_map(cops_unracked_assets(con))
expect_equal(pre[["node-comp510"]]$profile, "storage",
             "locked unracked agent preselects its manual profile")
expect_equal(pre[["node-comp510"]]$profile_mode, "locked",
             "manual lock visible in prefill")

# Auto unracked agent — commission must not lock the detected profile.
cops_registry_upsert_asset(live_agent(
  "node-comp511", "agent-comp511", "comp511", "10.0.223.61",
  profile = "cpu", mode = "auto"), con)
invisible(cops_reconcile_asset_identity("node-comp511", path = csv, con = con))
pre <- unracked_prefill_map(cops_unracked_assets(con))
expect_equal(pre[["node-comp511"]]$profile, "auto",
             "auto unracked agent preselects AUTO — never a silent lock")
expect_equal(pre[["node-comp511"]]$profile_mode, "auto", "mode stays auto")

# =============================================================================
# §63-§65 — batch profile: per-asset jobs, second change, AUTO unlock
# =============================================================================
.dispatch$calls <- list()
res <- cops_svc_agent_profile_batch(
  c("node-comp500", "node-comp510", "node-comp511"), "gpu",
  actor = "operator", dispatch = TRUE)
expect(isTRUE(res$ok), "batch dispatch ok")
expect_equal(length(.dispatch$calls), 3L,
             "one agent.set_profile dispatch per asset")
a <- cops_registry_get_asset("node-comp500", con)
expect_equal(cops_registry_str(a$desired_profile), "gpu",
             "desired_profile lands before dispatch")
jobs <- cops_registry_query(con,
  "SELECT * FROM profile_jobs WHERE asset_id = 'node-comp500'")
expect(nrow(jobs) >= 1L && jobs$state[1] %in% c("PROFILE_APPLYING"),
       "profile job dispatched -> APPLYING")
expect("profile_batch_requested" %in% audit_events(), "batch audited")
expect("profile_desired_changed" %in% audit_events(), "desired audited")

# Agent heartbeat reports effective gpu -> reconcile completes the job.
cops_registry_upsert_asset(list(
  asset_id = "node-comp500", profile = "gpu"), con)
invisible(cops_agent_profile_jobs_reconcile())
jobs <- cops_registry_query(con,
  "SELECT * FROM profile_jobs WHERE asset_id = 'node-comp500'")
expect(any(jobs$state == "PROFILE_COMPLETED"),
       "effective match completes the job")

# §64 — second profile change must dispatch again (no "already configured").
.dispatch$calls <- list()
res <- cops_svc_agent_profile_batch(c("node-comp500"), "cpu",
                                    actor = "operator", dispatch = TRUE)
expect_equal(length(.dispatch$calls), 1L, "GPU->CPU dispatches a new apply")
a <- cops_registry_get_asset("node-comp500", con)
expect_equal(cops_registry_str(a$desired_profile), "cpu", "desired updated")

# §65 — AUTO clears the manual lock intent; completion waits for the
# agent-reported auto mode (heartbeat evidence).
res <- cops_svc_agent_profile_batch(c("node-comp500"), "auto",
                                    actor = "operator", dispatch = TRUE)
a <- cops_registry_get_asset("node-comp500", con)
expect_equal(cops_registry_str(a$desired_profile), "auto",
             "AUTO desired recorded — lock intent cleared")
cops_registry_upsert_asset(list(
  asset_id = "node-comp500", profile_mode = "auto", profile = "cpu"), con)
invisible(cops_agent_profile_jobs_reconcile())
jobs <- cops_registry_query(con, paste0(
  "SELECT * FROM profile_jobs WHERE asset_id = 'node-comp500' ",
  "AND desired_profile = 'auto'"))
expect(any(jobs$state == "PROFILE_COMPLETED"),
       "auto completes when agent reports auto mode")

# Conflict assets are skipped — never mutated.
res <- cops_svc_agent_profile_batch(c("node-dupA"), "gpu",
                                    actor = "operator", dispatch = TRUE)
expect_equal(res$data$skipped[["node-dupA"]], "identity_conflict",
             "identity conflict blocks profile mutation")

# No permission -> refused.
cops_user_capabilities <- function(username) "inventory:view"
res <- cops_svc_agent_profile_batch(c("node-comp500"), "gpu",
                                    actor = "viewer", dispatch = FALSE)
expect(!isTRUE(res$ok), "profile manage without the capability is refused")
cops_user_capabilities <- function(username) "*"

# §66 — verify stages + deadline: a dispatched job whose effective state
# never converges must fail closed, not pin APPLYING/HEARTBEAT_WAIT.
cops_registry_upsert_asset(live_agent(
  "node-comp512", "agent-comp512", "comp512", "10.0.223.62",
  profile = "cpu", mode = "locked"), con)
res <- cops_svc_agent_profile_batch(c("node-comp512"), "gpu",
                                    actor = "operator", dispatch = TRUE)
expect(isTRUE(res$ok), "verify-stages batch accepted")
jid <- res$data$dispatched[["node-comp512"]]
expect(nzchar(jid), "job id returned for dispatched asset")
# Fixture last_seen predates dispatch -> HEARTBEAT_WAIT.
invisible(cops_agent_profile_jobs_reconcile())
jobs <- cops_registry_query(con,
  "SELECT state FROM profile_jobs WHERE job_id = ?", list(jid))
expect_equal(jobs$state[1], "PROFILE_HEARTBEAT_WAIT",
             "no post-dispatch heartbeat -> HEARTBEAT_WAIT")
# A fresh heartbeat still reporting the old profile -> VERIFYING.
cops_registry_upsert_asset(list(
  asset_id = "node-comp512", last_seen = cops_registry_now()), con)
invisible(cops_agent_profile_jobs_reconcile())
jobs <- cops_registry_query(con,
  "SELECT state FROM profile_jobs WHERE job_id = ?", list(jid))
expect_equal(jobs$state[1], "PROFILE_VERIFYING",
             "post-dispatch heartbeat with stale effective -> VERIFYING")
# Backdate dispatch beyond the 900s verify deadline -> PROFILE_FAILED.
old_ts <- format(Sys.time() - 1200, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
cops_registry_exec(con,
  "UPDATE profile_jobs SET dispatched_at = ? WHERE job_id = ?",
  list(old_ts, jid))
invisible(cops_agent_profile_jobs_reconcile())
jobs <- cops_registry_query(con,
  "SELECT state, detail FROM profile_jobs WHERE job_id = ?", list(jid))
expect_equal(jobs$state[1], "PROFILE_FAILED",
             "verify deadline exceeded -> PROFILE_FAILED")
expect(grepl("PROFILE_VERIFY_FAILED", jobs$detail[1]),
       "failure detail names the verify stage")
expect("profile_apply_failed" %in% audit_events(), "verify failure audited")

# =============================================================================
# §placement-truth — Unracked derives from inventory_rows, not stale
# assets.inventory_state (.agents/skills/cops-placement-truth)
# =============================================================================

# (a) Alias-named placement: the binder cannot claim the row by hostname
# (asset knows no name "comp602-alt") but the controlled aliases table
# binds it — inventory_rows.asset_id is authoritative, repair is audited.
cops_registry_upsert_asset(live_agent(
  "node-comp602", "agent-comp602", "comp602", ""), con)
cops_registry_exec(con,
  paste0("INSERT INTO aliases (alias, asset_id, kind, source, ",
         "confidence, verified, active, first_seen, last_seen) ",
         "VALUES (?, ?, 'dns', 'test', 'verified', 1, 1, ?, ?)"),
  list("comp602-alt", "node-comp602",
       cops_registry_now(), cops_registry_now()))
writeLines(c(csv_lines,
  "comp602-alt,KH09,10,1,cpu,,root,open"), csv)
res <- cops_reconcile_asset_identity("node-comp602", path = csv, con = con)
expect_equal(res$state, "racked",
             "alias-bound row repairs stale unracked state")
a <- cops_registry_get_asset("node-comp602", con)
expect_equal(cops_registry_str(a$inventory_state), "racked",
             "derivative inventory_state repaired to racked")
expect_equal(cops_registry_str(a$rack), "KH09", "rack mirrored")
expect_equal(cops_registry_str(a$ru), "10", "RU mirrored")
expect("inventory_state_repaired" %in% audit_events(),
       "placement repair audited")
expect_true(cops_asset_is_racked("node-comp602", con),
            "alias-bound placement is racked")
u <- cops_unracked_assets(con)
expect(!("node-comp602" %in% u$asset_id),
       "alias-bound placed asset absent from Unracked")

# (b) True unracked: healthy live agent with no row at all.
cops_registry_upsert_asset(live_agent(
  "node-comp603", "agent-comp603", "comp603", ""), con)
res <- cops_reconcile_asset_identity("node-comp603", path = csv, con = con)
expect_equal(res$state, "unracked", "no inventory placement -> unracked")
u <- cops_unracked_assets(con)
expect("node-comp603" %in% u$asset_id, "true unracked asset lists")
expect_true(!cops_asset_is_racked("node-comp603", con),
            "no placement -> not racked")

# (c) Bound-but-incomplete row (BMC-bound, rack only, no RU): inventory
# membership, not a placement — the asset stays unracked and no stale
# mirror survives.
cops_registry_upsert_asset(live_agent(
  "node-comp604", "agent-comp604", "comp604", "10.0.223.90"), con)
writeLines(c(csv_lines,
  "comp602-alt,KH09,10,1,cpu,,root,open",
  "comp604,KH09,,1,cpu,10.0.223.90,root,open"), csv)
res <- cops_reconcile_asset_identity("node-comp604", path = csv, con = con)
expect_equal(res$state, "unracked",
             "row without RU is not a valid placement")
a <- cops_registry_get_asset("node-comp604", con)
expect(isTRUE(as.integer(a$in_inventory) == 1L),
       "bound row still counts as inventory membership")
expect_equal(cops_registry_str(a$rack), "KH09",
             "partial placement mirrors the row honestly")
expect_equal(cops_registry_str(a$ru), "",
             "missing RU mirrors blank, never invented")
u <- cops_unracked_assets(con)
expect("node-comp604" %in% u$asset_id,
       "incomplete placement lists as unracked")

# (d) Stale mirror clearing: a placed asset whose row is removed must
# drop rack/ru/height derivatives, not keep looking racked.
writeLines(c(csv_lines,
  "comp602-alt,KH09,10,1,cpu,,root,open",
  "comp604,KH09,,1,cpu,10.0.223.90,root,open",
  "comp605,KH09,11,1,cpu,10.0.223.80,root,open"), csv)
cops_registry_upsert_asset(live_agent(
  "node-comp605", "agent-comp605", "comp605", "10.0.223.80"), con)
res <- cops_reconcile_asset_identity("node-comp605", path = csv, con = con)
expect_equal(res$state, "racked", "comp605 binds and racks")
writeLines(c(csv_lines,
  "comp602-alt,KH09,10,1,cpu,,root,open",
  "comp604,KH09,,1,cpu,10.0.223.90,root,open"), csv)   # comp605 row removed
res <- cops_reconcile_asset_identity("node-comp605", path = csv, con = con)
expect_equal(res$state, "unracked", "removed row -> honestly unracked")
a <- cops_registry_get_asset("node-comp605", con)
expect_equal(cops_registry_str(a$rack), "", "stale rack cleared")
expect_equal(cops_registry_str(a$ru), "", "stale ru cleared")
expect(isTRUE(as.integer(a$in_inventory) == 0L),
       "inventory flags cleared")

# (e) Retired assets never list as unracked.
cops_registry_upsert_asset(c(live_agent(
  "node-comp606", "agent-comp606", "comp606", ""),
  list(lifecycle_state = "retired")), con)
u <- cops_unracked_assets(con)
expect(!("node-comp606" %in% u$asset_id), "retired asset never unracked")

# Restore the base fixture for any later sections.
writeLines(csv_lines, csv)

cops_registry_close(con)
cat("identity reconciliation tests: OK\n")
