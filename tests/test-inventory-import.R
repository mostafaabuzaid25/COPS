#!/usr/bin/env Rscript
# tests/test-inventory-import.R — inventory normalization, safe auto-repair,
# quarantine, and pre-teardown reachability classification.
#
# Contract (spec O/P/Q/R/S):
#   SAFE repairs: header case/alias mapping, whitespace trim, profile
#   spelling normalization, integer HEIGHT normalization, boolean text,
#   legacy type->profile fold, empty-row removal.
#   NEVER guessed: hostname, rack, RU, BMC IP, profile, asset identity —
#   ambiguous rows are QUARANTINED, not silently dropped or invented.
#   PDU bay "1.1" stays a STRING.
#   Reachability: servers need a LIVE Target Agent; infrastructure needs a
#   fresh SNMP observation; ICMP/BMC reachability never classifies alone.

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

base <- getwd()
suppressPackageStartupMessages(library(jsonlite))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "profile_registry.R"))
source(file.path(base, "R", "rack_config.R"))
source(file.path(base, "R", "inventory_validator.R"))
source(file.path(base, "R", "inventory_import.R"))

HDR <- "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check"

# ---------------------------------------------------------------------------
# Safe auto-repair: header case + aliases, whitespace, profile spelling.
# ---------------------------------------------------------------------------
res <- cops_inventory_import(c(
  "HOSTNAME, Rack ,RU,HEIGHT,TYPE,BMC_IP,BMC_USER",
  "  NODE01 , RACK-01 , 24 , 1U , compute , 10.0.0.1 , admin ",
  "node02,RACK-01,25,1,cpu,10.0.0.2,admin,ipmi_inband"))
rep <- res$report
expect(nrow(res$frame) == 2L, "two rows survive normalization")
fr <- res$frame
expect(identical(fr$hostname[1], "node01"),
       "hostname is trimmed + case-folded")
expect(identical(fr$profile[1], "cpu"),
       "legacy type 'compute' folds into profile cpu")
expect(identical(fr$height[1], "1"),
       "HEIGHT '1U' normalizes to integer text '1'")
expect(identical(fr$rack[1], "RACK-01"), "rack whitespace trimmed")
expect(all(rep$action %in% c("REPAIR", "KEEP")),
       "repairable rows are marked REPAIR/KEEP, never dropped")

# ---------------------------------------------------------------------------
# PDU bay "1.1" stays a string — never cast to numeric.
# ---------------------------------------------------------------------------
res <- cops_inventory_import(c(
  HDR,
  "pdu-a,RACK-02,1.1,1,pdu,10.0.9.1,,snmp"))
expect(identical(res$frame$ru[1], "1.1") &&
         identical(res$report$action[1], "KEEP"),
       "PDU bay '1.1' survives as a string")

# A non-PDU row with a decimal RU is ambiguous -> quarantined.
res <- cops_inventory_import(c(
  HDR,
  "node99,RACK-02,1.5,1,cpu,10.0.9.2,,"))
expect(identical(res$report$action[1], "QUARANTINE") &&
         !"node99" %in% res$frame$hostname,
       "non-PDU decimal RU is quarantined, never guessed")

# ---------------------------------------------------------------------------
# Ambiguity is quarantined — never invented.
# ---------------------------------------------------------------------------
res <- cops_inventory_import(c(
  HDR,
  ",RACK-03,10,1,cpu,,,",                       # no hostname
  "nodebad,RACK-03,abc,1,cpu,,,",               # non-numeric RU
  "nodebad2,RACK-03,11,1,frobnicate,,,",        # unknown profile
  "nodebad3,RACK-03,12,1,cpu,not-an-ip,,",      # malformed BMC IP
  "nodebad4,RACK-03,13,two,1,cpu,,,"))          # non-integer height
expect(all(res$report$action == "QUARANTINE") && nrow(res$frame) == 0L,
       "every ambiguous row quarantines — nothing invented")

# Empty rows drop out; canonical clean rows KEEP.
res <- cops_inventory_import(c(
  HDR,
  "",
  "   ,  , ,,,",
  "node10,RACK-04,20,2,storage,10.0.5.5,admin,ipmi_inband"))
acts <- res$report$action
expect(any(acts == "DROP-EMPTY") && any(acts == "KEEP"),
       "empty rows drop, clean rows keep")
expect(nrow(res$frame) == 1L &&
         identical(res$frame$hostname[1], "node10"),
       "only the clean row survives")

# Headerless positional input still parses (legacy 8-col rows).
res <- cops_inventory_import(c(
  "node20,RACK-05,30,1,gpu,10.0.6.6,admin,ipmi_inband"))
expect(nrow(res$frame) == 1L && identical(res$frame$profile[1], "gpu"),
       "headerless positional row imports")

# ---------------------------------------------------------------------------
# Reachability classification (pre-teardown snapshot).
# ---------------------------------------------------------------------------
tmp <- tempfile("cops-mig-"); dir.create(tmp)

source(file.path(base, "R", "migration_reachability.R"))

# Stub the evidence providers — no live registry/SNMP in the sandbox.
# (Defined AFTER the source so they override the real implementations.)
# Agent states: comp340 live, comp341 stale; infra: pdu-a fresh, ups-x cold.
.test_env <- new.env()
.test_env$agent <- list(
  comp340 = list(state = "Healthy", last_seen = Sys.time()),
  comp341 = list(state = "Stale",
                 last_seen = Sys.time() - 86400))
cops_migration_agent_state <- function(hostname) {
  a <- .test_env$agent[[hostname]]
  if (is.null(a)) return(list(state = "no_agent", last_seen = NA))
  a
}
.test_env$infra <- c(`pdu-a` = as.numeric(Sys.time()) - 60,
                     `ups-x` = as.numeric(Sys.time()) - 86400)
cops_infra_last_seen <- function(asset, db_path = NULL) {
  if (!asset %in% names(.test_env$infra)) return(NA_real_)
  unname(.test_env$infra[asset])
}
cops_site <- function() list(snmp_poll_normal_sec = 300)
cops_agent_thresholds <- function() list(stale_sec = 900)

inv <- data.frame(
  hostname = c("comp340", "comp341", "ghost-node", "pdu-a", "ups-x", "dark-pdu"),
  rack = rep("R1", 6), ru = as.character(1:6), height = rep("1", 6),
  profile = c("cpu", "cpu", "cpu", "pdu", "infrastructure", "pdu"),
  bmc_ip = rep("", 6), bmc_user = rep("", 6), bmc_check = rep("", 6),
  stringsAsFactors = FALSE)

res <- cops_migration_reachability(inv)
keep_hosts <- inv$hostname[res$keep]
expect(identical(sort(keep_hosts), sort(c("comp340", "pdu-a"))),
       "live agent + fresh SNMP survive; stale/missing evidence excluded")
excl <- res$excluded
expect(all(c("comp341", "ghost-node", "ups-x", "dark-pdu") %in% excl$hostname),
       "stale agent, no-agent, cold SNMP all land in the excluded report")
expect(all(nzchar(excl$reason)) && all(nzchar(excl$previous_placement)),
       "excluded report carries reason + previous placement")
expect(identical(res$records$comp340$source, "agent") &&
         identical(res$records$`pdu-a`$source, "snmp"),
       "evidence sources are agent for servers, snmp for infrastructure")

# The capture helper writes artifacts without touching the source.
inv_csv <- file.path(tmp, "racks.csv")
writeLines(c(HDR, apply(inv, 1, paste, collapse = ",")), inv_csv)
out <- file.path(tmp, "migration")
cap <- cops_migration_capture(inv_csv, out)
expect(file.exists(file.path(out, "reachability.json")) &&
         file.exists(file.path(out, "racks.reachable.csv")) &&
         file.exists(file.path(out, "racks.excluded.csv")) &&
         file.exists(file.path(out, "original-racks.csv")),
       "migration artifacts are all written")
rj <- fromJSON(file.path(out, "reachability.json"), simplifyVector = FALSE)
expect(length(rj$assets) == nrow(inv),
       "reachability.json records every asset")
rk <- readLines(file.path(out, "racks.reachable.csv"), warn = FALSE)
expect(length(rk) == 3L && any(grepl("comp340", rk)) &&
         any(grepl("pdu-a", rk)) && !any(grepl("comp341|ghost|ups-x|dark", rk)),
       "reachable inventory holds only live-evidence rows")
orig <- readLines(inv_csv, warn = FALSE)
expect(length(orig) == nrow(inv) + 1L,
       "source inventory is never modified by the capture")

cat("inventory import + reachability tests: OK\n")
