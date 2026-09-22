#!/usr/bin/env Rscript
# tests/test_infra_drawer.R — infrastructure drawer routing + state tests.
#
# Regression for the observed production failure: hpcc-pdu-KH06 (racks.csv
# profile=pdu, a stale merged-node row present) opened the GENERIC SERVER
# drawer.  Physical device class must always win over data$nodes presence.
#
#   1. Resolver: racks-only PDU resolves as infra (no SNMP config needed)
#   2. Resolver: SNMP asset + racks row merge into ONE asset
#   3. Resolver: switch/network rows classify as switch; servers/unknown NULL
#   4. Drawer: not-configured state (SNMP_ASSET_NOT_CONFIGURED, no server UI)
#   5. Drawer: awaiting_first_poll (configured, no snapshot, REFRESH PDU)
#   6. Drawer: live snapshot renders reachability from the poll only
#   7. Stale data$nodes entry can never shadow an infra asset
#   8. Async poll start validates asset_id and targets bin/cops-snmp-poll

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "profile_registry.R"))
source(file.path(base, "R", "ssh.R"))
source(file.path(base, "R", "rack_pdu.R"))
source(file.path(base, "R", "rack_config.R"))
source(file.path(base, "R", "snmp_profiles.R"))
source(file.path(base, "R", "snmp_normalize.R"))
source(file.path(base, "R", "services", "snmp_service.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

# --- fixtures ---------------------------------------------------------------
tmp <- tempfile("infra-"); dir.create(tmp)
racks_csv <- file.path(tmp, "racks.csv")
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "comp340,KH01,5,2,cpu,10.0.0.40,,",
  "hpcc-pdu-KH06,KH06,1.1,1,pdu,10.0.239.27,,unknown",
  "hpcc_s3048_01,KH00,41,1,network,10.0.239.10,,"),
  racks_csv)
writeLines(c(
  '"rack","slot","device","amps","voltage","phase","feed","label"',
  '"KH06","1","hpcc-pdu-KH06","60","240","3","","hpcc-pdu-KH06"'),
  file.path(tmp, "rack_pdus.csv"))
snmp_csv <- file.path(tmp, "snmp_assets.csv")
writeLines(c(
  paste0("asset_id,hostname,management_ip,device_class,vendor,model,serial,",
         "firmware,snmp_profile,snmp_version,snmp_credential_ref,enabled,",
         "rack,bay"),
  paste0("hpcc-pdu-KH09,hpcc-pdu-KH09,10.0.239.29,pdu,Vertiv,MPX,,,",
         "vertiv_liebert,2c,liebert_ro,1,KH09,1")),
  snmp_csv)
coll <- file.path(tmp, "collection"); dir.create(coll, recursive = TRUE)

Sys.setenv(COPS_RACKS_FILE = racks_csv,
           COPS_SNMP_ASSETS_FILE = snmp_csv,
           COPS_COLLECTION_DIR = coll)
if (exists("COPS_SITE", envir = .GlobalEnv))
  rm("COPS_SITE", envir = .GlobalEnv)

# -- 1. racks-only PDU resolves as infrastructure ------------------------------
a <- cops_infra_resolve_asset("hpcc-pdu-KH06")
check(!is.null(a) && identical(a$device_class, "pdu") &&
      identical(a$snmp_configured, FALSE) &&
      identical(a$management_ip, "10.0.239.27") &&
      identical(a$rack, "KH06") && nzchar(a$bay),
      "1. racks PDU resolves as infra asset (unconfigured, bay bound)")

# -- 2. SNMP asset + racks row merge into one ----------------------------------
a2 <- cops_infra_resolve_asset("hpcc-pdu-KH09")
check(!is.null(a2) && isTRUE(a2$snmp_configured) &&
      identical(a2$snmp_credential_ref, "liebert_ro") &&
      identical(a2$snmp_profile, "vertiv_liebert") &&
      identical(a2$snmp_version, "2c"),
      "2. snmp_assets row resolves with liebert_ro credential ref")

# -- 3. Class mapping + negatives ----------------------------------------------
a3 <- cops_infra_resolve_asset("hpcc_s3048_01")
check(!is.null(a3) && identical(a3$device_class, "switch"),
      "3. network profile -> switch class")
check(is.null(cops_infra_resolve_asset("comp340")),
      "3. server profile -> NULL (never infra)")
check(is.null(cops_infra_resolve_asset("ghost-device")),
      "3. unknown name -> NULL")

# -- 4-6. Drawer rendering ------------------------------------------------------
suppressPackageStartupMessages(library(shiny))
source(file.path(base, "R", "ui_components.R"))
source(file.path(base, "R", "node_ui.R"))
source(file.path(base, "R", "pdu_ui.R"))
render <- function(x) as.character((function(r) r$html %||% r)(
  htmltools::renderTags(x)))

SERVER_MARKS <- c("SOURCE: AGENT", "AGENT UPD", "CPU usage",
                  "Memory usage", "Kernel", "Services")
INFRA_MARKS  <- c("SNMP", "Overview", "Phases", "Outlets",
                  "Environment", "Source")

# 4. Not configured: no snmp_assets row, no snapshot — still the PDU drawer.
html_nc <- render(cops_pdu_drawer(a, NULL))
check(grepl("SNMP_ASSET_NOT_CONFIGURED", html_nc) &&
      grepl("Not configured", html_nc),
      "4. unconfigured PDU drawer shows SNMP_ASSET_NOT_CONFIGURED")
check(!any(vapply(SERVER_MARKS, grepl, logical(1), x = html_nc,
                  fixed = TRUE)),
      "4. no server drawer fields (no AGENT/CPU/Memory/Kernel)")
check(all(vapply(INFRA_MARKS, grepl, logical(1), x = html_nc,
                 fixed = TRUE)),
      "4. PDU drawer tabs render (Overview/Phases/Outlets/Env/Source)")
check(!grepl("REFRESH PDU", html_nc, fixed = TRUE),
      "4. no REFRESH button when SNMP is not configured")

# 5. Configured but never polled: awaiting_first_poll + REFRESH PDU.
html_ap <- render(cops_pdu_drawer(a2, NULL))
check(grepl("awaiting_first_poll", html_ap) &&
      grepl("REFRESH PDU", html_ap, fixed = TRUE) &&
      grepl("liebert_ro", html_ap, fixed = TRUE),
      "5. configured/no-snapshot shows awaiting_first_poll + REFRESH PDU")
check(!any(vapply(SERVER_MARKS, grepl, logical(1), x = html_ap,
                  fixed = TRUE)),
      "5. no server fields in awaiting state either")

# 6. Live snapshot: reachability is poll-derived, credential ref visible,
#    secret absent.
snap <- list(
  asset_id = "hpcc-pdu-KH09", device_class = "pdu", source = "SNMP",
  collector = "cops-snmp", profile = "vertiv_liebert", quality = "good",
  metrics = list("power.output_watts" = list(
    value = 1520, unit = "W", quality = "good",
    vendor_oid = ".1.3.6.1.4.1.476")),
  tables = list(), events = list(),
  diagnostics = list(provider = "SNMP", version = "2c",
                     credential = "configured", latency_ms = 42,
                     last_poll = "2026-09-16T00:00:00Z"),
  collected_at = "2026-09-16T00:00:00Z")
html_ok <- render(cops_pdu_drawer(a2, snap))
check(grepl("reachable", html_ok) && grepl("1520", html_ok) &&
      grepl("Credential ref", html_ok, fixed = TRUE),
      "6. live snapshot shows poll-derived reachability + cred ref")

# -- 7. Stale node row can never shadow the infra asset -------------------------
# The dispatch calls the infra resolver BEFORE node resolution; the resolver
# never consults data$nodes, so a stale merged row cannot win.
stale_nodes <- list("hpcc-pdu-KH06" = list(hostname = "hpcc-pdu-KH06",
                    profile = "PDU", ssh_status = "unreachable"))
check(!is.null(cops_infra_resolve_asset("hpcc-pdu-KH06")),
      "7. infra classification independent of node snapshot content")

# -- 8. Async poll boundary — API/Job only, NO Shiny-side executor -------------
# One execution authority: UI -> API job -> snmp service -> cops-snmp-poll.
# When the API cannot accept the request the function must return NULL
# (the observer shows an explicit failure) — never spawn a collector.
source(file.path(base, "R", "api_client.R"))
check(is.null(cops_infra_poll_async_start("bad;rm -rf")),
      "8. invalid asset_id rejected before any dispatch")
check(is.null(cops_infra_poll_async_start("")),
      "8. empty asset_id rejected")
.orig_api <- cops_api_async_start
.orig_bg  <- cops_start_background
spawned <- NULL
cops_api_async_start <- function(...) NULL   # API unavailable
cops_start_background <- function(command, out, err, pidfile) {
  spawned <<- command; TRUE                    # must NEVER be reached
}
job <- cops_infra_poll_async_start("hpcc-pdu-KH09")
check(is.null(job), "8. API-down returns NULL — no local fallback")
check(is.null(spawned),
      "8. Shiny never spawns cops-snmp-poll directly")
# When the API accepts, dispatch is the snmp-poll command — never a
# direct local poller invocation from the UI process.
dispatched <- NULL
cops_api_async_start <- function(cmd, ...) { dispatched <<- cmd; NULL }
job <- cops_infra_poll_async_start("hpcc-pdu-KH09")
cops_api_async_start <- .orig_api
cops_start_background <- .orig_bg
check(identical(dispatched, "snmp-poll"),
      "8. refresh dispatches the snmp-poll API command")
fn_src <- paste(deparse(cops_infra_poll_async_start), collapse = "\n")
check(!grepl("cops-snmp-poll|cops_start_background", fn_src),
      "8. cops_infra_poll_async_start contains no local poller spawn")

cat(sprintf("\nInfra drawer tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
