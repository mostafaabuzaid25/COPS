# =============================================================================
# network_topo_graph.R — normalized topology graph for the switch-fabric
# explorer.  One canonical record per verified link; evidence kinds merge,
# parallel links stay distinct, disagreements surface as conflicts — never
# silently dropped, never fabricated.
# =============================================================================

# Evidence classes surfaced to the UI (also used as CSS/state encodings):
#   verified     — LLDP / IB SM / SNMP FDB observed the peer directly
#   inferred     — ARP gateway resolution only (weakest tier)
#   corroborated — two or more independent evidence kinds agree
#   conflicting  — the same NIC claims two switches, or one switch port
#                  claims two hosts (evidence disagreeing stays visible)
#   stale        — the reporting host's latest collection carried no
#                  fresh agent evidence; the link may have moved since
COPS_TOPO_EVIDENCE_VERIFIED <- c("lldp", "ib_sm", "snmp_fdb")
COPS_TOPO_EVIDENCE_ALL <- c("lldp", "ib_sm", "snmp_fdb", "arp_gateway")
COPS_TOPO_FABRICS <- c("ethernet", "infiniband")

# One physical link belongs to one fabric: an InfiniBand link carrying LLDP
# corroboration is still an IB link — ib_sm evidence wins, else Ethernet.
# The frontend's edgeFabrics() encodes the same rule.
cops_topo_link_fabric <- function(l)
  if (any(l$evidence %in% "ib_sm")) "infiniband" else "ethernet"

# Host-group labels keyed on the registered asset profile — discovery
# zones stay honest fallbacks, never a fabricated classification.
COPS_TOPO_GROUP_LABELS <- c(
  cpu = "Compute", gpu = "GPU", storage = "Storage",
  `cluster-login` = "Login", `cluster-head` = "Login",
  management = "Login", controller = "Login", dtn = "DTN",
  network = "Network", pdu = "Power", rack_pdu = "Power", ups = "Power",
  oob = "OOB", environmental = "Facility", cooling = "Facility")

#' Build the normalized topology graph consumed by the explorer frontend
#' and every view payload.  Edge extraction stays in cops_switch_fabric()
#' — this layer owns deduplication, evidence classification, conflict
#' detection, rack/role inference and grouping.
#'
#' @param model cops_network_build() result (interfaces + host_evidence)
#' @param assets registry asset rows; parked rows are excluded here —
#'   "registered" means an active asset, not a tombstone
#' @param placements optional named map normalized-name -> rack for
#'   inventory-backed switch placement; NULL derives rack from served
#'   hosts (marked rack_source = "inferred")
#' @param fabric optional prebuilt cops_switch_fabric() result — callers
#'   that already hold a cached fabric pass it so edge extraction is not
#'   repeated per view
cops_topology_graph <- function(model, assets = NULL, fdb_dir = NULL,
                                placements = NULL, fabric = NULL) {
  if (is.data.frame(assets) && nrow(assets) &&
      "lifecycle_state" %in% names(assets))
    assets <- assets[!(tolower(cops_or_dash(assets$lifecycle_state, "")) %in%
                       COPS_ASSET_LIFECYCLE_PARKED), , drop = FALSE]
  fabric <- fabric %||% cops_switch_fabric(model, assets, fdb_dir)
  host_ev <- if (is.list(model$host_evidence)) model$host_evidence else list()

  # name -> asset lookups for profile grouping + switch placement truth.
  asset_names <- new.env(parent = emptyenv())
  if (!is.null(assets)) {
    rows <- if (is.data.frame(assets))
      lapply(seq_len(nrow(assets)), function(i) as.list(assets[i, ]))
      else Filter(is.list, assets)
    for (a in rows) {
      for (nm in list(a$inventory_name, a$hostname, a$os_hostname,
                      a$asset_id, a$fqdn)) {
        k <- cops_switch_normalize(cops_switch_sw_or(nm))
        if (nzchar(k) && !exists(k, envir = asset_names, inherits = FALSE))
          assign(k, a, envir = asset_names)
      }
    }
  }
  asset_of <- function(key)
    if (exists(key, envir = asset_names, inherits = FALSE))
      get(key, envir = asset_names) else NULL
  placement_of <- function(key) {
    if (is.null(placements)) return("")
    nm <- names(placements)[cops_switch_normalize(names(placements)) == key]
    if (length(nm)) cops_or_dash(placements[[nm[1L]]], "") else ""
  }

  # --- canonical link records -------------------------------------------------
  lmap <- new.env(parent = emptyenv())
  for (e in fabric$edges) {
    lkey <- paste(e$switch_key, e$host, e$interface, sep = "\x1f")
    rec <- if (exists(lkey, envir = lmap, inherits = FALSE))
      get(lkey, envir = lmap) else list(
        switch_key = e$switch_key, switch = e$switch,
        ports = character(0), host = e$host,
        host_key = cops_switch_normalize(e$host), nic = e$interface,
        evidence = character(0), state = "", speed = NA_real_,
        zone = cops_net_or(e$zone, ""), rack = cops_net_or(e$rack, ""),
        cluster = cops_net_or(e$cluster, ""))
    rec$ports <- union(rec$ports, Filter(nzchar, e$switch_port))
    rec$evidence <- union(rec$evidence, e$evidence)
    if (nzchar(e$state)) rec$state <- e$state
    if (length(e$speed) && is.finite(e$speed[1])) rec$speed <- e$speed[1]
    assign(lkey, rec, envir = lmap)
  }
  links <- unname(lapply(ls(lmap), function(k) get(k, envir = lmap)))
  for (i in seq_along(links)) {
    l <- links[[i]]
    l$id <- paste0("l", i)
    l$port <- paste(l$ports, collapse = "/")
    l$verified <- any(l$evidence %in% COPS_TOPO_EVIDENCE_VERIFIED)
    l$inferred <- !l$verified && any(l$evidence %in% "arp_gateway")
    l$corroborated <- length(l$evidence) >= 2L
    hev <- if (nzchar(l$host)) host_ev[[l$host]] else NULL
    l$stale <- isTRUE(hev$stale)
    l$conflicting <- FALSE
    links[[i]] <- l
  }

  # Conflict flags — computed over the deduplicated set; host identity is
  # the normalized key so LLDP/inventory spellings can't mask a clash.
  sw_of_iface <- split(vapply(links, function(l) l$switch_key, character(1)),
                       paste(vapply(links, function(l) l$host_key, character(1)),
                             vapply(links, function(l) l$nic, character(1))))
  # A link with no claimed port (ARP/inferred evidence) asserts nothing about
  # which switch port it uses — keying portless links by their own index keeps
  # them from colliding into a fabricated same-port conflict.
  lnk_port <- vapply(links, function(l) l$port, character(1))
  port_key <- ifelse(nzchar(lnk_port),
                     paste(vapply(links, function(l) l$switch_key, character(1)),
                           lnk_port),
                     paste0("unclaimed|", seq_along(links)))
  host_of_port <- split(vapply(links, function(l) l$host, character(1)),
                        port_key)
  n_sw <- vapply(sw_of_iface, function(v) length(unique(v)), numeric(1))
  n_host <- vapply(host_of_port, function(v) length(unique(v)), numeric(1))
  links <- lapply(links, function(l) {
    k1 <- paste(l$host_key, l$nic)
    k2 <- paste(l$switch_key, l$port)
    # n_host[k2] is NA for portless links — isTRUE() keeps that non-fatal
    if (isTRUE(n_sw[[k1]] > 1) || isTRUE(unname(n_host[k2]) > 1)) l$conflicting <- TRUE
    l
  })

  # --- nodes ------------------------------------------------------------------
  host_group <- function(host, zone, cluster) {
    a <- asset_of(cops_switch_normalize(host))
    prof <- tolower(cops_or_dash(a$physical_profile %||% a$profile, ""))
    # nzchar(NA) is TRUE — the label lookup must guard is.na() first.
    lab <- unname(COPS_TOPO_GROUP_LABELS[prof])
    if (length(lab) && !is.na(lab) && nzchar(lab)) return(lab)
    if (nzchar(zone)) return(zone)
    if (nzchar(cluster)) return(cluster)
    "Other"
  }

  hosts <- list()
  group_map <- new.env(parent = emptyenv())  # host_key -> group label
  for (i in seq_along(links)) {
    l <- links[[i]]
    hk <- l$host_key
    if (!nzchar(hk)) next
    hev <- host_ev[[l$host]]
    rec <- hosts[[hk]] %||% list(
      id = paste0("h:", hk), type = "host", key = hk, name = l$host,
      rack = l$rack, cluster = l$cluster, zone = l$zone,
      group = host_group(l$host, l$zone, l$cluster),
      stale = FALSE, n_links = 0L)
    rec$n_links <- rec$n_links + 1L
    rec$stale <- rec$stale || isTRUE(hev$stale)
    hosts[[hk]] <- rec
    grp <- if (exists(hk, envir = group_map, inherits = FALSE))
      get(hk, envir = group_map) else { g_ <- rec$group
        assign(hk, g_, envir = group_map); g_ }
    l$group <- grp
    links[[i]] <- l
  }

  links_by_sw0 <- split(seq_along(links),
                        vapply(links, function(l) l$switch_key, character(1)))
  switches <- list()
  for (key in names(fabric$switches)) {
    sw <- fabric$switches[[key]]
    sw_links <- links[links_by_sw0[[key]] %||% integer(0)]
    a <- asset_of(key)
    rack <- placement_of(key)
    rack_src <- "inventory"
    if (!nzchar(rack)) {
      rack <- cops_or_dash(a$rack, "")
      if (!nzchar(rack)) {
        tab <- sort(table(vapply(sw_links, function(l) l$rack, character(1))),
                    decreasing = TRUE)
        tab <- tab[nzchar(names(tab))]
        rack <- if (length(tab)) names(tab)[1L] else ""
      }
      rack_src <- if (nzchar(rack)) "inferred" else ""
    }
    inv_prof <- tolower(cops_or_dash(a$physical_profile %||% a$profile, ""))
    role <- if (grepl("spine", inv_prof)) "spine"
      else if (grepl("leaf", inv_prof)) "leaf"
      else if (length(sw_links)) "access" else "unknown"
    role_src <- if (grepl("spine|leaf", inv_prof)) "inventory"
      else if (length(sw_links)) "connectivity" else "none"
    switches[[key]] <- list(
      id = paste0("sw:", key), type = "switch", key = key,
      name = cops_switch_sw_or(sw$name), in_inventory = isTRUE(sw$in_inventory),
      rack = rack, rack_source = rack_src, role = role, role_source = role_src,
      n_links = length(sw_links),
      n_hosts = length(unique(vapply(sw_links, function(l) l$host, character(1)))),
      evidence = unique(unlist(lapply(sw_links, function(l) l$evidence))),
      fabrics = unique(unlist(lapply(sw_links, cops_topo_link_fabric))))
  }

  fabrics <- list(
    ethernet = list(id = "fabric:ethernet", name = "Ethernet", kind = "ethernet"),
    infiniband = list(id = "fabric:infiniband", name = "InfiniBand",
                      kind = "infiniband"))
  for (fb in names(fabrics)) {
    fl <- Filter(function(l) identical(cops_topo_link_fabric(l), fb), links)
    fabrics[[fb]]$link_count <- length(fl)
    fabrics[[fb]]$host_count <- length(unique(vapply(fl, function(l) l$host,
                                                     character(1))))
    fabrics[[fb]]$switch_count <- length(unique(vapply(
      fl, function(l) l$switch_key, character(1))))
  }

  stats <- list(
    links = length(links),
    hosts = length(hosts),
    switches = length(switches),
    verified = sum(vapply(links, function(l) isTRUE(l$verified), logical(1))),
    inferred = sum(vapply(links, function(l) isTRUE(l$inferred), logical(1))),
    corroborated = sum(vapply(links, function(l) isTRUE(l$corroborated), logical(1))),
    conflicting = sum(vapply(links, function(l) isTRUE(l$conflicting), logical(1))),
    stale = sum(vapply(links, function(l) isTRUE(l$stale), logical(1))),
    down = sum(vapply(links, function(l) identical(tolower(l$state), "down"),
                     logical(1))))

  list(nodes = c(list(fabrics$ethernet, fabrics$infiniband),
                 unname(switches), unname(hosts)),
       edges = links, switches = switches, hosts = hosts,
       fabrics = fabrics, stats = stats,
       # O(edges) per-switch index so view payloads never rescan the
       # whole edge set per switch
       links_by_switch = links_by_sw0,
       inventory_only = fabric$inventory_only)
}

#' Full normalized graph for the explorer client — sent once per model
#' build; lazy expansion, focus, matrix, ports, path and health all read
#' from this single payload instead of re-rendering server-side.
cops_topo_graph_json <- function(g) {
  if (is.null(g)) return(NULL)
  list(
    nodes = list(
      fabrics = unname(lapply(g$fabrics, identity)),
      switches = unname(lapply(g$switches, .topo_switch_json)),
      hosts = unname(lapply(g$hosts, identity))),
    edges = unname(lapply(g$edges, .topo_link_json)),
    stats = g$stats,
    inventory_only = unname(lapply(g$inventory_only %||% list(), function(a)
      list(name = cops_or_dash(a$inventory_name %||% a$hostname, ""),
           profile = cops_or_dash(a$physical_profile %||% a$profile, "")))))
}

# --- serialization helpers -----------------------------------------------------

.topo_link_json <- function(l) {
  list(id = l$id, switch_key = l$switch_key, switch = l$switch,
       port = l$port, ports = unname(l$ports), host = l$host,
       host_key = l$host_key, nic = l$nic,
       evidence = unname(l$evidence), verified = isTRUE(l$verified),
       inferred = isTRUE(l$inferred), corroborated = isTRUE(l$corroborated),
       conflicting = isTRUE(l$conflicting), stale = isTRUE(l$stale),
       state = l$state,
       speed = if (length(l$speed) && is.finite(l$speed[1])) l$speed[1] else NULL,
       zone = l$zone, rack = l$rack, cluster = l$cluster,
       group = cops_or_dash(l$group, "Other"))
}

.topo_switch_json <- function(sw) {
  sw$fabrics <- unname(sw$fabrics %||% character(0))
  sw$evidence <- unname(sw$evidence %||% character(0))
  sw
}

#' Default explorer payload — data-center overview.  Aggregated only:
#' fabrics -> rack groups -> switches -> host groups.  Individual hosts
#' arrive through cops_topo_switch()/expand, never in the default view.
cops_topo_overview <- function(g) {
  if (is.null(g)) return(NULL)
  racks <- split(g$switches, vapply(g$switches, function(s) {
    r <- cops_or_dash(s$rack, ""); if (nzchar(r)) r else "Unracked" },
    character(1)))
  rack_list <- lapply(names(racks), function(rn) {
    sws <- racks[[rn]]
    list(name = rn,
         inferred = all(vapply(sws, function(s)
           identical(s$rack_source, "inferred"), logical(1))),
         switches = unname(lapply(sws, .topo_switch_json)),
         switch_count = length(sws),
         host_count = length(unique(unlist(lapply(
           g$edges[vapply(g$edges, function(e)
             e$switch_key %in% names(sws), logical(1))],
           function(e) e$host_key)))))
  })
  rack_list <- rack_list[order(vapply(rack_list, function(r) r$name, character(1)))]
  list(
    stats = g$stats,
    fabrics = unname(lapply(g$fabrics, function(fb) fb)),
    racks = rack_list,
    # every group label present on normalized links — the Group filter is
    # populated from this, not from lazily-expanded switch payloads
    groups = sort(unique(vapply(g$edges, function(e)
      cops_or_dash(e$group, "Other"), character(1)))),
    inventory_only_count = length(g$inventory_only %||% list()))
}

#' Switch-focused view — the switch and its host groups with every
#' verified link member (node, switch port, node NIC).  `expand_hosts`
#' caps the per-group member list; groups beyond the cap stay collapsed.
cops_topo_switch <- function(g, key, expand_hosts = 60L) {
  if (is.null(g) || !nzchar(key)) return(NULL)
  key <- cops_switch_normalize(key)
  sw <- g$switches[[key]]
  if (is.null(sw)) return(NULL)
  links <- g$edges[g$links_by_switch[[key]] %||% integer(0)]
  grp_names <- vapply(links, function(l)
    cops_or_dash(l$group, "Other"), character(1))
  groups <- lapply(sort(unique(grp_names)), function(gn) {
    gl <- links[grp_names == gn]
    members <- lapply(utils::head(gl, expand_hosts), .topo_link_json)
    list(name = gn, count = length(gl), members = members,
         truncated = length(gl) > length(members))
  })
  list(switch = .topo_switch_json(sw), links = lapply(links, .topo_link_json),
       groups = groups, stats = list(
         n_links = length(links),
         n_hosts = length(unique(vapply(links, function(l) l$host, character(1)))),
         verified = sum(vapply(links, function(l) isTRUE(l$verified), logical(1))),
         conflicting = sum(vapply(links, function(l) isTRUE(l$conflicting), logical(1)))))
}

#' Switch-to-host-group connectivity matrix — real edge counts per
#' (switch, group) cell, plus the link ids backing each cell so a click
#' drills into evidence instead of a fabricated density.
cops_topo_matrix <- function(g) {
  if (is.null(g)) return(NULL)
  groups <- sort(unique(vapply(g$hosts, function(h) h$group, character(1))))
  sws <- g$switches[order(vapply(g$switches, function(s) s$name, character(1)))]
  rows <- lapply(sws, function(sw) {
    lks <- g$edges[g$links_by_switch[[sw$key]] %||% integer(0)]
    cells <- lapply(groups, function(gn) {
      hits <- Filter(function(l) identical(l$group, gn), lks)
      list(count = length(hits),
           links = vapply(hits, function(l) l$id, character(1)))
    })
    list(key = sw$key, name = sw$name, cells = cells)
  })
  # sws keeps g$switches' names — a named list serializes as a JSON object,
  # not the array the client iterates
  list(groups = groups, switches = unname(rows))
}

#' Physical port inventory for one switch (or all when key is NULL) —
#' one row per verified (port, host) pair, sorted naturally (swp2 < swp10).
cops_topo_ports <- function(g, key = NULL) {
  if (is.null(g)) return(NULL)
  links <- g$edges
  if (nzchar(cops_or_dash(key, ""))) {
    key <- cops_switch_normalize(key)
    links <- Filter(function(l) identical(l$switch_key, key), links)
  }
  rows <- list()
  for (l in links) {
    ps <- if (length(l$ports)) unname(l$ports) else ""
    for (p in ps)
      rows[[length(rows) + 1L]] <- list(
        switch = l$switch, port = cops_or_dash(p, ""), host = l$host,
        nic = l$nic, evidence = paste(l$evidence, collapse = "+"),
        state = l$state,
        speed = if (length(l$speed) && is.finite(l$speed[1])) l$speed[1] else NULL,
        conflicting = isTRUE(l$conflicting), stale = isTRUE(l$stale))
  }
  nat <- vapply(rows, function(r) {
    m <- regmatches(r$port, regexpr("[0-9]+", r$port))
    sprintf("%s|%010d|%s|%s", gsub("[0-9]+", "", r$port),
            if (length(m) && nzchar(m)) as.integer(m) else 0L, r$host, r$nic)
  }, character(1))
  rows[order(nat)]
}

#' Endpoint path exploration — BFS over the verified bipartite graph.
#' Honest about the fabric tier: today host<->switch is all the evidence
#' carries; a path longer than host->sw->host reports the verified hops
#' it found and stops, never inventing an inter-switch link.
cops_topo_path <- function(g, from, to) {
  if (is.null(g)) return(NULL)
  adj <- new.env(parent = emptyenv())
  add_adj <- function(a, b, l) {
    lst <- if (exists(a, envir = adj, inherits = FALSE)) get(a, envir = adj)
      else list()
    lst[[length(lst) + 1L]] <- list(to = b, link = l)
    assign(a, lst, envir = adj)
  }
  for (l in g$edges) {
    if (!isTRUE(l$verified)) next
    add_adj(paste0("h:", l$host_key), paste0("sw:", l$switch_key), l)
    add_adj(paste0("sw:", l$switch_key), paste0("h:", l$host_key), l)
  }
  # Resolve a typed name to a graph node id: normalized host or switch
  # key, then a verbatim-name fallback — no fuzzy fabrication.
  resolve <- function(x) {
    x <- trimws(cops_or_dash(x, ""))
    if (!nzchar(x)) return(NULL)
    for (c in c(paste0("h:", cops_switch_normalize(x)),
                paste0("sw:", cops_switch_normalize(x))))
      if (exists(c, envir = adj, inherits = FALSE)) return(c)
    hits <- names(g$hosts)[vapply(g$hosts, function(h)
      identical(tolower(h$name), tolower(x)), logical(1))]
    if (length(hits) && exists(paste0("h:", hits[1L]), envir = adj,
                               inherits = FALSE))
      return(paste0("h:", hits[1L]))
    NULL
  }
  start <- resolve(from); end <- resolve(to)
  if (is.null(start) || is.null(end))
    return(list(found = FALSE, from = from, to = to, hops = list()))
  prev <- new.env(parent = emptyenv()); seen <- new.env(parent = emptyenv())
  q <- list(start); assign(start, TRUE, envir = seen)
  found <- NULL; qi <- 1L
  while (qi <= length(q)) {
    cur <- q[[qi]]; qi <- qi + 1L
    if (identical(cur, end)) { found <- cur; break }
    for (nx in get(cur, envir = adj, inherits = FALSE)) {
      if (!exists(nx$to, envir = seen, inherits = FALSE)) {
        assign(nx$to, TRUE, envir = seen)
        assign(nx$to, list(from = cur, link = nx$link), envir = prev)
        q[[length(q) + 1L]] <- nx$to
      }
    }
  }
  if (is.null(found))
    return(list(found = FALSE, from = from, to = to, hops = list()))
  hops <- list(); cur <- found
  while (exists(cur, envir = prev, inherits = FALSE)) {
    p <- get(cur, envir = prev)
    hops <- c(list(list(node = cur, via = .topo_link_json(p$link))), hops)
    cur <- p$from
  }
  list(found = TRUE, from = from, to = to, start = cur, hops = hops)
}

#' Health overlay payload — the flagged subsets the UI dims/highlights
#' without rebuilding the graph.
cops_topo_health <- function(g) {
  if (is.null(g)) return(NULL)
  list(
    down = vapply(Filter(function(l) identical(tolower(l$state), "down"),
                         g$edges), function(l) l$id, character(1)),
    stale = vapply(Filter(function(l) isTRUE(l$stale), g$edges),
                   function(l) l$id, character(1)),
    conflicting = vapply(Filter(function(l) isTRUE(l$conflicting), g$edges),
                         function(l) l$id, character(1)),
    unverified_hosts = unname(vapply(
      Filter(function(h) isTRUE(h$stale), g$hosts),
      function(h) h$name, character(1))),
    stats = g$stats)
}
