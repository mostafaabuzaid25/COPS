#!/usr/bin/env Rscript
# The actual read-only status service with supplied bindings; no BMC contact.
source("R/utils.R"); source("R/services/oob_collect_service.R")
tmp <- tempfile("cops-oob-counts-"); dir.create(tmp)
cops_site <- function() list()
cops_freeipmi_detect <- function() list(ok = FALSE, version = "fixture", missing = "fixture", pinned_ok = FALSE)
cops_bmc_bindings_fleet <- function(...) stop("Unexpected fleet resolution")
results <- list()
check <- function(name, expression) {
  value <- tryCatch(isTRUE(force(expression)), error = function(e) e)
  ok <- identical(value, TRUE)
  results[[length(results) + 1L]] <<- list(name = name, ok = ok,
    error = if (inherits(value, "error")) conditionMessage(value) else NULL)
  cat(if (ok) "PASS " else "FAIL ", name, "\n", sep = "")
}
status <- function(bindings) cops_oob_collection_status(bindings = bindings, collection_dir = tmp)
binding <- function(state, stale = FALSE) list(status = state, mapped = TRUE,
  bmc_ip = "192.0.2.1", has_credential = FALSE, enabled = TRUE, protocol = "ipmi20",
  last_success = if (stale) "2026-10-25T00:00:00Z" else NULL,
  last_attempt = if (stale) "2026-10-25T02:00:00Z" else NULL)
check("empty bindings produce genuine zero coverage and no failures", {
  value <- status(list()); identical(value$coverage$total, 0L) && identical(value$failures_by_reason, list())
})
check("ready reachable collected blank and NULL statuses are not failures", {
  value <- status(list(a = binding("ready"), b = binding("reachable"),
    c = binding("collected"), d = binding(""), e = binding(NULL)))
  identical(value$failures_by_reason, list()) && value$coverage$reachable == 2L
})
check("first non-ready binding increments a numeric zero", {
  value <- status(list(a = binding("credential_missing")))
  identical(value$failures_by_reason$credential_missing, 1L)
})
check("repeated reasons accumulate exact numeric counts", {
  value <- status(list(a = binding("credential_missing"), b = binding("credential_missing"), c = binding("unreachable")))
  identical(value$failures_by_reason, list(credential_missing = 2L, unreachable = 1L))
})
check("stale identity and failure reason coexist without changing timestamps", {
  bindings <- list(a = binding("unreachable", TRUE), b = binding("credential_missing"))
  before <- bindings; value <- status(bindings)
  identical(value$stale_assets, "a") && identical(bindings, before) && value$failures_by_reason$unreachable == 1L
})
check("unknown failure reason remains distinct and visible", identical(status(list(a = binding("future_reason")))$failures_by_reason$future_reason, 1L))
check("ten-field metadata inputs retain units and absent last-run semantics", {
  value <- status(list(a = binding("credential_missing")))
  value$workers == 8L && value$timeout_sec == 25L && value$rate_limit_bmc_sec == 60L && identical(value$last_run, list()) && value$protocol_coverage$ipmi20 == 1L
})
cat("RESULTS_JSON ", jsonlite::toJSON(results, auto_unbox = TRUE), "\n", sep = "")
passed <- sum(vapply(results, function(r) r$ok, logical(1)))
cat(sprintf("OOB Collection status count tests: %d/%d\n", passed, length(results)))
if (passed != length(results)) quit(status = 1L)
cat("OOB Collection status count tests: OK\n")
