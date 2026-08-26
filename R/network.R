# =============================================================================
# network.R — network topology discovery, normalization, and analysis
#
# Builds a normalized network model from the COPS node cache, calculates
# IPv4/IPv6 subnets, classifies interfaces, detects problems, and prepares
# the node/edge data used by the visNetwork topology in the Network tab.
# =============================================================================

# ---------------------------------------------------------------------------
# Safe helpers
# ---------------------------------------------------------------------------

cops_net_or <- function(x, default = "") {
  if (is.null(x) || length(x) == 0) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  v <- trimws(as.character(x[1]))
  if (is.na(v) || !nzchar(v)) default else v
}

cops_net_num <- function(x, default = NA_real_) {
  if (is.null(x)) return(default)
  v <- suppressWarnings(as.numeric(x[1]))
  if (length(v) == 0 || is.na(v)) default else v
}

# ---------------------------------------------------------------------------
# CIDR / subnet math
# ---------------------------------------------------------------------------

cops_ipaddress_available <- function() {
  requireNamespace("ipaddress", quietly = TRUE)
}

cops_ipv4_to_int <- function(ip) {
  parts <- as.integer(strsplit(ip, ".", fixed = TRUE)[[1]])
  if (length(parts) != 4 || any(is.na(parts))) return(NA_real_)
  sum(parts * c(256^3, 256^2, 256, 1))
}

cops_int_to_ipv4 <- function(n) {
  if (!is.finite(n)) return("")
  paste(
    bitwShiftR(n, 24) %% 256,
    bitwShiftR(n, 16) %% 256,
    bitwShiftR(n, 8) %% 256,
    n %% 256,
    sep = "."
  )
}

cops_ipv4_subnet <- function(ip, prefix) {
  n <- cops_ipv4_to_int(ip)
  if (!is.finite(n) || prefix < 0 || prefix > 32) return(NULL)
  mask <- if (prefix == 0) 0 else bitwShiftL((2^32 - 1), 32 - prefix)
  net <- bitwAnd(n, mask)
  bcast <- bitwOr(net, bitwXor(mask, 2^32 - 1))
  list(
    network = cops_int_to_ipv4(net),
    broadcast = cops_int_to_ipv4(bcast),
    netmask = cops_int_to_ipv4(mask),
    first = if (prefix >= 31) cops_int_to_ipv4(net) else cops_int_to_ipv4(net + 1),
    last = if (prefix >= 31) cops_int_to_ipv4(bcast) else cops_int_to_ipv4(bcast - 1),
    num = if (prefix == 32) 1 else 2^(32 - prefix),
    usable = if (prefix >= 31) as.integer(2^(32 - prefix)) else as.integer(max(0, 2^(32 - prefix) - 2))
  )
}

cops_cidr_parse <- function(cidr) {
  if (!is.character(cidr) || length(cidr) == 0 || !nzchar(cidr)) return(NULL)
  if (!grepl("/", cidr, fixed = TRUE)) return(NULL)

  if (cops_ipaddress_available()) {
    out <- tryCatch({
      net <- ipaddress::ip_network(cidr, strict = FALSE)
      pl <- ipaddress::prefix_length(net)
      maxpl <- ipaddress::max_prefix_length(net)
      fam <- if (ipaddress::is_ipv6(net)) "ipv6" else "ipv4"
      usable <- if (pl >= maxpl - 1L) as.integer(ipaddress::num_addresses(net)) else as.integer(ipaddress::num_addresses(net) - 2L)
      list(
        cidr = as.character(net),
        family = fam,
        prefix = as.integer(pl),
        network = as.character(ipaddress::network_address(net)),
        broadcast = if (fam == "ipv4") as.character(ipaddress::broadcast_address(net)) else "",
        netmask = as.character(ipaddress::netmask(net)),
        first_usable = as.character(ipaddress::network_address(net) + 1L),
        last_usable = as.character(ipaddress::broadcast_address(net) - 1L),
        num_addresses = as.integer(ipaddress::num_addresses(net)),
        usable_hosts = max(0L, usable)
      )
    }, error = function(e) NULL)
    if (!is.null(out)) return(out)
  }

  m <- regmatches(cidr, regexec("^([0-9.]+)/(\\d+)$", cidr))[[1]]
  if (length(m) != 3) return(NULL)
  prefix <- suppressWarnings(as.integer(m[3]))
  s <- cops_ipv4_subnet(m[2], prefix)
  if (is.null(s)) return(NULL)
  list(
    cidr = paste0(s$network, "/", prefix),
    family = "ipv4",
    prefix = prefix,
    network = s$network,
    broadcast = s$broadcast,
    netmask = s$netmask,
    first_usable = s$first,
    last_usable = s$last,
    num_addresses = s$num,
    usable_hosts = s$usable
  )
}

cops_cidr_contains <- function(cidr, ip) {
  if (!nzchar(cidr) || !nzchar(ip)) return(NA)
  if (cops_ipaddress_available()) {
    tryCatch({
      net <- ipaddress::ip_network(cidr, strict = FALSE)
      addr <- ipaddress::ip_address(ip)
      as.logical(ipaddress::is_within(addr, net))
    }, error = function(e) NA)
  } else {
    m <- regmatches(cidr, regexec("^([0-9.]+)/(\\d+)$", cidr))[[1]]
    if (length(m) != 3) return(NA)
    s <- cops_ipv4_subnet(ip, as.integer(m[3]))
    if (is.null(s)) return(NA)
    identical(s$network, m[2])
  }
}

# ---------------------------------------------------------------------------
# Interface classification
# ---------------------------------------------------------------------------

cops_interface_classification <- function(iface, node) {
  nm <- tolower(cops_net_or(iface$name, ""))
  link_type <- tolower(cops_net_or(iface$link_type, ""))
  master <- tolower(cops_net_or(iface$master, ""))
  ipv4 <- if (!is.null(iface$ipv4)) iface$ipv4 else character(0)
  bmc_ip <- cops_net_or(node$bmc_ip, "")

  if (identical(nm, "lo")) return("Loopback")
  if (identical(link_type, "loopback")) return("Loopback")
  if (identical(link_type, "bond")) return("Bond / Team")
  if (identical(link_type, "bridge")) return("Bridge")
  if (identical(link_type, "vlan")) return("VLAN")
  if (identical(link_type, "slave")) {
    if (grepl("^bond", master, perl = TRUE)) return("Bond / Team")
    if (grepl("^br|^bridge", master, perl = TRUE)) return("Bridge")
  }
  if (grepl("^(ib|opa|hsn)", nm, perl = TRUE)) return("HPC / Fabric")
  if (grepl("bond|team", nm, perl = TRUE)) return("Bond / Team")
  if (grepl("br[0-9]|bridge", nm, perl = TRUE)) return("Bridge")
  if (grepl("\\.[0-9]+$", nm, perl = TRUE)) return("VLAN")
  if (grepl("(ipmi|idrac|ilo|imm|bmc|oob|mgmt|management|em[0-9])", nm, perl = TRUE)) return("Management")
  if (nzchar(bmc_ip) && any(vapply(ipv4, function(c) cops_cidr_contains(c, bmc_ip), logical(1)))) return("BMC / OOB")
  if (grepl("(storage|iscsi|ceph|nfs|data)", nm, perl = TRUE)) return("Storage")
  if (grepl("(eno|enp|ens|eth|ib)", nm, perl = TRUE)) {
    if (isTRUE(iface$is_uplink)) return("Production / HPC")
    return("Internal / Private")
  }
  "Unknown"
}

# ---------------------------------------------------------------------------
# Normalize a single node into flat interface records.
# ---------------------------------------------------------------------------

cops_node_interfaces <- function(node) {
  hostname <- cops_net_or(node$hostname, "")
  cluster <- cops_net_or(node$cluster, "")
  rack <- cops_net_or(node$rack, "")
  node_type <- cops_net_or(node$type, "")
  bmc_ip <- cops_net_or(node$bmc_ip, "")

  inv <- if (!is.null(node$inventory)) node$inventory else list()
  nics <- if (!is.null(inv$nics)) inv$nics else list()

  out <- list()
  for (i in seq_along(nics)) {
    nic <- nics[[i]]
    if (is.null(nic) || is.null(nic$name)) next
    if (identical(tolower(nic$name), "lo")) next

    ipv4 <- if (!is.null(nic$ipv4)) as.character(nic$ipv4) else character(0)
    ipv6 <- if (!is.null(nic$ipv6)) as.character(nic$ipv6) else character(0)
    classification <- cops_interface_classification(nic, node)

    out[[length(out) + 1L]] <- list(
      hostname = hostname,
      cluster = cluster,
      rack = rack,
      node_type = node_type,
      interface = cops_net_or(nic$name, ""),
      mac = cops_net_or(nic$mac, ""),
      state = tolower(cops_net_or(nic$state, "")),
      speed = cops_net_num(nic$speed, NA_real_),
      mtu = cops_net_num(nic$mtu, NA_real_),
      driver = cops_net_or(nic$driver, ""),
      bus_info = cops_net_or(nic$bus_info, ""),
      model = cops_net_or(nic$model, ""),
      vendor = cops_net_or(nic$vendor, ""),
      duplex = cops_net_or(nic$duplex, ""),
      link_detected = if (!is.null(nic$link_detected)) as.logical(nic$link_detected) else NA,
      ipv4 = ipv4,
      ipv6 = ipv6,
      gateway = cops_net_or(nic$gateway, ""),
      is_uplink = isTRUE(nic$is_uplink),
      bmc_ip = bmc_ip,
      classification = classification,
      source = cops_net_or(nic$source, "ssh"),
      vlan = if (!is.null(nic$vlan_id) && !is.na(nic$vlan_id)) suppressWarnings(as.integer(nic$vlan_id)) else NA_integer_,
      bond = cops_net_or(nic$bond, ""),
      bond_slaves = if (!is.null(nic$bond_slaves)) as.character(nic$bond_slaves) else character(),
      bridge = cops_net_or(nic$bridge, cops_net_or(nic$master, "")),
      raw = nic
    )
  }
  out
}

# ---------------------------------------------------------------------------
# Build the network model from the COPS data snapshot.
# ---------------------------------------------------------------------------

cops_network_build <- function(data) {
  if (is.null(data) || !is.list(data$nodes) || length(data$nodes) == 0) return(NULL)

  nodes <- data$nodes
  node_names <- names(nodes)

  all_interfaces <- list()
  all_subnets <- list()
  all_bmc <- list()
  all_routes <- list()

  reachable <- 0L
  for (name in node_names) {
    node <- nodes[[name]]
    if (is.null(node)) next
    if (identical(cops_net_or(node$ssh_status, ""), "reachable")) reachable <- reachable + 1L

    ifaces <- cops_node_interfaces(node)
    node_bmc_ip <- if (length(ifaces) > 0) ifaces[[1]]$bmc_ip else cops_net_or(node$bmc_ip, "")

    for (iface in ifaces) {
      all_interfaces[[length(all_interfaces) + 1L]] <- iface

      for (cidr in iface$ipv4) {
        if (!nzchar(cidr) || !grepl("/", cidr, fixed = TRUE)) next
        info <- cops_cidr_parse(cidr)
        if (is.null(info)) next
        key <- info$cidr
        if (is.null(all_subnets[[key]])) {
          all_subnets[[key]] <- list(
            cidr = info$cidr,
            family = info$family,
            prefix = info$prefix,
            network = info$network,
            broadcast = info$broadcast,
            netmask = info$netmask,
            first_usable = info$first_usable,
            last_usable = info$last_usable,
            num_addresses = info$num_addresses,
            usable_hosts = info$usable_hosts,
            classification = "Unknown",
            gateway = "",
            vlan = NA_integer_,
            interfaces = list()
          )
        }
        all_subnets[[key]]$interfaces[[length(all_subnets[[key]]$interfaces) + 1L]] <- iface
        if (nzchar(iface$gateway) && cops_cidr_contains(key, iface$gateway)) all_subnets[[key]]$gateway <- iface$gateway
      }

      for (cidr in iface$ipv6) {
        if (!nzchar(cidr) || !grepl("/", cidr, fixed = TRUE)) next
        key <- cidr
        if (is.null(all_subnets[[key]])) {
          all_subnets[[key]] <- list(
            cidr = cidr,
            family = "ipv6",
            prefix = suppressWarnings(as.integer(regmatches(cidr, regexec("/(\\d+)$", cidr))[[1]][2])),
            network = "",
            broadcast = "",
            netmask = "",
            first_usable = "",
            last_usable = "",
            num_addresses = NA,
            usable_hosts = NA,
            classification = "Unknown",
            gateway = "",
            vlan = NA_integer_,
            interfaces = list()
          )
        }
        all_subnets[[key]]$interfaces[[length(all_subnets[[key]]$interfaces) + 1L]] <- iface
      }

      if (isTRUE(iface$is_uplink) && nzchar(iface$gateway)) {
        all_routes[[length(all_routes) + 1L]] <- list(
          hostname = iface$hostname,
          destination = "0.0.0.0/0",
          gateway = iface$gateway,
          interface = iface$interface,
          metric = NA_real_,
          protocol = "static",
          scope = "global"
        )
      }
    }

    if (nzchar(node_bmc_ip)) {
      m <- regmatches(node_bmc_ip, regexec("^([0-9]+\\.[0-9]+\\.[0-9]+\\.)[0-9]+$", node_bmc_ip))[[1]]
      bmc_key <- if (length(m) == 2) paste0(m[2], "0/24") else paste0("bmc/", node_bmc_ip)
      if (is.null(all_bmc[[bmc_key]])) {
        all_bmc[[bmc_key]] <- list(
          cidr = bmc_key,
          network = if (length(m) == 2) paste0(m[2], "0/24") else node_bmc_ip,
          nodes = list()
        )
      }
      all_bmc[[bmc_key]]$nodes[[length(all_bmc[[bmc_key]]$nodes) + 1L]] <- list(hostname = name, bmc_ip = node_bmc_ip)
    }
  }

  for (key in names(all_subnets)) {
    s <- all_subnets[[key]]
    classes <- vapply(s$interfaces, function(i) i$classification, character(1))
    vote <- classes[!classes %in% c("Unknown", "Loopback")]
    if (length(vote) > 0) {
      tab <- table(vote)
      all_subnets[[key]]$classification <- names(tab)[which.max(tab)]
    } else {
      all_subnets[[key]]$classification <- if (length(classes) > 0) classes[1] else "Unknown"
    }
    all_subnets[[key]]$node_count <- length(unique(vapply(s$interfaces, function(i) i$hostname, character(1))))
    all_subnets[[key]]$interface_count <- length(s$interfaces)
  }

  ifaces_df <- cops_interfaces_to_df(all_interfaces)
  routes_df <- if (length(all_routes) > 0) do.call(rbind, lapply(all_routes, as.data.frame, stringsAsFactors = FALSE)) else data.frame()
  bmc_df <- cops_bmc_to_df(all_bmc)
  subnets_df <- cops_subnets_to_df(all_subnets)

  findings <- cops_network_findings(nodes, all_interfaces, all_subnets)

  model <- list(
    generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    node_count = length(node_names),
    reachable = reachable,
    total_interfaces = length(all_interfaces),
    active_interfaces = sum(vapply(all_interfaces, function(i) identical(i$state, "up"), logical(1)), na.rm = TRUE),
    ipv4_count = sum(vapply(all_interfaces, function(i) length(i$ipv4), integer(1))),
    ipv6_count = sum(vapply(all_interfaces, function(i) length(i$ipv6), integer(1))),
    subnet_count = length(all_subnets),
    bmc_network_count = length(all_bmc),
    gateway_count = length(unique(vapply(all_routes, function(r) r$gateway, character(1)))),
    bond_count = sum(vapply(all_interfaces, function(i) tolower(i$classification) == "bond / team", logical(1))),
    interfaces = all_interfaces,
    interfaces_df = ifaces_df,
    subnets = all_subnets,
    subnets_df = subnets_df,
    routes = all_routes,
    routes_df = routes_df,
    bmc_networks = all_bmc,
    bmc_df = bmc_df,
    findings = findings,
    node_names = node_names,
    coverage = list(
      discovered = reachable,
      total = length(node_names),
      percent = if (length(node_names) > 0) round(100 * reachable / length(node_names), 1) else 0
    )
  )
  model
}

cops_interfaces_to_df <- function(ifaces) {
  if (length(ifaces) == 0) return(data.frame())
  rows <- lapply(ifaces, function(i) {
    speed_label <- if (!is.null(i$speed) && length(i$speed) == 1 && is.finite(i$speed)) paste0(i$speed, " Mb/s") else "Unknown"
    mtu <- if (!is.null(i$mtu) && length(i$mtu) == 1 && is.finite(i$mtu)) as.integer(i$mtu) else NA_integer_
    vlan <- if (!is.null(i$vlan) && length(i$vlan) == 1 && is.finite(i$vlan)) as.integer(i$vlan) else NA_integer_
    prefix <- ""
    if (length(i$ipv4) > 0) {
      m <- regmatches(i$ipv4[1], regexec("/(\\d+)$", i$ipv4[1]))[[1]]
      if (length(m) >= 2) prefix <- m[2]
    }
    data.frame(
      Hostname = i$hostname,
      Cluster = i$cluster,
      Rack = i$rack,
      Interface = i$interface,
      Type = i$classification,
      State = i$state,
      Speed = speed_label,
      MTU = mtu,
      MAC = i$mac,
      IPv4 = paste(i$ipv4, collapse = ", "),
      Prefix = prefix,
      Subnet = if (length(i$ipv4) > 0) { info <- cops_cidr_parse(i$ipv4[1]); if (!is.null(info)) info$network else "" } else "",
      IPv6 = paste(i$ipv6, collapse = ", "),
      VLAN = vlan,
      Bond = if (nzchar(i$bond)) paste(c(i$bond, if (length(i$bond_slaves) > 0) paste0("(", paste(i$bond_slaves, collapse = ","), ")")), collapse = " ") else "",
      Bridge = i$bridge,
      Driver = i$driver,
      Gateway = i$gateway,
      Uplink = i$is_uplink,
      stringsAsFactors = FALSE,
      check.names = FALSE
    )
  })
  do.call(rbind, rows)
}

cops_subnets_to_df <- function(subnets) {
  if (length(subnets) == 0) return(data.frame())
  rows <- lapply(subnets, function(s) {
    data.frame(
      Network = s$network,
      CIDR = s$cidr,
      `Subnet Mask` = s$netmask,
      Gateway = s$gateway,
      VLAN = if (!is.null(s$vlan) && length(s$vlan) == 1 && is.finite(s$vlan)) as.integer(s$vlan) else NA_integer_,
      Classification = s$classification,
      `Node Count` = s$node_count,
      `Interface Count` = s$interface_count,
      `Cluster Count` = length(unique(vapply(s$interfaces, function(i) i$cluster, character(1)))),
      `Usable Hosts` = s$usable_hosts,
      stringsAsFactors = FALSE,
      check.names = FALSE
    )
  })
  do.call(rbind, rows)
}

cops_bmc_to_df <- function(bmc_nets) {
  if (length(bmc_nets) == 0) return(data.frame())
  rows <- list()
  for (bn in bmc_nets) {
    for (n in bn$nodes) {
      rows[[length(rows) + 1L]] <- data.frame(
        Hostname = n$hostname,
        `BMC IP` = n$bmc_ip,
        Subnet = bn$network,
        Gateway = "",
        Vendor = "",
        Reachability = "",
        stringsAsFactors = FALSE,
        check.names = FALSE
      )
    }
  }
  if (length(rows) == 0) return(data.frame())
  do.call(rbind, rows)
}

# ---------------------------------------------------------------------------
# Network health / findings
# ---------------------------------------------------------------------------

cops_network_findings <- function(nodes, interfaces, subnets) {
  findings <- list()

  ip_map <- list()
  for (i in interfaces) {
    for (ip_cidr in i$ipv4) {
      ip <- sub("/.*", "", ip_cidr)
      if (!nzchar(ip)) next
      # Ignore IPv4 link-local; duplicates there are normal for APIPA.
      if (grepl("^169\\.254\\.", ip, perl = TRUE)) next
      if (is.null(ip_map[[ip]])) ip_map[[ip]] <- list()
      ip_map[[ip]][[length(ip_map[[ip]]) + 1L]] <- list(hostname = i$hostname, interface = i$interface, cidr = ip_cidr)
    }
  }
  for (ip in names(ip_map)) {
    recs <- ip_map[[ip]]
    hosts <- unique(vapply(recs, function(r) r$hostname, character(1)))
    if (length(recs) > 1) {
      level <- if (length(hosts) > 1) "critical" else "warning"
      findings[[length(findings) + 1L]] <- list(
        level = level,
        category = "Duplicate IP",
        message = sprintf("%s appears %d time(s)%s", ip, length(recs), if (length(hosts) > 1) paste0(" across ", length(hosts), " nodes") else ""),
        recommendation = if (length(hosts) > 1) "Verify interface configuration before modifying either node." else "Review interface aliases/bonds on the same node.",
        node = paste(unique(hosts), collapse = ", "),
        ip = ip,
        interface = paste(vapply(recs, function(r) paste(r$hostname, r$interface, sep = ":"), character(1)), collapse = "; ")
      )
    }
  }

  mac_map <- list()
  for (i in interfaces) {
    if (nzchar(i$mac)) {
      key <- tolower(i$mac)
      if (is.null(mac_map[[key]])) mac_map[[key]] <- list()
      mac_map[[key]][[length(mac_map[[key]]) + 1L]] <- list(hostname = i$hostname, interface = i$interface)
    }
  }
  for (mac in names(mac_map)) {
    recs <- mac_map[[mac]]
    if (length(recs) > 1) {
      hosts <- unique(vapply(recs, function(r) r$hostname, character(1)))
      level <- if (length(hosts) > 1) "critical" else "info"
      category <- if (length(hosts) > 1) "Duplicate MAC" else "Shared MAC"
      msg <- if (length(hosts) > 1) {
        sprintf("MAC %s appears %d time(s) across %d nodes", mac, length(recs), length(hosts))
      } else {
        sprintf("MAC %s appears %d time(s) on %s", mac, length(recs), hosts[1])
      }
      recommendations <- if (length(hosts) > 1) "Check for duplicated hardware addresses or misconfigured bonds." else "Expected for VLANs, bonds, and bridges; no action needed."
      findings[[length(findings) + 1L]] <- list(
        level = level,
        category = category,
        message = msg,
        recommendation = recommendations,
        node = paste(hosts, collapse = ", "),
        mac = mac,
        interface = paste(vapply(recs, function(r) paste(r$hostname, r$interface, sep = ":"), character(1)), collapse = "; ")
      )
    }
  }

  for (i in interfaces) {
    if (nzchar(i$state) && !tolower(i$state) %in% c("up", "unknown")) {
      has_ip <- length(i$ipv4) > 0 || length(i$ipv6) > 0
      if (i$is_uplink) {
        level <- "critical"
        category <- "Interface Down"
        message <- sprintf("%s:%s (uplink) is %s", i$hostname, i$interface, i$state)
        recommendation <- "Verify uplink connection and switch port state."
      } else if (has_ip || tolower(i$classification) %in% c("bond / team", "bridge")) {
        level <- "warning"
        category <- "Interface Down"
        message <- sprintf("%s:%s is %s", i$hostname, i$interface, i$state)
        recommendation <- "Investigate interface configuration."
      } else {
        level <- "info"
        category <- "Unused Interface"
        message <- sprintf("%s:%s is %s and has no configured IP", i$hostname, i$interface, i$state)
        recommendation <- "No action required unless this interface should be active."
      }
      findings[[length(findings) + 1L]] <- list(
        level = level,
        category = category,
        message = message,
        recommendation = recommendation,
        node = i$hostname,
        interface = i$interface
      )
    }
  }

  for (key in names(subnets)) {
    s <- subnets[[key]]
    mtus <- vapply(s$interfaces, function(i) i$mtu, numeric(1))
    mtus <- mtus[is.finite(mtus)]
    if (length(unique(mtus)) > 1) {
      findings[[length(findings) + 1L]] <- list(
        level = "warning",
        category = "MTU Mismatch",
        message = sprintf("Subnet %s has interfaces with mixed MTUs: %s", key, paste(unique(mtus), collapse = ", ")),
        recommendation = "Confirm whether jumbo frames are intentionally enabled only on specific interfaces.",
        subnet = key
      )
    }
  }

  for (name in names(nodes)) {
    node <- nodes[[name]]
    if (is.null(node)) next
    ifaces <- cops_node_interfaces(node)
    has_uplink <- any(vapply(ifaces, function(i) i$is_uplink, logical(1)))
    has_ip <- any(vapply(ifaces, function(i) length(i$ipv4) > 0, logical(1)))
    if (has_ip && !has_uplink) {
      findings[[length(findings) + 1L]] <- list(
        level = "warning",
        category = "Missing Default Route",
        message = sprintf("%s has IP interfaces but no detected default gateway/uplink", name),
        recommendation = "Verify default route and uplink interface.",
        node = name
      )
    }
  }

  for (name in names(nodes)) {
    node <- nodes[[name]]
    if (is.null(node)) next
    if (!nzchar(cops_net_or(node$bmc_ip, ""))) {
      findings[[length(findings) + 1L]] <- list(
        level = "info",
        category = "Missing BMC",
        message = sprintf("%s has no BMC IP configured", name),
        recommendation = "Add BMC IP in inventory if the node has out-of-band management.",
        node = name
      )
    }
  }

  for (name in names(nodes)) {
    node <- nodes[[name]]
    if (is.null(node)) next
    ifaces <- cops_node_interfaces(node)
    non_lo <- Filter(function(i) i$interface != "lo", ifaces)
    subnets_reached <- unique(unlist(lapply(non_lo, function(i) {
      vapply(i$ipv4, function(c) { info <- cops_cidr_parse(c); if (is.null(info)) "" else info$cidr }, character(1))
    })))
    subnets_reached <- subnets_reached[nzchar(subnets_reached)]
    if (length(subnets_reached) > 1) {
      findings[[length(findings) + 1L]] <- list(
        level = "info",
        category = "Multi-homed Node",
        message = sprintf("%s is attached to %d subnet(s)", name, length(subnets_reached)),
        recommendation = "Review multi-homed routing and firewall rules.",
        node = name
      )
    }
  }

  findings
}

# ---------------------------------------------------------------------------
# visNetwork graph preparation
# ---------------------------------------------------------------------------

cops_network_nodes_edges <- function(model) {
  if (is.null(model) || length(model$subnets) == 0) return(NULL)

  vis_nodes <- data.frame(
    id = character(0),
    label = character(0),
    group = character(0),
    title = character(0),
    value = numeric(0),
    shape = character(0),
    stringsAsFactors = FALSE
  )
  vis_edges <- data.frame(
    from = character(0),
    to = character(0),
    label = character(0),
    title = character(0),
    color = character(0),
    arrows = character(0),
    stringsAsFactors = FALSE
  )

  vis_nodes <- rbind(vis_nodes, data.frame(
    id = "__root__",
    label = "Data Center",
    group = "root",
    title = "COPS Network",
    value = 1,
    shape = "box",
    stringsAsFactors = FALSE
  ))

  seen_nodes <- character(0)

  for (key in names(model$subnets)) {
    s <- model$subnets[[key]]
    sid <- paste0("net:", key)
    lab <- if (nzchar(s$network)) paste0(s$network, "/", s$prefix) else s$cidr
    group <- cops_network_group(s$classification)
    vis_nodes <- rbind(vis_nodes, data.frame(
      id = sid,
      label = lab,
      group = group,
      title = sprintf("%s<br>%s<br>Hosts: %d<br>Interfaces: %d", key, s$classification, s$node_count, s$interface_count),
      value = sqrt(max(1, s$interface_count)),
      shape = "dot",
      stringsAsFactors = FALSE
    ))
    vis_edges <- rbind(vis_edges, data.frame(
      from = "__root__",
      to = sid,
      label = "",
      title = "",
      color = cops_network_color(group, alpha = 0.5),
      arrows = "to",
      stringsAsFactors = FALSE
    ))

    for (i in s$interfaces) {
      nid <- paste0("node:", i$hostname)
      if (!nid %in% seen_nodes) {
        node_group <- if (i$node_type %in% c("GPU", "gpu")) "gpu" else "cpu"
        vis_nodes <- rbind(vis_nodes, data.frame(
          id = nid,
          label = i$hostname,
          group = node_group,
          title = sprintf("%s<br>%s<br>%s", i$hostname, i$cluster, i$rack),
          value = 2,
          shape = "box",
          stringsAsFactors = FALSE
        ))
        seen_nodes <- c(seen_nodes, nid)
      }
      vis_edges <- rbind(vis_edges, data.frame(
        from = sid,
        to = nid,
        label = i$interface,
        title = sprintf("%s<br>%s<br>%s", i$interface, paste(i$ipv4, collapse = "<br>"), i$mac),
        color = cops_network_color(group, alpha = 0.7),
        arrows = "",
        stringsAsFactors = FALSE
      ))
    }
  }

  list(nodes = vis_nodes, edges = vis_edges)
}

cops_network_group <- function(classification) {
  switch(tolower(classification),
         "management" = "management",
         "bmc / oob" = "bmc",
         "hpc / fabric" = "hpc",
         "production / hpc" = "hpc",
         "storage" = "storage",
         "internal / private" = "private",
         "bond / team" = "bond",
         "bridge" = "bridge",
         "vlan" = "vlan",
         "loopback" = "loopback",
         "unknown")
}

cops_network_color <- function(group, alpha = 1) {
  base <- switch(group,
                 management = "#3fb950",
                 bmc = "#a371f7",
                 hpc = "#58a6ff",
                 storage = "#f0883e",
                 private = "#9fcff0",
                 bond = "#d2a8ff",
                 bridge = "#79c0ff",
                 vlan = "#f778ba",
                 loopback = "#6c757d",
                 cpu = "#58a6ff",
                 gpu = "#f0883e",
                 root = "#ffffff",
                 "#8b949e")
  if (alpha < 1) {
    alpha_hex <- sprintf("%02X", as.integer(alpha * 255))
    paste0(base, alpha_hex)
  } else {
    base
  }
}

# ---------------------------------------------------------------------------
# Text report
# ---------------------------------------------------------------------------

cops_network_report <- function(model) {
  if (is.null(model)) return("No network data available.")
  lines <- c(
    "COPS Network Topology Report",
    paste("Generated:", model$generated_at),
    paste("Node coverage:", sprintf("%d / %d (%.1f%%)", model$coverage$discovered, model$coverage$total, model$coverage$percent)),
    paste("Subnets discovered:", model$subnet_count),
    paste("Interfaces discovered:", model$total_interfaces),
    paste("IPv4 addresses:", model$ipv4_count),
    "",
    "Discovered Subnets",
    paste(rep("-", 40), collapse = "")
  )
  for (s in model$subnets) {
    lines <- c(lines, sprintf("%s  %s  nodes:%d  ifaces:%d", s$cidr, s$classification, s$node_count, s$interface_count))
  }
  if (length(model$findings) > 0) {
    lines <- c(lines, "", "Findings", paste(rep("-", 40), collapse = ""))
    for (f in model$findings) {
      lines <- c(lines, sprintf("[%s] %s", toupper(f$level), f$message))
      if (nzchar(cops_net_or(f$recommendation, ""))) lines <- c(lines, sprintf("  Recommendation: %s", f$recommendation))
    }
  }
  paste(lines, collapse = "\n")
}
