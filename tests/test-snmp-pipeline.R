#!/usr/bin/env Rscript
# tests/test-snmp-pipeline.R — the common infrastructure pipeline:
#   SNMP snapshot -> merged `infrastructure` section -> history tables ->
#   report data -> alert events.  PDU records must never land in
#   node_history and never read as server nodes.

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

tmp <- tempfile("cops-snmp-pipeline-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_SNAPSHOT_DB = file.path(tmp, "snap.sqlite"),
           COPS_NOTIFICATION_DB = file.path(tmp, "notify.sqlite"),
           COPS_CACHE_DIR = file.path(tmp, "cache"))

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "profile_registry.R"))
source(file.path(base, "R", "ssh.R"))
source(file.path(base, "R", "snapshot_history.R"))
source(file.path(base, "R", "notification_store.R"))
source(file.path(base, "R", "notification_events.R"))
source(file.path(base, "R", "notification_time.R"))
source(file.path(base, "R", "notification_engine.R"))
source(file.path(base, "R", "report_lifecycle.R"))
source(file.path(base, "R", "report_analytics.R"))
source(file.path(base, "R", "report_data.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

suppressMessages(suppressWarnings(library(data.table)))

now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

# A merged snapshot carrying one server node + one SNMP PDU in the
# dedicated `infrastructure` section — the exact shape collect.R merges.
pdu_metrics <- list(
  "power.output_watts" = list(value = 1520, unit = "W", quality = "good"),
  "power.input_watts" = list(value = 1601, unit = "W", quality = "good"),
  "electrical.current_amps" = list(value = 6.7, unit = "A",
                                   quality = "good"),
  "electrical.voltage_volts" = list(value = 208, unit = "V",
                                    quality = "good"),
  "temperature.celsius" = list(value = 24.5, unit = "C", quality = "good"),
  "power.capacity_used_pct" = list(value = 61, unit = "%",
                                   quality = "good"),
  "energy.kwh" = list(value = 12345.6, unit = "kWh", quality = "good"),
  "health.status" = list(value = "OK", quality = "good"))
snap <- list(
  generated_at = now,
  nodes = list(
    "node340" = list(hostname = "node340", profile = "cpu",
                     status = "up", cpu_pct = 12.5)),
  infrastructure = list(
    "hpcc-pdu-KH06" = list(
      asset_id = "hpcc-pdu-KH06", hostname = "hpcc-pdu-KH06",
      device_class = "pdu", source_type = "snmp", source = "SNMP",
      collector = "cops-snmp", profile = "vertiv_liebert",
      snmp_profile = "vertiv_liebert", snmp_configured = TRUE,
      rack = "KH06", quality = "good",
      metrics = pdu_metrics, tables = list(), diagnostics = list(),
      events = list(list(kind = "threshold", metric = "temperature.celsius",
                         severity = "warning",
                         message = "temperature above warning threshold")),
      collected_at = now)))

# -- 1. history: infra lands in infra_* tables, never node_history ---------
raw <- charToRaw(jsonlite::toJSON(snap, auto_unbox = TRUE, null = "null"))
con <- cops_snapshot_db()
cops_snapshot_record(snap, raw, reason = "collection", con = con)

nh <- DBI::dbGetQuery(con, "SELECT node FROM node_history")
check("node340" %in% nh$node && !"hpcc-pdu-KH06" %in% nh$node,
      "node_history has the server, never the PDU")
ih <- DBI::dbGetQuery(con, "SELECT * FROM infra_history")
check(nrow(ih) == 1L && identical(ih$asset[1], "hpcc-pdu-KH06"),
      "infra_history recorded the PDU")
check(isTRUE(ih$power_w[1] == 1520) && isTRUE(ih$temp_c[1] == 24.5) &&
      isTRUE(ih$energy_kwh[1] == 12345.6),
      "infra_history carries normalized metric values")
check(identical(ih$device_class[1], "pdu") &&
      identical(ih$collector[1], "cops-snmp"),
      "infra_history keeps device class + cops-snmp provenance")
il <- DBI::dbGetQuery(con, "SELECT * FROM infra_latest")
check(nrow(il) == 1L && identical(il$asset[1], "hpcc-pdu-KH06"),
      "infra_latest tracks the newest infra row")
DBI::dbDisconnect(con)

# -- 2. readers -------------------------------------------------------------
h <- cops_snapshot_infra_history("hpcc-pdu-KH06")
check(nrow(h) == 1L && h$power_w[1] == 1520,
      "cops_snapshot_infra_history returns the asset's metric rows")
lat <- cops_snapshot_infra_latest()
check(nrow(lat) == 1L && identical(lat$asset[1], "hpcc-pdu-KH06"),
      "cops_snapshot_infra_latest returns the live row")

# -- 3. reports -------------------------------------------------------------
rep <- cops_report_prepare(snap)
check(!is.null(rep$infra_dt) && nrow(rep$infra_dt) == 1L,
      "report data carries an infra table")
check(isTRUE(rep$infra_dt$power_w[1] == 1520) &&
      isTRUE(rep$infra_dt$capacity_pct[1] == 61),
      "report infra row carries metric values")
check(identical(rep$infra_dt$collector[1], "cops-snmp") &&
      identical(rep$infra_dt$snmp_profile[1], "vertiv_liebert"),
      "report infra row keeps source/profile provenance")
check(!"hpcc-pdu-KH06" %in% rep$nodes_dt$hostname,
      "PDU never appears in the server nodes report table")

# -- 4. alerts --------------------------------------------------------------
con <- cops_notify_db(); cops_notify_init_db(con)
ev <- cops_notify_diff_infra(snap$infrastructure, list(), con = con)
kinds <- vapply(ev, function(e) e$event_type, character(1))
check("SNMP_DEVICE_EVENT" %in% kinds,
      "device threshold event enters the alert pipeline")
de <- ev[[match("SNMP_DEVICE_EVENT", kinds)]]
check(identical(de$source, "snmp") && grepl("hpcc-pdu-KH06", de$summary),
      "device event keeps snmp source + asset identity")
check(identical(de$severity, "WARNING"),
      "device event preserves severity")

# quality transition good -> unreachable raises SNMP_UNREACHABLE
bad <- modifyList(snap$infrastructure[["hpcc-pdu-KH06"]],
                  list(quality = "unreachable", events = list()))
ev2a <- cops_notify_diff_infra(list("hpcc-pdu-KH06" = bad),
                               snap$infrastructure, con = con)
k2a <- if (length(ev2a)) vapply(ev2a, function(e) e$event_type, character(1)) else character(0)
check(!("SNMP_UNREACHABLE" %in% k2a),
      "single bad sample raises no SNMP_UNREACHABLE incident")
ev2 <- cops_notify_diff_infra(list("hpcc-pdu-KH06" = bad),
                              snap$infrastructure, con = con,
                              reach_prev = attr(ev2a, "reach_state"))
k2 <- vapply(ev2, function(e) e$event_type, character(1))
check("SNMP_UNREACHABLE" %in% k2,
      "second consecutive bad sample raises SNMP_UNREACHABLE")

# unconfigured assets are never paged as outages
unconf <- modifyList(snap$infrastructure[["hpcc-pdu-KH06"]],
                     list(snmp_configured = FALSE, quality = "unavailable",
                          events = list()))
ev3 <- cops_notify_diff_infra(list("hpcc-pdu-KH06" = unconf), list(),
                              con = con)
check(length(ev3) == 0L,
      "unconfigured SNMP asset produces no outage event")
DBI::dbDisconnect(con)

cat(sprintf("\nSNMP pipeline tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
