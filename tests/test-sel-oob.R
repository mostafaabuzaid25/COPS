#!/usr/bin/env Rscript

# SEL out-of-band retirement tests.
#
# The OOB SEL fan-out (bin/cops-sel-oob + the cops-bmc-redfish helper it
# drove) stays RETIRED: SEL telemetry reads run on each node through its
# Target Agent (`GET/POST /api/v1/sel`, in-band `ipmitool -I open`).  The
# scoped LANplus control plane (R/services/oob_service.R) may answer
# explicit operator SEL/power/SOL actions, but never a fleet fan-out —
# these tests prove the retired surface stays gone and that no
# management-side BMC path exists outside the provider boundary.

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

repo <- getwd()

# The retired entry points must not exist on disk.
expect(!file.exists(file.path(repo, "bin", "cops-sel-oob")),
       "bin/cops-sel-oob is deleted — no OOB SEL fan-out remains")
expect(!file.exists(file.path(repo, "bin", "cops-bmc-redfish")),
       "bin/cops-bmc-redfish is deleted — no Redfish helper remains")

# No runtime code may reference the retired env vars or helper names.
scan_code <- function(path) {
  lines <- readLines(path, warn = FALSE)
  # Keep executable lines only: drop comments and the module docstring.
  code <- grep("^\\s*#", lines, value = TRUE, invert = TRUE)
  bounds <- grep('^\\s*"""', code)
  if (length(bounds) >= 2L) code <- code[-seq(bounds[1L], bounds[2L])]
  paste(code, collapse = "\n")
}

collect_src <- scan_code(file.path(repo, "R", "collect.R"))
expect(!grepl("cops_ipmi_cmd|cops_bmc_redfish|COPS_BMC_REDFISH|lanplus|ipmitool -H",
              collect_src, ignore.case = TRUE),
       "collect.R has no management-side BMC/Redfish/LANplus path")

api_src <- scan_code(file.path(repo, "R", "api_client.R"))
expect(!grepl("cops_ipmi_cmd|COPS_BMC_REDFISH|ipmitool -H|-I lanplus",
              api_src, ignore.case = TRUE),
       "api_client.R has no management-side BMC/Redfish/LANplus path")

sel_live_src <- scan_code(file.path(repo, "bin", "cops-sel-live"))
expect(!grepl("cops-sel-oob|cops-bmc-redfish|COPS_BMC_REDFISH|COPS_BMC_CREDS|lanplus|ipmitool -H",
              sel_live_src, ignore.case = TRUE),
       "cops-sel-live has no OOB lane or credential surface")
# The fleet script's agent-failed targets may retry ONLY through the
# unified service boundary (cops-collect sel / sel-clear ->
# cops_svc_sel_read / cops_svc_sel_clear).  It never constructs a second
# LANplus collector: no provider call, no ipmitool argv, no creds.
expect(grepl("cops-collect", sel_live_src, fixed = TRUE),
       "cops-sel-live fallback pass invokes the cops-collect service boundary")

collector_src <- scan_code(file.path(repo, "bin", "cops-collect-http"))
expect(!grepl("ipmitool|redfish|lanplus|pdsh|paramiko|urllib|requests\\.",
              collector_src, ignore.case = TRUE),
       "node collector opens no SSH/BMC/network hardware connection")
expect(!file.exists(file.path(repo, "bin", "cops-collect-one-node")),
       "legacy SSH worker is deleted")

# The agent SEL surface is the only transport: the in-band collector runs
# `ipmitool -I open` locally — never a remote host flag.
hw_src <- scan_code(file.path(repo, "agent", "cops_agent", "collectors", "hardware.py"))
expect(!grepl("-H\\s|-I lan\\b|-I lanplus|redfish|requests\\.|urllib",
              hw_src, ignore.case = TRUE),
       "agent hardware collector is strictly local in-band")

# The R-side SEL read/clear routes must call agent endpoints.
sel_route_src <- scan_code(file.path(repo, "R", "api", "routes_bmc.R"))
svc_src <- scan_code(file.path(repo, "R", "services", "bmc_service.R"))
combined <- paste(sel_route_src, svc_src, collect_src, sep = "\n")
expect(grepl("/api/v1/sel", combined, fixed = TRUE),
       "SEL read/clear routes through the agent /api/v1/sel endpoints")

# The SEL helpers are managed-node telemetry — verified HTTPS only.
# No plaintext http:// URL construction may survive in either helper.
for (helper in c("bin/cops-sel-discover", "bin/cops-sel-fanout")) {
  src <- scan_code(file.path(repo, helper))
  expect(!any(grepl("http://", src, fixed = TRUE)),
         sprintf("%s constructs no plaintext http:// URL", helper))
  expect(any(grepl("https://", src, fixed = TRUE)),
         sprintf("%s uses verified HTTPS", helper))
  expect(any(grepl("cafile=AGENT_CA", src, fixed = TRUE)),
         sprintf("%s verifies against the Agent CA", helper))
  expect(any(grepl("load_cert_chain", src, fixed = TRUE)),
         sprintf("%s presents the management client identity", helper))
}

# The FreeIPMI OOB provider is the ONLY network-IPMI surface, and it is
# never invoked from the collector/SEL pipeline: those files carry no
# cops_oob_ exec/control calls.  The one permitted cops_oob_* reference is
# the read-only `cops_oob_collection_mode()` gate in collect.R — it reads
# the site mode to decide who owns the on-disk record, it never execs.
oob_callers <- c("R/collect.R", "bin/cops-collect-http",
                 "bin/cops-refresh", "bin/cops-refresh-node",
                 "bin/cops-sel-live", "bin/cops-sel-discover",
                 "bin/cops-sel-fanout", "R/telemetry.R",
                 "R/monitoring_integration.R")
for (p in oob_callers) {
  src <- scan_code(file.path(repo, p))
  # strip the allowed mode-gate call before asserting
  src <- gsub("cops_oob_collection_mode", "", src, fixed = TRUE)
  expect(!grepl("cops_oob_", src, fixed = TRUE),
         sprintf("%s never invokes the OOB provider", p))
}

cat("SEL OOB retirement tests: OK\n")
