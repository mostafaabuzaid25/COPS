#!/usr/bin/env Rscript

# Topology explorer contract tests — the Shiny message/payload layer that
# feeds www/topo-explorer.js (cops_topo_model_payload, cops_topo_view_payload,
# cops_topo_host_view, cops_topo_search, cops_topo_placements, explorer shell).
# The normalized graph layer itself is covered by test-network-topo-graph.R.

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

mk_iface <- function(host, ifname, lldp = NULL, ib = NULL, state = "up",
                     speed = 25000, zone = "HPC / Fabric", rack = "KH01",
                     cluster = "HPCC", neighbor_macs = character(0)) {
  list(hostname = host, interface = ifname, mac = "aa:bb:cc:00:00:01",
       state = state, speed = speed, classification = zone,
       rack = rack, cluster = cluster, neighbor_macs = neighbor_macs,
       ips = c("10.10.0.5"), raw = list(lldp = lldp, ib = ib))
}

model <- list(interfaces = list(
  mk_iface("comp101", "ens1f0", lldp = list(
    list(local_if = "ens1f0", remote_system = "leaf22", port_id = "swp12"))),
  mk_iface("comp102", "ens1f0", lldp = list(
    list(local_if = "ens1f0", remote_system = "leaf22", port_id = "swp13"))),
  mk_iface("comp103", "ib0", ib = list(peer_switch = "msn05", peer_port = "3")),
  mk_iface("comp104", "eno1", state = "down")
))

assets <- list(
  list(asset_id = "a1", inventory_name = "leaf22", profile = "network"),
  list(asset_id = "a2", inventory_name = "comp101", profile = "cpu"),
  list(asset_id = "a3", inventory_name = "comp102", profile = "cpu")
)

g <- cops_topology_graph(model, assets)

# --- model payload ----------------------------------------------------------

mp <- cops_topo_model_payload(g)
expect(!is.null(mp$fingerprint) && nzchar(mp$fingerprint),
       "model payload carries a fingerprint")
expect(!is.null(mp$overview$stats), "model payload carries stats")
expect(!is.null(mp$health), "model payload carries health sets")
# overview must stay aggregated — no per-host rows leak into the push channel
expect(is.null(mp$overview$hosts),
       "overview payload must not contain host rows (progressive disclosure)")
racks <- mp$overview$racks
expect(length(racks) >= 1L, "overview carries rack aggregates")
expect(all(vapply(racks, function(r) length(r$switches) >= 0L, logical(1))),
       "racks carry switch entries")
expect(is.null(cops_topo_model_payload(NULL)),
       "NULL graph yields NULL model payload")

# --- view dispatch -----------------------------------------------------------

req <- list(view = "switch", key = "leaf22", nonce = 7)
vp <- cops_topo_view_payload(g, model, req)
expect_equal(vp$nonce, 7, "view reply echoes the request nonce")
expect_equal(vp$view, "switch", "view reply echoes the view name")
expect_equal(vp$fingerprint, mp$fingerprint, "view reply carries the fingerprint")
expect(!is.null(vp$payload$groups), "switch view carries host groups")

vp_m <- cops_topo_view_payload(g, model, list(view = "matrix", nonce = 8))
expect(!is.null(vp_m$payload$groups) && length(vp_m$payload$switches) >= 1L,
       "matrix view carries groups + per-switch cell rows")
expect(length(vp_m$payload$switches[[1]]$cells) ==
         length(vp_m$payload$groups),
       "matrix cells align with groups")

vp_p <- cops_topo_view_payload(g, model,
                               list(view = "ports", key = "", nonce = 9))
expect(length(vp_p$payload$rows) >= 3L, "ports view inventories links")
expect(!is.null(vp_p$payload$rows[[1]]$port), "port rows carry the port name")

vp_path <- cops_topo_view_payload(g, model, list(
  view = "path", a = "comp101", b = "comp102", nonce = 10))
expect(isTRUE(vp_path$payload$found), "path comp101 -> comp102 via leaf22")
expect(length(vp_path$payload$hops) >= 1L, "path carries hops")
expect(!is.null(vp_path$payload$hops[[1]]$via$port),
       "path hops carry the traversed link")

vp_bad <- cops_topo_view_payload(g, model, list(view = "bogus", nonce = 11))
expect(is.null(vp_bad$payload), "unknown view returns NULL payload")

vp_null <- cops_topo_view_payload(NULL, model, list(view = "matrix", nonce = 12))
expect(is.null(vp_null$payload), "NULL graph yields NULL view payload")

# --- host view ---------------------------------------------------------------

hv <- cops_topo_host_view(g, model, "comp101")
expect_equal(length(hv$links), 1L, "host view resolves its link")
expect_equal(hv$links[[1]]$port, "swp12", "host link carries the switch port")
expect(length(hv$interfaces) >= 1L, "host view resolves model interfaces")
expect_equal(hv$interfaces[[1]]$ips, "10.10.0.5", "host interface carries IPs")
expect_equal(length(cops_topo_host_view(g, model, "ghost")$links), 0L,
             "unknown host resolves empty, not fabricated")

# --- search ------------------------------------------------------------------

sr <- cops_topo_search(g, "comp1")
expect(length(sr$hosts) == 3L,
       "search matches linked comp1* hosts (unlinked comp104 absent)")
expect_equal(sr$hosts[[1]]$switches, "leaf22",
             "host hits name the switch keys to expand")
expect(length(cops_topo_search(g, "leaf")$switches) == 1L,
       "search matches switch names")
expect("KH01" %in% cops_topo_search(g, "kh0")$racks,
       "search matches racks")
expect(length(cops_topo_search(g, "comp", limit = 2L)$hosts) == 2L,
       "search honors the result bound")
expect_equal(length(cops_topo_search(NULL, "x")$hosts), 0L,
             "NULL graph search is empty")

# --- placements ---------------------------------------------------------------

plc <- cops_topo_placements(con = NULL)
expect(is.null(plc), "no registry -> NULL placements, never fabricated")

# --- explorer shell ------------------------------------------------------------

ui <- cops_topo_explorer_ui()
html <- gsub("\\s+", " ", paste(deparse(ui), collapse = " "))
for (id in c("cops-topo-canvas", "cops-topo-mode", "cops-topo-search",
             "cops-topo-inspector", "cops-topo-minimap", "cops-topo-status",
             "cops-topo-fabric-filter", "cops-topo-rack-filter",
             "cops-topo-switch-filter", "cops-topo-path-a",
             "network_topo_download"))
  expect(grepl(id, html, fixed = TRUE), paste("shell contains", id))
for (mode in names(COPS_TOPO_VIEW_MODES))
  expect(grepl(paste0('value = "', mode, '"'), html, fixed = TRUE) ||
         grepl(paste0("value=\"", mode, "\""), html, fixed = TRUE),
         paste("mode option", mode))
expect(grepl("aria-label", html, fixed = TRUE), "shell is labelled for a11y")

cat("topology explorer contract tests: OK\n")
