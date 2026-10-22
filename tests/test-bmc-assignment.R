#!/usr/bin/env Rscript

# tests/test-bmc-assignment.R — v16 operator-owned BMC assignment.
#
# Fixture registry only — never production state.
#
#   * assign: normalizes the address, stamps assigned/_at/_by, mirrors
#     assets.bmc_ip, marks verified when agent_bmc_ip matches
#   * verified marker cleared when the assignment diverges from the
#     agent report; re-stamps on re-match
#   * conflict: another asset claiming the address (assigned/agent/
#     inventory via) rejects with code 'conflict'
#   * unassign: blank clears the operator fields, never agent_bmc_ip
#   * RBAC gate: no asset:bmc:manage capability -> forbidden
#   * audit: every change writes an asset_bmc_assign/unassign record
#   * preservation: heartbeat-shaped upserts (agent fields only) never
#     touch the assignment columns
#   * read model: effective bmc_ip is COALESCE(assigned, agent, mirror)

repo <- normalizePath(file.path(dirname(
  commandArgs(FALSE)[grep("^--file=", commandArgs(FALSE))]), ".."),
  mustWork = FALSE)
if (!dir.exists(file.path(repo, "R"))) repo <- normalizePath(getwd())

tmp <- tempfile("cops-bmc-assign-")
dir.create(tmp, recursive = TRUE)
audit_log <- file.path(tmp, "audit.log")
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_AUDIT_LOG = audit_log,
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
writeLines("hostname,KH,RU,H", csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "identity_resolver.R"))
source(file.path(repo, "R", "identity", "identity_correlation.R"))
source(file.path(repo, "R", "identity", "identity_discovery.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "agent_store.R"))
source(file.path(repo, "R", "inventory_validator.R"))
source(file.path(repo, "R", "inventory_csv.R"))
source(file.path(repo, "R", "inventory_live_sync.R"))

assign("COPS_RACKS_PATH", csv, envir = .GlobalEnv)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}

con <- cops_registry_db(); cops_registry_init(con)

mk_agent <- function(asset_id, host, bmc = "") {
  cops_registry_upsert_asset(list(
    asset_id = asset_id, agent_id = paste0("agent-", asset_id),
    os_hostname = host, canonical_hostname = host,
    agent_bmc_ip = bmc, profile = "cpu", status = "healthy",
    lifecycle_state = "discovered",
    last_seen = cops_registry_now()), con)
}

# =============================================================================
# 1. RBAC gate
# =============================================================================
mk_agent("a-1", "node1", "10.0.1.1")
no_perm <- cops_asset_bmc_assign("a-1", "10.0.9.9", actor = "nobody")
expect(!isTRUE(no_perm$ok) && identical(no_perm$code, "forbidden"),
       "missing asset:bmc:manage capability -> forbidden")

# =============================================================================
# 2. Assign: normalize + stamp + mirror + verify
# =============================================================================
r <- cops_asset_bmc_assign("a-1", " 10.0.1.1 ", actor = "op1",
                           reason = "initial", con = con,
                           require_permission = FALSE)
expect(isTRUE(r$ok) && identical(r$code, "assigned"), "assign ok")
expect_equal(r$bmc_ip, "10.0.1.1", "normalized value returned")
expect(isTRUE(r$verified), "agent report matches -> verified")
a <- cops_registry_get_asset("a-1", con)
expect_equal(cops_or_dash(a$bmc_ip_assigned, ""), "10.0.1.1",
             "assignment persisted")
expect_equal(cops_or_dash(a$bmc_ip_assigned_by, ""), "op1",
             "actor recorded")
expect(nzchar(cops_or_dash(a$bmc_ip_assigned_at, "")),
       "timestamp recorded")
expect(nzchar(cops_or_dash(a$bmc_ip_verified_at, "")),
       "verified_at stamped on match")
expect_equal(cops_or_dash(a$bmc_ip, ""), "10.0.1.1",
             "legacy mirror updated")

# Idempotent re-assign: same value -> unchanged, no churn.
r2 <- cops_asset_bmc_assign("a-1", "10.0.1.1", actor = "op1", con = con,
                            require_permission = FALSE)
expect(isTRUE(r2$ok) && identical(r2$code, "unchanged"),
       "same-value assign is unchanged")

# =============================================================================
# 3. Divergent assignment clears verified; bad input rejected
# =============================================================================
r3 <- cops_asset_bmc_assign("a-1", "10.0.1.9", actor = "op1", con = con,
                            require_permission = FALSE)
expect(isTRUE(r3$ok), "divergent assign ok")
expect(!isTRUE(r3$verified), "divergence reports verified=FALSE")
a <- cops_registry_get_asset("a-1", con)
expect_equal(cops_or_dash(a$bmc_ip_verified_at, ""), "",
             "divergent assignment clears the verified marker")
r_bad <- cops_asset_bmc_assign("a-1", "not-an-ip", actor = "op1",
                             con = con, require_permission = FALSE)
expect(!isTRUE(r_bad$ok) && identical(r_bad$code, "invalid_address"),
       "malformed address rejected")
r_nf <- cops_asset_bmc_assign("ghost", "10.0.9.9", actor = "op1",
                            con = con, require_permission = FALSE)
expect(!isTRUE(r_nf$ok) && identical(r_nf$code, "not_found"),
       "unknown asset rejected")

# =============================================================================
# 4. Conflict: another asset claiming the address through any column
# =============================================================================
mk_agent("a-2", "node2", "10.0.2.2")   # agent-reported
r4 <- cops_asset_bmc_assign("a-1", "10.0.2.2", actor = "op1", con = con,
                            require_permission = FALSE)
expect(!isTRUE(r4$ok) && identical(r4$code, "conflict"),
       "agent-claimed address conflicts")
expect(nrow(r4$conflicts) == 1L && "agent" %in% r4$conflicts$via,
       "conflict reports the claiming asset + via")

# =============================================================================
# 5. Unassign: clears operator fields, preserves agent_bmc_ip
# =============================================================================
r5 <- cops_asset_bmc_assign("a-1", "", actor = "op1", con = con,
                            require_permission = FALSE)
expect(isTRUE(r5$ok) && identical(r5$code, "assigned"),
       "unassign applies")
a <- cops_registry_get_asset("a-1", con)
expect_equal(cops_or_dash(a$bmc_ip_assigned, ""), "", "assignment cleared")
expect_equal(cops_or_dash(a$bmc_ip_assigned_by, ""), "", "actor cleared")
expect_equal(cops_or_dash(a$bmc_ip, ""), "", "legacy mirror cleared")
expect_equal(cops_or_dash(a$agent_bmc_ip, ""), "10.0.1.1",
             "agent-reported value preserved")

# =============================================================================
# 6. Preservation: a real heartbeat never touches assignment columns
# =============================================================================
cops_asset_bmc_assign("a-2", "10.0.2.2", actor = "op2", con = con,
                      require_permission = FALSE)
a2 <- cops_registry_get_asset("a-2", con)
expect(nzchar(cops_or_dash(a2$bmc_ip_verified_at, "")),
       "matching agent report verifies the assignment")
# Real heartbeat — divergent BMC report, same bound agent_id.  The
# heartbeat writes agent_bmc_ip + refreshes the verified marker; the
# assignment columns are never in its write set.
hb <- cops_agent_heartbeat(list(
  agent_id = "agent-a-2", hostname = "node2", bmc_ip = "10.0.2.9",
  bmc_ip_source = "ipmi_inband:lan_print",
  bmc_ip_detected_at = cops_registry_now(),
  version = "1.0.0-1", health = list(status = "ok")))
expect(isTRUE(hb$ok), "heartbeat accepted")
a <- cops_registry_get_asset("a-2", con)
expect_equal(cops_or_dash(a$bmc_ip_assigned, ""), "10.0.2.2",
             "heartbeat preserves the assignment")
expect_equal(cops_or_dash(a$bmc_ip_assigned_by, ""), "op2",
             "assignment actor preserved")
expect_equal(cops_or_dash(a$agent_bmc_ip, ""), "10.0.2.9",
             "agent-reported value updated independently")
expect_equal(cops_or_dash(a$bmc_ip_verified_at, ""), "",
             "verified cleared once the agent diverges")
# Converge: a heartbeat echoing the assignment re-stamps verified.
hb <- cops_agent_heartbeat(list(
  agent_id = "agent-a-2", hostname = "node2", bmc_ip = "10.0.2.2",
  version = "1.0.0-1", health = list(status = "ok")))
a <- cops_registry_get_asset("a-2", con)
expect(nzchar(cops_or_dash(a$bmc_ip_verified_at, "")),
       "matching heartbeat re-stamps the verified marker")

# =============================================================================
# 7. Effective read model: assigned -> agent -> legacy mirror
# =============================================================================
cops_registry_upsert_asset(list(asset_id = "a-3",
  canonical_hostname = "node3", inventory_name = "node3",
  agent_bmc_ip = "10.0.3.1", bmc_ip = "10.0.3.9", profile = "cpu",
  status = "healthy", lifecycle_state = "discovered"), con)
frame <- cops_inventory_frame_db(con)
row3 <- frame[frame$hostname == "node3", , drop = FALSE]
expect_equal(cops_or_dash(row3$bmc_ip[1], ""), "10.0.3.1",
             "no assignment -> effective bmc is agent-reported")
cops_asset_bmc_assign("a-3", "10.0.3.7", actor = "op3", con = con,
                      require_permission = FALSE)
frame <- cops_inventory_frame_db(con)
row3 <- frame[frame$hostname == "node3", , drop = FALSE]
expect_equal(cops_or_dash(row3$bmc_ip[1], ""), "10.0.3.7",
             "assigned value wins the effective column")
expect_equal(cops_or_dash(row3$agent_bmc_ip[1], ""), "10.0.3.1",
             "frame still carries the agent-reported value")
expect_equal(cops_or_dash(row3$bmc_ip_assigned_by[1], ""), "op3",
             "frame carries the assigning actor")

# =============================================================================
# 8. Audit trail
# =============================================================================
audit <- if (file.exists(audit_log)) {
  readLines(audit_log, warn = FALSE)
} else character(0)
expect(any(grepl("asset_bmc_assign", audit, fixed = TRUE)),
       "assign/unassign audited")

cops_registry_close(con)
cat("bmc assignment tests: OK\n")
