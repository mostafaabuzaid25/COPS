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
                     cluster = "HPCC", neighbor_macs = character(0)) {
  list(hostname = host, interface = ifname, mac = "aa:bb:cc:00:00:01",
       state = state, speed = speed, classification = zone,
       rack = rack, cluster = cluster, neighbor_macs = neighbor_macs,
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
  mk_iface("comp104", "eno1",  # no peer evidence — gains arp_gateway edge
           neighbor_macs = c("4c:d9:8f:11:22:33", "b0:26:28:44:55:66")),
  mk_iface("comp106", "eth0",  # arp mac matching lldp-claimed switch
           lldp = list(list(local_if = "eth0",
                            remote_system = "hpcc-leaf-22",
                            port_id = "swp14")),
           neighbor_macs = "4c:d9:8f:11:22:33"),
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

expect_equal(length(f$edges), 5L, "edge count: 4 lldp + 1 ib, blank-sysName dropped")
expect_equal(length(f$switches), 3L, "switch count: leaf22, leaf23, msn2201_05")
expect(f$stats$verified_links == 5L, "stats verified_links")
expect(f$stats$verified_hosts == 4L, "stats verified_hosts (comp101/102/103/106)")
expect(f$stats$interfaces == 7L, "stats interfaces total")
expect(f$stats$coverage_pct > 60 && f$stats$coverage_pct < 80,
       paste0("coverage_pct sane, got ", f$stats$coverage_pct))

# FQDN/hyphen/underscore must converge: hpcc-leaf-22.case.edu + hpcc-leaf-22
# resolve to ONE switch keyed hpcc_leaf_22 with two ports and two hosts.
sw22 <- f$switches[["hpcc_leaf_22"]]
expect(!is.null(sw22), "hpcc_leaf_22 switch missing")
expect(sw22$n_links == 3L, "leaf22 link count")
expect(length(sw22$hosts) == 3L, "leaf22 serves comp101+comp102+comp106")
expect_equal(sort(vapply(sw22$ports, function(p) p$port, character(1))),
             c("swp12", "swp13", "swp14"), "leaf22 ports")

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

# Registry query results arrive as a DATA.FRAME — is.list() is TRUE on a
# data.frame, so without row coercion the index iterated columns and
# in_inventory was always FALSE (registered switches wrongly listed as
# commission candidates, inventory_only/inventory_matched always empty).
assets_df <- do.call(rbind, lapply(assets, function(a)
  data.frame(asset_id = a$asset_id %||% "",
             inventory_name = a$inventory_name %||% "",
             os_hostname = a$os_hostname %||% "",
             profile = a$profile %||% "",
             vendor = a$vendor %||% "", model = a$model %||% "",
             stringsAsFactors = FALSE)))
fdf <- cops_switch_fabric(fabric_model, assets_df)
expect(isTRUE(fdf$switches[["hpcc_leaf_22"]]$in_inventory),
       "data.frame assets: leaf22 must match inventory")
expect_equal(fdf$stats$inventory_matched, 3L,
             "data.frame assets: all 3 switches matched")
expect_equal(length(fdf$inventory_only), 1L,
             "data.frame assets: one unverified inventory switch")
expect_equal(nrow(cops_switch_commission_candidates(fdf, "")), 0L,
             "data.frame assets: registered switches are not candidates")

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
expect_equal(length(lay$hosts), 4L, "host nodes positioned")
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
  bridge_mac = "4C:D9:8F:11:22:33",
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

# --- ARP-neighbor gateway edges ------------------------------------------------
# comp104 resolves hpcc_leaf_22's bridge MAC on the wire -> arp_gateway edge;
# comp106's same MAC is already an lldp edge to that switch -> corroborated.
bmac <- get("4cd98f112233", envir = fdb$bridge_macs)
expect_equal(bmac, "hpcc-leaf-22", "bridge_mac indexed to switch name")
arp104 <- Filter(function(e) e$host == "comp104", ff$edges)
expect_equal(length(arp104), 1L, "comp104 gains one arp edge")
expect_equal(arp104[[1]]$evidence, "arp_gateway", "arp edge evidence kind")
expect_equal(arp104[[1]]$switch_port, "", "arp edge carries no port")
arp106 <- Filter(function(e) e$host == "comp106", ff$edges)
expect_equal(length(arp106), 1L, "comp106 deduped to the lldp edge")
expect_equal(arp106[[1]]$evidence, "lldp", "lldp evidence kept over arp")
expect(ff$stats$arp_links >= 1L, "arp link counted in stats")
# no fdb dir -> no bridge macs known -> no arp edges
expect_equal(ff2$stats$arp_links, 0L, "no bridge index -> no arp edges")

# --- lldpad TLV parser ----------------------------------------------------------

lldpad_fixture <- paste(
  "=== ens1f0 ===",
  "Chassis ID TLV",
  "\tMAC: 4c:d9:8f:11:22:33",
  "Port ID TLV",
  "\tLocal: swp12",
  "System Name TLV",
  "\thpcc-leaf-22.case.edu",
  "Port Description TLV",
  "\tuplink comp101",
  "=== ens1f1 ===",
  "Chassis ID TLV",
  "\tMAC: b0:26:28:44:55:66",
  "Port ID TLV",
  "\tIfname: swp9",
  "System Name TLV",
  "\thpcc-leaf-23",
  sep = "\n")
lp <- cops_parse_net_lldpad(lldpad_fixture)
expect_equal(length(lp), 2L, "lldpad fixture yields two interfaces")
expect_equal(names(lp)[1], "ens1f0", "lldpad keyed by local ifname")
expect_equal(lp$ens1f0[[1]]$remote_system, "hpcc-leaf-22.case.edu",
             "lldpad sysname parsed")
expect_equal(lp$ens1f0[[1]]$port_id, "swp12", "lldpad port id parsed")
expect_equal(lp$ens1f1[[1]]$remote_system, "hpcc-leaf-23",
             "second interface sysname")
expect_equal(lp$ens1f1[[1]]$port_id, "swp9", "Ifname port id parsed")
empty_lp <- cops_parse_net_lldpad("")
expect_equal(length(empty_lp), 0L, "empty lldpad section -> no records")

# --- commission candidates ---------------------------------------------------
# Registered switches are NOT candidates (they're placed/placed-capable rows);
# with no assets every discovered switch is a candidate.

cand_none <- cops_switch_commission_candidates(f, "")
expect_equal(nrow(cand_none), 0L, "all-registered fabric -> no candidates")

cand_all <- cops_switch_commission_candidates(f2, "")
expect_equal(nrow(cand_all), 3L, "unregistered fabric -> all 3 candidates")
expect_equal(cand_all$name[1], "hpcc-leaf-22.case.edu",
             "most-linked switch first (sysName kept verbatim)")
expect(all(cand_all$n_links > 0L), "candidates carry link counts")

cand_q <- cops_switch_commission_candidates(f2, "msn")
expect_equal(nrow(cand_q), 1L, "query filters candidates")
expect_equal(cand_q$name[1], "hpcc-msn2201-05", "msn candidate named")

cand_lim <- cops_switch_commission_candidates(f2, "", limit = 2L)
expect_equal(nrow(cand_lim), 2L, "candidate limit honored")
expect_equal(nrow(cops_switch_commission_candidates(NULL, "")), 0L,
             "NULL fabric -> no candidates")

# --- per-switch links ---------------------------------------------------------

lk22 <- cops_switch_links(f, "hpcc-leaf-22")
expect_equal(length(lk22), 3L, "leaf22 yields its 3 edges")
expect_equal(vapply(lk22, function(e) e$host, character(1)),
             c("comp101", "comp102", "comp106"), "links ordered by host")
expect_equal(lk22[[1]]$switch_port, "swp12", "first link carries its port")
expect_equal(lk22[[1]]$interface, "ens1f0", "first link carries the NIC")
expect_equal(length(cops_switch_links(f, "no-such-switch")), 0L,
             "unknown switch -> no links")
expect_equal(length(cops_switch_links(NULL, "hpcc-leaf-22")), 0L,
             "NULL fabric -> no links")

# --- switch drawer ------------------------------------------------------------

d_sw <- cops_switch_drawer(assets[[1]], f)
d_html <- paste(deparse(d_sw), collapse = " ")
expect(grepl("hpcc-leaf-22|hpcc_leaf_22", d_html), "drawer shows switch name")
expect(grepl("comp101", d_html, fixed = TRUE), "drawer lists connected node")
expect(grepl("swp12", d_html, fixed = TRUE), "drawer lists switch port")
expect(grepl("ens1f0", d_html, fixed = TRUE), "drawer lists node NIC")
expect(grepl("node_click", d_html, fixed = TRUE),
       "connected nodes are clickable into the node drawer")

# A different-spelling registered asset still lands on the same fabric key —
# inventory name hpcc_leaf_23 (underscore) matches LLDP hpcc-leaf-23.
d23 <- cops_switch_drawer(assets[[2]], f)
expect(grepl("swp7", paste(deparse(d23), collapse = " "), fixed = TRUE),
       "alias-normalized asset finds its links")

# Registered switch with no evidence renders the honest empty state.
d4 <- cops_switch_drawer(assets[[4]], f)
expect(grepl("No verified link evidence", paste(deparse(d4), collapse = " "),
             fixed = TRUE), "unverified switch gets empty state")

# Discovered-only switch (no inventory row) still draws its links.
d_disc <- cops_switch_drawer(list(hostname = "hpcc-msn2201-05",
                                  device_class = "switch"), f2)
dd_html <- paste(deparse(d_disc), collapse = " ")
expect(grepl("comp103", dd_html, fixed = TRUE), "discovered drawer lists node")
expect(grepl("DISCOVERED", dd_html, fixed = TRUE),
       "discovered switch is badge-honest")

cat("network switch fabric tests: OK\n")
