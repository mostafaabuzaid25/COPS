# =============================================================================
# network_ui.R — Shiny UI for the Network Topology tab
# =============================================================================

#' Full tab UI for the Network Topology page.
ksl_network_tab <- function() {
  div(style = "padding: 12px 14px;",
    uiOutput("network_overview"),
    uiOutput("network_toolbar"),
    uiOutput("network_main")
  )
}

#' Dashboard cards at the top of the Network tab.
ksl_network_overview_ui <- function(model) {
  if (is.null(model)) return(div(class = "ksl-empty", "No network data. Run a full refresh to discover interfaces."))

  card <- function(title, value, kind = "neutral") {
    div(class = "ksl-section", style = "padding: 12px;",
      div(class = "ksl-section-title", title),
      div(class = "ksl-value", style = "font-size: 22px; margin-top: 6px;", value),
      div(class = "ksl-pill", style = "margin-top: 8px;",
          ksl_pill(if (kind == "good") "Healthy" else kind, kind))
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
ksl_network_toolbar_ui <- function(model) {
  if (is.null(model)) return(NULL)

  subnet_choices <- c("All subnets" = "", names(model$subnets))
  node_choices <- c("All nodes" = "", model$node_names)

  div(class = "ksl-toolbar",
    div(class = "ksl-toolbar-left",
      textInput("network_search", "Search", placeholder = "hostname / IP / MAC", width = "180px"),
      selectInput("network_filter_subnet", "Subnet", choices = subnet_choices, selected = "", width = "160px"),
      selectInput("network_filter_node", "Node", choices = node_choices, selected = "", width = "160px"),
      selectInput("network_filter_class", "Class", choices = c("All" = "", "Management" = "Management", "HPC" = "HPC / Fabric", "Production" = "Production / HPC", "BMC" = "BMC / OOB", "Storage" = "Storage", "Private" = "Internal / Private", "Unknown" = "Unknown"), selected = "", width = "140px")
    ),
    div(class = "ksl-toolbar-right",
      downloadButton("network_download_csv", "CSV", class = "btn btn-sm btn-default"),
      downloadButton("network_download_json", "JSON", class = "btn btn-sm btn-default"),
      downloadButton("network_download_report", "Report", class = "btn btn-sm btn-default")
    )
  )
}

#' Main body with tabset of topology, infographic, tables and health.
ksl_network_main_ui <- function() {
  tabsetPanel(id = "network_tabs", type = "tabs",
    tabPanel("Topology", visNetwork::visNetworkOutput("network_graph", height = "600px")),
    tabPanel("Infographic", uiOutput("network_infographic")),
    tabPanel("Subnets", DT::DTOutput("network_subnets_table")),
    tabPanel("Interfaces", DT::DTOutput("network_interfaces_table")),
    tabPanel("Routes", DT::DTOutput("network_routes_table")),
    tabPanel("BMC", DT::DTOutput("network_bmc_table")),
    tabPanel("Health / Findings", uiOutput("network_findings"))
  )
}

#' Render the visNetwork topology widget.
ksl_network_vis <- function(model) {
  if (is.null(model)) return(NULL)
  ge <- ksl_network_nodes_edges(model)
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

#' Render the network infographic as a simple SVG zone map.
ksl_network_infographic_ui <- function(model) {
  if (is.null(model) || length(model$subnets) == 0) return(div(class = "ksl-empty", "No subnets discovered."))

  zones <- list(
    management = list(label = "Management", color = "#3fb950", subnets = list()),
    hpc = list(label = "HPC / Compute", color = "#58a6ff", subnets = list()),
    storage = list(label = "Storage", color = "#f0883e", subnets = list()),
    bmc = list(label = "BMC / OOB", color = "#a371f7", subnets = list()),
    private = list(label = "Internal / Private", color = "#9fcff0", subnets = list()),
    unknown = list(label = "Unknown", color = "#8b949e", subnets = list())
  )

  for (key in names(model$subnets)) {
    s <- model$subnets[[key]]
    g <- tolower(ksl_network_group(s$classification))
    if (is.null(zones[[g]])) g <- "unknown"
    zones[[g]]$subnets[[length(zones[[g]]$subnets) + 1L]] <- s
  }

  y <- 20
  svg_items <- list()
  svg_items[[length(svg_items) + 1L]] <- shiny::tags$rect(x = 0, y = 0, width = 880, height = 480, fill = "#0d1117", rx = 4)
  svg_items[[length(svg_items) + 1L]] <- shiny::tags$text(x = 440, y = 30, fill = "#8b949e", "font-size" = "14", "font-family" = "monospace", "text-anchor" = "middle", "DATA CENTER NETWORK")
  svg_items[[length(svg_items) + 1L]] <- shiny::tags$rect(x = 420, y = 50, width = 120, height = 40, fill = "#30363d", stroke = "#8b949e", rx = 4)
  svg_items[[length(svg_items) + 1L]] <- shiny::tags$text(x = 480, y = 75, fill = "#ffffff", "font-size" = "12", "font-family" = "monospace", "text-anchor" = "middle", "COPS")

  x <- 40
  for (nm in names(zones)) {
    z <- zones[[nm]]
    count <- length(z$subnets)
    if (count == 0 && nm != "unknown") next
    height <- max(80, 40 + count * 22)
    nodes <- sum(vapply(z$subnets, function(s) s$node_count, integer(1)))
    svg_items[[length(svg_items) + 1L]] <- shiny::tags$line(x1 = 480, y1 = 90, x2 = x + 60, y2 = 130, stroke = z$color, "stroke-width" = 2)
    svg_items[[length(svg_items) + 1L]] <- shiny::tags$rect(x = x, y = 130, width = 160, height = height, fill = z$color, opacity = 0.15, stroke = z$color, rx = 4)
    svg_items[[length(svg_items) + 1L]] <- shiny::tags$text(x = x + 80, y = 155, fill = z$color, "font-size" = "12", "font-family" = "monospace", "font-weight" = "bold", "text-anchor" = "middle", z$label)
    svg_items[[length(svg_items) + 1L]] <- shiny::tags$text(x = x + 80, y = 175, fill = "#8b949e", "font-size" = "10", "font-family" = "monospace", "text-anchor" = "middle", sprintf("%d subnet%s  %d node%s", count, if (count == 1) "" else "s", nodes, if (nodes == 1) "" else "s"))
    yy <- 200
    for (s in z$subnets) {
      txt <- if (nzchar(s$network)) paste0(s$network, "/", s$prefix) else s$cidr
      svg_items[[length(svg_items) + 1L]] <- shiny::tags$text(x = x + 10, y = yy, fill = "#c9d1d9", "font-size" = "9", "font-family" = "monospace", txt)
      svg_items[[length(svg_items) + 1L]] <- shiny::tags$text(x = x + 150, y = yy, fill = "#8b949e", "font-size" = "9", "font-family" = "monospace", "text-anchor" = "end", as.character(s$node_count))
      yy <- yy + 20
      if (yy > 130 + height - 15) break
    }
    x <- x + 180
  }

  shiny::tags$svg(width = "100%", height = "480px", viewBox = "0 0 880 480",
           style = "border: 1px solid var(--ksl-border); border-radius: 4px;",
           svg_items)
}

#' Render a list of findings with level badges.
ksl_network_findings_ui <- function(model) {
  if (is.null(model) || length(model$findings) == 0) return(div(class = "ksl-empty", "No network health findings."))

  level_kind <- function(l) switch(l, critical = "bad", warning = "warn", info = "neutral", "neutral")
  items <- lapply(model$findings, function(f) {
    div(class = "ksl-section", style = "padding: 10px 14px; margin: 6px 0;",
      div(class = "ksl-toolbar-left",
        ksl_pill(toupper(f$level), level_kind(f$level)),
        span(style = "margin-left: 8px; color: var(--ksl-text); font-weight: 600;", f$category)
      ),
      div(style = "margin-top: 6px; color: var(--ksl-text);", f$message),
      if (nzchar(ksl_net_or(f$recommendation, ""))) div(style = "margin-top: 4px; color: var(--ksl-text-dim); font-size: 12px;",
                                                          paste("Recommendation:", f$recommendation)) else NULL
    )
  })
  do.call(tagList, items)
}
