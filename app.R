# =============================================================================
# KSL HPC Operations Console — Shiny frontend (runs on kslpower)
# =============================================================================
#
# Phase 1: read-only. Racks, Slurm state, CPU/memory, GPU, inventory, node
# drawer and running jobs.
#
# Architecture: this process holds NO privilege and runs NO infrastructure
# commands. Every value arrives already normalized from the collector on
# hpcmaster1 through R/api_client.R (project rules 6 and 56.10). Drain, Resume,
# power, BIOS and console actions are deliberately absent until their phases.

library(shiny)

source("R/api_client.R")
source("R/rack_ui.R")
source("R/node_ui.R")

# Polling cadence, configurable rather than hardcoded throughout (rule 49).
# The full-cluster snapshot measured ~23s for 205 nodes, so a 10s poll would
# overlap itself; 45s is the honest default for the whole cluster while the
# node drawer refreshes on demand.
POLL_MS <- as.numeric(Sys.getenv("KSL_POLL_MS", "45000"))

# --- UI ---------------------------------------------------------------------

ui <- fluidPage(
  title = "KSL HPC Operations Console",
  tags$head(
    tags$link(rel = "stylesheet", type = "text/css", href = "styles.css"),
    tags$meta(name = "viewport", content = "width=device-width, initial-scale=1")
  ),

  div(class = "ksl-appbar",
    div(class = "ksl-appbar-title", HTML("KSL <span>HPC</span> OPERATIONS CONSOLE")),
    div(class = "ksl-appbar-meta",
      uiOutput("meta_line", inline = TRUE),
      actionButton("refresh", "Refresh", class = "btn btn-sm")
    )
  ),

  uiOutput("global_alerts"),

  tabsetPanel(id = "main_nav", type = "tabs",

    # Racks is the default operational view (rule 52).
    tabPanel("Racks",
      div(style = "padding: 12px 14px;",
        fluidRow(
          column(4,
            selectInput("rack_select", "Rack", choices = character(0), width = "100%")),
          column(8,
            div(style = "margin-top: 24px;",
              div(class = "ksl-modebar", uiOutput("mode_buttons", inline = TRUE))))
        ),
        uiOutput("rack_legend"),
        uiOutput("rack_view")
      )
    ),

    tabPanel("Nodes",
      div(style = "padding: 12px 14px;",
        uiOutput("nodes_summary"),
        DT::DTOutput("nodes_table")
      )
    ),

    tabPanel("Jobs",
      div(style = "padding: 12px 14px;",
        uiOutput("jobs_summary"),
        DT::DTOutput("jobs_table")
      )
    ),

    tabPanel("Hardware Issues",
      div(style = "padding: 12px 14px;", uiOutput("issues_view"))
    ),

    tabPanel("Settings",
      div(style = "padding: 12px 14px;", uiOutput("settings_view"))
    )
  )
)

# --- server -----------------------------------------------------------------

server <- function(input, output, session) {

  rack_mode <- reactiveVal("slurm")
  # Holds the last successful snapshot so a failed poll does not blank the UI.
  last_good <- reactiveVal(NULL)

  snapshot <- reactive({
    input$refresh
    invalidateLater(POLL_MS, session)
    result <- ksl_api_cluster()
    if (isTRUE(result$ok)) last_good(result$data)
    result
  })

  #' Data to render: fresh if available, else last-known-good.
  view_data <- reactive({
    snap <- snapshot()
    if (isTRUE(snap$ok)) return(snap$data)
    last_good()
  })

  # --- app bar / alerts ----------------------------------------------------

  output$meta_line <- renderUI({
    data <- view_data()
    snap <- snapshot()
    if (is.null(data)) return(span("no data"))
    meta <- data$meta
    stale_marker <- if (!isTRUE(snap$ok)) {
      span(class = "ksl-stale-badge", "BACKEND UNREACHABLE \u2014 SHOWING LAST KNOWN")
    } else NULL
    tagList(
      span(sprintf("%s nodes", ksl_or_dash(meta$node_count))),
      span(sprintf("%s jobs", ksl_or_dash(meta$job_count))),
      span(ksl_or_dash(meta$completed_at)),
      stale_marker
    )
  })

  output$global_alerts <- renderUI({
    snap <- snapshot()
    data <- view_data()
    alerts <- list()

    if (!isTRUE(snap$ok)) {
      alerts <- c(alerts, list(div(class = "ksl-banner ksl-banner-bad",
        strong("Backend error: "),
        sprintf("%s (%s)", ksl_or_dash(snap$error$message),
                ksl_or_dash(snap$error$status)),
        if (!is.null(snap$error$detail))
          div(class = "ksl-muted", snap$error$detail) else NULL)))
    }

    if (!is.null(data)) {
      if (!isTRUE(data$meta$layout_configured)) {
        alerts <- c(alerts, list(div(class = "ksl-banner",
          strong("Rack layout not configured. "),
          sprintf("No rack file at %s. ", ksl_or_dash(data$meta$layout_path)),
          "The Racks view needs verified rack/RU placement; see ",
          tags$code("config/racks.example.csv"), " for the schema. ",
          "Nodes and Jobs views work without it.")))
      }
      if (length(data$issues) > 0) {
        alerts <- c(alerts, list(div(class = "ksl-banner",
          strong("Collection notes: "),
          tags$ul(lapply(data$issues, function(i) tags$li(i))))))
      }
    }
    if (length(alerts) == 0) return(NULL)
    do.call(tagList, alerts)
  })

  # --- racks ---------------------------------------------------------------

  observe({
    data <- view_data()
    if (is.null(data)) return()
    racks <- names(data$racks)
    if (length(racks) == 0) return()
    current <- input$rack_select
    selected <- if (!is.null(current) && current %in% racks) current else racks[1]
    updateSelectInput(session, "rack_select", choices = racks, selected = selected)
  })

  output$mode_buttons <- renderUI({
    active <- rack_mode()
    lapply(names(RACK_MODE_LABELS), function(mode) {
      actionButton(paste0("mode_", mode), RACK_MODE_LABELS[[mode]],
                   class = paste("btn btn-sm",
                                 if (identical(mode, active)) "active" else ""))
    })
  })

  lapply(names(RACK_MODE_LABELS), function(mode) {
    observeEvent(input[[paste0("mode_", mode)]], {
      rack_mode(mode)
    }, ignoreInit = TRUE)
  })

  output$rack_legend <- renderUI(ksl_render_legend(rack_mode()))

  output$rack_view <- renderUI({
    data <- view_data()
    if (is.null(data)) {
      return(div(class = "ksl-empty", "Waiting for the first collection\u2026"))
    }
    if (length(data$racks) == 0) {
      return(div(class = "ksl-empty",
        "No racks configured. Add verified placement to config/racks.csv on hpcmaster1."))
    }
    rack_name <- input$rack_select
    if (is.null(rack_name) || !(rack_name %in% names(data$racks))) {
      rack_name <- names(data$racks)[1]
    }
    ksl_render_rack(data$racks[[rack_name]], data$nodes, rack_mode())
  })

  # --- node drawer ---------------------------------------------------------

  observeEvent(input$node_click, {
    node_name <- ksl_valid_node(input$node_click)
    if (is.null(node_name)) {
      showModal(modalDialog(title = "Invalid node", easyClose = TRUE,
        div(class = "ksl-banner ksl-banner-bad", "Rejected invalid node name.")))
      return()
    }
    showModal(modalDialog(
      title = NULL, size = "l", easyClose = TRUE, footer = modalButton("Close"),
      div(class = "ksl-empty", sprintf("Loading %s\u2026", node_name))
    ))
    result <- ksl_api_node(node_name)
    if (!isTRUE(result$ok)) {
      showModal(modalDialog(title = node_name, size = "l", easyClose = TRUE,
        footer = modalButton("Close"),
        div(class = "ksl-banner ksl-banner-bad",
          strong("Could not load node: "),
          sprintf("%s (%s)", ksl_or_dash(result$error$message),
                  ksl_or_dash(result$error$status)))))
      return()
    }
    showModal(modalDialog(
      title = NULL, size = "l", easyClose = TRUE, footer = modalButton("Close"),
      ksl_node_drawer(result$data)
    ))
  })

  # --- job detail ----------------------------------------------------------

  observeEvent(input$job_click, {
    jobid <- ksl_valid_jobid(input$job_click)
    if (is.null(jobid)) return()
    result <- ksl_api_job(jobid)
    if (!isTRUE(result$ok)) {
      showModal(modalDialog(title = sprintf("Job %s", jobid), easyClose = TRUE,
        div(class = "ksl-banner ksl-banner-bad",
            ksl_or_dash(result$error$message))))
      return()
    }
    job <- result$data
    showModal(modalDialog(
      title = sprintf("Job %s", ksl_or_dash(job$job_id)),
      size = "l", easyClose = TRUE, footer = modalButton("Close"),
      ksl_section("Job",
        ksl_kv("Name", ksl_or_dash(job$name)),
        ksl_kv("User", ksl_or_dash(job$user)),
        ksl_kv("Account", ksl_or_dash(job$account)),
        ksl_kv("Partition", ksl_or_dash(job$partition)),
        ksl_kv("State", ksl_pill(ksl_or_dash(job$state),
                                 ksl_status_kind(job$state))),
        ksl_kv("Runtime", ksl_or_dash(job$runtime)),
        ksl_kv("Time limit", ksl_or_dash(job$time_limit)),
        ksl_kv("Nodes", sprintf("%s (%s)", ksl_or_dash(job$num_nodes),
                                ksl_or_dash(job$nodelist))),
        ksl_kv("CPUs", ksl_or_dash(job$num_cpus)),
        ksl_kv("Memory", ksl_or_dash(job$memory)),
        ksl_kv("GRES", ksl_or_dash(job$gres)),
        ksl_kv("TRES", ksl_or_dash(job$tres))),
      if (!isTRUE(job$sensitive_included))
        div(class = "ksl-note",
          "Command line and working directory are withheld. These can expose ",
          "research detail, so they require an elevated role (Phase 2 RBAC).")
      else NULL
    ))
  })

  # --- nodes table ---------------------------------------------------------

  nodes_frame <- reactive({
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    rows <- lapply(data$nodes, function(n) {
      data.frame(
        Node      = ksl_or_dash(n$node),
        Type      = ksl_or_dash(n$type),
        Rack      = if (is.null(n$location$rack)) "\u2014" else n$location$rack,
        RU        = if (is.null(n$location$rack_unit)) "\u2014"
                    else as.character(n$location$rack_unit),
        Slurm     = ksl_or_dash(n$slurm$state),
        Health    = ksl_or_dash(n$health$state),
        SSH       = ksl_or_dash(n$ssh$status),
        `CPU %`   = ksl_metric_text(n$os$cpu_pct, 1),
        `Mem %`   = ksl_metric_text(n$os$memory_pct, 1),
        GPUs      = if (is.null(n$gpu$count)) "\u2014" else as.character(n$gpu$count),
        `GPU %`   = if (identical(n$gpu$status, "ok") &&
                        !is.null(n$gpu$utilization_pct))
                      sprintf("%.0f", n$gpu$utilization_pct)
                    else if (identical(n$gpu$status, "unsupported")) "CPU NODE"
                    else toupper(gsub("_", " ", ksl_or_dash(n$gpu$status))),
        `Power W` = ksl_metric_text(n$bmc$power_w, 0),
        Jobs      = if (is.null(n$slurm$active_jobs)) "\u2014"
                    else as.character(n$slurm$active_jobs),
        Model     = ksl_or_dash(n$hardware$model),
        stringsAsFactors = FALSE, check.names = FALSE)
    })
    do.call(rbind, rows)
  })

  output$nodes_summary <- renderUI({
    data <- view_data()
    if (is.null(data)) return(div(class = "ksl-empty", "Waiting for data\u2026"))
    unracked <- length(data$unracked)
    # node_count arrives as a JSON number; coerce explicitly rather than
    # relying on ksl_or_dash(), which returns a character for display.
    total <- suppressWarnings(as.integer(data$meta$node_count))
    if (is.na(total)) total <- length(data$nodes)
    tagList(
      div(class = "ksl-legend",
        span(sprintf("%d nodes", total)),
        span(sprintf("%d racked", max(0, total - unracked))),
        span(sprintf("%d not in rack layout", unracked))),
      if (unracked > 0)
        div(class = "ksl-note",
          sprintf("%d node(s) exist in Slurm but are absent from the rack layout. ",
                  unracked),
          "They are listed here rather than hidden.")
      else NULL)
  })

  output$nodes_table <- DT::renderDT({
    frame <- nodes_frame()
    if (is.null(frame)) return(NULL)
    DT::datatable(frame, rownames = FALSE, selection = "none",
      options = list(pageLength = 25, scrollX = TRUE,
                     order = list(list(0, "asc"))),
      class = "compact stripe")
  })

  # --- jobs table ----------------------------------------------------------

  jobs_frame <- reactive({
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    rows <- list()
    for (n in data$nodes) {
      for (j in n$jobs) {
        rows[[length(rows) + 1]] <- data.frame(
          `Job ID`  = ksl_or_dash(j$job_id),
          User      = ksl_or_dash(j$user),
          Account   = ksl_or_dash(j$account),
          Node      = ksl_or_dash(n$node),
          Name      = ksl_truncate(ksl_or_dash(j$name), 50),
          State     = ksl_or_dash(j$state),
          Runtime   = ksl_or_dash(j$runtime),
          CPUs      = ksl_or_dash(j$cpus),
          Partition = ksl_or_dash(j$partition),
          GRES      = ksl_or_dash(j$gres),
          stringsAsFactors = FALSE, check.names = FALSE)
      }
    }
    if (length(rows) == 0) return(NULL)
    unique(do.call(rbind, rows))
  })

  output$jobs_summary <- renderUI({
    frame <- jobs_frame()
    if (is.null(frame)) return(div(class = "ksl-empty", "No running jobs"))
    div(class = "ksl-legend",
      span(sprintf("%d job placements", nrow(frame))),
      span(sprintf("%d distinct users", length(unique(frame$User)))),
      span(class = "ksl-legend-note",
           "A multi-node job appears once per node it occupies."))
  })

  output$jobs_table <- DT::renderDT({
    frame <- jobs_frame()
    if (is.null(frame)) return(NULL)
    DT::datatable(frame, rownames = FALSE, selection = "none",
      options = list(pageLength = 25, scrollX = TRUE),
      class = "compact stripe")
  })

  # --- hardware issues -----------------------------------------------------

  output$issues_view <- renderUI({
    data <- view_data()
    if (is.null(data)) return(div(class = "ksl-empty", "Waiting for data\u2026"))
    flagged <- Filter(function(n) {
      !(n$health$state %in% c("HEALTHY"))
    }, data$nodes)
    if (length(flagged) == 0) {
      return(div(class = "ksl-empty", "No nodes currently flagged"))
    }
    order_rank <- c(CRITICAL = 1, "HARDWARE ALERT" = 2, "GPU DRIVER ERROR" = 3,
                    "SSH UNAVAILABLE" = 4, "BMC UNAVAILABLE" = 5,
                    WARNING = 6, STALE = 7, UNKNOWN = 8)
    flagged <- flagged[order(vapply(flagged, function(n) {
      r <- order_rank[[n$health$state]]
      if (is.null(r)) 9 else r
    }, numeric(1)))]
    rows <- lapply(flagged, function(n) {
      tags$tr(
        tags$td(tags$a(href = "#",
          onclick = sprintf("Shiny.setInputValue('node_click','%s',{priority:'event'}); return false;",
                            ksl_js_string(n$node)), n$node)),
        tags$td(ksl_pill(n$health$state, ksl_status_kind(n$health$state))),
        tags$td(if (is.null(n$location$rack)) "\u2014"
                else sprintf("%s/U%s", n$location$rack, n$location$rack_unit)),
        tags$td(ksl_or_dash(n$slurm$state)),
        tags$td(paste(unlist(n$health$reasons), collapse = "; ")))
    })
    tagList(
      div(class = "ksl-note",
        "Derived from Slurm, SSH reachability, GPU driver state and in-band ",
        "BMC data. SEL severity, Redfish health and firmware inventory arrive ",
        "in Phase 4 once out-of-band access exists."),
      tags$table(class = "ksl-table",
        tags$thead(tags$tr(tags$th("Node"), tags$th("Severity"), tags$th("Location"),
                           tags$th("Slurm"), tags$th("Issue"))),
        tags$tbody(rows)))
  })

  # --- settings ------------------------------------------------------------

  output$settings_view <- renderUI({
    health <- ksl_api_health()
    data <- view_data()
    checks <- if (isTRUE(health$ok)) health$data$checks else NULL
    tagList(
      ksl_section("Backend",
        ksl_kv("Execution host", KSL_CONFIG$exec_host),
        ksl_kv("Collector", KSL_CONFIG$collector),
        ksl_kv("Transport", if (nzchar(KSL_CONFIG$api_base))
          sprintf("HTTPS (%s)", KSL_CONFIG$api_base) else "SSH + pdsh (Phase 1)"),
        ksl_kv("Poll interval", sprintf("%.0f s", POLL_MS / 1000)),
        ksl_kv("Rack file override", if (nzchar(KSL_CONFIG$racks_file))
          KSL_CONFIG$racks_file else "(backend default)")),
      if (!is.null(checks))
        ksl_section("Backend self-check",
          lapply(names(checks), function(name) {
            ksl_kv(name, tagList(
              ksl_pill(toupper(gsub("_", " ", checks[[name]]$status)),
                       ksl_status_kind(checks[[name]]$status)),
              if (!is.null(checks[[name]]$detail))
                span(class = "ksl-muted", sprintf(" %s", checks[[name]]$detail))
              else NULL))
          }))
      else div(class = "ksl-banner ksl-banner-bad",
               "Backend self-check unavailable"),
      if (!is.null(data))
        ksl_section("Capability and scope",
          ksl_kv("BMC access", tagList(ksl_pill("IN-BAND ONLY", "warn"),
            div(class = "ksl-muted", data$meta$bmc_note))),
          ksl_kv("Enabled now", "Racks, Slurm state, jobs, CPU/memory, GPU, inventory, in-band power/thermal"),
          ksl_kv("Not enabled", "Drain/Resume (Phase 2), Redfish (3), SEL detail & firmware (4), BIOS (5), API & Console (6), History (7)"))
      else NULL)
  })
}

#' Text-only metric rendering for data tables.
ksl_metric_text <- function(m, digits = 1) {
  if (is.null(m)) return("\u2014")
  if (!is.list(m)) return(ksl_fmt_num(m, NULL, digits))
  status <- if (is.null(m$status)) "unknown" else m$status
  if (status %in% c("ok", "stale") && !is.null(m$value)) {
    txt <- formatC(m$value, format = "f", digits = digits)
    if (identical(status, "stale")) return(paste0(txt, " (stale)"))
    return(txt)
  }
  switch(status, "unsupported" = "n/a", "not_collected" = "\u2014",
         toupper(gsub("_", " ", status)))
}

shinyApp(ui, server)
