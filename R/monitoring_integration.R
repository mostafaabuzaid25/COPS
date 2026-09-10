# R/monitoring_integration.R — "Monitoring Integration" / "Exporter Setup" admin page.
#
# This module provides data and a Shiny UI for the COPS administrator page that
# shows exporter status, configuration, and manual installation instructions.
# It never installs, upgrades, or modifies remote nodes.

#' Build a data frame of exporter status for all inventory nodes.
#'
#' @param token Optional X-COPS-Token for authenticated endpoints.
#' @return data.frame with one row per node.
cops_monitoring_integration_status <- function(token = "") {
  racks <- tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !"hostname" %in% names(racks)) {
    return(data.frame(
      node = character(0),
      host = character(0),
      type = character(0),
      configured = logical(0),
      dns_resolved = logical(0),
      tcp_reachable = logical(0),
      http_reachable = logical(0),
      healthy = logical(0),
      version = character(0),
      last_success = character(0),
      failure_reason = character(0),
      stringsAsFactors = FALSE
    ))
  }
  port <- suppressWarnings(as.integer(Sys.getenv("COPS_EXPORTER_PORT", "3835")))
  if (is.na(port) || port < 1L) port <- 3835L
  rows <- list()
  for (i in seq_len(nrow(racks))) {
    node <- as.character(racks$hostname[i])
    if (!nzchar(node)) next
    st <- cops_node_exporter_status(node, token = token)
    d <- if (isTRUE(st$ok) && !is.null(st$data)) st$data else list(
      node = node, host = "", configured = FALSE, dns_resolved = FALSE,
      tcp_reachable = FALSE, http_reachable = FALSE, healthy = FALSE,
      version = "", last_success = "", failure_reason = "not_checked"
    )
    type <- if ("type" %in% names(racks)) as.character(racks$type[i]) else ""
    rows[[length(rows) + 1L]] <- data.frame(
      node = node,
      host = if (!is.null(d$host)) as.character(d$host) else "",
      type = type,
      configured = isTRUE(d$configured),
      dns_resolved = isTRUE(d$dns_resolved),
      tcp_reachable = isTRUE(d$tcp_reachable),
      http_reachable = isTRUE(d$http_reachable),
      healthy = isTRUE(d$healthy),
      version = if (!is.null(d$version)) as.character(d$version) else "",
      last_success = if (!is.null(d$last_success)) as.character(d$last_success) else "",
      failure_reason = if (!is.null(d$failure_reason)) as.character(d$failure_reason) else "",
      stringsAsFactors = FALSE
    )
  }
  do.call(rbind, rows)
}

#' Test monitoring API connectivity for a single node.
#'
#' @param node  node name
#' @param token X-COPS-Token
#' @return status list from cops_svc_monitoring_test().
cops_monitoring_integration_test <- function(node, token = "") {
  st <- cops_node_exporter_status(node, token = token)
  if (!isTRUE(st$ok) || is.null(st$data)) {
    return(list(ok = FALSE, message = "Could not resolve exporter host for node", status = list()))
  }
  host <- as.character(st$data$host)[1L]
  if (!nzchar(host)) host <- node
  port <- suppressWarnings(as.integer(Sys.getenv("COPS_EXPORTER_PORT", "3835")))
  if (is.na(port) || port < 1L) port <- 3835L
  cops_svc_monitoring_test(host, port = port, token = token)
}

#' Return the recommended exporter configuration as a character vector.
cops_monitoring_integration_instructions <- function() {
  c(
    "COPS can deploy or upgrade the exporter from Config > Infrastructure > Install Exporter.",
    "For a single node, run the installer directly from the management host:",
    "",
    "  /opt/COPS/bin/cops-exporter-install --install --limit <node>",
    "",
    "Manual per-node setup (for sites that prefer no automation):",
    "  1. Copy bin/cops-exporter to /usr/local/bin/cops-exporter on the node.",
    "  2. Create /etc/systemd/system/cops-exporter.service (see docs/installation.md).",
    "  3. Create /etc/cops-hpc-ops/exporter.token with the shared action token.",
    "  4. systemctl daemon-reload && systemctl enable --now cops-exporter.service",
    "  5. Open the exporter port (default 3835) to the COPS management host only.",
    "",
    "Validation command from the COPS management host:",
    "  curl -s --max-time 15 http://<node>:3835/health",
    "",
    "Expected output: ok",
    "",
    "The 'Test Connection' button on this page verifies HTTP connectivity only;",
    "it never installs or modifies the target node."
  )
}

#' Shiny UI for the Monitoring Integration admin page.
#'
#' @param id Shiny namespace id.
cops_monitoring_integration_ui <- function(id) {
  ns <- shiny::NS(id)
  shiny::tagList(
    shiny::h2("Monitoring Integration / Exporter Setup"),
    shiny::p("COPS collects operating-system telemetry through a native HTTP exporter ",
             "that must be installed and configured by the site administrator. ",
             "Use Config > Infrastructure > ", shiny::tags$strong("Install Exporter"),
             " to deploy/upgrade the exporter on the whole fleet, or run ",
             shiny::tags$code("bin/cops-exporter-install --install --limit <node>"),
             " for one-off manual deployment."),
    shiny::hr(),
    shiny::h3("Manual Installation Instructions"),
    shiny::verbatimTextOutput(ns("instructions")),
    shiny::hr(),
    shiny::h3("Exporter Status"),
    shiny::fluidRow(
      shiny::column(3, shiny::actionButton(ns("refresh"), "Refresh Status", icon = shiny::icon("sync"))),
      shiny::column(9, shiny::uiOutput(ns("summary")))
    ),
    shiny::br(),
    DT::dataTableOutput(ns("status_table")),
    shiny::hr(),
    shiny::h3("Test Connection"),
    shiny::fluidRow(
      shiny::column(4, shiny::textInput(ns("test_node"), "Node", value = "")),
      shiny::column(2, shiny::actionButton(ns("test"), "Test Connection", icon = shiny::icon("plug")))
    ),
    shiny::verbatimTextOutput(ns("test_result"))
  )
}

#' Shiny server logic for the Monitoring Integration admin page.
#'
#' @param id Shiny namespace id.
#' @param token reactive or character X-COPS-Token
cops_monitoring_integration_server <- function(id, token = "") {
  shiny::moduleServer(id, function(input, output, session) {
    ns <- session$ns
    status <- shiny::reactiveVal(data.frame(
      node = character(0), host = character(0), type = character(0),
      configured = logical(0), dns_resolved = logical(0),
      tcp_reachable = logical(0), http_reachable = logical(0),
      healthy = logical(0), version = character(0),
      last_success = character(0), failure_reason = character(0),
      stringsAsFactors = FALSE
    ))

    shiny::observeEvent(input$refresh, {
      status(cops_monitoring_integration_status(token))
    })

    output$instructions <- shiny::renderText({
      paste(cops_monitoring_integration_instructions(), collapse = "\n")
    })

    output$summary <- shiny::renderUI({
      df <- status()
      total <- nrow(df)
      ok <- if (total > 0) sum(df$http_reachable, na.rm = TRUE) else 0
      shiny::p(sprintf("Total: %d  Reachable: %d  Unreachable: %d", total, ok, total - ok))
    })

    output$status_table <- DT::renderDataTable({
      status()
    }, options = list(pageLength = 25, scrollX = TRUE), rownames = FALSE)

    test_result <- shiny::reactiveVal("")

    shiny::observeEvent(input$test, {
      node <- shiny::req(input$test_node)
      node <- cops_validate_node(node)
      if (is.null(node)) {
        test_result("Invalid node name")
      } else {
        res <- cops_monitoring_integration_test(node, token = token)
        test_result(jsonlite::toJSON(res, auto_unbox = TRUE, pretty = TRUE))
      }
    })

    output$test_result <- shiny::renderText({
      test_result()
    })
  })
}
