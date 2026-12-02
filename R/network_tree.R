# =============================================================================
# network_tree.R — progressively expandable network topology tree
#
# Stable IDs, server-side tree index, search, and detail helpers for the
# COPS Network Topology tab.  The tree is rendered lazily by the client: the
# server returns one level of children at a time via custom Shiny messages.
# =============================================================================

# ---------------------------------------------------------------------------
# Tree ID encoding / decoding helpers
# ---------------------------------------------------------------------------

cops_tree_url_encode <- function(x) {
  x <- as.character(x)
  x <- vapply(x, function(v) if (nzchar(v)) v else "_none_", character(1))
  URLencode(x, reserved = TRUE)
}

cops_tree_url_decode <- function(x) {
  if (identical(x, "_none_")) "" else URLdecode(x)
}

# Fallback null-coalescing operator.  Redefining it is harmless.
`%||%` <- function(a, b) if (is.null(a)) b else a

# Return the "network-class" group for a subnet / interface classification.
# Mirrors cops_network_group() but returns a URL-safe, lower-case token.
cops_tree_group <- function(classification) {
  g <- cops_network_group(classification)
  if (is.null(g) || !nzchar(g)) g <- "unknown"
  tolower(g)
}

# Zone label and colour map.  Kept in sync with cops_network_color().
cops_tree_zone_label <- function(zone) {
  switch(zone,
    management = "Management",
    bmc        = "BMC / OOB",
    hpc        = "HPC / Compute",
    storage    = "Storage",
    private    = "Internal / Private",
    bond       = "Bond / Team",
    bridge     = "Bridge",
    vlan       = "VLAN",
    loopback   = "Loopback",
    unknown    = "Unknown",
    tools::toTitleCase(zone))
}

cops_tree_zone_color <- function(zone) {
  cops_network_color(zone, alpha = 1)
}

# Convert an arbitrary IPv4/IPv6 CIDR string into the normalised CIDR key that
# is used in model$subnets and model$cidr_cache.
cops_tree_cidr_key <- function(cidr) {
  if (!is.character(cidr) || length(cidr) == 0 || !nzchar(cidr)) return(NA_character_)
  if (grepl(":", cidr, fixed = TRUE)) {
    return(cidr)
  }
  info <- cops_cidr_parse(cidr)
  if (is.null(info) || is.null(info$cidr)) return(NA_character_)
  info$cidr
}

# ---------------------------------------------------------------------------
# Build one row per (zone, cluster, subnet, host, interface, ip) path.
# ---------------------------------------------------------------------------

cops_tree_match_ip_raws <- function(iface, cidr_key) {
  out <- character(0)
  # IPv4: compare the normalised CIDR key.
  for (c in iface$ipv4) {
    if (!nzchar(c)) next
    if (identical(cops_tree_cidr_key(c), cidr_key)) out <- c(out, c)
  }
  # IPv6: raw CIDR is the key.
  for (c in iface$ipv6) {
    if (!nzchar(c)) next
    if (identical(c, cidr_key)) out <- c(out, c)
  }
  if (length(out) == 0) out <- cidr_key
  out
}

cops_network_tree_rows <- function(model) {
  if (is.null(model) || length(model$interfaces) == 0) return(NULL)

  rows <- list()
  n <- 0L

  for (idx in seq_along(model$interfaces)) {
    iface <- model$interfaces[[idx]]
    if (is.null(iface)) next
    host <- cops_net_or(iface$hostname, "")
    if (!nzchar(host)) next
    cluster <- cops_net_or(iface$cluster, "")
    if (!nzchar(cluster)) cluster <- "_none_"
    ifname <- cops_net_or(iface$interface, "")
    if (!nzchar(ifname)) next

    hif_key <- paste0(host, ":", ifname)
    cidr_keys <- model$hostiface_to_subnets[[hif_key]]
    if (is.null(cidr_keys) || length(cidr_keys) == 0) next

    # Each interface can have multiple addresses per subnet (IPv4 aliases).
    for (cidr_key in unique(cidr_keys)) {
      if (!nzchar(cidr_key)) next
      subnet <- model$subnets[[cidr_key]]
      if (is.null(subnet)) next

      zone <- cops_tree_group(subnet$classification)
      ip_raws <- cops_tree_match_ip_raws(iface, cidr_key)
      if (length(ip_raws) == 0) ip_raws <- cidr_key

      for (ip_raw in ip_raws) {
        if (!nzchar(ip_raw)) next
        n <- n + 1L
        rows[[n]] <- c(zone, cluster, cidr_key, host, ifname, ip_raw)
      }
    }
  }

  if (n == 0L) return(NULL)
  m <- matrix(unlist(rows, use.names = FALSE), ncol = 6L, byrow = TRUE)
  data.frame(
    zone = m[, 1L],
    cluster = m[, 2L],
    cidr = m[, 3L],
    host = m[, 4L],
    iface = m[, 5L],
    ip_raw = m[, 6L],
    stringsAsFactors = FALSE,
    check.names = FALSE
  )
}

# ---------------------------------------------------------------------------
# Helpers to compute per-node metadata
# ---------------------------------------------------------------------------

cops_tree_findings_total <- function(findings_map, keys) {
  out <- list(critical = 0L, warning = 0L, info = 0L)
  if (length(keys) == 0) return(out)
  for (k in keys) {
    f <- findings_map[[k]]
    if (is.null(f)) next
    for (lvl in names(out)) {
      v <- f[[lvl]]
      if (!is.null(v)) out[[lvl]] <- out[[lvl]] + as.integer(v)
    }
  }
  out
}

cops_tree_findings_badge <- function(f) {
  if (is.null(f)) return(list(critical = 0L, warning = 0L, info = 0L))
  list(
    critical = as.integer(if (is.null(f$critical)) 0L else f$critical),
    warning  = as.integer(if (is.null(f$warning)) 0L else f$warning),
    info     = as.integer(if (is.null(f$info)) 0L else f$info)
  )
}

# ---------------------------------------------------------------------------
# Construct the flat tree index: children, node metadata, and search tokens.
# ---------------------------------------------------------------------------

cops_network_tree_index <- function(model) {
  if (is.null(model)) return(NULL)

  rows <- cops_network_tree_rows(model)
  if (is.null(rows) || nrow(rows) == 0) return(NULL)

  # Build deterministic IDs for every level.
  rows$zone_id    <- paste0("zone/", rows$zone)
  rows$cluster_id <- paste0(rows$zone_id, "/cluster/", cops_tree_url_encode(rows$cluster))
  rows$subnet_id  <- paste0(rows$cluster_id, "/subnet/", cops_tree_url_encode(rows$cidr))
  rows$host_id    <- paste0(rows$subnet_id, "/host/", cops_tree_url_encode(rows$host))
  rows$iface_id   <- paste0(rows$host_id, "/iface/", cops_tree_url_encode(rows$iface))
  rows$ip_id      <- paste0(rows$iface_id, "/ip/", cops_tree_url_encode(rows$ip_raw))

  # ---- parent -> child id map ---------------------------------------------
  add_children <- function(children, rows, parent_col, child_col) {
    pairs <- rows[, c(parent_col, child_col)]
    pairs <- pairs[!duplicated(pairs), , drop = FALSE]
    if (nrow(pairs) == 0) return(children)
    by_parent <- split(pairs[[child_col]], pairs[[parent_col]])
    for (nm in names(by_parent)) {
      vals <- unique(by_parent[[nm]])
      # keep a stable order (alphabetical)
      children[[nm]] <- sort(vals)
    }
    children
  }

  children <- list()
  children <- add_children(children, rows, "zone_id",    "cluster_id")
  children <- add_children(children, rows, "cluster_id", "subnet_id")
  children <- add_children(children, rows, "subnet_id",  "host_id")
  children <- add_children(children, rows, "host_id",    "iface_id")
  children <- add_children(children, rows, "iface_id",   "ip_id")

  # ---- node metadata -------------------------------------------------------
  nodes <- list()

  # Row-index groups per level: each id maps to its row positions once, so the
  # per-level loops below read columns directly instead of rescanning rows.
  grp_zone    <- split(seq_len(nrow(rows)), rows$zone_id)
  grp_cluster <- split(seq_len(nrow(rows)), rows$cluster_id)
  grp_host    <- split(seq_len(nrow(rows)), rows$host_id)
  grp_iface   <- split(seq_len(nrow(rows)), rows$iface_id)

  # zone nodes
  zone_u <- unique(rows[, c("zone", "zone_id"), drop = FALSE])
  for (i in seq_len(nrow(zone_u))) {
    z     <- zone_u$zone[i]
    zid   <- zone_u$zone_id[i]
    ridx  <- grp_zone[[zid]]
    cidrs <- unique(rows$cidr[ridx])
    n_cluster <- length(unique(rows$cluster[ridx]))
    find  <- cops_tree_findings_total(model$findings_by_subnet, cidrs)
    nodes[[zid]] <- list(
      id          = zid,
      type        = "zone",
      label       = cops_tree_zone_label(z),
      group       = z,
      color       = cops_tree_zone_color(z),
      count       = n_cluster,
      n_cluster   = n_cluster,
      n_subnet    = length(cidrs),
      n_host      = length(unique(rows$host[ridx])),
      n_iface     = length(unique(rows$iface[ridx])),
      n_ip        = length(unique(rows$ip_raw[ridx])),
      findings    = cops_tree_findings_badge(find)
    )
  }

  # cluster nodes
  cl_u <- unique(rows[, c("zone", "zone_id", "cluster", "cluster_id"), drop = FALSE])
  for (i in seq_len(nrow(cl_u))) {
    cid   <- cl_u$cluster_id[i]
    ridx  <- grp_cluster[[cid]]
    cidrs <- unique(rows$cidr[ridx])
    find  <- cops_tree_findings_total(model$findings_by_subnet, cidrs)
    cl    <- cl_u$cluster[i]
    nodes[[cid]] <- list(
      id          = cid,
      type        = "cluster",
      label       = if (identical(cl, "_none_")) "(no cluster)" else cl,
      cluster     = if (identical(cl, "_none_")) "" else cl,
      group       = cl_u$zone[i],
      color       = cops_tree_zone_color(cl_u$zone[i]),
      count       = length(cidrs),
      n_subnet    = length(cidrs),
      n_host      = length(unique(rows$host[ridx])),
      n_iface     = length(unique(rows$iface[ridx])),
      n_ip        = length(unique(rows$ip_raw[ridx])),
      findings    = cops_tree_findings_badge(find)
    )
  }

  # subnet nodes
  sn_u <- unique(rows[, c("zone_id", "cluster_id", "cidr", "subnet_id"), drop = FALSE])
  for (i in seq_len(nrow(sn_u))) {
    sid   <- sn_u$subnet_id[i]
    cidr  <- sn_u$cidr[i]
    subnet <- model$subnets[[cidr]]
    if (is.null(subnet)) next
    find  <- cops_tree_findings_badge(model$findings_by_subnet[[cidr]])
    label <- if (identical(subnet$family, "ipv6")) cidr else {
      if (nzchar(cops_net_or(subnet$network, ""))) paste0(subnet$network, "/", subnet$prefix) else cidr
    }
    group <- cops_tree_group(subnet$classification)
    nodes[[sid]] <- list(
      id          = sid,
      type        = "subnet",
      label       = label,
      cidr        = cidr,
      group       = group,
      color       = cops_tree_zone_color(group),
      count       = subnet$node_count,
      n_iface     = subnet$interface_count,
      classification = subnet$classification,
      findings    = find
    )
  }

  # host nodes
  host_u <- unique(rows[, c("cluster_id", "subnet_id", "host", "host_id"), drop = FALSE])
  for (i in seq_len(nrow(host_u))) {
    hid   <- host_u$host_id[i]
    host  <- host_u$host[i]
    find  <- cops_tree_findings_badge(model$findings_by_host[[host]])
    ev    <- model$host_evidence[[host]]
    nodes[[hid]] <- list(
      id          = hid,
      type        = "host",
      label       = host,
      hostname    = host,
      count       = length(unique(rows$iface[grp_host[[hid]]])),
      color       = NULL,
      findings    = find,
      stale       = isTRUE(ev$stale),
      evidence_state = if (is.null(ev)) "" else cops_net_or(ev$state, ""),
      evidence_at = if (is.null(ev)) "" else cops_net_or(ev$collected_at, "")
    )
  }

  # interface nodes
  iface_u <- unique(rows[, c("host_id", "iface", "iface_id"), drop = FALSE])
  for (i in seq_len(nrow(iface_u))) {
    iid     <- iface_u$iface_id[i]
    ifname  <- iface_u$iface[i]
    host    <- cops_tree_url_decode(strsplit(iface_u$host_id[i], "/", fixed = TRUE)[[1]][8])
    hif_key <- paste0(host, ":", ifname)
    ifaces  <- model$host_to_ifaces[[host]]
    iface   <- NULL
    if (!is.null(ifaces)) {
      for (idx in ifaces) {
        cand <- model$interfaces[[idx]]
        if (!is.null(cand) && identical(cand$interface, ifname)) {
          iface <- cand
          break
        }
      }
    }
    find    <- cops_tree_findings_badge(model$findings_by_iface[[hif_key]])
    nodes[[iid]] <- list(
      id          = iid,
      type        = "interface",
      label       = ifname,
      interface   = ifname,
      hostname    = host,
      count       = length(unique(rows$ip_raw[grp_iface[[iid]]])),
      mac         = if (is.null(iface)) "" else cops_net_or(iface$mac, ""),
      state       = if (is.null(iface)) "" else cops_net_or(iface$state, ""),
      classification = if (is.null(iface)) "" else cops_net_or(iface$classification, ""),
      evidence    = if (is.null(iface)) "self" else cops_net_or(iface$evidence, "self"),
      lldp        = if (is.null(iface)) "" else cops_net_or(iface$lldp, ""),
      ib          = if (is.null(iface)) "" else cops_net_or(iface$ib, ""),
      ib_state    = if (is.null(iface)) "" else cops_net_or(iface$ib_state, ""),
      ib_rate     = if (is.null(iface)) "" else cops_net_or(iface$ib_rate, ""),
      findings    = find
    )
  }

  # IP leaf nodes
  ip_u <- unique(rows[, c("iface_id", "ip_raw", "ip_id"), drop = FALSE])
  ip_u$host  <- rows$host[match(ip_u$ip_id, rows$ip_id)]
  ip_u$iface <- rows$iface[match(ip_u$ip_id, rows$ip_id)]
  for (i in seq_len(nrow(ip_u))) {
    ipid   <- ip_u$ip_id[i]
    ip_raw <- ip_u$ip_raw[i]
    nodes[[ipid]] <- list(
      id          = ipid,
      type        = "ip",
      label       = ip_raw,
      cidr        = ip_raw,
      hostname    = ip_u$host[i],
      interface   = ip_u$iface[i],
      color       = NULL
    )
  }

  # ---- search index --------------------------------------------------------
  search_ids    <- character(0)
  search_tokens <- character(0)
  all_ids <- names(nodes)
  if (length(all_ids) > 0) {
    search_ids    <- all_ids
    search_tokens <- vapply(all_ids, function(id) {
      n <- nodes[[id]]
      toks <- c(n$label, n$type, n$group, n$cluster, n$hostname, n$interface, n$mac, n$cidr, n$classification)
      toks <- toks[!is.null(toks)]
      toks <- toks[nzchar(as.character(toks))]
      paste(tolower(toks), collapse = " ")
    }, character(1))
  }

  path_ids <- c(rows$subnet_id, rows$host_id, rows$iface_id, rows$ip_id)
  path_cidrs <- rep(rows$cidr, 4L)
  keep_paths <- !duplicated(path_ids)
  cidr_by_id <- setNames(path_cidrs[keep_paths], path_ids[keep_paths])
  host_ids <- c(rows$host_id, rows$iface_id, rows$ip_id)
  host_values <- rep(rows$host, 3L)
  keep_hosts <- !duplicated(host_ids)
  host_by_id <- setNames(host_values[keep_hosts], host_ids[keep_hosts])

  list(
    root          = sort(unique(rows$zone_id)),
    children      = children,
    nodes         = nodes,
    search_ids    = search_ids,
    search_tokens = search_tokens,
    search_cidrs  = unname(cidr_by_id[search_ids]),
    search_hosts  = unname(host_by_id[search_ids]),
    flow_rows     = unique(rows[, c("zone", "cidr", "host", "host_id", "cluster", "iface", "ip_raw"), drop = FALSE])
  )
}

# Build the index once and cache it in the model.
cops_tree_ensure_index <- function(model) {
  if (is.null(model)) return(NULL)
  if (!is.null(model$tree_index)) return(model$tree_index)
  model$tree_index <- cops_network_tree_index(model)
  model$tree_index
}

# ---------------------------------------------------------------------------
# Public tree API
# ---------------------------------------------------------------------------

# Return the top-level zone nodes.
cops_network_tree_root <- function(model) {
  index <- cops_tree_ensure_index(model)
  if (is.null(index)) return(list())
  lapply(index$root, function(id) {
    n <- index$nodes[[id]]
    if (is.null(n)) return(NULL)
    n$hasChildren <- length(index$children[[id]]) > 0
    n
  })
}

# Return the child nodes for a given stable node ID.
cops_network_tree_children <- function(model, id) {
  index <- cops_tree_ensure_index(model)
  if (is.null(index)) return(list())
  id <- as.character(id)
  if (length(id) == 0) id <- ""
  if (isTRUE(!nzchar(id[1]))) {
    child_ids <- index$root
  } else {
    child_ids <- index$children[[id[1]]]
    if (is.null(child_ids)) return(list())
  }
  kids <- lapply(child_ids, function(cid) {
    n <- index$nodes[[cid]]
    if (is.null(n)) return(NULL)
    n$hasChildren <- length(index$children[[cid]]) > 0
    n
  })
  kids[!vapply(kids, is.null, logical(1))]
}

# Search across hostnames, IPs, and CIDRs.  Returns a character vector of
# matching node IDs; empty query returns the root list.
cops_network_tree_search <- function(model, query) {
  index <- cops_tree_ensure_index(model)
  if (is.null(index)) return(character())
  if (is.null(query)) query <- ""
  query <- as.character(query)
  if (length(query) == 0) query <- ""
  if (isTRUE(!nzchar(query[1]))) return(index$root)
  q <- tolower(query[1])
  hits <- grepl(q, index$search_tokens, fixed = TRUE)
  unique(index$search_ids[hits])
}

# Recursively build a full nested tree (used by the "expand all" button).
# The recursion is bounded by max_nodes to avoid massive payloads.
cops_network_tree_full <- function(model, id = "", max_nodes = 5000L, visited = NULL) {
  if (is.null(visited)) visited <- new.env(parent = emptyenv())
  if (isTRUE(visited[["__count__"]] >= max_nodes)) return(NULL)

  children <- cops_network_tree_children(model, id)
  if (length(children) == 0) return(list())

  out <- list()
  for (ch in children) {
    n <- if (is.null(visited[["__count__"]])) 0L else visited[["__count__"]]
    if (n >= max_nodes) break
    visited[["__count__"]] <- n + 1L
    kid <- ch
    sub <- cops_network_tree_full(model, ch$id, max_nodes = max_nodes, visited = visited)
    if (length(sub) > 0) kid$children <- sub
    out[[length(out) + 1L]] <- kid
  }
  out
}

# ---------------------------------------------------------------------------
# Detail panel helper
# ---------------------------------------------------------------------------

cops_tree_parse_id <- function(id) {
  if (is.null(id)) id <- ""
  id <- as.character(id)
  if (length(id) == 0) id <- ""
  if (isTRUE(!nzchar(id[1]))) return(list(type = "root"))
  parts <- strsplit(id[1], "/", fixed = TRUE)[[1]]
  if (length(parts) %% 2 != 0) return(list(type = "unknown", parts = parts))
  keys <- parts[seq(1, length(parts), 2)]
  vals <- parts[seq(2, length(parts), 2)]
  names(vals) <- keys
  vals <- vapply(vals, cops_tree_url_decode, character(1))
  list(type = tail(keys, 1), values = vals)
}


# Extract a single decoded value from a parsed ID without retaining its name.
cops_tree_id_value <- function(vals, key) {
  unname(as.character(vals[key]))
}

cops_network_tree_node_detail <- function(model, id) {
  index <- cops_tree_ensure_index(model)
  parsed <- cops_tree_parse_id(id)
  type <- parsed$type
  vals <- parsed$values

  title <- id
  fields <- list()
  findings <- list(critical = 0L, warning = 0L, info = 0L)

  if (identical(type, "zone")) {
    zid <- id
    n <- if (!is.null(index)) index$nodes[[zid]] else NULL
    zone <- cops_tree_id_value(vals, "zone")
    title <- paste("Zone:", cops_tree_zone_label(zone))
    if (!is.null(n)) {
      fields <- list(
        Name = n$label,
        Clusters = as.character(n$n_cluster),
        Subnets  = as.character(n$n_subnet),
        Hosts    = as.character(n$n_host),
        Interfaces = as.character(n$n_iface),
        IPs      = as.character(n$n_ip)
      )
      findings <- n$findings
    }
  } else if (identical(type, "cluster")) {
    cid <- id
    n <- if (!is.null(index)) index$nodes[[cid]] else NULL
    cl <- cops_tree_id_value(vals, "cluster")
    title <- paste("Cluster:", if (identical(cl, "_none_") || !nzchar(cl)) "(no cluster)" else cl)
    if (!is.null(n)) {
      fields <- list(
        Cluster = n$label,
        Subnets = as.character(n$n_subnet),
        Hosts   = as.character(n$n_host),
        Interfaces = as.character(n$n_iface),
        IPs     = as.character(n$n_ip)
      )
      findings <- n$findings
    }
  } else if (identical(type, "subnet")) {
    cidr <- cops_tree_id_value(vals, "subnet")
    s <- if (!is.null(cidr) && nzchar(cidr)) model$subnets[[cidr]] else NULL
    title <- paste("Subnet:", cidr)
    if (!is.null(s)) {
      density <- if (identical(s$family, "ipv4") && is.finite(s$usable_hosts) && s$usable_hosts > 0) {
        sprintf("%d / %d (%.2f%%)", s$node_count, s$usable_hosts, 100 * s$node_count / s$usable_hosts)
      } else "n/a"
      fields <- list(
        CIDR = s$cidr,
        Network = cops_net_or(s$network, ""),
        Prefix = as.character(s$prefix),
        Family = s$family,
        Classification = s$classification,
        Gateway = cops_net_or(s$gateway, ""),
        VLAN = if (is.finite(s$vlan %||% NA)) as.character(s$vlan) else "",
        Nodes = as.character(s$node_count),
        Interfaces = as.character(s$interface_count),
        Density = density
      )
      findings <- cops_tree_findings_badge(model$findings_by_subnet[[cidr]])
      if (length(s$interfaces) > 0) {
        hosts <- unique(vapply(s$interfaces, function(i) cops_net_or(i$hostname, ""), character(1)))
        fields$Hosts <- paste(hosts, collapse = ", ")
      }
    }
  } else if (identical(type, "host")) {
    host <- cops_tree_id_value(vals, "host")
    title <- paste("Host:", host)
    fields$Hostname <- host
    idxs <- model$host_to_ifaces[[host]]
    if (!is.null(idxs)) {
      ifaces <- model$interfaces[idxs]
      ifaces <- ifaces[!vapply(ifaces, is.null, logical(1))]
      clusters <- unique(vapply(ifaces, function(i) cops_net_or(i$cluster, ""), character(1)))
      fields$Cluster <- paste(clusters[nzchar(clusters)], collapse = ", ")
      fields$Interfaces <- as.character(length(ifaces))
      fields$IPs <- paste(unique(unlist(lapply(ifaces, function(i) c(i$ipv4, i$ipv6)))),
                          collapse = ", ")
      fields$MACs <- paste(unique(vapply(ifaces, function(i) cops_net_or(i$mac, ""), character(1))),
                           collapse = ", ")
    }
    ev <- model$host_evidence[[host]]
    if (!is.null(ev)) {
      fields$`Evidence freshness` <- if (isTRUE(ev$stale))
        "stale — no fresh agent evidence" else "fresh — agent collected"
      if (nzchar(cops_net_or(ev$state, "")))
        fields$`Evidence state` <- ev$state
      if (nzchar(cops_net_or(ev$collected_at, "")))
        fields$`Collected at` <- ev$collected_at
    }
    findings <- cops_tree_findings_badge(model$findings_by_host[[host]])
  } else if (identical(type, "interface")) {
    host <- cops_tree_id_value(vals, "host")
    ifname <- cops_tree_id_value(vals, "iface")
    title <- paste("Interface:", host, "/", ifname)
    fields$Hostname <- host
    fields$Interface <- ifname
    iface <- NULL
    idxs <- model$host_to_ifaces[[host]]
    if (!is.null(idxs)) {
      for (idx in idxs) {
        cand <- model$interfaces[[idx]]
        if (!is.null(cand) && identical(cand$interface, ifname)) {
          iface <- cand
          break
        }
      }
    }
    if (!is.null(iface)) {
      fields$MAC <- cops_net_or(iface$mac, "")
      fields$State <- cops_net_or(iface$state, "")
      fields$Classification <- cops_net_or(iface$classification, "")
      fields$Speed <- if (is.finite(iface$speed %||% NA)) paste(iface$speed, "Mb/s") else "Unknown"
      fields$MTU <- if (is.finite(iface$mtu %||% NA)) as.character(iface$mtu) else ""
      fields$Driver <- cops_net_or(iface$driver, "")
      fields$Gateway <- cops_net_or(iface$gateway, "")
      fields$Uplink <- if (isTRUE(iface$is_uplink)) "Yes" else "No"
      # Link provenance — LLDP peer evidence is verified (the remote
      # chassis/port advertised itself); anything else is the node's own
      # interface table, never an inferred/adjacent link.
      if (nzchar(cops_net_or(iface$lldp, ""))) {
        fields$`Link evidence` <- sprintf("LLDP-verified (%d peer%s)",
          iface$lldp_peers %||% 0L, if (identical(iface$lldp_peers, 1L)) "" else "s")
        fields$`LLDP neighbor` <- iface$lldp
      } else if (nzchar(cops_net_or(iface$ib, ""))) {
        fields$`Link evidence` <- "IB-SM-verified (ibnetdiscover fabric map)"
        fields$`IB peer` <- iface$ib
      } else {
        fields$`Link evidence` <- "self-reported — no LLDP peer evidence"
      }
      if (nzchar(cops_net_or(iface$ib_state, "")))
        fields$`IB state` <- paste(trimws(paste(iface$ib_state,
          paste0(iface$ib_rate, " Gb/s"))))
      if (length(iface$ipv4) > 0) fields$`IPv4 addresses` <- paste(iface$ipv4, collapse = ", ")
      if (length(iface$ipv6) > 0) fields$`IPv6 addresses` <- paste(iface$ipv6, collapse = ", ")
      findings <- cops_tree_findings_badge(model$findings_by_iface[[paste0(host, ":", ifname)]])
    }
  } else if (identical(type, "ip")) {
    ip <- cops_tree_id_value(vals, "ip")
    host <- cops_tree_id_value(vals, "host")
    ifname <- cops_tree_id_value(vals, "iface")
    title <- paste("IP:", ip)
    fields$Address <- ip
    fields$Hostname <- host
    fields$Interface <- ifname
    cidr_key <- cops_tree_cidr_key(ip)
    if (nzchar(cidr_key)) {
      s <- model$subnets[[cidr_key]]
      if (!is.null(s)) {
        fields$Subnet <- s$cidr
        fields$Classification <- s$classification
      }
    }
  }

  list(
    id       = id,
    type     = type,
    title    = title,
    fields   = fields,
    findings = findings
  )
}

cops_flow_findings_add <- function(total, value) {
  value <- cops_tree_findings_badge(value)
  for (level in names(total)) total[[level]] <- total[[level]] + value[[level]]
  total
}

cops_flow_status <- function(findings, group) {
  if (findings$critical > 0L) return(list(text = "Critical", kind = "bad"))
  if (findings$warning > 0L) return(list(text = "Warning", kind = "warn"))
  if (findings$info > 0L) return(list(text = "Info", kind = "neutral"))
  if (identical(group, "unknown")) return(list(text = "Classification Required", kind = "warn"))
  list(text = "Healthy", kind = "good")
}

cops_network_flow_model <- function(model) {
  if (is.null(model) || length(model$subnets) == 0L || is.null(model$tree_index)) return(NULL)

  groups <- c("management", "hpc", "storage", "bmc", "private", "bond", "bridge", "vlan", "unknown")
  domains <- setNames(lapply(groups, function(group) list(
    id = paste0("flow/domain/", group),
    group = group,
    label = cops_tree_zone_label(group),
    color = cops_tree_zone_color(group),
    subnets = list(),
    hosts = character(0),
    findings = list(critical = 0L, warning = 0L, info = 0L)
  )), groups)

  flow_rows <- model$tree_index$flow_rows
  rows_by_subnet <- if (is.null(flow_rows) || nrow(flow_rows) == 0L) list() else split(flow_rows, flow_rows$cidr)
  host_subnet_pairs <- if (is.null(flow_rows) || nrow(flow_rows) == 0L) {
    data.frame(host = character(), cidr = character())
  } else {
    unique(flow_rows[, c("host", "cidr"), drop = FALSE])
  }
  host_to_subnets <- if (nrow(host_subnet_pairs) == 0L) list() else split(host_subnet_pairs$cidr, host_subnet_pairs$host)
  host_cidr_to_id <- if (is.null(flow_rows) || nrow(flow_rows) == 0L) character(0) else {
    host_rows <- unique(flow_rows[, c("host", "cidr", "host_id"), drop = FALSE])
    setNames(host_rows$host_id, paste(host_rows$cidr, host_rows$host, sep = "\n"))
  }
  nodes_by_subnet <- list()
  subnet_tokens <- setNames(character(length(model$subnets)), names(model$subnets))
  host_hardware <- character(0)
  host_lldp <- list()
  host_ib <- list()
  for (iface in model$interfaces) {
    host <- cops_net_or(iface$hostname, "")
    if (nzchar(host) && identical(cops_net_or(iface$evidence, ""), "lldp"))
      host_lldp[[host]] <- TRUE
    if (nzchar(host) && identical(cops_net_or(iface$evidence, ""), "ib_sm"))
      host_ib[[host]] <- TRUE
    if (!nzchar(host) || host %in% names(host_hardware)) next
    hardware <- toupper(cops_net_or(iface$node_profile %||% iface$node_type, ""))
    host_hardware[[host]] <- if (nzchar(hardware)) hardware else "UNSPECIFIED"
  }

  for (cidr in names(model$subnets)) {
    subnet <- model$subnets[[cidr]]
    group <- cops_tree_group(subnet$classification)
    if (!(group %in% groups)) group <- "unknown"
    finding <- cops_tree_findings_badge(model$findings_by_subnet[[cidr]])
    subnet_rows <- rows_by_subnet[[cidr]]
    if (is.null(subnet_rows)) subnet_rows <- data.frame()
    hosts <- if (nrow(subnet_rows) == 0L) character(0) else sort(unique(subnet_rows$host))
    host_rows <- if (nrow(subnet_rows) == 0L) subnet_rows else {
      subnet_rows[!duplicated(subnet_rows$host_id), , drop = FALSE]
    }
    nodes_by_subnet[[cidr]] <- if (nrow(host_rows) == 0L) list() else lapply(seq_len(nrow(host_rows)), function(idx) {
      row <- host_rows[idx, , drop = FALSE]
      node <- model$tree_index$nodes[[row$host_id]]
      cluster <- if (identical(row$cluster, "_none_")) "" else row$cluster
      if (!nzchar(cluster) || identical(tolower(cluster), "unassigned")) cluster <- "Unassigned"
      list(
        id = row$host_id,
        hostname = row$host,
        cluster = cluster,
        interface_count = node$count %||% 0L,
        findings = cops_tree_findings_badge(node$findings)
      )
    })

    density <- ""
    if (identical(subnet$family, "ipv4") && is.finite(subnet$usable_hosts) && subnet$usable_hosts > 0) {
      density <- sprintf("%d/%d (%.1f%%)", subnet$node_count, subnet$usable_hosts,
                         100 * subnet$node_count / subnet$usable_hosts)
    }
    label <- if (identical(subnet$family, "ipv6")) subnet$cidr else {
      if (nzchar(cops_net_or(subnet$network, ""))) paste0(subnet$network, "/", subnet$prefix) else subnet$cidr
    }
    item <- list(
      id = paste0("flow/subnet/", cops_tree_url_encode(cidr)),
      cidr = cidr,
      label = label,
      family = subnet$family,
      classification = subnet$classification,
      node_count = subnet$node_count,
      interface_count = subnet$interface_count,
      density = density,
      findings = finding,
      hasChildren = length(nodes_by_subnet[[cidr]]) > 0L
    )
    domains[[group]]$subnets[[length(domains[[group]]$subnets) + 1L]] <- item
    domains[[group]]$hosts <- unique(c(domains[[group]]$hosts, hosts))
    domains[[group]]$findings <- cops_flow_findings_add(domains[[group]]$findings, finding)
    subnet_tokens[[cidr]] <- tolower(paste(cidr, label, subnet$network, subnet$gateway,
                                           subnet$classification, group))
  }

  domains <- Filter(function(domain) length(domain$subnets) > 0L, domains)
  domains <- lapply(domains, function(domain) {
    if (length(domain$subnets) > 1L) {
      counts <- vapply(domain$subnets, function(subnet) subnet$node_count, integer(1))
      domain$subnets <- domain$subnets[order(counts, decreasing = TRUE)]
    }
    domain$node_count <- length(domain$hosts)
    domain$subnet_count <- length(domain$subnets)
    domain$status <- cops_flow_status(domain$findings, domain$group)
    domain$hosts <- NULL
    domain
  })

  fingerprint <- digest::digest(list(domains, flow_rows), algo = "xxhash64")
  list(
    fingerprint = fingerprint,
    summary = list(
      list(label = "Nodes", value = as.character(model$node_count)),
      list(label = "Reachable", value = sprintf("%d / %d (%.1f%%)", model$coverage$discovered, model$coverage$total, model$coverage$percent)),
      list(label = "Subnets", value = as.character(model$subnet_count)),
      list(label = "Interfaces", value = as.character(model$total_interfaces)),
      list(label = "Active", value = as.character(model$active_interfaces)),
      list(label = "IPv4", value = as.character(model$ipv4_count)),
      list(label = "IPv6", value = as.character(model$ipv6_count)),
      list(label = "VLANs", value = as.character(sum(!is.na(vapply(model$interfaces, function(i) i$vlan, integer(1)))))),
      list(label = "Bonds", value = as.character(model$bond_count)),
      list(label = "BMC Nets", value = as.character(model$bmc_network_count))
    ),
    root = list(id = "flow/root", label = "COPS", subtitle = "Network Discovery"),
    domains = domains,
    nodes_by_subnet = nodes_by_subnet,
    rows_by_subnet = rows_by_subnet,
    host_hardware = host_hardware,
    host_lldp = host_lldp,
    host_ib = host_ib,
    host_evidence = model$host_evidence,
    host_to_subnets = host_to_subnets,
    host_cidr_to_id = host_cidr_to_id,
    subnet_tokens = subnet_tokens,
    search_ids = model$tree_index$search_ids,
    search_tokens = model$tree_index$search_tokens,
    search_cidrs = model$tree_index$search_cidrs,
    search_hosts = model$tree_index$search_hosts
  )
}

cops_network_flow_payload <- function(flow) {
  if (is.null(flow)) return(NULL)
  list(fingerprint = flow$fingerprint, summary = flow$summary, root = flow$root, domains = unname(flow$domains))
}

cops_network_flow_nodes <- function(flow, cidr, evidence = NULL) {
  if (is.null(flow) || is.null(cidr) || !nzchar(cidr)) return(list())
  nodes <- flow$nodes_by_subnet[[cidr]] %||% list()
  rows <- flow$rows_by_subnet[[cidr]]
  if (length(nodes) == 0L || is.null(rows) || nrow(rows) == 0L) return(nodes)
  rows_by_host <- split(seq_len(nrow(rows)), rows$host)
  # Freshness rides along at request time (the flow cache is keyed on
  # structure, not liveness): callers may pass the CURRENT model's
  # host_evidence; the fingerprinted copy is the graceful fallback.
  ev_map <- evidence %||% flow$host_evidence %||% list()
  lapply(nodes, function(node) {
    node_rows <- rows[rows_by_host[[node$hostname]], , drop = FALSE]
    iface_names <- sort(unique(node_rows$iface[nzchar(node_rows$iface)]))
    addresses <- sort(unique(node_rows$ip_raw[nzchar(node_rows$ip_raw)]))
    node$hardware_group <- flow$host_hardware[[node$hostname]] %||% "UNSPECIFIED"
    node$primary_interface <- if (length(iface_names) > 0L) iface_names[1] else ""
    node$interfaces <- paste(iface_names, collapse = ", ")
    node$addresses <- paste(addresses, collapse = ", ")
    ev <- ev_map[[node$hostname]]
    node$stale <- isTRUE(ev$stale)
    if (nzchar(cops_net_or(ev$collected_at, ""))) node$evidence_at <- ev$collected_at
    node$evidence <- if (isTRUE(flow$host_lldp[[node$hostname]])) "lldp" else
      if (isTRUE(flow$host_ib[[node$hostname]])) "ib_sm" else "self"
    node
  })
}

cops_network_flow_focus <- function(flow, query = "", subnet = "", node = "", classification = "") {
  if (is.null(flow)) return(list(active = FALSE, domains = character(), subnets = character(), nodes = list()))
  all_cidrs <- names(flow$subnet_tokens)
  selected <- all_cidrs
  active <- FALSE
  matched_nodes <- list()

  query <- trimws(tolower(cops_net_or(query, "")))
  if (nzchar(query)) {
    active <- TRUE
    subnet_hits <- all_cidrs[grepl(query, flow$subnet_tokens, fixed = TRUE)]
    search_hits <- grepl(query, flow$search_tokens, fixed = TRUE)
    hit_cidrs <- flow$search_cidrs[search_hits]
    hit_hosts <- flow$search_hosts[search_hits]
    valid_paths <- !is.na(hit_cidrs) & nzchar(hit_cidrs)
    selected <- union(subnet_hits, unique(hit_cidrs[valid_paths]))
    valid_hosts <- valid_paths & !is.na(hit_hosts) & nzchar(hit_hosts)
    if (any(valid_hosts)) {
      keys <- paste(hit_cidrs[valid_hosts], hit_hosts[valid_hosts], sep = "\n")
      ids <- unname(flow$host_cidr_to_id[keys])
      keep <- !is.na(ids) & nzchar(ids)
      if (any(keep)) matched_nodes <- split(ids[keep], hit_cidrs[valid_hosts][keep])
      if (length(unique(ids[keep])) > 100L) matched_nodes <- list()
    }
    domain_hits <- names(Filter(function(domain) {
      grepl(query, tolower(paste(domain$label, domain$group)), fixed = TRUE)
    }, flow$domains))
    if (length(domain_hits) > 0L) {
      selected <- union(selected, unlist(lapply(flow$domains[domain_hits], function(domain) {
        vapply(domain$subnets, function(item) item$cidr, character(1))
      }), use.names = FALSE))
    }
  }

  subnet <- cops_net_or(subnet, "")
  if (nzchar(subnet)) {
    active <- TRUE
    selected <- intersect(selected, subnet)
  }

  node <- cops_net_or(node, "")
  if (nzchar(node)) {
    active <- TRUE
    node_cidrs <- flow$host_to_subnets[[node]] %||% character(0)
    selected <- intersect(selected, node_cidrs)
    keys <- paste(selected, node, sep = "\n")
    ids <- unname(flow$host_cidr_to_id[keys])
    keep <- !is.na(ids) & nzchar(ids)
    if (any(keep)) matched_nodes <- split(ids[keep], selected[keep])
  }

  classification <- cops_net_or(classification, "")
  if (nzchar(classification)) {
    active <- TRUE
    group <- cops_tree_group(classification)
    class_cidrs <- if (is.null(flow$domains[[group]])) character(0) else {
      vapply(flow$domains[[group]]$subnets, function(item) item$cidr, character(1))
    }
    selected <- intersect(selected, class_cidrs)
  }

  domain_ids <- names(Filter(function(domain) {
    any(vapply(domain$subnets, function(item) item$cidr %in% selected, logical(1)))
  }, flow$domains))
  if (length(matched_nodes) > 0L) matched_nodes <- matched_nodes[names(matched_nodes) %in% selected]
  list(active = active, domains = domain_ids, subnets = unname(selected), nodes = matched_nodes)
}
