#!/usr/bin/env Rscript
# tests/test-sel-service.R — unified SEL service decision tree.
#
# CopsSelService (R/services/sel_service.R) is the single source-agnostic
# SEL boundary.  The UI never picks a transport; the service decides:
#
#   read:  transport order is site$sel_source — "agent_first" (legacy, and
#          what most of this file pins) tries the Target Agent's in-band
#          IPMI first; "oob_first" (the production default) tries LANplus
#          first.  The secondary transport runs ONLY when the primary read
#          FAILED — never merely because the event count is zero.
#   clear: exactly one provider executes per request.  LANplus sel clear
#          runs only when the agent provably never executed (offline,
#          unreachable, unsupported).  Authorization denials, command
#          failures, and timeouts never fall back — the clear may have run.
#
# All I/O is injected — no agent, BMC, or ipmitool is touched.

`%||%` <- function(x, y) if (is.null(x)) y else x
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

base <- getwd()
source(file.path(base, "R", "auth", "permissions.R"))

# --- platform stubs ---------------------------------------------------------
cops_validate_node <- function(node) {
  if (is.null(node) || !grepl("^[A-Za-z0-9._-]+$", as.character(node)[1L])) NULL
  else as.character(node)[1L]
}
cops_error <- function(status, message, detail = NULL, data = NULL) {
  list(ok = FALSE,
       error = list(status = status, message = message, detail = detail),
       data = data)
}
cops_timestamp <- function() "2026-09-17T00:00:00Z"
cops_oob_enabled <- function() TRUE
cops_oob_endpoint <- function(node) list(ok = TRUE, bmc_ip = "10.0.0.40",
                                         cred = list(ok = TRUE))
cops_is_permitted <- function(actor, perm, roles = NULL) identical(actor, "operator")
cops_cached_sel <- function(node) NULL
cops_audit_log <- function(...) invisible(TRUE)
# Transport order under test — the suite's legacy cases pin agent_first;
# order-specific cases switch sel_src$v per block.
sel_src <- new.env(); sel_src$v <- "agent_first"
cops_site <- function() list(sel_source = sel_src$v)
# No collection dirs in the sandbox — store publish is disabled per-call.
COPS_COLLECTION_DIR <- NULL
COPS_MERGED_DIR <- NULL

source(file.path(base, "R", "services", "sel_service.R"))

# Store/audit recorders — defined after the source so they override the
# real implementations.  The store must never receive a fabricated empty
# SEL; the audit must carry the distinct sel.clear.* outcomes.
store_state <- new.env()
store_state$published <- NULL
store_state$marks <- list()
cops_sel_store_publish <- function(node, data) {
  store_state$published <- data
  invisible(TRUE)
}
cops_sel_store_mark <- function(node, fields) {
  store_state$marks[[length(store_state$marks) + 1L]] <- fields
  invisible(TRUE)
}
audit_state <- new.env()
audit_state$actions <- character(0)
cops_audit_log <- function(action, ...) {
  audit_state$actions <- c(audit_state$actions, action)
  invisible(TRUE)
}
reset_store <- function() {
  store_state$published <- NULL
  store_state$marks <- list()
  audit_state$actions <- character(0)
}

events1 <- list(
  list(record_id = "12", severity = "Critical", timestamp = "2026-09-16 10:00",
       sensor = "PSU1", description = "Power Supply failed", state = "Asserted"))

agent_ok <- function(n) list(ok = TRUE, data = list(
  status = "ok", events = events1, entries = 1L, source = "ipmi_inband",
  collected_at = cops_timestamp()))
agent_empty <- function(n) list(ok = TRUE, data = list(
  status = "ok", events = list(), entries = 0L, source = "ipmi_inband",
  collected_at = cops_timestamp()))
agent_fail <- function(status) function(n)
  cops_error(status, sprintf("agent failed: %s", status))

oob_state <- new.env()
oob_state$reads <- 0L
oob_state$clears <- 0L
oob_read <- function(n) {
  oob_state$reads <- oob_state$reads + 1L
  list(ok = TRUE, data = list(status = "ok", events = events1, entries = 1L,
                              source = "freeipmi_oob",
                              collected_at = cops_timestamp()))
}
oob_read_fail <- function(n) {
  oob_state$reads <- oob_state$reads + 1L
  cops_error("lanplus_authentication_failed", "OOB auth failed")
}
oob_clear_ok <- function(n) {
  oob_state$clears <- oob_state$clears + 1L
  list(ok = TRUE, data = list(cleared = TRUE))
}
agent_clear_state <- new.env()
agent_clear_state$clears <- 0L
agent_clear_ok <- function(n) {
  agent_clear_state$clears <- agent_clear_state$clears + 1L
  list(ok = TRUE, data = list(status = "ok", events = list(), entries = 0L,
                              clear_verified = TRUE))
}
agent_clear_fail <- function(status) function(n) {
  agent_clear_state$clears <- agent_clear_state$clears + 1L
  cops_error(status, sprintf("agent clear failed: %s", status))
}
reset <- function() { oob_state$reads <- 0L; oob_state$clears <- 0L
                      agent_clear_state$clears <- 0L; reset_store() }

# --- §36: agent primary — OOB is never invoked -------------------------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_ok, oob_read = oob_read,
                         publish = FALSE)
expect(isTRUE(res$ok), "agent-primary read succeeds")
expect(identical(res$data$source_type, "agent") &&
       identical(res$data$transport, "local_ipmi"),
       "agent read is stamped source=agent transport=local_ipmi")
expect(oob_state$reads == 0L, "LANplus is NOT invoked when the agent succeeds")
expect(length(res$data$events) == 1L, "agent events pass through")

# --- §38: empty valid SEL is a real answer — no fallback ---------------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_empty, oob_read = oob_read,
                         publish = FALSE)
expect(isTRUE(res$ok) && length(res$data$events) == 0L,
       "empty agent SEL returns SEL EMPTY")
expect(oob_state$reads == 0L,
       "zero records NEVER triggers OOB fallback")

# --- §37: agent failure -> exactly one OOB read with provenance --------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_fail("agent_offline"),
                         oob_read = oob_read, publish = FALSE)
expect(isTRUE(res$ok), "OOB fallback read succeeds when agent is offline")
expect(oob_state$reads == 1L, "exactly one LANplus read is attempted")
expect(identical(res$data$source_type, "oob") &&
       identical(res$data$transport, "freeipmi_oob") &&
       identical(res$data$source_label, "OOB FreeIPMI"),
       "fallback read is stamped source=oob transport=freeipmi_oob")
expect(identical(res$data$fallback_from, "agent_offline"),
       "fallback result records which agent failure triggered it")

# --- §40: both sources fail -> honest unavailability, both diagnostics -------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_fail("timeout"),
                         oob_read = oob_read_fail, publish = FALSE)
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_unavailable"),
       "dual failure reports SEL unavailable, never a fake empty SEL")
diag <- res$data$diagnostics
expect(identical(diag$primary$source, "agent") &&
       identical(diag$primary$error, "timeout"),
       "diagnostics retain the agent attempt")
expect(identical(diag$fallback$source, "oob") &&
       identical(diag$fallback$error, "lanplus_authentication_failed"),
       "diagnostics retain the OOB attempt")

# --- oob_first (production default): LANplus leads, agent never touched ------
sel_src$v <- "oob_first"
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_ok, oob_read = oob_read,
                         publish = FALSE)
expect(isTRUE(res$ok) && oob_state$reads == 1L,
       "oob_first serves the read over LANplus")
expect(identical(res$data$source_type, "oob") &&
       identical(res$data$transport, "freeipmi_oob"),
       "oob_first result is stamped source=oob transport=freeipmi_oob")

# oob_first: OOB failure falls back to the agent exactly once
agent_calls <- new.env(); agent_calls$n <- 0L
agent_counted <- function(n) { agent_calls$n <- agent_calls$n + 1L
                               agent_ok(n) }
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_counted,
                         oob_read = oob_read_fail, publish = FALSE)
expect(isTRUE(res$ok) && agent_calls$n == 1L,
       "oob_first falls back to the agent once when LANplus fails")
expect(identical(res$data$source_type, "agent") &&
       identical(res$data$fallback_from, "lanplus_authentication_failed"),
       "agent fallback stamps source=agent + fallback_from=oob error")

# oob_only: the agent is never invoked, failure is terminal
agent_calls$n <- 0L
sel_src$v <- "oob_only"
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_counted,
                         oob_read = oob_read_fail, publish = FALSE)
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_unavailable"),
       "oob_only reports unavailable on OOB failure")
expect(agent_calls$n == 0L, "oob_only NEVER invokes the agent transport")
expect(is.null(res$data$diagnostics$fallback),
       "oob_only diagnostics show a single-attempt primary")

# agent_only: OOB is never invoked
sel_src$v <- "agent_only"
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_fail("timeout"),
                         oob_read = oob_read, publish = FALSE)
expect(!isTRUE(res$ok) && oob_state$reads == 0L,
       "agent_only NEVER invokes the LANplus transport")

# invalid value falls back to the production default order (oob_first)
sel_src$v <- "bogus"
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         agent_read = agent_ok, oob_read = oob_read,
                         publish = FALSE)
expect(isTRUE(res$ok) && oob_state$reads == 1L,
       "unknown sel_source falls back to oob_first")
sel_src$v <- "agent_first"

# --- clear: agent succeeds -> one agent clear, zero OOB clears ----------------
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_ok,
                          oob_clear = oob_clear_ok,
                          read = function(n) agent_empty(n))
expect(isTRUE(res$ok), "agent clear succeeds")
expect(agent_clear_state$clears == 1L && oob_state$clears == 0L,
       "agent clear ran once; OOB clear was never dispatched")
expect(identical(res$data$clear_source, "agent"),
       "clear result is stamped clear_source=agent")

# --- §39: agent unreachable -> one OOB clear, one refresh read ----------------
reset()
oob_state$clears <- 0L
read_calls <- 0L
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("agent_offline"),
                          oob_clear = oob_clear_ok,
                          read = function(n) { read_calls <<- read_calls + 1L
                                               agent_empty(n) })
expect(isTRUE(res$ok), "OOB fallback clear succeeds")
expect(agent_clear_state$clears == 1L && oob_state$clears == 1L,
       "exactly one OOB clear after the failed agent attempt")
expect(read_calls == 1L, "exactly one refresh read follows the clear")
expect(isTRUE(res$data$clear_verified) &&
       identical(res$data$clear_source, "oob"),
       "fallback clear is verified and stamped clear_source=oob")

# --- §22: authorization failure is terminal — never a second clear ------------
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("authorization"),
                          oob_clear = oob_clear_ok,
                          read = function(n) agent_empty(n))
expect(!isTRUE(res$ok) && identical(res$error$status, "authorization"),
       "agent authorization denial is returned verbatim")
expect(oob_state$clears == 0L,
       "no OOB clear after an explicit authorization failure")
expect(identical(res$data$fallback_skipped, "agent_reached"),
       "the skipped fallback is recorded for audit")

# --- never clear twice: timeout may have delivered the clear -----------------
# A timeout means the clear may have executed → sel_clear_unverified, the
# stored record is marked unknown_after_clear, and NO provider retries.
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("timeout"),
                          oob_clear = oob_clear_ok,
                          read = function(n) agent_empty(n))
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_clear_unverified"),
       "agent clear timeout is an unverified clear — never a success")
expect(isTRUE(res$data$clear_executed) && !isTRUE(res$data$clear_verified) &&
       identical(res$data$sel_state, "unknown_after_clear"),
       "timeout reports executed-but-unverified, not a failed clear")
expect(oob_state$clears == 0L,
       "timeout NEVER falls back — never clear twice")
expect(length(store_state$marks) == 1L &&
       identical(store_state$marks[[1]]$sel_state, "unknown_after_clear"),
       "the stored record is marked unknown_after_clear, events preserved")
expect(is.null(store_state$published),
       "no fabricated SEL record is published after a timeout clear")

# --- both clears unavailable -> dual diagnostics ------------------------------
reset()
oob_clear_fail <- function(n) { oob_state$clears <- oob_state$clears + 1L
                                cops_error("lanplus_unreachable", "oob down") }
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("agent_offline"),
                          oob_clear = oob_clear_fail,
                          read = function(n) agent_empty(n))
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_clear_failed"),
       "dual clear failure reports sel_clear_failed")
expect(identical(res$data$diagnostics$fallback$error, "lanplus_unreachable"),
       "clear diagnostics retain the OOB attempt")

# --- §28: source recovery — agent preferred again after it heals --------------
reset()
res1 <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                          agent_read = agent_fail("agent_offline"),
                          oob_read = oob_read, publish = FALSE)
expect(identical(res1$data$source_type, "oob"), "T0: agent down -> OOB serves")
res2 <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                          agent_read = agent_ok, oob_read = oob_read,
                          publish = FALSE)
expect(identical(res2$data$source_type, "agent"),
       "T1: agent healed -> agent is preferred again (no OOB pinning)")

# --- provenance propagation through the cached snapshot path ------------------
cops_cached_sel <- function(node) list(ok = TRUE, data = list(
  status = "ok", events = list(), entries = 0L, source = "snapshot",
  source_type = "oob", transport = "freeipmi_oob", source_label = "OOB FreeIPMI",
  collected_at = cops_timestamp(), cached = TRUE))
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = TRUE,
                         publish = FALSE)
expect(identical(res$data$source_type, "oob"),
       "cached OOB-sourced record keeps its provenance badge")
cops_cached_sel <- function(node) NULL

# --- §15: OOB clear executed + verification read fails -> UNVERIFIED ---------
# The canonical dangerous case: the destructive command ran, but nothing
# proves the resulting state.  The service must report it as unverified —
# never ok=TRUE, never a fabricated empty SEL, never a second clear.
reset()
read_calls <- 0L
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("agent_offline"),
                          oob_clear = oob_clear_ok,
                          read = function(n) {
                            read_calls <<- read_calls + 1L
                            cops_error("lanplus_timeout",
                                       "verification read failed")
                          })
expect(!isTRUE(res$ok), "executed-but-unverified clear is NOT ok")
expect(identical(res$error$status, "sel_clear_unverified"),
       "error_code is sel_clear_unverified")
expect(isTRUE(res$data$clear_executed) && !isTRUE(res$data$clear_verified),
       "clear_executed=TRUE, clear_verified=FALSE")
expect(identical(res$data$sel_state, "unknown_after_clear"),
       "sel_state is unknown_after_clear")
expect(agent_clear_state$clears == 1L && oob_state$clears == 1L,
       "no second clear on ANY provider — exactly one OOB clear ran")
expect(read_calls == 1L, "exactly one verification read ran")
expect(is.null(store_state$published),
       "no events=[] publication — the fake empty SEL is never written")
expect(length(store_state$marks) == 1L &&
       identical(store_state$marks[[1]]$sel_state, "unknown_after_clear") &&
       isTRUE(store_state$marks[[1]]$clear_executed) &&
       !isTRUE(store_state$marks[[1]]$clear_verified),
       "previous SEL record is kept and marked unknown_after_clear")
expect(any(grepl("sel.clear.executed", audit_state$actions, fixed = TRUE)) &&
       any(grepl("sel.clear.unverified", audit_state$actions, fixed = TRUE)),
       "audit carries sel.clear.executed and sel.clear.unverified")
expect(!any(grepl("sel.clear.verified", audit_state$actions, fixed = TRUE)),
       "no sel.clear.verified audit — nothing was verified")

# --- clear ran + verification read succeeded but records remain --------------
# Same unverified outcome: the read proves the clear did not empty the log.
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("agent_offline"),
                          oob_clear = oob_clear_ok,
                          read = function(n) oob_read(n))
expect(!isTRUE(res$ok) &&
       identical(res$error$status, "sel_clear_unverified"),
       "records remaining after clear is unverified, not success")
expect(isTRUE(res$data$clear_executed) && !isTRUE(res$data$clear_verified),
       "remaining records: executed=TRUE verified=FALSE")
expect(oob_state$clears == 1L,
       "no second clear after verification found remaining records")
expect(any(grepl("sel.clear.unverified", audit_state$actions, fixed = TRUE)),
       "unverified outcome is audited")

# --- verified clear audits sel.clear.verified --------------------------------
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("agent_offline"),
                          oob_clear = oob_clear_ok,
                          read = function(n) agent_empty(n))
expect(isTRUE(res$ok) && isTRUE(res$data$clear_verified),
       "clean OOB clear + empty re-read verifies")
expect(any(grepl("sel.clear.executed", audit_state$actions, fixed = TRUE)) &&
       any(grepl("sel.clear.verified", audit_state$actions, fixed = TRUE)),
       "verified clear audits executed + verified")

# --- clear that failed before execution audits sel.clear.failed --------------
reset()
oob_clear_fail2 <- function(n) cops_error("lanplus_unreachable", "oob down")
res <- cops_svc_sel_clear("node01", actor = "operator",
                          agent_clear = agent_clear_fail("agent_offline"),
                          oob_clear = oob_clear_fail2,
                          read = function(n) agent_empty(n))
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_clear_failed"),
       "both clears failing reports sel_clear_failed")
expect(!isTRUE(res$data$clear_executed),
       "nothing executed — clear_executed=FALSE")
expect(any(grepl("sel.clear.failed", audit_state$actions, fixed = TRUE)),
       "failed clear audits sel.clear.failed")
expect(is.null(store_state$published) && length(store_state$marks) == 0L,
       "a failed clear never touches the stored record")

cat("unified SEL service tests: OK\n")
