# =============================================================================
# clusters_ui.R — combined Slurm cluster and active-job workspace
# =============================================================================

cops_cluster_attention <- function(state, base = "", flags = "") {
  value <- tolower(paste(cops_or_dash(state), cops_or_dash(base), cops_or_dash(flags)))
  grepl("down|drain|fail|error|unknown|maint|not.responding|power", value)
}

cops_cluster_node_link <- function(node) {
  node <- cops_or_dash(node, "—")
  if (identical(node, "—")) return(node)
  as.character(tags$button(
    type = "button", class = "cops-cluster-node-link",
    onclick = sprintf("Shiny.setInputValue('node_click','%s',{priority:'event'});",
                      cops_js_string(node)),
    shiny::icon("server"), node
  ))
}

#' Vectorized node-link buttons for large tables.
#'
#' Emits the same markup and click contract as `cops_cluster_node_link()`
#' (class `cops-cluster-node-link`, `node_click` input event) without
#' building an htmltools tag object per row.
cops_cluster_node_links <- function(nodes) {
  nodes <- vapply(nodes, cops_or_dash, character(1), dash = "\u2014")
  is_dash <- nodes == "\u2014" | is.na(nodes)
  onclick <- sprintf("Shiny.setInputValue('node_click','%s',{priority:'event'});",
                     cops_js_string(nodes))
  out <- paste0(
    '<button type="button" class="cops-cluster-node-link" onclick="',
    htmltools::htmlEscape(onclick, attribute = TRUE),
    '"><i class="fas fa-server" role="presentation" aria-label="server icon"></i>',
    htmltools::htmlEscape(nodes), '</button>')
  out[is_dash] <- nodes[is_dash]
  out
}

#' Vectorized cluster badge cells for cluster tables.
cops_cluster_badge_html <- function(name, color) {
  color_esc <- htmltools::htmlEscape(color, attribute = TRUE)
  paste0('<span class="cops-table-cluster-badge" style="background:', color_esc,
         ';border-color:', color_esc, '">',
         htmltools::htmlEscape(as.character(name)), '</span>')
}

cops_cluster_capacity <- function(frame) {
  column_total <- function(name) {
    if (is.null(frame) || !nrow(frame) || !(name %in% names(frame))) return(0)
    values <- suppressWarnings(as.numeric(frame[[name]]))
    sum(values[is.finite(values)], na.rm = TRUE)
  }
  cpu_allocated <- column_total(".CPUAllocated")
  cpu_total <- column_total(".CPUTotal")
  memory_allocated <- column_total(".MemoryAllocatedMB")
  memory_total <- column_total(".MemoryTotalMB")
  gpu_allocated <- column_total(".GPUAllocated")
  gpu_total <- column_total(".GPUTotal")
  list(
    cpu_allocated = cpu_allocated,
    cpu_total = cpu_total,
    cpu_percent = if (cpu_total > 0) 100 * cpu_allocated / cpu_total else NA_real_,
    memory_allocated = memory_allocated,
    memory_total = memory_total,
    memory_percent = if (memory_total > 0) 100 * memory_allocated / memory_total else NA_real_,
    gpu_allocated = gpu_allocated,
    gpu_total = gpu_total,
    gpu_percent = if (gpu_total > 0) 100 * gpu_allocated / gpu_total else NA_real_
  )
}

cops_cluster_percent_label <- function(value) {
  if (is.null(value) || !length(value) || !is.finite(value[1])) return("—")
  sprintf("%.1f%%", value[1])
}

cops_clusters_workspace_ui <- function() {
  div(class = "cops-clusters-workspace",
    cops_page_header("Clusters",
      eyebrow = "Infrastructure",
      icon_name = "layer-group",
      description = paste0("Monitor scheduler state, capacity, active ",
        "workload placement, and users from one coordinated Slurm ",
        "workspace."),
      meta = div(class = "cops-config-badges", uiOutput("clusters_hero_badges"))),

    div(class = "cops-clusters-kpi-strip", uiOutput("clusters_kpis")),

    div(class = "cops-clusters-command-panel",
      div(class = "cops-clusters-command-copy",
        div(class = "cops-clusters-command-icon", shiny::icon("filter")),
        div(tags$h3("Scope the scheduler"),
            tags$p("The cluster selector coordinates node state, workload totals, cards, and job placement."))
      ),
      div(class = "cops-clusters-filter-grid",
        selectInput("slurm_cluster_filter", "Cluster",
                    choices = c("All clusters" = "all"), selected = "all"),
        selectInput("slurm_state_filter", "Node state",
                    choices = c("All states" = "all", "Ready / busy" = "ready",
                                "Idle" = "idle", "Allocated / mixed" = "busy",
                                "Needs attention" = "attention"), selected = "all"),
        div(class = "cops-clusters-selected", uiOutput("slurm_cluster_indicator"))
      ),
      div(class = "cops-clusters-command-actions",
        uiOutput("clusters_refresh_status")
      )
    ),

    div(class = "cops-clusters-panel cops-clusters-overview-panel",
      div(class = "cops-clusters-panel-head",
        div(class = "cops-clusters-panel-title",
          div(class = "cops-clusters-panel-icon", shiny::icon("cubes")),
          div(tags$h3("Cluster overview"),
              tags$p("Select a card to focus the node and workload tables on that scheduler."))
        )
      ),
      div(class = "cops-clusters-panel-body", uiOutput("clusters_cards"))
    ),

    div(class = "cops-clusters-panel",
      div(class = "cops-clusters-panel-head",
        div(class = "cops-clusters-panel-title",
          div(class = "cops-clusters-panel-icon", shiny::icon("server")),
          div(tags$h3("Node state and capacity"),
              tags$p("Scheduler state, flags, partitions, CPU and memory capacity, and active placement counts."))
        ),
        uiOutput("slurm_summary", inline = TRUE)
      ),
      div(class = "cops-clusters-panel-body",
        div(class = "cops-clusters-datatable", DT::DTOutput("slurm_table"))
      )
    ),

    div(class = "cops-clusters-panel",
      div(class = "cops-clusters-panel-head",
        div(class = "cops-clusters-panel-title",
          div(class = "cops-clusters-panel-icon", shiny::icon("tasks")),
          div(tags$h3("Active jobs"),
              tags$p("Running workload placements, ownership, runtime, limits, partitions, and requested accelerators."))
        ),
        uiOutput("jobs_summary", inline = TRUE)
      ),
      div(class = "cops-clusters-panel-body",
        div(class = "cops-clusters-datatable", DT::DTOutput("jobs_table"))
      )
    )
  )
}

cops_cluster_cards_ui <- function(cards, selected = "all") {
  if (is.null(cards) || !length(cards)) {
    return(div(class = "cops-clusters-empty", shiny::icon("server"),
               div(tags$h4("No configured Slurm clusters"),
                   tags$p("Add a Slurm cluster in Config to populate this workspace."))))
  }
  div(class = "cops-cluster-card-grid", lapply(cards, function(card) {
    active <- identical(selected, card$name)
    tags$button(
      type = "button",
      class = paste("cops-cluster-card", if (active) "is-selected" else NULL,
                    if (card$attention > 0L || identical(card$collect_state, "failed") ||
                        identical(card$collect_state, "partial")) "has-attention" else NULL),
      style = sprintf("--cluster-color:%s;", card$color),
      onclick = sprintf("Shiny.setInputValue('clusters_card_select','%s',{priority:'event'});",
                        cops_js_string(card$name)),
      div(class = "cops-cluster-card-head",
        span(class = "cops-cluster-card-mark"),
        div(strong(card$name), span(cops_or_dash(card$head, "No head configured"))),
        # A failed/partial exporter renders its real collection state — never
        # a Healthy badge over zeros, and attention counts only qualify a
        # cluster whose data actually arrived.
        if (identical(card$collect_state, "failed"))
          cops_config_badge("Unreachable", "plug-circle-xmark", "bad")
        else if (card$attention > 0L)
          cops_config_badge(sprintf("%s attention", card$attention), "exclamation-circle", "warn")
        else if (identical(card$collect_state, "partial"))
          cops_config_badge("Partial", "circle-half-stroke", "warn")
        else if (identical(card$collect_state, "missing") || identical(card$collect_state, "unknown"))
          cops_config_badge("Not collected", "circle-question", "neutral")
        else
          cops_config_badge("Healthy", "check-circle", "good")
      ),
      div(class = "cops-cluster-card-metrics",
        div(span("Nodes"), strong(format(card$nodes, big.mark = ","))),
        div(span("Ready"), strong(format(card$ready, big.mark = ","))),
        div(span("Jobs"), strong(format(card$jobs, big.mark = ","))),
        div(span("Users"), strong(format(card$users, big.mark = ","))),
        div(span("CPU use"), strong(cops_or_dash(card$cpu_use, "—"))),
        div(span("GPU use"), strong(cops_or_dash(card$gpu_use, "—")))
      )
    )
  }))
}
