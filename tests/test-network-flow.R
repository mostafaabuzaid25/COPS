#!/usr/bin/env Rscript

repo <- getwd()
suppressPackageStartupMessages(library(shiny))
for (file in sort(list.files(file.path(repo, "R"), pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_lt <- function(actual, bound, message) {
  if (!isTRUE(actual < bound)) stop(message, ": got ", actual, ", expected < ", bound, call. = FALSE)
}

snapshot <- cops_cache_read_full()  # full tier: flow/tree analysis needs network+inventory subtrees
if (is.null(snapshot) || is.null(snapshot$nodes) || length(snapshot$nodes) == 0L) {
  cat("SKIP: no merged snapshot available\n")
  q("no", 0, FALSE)
}

# The flow/tree model is built from agent-reported NIC inventory.  A merged
# snapshot whose ssh domain failed collection (e.g. agent_ca_unavailable)
# carries no inventory$nics at all — there is no network data to verify.
has_nics <- any(vapply(snapshot$nodes, function(n)
  length(n$inventory$nics %||% list()) > 0L, logical(1)))
if (!has_nics) {
  cat("SKIP: merged snapshot carries no interface inventory\n")
  q("no", 0, FALSE)
}

structure_id <- cops_network_snapshot_id(snapshot)
flow_structure_id <- cops_network_flow_snapshot_id(snapshot)
layout_snapshot <- unserialize(serialize(snapshot, NULL))
layout_name <- names(layout_snapshot$nodes)[1]
layout_snapshot$nodes[[layout_name]]$rack <- paste0(cops_net_or(layout_snapshot$nodes[[layout_name]]$rack, "rack"), "-changed")
expect(!identical(structure_id, cops_network_snapshot_id(layout_snapshot)),
       "rack changes must refresh network table data")
expect(identical(flow_structure_id, cops_network_flow_snapshot_id(layout_snapshot)),
       "rack changes must not rebuild the NOC flow")
reordered_snapshot <- unserialize(serialize(snapshot, NULL))
reordered_snapshot$nodes <- reordered_snapshot$nodes[rev(names(reordered_snapshot$nodes))]
expect(identical(structure_id, cops_network_snapshot_id(reordered_snapshot)),
       "node ordering must not change the network structural fingerprint")
telemetry_snapshot <- unserialize(serialize(snapshot, NULL))
first_name <- names(telemetry_snapshot$nodes)[1]
telemetry_snapshot$nodes[[first_name]]$cpu_usage <- runif(1)
expect(identical(structure_id, cops_network_snapshot_id(telemetry_snapshot)),
       "unrelated telemetry must not change the network structural fingerprint")
hardware_snapshot <- unserialize(serialize(snapshot, NULL))
hardware_snapshot$nodes[[first_name]]$profile <- paste0(cops_net_or(hardware_snapshot$nodes[[first_name]]$profile %||% hardware_snapshot$nodes[[first_name]]$type, "cpu"), "-changed")
expect(!identical(flow_structure_id, cops_network_flow_snapshot_id(hardware_snapshot)),
       "hardware-type changes must refresh the hardware-group flow hierarchy")

network_snapshot <- unserialize(serialize(snapshot, NULL))
nic_node <- names(Filter(function(node) is.list(node$inventory$nics) && length(node$inventory$nics) > 0L,
                         network_snapshot$nodes))[1]
if (!is.na(nic_node) && nzchar(nic_node)) {
  network_snapshot$nodes[[nic_node]]$inventory$nics[[1]]$state <- paste0(
    cops_net_or(network_snapshot$nodes[[nic_node]]$inventory$nics[[1]]$state, "unknown"), "-changed")
  expect(!identical(structure_id, cops_network_snapshot_id(network_snapshot)),
         "network changes must change the network structural fingerprint")
}

model_time <- system.time(model <- cops_network_build(snapshot))[["elapsed"]]
expect_lt(model_time, 15, "network model build should complete in under 15 seconds")
expect(!is.null(model$tree_index$flow_rows), "tree index must expose precomputed flow rows")
expect(!is.null(model$findings_by_subnet), "findings_by_subnet must remain available")

flow <- cops_network_flow_model(model)
warm_times <- replicate(5, system.time(cops_network_flow_model(model))[["elapsed"]])
expect_lt(stats::median(warm_times), 0.15, "warm flow model creation should complete in under 150 ms")
expect(!is.null(flow) && length(flow$domains) > 0L, "flow model must contain domains")
expect(length(flow$nodes_by_subnet) == length(model$subnets), "flow model must index nodes by subnet")

payload <- cops_network_flow_payload(flow)
expect(is.null(payload$nodes_by_subnet), "initial flow payload must not include lazy node children")
payload_json <- jsonlite::toJSON(payload, auto_unbox = TRUE, null = "null")
expect_lt(length(charToRaw(as.character(payload_json))), 100000,
          "initial flow payload should be under 100 KB")

first_cidr <- names(flow$nodes_by_subnet)[vapply(flow$nodes_by_subnet, length, integer(1)) > 0L][1]
expect(!is.na(first_cidr), "at least one subnet must contain nodes")
nodes_time <- system.time(nodes <- cops_network_flow_nodes(flow, first_cidr))[["elapsed"]]
expect_lt(nodes_time, 0.1, "subnet child lookup should complete in under 100 ms")
expect(length(nodes) > 0L, "subnet expansion must return nodes")
expect(all(vapply(nodes, function(node) nzchar(node$hardware_group), logical(1))),
       "lazy node payload must include a hardware group")
expect(any(vapply(nodes, function(node) nzchar(node$primary_interface), logical(1))),
       "lazy node payload must include an interface target")
expect(!any(vapply(nodes, function(node) identical(node$cluster, "unassigned"), logical(1))),
       "unassigned cluster labels must be normalized into one group")

hostname <- nodes[[1]]$hostname
search_time <- system.time(focus <- cops_network_flow_focus(flow, hostname))[["elapsed"]]
expect_lt(search_time, 0.2, "flow search should complete in under 200 ms")
expect(first_cidr %in% focus$subnets, "hostname search must identify its subnet")
expect(length(focus$nodes[[first_cidr]]) > 0L, "hostname search must identify a node")

subnet_focus <- cops_network_flow_focus(flow, subnet = first_cidr)
expect(identical(subnet_focus$subnets, first_cidr), "subnet filter must focus the requested subnet")
first_class <- model$subnets[[first_cidr]]$classification
class_focus <- cops_network_flow_focus(flow, classification = first_class)
expect(first_cidr %in% class_focus$subnets, "class filter must include matching subnets")

main_html <- as.character(cops_network_main_ui())
expect(grepl("Topology", main_html, fixed = TRUE), "first Network tab must be Topology")
expect(!grepl(">Tree<", main_html, fixed = TRUE), "Tree must not be exposed as a Network tab")
expect(grepl("cops-network-tabs", main_html, fixed = TRUE),
       "Network subtabs must use the unified workspace navigation")
expect(grepl("cops-network-panel", main_html, fixed = TRUE),
       "every Network view must render inside an operational panel")
expect(grepl("Expand a subnet into hardware groups and clusters", main_html, fixed = TRUE),
       "topology instructions must describe the progressive expansion path")
toolbar_html <- as.character(cops_network_toolbar_ui(model))
expect(grepl("cops-page-header", toolbar_html, fixed = TRUE) &&
       grepl("Network Discovery", toolbar_html, fixed = TRUE),
       "Network overview must use the compact page-header treatment")
expect(grepl("cops-network-kpi-strip", toolbar_html, fixed = TRUE),
       "Network overview must expose discovery KPIs")
expect(grepl("network_download_csv", toolbar_html, fixed = TRUE) &&
       grepl("network_download_json", toolbar_html, fixed = TRUE),
       "Network exports must remain available in the scope panel")
shell_time <- system.time(shell_html <- as.character(cops_network_infographic_ui()))[["elapsed"]]
expect_lt(shell_time, 0.1, "flow shell creation should complete in under 100 ms")
expect(grepl("cops-net-flow-stage", shell_html, fixed = TRUE), "flow shell must contain the NOC stage")
expect(grepl("cops-net-legend-item", shell_html, fixed = TRUE),
       "topology domains must use the compact workspace legend")

flow_css <- paste(readLines("www/network-topology.css", warn = FALSE), collapse = "\n")
expect(!grepl("min-width: max-content", flow_css, fixed = TRUE),
       "flow stage must not force document-level horizontal overflow")
expect(grepl("--cops-net-domain-count", flow_css, fixed = TRUE),
       "flow domains must use the responsive domain-count grid")
expect(grepl("cops-net-root-card.cops-net-flow-root", flow_css, fixed = TRUE),
       "network discovery must use the compact summary layout")
expect(grepl("cops-network-datatable", flow_css, fixed = TRUE),
       "network tables must use theme-aware workspace styling")
expect(grepl("cops-network-findings-list", flow_css, fixed = TRUE),
       "network findings must use the redesigned responsive card list")

findings_html <- as.character(cops_network_findings_ui(model))
expect(grepl("Active observations", findings_html, fixed = TRUE),
       "network findings must include a severity summary")
if (length(model$findings) > 100L) {
  expect(grepl("additional informational observations", findings_html, fixed = TRUE),
         "large finding sets must be summarized to keep the page responsive")
}

subnet_html <- as.character(cops_network_subnet_detail_ui(model$subnets[[first_cidr]]))
expect(!grepl("Hosts on this subnet", subnet_html, fixed = TRUE),
       "subnet detail must not contain the old host text block")
expect(grepl("Nodes (", subnet_html, fixed = TRUE), "subnet detail must contain the node table")
expect(grepl("Hardware", subnet_html, fixed = TRUE), "node table must include hardware")
expect(grepl("node_click", subnet_html, fixed = TRUE), "node table rows must open the node drawer")

mock_layout <- list(components = list(
  list(type = "cpu", label = "CPU0", data = list()),
  list(type = "nic", label = "eno1", data = list(name = "eno1"))
))
expect(identical(cops_topology_nic_component(mock_layout, "ENO1")$label, "eno1"),
       "drawer routing must resolve NIC components case-insensitively")
drawer_html <- as.character(cops_node_drawer(list(
  node = "test01", cluster = "test", rack = "", ru = NA,
  health = list(state = "unknown"), slurm = list(), ssh = list(), bmc = list(),
  inventory = list(), jobs = list()
), selected_tab = "Topology"))
expect(grepl('<li class="active">[[:space:]]*<a[^>]+data-value="Topology"', drawer_html),
       "network drawer must render with Topology selected initially")

flow_js <- paste(readLines("www/network-topology.js", warn = FALSE), collapse = "\n")
expect(grepl("cops_network_flow_node_target", flow_js, fixed = TRUE),
       "flow node clicks must set the drawer topology target")
expect(grepl("Expand hardware groups and clusters", flow_js, fixed = TRUE),
       "clicking a subnet must expand its hardware and cluster branches")
expect(grepl("network_subnet_click", flow_js, fixed = TRUE),
       "subnet details must remain available separately")
expect(grepl("Cluster: ", flow_js, fixed = TRUE),
       "every flow node must display its cluster label")
expect(grepl("hardwareDetails.querySelectorAll", flow_js, fixed = TRUE),
       "opening a hardware group must reveal its cluster node branches")
expect(grepl("button, summary, a, input, select, textarea", flow_js, fixed = TRUE),
       "viewport panning must not intercept hardware or cluster expansion controls")
expect(grepl("scale: 1,", flow_js, fixed = TRUE),
       "responsive topology must start at page-fitting scale")
expect(grepl("cops-net-root-identity", flow_js, fixed = TRUE),
       "network discovery title and counters must be organized separately")
expect(grepl("window.innerHeight - top - 12", flow_js, fixed = TRUE),
       "flow panel must size itself to the remaining browser viewport")

cat(sprintf("network flow tests: OK (model %.3fs, flow median %.3fs, shell %.3fs, payload %d bytes)\n",
            model_time, stats::median(warm_times), shell_time,
            length(charToRaw(as.character(payload_json)))))
