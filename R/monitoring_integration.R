# R/monitoring_integration.R — "Monitoring Integration" / "Exporter Setup" admin page.
#
# This module provides data and a Shiny UI for the COPS administrator page that
# shows exporter status, configuration, and manual installation instructions.
# It never installs, upgrades, or modifies remote nodes.

#' Build a data frame of exporter status for all inventory nodes.
#'
#' @param token Optional X-COPS-Token for authenticated endpoints.
#' @return data.frame with one row per node.
cops_monitoring_integration_status <- function(token = "", timeout = 15L, rds = NULL) {
  racks <- tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !"hostname" %in% names(racks)) {
    return(data.frame(
      node = character(0),
      host = character(0),
      profile = character(0),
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
  port <- cops_agent_port()

  save_progress <- function(df) {
    if (is.null(rds) || !nzchar(rds)) return()
    tmp <- paste0(rds, ".tmp")
    tryCatch({
      saveRDS(df, tmp)
      if (file.exists(tmp)) file.rename(tmp, rds)
    }, error = function(e) cops_swallow_log("monitoring progress save", e))
  }

  empty <- data.frame(
    node = character(0), host = character(0), profile = character(0),
    configured = logical(0), dns_resolved = logical(0),
    tcp_reachable = logical(0), http_reachable = logical(0),
    healthy = logical(0), version = character(0),
    last_success = character(0), failure_reason = character(0),
    stringsAsFactors = FALSE
  )
  df <- empty
  save_progress(df)

  for (i in seq_len(nrow(racks))) {
    node <- as.character(racks$hostname[i])
    if (!nzchar(node)) next
    st <- cops_node_exporter_status(node, token = token, timeout = timeout)
    d <- if (isTRUE(st$ok) && !is.null(st$data)) st$data else list(
      node = node, host = "", configured = FALSE, dns_resolved = FALSE,
      tcp_reachable = FALSE, http_reachable = FALSE, healthy = FALSE,
      version = "", last_success = "", failure_reason = "not_checked"
    )
    profile <- if ("profile" %in% names(racks)) as.character(racks$profile[i]) else ""
    row <- data.frame(
      node = node,
      host = if (!is.null(d$host)) as.character(d$host) else "",
      profile = profile,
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
    df <- rbind(df, row)
    save_progress(df)
  }
  df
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
  cops_svc_monitoring_test(host, port = cops_agent_port(), token = token)
}


#' Shiny UI for the Monitoring Integration admin page.
#'
#' @param id Shiny namespace id.
cops_monitoring_integration_ui <- function(id) {
  ns <- shiny::NS(id)
  shiny::tagList(
    shiny::h2("Agent Connectivity"),
    shiny::p("COPS collects operating-system telemetry through the COPS Target ",
             "Agent (pip package cops-agent) on every node.  Nodes enroll once ",
             "with a repo key — see Config > ", shiny::tags$strong("Agent Management"),
             " for the fleet table, enrollment, and updates."),
    shiny::hr(),
    shiny::h3("Agent Status"),
    shiny::fluidRow(
      shiny::column(3, cops_action_button(ns("refresh"), "Refresh Status", icon = shiny::icon("sync"))),
      shiny::column(9, shiny::uiOutput(ns("summary")))
    ),
    shiny::br(),
    DT::dataTableOutput(ns("status_table")),
    shiny::hr(),
    shiny::h3("Test Connection"),
    shiny::fluidRow(
      shiny::column(4, shiny::textInput(ns("test_node"), "Node", value = "")),
      shiny::column(2, cops_action_button(ns("test"), "Test Connection", icon = shiny::icon("plug")))
    ),
    shiny::verbatimTextOutput(ns("test_result"))
  )
}

