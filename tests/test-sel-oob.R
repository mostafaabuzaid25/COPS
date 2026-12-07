#!/usr/bin/env Rscript

# SEL in-band purge tests.
#
# In-band IPMI is fully retired AND purged: there is no agent SEL lane, no
# local driver, and no fallback anywhere.  Every SEL read/clear goes through
# the unified OOB-only service (R/services/sel_service.R ->
# cops_oob_sel_list / cops_oob_sel_clear -> CopsFreeIpmiAdapter).  These
# tests prove no in-band transport survives in code — the agent never runs
# IPMI, the R side never calls an agent SEL endpoint, and the retired
# fan-out helpers are deleted from disk.

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

repo <- getwd()

# The retired in-band fan-out helpers must not exist on disk.
for (p in c("bin/cops-sel-oob", "bin/cops-bmc-redfish",
            "bin/cops-sel-discover", "bin/cops-sel-fanout")) {
  expect(!file.exists(file.path(repo, p)),
         sprintf("%s is deleted — the in-band SEL lane is purged", p))
}
expect(!file.exists(file.path(repo, "bin", "cops-collect-one-node")),
       "legacy SSH worker is deleted")

scan_code <- function(path) {
  lines <- readLines(path, warn = FALSE)
  # Keep executable lines only: drop comments and the module docstring.
  code <- grep("^\\s*#", lines, value = TRUE, invert = TRUE)
  bounds <- grep('^\\s*"""', code)
  if (length(bounds) >= 2L) code <- code[-seq(bounds[1L], bounds[2L])]
  paste(code, collapse = "\n")
}

collect_src <- scan_code(file.path(repo, "R", "collect.R"))
expect(!grepl("cops_ipmi_cmd|cops_bmc_redfish|COPS_BMC_REDFISH|lanplus|ipmitool",
              collect_src, ignore.case = TRUE),
       "collect.R has no management-side BMC/Redfish/in-band path")
expect(!grepl("cops_collect_sel|cops_agent_sel_read", collect_src,
              fixed = TRUE),
       "collect.R carries no agent in-band SEL functions")

api_src <- scan_code(file.path(repo, "R", "api_client.R"))
expect(!grepl("cops_ipmi_cmd|COPS_BMC_REDFISH|ipmitool|-I lanplus",
              api_src, ignore.case = TRUE),
       "api_client.R has no management-side BMC/Redfish/in-band path")
expect(!grepl("/api/v1/hardware/power", api_src, fixed = TRUE),
       "api_client.R never calls the retired agent in-band power endpoint")
expect(!grepl("/api/v1/sel", api_src, fixed = TRUE),
       "api_client.R never calls the retired agent SEL endpoint")

# The unified SEL service is the ONLY SEL boundary — OOB-only, no agent
# leg, no source-order knob.
sel_svc <- scan_code(file.path(repo, "R", "services", "sel_service.R"))
expect(!grepl("agent_read|agent_clear|agent_first|agent_only|local_ipmi",
              sel_svc, fixed = TRUE),
       "sel_service.R has no agent in-band leg")
expect(!grepl("cops_collect_sel|sel_source", sel_svc, fixed = TRUE),
       "sel_service.R has no in-band collector call or source knob")
expect(grepl("cops_oob_sel_list", sel_svc, fixed = TRUE),
       "SEL reads route through the OOB provider")
expect(grepl("cops_oob_sel_clear", sel_svc, fixed = TRUE),
       "SEL clears route through the OOB provider")

# bmc_service.R must NOT redefine the service entry points (a duplicate
# would silently shadow them by load order).
bmc_svc <- scan_code(file.path(repo, "R", "services", "bmc_service.R"))
expect(!grepl("cops_svc_sel_read|cops_svc_sel_clear|/api/v1/sel", bmc_svc,
              fixed = TRUE),
       "bmc_service.R does not shadow the unified SEL service")

# cops-sel-live is OOB-only: refresh execs the FreeIPMI sweep; --clear
# fans out through cops-collect sel-clear (the unified service).  No
# discovery/fan-out helper, no agent lane.
sel_live_src <- scan_code(file.path(repo, "bin", "cops-sel-live"))
expect(!grepl("cops-sel-discover|cops-sel-fanout|cops-sel-oob|ipmitool|lanplus",
              sel_live_src, ignore.case = TRUE),
       "cops-sel-live has no in-band lane or credential surface")
expect(grepl("cops-oob-collect", sel_live_src, fixed = TRUE),
       "cops-sel-live refresh dispatches the FreeIPMI sweep")
expect(grepl("sel-clear", sel_live_src, fixed = TRUE),
       "cops-sel-live --clear fans out through the service boundary")

collector_src <- scan_code(file.path(repo, "bin", "cops-collect-http"))
expect(!grepl("ipmitool|redfish|lanplus|pdsh|paramiko|urllib|requests\\.",
              collector_src, ignore.case = TRUE),
       "node collector opens no SSH/BMC/network hardware connection")

# The agent carries NO IPMI exec path — no driver flags, no ipmitool, no
# remote BMC session.  (Honesty text mentioning FreeIPMI is fine.)
hw_src <- scan_code(file.path(repo, "agent", "cops_agent", "collectors", "hardware.py"))
expect(!grepl("ipmitool|-I open|-I lan|-D LAN|ipmi-sensors|ipmi-sel|ipmipower|redfish|requests\\.|urllib",
              hw_src, ignore.case = TRUE),
       "agent hardware collector has no IPMI exec path")
bmc_detect_src <- scan_code(file.path(repo, "agent", "cops_agent", "bmc_detect.py"))
expect(!grepl("ipmitool|_lan_print|lan print", bmc_detect_src,
              ignore.case = TRUE),
       "bmc_detect.py never probes in-band IPMI")
server_src <- scan_code(file.path(repo, "agent", "cops_agent", "server.py"))
expect(!grepl("/api/v1/sel/clear|/api/v1/hardware/power", server_src,
              fixed = TRUE),
       "agent serves no in-band SEL clear or power action endpoint")

# The R side never calls the retired agent SEL endpoints.
routes_src <- scan_code(file.path(repo, "R", "api", "routes_bmc.R"))
expect(!grepl("/api/v1/sel", routes_src, fixed = TRUE),
       "routes_bmc.R never proxies agent SEL endpoints")

# SEL copy/comments carry no agent-fallback claims — in-band is purged,
# so nothing may promise a lane that does not exist.
app_src <- readLines(file.path(repo, "R", "app_server.R"), warn = FALSE)
expect(!any(grepl("agent fallback|via node agents|OOB-primary, agent|FreeIPMI OOB first",
                 app_src, ignore.case = TRUE)),
       "app_server.R SEL paths claim no agent fallback")
cap_src <- readLines(file.path(repo, "R", "capability_registry.R"), warn = FALSE)
expect(!any(grepl("legacy agent fallback", cap_src, ignore.case = TRUE)),
       "capability registry claims no agent fallback")

# Stored SEL records with no stamped provenance report honest empty
# provenance — the UI must not fabricate an agent/in-band source.
expect(!grepl("local_ipmi", collect_src, fixed = TRUE),
       "collect.R SEL defaults fabricate no in-band transport")
node_ui_src <- readLines(file.path(repo, "R", "node_ui.R"), warn = FALSE)
expect(!any(grepl('"local_ipmi"', node_ui_src)),
       "node_ui.R SEL defaults fabricate no in-band transport")

cat("SEL OOB retirement tests: OK\n")
