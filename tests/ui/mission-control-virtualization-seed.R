# Dedicated virtualization/network fixture; never used by production startup.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 1L, identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."))
for (key in c("COPS_AGENT_REGISTRY", "COPS_COLLECTION_DIR", "COPS_COLLECTION_FILE",
              "COPS_CONFIG_DIR", "COPS_AUTH_DB", "COPS_AUTH_RUNTIME_DB", "COPS_AUDIT_LOG")) {
  stopifnot(startsWith(normalizePath(Sys.getenv(key), mustWork = FALSE), paste0(work, "/")))
}
source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R")
cops_fixture_guard()
source("R/profile_registry.R"); source("R/identity/identity_registry.R")
now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
records <- list(
  "hv-mcp01" = list(profile = "management", virt = list(kind = "host", is_guest = FALSE,
    hv_active = TRUE, type = "baremetal", guests = list("vm-mcp01", "vm-mcp02"))),
  "vm-mcp01" = list(profile = "cpu", virt = list(kind = "guest", is_guest = TRUE,
    hv_active = FALSE, type = "kvm", hypervisor = "hv-mcp01",
    guest_uuid = "11111111-2222-4333-8444-555555555501")),
  "vm-mcp02" = list(profile = "cluster-login", virt = list(kind = "guest", is_guest = TRUE,
    hv_active = FALSE, type = "vmware", hypervisor = "",
    guest_uuid = "11111111-2222-4333-8444-555555555502")))
con <- cops_registry_db(); cops_registry_init(con)
for (host in names(records)) {
  r <- records[[host]]
  cops_registry_upsert_asset(list(asset_id = paste0("as-", host), agent_id = paste0("agent-", host),
    canonical_hostname = host, os_hostname = host, inventory_name = host,
    fqdn = paste0(host, ".ui.test"), ssh_host = host, profile = r$profile,
    detected_profile = r$profile, profile_mode = "auto", lifecycle_state = "discovered",
    status = "healthy", last_seen = now, agent_version = "1.2.0",
    installed_version = "1.2.0", certificate_serial = "", certificate_fingerprint = "",
    routes_json = jsonlite::toJSON(list(agent = "127.0.0.1"), auto_unbox = TRUE),
    virt_json = jsonlite::toJSON(r$virt, auto_unbox = TRUE)), con)
  cops_registry_add_alias(paste0("as-", host), host, "fixture", "authoritative", con)
}
cops_registry_close(con)
file <- Sys.getenv("COPS_COLLECTION_FILE")
snapshot <- jsonlite::fromJSON(file, simplifyVector = FALSE)
for (i in seq_along(records)) {
  host <- names(records)[[i]]; r <- records[[host]]
  snapshot$nodes[[host]] <- list(node = host, hostname = host, profile = r$profile,
    power = if (host == "vm-mcp02") "off" else "on", state = "collected",
    collected_at = now, cluster = "virtualization-fixture",
    ssh = list(state = "collected", status = "reachable", collected_at = now),
    ssh_status = "reachable", bmc = list(status = "not_applicable", collected_at = now),
    sources = list(ssh = list(state = "collected", collected_at = now)),
    hardware = list(manufacturer = "Fixture Virtualization", model = "Fixture Host"),
    inventory = list(processors = list(list(socket = "CPU0", model = "Fixture CPU", physical_cores = 4L, threads = 8L)),
      memory = list(list(locator = "DIMM_A1", size = 16384, type = "DDR4", speed = 3200)),
      nics = list(list(name = "virt0", state = "up", link_type = "ether",
        ipv4 = list(sprintf("198.18.10.%d/24", i)), ipv6 = list(),
        gateway = "198.18.10.254", is_uplink = TRUE, speed = 10000, mtu = 1500,
        mac = sprintf("02:00:00:00:10:%02x", i), driver = "fixture-virt",
        duplex = "full", source = "agent"))))
}
snapshot$generation_id <- paste0(snapshot$generation_id, "-virtualization")
snapshot$generated_at <- now; snapshot$meta$generation_id <- snapshot$generation_id
snapshot$meta$generated_at <- now; snapshot$meta$node_count <- length(snapshot$nodes)
atomic_json <- function(value, target) {
  tmp <- paste0(target, ".virtualization-tmp")
  jsonlite::write_json(value, tmp, auto_unbox = TRUE, digits = NA)
  stopifnot(file.rename(tmp, target))
}
atomic_json(snapshot, file)
rds <- file.path(dirname(file), "all.rds")
tmp <- paste0(rds, ".virtualization-tmp"); saveRDS(snapshot, tmp); stopifnot(file.rename(tmp, rds))
atomic_json(snapshot[c("generation_id", "generated_at", "meta")], file.path(dirname(file), "generation.json"))
cat("virtualization fixture: 1 ordinary-profile host, 2 ordinary-profile guests, loopback agent routes\n")
