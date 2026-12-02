#!/usr/bin/env Rscript

repo <- getwd()

for (f in sort(list.files(file.path(repo, "R"), pattern = "\\.R$", full.names = TRUE))) {
  if (identical(basename(f), "startup_guard.R")) cops_fixture_guard()
  source(f)
}

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

# --- fixtures ---------------------------------------------------------------
# Synthetic model$interfaces rows matching cops_node_interfaces() output:
# server-reported peers live under $raw$lldp / $raw$ib.

mk_iface <- function(host, ifname, lldp = NULL, ib = NULL, state = "up",
                     speed = 25000, zone = "HPC / Fabric", rack = "KH01",
                     cluster = "HPCC") {
  list(hostname = host, interface = ifname, mac = "aa:bb:cc:00:00:01",
       state = state, speed = speed, classification = zone,
       rack = rack, cluster = cluster,
       raw = list(lldp = lldp, ib = ib))
}

fabric_model <- list(interfaces = list(
  mk_iface("comp101", "ens1f0", lldp = list(
    list(local_if = "ens1f0", remote_system = "hpcc-leaf-22.case.edu",
         port_id = "swp12", chassis_id = "mac:00:11"))),
  mk_iface("comp102", "ens1f0", lldp = list(
    list(local_if = "ens1f0", remote_system = "hpcc-leaf-22",
         port_id = "swp13")),
    # dual-homed second leg to a different switch
    ib = NULL),
  mk_iface("comp102", "ens1f1", lldp = list(
    list(local_if = "ens1f1", remote_system = "hpcc_leaf_23",
         port_id = "swp7"))),
  mk_iface("comp103", "ib0", ib = list(peer_switch = "hpcc-msn2201-05",
                                       peer_port = "3")),
  mk_iface("comp104", "eno1"),  # no peer evidence at all
  mk_iface("comp105", "ens1f0", lldp = list(
    list(local_if = "ens1f0", remote_system = "", port_id = "swp9")))  # blank sysName
))

assets <- list(
  list(asset_id = "a1", inventory_name = "hpcc_leaf_22",
       os_hostname = "hpcc-leaf-22", profile = "network",
       vendor = "NVIDIA", model = "MSN3700"),
  list(asset_id = "a2", inventory_name = "hpcc_leaf_23", profile = "network",
       vendor = "NVIDIA", model = "MSN3700"),
  list(asset_id = "a3", inventory_name = "hpcc_msn2201_05", profile = "network",
       vendor = "NVIDIA", model = "MSN2201"),
  list(asset_id = "a4", inventory_name = "vast_switch_u09", profile = "network",
       vendor = "Arista", model = "DCS-7050"),  # registered but unverified
  list(asset_id = "a5", inventory_name = "comp101", profile = "cpu",
       vendor = "Dell", model = "R750")
)

# --- normalize --------------------------------------------------------------

expect_equal(cops_switch_normalize("HPCC-LEAF-22.Case.Edu"), "hpcc_leaf_22",
             "normalize must fold case, domain and separators")
expect_equal(cops_switch_normalize("  MSN2201_05 "), "msn2201_05", "normalize trim")
expect_equal(cops_switch_normalize(""), "", "normalize empty")
expect_equal(cops_switch_normalize(NULL), "", "normalize NULL")

# --- fabric build -----------------------------------------------------------

f <- cops_switch_fabric(fabric_model, assets)

expect_equal(length(f$edges), 4L, "edge count: 3 lldp + 1 ib, blank-sysName dropped")
expect_equal(length(f$switches), 3L, "switch count: leaf22, leaf23, msn2201_05")
expect(f$stats$verified_links == 4L, "stats verified_links")
expect(f$stats$verified_hosts == 3L, "stats verified_hosts (comp101/102/103)")
expect(f$stats$interfaces == 6L, "stats interfaces total")
expect(f$stats$coverage_pct > 60 && f$stats$coverage_pct < 70,
       paste0("coverage_pct sane, got ", f$stats$coverage_pct))

# FQDN/hyphen/underscore must converge: hpcc-leaf-22.case.edu + hpcc-leaf-22
# resolve to ONE switch keyed hpcc_leaf_22 with two ports and two hosts.
sw22 <- f$switches[["hpcc_leaf_22"]]
expect(!is.null(sw22), "hpcc_leaf_22 switch missing")
expect(sw22$n_links == 2L, "leaf22 link count")
expect(length(sw22$hosts) == 2L, "leaf22 serves comp101+comp102")
expect_equal(sort(vapply(sw22$ports, function(p) p$port, character(1))),
             c("swp12", "swp13"), "leaf22 ports")

# IB peer becomes an edge with ib_sm evidence
ib_edge <- Filter(function(e) e$evidence == "ib_sm", f$edges)
expect_equal(length(ib_edge), 1L, "one ib_sm edge")
expect_equal(ib_edge[[1]]$switch_key, "hpcc_msn2201_05", "ib switch key")
expect_equal(ib_edge[[1]]$switch_port, "3", "ib switch port")

# --- inventory identification ------------------------------------------------

expect(isTRUE(sw22$in_inventory), "leaf22 must match inventory (fqdn/hyphen fold)")
expect(nzchar(sw22$asset_label), "matched switch should carry asset label")
expect(isTRUE(f$switches[["hpcc_leaf_23"]]$in_inventory), "leaf23 match")
expect(isTRUE(f$switches[["hpcc_msn2201_05"]]$in_inventory), "msn match")
expect(f$stats$inventory_matched == 3L, "all 3 switches matched")
# vast_switch_u09 is a registered switch with no link evidence.
expect_equal(length(f$inventory_only), 1L, "one unverified inventory switch")
expect_equal(f$inventory_only[[1]]$inventory_name, "vast_switch_u09",
             "unverified inventory switch is vast_switch_u09")
# comp101 is an asset but not switch-like — must not appear in inventory_only.
expect(!any(vapply(f$inventory_only, function(a)
  identical(a$inventory_name, "comp101"), logical(1))),
  "non-switch asset leaked into inventory_only")

# No assets at all: still builds, marks switches unmatched.
f2 <- cops_switch_fabric(fabric_model, NULL)
expect_equal(f2$stats$inventory_matched, 0L, "no assets -> no matches")
expect(isFALSE(f2$switches[["hpcc_leaf_22"]]$in_inventory),
       "no assets -> in_inventory FALSE")

# --- honest empty states ------------------------------------------------------

e1 <- cops_switch_fabric(NULL, assets)
expect_equal(e1$stats$interfaces, 0L, "NULL model -> empty stats")
e2 <- cops_switch_fabric(list(interfaces = list(mk_iface("c1", "eth0"))), assets)
expect_equal(length(e2$edges), 0L, "interfaces without peers -> zero edges")
expect_equal(e2$stats$coverage_pct, 0, "zero-evidence coverage is 0, not NA")
expect(is.null(cops_switch_fabric_layout(e2)), "no edges -> NULL layout")

# --- layout -------------------------------------------------------------------

lay <- cops_switch_fabric_layout(f)
expect(!is.null(lay), "layout must build")
expect(lay$W > 0 && lay$H > 0 && is.finite(lay$W) && is.finite(lay$H),
       "layout canvas finite")
expect_equal(length(lay$edges), length(f$edges), "every edge gets endpoints")
ok_xy <- all(vapply(lay$edges, function(ex)
  all(is.finite(c(ex$x1, ex$y1, ex$x2, ex$y2))), logical(1)))
expect(ok_xy, "edge endpoints finite")
expect_equal(length(lay$switches), 3L, "switch nodes positioned")
expect_equal(length(lay$hosts), 3L, "host nodes positioned")
# Switches sit on the top tier, hosts below.
sw_ys <- vapply(lay$switches, function(p) p$y, numeric(1))
host_ys <- vapply(lay$hosts, function(p) p$y, numeric(1))
expect(max(sw_ys) < min(host_ys), "switches above hosts")
# No two switches overlap.
sw_xs <- sort(vapply(lay$switches, function(p) p$x, numeric(1)))
expect(!any(diff(sw_xs) == 0), "switch x positions distinct")
# Dual-homed comp102 still occupies exactly one host slot.
expect_equal(sum(names(lay$hosts) == "comp102"), 1L, "dual-homed host single slot")

# --- SVG ----------------------------------------------------------------------

svg <- cops_switch_fabric_svg(f, lay)
expect(!is.null(svg), "svg builds")
html <- as.character(svg)
expect(grepl("<svg", html, fixed = TRUE), "svg element emitted")
expect(grepl("hpcc_leaf_22", html, fixed = TRUE) ||
       grepl("hpcc-leaf-22", html, fixed = TRUE), "switch label present")
expect(grepl("INVENTORY", html, fixed = TRUE), "inventory badge present")
expect(grepl("comp101", html, fixed = TRUE), "host label present")
expect(grepl("swp12", html, fixed = TRUE), "port label present")
expect(grepl("cops-switch-fabric-svg", html, fixed = TRUE), "svg class hook")
expect(is.null(cops_switch_fabric_svg(f, NULL)), "NULL layout -> NULL svg")

# Edge tooltip carries evidence kind for audit.
expect(grepl("lldp", html, fixed = TRUE), "lldp evidence in tooltip")
expect(grepl("ib_sm", html, fixed = TRUE), "ib_sm evidence in tooltip")

cat("network switch fabric tests: OK\n")
