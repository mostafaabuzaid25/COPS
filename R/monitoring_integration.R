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

#' Return the recommended exporter configuration as a character vector.
cops_monitoring_integration_instructions <- function() {
  c(
    "Nodes run the COPS Target Agent (pip package cops-agent), which serves",
    "the telemetry/identity API on port 3835 — the same surface the exporter",
    "had.  cops-updater owns updates and host actions on port 3837.",
    "",
    "Enroll a node: mint a repo key in Config > Agents, then bootstrap:",
    "",
    "  curl --cacert /etc/cops-agent/ca.crt -fsSL https://<cops>:3836/install.sh | bash -s -- <repo-key> <enr-token> <role>",
    "",
    "After enrollment everything is API managed (mTLS) — COPS never SSHes to",
    "install, update, or configure the agent.",
    "",
    "Validation command from the COPS management host:",
    "  curl -s --max-time 15 --cacert /etc/cops-hpc-ops/agent-ca/ca.crt \\",
    "    --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key \\",
    "    https://<node>:3835/api/v1/agent/health",
    "",
    "The 'Test Connection' button on this page verifies HTTPS connectivity only;",
    "it never installs or modifies the target node."
  )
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

#' Shiny server logic for the Monitoring Integration admin page.
#'
#' @param id Shiny namespace id.
#' @param token reactive or character X-COPS-Token
cops_monitoring_integration_server <- function(id, token = "") {
  shiny::moduleServer(id, function(input, output, session) {
    ns <- session$ns

    empty_status <- data.frame(
      node = character(0), host = character(0), profile = character(0),
      configured = logical(0), dns_resolved = logical(0),
      tcp_reachable = logical(0), http_reachable = logical(0),
      healthy = logical(0), version = character(0),
      last_success = character(0), failure_reason = character(0),
      stringsAsFactors = FALSE
    )

    status_file <- shiny::reactiveVal(NULL)
    # TRUE once the in-flight scan's terminal release has been emitted —
    # the busy contract's only honest release is the job's end.
    scan_released <- shiny::reactiveVal(TRUE)

    shiny::observeEvent(input$refresh, {
      if (input$refresh == 0 && !is.null(shiny::isolate(status_file()))) return()
      script <- file.path(getwd(), "bin", "cops-monitoring-status")
      if (!file.exists(script)) {
        showNotification("Monitoring status helper not found", type = "error", duration = 5)
        return()
      }
      stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
      base <- file.path(tempdir(), paste0("cops-monitoring-", stamp))
      rds <- paste0(base, ".rds")
      status_file(rds)
      cmd <- sprintf("%s %s %s", shQuote(script), shQuote(rds), shQuote(token))
      started <- cops_start_background(cmd, paste0(base, ".out"), paste0(base, ".err"), paste0(base, ".pid"))
      if (!started) {
        showNotification("Fleet status check could not start", type = "error", duration = 5)
        return()
      }
      # Busy-contract correlation: the Refresh control stays disabled until
      # the status file lands (poll observer below) — never a client timer.
      scan_released(FALSE)
      cops_send_action_state(session, ns("refresh"), "busy")
      showNotification("Fleet status check started in the background. The table will update when complete.",
                       type = "message", duration = 5)
    }, ignoreInit = FALSE)

    status <- shiny::reactivePoll(3000, session,
      checkFunc = function() {
        f <- status_file()
        if (is.null(f) || !file.exists(f)) return("")
        as.character(file.mtime(f))
      },
      valueFunc = function() {
        f <- status_file()
        if (is.null(f) || !file.exists(f)) return(empty_status)
        tryCatch(readRDS(f), error = function(e) empty_status)
      }
    )

    # Terminal transition releases the request control — the only honest
    # release under the request-correlated busy contract.
    shiny::observeEvent(status(), {
      f <- shiny::isolate(status_file())
      if (is.null(f) || !file.exists(f)) return()
      if (isTRUE(shiny::isolate(scan_released()))) return()
      scan_released(TRUE)
      cops_send_action_state(session, ns("refresh"), "done",
                             message = "fleet status check complete")
    })

    output$summary <- shiny::renderUI({
      f <- status_file()
      if (is.null(f)) return(shiny::p("Click Refresh to scan the fleet."))
      if (!file.exists(f)) return(shiny::p("Scan in progress... results will appear below."))
      df <- status()
      total <- nrow(df)
      ok <- if (total > 0) sum(df$http_reachable, na.rm = TRUE) else 0
      shiny::p(sprintf("Total: %d  Reachable: %d  Unreachable: %d", total, ok, total - ok))
    })

    output$status_table <- DT::renderDataTable({
      df <- status()
      if (nrow(df) > 0) df <- df[df$http_reachable == TRUE, , drop = FALSE]
      df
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
