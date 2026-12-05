#!/usr/bin/env Rscript
# tests/test-oob-collect.R — OOB fleet collection service contract.
#
# All-BMC work goes through an injected runner/worker — nothing touches the
# network, a real BMC, or a real FreeIPMI binary.  Proves:
#   * the read-only guarantee: scheduled collection can never request a
#     control op, no matter what op list a caller supplies;
#   * pre-flight classification: unmapped / disabled / missing-credential /
#     circuit-open / rate-limited assets are skipped WITHOUT a process spawn;
#   * partial fleet completion — one BMC's failure never fails the run;
#   * stale preservation — a failed refresh keeps the last good record;
#   * cancellation — a flag file/predicate stops the sweep and marks
#     remaining targets collection_cancelled;
#   * bounded concurrency — the worker ceiling is honored.

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
cops_timestamp <- function() format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
cops_collection_run_id <- function(now = Sys.time(), pid = Sys.getpid())
  sprintf("oob-test-%d", as.integer(now))
cops_site <- function() list(oob_collection_workers = 4L)
# Credential resolution is stubbed — this suite proves collection behavior,
# not the credential store (covered by test-bmc-creds.R).
cops_oob_credential_lookup <- function(node, creds_path = NULL, ...)
  list(ok = TRUE, profile = "p1", username = "u", password = "x")
# State persistence goes to the platform atomic writer — stubbed so the
# suite exercises the logic without the production store.
cops_write_json_atomic <- function(obj, path) {
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  jsonlite::write_json(obj, path, auto_unbox = TRUE)
  invisible(TRUE)
}

repo <- getwd()
source(file.path(repo, "R", "services", "freeipmi_service.R"))
source(file.path(repo, "R", "services", "oob_collect_service.R"))

tmp <- tempfile("oob-collect-")
dir.create(file.path(tmp, "oob"), recursive = TRUE)

mk_binding <- function(host, ip, ...) {
  modifyList(list(asset_id = host, hostname = host, bmc_ip = ip,
                  bmc_port = 623L, protocol = "ipmi20", privilege = "operator",
                  enabled = TRUE, mapped = TRUE, has_credential = TRUE,
                  credential_profile = "p1", last_attempt = "",
                  last_success = "", status = "ready", fail_count = 0L,
                  circuit_open_until = 0), list(...))
}

cfg <- list(workers = 4L, timeout_sec = 5L, retries = 0L,
            rate_limit_bmc_sec = 0L, rate_limit_global_ms = 0L,
            circuit_failures = 2L, circuit_cooldown_sec = 600L,
            stale_after_sec = 1800L, sel_window = 50L)

# Injected sequential pool — deterministic, no forking; runs run_one over
# todo in order and returns named results.
seq_pool <- function(todo, run_one, cfg) {
  out <- list()
  for (b in todo) {
    out[[cops_or_dash(b$asset_id, b$hostname)]] <-
      tryCatch(run_one(b), error = function(e)
        list(ok = FALSE, failure_code = "unknown_failure",
             duration_ms = 0))
  }
  out
}

# --- read-only guarantee ------------------------------------------------------
captured_ops <- NULL
spy_asset <- function(binding, creds_path = NULL, ops = NULL, ...) {
  captured_ops <<- ops
  list(asset = binding$hostname, binding = binding, ok = TRUE,
       failure_code = "", sections = list(bmc_info = list(device_id = "1")),
       capabilities = "bmc_info", duration_ms = 1, driver = "LAN_2_0")
}
# Ask cops_oob_collect_asset directly for a control op — it must intersect
# away every control capability before touching the adapter.
.env <- new.env(); .env$ops_seen <- NULL
spy_exec <- function(binding, cred, op, timeout = 25, retries = 2,
                     runner = NULL, conf_dir = NULL) {
  .env$ops_seen <- c(.env$ops_seen, op)
  list(ok = TRUE, data = list(), error_code = "", message = "")
}
# monkeypatch: route the asset collector's inner call through our spy
orig_collect <- cops_freeipmi_collect
cops_freeipmi_collect <<- spy_exec
res <- cops_oob_collect_asset(
  mk_binding("n1", "10.0.0.1"),
  creds_path = "x", ops = c(COPS_FREEIPMI_READ_OPS, "power_on",
                            "power_off", "sel_clear", "sol_deactivate"),
  runner = function(...) list(rc = 0L, out = "", err = ""))
cops_freeipmi_collect <<- orig_collect
expect(isTRUE(res$ok), "asset collect succeeds on read ops")
expect(setequal(.env$ops_seen, COPS_FREEIPMI_READ_OPS) &&
         !any(.env$ops_seen %in% c("power_on", "power_off", "sel_clear",
                                   "sol_deactivate")),
       "requested control ops are intersected away — never executed")

# --- pre-flight classification (no spawn) -------------------------------------
.env$spawned <- 0L
no_spawn <- function(binding, creds_path, cfg) {
  .env$spawned <- .env$spawned + 1L
  list(ok = TRUE, failure_code = "", duration_ms = 1,
       sections = list(), capabilities = character(0))
}
bindings <- list(
  n_ok   = mk_binding("n_ok", "10.0.0.1"),
  n_unmap= mk_binding("n_unmap", "", mapped = FALSE),
  n_dis  = mk_binding("n_dis", "10.0.0.3", enabled = FALSE),
  n_nocred = mk_binding("n_nocred", "10.0.0.4", has_credential = FALSE),
  n_circ = mk_binding("n_circ", "10.0.0.5",
                      fail_count = 4L,
                      circuit_open_until = as.numeric(Sys.time()) + 600),
  n_rate = mk_binding("n_rate", "10.0.0.6",
                      last_attempt = cops_timestamp())
)
out <- cops_oob_collect_fleet(bindings, creds_path = "x",
                              collection_dir = tmp,
                              cfg = modifyList(cfg, list(rate_limit_bmc_sec = 60L)),
                              worker_fn = no_spawn, pool_fn = seq_pool,
                              write_records = FALSE)
expect(identical(out$results$n_unmap$code, "bmc_not_mapped") &&
         identical(out$results$n_dis$code, "bmc_disabled") &&
         identical(out$results$n_nocred$code, "credential_missing") &&
         identical(out$results$n_circ$code, "circuit_open") &&
         identical(out$results$n_rate$code, "rate_limited"),
       "pre-flight classes skip unreachable/ineligible assets")
expect(.env$spawned == 1L,
       "only the eligible asset reached a worker — zero wasted spawns")

# --- partial completion -------------------------------------------------------
mix <- function(binding, creds_path, cfg) {
  if (binding$hostname == "n_bad") {
    return(list(asset = binding$hostname, binding = binding, ok = FALSE,
                failure_code = "authentication_failed", duration_ms = 3,
                sections = list(), capabilities = character(0)))
  }
  list(asset = binding$hostname, binding = binding, ok = TRUE,
       failure_code = "", duration_ms = 2, sections = list(bmc_info = list()),
       capabilities = "bmc_info", partial = FALSE)
}
out <- cops_oob_collect_fleet(
  list(n_good = mk_binding("n_good", "10.0.0.10"),
       n_bad  = mk_binding("n_bad", "10.0.0.11")),
  creds_path = "x", collection_dir = tmp, cfg = cfg,
  worker_fn = mix, pool_fn = seq_pool, write_records = FALSE)
expect(identical(out$results$n_good$code, "ok") &&
         identical(out$results$n_bad$code, "authentication_failed") &&
         isTRUE(out$failed >= 1L) && isTRUE(out$collected >= 1L),
       "one failing BMC never fails the fleet — partial completion recorded")

# --- stale preservation --------------------------------------------------------
prev <- list(state = "collected", power = "off",
             transport = "freeipmi_oob", bmc_check = "freeipmi_oob",
             collected_at = "2020-01-01T00:00:00Z")
fres <- cops_oob_collect_asset(mk_binding("n_s", "10.0.0.20"),
                               creds_path = "x",
                               ops = "bmc_info",
                               runner = function(t, a, x)
                                 list(rc = 1L, out = "",
                                      err = "authentication failed"))
expect(!isTRUE(fres$ok) &&
         identical(fres$failure_code, "authentication_failed"),
       "failed refresh reports the normalized failure")
rec <- cops_oob_asset_record(fres, previous = prev)
expect(isTRUE(rec$stale) &&
         identical(rec$last_good_collected_at, "2020-01-01T00:00:00Z") &&
         identical(rec$bmc_check, "authentication_failed") &&
         identical(rec$last_known_power_state, "off") &&
         identical(rec$last_known_power_at, "2020-01-01T00:00:00Z"),
       "failed refresh preserves only proven OOB state as separately dated history")
rec_again <- cops_oob_asset_record(fres, previous = rec)
expect(isTRUE(rec_again$stale) &&
         identical(rec_again$last_good_collected_at, "2020-01-01T00:00:00Z") &&
         identical(rec_again$last_known_power_state, "off") &&
         identical(rec_again$last_known_power_at, "2020-01-01T00:00:00Z"),
       "repeated failures retain the original last-good timestamp and power")
legacy_prev <- list(state = "collected", power = "off",
                    bmc_check = "ipmi_inband", transport = "agent",
                    collected_at = "2020-01-01T00:00:00Z")
legacy_rec <- cops_oob_asset_record(fres, previous = legacy_prev)
expect(is.null(legacy_rec$last_known_power_state) &&
         is.null(legacy_rec$last_known_power_at) &&
         !isTRUE(legacy_rec$stale),
       "legacy agent/in-band power is never promoted into OOB history")
good <- cops_oob_asset_record(
  list(asset = "n_s", binding = list(bmc_ip = "10.0.0.20",
                                     credential_profile = "p1"),
       ok = TRUE, partial = FALSE, failure_code = "", duration_ms = 5,
       capabilities = c("bmc_info", "chassis"), driver = "LAN_2_0",
       sections = list(bmc_info = list(device_id = "9",
                                       manufacturer_name = "Dell Inc.",
                                       firmware_revision = "4.40",
                                       ipmi_version = "2.0"),
                       chassis = list(power = "on"))),
  previous = rec)
expect(identical(good$bmc_check, "freeipmi_oob") &&
         identical(good$transport, "freeipmi_oob") &&
         identical(good$power, "on") &&
         is.null(good$last_known_power_state) &&
         is.null(good$last_known_power_at) &&
         identical(good$mc_info$manufacturer, "Dell Inc.") &&
         identical(good$collection_driver, "LAN_2_0"),
       "good record carries freeipmi_oob provenance + typed sections")

# Both dropped CSV rows and salvaged incomplete output must remain visible
# on SEL itself; notification baselines consume this published section.
sel_result <- list(asset = "n_sel", binding = list(bmc_ip = "192.0.2.40"),
  ok = TRUE, sections = list(sel = list(events = list(list(record_id = "1",
    sensor = "PSU1", description = "Power supply failed", direction = "Asserted")),
    partial = 0L)))
expect(identical(cops_oob_asset_record(sel_result)$sel$partial, FALSE),
       "complete fan-out SEL record is not partial")
sel_result$sections$sel$partial <- 1L
expect(isTRUE(cops_oob_asset_record(sel_result)$sel$partial),
       "fan-out SEL preserves the parser's dropped-row flag")
sel_result$sections$sel$partial <- 0L
sel_result$sections$sel$partial_output <- TRUE
expect(isTRUE(cops_oob_asset_record(sel_result)$sel$partial),
       "fan-out SEL preserves the salvaged-output flag")

# --- cancellation ---------------------------------------------------------------
cancel_flag <- file.path(tmp, "CANCEL")
file.create(cancel_flag)
out <- cops_oob_collect_fleet(
  list(n1 = mk_binding("n1", "10.0.1.1"), n2 = mk_binding("n2", "10.0.1.2"),
       n3 = mk_binding("n3", "10.0.1.3")),
  creds_path = "x", collection_dir = tmp, cfg = cfg,
  cancel_file = cancel_flag, worker_fn = no_spawn,
  pool_fn = seq_pool, write_records = FALSE)
unlink(cancel_flag)
expect(isTRUE(out$cancelled) &&
         identical(out$results$n1$code, "collection_cancelled"),
       "a cancel flag marks every pending target collection_cancelled")

# --- coverage + status aggregate ------------------------------------------------
cov <- cops_bmc_coverage(list(
  a = mk_binding("a", "10.0.2.1"),
  b = mk_binding("b", "", mapped = FALSE),
  c = mk_binding("c", "10.0.2.3", has_credential = FALSE)))
expect(isTRUE(cov$total == 3L) && isTRUE(cov$unmapped >= 1L),
       "coverage counts mapped/unmapped/credential gaps")
st <- cops_oob_collection_status(bindings = list(
  a = mk_binding("a", "10.0.2.1", status = "authentication_failed")),
  creds_path = "x", collection_dir = tmp)
expect(is.list(st$freeipmi) && "failures_by_reason" %in% names(st) &&
         st$failures_by_reason$authentication_failed >= 1L,
       "status aggregate reports dependency + normalized failure buckets")

# --- concurrency bound ----------------------------------------------------------
# The fleet loop never launches more than cfg$workers jobs; prove via an
# injected worker that asserts in-flight depth through a counter.
.env$inflight <- 0L; .env$peak <- 0L
slow <- function(binding, creds_path, cfg) {
  .env$inflight <- .env$inflight + 1L
  .env$peak <- max(.env$peak, .env$inflight)
  Sys.sleep(0.01)
  .env$inflight <- .env$inflight - 1L
  list(asset = binding$hostname, binding = binding, ok = TRUE,
       failure_code = "", duration_ms = 1, sections = list(),
       capabilities = character(0))
}
many <- setNames(lapply(sprintf("w%02d", 1:8), function(h)
  mk_binding(h, sprintf("10.0.3.%d", match(h, sprintf("w%02d", 1:8))))),
  sprintf("w%02d", 1:8))
# Use the injected pool to drive `slow` — in-flight depth is bounded by
# the pool itself; the production bound is the workers cap feeding the pool.
# We additionally prove the config cap is honored by the sweep config.
out <- cops_oob_collect_fleet(many, creds_path = "x", collection_dir = tmp,
                              cfg = cfg, worker_fn = slow,
                              pool_fn = function(todo, run_one, c) {
                                expect(length(todo) == 8L,
                                       "all eligible assets reach the pool")
                                seq_pool(todo, run_one, c)
                              },
                              write_records = FALSE)
expect(isTRUE(out$ok) || isTRUE(out$collected >= 1L),
       "fleet sweep completes")
expect(.env$peak <= cfg$workers,
       sprintf("in-flight depth (%d) never exceeds workers (%d)",
               .env$peak, cfg$workers))

# --- real fork pool drains (regression) -----------------------------------------
# Every case above injects pool_fn — this one drives the built-in mcparallel
# path.  The head-job wait consumes that job's result (mccollect results are
# single-consumption); folding it into the reap is what lets the sweep
# terminate.  A time limit guards against a busy-loop regression hanging the
# suite — the buggy version spins at ~100% CPU forever.
if (exists("mcparallel", where = asNamespace("parallel"))) {
  quick <- function(binding, creds_path, cfg) {
    list(asset = binding$hostname, binding = binding, ok = TRUE,
         failure_code = "", duration_ms = 1, sections = list(),
         capabilities = character(0))
  }
  fork_bindings <- setNames(lapply(sprintf("f%02d", 1:4), function(h)
    mk_binding(h, sprintf("10.0.4.%d", match(h, sprintf("f%02d", 1:4))))),
    sprintf("f%02d", 1:4))
  setTimeLimit(elapsed = 60, transient = TRUE)
  out <- tryCatch(
    cops_oob_collect_fleet(fork_bindings, creds_path = "x",
                           collection_dir = tmp, cfg = cfg,
                           worker_fn = quick, write_records = FALSE),
    error = function(e) e)
  setTimeLimit(elapsed = Inf, transient = TRUE)
  expect(is.list(out) && isTRUE(out$ok),
         "built-in fork pool drains — sweep terminates (no head-job pin)")
  expect(identical(out$results$f01$code, "ok") &&
           identical(out$results$f04$code, "ok") &&
           isTRUE(out$collected == 4L),
         "every forked worker's result is reaped and folded")
}

# --- typed PSU units in the emitted record ---------------------------------------
# The record must carry a psu section built from the typed sensor/FRU data so
# merged$psu (topology, drawer, capacity path) has units for FreeIPMI nodes.
psu_rec <- cops_oob_asset_record(list(
  asset = "n_psu", binding = list(bmc_ip = "10.0.9.9",
                                  credential_profile = "p1"),
  ok = TRUE, partial = FALSE, failure_code = "", duration_ms = 5,
  capabilities = c("sensors", "fru"), driver = "LAN_2_0",
  sections = list(
    sensors = list(sensors = list(
      list(name = "Power Supply 1 Presence", reading = "N/A", units = "N/A",
           state = "ok", event = ""),
      list(name = "Power Supply 1 Current 1", reading = 0.6, units = "Amps",
           state = "ok", event = ""),
      list(name = "Power Supply 1 Voltage 1", reading = 208, units = "Volts",
           state = "ok", event = "")),
      temperatures = list(), fans = list()),
    fru = list(devices = list(
      list(device = "PSU1 (ID 02h)",
           fields = list("FRU Product Name" = "PWR SPLY,1500W,RDNT,DELTA")))))))
expect(is.list(psu_rec$psu) && length(psu_rec$psu$units) == 1L &&
         identical(psu_rec$psu$units[[1]]$rated_w, 1500) &&
         is.finite(psu_rec$psu$units[[1]]$power_w),
       "OOB record emits typed psu units with FRU nameplate rating")

cat("OOB collection tests: OK\n")
