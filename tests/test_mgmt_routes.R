#!/usr/bin/env Rscript
# tests/test_mgmt_routes.R — management-route policy assertions.
#
# Spec assertions 25 & 30:
#  25. /20, /24, /16 prefix calculations (R-side cops_ip_in_cidr).
#  30. management poller uses only verified allowed Agent routes.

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

# -- 25. prefix math -------------------------------------------------------
check(cops_ip_in_cidr("192.168.216.44", "192.168.208.0/20"),
      "25. /20: host inside subnet")
check(cops_ip_in_cidr("192.168.223.255", "192.168.208.0/20"),
      "25. /20: last host inside")
check(!cops_ip_in_cidr("192.168.224.1", "192.168.208.0/20"),
      "25. /20: next subnet outside")
check(!cops_ip_in_cidr("192.168.207.255", "192.168.208.0/20"),
      "25. /20: previous subnet outside")
check(cops_ip_in_cidr("10.0.3.4", "10.0.0.0/16") &&
      !cops_ip_in_cidr("10.1.0.1", "10.0.0.0/16"),
      "25. /16 boundary")
check(cops_ip_in_cidr("192.168.216.250", "192.168.216.0/24") &&
      !cops_ip_in_cidr("192.168.217.1", "192.168.216.0/24"),
      "25. /24 boundary")
check(cops_ip_in_cidr("1.2.3.4", "1.2.3.4/32") &&
      !cops_ip_in_cidr("1.2.3.5", "1.2.3.4/32"),
      "25. /32 exact match")
check(cops_ip_in_cidr("203.0.113.9", "0.0.0.0/0"),
      "25. /0 matches everything")

# -- 30. poller route policy ----------------------------------------------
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

# no policy: mgmt route leads, then identity names, IPs, aliases last
Sys.unsetenv("COPS_MGMT_CIDRS")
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

# with policy: only in-CIDR routes survive; aliases suppressed entirely
Sys.setenv(COPS_MGMT_CIDRS = "192.168.208.0/20")
eps_p <- cops_agent_route_endpoints(
  mkasset(mgmt_ip = "192.168.216.44",
          agent_ips = c("192.168.216.44", "10.9.0.4", "172.16.8.8")))
addrs <- vapply(eps_p, function(e) e$connect_address, character(1))
check(!any(addrs %in% c("10.9.0.4", "172.16.8.8")),
      "30. fabric/storage addresses filtered by CIDR policy")
check(!any(vapply(eps_p, function(e) e$source == "alias", logical(1))),
      "30. no alias fallback under a CIDR policy")
check(any(addrs == "192.168.216.44"),
      "30. in-CIDR mgmt address retained")

# mgmt route outside the policy is dropped too
eps_bad <- cops_agent_route_endpoints(
  mkasset(mgmt_ip = "10.9.0.4", agent_ips = "192.168.216.44"))
bad_src <- vapply(eps_bad, function(e) e$source, character(1))
check(!any(bad_src == "mgmt"),
      "30. out-of-policy enrolled mgmt route is dropped")
check(!any(vapply(eps_bad, function(e) e$connect_address,
                  character(1)) == "10.9.0.4"),
      "30. fabric mgmt address never becomes a route")
Sys.unsetenv("COPS_MGMT_CIDRS")

cat(sprintf("\nMgmt-route tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
