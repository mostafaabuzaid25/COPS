#!/usr/bin/env Rscript
# tests/test_mgmt_routes.R — management-route selection assertions.
#
# There is no in-app CIDR/interface policy (retired — upstream owns
# network policy).  Route candidates are ranked by evidence, never
# filtered by address policy:
#  30. management poller uses verified agent routes; the enrolled mgmt
#      route leads, all self-reported addresses are eligible, display
#      aliases trail unverified.

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "ssh.R"))
source(file.path(base, "R", "api_client.R"))
source(file.path(base, "R", "identity", "identity_registry.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

mkasset <- function(mgmt_ip = "", agent_ips = character(0),
                    os_hostname = "node1", fqdn = "node1.example") {
  routes <- list(agent = as.list(agent_ips))
  if (nzchar(mgmt_ip))
    routes$mgmt <- list(source_ip = mgmt_ip, interface = "eno1")
  list(asset_id = "a1", os_hostname = os_hostname, fqdn = fqdn,
       inventory_name = "alias-name", ssh_host = "alias-ssh",
       certificate_serial = "CERTSER", certificate_fingerprint = "FP",
       slurm_name = "", routes_json = jsonlite::toJSON(routes,
                                                     auto_unbox = TRUE))
}

# mgmt route leads, then identity names, IPs, aliases last
eps <- cops_agent_route_endpoints(
  mkasset(mgmt_ip = "192.168.216.44",
          agent_ips = c("192.168.216.44", "10.9.0.4")))
check(length(eps) > 0, "30. endpoints generated")
check(identical(eps[[1]]$source, "mgmt") &&
      identical(eps[[1]]$connect_address, "192.168.216.44"),
      "30. enrolled mgmt route leads the candidate list")
check(eps[[length(eps)]]$source == "alias" &&
      !isTRUE(eps[[length(eps)]]$verified),
      "30. display aliases trail and are unverified")

# No address policy: every self-reported address is an eligible route —
# fabric and storage subnets included; upstream owns network policy.
eps_all <- cops_agent_route_endpoints(
  mkasset(mgmt_ip = "192.168.216.44",
          agent_ips = c("192.168.216.44", "10.9.0.4", "172.16.8.8")))
addrs <- vapply(eps_all, function(e) e$connect_address, character(1))
check(all(c("10.9.0.4", "172.16.8.8") %in% addrs),
      "30. every self-reported address is route-eligible (no CIDR filter)")
check(any(vapply(eps_all, function(e) e$source == "alias", logical(1))),
      "30. alias fallback remains available (no policy suppression)")

# An enrolled mgmt route on a fabric address is trusted — it was
# measured at enrollment, never judged by its subnet.
eps_fab <- cops_agent_route_endpoints(
  mkasset(mgmt_ip = "10.9.0.4", agent_ips = "192.168.216.44"))
fab_src <- vapply(eps_fab, function(e) e$source, character(1))
check(any(fab_src == "mgmt"),
      "30. enrolled fabric mgmt route is retained")
check(identical(eps_fab[[1]]$connect_address, "10.9.0.4"),
      "30. fabric mgmt address leads the candidate list")

cat(sprintf("\nMgmt-route tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
