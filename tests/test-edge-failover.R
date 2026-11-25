# Edge failover contract: canonical management identity plus measured IP
# candidates survive Proxmox migration/frontend failover.  Use an isolated
# synthetic site file so the regression tests the mechanism rather than
# blessing any particular production address inventory.
if (!exists("%||%")) `%||%` <- function(a, b) if (is.null(a)) b else a
td <- tempfile("cops-edge-site-")
dir.create(td)
site_file <- file.path(td, "site.yml")
writeLines(c(
  "mgmt: cops-mgmt",
  "mgmt_priv_domain: priv.example",
  "fnd: 192.0.2.44",
  "mgmt_edge: https://192.0.2.215:3836",
  "mgmt_ip: 192.0.2.215",
  'agent_edge_ips: "192.0.2.44,192.0.2.207,192.0.2.215"'), site_file)
Sys.setenv(COPS_SITE_CONFIG = site_file)
source("R/site.R")

adv <- cops_agent_edge_advertisement()
stopifnot(is.list(adv), identical(adv$url, "https://cops-mgmt:3836"))
stopifnot(identical(adv$name, "cops-mgmt"))
ips <- unlist(adv$ips %||% character(), use.names = FALSE)
for (ip in c("192.0.2.44", "192.0.2.207", "192.0.2.215")) {
  stopifnot(ip %in% ips)
}
stopifnot(!any(c("0.0.0.0", "255.255.255.255") %in% ips))

# The R fallback heartbeat path must expose the same verified edge metadata
# as the Python hot path.  Keep this as a source contract so a refactor
# cannot silently drop the consumer wiring.
src <- paste(readLines("R/agent_store.R", warn = FALSE), collapse = "\n")
stopifnot(grepl("edge\\s*=\\s*edge_adv", src))
stopifnot(grepl("cops_agent_edge_advertisement\\(\\)", src))
cat("edge failover tests: OK\n")
