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
  v <- x[1]
  if (is.character(v) && !is.na(v) && nzchar(v) &&
      !grepl("^\\s|\\s$", v, perl = TRUE)) {
    return(v)
  }
  v <- trimws(as.character(v))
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

# ---------------------------------------------------------------------------
# CIDR parse / containment memoization cache
# ---------------------------------------------------------------------------

COPS_CIDR_CACHE <- new.env(parent = emptyenv())
COPS_CIDR_CACHE$.__parse_count <- 0L
COPS_CIDR_CACHE$.__contains_count <- 0L
COPS_CIDR_PARSE_MAX <- 5000L
COPS_CIDR_CONTAINS_MAX <- 25000L

#' Reset the CIDR cache. Called at the start of every network model build
#' so memory stays bounded and stale data is never reused between snapshots.
cops_cidr_cache_reset <- function() {
  rm(list = ls(COPS_CIDR_CACHE, all.names = TRUE), envir = COPS_CIDR_CACHE)
  COPS_CIDR_CACHE$.__parse_count <- 0L
  COPS_CIDR_CACHE$.__contains_count <- 0L
  invisible(NULL)
}

cops_cidr_cache_prune <- function(what) {
  all_keys <- ls(COPS_CIDR_CACHE, all.names = TRUE)
  meta <- all_keys[substr(all_keys, 1, 3) == "__.__"]
  data <- setdiff(all_keys, meta)
  if (length(data) == 0) return(invisible(NULL))
  # Remove oldest 20% of data keys deterministically.
  drop_n <- max(1L, as.integer(length(data) * 0.2))
  rm(list = head(data, drop_n), envir = COPS_CIDR_CACHE)
  invisible(NULL)
}

cops_cidr_cache_contains_key <- function(cidr, ip) {
  paste0(cidr, "\n", ip)
}

cops_cidr_parse <- function(cidr) {
  if (!is.character(cidr) || length(cidr) == 0 || !nzchar(cidr)) return(NULL)
  if (!grepl("/", cidr, fixed = TRUE)) return(NULL)

  if (exists(cidr, envir = COPS_CIDR_CACHE, inherits = FALSE)) {
    cached <- COPS_CIDR_CACHE[[cidr]]
    if (is.list(cached) && !is.null(cached$cidr)) return(cached)
    if (identical(cached, NA)) return(NULL)
  }

  if (COPS_CIDR_CACHE$.__parse_count > COPS_CIDR_PARSE_MAX) {
    cops_cidr_cache_prune("parse")
    COPS_CIDR_CACHE$.__parse_count <- as.integer(length(ls(COPS_CIDR_CACHE, all.names = TRUE)))
  }

  out <- NULL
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
  }

  if (is.null(out)) {
    m <- regmatches(cidr, regexec("^([0-9.]+)/(\\d+)$", cidr))[[1]]
    if (length(m) == 3) {
      prefix <- suppressWarnings(as.integer(m[3]))
      s <- cops_ipv4_subnet(m[2], prefix)
      if (!is.null(s)) {
        out <- list(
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
    }
  }

  if (is.null(out)) {
    COPS_CIDR_CACHE[[cidr]] <- NA
  } else {
    COPS_CIDR_CACHE[[cidr]] <- out
    COPS_CIDR_CACHE$.__parse_count <- COPS_CIDR_CACHE$.__parse_count + 1L
  }
  out
}

cops_cidr_contains <- function(cidr, ip) {
  if (!is.character(cidr) || length(cidr) == 0 || !nzchar(cidr) ||
      !is.character(ip) || length(ip) == 0 || !nzchar(ip)) return(FALSE)

  key <- cops_cidr_cache_contains_key(cidr, ip)
  if (exists(key, envir = COPS_CIDR_CACHE, inherits = FALSE)) {
    cached <- COPS_CIDR_CACHE[[key]]
    if (!is.null(cached) && is.logical(cached) && !is.na(cached)) return(cached)
  }

  if (COPS_CIDR_CACHE$.__contains_count > COPS_CIDR_CONTAINS_MAX) {
    cops_cidr_cache_prune("contains")
    COPS_CIDR_CACHE$.__contains_count <- as.integer(length(ls(COPS_CIDR_CACHE, all.names = TRUE)))
  }

  res <- FALSE
  if (cops_ipaddress_available()) {
    res <- tryCatch(suppressWarnings({
      net <- ipaddress::ip_network(cidr, strict = FALSE)
      addr <- ipaddress::ip_address(ip)
      as.logical(ipaddress::is_within(addr, net))
    }), error = function(e) FALSE)
  } else {
    m <- regmatches(cidr, regexec("^([0-9.]+)/(\\d+)$", cidr))[[1]]
    if (length(m) == 3) {
      s <- cops_ipv4_subnet(ip, as.integer(m[3]))
      if (!is.null(s)) res <- identical(s$network, m[2])
    }
  }

  res <- isTRUE(res)
  COPS_CIDR_CACHE[[key]] <- res
  COPS_CIDR_CACHE$.__contains_count <- COPS_CIDR_CACHE$.__contains_count + 1L
  res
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
  if (nzchar(bmc_ip) && any(vapply(ipv4, function(c) cops_cidr_contains(c, bmc_ip), logical(1)))) return("BMC / OOB")
  if (grepl("(ipmi|idrac|ilo|imm|bmc|oob|mgmt|management|em[0-9])", nm, perl = TRUE)) return("Management")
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
  node_profile <- cops_net_or(node$profile %||% node$type, "")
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

    # Link-evidence provenance: an interface carrying LLDP neighbors was
    # verified against the peer (switch chassis/port); everything else is
    # the node's own interface table — still collected evidence, but not
    # peer-confirmed.  No link is ever inferred from name/IP proximity.
    lldp <- if (is.list(nic$lldp)) nic$lldp else list()
    lldp_summary <- ""
    if (length(lldp) > 0L) {
      parts <- vapply(lldp, function(peer) {
        if (!is.list(peer)) return("")
        sys  <- cops_net_or(peer$remote_system, "")
        port <- cops_net_or(peer$port_id, cops_net_or(peer$chassis_id, ""))
        lab <- trimws(paste(sys, port))
        if (nzchar(lab)) lab else ""
      }, character(1))
      parts <- unique(parts[nzchar(parts)])
      if (length(parts) > 0L) lldp_summary <- paste(parts, collapse = "; ")
    }

    out[[length(out) + 1L]] <- list(
      hostname = hostname,
      cluster = cluster,
      rack = rack,
      node_profile = node_profile,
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
      evidence = if (length(lldp) > 0L) "lldp" else "self",
      lldp_peers = length(lldp),
      lldp = lldp_summary,
      raw = nic
    )
  }
  out
}

# ---------------------------------------------------------------------------
# Index helpers
# ---------------------------------------------------------------------------

#' Build fast lookup indexes over the flattened interface list.
cops_network_build_indexes <- function(interfaces, subnets) {
  indexes <- list(
    host_to_ifaces = list(),
    iface_to_subnets = list(),
    hostiface_to_subnets = list(),
    ip_to_ifaces = list(),
    ip_to_subnets = list(),
    cidr_cache = list(),
    host_to_subnets = list(),
    ip_to_first_subnet = list(),
    hostiface_to_first_subnet = list()
  )

  for (idx in seq_along(interfaces)) {
    i <- interfaces[[idx]]
    host <- i$hostname

    if (nzchar(host)) {
      indexes$host_to_ifaces[[host]] <- c(indexes$host_to_ifaces[[host]], idx)
    }

    cidr_list <- character(0)
    host_ipv4_subnets <- character(0)
    for (cidr in i$ipv4) {
      if (!nzchar(cidr) || !grepl("/", cidr, fixed = TRUE)) next
      info <- cops_cidr_parse(cidr)
      if (is.null(info)) next
      cidr_key <- info$cidr
      cidr_list <- c(cidr_list, cidr_key)
      host_ipv4_subnets <- c(host_ipv4_subnets, cidr_key)
      indexes$cidr_cache[[cidr_key]] <- info
      ip <- sub("/.*", "", cidr)
      if (nzchar(ip)) {
        indexes$ip_to_ifaces[[ip]] <- c(indexes$ip_to_ifaces[[ip]], idx)
        indexes$ip_to_subnets[[ip]] <- c(indexes$ip_to_subnets[[ip]], cidr_key)
      }
    }

    for (cidr in i$ipv6) {
      if (!nzchar(cidr) || !grepl("/", cidr, fixed = TRUE)) next
      cidr_key <- cidr
      cidr_list <- c(cidr_list, cidr_key)
      ip <- sub("/.*", "", cidr)
      if (nzchar(ip)) {
        indexes$ip_to_ifaces[[ip]] <- c(indexes$ip_to_ifaces[[ip]], idx)
        indexes$ip_to_subnets[[ip]] <- c(indexes$ip_to_subnets[[ip]], cidr_key)
      }
    }

    indexes$iface_to_subnets[[as.character(idx)]] <- cidr_list
    hif_key <- paste0(i$hostname, ":", i$interface)
    indexes$hostiface_to_subnets[[hif_key]] <- cidr_list
    if (nzchar(host)) {
      indexes$host_to_subnets[[host]] <- c(indexes$host_to_subnets[[host]], host_ipv4_subnets)
    }
  }

  # Preserve all_subnets order for first-match mappings used by the findings map.
  for (key in names(subnets)) {
    s <- subnets[[key]]
    for (iface in s$interfaces) {
      hif_key <- paste0(iface$hostname, ":", iface$interface)
      if (is.null(indexes$hostiface_to_first_subnet[[hif_key]])) {
        indexes$hostiface_to_first_subnet[[hif_key]] <- key
      }
      for (cidr in iface$ipv4) {
        ip <- sub("/.*", "", cidr)
        if (nzchar(ip) && is.null(indexes$ip_to_first_subnet[[ip]])) {
          indexes$ip_to_first_subnet[[ip]] <- key
        }
      }
    }
  }

  for (h in names(indexes$host_to_subnets)) {
    vals <- indexes$host_to_subnets[[h]]
    indexes$host_to_subnets[[h]] <- unique(vals)
  }
  for (ip in names(indexes$ip_to_subnets)) {
    vals <- indexes$ip_to_subnets[[ip]]
    indexes$ip_to_subnets[[ip]] <- unique(vals)
  }

  indexes
}

#' Precompute findings counts keyed by CIDR, host, and interface.
cops_network_findings_index <- function(findings, indexes) {
  empty <- function() list(critical = 0L, warning = 0L, info = 0L, items = list())

  by_subnet <- list()
  by_host <- list()
  by_iface <- list()

  for (f in findings) {
    if (is.null(f) || !is.list(f)) next
    level <- tolower(cops_net_or(f$level, "info"))
    if (!level %in% c("critical", "warning", "info")) level <- "info"

    # host / interface may contain multiple values for aggregated findings
    hosts <- if (nzchar(cops_net_or(f$node, ""))) {
      unique(unlist(strsplit(f$node, "[,;]", perl = TRUE)))
    } else character(0)
    hosts <- trimws(hosts)
    hosts <- hosts[nzchar(hosts)]

    ifaces <- if (nzchar(cops_net_or(f$interface, ""))) {
      unlist(strsplit(f$interface, ";", fixed = TRUE))
    } else character(0)
    ifaces <- trimws(ifaces)

    # update by_host
    for (h in hosts) {
      if (is.null(by_host[[h]])) by_host[[h]] <- empty()
      by_host[[h]][[level]] <- by_host[[h]][[level]] + 1L
      n <- length(by_host[[h]]$items)
      if (n < 10) by_host[[h]]$items[[n + 1L]] <- f
    }

    # update by_iface
    if (length(hosts) == 1 && length(ifaces) == 1) {
      hif_key <- paste0(hosts[1], ":", ifaces[1])
      if (is.null(by_iface[[hif_key]])) by_iface[[hif_key]] <- empty()
      by_iface[[hif_key]][[level]] <- by_iface[[hif_key]][[level]] + 1L
      n <- length(by_iface[[hif_key]]$items)
      if (n < 10) by_iface[[hif_key]]$items[[n + 1L]] <- f
    }

    # determine CIDR for by_subnet
    cidr <- NULL
    if (nzchar(cops_net_or(f$subnet, ""))) {
      cidr <- f$subnet
    } else if (nzchar(cops_net_or(f$ip, ""))) {
      cidr <- indexes$ip_to_first_subnet[[f$ip]]
    }
    if (is.null(cidr) && length(hosts) == 1 && length(ifaces) == 1) {
      cidr <- indexes$hostiface_to_first_subnet[[paste0(hosts[1], ":", ifaces[1])]]
    }

    if (!is.null(cidr)) {
      if (is.null(by_subnet[[cidr]])) by_subnet[[cidr]] <- empty()
      by_subnet[[cidr]][[level]] <- by_subnet[[cidr]][[level]] + 1L
      n <- length(by_subnet[[cidr]]$items)
      if (n < 10) by_subnet[[cidr]]$items[[n + 1L]] <- f
    }
  }

  list(by_subnet = by_subnet, by_host = by_host, by_iface = by_iface)
}

# ---------------------------------------------------------------------------
# Build the network model from the COPS data snapshot.
# ---------------------------------------------------------------------------

# Per-NIC keys that are pure telemetry, never structure: LLDP `age` rolls on
# every collection pass and byte/packet counters (if ever surfaced per NIC)
# change constantly.  Hashing them would churn the structural fingerprint and
# defeat the topology/flow caches without any real topology change.
COPS_NET_VOLATILE_NIC_KEYS <- c("age", "stats", "ethtool_stats",
  "rx_bytes", "tx_bytes", "rx_packets", "tx_packets",
  "rx_errors", "tx_errors", "rx_dropped", "tx_dropped")

cops_net_fingerprint_nic <- function(nic) {
  if (!is.list(nic)) return(nic)
  for (k in intersect(names(nic), COPS_NET_VOLATILE_NIC_KEYS))
    nic[[k]] <- NULL
  if (is.list(nic$lldp) && length(nic$lldp) > 0L) {
    peers <- lapply(nic$lldp, function(peer) {
      if (!is.list(peer)) return(peer)
      for (k in intersect(names(peer), COPS_NET_VOLATILE_NIC_KEYS))
        peer[[k]] <- NULL
      peer
    })
    ord <- order(vapply(peers, function(p) paste(
      cops_net_or(p$local_if), cops_net_or(p$remote_system),
      cops_net_or(p$port_id)), character(1)))
    nic$lldp <- peers[ord]
  }
  nic
}

cops_network_snapshot_id <- function(data, include_layout = TRUE) {
  if (is.null(data) || !is.list(data$nodes) || length(data$nodes) == 0L) return("network-empty")
  node_names <- sort(names(data$nodes))
  projected <- lapply(node_names, function(name) {
    node <- data$nodes[[name]]
    inventory <- if (is.list(node$inventory)) node$inventory else list()
    nics <- if (is.list(inventory$nics)) inventory$nics else list()
    nics <- lapply(nics, function(nic) {
      for (field in c("ipv4", "ipv6", "bond_slaves")) {
        if (!is.null(nic[[field]])) nic[[field]] <- sort(as.character(nic[[field]]))
      }
      cops_net_fingerprint_nic(nic)
    })
    if (length(nics) > 1L) {
      nic_names <- vapply(nics, function(nic) cops_net_or(nic$name, ""), character(1))
      nics <- nics[order(nic_names)]
    }
    list(
      key = name,
      hostname = node$hostname,
      cluster = node$cluster,
      rack = if (isTRUE(include_layout)) node$rack else NULL,
      # Hardware type is part of the flow hierarchy even when rack placement
      # and reachability are intentionally excluded from its fingerprint.
      profile = cops_net_or(node$profile %||% node$type, ""),
      bmc_ip = node$bmc_ip,
      ssh_status = if (isTRUE(include_layout)) node$ssh_status else NULL,
      nics = nics
    )
  })
  digest::digest(projected, algo = "xxhash64")
}

cops_network_flow_snapshot_id <- function(data) {
  cops_network_snapshot_id(data, include_layout = FALSE)
}

cops_network_build <- function(data) {
  if (is.null(data) || !is.list(data$nodes) || length(data$nodes) == 0) return(NULL)

  cops_cidr_cache_reset()

  nodes <- data$nodes
  node_names <- names(nodes)

  all_subnets <- list()
  all_bmc <- list()
  all_routes <- list()

  # Build per-node interfaces, BMC IP, and reachability in one pass.  Calling
  # cops_node_interfaces() per node once and then flattening the result with
  # unlist avoids the repeated O(n) list reallocation of one-at-a-time
  # [[length(...) + 1L]] appends in the inner loop.
  node_data <- lapply(node_names, function(name) {
    node <- nodes[[name]]
    if (is.null(node)) {
      return(list(reachable = FALSE, bmc_ip = "", ifaces = list(),
                  hostname = "", ssh_status = "", evidence_state = "",
                  collected_at = ""))
    }
    ifaces <- cops_node_interfaces(node)
    list(
      reachable = identical(cops_net_or(node$ssh_status, ""), "reachable"),
      bmc_ip = if (length(ifaces) > 0) ifaces[[1]]$bmc_ip else cops_net_or(node$bmc_ip, ""),
      ifaces = ifaces,
      hostname = cops_net_or(node$hostname, ""),
      ssh_status = cops_net_or(node$ssh_status, ""),
      evidence_state = cops_net_or(node$sources$ssh$state %||% node$ssh$state, ""),
      collected_at = cops_net_or(node$ssh$collected_at %||% node$collected_at, "")
    )
  })
  names(node_data) <- node_names

  # Per-host collection-evidence freshness, keyed by node name and (when it
  # differs) the node's own hostname — interface records key on hostname.
  # "stale" means the latest snapshot carries no fresh agent evidence for
  # the host; it is an honest "missing evidence" marker, never an inferred
  # link state.
  host_evidence <- list()
  for (name in node_names) {
    nd <- node_data[[name]]
    ev <- list(
      stale = !identical(nd$ssh_status, "reachable"),
      state = nd$evidence_state,
      collected_at = nd$collected_at)
    host_evidence[[name]] <- ev
    if (nzchar(nd$hostname) && !identical(nd$hostname, name))
      host_evidence[[nd$hostname]] <- ev
  }

  all_interfaces <- unlist(lapply(node_data, `[[`, "ifaces"), recursive = FALSE, use.names = FALSE)
  reachable <- sum(vapply(node_data, `[[`, logical(1), "reachable"))

  member_keys <- list()
  member_idx <- list()
  n_member <- 0L

  for (i in seq_along(all_interfaces)) {
    iface <- all_interfaces[[i]]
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
      n_member <- n_member + 1L
      member_keys[[n_member]] <- key
      member_idx[[n_member]] <- i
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
      n_member <- n_member + 1L
      member_keys[[n_member]] <- key
      member_idx[[n_member]] <- i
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

  # Assign subnet memberships in one grouped pass — avoids O(n^2) list
  # reallocation from one-at-a-time [[length + 1L]] appends per interface.
  if (n_member > 0L) {
    membership <- split(unlist(member_idx), unlist(member_keys))
    for (key in names(membership)) {
      all_subnets[[key]]$interfaces <- all_interfaces[membership[[key]]]
    }
  }

  for (name in node_names) {
    node_bmc_ip <- node_data[[name]]$bmc_ip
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

  indexes <- cops_network_build_indexes(all_interfaces, all_subnets)

  findings <- cops_network_findings(nodes, all_interfaces, all_subnets, indexes)

  findings_index <- cops_network_findings_index(findings, indexes)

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
    ),
    host_to_ifaces = indexes$host_to_ifaces,
    iface_to_subnets = indexes$iface_to_subnets,
    hostiface_to_subnets = indexes$hostiface_to_subnets,
    ip_to_ifaces = indexes$ip_to_ifaces,
    ip_to_subnets = indexes$ip_to_subnets,
    cidr_cache = indexes$cidr_cache,
    findings_by_subnet = findings_index$by_subnet,
    findings_by_host = findings_index$by_host,
    findings_by_iface = findings_index$by_iface,
    host_evidence = host_evidence
  )
  model$tree_index <- cops_network_tree_index(model)
  model
}

cops_interfaces_to_df <- function(ifaces) {
  if (length(ifaces) == 0) return(data.frame())
  n <- length(ifaces)

  speed_label <- vapply(ifaces, function(i) {
    if (!is.null(i$speed) && length(i$speed) == 1 && is.finite(i$speed)) paste0(i$speed, " Mb/s") else "Unknown"
  }, character(1))
  mtu <- vapply(ifaces, function(i) {
    if (!is.null(i$mtu) && length(i$mtu) == 1 && is.finite(i$mtu)) as.integer(i$mtu) else NA_integer_
  }, integer(1))
  vlan <- vapply(ifaces, function(i) {
    if (!is.null(i$vlan) && length(i$vlan) == 1 && is.finite(i$vlan)) as.integer(i$vlan) else NA_integer_
  }, integer(1))
  first_ipv4 <- vapply(ifaces, function(i) if (length(i$ipv4) > 0) as.character(i$ipv4[1]) else "", character(1))

  prefix <- vapply(first_ipv4, function(c) {
    if (!nzchar(c)) return("")
    m <- regmatches(c, regexec("/(\\d+)$", c))[[1]]
    if (length(m) >= 2) m[2] else ""
  }, character(1))

  subnet <- vapply(first_ipv4, function(c) {
    if (!nzchar(c)) return("")
    info <- cops_cidr_parse(c)
    if (!is.null(info)) info$network else ""
  }, character(1))

  bond_str <- vapply(ifaces, function(i) {
    if (nzchar(i$bond)) {
      slaves <- if (length(i$bond_slaves) > 0) paste0("(", paste(i$bond_slaves, collapse = ","), ")") else ""
      paste(c(i$bond, slaves), collapse = " ")
    } else ""
  }, character(1))

  data.frame(
    Hostname = vapply(ifaces, function(i) i$hostname, character(1)),
    Cluster = vapply(ifaces, function(i) i$cluster, character(1)),
    Rack = vapply(ifaces, function(i) i$rack, character(1)),
    Interface = vapply(ifaces, function(i) i$interface, character(1)),
    Type = vapply(ifaces, function(i) i$classification, character(1)),
    State = vapply(ifaces, function(i) i$state, character(1)),
    Speed = speed_label,
    MTU = mtu,
    MAC = vapply(ifaces, function(i) i$mac, character(1)),
    IPv4 = vapply(ifaces, function(i) paste(i$ipv4, collapse = ", "), character(1)),
    Prefix = prefix,
    Subnet = subnet,
    IPv6 = vapply(ifaces, function(i) paste(i$ipv6, collapse = ", "), character(1)),
    VLAN = vlan,
    Bond = bond_str,
    Bridge = vapply(ifaces, function(i) i$bridge, character(1)),
    Driver = vapply(ifaces, function(i) i$driver, character(1)),
    Gateway = vapply(ifaces, function(i) i$gateway, character(1)),
    Uplink = vapply(ifaces, function(i) isTRUE(i$is_uplink), logical(1)),
    stringsAsFactors = FALSE,
    check.names = FALSE
  )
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

cops_network_findings <- function(nodes, interfaces, subnets, indexes = NULL) {
  findings <- list()

  host_to_ifaces <- if (!is.null(indexes) && !is.null(indexes$host_to_ifaces)) indexes$host_to_ifaces else list()
  host_to_subnets <- if (!is.null(indexes) && !is.null(indexes$host_to_subnets)) indexes$host_to_subnets else list()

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
        category = "Interface Down"
        message <- sprintf("%s:%s is %s", i$hostname, i$interface, i$state)
        recommendation <- "Investigate interface configuration."
      } else {
        level <- "info"
        category = "Unused Interface"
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
    idxs <- host_to_ifaces[[name]]
    if (is.null(idxs) || length(idxs) == 0) next
    ifaces <- interfaces[idxs]
    ifaces <- ifaces[!vapply(ifaces, is.null, logical(1))]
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
    subnets_reached <- if (!is.null(host_to_subnets[[name]])) as.character(host_to_subnets[[name]]) else {
      # Fallback: compute from the interface list without re-running
      # cops_node_interfaces() for every node.
      idxs <- host_to_ifaces[[name]]
      if (is.null(idxs) || length(idxs) == 0) character(0) else {
        ifaces <- interfaces[idxs]
        ifaces <- ifaces[!vapply(ifaces, is.null, logical(1))]
        cids <- unique(unlist(lapply(ifaces, function(i) {
          vapply(i$ipv4, function(c) { info <- cops_cidr_parse(c); if (is.null(info)) "" else info$cidr }, character(1))
        })))
        cids <- cids[nzchar(cids)]
        cids
      }
    }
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

  node_rows <- list(data.frame(
    id = "__root__",
    label = "Data Center",
    group = "root",
    title = "COPS Network",
    value = 1,
    shape = "box",
    stringsAsFactors = FALSE
  ))
  edge_rows <- list()
  seen_nodes <- new.env(parent = emptyenv())

  for (key in names(model$subnets)) {
    s <- model$subnets[[key]]
    sid <- paste0("net:", key)
    lab <- if (nzchar(s$network)) paste0(s$network, "/", s$prefix) else s$cidr
    group <- cops_network_group(s$classification)
    node_rows[[length(node_rows) + 1L]] <- data.frame(
      id = sid,
      label = lab,
      group = group,
      title = sprintf("%s<br>%s<br>Hosts: %d<br>Interfaces: %d", key, s$classification, s$node_count, s$interface_count),
      value = sqrt(max(1, s$interface_count)),
      shape = "dot",
      stringsAsFactors = FALSE
    )
    edge_rows[[length(edge_rows) + 1L]] <- data.frame(
      from = "__root__",
      to = sid,
      label = "",
      title = "",
      color = cops_network_color(group, alpha = 0.5),
      arrows = "to",
      stringsAsFactors = FALSE
    )

    for (i in s$interfaces) {
      nid <- paste0("node:", i$hostname)
      if (is.null(seen_nodes[[nid]])) {
        seen_nodes[[nid]] <- TRUE
        node_group <- if (i$node_profile %in% c("GPU", "gpu")) "gpu" else "cpu"
        node_rows[[length(node_rows) + 1L]] <- data.frame(
          id = nid,
          label = i$hostname,
          group = node_group,
          title = sprintf("%s<br>%s<br>%s", i$hostname, i$cluster, i$rack),
          value = 2,
          shape = "box",
          stringsAsFactors = FALSE
        )
      }
      edge_rows[[length(edge_rows) + 1L]] <- data.frame(
        from = sid,
        to = nid,
        label = i$interface,
        title = sprintf("%s<br>%s<br>%s", i$interface, paste(i$ipv4, collapse = "<br>"), i$mac),
        color = cops_network_color(group, alpha = 0.7),
        arrows = "",
        stringsAsFactors = FALSE
      )
    }
  }

  vis_nodes <- if (length(node_rows) > 0) do.call(rbind, node_rows) else data.frame()
  vis_edges <- if (length(edge_rows) > 0) do.call(rbind, edge_rows) else data.frame()
  rownames(vis_nodes) <- NULL
  rownames(vis_edges) <- NULL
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
