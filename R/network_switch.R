# =============================================================================
# network_switch.R — switch fabric model + layered SVG diagram
#
# Derives the switch layer of the data-center network from peer evidence the
# collection pipeline already attaches to node interfaces:
#   * Ethernet LLDP neighbors (nic$lldp: remote_system / port_id / chassis_id)
#   * InfiniBand SM-resolved peers   (nic$ib:   peer_switch / peer_port)
# No link is ever inferred — a host<->switch edge exists only when the peer
# table carried it.  Inventory matching is a lookup, not a guess: a switch
# name found among registered assets is marked in_inventory, and asset
# records that look like switches but carry no link evidence surface as
# unverified instead of being silently dropped.
#
# Rendered as a Cisco-style two-tier diagram: switches across the top, the
# hosts they serve in rows underneath, edges drawn between attachment ports.
# =============================================================================

# Normalize a switch identity for keying: trim, lowercase, strip DNS domain.
# LLDP sysName arrives in whatever the switch advertises — short hostnames,
# FQDNs, occasionally the chassis MAC — so matching must be name-normalized
# on both sides (peer label and inventory hostname).
cops_switch_normalize <- function(x) {
  x <- tolower(trimws(as.character(x %||% "")))
  if (!length(x) || !nzchar(x)) return("")
  x <- sub("\\..*$", "", x)
  # sysName conventions differ per vendor (hpcc-leaf-22 vs hpcc_leaf_22) —
  # fold separators so peer labels and inventory names share one key space.
  x <- gsub("[[:space:]-]+", "_", x)
  x <- gsub("[^a-z0-9_]", "", x)
  x
}

cops_switch_sw_or <- function(x) if (is.null(x) || !length(x)) "" else
  trimws(as.character(x[[1L]]))

# One edge per verified host-interface<->switch-port attachment.
cops_switch_edge <- function(iface, peer, switch_name, switch_port, evidence) {
  list(
    switch_key  = cops_switch_normalize(switch_name),
    switch      = cops_switch_sw_or(switch_name),
    switch_port = cops_switch_sw_or(switch_port),
    host        = cops_net_or(iface$hostname, ""),
    interface   = cops_net_or(iface$interface, ""),
    mac         = cops_net_or(iface$mac, ""),
    speed       = cops_net_num(iface$speed, NA_real_),
    state       = tolower(cops_net_or(iface$state, "")),
    zone        = cops_net_or(iface$classification, ""),
    rack        = cops_net_or(iface$rack, ""),
    cluster     = cops_net_or(iface$cluster, ""),
    evidence    = evidence
  )
}

# MAC normalization shared by the FDB join — switch tables and node
# inventories disagree on case/separators, never on the 12 hex digits.
cops_switch_mac_norm <- function(x) {
  x <- tolower(trimws(as.character(x %||% "")))
  if (!length(x)) return("")
  gsub("[^0-9a-f]", "", x)
}

#' Join the per-switch bridge tables written by bin/cops-switch-fdb-collect
#' back onto collected node interfaces.  Every enrolled switch contributes
#' edges for the MACs it learned; a MAC with no owner in the interface
#' inventory is counted unresolved — never turned into a fabricated host.
#'
#' @param fdb_dir directory of <asset_id>.json records (or character(0)/NULL)
#' @param interfaces model$interfaces rows (mac + host/interface identity)
#' @return list(edges = [...], unresolved_macs = n, sources = n)
cops_switch_fdb_edges <- function(fdb_dir, interfaces) {
  out <- list(edges = list(), unresolved_macs = 0L, sources = 0L,
              bridge_macs = new.env(parent = emptyenv()))
  if (is.null(fdb_dir) || !length(fdb_dir) ||
      !dir.exists(fdb_dir) || !length(interfaces)) return(out)

  mac2iface <- new.env(parent = emptyenv())
  for (iface in interfaces) {
    if (is.null(iface)) next
    host <- cops_net_or(iface$hostname, "")
    ifname <- cops_net_or(iface$interface, "")
    mk <- cops_switch_mac_norm(iface$mac)
    if (!nzchar(host) || !nzchar(ifname) || nchar(mk) != 12L) next
    if (!exists(mk, envir = mac2iface, inherits = FALSE))
      assign(mk, iface, envir = mac2iface)
  }
  if (!length(ls(mac2iface))) return(out)

  files <- list.files(fdb_dir, pattern = "\\.json$", full.names = TRUE)
  files <- files[!grepl("fdb-status", basename(files))]
  for (f in files) {
    rec <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                    error = function(e) NULL)
    rec_ok <- isTRUE(rec$ok) ||
      identical(isTRUE(as.logical(cops_switch_sw_or(rec$ok))), TRUE)
    if (!is.list(rec) || !rec_ok) next
    sw_name <- cops_or_dash(rec$sysname, cops_or_dash(rec$hostname,
                          cops_or_dash(rec$asset_id, "")))
    # The switch's own bridge MAC indexes ARP-neighbor resolution — kept
    # even when the FDB table itself is empty.
    bmk <- cops_switch_mac_norm(rec$bridge_mac)
    if (nchar(bmk) == 12L && nzchar(sw_name) &&
        !exists(bmk, envir = out$bridge_macs, inherits = FALSE))
      assign(bmk, sw_name, envir = out$bridge_macs)
    if (!length(rec$entries)) next
    out$sources <- out$sources + 1L
    if (!nzchar(sw_name)) next
    for (entry in rec$entries) {
      if (!is.list(entry)) next
      mk <- cops_switch_mac_norm(entry$mac)
      if (nchar(mk) != 12L) next
      iface <- if (exists(mk, envir = mac2iface, inherits = FALSE))
        get(mk, envir = mac2iface) else NULL
      if (is.null(iface)) {
        out$unresolved_macs <- out$unresolved_macs + 1L
        next
      }
      out$edges[[length(out$edges) + 1L]] <- cops_switch_edge(
        iface, entry, sw_name,
        cops_switch_sw_or(entry$if_name) %||%
          cops_switch_sw_or(entry$if_index) %||%
          cops_switch_sw_or(entry$bridge_port),
        "snmp_fdb")
    }
  }
  out
}

#' Build the switch fabric model from a cops_network_build() model.
#'
#' @param model normalized network model (uses model$interfaces -> $raw peers)
#' @param assets registered asset records (cops_registry_list_assets() rows);
#'   NULL or empty skips inventory matching honestly.
#' @param fdb_dir optional switch-fdb evidence directory written by
#'   bin/cops-switch-fdb-collect; NULL reads the default collection path.
cops_switch_fabric <- function(model, assets = NULL, fdb_dir = NULL) {
  empty <- list(switches = list(), edges = list(),
                inventory_only = list(),
                stats = list(interfaces = 0L, verified_links = 0L,
                             verified_hosts = 0L, switches = 0L,
                             inventory_matched = 0L, inventory_only = 0L,
                             fdb_sources = 0L, fdb_corroborated = 0L,
                             fdb_unresolved = 0L, arp_links = 0L,
                             coverage_pct = 0))
  if (is.null(model) || !is.list(model$interfaces)) return(empty)
  empty$stats$interfaces <- length(model$interfaces)

  sw_map <- new.env(parent = emptyenv())
  edges <- list()

  add_sw <- function(edge) {
    key <- edge$switch_key
    rec <- if (exists(key, envir = sw_map, inherits = FALSE))
      get(key, envir = sw_map) else
      list(key = key, name = edge$switch, kinds = character(0),
           ports = new.env(parent = emptyenv()), hosts = new.env(parent = emptyenv()),
           in_inventory = NA, asset_label = "")
    if (nzchar(edge$switch) && !nzchar(cops_switch_sw_or(rec$name)))
      rec$name <- edge$switch
    rec$kinds <- union(rec$kinds, edge$evidence)
    rec$hosts[[edge$host]] <- TRUE
    pk <- if (nzchar(edge$switch_port)) edge$switch_port else "?"
    port_rec <- if (exists(pk, envir = rec$ports, inherits = FALSE))
      get(pk, envir = rec$ports) else list(port = edge$switch_port, links = 0L)
    port_rec$links <- port_rec$links + 1L
    assign(pk, port_rec, envir = rec$ports)
    assign(key, rec, envir = sw_map)
  }

  for (iface in model$interfaces) {
    if (is.null(iface)) next
    host <- cops_net_or(iface$hostname, "")
    ifname <- cops_net_or(iface$interface, "")
    if (!nzchar(host) || !nzchar(ifname)) next
    raw <- if (is.list(iface$raw)) iface$raw else list()

    lldp <- if (is.list(raw$lldp)) raw$lldp else list()
    for (peer in lldp) {
      if (!is.list(peer)) next
      sw_name <- cops_net_or(peer$remote_system, "")
      if (!nzchar(sw_name)) next
      port <- cops_net_or(peer$port_id, cops_net_or(peer$chassis_id, ""))
      edge <- cops_switch_edge(iface, peer, sw_name, port, "lldp")
      if (!nzchar(edge$switch_key)) next
      edges[[length(edges) + 1L]] <- edge
      add_sw(edge)
    }

    ib <- if (is.list(raw$ib)) raw$ib else list()
    sw_name <- cops_net_or(ib$peer_switch, "")
    if (nzchar(sw_name)) {
      edge <- cops_switch_edge(iface, ib, sw_name,
                               cops_net_or(ib$peer_port, ""), "ib_sm")
      if (nzchar(edge$switch_key)) {
        edges[[length(edges) + 1L]] <- edge
        add_sw(edge)
      }
    }
  }

  # SNMP FDB evidence: learned-MAC -> owner join.  A link already covered
  # by LLDP/IB on the same (switch, host, interface) triple is counted as
  # corroborated instead of drawn twice — two evidence kinds can disagree
  # on lag or VLAN scoping and both stories stay honest.
  fdb_dir <- fdb_dir %||% file.path(
    tryCatch(COPS_COLLECTION_DIR, error = function(e) ""),
    "switch-fdb")
  fdb <- cops_switch_fdb_edges(fdb_dir, model$interfaces)
  corroborated <- 0L
  have <- new.env(parent = emptyenv())
  for (e in edges)
    assign(paste(e$switch_key, e$host, e$interface), TRUE, envir = have)
  for (e in fdb$edges) {
    if (exists(paste(e$switch_key, e$host, e$interface), envir = have,
               inherits = FALSE)) {
      corroborated <- corroborated + 1L
      next
    }
    edges[[length(edges) + 1L]] <- e
    add_sw(e)
    assign(paste(e$switch_key, e$host, e$interface), TRUE, envir = have)
  }

  # ARP-neighbor edges: the host resolved a known switch's bridge MAC on
  # the wire — verified switch identity, unknown port.  Weakest evidence
  # tier (STALE entries linger); edges carry it explicitly.
  arp_links <- 0L
  for (iface in model$interfaces) {
    if (is.null(iface)) next
    nmacs <- if (is.character(iface$neighbor_macs)) iface$neighbor_macs
      else character(0)
    if (!length(nmacs)) next
    for (nm in nmacs) {
      mk <- cops_switch_mac_norm(nm)
      sw_name <- if (exists(mk, envir = fdb$bridge_macs, inherits = FALSE))
        get(mk, envir = fdb$bridge_macs) else NULL
      if (is.null(sw_name)) next
      edge <- cops_switch_edge(iface, list(), sw_name, "", "arp_gateway")
      key <- paste(edge$switch_key, edge$host, edge$interface)
      if (exists(key, envir = have, inherits = FALSE)) {
        corroborated <- corroborated + 1L
        next
      }
      edges[[length(edges) + 1L]] <- edge
      add_sw(edge)
      assign(key, TRUE, envir = have)
      arp_links <- arp_links + 1L
      break  # one gateway edge per interface is enough — same identity
    }
  }

  switches <- lapply(ls(sw_map), function(k) {
    rec <- get(k, envir = sw_map)
    rec$ports <- unname(lapply(ls(rec$ports), function(pk) get(pk, envir = rec$ports)))
    rec$hosts <- sort(ls(rec$hosts))
    rec$n_links <- sum(vapply(rec$ports, function(p) p$links, numeric(1)))
    rec
  })
  names(switches) <- vapply(switches, function(s) s$key, character(1))
  switches <- switches[order(
    -vapply(switches, function(s) s$n_links, numeric(1)),
    vapply(switches, function(s) s$name, character(1)))]

  # Inventory identification: switch names resolved against registered asset
  # hostnames.  Assets that themselves look like switches but contributed no
  # link evidence are reported separately — never merged into the fabric.
  inv <- cops_switch_inventory_index(assets)
  matched <- 0L
  for (key in names(switches)) {
    sw <- switches[[key]]
    hit <- if (is.environment(inv$by_name)) get0(key, envir = inv$by_name) else NULL
    sw$in_inventory <- !is.null(hit)
    sw$asset_label <- if (!is.null(hit)) cops_switch_asset_label(hit) else ""
    if (sw$in_inventory) matched <- matched + 1L
    switches[[key]] <- sw
  }
  inventory_only <- Filter(function(a) {
    isTRUE(a$cops_switch_like) && !(a$cops_sw_key %in% names(switches))
  }, inv$assets)

  stats <- empty$stats
  stats$verified_links <- length(edges)
  stats$verified_hosts <- length(unique(vapply(edges, function(e) e$host, character(1))))
  stats$switches <- length(switches)
  stats$inventory_matched <- matched
  stats$inventory_only <- length(inventory_only)
  stats$fdb_sources <- fdb$sources
  stats$fdb_corroborated <- corroborated
  stats$fdb_unresolved <- fdb$unresolved_macs
  stats$arp_links <- arp_links
  stats$coverage_pct <- if (stats$interfaces > 0L)
    round(100 * stats$verified_links / stats$interfaces, 1) else 0

  list(switches = switches, edges = edges,
       inventory_only = inventory_only, stats = stats)
}

# Does an asset record describe a switch?  Conservative: only profile/type or
# explicit network-gear vendor/model tokens — never guessed from hostname.
cops_switch_asset_is_switch <- function(asset) {
  if (!is.list(asset)) return(FALSE)
  prof <- tolower(paste(cops_switch_sw_or(asset$profile),
                        cops_switch_sw_or(asset$physical_profile),
                        cops_switch_sw_or(asset$type)))
  # Inventory convention: profile "network" is the registered switch class.
  if (grepl("\\b(network|switch)\\b", prof)) return(TRUE)
  text <- tolower(paste(prof,
    cops_switch_sw_or(asset$vendor), cops_switch_sw_or(asset$manufacturer),
    cops_switch_sw_or(asset$model)))
  grepl("cisco|arista|cumulus|mellanox|msn[0-9]|sn[0-9]{4}|nexus|ethsw|ibsw", text)
}

cops_switch_asset_label <- function(asset) {
  paste(trimws(paste(cops_switch_sw_or(asset$vendor) %||% cops_switch_sw_or(asset$manufacturer),
                     cops_switch_sw_or(asset$model))), collapse = " ")
}

#' Index assets by normalized hostname for switch matching.
cops_switch_inventory_index <- function(assets) {
  out <- list(by_name = new.env(parent = emptyenv()), assets = list())
  if (is.data.frame(assets)) {
    # Registry results arrive as data.frames — is.list() is TRUE on a
    # data.frame, so rows must be coerced BEFORE the generic-list check
    # or the loop iterates columns and the index stays empty.
    assets <- if (nrow(assets))
      lapply(seq_len(nrow(assets)), function(i) as.list(assets[i, ]))
    else list()
  }
  if (is.null(assets) || !is.list(assets)) {
    return(list(by_name = list(), assets = list()))
  }
  for (asset in assets) {
    if (!is.list(asset)) next
    # Index every name the asset answers to — LLDP may report the OS
    # hostname, the inventory name, or the FQDN depending on the switch.
    keys <- unique(Filter(nzchar, vapply(
      list(asset$inventory_name, asset$canonical_hostname,
           asset$hostname, asset$name,
           asset$os_hostname, asset$fqdn),
      function(v) cops_switch_normalize(cops_switch_sw_or(v)), character(1))))
    if (!length(keys)) next
    asset$cops_sw_key <- keys[1L]
    asset$cops_switch_like <- cops_switch_asset_is_switch(asset)
    for (key in keys) {
      if (!exists(key, envir = out$by_name, inherits = FALSE))
        assign(key, asset, envir = out$by_name)
    }
    out$assets[[length(out$assets) + 1L]] <- asset
  }
  list(by_name = out$by_name, assets = out$assets)
}

# ---------------------------------------------------------------------------
# Layered layout — switches on the top tier, their attached hosts below.
# Pure geometry: same inputs always produce the same coordinates.
# ---------------------------------------------------------------------------

cops_switch_fabric_layout <- function(fabric,
                                      sw_w = 190, sw_h = 58,
                                      host_w = 168, host_h = 40,
                                      gap_x = 26, tier_gap = 90,
                                      host_gap_x = 14, margin = 30) {
  if (is.null(fabric) || length(fabric$edges) == 0L) return(NULL)

  switches <- fabric$switches
  n_sw <- length(switches)

  # Group each host under the switch carrying most of its links (the
  # "primary" attachment); dual-homed hosts sit under their midpoint later.
  host_sw <- new.env(parent = emptyenv())
  host_info <- new.env(parent = emptyenv())
  for (e in fabric$edges) {
    rec <- if (exists(e$host, envir = host_sw, inherits = FALSE))
      get(e$host, envir = host_sw) else list()
    rec[[e$switch_key]] <- (rec[[e$switch_key]] %||% 0L) + 1L
    assign(e$host, rec, envir = host_sw)
    if (!exists(e$host, envir = host_info, inherits = FALSE))
      assign(e$host, list(host = e$host, rack = e$rack, cluster = e$cluster,
                          zone = e$zone), envir = host_info)
  }
  primary <- function(h) {
    rec <- get(h, envir = host_sw)
    ks <- names(rec)
    ks[order(-unlist(rec), ks)][1L]
  }

  hosts <- ls(host_info)
  sw_hosts <- stats::setNames(lapply(names(switches), function(k) {
    sort(hosts[vapply(hosts, function(h) identical(primary(h), k), logical(1))])
  }), names(switches))

  # Row-packs: hosts per switch may exceed the switch row width — wrap into
  # rows of `per_row`, staggering the block under its switch's x span.
  max_per_row <- max(1L, floor((n_sw * (sw_w + gap_x)) / (host_w + host_gap_x)))
  layout_hosts <- list()
  blocks <- list()
  for (k in names(switches)) {
    hs <- sw_hosts[[k]]
    if (!length(hs)) next
    chunks <- split(hs, ceiling(seq_along(hs) / max_per_row))
    blocks[[k]] <- chunks
  }

  sw_positions <- list()
  x <- margin
  for (k in names(switches)) {
    sw_positions[[k]] <- list(x = x, y = margin, w = sw_w, h = sw_h)
    x <- x + sw_w + gap_x
  }
  sw_row_w <- x - gap_x + margin

  # Host rows: iterate switches in order, appending that switch's chunks to a
  # shared row list so all rows share the same baseline spacing.
  host_rows <- list()
  cur_row <- list()
  cur_x <- margin
  for (k in names(switches)) {
    chunks <- blocks[[k]]
    if (is.null(chunks)) next
    for (chunk in chunks) {
      need <- length(chunk) * (host_w + host_gap_x) - host_gap_x
      if (length(cur_row) > 0L && cur_x + need - margin > sw_row_w - margin) {
        host_rows[[length(host_rows) + 1L]] <- cur_row
        cur_row <- list(); cur_x <- margin
      }
      for (h in chunk) {
        cur_row[[h]] <- list(x = cur_x, sw_key = k)
        cur_x <- cur_x + host_w + host_gap_x
      }
    }
  }
  if (length(cur_row) > 0L) host_rows[[length(host_rows) + 1L]] <- cur_row

  y <- margin + sw_h + tier_gap
  for (row in host_rows) {
    for (h in names(row)) {
      layout_hosts[[h]] <- list(x = row[[h]]$x, y = y, w = host_w, h = host_h,
                                sw_key = row[[h]]$sw_key)
    }
    y <- y + host_h + 26
  }

  W <- max(sw_row_w, max(vapply(layout_hosts,
    function(p) p$x + host_w + margin, numeric(1)), 0))
  H <- y + margin - 26

  # Edge endpoints: switch bottom-center -> host top-center.
  edge_xy <- lapply(fabric$edges, function(e) {
    sp <- sw_positions[[e$switch_key]]
    hp <- layout_hosts[[e$host]]
    if (is.null(sp) || is.null(hp)) return(NULL)
    list(edge = e,
         x1 = sp$x + sp$w / 2, y1 = sp$y + sp$h,
         x2 = hp$x + hp$w / 2, y2 = hp$y)
  })
  edge_xy <- Filter(Negate(is.null), edge_xy)

  list(W = W, H = H, switches = sw_positions, hosts = layout_hosts,
       edges = edge_xy, host_info = host_info)
}

# ---------------------------------------------------------------------------
# SVG rendering — pure shiny tags, same pattern as topology.R.
# ---------------------------------------------------------------------------

cops_switch_svg_label <- function(x, fallback = "?") {
  x <- as.character(x %||% "")
  if (!nzchar(x)) fallback else x
}

cops_switch_fabric_svg <- function(fabric, layout) {
  if (is.null(layout)) return(NULL)

  comps <- list()

  # Edges first so node boxes paint over line ends.
  for (ex in layout$edges) {
    e <- ex$edge
    down <- identical(e$state, "down")
    ev_cls <- switch(e$evidence,
                     ib_sm = "cops-sw-edge-ib",
                     snmp_fdb = "cops-sw-edge-fdb",
                     arp_gateway = "cops-sw-edge-arp",
                     "cops-sw-edge-lldp")
    cls <- paste("cops-sw-edge", ev_cls,
                 if (down) "cops-sw-edge-down" else "")
    mid_x <- (ex$x1 + ex$x2) / 2
    mid_y <- (ex$y1 + ex$y2) / 2
    comps[[length(comps) + 1L]] <- shiny::tags$g(
      class = cls,
      shiny::tags$title(sprintf("%s:%s \u2192 %s %s (%s)",
        e$host, e$interface, e$switch, e$switch_port, e$evidence)),
      shiny::tags$line(x1 = ex$x1, y1 = ex$y1, x2 = ex$x2, y2 = ex$y2),
      if (nzchar(e$switch_port))
        shiny::tags$text(x = mid_x, y = mid_y - 4,
                         class = "cops-sw-edge-label", e$switch_port)
    )
  }

  for (k in names(layout$switches)) {
    p <- layout$switches[[k]]
    sw <- fabric$switches[[k]]
    badge <- if (isTRUE(sw$in_inventory)) "inventory" else "discovered"
    comps[[length(comps) + 1L]] <- shiny::tags$g(
      class = paste("cops-sw-node", paste0("cops-sw-", badge)),
      transform = sprintf("translate(%s,%s)", p$x, p$y),
      shiny::tags$title(sprintf("%s \u00b7 %s link(s) \u00b7 %s host(s) \u00b7 %s%s",
        sw$name, sw$n_links, length(sw$hosts), paste(sw$kinds, collapse = "+"),
        if (isTRUE(sw$in_inventory)) paste0(" \u00b7 ", sw$asset_label) else " \u00b7 not in inventory")),
      shiny::tags$rect(width = p$w, height = p$h, rx = 8,
                       class = "cops-sw-box"),
      shiny::tags$text(x = p$w / 2, y = 22, class = "cops-sw-name",
                       cops_switch_svg_label(sw$name)),
      shiny::tags$text(x = p$w / 2, y = 40, class = "cops-sw-meta",
                       sprintf("%d hosts \u00b7 %s", length(sw$hosts),
                               toupper(gsub("_sm", "", sw$kinds[1L])))),
      shiny::tags$text(x = p$w - 8, y = p$h - 8, class = "cops-sw-badge",
                       `text-anchor` = "end",
                       if (isTRUE(sw$in_inventory)) "INVENTORY" else "LLDP")
    )
  }

  for (h in names(layout$hosts)) {
    p <- layout$hosts[[h]]
    info <- get(h, envir = layout$host_info)
    zone <- if (nzchar(cops_net_or(info$zone, ""))) tolower(info$zone) else "unknown"
    comps[[length(comps) + 1L]] <- shiny::tags$g(
      class = paste("cops-sw-host", paste0("cops-sw-zone-", gsub("[^a-z0-9]+", "-", zone))),
      transform = sprintf("translate(%s,%s)", p$x, p$y),
      shiny::tags$title(sprintf("%s \u00b7 rack %s \u00b7 %s",
        h, cops_net_or(info$rack, "\u2014"), cops_net_or(info$cluster, "\u2014"))),
      shiny::tags$rect(width = p$w, height = p$h, rx = 6,
                       class = "cops-sw-host-box"),
      shiny::tags$text(x = p$w / 2, y = p$h / 2 + 4, class = "cops-sw-host-name",
                       cops_switch_svg_label(h))
    )
  }

  do.call(shiny::tags$svg,
          c(list(viewBox = paste("0 0", layout$W, layout$H),
                 width = "100%",
                 style = sprintf("height:auto;min-width:%spx;", layout$W),
                 xmlns = "http://www.w3.org/2000/svg",
                 class = "cops-switch-fabric-svg"),
            comps))
}

# ---------------------------------------------------------------------------
# Commissioning + switch drawer — discovery is the source of truth.
# ---------------------------------------------------------------------------

#' Discovered switches offered by the rack placement editor's row picker.
#' A switch is a candidate only while it is NOT registered in inventory —
#' registered-but-unplaced rows already surface through
#' cops_inventory_unplaced_search(), and placed ones are commissioned.
#' @param fabric cops_switch_fabric() result built against non-parked assets
#' @param q operator search text (substring, case-insensitive; "" = all)
#' @return data.frame(name, n_links, kinds) ordered by link count
cops_switch_commission_candidates <- function(fabric, q = "", limit = 20L) {
  empty <- data.frame(name = character(0), n_links = integer(0),
                      kinds = character(0), stringsAsFactors = FALSE)
  if (is.null(fabric) || !is.list(fabric$switches)) return(empty)
  sw <- Filter(function(s) !isTRUE(s$in_inventory), fabric$switches)
  if (!length(sw)) return(empty)
  df <- data.frame(
    name = vapply(sw, function(s) cops_switch_sw_or(s$name), character(1)),
    n_links = vapply(sw, function(s) as.integer(s$n_links %||% 0L), integer(1)),
    kinds = vapply(sw, function(s) paste(s$kinds %||% character(0),
                                         collapse = "+"), character(1)),
    stringsAsFactors = FALSE)
  df <- df[nzchar(df$name), , drop = FALSE]
  q <- tolower(trimws(cops_or_dash(q, "")))
  if (nzchar(q))
    df <- df[grepl(q, tolower(df$name), fixed = TRUE), , drop = FALSE]
  if (!nrow(df)) return(empty)
  df <- df[order(-df$n_links, df$name), , drop = FALSE]
  utils::head(df, as.integer(limit %||% 20L))
}

#' Verified links reported for ONE switch — the drawer contract: every
#' row is a connected node with its switch port and the node's own NIC.
#' `switch_name` accepts any spelling of the peer sysName; normalization
#' folds separators into the fabric's key space.
#' @return list of edge lists (host, switch_port, interface, evidence…)
cops_switch_links <- function(fabric, switch_name) {
  key <- cops_switch_normalize(switch_name)
  if (!nzchar(key) || is.null(fabric) || !is.list(fabric$edges))
    return(list())
  edges <- Filter(function(e) identical(e$switch_key, key), fabric$edges)
  cops_switch_links_order(edges)
}

#' host+interface ordering shared by the name-keyed and asset-keyed lookups.
cops_switch_links_order <- function(edges) {
  if (!length(edges)) return(list())
  order_key <- paste(
    vapply(edges, function(e) cops_net_or(e$host, ""), character(1)),
    vapply(edges, function(e) cops_net_or(e$interface, ""), character(1)))
  edges[order(order_key)]
}

#' Switch drawer — the connected-node list IS the content: which nodes
#' land on this switch, on which port, through which NIC.  Header pills
#' carry the aggregate truth (verified links, hosts, evidence kinds,
#' inventory state); SNMP reachability stays on the asset's own surface.
cops_switch_drawer <- function(asset, fabric) {
  name <- cops_or_dash(asset$hostname %||% asset$inventory_name %||%
                       asset$asset_id, "switch")
  # The registered name may differ from the LLDP sysName — try every
  # name the asset answers to and use whichever lands on a fabric key.
  candidates <- unique(Filter(nzchar, vapply(
    list(asset$hostname, asset$inventory_name, asset$os_hostname,
         asset$asset_id, asset$fqdn, asset$name, name),
    function(v) cops_switch_normalize(cops_switch_sw_or(v)), character(1))))
  sw_key <- ""
  if (!is.null(fabric) && is.list(fabric$switches)) {
    hit <- candidates[candidates %in% names(fabric$switches)]
    if (length(hit)) sw_key <- hit[1L]
  }
  if (!nzchar(sw_key) && length(candidates)) sw_key <- candidates[1L]
  links <- if (nzchar(sw_key))
    Filter(function(e) identical(e$switch_key, sw_key), fabric$edges %||% list())
    else list()
  links <- cops_switch_links_order(links)
  sw <- if (nzchar(sw_key) && !is.null(fabric)) fabric$switches[[sw_key]]
    else NULL
  if (!is.null(sw) && nzchar(cops_switch_sw_or(sw$name)))
    name <- cops_switch_sw_or(sw$name)
  in_inv <- if (!is.null(sw)) isTRUE(sw$in_inventory) else TRUE
  hosts <- unique(vapply(links, function(e) cops_net_or(e$host, ""),
                         character(1)))
  kinds <- unique(vapply(links, function(e) cops_net_or(e$evidence, ""),
                         character(1)))

  badge <- function(label, value, cls = "info") {
    span(class = paste0("cops-pdu-badge cops-pdu-badge-", cls),
         span(class = "cops-pdu-badge-label", label),
         span(class = "cops-pdu-badge-value", value))
  }

  header <- div(class = "cops-drawer-head cops-pdu-head",
    div(class = "cops-drawer-title", name),
    div(class = "cops-drawer-sub",
      paste(c(sprintf("Asset %s", cops_or_dash(asset$asset_id, "—")),
              sprintf("Rack %s", cops_or_dash(asset$rack, "—")),
              cops_or_dash(asset$vendor, ""), cops_or_dash(asset$model, "")),
            collapse = "  ·  ")),
    div(class = "cops-drawer-pills",
      badge("VERIFIED LINKS", length(links),
            if (length(links)) "good" else "warn"),
      badge("NODES", length(hosts), "info"),
      badge("EVIDENCE", if (length(kinds)) toupper(paste(kinds, collapse = "+"))
            else "—", "neutral"),
      badge("INVENTORY", if (in_inv) "REGISTERED" else "DISCOVERED",
            if (in_inv) "info" else "warn")))

  rows <- lapply(links, function(e) {
    host <- cops_net_or(e$host, "")
    shiny::tags$tr(
      shiny::tags$td(
        if (nzchar(host)) shiny::tags$button(
          type = "button", class = "cops-sw-node-link",
          onclick = sprintf(
            "Shiny.setInputValue('node_click','%s',{priority:'event'});$('.modal').modal('hide');",
            cops_js_string(host)), host)
        else "—"),
      shiny::tags$td(cops_net_or(e$switch_port, "—")),
      shiny::tags$td(cops_net_or(e$interface, "—")))
  })

  tagList(
    header,
    div(class = "cops-section-title", "Connected nodes"),
    if (!length(links))
      cops_ds_empty(sprintf(
        "No verified link evidence reports %s — LLDP/IB peers appear here once collected.",
        name))
    else shiny::tags$table(
      class = "table table-condensed cops-pdu-table cops-sw-drawer-table",
      shiny::tags$thead(shiny::tags$tr(
        lapply(c("Node", "Switch port", "Node NIC"), shiny::tags$th))),
      shiny::tags$tbody(rows)))
}
