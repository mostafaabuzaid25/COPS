#!/usr/bin/env Rscript

repo <- getwd()

for (f in sort(list.files(file.path(repo, "R"), pattern = "\\.R$", full.names = TRUE))) {
  if (identical(basename(f), "startup_guard.R")) cops_fixture_guard()
  source(f)
}
for (f in sort(list.files(file.path(repo, "R", "services"),
                        pattern = "\\.R$", full.names = TRUE))) {
  source(f)
}

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

# --- fixtures ---------------------------------------------------------------
# model$interfaces rows matching cops_node_interfaces() output; ARP
# resolution needs neighbor_macs + a switch-fdb bridge record.

mk_iface <- function(host, ifname, lldp = NULL, ib = NULL, state = "up",
                     speed = 25000, zone = "HPC / Fabric", rack = "R1",
                     cluster = "HPCC", neighbor_macs = character(0)) {
  list(hostname = host, interface = ifname, mac = "aa:bb:cc:00:00:01",
       state = state, speed = speed, classification = zone,
       rack = rack, cluster = cluster, neighbor_macs = neighbor_macs,
       raw = list(lldp = lldp, ib = ib))
}

topo_model <- list(interfaces = list(
  # h1: same link reported by LLDP and the IB SM -> merged, corroborated
  mk_iface("h1", "eno1",
           lldp = list(list(remote_system = "sw-a", port_id = "swp1")),
           ib = list(peer_switch = "sw-a", peer_port = "L1")),
  # h2: two NICs on the same switch -> parallel links survive dedupe
  mk_iface("h2", "eno1", lldp = list(
    list(remote_system = "sw-a", port_id = "swp2"))),
  mk_iface("h2", "eno2", lldp = list(
    list(remote_system = "sw-a", port_id = "swp3"))),
  # h3: one NIC claiming two switches -> both links conflict
  mk_iface("h3", "eno1", rack = "R2", zone = "Storage", lldp = list(
    list(remote_system = "sw-b", port_id = "swp1"),
    list(remote_system = "sw-c", port_id = "swp9"))),
  # h4: stale host (host_evidence below)
  mk_iface("h4", "ib0", rack = "R2", zone = "GPU", state = "up",
           ib = list(peer_switch = "sw-b", peer_port = "4")),
  # h5: ARP-gateway only (bridge mac resolves to sw-b) -> inferred link
  mk_iface("h5", "eno1", rack = "R2", zone = "Compute",
           neighbor_macs = "4c:d9:8f:11:22:33"),
  # h6: second portless ARP link on sw-b — two empty port claims must not
  # collide into a fabricated same-port conflict
  mk_iface("h6", "eno1", rack = "R2", zone = "Compute",
           neighbor_macs = "4c:d9:8f:11:22:33")),
  host_evidence = list(h4 = list(stale = TRUE), h2 = list(stale = FALSE)))

topo_assets <- list(
  list(asset_id = "a-sw", inventory_name = "sw_a", hostname = "sw-a",
       os_hostname = "sw-a", profile = "network"),
  list(asset_id = "a-h1", inventory_name = "h1", hostname = "h1",
       os_hostname = "h1", profile = "cpu"),
  list(asset_id = "a-h2", inventory_name = "h2", hostname = "h2",
       os_hostname = "h2", profile = "cpu"))

fdb_dir <- file.path(tempdir(), "cops-topo-fdb-fixture")
dir.create(fdb_dir, showWarnings = FALSE, recursive = TRUE)
jsonlite::write_json(list(
  asset_id = "sw_b", hostname = "sw_b", sysname = "sw-b", ok = TRUE,
  error = "", latency_ms = 5, bridge_mac = "4C:D9:8F:11:22:33",
  entries = list(), collected_at = "2026-12-04T00:00:00+0000",
  source = "snmp_fdb"),
  file.path(fdb_dir, "sw_b.json"), auto_unbox = TRUE)

g <- cops_topology_graph(topo_model, topo_assets, fdb_dir = fdb_dir)

# --- dedupe + canonical links ------------------------------------------------

expect(!is.null(g), "graph builds")
h1 <- Filter(function(l) l$host == "h1", g$edges)
expect_equal(length(h1), 1L, "lldp+ib same link merges to one record")
expect(all(c("lldp", "ib_sm") %in% h1[[1]]$evidence),
       "merged link carries both evidence kinds")
expect(h1[[1]]$corroborated, "multi-evidence link is corroborated")
expect_equal(sort(unname(h1[[1]]$ports)), c("L1", "swp1"),
             "both reported ports kept, not dropped")
h2 <- Filter(function(l) l$host == "h2", g$edges)
expect_equal(length(h2), 2L, "parallel NICs stay separate links")

# --- evidence classes ----------------------------------------------------------

h3 <- Filter(function(l) l$host == "h3", g$edges)
expect_equal(length(h3), 2L, "conflicting NIC keeps both claims")
expect(all(vapply(h3, function(l) isTRUE(l$conflicting), logical(1))),
       "same NIC on two switches -> both flagged conflicting")
h4 <- Filter(function(l) l$host == "h4", g$edges)
expect(h4[[1]]$stale, "stale host flag propagates to its links")
h5 <- Filter(function(l) l$host == "h5", g$edges)
expect_equal(length(h5), 1L, "arp resolves to exactly one link")
expect(h5[[1]]$inferred && !h5[[1]]$verified,
       "arp-only link is inferred, not verified")
expect(g$stats$conflicting == 2L, "stats conflicting count")
expect(g$stats$stale == 1L, "stats stale count")

# --- portless links assert no port — never a same-port conflict ----------------

h6 <- Filter(function(l) l$host == "h6", g$edges)
expect_equal(length(h6), 1L, "second arp link resolves to sw_b")
expect(!isTRUE(h5[[1]]$conflicting) && !isTRUE(h6[[1]]$conflicting),
       "two portless links on one switch are not a port conflict")

# --- fabrics: one link belongs to exactly one fabric -----------------------------

expect_equal(g$fabrics$infiniband$link_count, 2L,
             "h1 merged + h4 ib links -> infiniband only")
expect_equal(g$fabrics$ethernet$link_count, 6L,
             "lldp/arp links -> ethernet; merged link not double-counted")

# --- switch nodes: registration, rack + role inference -------------------------

swa <- g$switches[["sw_a"]]
expect(!is.null(swa), "sw_a present")
expect(isTRUE(swa$in_inventory), "sw_a matched to live asset")
expect_equal(swa$role, "access", "host-facing switch -> access role")
expect_equal(swa$role_source, "connectivity",
             "role derived from connectivity, never hostname")
expect_equal(swa$rack, "R1", "rack inferred from served hosts")
expect_equal(swa$rack_source, "inferred", "rack inference is honest")
expect(isFALSE(g$switches[["sw_b"]]$in_inventory),
       "sw_b unregistered (parked rows excluded)")

# placements map beats inference
g2 <- cops_topology_graph(topo_model, topo_assets, fdb_dir = fdb_dir,
                          placements = c(sw_a = "R9"))
expect_equal(g2$switches[["sw_a"]]$rack, "R9", "inventory placement wins")
expect_equal(g2$switches[["sw_a"]]$rack_source, "inventory",
             "placement source reported")

# --- overview: aggregated, no per-host data --------------------------------------

ov <- cops_topo_overview(g)
expect(g$stats$links >= 6L, "link count sane")
expect_equal(length(ov$fabrics), 2L, "ethernet + infiniband fabrics")
rnames <- vapply(ov$racks, function(r) r$name, character(1))
expect(all(c("R1", "R2") %in% rnames), "rack groups present")
ov_json <- paste(deparse(jsonlite::toJSON(ov)), collapse = " ")
expect(!grepl("eno1", ov_json, fixed = TRUE) &&
       !grepl("\"h4\"", ov_json, fixed = TRUE),
       "overview never leaks per-host/NIC rows")
expect(all(c("Compute", "GPU", "Storage") %in% ov$groups),
       "overview carries the group labels for the group filter")
swa_ov <- unlist(lapply(ov$racks, function(r)
  Filter(function(s) identical(s$key, "sw_a"), r$switches)), recursive = FALSE)
expect(all(c("ethernet", "infiniband") %in% swa_ov[[1]]$fabrics),
       "switch JSON keeps fabric membership (dual-fabric sw_a)")

# --- switch view ------------------------------------------------------------------

v <- cops_topo_switch(g, "sw-a")
expect_equal(v$stats$n_links, 3L, "sw-a link count")
all_ports <- unlist(lapply(v$groups, function(gr)
  lapply(gr$members, function(m) unname(m$ports))), recursive = FALSE)
all_ports <- unlist(all_ports)
expect(all(c("swp1", "swp2", "swp3") %in% all_ports),
       "member ports listed (h1's merged link carries L1+swp1)")
expect(is.null(cops_topo_switch(g, "ghost")), "unknown switch -> NULL")

# --- matrix ------------------------------------------------------------------------

mx <- cops_topo_matrix(g)
expect("Compute" %in% mx$groups, "compute group column")
swa_row <- Filter(function(r) r$key == "sw_a", mx$switches)[[1]]
comp_cell <- swa_row$cells[[match("Compute", mx$groups)]]
expect_equal(comp_cell$count, 3L, "sw_a x compute count")
expect_equal(length(comp_cell$links), 3L, "cell carries real link ids")

# --- port inventory ------------------------------------------------------------------

ports <- cops_topo_ports(g, "sw-a")
expect_equal(vapply(ports, function(r) r$port, character(1)),
             c("L1", "swp1", "swp2", "swp3"),
             "one row per physical port, natural sort")
all_port_rows <- cops_topo_ports(g)
expect(length(all_port_rows) >= g$stats$links,
       "port inventory expands multi-port links")

# --- path explorer ---------------------------------------------------------------------

p <- cops_topo_path(g, "h1", "h2")
expect(isTRUE(p$found), "path h1->h2 found through sw_a")
expect_equal(length(p$hops), 2L, "host->switch->host = 2 hops")
p2 <- cops_topo_path(g, "sw-a", "h2")
expect(isTRUE(p2$found) && length(p2$hops) == 1L,
       "switch-name start resolves to its direct host")
p3 <- cops_topo_path(g, "sw-a", "h4")
expect(isFALSE(p3$found),
       "no verified path between fabrics -> honest not-found")
expect(isFALSE(cops_topo_path(g, "h1", "ghost-node")$found),
       "unresolvable endpoint -> not found, no fabrication")
expect(isFALSE(cops_topo_path(g, "", "h1")$found),
       "blank endpoint -> not found")

# --- health overlay -----------------------------------------------------------------------

hl <- cops_topo_health(g)
expect_equal(length(hl$conflicting), 2L, "health conflicts flagged")
expect("h4" %in% hl$unverified_hosts, "stale host listed")
expect(length(hl$stale) == 1L, "stale link listed")

# --- full-graph JSON round trip -----------------------------------------------------------------

gj <- cops_topo_graph_json(g)
expect_equal(length(gj$edges), g$stats$links, "json edges complete")
expect_equal(length(gj$nodes$switches), length(g$switches),
             "json switches complete")
expect_equal(gj$stats$conflicting, 2L, "json stats preserved")
js_txt <- jsonlite::toJSON(gj, auto_unbox = TRUE)
expect(nchar(as.character(js_txt)) > 100, "json serializes")

# --- search: racks are a switch-side dimension -----------------------------------

g3 <- cops_topology_graph(topo_model, topo_assets, fdb_dir = fdb_dir,
                          placements = c(sw_c = "R99"))
expect("R99" %in% cops_topo_search(g3, "R99")$racks,
       "rack only a switch sits in is still searchable")

cat("network topology graph tests: OK\n")
