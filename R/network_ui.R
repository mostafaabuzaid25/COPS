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
    cops_page_header("Network Discovery",
      eyebrow = "Infrastructure",
      icon_name = "project-diagram",
      description = paste0("Explore the data-center network from domains ",
        "and subnets through hardware groups, clusters, nodes, ",
        "interfaces, routes, and out-of-band management."),
      meta = div(class = "cops-config-badges",
        cops_config_badge(if (ready) "Discovery ready" else "Awaiting snapshot",
                          if (ready) "check-circle" else "clock",
                          if (ready) "good" else "warn"),
        cops_config_badge(sprintf("%s nodes", format(node_count, big.mark = ",")),
                          "server", "info"),
        cops_config_badge(sprintf("%s subnets", format(subnet_count, big.mark = ",")),
                          "network-wired", "neutral"))),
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
  if (is.null(s)) return(cops_ds_empty("No subnet selected."))

  density <- if (identical(s$family, "ipv4") && is.finite(s$usable_hosts) && s$usable_hosts > 0) {
    sprintf("%d discovered / %d usable (%.2f%%)", s$node_count, s$usable_hosts, 100 * s$node_count / s$usable_hosts)
  } else "n/a (IPv6 / no capacity data)"

  interfaces_by_host <- split(s$interfaces, vapply(s$interfaces, function(i) cops_net_or(i$hostname, "Unknown"), character(1)))
  interfaces_by_host <- interfaces_by_host[order(tolower(names(interfaces_by_host)))]
  host_rows <- lapply(names(interfaces_by_host), function(hostname) {
    ifaces <- interfaces_by_host[[hostname]]
    clusters <- sort(unique(vapply(ifaces, function(i) cops_net_or(i$cluster, "Unassigned"), character(1))))
    hardware <- sort(unique(cops_display_labels(vapply(ifaces, function(i) cops_net_or(i$node_profile %||% i$node_type, "Unspecified"), character(1)))))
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
          cops_pill(cops_display_label(level), level_kind(level))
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
    return(cops_ds_empty("No network data. Run a full refresh to discover interfaces."))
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
    return(cops_ds_empty("Select a node in the tree to see details."))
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
