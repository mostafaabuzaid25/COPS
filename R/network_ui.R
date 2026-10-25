# =============================================================================
# network_ui.R — Shiny UI for the Network Topology tab
# =============================================================================

#' Full tab UI for the Network Topology page.
cops_network_tab <- function() {
  div(class = "cops-network-workspace",
    uiOutput("network_toolbar"),
    cops_network_main_ui()
  )
}

#' Dashboard cards at the top of the Network tab.
cops_network_overview_ui <- function(model) {
  if (is.null(model)) return(div(class = "cops-empty", "No network data. Run a full refresh to discover interfaces."))

  card <- function(title, value, kind = "neutral") {
    div(class = "cops-section", style = "padding: 12px;",
      div(class = "cops-section-title", title),
      div(class = "cops-value", style = "font-size: 22px; margin-top: 6px;", value),
      div(class = "cops-pill", style = "margin-top: 8px;",
          cops_pill(if (kind == "good") "Healthy" else kind, kind))
    )
  }

  coverage <- sprintf("%d / %d (%.1f%%)", model$coverage$discovered, model$coverage$total, model$coverage$percent)

  tagList(
    fluidRow(
      column(3, card("Nodes", model$node_count, "neutral")),
      column(3, card("Reachable", coverage, if (model$coverage$percent >= 90) "good" else "warn")),
      column(3, card("Subnets", model$subnet_count, "neutral")),
      column(3, card("Interfaces", model$total_interfaces, "neutral"))
    ),
    fluidRow(
      column(2, card("Active Ifaces", model$active_interfaces, "good")),
      column(2, card("IPv4", model$ipv4_count, "neutral")),
      column(2, card("IPv6", model$ipv6_count, "neutral")),
      column(2, card("VLANs", sum(!is.na(vapply(model$interfaces, function(i) i$vlan, integer(1)))), "neutral")),
      column(2, card("Bonds", model$bond_count, "neutral")),
      column(2, card("BMC Networks", model$bmc_network_count, "neutral"))
    )
  )
}

#' Toolbar with search/filter and the topology / infographic / tables tabs.
cops_network_toolbar_ui <- function(model) {
  ready <- !is.null(model)
  subnet_choices <- c("All subnets" = "", if (ready) names(model$subnets) else character(0))
  node_choices <- c("All nodes" = "", if (ready) model$node_names else character(0))

  node_count <- if (ready) model$node_count %||% 0L else 0L
  subnet_count <- if (ready) model$subnet_count %||% 0L else 0L
  interface_count <- if (ready) model$total_interfaces %||% 0L else 0L
  active_count <- if (ready) model$active_interfaces %||% 0L else 0L
  bmc_count <- if (ready) model$bmc_network_count %||% 0L else 0L
  finding_count <- if (ready && !is.null(model$findings)) length(model$findings) else 0L
  discovered <- if (ready) model$coverage$discovered %||% 0L else 0L
  total <- if (ready) model$coverage$total %||% node_count else 0L
  reachability <- if (ready) model$coverage$percent %||% 0 else 0
  coverage_kind <- if (!ready) "neutral" else if (reachability >= 90) "good" else "warn"
  finding_kind <- if (finding_count > 0L) "warn" else "good"

  div(class = "cops-network-overview",
    div(class = "cops-config-hero cops-network-hero",
      div(class = "cops-config-hero-copy",
        div(class = "cops-config-hero-icon", shiny::icon("project-diagram")),
        div(
          div(class = "cops-config-eyebrow", "Network operations workspace"),
          tags$h2("Network Discovery"),
          tags$p("Explore the data-center network from domains and subnets through hardware groups, clusters, nodes, interfaces, routes, and out-of-band management.")
        )
      ),
      div(class = "cops-config-hero-side",
        div(class = "cops-config-badges",
          cops_config_badge(if (ready) "Discovery ready" else "Awaiting snapshot",
                            if (ready) "check-circle" else "clock", if (ready) "good" else "warn"),
          cops_config_badge(sprintf("%s nodes", format(node_count, big.mark = ",")), "server", "info"),
          cops_config_badge(sprintf("%s subnets", format(subnet_count, big.mark = ",")), "network-wired", "neutral")
        )
      )
    ),
    div(class = "cops-network-kpi-strip",
      cops_ds_kpi("Reachability", if (ready) sprintf("%.1f%%", reachability) else "—",
                  if (ready) sprintf("%s of %s nodes discovered", format(discovered, big.mark = ","), format(total, big.mark = ",")) else "Run a full refresh", coverage_kind),
      cops_ds_kpi("Interfaces", format(interface_count, big.mark = ","),
                  sprintf("%s active", format(active_count, big.mark = ",")), "info"),
      cops_ds_kpi("Address families", if (ready) sprintf("%s / %s", format(model$ipv4_count %||% 0L, big.mark = ","), format(model$ipv6_count %||% 0L, big.mark = ",")) else "—",
                  "IPv4 / IPv6", "neutral"),
      cops_ds_kpi("BMC networks", format(bmc_count, big.mark = ","),
                  "Detected out-of-band address ranges", if (bmc_count > 0L) "info" else "neutral"),
      cops_ds_kpi("Findings", format(finding_count, big.mark = ","),
                  if (finding_count > 0L) "Review prioritized network health" else "No active network findings", finding_kind)
    ),
    div(class = "cops-network-command-panel",
      div(class = "cops-network-command-copy",
        div(class = "cops-network-command-icon", shiny::icon("filter")),
        div(
          tags$h3("Scope and export"),
          tags$p("Filters update the flow focus and interface inventory without rebuilding the discovery model.")
        )
      ),
      div(class = "cops-network-filter-grid",
        textInput("network_search", "Search", placeholder = "Hostname / IP / MAC"),
        selectizeInput("network_filter_subnet", "Subnet", choices = subnet_choices, selected = "",
                       options = list(dropdownClass = "cops-network-selectize-dropdown")),
        selectizeInput("network_filter_node", "Node", choices = node_choices, selected = "",
                       options = list(dropdownClass = "cops-network-selectize-dropdown")),
        selectizeInput("network_filter_class", "Network class",
                    choices = c("All classes" = "", "Management" = "Management",
                                "HPC / Fabric" = "HPC / Fabric", "Production / HPC" = "Production / HPC",
                                "BMC / OOB" = "BMC / OOB", "Storage" = "Storage",
                                "Internal / Private" = "Internal / Private", "Unknown" = "Unknown"),
                    selected = "",
                    options = list(dropdownClass = "cops-network-selectize-dropdown"))
      ),
      div(class = "cops-network-export-actions",
        downloadButton("network_download_csv", "Export CSV", icon = shiny::icon("file-csv"),
                       class = "btn btn-sm btn-default"),
        downloadButton("network_download_json", "Export JSON", icon = shiny::icon("file-code"),
                       class = "btn btn-sm btn-default")
      )
    )
  )
}

#' Wrap a Network subtab in the shared operational panel treatment.
cops_network_panel_ui <- function(title, subtitle, icon_name, ..., class = NULL) {
  div(class = paste("cops-network-panel", class),
    div(class = "cops-network-panel-head",
      div(class = "cops-network-panel-title",
        span(class = "cops-network-panel-icon", shiny::icon(icon_name)),
        div(tags$h3(title), tags$p(subtitle))
      )
    ),
    div(class = "cops-network-panel-body", ...)
  )
}

#' Main body with topology, inventory tables, and health findings.
cops_network_main_ui <- function() {
  div(class = "cops-network-tabs",
    tabsetPanel(id = "network_tabs", type = "tabs", selected = "Topology",
      tabPanel("Topology",
        cops_network_panel_ui("Discovery flow",
          "Expand a subnet into hardware groups and clusters, then select a node to open its topology drawer and interface details.",
          "project-diagram", uiOutput("network_infographic"), class = "cops-network-topology-panel")
      ),
      tabPanel("Subnets",
        cops_network_panel_ui("Subnet inventory",
          "Discovered network ranges, classifications, capacity, gateways, and node coverage.",
          "network-wired", div(class = "cops-network-datatable", DT::DTOutput("network_subnets_table")))
      ),
      tabPanel("Interfaces",
        cops_network_panel_ui("Interface inventory",
          "Searchable node interfaces with address, state, media, and network classification details.",
          "ethernet", div(class = "cops-network-datatable", DT::DTOutput("network_interfaces_table")))
      ),
      tabPanel("Routes",
        cops_network_panel_ui("Route inventory",
          "Collected host routes, gateways, destinations, and routing ownership across the fleet.",
          "route", div(class = "cops-network-datatable", DT::DTOutput("network_routes_table")))
      ),
      tabPanel("BMC",
        cops_network_panel_ui("Out-of-band networks",
          "BMC interfaces and private management ranges detected independently from production traffic.",
          "microchip", div(class = "cops-network-datatable", DT::DTOutput("network_bmc_table")))
      ),
      tabPanel("Health / Findings",
        cops_network_panel_ui("Network health",
          "Prioritized discovery, addressing, link-state, and routing observations with recommended action.",
          "heartbeat", uiOutput("network_findings"), class = "cops-network-findings-panel")
      )
    )
  )
}

# ---------------------------------------------------------------------------
# Helpers for the redesigned topology infographic
# ---------------------------------------------------------------------------

cops_net_findings_map <- function(model) {
  # The model now carries a precomputed, O(1) findings map. Use it if available.
  if (!is.null(model$findings_by_subnet)) return(model$findings_by_subnet)

  # Fallback for older models without the precomputed map: build a minimal map
  # from the indexed maps (first subnet per IP / host:interface only).
  if (!is.null(model$findings) && length(model$findings) > 0) {
    idx <- list(ip_to_first_subnet = list(), hostiface_to_first_subnet = list())
    if (!is.null(model$ip_to_subnets)) {
      for (ip in names(model$ip_to_subnets)) {
        vals <- model$ip_to_subnets[[ip]]
        if (length(vals) > 0) idx$ip_to_first_subnet[[ip]] <- vals[1]
      }
    }
    if (!is.null(model$hostiface_to_subnets)) {
      for (hif in names(model$hostiface_to_subnets)) {
        vals <- model$hostiface_to_subnets[[hif]]
        if (length(vals) > 0) idx$hostiface_to_first_subnet[[hif]] <- vals[1]
      }
    }
    return(cops_network_findings_index(model$findings, idx)$by_subnet)
  }

  list()
}

cops_net_status <- function(findings, zone_name) {
  c <- findings$critical %||% 0L
  w <- findings$warning %||% 0L
  i <- findings$info %||% 0L
  if (c > 0)       return(list(text = "Critical", kind = "bad", color = "#F03E3E"))
  if (w > 0)       return(list(text = "Warning", kind = "warn", color = "#F5A300"))
  if (i > 0)       return(list(text = "Info", kind = "neutral", color = "#4DABF7"))
  if (zone_name == "unknown") return(list(text = "Classification Required", kind = "warn", color = "#F5A300"))
  return(list(text = "Healthy", kind = "good", color = "#2FB344"))
}

cops_net_format_cidr <- function(s) {
  if (identical(s$family, "ipv6")) return(s$cidr)
  if (nzchar(cops_net_or(s$network, ""))) paste0(s$network, "/", s$prefix) else s$cidr
}

# ---------------------------------------------------------------------------
# Render the network infographic as a wide, interactive SVG + HTML card map.
# ---------------------------------------------------------------------------

cops_network_infographic_legacy_ui <- function(model) {
  if (is.null(model) || length(model$subnets) == 0) return(div(class = "cops-empty", "No subnets discovered."))

  findings_map <- cops_net_findings_map(model)

  zones <- list(
    management = list(name = "management", label = "Management", color = "#3fb950", subnets = list()),
    hpc = list(name = "hpc", label = "HPC / Compute", color = "#58a6ff", subnets = list()),
    storage = list(name = "storage", label = "Storage", color = "#f0883e", subnets = list()),
    bmc = list(name = "bmc", label = "BMC / OOB", color = "#a371f7", subnets = list()),
    private = list(name = "private", label = "Internal / Private", color = "#9fcff0", subnets = list()),
    unknown = list(name = "unknown", label = "Unknown", color = "#8b949e", subnets = list())
  )

  for (key in names(model$subnets)) {
    s <- model$subnets[[key]]
    g <- tolower(cops_network_group(s$classification))
    if (is.null(zones[[g]])) g <- "unknown"
    zones[[g]]$subnets[[length(zones[[g]]$subnets) + 1L]] <- s
  }

  for (nm in names(zones)) {
    z <- zones[[nm]]
    # sort subnets by descending node count so big networks appear first
    if (length(z$subnets) > 1) {
      z$subnets <- z$subnets[order(vapply(z$subnets, function(s) s$node_count, 0), decreasing = TRUE)]
    }
    z$nodes <- sum(vapply(z$subnets, function(s) s$node_count, 0))
    z$count <- length(z$subnets)
    z$findings <- list(critical = 0L, warning = 0L, info = 0L)
    for (s in z$subnets) {
      fm <- findings_map[[s$cidr]] %||% list(critical = 0L, warning = 0L, info = 0L)
      for (lvl in names(z$findings)) z$findings[[lvl]] <- z$findings[[lvl]] + fm[[lvl]]
    }
    z$status <- cops_net_status(z$findings, nm)
    zones[[nm]] <- z
  }

  # Drop empty non-unknown zones; always keep unknown if it has rows
  zone_list <- list()
  for (nm in c("management", "hpc", "storage", "bmc", "private", "unknown")) {
    if (length(zones[[nm]]$subnets) > 0 || identical(nm, "unknown")) {
      if (length(zones[[nm]]$subnets) > 0) zone_list[[length(zone_list) + 1L]] <- zones[[nm]]
    }
  }

  n <- max(1, length(zone_list))
  card_w <- 280
  gap_x <- 32
  margin_x <- 40
  svg_w <- max(960, 2 * margin_x + n * card_w + (n - 1) * gap_x)
  root_x <- svg_w / 2
  root_y <- 70
  card_y <- 180
  header_h <- 120
  row_h <- 28
  pad_b <- 12

  heights <- vapply(zone_list, function(z) header_h + length(z$subnets) * row_h + pad_b, 0)
  max_card_h <- max(heights)
  svg_h <- max(600, card_y + max_card_h + 40)

  # Connectors from root to each domain
  connectors <- lapply(seq_along(zone_list), function(idx) {
    z <- zone_list[[idx]]
    x <- margin_x + (idx - 1) * (card_w + gap_x) + card_w / 2
    tags$path(d = sprintf("M %d %d V %d H %d V %d", root_x, root_y + 15, card_y - 30, x, card_y),
              fill = "none", stroke = z$color, "stroke-width" = 2.5,
              "stroke-linecap" = "round")
  })

  # Domain cards as foreignObjects with real HTML
  cards <- lapply(seq_along(zone_list), function(idx) {
    z <- zone_list[[idx]]
    x <- margin_x + (idx - 1) * (card_w + gap_x)
    h <- header_h + length(z$subnets) * row_h + pad_b

    frows <- lapply(z$subnets, function(s) {
      cidr <- cops_net_format_cidr(s)
      full <- cidr
      show <- if (nchar(cidr) > 26) paste0(substr(cidr, 1, 23), "...") else cidr
      density <- if (identical(s$family, "ipv4") && is.finite(s$usable_hosts) && s$usable_hosts > 0) {
        sprintf("%s/%s (%.1f%%)", s$node_count, s$usable_hosts, 100 * s$node_count / s$usable_hosts)
      } else NULL
      title <- if (!is.null(density)) paste0(full, " — ", density, " discovered") else full
      tags$div(class = "cops-net-subnet",
        `data-cidr` = s$cidr,
        title = title,
        onclick = sprintf("Shiny.setInputValue('network_subnet_click', %s, {priority:'event'});",
                          jsonlite::toJSON(s$cidr, auto_unbox = TRUE)),
        tags$div(class = "cops-net-subnet-main",
          tags$span(class = "cops-net-cidr", show),
          if (!is.null(density)) tags$span(class = "cops-net-density", density)
        ),
        tags$span(class = "cops-net-subnet-count", as.character(s$node_count))
      )
    })

    if (length(frows) == 0) {
      frows <- list(tags$div(class = "cops-net-subnet-empty", "No subnets"))
      h <- 140
    }

    status_dot <- tags$span(class = paste("cops-net-status-dot", "cops-net-status-", z$status$kind), "")
    find_badge <- if (z$findings$critical + z$findings$warning + z$findings$info > 0) {
      tags$span(class = "cops-net-findings",
        if (z$findings$critical > 0) tags$span(class = "cops-net-finding-bad", as.character(z$findings$critical)) else NULL,
        if (z$findings$warning > 0) tags$span(class = "cops-net-finding-warn", as.character(z$findings$warning)) else NULL
      )
    } else NULL

    body <- tags$div(class = "cops-net-card",
      style = sprintf("border-top: 4px solid %s; border-left: 4px solid %s;", z$color, z$color),
      tags$div(class = "cops-net-header",
        tags$span(class = "cops-net-title", z$label),
        tags$span(class = "cops-net-status", status_dot, z$status$text, find_badge)
      ),
      tags$div(class = "cops-net-metrics",
        tags$div(class = "cops-net-metric",
          tags$div(class = "cops-net-metric-value", as.character(z$nodes)),
          tags$div(class = "cops-net-metric-label", if (z$nodes == 1) "Node" else "Nodes")
        ),
        tags$div(class = "cops-net-metric",
          tags$div(class = "cops-net-metric-value", as.character(z$count)),
          tags$div(class = "cops-net-metric-label", if (z$count == 1) "Subnet" else "Subnets")
        ),
        if (!is.null(find_badge)) tags$div(class = "cops-net-metric",
          tags$div(class = "cops-net-metric-value",
            as.character(z$findings$critical + z$findings$warning + z$findings$info)),
          tags$div(class = "cops-net-metric-label", "Findings")
        ) else NULL
      ),
      do.call(tags$div, c(list(class = "cops-net-subnets"), frows))
    )

    tags$g(class = "cops-net-domain", `data-zone` = z$name,
      tags$rect(x = x, y = card_y, width = card_w, height = h,
                fill = z$color, opacity = 0.06, stroke = z$color,
                rx = 8, "stroke-width" = 1.5),
      tags$foreignObject(x = x, y = card_y, width = card_w, height = h,
        tags$body(xmlns = "http://www.w3.org/1999/xhtml",
          body
        )
      )
    )
  })

  # Root COPS node
  root_card <- tags$g(class = "cops-net-root",
    tags$foreignObject(x = root_x - 90, y = 10, width = 180, height = 60,
      tags$body(xmlns = "http://www.w3.org/1999/xhtml",
        tags$div(class = "cops-net-root-card",
          tags$div(class = "cops-net-root-title", "COPS"),
          tags$div(class = "cops-net-root-subtitle", "Network Discovery")
        )
      )
    )
  )

  # Controls
  controls <- div(class = "cops-net-controls",
    tags$button(class = "btn btn-sm btn-default", onclick = "copsNetZoom(1.1);", "+", title = "Zoom in"),
    tags$button(class = "btn btn-sm btn-default", onclick = "copsNetZoom(0.9);", "-", title = "Zoom out"),
    tags$button(class = "btn btn-sm btn-default", onclick = "copsNetReset();", "Fit", title = "Reset zoom"),
    tags$button(class = "btn btn-sm btn-default", onclick = "copsNetExpandAll();",
                "Expand", title = "Expand is not yet implemented", disabled = "disabled")
  )

  svg <- tags$div(class = "cops-net-topology-wrap", id = "cops-net-topo-wrap",
    style = "overflow: auto; width: 100%; max-height: 85vh;",
    tags$svg(id = "cops-net-topo-svg", width = "100%", height = as.character(svg_h),
             viewBox = paste(0, 0, svg_w, svg_h), preserveAspectRatio = "xMidYMid meet",
             `aria-label` = "COPS network topology diagram",
             tags$defs(
               tags$filter(id = "cops-net-glow", x = "-20%", y = "-20%", width = "140%", height = "140%",
                 tags$feGaussianBlur(stdDeviation = 2.5, result = "blur"),
                 tags$feComposite(`in` = "SourceGraphic", in2 = "blur", operator = "over")
               )
             ),
             tags$rect(x = 0, y = 0, width = svg_w, height = svg_h, fill = "var(--cops-net-bg)", rx = 6),
             root_card,
             do.call(tags$g, c(list(class = "cops-net-connectors"), connectors)),
             do.call(tags$g, c(list(class = "cops-net-cards"), cards))
    )
  )

  js <- tags$script(HTML("
    function copsNetZoom(factor) {
      var wrap = document.getElementById('cops-net-topo-wrap');
      var svg = document.getElementById('cops-net-topo-svg');
      if (!wrap || !svg) return;
      var current = parseFloat(wrap.dataset.scale || '1');
      current = Math.max(0.5, Math.min(2.5, current * factor));
      wrap.dataset.scale = current;
      wrap.style.transform = 'scale(' + current + ')';
      wrap.style.transformOrigin = 'top center';
      // expand container so the scaled SVG is scrollable
      wrap.parentElement.style.minWidth = (svg.clientWidth * current) + 'px';
    }
    function copsNetReset() {
      var wrap = document.getElementById('cops-net-topo-wrap');
      if (!wrap) return;
      wrap.dataset.scale = '1';
      wrap.style.transform = 'scale(1)';
      wrap.parentElement.style.minWidth = '';
    }
    function copsNetExpandAll() { }
    // Reset zoom when tab becomes visible to avoid stale transforms
    $(document).on('shiny:value', function(event) {
      if (event && event.name === 'network_infographic') copsNetReset();
    });
  "))

  tagList(
    div(class = "cops-net-topology-legend",
      tags$span(class = "cops-net-legend-dot", style = "background:#3fb950;"), "Management",
      tags$span(class = "cops-net-legend-dot", style = "background:#58a6ff;"), "HPC",
      tags$span(class = "cops-net-legend-dot", style = "background:#f0883e;"), "Storage",
      tags$span(class = "cops-net-legend-dot", style = "background:#a371f7;"), "BMC",
      tags$span(class = "cops-net-legend-dot", style = "background:#9fcff0;"), "Private",
      tags$span(class = "cops-net-legend-dot", style = "background:#8b949e;"), "Unknown"
    ),
    div(class = "cops-net-topology-frame", style = "position: relative; width: 100%;",
      controls,
      svg
    ),
    js
  )
}

cops_network_infographic_ui <- function() {
  tagList(
    div(class = "cops-net-topology-legend", `aria-label` = "Network domain legend",
      tags$span(class = "cops-net-legend-item", tags$span(class = "cops-net-legend-dot", style = "background:#3fb950;"), "Management"),
      tags$span(class = "cops-net-legend-item", tags$span(class = "cops-net-legend-dot", style = "background:#58a6ff;"), "HPC / Compute"),
      tags$span(class = "cops-net-legend-item", tags$span(class = "cops-net-legend-dot", style = "background:#f0883e;"), "Storage"),
      tags$span(class = "cops-net-legend-item", tags$span(class = "cops-net-legend-dot", style = "background:#a371f7;"), "BMC / OOB"),
      tags$span(class = "cops-net-legend-item", tags$span(class = "cops-net-legend-dot", style = "background:#9fcff0;"), "Internal / Private"),
      tags$span(class = "cops-net-legend-item", tags$span(class = "cops-net-legend-dot", style = "background:#8b949e;"), "Unknown")
    ),
    div(class = "cops-net-flow-frame", id = "cops-net-flow-frame",
      div(class = "cops-net-controls",
        tags$button(type = "button", class = "btn btn-sm btn-default", onclick = "copsFlowZoom(1.1);", shiny::icon("plus"), tags$span(class = "sr-only", "Zoom in"), title = "Zoom in"),
        tags$button(type = "button", class = "btn btn-sm btn-default", onclick = "copsFlowZoom(0.9);", shiny::icon("minus"), tags$span(class = "sr-only", "Zoom out"), title = "Zoom out"),
        tags$button(type = "button", class = "btn btn-sm btn-default cops-net-fit-button", onclick = "copsFlowFit();", shiny::icon("expand-arrows-alt"), " Fit", title = "Fit topology")
      ),
      div(class = "cops-net-flow-viewport", id = "cops-net-flow-viewport", tabindex = "0",
        div(class = "cops-net-flow-stage", id = "cops-net-flow-stage",
          tags$svg(class = "cops-net-flow-connectors", id = "cops-net-flow-connectors", `aria-hidden` = "true"),
          div(class = "cops-net-root-card cops-net-flow-root", id = "cops-net-flow-root"),
          div(class = "cops-net-flow-domains", id = "cops-net-flow-domains")
        )
      ),
      div(class = "cops-net-flow-status", id = "cops-net-flow-status", role = "status", `aria-live` = "polite",
          "Loading network topology\u2026")
    )
  )
}

#' Modal detail panel for a selected subnet.
cops_network_subnet_detail_ui <- function(s) {
  if (is.null(s)) return(div(class = "cops-empty", "No subnet selected."))

  density <- if (identical(s$family, "ipv4") && is.finite(s$usable_hosts) && s$usable_hosts > 0) {
    sprintf("%d discovered / %d usable (%.2f%%)", s$node_count, s$usable_hosts, 100 * s$node_count / s$usable_hosts)
  } else "n/a (IPv6 / no capacity data)"

  interfaces_by_host <- split(s$interfaces, vapply(s$interfaces, function(i) cops_net_or(i$hostname, "Unknown"), character(1)))
  interfaces_by_host <- interfaces_by_host[order(tolower(names(interfaces_by_host)))]
  host_rows <- lapply(names(interfaces_by_host), function(hostname) {
    ifaces <- interfaces_by_host[[hostname]]
    clusters <- sort(unique(vapply(ifaces, function(i) cops_net_or(i$cluster, "Unassigned"), character(1))))
    hardware <- sort(unique(toupper(vapply(ifaces, function(i) cops_net_or(i$node_profile %||% i$node_type, "Unspecified"), character(1)))))
    interface_names <- sort(unique(vapply(ifaces, function(i) cops_net_or(i$interface, ""), character(1))))
    interface_names <- interface_names[nzchar(interface_names)]
    addresses <- unique(unlist(lapply(ifaces, function(i) c(i$ipv4 %||% character(0), i$ipv6 %||% character(0))), use.names = FALSE))
    tags$div(class = "cops-net-detail-row cops-net-detail-host-row", role = "row",
      tags$button(type = "button", class = "cops-net-detail-host cops-net-detail-host-link",
        onclick = sprintf("Shiny.setInputValue('node_click', %s, {priority:'event'});",
                          jsonlite::toJSON(hostname, auto_unbox = TRUE)), hostname),
      tags$span(class = "cops-net-detail-cluster", paste(clusters[nzchar(clusters)], collapse = ", ")),
      tags$span(class = "cops-net-detail-hardware", paste(hardware[nzchar(hardware)], collapse = ", ")),
      tags$span(class = "cops-net-detail-iface", paste(interface_names, collapse = ", ")),
      tags$span(class = "cops-net-detail-ipv4", paste(addresses, collapse = ", "))
    )
  })

  detail_header <- function(labels, extra_class = "") {
    do.call(tags$div, c(list(class = paste("cops-net-detail-row cops-net-detail-header-row", extra_class), role = "row"),
      lapply(labels, function(label) tags$span(role = "columnheader", label))))
  }

  top_rows <- lapply(head(s$interfaces, 15), function(i) {
    tags$div(class = "cops-net-detail-row",
      tags$button(type = "button", class = "cops-net-detail-host cops-net-detail-host-link",
        onclick = sprintf("Shiny.setInputValue('node_click', %s, {priority:'event'});",
                          jsonlite::toJSON(cops_net_or(i$hostname, ""), auto_unbox = TRUE)),
        cops_net_or(i$hostname, "")),
      tags$span(class = "cops-net-detail-iface", cops_net_or(i$interface, "")),
      tags$span(class = "cops-net-detail-mac", cops_net_or(i$mac, "")),
      tags$span(class = "cops-net-detail-state", cops_net_or(i$state, "")),
      tags$span(class = "cops-net-detail-ipv4", paste(i$ipv4, collapse = ", "))
    )
  })

  tagList(
    div(class = "cops-net-detail-summary",
      div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "CIDR"),
        div(class = "cops-net-detail-value cops-net-mono", s$cidr)
      ),
      div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "Family"),
        div(class = "cops-net-detail-value", s$family)
      ),
      div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "Classification"),
        div(class = "cops-net-detail-value", s$classification)
      ),
      div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "Nodes"),
        div(class = "cops-net-detail-value", as.character(s$node_count))
      ),
      div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "Interfaces"),
        div(class = "cops-net-detail-value", as.character(s$interface_count))
      ),
      div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "Discovered density"),
        div(class = "cops-net-detail-value", density)
      ),
      if (nzchar(cops_net_or(s$gateway, ""))) div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "Gateway"),
        div(class = "cops-net-detail-value cops-net-mono", s$gateway)
      ) else NULL,
      if (is.finite(s$vlan %||% NA)) div(class = "cops-net-detail-block",
        div(class = "cops-net-detail-label", "VLAN"),
        div(class = "cops-net-detail-value", as.character(s$vlan))
      ) else NULL
    ),
    div(class = "cops-net-detail-section", sprintf("Nodes (%d)", length(host_rows))),
    do.call(tags$div, c(list(class = "cops-net-detail-table cops-net-detail-host-table", role = "table"),
      list(detail_header(c("Node", "Cluster", "Hardware", "Interfaces", "Addresses"), "cops-net-detail-host-row")),
      unname(host_rows))),
    div(class = "cops-net-detail-section", "Top interfaces"),
    do.call(tags$div, c(list(class = "cops-net-detail-table", role = "table"),
      list(detail_header(c("Node", "Interface", "MAC", "State", "IPv4"))),
      top_rows))
  )
}

#' Render the visNetwork topology widget.
cops_network_vis <- function(model) {
  if (is.null(model)) return(NULL)
  ge <- cops_network_nodes_edges(model)
  if (is.null(ge)) return(NULL)

  group_colors <- list(
    management = list(color = list(background = "#16351f", border = "#2b5c3a", highlight = "#3fb950")),
    bmc = list(color = list(background = "#2d1b4e", border = "#5a3d8a", highlight = "#a371f7")),
    hpc = list(color = list(background = "#0d2a4a", border = "#1a4a7a", highlight = "#58a6ff")),
    storage = list(color = list(background = "#3d2410", border = "#7a4a20", highlight = "#f0883e")),
    private = list(color = list(background = "#1b2634", border = "#2e4a63", highlight = "#9fcff0")),
    bond = list(color = list(background = "#2d1b3a", border = "#5a3d6a", highlight = "#d2a8ff")),
    bridge = list(color = list(background = "#0d2d4a", border = "#1a4a7a", highlight = "#79c0ff")),
    vlan = list(color = list(background = "#3a1020", border = "#7a2040", highlight = "#f778ba")),
    loopback = list(color = list(background = "#232936", border = "#39414f", highlight = "#6c757d")),
    cpu = list(color = list(background = "#0d2a4a", border = "#1a4a7a", highlight = "#58a6ff")),
    gpu = list(color = list(background = "#3d2410", border = "#7a4a20", highlight = "#f0883e")),
    root = list(color = list(background = "#30363d", border = "#484f58", highlight = "#ffffff"))
  )

  visNetwork::visNetwork(ge$nodes, ge$edges, main = "COPS Network Topology") |>
    visNetwork::visGroups(groupname = "management", color = "#3fb950") |>
    visNetwork::visGroups(groupname = "bmc", color = "#a371f7") |>
    visNetwork::visGroups(groupname = "hpc", color = "#58a6ff") |>
    visNetwork::visGroups(groupname = "storage", color = "#f0883e") |>
    visNetwork::visGroups(groupname = "private", color = "#9fcff0") |>
    visNetwork::visGroups(groupname = "cpu", color = "#58a6ff") |>
    visNetwork::visGroups(groupname = "gpu", color = "#f0883e") |>
    visNetwork::visPhysics(solver = "forceAtlas2Based",
                           forceAtlas2Based = list(gravitationalConstant = -80, centralGravity = 0.005, springLength = 100, springConstant = 0.18),
                           maxVelocity = 50, minVelocity = 0.1, stabilization = list(iterations = 150)) |>
    visNetwork::visEdges(smooth = list(type = "dynamic"), color = list(color = "#8b949e", highlight = "#ffffff")) |>
    visNetwork::visNodes(font = list(color = "#ffffff", face = "monospace"), borderWidth = 2) |>
    visNetwork::visOptions(highlightNearest = list(enabled = TRUE, degree = 1, hover = TRUE),
                           nodesIdSelection = FALSE,
                           collapse = TRUE) |>
    visNetwork::visInteraction(hover = TRUE, zoomView = TRUE, dragView = TRUE) |>
    visNetwork::visLegend(zoom = TRUE, position = "right")
}

#' Render a list of findings with level badges.
cops_network_findings_ui <- function(model) {
  if (is.null(model) || length(model$findings) == 0) {
    return(div(class = "cops-network-findings-empty",
      span(class = "cops-network-findings-empty-icon", shiny::icon("check-circle")),
      div(tags$h4("No active network findings"), tags$p("Discovery, interface state, addressing, and route checks are currently clear."))
    ))
  }

  level_kind <- function(l) switch(l, critical = "bad", warning = "warn", info = "neutral", "neutral")
  levels <- tolower(vapply(model$findings, function(f) cops_net_or(f$level, "info"), character(1)))
  counts <- table(factor(levels, levels = c("critical", "warning", "info")))
  priority <- match(levels, c("critical", "warning", "info"), nomatch = 4L)
  ordered_findings <- model$findings[order(priority, seq_along(priority))]
  visible_findings <- head(ordered_findings, 100L)
  hidden_count <- max(0L, length(model$findings) - length(visible_findings))
  items <- lapply(visible_findings, function(f) {
    level <- tolower(cops_net_or(f$level, "info"))
    div(class = paste("cops-network-finding", paste0("is-", level)),
      div(class = "cops-network-finding-marker",
        shiny::icon(if (level == "critical") "times-circle" else if (level == "warning") "exclamation-triangle" else "info-circle")
      ),
      div(class = "cops-network-finding-content",
        div(class = "cops-network-finding-head",
          span(class = "cops-network-finding-category", f$category),
          cops_pill(toupper(level), level_kind(level))
        ),
        div(class = "cops-network-finding-message", f$message),
        if (nzchar(cops_net_or(f$recommendation, ""))) div(class = "cops-network-finding-recommendation",
          span("Recommended action"), f$recommendation) else NULL
      )
    )
  })
  tagList(
    div(class = "cops-network-findings-summary",
      div(class = "cops-network-findings-summary-copy",
        span(class = "cops-network-findings-total", as.character(length(model$findings))),
        div(tags$strong("Active observations"),
            tags$span(if (hidden_count > 0L) sprintf("Showing the highest-priority %d", length(visible_findings)) else "Ordered by discovery priority"))
      ),
      div(class = "cops-network-findings-counts",
        cops_pill(sprintf("%d critical", counts[["critical"]]), "bad"),
        cops_pill(sprintf("%d warning", counts[["warning"]]), "warn"),
        cops_pill(sprintf("%d info", counts[["info"]]), "neutral")
      )
    ),
    do.call(tags$div, c(list(class = "cops-network-findings-list"), items)),
    if (hidden_count > 0L) div(class = "cops-network-findings-more",
      shiny::icon("layer-group"),
      span(sprintf("%s additional informational observations are summarized here to keep the page responsive. The complete collection remains available in Export JSON.",
                   format(hidden_count, big.mark = ",")))
    ) else NULL
  )
}

# ---------------------------------------------------------------------------
# Client-side progressive network topology tree
# ---------------------------------------------------------------------------

#' Tree container with toolbar and detail panel.
cops_network_tree_ui <- function(model = NULL) {
  if (is.null(model) || is.null(model$tree_index)) {
    return(div(class = "cops-empty", "No network data. Run a full refresh to discover interfaces."))
  }

  tagList(
    div(class = "cops-network-tree-toolbar",
      tags$button(class = "btn btn-sm btn-default", onclick = "copsTreeExpandAll();", "Expand all"),
      tags$button(class = "btn btn-sm btn-default", onclick = "copsTreeCollapseAll();", "Collapse all"),
      tags$button(class = "btn btn-sm btn-default", onclick = "copsTreeResetView();", "Reset view"),
      tags$button(class = "btn btn-sm btn-default", onclick = "copsTreeDoSearch();", "Find")
    ),
    div(class = "cops-network-tree-breadcrumb", id = "cops-network-tree-breadcrumb", "Select a node for details"),
    div(class = "cops-network-tree-layout",
      div(class = "cops-network-tree-panel",
        div(class = "cops-tree", id = "cops-network-tree", role = "tree", `aria-label` = "Network topology tree")
      ),
      div(class = "cops-network-tree-detail",
        uiOutput("network_tree_detail")
      )
    )
  )
}

#' Render the selected node detail panel.
cops_network_tree_detail_ui <- function(detail) {
  if (is.null(detail) || is.null(detail$fields) || length(detail$fields) == 0) {
    return(div(class = "cops-empty", "Select a node in the tree to see details."))
  }

  level_kind <- function(l) switch(l, critical = "bad", warning = "warn", info = "neutral", "neutral")

  finding_badges <- NULL
  if (is.list(detail$findings)) {
    f <- detail$findings
    if (sum(f$critical, f$warning, f$info, na.rm = TRUE) > 0) {
      finding_badges <- div(class = "cops-tree-detail-badges",
        if (f$critical > 0) cops_pill(as.character(f$critical), "bad") else NULL,
        if (f$warning > 0) cops_pill(as.character(f$warning), "warn") else NULL,
        if (f$info > 0) cops_pill(as.character(f$info), "neutral") else NULL
      )
    }
  }

  rows <- lapply(names(detail$fields), function(k) {
    div(class = "cops-tree-detail-row",
      div(class = "cops-tree-detail-key", k),
      div(class = "cops-tree-detail-val", as.character(detail$fields[[k]]))
    )
  })

  div(class = "cops-tree-detail",
    div(class = "cops-tree-detail-header",
      div(class = "cops-tree-detail-title", detail$title),
      finding_badges
    ),
    div(class = "cops-tree-detail-body", do.call(tagList, rows))
  )
}
