#!/usr/bin/env Rscript

setwd(Sys.getenv("COPS_APP_DIR", "/opt/COPS"))
suppressPackageStartupMessages(library(data.table))
suppressPackageStartupMessages(library(htmltools))
source("R/report_tables.R")
source("R/network_report.R")

assert <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)

interfaces <- data.table(
  Hostname = c("cpu01", "cpu01", "gpu01", "gpu01"),
  Cluster = c("alpha", "alpha", "beta", "beta"),
  Rack = c("R1", "R1", "R2", "R2"),
  Interface = c("eno1", "bmc", "eno1", "ib0"),
  Type = c("Production / HPC", "Management", "Production / HPC", "HPC / Fabric"),
  State = c("up", "up", "down", "up"), Speed = c("10G", "1G", "10G", "200G"),
  MTU = c(1500, 1500, 1500, 9000), MAC = c("00:01", "00:02", "00:03", "00:04"),
  IPv4 = c("10.0.0.1", "192.168.1.1", "10.0.0.2", "172.16.0.2"),
  Prefix = c(24, 24, 24, 24),
  Subnet = c("10.0.0.0/24", "192.168.1.0/24", "10.0.0.0/24", "172.16.0.0/24"),
  IPv6 = "", VLAN = c("10", "20", "10", "30"), Bond = "", Bridge = "", Driver = "test",
  Gateway = c("10.0.0.254", "192.168.1.254", "10.0.0.254", ""), Uplink = c(TRUE, FALSE, TRUE, FALSE)
)
subnets <- data.table(
  Network = c("10.0.0.0", "192.168.1.0", "172.16.0.0"),
  CIDR = c("10.0.0.0/24", "192.168.1.0/24", "172.16.0.0/24"),
  `Subnet Mask` = "255.255.255.0", Gateway = c("10.0.0.254", "192.168.1.254", ""),
  VLAN = c("10", "20", "30"),
  Classification = c("Production / HPC", "Management", "HPC / Fabric"),
  `Node Count` = c(2, 1, 1), `Interface Count` = c(2, 1, 1),
  `Cluster Count` = c(2, 1, 1), `Usable Hosts` = 254
)
model <- list(
  generated_at = "2026-08-28T16:00:00Z", node_count = 2, reachable = 2,
  total_interfaces = 4, active_interfaces = 3, ipv4_count = 4, ipv6_count = 0,
  subnet_count = 3, bmc_network_count = 1, gateway_count = 2, bond_count = 0,
  interfaces_df = interfaces, subnets_df = subnets,
  routes_df = data.table(hostname = c("cpu01", "gpu01"), destination = "default",
                         gateway = c("10.0.0.254", "10.0.0.254"), interface = "eno1",
                         metric = 100, protocol = "static", scope = "global"),
  bmc_df = data.table(Hostname = c("cpu01", "gpu01"), `BMC IP` = c("192.168.1.1", "0.0.0.0"),
                      Subnet = c("192.168.1.0/24", ""), Gateway = c("192.168.1.254", ""),
                      Vendor = c("Dell", "NVIDIA"), Reachability = c("reachable", "unknown")),
  findings = list(list(level = "warning", category = "Duplicate IPv4",
                       message = "10.0.0.1 is repeated", recommendation = "Validate aliases",
                       node = "cpu01", ip = "10.0.0.1", interface = "eno1")),
  findings_by_subnet = list("10.0.0.0/24" = list(critical = 0, warning = 1, info = 0)),
  coverage = list(total = 3, discovered = 2, percent = 66.7)
)

rp <- cops_network_report_prepare(model, version = "test", generated_at = "2026-08-28T16:05:00Z")
assert(rp$metrics$configured_nodes == 3 && rp$metrics$discovered_nodes == 2,
       "configured and discovered cohorts are wrong")
assert(rp$metrics$interfaces == 4 && rp$metrics$subnets == 3, "network totals are wrong")
assert(rp$domains[Classification == "Production / HPC", Nodes] == 2,
       "network-class unique node count is wrong")
assert(rp$subnets[CIDR == "10.0.0.0/24", Findings] == 1, "subnet findings were not joined")
assert(grepl("1 of 2 BMC rows", rp$quality[Check == "BMC address validity", Evidence], fixed = TRUE),
       "BMC placeholder quality evidence is wrong")
assert(grepl("COPS Network Discovery", as.character(cops_netrep_topology_ui(rp)), fixed = TRUE),
       "static topology flow is missing")

rmd <- paste(readLines("reports/network_report.Rmd", warn = FALSE), collapse = "\n")
for (heading in c("# Technical summary", "# Scope, cohort and metric definitions",
                  "# Methodology", "# Limitations, uncertainty and robustness",
                  "# Recommended next steps", "# Further questions", "# Summary appendix")) {
  assert(grepl(heading, rmd, fixed = TRUE), paste("network report is missing", heading))
}
assert(grepl("no inferential, predictive or causal claims", rmd, fixed = TRUE),
       "network claim boundary is missing")
assert(grepl("authoritative IPAM", rmd, fixed = TRUE), "address-density limitation is missing")
assert(grepl("cops_netrep_table_finding_summary", rmd, fixed = TRUE),
       "finding register was not replaced by a grouped summary")
assert(grepl("cops_netrep_table_route_summary", rmd, fixed = TRUE),
       "route register was not replaced by a grouped summary")
assert(grepl("cops_netrep_table_bmc_summary", rmd, fixed = TRUE),
       "BMC register was not replaced by a grouped summary")
assert(grepl("cops_netrep_table_interface_intervals", rmd, fixed = TRUE),
       "interface distribution summary is missing")
assert(!grepl("cops_netrep_table_interfaces(rp", rmd, fixed = TRUE),
       "complete interface register must not be embedded in the summary report")
assert(nrow(rp$finding_summary) == 1L && rp$finding_summary$Findings[1L] == 1L,
       "finding summary counts are wrong")
assert(nrow(rp$route_summary) == 1L && rp$route_summary$Records[1L] == 2L,
       "route-pattern summary counts are wrong")
assert(any(rp$bmc_summary$Subnet == "Unassigned / placeholder"),
       "placeholder BMC addresses are not grouped explicitly")
assert(sum(rp$interface_intervals$Nodes) == 4L,
       "interface-per-class interval denominator is wrong")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
assert(grepl('cops-network-report-%s.html', app, fixed = TRUE), "network download is not HTML")
assert(grepl('contentType = "text/html"', app, fixed = TRUE), "network download MIME type is wrong")
assert(grepl("cops_network_report_download(", app, fixed = TRUE),
       "network download does not invoke the report downloader")
assert(grepl("network_model()", app, fixed = TRUE), "network download does not read the network model")
ui <- paste(readLines("R/network_ui.R", warn = FALSE), collapse = "\n")
assert(!grepl("HTML Report", ui, fixed = TRUE),
       "network report control must not remain in the Network Topology toolbar")
assert(!grepl('downloadButton("network_download_report"', ui, fixed = TRUE),
       "network HTML export must not depend on a Shiny session download binding")
report_ui <- paste(readLines("R/report_ui.R", warn = FALSE), collapse = "\n")
assert(grepl('"COPS_Network_Report_Latest.html"', report_ui, fixed = TRUE),
       "Report Center must expose the finished network HTML")
assert(grepl('"COPS_Network_Report_Latest.pdf"', report_ui, fixed = TRUE),
       "Report Center must expose the finished network PDF")
assert(grepl("COPS_Network_Report_Latest.pdf", cops_network_report_pdf_latest_path(), fixed = TRUE),
       "network PDF latest path is wrong")

cat("network HTML report tests: OK\n")
