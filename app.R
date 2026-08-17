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
library(jsonlite)

options(error = function() {
  cat("\n--- SHINY ERROR ---\n")
  cat(geterrmessage(), "\n")
  try(traceback())
  cat("\n")
})

source("R/api_client.R")
source("R/cache.R")
source("R/rack_config.R")
source("R/rack_ui.R")
source("R/rack_pdf.R")
source("R/node_ui.R")

# Polling cadence: Slurm data refreshes every 15s (near-live), IPMI every 180s.
# The Shiny UI polls the cache file every 2s for instant updates.
POLL_MS <- as.numeric(Sys.getenv("KSL_POLL_MS", "2000"))

# --- UI ---------------------------------------------------------------------

ui <- fluidPage(
  title = "UECH RCCI Out-of-Band Management & Network Dashboard",
  tags$head(
    tags$link(rel = "stylesheet", type = "text/css", href = "styles.css"),
    tags$meta(name = "viewport", content = "width=device-width, initial-scale=1"),
    tags$script(HTML("
      Shiny.addCustomMessageHandler('restart_console_term', function(msg) {
        Shiny.setInputValue('console_term-restart', msg.dummy, {priority: 'event'});
      });
    "))
  ),

  # --- Login layer (shown until authenticated) ---
  uiOutput("login_page"),

  # --- Main app (rendered only after login) ---
  uiOutput("main_app")
)

# --- Main app UI (rendered server-side after authentication) ---------------
ksl_main_app_ui <- function() {
  tagList(
    div(class = "ksl-appbar",
      div(class = "ksl-appbar-title", HTML("UECH <span>RCCI</span> OUT-OF-BAND MANAGEMENT &amp; NETWORK DASHBOARD")),
      div(class = "ksl-appbar-meta",
        uiOutput("cache_badge", inline = TRUE),
        actionButton("refresh", "Refresh", class = "btn btn-sm"),
        actionButton("logout_btn", "Logout", class = "btn btn-sm")
      )
    ),

    uiOutput("global_alerts"),

    tabsetPanel(id = "main_nav", type = "tabs",

    # Racks is the default operational view (rule 52).
    tabPanel("Racks",
      div(class = "ksl-toolbar",
        div(class = "ksl-toolbar-left",
          actionButton("rack_prev", "<", class = "btn btn-sm"),
          uiOutput("rack_page_label", inline = TRUE),
          actionButton("rack_next", ">", class = "btn btn-sm"),
          actionButton("rack_add_btn", "Add Rack",
                       icon = icon("plus"), class = "btn btn-sm btn-success"),
          actionButton("rack_remove_btn", "Remove Rack",
                       icon = icon("minus"), class = "btn btn-sm btn-danger"),
          downloadButton("rack_pdf_btn", "Export PDF",
                       class = "btn btn-sm btn-default"),
          downloadButton("rack_bw_pdf_btn", "Export B/W",
                       class = "btn btn-sm btn-default")
        ),
        div(class = "ksl-toolbar-right",
          div(class = "ksl-modebar", uiOutput("mode_buttons", inline = TRUE)))
      ),
      uiOutput("rack_legend"),
      uiOutput("rack_view")
    ),

    tabPanel("Nodes",
      div(style = "padding: 12px 14px;",
        uiOutput("nodes_summary"),
        DT::DTOutput("nodes_table")
      )
    ),

    tabPanel("Slurm",
      div(style = "padding: 12px 14px;",
        div(class = "ksl-toolbar",
          div(class = "ksl-toolbar-left",
            selectInput("slurm_cluster_filter", "Cluster",
                        choices = c("All clusters" = "all"),
                        selected = "all", width = "160px"),
            uiOutput("slurm_summary", inline = TRUE)
          )
        ),
        DT::DTOutput("slurm_table")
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

    tabPanel("Config",
      div(style = "padding: 12px 14px;", uiOutput("config_view"))
    )
  )  # tabsetPanel
  )
}

# --- server -----------------------------------------------------------------

server <- function(input, output, session) {

  # --- Login layer ----------------------------------------------------------
  KSL_APP_PASSWORD <- "DArla0cm"
  authenticated <- reactiveVal(FALSE)

  output$login_page <- renderUI({
    if (isTRUE(authenticated())) return(NULL)
    div(class = "ksl-login-overlay",
      div(class = "ksl-login-card",
        div(class = "ksl-login-title", HTML("UECH <span>RCCI</span>")),
        div(class = "ksl-login-sub", "Out-of-Band Management & Network Dashboard"),
        div(class = "ksl-login-form",
          passwordInput("ksl_login_password", "Password", placeholder = "Enter password"),
          actionButton("ksl_login_btn", "Login", class = "btn btn-primary btn-block"),
          tags$script(HTML("
            $(document).on('keyup', function(e) {
              if (e.keyCode == 13 && $('#ksl_login_password').is(':visible')) {
                $('#ksl_login_btn').click();
              }
            });
          ")),
          uiOutput("ksl_login_error")
        )
      )
    )
  })

  output$main_app <- renderUI({
    if (!isTRUE(authenticated())) return(NULL)
    ksl_main_app_ui()
  })

  observeEvent(input$ksl_login_btn, {
    pwd <- ksl_or_dash(input$ksl_login_password, "")
    if (identical(pwd, KSL_APP_PASSWORD)) {
      updateTextInput(session, "ksl_login_password", value = "")
      authenticated(TRUE)
    } else {
      output$ksl_login_error <- renderUI(
        div(class = "ksl-login-error", "Incorrect password. Try again."))
    }
  }, ignoreInit = TRUE)

  observeEvent(input$logout_btn, {
    authenticated(FALSE)
  }, ignoreInit = TRUE)

  rack_mode <- reactiveVal("slurm")
  rack_page <- reactiveVal(1)
  RACKS_PER_PAGE <- 9

  # --- Cache-first polling -------------------------------------------------
  # The full-cluster snapshot takes ~23s on hpcmaster1.  A background script
  # (bin/ksl-refresh) fetches it periodically and writes to a local JSON file.
  # The Shiny app reads that file on a short timer — never blocking on SSH.

  ksl_cache_init()
  ksl_cache_start_refresh(15)  # fast loop interval

  # The raw backend payload (before rack merge). Seeded from disk cache so
  # the first render is instant if a cache exists from a previous session.
  raw_snapshot <- reactiveVal(ksl_cache_read())
  cache_mtime <- reactiveVal(NULL)
  layout_trigger <- reactiveVal(0)
  info <- ksl_cache_info()
  if (!is.null(info)) cache_mtime(info$mtime)

  # Poll the cache file for changes. Check mtime every 3s but only
  # re-read + re-render when the file actually changed. A content hash
  # prevents redundant re-renders when the file was rewritten with
  # identical data (e.g. same snapshot re-merged).
  snapshot_hash <- reactiveVal("")
  observe({
    invalidateLater(3000, session)
    info <- ksl_cache_info()
    if (is.null(info)) return()
    prev <- cache_mtime()
    if (!is.null(prev) && info$mtime <= prev) return()
    data <- ksl_cache_read()
    if (!is.null(data)) {
      new_hash <- digest::digest(data, algo = "xxhash64")
      if (identical(new_hash, snapshot_hash())) {
        # Same content — just update mtime so we don't re-read next cycle
        cache_mtime(info$mtime)
        return()
      }
      raw_snapshot(data)
      cache_mtime(info$mtime)
      snapshot_hash(new_hash)
    }
  })

  # Read the local racks file. Re-read only when layout_trigger changes
  # (after edits). No polling — the trigger fires explicitly on save.
  rack_layout <- reactive({
    layout_trigger()  # invalidate on manual trigger after edits
    if (!nzchar(KSL_CONFIG$racks_file) || !file.exists(KSL_CONFIG$racks_file)) {
      return(NULL)
    }
    ksl_load_local_racks(KSL_CONFIG$racks_file)
  })

  # Manual refresh: trigger a one-shot background fetch
  observeEvent(input$refresh, {
    ksl_cache_refresh_now()
  }, ignoreInit = TRUE)

  #' Data to render: raw snapshot merged with local rack layout.
  #' If no snapshot exists yet (fresh install), build a minimal structure
  #' from the rack CSV so the rack view renders immediately.
  view_data <- reactive({
    layout_trigger()  # direct dependency: invalidate on layout edits
    data <- raw_snapshot()
    local_layout <- rack_layout()
    if (is.null(data)) {
      # Fresh install: no snapshot yet. Build minimal data from rack CSV
      # so the rack view and nodes table can render with placement data.
      if (!is.null(local_layout) && isTRUE(local_layout$configured)) {
        data <- list(
          nodes = list(),
          racks = list(),
          meta = list(
            clusters = list(),
            generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S"),
            layout_configured = TRUE,
            layout_path = local_layout$path
          ),
          issues = list(),
          unracked = list()
        )
        data <- ksl_merge_local_racks(data, local_layout)
      }
      return(data)
    }
    if (!is.null(local_layout) && isTRUE(local_layout$configured)) {
      data <- ksl_merge_local_racks(data, local_layout)
    }
    data
  })

  # --- app bar / alerts ----------------------------------------------------

  output$cache_badge <- renderUI({
    mtime <- cache_mtime()
    if (is.null(mtime)) return(NULL)
    age <- round(as.numeric(difftime(Sys.time(), mtime, units = "secs")))
    if (age < 20) {
      span(class = "ksl-refresh-badge", "LIVE")
    } else if (age < 60) {
      span(class = "ksl-refresh-badge", sprintf("%ds", age))
    } else {
      mins <- floor(age / 60)
      span(class = "ksl-stale-badge", sprintf("STALE %dm", mins))
    }
  })

  output$global_alerts <- renderUI({
    data <- view_data()
    alerts <- list()

    # Check if any clusters are configured
    cfg <- ksl_load_clusters()
    if (length(cfg$clusters) == 0) {
      # Check if we have any data (scenario 1: local IPMI without Slurm)
      has_data <- !is.null(data) && !is.null(data$nodes) && length(data$nodes) > 0
      if (!has_data) {
        alerts <- c(alerts, list(div(class = "ksl-banner ksl-banner-warn",
          strong("No cluster registered. "),
          "Add a Slurm head node in the Config tab to start polling, ",
          "or configure OOB IPMI access for hardware-only monitoring.")))
      }
    }

    if (is.null(data)) {
      if (length(cfg$clusters) > 0) {
        alerts <- c(alerts, list(div(class = "ksl-banner",
          strong("Waiting for first snapshot. "),
          "The background fetcher is connecting to the head node. ",
          "This takes ~20-30s for the full cluster.")))
      }
    } else {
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

  # Helper: check if any clusters are registered OR data exists
  has_clusters <- reactive({
    cfg <- ksl_load_clusters()
    config_reload()
    if (length(cfg$clusters) > 0) return(TRUE)
    # No clusters configured, but check if we have any data (scenario 1:
    # local IPMI access without Slurm)
    data <- view_data()
    !is.null(data) && !is.null(data$nodes) && length(data$nodes) > 0
  })

  no_cluster_msg <- function() {
    div(class = "ksl-empty",
      icon("exclamation-triangle"),
      " No cluster registered. ",
      "Go to the Config tab to add a cluster or configure IPMI access.")
  }

  # --- racks ---------------------------------------------------------------

  observeEvent(input$rack_prev, {
    p <- rack_page()
    if (p > 1) rack_page(p - 1)
  }, ignoreInit = TRUE)

  observeEvent(input$rack_next, {
    data <- view_data()
    if (is.null(data)) return()
    racks <- names(data$racks)
    total_pages <- ceiling(length(racks) / RACKS_PER_PAGE)
    p <- rack_page()
    if (p < total_pages) rack_page(p + 1)
  }, ignoreInit = TRUE)

  # --- add / remove racks ---------------------------------------------------

  observeEvent(input$rack_add_btn, {
    data <- view_data()
    existing <- if (!is.null(data)) names(data$racks) else character(0)
    showModal(modalDialog(
      title = "Add Rack",
      div(class = "ksl-commission",
        div(class = "ksl-commission-row",
          tags$label("Rack name"),
          textInput("add_rack_name", NULL, placeholder = "e.g. KH27",
                    width = "200px")),
        div(class = "ksl-commission-row",
          tags$label("Height (U)"),
          numericInput("add_rack_height", NULL, value = 42, min = 1,
                       max = 52, width = "120px")),
        uiOutput("add_rack_result")
      ),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("add_rack_confirm", "Add", class = "btn btn-sm btn-success")
      ),
      easyClose = TRUE
    ))
  }, ignoreInit = TRUE)

  output$add_rack_result <- renderUI({ NULL })

  observeEvent(input$add_rack_confirm, {
    name <- trimws(ksl_or_dash(input$add_rack_name, ""))
    height <- suppressWarnings(as.integer(input$add_rack_height))
    if (is.na(height) || height < 1) height <- 42

    if (!nzchar(name)) {
      output$add_rack_result <- renderUI(
        div(class = "ksl-commission-error", "Rack name is required."))
      return()
    }
    # Normalize: uppercase, strip spaces
    name <- toupper(gsub("\\s+", "", name))

    rack_file <- KSL_CONFIG$racks_file
    if (!nzchar(rack_file) || !file.exists(rack_file)) {
      output$add_rack_result <- renderUI(
        div(class = "ksl-commission-error", "Racks file not found."))
      return()
    }

    # Check if rack already exists
    lines <- readLines(rack_file, warn = FALSE)
    existing_racks <- unique(sub(",.*", "", lines[-1]))
    if (name %in% existing_racks) {
      output$add_rack_result <- renderUI(
        div(class = "ksl-commission-error",
            sprintf("Rack %s already exists.", name)))
      return()
    }

    # Add a placeholder row so the rack appears in the layout.
    # kind=empty means it renders as an empty rack with all free units.
    lines <- readLines(rack_file, warn = FALSE)
    has_header <- length(lines) > 0 && grepl("^rack,ru,device,kind", lines[1])
    header <- if (has_header) lines[1] else "rack,ru,device,kind,height,cluster"
    body <- if (has_header) lines[-1] else lines
    new_row <- sprintf("%s,%d,,empty,%d,", name, height, height)
    writeLines(c(header, body, new_row), rack_file)
    layout_trigger(layout_trigger() + 1)
    removeModal()
    showNotification(sprintf("Added rack %s (%dU)", name, height),
                     type = "message", duration = 3)
  }, ignoreInit = TRUE)

  observeEvent(input$rack_remove_btn, {
    data <- view_data()
    if (is.null(data) || length(data$racks) == 0) return()
    rack_names <- names(data$racks)
    showModal(modalDialog(
      title = "Remove Rack",
      div(class = "ksl-commission",
        div(class = "ksl-commission-row",
          tags$label("Rack to remove"),
          selectInput("remove_rack_name", NULL, choices = rack_names,
                      width = "200px")),
        div(class = "ksl-commission-error",
            "This will delete ALL devices in this rack from the layout CSV."),
        uiOutput("remove_rack_result")
      ),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("remove_rack_confirm", "Remove",
                     class = "btn btn-sm btn-danger")
      ),
      easyClose = TRUE
    ))
  }, ignoreInit = TRUE)

  output$remove_rack_result <- renderUI({ NULL })

  observeEvent(input$remove_rack_confirm, {
    rack_name <- ksl_or_dash(input$remove_rack_name, "")
    if (!nzchar(rack_name)) {
      output$remove_rack_result <- renderUI(
        div(class = "ksl-commission-error", "Select a rack to remove."))
      return()
    }

    rack_file <- KSL_CONFIG$racks_file
    if (!nzchar(rack_file) || !file.exists(rack_file)) {
      output$remove_rack_result <- renderUI(
        div(class = "ksl-commission-error", "Racks file not found."))
      return()
    }

    lines <- readLines(rack_file, warn = FALSE)
    header <- if (length(lines) > 0 && grepl("^rack,ru,device,kind", lines[1])) 1 else 0
    out <- if (header) lines[1] else character(0)
    removed_count <- 0
    for (line in ksl_csv_data_rows(lines, header)) {
      parts <- strsplit(line, ",")[[1]]
      if (length(parts) >= 1 && !is.na(parts[1]) && parts[1] == rack_name) {
        removed_count <- removed_count + 1
        next
      }
      out <- c(out, line)
    }
    writeLines(out, rack_file)
    layout_trigger(layout_trigger() + 1)
    removeModal()
    showNotification(
      sprintf("Removed rack %s (%d device%s deleted)", rack_name,
              removed_count, if (removed_count == 1) "" else "s"),
      type = "message", duration = 3)
  }, ignoreInit = TRUE)

  output$rack_page_label <- renderUI({
    data <- view_data()
    if (is.null(data)) return(NULL)
    racks <- names(data$racks)
    n <- length(racks)
    if (n == 0) return(NULL)
    total_pages <- ceiling(n / RACKS_PER_PAGE)
    p <- min(rack_page(), total_pages)
    lo <- (p - 1) * RACKS_PER_PAGE + 1
    hi <- min(p * RACKS_PER_PAGE, n)
    span(class = "ksl-page-label",
         sprintf("Page %d/%d  \u00b7  %s\u2013%s", p, total_pages,
                 racks[lo], racks[hi]))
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

  # --- rack PDF export ------------------------------------------------------

  output$rack_pdf_btn <- downloadHandler(
    filename = function() {
      sprintf("rack_layout_%s_%s.pdf", rack_mode(),
              format(Sys.time(), "%Y%m%d_%H%M%S"))
    },
    content = function(file) {
      data <- view_data()
      if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
        pdf(file, width = 8.5, height = 11)
        grid::grid.text("No rack data available")
        dev.off()
        return()
      }
      ksl_export_racks_pdf(data, rack_mode(), file)
    },
    contentType = "application/pdf"
  )

  output$rack_bw_pdf_btn <- downloadHandler(
    filename = function() {
      sprintf("rack_layout_bw_%s_%s.pdf", rack_mode(),
              format(Sys.time(), "%Y%m%d_%H%M%S"))
    },
    content = function(file) {
      data <- view_data()
      if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
        pdf(file, width = 8.5, height = 11)
        grid::grid.text("No rack data available")
        dev.off()
        return()
      }
      ksl_export_racks_pdf_bw(data, rack_mode(), file)
    },
    contentType = "application/pdf"
  )

  output$rack_view <- renderUI({
    data <- view_data()
    if (is.null(data)) {
      return(div(class = "ksl-empty",
        "No rack layout configured. Apply inventory in the Config tab."))
    }
    if (length(data$racks) == 0) {
      return(div(class = "ksl-empty",
        "No racks configured. Apply inventory data in the Config > Inventory section."))
    }
    racks <- names(data$racks)
    n <- length(racks)
    total_pages <- ceiling(n / RACKS_PER_PAGE)
    p <- min(rack_page(), total_pages)
    lo <- (p - 1) * RACKS_PER_PAGE + 1
    hi <- min(p * RACKS_PER_PAGE, n)
    page_racks <- racks[lo:hi]
    rack_divs <- lapply(page_racks, function(rn) {
      ksl_render_rack(data$racks[[rn]], data$nodes, rack_mode())
    })
    div(class = "ksl-rack-grid", rack_divs)
  })

  # --- rack commissioning --------------------------------------------------

  observeEvent(input$rack_commission, {
    payload <- input$rack_commission
    if (is.null(payload) || !nzchar(payload)) return()
    parts <- strsplit(payload, "|", fixed = TRUE)[[1]]
    if (length(parts) != 3) return()
    rack <- parts[1]
    ru <- as.integer(parts[2])
    height <- as.integer(parts[3])
    if (is.na(ru) || is.na(height)) return()
    layout <- rack_layout()
    rack_opts <- ksl_rack_choices(layout)
    showModal(modalDialog(
      title = sprintf("Commission %s / U%d (%dU)", rack, ru, height),
      size = "s",
      easyClose = TRUE,
      ksl_commission_modal(rack, ru, height, rack_opts),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("commission_run", "Commission", class = "btn btn-success")
      )
    ))
  })

  output$commission_custom_type <- renderUI({
    if (identical(input$commission_type, "custom"))
      textInput("commission_custom_val", "Custom type",
                placeholder = "e.g. storage, network, infrastructure", width = "180px")
    else NULL
  })

  output$edit_ru_custom_type <- renderUI({
    if (identical(input$edit_ru_type, "custom"))
      textInput("edit_ru_custom_val", "Custom type",
                placeholder = "e.g. storage, network, infrastructure", width = "180px")
    else NULL
  })

  output$commission_names <- renderUI({
    base <- ksl_or_dash(input$commission_base, "")
    if (!nzchar(base)) return(div(class = "ksl-commission-note",
      "Type a base name to generate SLURM and IPMI names."))
    names <- ksl_generate_names(base)
    div(class = "ksl-commission-names",
      div(class = "ksl-commission-row",
        span("SLURM"), span(class = "ksl-commission-val", names$slurm)),
      div(class = "ksl-commission-row",
        span("IPMI"), span(class = "ksl-commission-val", names$ipmi)))
  })

  observeEvent(input$commission_run, {
    base <- ksl_or_dash(input$commission_base, "")
    if (!nzchar(base)) {
      output$commission_result <- renderUI(div(class = "ksl-commission-error",
        "Enter a hostname."))
      return()
    }
    rack <- ksl_or_dash(input$commission_rack, "")
    ru <- as.integer(input$commission_ru)
    height <- as.integer(input$commission_height)
    node_type <- ksl_or_dash(input$commission_type, "gpu")
    if (!nzchar(node_type)) node_type <- "gpu"
    # Handle custom type
    if (identical(node_type, "custom")) {
      node_type <- tolower(trimws(ksl_or_dash(input$commission_custom_val, "")))
      if (!nzchar(node_type)) {
        output$commission_result <- renderUI(div(class = "ksl-commission-error",
          "Enter a custom type name."))
        return()
      }
    }

    # Map type to rack CSV kind + node_class
    kind <- switch(node_type,
      "headnode" = "headnode",
      "switch" = "switch",
      "pdu" = "pdu",
      "network" = "network",
      "rds" = "storage",
      "infrastructure" = "infrastructure",
      "server")  # gpu, cpu, smp, custom -> server
    node_class <- node_type

    if (!nzchar(rack) || is.na(ru) || ru < 1 ||
        is.na(height) || height < 1 || (ru - height + 1) < 1) {
      output$commission_result <- renderUI(div(class = "ksl-commission-error",
        "Rack U and height must be positive and fit the rack."))
      return()
    }

    cluster <- ksl_or_dash(input$commission_cluster, "")
    if (!nzchar(cluster)) cluster <- "unassigned"

    # Replace any existing entry for this node, then append the new one.
    rack_file <- KSL_CONFIG$racks_file
    if (nzchar(rack_file)) {
      if (file.exists(rack_file)) {
        lines <- readLines(rack_file)
      } else {
        lines <- "rack,ru,device,kind,height,cluster"
      }
      header <- if (length(lines) > 0 && grepl("^rack,ru,device,kind", lines[1])) 1 else 0
      # Ensure header has cluster column
      hdr <- if (header) lines[1] else "rack,ru,device,kind,height,cluster"
      if (!grepl("cluster", hdr)) hdr <- paste0(hdr, ",cluster")
      out <- hdr
      for (line in ksl_csv_data_rows(lines, header)) {
        parts <- strsplit(line, ",")[[1]]
        if (length(parts) >= 5 && !is.na(parts[3]) && parts[3] == base) next
        out <- c(out, line)
      }
      out <- c(out, paste(c(rack, ru, base, kind, height, cluster, node_class), collapse = ","))
      writeLines(out, rack_file)
      layout_trigger(layout_trigger() + 1)
    }

    removeModal()
    showNotification(sprintf("Commissioned %s: %s U%d (%dU, %s, %s)", base, rack, ru, height, node_type, cluster),
                     type = "message", duration = 3)
  })

  # --- node RU editor ------------------------------------------------------

  find_node_rack_slot <- function(data, node_name) {
    # Read the CSV directly for accurate rack/ru/height/kind/cluster/class values.
    rack_file <- KSL_CONFIG$racks_file
    if (!nzchar(rack_file) || !file.exists(rack_file)) return(NULL)
    lines <- readLines(rack_file, warn = FALSE)
    for (line in lines) {
      parts <- strsplit(line, ",")[[1]]
      if (length(parts) >= 5 && parts[3] == node_name) {
        return(list(rack = parts[1],
                    ru = as.integer(parts[2]),
                    kind = parts[4],
                    height = as.integer(parts[5]),
                    cluster = if (length(parts) >= 6) parts[6] else "",
                    node_class = if (length(parts) >= 7) parts[7] else ""))
      }
    }
    NULL
  }

  observeEvent(input$edit_ru, {
    node <- current_node()
    if (is.null(node)) return()
    data <- view_data()
    slot <- find_node_rack_slot(data, node)
    layout <- rack_layout()
    rack_opts <- ksl_rack_choices(layout)
    if (is.null(slot)) {
      showModal(modalDialog(
        title = sprintf("Add to rack: %s", node),
        size = "s",
        easyClose = TRUE,
        ksl_edit_ru_modal(node, "", 1, 2, "server", "", "", rack_opts),
        footer = tagList(
          modalButton("Cancel"),
          actionButton("edit_ru_save", "Save", class = "btn btn-success")
        )
      ))
      updateTextInput(session, "edit_node_name", value = node)
      updateSelectInput(session, "edit_ru_cluster",
                        choices = unique(c("unassigned", names(KSL_CLUSTER_NAMES))),
                        selected = "unassigned")
      updateSelectInput(session, "edit_ru_rack",
                        choices = rack_opts, selected = rack_opts[1])
      updateNumericInput(session, "edit_ru_u", value = 1)
      updateNumericInput(session, "edit_ru_height", value = 2)
      updateSelectInput(session, "edit_ru_type",
                        choices = KSL_TYPE_CHOICES, selected = "gpu")
    } else {
      showModal(modalDialog(
        title = sprintf("Edit layout: %s", node),
        size = "s",
        easyClose = TRUE,
        ksl_edit_ru_modal(node, slot$rack, slot$ru, slot$height, slot$kind, slot$cluster, slot$node_class, rack_opts),
        footer = tagList(
          modalButton("Cancel"),
          actionButton("edit_ru_save", "Save", class = "btn btn-success")
        )
      ))
      updateTextInput(session, "edit_node_name", value = node)
      updateSelectInput(session, "edit_ru_cluster",
                        choices = unique(c("unassigned", names(KSL_CLUSTER_NAMES))),
                        selected = if (nzchar(slot$cluster)) slot$cluster else "unassigned")
      updateSelectInput(session, "edit_ru_rack",
                        choices = rack_opts, selected = slot$rack)
      updateNumericInput(session, "edit_ru_u", value = slot$ru)
      updateNumericInput(session, "edit_ru_height", value = slot$height)
      type_val <- if (nzchar(slot$node_class) && slot$node_class %in% unlist(KSL_TYPE_CHOICES)) {
        slot$node_class
      } else if (identical(slot$kind, "headnode")) "headnode"
      else if (identical(slot$kind, "switch")) "switch"
      else if (identical(slot$kind, "pdu")) "pdu"
      else if (identical(slot$kind, "network")) "network"
      else if (identical(slot$kind, "storage")) "rds"
      else if (identical(slot$kind, "infrastructure")) "infrastructure"
      else if (nzchar(slot$node_class)) "custom"
      else "gpu"
      updateSelectInput(session, "edit_ru_type",
                        choices = KSL_TYPE_CHOICES, selected = type_val)
    }
  })

  output$edit_ru_result <- renderUI({
    # Placeholder; updated by save observer
    div()
  })

  observeEvent(input$edit_ru_save, {
    node <- current_node()
    new_name <- ksl_or_dash(input$edit_node_name, "")
    new_rack <- ksl_or_dash(input$edit_ru_rack, "")
    new_ru <- as.integer(input$edit_ru_u)
    new_height <- as.integer(input$edit_ru_height)

    if (!nzchar(new_name) || !nzchar(new_rack) ||
        is.na(new_ru) || new_ru < 1 ||
        is.na(new_height) || new_height < 1 || (new_ru - new_height + 1) < 1) {
      output$edit_ru_result <- renderUI(div(class = "ksl-commission-error",
        "Node name, rack, rack U, and height must fit the rack."))
      return()
    }

    # Rewrite the local racks CSV in place.
    rack_file <- KSL_CONFIG$racks_file
    if (!nzchar(rack_file)) {
      output$edit_ru_result <- renderUI(div(class = "ksl-commission-error",
        "No local racks file configured (KSL_RACKS)."))
      return()
    }
    if (!file.exists(rack_file)) {
      output$edit_ru_result <- renderUI(div(class = "ksl-commission-error",
        "Racks file not found."))
      return()
    }

    # The original node name is the currently open node. Search the CSV
    # directly (not the reactive data) so we always find the old row even
    # if the reactive hasn't refreshed yet.
    old_name <- node

    lines <- readLines(rack_file)
    header <- if (length(lines) > 0 && grepl("^rack,ru,device,kind", lines[1])) 1 else 0
    hdr <- if (header) lines[1] else "rack,ru,device,kind,height,cluster"
    if (!grepl("cluster", hdr)) hdr <- paste0(hdr, ",cluster")
    out <- hdr
    for (line in ksl_csv_data_rows(lines, header)) {
      parts <- strsplit(line, ",")[[1]]
      if (length(parts) >= 5 && !is.na(parts[3])) {
        if (parts[3] == old_name || parts[3] == new_name) next
      }
      out <- c(out, line)
    }
    new_type <- ksl_or_dash(input$edit_ru_type, "gpu")
    if (!nzchar(new_type)) new_type <- "gpu"
    # Handle custom type
    if (identical(new_type, "custom")) {
      new_type <- tolower(trimws(ksl_or_dash(input$edit_ru_custom_val, "")))
      if (!nzchar(new_type)) {
        output$edit_ru_result <- renderUI(div(class = "ksl-commission-error",
          "Enter a custom type name."))
        return()
      }
    }
    # Map type to rack CSV kind + node_class
    new_kind <- switch(new_type,
      "headnode" = "headnode",
      "switch" = "switch",
      "pdu" = "pdu",
      "network" = "network",
      "rds" = "storage",
      "infrastructure" = "infrastructure",
      "server")  # gpu, cpu, smp, custom -> server
    new_class <- new_type
    new_cluster <- ksl_or_dash(input$edit_ru_cluster, "unassigned")
    if (!nzchar(new_cluster)) new_cluster <- "unassigned"
    out <- c(out, paste(c(new_rack, new_ru, new_name, new_kind, new_height, new_cluster, new_class), collapse = ","))
    writeLines(out, rack_file)
    layout_trigger(layout_trigger() + 1)
    removeModal()
    showNotification(sprintf("Saved %s: %s U%d (%dU, %s, %s)", new_name, new_rack, new_ru, new_height, new_type, new_cluster),
                     type = "message", duration = 3)
  })

  # --- node removal --------------------------------------------------------

  observeEvent(input$remove_node, {
    node <- current_node()
    if (is.null(node)) return()
    showModal(modalDialog(
      title = sprintf("Remove %s?", node),
      div(class = "ksl-commission-error",
          "This will delete the node from the rack layout CSV."),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("remove_confirm", "Remove", class = "btn btn-sm btn-danger")
      ),
      easyClose = TRUE
    ))
  })

  observeEvent(input$remove_confirm, {
    node <- current_node()
    data <- view_data()
    slot <- find_node_rack_slot(data, node)
    if (is.null(slot)) {
      removeModal()
      showModal(modalDialog(title = "Remove", "Node not in rack layout.", easyClose = TRUE))
      return()
    }
    rack_file <- KSL_CONFIG$racks_file
    if (!nzchar(rack_file) || !file.exists(rack_file)) {
      removeModal()
      showModal(modalDialog(title = "Remove", "Racks file not found.", easyClose = TRUE))
      return()
    }
    lines <- readLines(rack_file)
    header <- if (length(lines) > 0 && grepl("^rack,ru,device,kind,height", lines[1])) 1 else 0
    out <- if (header) lines[1] else character(0)
    for (line in ksl_csv_data_rows(lines, header)) {
      parts <- strsplit(line, ",")[[1]]
      if (length(parts) >= 5 && !is.na(parts[1]) && !is.na(parts[3]) &&
          parts[1] == slot$rack && parts[3] == node) next
      out <- c(out, line)
    }
    writeLines(out, rack_file)
    layout_trigger(layout_trigger() + 1)
    removeModal()
    showNotification(sprintf("Removed %s from rack layout", node),
                     type = "message", duration = 3)
  })

  # --- node drawer ---------------------------------------------------------

  # Track the currently open node name for SEL on-demand loading
  current_node <- reactiveVal(NULL)
  sel_data <- reactiveVal(NULL)
  sel_loading <- reactiveVal(FALSE)
  sel_job <- reactiveVal(NULL)
  sel_clear_job <- reactiveVal(NULL)

  output$sel_content <- renderUI({
    if (isTRUE(sel_loading())) {
      return(div(class = "ksl-loading", "Collecting SEL data\u2026"))
    }
    res <- sel_data()
    if (is.null(res) || is.null(current_node())) return(NULL)
    ksl_render_sel(res, current_node())
  })

  observeEvent(input$node_click, {
    node_name <- ksl_valid_node(input$node_click)
    if (is.null(node_name)) {
      showModal(modalDialog(title = "Invalid node", easyClose = TRUE,
        div(class = "ksl-banner ksl-banner-bad", "Rejected invalid node name.")))
      return()
    }
    current_node(node_name)
    sel_data(NULL)
    sel_loading(FALSE)
    showModal(modalDialog(
      title = NULL, size = "l", easyClose = TRUE, footer = modalButton("Close"),
      div(class = "ksl-empty", sprintf("Loading %s\u2026", node_name))
    ))
    # Use view_data() so the local rack layout is merged in.
    data <- view_data()
    # Rack clicks carry the rack-CSV (legacy) name; snapshot keys are Slurm
    # names.  Resolve before deciding the node is missing.
    resolved_name <- if (is.null(data)) NULL else ksl_resolve_node(node_name, data$nodes)
    if (is.null(resolved_name)) {
      # Node not in snapshot — check if it's in the rack layout.
      slot <- find_node_rack_slot(data, node_name)
      if (!is.null(slot)) {
        showModal(modalDialog(
          title = node_name, size = "l", easyClose = TRUE,
          footer = modalButton("Close"),
          div(class = "ksl-drawer-head",
            div(class = "ksl-drawer-title", node_name),
            div(class = "ksl-drawer-sub",
              sprintf("%s / U%d (%dU)", slot$rack, slot$ru, slot$height)),
            div(class = "ksl-drawer-pills",
              ksl_pill("NOT IN SNAPSHOT", "bad"),
              actionButton("edit_ru", "Edit layout", icon = icon("edit"),
                           class = "btn btn-xs btn-default"),
              actionButton("remove_node", "Remove", icon = icon("trash"),
                           class = "btn btn-xs btn-danger")
            )
          ),
          div(class = "ksl-section",
            div(class = "ksl-section-title", "Location & Identity"),
            ksl_kv("Node", node_name),
            ksl_kv("Rack / RU", sprintf("%s / U%d", slot$rack, slot$ru)),
            ksl_kv("Height", sprintf("%dU", slot$height)),
            ksl_kv("Type", toupper(ksl_or_dash(slot$node_class, slot$kind))),
            ksl_kv("Cluster", ksl_or_dash(slot$cluster, "unassigned")),
            ksl_kv("Status", "Node not found in current snapshot. It may be powered off, undiscovered, or decommissioned.")
          )
        ))
      } else {
        showModal(modalDialog(title = node_name, size = "l", easyClose = TRUE,
          footer = modalButton("Close"),
          div(class = "ksl-banner ksl-banner-bad",
            strong("Could not load node: "),
            "Node not available in current snapshot and not in rack layout.")))
      }
      return()
    }
    node_data <- data$nodes[[resolved_name]]
    # Track the snapshot (Slurm) name: SEL collection and Slurm actions both
    # validate against inventory, which is keyed by Slurm names.
    current_node(resolved_name)
    sel_data(ksl_sel_from_node(node_data))
    showModal(modalDialog(
      title = NULL, size = "l", easyClose = TRUE, footer = modalButton("Close"),
      ksl_node_drawer(node_data)
    ))
  })

  # --- SEL on-demand loading -----------------------------------------------

  # Load SEL when the Refresh button is clicked (not on tab open to avoid
  # duplicate requests when reopening the modal)
  ksl_sel_start <- function(node) {
    if (isTRUE(sel_loading())) return()  # prevent duplicate refresh jobs
    if (is.null(node)) return()
    sel_loading(TRUE)
    sel_data(NULL)
    job <- ksl_sel_async_start(node, timeout = 15)
    if (is.null(job)) {
      sel_loading(FALSE)
      sel_data(ksl_error("invalid_request", "Invalid node name"))
      return()
    }
    sel_job(job)
  }

  # Poll the background SEL job every second and update the UI when it finishes.
  observe({
    invalidateLater(1000, session)
    job <- sel_job()
    if (is.null(job)) return()
    check <- ksl_sel_async_check(job)
    if (isTRUE(check$running)) return()
    sel_job(NULL)
    sel_loading(FALSE)
    sel_data(ksl_sel_async_parse(check))
    unlink(c(job$out, job$err, job$pidfile))
  })

  # Poll the background SEL clear job
  observe({
    invalidateLater(1000, session)
    job <- sel_clear_job()
    if (is.null(job)) return()
    check <- ksl_sel_async_check(job)
    if (isTRUE(check$running)) return()
    sel_clear_job(NULL)
    sel_loading(FALSE)
    sel_data(ksl_sel_async_parse(check))
    unlink(c(job$out, job$err, job$pidfile))
  })

  observeEvent(input$sel_refresh_btn, {
    ksl_sel_start(current_node())
  }, ignoreInit = TRUE)

  # SEL CSV export
  output$sel_export_btn <- downloadHandler(
    filename = function() {
      node <- current_node()
      sprintf("sel_%s_%s.csv", if (is.null(node)) "node" else node,
              format(Sys.time(), "%Y%m%d_%H%M%S"))
    },
    content = function(file) {
      node <- current_node()
      if (is.null(node)) return()
      result <- ksl_api_sel_export(node)
      if (isTRUE(result$ok) && !is.null(result$data$csv)) {
        writeLines(result$data$csv, file)
      } else {
        writeLines("SEL export failed", file)
      }
    },
    contentType = "text/csv"
  )

  # SEL clear — execute directly, no confirmation dialog
  observeEvent(input$sel_clear_btn, {
    node <- current_node()
    if (is.null(node)) return()
    # Clear SEL in background to avoid blocking the UI
    job <- ksl_sel_async_start_clear(node)
    if (is.null(job)) return()
    sel_loading(TRUE)
    sel_data(NULL)
    sel_clear_job(job)
  }, ignoreInit = TRUE)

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

  # Natural (human) sort: split at digit/non-digit boundaries and left-pad
  # digit chunks so character sorting matches numeric order.
  ksl_natural_key <- function(x) {
    x <- as.character(x)
    sapply(strsplit(x, "(?<=[0-9])(?=[^0-9])|(?<=[^0-9])(?=[0-9])", perl = TRUE),
           function(ch) {
             ch <- trimws(ch)
             is_num <- grepl("^[0-9]+$", ch)
             ch[is_num] <- sprintf("%010d", suppressWarnings(as.numeric(ch[is_num])))
             paste(ch, collapse = "")
           }, USE.NAMES = FALSE)
  }

  nodes_frame <- reactive({
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    rows <- lapply(data$nodes, function(n) {
      loc <- n$location
      if (is.null(loc)) loc <- list(rack = NULL, rack_unit = NULL)
      data.frame(
        Node        = ksl_or_dash(n$node),
        Cluster     = ksl_cluster_display(ksl_or_dash(n$cluster)),
        Type        = ksl_or_dash(n$type),
        Mfr         = ksl_or_dash(n$hardware$manufacturer),
        Model       = ksl_or_dash(n$hardware$model),
        Rack        = ksl_or_dash(loc$rack),
        RU          = ksl_or_dash(loc$rack_unit),
        Slurm       = ksl_or_dash(n$slurm$state),
        Health      = ksl_or_dash(n$health$state),
        `CPU %`     = ksl_metric_text(n$os$cpu_pct, 1),
        `Mem %`     = ksl_metric_text(n$os$memory_pct, 1),
        GPUs        = ksl_or_dash(n$gpu$count),
        `GPU %`     = if (identical(n$gpu$status, "ok") &&
                          length(n$gpu$utilization_pct) > 0 &&
                          !is.null(n$gpu$utilization_pct))
                        sprintf("%.0f", n$gpu$utilization_pct[1])
                      else if (identical(n$gpu$status, "not_applicable")) "CPU NODE"
                      else toupper(gsub("_", " ", ksl_or_dash(n$gpu$status))),
        `Power W`   = ksl_metric_text(n$bmc$power_w, 0),
        Jobs        = ksl_or_dash(n$slurm$active_jobs),
        Status      = toupper(gsub("_", " ", ksl_or_dash(n$ssh$status))),
        stringsAsFactors = FALSE, check.names = FALSE)
    })
    frame <- do.call(rbind, rows)
    frame[order(ksl_natural_key(frame$Node)), , drop = FALSE]
  })

  output$nodes_summary <- renderUI({
    data <- view_data()
    if (is.null(data)) return(div(class = "ksl-empty", "No inventory data. Apply inventory in the Config tab."))
    unracked <- if (is.null(data$unracked)) 0 else length(data$unracked)
    # node_count arrives as a JSON number; coerce explicitly.
    total <- suppressWarnings(as.integer(data$meta$node_count))
    if (length(total) == 0 || is.na(total)) total <- length(data$nodes)
    frame <- nodes_frame()
    shown <- if (is.null(frame)) 0L else nrow(frame)
    tagList(
      div(class = "ksl-legend",
        span(sprintf("%d nodes", total)),
        span(sprintf("%d racked", max(0, total - unracked))),
        span(sprintf("%d shown", shown)),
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
    DT::datatable(frame, rownames = FALSE, selection = "single", filter = "top",
      options = list(
        pageLength = 25, scrollX = TRUE,
        order = list(list(0, "asc")),
        stateSave = TRUE,
        columnDefs = list(list(targets = "_all", className = "dt-head-left")),
        dom = "lfrtip"
      ),
      class = "compact stripe hover")
  })

  # Selecting a row in the Nodes list opens the same drawer as a rack slot and
  # resets any per-node state from the previous selection.
  observeEvent(input$nodes_table_rows_selected, {
    frame <- nodes_frame()
    if (is.null(frame) || is.null(input$nodes_table_rows_selected)) return()
    node_name <- ksl_valid_node(frame$Node[input$nodes_table_rows_selected])
    if (is.null(node_name)) return()
    current_node(node_name)
    sel_data(NULL)
    sel_loading(FALSE)
    data <- view_data()
    if (!is.null(data) && !is.null(data$nodes[[node_name]])) {
      showModal(modalDialog(title = node_name, size = "l", easyClose = TRUE,
        footer = modalButton("Close"), ksl_node_drawer(data$nodes[[node_name]])))
    } else {
      slot <- find_node_rack_slot(data, node_name)
      if (!is.null(slot)) {
        showModal(modalDialog(
          title = node_name, size = "l", easyClose = TRUE,
          footer = modalButton("Close"),
          div(class = "ksl-drawer-head",
            div(class = "ksl-drawer-title", node_name),
            div(class = "ksl-drawer-sub",
              sprintf("%s / U%d (%dU)", slot$rack, slot$ru, slot$height)),
            div(class = "ksl-drawer-pills",
              ksl_pill("NOT IN SNAPSHOT", "bad"),
              actionButton("edit_ru", "Edit layout", icon = icon("edit"),
                           class = "btn btn-xs btn-default"),
              actionButton("remove_node", "Remove", icon = icon("trash"),
                           class = "btn btn-xs btn-danger")
            )
          ),
          div(class = "ksl-section",
            div(class = "ksl-section-title", "Location & Identity"),
            ksl_kv("Node", node_name),
            ksl_kv("Rack / RU", sprintf("%s / U%d", slot$rack, slot$ru)),
            ksl_kv("Height", sprintf("%dU", slot$height)),
            ksl_kv("Status", "Node not found in current snapshot.")
          )
        ))
      }
    }
  }, ignoreInit = TRUE)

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
    if (!has_clusters()) return(no_cluster_msg())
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
      options = list(
        pageLength = 25, scrollX = TRUE,
        stateSave = TRUE,
        columnDefs = list(list(targets = "_all", className = "dt-head-left")),
        dom = "lfrtip"
      ),
      class = "compact stripe hover")
  })

  # --- Slurm tab (cluster filter + node table) -----------------------------

  observe({
    config_reload()  # rebuild choices when a cluster is added/renamed/removed
    data <- view_data()
    if (is.null(data)) return()
    # Build cluster choices from actual node data, not just config, so
    # nodes with a cluster value not in config still appear in the filter.
    node_clusters <- unique(vapply(data$nodes, function(n) {
      cl <- n$cluster
      if (is.null(cl) || !is.character(cl)) "" else cl[1]
    }, character(1)))
    node_clusters <- sort(node_clusters[nzchar(node_clusters)])
    # Reload config to get fresh display names after edits
    cfg <- ksl_load_clusters()
    config_clusters <- vapply(cfg$clusters, function(c) c$name, character(1))
    all_clusters <- sort(unique(c(node_clusters, config_clusters)))
    if (length(all_clusters) == 0) return()
    # Build display names from config public_name, fallback to raw name
    display_map <- setNames(
      vapply(cfg$clusters, function(c) c$public_name, character(1)),
      vapply(cfg$clusters, function(c) c$name, character(1)))
    display_names <- sapply(all_clusters, function(c) {
      dn <- display_map[c]
      if (is.na(dn) || !nzchar(dn)) c else dn
    })
    # Use display names as both labels AND values so the dropdown,
    # filter, and color coding all key on the display name.
    choices <- c("All clusters" = "all", setNames(display_names, display_names))
    current <- input$slurm_cluster_filter
    if (is.null(current) || !(current %in% choices)) current <- "all"
    updateSelectInput(session, "slurm_cluster_filter", choices = choices,
                      selected = current)
  })

  slurm_frame <- reactive({
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    selected <- input$slurm_cluster_filter
    if (is.null(selected)) selected <- "all"
    rows <- lapply(data$nodes, function(n) {
      cluster <- n$cluster
      # Compare against display name since dropdown values are display names
      cluster_disp <- ksl_cluster_display(cluster)
      if (!identical(selected, "all") &&
          !identical(cluster, selected) &&
          !identical(cluster_disp, selected)) return(NULL)
      sl <- n$slurm
      data.frame(
        Node      = ksl_or_dash(n$node),
        Cluster   = ksl_cluster_display(ksl_or_dash(cluster)),
        Slurm     = ksl_or_dash(sl$state),
        Base      = ksl_or_dash(sl$state_base),
        Flags     = if (length(sl$state_flags) > 0)
                      paste(sl$state_flags, collapse = ", ") else "—",
        Reason    = ksl_or_dash(sl$reason),
        CPUs      = ksl_or_dash(sl$cpu_total),
        MemoryGB  = if (!is.null(sl$memory_total_mb))
                      ksl_or_dash(round(sl$memory_total_mb / 1024, 0))
                    else "—",
        Partition = if (length(sl$partitions) > 0)
                      paste(sl$partitions, collapse = ", ") else "—",
        Jobs      = ksl_or_dash(sl$active_jobs),
        stringsAsFactors = FALSE, check.names = FALSE)
    })
    rows <- Filter(Negate(is.null), rows)
    if (length(rows) == 0) return(NULL)
    do.call(rbind, rows)
  })

  output$slurm_summary <- renderUI({
    if (!has_clusters()) return(no_cluster_msg())
    frame <- slurm_frame()
    if (is.null(frame)) return(NULL)
    counts <- table(frame$Slurm)
    spans <- lapply(names(counts), function(s) {
      span(class = "ksl-legend-note", sprintf("%s: %d", s, counts[[s]]))
    })
    div(class = "ksl-legend", spans)
  })

  output$slurm_table <- DT::renderDT({
    frame <- slurm_frame()
    if (is.null(frame)) return(NULL)
    DT::datatable(frame, rownames = FALSE, selection = "none",
      options = list(
        pageLength = 25, scrollX = TRUE,
        order = list(list(0, "asc")),
        stateSave = TRUE,
        columnDefs = list(list(targets = "_all", className = "dt-head-left")),
        dom = "lfrtip"
      ),
      class = "compact stripe hover")
  })

  # --- hardware issues (data-center-wide SEL) --------------------------------
  #
  # This tab is a SEL list for the entire data center: every SEL event from
  # every node, in the same format as the per-node SEL tab, with two extra
  # columns:
  #   Node   - which node the event came from (clickable)
  #   Repeat - how many identical alerts (same sensor + description) exist
  #            within that node
  #
  # Identical alerts within a node (same severity + sensor + description) are
  # collapsed into a single row.  The Time column shows a date interval
  # (first occurrence → last occurrence) so operators see the time span of
  # the flooding without scrolling through dozens of duplicate rows.

  output$issues_view <- renderUI({
    if (!has_clusters()) return(no_cluster_msg())
    issues_refresh_trigger()  # re-render when Refresh is clicked
    data <- view_data()
    if (is.null(data)) return(div(class = "ksl-empty", "Waiting for data\u2026"))

    # Gather every SEL event from every node, then group identical alerts
    # (same node + severity + sensor + description) into one record with
    # a count and a first/last timestamp interval.
    grouped <- list()
    for (nm in names(data$nodes)) {
      n <- data$nodes[[nm]]
      sel <- n$sel
      if (is.null(sel)) next
      events <- sel$events
      if (is.null(events) || length(events) == 0) next
      for (e in events) {
        if (!is.list(e)) next
        sev <- ksl_or_dash(e[["severity"]], "Info")
        if (is.null(sev) || !nzchar(sev)) sev <- "Info"
        if (sev == "Informational") sev <- "Info"
        ts <- if (is.null(e[["timestamp"]])) "" else as.character(e[["timestamp"]])
        sensor <- if (is.null(e[["sensor"]])) "" else as.character(e[["sensor"]])
        desc <- if (is.null(e[["description"]])) "" else as.character(e[["description"]])
        # Skip "Log area reset/cleared" noise — this event appears on every
        # node after a SEL clear and is not a real hardware issue.
        if (grepl("log area reset", desc, ignore.case = TRUE) &&
            grepl("event logging disabled", sensor, ignore.case = TRUE)) next
        key <- paste(nm, sev, sensor, desc, sep = "\u0001")
        if (is.null(grouped[[key]])) {
          grouped[[key]] <- list(
            node = nm, severity = sev, sensor = sensor, description = desc,
            count = 1L, first_ts = ts, last_ts = ts)
        } else {
          g <- grouped[[key]]
          g$count <- g$count + 1L
          if (nzchar(ts)) {
            if (!nzchar(g$first_ts) || ts < g$first_ts) g$first_ts <- ts
            if (!nzchar(g$last_ts) || ts > g$last_ts) g$last_ts <- ts
          }
          grouped[[key]] <- g
        }
      }
    }

    # Sort: Critical first, then Warning, Recovered, Info; within each
    # severity, highest repeat count first.
    sev_rank <- c(Critical = 1, Warning = 2, Recovered = 3, Info = 4)
    records <- grouped[order(
      vapply(grouped, function(g) {
        r <- sev_rank[[g$severity]]
        if (is.null(r)) 5 else r
      }, numeric(1)),
      -vapply(grouped, function(g) g$count, integer(1))
    )]

    total_events <- sum(vapply(records, function(g) g$count, integer(1)))
    total_nodes <- length(unique(vapply(records, function(g) g$node, character(1))))

    # Action bar is always shown, even when there are no events.
    action_bar <- div(class = "ksl-sel-meta",
      span(class = "ksl-sel-count",
           sprintf("%d event%s across %d node%s (%d unique alert%s)",
                   total_events,
                   if (total_events == 1) "" else "s",
                   total_nodes,
                   if (total_nodes == 1) "" else "s",
                   length(records),
                   if (length(records) == 1) "" else "s")),
      div(class = "ksl-sel-actions",
        actionButton("issues_refresh_btn", "Refresh",
                     icon = icon("refresh"), class = "btn btn-sm"),
        actionButton("issues_clear_btn", "Clear All SEL",
                     icon = icon("trash"), class = "btn btn-sm btn-danger"),
        uiOutput("issues_action_status")
      )
    )

    if (length(grouped) == 0) {
      return(tagList(
        action_bar,
        div(class = "ksl-sel-empty",
          div(class = "ksl-sel-empty-title", "No SEL events"),
          div(class = "ksl-sel-empty-sub",
              "No system event log entries across all nodes.")))
      )
    }

    rows <- lapply(records, function(g) {
      sev_kind <- switch(g$severity,
        "Critical" = "bad", "Warning" = "warn", "Recovered" = "good",
        "Info" = "neutral", "muted")
      repeat_label <- if (g$count > 1) as.character(g$count) else "\u2014"
      tags$tr(
        tags$td(class = "ksl-sel-sev", ksl_pill(g$severity, sev_kind)),
        tags$td(class = "ksl-sel-time", ksl_or_dash(g$first_ts, "\u2014")),
        tags$td(class = "ksl-sel-time", if (g$count > 1) ksl_or_dash(g$last_ts, "\u2014") else "\u2014"),
        tags$td(tags$a(href = "#", class = "ksl-sel-node",
          onclick = sprintf("Shiny.setInputValue('node_click','%s',{priority:'event'}); return false;",
                            ksl_js_string(g$node)), g$node)),
        tags$td(class = "ksl-sel-sensor", g$sensor),
        tags$td(class = "ksl-sel-desc", g$description),
        tags$td(class = "ksl-sel-repeat", repeat_label))
    })

    tagList(
      action_bar,
      div(class = "ksl-sel-table-wrap",
        tags$table(class = "ksl-sel-table",
          tags$thead(tags$tr(
            tags$th(class = "ksl-sel-sev", "Severity"),
            tags$th(class = "ksl-sel-time", "From"),
            tags$th(class = "ksl-sel-time", "To"),
            tags$th(class = "ksl-sel-node", "Node"),
            tags$th(class = "ksl-sel-sensor", "Sensor"),
            tags$th(class = "ksl-sel-desc", "Description"),
            tags$th(class = "ksl-sel-repeat", "Repeat"))),
          tags$tbody(rows))))
  })

  # --- Hardware Issues tab: refresh and clear-all ----------------------------
  #
  # Both buttons run a LIVE SEL collection via pdsh on all cluster heads
  # (not cache).  The script ksl-sel-live runs ipmitool sel elist in parallel
  # across all nodes, merges, and updates the snapshot.  Clear runs
  # ipmitool sel clear first.  Both run in the background with polling so
  # the UI stays responsive and shows progress.

  issues_refresh_trigger <- reactiveVal(0)
  issues_job_pidfile <- reactiveVal(NULL)
  issues_job_status <- reactiveVal("")

  output$issues_action_status <- renderUI({
    input$issues_refresh_btn
    input$issues_clear_btn
    s <- issues_job_status()
    if (nzchar(s)) {
      cls <- if (grepl("^Done", s)) "ksl-ok" else "ksl-note"
      div(class = cls, icon("circle-info"), sprintf(" %s", s))
    } else NULL
  })

  # Shared helper: start a background job and poll for completion
  start_issues_job <- function(args, label) {
    stamp <- format(Sys.time(), "%Y%m%d_%H%M%S")
    out_file <- file.path(tempdir(), sprintf("ksl-issues-%s.out", stamp))
    pidfile <- file.path(tempdir(), sprintf("ksl-issues-%s.pid", stamp))
    cmd <- sprintf("nohup /opt/ksl-hpc-ops/bin/ksl-sel-live %s > %s 2>&1 & echo $! > %s",
                   args, shQuote(out_file), shQuote(pidfile))
    system(cmd, wait = FALSE, intern = FALSE)
    issues_job_pidfile(pidfile)
    issues_job_status(label)
  }

  observeEvent(input$issues_refresh_btn, {
    start_issues_job("", "Collecting SEL from all nodes (live)...")
  }, ignoreInit = TRUE)

  observeEvent(input$issues_clear_btn, {
    start_issues_job("--clear", "Clearing and re-collecting SEL from all nodes (live)...")
  }, ignoreInit = TRUE)

  # Poll for job completion
  observe({
    pidfile <- issues_job_pidfile()
    if (is.null(pidfile) || !nzchar(pidfile)) return()
    invalidateLater(3000)
    pid <- tryCatch(trimws(readLines(pidfile, warn = FALSE)),
                    error = function(e) "")
    if (nzchar(pid) && file.exists(file.path("/proc", pid))) {
      return()
    }
    # Finished — re-read the freshly updated snapshot and clear status
    issues_job_pidfile(NULL)
    issues_job_status("Done. Table updated with live SEL data.")
    issues_refresh_trigger(issues_refresh_trigger() + 1)
    # Clear the status message after 5 seconds (guard against destroyed session)
    tryCatch(
      later::later(function() {
        tryCatch(issues_job_status(""), error = function(e) NULL)
      }, delay = 5),
      error = function(e) NULL
    )
  })

  # --- node power control (IPMI via hpcmgmt1) ------------------------------

  # --- Consol: power and maintenance actions (in-tab confirmation) ----------

  power_result <- reactiveVal(NULL)
  power_running <- reactiveVal(FALSE)
  maint_result <- reactiveVal(NULL)
  maint_running <- reactiveVal(FALSE)
  pending_action <- reactiveVal(NULL)

  observeEvent(input$power_on,   { pending_action(list(type = "power", cmd = "on")) })
  observeEvent(input$power_off,  { pending_action(list(type = "power", cmd = "off")) })
  observeEvent(input$power_reset, { pending_action(list(type = "power", cmd = "reset")) })
  observeEvent(input$maint_drain, { pending_action(list(type = "maint", action = "drain")) })
  observeEvent(input$maint_resume, { pending_action(list(type = "maint", action = "resume")) })

  observeEvent(input$cancel_action, {
    pending_action(NULL)
  })

  output$confirm_action_ui <- renderUI({
    act <- pending_action()
    if (is.null(act)) return(div())

    node <- current_node()
    if (act$type == "power") {
      labels <- c(on = "Power ON", off = "Power OFF", reset = "Reset")
      btn_class <- c(on = "btn-success", off = "btn-danger", reset = "btn-warning")[[act$cmd]]
      desc <- switch(act$cmd,
        on = sprintf("Power ON %s?", node),
        off = sprintf("Power OFF %s? This will terminate any running OS.", node),
        reset = sprintf("Hard reset %s? This is equivalent to pressing the reset button.", node))
      div(class = "ksl-confirm-box",
        strong(desc),
        actionButton("confirm_action", labels[[act$cmd]], class = paste("btn btn-sm", btn_class)),
        actionButton("cancel_action", "Cancel", class = "btn btn-sm btn-default")
      )
    } else if (act$type == "maint") {
      if (act$action == "drain") {
        reason <- ksl_or_dash(input$drain_reason, "maintenance")
        div(class = "ksl-confirm-box",
          strong(sprintf("Drain %s from Slurm scheduling?", node)),
          p("Reason: ", reason),
          actionButton("confirm_action", "Drain", class = "btn btn-sm btn-warning"),
          actionButton("cancel_action", "Cancel", class = "btn btn-sm btn-default")
        )
      } else {
        div(class = "ksl-confirm-box",
          strong(sprintf("Resume %s to Slurm scheduling?", node)),
          actionButton("confirm_action", "Resume", class = "btn btn-sm btn-success"),
          actionButton("cancel_action", "Cancel", class = "btn btn-sm btn-default")
        )
      }
    } else {
      div()
    }
  })

  do_power <- function(cmd) {
    node <- current_node()
    if (is.null(node)) {
      power_result(list(ok = FALSE, output = "No node selected"))
      return()
    }
    data <- ksl_cache_read()
    n <- if (!is.null(data)) data$nodes[[node]] else NULL
    st <- tolower(ksl_or_dash(n$slurm$state, ""))
    allowed <- nzchar(st) && grepl("^(drain|draining|drained)", st)
    if (!allowed) {
      power_result(list(ok = FALSE,
                        output = sprintf("IPMI power %s is not permitted for %s (Slurm state: %s). Only DRAIN, DRAINING or DRAINED nodes may be power-cycled.",
                                         cmd, node, ksl_or_dash(st, "unknown"))))
      return()
    }
    power_running(TRUE)
    power_result(NULL)
    on.exit(power_running(FALSE))
    res <- ksl_ipmi_power(node, cmd)
    power_result(res)
  }

  do_maintain <- function(action) {
    node <- current_node()
    if (is.null(node)) {
      maint_result(list(ok = FALSE, output = "No node selected"))
      return()
    }
    reason <- if (action == "drain") ksl_or_dash(input$drain_reason, "") else ""
    if (action == "drain" && !nzchar(reason)) {
      maint_result(list(ok = FALSE, output = "A drain reason is required."))
      return()
    }
    maint_running(TRUE)
    maint_result(NULL)
    on.exit(maint_running(FALSE))
    res <- ksl_slurm_maintain(node, action, reason)
    maint_result(res)
  }

  observeEvent(input$confirm_action, {
    act <- pending_action()
    if (is.null(act)) return()
    if (act$type == "power") {
      do_power(act$cmd)
    } else if (act$type == "maint") {
      do_maintain(act$action)
    }
    pending_action(NULL)
  })

  output$power_action_output <- renderUI({
    res <- power_result()
    if (power_running()) {
      return(div(class = "ksl-muted", "Running IPMI power command, please wait..."))
    }
    if (is.null(res)) return(div())
    if (isTRUE(res$ok)) {
      div(class = "ksl-ok",
          icon("check"),
          "Power action completed.")
    } else {
      div(class = "ksl-error",
          icon("exclamation-triangle"),
          res$output)
    }
  })

  output$maint_action_output <- renderUI({
    res <- maint_result()
    if (maint_running()) {
      return(div(class = "ksl-muted", "Running scontrol, please wait..."))
    }
    if (is.null(res)) return(div())
    if (isTRUE(res$ok)) {
      div(class = "ksl-ok",
          icon("check"),
          "Slurm state updated.")
    } else {
      div(class = "ksl-error",
          icon("exclamation-triangle"),
          res$output)
    }
  })

  # --- config page ----------------------------------------------------------

  config_reload <- reactiveVal(0)

  # Build inventory export text from current racks.csv + bmc_map.txt + node_hosts.json
  inventory_export_text <- reactive({
    config_reload()  # refresh when config changes
    layout_trigger()  # refresh when rack layout changes
    racks_path <- ksl_racks_path()
    if (!file.exists(racks_path)) return("")
    # Load node hosts mapping (from /root/hosts)
    hosts_path <- file.path(getwd(), "config", "node_hosts.json")
    node_hosts <- list()
    if (file.exists(hosts_path)) {
      tryCatch({
        node_hosts <- jsonlite::fromJSON(hosts_path, simplifyDataFrame = FALSE)
      }, error = function(e) {})
    }
    # Load BMC map
    bmc_path <- file.path(getwd(), "config", "bmc_map.txt")
    bmc_map <- list()
    if (file.exists(bmc_path)) {
      for (bl in readLines(bmc_path, warn = FALSE)) {
        bt <- trimws(bl)
        if (!nzchar(bt) || startsWith(bt, "#")) next
        bp <- strsplit(bt, ":")[[1]]
        if (length(bp) >= 2) bmc_map[[trimws(bp[1])]] <- trimws(bp[2])
      }
    }
    lines <- readLines(racks_path, warn = FALSE)
    exported <- character(0)
    for (line in lines) {
      trimmed <- trimws(line)
      if (startsWith(trimmed, "#") || !nzchar(trimmed) || startsWith(trimmed, "rack,")) next
      fields <- strsplit(trimmed, ",")[[1]]
      fields <- trimws(fields)
      if (length(fields) < 3) next
      rack <- fields[1]
      ru <- fields[2]
      device <- fields[3]
      kind <- if (length(fields) >= 4) tolower(fields[4]) else "server"
      height <- if (length(fields) >= 5) fields[5] else "1"
      cluster <- if (length(fields) >= 6) fields[6] else ""
      # Map kind to type
      dev_type <- ""
      if (kind == "headnode") dev_type <- "HEADNODE"
      else if (kind == "switch" || kind == "network") dev_type <- "SWITCH"
      else if (kind == "pdu") dev_type <- "PDU"
      else if (kind == "storage") dev_type <- "RDS"
      else if (kind == "infrastructure") dev_type <- "INFRA"
      else if (kind == "server") {
        if (grepl("gput|dgxt|aisct|aisciit|cradle", device, ignore.case = TRUE)) dev_type <- "GPU"
        else if (grepl("smpt", device, ignore.case = TRUE)) dev_type <- "SMP"
        else dev_type <- "CPU"
      }
      # Determine base name for hosts lookup
      base_name <- device
      if (grepl("t[0-9]", device)) {
        base_name <- sub("t(?=[0-9])", "", device, perl = TRUE)
      }
      # Look up in node_hosts for high_bw, low_bw, ipmi_ip
      host_rec <- node_hosts[[base_name]]
      if (is.null(host_rec)) {
        # Try device name directly
        host_rec <- node_hosts[[device]]
      }
      if (!is.null(host_rec)) {
        high_bw <- host_rec$high_bw
        low_bw <- host_rec$low_bw
        ipmi_ip <- host_rec$ipmi_ip
      } else {
        # Fallback: derive from name pattern
        high_bw <- device
        low_bw <- device
        if (grepl("t[0-9]", device)) {
          low_bw <- sub("t(?=[0-9])", "", device, perl = TRUE)
        } else if (grepl("^(comp|smp|gpu|cgpu|aisc|aiscii)[0-9]", device)) {
          high_bw <- sub("([a-z]+)([0-9])", "\\1t\\2", device, perl = TRUE)
        }
        ipmi_ip <- ""
      }
      # IPMI IP: prefer node_hosts, then BMC map
      if (!nzchar(ipmi_ip)) {
        if (!is.null(bmc_map[[device]])) {
          ipmi_ip <- bmc_map[[device]]
        } else if (!is.null(bmc_map[[low_bw]])) {
          ipmi_ip <- bmc_map[[low_bw]]
        }
      }
      exported <- c(exported, sprintf("%s,%s,%s,%s,%s,%s,%s,%s,%s,",
        device, rack, ru, height, cluster, high_bw, low_bw, dev_type, ipmi_ip))
    }
    paste(exported, collapse = "\n")
  })

  output$config_view <- renderUI({
    config_reload()
    cfg <- ksl_load_clusters()

    # Configured cluster rows
    cluster_rows <- lapply(cfg$clusters, function(cl) {
      tags$tr(
        tags$td(span(class = "ksl-cluster-name", cl$public_name)),
        tags$td(class = "ksl-muted", cl$name),
        tags$td(cl$head_node),
        tags$td(
          actionButton(paste0("cfg_edit_", cl$name), "Edit",
                       class = "btn btn-xs btn-default"),
          " ",
          actionButton(paste0("cfg_remove_", cl$name), "Remove",
                       class = "btn btn-xs btn-danger")
        )
      )
    })

    if (length(cluster_rows) == 0) {
      cluster_rows <- list(tags$tr(
        tags$td(colspan = 4, class = "ksl-muted",
                style = "text-align:center; padding:16px;",
                "No clusters configured. Click Add Cluster to get started.")))
    }

    tagList(
      # --- Step 1: Inventory ---
      ksl_section("Step 1: Inventory (Bulk Input)",
        div(class = "ksl-muted",
            "Paste inventory data below and click Apply Inventory to save. ",
            "Start empty on a fresh install."),
        br(),
        div(class = "ksl-muted",
            "Fields: ", tags$code("hostname, KH, RU, height, cluster, high_bw_name, low_bw_name, type, ipmi_ip, ipmi_user")),
        br(),
        textAreaInput("cfg_inventory_bulk", NULL,
          value = "",
          rows = 12, width = "100%",
          placeholder = "compt349, KH03, 24, 1, pioneer, compt349, comp349, GPU, 192.168.177.228, root"),
        br(),
        div(class = "ksl-toolbar-left",
          actionButton("cfg_inventory_apply", "Apply Inventory",
                       class = "btn btn-sm btn-success"),
          actionButton("cfg_inventory_clear", "Clear Inventory",
                       class = "btn btn-sm btn-danger")
        ),
        uiOutput("cfg_inventory_result")
      ),

      # --- Step 2: Out-of-Band IPMI ---
      ksl_section("Step 2: Out-of-Band IPMI",
        div(class = "ksl-muted",
            if (!nzchar(KSL_OOB_NODE) || KSL_OOB_NODE == "local") {
              "Scenario 1: ipmitool runs locally on this host (direct BMC subnet access)"
            } else {
              sprintf("Scenario 2: ipmitool runs via jumphost %s (SSH to lanplus)", KSL_OOB_NODE)
            },
            if (isTRUE(cfg$ipmi$fallback_inband)) {
              " + in-band pdsh via Slurm head nodes (Scenario 3)"
            } else ""),
        br(),
        ksl_kv("OOB execution node",
          tagList(strong(if (nzchar(KSL_OOB_NODE)) KSL_OOB_NODE else "local (this host)"),
            div(class = "ksl-muted",
              "Host with direct bare-metal ipmitool access to BMC subnets. ",
              "Empty or 'local' means run ipmitool directly on this host."))),
        ksl_kv("IPMI collector host", cfg$ipmi$collector_host),
        ksl_kv("Interface", cfg$ipmi$interface),
        ksl_kv("Credentials file", cfg$ipmi$creds_file),
        ksl_kv("In-band fallback",
          if (isTRUE(cfg$ipmi$fallback_inband)) "Enabled" else "Disabled"),
        ksl_kv("Timeout", sprintf("%ss", cfg$ipmi$timeout_s)),
        ksl_kv("Parallel workers", cfg$ipmi$max_workers),
        ksl_kv("BMC map file", cfg$bmc_map_file),
        br(),
        actionButton("cfg_edit_ipmi", "Edit IPMI Settings",
                     class = "btn btn-sm btn-default"),
        uiOutput("cfg_ipmi_form"),
        br(),
        hr(),
        # --- Test lanplus ---
        div(class = "ksl-section-title", "Test IPMI lanplus"),
        div(class = "ksl-muted",
            if (!nzchar(KSL_OOB_NODE) || KSL_OOB_NODE == "local") {
              "Test BMC connectivity locally using ipmitool lanplus."
            } else {
              sprintf("Test BMC connectivity from %s using ipmitool lanplus.", KSL_OOB_NODE)
            }),
        br(),
        div(class = "ksl-toolbar-left",
          textInput("cfg_test_ipmi_host", "Node name or BMC IP",
                    placeholder = "e.g. comp361 or 192.168.178.21", width = "240px"),
          actionButton("cfg_test_lanplus", "Test lanplus",
                       class = "btn btn-sm btn-primary"),
          actionButton("cfg_test_lanplus_all", "Test All Inventory",
                       class = "btn btn-sm btn-warning")
        ),
        uiOutput("cfg_test_lanplus_result")
      ),

      # --- Step 3: Clusters ---
      ksl_section("Step 3: Clusters",
        tags$table(class = "ksl-table",
          tags$thead(tags$tr(
            tags$th("Display Name"), tags$th("Cluster Name (polled)"),
            tags$th("Head Node"), tags$th("Actions"))),
          tags$tbody(cluster_rows)
        ),
        br(),
        div(class = "ksl-toolbar-left",
          actionButton("cfg_add_cluster", "Add Cluster",
                       class = "btn btn-sm btn-success"),
          actionButton("cfg_initiate", "Initiate",
                       icon = icon("sync"), class = "btn btn-sm btn-default")
        ),
        uiOutput("cfg_cluster_form")
      )
    )
  })

  # --- Config: add/edit cluster ---------------------------------------------

  observeEvent(input$cfg_add_cluster, {
    showModal(modalDialog(
      title = "Add Cluster",
      size = "s",
      easyClose = TRUE,
      tagList(
        textInput("cfg_cluster_public", "Display name",
                  placeholder = "e.g. Pioneer", width = "240px"),
        textInput("cfg_cluster_head", "Head node hostname",
                  placeholder = "e.g. hpcmaster1", width = "240px"),
        div(class = "ksl-muted",
            "Enter a Slurm head node hostname. The app will SSH to it and discover the cluster name via scontrol/sinfo. ",
            "For the OOB management node (hpcmgmt1), use the Out-of-Band IPMI section below.")
      ),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("cfg_cluster_save", "Add", class = "btn btn-success")
      )
    ))
  })

  observeEvent(input$cfg_cluster_save, {
    public <- trimws(input$cfg_cluster_public)
    head <- tolower(trimws(input$cfg_cluster_head))
    if (!nzchar(public)) {
      showNotification("Display name is required", type = "error")
      return()
    }
    if (!nzchar(head)) {
      showNotification("Head node hostname is required", type = "error")
      return()
    }
    showNotification(sprintf("Connecting to %s to discover cluster name...", head),
                     type = "message", duration = 3)
    # SSH to head node and discover the cluster name from Slurm.
    # Command must be on a single line — backslash continuation breaks SSH.
    discover_cmd <- sprintf(
      "ssh -o BatchMode=yes -o ConnectTimeout=10 %s 'scontrol show config 2>/dev/null | grep -i \"^ClusterName\" | awk \"{print \\$3}\"' 2>/dev/null",
      head
    )
    name <- tryCatch(
      trimws(system(discover_cmd, intern = TRUE, ignore.stderr = TRUE)),
      error = function(e) character(0)
    )
    # Fallback: parse slurm.conf directly
    if (is.null(name) || length(name) == 0 || !nzchar(name[1])) {
      fallback_cmd <- sprintf(
        "ssh -o BatchMode=yes -o ConnectTimeout=10 %s 'grep -rm1 \"^ClusterName\" /etc/slurm/slurm.conf /etc/slurm/slurm.conf.d/ 2>/dev/null | head -1 | cut -d= -f2 | tr -d \"[:space:]\"' 2>/dev/null",
        head
      )
      name <- tryCatch(
        trimws(system(fallback_cmd, intern = TRUE, ignore.stderr = TRUE)),
        error = function(e) character(0)
      )
    }
    if (is.null(name) || length(name) == 0 || !nzchar(name[1])) {
      showNotification(sprintf("No Slurm cluster found on %s. Add Slurm head nodes only. OOB management node is configured separately in the Out-of-Band IPMI section.", head),
                       type = "error", duration = 8)
      return()
    }
    name <- name[1]
    cfg <- ksl_load_clusters()
    existing <- sapply(cfg$clusters, function(c) c$name)
    if (length(existing) > 0 && name %in% existing) {
      showNotification(sprintf("Cluster '%s' already configured", name), type = "error")
      return()
    }
    cfg$clusters <- c(cfg$clusters, list(list(
      name = name,
      public_name = public,
      head_node = head,
      slurm_partitions = list()
    )))
    ksl_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    showNotification(sprintf("Added cluster '%s' (display: %s, head: %s) — click Initiate to start polling.",
                             name, public, head),
                     type = "message", duration = 5)
  })

  # Edit cluster (per-cluster edit buttons)
  observe({
    config_reload()  # re-register buttons after config changes
    cfg <- ksl_load_clusters()
    for (cl in cfg$clusters) {
      local({
        cl_name <- cl$name
        btn <- paste0("cfg_edit_", cl_name)
        observeEvent(input[[btn]], {
          showModal(modalDialog(
            title = sprintf("Edit Cluster: %s", cl$public_name),
            size = "s",
            easyClose = TRUE,
            tagList(
              div(class = "ksl-muted",
                  sprintf("Cluster name (from polling): %s", cl_name)),
              textInput("cfg_edit_public", "Display name (front end)",
                        value = cl$public_name, width = "200px"),
              textInput("cfg_edit_head", "Head node hostname",
                        value = cl$head_node, width = "200px")
            ),
            footer = tagList(
              modalButton("Cancel"),
              actionButton("cfg_edit_save", "Save", class = "btn btn-success")
            )
          ))
          # Store the original name for the save handler
          session$userData$cfg_editing <- cl_name
        })
      })
    }
  })

  observeEvent(input$cfg_edit_save, {
    old_name <- session$userData$cfg_editing
    new_public <- trimws(input$cfg_edit_public)
    new_head <- tolower(trimws(input$cfg_edit_head))
    if (!nzchar(new_public)) {
      showNotification("Display name is required", type = "error")
      return()
    }
    if (!nzchar(new_head)) {
      showNotification("Head node hostname is required", type = "error")
      return()
    }
    cfg <- ksl_load_clusters()
    for (i in seq_along(cfg$clusters)) {
      if (cfg$clusters[[i]]$name == old_name) {
        cfg$clusters[[i]]$public_name <- new_public
        cfg$clusters[[i]]$head_node <- new_head
        break
      }
    }
    ksl_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    showNotification(sprintf("Updated cluster '%s' (display: %s)", old_name, new_public),
                     type = "message", duration = 3)
  })

  # Remove cluster
  observe({
    config_reload()  # re-register buttons after config changes
    cfg <- ksl_load_clusters()
    for (cl in cfg$clusters) {
      local({
        cl_name <- cl$name
        btn <- paste0("cfg_remove_", cl_name)
        observeEvent(input[[btn]], {
          showModal(modalDialog(
            title = sprintf("Remove cluster '%s'?", cl_name),
            div(class = "ksl-commission-error",
                "This will remove the cluster from the config. ",
                "Nodes assigned to this cluster will become unassigned."),
            footer = tagList(
              modalButton("Cancel"),
              actionButton("cfg_remove_confirm", "Remove",
                           class = "btn btn-sm btn-danger")
            ),
            easyClose = TRUE
          ))
          session$userData$cfg_removing <- cl_name
        })
      })
    }
  })

  observeEvent(input$cfg_remove_confirm, {
    cl_name <- session$userData$cfg_removing
    cfg <- ksl_load_clusters()
    cfg$clusters <- Filter(function(c) c$name != cl_name, cfg$clusters)
    ksl_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    # Clean up cached Slurm data for this cluster so it disappears immediately
    collection_dir <- "/var/cache/ksl-hpc-ops/collection"
    tryCatch({
      unlink(file.path(collection_dir, "cluster", paste0(cl_name, ".json")))
      # Remove node files belonging to this cluster
      node_dir <- file.path(collection_dir, "slurm_nodes")
      if (dir.exists(node_dir)) {
        node_files <- list.files(node_dir, pattern = "\\.json$", full.names = TRUE)
        for (nf in node_files) {
          tryCatch({
            content <- jsonlite::fromJSON(readLines(nf, warn = FALSE),
                                          simplifyVector = FALSE)
            if (!is.null(content$cluster) && identical(content$cluster, cl_name)) {
              unlink(nf)
            }
          }, error = function(e) NULL)
        }
      }
    }, error = function(e) NULL)
    # Re-merge so the snapshot reflects the removal
    tryCatch(ksl_cache_refresh_now(), error = function(e) NULL)
    showNotification(sprintf("Removed cluster '%s' — Slurm data cleaned up.", cl_name),
                     type = "message", duration = 3)
  })

  # --- Initiate: full refresh after cluster config changes ------------------
  observeEvent(input$cfg_initiate, {
    showNotification("Initiating full refresh...", type = "message", duration = 2)
    # Trigger background refresh
    ksl_cache_refresh_now()
    # Reload config so display names propagate everywhere
    config_reload(config_reload() + 1)
    # Force re-read of snapshot cache
    info <- ksl_cache_info()
    if (!is.null(info)) {
      data <- ksl_cache_read()
      if (!is.null(data)) {
        raw_snapshot(data)
        cache_mtime(info$mtime)
        snapshot_hash(digest::digest(data, algo = "xxhash64"))
      }
    }
  }, ignoreInit = TRUE)

  # --- Config: inventory bulk input -----------------------------------------

  # Get the rack CSV path
  ksl_racks_path <- function() {
    p <- Sys.getenv("KSL_RACKS", "")
    if (!nzchar(p)) p <- file.path(getwd(), "config", "racks.csv")
    p
  }

  # Apply bulk inventory text to racks.csv
  observeEvent(input$cfg_inventory_apply, {
    text <- input$cfg_inventory_bulk
    if (is.null(text) || !nzchar(trimws(text))) {
      showNotification("Paste inventory data first", type = "error")
      return()
    }
    lines <- strsplit(trimws(text), "\n")[[1]]
    lines <- trimws(lines)
    lines <- lines[nzchar(lines) & !startsWith(lines, "#")]
    if (length(lines) == 0) {
      showNotification("No valid rows found", type = "error")
      return()
    }
    # Parse each line: hostname, KH, RU, height, cluster, high_bw, low_bw, type, ipmi_ip, ipmi_user
    rows <- list()
    bmc_entries <- list()
    errors <- character(0)
    for (i in seq_along(lines)) {
      fields <- strsplit(lines[i], ",")[[1]]
      fields <- trimws(fields)
      if (length(fields) < 3) {
        errors <- c(errors, sprintf("Line %d: need at least hostname, KH, RU (got %d fields)", i, length(fields)))
        next
      }
      hostname <- fields[1]
      kh <- fields[2]
      ru <- suppressWarnings(as.integer(fields[3]))
      height <- if (length(fields) >= 4) suppressWarnings(as.integer(fields[4])) else NA
      cluster <- if (length(fields) >= 5) fields[5] else ""
      high_bw <- if (length(fields) >= 6) fields[6] else ""
      low_bw <- if (length(fields) >= 7) fields[7] else ""
      dev_type <- if (length(fields) >= 8) toupper(fields[8]) else ""
      ipmi_ip <- if (length(fields) >= 9) fields[9] else ""
      ipmi_user <- if (length(fields) >= 10) fields[10] else ""
      if (!nzchar(hostname)) {
        errors <- c(errors, sprintf("Line %d: missing hostname", i))
        next
      }
      if (is.na(ru) || ru < 1 || ru > 50) {
        errors <- c(errors, sprintf("Line %d: invalid RU '%s' for %s", i, fields[3], hostname))
        next
      }
      if (is.na(height) || height < 1) height <- 1
      # Normalize cluster name to display name
      cluster <- if (nzchar(cluster)) ksl_cluster_display(cluster) else ""
      # Determine kind from type field or hostname pattern
      kind <- "server"
      if (nzchar(dev_type)) {
        if (dev_type %in% c("GPU", "CPU", "SMP")) kind <- "server"
        else if (dev_type == "HEADNODE") kind <- "headnode"
        else if (dev_type == "SWITCH") kind <- "switch"
        else if (dev_type == "PDU") kind <- "pdu"
        else if (dev_type == "RDS") kind <- "storage"
      }
      if (kind == "server") {
        if (grepl("pdu", hostname, ignore.case = TRUE)) kind <- "pdu"
        else if (grepl("sw|switch|leaf|s3048|ibsw", hostname, ignore.case = TRUE)) kind <- "switch"
        else if (grepl("head|hpcmaster|markov0", hostname, ignore.case = TRUE)) kind <- "headnode"
        else if (grepl("storage|rds|isilon|netapp", hostname, ignore.case = TRUE)) kind <- "storage"
      }
      rows[[length(rows) + 1]] <- list(
        rack = kh, ru = ru, device = hostname,
        kind = kind, height = height, cluster = cluster,
        high_bw = high_bw, low_bw = low_bw, type = dev_type,
        ipmi_ip = ipmi_ip, ipmi_user = ipmi_user)
      # Build BMC map entry if IP is provided
      if (nzchar(ipmi_ip)) {
        bmc_entries[[hostname]] <- ipmi_ip
      }
    }
    if (length(errors) > 0) {
      output$cfg_inventory_result <- renderUI({
        div(class = "ksl-commission-error",
          tags$ul(lapply(errors, function(e) tags$li(e))))
      })
      showNotification(sprintf("%d error(s) found", length(errors)), type = "error")
      return()
    }
    if (length(rows) == 0) {
      showNotification("No valid rows to apply", type = "error")
      return()
    }
    # Write new CSV content — the inventory text area is the source of truth.
    # Replace ALL rows (including infrastructure) with what the user entered.
    racks_path <- ksl_racks_path()
    csv_lines <- "rack,ru,device,kind,height,cluster"
    for (r in rows) {
      csv_lines <- c(csv_lines, sprintf("%s,%d,%s,%s,%d,%s",
        r$rack, r$ru, r$device, r$kind, r$height, r$cluster))
    }
    writeLines(csv_lines, racks_path)
    # Update BMC map with new entries (merge with existing)
    bmc_path <- file.path(getwd(), "config", "bmc_map.txt")
    if (length(bmc_entries) > 0) {
      existing_bmc <- character(0)
      existing_names <- character(0)
      if (file.exists(bmc_path)) {
        bmc_lines <- readLines(bmc_path, warn = FALSE)
        for (bl in bmc_lines) {
          bt <- trimws(bl)
          if (!nzchar(bt) || startsWith(bt, "#")) next
          bp <- strsplit(bt, ":")[[1]]
          if (length(bp) >= 1) existing_names <- c(existing_names, trimws(bp[1]))
          existing_bmc <- c(existing_bmc, bl)
        }
      }
      for (nm in names(bmc_entries)) {
        if (!(nm %in% existing_names)) {
          existing_bmc <- c(existing_bmc, sprintf("%s:%s", nm, bmc_entries[[nm]]))
        }
      }
      writeLines(existing_bmc, bmc_path)
    }
    # Trigger rack layout reload
    layout_trigger(layout_trigger() + 1)
    output$cfg_inventory_result <- renderUI({
      div(class = "ksl-banner",
        sprintf("Applied %d device(s) to rack layout. ", length(rows)),
        if (length(bmc_entries) > 0) sprintf("%d BMC map entries added. ", length(bmc_entries)) else "",
        "Rack view updated.")
    })
    showNotification(sprintf("Applied %d devices to rack layout", length(rows)),
                     type = "message", duration = 3)
  })

  # Clear all server entries from racks.csv
  observeEvent(input$cfg_inventory_clear, {
    racks_path <- ksl_racks_path()
    # Wipe the rack CSV completely — header only, no devices
    writeLines("rack,ru,device,kind,height,cluster", racks_path)
    # Clear the BMC map too
    bmc_path <- file.path(getwd(), "config", "bmc_map.txt")
    if (file.exists(bmc_path)) writeLines(character(0), bmc_path)
    # Clear the text area
    updateTextAreaInput(session, "cfg_inventory_bulk", value = "")
    # Trigger rack layout reload so rack view disappears
    layout_trigger(layout_trigger() + 1)
    output$cfg_inventory_result <- renderUI({
      div(class = "ksl-banner", "Inventory cleared. Rack layout is now empty.")
    })
    showNotification("Inventory cleared — rack view reset to empty", type = "message", duration = 3)
  })

  # --- Config: test lanplus via jumphost ------------------------------------

  observeEvent(input$cfg_test_lanplus, {
    target <- trimws(input$cfg_test_ipmi_host)
    if (!nzchar(target)) {
      showNotification("Enter a node name or BMC IP", type = "error")
      return()
    }
    jumphost <- KSL_OOB_NODE
    # Resolve node name to BMC IP if needed
    bmc_ip <- target
    if (!grepl("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", target)) {
      # Look up in node_hosts.json
      hosts_path <- file.path(getwd(), "config", "node_hosts.json")
      node_hosts <- list()
      if (file.exists(hosts_path)) {
        tryCatch({
          node_hosts <- jsonlite::fromJSON(hosts_path, simplifyDataFrame = FALSE)
        }, error = function(e) {})
      }
      # Try base name (strip 't' before digits)
      base_name <- target
      if (grepl("t[0-9]", target)) {
        base_name <- sub("t(?=[0-9])", "", target, perl = TRUE)
      }
      rec <- node_hosts[[base_name]]
      if (is.null(rec)) rec <- node_hosts[[target]]
      if (!is.null(rec) && nzchar(rec$ipmi_ip)) {
        bmc_ip <- rec$ipmi_ip
      } else {
        # Try BMC map
        bmc_path <- file.path(getwd(), "config", "bmc_map.txt")
        if (file.exists(bmc_path)) {
          for (bl in readLines(bmc_path, warn = FALSE)) {
            bt <- trimws(bl)
            if (!nzchar(bt) || startsWith(bt, "#")) next
            bp <- strsplit(bt, ":")[[1]]
            if (length(bp) >= 2 && trimws(bp[1]) == base_name) {
              bmc_ip <- trimws(bp[2])
              break
            }
          }
        }
      }
    }
    showNotification(sprintf("Testing lanplus to %s%s...", bmc_ip,
                             if (nzchar(jumphost) && jumphost != "local")
                               sprintf(" via %s", jumphost) else " locally"),
                     type = "message", duration = 3)
    # Run ipmitool chassis power status
    # Scenario 1: local (no SSH)  Scenario 2: via jumphost (SSH)
    # Try primary password from creds file, then fallback DArla0cm
    is_local <- !nzchar(jumphost) || jumphost == "local" || jumphost == "localhost"
    creds_file <- KSL_CLUSTERS_CFG$ipmi$creds_file
    if (!nzchar(creds_file)) creds_file <- "/etc/ksl-hpc/bmc_creds.json"
    # Read the creds JSON from the jumphost (or locally if is_local).
    pw1 <- ""
    pw_user <- "root"
    creds_json <- tryCatch({
      if (is_local) {
        if (file.exists(creds_file)) readLines(creds_file, warn = FALSE) else ""
      } else {
        out <- system(sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 %s 'cat %s' 2>/dev/null",
                              jumphost, creds_file),
                      intern = TRUE, ignore.stderr = TRUE, timeout = 10)
        out
      }
    }, error = function(e) "")
    if (length(creds_json) > 0 && nzchar(paste(creds_json, collapse = ""))) {
      tryCatch({
        creds <- jsonlite::fromJSON(paste(creds_json, collapse = ""))
        pw1 <- as.character(creds$password)
        pw_user <- as.character(creds$username)
        if (is.na(pw1) || length(pw1) == 0) pw1 <- ""
        if (is.na(pw_user) || length(pw_user) == 0) pw_user <- "root"
      }, error = function(e) {})
    }
    if (!nzchar(pw1)) pw1 <- "xDR@CS3cr37"  # ultimate fallback

    # Try primary password first, then fallback.
    # Simple ssh pattern: ssh hpcmgmt1 'ipmitool ...' — same as command line.
    run_ipmi <- function(ip, user, pw) {
      if (is_local) {
        cmd <- sprintf("ipmitool -I lanplus -H %s -U %s -P \"%s\" chassis power status 2>&1",
                       ip, user, pw)
      } else {
        cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 %s 'ipmitool -I lanplus -H %s -U %s -P \"%s\" chassis power status' 2>/dev/null",
                       jumphost, ip, user, pw)
      }
      tryCatch({
        out <- system(cmd, intern = TRUE, ignore.stderr = FALSE, timeout = 15)
        paste(out, collapse = "\n")
      }, error = function(e) {
        # system() errors on non-zero exit — capture output
        msg <- conditionMessage(e)
        if (grepl("Chassis Power", msg)) msg
        else sprintf("Error: %s", msg)
      })
    }
    result <- run_ipmi(bmc_ip, pw_user, pw1)
    if (!grepl("Chassis Power is", result, ignore.case = TRUE)) {
      # Fallback password
      result <- run_ipmi(bmc_ip, pw_user, "DArla0cm")
    }
    # Parse result
    if (grepl("Chassis Power is on", result, ignore.case = TRUE)) {
      status_class <- "ksl-banner"
      status_text <- "lanplus OK — Chassis Power is ON"
      status_detail <- result
    } else if (grepl("Chassis Power is off", result, ignore.case = TRUE)) {
      status_class <- "ksl-banner"
      status_text <- "lanplus OK — Chassis Power is OFF"
      status_detail <- result
    } else if (grepl("Unable to|Error|failed|timeout|refused", result, ignore.case = TRUE)) {
      status_class <- "ksl-commission-error"
      status_text <- "lanplus FAILED"
      status_detail <- result
    } else {
      status_class <- "ksl-banner"
      status_text <- "lanplus result (unknown)"
      status_detail <- if (nzchar(result)) result else "No output (check SSH to jumphost)"
    }
    output$cfg_test_lanplus_result <- renderUI({
      div(class = status_class,
        strong(status_text), br(),
        tags$code(status_detail))
    })
  })

  # --- Config: test all lanplus ---------------------------------------------

  observeEvent(input$cfg_test_lanplus_all, {
    # Load all inventory nodes with BMC IPs from node_hosts.json
    hosts_path <- file.path(getwd(), "config", "node_hosts.json")
    if (!file.exists(hosts_path)) {
      showNotification("No node_hosts.json found. Run inventory first.", type = "error")
      return()
    }
    tryCatch({
      node_hosts <- jsonlite::fromJSON(hosts_path, simplifyDataFrame = FALSE)
    }, error = function(e) {
      showNotification("Cannot read node_hosts.json", type = "error")
      return()
    })
    # Filter to nodes with BMC IPs
    test_nodes <- list()
    for (nm in names(node_hosts)) {
      rec <- node_hosts[[nm]]
      if (!is.null(rec$ipmi_ip) && nzchar(rec$ipmi_ip)) {
        test_nodes[[nm]] <- rec
      }
    }
    if (length(test_nodes) == 0) {
      showNotification("No nodes with BMC IPs found in inventory", type = "error")
      return()
    }
    n_total <- length(test_nodes)
    showNotification(sprintf("Testing lanplus for %d nodes (parallel)...", n_total),
                     type = "message", duration = 5)

    jumphost <- KSL_OOB_NODE
    is_local <- !nzchar(jumphost) || jumphost == "local" || jumphost == "localhost"
    creds_file <- KSL_CLUSTERS_CFG$ipmi$creds_file
    if (!nzchar(creds_file)) creds_file <- "/etc/ksl-hpc/bmc_creds.json"

    # Read creds from jumphost (or locally)
    pw1 <- ""
    pw_user <- "root"
    creds_json <- tryCatch({
      if (is_local) {
        if (file.exists(creds_file)) readLines(creds_file, warn = FALSE) else ""
      } else {
        system(sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 %s 'cat %s' 2>/dev/null",
                       jumphost, creds_file),
               intern = TRUE, ignore.stderr = TRUE, timeout = 10)
      }
    }, error = function(e) "")
    if (length(creds_json) > 0 && nzchar(paste(creds_json, collapse = ""))) {
      tryCatch({
        creds <- jsonlite::fromJSON(paste(creds_json, collapse = ""))
        pw1 <- as.character(creds$password)
        pw_user <- as.character(creds$username)
        if (is.na(pw1) || length(pw1) == 0) pw1 <- ""
        if (is.na(pw_user) || length(pw_user) == 0) pw_user <- "root"
      }, error = function(e) {})
    }
    if (!nzchar(pw1)) pw1 <- "xDR@CS3cr37"

    # Build a list of node:ip pairs for the remote script
    node_ip_pairs <- sapply(names(test_nodes), function(nm) {
      sprintf("%s|%s", nm, test_nodes[[nm]]$ipmi_ip)
    })
    # Write node list to a temp file — avoids embedding 510 newlines in the
    # command string, which breaks shell quoting (bash: unexpected EOF).
    # The file is piped via SSH stdin to the remote script.
    tmp_nodes <- tempfile(fileext = ".txt")
    writeLines(node_ip_pairs, tmp_nodes)
    on.exit(unlink(tmp_nodes), add = TRUE)

    # Remote script: tries primary password then fallback,
    # runs ipmitool in parallel (xargs -P 100), outputs "node|ip|OK|detail"
    # Pulls: chassis power status + SDR temperature + SEL count
    # Node list is piped via SSH stdin (from the temp file).
    # timeout 5 per attempt, -P 100 parallel → ~510 nodes in ~30s
    remote_script <- paste0(
      'PW1="', pw1, '"; ',
      'PW2="DArla0cm"; ',
      'USER="', pw_user, '"; ',
      'test_one() { ',
      '  local name="$1" ip="$2" out pw temp sel; ',
      '  out=$(timeout 5 ipmitool -I lanplus -H "$ip" -U "$USER" -P "$PW1" chassis power status 2>&1 | tr -d "\\n" | tr -s " "); ',
      '  if ! echo "$out" | grep -q "Chassis Power is"; then ',
      '    out=$(timeout 5 ipmitool -I lanplus -H "$ip" -U "$USER" -P "$PW2" chassis power status 2>&1 | tr -d "\\n" | tr -s " "); ',
      '  fi; ',
      '  if ! echo "$out" | grep -q "Chassis Power is"; then ',
      '    echo "$name|$ip|FAIL|$out"; return; ',
      '  fi; ',
      '  temp=$(timeout 5 ipmitool -I lanplus -H "$ip" -U "$USER" -P "$PW1" sdr type temperature 2>/dev/null | grep -i "temp" | head -3 | tr "\\n" ";" | tr -s " "); ',
      '  sel=$(timeout 5 ipmitool -I lanplus -H "$ip" -U "$USER" -P "$PW1" sel info 2>/dev/null | grep "Entries" | awk "{print \\$3}" | tr -d "\\n"); ',
      '  [ -z "$sel" ] && sel="-"; ',
      '  echo "$name|$ip|OK|$out|SEL=$sel|${temp}"; ',
      '}; ',
      'export -f test_one; ',
      'export PW1 PW2 USER; ',
      'while IFS="|" read name ip; do echo "$name $ip"; done | ',
      'xargs -P 100 -L 1 bash -c "test_one \"\\$0\" \"\\$1\"" 2>&1'
    )

    if (is_local) {
      test_cmd <- sprintf("%s < %s", remote_script, tmp_nodes)
    } else {
      test_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 %s '%s' < %s 2>&1",
                          jumphost, remote_script, tmp_nodes)
    }

    result <- tryCatch({
      out <- system(test_cmd, intern = TRUE, ignore.stderr = FALSE, timeout = 600)
      paste(out, collapse = "\n")
    }, error = function(e) {
      sprintf("Error: %s", conditionMessage(e))
    })

    # Parse results: "node|ip|OK|detail" or "node|ip|FAIL|detail"
    # OK detail contains "Chassis Power is on" or "Chassis Power is off"
    results <- list()
    on_names <- character(0)
    off_names <- character(0)
    fail_names <- character(0)
    result_lines <- strsplit(result, "\n")[[1]]
    for (rl in result_lines) {
      rl <- trimws(rl)
      if (!nzchar(rl)) next
      parts <- strsplit(rl, "\\|")[[1]]
      if (length(parts) < 3) next
      nm <- parts[1]
      ip <- parts[2]
      status <- parts[3]
      detail <- if (length(parts) >= 4) paste(parts[-(1:3)], collapse = "|") else ""
      results[[nm]] <- list(ip = ip, status = status, detail = detail)
      if (status == "OK") {
        if (grepl("power is on", detail, ignore.case = TRUE)) {
          on_names <- c(on_names, nm)
        } else if (grepl("power is off", detail, ignore.case = TRUE)) {
          off_names <- c(off_names, nm)
        } else {
          on_names <- c(on_names, nm)  # default to on if unclear
        }
      } else {
        fail_names <- c(fail_names, nm)
      }
    }

    # Group results by prefix, then compress each group into ranges
    group_results <- function(names_vec, results_list, power_state) {
      if (length(names_vec) == 0) return(list())
      parsed <- lapply(names_vec, function(n) {
        m <- regmatches(n, regexec("^([a-zA-Z]+)([0-9]+)$", n, perl = TRUE))[[1]]
        if (length(m) == 3) list(prefix = m[2], num = as.integer(m[3]), pad = nchar(m[3]), name = n)
        else list(prefix = n, num = NA, pad = 0, name = n)
      })
      prefixes <- sapply(parsed, function(p) p$prefix)
      groups <- list()
      for (pf in unique(prefixes)) {
        idx <- which(prefixes == pf)
        pf_parsed <- parsed[idx]
        pf_names <- names_vec[idx]
        nums <- sapply(pf_parsed, function(p) p$num)
        if (any(is.na(nums))) {
          for (p in pf_parsed) {
            r <- results_list[[p$name]]
            groups[[length(groups) + 1]] <- list(
              range = p$name, count = 1, power = power_state,
              ip = r$ip, detail = r$detail)
          }
        } else {
          ord <- order(nums)
          pf_parsed <- pf_parsed[ord]
          pf_names <- pf_names[ord]
          nums <- nums[ord]
          pads <- sapply(pf_parsed, function(p) p$pad)
          run_start <- 1
          if (length(nums) > 1) {
            for (i in 2:length(nums)) {
              if (nums[i] != nums[i-1] + 1) {
                run_names <- pf_names[run_start:(i-1)]
                pad <- pads[run_start]
                if (length(run_names) == 1) {
                  range_str <- run_names[1]
                } else {
                  range_str <- sprintf("%s[%0*d-%d]", pf, pad, nums[run_start], nums[i-1])
                }
                r <- results_list[[run_names[1]]]
                groups[[length(groups) + 1]] <- list(
                  range = range_str, count = length(run_names),
                  power = power_state, ip = r$ip, detail = r$detail)
                run_start <- i
              }
            }
          }
          run_names <- pf_names[run_start:length(nums)]
          pad <- pads[run_start]
          if (length(run_names) == 1) {
            range_str <- run_names[1]
          } else {
            range_str <- sprintf("%s[%0*d-%d]", pf, pad, nums[run_start], nums[length(nums)])
          }
          r <- results_list[[run_names[1]]]
          groups[[length(groups) + 1]] <- list(
            range = range_str, count = length(run_names),
            power = power_state, ip = r$ip, detail = r$detail)
        }
      }
      groups
    }

    on_groups <- group_results(on_names, results, "ON")
    off_groups <- group_results(off_names, results, "OFF")
    fail_groups <- group_results(fail_names, results, "FAILED")

    build_group_rows <- function(groups) {
      lapply(groups, function(g) {
        cls <- switch(g$power,
          ON = "ksl-ok", OFF = "ksl-warn", FAILED = "ksl-error", "ksl-muted")
        tags$tr(
          tags$td(tags$strong(g$range)),
          tags$td(class = "ksl-muted", sprintf("%d", g$count)),
          tags$td(class = cls, g$power),
          tags$td(class = "ksl-muted", tags$code(substr(g$detail, 1, 80)))
        )
      })
    }

    on_rows <- build_group_rows(on_groups)
    off_rows <- build_group_rows(off_groups)
    fail_rows <- build_group_rows(fail_groups)

    # Password info for display (masked)
    pw_display <- if (nzchar(pw1)) sprintf("%s***", substr(pw1, 1, 2)) else "none"
    pw_fallback <- "DArla0cm"
    pw_masked <- sprintf("Primary: %s*** (user: %s) | Fallback: %s***",
                         substr(pw1, 1, 2), pw_user, substr(pw_fallback, 1, 2))

    output$cfg_test_lanplus_result <- renderUI({
      tagList(
        div(class = "ksl-banner",
          strong(sprintf("Tested %d nodes: %d ON, %d OFF, %d FAILED",
                         length(results), length(on_names), length(off_names), length(fail_names))),
          br(),
          div(class = "ksl-muted", pw_masked)
        ),
        br(),
        if (length(on_rows) > 0) {
          tagList(
            div(class = "ksl-section-title",
                sprintf("ON — %d node%s in %d group%s",
                        length(on_names), if (length(on_names) > 1) "s" else "",
                        length(on_groups), if (length(on_groups) > 1) "s" else "")),
            tags$table(class = "ksl-table",
              tags$thead(tags$tr(
                tags$th("Node Range"), tags$th("Count"),
                tags$th("Power"), tags$th("Detail"))),
              tags$tbody(on_rows)
            ),
            br()
          )
        },
        if (length(off_rows) > 0) {
          tagList(
            div(class = "ksl-section-title",
                sprintf("OFF — %d node%s in %d group%s",
                        length(off_names), if (length(off_names) > 1) "s" else "",
                        length(off_groups), if (length(off_groups) > 1) "s" else "")),
            tags$table(class = "ksl-table",
              tags$thead(tags$tr(
                tags$th("Node Range"), tags$th("Count"),
                tags$th("Power"), tags$th("Detail"))),
              tags$tbody(off_rows)
            ),
            br()
          )
        },
        if (length(fail_rows) > 0) {
          tagList(
            div(class = "ksl-section-title",
                sprintf("FAILED — %d node%s in %d group%s",
                        length(fail_names), if (length(fail_names) > 1) "s" else "",
                        length(fail_groups), if (length(fail_groups) > 1) "s" else "")),
            tags$table(class = "ksl-table",
              tags$thead(tags$tr(
                tags$th("Node Range"), tags$th("Count"),
                tags$th("Power"), tags$th("Detail"))),
              tags$tbody(fail_rows)
            )
          )
        }
      )
    })
    showNotification(sprintf("Test complete: %d ON, %d OFF, %d FAILED",
                             length(on_names), length(off_names), length(fail_names)),
                     type = if (length(fail_names) == 0) "message" else "warning", duration = 5)
  })

  # --- Config: edit IPMI settings -------------------------------------------

  observeEvent(input$cfg_edit_ipmi, {
    cfg <- ksl_load_clusters()
    ipmi <- cfg$ipmi
    showModal(modalDialog(
      title = "Edit IPMI Settings",
      size = "s",
      easyClose = TRUE,
      tagList(
        textInput("cfg_ipmi_oob", "OOB execution node",
                  value = ipmi$oob_execution_node, width = "240px"),
        textInput("cfg_ipmi_collector", "IPMI collector host",
                  value = ipmi$collector_host, width = "240px"),
        textInput("cfg_ipmi_interface", "Interface",
                  value = ipmi$interface, width = "120px"),
        numericInput("cfg_ipmi_timeout", "Timeout (seconds)",
                     value = ipmi$timeout_s, min = 1, width = "120px"),
        numericInput("cfg_ipmi_workers", "Parallel workers",
                     value = ipmi$max_workers, min = 1, max = 100, width = "120px"),
        checkboxInput("cfg_ipmi_fallback", "Enable in-band fallback",
                      value = isTRUE(ipmi$fallback_inband))
      ),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("cfg_ipmi_save", "Save", class = "btn btn-success")
      )
    ))
  })

  observeEvent(input$cfg_ipmi_save, {
    cfg <- ksl_load_clusters()
    cfg$ipmi$oob_execution_node <- tolower(trimws(input$cfg_ipmi_oob))
    cfg$ipmi$collector_host <- tolower(trimws(input$cfg_ipmi_collector))
    cfg$ipmi$interface <- trimws(input$cfg_ipmi_interface)
    cfg$ipmi$timeout_s <- as.integer(input$cfg_ipmi_timeout)
    cfg$ipmi$max_workers <- as.integer(input$cfg_ipmi_workers)
    cfg$ipmi$fallback_inband <- isTRUE(input$cfg_ipmi_fallback)
    ksl_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    showNotification("IPMI settings saved", type = "message", duration = 3)
  })

  # --- Console terminal (IPMI SOL via hpcmgmt1) ------------------------------
  #
  # Serial-over-LAN is the IPMI-native replacement for xCAT rcons.  hpcmgmt1
  # can reach the BMC subnets (kslpower cannot), so the SOL session is opened
  # there inside a tmux session that the embedded terminal attaches to.
  #
  # The BMC password is exported as IPMI_PASSWORD on the remote side and passed
  # with -E; never -P (visible in ps).  bmc_map.txt is keyed by legacy names
  # (gpu072), while the snapshot uses Slurm names (gput072), so we convert.
  shinyterminal::terminal_server("console_term",
                                  cmd = "/opt/ksl-hpc-ops/bin/ksl-console-attach",
                                  args = character())

  console_session_active <- reactiveVal(FALSE)
  console_session_error <- reactiveVal("")

  observeEvent(input$console_open, {
    node <- current_node()
    if (is.null(node) || !nzchar(node)) return()
    if (!grepl("^[a-zA-Z0-9._-]+$", node)) return()
    console_session_error("")

    # Kill any existing ksl-console tmux session first
    system2("tmux", c("kill-session", "-t", "ksl-console"),
            stdout = FALSE, stderr = FALSE)
    Sys.sleep(0.2)

    # bmc_map.txt uses legacy names; the snapshot key is a Slurm name.
    bmc_key <- ksl_legacy_name(node)

    # Open an IPMI SOL session inside tmux.  The remote command:
    #   1. Reads BMC IP from bmc_map.txt (legacy name key)
    #   2. Reads creds from the root-only JSON file
    #   3. Activates SOL with ipmitool -E (password via env, not -P)
    # tmux pipes stderr to a status file so we can detect failures honestly.
    remote <- paste0(
      "BMC=$(grep '^%s:' /opt/ksl-hpc-ops/config/bmc_map.txt | cut -d: -f2) && ",
      "if [ -z \"$BMC\" ]; then echo 'BMC IP not found for %s'; exit 1; fi && ",
      "IPMI_PASSWORD=$(python3 -c \"import json;print(json.load(open('/etc/ksl-hpc/bmc_creds.json'))['password'])\") && export IPMI_PASSWORD && ",
      "USER=$(python3 -c \"import json;print(json.load(open('/etc/ksl-hpc/bmc_creds.json'))['username'])\") && ",
      "ipmitool -I lanplus -H \"$BMC\" -U \"$USER\" -E -e '&' sol activate")
    remote <- sprintf(remote, bmc_key, bmc_key)

    cmd <- sprintf("tmux new-session -d -s ksl-console \"ssh -t hpcmgmt1 '%s'\"",
                   gsub("'", "'\\''", remote, fixed = FALSE))
    system(cmd, ignore.stdout = TRUE, ignore.stderr = TRUE)

    # Check whether the tmux session actually survived.  A failed SOL (wrong
    # BMC, node off, SOL disabled) dies in under a second; a live session
    # persists.  We poll briefly rather than claiming success blindly.
    Sys.sleep(1.0)
    rc <- system2("tmux", c("has-session", "-t", "ksl-console"),
                  stdout = FALSE, stderr = FALSE)
    if (rc == 0) {
      console_session_active(TRUE)
    } else {
      console_session_active(FALSE)
      console_session_error(sprintf(
        paste0("Console failed to connect to %s (BMC: %s). The node may be powered off, ",
               "SOL may be disabled, or the BMC may be unreachable."),
        node, bmc_key))
    }
    session$sendCustomMessage("restart_console_term", list(dummy = runif(1)))
  })

  observeEvent(input$console_close, {
    system2("tmux", c("kill-session", "-t", "ksl-console"),
            stdout = FALSE, stderr = FALSE)
    Sys.sleep(0.2)
    console_session_active(FALSE)
    console_session_error("")
    session$sendCustomMessage("restart_console_term", list(dummy = runif(1)))
  })

  output$console_status <- renderUI({
    node <- current_node()
    active <- console_session_active()
    err <- console_session_error()
    if (nzchar(err)) {
      div(class = "ksl-error",
          icon("exclamation-triangle"),
          sprintf(" %s", err))
    } else if (active) {
      div(class = "ksl-ok",
          icon("check-circle"),
          sprintf("SOL console active for %s. Terminal will attach automatically.",
                  ksl_or_dash(node, "unknown")))
    } else {
      div(class = "ksl-muted",
          "No console session running. Click Open Console to connect.")
    }
  })
}

#' Text-only metric rendering for data tables.
ksl_metric_text <- function(m, digits = 1) {
  # Must ALWAYS return exactly one string.  These values feed data.frame()
  # columns, and a zero-length return mixes with length-1 columns to produce
  # "arguments imply differing number of rows: 1, 0".  Guard length, not just
  # NULL: JSON nulls decode to list()/character(0), which is not NULL.
  if (is.null(m) || length(m) == 0) return("\u2014")
  if (!is.list(m)) return(ksl_or_dash(ksl_fmt_num(m[1], NULL, digits)))
  status <- if (length(m$status) == 0) "unknown" else as.character(m$status)[1]
  if (status %in% c("ok", "stale") && length(m$value) > 0 &&
      is.numeric(m$value) && !is.na(m$value[1])) {
    txt <- formatC(m$value[1], format = "f", digits = digits)
    if (identical(status, "stale")) return(paste0(txt, " (stale)"))
    return(txt)
  }
  switch(status, "unsupported" = "n/a", "not_collected" = "\u2014",
         toupper(gsub("_", " ", status)))
}

shinyApp(ui, server)
