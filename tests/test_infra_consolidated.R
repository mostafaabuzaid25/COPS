#!/usr/bin/env Rscript
# tests/test_infra_consolidated.R — consolidated infra poll assertions.
#
# Covers the consolidation contract:
#   1. SNMP is the primary transport — a healthy SNMP poll needs no HTTP.
#   2. SNMP timeout/failure falls through to the Vertiv RPC2 HTTP card.
#   3. Merged snapshots fill SNMP gaps from HTTP; per-record provenance
#      names the transport that actually produced each reading.
#   4. UMS-era cards report auth_required — never scraped as empty data.
#   5. All transports failing -> quality unavailable, never a fake zero.
#   6. The HTTP parser extracts real per-module/per-line/receptacle data
#      from fixture captures of hpcc-pdu-KH01 (Vertiv Rack PDU Card).
#   7. The PDU drawer renders an HTTP-sourced snapshot unchanged.
#   8. Non-PDU infra classes never enter the HTTP transport.
#   9. curl is invoked read-only (GET, -k for self-signed cards only).
#
# Fixtures under tests/fixtures/vertiv_rpc2/ are byte-copies of the live
# hpcc-pdu-KH01 card (10.0.239.22) captured during the integration work.

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "profile_registry.R"))
source(file.path(base, "R", "rack_config.R"))
source(file.path(base, "R", "ssh.R"))
source(file.path(base, "R", "snmp_profiles.R"))
source(file.path(base, "R", "snmp_normalize.R"))
source(file.path(base, "R", "services", "snmp_service.R"))
source(file.path(base, "R", "services", "infra_poll_service.R"))
source(file.path(base, "tests", "fixtures", "snmp_mock.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

fx <- file.path(base, "tests", "fixtures", "vertiv_rpc2")
read_fx <- function(nm)
  paste(readLines(file.path(fx, nm), warn = FALSE), collapse = "\n")

pdu <- list(asset_id = "hpcc-pdu-KH01", hostname = "hpcc-pdu-KH01",
            management_ip = "10.0.239.22", device_class = "pdu",
            vendor = "Vertiv", model = "", serial = "", firmware = "",
            snmp_profile = "vertiv_liebert", snmp_version = "2c",
            snmp_credential_ref = "test-pdu", enabled = "1")

# A fetch_fn double that serves fixture pages by URL — the URL is inside
# the curl command string; bodies carry the __COPS_HTTP_CODE__ marker the
# real curl -w produces.
cops_test_http_fetch <- function(map) {
  force(map)
  function(cmd) {
    # Capture the whole quoted path — a host-greedy `[^ ]*` would leave
    # only the last segment for the /dp/... module pages.
    url <- sub(".*https?://[^/ ']*(/[^']*).*", "\\1", cmd)
    hit <- names(map)[vapply(names(map), function(k)
      grepl(k, url, fixed = TRUE), logical(1))]
    if (!length(hit)) {
      return(list(ok = TRUE,
                  stdout = "\n__COPS_HTTP_CODE__:404", stderr = ""))
    }
    list(ok = TRUE,
         stdout = paste0(read_fx(map[hit[1L]]),
                         "\n__COPS_HTTP_CODE__:200"),
         stderr = "")
  }
}
rpc2_fetch <- cops_test_http_fetch(list(
  "std:2.1.1_0.2.0" = "aps_pdu2.html",
  "rpcAps.htm"      = "aps_pdu1.html",
  "ReceptacleList"  = "receptacles.html",
  "SensorList"      = "sensors.html",
  "/"               = "rpc2_root.html"))
ums_fetch <- cops_test_http_fetch(list("/" = "ums_root.html"))
dead_fetch <- function(cmd)
  list(ok = FALSE, stdout = "", stderr = "curl: (28) Timeout")

# Credential store for the SNMP side — never reaches HTTP.
tmp <- tempfile("infracreds-"); dir.create(tmp)
creds_path <- file.path(tmp, "snmp_creds.json")
jsonlite::write_json(list(credentials = list(
  "test-pdu" = list(version = "2c",
                    community = "TEST_COMMUNITY_DO_NOT_USE"))),
  creds_path, auto_unbox = TRUE)
Sys.chmod(creds_path, "0600")
Sys.setenv(COPS_SNMP_CREDS_FILE = creds_path)
if (exists("COPS_SITE", envir = .GlobalEnv))
  rm("COPS_SITE", envir = .GlobalEnv)

# -- 1. Vertiv RPC2 page parser extracts real values ------------------------
aps <- cops_vertiv_aps_parse(read_fx("aps_pdu1.html"))
check(length(aps$modules) == 2L,
      "1a. explorer parses both PDU modules")
check(isTRUE(abs(aps$modules$pdu1$lines$L1$amps - 3.48) < 0.001) &&
      isTRUE(abs(aps$modules$pdu2$lines$L2$amps - 7.13) < 0.001) &&
      isTRUE(abs(aps$modules$pdu2$lines$L3$pct - 4.7) < 0.001),
      "1b. per-line amps/%load parsed per module")
check(isTRUE(abs(aps$status[["PDU Total Input Power"]]$value |>
                 as.numeric() - 873.6) < 0.01) &&
      identical(aps$info[["PEM Model"]]$value, "MPH-NBV27NOXH30") &&
      identical(aps$info[["PEM Serial Number"]]$value,
                "CM2011NOV150015") &&
      identical(aps$info[["Firmware Version"]]$value, "0-3-4-0"),
      "1c. status/info tables parse watts, model, serial, firmware")
check(identical(aps$page_module, 1L),
      "1d. license plate identifies page module")
check(all(unlist(aps$alarms) == "Inactive"),
      "1e. alarm rows parse as all Inactive")
out <- cops_vertiv_outlets_parse(read_fx("receptacles.html"))
check(length(out) == 54L && identical(out[["1-1-1"]]$state, "On") &&
      identical(out[["1-1-1"]]$name, "Receptacle 1"),
      "1f. 54 receptacles with On/Off state + labels")

# -- 2. HTTP poll produces the snapshot contract ------------------------------
res_http <- cops_vertiv_rpc2_poll(pdu, fetch_fn = rpc2_fetch)
check(isTRUE(res_http$ok) && identical(res_http$family, "rpc2"),
      "2a. rpc2 poll succeeds")
s <- res_http$snapshot
check(identical(s$quality, "good") && identical(s$source, "HTTP") &&
      identical(s$collector, "cops-infra-http"),
      "2b. snapshot quality/source/collector honest")
check(isTRUE(abs(s$metrics$power.input_watts$value - 2478.4) < 0.01),
      "2c. input watts summed across both modules (873.6+1604.8)")
check(isTRUE(abs(s$metrics$electrical.current_amps$value - 7.3) < 0.01) &&
      isTRUE(abs(s$metrics$power.capacity_used_pct$value - 24.3) < 0.01),
      "2d. headline amps/%load = worst line across modules")
check(identical(s$metrics$inventory.model$value, "MPH-NBV27NOXH30") &&
      identical(s$metrics$health.status$value, "normal") &&
      identical(s$metrics$energy.kwh$quality, "good"),
      "2e. model, serial, health, energy normalized")
check(identical(s$metrics$power.input_watts$source_type, "http") &&
      grepl("^http:/", s$metrics$power.input_watts$vendor_oid),
      "2f. per-metric provenance names http transport + page")
check(length(s$tables$phases) == 6L &&
      isTRUE(abs(s$tables$phases[["pdu2.L1"]]$current - 7.25) < 0.01) &&
      isTRUE(abs(s$tables$phases[["pdu1.L2"]]$voltage - 209.6) < 0.01),
      "2g. six phase rows with per-line volts+amps+utilization")
check(length(s$tables$outlets) == 54L && length(s$events) == 0L,
      "2h. outlets populated; zero events when all alarms inactive")

# -- 3. SNMP timeout -> HTTP carries the whole poll ---------------------------
snmp_fail_dir <- tempfile("snmpfail-"); dir.create(snmp_fail_dir)
writeLines("FAIL", file.path(snmp_fail_dir, "get.txt"))
res <- cops_infra_poll_asset(pdu, cadence = "all",
                             exec_fn = cops_test_snmp_exec(snmp_fail_dir),
                             fetch_fn = rpc2_fetch)
check(isTRUE(res$ok) && identical(res$source, "HTTP"),
      "3a. consolidated poll succeeds via HTTP after SNMP timeout")
check(!isTRUE(res$diagnostics$transports$snmp$ok) &&
      isTRUE(res$diagnostics$transports$http$ok) &&
      identical(res$diagnostics$transports$http$family, "rpc2"),
      "3b. diagnostics record snmp failure + http success")
check(isTRUE(abs(res$metrics$power.input_watts$value - 2478.4) < 0.01) &&
      identical(res$metrics$power.input_watts$source_type, "http"),
      "3c. http metrics populate an snmp-failed asset")

# -- 4. Healthy SNMP wins; HTTP fills only the gaps ---------------------------
snmp_dir <- tempfile("snmpok-"); dir.create(snmp_dir)
writeLines(c(
  ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.35.1 9999",
  ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.40.1 8888"),
  file.path(snmp_dir, "get.txt"))
res2 <- cops_infra_poll_asset(pdu, cadence = "all",
                              exec_fn = cops_test_snmp_exec(snmp_dir),
                              fetch_fn = rpc2_fetch)
check(isTRUE(res2$ok),
      "4a. consolidated poll ok when SNMP healthy")
check(isTRUE(res2$metrics$power.output_watts$value == 9999) &&
      identical(res2$metrics$power.output_watts$source_type, "snmp"),
      "4b. SNMP good metrics keep snmp provenance and value")
check(isTRUE(abs(res2$metrics$electrical.current_amps$value - 7.3) < 0.01) &&
      identical(res2$metrics$electrical.current_amps$source_type, "http"),
      "4c. metric SNMP left unavailable filled from HTTP")
check(length(res2$tables$phases) == 6L,
      "4d. phases table merged from HTTP under a good SNMP poll")

# -- 5. Both transports dead -> unavailable, never a fake zero ----------------
res3 <- cops_infra_poll_asset(pdu, cadence = "all",
                              exec_fn = cops_test_snmp_exec(snmp_fail_dir),
                              fetch_fn = dead_fetch)
check(!isTRUE(res3$ok) && identical(res3$quality, "unavailable"),
      "5a. all transports dead -> unavailable")
snap3 <- res3$snapshot %||% res3
good_vals <- Filter(function(r)
  identical(r$quality, "good") && is.finite(r$value %||% NA_real_),
  snap3$metrics %||% list())
check(length(good_vals) == 0L,
      "5b. no fabricated zeros when every transport fails")

# -- 6. UMS card -> auth_required diagnostic, not silent empty ----------------
res4 <- cops_vertiv_rpc2_poll(pdu, fetch_fn = ums_fetch)
check(!isTRUE(res4$ok) && identical(res4$family, "ums") &&
      identical(res4$error, "ums_auth_required"),
      "6a. UMS card reports auth_required honestly")
res4b <- cops_infra_poll_asset(pdu, cadence = "all",
                               exec_fn = cops_test_snmp_exec(snmp_fail_dir),
                               fetch_fn = ums_fetch)
check(!isTRUE(res4b$ok) &&
      identical(res4b$diagnostics$transports$http$family %||%
                res4b$snapshot$diagnostics$transports$http$family, "ums"),
      "6b. consolidated failure names the ums family")

# -- 7. Non-PDU class never enters HTTP --------------------------------------
sw <- modifyList(pdu, list(device_class = "switch",
                           asset_id = "sw-1", hostname = "sw-1"))
http_called <- FALSE
sw_res <- cops_infra_poll_asset(
  sw, cadence = "all",
  exec_fn = cops_test_snmp_exec(snmp_fail_dir),
  fetch_fn = function(cmd) { http_called <<- TRUE
    list(ok = FALSE, stdout = "", stderr = "no") })
check(!isTRUE(http_called),
      "7. non-PDU asset never probes the HTTP transport")

# -- 8. Drawer renders an HTTP-sourced snapshot -------------------------------
suppressPackageStartupMessages(library(shiny))
source(file.path(base, "R", "ui_components.R"))
source(file.path(base, "R", "display_labels.R"))  # cops_display_label — severity/state labels
source(file.path(base, "R", "node_ui.R"))
source(file.path(base, "R", "pdu_ui.R"))
{
  html <- as.character((function(r) r$html %||% r)(
    htmltools::renderTags(cops_pdu_drawer(pdu, res))))
  check(grepl("2,478", html) && grepl("HTTP", html) &&
        grepl("MPH-NBV27NOXH30", html) &&
        grepl("SNMP:", html) && grepl("HTTP:", html),
        "8. drawer shows merged values + per-transport status")
}

# -- 9. Fetch is read-only GET, bounded, scheme-valid ------------------------
captured <- new.env()
fetch_probe <- function(cmd) {
  captured$cmd <- cmd
  list(ok = TRUE, stdout = "<html/>__COPS_HTTP_CODE__:200", stderr = "")
}
cops_infra_http_fetch(pdu, "/rpc/rpcAps.htm", fetch_fn = fetch_probe)
check(grepl("curl -sS", captured$cmd) &&
      grepl("-k", captured$cmd) &&
      grepl("-m ", captured$cmd) &&
      !grepl("POST|PUT|DELETE|-d ", captured$cmd),
      "9a. curl is a read-only bounded GET")
bad <- cops_infra_http_fetch(
  modifyList(pdu, list(management_ip = "10.0.0.1; rm -rf /")),
  "/x", fetch_fn = fetch_probe)
check(!isTRUE(bad$ok) &&
      identical(bad$error, "invalid_management_address"),
      "9b. injected host refused before curl runs")

cat(sprintf("\n%d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL == 0L) 0L else 1L)
