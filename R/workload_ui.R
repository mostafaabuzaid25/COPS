# =============================================================================
# R/workload_ui.R — Users & Workloads workspace (Phase 5b)
#
# Detection-only login-node workload console: overview KPIs, paged
# Active Users / Processes / Violations tables (browser-side cursor
# pagination against /api/v1/workloads/*), trend charts, and the policy
# editor.  Every mutation is re-checked server-side; usernames are
# masked (uid:N) unless the actor holds user:activity:read.
# =============================================================================

#' Duration choices shared with the rule UI (seconds values).
cops_workload_duration_choices <- function() {
  c("Immediate" = "0", "30 seconds" = "30", "1 minute" = "60",
    "2 minutes" = "120", "5 minutes" = "300", "10 minutes" = "600",
    "15 minutes" = "900", "30 minutes" = "1800", "1 hour" = "3600",
    "4 hours" = "14400", "1 day" = "86400", "7 days" = "604800")
}

cops_workload_suppress_choices <- function() {
  c("1 hour" = "3600", "4 hours" = "14400",
    "24 hours" = "86400", "7 days" = "604800")
}

cops_workload_threshold_unit <- function(type) {
  switch(cops_or_dash(type, ""),
    cpu = "% of one core", memory = "GiB", user_memory = "GiB",
    user_cpu = "% summed", gpu = "GPU %", ai_workload = "confidence floor",
    long_running = "% of one core", "%")
}

#' Humanize elapsed seconds ("2h 10m", "3d 4h").
cops_workload_humanize <- function(seconds) {
  s <- suppressWarnings(as.numeric(seconds))
  if (!is.finite(s) || s < 0) return("—")
  if (s < 60) return(sprintf("%ds", round(s)))
  if (s < 3600) return(sprintf("%dm", round(s / 60)))
  if (s < 86400) return(sprintf("%dh %dm", floor(s / 3600),
                               round((s %% 3600) / 60)))
  sprintf("%dd %dh", floor(s / 86400), round((s %% 86400) / 3600))
}

#' Freshness pill for one latest-sample row.
cops_workload_freshness_pill <- function(sample, poll_interval_s = 120L) {
  if (is.null(sample) || !length(sample))
    return(cops_ds_pill("NO DATA", "muted"))
  if (identical(as.integer(sample$ok), 0L))
    return(cops_ds_pill(
      sprintf("UNREACHABLE%s",
              if (nzchar(cops_or_dash(sample$error_code, "")))
                paste0(" — ", sample$error_code) else ""),
      "bad"))
  age <- tryCatch(
    difftime(Sys.time(),
             as.POSIXct(sample$collected_at, format = "%Y-%m-%dT%H:%M:%SZ",
                        tz = "UTC"), units = "secs"),
    error = function(e) NA)
  if (!is.finite(as.numeric(age)))
    return(cops_ds_pill("UNKNOWN", "muted"))
  if (as.numeric(age) < 2 * poll_interval_s)
    cops_ds_pill("LIVE", "good") else cops_ds_pill("STALE", "warn")
}

#' Module UI — shared hero above one tabsetPanel of sub-tabs, each body
#' lazy-rendered.
cops_workload_ui <- function(id) {
  ns <- shiny::NS(id)
  shiny::div(class = "cops-workload cops-asset-tabs",
    cops_page_header("Users & Workloads",
      eyebrow = "Operations",
      icon_name = "users",
      description = paste0("Detection-only view of login-node activity: ",
        "sessions, processes, policy violations, user warnings, and ",
        "thresholds.")),
    shiny::tabsetPanel(id = ns("workload_tabs"), type = "tabs",
      shiny::tabPanel("Overview", value = "overview",
        shiny::uiOutput(ns("workload_overview_bar")),
        shiny::uiOutput(ns("workload_overview_body"))),
      shiny::tabPanel("Active Users", value = "users",
        shiny::uiOutput(ns("workload_users_body"))),
      shiny::tabPanel("Processes & Workloads", value = "processes",
        shiny::uiOutput(ns("workload_processes_body"))),
      shiny::tabPanel("Violations", value = "violations",
        shiny::uiOutput(ns("workload_violations_body"))),

      shiny::tabPanel("Warning Center", value = "warnings",
        if (exists("cops_user_warn_ui", mode = "function"))
          cops_user_warn_ui(ns("warncenter")) else NULL),
      shiny::tabPanel("Policies", value = "policies",
        shiny::uiOutput(ns("workload_policies_body")))))
}

cops_workload_server <- function(id, authenticated, session_user,
                                 session_token, session_capability_cached) {
  shiny::moduleServer(id, function(input, output, session) {
    ns <- session$ns
    who <- function() cops_or_dash(
      if (is.reactive(session_user)) session_user() else session_user, "")
    can_manage <- function() session_capability_cached("workload:policy:manage")
    can_reveal <- function()
      session_capability_cached("user:activity:read") ||
      session_capability_cached("workload:users:reveal")
    can_notify <- function()
      session_capability_cached("reputation:incident:review") ||
      session_capability_cached("user:warning:send")
    # Credit standing is accountability data — never fetch or render it
    # for viewers without the profile capability, no matter which surface
    # (leaderboard bars, violator cards) would carry the pill.
    can_view_credit <- function() session_capability_cached("user:profile:view")
    # Cross-module focus: the violations table Notify action can push a
    # canonical user id here to open that profile in the user directory.
    userdir_focus <- shiny::reactiveVal(NULL)
    # Re-focusing the same user must still fire the drawer: a bare cuid set
    # twice produces no observable event, so every focus carries a nonce.
    userdir_open <- function(cuid)
      userdir_focus(list(cuid = cuid, nonce = runif(1L)))

    # Cached reactive — assigning a reactiveVal inside a render context
    # self-invalidates the output and races Shiny's progress protocol.
    # reactivePoll re-reads the node strip whenever the workload DB's
    # mtime moves (each poller sweep), so parked sessions stop showing
    # render-time-frozen freshness/KPIs; the check is a bare stat.
    workload_db_mtime <- function() {
      p <- tryCatch(cops_workload_db_path(), error = function(e) "")
      if (!nzchar(cops_or_dash(p, ""))) return(Sys.time())
      mt <- file.info(p)$mtime
      if (is.na(mt)) Sys.time() else mt
    }
    nodes_react <- shiny::reactivePoll(
      30000, session,
      checkFunc = workload_db_mtime,
      valueFunc = function() {
        res <- tryCatch(cops_svc_workload_nodes(who()),
                        error = function(e) NULL)
        df <- if (isTRUE(res$ok)) res$data$nodes else data.frame()
        # Belt: the service already dedupes tied latest samples — repeat the
        # collapse so chips/KPIs count each host once no matter the caller.
        cops_workload_latest_dedupe(df)
      })
    nodes_for <- function() nodes_react()

    # Live tables: each sweep invalidates nodes_react; re-read the current
    # cursor of every paged table so users/processes/findings track the
    # poller without a manual retry.  No-op for tables not yet created.
    shiny::observeEvent(nodes_react(), {
      cops_paged_refresh(session, c(ns("workload_users_table"),
                                    ns("workload_proc_table"),
                                    ns("workload_findings_table")))
    }, ignoreInit = TRUE)
    node_choices <- function() {
      n <- nodes_for()
      hosts <- if (is.data.frame(n) && nrow(n))
        sort(unique(as.character(n$node))) else character(0)
      c("All protected nodes" = "", stats::setNames(hosts, hosts))
    }

    svc_guard <- function(capability) {
      cops_guard_capability(authenticated, who(), capability, session,
                            session_token = session_token)
    }

    # -- Overview -------------------------------------------------------------
    # The toolbar (node/window selects, freshness, scope) renders in its own
    # output that never subscribes to the filter inputs.  A select inside
    # the renderUI it feeds is destroyed and rebuilt on every change, and
    # selectize's re-init feedback looped the whole overview render
    # (~3 renders/sec of full service calls).  `selected` reads the live
    # inputs under isolate() so re-renders still preserve the operator's
    # choices without re-triggering on them.
    output$workload_overview_bar <- shiny::renderUI({
      req(input$workload_tabs == "overview")
      nodes <- nodes_for()
      pol <- tryCatch(cops_svc_workload_policies(who()),
                      error = function(e) NULL)
      cfg <- if (isTRUE(pol$ok)) pol$data$policies else list()
      poll_s <- suppressWarnings(as.integer(cfg$poll_interval_s %||% 120L))
      if (!is.finite(poll_s) || poll_s < 30L) poll_s <- 120L
      freshness <- if (is.data.frame(nodes) && nrow(nodes))
        tagList(lapply(seq_len(nrow(nodes)), function(i) tagList(
          span(class = "cops-workload-fresh-node", nodes$node[i]),
          cops_workload_freshness_pill(as.list(nodes[i, , drop = FALSE]),
                                       poll_s))))
      else cops_ds_pill("NO DATA", "muted")
      scope <- cfg$scope %||% list()
      scope_parts <- c(
        if (length(scope$protected_profiles))
          sprintf("profiles: %s",
                  paste(scope$protected_profiles, collapse = ", ")),
        if (length(scope$protected_nodes))
          sprintf("nodes: %s",
                  paste(scope$protected_nodes, collapse = ", ")),
        if (length(scope$excluded_nodes))
          sprintf("excluded: %s",
                  paste(scope$excluded_nodes, collapse = ", ")))
      scope_txt <- if (length(scope_parts))
        paste(scope_parts, collapse = " · ") else "scope: all profiles"
      tagList(
        div(class = "cops-workload-toolbar",
          selectInput(ns("workload_node"), "Node",
                      choices = node_choices(),
                      selected = isolate(cops_or_dash(input$workload_node, "")),
                      width = "220px"),
          selectInput(ns("workload_overview_hours"), "Window",
                      choices = c("6 hours" = 6L, "24 hours" = 24L,
                                  "7 days" = 168L),
                      selected = isolate(input$workload_overview_hours %||% 24L),
                      width = "130px"),
          div(class = "cops-workload-freshness", freshness)),
        cops_ds_alert(
          "CPU % is ps lifetime-average of one core — 400 % ≈ 4 cores averaged over the process lifetime, not an instantaneous reading",
          "info"),
        div(class = "cops-muted cops-workload-scope", scope_txt))
    })

    output$workload_overview_body <- shiny::renderUI({
      req(input$workload_tabs == "overview")
      nodes <- nodes_for()
      sel_node <- cops_or_dash(input$workload_node, "")
      latest <- nodes
      if (nzchar(sel_node) && is.data.frame(latest) && nrow(latest))
        latest <- latest[latest$node == sel_node, , drop = FALSE]
      ov <- tryCatch(cops_svc_workload_overview(who()),
                     error = function(e) NULL)

      # KPI aggregates over the selected scope's latest samples.
      ok_rows <- if (is.data.frame(latest) && nrow(latest))
        latest[latest$ok == 1L, , drop = FALSE] else latest[0, ]
      hi <- tryCatch({
        pg <- cops_workload_processes_page(
          params = list(node = sel_node, limit = 200),
          reveal_users = can_reveal())
        df <- pg$rows
        if (is.data.frame(df) && nrow(df))
          sum(df$cpu_pct >= 100 |
                df$rss_bytes >= 4 * 1024^3, na.rm = TRUE) else 0L
      }, error = function(e) 0L)
      active_viol <- 0L
      if (isTRUE(ov$ok))
        active_viol <- (ov$data$findings_firing %||% 0L) +
          (tryCatch({ f <- cops_workload_findings_page(
              params = list(state = "acknowledged", limit = 200))
            if (is.data.frame(f$rows)) nrow(f$rows) else 0L },
            error = function(e) 0L))
      load_vals <- if (nrow(ok_rows))
        suppressWarnings(as.numeric(ok_rows$load1)) else numeric(0)
      load_vals <- load_vals[is.finite(load_vals)]
      cores <- if (nrow(ok_rows))
        sum(suppressWarnings(as.integer(ok_rows$ncpu)), na.rm = TRUE) else 0L
      kpi_load <- if (length(load_vals))
        sprintf("load %s / %d cores",
                format(round(mean(load_vals), 1), trim = TRUE),
                as.integer(cores)) else "—"
      mem_vals <- if (nrow(ok_rows))
        suppressWarnings(as.numeric(ok_rows$memory_used_pct)) else numeric(0)
      mem_vals <- mem_vals[is.finite(mem_vals)]
      kpi_mem <- if (length(mem_vals))
        sprintf("%.0f %%", mean(mem_vals)) else "—"

      kpi_grid <- div(class = "cops-ds-kpi-grid",
        cops_ds_kpi("Load", kpi_load, kind = "neutral"),
        cops_ds_kpi("Memory used", kpi_mem, kind = "neutral"),
        cops_ds_kpi("Active sessions",
                    if (nrow(ok_rows)) sum(ok_rows$session_count,
                                           na.rm = TRUE) else "—"),
        cops_ds_kpi("Active users",
                    if (nrow(ok_rows)) sum(ok_rows$user_count,
                                           na.rm = TRUE) else "—"),
        cops_ds_kpi("High-resource workloads", hi,
                    kind = if (hi > 0) "warn" else "good"),
        cops_ds_kpi("Active violations", active_viol,
                    kind = if (active_viol > 0) "bad" else "good"))
      # Per-node cards — descriptive stats over the selected window
        # (capped at 8 nodes; Processes & Workloads carries the full
        # fleet).  Window applies to the trend-derived figures; "now"
        # values come from each node's latest sample.
        hrs <- suppressWarnings(
          as.integer(input$workload_overview_hours %||% 24L))
        if (!is.finite(hrs) || hrs < 1L) hrs <- 24L
        win_lbl <- if (hrs > 24L)
          sprintf("%dd", hrs %/% 24L) else sprintf("%dh", hrs)

        # Reputation lookup shared by the usage bars and the violator
        # cards — keyed by network id; absent profiles render no pill.
        rep_map <- new.env(parent = emptyenv())
        rep_pill <- function(uname) {
          if (!can_view_credit()) return(NULL)
          if (!exists("map", envir = rep_map)) return(NULL)
          m <- rep_map$map
          hit <- m[tolower(cops_or_dash(m$network_id, "")) ==
                   tolower(cops_or_dash(uname, "")), , drop = FALSE]
          if (!nrow(hit)) return(NULL)
          cr <- suppressWarnings(as.integer(hit$reputation_credit[1]))
          if (is.na(cr)) return(NULL)
          cat <- cops_reputation_category(cr)
          cops_ds_pill(sprintf("%d %s", cr, cat),
                       if (cr >= 90L) "good" else if (cr >= 75L) "info"
                       else if (cr >= 50L) "warn" else "bad")
        }
        # Horizontal bar list — df rows carry a label column, a numeric
        # value column, and a fmt(value, row) -> display string.
        bar_list <- function(df, val, fmt, label_key = "user") {
          if (!is.data.frame(df) || !nrow(df))
            return(div(class = "cops-muted", "—"))
          mx <- max(as.numeric(df[[val]]), na.rm = TRUE)
          if (!is.finite(mx) || mx <= 0) mx <- 1
          div(lapply(seq_len(nrow(df)), function(i) {
            pct <- round(100 * as.numeric(df[[val]][i]) / mx)
            div(class = "cops-workload-bar-row",
              span(class = "cops-workload-bar-label",
                   df[[label_key]][i], " ",
                   rep_pill(df[[label_key]][i])),
              div(class = "cops-workload-bar",
                  div(class = "cops-workload-bar-fill",
                      style = sprintf("width:%d%%", pct))),
              span(class = "cops-workload-bar-val",
                   fmt(as.numeric(df[[val]][i]), df[i, ])))
          }))
        }
        fmt_wall <- function(s, row = NULL) {
          s <- suppressWarnings(as.numeric(s))
          if (!is.finite(s) || s < 0) return("—")
          if (s >= 86400) sprintf("%dd %dh", floor(s / 86400),
                                  floor(s %% 86400 / 3600))
          else if (s >= 3600) sprintf("%dh %dm", floor(s / 3600),
                                      floor(s %% 3600 / 60))
          else if (s >= 60) sprintf("%dm", floor(s / 60))
          else sprintf("%ds", floor(s))
        }

        node_cards <- NULL
        if (is.data.frame(latest) && nrow(latest)) {
          hosts <- unique(as.character(latest$node))
          hosts <- hosts[!is.na(hosts) & nzchar(hosts)]
          node_cards <- lapply(utils::head(hosts, 8L), function(h) {
            cur <- latest[latest$node == h, , drop = FALSE][1L, ]
            tr <- tryCatch(cops_svc_workload_trend(who(), h, hrs),
                           error = function(e) NULL)
            df <- if (isTRUE(tr$ok)) tr$data$trend else data.frame()
            stat <- function(v, fmt_fn = identity, na = "—") {
              v <- suppressWarnings(as.numeric(v))
              v <- v[is.finite(v)]
              if (!length(v)) na else fmt_fn(v)
            }
            pct <- function(v) sprintf("%.0f %%", v)
            ld <- function(v) format(round(v, 1), trim = TRUE)
            rows <- list(
              cops_ds_kv("Load now", stat(cur$load1, ld)),
              cops_ds_kv("Memory now", stat(cur$memory_used_pct, pct)),
              cops_ds_kv("Sessions",
                         stat(cur$session_count, as.integer)),
              cops_ds_kv("Active users",
                         stat(cur$user_count, as.integer)))
            if (is.data.frame(df) && nrow(df))
              rows <- c(rows, list(
                cops_ds_kv(sprintf("Avg load (%s)", win_lbl),
                           stat(mean(df$load1, na.rm = TRUE), ld)),
                cops_ds_kv(sprintf("Peak load (%s)", win_lbl),
                           stat(max(df$load1, na.rm = TRUE), ld)),
                cops_ds_kv(sprintf("Avg memory (%s)", win_lbl),
                           stat(mean(df$memory_used_pct,
                                     na.rm = TRUE), pct)),
                cops_ds_kv(sprintf("Peak memory (%s)", win_lbl),
                           stat(max(df$memory_used_pct,
                                    na.rm = TRUE), pct))))
            div(class = "cops-workload-node-card",
              div(class = "cops-workload-node-card-head", strong(h)),
              do.call(cops_ds_dl,
                      c(rows, list(class = "cops-workload-node-stats"))),
              if (!is.data.frame(df) || !nrow(df))
                div(class = "cops-muted",
                    sprintf("No samples in the %s window.", win_lbl)))
          })
        }

        # Usage leaderboards — latest sample, selected scope.
        tops <- tryCatch({
          pg <- cops_workload_users_page(
            params = list(node = sel_node, limit = 5,
                          sort = "cpu_pct", direction = "desc"),
            reveal_users = can_reveal())
          pg$rows
        }, error = function(e) data.frame())
        rss <- tops
        if (is.data.frame(rss) && nrow(rss))
          rss <- rss[order(-as.numeric(rss$rss_bytes)), , drop = FALSE]

        # Violator leaderboards — all findings in scope, ranked by
        # frequency and by summed wall time.
        viol <- tryCatch(
          cops_workload_top_violators(sel_node, can_reveal()),
          error = function(e) data.frame())
        v_freq <- v_wall <- data.frame()
        if (is.data.frame(viol) && nrow(viol)) {
          viol$wall_s <- suppressWarnings(as.numeric(viol$wall_s))
          viol$findings <- suppressWarnings(as.numeric(viol$findings))
          v_freq <- utils::head(
            viol[order(-viol$findings, -viol$wall_s), ], 5L)
          v_wall <- utils::head(
            viol[order(-viol$wall_s, -viol$findings), ], 5L)
        }

        # One reputation fetch covering every visible subject.
        subj <- unique(c(if (is.data.frame(tops) && nrow(tops))
                           cops_or_dash(tops$user, character(0)),
                         if (is.data.frame(viol) && nrow(viol) &&
                             can_reveal())
                           cops_or_dash(viol$subject, character(0))))
        subj <- subj[nzchar(subj)]
        if (length(subj) && can_view_credit()) {
          r <- tryCatch(cops_svc_users_reputation(who(), subj),
                        error = function(e) NULL)
          if (isTRUE(r$ok)) rep_map$map <- r$data$reputation
        }

        boards <- tagList(
          if (length(node_cards))
            div(class = "cops-workload-trend-grid", node_cards),
          div(class = "cops-workload-trend-grid",
            cops_ds_card(title = "Top users by CPU",
              bar_list(tops, "cpu_pct",
                       function(v, r) sprintf("%.0f %%", v))),
            cops_ds_card(title = "Top users by RSS",
              bar_list(rss, "rss_bytes",
                       function(v, r) sprintf("%.1f GiB",
                                              v / 1024^3)))),
          div(class = "cops-workload-trend-grid",
            cops_ds_card(title = "Top violators — frequency",
              bar_list(v_freq, "findings", function(v, r)
                sprintf("%d %s · %s", as.integer(v),
                        if (as.integer(v) == 1L) "violation" else "violations",
                        fmt_wall(r$wall_s)), label_key = "subject")),
            cops_ds_card(title = "Top violators — wall time",
              bar_list(v_wall, "wall_s", function(v, r)
                sprintf("%s · %d %s", fmt_wall(v), as.integer(r$findings),
                        if (as.integer(r$findings) == 1L)
                          "violation" else "violations"),
                label_key = "subject"))))
        tagList(kpi_grid, boards)
    })

    # -- Active Users ----------------------------------------------------------
    output$workload_users_body <- shiny::renderUI({
      req(input$workload_tabs == "users")
      reveal <- can_reveal()
      cfg <- list(
        kind = "workload_users", dataKey = "users",
        endpoint = "api/v1/workloads/users", limit = 25L,
        pageSizes = c(25L, 50L, 100L),
        sort = "cpu_pct", direction = "desc",
        emptyText = "No users on protected nodes in the latest sample.",
        canProfile = session_capability_cached("user:profile:view"),
        profileInput = ns("workload_finding_profile"),
        columns = list(
          list(key = "user", label = "User", sort = "user"),
          list(key = "node", label = "Node", sort = "node"),
          list(key = "sessions", label = "Sessions", sort = "sessions"),
          list(key = "processes", label = "Processes",
               sort = "processes"),
          list(key = "cpu_pct", label = "CPU %", sort = "cpu_pct"),
          list(key = "cores", label = "Cores-eq"),
          list(key = "rss_bytes", label = "RSS GiB",
               sort = "rss_bytes")),
        bindFilters = list(
          list(param = "q", sel = paste0("#", ns("workload_users_q")),
               debounce = 280L),
          list(param = "node", sel = paste0("#", ns("workload_users_node")))))
      tagList(
        div(class = "cops-workload-toolbar",
          selectInput(ns("workload_users_node"), "Node",
                      choices = node_choices(), width = "200px"),
          tags$label(class = "sr-only", `for` = ns("workload_users_q"), "Search users"),
          textInput(ns("workload_users_q"), NULL,
                    placeholder = "Search user/uid…", width = "200px"),
          if (!reveal)
            span(class = "cops-workload-lock cops-ds-pill muted",
                 shiny::icon("lock"),
                 "usernames masked — requires user:activity:read")
          else span(`data-workload-reveal` = "workload_users_reveal")),
        div(id = ns("workload_users_table"),
            class = "cops-asset-table-wrap"),
        tags$script(shiny::HTML(sprintf(
          paste0("(function(){var el=document.getElementById(%s);",
                 "if(el&&window.CopsPagedTable)CopsPagedTable.create(el,%s);",
                 "})();"),
          jsonlite::toJSON(ns("workload_users_table"), auto_unbox = TRUE),
          jsonlite::toJSON(cfg, auto_unbox = TRUE)))))
    })

    # -- Processes & Workloads ---------------------------------------------------
    output$workload_processes_body <- shiny::renderUI({
      req(input$workload_tabs == "processes")
      cfg <- list(
        kind = "workload_processes", dataKey = "processes",
        endpoint = "api/v1/workloads/processes", limit = 25L,
        pageSizes = c(25L, 50L, 100L),
        sort = "cpu_pct", direction = "desc",
        detailInput = ns("workload_proc_view"),
        canProfile = session_capability_cached("user:profile:view"),
        profileInput = ns("workload_finding_profile"),
        emptyText = "No processes match this filter.",
        columns = list(
          # pid rides inside the Process cell ("comm (pid N)") and
          # workload inside Class — merged subordinate cells keep the
          # row inside the 9-cell density budget.
          list(key = "user", label = "User", sort = "user"),
          list(key = "node", label = "Node", sort = "node"),
          list(key = "comm", label = "Process", sort = "comm"),
          list(key = "cpu_pct", label = "CPU %", sort = "cpu_pct"),
          list(key = "rss_bytes", label = "RSS", sort = "rss_bytes"),
          list(key = "elapsed_s", label = "Runtime",
               sort = "elapsed_s"),
          list(key = "classification", label = "Class · Workload",
               sort = "classification"),
          list(key = "finding_state", label = "Policy"),
          list(key = "view", label = "")),
        bindFilters = list(
          list(param = "node", sel = paste0("#", ns("workload_proc_node"))),
          list(param = "classification",
               sel = paste0("#", ns("workload_proc_class"))),
          list(param = "q", sel = paste0("#", ns("workload_proc_q")),
               debounce = 280L),
          list(param = "min_cpu", sel = paste0("#", ns("workload_proc_mincpu")),
               debounce = 400L)))
      tagList(
        div(class = "cops-workload-toolbar",
          selectInput(ns("workload_proc_node"), "Node",
                      choices = node_choices(), width = "180px"),
          selectInput(ns("workload_proc_class"), "Classification",
            choices = c("All" = "", "System" = "system",
                        "Interactive" = "interactive",
                        "Slurm step" = "slurm_step",
                        "AI candidate" = "ai_candidate",
                        "Compute" = "compute", "Unknown" = "unknown"),
            width = "160px"),
          tags$label(class = "sr-only", `for` = ns("workload_proc_q"), "Search processes"),
          textInput(ns("workload_proc_q"), NULL,
                    placeholder = "Search command…", width = "180px"),
          numericInput(ns("workload_proc_mincpu"), "Min CPU %",
                       value = NA, min = 0, width = "110px")),
        div(id = ns("workload_proc_table"),
            class = "cops-asset-table-wrap"),
        uiOutput(ns("workload_proc_detail")),
        tags$script(shiny::HTML(sprintf(
          paste0("(function(){var el=document.getElementById(%s);",
                 "if(el&&window.CopsPagedTable)CopsPagedTable.create(el,%s);",
                 "})();"),
          jsonlite::toJSON(ns("workload_proc_table"), auto_unbox = TRUE),
          jsonlite::toJSON(cfg, auto_unbox = TRUE)))))
    })

    proc_sel <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$workload_proc_view, {
      proc_sel(cops_registry_str(input$workload_proc_view))
    }, ignoreInit = TRUE)

    output$workload_proc_detail <- shiny::renderUI({
      key <- proc_sel()
      if (is.null(key) || !nzchar(key)) return(NULL)
      parts <- strsplit(key, ":", fixed = TRUE)[[1L]]
      if (length(parts) < 2L) return(NULL)
      node <- parts[1L]; pid <- suppressWarnings(as.integer(parts[2L]))
      if (!is.finite(pid)) return(NULL)
      # Targeted lookup — scanning only the first page reported live
      # processes past the page limit as "no longer in latest sample".
      pg <- tryCatch(cops_workload_processes_page(
        params = list(node = node, pid = pid, limit = 1L),
        reveal_users = can_reveal()),
        error = function(e) NULL)
      row <- NULL
      if (!is.null(pg) && nrow(pg$rows)) {
        m <- pg$rows[pg$rows$pid == pid, , drop = FALSE]
        if (nrow(m)) row <- as.list(m[1L, , drop = FALSE])
      }
      cops_ds_card(title = sprintf("Process %s on %s", pid, node),
        if (is.null(row)) cops_ds_alert("process no longer in latest sample",
                                        "warn")
        else tagList(
          div(class = "cops-muted",
            sprintf("%s (uid %s) — %s %% CPU, %.1f GiB RSS, running %s",
                    row$user, row$uid, row$cpu_pct,
                    row$rss_bytes / 1024^3,
                    cops_workload_humanize(row$elapsed_s))),
          if (identical(row$classification, "ai_candidate"))
            div(class = "cops-muted",
              sprintf("Possible AI workload — review required (confidence: %s)",
                      cops_or_dash(row$confidence, "unknown"))),
          if (nzchar(cops_or_dash(row$finding_state, "")))
            div(class = "cops-muted",
              sprintf("Policy state: %s", row$finding_state))))
    })

    # -- Violations ---------------------------------------------------------------
    output$workload_violations_body <- shiny::renderUI({
      req(input$workload_tabs == "violations")
      cfg <- list(
        kind = "workload_findings", dataKey = "findings",
        endpoint = "api/v1/workloads/findings", limit = 25L,
        pageSizes = c(25L, 50L, 100L),
        sort = "last_seen", direction = "desc",
        params = list(state = "active"),
        detailInput = ns("workload_finding_view"),
        canManage = can_manage(),
        ackInput = ns("workload_finding_ack"),
        suppressInput = ns("workload_finding_suppress"),
        unsuppressInput = ns("workload_finding_unsuppress"),
        canNotify = can_notify(),
        notifyInput = ns("workload_finding_notify"),
        canProfile = session_capability_cached("user:profile:view"),
        profileInput = ns("workload_finding_profile"),
        emptyText = "No findings match this filter.",
        columns = list(
          list(key = "severity", label = "Severity", sort = "severity"),
          list(key = "policy_id", label = "Policy"),
          list(key = "node", label = "Node", sort = "node"),
          list(key = "user", label = "Subject"),
          list(key = "workload_label", label = "Workload"),
          list(key = "measured", label = "Measured"),
          # First Seen carries the duration alongside the timestamp —
          # merged subordinate cell keeps the row inside 9 cells.
          list(key = "first_seen", label = "First Seen",
               sort = "first_seen"),
          list(key = "state", label = "State"),
          list(key = "view", label = "")),
        bindFilters = list(
          list(param = "state", sel = paste0("#", ns("workload_f_state"))),
          list(param = "severity",
               sel = paste0("#", ns("workload_f_severity"))),
          list(param = "node", sel = paste0("#", ns("workload_f_node"))),
          list(param = "policy_id",
               sel = paste0("#", ns("workload_f_policy"))),
          list(param = "q", sel = paste0("#", ns("workload_f_q")),
               debounce = 280L)))
      pol <- tryCatch(cops_svc_workload_policies(who()),
                      error = function(e) NULL)
      pol_ids <- if (isTRUE(pol$ok))
        vapply(pol$data$policies$policies %||% list(),
               function(p) cops_or_dash(p$id, ""), character(1))
      else character(0)
      tagList(
        if (exists("cops_user_dir_ui", mode = "function"))
          cops_user_dir_ui(ns("userdir")) else NULL,
        div(class = "cops-workload-toolbar",
          selectInput(ns("workload_f_state"), "State",
            choices = c("Active (firing + recovering)" = "active",
                        "Acknowledged" = "acknowledged",
                        "Suppressed" = "suppressed",
                        "Resolved" = "resolved",
                        "All" = "all"), width = "200px"),
          selectInput(ns("workload_f_severity"), "Severity",
            choices = c("All" = "", "INFO", "WARNING", "HIGH",
                        "CRITICAL"), width = "120px"),
          selectInput(ns("workload_f_node"), "Node",
                      choices = node_choices(), width = "200px"),
          selectInput(ns("workload_f_policy"), "Policy",
                      choices = c("All" = "",
                                  stats::setNames(pol_ids, pol_ids)),
                      width = "180px"),
          tags$label(class = "sr-only", `for` = ns("workload_f_q"), "Search findings"),
          textInput(ns("workload_f_q"), NULL,
                    placeholder = "Search…", width = "160px")),
        div(id = ns("workload_findings_table"),
            class = "cops-asset-table-wrap"),
        uiOutput(ns("workload_finding_detail")),
        tags$script(shiny::HTML(sprintf(
          paste0("(function(){var el=document.getElementById(%s);",
                 "if(el&&window.CopsPagedTable)CopsPagedTable.create(el,%s);",
                 "})();"),
          jsonlite::toJSON(ns("workload_findings_table"), auto_unbox = TRUE),
          jsonlite::toJSON(cfg, auto_unbox = TRUE)))))
    })

    finding_sel <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$workload_finding_view, {
      finding_sel(cops_registry_str(input$workload_finding_view))
    }, ignoreInit = TRUE)

    output$workload_finding_detail <- shiny::renderUI({
      fid <- finding_sel()
      if (is.null(fid) || !nzchar(fid)) return(NULL)
      res <- tryCatch(cops_svc_workload_finding(who(), fid),
                      error = function(e) NULL)
      if (!isTRUE(res$ok) || is.null(res$data$finding)) return(NULL)
      f <- res$data$finding
      # Notification history: event row + outbox rows by event_id.
      hist <- tryCatch({
        con <- cops_notify_db()
        on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
        ev <- if (nzchar(cops_or_dash(f$event_id, "")))
          DBI::dbGetQuery(con,
            "SELECT * FROM events WHERE event_id = ?",
            params = list(f$event_id)) else data.frame()
        ob <- if (nrow(ev))
          DBI::dbGetQuery(con,
            "SELECT message_id, template, status, attempt_count, error_summary FROM outbox WHERE event_id = ?",
            params = list(f$event_id)) else data.frame()
        list(events = ev, outbox = ob)
      }, error = function(e) list(events = data.frame(),
                                  outbox = data.frame()))
      ev_pretty <- tryCatch(
        jsonlite::toJSON(jsonlite::fromJSON(
          cops_or_dash(f$evidence_json, "{}")), pretty = TRUE,
          auto_unbox = TRUE),
        error = function(e) cops_or_dash(f$evidence_json, ""))
      cops_ds_card(title = sprintf("Finding %s", fid),
        div(class = "cops-muted",
          sprintf("Severity %s · %s · node %s · state %s",
                  cops_display_label(tolower(cops_or_dash(f$severity, ""))),
                  cops_display_label(cops_or_dash(f$policy_id, "")),
                  cops_or_dash(f$node, "—"),
                  cops_display_label(tolower(cops_or_dash(f$state, ""))))),
        tags$pre(class = "cops-workload-evidence", as.character(ev_pretty)),
        if (nrow(hist$events)) tagList(
          h5("Notification history"),
          tags$ul(lapply(seq_len(nrow(hist$events)), function(i) {
            e <- hist$events[i, ]
            tags$li(sprintf("%s — %s (%s)",
                            cops_or_dash(e$event_type, "event"),
                            cops_or_dash(e$status, "?"),
                            cops_or_dash(e$last_seen, "")))
          })),
          if (nrow(hist$outbox)) tagList(
            h5("Outbox"),
            tags$ul(lapply(seq_len(nrow(hist$outbox)), function(i) {
              o <- hist$outbox[i, ]
              tags$li(sprintf("%s: %s%s",
                              cops_or_dash(o$template, "mail"),
                              cops_or_dash(o$status, "?"),
                              if (nzchar(cops_or_dash(o$error_summary, "")))
                                paste0(" — ", o$error_summary) else ""))
            })))))
    })

    # --- finding actions: staged confirm -------------------------------
    staged <- shiny::reactiveVal(NULL)

    shiny::observeEvent(input$workload_finding_ack, {
      fid <- cops_registry_str(input$workload_finding_ack)
      req(nzchar(fid))
      if (!svc_guard("workload:finding:ack")) return()
      nonce <- cops_confirm_new_nonce()
      staged(list(kind = "ack", id = fid, nonce = nonce))
      cops_browser_confirm(session,
        title = "Acknowledge finding",
        message = sprintf("Acknowledge finding %s? It stays acknowledged while the candidate persists.", fid),
        confirm_label = "Acknowledge", severity = "info",
        confirm_id = session$ns("workload_confirm"),
        cancel_id = session$ns("workload_confirm_cancel"),
        capture = "workload_ack_note",
        request_id = nonce,
        body = tagList(
          div(class = "cops-ds-form-row",
            textInput("workload_ack_note", "Note (optional)",
              placeholder = "Context for other operators\u2026",
              width = "100%"))))
    }, ignoreInit = TRUE)

    shiny::observeEvent(input$workload_finding_suppress, {
      fid <- cops_registry_str(input$workload_finding_suppress)
      req(nzchar(fid))
      if (!svc_guard("workload:finding:suppress")) return()
      nonce <- cops_confirm_new_nonce()
      staged(list(kind = "suppress", id = fid, nonce = nonce))
      cops_browser_confirm(session,
        title = "Suppress finding",
        message = sprintf(
          "Suppress notifications for finding %s? The finding keeps recording; notifications resume when the duration expires.",
          fid),
        confirm_label = "Suppress", severity = "warning",
        confirm_id = session$ns("workload_confirm"),
        cancel_id = session$ns("workload_confirm_cancel"),
        request_id = nonce,
        capture = "workload_suppress_for",
        body = tagList(
          div(class = "cops-ds-form-row",
            selectInput("workload_suppress_for", "Suppress notifications for",
              choices = cops_workload_suppress_choices(),
              selectize = FALSE, width = "220px")),
          div(class = "cops-muted",
            "The suppression expiry is set from now; re-open Suppress to extend or Unsuppress to restore notifications.")))
    }, ignoreInit = TRUE)

    shiny::observeEvent(input$workload_finding_unsuppress, {
      fid <- cops_registry_str(input$workload_finding_unsuppress)
      req(nzchar(fid))
      if (!svc_guard("workload:finding:suppress")) return()
      nonce <- cops_confirm_new_nonce()
      staged(list(kind = "unsuppress", id = fid, nonce = nonce))
      cops_browser_confirm(session,
        title = "Unsuppress finding",
        message = sprintf("Re-enable notifications for finding %s?", fid),
        confirm_label = "Unsuppress", severity = "warning",
        confirm_id = session$ns("workload_confirm"),
        cancel_id = session$ns("workload_confirm_cancel"),
        request_id = nonce)
    }, ignoreInit = TRUE)

    # Click an attributed user: resolve the canonical profile (agent-only
    # identity path) and open it in the User Directory tab.
    shiny::observeEvent(input$workload_finding_profile, {
      raw <- cops_registry_str(input$workload_finding_profile)
      req(nzchar(raw))
      parts <- strsplit(raw, "|", fixed = TRUE)[[1L]]
      uname <- parts[1L]; node <- if (length(parts) > 1L) parts[2L] else ""
      if (!svc_guard("user:profile:view")) return()
      res <- tryCatch(cops_svc_users_focus(who(), uname, node = node),
                      error = function(e)
                        cops_error("failed", conditionMessage(e)))
      if (!isTRUE(res$ok)) {
        shiny::showNotification(
          paste("Cannot open profile:",
                cops_or_dash(res$error$message %||% res$error, "unknown error")),
          type = "error", duration = 8)
        return()
      }
      userdir_open(res$data$canonical_user_id)
    }, ignoreInit = TRUE)

    # Notify user: confirm recipient + message preview + channel first, then
    # register (or reuse) a pending incident for the finding and jump to the
    # user's profile where review/confirm + Send Warning Email live.
    # Incident review and credit safeguards stay in the service layer — this
    # action never sends mail or deducts credit by itself.
    shiny::observeEvent(input$workload_finding_notify, {
      fid <- cops_registry_str(input$workload_finding_notify)
      req(nzchar(fid))
      if (!can_notify()) {
        shiny::showNotification(
          "You do not have permission to review incidents or send warnings.",
          type = "warning")
        return()
      }
      finding <- tryCatch({
        con <- cops_workload_db()
        on.exit(DBI::dbDisconnect(con), add = TRUE)
        row <- DBI::dbGetQuery(con,
          "SELECT user, node, policy_type, severity, state FROM workload_findings WHERE finding_id = ?",
          list(fid))
        if (nrow(row)) as.list(row[1, , drop = FALSE]) else NULL
      }, error = function(e) NULL)
      nonce <- cops_confirm_new_nonce()
      staged(list(kind = "notify", id = fid, nonce = nonce))
      cops_browser_confirm(session,
        title = "Notify user",
        message = sprintf(
          "Register an accountability incident for %s and open their profile for review? No warning e-mail is sent and no credit is deducted until you confirm it there.",
          cops_or_dash(finding$user, "the attributed user")),
        confirm_label = "Review incident",
        severity = "warning",
        confirm_id = session$ns("workload_confirm"),
        cancel_id = session$ns("workload_confirm_cancel"),
        request_id = nonce,
        details = list(
          Recipient = cops_or_dash(finding$user, "—"),
          Node = cops_or_dash(finding$node, "—"),
          Finding = sprintf("%s (%s)",
                            cops_or_dash(finding$policy_type, fid),
                            cops_or_dash(finding$severity, "—")),
          Channel = "Warning e-mail via incident review — not sent yet"))
    }, ignoreInit = TRUE)

    workload_notify_run <- function(fid) {
      res <- tryCatch(cops_svc_incidents_from_finding(who(), fid),
                      error = function(e)
                        cops_error("failed", conditionMessage(e)))
      if (!isTRUE(res$ok)) {
        err <- res$error
        msg <- if (is.list(err))
          paste(cops_or_dash(err$status, "error"),
                cops_or_dash(err$message, ""), sep = ": ")
        else cops_or_dash(err, "unknown error")
        shiny::showNotification(
          paste("Cannot notify for this finding:", msg),
          type = "error", duration = 10)
        return()
      }
      inc <- res$data$incident
      cuid <- cops_or_dash(inc$canonical_user_id, "")
      if (!nzchar(cuid)) {
        shiny::showNotification(
          "Incident registered but no canonical user id was returned.",
          type = "warning")
        return()
      }
      userdir_open(cuid)
      shiny::showNotification(
        sprintf("Incident %s registered — profile card opened; review and send from there.",
                cops_or_dash(inc$incident_id, "?")),
        type = "message", duration = 6)
    }

    shiny::observeEvent(input$workload_confirm, {
      st <- staged()
      if (is.null(st) ||
          !cops_confirm_ok(input$workload_confirm, st$nonce)) return()
      cops_confirm_dismiss(session)
      staged(NULL)
      confirm_vals <- cops_confirm_payload(input$workload_confirm)$values
      res <- switch(st$kind,
        ack = tryCatch(cops_svc_workload_finding_ack(
          st$id, cops_or_dash(confirm_vals$workload_ack_note, ""), who()),
          error = function(e) NULL),
        suppress = tryCatch({
          secs <- suppressWarnings(as.numeric(
            confirm_vals$workload_suppress_for %||% 3600))
          if (!is.finite(secs) || secs < 60) secs <- 3600
          until <- format(Sys.time() + secs, "%Y-%m-%dT%H:%M:%SZ",
                          tz = "UTC")
          cops_svc_workload_finding_suppress(st$id, until, who())
        }, error = function(e) NULL),
        unsuppress = tryCatch(cops_svc_workload_finding_unsuppress(
          st$id, who()), error = function(e) NULL),
        notify = { workload_notify_run(st$id); NULL })
      ok <- isTRUE(res$ok) || identical(st$kind, "notify")
      showNotification(
        if (ok && identical(st$kind, "notify")) "Incident review opened"
        else if (ok) sprintf("Finding %s: %s", st$id, st$kind)
        else sprintf("%s failed: %s", st$kind,
                     res$error$message %||% "error"),
        type = if (ok) "message" else "error", session = session)
      if (ok)
        cops_paged_refresh(session, c(session$ns("workload_findings_table")))
    }, ignoreInit = TRUE)

    shiny::observeEvent(input$workload_confirm_cancel, {
      cops_confirm_dismiss(session); staged(NULL)
    }, ignoreInit = TRUE)

    # -- Policies ------------------------------------------------------------------
    output$workload_policies_body <- shiny::renderUI({
      req(input$workload_tabs == "policies")
      res <- tryCatch(cops_svc_workload_policies(who()),
                      error = function(e) NULL)
      if (!isTRUE(res$ok))
        return(cops_ds_alert(
          res$error$message %||% "policy config unavailable", "warn"))
      cfg <- res$data$policies
      manage <- can_manage()
      scope <- cfg$scope %||% list()
      ex <- cfg$exemptions %||% list()
      fleet <- tryCatch({
        fl <- if (exists("cops_workload_fleet", mode = "function"))
          cops_workload_fleet() else cops_agent_fleet()
        col <- intersect(c("inventory_name", "hostname", "canonical_hostname",
                           "os_hostname"), names(fl))[1L]
        if (length(col)) sort(unique(as.character(fl[[col]])))
        else character(0)
      }, error = function(e) character(0))
      fleet <- fleet[nzchar(fleet)]
      prof_keys <- names(COPS_PROFILES)
      prof_labels <- stats::setNames(prof_keys,
        vapply(prof_keys, function(k)
          cops_or_dash(COPS_PROFILES[[k]]$label, k), character(1)))

      sev_kind <- function(sev) switch(toupper(cops_or_dash(sev, "WARNING")),
        CRITICAL = "bad", HIGH = "bad", WARNING = "warn", "info")

      policy_row <- function(p) {
        pid <- cops_or_dash(p$id, "policy")
        pre <- paste0("pol_", gsub("[^A-Za-z0-9_]", "_", pid), "_")
        unit <- cops_workload_threshold_unit(p$type)
        condition <- if (identical(p$type, "ai_workload"))
          sprintf("confidence %s+", cops_or_dash(p$min_confidence, "medium"))
        else sprintf("\u2265 %s %s", p$threshold %||% 0, unit)
        timing <- sprintf("trigger %s \u00b7 recover %s \u00b7 cooldown %s",
          cops_workload_humanize(p$trigger_persistence_s %||% 0),
          cops_workload_humanize(p$recovery_persistence_s %||% 0),
          cops_workload_humanize(p$cooldown_s %||% 0))
        readonly_detail <- sprintf(
          "Enabled: %s · Threshold: %s %s · Trigger after: %ss · Recovery after: %ss · Cooldown: %ss · Dry-run mode: %s · Recipients: %s",
          if (isTRUE(p$enabled)) "Yes" else "No",
          p$threshold %||% 0, unit,
          p$trigger_persistence_s %||% 0,
          p$recovery_persistence_s %||% 0,
          p$cooldown_s %||% 0,
          if (isTRUE(p$dry_run)) "On" else "Off",
          cops_display_label(cops_or_dash(p$recipient_group, "")))
        div(class = "cops-rule",
          div(class = "cops-rule-cell cops-rule-name",
            strong(cops_display_label(pid)),
            span(class = "cops-rule-id", sprintf("%s \u00b7 %s", pid,
              cops_or_dash(p$type, "\u2014")))),
          div(class = "cops-rule-cell cops-rule-cond", condition),
          div(class = "cops-rule-cell cops-rule-dur", timing),
          div(class = "cops-rule-cell cops-rule-sev",
            cops_ds_pill(cops_display_label(tolower(cops_or_dash(p$severity, "warning"))),
                         sev_kind(p$severity))),
          div(class = "cops-rule-cell cops-rule-enabled",
            if (manage)
              checkboxInput(ns(paste0(pre, "enabled")), NULL,
                            value = isTRUE(p$enabled))
            else cops_ds_pill(if (isTRUE(p$enabled)) "Enabled" else "Disabled",
                              if (isTRUE(p$enabled)) "good" else "muted")),
          tags$details(
            class = paste("cops-rule-details",
                          if (manage) "cops-exclusive" else ""),
            tags$summary(class = "cops-rule-edit", "Edit"),
            div(class = "cops-rule-editor",
              if (manage) tagList(
                tags$fieldset(class = "cops-rule-fieldset",
                  tags$legend("Detection"),
                  div(class = "cops-ds-form-row",
                    span(class = "cops-muted",
                      sprintf("Metric: %s", cops_or_dash(p$type, "\u2014"))),
                    numericInput(ns(paste0(pre, "threshold")),
                      sprintf("Threshold (%s)", unit),
                      value = as.numeric(p$threshold %||% 0),
                      width = "160px"))),
                tags$fieldset(class = "cops-rule-fieldset",
                  tags$legend("Timing and recovery"),
                  div(class = "cops-ds-form-row",
                    selectInput(ns(paste0(pre, "min_duration")),
                      "Min duration",
                      choices = cops_workload_duration_choices(),
                      selected = as.character(p$min_duration_s %||% 0),
                      width = "160px"),
                    selectInput(ns(paste0(pre, "trigger")), "Trigger after",
                      choices = cops_workload_duration_choices(),
                      selected = as.character(p$trigger_persistence_s %||% 0),
                      width = "160px"),
                    selectInput(ns(paste0(pre, "recovery")), "Recovery after",
                      choices = cops_workload_duration_choices(),
                      selected = as.character(p$recovery_persistence_s %||% 0),
                      width = "160px"),
                    selectInput(ns(paste0(pre, "cooldown")), "Cooldown",
                      choices = cops_workload_duration_choices(),
                      selected = as.character(p$cooldown_s %||% 0),
                      width = "160px"))),
                tags$fieldset(class = "cops-rule-fieldset",
                  tags$legend("Response"),
                  div(class = "cops-ds-form-row",
                    selectInput(ns(paste0(pre, "severity")), "Severity",
                      choices = c("Info" = "INFO", "Warning" = "WARNING",
                                  "High" = "HIGH", "Critical" = "CRITICAL"),
                      selected = cops_or_dash(p$severity, "WARNING"),
                      width = "140px"),
                    selectInput(ns(paste0(pre, "recipients")), "Recipients",
                      choices = cops_rule_recipient_choices(),
                      selected = cops_or_dash(p$recipient_group, "administrators"),
                      width = "200px"),
                    checkboxInput(ns(paste0(pre, "dry_run")),
                      "Dry-run mode (no mail)", value = isTRUE(p$dry_run)),
                    if (identical(p$type, "ai_workload"))
                      selectInput(ns(paste0(pre, "min_confidence")),
                        "Min confidence",
                        choices = c("Low" = "low", "Medium" = "medium",
                                    "High" = "high"),
                        selected = cops_or_dash(p$min_confidence, "medium"),
                        width = "140px"))))
              else div(class = "cops-muted", readonly_detail))))
      }

      ex_users <- vapply(ex$users %||% list(),
                         function(u) cops_or_dash(u$user, ""), character(1))
      policies <- cfg$policies %||% list()
      n_dry <- sum(vapply(policies, function(p) isTRUE(p$dry_run), logical(1)))
      ex_exp <- vapply(ex$users %||% list(),
                       function(u) cops_or_dash(u$expires, ""), character(1))
      ex_note <- vapply(ex$users %||% list(),
                        function(u) cops_or_dash(u$note, ""), character(1))
      now_s <- format(Sys.time(), "%Y-%m-%d", tz = "UTC")
      scope_txt <- paste(c(
        if (length(scope$protected_profiles))
          sprintf("profiles: %s",
                  paste(scope$protected_profiles, collapse = ", ")),
        if (length(scope$protected_nodes))
          sprintf("nodes: %s", paste(scope$protected_nodes, collapse = ", ")),
        if (length(scope$excluded_nodes))
          sprintf("excluded: %s",
                  paste(scope$excluded_nodes, collapse = ", "))),
        collapse = " \u00b7 ")
      if (!nzchar(scope_txt)) scope_txt <- "all profiles"

      tagList(
        if (!manage)
          cops_ds_alert("Read-only — workload:policy:manage required to edit.",
                        "info"),
        if (!isTRUE(res$data$valid) && length(res$data$errors))
          cops_ds_alert(paste(res$data$errors, collapse = "; "), "warn"),
        cops_summary_strip(
          cops_ds_kpi("Policy mode", "Detection only",
            sprintf("%d rule%s live-notify, %d dry-run",
                    length(policies) - n_dry, if (length(policies) - n_dry == 1) "" else "s",
                    n_dry),
            "info"),
          cops_ds_kpi("Detection rules", length(policies),
            sprintf("%d enabled",
                    sum(vapply(policies, function(p) isTRUE(p$enabled), logical(1)))),
            "neutral"),
          cops_ds_kpi("Protected scope", length(scope$protected_nodes %||% list()) +
            length(scope$protected_profiles %||% list()) +
            length(scope$excluded_nodes %||% list()), scope_txt, "neutral"),
          cops_ds_kpi("Exemptions", length(ex_users),
            sprintf("%d allowed commands", length(ex$commands %||% list())),
            "neutral")),
        cops_disclosure("Protected scope",
          div(class = "cops-muted", scope_txt),
          if (manage) tagList(
            selectInput(ns("workload_scope_profiles"), "Protected profiles",
              choices = prof_labels,
              selected = intersect(scope$protected_profiles %||% character(0),
                                   prof_keys),
              multiple = TRUE),
            selectInput(ns("workload_scope_nodes"), "Protected nodes",
              choices = stats::setNames(fleet, fleet),
              selected = scope$protected_nodes %||% character(0),
              multiple = TRUE),
            selectInput(ns("workload_scope_excluded"), "Excluded nodes",
              choices = stats::setNames(fleet, fleet),
              selected = scope$excluded_nodes %||% character(0),
              multiple = TRUE))
          else div(class = "cops-muted",
            sprintf("profiles %s · nodes %s · excluded %s",
              paste(scope$protected_profiles %||% "—", collapse = ", "),
              paste(scope$protected_nodes %||% "—", collapse = ", "),
              paste(scope$excluded_nodes %||% "—", collapse = ", ")))),
        div(class = "cops-rules-section",
          div(class = "cops-rules-toolbar",
            tags$h4("Detection rules"),
            tags$label(class = "sr-only", `for` = ns("workload_rule_q"),
                       "Search rules"),
            tags$input(id = ns("workload_rule_q"), type = "search",
                       class = "form-control cops-rule-search",
                       placeholder = "Search rules\u2026",
                       `data-cops-filter` = ".cops-rules > .cops-rule")),
          div(class = "cops-rules", `data-cops-exclusive-group` = "1",
            div(class = "cops-rules-head",
              span("Rule"), span("Condition"), span("Timing"),
              span("Severity"), span("Enabled"), span("")),
            if (length(policies)) lapply(policies, policy_row)
            else div(class = "cops-muted", "No detection rules configured."))),
        cops_disclosure("Exemptions",
          div(class = "cops-muted",
            sprintf("%d user%s · %d allowed commands", length(ex_users),
                    if (length(ex_users) == 1) "" else "s",
                    length(ex$commands %||% list()))),
          if (length(ex_users)) tags$table(class = "cops-ex-table",
            tags$thead(tags$tr(
              tags$th("User"), tags$th("Reason"), tags$th("Expiry"),
              tags$th("Status"))),
            tags$tbody(lapply(seq_along(ex_users), function(i) {
              expired <- nzchar(ex_exp[[i]]) && ex_exp[[i]] < now_s
              tags$tr(
                tags$td(class = "cops-mono", ex_users[[i]]),
                tags$td(if (nzchar(ex_note[[i]])) ex_note[[i]] else "\u2014"),
                tags$td(if (nzchar(ex_exp[[i]])) ex_exp[[i]] else "No expiry"),
                tags$td(cops_ds_pill(
                  if (!nzchar(ex_exp[[i]])) "Active"
                  else if (expired) "Expired" else "Active",
                  if (expired) "muted" else "good")))
            })))
          else div(class = "cops-muted", "No user exemptions."),
          if (manage) div(class = "cops-ex-editor",
            selectizeInput(ns("workload_ex_users"), "Exempt users",
              choices = ex_users, selected = ex_users, multiple = TRUE,
              options = list(create = TRUE)),
            dateInput(ns("workload_ex_expires"), "Exemption expiry",
                      value = NULL),
            selectizeInput(ns("workload_ex_commands"), "Command allowlist",
              choices = ex$commands %||% character(0),
              selected = ex$commands %||% character(0), multiple = TRUE,
              options = list(create = TRUE)))
          else div(class = "cops-muted",
            sprintf("allowed commands: %s",
              paste(head(ex$commands %||% character(0), 12),
                    collapse = ", ")))),
        cops_disclosure("AI signatures",
          div(class = "cops-muted",
            sprintf("%d signatures", length(cfg$ai_signatures %||% list()))),
          if (manage)
            div(class = "cops-workload-ai-table",
              lapply(seq_along(cfg$ai_signatures %||% list()), function(i) {
                sig <- cfg$ai_signatures[[i]]
                div(class = "cops-ds-form-row",
                  span(class = "cops-workload-ai-comm",
                       cops_or_dash(sig$comm, "")),
                  selectInput(ns(sprintf("workload_ai_conf_%d", i)), NULL,
                    choices = c("low", "medium", "high"),
                    selected = cops_or_dash(sig$confidence, "low"),
                    width = "120px"),
                  span(class = "cops-muted", cops_or_dash(sig$label, "")))
              }))
          else div(class = "cops-muted",
            sprintf("%d signatures configured",
                    length(cfg$ai_signatures %||% list())))),
        if (manage) div(class = "cops-ds-form-row",
          cops_action_button(ns("workload_policies_save"), "Save policies",
                             class = "btn btn-primary"),
          cops_action_button(ns("workload_policies_test"),
                             "Test against latest sample",
                             class = "btn btn-default")),
        uiOutput(ns("workload_policy_test_out")))
    })

    # Assemble the edited config from the policy form inputs.
    collect_policy_cfg <- function(cfg) {
      out <- cfg
      out$scope$protected_profiles <-
        as.character(input$workload_scope_profiles %||% character(0))
      out$scope$protected_nodes <-
        as.character(input$workload_scope_nodes %||% character(0))
      out$scope$excluded_nodes <-
        as.character(input$workload_scope_excluded %||% character(0))
      out$exemptions$commands <-
        as.character(input$workload_ex_commands %||% character(0))
      ex_users <- as.character(input$workload_ex_users %||% character(0))
      exp <- input$workload_ex_expires
      out$exemptions$users <- lapply(ex_users, function(u)
        list(user = u, note = "", expires =
          if (length(exp) && !is.na(exp)) format(exp) else NULL))
      sigs <- cfg$ai_signatures %||% list()
      for (i in seq_along(sigs)) {
        v <- input[[sprintf("workload_ai_conf_%d", i)]]
        if (!is.null(v)) sigs[[i]]$confidence <- as.character(v)
      }
      out$ai_signatures <- sigs
      out$policies <- lapply(cfg$policies %||% list(), function(p) {
        pre <- paste0("pol_", gsub("[^A-Za-z0-9_]", "_",
                                   cops_or_dash(p$id, "policy")), "_")
        gv <- function(key, dflt) {
          v <- input[[paste0(pre, key)]]
          if (is.null(v)) dflt else v
        }
        p$enabled <- isTRUE(gv("enabled", p$enabled))
        p$severity <- as.character(gv("severity", p$severity))
        p$threshold <- suppressWarnings(
          as.numeric(gv("threshold", p$threshold %||% 0)))
        p$min_duration_s <- suppressWarnings(
          as.numeric(gv("min_duration", p$min_duration_s %||% 0)))
        p$trigger_persistence_s <- suppressWarnings(
          as.numeric(gv("trigger", p$trigger_persistence_s %||% 0)))
        p$recovery_persistence_s <- suppressWarnings(
          as.numeric(gv("recovery", p$recovery_persistence_s %||% 0)))
        p$cooldown_s <- suppressWarnings(
          as.numeric(gv("cooldown", p$cooldown_s %||% 0)))
        p$dry_run <- isTRUE(gv("dry_run", p$dry_run))
        p$recipient_group <- as.character(
          gv("recipients", p$recipient_group))
        if (identical(p$type, "ai_workload"))
          p$min_confidence <- as.character(
            gv("min_confidence", p$min_confidence %||% "medium"))
        p
      })
      out
    }

    policy_test <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$workload_policies_save, {
      if (!svc_guard("workload:policy:manage")) return()
      res0 <- cops_svc_workload_policies(who())
      if (!isTRUE(res0$ok)) return()
      cfg <- collect_policy_cfg(res0$data$policies)
      res <- tryCatch(cops_svc_workload_policies_save(cfg, who()),
                      error = function(e)
                        cops_error("invalid_request", conditionMessage(e)))
      if (isTRUE(res$ok)) {
        showNotification("Workload policies saved.", type = "message",
                         session = session)
      } else {
        showNotification(res$error$message %||% "save failed",
                         type = "error", duration = 12, session = session)
      }
    }, ignoreInit = TRUE)

    shiny::observeEvent(input$workload_policies_test, {
      res0 <- cops_svc_workload_policies(who())
      if (!isTRUE(res0$ok)) return()
      cfg <- collect_policy_cfg(res0$data$policies)
      # Dry-run every in-scope ok sample — the old code read
      # input$workload_node, which only exists while the Overview tab is
      # mounted, so the test silently ran against an arbitrary node.
      nodes <- nodes_for()
      ok_nodes <- if (is.data.frame(nodes))
        nodes[!is.na(nodes$ok) & nodes$ok == 1L, , drop = FALSE]
      else data.frame()
      policy_test(tryCatch({
        if (!nrow(ok_nodes))
          list(ok = FALSE, msg = "no ok samples in protected scope")
        else {
          hits_all <- list()
          con <- cops_workload_db()
          on.exit(tryCatch(DBI::dbDisconnect(con),
                           error = function(e) NULL), add = TRUE)
          for (i in seq_len(nrow(ok_nodes))) {
            nd <- as.list(ok_nodes[i, , drop = FALSE])
            payload <- cops_workload_sample_payload(nd$sample_id,
                                                    con = con)
            payload$exemptions_uid_below <-
              cfg$exemptions$system_uid_below %||% 1000L
            gpu <- tryCatch(jsonlite::fromJSON(
              cops_or_dash(nd$gpu_json, "null")), error = function(e) NULL)
            for (p in cfg$policies %||% list()) {
              if (!isTRUE(p$enabled)) next
              d <- cops_workload_candidates(p, payload, node_gpu = gpu)
              if (nrow(d)) {
                d$policy_id <- p$id
                d$node <- nd$node
                hits_all[[length(hits_all) + 1L]] <- d
              }
            }
          }
          findings <- if (length(hits_all))
            do.call(rbind, hits_all) else data.frame()
          list(ok = TRUE, msg = sprintf(
            "%d would-be finding(s) across %d node(s)",
            nrow(findings), nrow(ok_nodes)),
            rows = findings)
        }
      }, error = function(e) list(ok = FALSE, msg = conditionMessage(e))))
    }, ignoreInit = TRUE)

    output$workload_policy_test_out <- shiny::renderUI({
      r <- policy_test()
      if (is.null(r)) return(NULL)
      if (!isTRUE(r$ok)) return(cops_ds_alert(r$msg, "warn"))
      cops_ds_alert(paste0(r$msg,
        if (nrow(r$rows %||% data.frame()))
          paste0(": ", paste(utils::head(
            if ("node" %in% names(r$rows))
              paste(r$rows$user, r$rows$node, sep = "@")
            else r$rows$user, 8), collapse = ", "))
        else ""), "info")
    })

    # --- User accountability surfaces ---------------------------------------
    if (exists("cops_user_dir_server", mode = "function")) {
      cops_user_dir_server("userdir", authenticated, session_user,
                           session_token, session_capability_cached,
                           focus = userdir_focus)
    }
    if (exists("cops_user_warn_server", mode = "function")) {
      cops_user_warn_server("warncenter", authenticated, session_user,
                            session_token, session_capability_cached)
    }
  })
}
