#!/usr/bin/env Rscript
# tests/test_snmp_collector.R — SNMP infrastructure collector assertions.
#
# Covers the spec's SNMP requirements:
#   1. PDU uses the SNMP provider.
#   2. A server never enters the SNMP collector.
#   3. The credential never appears in output/log.
#   4. PDU normalization produces common COPS metrics.
#   5. A missing credential is explicit.
#   6. Poll failure becomes stale/unavailable — never fake zero.
#   7. The PDU drawer renders when one metric family is missing.

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "ssh.R"))   # exec_local_bash — the local exec helper
source(file.path(base, "R", "snmp_profiles.R"))
source(file.path(base, "R", "snmp_normalize.R"))
source(file.path(base, "R", "services", "snmp_service.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

pdu <- list(asset_id = "pdu-a1", hostname = "pdu-a1",
            management_ip = "10.0.0.11", device_class = "pdu",
            vendor = "Vertiv", model = "MPX", serial = "S1",
            firmware = "1.0", snmp_profile = "vertiv_liebert",
            snmp_version = "2c", snmp_credential_ref = "test-pdu",
            enabled = "1")
server <- list(asset_id = "node-1", hostname = "comp340",
               device_class = "", profile = "compute")

# -- 1. PDU uses the SNMP provider ---------------------------------------
check(isTRUE(cops_snmp_asset_ok(pdu)), "1. pdu asset eligible for SNMP")

# -- 2. Server never enters the collector ---------------------------------
check(!isTRUE(cops_snmp_asset_ok(server)), "2. server refused by collector")
res_srv <- cops_snmp_poll_asset(server)
check(!isTRUE(res_srv$ok) &&
      identical(res_srv$error, "not_infrastructure"),
      "2. server poll returns not_infrastructure, not a reading")

# -- 3. Credential never in output/log -------------------------------------
tmp <- tempfile("snmpcreds-"); dir.create(tmp)
creds_path <- file.path(tmp, "snmp_creds.json")
jsonlite::write_json(list(credentials = list(
  "test-pdu" = list(version = "2c", community = "SECRETcommunity123"))),
  creds_path, auto_unbox = TRUE)
Sys.chmod(creds_path, "0600")
cred <- cops_snmp_resolve_cred(pdu, store = cops_snmp_creds(creds_path))
check(isTRUE(cred$ok), "3. credential resolves by ref")
# The conf-file builder emits the secret into a file — assert the value
# never lands in the args vector or a log-shaped message.
built <- cops_snmp_cred_conf(cred$cred)
check(!is.null(built) && !any(grepl("SECRETcommunity123", built$args)),
      "3. community never on argv")
mock_dir <- tempfile("snmpmock-"); dir.create(mock_dir)
writeLines(".1.3.6.1.2.1.1.1.0 Test Device", file.path(mock_dir, "get.txt"))
Sys.setenv(COPS_SNMP_MOCK_DIR = mock_dir)
exec_mock <- cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred)
check(isTRUE(exec_mock$ok) &&
      !any(grepl("SECRETcommunity123", unlist(exec_mock))),
      "3. community absent from exec output")
Sys.unsetenv("COPS_SNMP_MOCK_DIR")

# -- 4. Normalization produces common COPS metrics --------------------------
prof <- cops_snmp_profile(pdu)
check(!is.null(prof) && identical(prof$name, "vertiv_liebert"),
      "4. vertiv_liebert profile resolved")
raw <- list("power.output_watts" = "Gauge32: 1520",
            "electrical.current_amps" = "Gauge32: 74",
            "health.status" = "INTEGER: 1")
snap <- cops_snmp_snapshot(pdu, prof, raw,
                           poll_meta = list(credential_ok = TRUE))
check(identical(snap$source, "SNMP") &&
      identical(snap$collector, "cops-snmp"), "4. provenance SNMP/cops-snmp")
check(isTRUE(snap$metrics$power.output_watts$value == 1520) &&
      identical(snap$metrics$power.output_watts$unit, "W"),
      "4. power.output_watts normalized")
check(isTRUE(snap$metrics$electrical.current_amps$value == 7.4),
      "4. current scaled 0.1 -> 7.4A")
check(identical(snap$metrics$power.output_watts$source_type, "snmp") &&
      nzchar(snap$metrics$power.output_watts$vendor_oid),
      "4. provenance fields present (source_type, vendor_oid)")

# -- 5. Missing credential is explicit --------------------------------------
no_cred <- cops_snmp_resolve_cred(
  modifyList(pdu, list(snmp_credential_ref = "no-such-ref")),
  store = cops_snmp_creds(creds_path))
check(!isTRUE(no_cred$ok) &&
      grepl("credential", no_cred$error),
      "5. unknown credential ref -> explicit error")
res_nc <- cops_snmp_poll_asset(
  modifyList(pdu, list(snmp_credential_ref = "no-such-ref")))
check(!isTRUE(res_nc$ok) && identical(res_nc$credential, "missing"),
      "5. missing credential is explicit, not silent")

# -- 6. Poll failure -> unavailable, never fake zero -------------------------
res_fail <- cops_snmp_poll_asset(
  modifyList(pdu, list(management_ip = "203.0.113.254")),
  profiles = NULL)
check(!isTRUE(res_fail$ok) || identical(res_fail$quality, "unavailable"),
      "6. unreachable device -> unavailable")
res_badval <- cops_snmp_normalize_value("No Such Object available", 
                                        list(oid = ".1.3.6.1", unit = "W"),
                                        pdu, "generic", "t", "t")
check(identical(res_badval$quality, "unavailable") &&
      is.na(res_badval$value),
      "6. noSuchObject -> unavailable, value NA not 0")

# -- 7. Drawer renders with a metric family missing -------------------------
suppressPackageStartupMessages(library(shiny))
source(file.path(base, "R", "ui_components.R"))
source(file.path(base, "R", "node_ui.R"))   # cops_kv / cops_pill helpers
source(file.path(base, "R", "pdu_ui.R"))
snap_partial <- list(
  asset_id = "pdu-a1", device_class = "pdu", source = "SNMP",
  collector = "cops-snmp", profile = "vertiv_liebert", quality = "good",
  metrics = list("power.output_watts" = list(
    asset_id = "pdu-a1", source_type = "snmp", collector = "cops-snmp",
    metric = "power.output_watts", value = 1520, unit = "W",
    collected_at = "t", received_at = "t", quality = "good",
    profile = "vertiv_liebert", vendor_oid = ".1.3.6.1.4.1.476")),
  events = list(),
  diagnostics = list(provider = "SNMP", version = "2c",
                     credential = "configured", latency_ms = 42),
  collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
{
  rendered <- htmltools::renderTags(cops_pdu_drawer(pdu, snap_partial))
  html <- as.character(rendered$html %||% rendered)
  check(nzchar(html) && grepl("SNMP", html) &&
        grepl("Total Active Power", html) &&
        grepl("1520", html) &&
        grepl("Phases", html) && grepl("Outlets", html) &&
        grepl("Environment", html) && grepl("Source", html),
        "7. drawer renders all tabs with missing families degraded")
}

cat(sprintf("\nSNMP collector tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
