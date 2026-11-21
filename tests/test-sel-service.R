#!/usr/bin/env Rscript
# tests/test-sel-service.R — unified SEL service (OOB-only).
#
# CopsSelService (R/services/sel_service.R) is the single SEL boundary.
# In-band IPMI is purged: there is exactly ONE transport — the FreeIPMI
# out-of-band control plane.
#
#   read:  one explicit OOB read (snapshot cache first when enabled).
#          An OOB failure is terminal and honest — no agent leg exists.
#   clear: exactly one OOB `ipmi-sel --clear`, then one verification
#          re-read.  An executed-but-unprovable clear is UNVERIFIED —
#          never a fabricated empty SEL, never a second clear.
#
# All I/O is injected — no BMC, agent, or FreeIPMI binary is touched.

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
# No collection dirs in the sandbox — store publish is disabled per-call.
COPS_COLLECTION_DIR <- NULL
COPS_MERGED_DIR <- NULL

source(file.path(base, "R", "services", "sel_service.R"))
real_sel_store_publish <- cops_sel_store_publish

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

oob_state <- new.env()
oob_state$reads <- 0L
oob_state$clears <- 0L
oob_read <- function(n) {
  oob_state$reads <- oob_state$reads + 1L
  list(ok = TRUE, data = list(status = "ok", events = events1, entries = 1L,
                              source = "freeipmi_oob",
                              collected_at = cops_timestamp()))
}
oob_read_empty <- function(n) {
  oob_state$reads <- oob_state$reads + 1L
  list(ok = TRUE, data = list(status = "ok", events = list(), entries = 0L,
                              source = "freeipmi_oob",
                              collected_at = cops_timestamp()))
}
oob_read_fail <- function(n) {
  oob_state$reads <- oob_state$reads + 1L
  cops_error("authentication_failed", "OOB auth failed")
}
oob_clear_ok <- function(n) {
  oob_state$clears <- oob_state$clears + 1L
  list(ok = TRUE, data = list(cleared = TRUE))
}
oob_clear_fail <- function(n) {
  oob_state$clears <- oob_state$clears + 1L
  cops_error("unreachable", "oob down")
}
reset <- function() { oob_state$reads <- 0L; oob_state$clears <- 0L
                      reset_store() }

# --- read: one OOB read, provenance-stamped ----------------------------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         oob_read = oob_read, publish = FALSE)
expect(isTRUE(res$ok), "OOB read succeeds")
expect(oob_state$reads == 1L, "exactly one OOB read is attempted")
expect(identical(res$data$source_type, "oob") &&
       identical(res$data$transport, "freeipmi_oob") &&
       identical(res$data$source_label, "OOB FreeIPMI"),
       "read is stamped source=oob transport=freeipmi_oob")
expect(length(res$data$events) == 1L, "events pass through")

# --- empty valid SEL is a real answer ----------------------------------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         oob_read = oob_read_empty, publish = FALSE)
expect(isTRUE(res$ok) && length(res$data$events) == 0L,
       "empty SEL returns SEL EMPTY — a valid answer, never a failure")

# --- OOB failure is terminal: honest unavailability, no retry -----------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         oob_read = oob_read_fail, publish = FALSE)
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_unavailable"),
       "OOB failure reports SEL unavailable — never a fake empty SEL")
expect(oob_state$reads == 1L,
       "exactly one read attempt — no fallback transport exists")
diag <- res$data$diagnostics
expect(identical(diag$primary$source, "oob") &&
       identical(diag$primary$error, "authentication_failed"),
       "diagnostics retain the OOB attempt")
expect(is.null(diag$fallback),
       "no fallback leg exists in diagnostics")

# --- injected error (not cops_error) is normalized ----------------------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         oob_read = function(n) stop("exec blew up"),
                         publish = FALSE)
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_unavailable"),
       "a thrown read error normalizes to sel_unavailable")

# --- provenance propagation through the cached snapshot path ------------------
cops_cached_sel <- function(node) list(ok = TRUE, data = list(
  status = "ok", events = list(), entries = 0L, source = "snapshot",
  source_type = "oob", transport = "freeipmi_oob", source_label = "OOB FreeIPMI",
  collected_at = cops_timestamp(), cached = TRUE))
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = TRUE,
                         publish = FALSE)
expect(identical(res$data$source_type, "oob"),
       "cached OOB-sourced record keeps its provenance badge")
expect(oob_state$reads == 0L, "cache hit performs no OOB session")
cops_cached_sel <- function(node) NULL

# --- store publish on successful read ----------------------------------------
reset()
res <- cops_svc_sel_read("node01", actor = "operator", use_cache = FALSE,
                         oob_read = oob_read, publish = TRUE)
expect(isTRUE(res$ok) && identical(store_state$published$source_type, "oob"),
       "successful read publishes OOB-stamped record")
saved_patch <- cops_sel_store_patch
cops_sel_store_patch <- function(node, update_fn) {
  store_state$record <- update_fn(list())
  invisible(TRUE)
}
real_sel_store_publish("node01", modifyList(res$data, list(partial = TRUE)))
expect(isTRUE(store_state$record$partial) &&
       identical(store_state$record$events, res$data$events),
       "published SEL preserves partial status so it cannot seed a trusted baseline")
real_sel_store_publish("node01", res$data)
expect(identical(store_state$record$partial, FALSE),
       "complete SEL publication clears any previous partial status")
cops_sel_store_patch <- saved_patch

# --- clear: one OOB clear + one verification read ------------------------------
reset()
read_calls <- 0L
res <- cops_svc_sel_clear("node01", actor = "operator",
                          oob_clear = oob_clear_ok,
                          read = function(n) { read_calls <<- read_calls + 1L
                                               oob_read_empty(n) })
expect(isTRUE(res$ok), "OOB clear + empty re-read verifies")
expect(oob_state$clears == 1L, "exactly one OOB clear ran")
expect(read_calls == 1L, "exactly one verification read ran")
expect(isTRUE(res$data$clear_verified) &&
       identical(res$data$clear_source, "oob"),
       "verified clear is stamped clear_source=oob")
expect(any(grepl("sel.clear.executed", audit_state$actions, fixed = TRUE)) &&
       any(grepl("sel.clear.verified", audit_state$actions, fixed = TRUE)),
       "verified clear audits executed + verified")

# An ok response with malformed/dropped rows does not prove an empty log.
reset()
read_calls <- 0L
res <- cops_svc_sel_clear("node01", actor = "operator",
  oob_clear = oob_clear_ok, read = function(n) {
    read_calls <<- read_calls + 1L
    partial <- oob_read_empty(n)
    partial$data$partial <- TRUE
    partial
  })
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_clear_unverified") &&
       isTRUE(res$data$clear_executed) && !isTRUE(res$data$clear_verified),
       "partial verification cannot prove that the SEL was cleared")
expect(oob_state$clears == 1L && read_calls == 1L,
       "partial verification never triggers a second clear or verification read")
expect(length(store_state$marks) == 1L &&
       identical(store_state$marks[[1]]$sel_state, "unknown_after_clear") &&
       !isTRUE(store_state$marks[[1]]$clear_verified),
       "partial verification persists an unverified SEL state")

# --- clear dispatch failure: nothing executed, sel_clear_failed ---------------
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
                          oob_clear = oob_clear_fail,
                          read = function(n) oob_read_empty(n))
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_clear_failed"),
       "failed clear dispatch reports sel_clear_failed")
expect(isTRUE(!res$data$clear_executed),
       "clear_executed=FALSE — the command never ran")
expect(any(grepl("sel.clear.failed", audit_state$actions, fixed = TRUE)),
       "failed clear is audited")

# --- §15: clear executed + verification read fails -> UNVERIFIED --------------
reset()
read_calls <- 0L
res <- cops_svc_sel_clear("node01", actor = "operator",
                          oob_clear = oob_clear_ok,
                          read = function(n) {
                            read_calls <<- read_calls + 1L
                            cops_error("timeout", "verification read failed")
                          })
expect(!isTRUE(res$ok), "executed-but-unverified clear is NOT ok")
expect(identical(res$error$status, "sel_clear_unverified"),
       "error_code is sel_clear_unverified")
expect(isTRUE(res$data$clear_executed) && !isTRUE(res$data$clear_verified),
       "clear_executed=TRUE, clear_verified=FALSE")
expect(identical(res$data$sel_state, "unknown_after_clear"),
       "sel_state is unknown_after_clear")
expect(oob_state$clears == 1L,
       "no second clear — exactly one OOB clear ran")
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

# --- clear ran + verification read succeeded but records remain ---------------
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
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

# --- injected clear error normalizes to failure --------------------------------
reset()
res <- cops_svc_sel_clear("node01", actor = "operator",
                          oob_clear = function(n) stop("clear blew up"),
                          read = function(n) oob_read_empty(n))
expect(!isTRUE(res$ok) && identical(res$error$status, "sel_clear_failed"),
       "a thrown clear error normalizes to sel_clear_failed")

# --- source_status reports OOB availability only ------------------------------
st <- cops_svc_sel_source_status("node01", actor = "operator")
expect(isTRUE(st$oob) && identical(st$transport, "freeipmi_oob"),
       "source_status reports the OOB transport")
cops_is_permitted <- function(actor, perm, roles = NULL) FALSE
st <- cops_svc_sel_source_status("node01", actor = "guest")
expect(!isTRUE(st$oob) && identical(st$oob_reason, "permission_denied"),
       "source_status reports the denial reason, never hides it")
cops_is_permitted <- function(actor, perm, roles = NULL) identical(actor, "operator")

cat("unified SEL service tests: OK\n")
