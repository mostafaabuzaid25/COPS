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

# --- SNMP FDB evidence --------------------------------------------------------

# dot1q parse: <vlan>.<m1..m6> index -> port value, bp->ifIndex->ifName join
qvals <- list()
qvals[[".1.3.6.1.2.1.1.5.0"]] <- "hpcc-leaf-22"
qvals[[".1.3.6.1.2.1.17.1.4.1.2.9"]]  <- "1001"   # bridge port 9 -> ifIndex 1001
qvals[[".1.3.6.1.2.1.31.1.1.1.1.1001"]] <- "swp12" # ifIndex 1001 -> swp12
qvals[[".1.3.6.1.2.1.17.7.1.2.2.1.2.177.170.187.204.0.0.1"]] <- "9"
parsed <- cops_switch_fdb_parse(qvals)
expect_equal(parsed$sysname, "hpcc-leaf-22", "fdb sysname parsed")
expect_equal(length(parsed$entries), 1L, "one dot1q fdb entry")
expect_equal(parsed$entries[[1]]$mac, "aa:bb:cc:00:00:01", "fdb mac decoded")
expect_equal(parsed$entries[[1]]$if_name, "swp12", "fdb ifName joined")
expect_equal(parsed$entries[[1]]$vlan, "177", "fdb vlan decoded")

# dot1d fallback only when Q-BRIDGE empty
dvals <- list()
dvals[[".1.3.6.1.2.1.17.4.3.1.2.170.187.204.0.0.2"]] <- "14"
dvals[[".1.3.6.1.2.1.17.4.3.1.1.170.187.204.0.0.2"]] <- "0xaabbcc000002"
dvals[[".1.3.6.1.2.1.17.1.4.1.2.14"]] <- "2014"
dvals[[".1.3.6.1.2.1.31.1.1.1.1.2014"]] <- "Gi1/0/14"
dp <- cops_switch_fdb_parse(dvals)
expect_equal(length(dp$entries), 1L, "dot1d fallback entry")
expect_equal(dp$entries[[1]]$if_name, "Gi1/0/14", "dot1d ifName joined")
expect_equal(dp$entries[[1]]$mac, "aa:bb:cc:00:00:02", "dot1d mac normalized")
# Q-BRIDGE present -> dot1d ignored entirely
both <- c(qvals, dvals)
bp <- cops_switch_fdb_parse(both)
expect_equal(length(bp$entries), 1L, "dot1q wins over dot1d when both exist")

# fixture fdb dir: known mac -> edge, unknown mac -> unresolved, lldp-overlap
# -> corroborated not duplicated
fdb_dir <- file.path(tempdir(), "cops-fdb-fixture")
dir.create(fdb_dir, showWarnings = FALSE, recursive = TRUE)
jsonlite::write_json(list(
  asset_id = "hpcc_leaf_22", hostname = "hpcc_leaf_22",
  sysname = "hpcc-leaf-22", ok = TRUE, error = "", latency_ms = 12,
  entries = list(
    list(mac = "aa:bb:cc:00:00:01", bridge_port = "9",
         if_index = "1001", if_name = "swp12", vlan = "177"),  # comp101 — lldp also claims
    list(mac = "AA-BB-CC-00-00-01", bridge_port = "9",
         if_index = "1001", if_name = "swp12", vlan = "177"),  # dup mac, sep differs
    list(mac = "de:ad:be:ef:00:99", bridge_port = "20",
         if_index = "1020", if_name = "swp20", vlan = "177")   # no owner
  ), collected_at = "2026-12-02T00:00:00+0000", source = "snmp_fdb"),
  file.path(fdb_dir, "hpcc_leaf_22.json"), auto_unbox = TRUE)

fdb <- cops_switch_fdb_edges(fdb_dir, fabric_model$interfaces)
expect_equal(fdb$sources, 1L, "one fdb source file")
expect(fdb$unresolved_macs >= 1L, "ownerless MAC counted unresolved")
expect(length(fdb$edges) >= 1L, "owned MAC produced an edge")
expect_equal(fdb$edges[[1]]$evidence, "snmp_fdb", "fdb edge evidence kind")
expect_equal(fdb$edges[[1]]$switch_port, "swp12", "fdb edge port label")

# fabric consumes the fdb dir: comp101's link is lldp-corroborated -> not
# duplicated; comp104 gains its first edge from FDB only.
ff <- cops_switch_fabric(fabric_model, assets, fdb_dir = fdb_dir)
sw22e <- Filter(function(e) e$host == "comp101" && e$switch_key == "hpcc_leaf_22",
                ff$edges)
expect_equal(length(sw22e), 1L, "lldp+fdb same link drawn once")
expect(ff$stats$fdb_corroborated >= 1L, "corroboration counted")
expect(ff$stats$fdb_unresolved >= 1L, "unresolved counted in stats")
expect(ff$stats$fdb_sources == 1L, "fdb source counted in stats")

# missing dir -> zero fdb edges, model still builds
ff2 <- cops_switch_fabric(fabric_model, assets,
                          fdb_dir = file.path(tempdir(), "no-such-dir"))
expect_equal(ff2$stats$fdb_sources, 0L, "missing fdb dir -> zero sources")
expect_equal(ff2$stats$verified_links, f$stats$verified_links,
             "missing fdb dir changes nothing else")

cat("network switch fabric tests: OK\n")
