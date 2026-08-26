# =============================================================================
# COPS — Cluster Operations Platform & Services — Shiny frontend (v1.0.0)
# =============================================================================
#
# Production operations dashboard with server-side authorization.
# Racks, Slurm state, CPU/memory, GPU, inventory, node drawer, jobs,
# drain/resume, power control, SEL management, and cluster configuration.
#
# Architecture: this process enforces authentication and authorization
# (R/auth.R) on every mutation handler. Infrastructure commands are executed
# through typed action functions in R/api_client.R using argv vectors.
# User input is validated before use. All state-changing operations are
# audit-logged. Console sessions are isolated per Shiny session.

library(shiny)
library(jsonlite)
library(ipaddress)

options(error = function() {
  cat("\n--- SHINY ERROR ---\n")
  cat(geterrmessage(), "\n")
  try(traceback())
  cat("\n")
})

# Load site topology first so every supporting R/ file can use ksl_site().
source("R/site.R")

source("R/api_client.R")
source("R/auth.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_master_key.R")
source("R/auth_totp.R")
source("R/auth_totp_db.R")
source("R/auth_sessions.R")
source("R/auth_audit.R")
source("R/utils.R")
source("R/auth_access.R")
source("R/auth_permissions.R")
source("R/mail_discovery.R")
source("R/auth_email.R")
source("R/auth_enrollment.R")
source("R/auth_rate_limit.R")
source("R/auth_mode.R")
source("R/auth_core.R")
source("R/auth_ui.R")
source("R/cache.R")
source("R/color_scheme.R")
source("R/ui_components.R")
source("R/rack_config.R")
source("R/rack_ui.R")
source("R/rack_pdf.R")
source("R/inventory.R")
source("R/node_ui.R")
source("R/topology.R")
source("R/topology_detail.R")
source("R/ssh.R")
source("R/collect.R")
source("R/zz_console.R")
source("R/telemetry.R")
source("R/network.R")
source("R/network_ui.R")
source("R/docs_ui.R")
source("R/sel_library.R")

# Polling cadence: Slurm data refreshes every 15s (near-live), IPMI every 180s.
# The Shiny UI polls the cache file every 2s for instant updates.
POLL_MS <- as.numeric(Sys.getenv("KSL_POLL_MS", "2000"))

# Version — single source of truth from the VERSION file.
COPS_VERSION <- tryCatch({
  v <- trimws(readLines("VERSION", n = 1, warn = FALSE))
  if (nzchar(v)) v else "1.0.0"
}, error = function(e) "1.0.0")

source("R/recommendations.R")
source("R/report.R")
source("R/report_ui.R")
source("R/notification_config.R")
source("R/notification_store.R")
source("R/notification_events.R")
source("R/notification_rules.R")
source("R/notification_templates.R")
source("R/notification_delivery.R")
source("R/notification_engine.R")
source("R/notification_digest.R")
source("R/notification_ui.R")
source("R/notification_cron.R")
source("R/metric_registry.R")
source("R/rule_engine.R")
source("R/rule_ui.R")
source("R/rule_server.R")

# --- UI ---------------------------------------------------------------------

ui <- fluidPage(
  title = "COPS — Cluster Operations Platform & Services",
  tags$head(
    tags$link(rel = "icon", type = "image/svg+xml", href = "brand/favicon/favicon.svg"),
    tags$link(rel = "icon", type = "image/x-icon", href = "favicon.ico"),
    tags$link(rel = "apple-touch-icon", href = "brand/favicon/apple-touch-icon.png"),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("design-system.css?v=", format(Sys.time(), "%s"))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("styles.css?v=", format(Sys.time(), "%s"))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("topology.css?v=", as.integer(file.info("www/topology.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("brand/cops-brand.css?v=", as.integer(file.info("www/brand/cops-brand.css")$mtime))),
    tags$meta(name = "viewport", content = "width=device-width, initial-scale=1"),
    tags$script(HTML("
      // Native color input binding so palette edits are reported to Shiny.
      var kslColorInputBinding = $.extend(new Shiny.InputBinding(), {
        find: function(scope) { return $(scope).find('input.ksl-native-color[type=\"color\"]'); },
        getValue: function(el) { return $(el).val(); },
        setValue: function(el, value) { $(el).val(value); },
        subscribe: function(el, callback) {
          $(el).on('input.kslColor change.kslColor', function() { callback(false); });
        },
        unsubscribe: function(el) { $(el).off('.kslColor'); },
        receiveMessage: function(el, data) {
          if (data && data.hasOwnProperty('value')) { $(el).val(data.value); }
          $(el).trigger('change');
        }
      });
      Shiny.inputBindings.register(kslColorInputBinding, 'ksl.color');
    ")),
    tags$script(src = paste0("sol_terminal.js?v=", as.integer(file.info("www/sol_terminal.js")$mtime)))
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
      div(class = "ksl-appbar-title",
        tags$img(src = "brand/logos/svg/cops-mark-light.svg", class = "ksl-appbar-logo", alt = "COPS"),
        span("COPS")
      ),
      div(class = "ksl-appbar-meta",
        uiOutput("cache_badge", inline = TRUE),
        ksl_report_button(),
        actionButton("refresh", "Refresh (Slurm)", class = "btn btn-sm"),
        actionButton("refresh_full", "Full Refresh", class = "btn btn-sm"),
        actionButton("logout_btn", "Logout", class = "btn btn-sm")
      )
    ),

    uiOutput("global_alerts"),
    uiOutput("loading_overlay"),

    tabsetPanel(id = "main_nav", type = "tabs",

    # Racks is the default operational view (rule 52).
    tabPanel("Racks",
      uiOutput("global_cluster_indicator"),
      div(class = "ksl-ds-toolbar",
        div(class = "ksl-ds-toolbar-group",
          actionButton("rack_prev", label = NULL, icon = icon("chevron-left"),
                       class = "ksl-ds-btn ksl-ds-btn-icon"),
          uiOutput("rack_page_label", inline = TRUE),
          actionButton("rack_next", label = NULL, icon = icon("chevron-right"),
                       class = "ksl-ds-btn ksl-ds-btn-icon"),
          div(class = "ksl-page-size",
              selectInput("rack_page_size", "Per page",
                          choices = setNames(as.character(1:12), 1:12),
                          selected = "12", width = "62px", selectize = FALSE)),
          actionButton("rack_rows", "1 ROW", class = "ksl-ds-btn ksl-ds-btn-outline")
        ),
        div(class = "ksl-ds-toolbar-spacer"),
        div(class = "ksl-ds-toolbar-group",
          actionButton("rack_add_btn", "ADD RACK",
                       icon = icon("plus"), class = "ksl-ds-btn ksl-ds-btn-outline"),
          actionButton("rack_remove_btn", "REMOVE RACK",
                       icon = icon("minus"), class = "ksl-ds-btn ksl-ds-btn-outline-danger"),
          downloadButton("rack_pdf_btn", "EXPORT PDF",
                         icon = icon("download"), class = "ksl-ds-btn ksl-ds-btn-outline"),
          downloadButton("rack_bw_pdf_btn", "EXPORT B/W",
                         icon = icon("download"), class = "ksl-ds-btn ksl-ds-btn-outline")
        ),
        div(class = "ksl-ds-toolbar-group",
          div(class = "ksl-modebar", uiOutput("mode_buttons", inline = TRUE)))
      ),
      uiOutput("rack_view")
    ),

    tabPanel("Slurm",
      div(style = "padding: 12px 14px;",
        uiOutput("slurm_cluster_indicator"),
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
        uiOutput("global_cluster_indicator"),
        uiOutput("jobs_summary"),
        DT::DTOutput("jobs_table")
      )
    ),

    tabPanel("Hardware Issues",
      div(style = "padding: 12px 14px;",
        uiOutput("global_cluster_indicator"),
        uiOutput("issues_view"))
    ),

    tabPanel("Inventory",
      div(style = "padding: 12px 14px;",
        uiOutput("inventory_view"))
    ),

    tabPanel("Network Topology",
      div(style = "padding: 12px 14px;",
        uiOutput("network_overview"),
        uiOutput("network_toolbar"),
        uiOutput("network_main")
      )
    ),

    tabPanel("Config",
      div(style = "padding: 12px 14px;", uiOutput("config_view"))
    )
  )  # tabsetPanel
  )
}

# --- server -----------------------------------------------------------------

server <- function(input, output, session) {

  # --- Login layer (new Linux/TOTP auth) ------------------------------------
  # COPS authentication uses Linux/SSSD identity, local access policy,
  # institutional email TOTP enrollment, and Linux group capabilities.
  tryCatch(ksl_auth_init(), error = function(e) {
    warning("COPS auth init failed: ", conditionMessage(e))
  })

  authenticated  <- reactiveVal(FALSE)
  session_user   <- reactiveVal(NULL)
  session_token  <- reactiveVal(NULL)
  session_capabilities <- reactiveVal(character(0))
  session_role   <- reactiveVal("viewer")
  auth_mode      <- reactiveVal(ksl_auth_mode())
  session_id     <- paste0("s", as.integer(abs(round(rnorm(1) * 1e9)) %% .Machine$integer.max))

  login_page_state <- reactiveVal("login")
  enroll_user_rv   <- reactiveVal(NULL)
  enroll_secret_rv <- reactiveVal(NULL)
  reset_user_rv    <- reactiveVal(NULL)
  reset_secret_rv  <- reactiveVal(NULL)
  rules_trigger    <- reactiveVal(0)

  output$login_page <- renderUI({
    if (isTRUE(authenticated())) return(NULL)
    page <- login_page_state()
    switch(page,
      "login" = ksl_login_ui(),
      "enroll" = ksl_enroll_ui(),
      "enroll_setup" = {
        u <- enroll_user_rv()
        sec <- enroll_secret_rv()
        if (is.null(u) || is.null(sec)) {
          login_page_state("enroll")
          return(ksl_enroll_ui())
        }
        ksl_enroll_setup_ui(secret = sec, qr_svg = ksl_totp_qr_svg(u, sec))
      },
      "reset" = ksl_reset_ui(),
      "reset_setup" = {
        u <- reset_user_rv()
        sec <- reset_secret_rv()
        if (is.null(u) || is.null(sec)) {
          login_page_state("reset")
          return(ksl_reset_ui())
        }
        ksl_reset_setup_ui(secret = sec, qr_svg = ksl_totp_qr_svg(u, sec))
      },
      ksl_login_ui()
    )
  })

  output$main_app <- renderUI({
    if (!isTRUE(authenticated())) return(NULL)
    ksl_main_app_ui()
  })

  # Session token persistence via localStorage
  observeEvent(input$ksl_session_token, {
    tok <- input$ksl_session_token
    if (!is.character(tok) || !nzchar(tok)) {
      session_token(NULL)
      session_user(NULL)
      session_capabilities(character(0))
      session_role("viewer")
      authenticated(FALSE)
      return()
    }

    row <- ksl_session_validate(tok, source_ip = session$request$REMOTE_ADDR)
    if (is.null(row)) {
      session$sendCustomMessage("ksl_auth_clear", list())
      session_token(NULL); session_user(NULL); session_capabilities(character(0))
      session_role("viewer"); authenticated(FALSE)
      return()
    }

    u <- as.character(row$username[1])
    if (ksl_user_access_state(u) != "ALLOWED" || ksl_auth_mode() %in% c("LOCKDOWN", "MAINTENANCE")) {
      ksl_session_revoke(tok, "policy_check")
      session$sendCustomMessage("ksl_auth_clear", list())
      session_token(NULL); session_user(NULL); session_capabilities(character(0))
      session_role("viewer"); authenticated(FALSE)
      return()
    }

    caps <- ksl_user_capabilities(u)
    session_token(tok); session_user(u); session_capabilities(caps)
    session_role(ksl_capabilities_to_role(caps))
    authenticated(TRUE)
  })

  # Refresh auth mode periodically
  auth_mode_timer <- reactiveTimer(15000)
  observe({
    auth_mode_timer()
    isolate({
      auth_mode(ksl_auth_mode())
      if (ksl_auth_mode() %in% c("LOCKDOWN", "MAINTENANCE") && isTRUE(authenticated())) {
        ksl_session_revoke(session_token(), "mode_change")
        session$sendCustomMessage("ksl_auth_clear", list())
        session_token(NULL); session_user(NULL); session_capabilities(character(0))
        session_role("viewer"); authenticated(FALSE)
      }
    })
  })

  observeEvent(input$ksl_login_btn, {
    u <- ksl_validate_username(input$ksl_login_username)
    if (is.null(u)) {
      output$ksl_login_error <- renderUI(div(class = "ksl-login-error", "Invalid username"))
      return()
    }
    totp <- ksl_or_dash(input$ksl_login_totp, "")
    if (!grepl("^[0-9]{6}$", totp)) {
      output$ksl_login_error <- renderUI(div(class = "ksl-login-error", "Enter a 6-digit code"))
      return()
    }

    res <- ksl_auth_login(u, totp,
                          source_ip = if (!is.null(session$request$REMOTE_ADDR)) as.character(session$request$REMOTE_ADDR)[1] else "",
                          user_agent = if (!is.null(session$request$HTTP_USER_AGENT)) as.character(session$request$HTTP_USER_AGENT)[1] else "")

    if (nchar(res) == 64 && grepl("^[a-f0-9]{64}$", res)) {
      session$sendCustomMessage("ksl_auth_token", list(token = res))
      session_token(res); session_user(u)
      caps <- ksl_user_capabilities(u)
      session_capabilities(caps); session_role(ksl_capabilities_to_role(caps))
      authenticated(TRUE)
      output$ksl_login_error <- renderUI(NULL)
      ksl_audit_log("login", result = "success", actor = u, session_id = session_id)
    } else {
      output$ksl_login_error <- renderUI(div(class = "ksl-login-error", res))
      ksl_audit_log("login", result = "failed", actor = u, session_id = session_id)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$logout_btn, {
    tok <- session_token()
    if (!is.null(tok)) ksl_session_revoke(tok, "logout")
    session$sendCustomMessage("ksl_auth_clear", list())
    session_token(NULL); session_user(NULL); session_capabilities(character(0))
    session_role("viewer"); authenticated(FALSE)
    ksl_audit_log("logout", result = "success", actor = ksl_or_dash(session_user(), "user"),
                  session_id = session_id)
  }, ignoreInit = TRUE)

  # --- Enrollment / reset page state -----------------------------------------

  observeEvent(input$ksl_enroll_start, { login_page_state("enroll") })
  observeEvent(input$ksl_reset_start,  { login_page_state("reset") })
  observeEvent(input$ksl_back_to_login,  { login_page_state("login") })
  observeEvent(input$ksl_back_to_login2, { login_page_state("enroll") })
  observeEvent(input$ksl_back_to_login3, { login_page_state("login") })
  observeEvent(input$ksl_back_to_login4, { login_page_state("reset") })

  # --- Enrollment request ----------------------------------------------------

  observeEvent(input$ksl_enroll_request, {
    u <- ksl_validate_username(input$ksl_enroll_username)
    if (is.null(u)) {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-error", "Invalid username"))
      return()
    }
    if (ksl_totp_is_enrolled(u)) {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-error", "Authenticator already enrolled."))
      return()
    }
    res <- tryCatch(
      ksl_auth_request_enrollment(u, "enrollment", source_ip = if (!is.null(session$request$REMOTE_ADDR)) as.character(session$request$REMOTE_ADDR)[1] else ""),
      error = function(e) conditionMessage(e)
    )
    if (identical(res, "PENDING_APPROVAL")) {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-success",
        "Access request received. A pending-approval email was sent to ", ksl_institutional_email_for(u), "."))
    } else if (is.character(res) && grepl("^[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}$", res)) {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-success",
        "An enrollment code was sent to ", ksl_institutional_email_for(u), "."))
      enroll_user_rv(u)
      enroll_secret_rv(ksl_totp_generate_secret())
      login_page_state("enroll_setup")
    } else {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-error", res))
    }
  }, ignoreInit = TRUE)

  # --- Enrollment complete ---------------------------------------------------

  observeEvent(input$ksl_enroll_confirm, {
    u <- enroll_user_rv()
    sec <- enroll_secret_rv()
    token <- ksl_or_dash(input$ksl_enroll_token, "")
    code <- ksl_or_dash(input$ksl_enroll_verify, "")
    if (is.null(u) || is.null(sec) || !nzchar(token) || !nzchar(code)) {
      output$ksl_enroll_setup_status <- renderUI(div(class = "ksl-login-error", "Enter the email code and the 6-digit authenticator code."))
      return()
    }
    res <- tryCatch(
      ksl_auth_complete_enrollment(u, token, sec, code,
        source_ip = if (!is.null(session$request$REMOTE_ADDR)) as.character(session$request$REMOTE_ADDR)[1] else ""),
      error = function(e) conditionMessage(e)
    )
    if (identical(res, "OK")) {
      output$ksl_enroll_setup_status <- renderUI(div(class = "ksl-login-success", "Authenticator enrolled. You can now sign in."))
      login_page_state("login")
    } else {
      output$ksl_enroll_setup_status <- renderUI(div(class = "ksl-login-error", res))
    }
  }, ignoreInit = TRUE)

  # --- Reset request ---------------------------------------------------------

  observeEvent(input$ksl_reset_request, {
    u <- ksl_validate_username(input$ksl_reset_username)
    if (is.null(u)) {
      output$ksl_reset_status <- renderUI(div(class = "ksl-login-error", "Invalid username"))
      return()
    }
    if (!ksl_totp_is_enrolled(u)) {
      output$ksl_reset_status <- renderUI(div(class = "ksl-login-error", "No authenticator is enrolled."))
      return()
    }
    res <- tryCatch(
      ksl_auth_request_enrollment(u, "reset", source_ip = if (!is.null(session$request$REMOTE_ADDR)) as.character(session$request$REMOTE_ADDR)[1] else ""),
      error = function(e) conditionMessage(e)
    )
    if (is.character(res) && grepl("^[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}$", res)) {
      output$ksl_reset_status <- renderUI(div(class = "ksl-login-success",
        "If your account is allowed, a reset code was sent to ", ksl_institutional_email_for(u), "."))
      reset_user_rv(u)
      reset_secret_rv(ksl_totp_generate_secret())
      login_page_state("reset_setup")
    } else {
      output$ksl_reset_status <- renderUI(div(class = "ksl-login-error", res))
    }
  }, ignoreInit = TRUE)

  # --- Reset complete --------------------------------------------------------

  observeEvent(input$ksl_reset_confirm, {
    u <- reset_user_rv()
    sec <- reset_secret_rv()
    token <- ksl_or_dash(input$ksl_reset_token, "")
    code <- ksl_or_dash(input$ksl_reset_verify, "")
    if (is.null(u) || is.null(sec) || !nzchar(token) || !nzchar(code)) {
      output$ksl_reset_setup_status <- renderUI(div(class = "ksl-login-error", "Enter the email code and the 6-digit authenticator code."))
      return()
    }
    res <- tryCatch(
      ksl_auth_complete_reset(u, token, sec, code,
        source_ip = if (!is.null(session$request$REMOTE_ADDR)) as.character(session$request$REMOTE_ADDR)[1] else ""),
      error = function(e) conditionMessage(e)
    )
    if (identical(res, "OK")) {
      output$ksl_reset_setup_status <- renderUI(div(class = "ksl-login-success", "Authenticator reset. You can now sign in."))
      login_page_state("login")
    } else {
      output$ksl_reset_setup_status <- renderUI(div(class = "ksl-login-error", res))
    }
  }, ignoreInit = TRUE)

  rack_mode <- reactiveVal("slurm")
  rack_page <- reactiveVal(1)
  rack_page_size <- reactiveVal(12)
  rack_one_row <- reactiveVal(FALSE)

  # --- Cache-first polling -------------------------------------------------
  # The full-cluster snapshot takes ~23s on a configured head node.  A background script
  # (bin/ksl-refresh) fetches it periodically and writes to a local JSON file.
  # The Shiny app reads that file on a short timer — never blocking on SSH.

  ksl_cache_init()
  ksl_cache_start_refresh(15)  # fast loop interval

  # The raw backend payload (before rack merge). Seeded from disk cache so
  # the first render is instant if a cache exists from a previous session.
  raw_snapshot <- reactiveVal(ksl_cache_read())
  cache_mtime <- reactiveVal(NULL)
  refresh_in_progress <- reactiveVal(FALSE)
  layout_trigger <- reactiveVal(0)
  info <- ksl_cache_info()
  if (!is.null(info)) cache_mtime(info$mtime)

  # Poll the cache file for changes once a second so collector output appears
  # promptly.  The polled gate is only a stat() call; the expensive parse and
  # content hash run solely when the file actually changed.  The hash prevents
  # redundant re-renders when the file was rewritten with identical data
  # (e.g. the same snapshot re-merged).
  snapshot_hash <- reactiveVal("")
  cache_size <- reactiveVal(NULL)
  observe({
    invalidateLater(1000, session)
    info <- ksl_cache_info()
    if (is.null(info)) return()
    prev <- cache_mtime()
    prev_size <- cache_size()
    # mtime has 1s resolution, so a same-second rewrite is caught via size.
    unchanged <- !is.null(prev) && info$mtime <= prev &&
      !is.null(prev_size) && identical(info$size, prev_size)
    if (unchanged) return()
    cache_size(info$size)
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
      if (isTRUE(refresh_in_progress())) refresh_in_progress(FALSE)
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

  # Manual fast refresh: Slurm only (seconds)
  observeEvent(input$refresh, {
    if (!ksl_guard(authenticated, session_role, "operator", session)) return()
    refresh_in_progress(TRUE)
    ksl_cache_refresh_now("fast")
  }, ignoreInit = TRUE)

  # Manual full refresh: IPMI + SSH + Slurm (minutes)
  observeEvent(input$refresh_full, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    refresh_in_progress(TRUE)
    ksl_cache_refresh_now("full")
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

  #' Start the rule-based notification engine.
  ksl_rule_server(input, output, session, rules_trigger, view_data, session_role)

  #' Normalized network topology model derived from view_data.
  network_model <- reactive({
    ksl_network_build(view_data())
  })

  # --- app bar / alerts ----------------------------------------------------

  output$cache_badge <- renderUI({
    refreshing <- refresh_in_progress()
    mtime <- cache_mtime()
    if (is.null(mtime)) return(NULL)
    if (isTRUE(refreshing)) {
      return(span(class = "ksl-refresh-preloader", span(class = "ksl-spinner")))
    }
    age <- round(as.numeric(difftime(Sys.time(), mtime, units = "secs")))
    if (age < 20) {
      span(class = "ksl-refresh-badge", "LIVE")
    } else if (age < 60) {
      span(class = "ksl-refresh-badge", sprintf("%ds", age))
    } else {
      mins <- floor(age / 60)
      span(class = "ksl-refresh-badge", sprintf("%dm ago", mins))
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
    total_pages <- ceiling(length(racks) / rack_page_size())
    p <- rack_page()
    if (p < total_pages) rack_page(p + 1)
  }, ignoreInit = TRUE)

  observeEvent(input$rack_page_size, {
    ps <- as.integer(input$rack_page_size)
    if (is.na(ps) || ps < 1) ps <- 1
    if (ps > 12) ps <- 12
    if (ps != rack_page_size()) {
      rack_page_size(ps)
      rack_page(1)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$rack_rows, {
    rack_one_row(!rack_one_row())
    rack_page(1)
  }, ignoreInit = TRUE)

  observe({
    label <- if (isTRUE(rack_one_row())) "1 row" else "2 rows"
    updateActionButton(session, "rack_rows", label = label)
  })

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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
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

    inventory <- tryCatch(read.csv(rack_file, stringsAsFactors = FALSE,
                                   colClasses = "character", check.names = FALSE),
                          error = function(e) NULL)
    if (is.null(inventory) || !"rack" %in% names(inventory)) {
      output$add_rack_result <- renderUI(
        div(class = "ksl-commission-error", "Inventory CSV is malformed."))
      return()
    }
    existing_racks <- unique(inventory$rack)
    if (name %in% existing_racks) {
      output$add_rack_result <- renderUI(
        div(class = "ksl-commission-error",
            sprintf("Rack %s already exists.", name)))
      return()
    }

    for (column in KSL_INVENTORY_COLUMNS)
      if (!column %in% names(inventory)) inventory[[column]] <- ""
    placeholder <- as.list(setNames(rep("", length(KSL_INVENTORY_COLUMNS)),
                                    KSL_INVENTORY_COLUMNS))
    placeholder$rack <- name
    placeholder$ru <- as.character(height)
    placeholder$height <- as.character(height)
    inventory <- rbind(inventory[, KSL_INVENTORY_COLUMNS, drop = FALSE],
                       as.data.frame(placeholder, stringsAsFactors = FALSE))
    tmp <- tempfile(pattern = ".racks.", tmpdir = dirname(rack_file))
    write.csv(inventory, tmp, row.names = FALSE, quote = FALSE, na = "")
    file.rename(tmp, rack_file)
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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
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

    inventory <- tryCatch(read.csv(rack_file, stringsAsFactors = FALSE,
                                   colClasses = "character", check.names = FALSE),
                          error = function(e) NULL)
    if (is.null(inventory) || !"rack" %in% names(inventory)) {
      output$remove_rack_result <- renderUI(
        div(class = "ksl-commission-error", "Inventory CSV is malformed."))
      return()
    }
    remove <- !is.na(inventory$rack) & inventory$rack == rack_name
    removed_count <- sum(remove)
    inventory <- inventory[!remove, , drop = FALSE]
    tmp <- tempfile(pattern = ".racks.", tmpdir = dirname(rack_file))
    write.csv(inventory, tmp, row.names = FALSE, quote = FALSE, na = "")
    file.rename(tmp, rack_file)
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
    total_pages <- ceiling(n / rack_page_size())
    p <- min(rack_page(), total_pages)
    lo <- (p - 1) * rack_page_size() + 1
    hi <- min(p * rack_page_size(), n)
    span(class = "ksl-page-label",
         sprintf("Page %d/%d  \u00b7  %s\u2013%s", p, total_pages,
                 racks[lo], racks[hi]))
  })

  output$mode_buttons <- renderUI({
    active <- rack_mode()
    # Reset removed/legacy modes (e.g. old "cluster" mode) to the default
    if (!(active %in% names(RACK_MODE_LABELS))) {
      rack_mode("slurm")
      active <- "slurm"
    }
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
    config_reload()  # refresh when cluster colors are edited
    layout_trigger()  # refresh when the rack layout is edited
    cfg_color_preview_trigger()  # refresh when live colour theme changes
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
    total_pages <- ceiling(n / rack_page_size())
    p <- min(rack_page(), total_pages)
    lo <- (p - 1) * rack_page_size() + 1
    hi <- min(p * rack_page_size(), n)
    page_racks <- racks[lo:hi]
    rack_divs <- lapply(page_racks, function(rn) {
      ksl_render_rack(data$racks[[rn]], data$nodes, rack_mode())
    })

    # --- Type legend: rack slot background colour indicates node type ---
    type_items <- list(
      list(type = "gpu",            label = "GPU"),
      list(type = "cpu",            label = "CPU"),
      list(type = "smp",            label = "SMP"),
      list(type = "headnode",       label = "Head Node"),
      list(type = "storage",        label = "Storage"),
      list(type = "network",        label = "Network"),
      list(type = "switch",         label = "Switch"),
      list(type = "pdu",            label = "PDU"),
      list(type = "infrastructure", label = "Infra")
    )
    type_legend <- div(class = "ksl-type-legend",
      lapply(type_items, function(item) {
        div(class = "ksl-type-legend-item",
          span(class = "ksl-type-legend-swatch",
               style = sprintf("background:%s; box-shadow:0 0 6px %s;",
                               ksl_type_color(item$type), ksl_type_color(item$type))),
          item$label)
      })
    )

    # --- Cluster legend: right border indicates cluster ---
    cfg <- ksl_load_clusters()
    cluster_legend <- if (length(cfg$clusters) > 0) {
      div(class = "ksl-cluster-legend",
        lapply(cfg$clusters, function(cl) {
          cl_color <- if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else
            ksl_cluster_color(cl$name)
          div(class = "ksl-cluster-legend-item",
            span(class = "ksl-cluster-legend-dot",
                 style = sprintf("background:%s; box-shadow:0 0 6px %s;", cl_color, cl_color)),
            cl$public_name)
        })
      )
    } else NULL

    per_page <- rack_page_size()
    one_row <- isTRUE(rack_one_row())
    if (one_row) {
      wrap_class <- "ksl-rack-view-wrap ksl-rack-view-nowrap"
      grid_style <- sprintf("grid-template-columns: repeat(%d, minmax(200px, 1fr));", per_page)
    } else {
      cols <- max(1L, as.integer(ceiling(per_page / 2)))
      wrap_class <- "ksl-rack-view-wrap"
      grid_style <- sprintf("grid-template-columns: repeat(%d, minmax(200px, 1fr));", cols)
    }

    mode_legend <- ksl_render_legend(rack_mode())
    mode_heading <- switch(rack_mode(),
      slurm       = "Slurm State",
      health      = "Health",
      power_state = "Power State",
      temperature = "Temperature",
      power       = "Power",
      cpu         = "CPU",
      gpu         = "GPU",
      "Mode")

    div(class = wrap_class,
      div(class = "ksl-rack-grid", style = grid_style, rack_divs),
      div(class = "ksl-rack-legend-overlay",
        div(class = "ksl-rack-legend-block ksl-rack-legend-left",
          div(class = "ksl-rack-legend-heading", "Type"),
          type_legend),
        div(class = "ksl-rack-legend-block ksl-rack-legend-center",
          div(class = "ksl-rack-legend-heading", "Cluster"),
          cluster_legend),
        div(class = "ksl-rack-legend-block ksl-rack-legend-right",
          div(class = "ksl-rack-legend-heading", mode_heading),
          mode_legend)
      )
    )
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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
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
      inventory <- ksl_inventory_frame(rack_file)
      if (is.null(inventory)) {
        output$commission_result <- renderUI(div(class = "ksl-commission-error",
          "Inventory CSV is malformed."))
        return()
      }
      inventory <- inventory[!ksl_inventory_match(inventory, base), , drop = FALSE]
      generated <- ksl_generate_names(base)
      row <- data.frame(hostname = base, rack = rack, ru = as.character(ru),
        height = as.character(height), cluster = cluster,
        high_bw = generated$slurm, low_bw = generated$ipmi,
        type = toupper(node_class), bmc_ip = "", bmc_user = "", bmc_check = "",
        stringsAsFactors = FALSE)
      inventory <- rbind(inventory, row)
      if (!ksl_inventory_write(inventory, rack_file)) {
        output$commission_result <- renderUI(div(class = "ksl-commission-error",
          "Could not update inventory."))
        return()
      }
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
    inventory <- ksl_inventory_frame(rack_file)
    if (is.null(inventory)) return(NULL)
    hit <- which(ksl_inventory_match(inventory, node_name))
    if (length(hit)) {
      row <- inventory[hit[1], , drop = FALSE]
      return(list(rack = row$rack, ru = as.integer(row$ru),
                  kind = ksl_kind_from_type(row$type, row$hostname),
                  height = as.integer(row$height), cluster = row$cluster,
                  node_class = tolower(row$type)))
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
                        choices = c("unassigned" = "unassigned",
                                    setNames(unname(KSL_CLUSTER_NAMES), names(KSL_CLUSTER_NAMES))),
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
      # Resolve existing cluster to internal name (handles display-name bug)
      cluster_sel <- "unassigned"
      if (nzchar(slot$cluster) && slot$cluster != "unassigned") {
        resolved <- ksl_cluster_internal(slot$cluster)
        cluster_sel <- if (!is.null(resolved)) resolved else slot$cluster
      }
      updateSelectInput(session, "edit_ru_cluster",
                        choices = c("unassigned" = "unassigned",
                                    setNames(unname(KSL_CLUSTER_NAMES), names(KSL_CLUSTER_NAMES))),
                        selected = cluster_sel)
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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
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

    inventory <- ksl_inventory_frame(rack_file)
    if (is.null(inventory)) {
      output$edit_ru_result <- renderUI(div(class = "ksl-commission-error",
        "Inventory CSV is malformed."))
      return()
    }
    matched <- which(ksl_inventory_match(inventory, old_name) |
                     ksl_inventory_match(inventory, new_name))
    existing <- if (length(matched)) inventory[matched[1], , drop = FALSE] else NULL
    if (length(matched)) inventory <- inventory[-matched, , drop = FALSE]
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
    new_cluster <- ksl_or_dash(input$edit_ru_cluster, "unassigned")
    if (!nzchar(new_cluster)) new_cluster <- "unassigned"
    generated <- ksl_generate_names(new_name)
    row <- data.frame(hostname = new_name, rack = new_rack, ru = as.character(new_ru),
      height = as.character(new_height), cluster = new_cluster,
      high_bw = if (!is.null(existing) && identical(new_name, old_name)) existing$high_bw else generated$slurm,
      low_bw = if (!is.null(existing) && identical(new_name, old_name)) existing$low_bw else generated$ipmi,
      type = toupper(new_type),
      bmc_ip = if (!is.null(existing)) existing$bmc_ip else "",
      bmc_user = if (!is.null(existing)) existing$bmc_user else "",
      bmc_check = if (!is.null(existing)) existing$bmc_check else "",
      stringsAsFactors = FALSE)
    inventory <- rbind(inventory, row)
    if (!ksl_inventory_write(inventory, rack_file)) {
      output$edit_ru_result <- renderUI(div(class = "ksl-commission-error",
        "Could not update inventory."))
      return()
    }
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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    data <- view_data()
    slot <- find_node_rack_slot(data, node)
    # Also try legacy name lookup — rack CSV uses legacy names (node01)
    # while the snapshot uses Slurm names (nodet01)
    legacy_node <- ksl_legacy_name(node)
    slot_legacy <- find_node_rack_slot(data, legacy_node)
    rack_file <- KSL_CONFIG$racks_file
    if (!nzchar(rack_file) || !file.exists(rack_file)) {
      removeModal()
      showModal(modalDialog(title = "Remove", "Racks file not found.", easyClose = TRUE))
      return()
    }
    inventory <- ksl_inventory_frame(rack_file)
    if (is.null(inventory)) {
      removeModal()
      showNotification("Inventory CSV is malformed.", type = "error", duration = 5)
      return()
    }
    remove <- ksl_inventory_match(inventory, node) |
              ksl_inventory_match(inventory, legacy_node)
    if (!is.null(slot)) remove <- remove | (inventory$rack == slot$rack & inventory$hostname == node)
    if (!is.null(slot_legacy)) remove <- remove | (inventory$rack == slot_legacy$rack & inventory$hostname == legacy_node)
    removed <- any(remove)
    if (removed && !ksl_inventory_write(inventory[!remove, , drop = FALSE], rack_file)) {
      removeModal()
      showNotification("Could not update inventory.", type = "error", duration = 5)
      return()
    }
    layout_trigger(layout_trigger() + 1)
    inv_table_trigger(inv_table_trigger() + 1)
    removeModal()
    if (removed) {
      showNotification(sprintf("Removed %s from rack layout", node),
                       type = "message", duration = 3)
    } else {
      showNotification(sprintf("%s was not in rack layout (no CSV row matched). Snapshot data will clear on next refresh.", node),
                       type = "warning", duration = 5)
    }
  })

  # --- node drawer ---------------------------------------------------------

  # Track the currently open node name for SEL on-demand loading
  current_node <- reactiveVal(NULL)
  sel_data <- reactiveVal(NULL)
  sel_loading <- reactiveVal(FALSE)
  sel_job <- reactiveVal(NULL)
  sel_clear_job <- reactiveVal(NULL)
  node_refresh_job <- reactiveVal(NULL)

  # Track the active node drawer tab so it survives data refreshes.
  # Without this, every cache poll re-renders the tabsetPanel and resets
  # to the first tab ("Overview"), making it impossible to stay on
  # Maintenance, Sensors, SEL, etc.
  node_active_tab <- reactiveVal("Overview")

  observeEvent(input$node_tabs, {
    tab <- input$node_tabs
    if (!is.null(tab) && nzchar(tab)) node_active_tab(tab)
  }, ignoreNULL = TRUE, ignoreInit = TRUE)

  # Per-node data: snapshot the node data at the moment the drawer is opened.
  # The drawer does NOT re-render on every cache poll — it renders once when
  # a node is clicked and stays stable until the user closes/reopens it.
  # This eliminates the rapid flickering caused by per-second data refreshes
  # replacing the entire tabsetPanel DOM.
  node_data <- reactiveVal(NULL)
  node_data_hash <- reactiveVal("")
  topo_selected <- reactiveVal(NULL)
  topo_telemetry <- reactiveVal(NULL)
  topo_proc <- reactiveVal(NULL)

  output$node_drawer_live <- renderUI({
    node_name <- current_node()
    nd <- node_data()
    if (is.null(node_name) || is.null(nd)) return(NULL)
    ksl_node_drawer(nd, topo_telemetry())
  })

  output$ksl_topology_main <- renderUI({
    nd <- node_data()
    if (is.null(nd)) return(NULL)
    ksl_server_svg(ksl_build_layout(nd, topo_telemetry()))
  })

  # Restore the active tab after the drawer renders.
  # Only fire when node_data() changes (new node opened), NOT when
  # node_active_tab() changes — otherwise a feedback loop occurs:
  # tab click → node_active_tab() → updateTabsetPanel → input$node_tabs
  # → node_active_tab() → ... causing rapid flickering.
  observeEvent(node_data(), {
    tab <- isolate(node_active_tab())
    if (!is.null(tab) && nzchar(tab)) {
      shiny::updateTabsetPanel(session, "node_tabs", selected = tab)
    }
  }, ignoreNULL = TRUE)

  # Kill leftover telemetry children when the session ends.
  session$onSessionEnded(function() {
    proc <- tryCatch(topo_proc(), error = function(e) NULL)
    if (!is.null(proc)) {
      tryCatch({
        proc$kill()
        proc$wait(0.5)
      }, error = function(e) NULL)
    }
  })

  # --- topology component click -> zoomed detail callout ---------------------

  observeEvent(input$ksl_topo_click, {
    click <- input$ksl_topo_click
    if (is.null(click) || is.null(click$id)) return()
    nd <- node_data()
    if (is.null(nd)) return()
    id <- suppressWarnings(as.integer(click$id))
    if (is.na(id) || id < 1L) return()
    layout <- ksl_build_layout(nd)
    if (is.null(layout$components) || id > length(layout$components)) return()
    comp <- layout$components[[id]]
    if (is.null(comp)) return()
    node_active_tab("Topology")
    shiny::updateTabsetPanel(session, "node_tabs", selected = "Topology")
    topo_selected(comp)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  # Clear the topology callout when a different node is opened.
  observeEvent(node_data(), {
    topo_selected(NULL)
  }, ignoreNULL = TRUE)

  observeEvent(input$ksl_topo_callout_close, {
    topo_selected(NULL)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  # --- live telemetry for the open node --------------------------------------
  # Telemetry SSH is offloaded to a background Rscript child via processx.
  # The blocking ssh::ssh_connect / ssh_exec_internal calls run in the child,
  # so a hung/unreachable node cannot freeze the Shiny HTTP event loop.

  telem_timer <- reactiveTimer(1000, session)

  ksl_telemetry_start <- function(target, user = "root") {
    if (is.null(target) || !nzchar(target)) return(NULL)
    app_dir <- ksl_site()$app_dir
    expr <- paste0('setwd("', app_dir, '"); source("R/ssh.R"); source("R/collect.R"); source("R/telemetry.R"); args <- commandArgs(TRUE); raw <- ksl_telemetry_fetch_cpu(args[1], user = if (length(args) > 1) args[2] else "root", timeout = 15); if (is.null(raw)) raw <- ""; cat(raw, "\n", sep = "")')
    proc <- tryCatch(
      processx::process$new("Rscript", c("--vanilla", "-e", expr, target, user),
                            wd = app_dir, supervise = TRUE,
                            stdout = "|", stderr = "|"),
      error = function(e) NULL
    )
    if (!is.null(proc)) {
      later::later(function() {
        tryCatch({
          if (proc$is_alive()) {
            proc$kill()
            proc$wait(0.5)
          }
        }, error = function(e) NULL)
      }, 10)
    }
    proc
  }

  observeEvent(node_data(), {
    nd <- node_data()
    old <- tryCatch(topo_proc(), error = function(e) NULL)
    if (!is.null(old)) {
      tryCatch({
        old$kill()
        old$wait(0.5)
      }, error = function(e) NULL)
      topo_proc(NULL)
    }
    topo_telemetry(NULL)
    if (is.null(nd)) return()
    target <- ksl_telemetry_target(nd)
    if (is.null(target) || !nzchar(target)) return()
    proc <- ksl_telemetry_start(target, "root")
    if (!is.null(proc)) topo_proc(proc)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  observe({
    telem_timer()
    nd <- node_data()
    if (is.null(nd)) return()
    target <- ksl_telemetry_target(nd)
    if (is.null(target) || !nzchar(target)) return()
    proc <- tryCatch(topo_proc(), error = function(e) NULL)
    if (is.null(proc)) {
      proc <- ksl_telemetry_start(target, "root")
      if (!is.null(proc)) topo_proc(proc)
      return()
    }
    if (proc$is_alive()) return()
    out <- tryCatch(paste(proc$read_all_output_lines(), collapse = "\n"),
                    error = function(e) "")
    tryCatch(proc$kill(), error = function(e) NULL)
    exit <- tryCatch(proc$get_exit_status(), error = function(e) NA_integer_)
    if (identical(exit, 0L) && nzchar(out)) {
      current <- topo_telemetry()
      telem <- ksl_telemetry_parse(out, nd, current)
      topo_telemetry(telem)
    }
    # Start the next sample immediately.
    proc <- ksl_telemetry_start(target, "root")
    if (!is.null(proc)) topo_proc(proc)
  })

  output$ksl_topo_callout <- renderUI({
    comp <- topo_selected()
    if (is.null(comp)) return(NULL)
    title <- if (nzchar(ksl_or_empty(comp$label))) comp$label else toupper(comp$type)
    nd <- node_data()
    telem <- topo_telemetry()
    if (is.null(telem)) telem <- list()
    if (is.null(nd)) return(NULL)
    shiny::div(class = "ksl-topology-callout",
      shiny::div(class = "ksl-topology-callout-header",
        shiny::strong(title),
        shiny::actionButton("ksl_topo_callout_close", "Back to topology",
                            icon = shiny::icon("arrow-left"), class = "btn btn-sm btn-primary")
      ),
      shiny::fluidRow(
        shiny::column(5, shiny::div(class = "ksl-topology-zoom", ksl_component_svg(comp))),
        shiny::column(7, shiny::div(class = "ksl-topology-detail",
                                    ksl_component_detail(comp, nd, telem, telem)))
      )
    )
  })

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
        # Set current_node once, after all data is ready — avoids double
        # trigger of observeEvent(current_node(), ...) which would re-render
        # sol_console_ui twice and cause a visible flash.
        current_node(node_name)
        node_data(NULL)  # no snapshot data for this node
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
        current_node(node_name)
        node_data(NULL)
        showModal(modalDialog(title = node_name, size = "l", easyClose = TRUE,
          footer = modalButton("Close"),
          div(class = "ksl-banner ksl-banner-bad",
            strong("Could not load node: "),
            "Node not available in current snapshot and not in rack layout.")))
      }
      return()
    }
    nd <- data$nodes[[resolved_name]]
    # Set current_node and node_data in a single batch — use isolate to
    # prevent intermediate re-renders.  The drawer renders once from this
    # snapshot and stays stable until the user closes/reopens it.
    isolate({
      current_node(resolved_name)
      node_data(nd)
      node_data_hash(digest::digest(nd, algo = "xxhash64"))
      sel_data(ksl_sel_from_node(nd))
    })
    showModal(modalDialog(
      title = NULL, size = "xl", easyClose = TRUE, footer = modalButton("Close"),
      uiOutput("node_drawer_live")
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

  # --- per-node refresh ------------------------------------------------------

  observeEvent(input$node_refresh, {
    node <- current_node()
    if (is.null(node) || !is.null(node_refresh_job())) return()
    job <- ksl_refresh_node_async_start(node, timeout = 360)
    if (is.null(job)) {
      showNotification("Could not start node refresh", type = "error", duration = 5)
      return()
    }
    node_refresh_job(job)
    showNotification(sprintf("Refresh started for %s", node), type = "message", duration = 3)
  })

  observe({
    invalidateLater(1000, session)
    job <- node_refresh_job()
    if (is.null(job)) return()
    check <- ksl_refresh_node_async_check(job)
    if (isTRUE(check$running)) return()
    node_refresh_job(NULL)
    if (isTRUE(check$timeout)) {
      showNotification(sprintf("Refresh timed out for %s", job$node), type = "error", duration = 5)
    } else if (isTRUE(check$done)) {
      data <- view_data()
      nd <- if (!is.null(data) && !is.null(data$nodes[[job$node]])) data$nodes[[job$node]] else NULL
      if (!is.null(nd)) node_data(nd)
      showNotification(sprintf("%s refreshed", job$node), type = "message", duration = 3)
    }
    unlink(c(job$out, job$err, job$pidfile))
  })

  observeEvent(input$sel_refresh_btn, {
    if (!ksl_guard(authenticated, session_role, "operator", session)) return()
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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    ksl_audit_log("sel_clear", target = node, result = "initiated",
                  actor = "user", session_id = session_id)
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
    # Resolve from the local 20-second Slurm cache first. This keeps job
    # detail instant and avoids the obsolete legacy snapshot backend.
    data <- view_data()
    placements <- list()
    if (!is.null(data) && length(data$nodes)) {
      for (node_name in names(data$nodes)) {
        for (candidate in data$nodes[[node_name]]$jobs) {
          if (identical(as.character(candidate$job_id), jobid)) {
            placements[[length(placements) + 1L]] <- list(node = node_name, job = candidate)
          }
        }
      }
    }
    if (!length(placements)) {
      showModal(modalDialog(title = sprintf("Job %s", jobid), easyClose = TRUE,
        div(class = "ksl-banner ksl-banner-bad",
            "Job is not present in the latest active-job snapshot.")))
      return()
    }
    job <- placements[[1]]$job
    job$nodelist <- paste(vapply(placements, function(x) x$node, ""), collapse = ",")
    job$num_nodes <- length(placements)
    job$num_cpus <- job$cpus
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

  # --- inventory table helpers ----------------------------------------------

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

  inventory_frame <- reactive({
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    rows <- lapply(data$nodes, function(n) {
      loc <- n$location
      if (is.null(loc)) loc <- list(rack = NULL, rack_unit = NULL)
      node_type <- ksl_or_dash(n$type)
      if (!nzchar(node_type)) {
        nm <- tolower(ksl_or_dash(n$node))
        if (grepl("gput|dgxt|cgput|aisct|aisciit|cradle", nm)) node_type <- "GPU"
        else if (grepl("smpt", nm)) node_type <- "SMP"
        else if (grepl("dtn|hpc|transfer", nm)) node_type <- "Storage/DTN"
        else if (grepl("comp|aisc[0-9]|aiscii", nm)) node_type <- "CPU"
        else node_type <- "Other"
      }
      bmc_ip <- ksl_inventory_bmc_ip(ksl_or_dash(n$node), n)
      bmc_st <- ksl_inventory_status(n$bmc)
      ssh_st <- ksl_inventory_status(n$ssh)
      last <- if (!is.null(n$collected_at)) n$collected_at else "—"
      data.frame(
        Node        = ksl_or_dash(n$node),
        Cluster     = ksl_cluster_display(ksl_or_dash(n$cluster)),
        Type        = node_type,
        BMC         = bmc_st$label,
        `BMC IP`    = if (nzchar(bmc_ip)) bmc_ip else "—",
        SSH         = ssh_st$label,
        `Last Updated` = last,
        Slurm       = ksl_or_dash(n$slurm$state),
        Health      = ksl_or_dash(n$health$state),
        Rack        = ksl_or_dash(loc$rack),
        RU          = ksl_or_dash(loc$rack_unit),
        stringsAsFactors = FALSE, check.names = FALSE)
    })
    frame <- do.call(rbind, rows)
    selected <- selected_cluster()
    if (!identical(selected, "all") && length(selected) > 0 && nzchar(selected)) {
      keep <- vapply(frame$Cluster, function(x) ksl_cluster_identity(x) == selected, logical(1))
      if (length(keep) > 0) frame <- frame[keep, , drop = FALSE]
    }
    frame[order(ksl_natural_key(frame$Node)), , drop = FALSE]
  })

  output$inventory_summary <- renderUI({
    data <- view_data()
    if (is.null(data)) return(div(class = "ksl-empty", "No inventory data. Apply inventory in the Config tab."))
    unracked <- if (is.null(data$unracked)) 0 else length(data$unracked)
    # node_count arrives as a JSON number; coerce explicitly.
    total <- suppressWarnings(as.integer(data$meta$node_count))
    if (length(total) == 0 || is.na(total)) total <- length(data$nodes)
    frame <- inventory_frame()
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

  output$inventory_table <- DT::renderDT({
    config_reload()  # refresh when cluster colors are edited
    frame <- inventory_frame()
    if (is.null(frame)) return(NULL)
    cfg <- ksl_load_clusters()
    cluster_colors <- sapply(cfg$clusters, function(cl) {
      if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else ksl_cluster_color(cl$name)
    })
    names(cluster_colors) <- sapply(cfg$clusters, function(cl) cl$public_name)
    dt <- DT::datatable(frame, rownames = FALSE, selection = "single", filter = "top",
      options = list(
        pageLength = 25, scrollX = TRUE,
        order = list(list(0, "asc")),
        stateSave = TRUE,
        columnDefs = list(list(targets = "_all", className = "dt-head-left")),
        dom = "lfrtip"
      ),
      class = "compact stripe hover",
      escape = FALSE)
    dt <- DT::formatStyle(dt, "BMC",
      color = DT::styleEqual(c("\u2713 OK", "\u2717 Failed"), c("#10b981", "#ef4444")),
      fontWeight = "bold")
    dt <- DT::formatStyle(dt, "SSH",
      color = DT::styleEqual(c("\u2713 OK", "\u2717 Failed"), c("#10b981", "#ef4444")),
      fontWeight = "bold")
    dt
  })

  # Selecting a row in the Inventory list opens the same drawer as a rack slot and
  # resets any per-node state from the previous selection.
  observeEvent(input$inventory_table_rows_selected, {
    frame <- inventory_frame()
    if (is.null(frame) || is.null(input$inventory_table_rows_selected)) return()
    node_name <- ksl_valid_node(frame$Node[input$inventory_table_rows_selected])
    if (is.null(node_name)) return()
    sel_data(NULL)
    sel_loading(FALSE)
    data <- view_data()
    if (!is.null(data) && !is.null(data$nodes[[node_name]])) {
      nd <- data$nodes[[node_name]]
      # Batch all reactiveVal updates inside isolate to prevent intermediate
      # re-renders that cause visible flickering.
      isolate({
        current_node(node_name)
        node_data(nd)
        node_data_hash(digest::digest(nd, algo = "xxhash64"))
        sel_data(ksl_sel_from_node(nd))
      })
      showModal(modalDialog(title = node_name, size = "xl", easyClose = TRUE,
        footer = modalButton("Close"), uiOutput("node_drawer_live")))
    } else {
      slot <- find_node_rack_slot(data, node_name)
      isolate({
        current_node(node_name)
        node_data(NULL)
      })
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
          `Time Limit` = ksl_or_dash(j$time_limit),
          `Time Left` = ksl_or_dash(j$time_left),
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
    frame$User <- vapply(frame$User, function(x) as.character(ksl_pill(x, "neutral")), "")
    frame$Account <- vapply(frame$Account, function(x) as.character(ksl_pill(x, "muted")), "")
    frame$Node <- vapply(frame$Node, function(x) as.character(ksl_pill(x, "neutral")), "")
    frame$State <- vapply(frame$State, function(x) as.character(ksl_pill(x,
      if (x %in% c("RUNNING", "COMPLETING")) "good" else "warn")), "")
    frame$Runtime <- mapply(function(runtime, limit, left)
      as.character(ksl_job_runtime_meter(runtime, limit, left)),
      frame$Runtime, frame$`Time Limit`, frame$`Time Left`, USE.NAMES = FALSE)
    frame$`Time Limit` <- vapply(frame$`Time Limit`, function(x)
      if (identical(x, "\u2014")) "" else as.character(ksl_pill(x, "neutral")), "")
    frame$`Time Left` <- vapply(frame$`Time Left`, function(x)
      if (identical(x, "\u2014")) "" else as.character(ksl_pill(x, "good")), "")
    frame$Partition <- vapply(frame$Partition, function(x) as.character(ksl_pill(x, "neutral")), "")
    frame$GRES <- vapply(frame$GRES, function(x)
      if (identical(x, "\u2014")) "" else as.character(ksl_pill(x, "neutral")), "")
    DT::datatable(frame, rownames = FALSE, selection = "none",
      options = list(
        pageLength = 25, scrollX = TRUE,
        stateSave = TRUE,
        columnDefs = list(list(targets = "_all", className = "dt-head-left")),
        dom = "lfrtip"
      ),
      class = "compact stripe hover", escape = FALSE)
  })

  # --- Global cluster indicator (all tabs except Slurm) ---------------------
  # A thin colored line showing the selected cluster's configured color.
  # On the Slurm tab, the cluster color appears as a dot next to the name.
  output$global_cluster_indicator <- renderUI({
    config_reload()
    selected <- selected_cluster()
    if (identical(selected, "all") || is.null(selected) || !nzchar(selected)) return(NULL)
    cfg <- ksl_load_clusters()
    cl <- NULL
    for (c in cfg$clusters) {
      if (ksl_cluster_identity(c$name) == selected) {
        cl <- c
        break
      }
    }
    if (is.null(cl)) return(NULL)
    cc <- if (!is.null(cl$color) && is.character(cl$color) &&
              length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else
           ksl_cluster_color(cl$name)
    div(class = "ksl-cluster-line",
        style = sprintf("border-top: 2px solid %s; background: %s20;", cc, cc),
        span(class = "ksl-cluster-line-name", cl$public_name))
  })

  # --- Slurm tab: cluster name + color dot indicator (no thick line) -------
  output$slurm_cluster_indicator <- renderUI({
    config_reload()
    selected <- input$slurm_cluster_filter
    if (is.null(selected) || identical(selected, "all")) return(NULL)
    cfg <- ksl_load_clusters()
    cl <- NULL
    for (c in cfg$clusters) {
      if (ksl_cluster_identity(c$name) == selected) {
        cl <- c
        break
      }
    }
    if (is.null(cl)) return(NULL)
    cc <- if (!is.null(cl$color) && is.character(cl$color) &&
              length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else
           ksl_cluster_color(cl$name)
    div(class = "ksl-slurm-cluster-row",
      div(class = "ksl-slurm-cluster-indicator",
        span(class = "ksl-cluster-dot",
             style = sprintf("background:%s;border:2px solid %s;", cc, cc)),
        span(class = "ksl-cluster-indicator-name", cl$public_name),
        span(class = "ksl-cluster-indicator-meta", cl$head_node)))
  })

  # --- Slurm tab (cluster filter + node table) -----------------------------

  observe({
    config_reload()  # rebuild choices when a cluster is added/renamed/removed
    cfg <- ksl_load_clusters()
    if (is.null(cfg$clusters) || length(cfg$clusters) == 0) return()
    # Slurm tab dropdown shows only Slurm-kind clusters; bare-metal groups excluded.
    slurm_clusters <- Filter(function(c) tolower(c$kind %||% "slurm") == "slurm", cfg$clusters)
    config_clusters <- vapply(slurm_clusters, function(c) c$name, character(1))
    config_clusters <- setdiff(config_clusters, c("unassigned", "unknown", ""))
    if (length(config_clusters) == 0) return()
    display_map <- setNames(
      vapply(slurm_clusters, function(c) c$public_name, character(1)),
      vapply(slurm_clusters, function(c) c$name, character(1)))
    display_names <- sapply(config_clusters, function(c) {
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
    cfg <- ksl_load_clusters()
    slurm_clusters <- Filter(function(c) tolower(c$kind %||% "slurm") == "slurm", cfg$clusters)
    allowed_display <- vapply(slurm_clusters, function(c) c$public_name, "")
    rows <- lapply(data$nodes, function(n) {
      cluster <- n$cluster
      # Compare against display name since dropdown values are display names
      cluster_disp <- ksl_cluster_display(cluster)
      # Unsigned / no-cluster / unassigned nodes are not shown in the Slurm tab.
      if (identical(tolower(cluster), "unassigned")) return(NULL)
      if (!(cluster_disp %in% allowed_display)) return(NULL)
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
        Memory    = ksl_fmt_num(sl$memory_total_mb, "MB", 0),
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
    config_reload()  # refresh when cluster colors are edited
    frame <- slurm_frame()
    if (is.null(frame)) return(NULL)
    cfg <- ksl_load_clusters()
    # Build a display-name -> color map for the Cluster column
    cluster_colors <- sapply(cfg$clusters, function(cl) {
      cc <- if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else ksl_cluster_color(cl$name)
      cc
    })
    names(cluster_colors) <- sapply(cfg$clusters, function(cl) cl$public_name)
    frame$Cluster <- vapply(frame$Cluster, function(x) {
      cc <- if (x %in% names(cluster_colors)) cluster_colors[[x]] else "#4A5160"
      as.character(span(class = "ksl-table-cluster-badge",
        style = sprintf("background:%s;border-color:%s", cc, cc), x))
    }, "")
    frame$Slurm <- vapply(frame$Slurm, function(x)
      as.character(ksl_pill(x, ksl_status_kind(x))), "")
    frame$Base <- vapply(frame$Base, function(x)
      as.character(ksl_pill(x, ksl_status_kind(x))), "")
    frame$Flags <- vapply(frame$Flags, function(x)
      if (identical(x, "\u2014")) "" else as.character(ksl_pill(x, "neutral")), "")
    frame$Partition <- vapply(frame$Partition, function(x)
      if (identical(x, "\u2014")) "" else as.character(ksl_pill(x, "neutral")), "")
    frame$Jobs <- vapply(frame$Jobs, function(x)
      as.character(ksl_pill(sprintf("%s JOBS", x), if (x != "0") "neutral" else "muted")), "")
    dt <- DT::datatable(frame, rownames = FALSE, selection = "none",
      options = list(
        pageLength = 25, scrollX = TRUE,
        order = list(list(0, "asc")),
        stateSave = TRUE,
        columnDefs = list(list(targets = "_all", className = "dt-head-left")),
        dom = "lfrtip"
      ),
      class = "compact stripe hover",
      escape = FALSE)
    # Cluster color is shown as a dot indicator above the table, not as
    # cell-level borders/backgrounds. Node-state colors remain independent.
    dt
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
      events <- ksl_sel_events(sel)
      if (length(events) == 0) next
      for (e in events) {
        if (!is.list(e)) next
        sev <- ksl_or_dash(e[["severity"]], "Info")
        if (is.null(sev) || !nzchar(sev)) sev <- "Info"
        if (sev == "Informational") sev <- "Info"
        ts <- if (is.null(e[["timestamp"]])) "" else as.character(e[["timestamp"]])
        sensor <- if (is.null(e[["sensor"]])) "" else as.character(e[["sensor"]])
        desc <- if (is.null(e[["description"]])) "" else as.character(e[["description"]])
        # Skip SEL clear/reset audit entries. They are generated by the
        # Clear All action on every node and are not hardware faults. Sensor
        # labels vary between BMC firmware (for example, "Event Logging
        # Disabled SEL"), so match the reset/clear description itself rather
        # than requiring one exact sensor spelling.
        if (grepl("log[[:space:]]+area[[:space:]]+(reset|cleared)|sel[[:space:]]+(reset|cleared)",
                  desc, ignore.case = TRUE)) next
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
    err_file <- file.path(tempdir(), sprintf("ksl-issues-%s.err", stamp))
    pidfile <- file.path(tempdir(), sprintf("ksl-issues-%s.pid", stamp))
    app_dir <- ksl_site()$app_dir
    cmd <- sprintf("%s %s", shQuote(file.path(app_dir, "bin", "ksl-sel-live")), args)
    if (!ksl_start_background(cmd, out_file, err_file, pidfile)) {
      issues_job_status("Failed to start SEL collection")
      return()
    }
    issues_job_pidfile(pidfile)
    issues_job_status(label)
  }

  observeEvent(input$issues_refresh_btn, {
    start_issues_job("", "Collecting SEL from all nodes (live)...")
  }, ignoreInit = TRUE)

  observeEvent(input$issues_clear_btn, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    ksl_audit_log("sel_clear_all", target = "all", result = "initiated",
                  actor = "user", session_id = session_id)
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

  # --- node power control (IPMI via the COPS management node) ------------------------------

  # --- Consol: power and maintenance actions (in-tab confirmation) ----------

  power_result <- reactiveVal(NULL)
  power_running <- reactiveVal(FALSE)
  maint_result <- reactiveVal(NULL)
  maint_running <- reactiveVal(FALSE)
  pending_action <- reactiveVal(NULL)

  # --- SOL console session state --------------------------------------------
  # The tmux session is keyed on the NODE name (Proxmox-style detachable
  # sandbox).  The Shiny token is no longer used for session naming.
  sol_connected <- reactiveVal(FALSE)
  sol_error <- reactiveVal(NULL)
  sol_timer <- reactiveTimer(500)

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
    ksl_audit_log("power", target = node, reason = cmd, result = "initiated",
                  actor = "user", session_id = session_id)
    data <- ksl_cache_read()
    n <- if (!is.null(data)) data$nodes[[node]] else NULL
    allowed <- if (!is.null(n)) ksl_node_power_control_allowed(n) else ksl_is_head_node(node)
    if (!allowed) {
      power_result(list(ok = FALSE,
                        output = sprintf("IPMI power %s is not permitted for %s. Only head/infrastructure nodes, Slurm-drained nodes, or nodes with no running jobs may be power-cycled.",
                                         cmd, node)))
      return()
    }
    power_running(TRUE)
    power_result(NULL)
    on.exit(power_running(FALSE))
    res <- ksl_ipmi_power(node, cmd)
    power_result(res)
    # Optimistically update the drawer power state so the user sees the
    # expected state immediately, before the next collection refresh.
    if (res$ok) {
      nd <- node_data()
      if (!is.null(nd)) {
        nd$bmc$power_state <- if (cmd == "reset") "rebooting" else cmd
        node_data(nd)
      }
    }
  }

  do_maintain <- function(action) {
    node <- current_node()
    if (is.null(node)) {
      maint_result(list(ok = FALSE, output = "No node selected"))
      return()
    }
    if (ksl_is_head_node(node)) {
      maint_result(list(ok = FALSE, output = "Drain/resume is not permitted for head nodes"))
      return()
    }
    ksl_audit_log("slurm_maintain", target = node, reason = action,
                  result = "initiated", actor = "user",
                  session_id = session_id)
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
    # Optimistically update the Slurm state so the user sees the expected
    # state immediately, before the next Slurm collection refresh.
    if (res$ok) {
      nd <- node_data()
      if (!is.null(nd)) {
        nd$slurm$state <- if (action == "drain") "draining" else "resuming"
        node_data(nd)
      }
    }
  }

  # --- SOL console handlers -------------------------------------------------

  # When the selected node changes, just detach the view.  The tmux session
  # for the previous node stays alive (Proxmox-style detachable sandbox) and
  # can be reattached by reopening that node's drawer.
  observeEvent(current_node(), {
    sol_connected(FALSE)
    sol_error(NULL)
    # Auto-detect if a SOL session already exists for the new node and
    # reattach the view to it.
    new_node <- current_node()
    if (!is.null(new_node)) {
      sn <- ksl_sol_session_name(new_node)
      has <- try(system2("tmux", c("has-session", "-t", sn),
                         stdout = FALSE, stderr = FALSE, wait = TRUE),
                 silent = TRUE)
      if (!inherits(has, "try-error") && identical(as.integer(has), 0L)) {
        sol_connected(TRUE)
      }
    }
  }, ignoreNULL = TRUE, ignoreInit = TRUE)

  output$sol_console_ui <- renderUI({
    if (!isTRUE(sol_connected())) {
      if (!is.null(sol_error())) {
        div(class = "ksl-error", style = "margin-top:8px;",
            icon("exclamation-triangle"), " ", sol_error())
      } else {
        p(class = "ksl-sol-help",
          "Click \u201cOpen Console\u201d to start a SOL session in a detached terminal window.")
      }
    } else {
      div(class = "ksl-sol-status",
        ksl_pill("CONNECTED", "good"),
        actionButton("sol_disconnect", "Disconnect",
                     class = "btn btn-sm btn-danger"))
    }
  })

  # --- Detached terminal pop-up window (Proxmox-style) ---------------------
  #
  # The "Open Terminal Window" button opens a separate browser window that
  # displays the SOL console outside the main dashboard.  The parent Shiny
  # session remains the owner of the tmux session and sends captures to the
  # pop-up via a custom message.  The pop-up sends keyboard input back via
  # Shiny input values (sol_popup_send, sol_popup_key, sol_popup_disconnect).

  observeEvent(input$sol_open_window, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    node <- current_node()
    if (is.null(node)) {
      showNotification("No node selected", type = "error", duration = 3)
      return()
    }
    res <- tryCatch(ksl_console_start(node, "sol"),
                    error = function(e) list(error = conditionMessage(e)))
    if (!is.null(res$error)) {
      showNotification(res$error, type = "error", duration = 5)
      return()
    }
    session$sendCustomMessage("open_console_window", list(url = res$viewer_url, node = res$node, console_type = res$console_type))
    ksl_audit_log("sol_open", target = res$node, result = "initiated",
                  reason = res$session_id, actor = "user", session_id = session_id)
  })

  # Stream tmux captures to the pop-up window while connected.
  observe({
    sol_timer()
    if (!isTRUE(sol_connected())) return()
    node <- current_node()
    if (is.null(node)) return()
    text <- ksl_sol_capture(node)
    if (!is.null(text)) {
      session$sendCustomMessage("sol_update", text)
    }
  })

  # Handle input from the pop-up window: text send.
  # The pop-up appends |seq so Shiny detects repeated sends.
  observeEvent(input$sol_popup_send, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    raw <- ksl_or_dash(input$sol_popup_send, "")
    if (!nzchar(raw)) return()
    txt <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(txt)) return()
    ksl_sol_send(current_node(), txt, literal = TRUE)
  })

  # Handle input from the pop-up window: special keys.
  # The pop-up appends a unique sequence number (separated by |) so
  # that Shiny detects repeated identical keystrokes.  Strip it before use.
  observeEvent(input$sol_popup_key, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    raw <- ksl_or_dash(input$sol_popup_key, "")
    if (!nzchar(raw)) return()
    key <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(key)) return()
    literal <- key %in% c("~.")
    ksl_sol_send(current_node(), key, literal = literal)
  })

  # Handle power-control requests from the SOL console window.
  observeEvent(input$sol_popup_power, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    raw <- ksl_or_dash(input$sol_popup_power, "")
    if (!nzchar(raw)) return()
    cmd <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(cmd)) return()
    if (cmd %in% c("on", "off", "reset")) {
      pending_action(list(type = "power", cmd = cmd))
    }
  })

  # Handle input from the pop-up window: disconnect
  observeEvent(input$sol_popup_disconnect, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    node <- current_node()
    ksl_audit_log("sol_disconnect", target = ksl_or_dash(node, ""),
                  result = "initiated", actor = "user", session_id = session_id)
    sol_error(NULL)
    tryCatch(ksl_sol_stop(node), error = function(e) {
      ksl_audit_log("sol_disconnect", target = ksl_or_dash(node, ""),
                    result = paste("failed", conditionMessage(e)),
                    actor = "system", session_id = session_id)
      sol_error(conditionMessage(e))
    })
    ksl_console_remove_by_node_and_type(node, "sol")
    sol_connected(FALSE)
    session$sendCustomMessage("sol_close_window", "")
  })

  observeEvent(input$sol_disconnect, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    node <- current_node()
    ksl_audit_log("sol_disconnect", target = ksl_or_dash(node, ""),
                  result = "initiated", actor = "user", session_id = session_id)
    sol_error(NULL)
    tryCatch(ksl_sol_stop(node), error = function(e) {
      ksl_audit_log("sol_disconnect", target = ksl_or_dash(node, ""),
                    result = paste("failed", conditionMessage(e)),
                    actor = "system", session_id = session_id)
      sol_error(conditionMessage(e))
    })
    ksl_console_remove_by_node_and_type(node, "sol")
    sol_connected(FALSE)
    session$sendCustomMessage("sol_close_window", "")
  })

  # --- noVNC / iDRAC KVM ---------------------------------------------------

  observeEvent(input$open_kvm, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    node <- current_node()
    if (is.null(node)) {
      showNotification("No node selected", type = "error", duration = 3)
      return()
    }
    res <- tryCatch(ksl_console_start(node, "kvm"),
                    error = function(e) list(error = conditionMessage(e)))
    if (!is.null(res$error)) {
      showNotification(res$error, type = "error", duration = 5)
      return()
    }
    session$sendCustomMessage("open_console_window", list(url = res$viewer_url, node = res$node, console_type = res$console_type))
    ksl_audit_log("kvm_open", target = res$node, result = "initiated",
                  reason = res$session_id, actor = "user", session_id = session_id)
  })

  observeEvent(input$open_idrac, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    node <- current_node()
    if (is.null(node)) {
      showNotification("No node selected", type = "error", duration = 3)
      return()
    }
    res <- tryCatch(ksl_console_start(node, "idrac"),
                    error = function(e) list(error = conditionMessage(e)))
    if (!is.null(res$error)) {
      showNotification(res$error, type = "error", duration = 5)
      return()
    }
    session$sendCustomMessage("open_console_window", list(url = res$viewer_url, node = res$node, console_type = res$console_type))
    ksl_audit_log("idrac_open", target = res$node, result = "initiated",
                  reason = res$session_id, actor = "user", session_id = session_id)
  })

  # --- Console pop-up toolbar: power and disconnect -------------------------
  observeEvent(input$console_popup_power, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    parts <- strsplit(as.character(input$console_popup_power), "\\|", fixed = FALSE)[[1]]
    if (length(parts) < 3) {
      showNotification("Invalid console power request", type = "error", duration = 3)
      return()
    }
    node <- parts[1]
    cmd <- parts[2]
    ctype <- parts[3]
    res <- ksl_ipmi_power(node, cmd)
    showNotification(if (res$ok) paste(toupper(cmd), "sent to", node) else res$output,
                     type = if (res$ok) "default" else "error", duration = 5)
    ksl_audit_log("power", target = node, reason = cmd, result = if (res$ok) "ok" else "failed",
                  actor = "user", session_id = session_id)
    # Optimistically update the drawer for the same node.
    if (res$ok && identical(node, current_node())) {
      nd <- node_data()
      if (!is.null(nd)) {
        nd$bmc$power_state <- if (cmd == "reset") "rebooting" else cmd
        node_data(nd)
      }
    }
  })

  observeEvent(input$console_popup_disconnect, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    parts <- strsplit(as.character(input$console_popup_disconnect), "\\|", fixed = FALSE)[[1]]
    if (length(parts) < 2) {
      showNotification("Invalid disconnect request", type = "error", duration = 3)
      return()
    }
    node <- parts[1]
    ctype <- parts[2]
    res <- tryCatch(ksl_console_remove_by_node_and_type(node, ctype),
                    error = function(e) conditionMessage(e))
    if (is.character(res)) {
      showNotification(res, type = "error", duration = 5)
    } else {
      showNotification("Disconnected", type = "default", duration = 3)
    }
    ksl_audit_log("console_disconnect", target = node, result = "initiated",
                  reason = ctype, actor = "user", session_id = session_id)
  })

  # --- SSH Terminal (detached pop-up, same pattern as SOL) ------------------

  ssh_term_connected <- reactiveVal(FALSE)
  ssh_term_timer <- reactiveTimer(500)

  observeEvent(input$sol_open_ssh, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    node <- current_node()
    if (is.null(node)) {
      showNotification("No node selected", type = "error", duration = 3)
      return()
    }
    res <- tryCatch(ksl_console_start(node, "ssh"),
                    error = function(e) list(error = conditionMessage(e)))
    if (!is.null(res$error)) {
      showNotification(res$error, type = "error", duration = 5)
      return()
    }
    session$sendCustomMessage("open_console_window", list(url = res$viewer_url, node = res$node, console_type = res$console_type))
    ksl_audit_log("ssh_open", target = res$node, result = "initiated",
                  reason = res$session_id, actor = "user", session_id = session_id)
  })

  # Stream SSH terminal captures to the pop-up window.
  observe({
    ssh_term_timer()
    if (!isTRUE(ssh_term_connected())) return()
    node <- current_node()
    if (is.null(node)) return()
    text <- ksl_ssh_term_capture(node)
    if (!is.null(text)) {
      session$sendCustomMessage("ssh_update", text)
    }
  })

  observeEvent(input$ssh_popup_send, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    raw <- ksl_or_dash(input$ssh_popup_send, "")
    if (!nzchar(raw)) return()
    txt <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(txt)) return()
    ksl_ssh_term_send(current_node(), txt, literal = TRUE)
  })

  observeEvent(input$ssh_popup_key, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    raw <- ksl_or_dash(input$ssh_popup_key, "")
    if (!nzchar(raw)) return()
    key <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(key)) return()
    ksl_ssh_term_send(current_node(), key, literal = FALSE)
  })

  observeEvent(input$ssh_popup_disconnect, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    node <- current_node()
    ksl_audit_log("ssh_term_disconnect", target = ksl_or_dash(node, ""),
                  result = "initiated", actor = "user", session_id = session_id)
    ksl_ssh_term_stop(node)
    ksl_console_remove_by_node_and_type(node, "ssh")
    ssh_term_connected(FALSE)
    session$sendCustomMessage("ssh_close_window", "")
  })

  # On Shiny session end, do NOT kill the tmux session — it is detachable.
  session$onSessionEnded(function() {
    sol_connected(FALSE)
    ssh_term_connected(FALSE)
  })

  observeEvent(input$confirm_action, {
    act <- pending_action()
    if (is.null(act)) return()
    required_role <- if (act$type == "power") "admin" else "operator"
    if (!ksl_guard(authenticated, session_role, required_role, session)) {
      pending_action(NULL)
      return()
    }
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

  # --- global cluster state --------------------------------------------------

  config_reload <- reactiveVal(0)

  # Live color-scheme state for the settings page (themes + preview colours).
  cfg_color_state <- do.call(reactiveValues, ksl_load_color_scheme(KSL_CLUSTERS_CFG))

  # Notification configuration and persistent store.
  ksl_load_notification_config()
  ksl_load_cron_jobs()
  ksl_notify_init_db()

  # Trigger used to re-render the colour settings UI after theme/reset changes
  # without disturbing manual colour edits.
  cfg_color_preview_trigger <- reactiveVal(0)

  # Single authoritative selected cluster. Identity keys are lowercase;
  # "all" means no cluster filter.
  selected_cluster <- reactiveVal("all")

  # --- config page ----------------------------------------------------------

  # Build inventory export text from current racks.csv + bmc_map.txt + snapshot
  inventory_export_text <- reactive({
    config_reload()  # refresh when config changes
    layout_trigger()  # refresh when rack layout changes
    racks_path <- ksl_racks_path()
    if (!file.exists(racks_path)) return("")
    # Use the merged snapshot nodes (already in memory) instead of reading
    # individual per-node JSON files from disk.
    snap <- isolate(raw_snapshot())
    node_hosts <- if (!is.null(snap) && !is.null(snap$nodes)) snap$nodes else list()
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
    # Default BMC user from configured credentials
    cfg <- ksl_load_clusters()
    creds_file <- if (!is.null(cfg$ipmi) && !is.null(cfg$ipmi$creds_file)) cfg$ipmi$creds_file else KSL_BMC_CREDS
    bmc_user_default <- if (file.exists(creds_file)) {
      tryCatch({
        c <- jsonlite::fromJSON(creds_file, simplifyVector = FALSE)
        if (!is.null(c$username) && nzchar(c$username)) c$username else "root"
      }, error = function(e) "root")
    } else "root"

    lines <- readLines(racks_path, warn = FALSE)
    header <- "HOSTNAME,RACK,RU,HEIGHT,TYPE,CLUSTER,HIGH-BW,LOW-BW,SSH-HOST,BMC IP,BMC USER,BMC Check"
    exported <- c(exported, header)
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
        ssh_host <- if (!is.null(host_rec$ssh_host)) as.character(host_rec$ssh_host) else high_bw
        ipmi_ip <- host_rec$ipmi_ip
      } else {
        # Fallback: derive from name pattern
        high_bw <- device
        low_bw <- device
        ssh_host <- device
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
      # BMC user/check come from the fetch result, otherwise leave blank/fail
      bmc_user <- if (!is.null(host_rec) && !is.null(host_rec$bmc_user)) as.character(host_rec$bmc_user) else ""
      bmc_check <- if (!is.null(host_rec) && !is.null(host_rec$bmc_check)) as.character(host_rec$bmc_check) else ""
      exported <- c(exported, sprintf("%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s",
        device, rack, ru, height, dev_type, cluster, high_bw, low_bw, ssh_host, ipmi_ip, bmc_user,
        bmc_check))
    }
    paste(exported, collapse = "\n")
  })

  output$config_view <- renderUI({
    config_reload()
    cfg <- ksl_load_clusters()

    # Configured cluster / hardware group rows
    cluster_rows <- lapply(cfg$clusters, function(cl) {
      cl_color <- if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else "#4A5160"
      kind <- tolower(cl$kind %||% "slurm")
      type_label <- if (kind == "none") "Bare Metal" else "Slurm"
      head_label <- if (kind == "none") "—" else cl$head_node %||% "—"
      tags$tr(
        tags$td(span(class = "ksl-cluster-name", cl$public_name)),
        tags$td(class = "ksl-muted", cl$name),
        tags$td(type_label),
        tags$td(head_label),
        tags$td(span(class = "ksl-color-swatch",
                     style = sprintf("display:inline-block; width:28px; height:18px; background:%s; border:1px solid #555; border-radius:3px; vertical-align:middle; box-shadow: 0 0 4px %s55;", cl_color, cl_color))),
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
        tags$td(colspan = 6, class = "ksl-muted",
                style = "text-align:center; padding:16px;",
                "No hardware chassis groups configured. Click Add Group to get started.")))
    }

    tagList(
      tabsetPanel(id = "config_tabs", type = "tabs",
        tabPanel("Auth Status", ksl_auth_config_ui()),
        tabPanel("Users & Access", ksl_user_access_ui()),
        tabPanel("Notifications", ksl_notify_config_ui()),
        tabPanel("Cron Jobs", ksl_cron_config_ui()),
        tabPanel("Infrastructure", tagList(
          # --- Step 1: Out-of-Band IPMI ---
          ksl_section("Step 1: Out-of-Band IPMI",
            div(class = "ksl-muted",
                paste0("ipmitool runs locally on ", ksl_site()$mgmt, " (direct BMC subnet access)")),
            br(),
            ksl_kv("IPMI execution",
              tagList(strong("local (this host)"),
                div(class = "ksl-muted",
                  paste0(ksl_site()$mgmt, " has direct bare-metal ipmitool access to BMC subnets. "),
                  "ipmitool runs directly on this host; no jumphost or SSH-to-self."))),
            ksl_kv("Interface", cfg$ipmi$interface),
            ksl_kv("Credentials file", cfg$ipmi$creds_file),
            ksl_kv("Timeout", sprintf("%ss", cfg$ipmi$timeout_s)),
            ksl_kv("Parallel workers", cfg$ipmi$max_workers),
            ksl_kv("BMC map file", cfg$bmc_map_file),
            br(),
            actionButton("cfg_edit_ipmi", "Edit IPMI Settings",
                         class = "btn btn-sm btn-default"),
            uiOutput("cfg_ipmi_form"),
            br()
          ),

          # --- Step 2: Hardware Chassis Groups ---
          ksl_section("Step 2: Hardware Chassis Groups",
            tags$table(class = "ksl-table",
              tags$thead(tags$tr(
                tags$th("Display Name"), tags$th("Group Name"),
                tags$th("Type"), tags$th("Head / Access"),
                tags$th("Color"), tags$th("Actions"))),
              tags$tbody(cluster_rows)
            ),
            br(),
            div(class = "ksl-toolbar-left",
              actionButton("cfg_add_cluster", "Add Group",
                           class = "btn btn-sm btn-success"),
              actionButton("cfg_initiate", "FETCH DATA",
                           icon = icon("sync"), class = "btn btn-sm btn-primary")
            ),
            uiOutput("cfg_fetch_progress"),
            uiOutput("cfg_cluster_form")
          )
        )),

        # --- Step 3: Color scheme ------------------------------------------------
        tabPanel("Color Scheme",
          ksl_section("Color Scheme",
            div(class = "ksl-muted",
                "Choose a palette theme for each category and metric. ",
                "Individual colours can be edited; any change from the preset marks the section as Custom. ",
                "Preview updates immediately; Save applies the scheme across the whole app."),
            br(),
            uiOutput("cfg_color_scheme")
          )
        ),

        # --- Step 4: Documentation ------------------------------------------------
        tabPanel("Documentation",
          ksl_section("Documentation",
            uiOutput("docs_view")
          )
        )
      )
    )
  })

  # --- Auth & Users config outputs -------------------------------------------

  output$auth_status_summary <- renderUI({
    if (!isTRUE(authenticated())) return(NULL)
    div(
      p(strong("Identity Source: "), "Linux / SSSD (READ ONLY)"),
      p(strong("Authentication Mode: "), ksl_auth_mode()),
      p(strong("Your User: "), session_user()),
      p(strong("Your Role: "), session_role()),
      p(strong("Your Capabilities: "), paste(session_capabilities(), collapse = ", "))
    )
  })

  output$auth_mail_summary <- renderUI({
    if (!isTRUE(authenticated())) return(NULL)
    d <- ksl_discover_mail()
    div(
      p(strong("Detected Transport: "), d$transport),
      p(strong("Ready: "), if (d$ready) "Yes" else "No"),
      p(strong("Reason: "), d$reason),
      p(strong("COPS Mail Access: "), "READ ONLY")
    )
  })

  output$auth_audit_filters <- renderUI({
    if (!isTRUE(authenticated()) || !ksl_user_has_capability(session_user(), "auth:audit:view")) return(NULL)
    fluidRow(
      column(4, textInput("auth_audit_user", "User", value = "")),
      column(4, textInput("auth_audit_event", "Event", value = "")),
      column(4, actionButton("auth_audit_refresh", "Refresh", class = "btn btn-sm"))
    )
  })

  output$auth_audit_table <- DT::renderDT({
    if (!isTRUE(authenticated()) || !ksl_user_has_capability(session_user(), "auth:audit:view")) return(NULL)
    input$auth_audit_refresh
    df <- ksl_auth_audit_query(input$auth_audit_user, input$auth_audit_event, limit = 1000L)
    DT::datatable(df, options = list(pageLength = 25, order = list(list(0, "desc"))))
  })

  # --- Users & Access admin --------------------------------------------------

  auth_user_search_rv <- reactiveVal("")
  auth_user_detail_rv <- reactiveVal(NULL)

  observeEvent(input$auth_user_search_btn, {
    auth_user_search_rv(input$auth_user_search)
  })
  observeEvent(input$auth_user_refresh, {
    auth_user_search_rv(input$auth_user_search)
  })

  output$auth_user_table <- DT::renderDT({
    if (!isTRUE(authenticated()) || !ksl_user_has_capability(session_user(), "auth:users:view")) return(NULL)
    q <- isolate(auth_user_search_rv())
    df <- ksl_user_access_search(q, limit = 100L)
    if (nrow(df) == 0) df <- data.frame(username = character(), state = character(),
                                         updated_at = character(), stringsAsFactors = FALSE)
    DT::datatable(df[, c("username", "state", "updated_at", "updated_by"), drop = FALSE],
                  selection = "single", options = list(pageLength = 10))
  })

  observeEvent(input$auth_user_table_rows_selected, {
    if (!isTRUE(authenticated())) return()
    df <- ksl_user_access_search(isolate(auth_user_search_rv()), limit = 100L)
    idx <- input$auth_user_table_rows_selected
    if (length(idx) == 1 && idx <= nrow(df)) {
      auth_user_detail_rv(as.list(df[idx, ]))
    } else {
      auth_user_detail_rv(NULL)
    }
  })

  output$auth_user_detail <- renderUI({
    d <- auth_user_detail_rv()
    if (is.null(d)) return(p("Select a user."))
    u <- as.character(d$username)
    exists <- ksl_server_user_exists(u)
    state <- ksl_user_access_state(u)
    groups <- paste(ksl_get_server_groups(u), collapse = ", ")
    sessions <- ksl_session_count(u)

    tagList(
      h4(u),
      p(strong("Linux account: "), if (exists) "Found" else "Not found"),
      p(strong("COPS Access: "), state),
      p(strong("Groups: "), if (nzchar(groups)) groups else "-"),
      p(strong("Active Sessions: "), sessions),
      if (ksl_user_has_capability(session_user(), "auth:users:manage")) {
        tagList(
          textInput("auth_user_reason", "Reason", value = "", placeholder = "Reason for change"),
          if (state != "ALLOWED") actionButton("auth_user_allow", "Allow User", class = "btn btn-success") else NULL,
          if (state != "BANNED") actionButton("auth_user_ban",   "Ban User",   class = "btn btn-danger") else NULL,
          actionButton("auth_user_revoke", "Revoke All Sessions", class = "btn btn-warning")
        )
      } else NULL
    )
  })

  observeEvent(input$auth_user_allow, {
    if (!isTRUE(authenticated()) || !ksl_user_has_capability(session_user(), "auth:users:manage")) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    ksl_user_allow(u, actor = session_user(), reason = input$auth_user_reason)
    if (ksl_server_user_exists(u) && !ksl_totp_is_enrolled(u)) {
      token <- tryCatch(
        ksl_enrollment_token_create(u, purpose = "enrollment", actor = session_user()),
        error = function(e) NULL
      )
      if (!is.null(token)) {
        showNotification(paste("Allowed", u, "and sent enrollment email"), type = "message", session = session)
      } else {
        showNotification(paste("Allowed", u, "but enrollment email failed"), type = "warning", session = session)
      }
    } else {
      showNotification(paste("Allowed", u), type = "message", session = session)
    }
    auth_user_detail_rv(NULL)
  })

  observeEvent(input$auth_user_ban, {
    if (!isTRUE(authenticated()) || !ksl_user_has_capability(session_user(), "auth:users:manage")) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    ksl_user_ban(u, actor = session_user(), reason = input$auth_user_reason)
    showNotification(paste("Banned", u, "and revoked sessions"), type = "message", session = session)
    auth_user_detail_rv(NULL)
  })

  observeEvent(input$auth_user_revoke, {
    if (!isTRUE(authenticated()) || !ksl_user_has_capability(session_user(), "auth:sessions:revoke")) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    ksl_session_revoke_all_user(u, "admin_ui")
    showNotification(paste("Revoked sessions for", u), type = "message", session = session)
    auth_user_detail_rv(NULL)
  })

  # --- Color scheme editor ---------------------------------------------------

  ksl_color_input_id <- function(section, name) {
    paste0("cfg_color_", section, "_", gsub("[^A-Za-z0-9]+", "_", name, perl = TRUE))
  }

  ksl_cfg_theme_input_id  <- function(section) paste0("cfg_theme_", section)
  ksl_cfg_metric_theme_id <- function(mode)  paste0("cfg_metric_theme_", mode)
  ksl_cfg_reset_section_id <- function(section) paste0("cfg_color_reset_", section)
  ksl_cfg_reset_metric_id  <- function(mode)  paste0("cfg_color_reset_metric_", mode)

  ksl_cfg_color_values <- function(section, defaults) {
    saved <- as.list(isolate(cfg_color_state[[section]]$colors))
    vals <- sapply(names(defaults), function(state) {
      id <- ksl_color_input_id(section, state)
      hex <- input[[paste0(id, "_hex")]]
      col <- input[[id]]
      if (!is.null(hex) && length(hex) > 0 && nzchar(trimws(as.character(hex[1])))) {
        val <- as.character(hex[1])
      } else if (!is.null(col) && length(col) > 0) {
        val <- as.character(col[1])
      } else {
        return(if (!is.null(saved[[state]])) saved[[state]] else defaults[[state]])
      }
      val <- toupper(trimws(val))
      fallback <- if (!is.null(saved[[state]])) saved[[state]] else defaults[[state]]
      if (length(val) == 0 || is.na(val) || !grepl("^#[0-9A-F]{6}$", val)) val <- fallback
      val
    }, USE.NAMES = TRUE)
    as.list(vals)
  }

  ksl_cfg_metric_preview_style <- function(mode, theme) {
    stops <- ksl_metric_palette(mode, theme, n = 12)
    grad <- paste(stops, collapse = ", ")
    paste0("background: linear-gradient(90deg, ", grad, ");",
           "height: 20px; border-radius: 3px; border: 1px solid var(--ksl-border-2);",
           "margin-top: 10px; position: relative;")
  }

  output$cfg_color_scheme <- renderUI({
    config_reload()
    cfg_color_preview_trigger()
    if (!ksl_guard(authenticated, session_role, "admin", session)) {
      return(div(class = "ksl-muted", "Color scheme editing requires admin rights."))
    }

    cat_sections <- list(
      list(name = "slurm",      label = "Slurm states"),
      list(name = "health",     label = "Health states"),
      list(name = "node_types", label = "Node types")
    )

    metric_sections <- list(
      list(name = "cpu",         label = "CPU utilization"),
      list(name = "gpu",         label = "GPU utilization"),
      list(name = "temperature", label = "Temperature"),
      list(name = "power",       label = "Power")
    )

    tagList(
      tags$script(HTML(paste0(
        "$(document).on('input','.ksl-color-input',function(){",
        "  var h=this.id+'_hex'; var v=this.value.toUpperCase();",
        "  $('#'+h).val(v).trigger('input').trigger('change');",
        "  $(this).closest('.ksl-color-row').find('.ksl-color-swatch').css('background',v);",
        "  var p=this.getAttribute('data-preset');",
        "  if(p && v!==p){var s=this.getAttribute('data-section'); if(s){var t=$('#cfg_theme_'+s); if(t.val()!=='custom'){t.val('custom'); t.trigger('change');}}}",
        "});",
        "$(document).on('input','.ksl-color-hex',function(){",
        "  var c=this.id.replace(/_hex$/,'');",
        "  if(/^#[0-9A-Fa-f]{6}$/.test(this.value)){",
        "    var v=this.value.toUpperCase();",
        "    $('#'+c).val(v).trigger('input').trigger('change');",
        "    $('#'+c).closest('.ksl-color-row').find('.ksl-color-swatch').css('background',v);",
        "    var p=$('#'+c).attr('data-preset');",
        "    if(p && v!==p){var s=$('#'+c).attr('data-section'); if(s){var t=$('#cfg_theme_'+s); if(t.val()!=='custom'){t.val('custom'); t.trigger('change');}}}",
        "  }",
        "});"
      ))),

      lapply(cat_sections, function(sec) {
        theme <- isolate(cfg_color_state[[sec$name]]$theme)
        saved <- isolate(as.list(cfg_color_state[[sec$name]]$colors))
        defaults <- ksl_section_defaults(sec$name)
        current <- ksl_categorical_palette(sec$name, theme, saved)
        preset <- if (identical(theme, "custom")) current else ksl_categorical_palette(sec$name, theme, as.list(defaults))

        div(class = "ksl-color-section",
            div(class = "ksl-color-section-head",
                h4(sec$label),
                div(class = "ksl-color-section-controls",
                    tags$span(class = "ksl-color-theme-label", "Theme:"),
                    selectInput(inputId = ksl_cfg_theme_input_id(sec$name), label = NULL,
                                choices = KSL_CATEGORICAL_THEME_CHOICES,
                                selected = theme, width = "180px", selectize = FALSE),
                    actionButton(inputId = ksl_cfg_reset_section_id(sec$name), label = "Reset",
                                 class = "btn btn-sm btn-default")
                )
            ),
            div(class = "ksl-color-grid",
                lapply(names(current), function(state) {
                  id <- ksl_color_input_id(sec$name, state)
                  val <- toupper(current[[state]])
                  preset_val <- toupper(preset[[state]])
                  div(class = "ksl-color-row",
                      span(class = "ksl-color-row-label", state),
                      span(class = "ksl-color-swatch",
                           style = sprintf("display:inline-block;width:24px;height:18px;background:%s;border:1px solid #555;border-radius:3px;vertical-align:middle;", val)),
                      tags$input(id = id, type = "color", value = val,
                                 class = "ksl-color-input ksl-native-color",
                                 `data-section` = sec$name,
                                 `data-preset`  = preset_val,
                                 style = "width:40px;height:24px;padding:0;border:1px solid var(--ksl-border);"),
                      tags$input(id = paste0(id, "_hex"), type = "text", value = val,
                                 class = "shiny-input-text ksl-color-hex form-control",
                                 `data-section` = sec$name,
                                 `data-preset`  = preset_val,
                                 style = "width:90px;display:inline-block;font-family:var(--ksl-mono);font-size:11px;margin-left:6px;")
                  )
                })
            )
        )
      }),

      lapply(metric_sections, function(sec) {
        theme <- isolate(cfg_color_state$metrics[[sec$name]]$theme)
        div(class = "ksl-color-section",
            div(class = "ksl-color-section-head",
                h4(sec$label),
                div(class = "ksl-color-section-controls",
                    tags$span(class = "ksl-color-theme-label", "Theme:"),
                    selectInput(inputId = ksl_cfg_metric_theme_id(sec$name), label = NULL,
                                choices = KSL_METRIC_THEME_CHOICES[[sec$name]],
                                selected = theme, width = "180px", selectize = FALSE),
                    actionButton(inputId = ksl_cfg_reset_metric_id(sec$name), label = "Reset",
                                 class = "btn btn-sm btn-default")
                )
            ),
            div(class = "ksl-metric-preview", style = ksl_cfg_metric_preview_style(sec$name, theme),
                div(class = "ksl-metric-preview-label ksl-metric-preview-0", "0%"),
                div(class = "ksl-metric-preview-label ksl-metric-preview-100", "100%")
            )
        )
      }),

      br(),
      div(class = "ksl-toolbar-left",
          actionButton("cfg_color_save", "Save", class = "btn btn-sm btn-success"),
          actionButton("cfg_color_reset", "Reset to defaults", class = "btn btn-sm btn-danger")
      ),
      br()
    )
  })

  # --- Theme / Reset observers -------------------------------------------------

  # Categorical sections: theme dropdown sets the live preview.
  lapply(c("slurm", "health", "node_types"), function(section) {
    local({
      sec <- section
      observeEvent(input[[ksl_cfg_theme_input_id(sec)]], {
        theme <- input[[ksl_cfg_theme_input_id(sec)]]
        if (is.null(theme) || !nzchar(theme)) return()

        current <- isolate(cfg_color_state[[sec]]$theme)
        if (identical(theme, current)) {
          ksl_theme_log("theme dropdown ignored for ", sec, " (already ", theme, ")")
          return()
        }

        defaults <- as.list(ksl_section_defaults(sec))
        if (identical(theme, "custom")) {
          # Custom means "keep the currently displayed UI colours".
          # This is reached either when the user picks Custom explicitly or
          # when the JavaScript colour-input handler switches the dropdown to
          # Custom after a manual edit.
          cfg_color_state[[sec]]$theme <- "custom"
          cfg_color_state[[sec]]$colors <- ksl_cfg_color_values(sec, defaults)
          ksl_theme_log("set section ", sec, " to Custom from inputs")
        } else {
          # Apply a predefined preset.  Saved colours are intentionally ignored
          # so the theme always wins over any previous custom palette.
          new <- ksl_categorical_palette(sec, theme, NULL)
          cfg_color_state[[sec]]$theme <- theme
          cfg_color_state[[sec]]$colors <- as.list(new)[names(defaults)]
          ksl_theme_log("applied theme ", theme, " to section ", sec)
        }

        # Push the live palette into the runtime globals so the rack, node
        # drawer and topology update immediately.
        ksl_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # Metric sections: theme dropdown updates the live preview.
  lapply(KSL_METRIC_MODES, function(mode) {
    local({
      m <- mode
      observeEvent(input[[ksl_cfg_metric_theme_id(m)]], {
        theme <- input[[ksl_cfg_metric_theme_id(m)]]
        if (is.null(theme) || !nzchar(theme)) return()

        current <- isolate(cfg_color_state$metrics[[m]]$theme)
        if (identical(theme, current)) return()

        cfg_color_state$metrics[[m]]$theme <- theme
        ksl_theme_log("applied metric theme ", theme, " to ", m)
        ksl_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # Per-section reset buttons.
  lapply(c("slurm", "health", "node_types"), function(section) {
    local({
      sec <- section
      default_theme <- switch(sec,
                              slurm      = "cops_default",
                              health     = "semantic_dark",
                              node_types = "dark3")
      defaults <- ksl_section_defaults(sec)
      observeEvent(input[[ksl_cfg_reset_section_id(sec)]], {
        cfg_color_state[[sec]]$theme <- default_theme
        cfg_color_state[[sec]]$colors <- as.list(defaults)
        ksl_theme_log("reset section ", sec, " to default theme ", default_theme)
        ksl_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # Per-metric reset buttons.
  lapply(KSL_METRIC_MODES, function(mode) {
    local({
      m <- mode
      default_theme <- c(cpu = "viridis", gpu = "plasma",
                         temperature = "lajolla", power = "batlow")[[m]]
      observeEvent(input[[ksl_cfg_reset_metric_id(m)]], {
        cfg_color_state$metrics[[m]]$theme <- default_theme
        ksl_theme_log("reset metric ", m, " to default theme ", default_theme)
        ksl_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # --- Save / Global reset -----------------------------------------------------

  observeEvent(input$cfg_color_save, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()

    defaults <- list(
      slurm      = KSL_SLURM_DEFAULTS,
      health     = KSL_HEALTH_DEFAULTS,
      node_types = KSL_TYPE_DEFAULTS
    )

    # Merge the current UI values into the live state.
    # For predefined themes we keep the exact generated palette (the theme is
    # authoritative).  For custom themes we re-read the colour inputs so any
    # last-second edits are captured.
    for (sec in names(defaults)) {
      current_theme <- isolate(cfg_color_state[[sec]]$theme)
      cfg_color_state[[sec]]$theme <- current_theme
      cfg_color_state[[sec]]$colors <- if (identical(current_theme, "custom")) {
        ksl_cfg_color_values(sec, defaults[[sec]])
      } else {
        as.list(isolate(cfg_color_state[[sec]]$colors))
      }
    }

    for (m in KSL_METRIC_MODES) {
      cfg_color_state$metrics[[m]]$theme <- isolate(cfg_color_state$metrics[[m]]$theme)
    }

    scheme <- isolate(reactiveValuesToList(cfg_color_state))
    cfg <- ksl_load_clusters()
    cfg <- ksl_save_color_scheme(cfg, scheme)

    if (isTRUE(ksl_save_clusters(cfg))) {
      config_reload(config_reload() + 1)
      ksl_audit_log("color_scheme_update", result = "success",
                    actor = session_role(), session_id = session_id)
      showNotification("Color scheme saved", type = "message", duration = 3)
    } else {
      showNotification("Failed to save color scheme", type = "error", duration = 5)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_color_reset, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    defaults <- ksl_default_color_scheme()
    cfg_color_state$slurm      <- defaults$slurm
    cfg_color_state$health     <- defaults$health
    cfg_color_state$node_types <- defaults$node_types
    cfg_color_state$metrics    <- defaults$metrics
    ksl_theme_log("global reset to default color scheme")
    ksl_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
    cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)

    cfg <- ksl_load_clusters()
    cfg <- ksl_save_color_scheme(cfg, defaults)
    if (isTRUE(ksl_save_clusters(cfg))) {
      config_reload(config_reload() + 1)
      showNotification("Color scheme reset to defaults", type = "message", duration = 3)
    } else {
      showNotification("Failed to reset color scheme", type = "error", duration = 5)
    }
  }, ignoreInit = TRUE)

  # --- Notification controls -------------------------------------------------
  observeEvent(input$cfg_notify_test, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    ksl_notify_init_db(con)
    to <- KSL_NOTIFICATION_CFG$test_recipient
    dev_tag <- ksl_notify_dev_tag()
    subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "", "COPS administrator test email")
    body <- paste("This is a test message from the COPS notification system.",
                  "Transport:", ksl_discover_mail()$transport,
                  "Recipient:", to,
                  "COPS Cluster Operations", sep = "\n")
    ksl_notify_queue(to, "test_email", subject, body, con = con)
    ksl_notify_process_outbox(con = con)
    showNotification(paste0("Test email queued for ", ksl_site()$admin_email), type = "message", duration = 3)
    ksl_audit_log("notification_test", result = "queued", actor = session_role(),
                  session_id = session_id, target = to)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_notify_process, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    ksl_notify_process_outbox(limit = 100)
    showNotification("Outbox processed", type = "message", duration = 3)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_notify_weekly, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    weekly <- ksl_notify_weekly_report(send = FALSE)
    showNotification(sprintf("Weekly report dry-run: %d Critical, %d High, %d Recovered",
      weekly$critical, weekly$high, weekly$recovered), type = "message", duration = 6)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_notify_save, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()

    # Update the global in-memory config from the form inputs.
    KSL_NOTIFICATION_CFG$enabled <<- isTRUE(input$cfg_notify_enabled)
    KSL_NOTIFICATION_CFG$test_recipient <<- as.character(input$cfg_notify_test_recipient)[1]

    for (rule in names(KSL_NOTIFICATION_CFG$rules)) {
      val <- input[[paste0("cfg_notify_rule_", rule)]]
      if (!is.null(val)) KSL_NOTIFICATION_CFG$rules[[rule]]$enabled <<- isTRUE(val)
    }

    for (group in names(KSL_NOTIFICATION_CFG$groups)) {
      enabled <- input[[paste0("cfg_notify_group_", group, "_enabled")]]
      raw <- input[[paste0("cfg_notify_group_", group, "_recipients")]]
      recipients <- if (!is.null(raw) && nzchar(raw)) {
        v <- unlist(strsplit(raw, "\n", fixed = TRUE))
        v <- trimws(v)
        v <- v[nzchar(v)]
        as.list(v)
      } else {
        list()
      }
      KSL_NOTIFICATION_CFG$groups[[group]]$enabled <<- isTRUE(enabled)
      KSL_NOTIFICATION_CFG$groups[[group]]$recipients <<- recipients
    }

    if (ksl_save_notification_config(KSL_NOTIFICATION_CFG)) {
      config_reload(config_reload() + 1)
      showNotification("Notification settings saved", type = "message", duration = 3)
      ksl_audit_log("notification_config_save", actor = session_role(),
                    session_id = session_id, result = "success")
    } else {
      showNotification("Failed to save notification settings", type = "error", duration = 5)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_cron_add, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    name <- trimws(input$cfg_cron_name)
    if (!nzchar(name)) {
      showNotification("Cron job name is required", type = "error", duration = 3)
      return()
    }
    if (name %in% names(KSL_CRON_JOBS)) {
      showNotification("A cron job with that name already exists", type = "error", duration = 3)
      return()
    }
    cmd <- as.character(input$cfg_cron_command)[1]
    minute <- trimws(input$cfg_cron_minute)
    hour <- trimws(input$cfg_cron_hour)
    dow <- trimws(input$cfg_cron_dow)
    valid <- function(x) x == "*" || !is.na(suppressWarnings(as.integer(x)))
    if (!all(vapply(c(minute, hour, dow), valid, logical(1)))) {
      showNotification("Schedule fields must be * or an integer", type = "error", duration = 3)
      return()
    }
    KSL_CRON_JOBS[[name]] <<- list(
      enabled = TRUE,
      command = cmd,
      schedule = list(minute = minute, hour = hour, dow = dow)
    )
    if (ksl_save_cron_jobs(KSL_CRON_JOBS)) {
      config_reload(config_reload() + 1)
      showNotification("Cron job added", type = "message", duration = 3)
      ksl_audit_log("cron_job_add", actor = session_role(),
                    session_id = session_id, result = "success", target = name)
    } else {
      showNotification("Failed to save cron job", type = "error", duration = 3)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_cron_delete, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    name <- as.character(input$cfg_cron_delete_name)[1]
    if (!nzchar(name) || !(name %in% names(KSL_CRON_JOBS))) return()
    KSL_CRON_JOBS[[name]] <<- NULL
    if (ksl_save_cron_jobs(KSL_CRON_JOBS)) {
      config_reload(config_reload() + 1)
      showNotification("Cron job deleted", type = "message", duration = 3)
      ksl_audit_log("cron_job_delete", actor = session_role(),
                    session_id = session_id, result = "success", target = name)
    } else {
      showNotification("Failed to delete cron job", type = "error", duration = 3)
    }
  }, ignoreInit = TRUE)

  output$inventory_view <- renderUI({
    tagList(
      ksl_section("Inventory",
        div(class = "ksl-muted",
            "The inventory table below is the single source of truth for rack layout. ",
            "Edits overwrite the existing entry. Use Add to create a new row, ",
            "Edit to modify an existing row, or Bulk Edit to paste/replace all rows at once."),
        br(),
        # Action buttons + filters + pagination controls
        div(class = "ksl-toolbar-left",
          actionButton("cfg_inv_add", "Add Entry",
                       class = "btn btn-sm btn-success", icon = icon("plus")),
          actionButton("cfg_inv_bulk", "Bulk Edit / View All",
                       class = "btn btn-sm btn-default", icon = icon("list")),
          actionButton("cfg_inv_refresh", "Refresh",
                       class = "btn btn-sm btn-default", icon = icon("sync")),
          textInput("cfg_inv_search", "Search", value = "", width = "160px"),
          selectInput("cfg_inv_record_status", "Records",
                      choices = c("Complete records first" = "complete_first",
                                  "Complete only" = "complete_only",
                                  "Incomplete only" = "incomplete_only",
                                  "All" = "all"),
                      selected = "complete_first", width = "160px"),
          div(class = "ksl-inv-pager",
            actionButton("cfg_inv_prev", "", icon = icon("chevron-left"),
                         class = "btn btn-xs btn-default"),
            uiOutput("cfg_inv_page_label"),
            actionButton("cfg_inv_next", "", icon = icon("chevron-right"),
                         class = "btn btn-xs btn-default"),
            selectInput("cfg_inv_page_size", "Per page",
              choices = c(10, 25, 50, 100), selected = 10, width = "80px")
          )
        ),
        br(), br(),
        # Inventory field guide (matches the canonical CSV header exactly)
        div(class = "ksl-inventory-headers",
          paste(KSL_INVENTORY_DISPLAY, collapse = " | ")),
        br(),
        # Inventory table (rendered from racks.csv)
        uiOutput("cfg_inventory_table"),
        uiOutput("cfg_inventory_result")
      )
    )
  })

  # --- Config: add/edit cluster ---------------------------------------------

  observeEvent(input$cfg_add_cluster, {
    showModal(modalDialog(
      title = "Add Hardware Chassis Group",
      size = "s",
      easyClose = TRUE,
      tagList(
        textInput("cfg_cluster_public", "Display name",
                  placeholder = "e.g. Cluster A or Rack-A-Chassis", width = "240px"),
        selectInput("cfg_cluster_kind", "Group type",
                    choices = c("Slurm" = "slurm", "Bare Metal" = "none"),
                    selected = "slurm", width = "240px"),
        conditionalPanel(
          condition = "input.cfg_cluster_kind == 'slurm'",
          textInput("cfg_cluster_head", "Head node hostname",
                    placeholder = paste0("e.g. ", ksl_site()$slurm_head_example), width = "240px")
        ),
        textInput("cfg_cluster_ssh_user", "SSH username",
                  placeholder = "e.g. root (set up passwordless SSH manually)", width = "240px"),
        div(class = "form-group",
          tags$label(`for` = "cfg_cluster_color", "Cluster color"),
          tags$input(id = "cfg_cluster_color", type = "color", value = "#2F6E8F",
                     class = "ksl-native-color", title = "Choose group color",
                     oninput = "$('#cfg_cluster_color_hex').val(this.value.toUpperCase()).trigger('change');"),
          textInput("cfg_cluster_color_hex", NULL, value = "#2F6E8F", width = "120px"),
          div(class = "ksl-muted", "Custom color used by rack badges and group indicators.")
        ),
        div(class = "form-group",
          tags$label("Node naming convention"),
          div(class = "ksl-muted", "e.g. comp[ t ][number] or comp[number][ t ]"),
          textInput("cfg_cluster_naming_before", "Text before number",
                    value = "t", width = "100px"),
          textInput("cfg_cluster_naming_after", "Text after number",
                    value = "", width = "100px")
        ),
        conditionalPanel(
          condition = "input.cfg_cluster_kind == 'slurm'",
          div(class = "ksl-muted",
              "The app will SSH to the head node and discover the Slurm cluster name via scontrol/sinfo. ")
        ),
        conditionalPanel(
          condition = "input.cfg_cluster_kind != 'slurm'",
          div(class = "ksl-muted",
              paste0("Nodes in this hardware group must be reachable from ", ksl_site()$mgmt, " via SSH using the naming convention above. "))
        )
      ),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("cfg_cluster_save", "Add", class = "btn btn-success")
      )
    ))
  })

  observeEvent(input$cfg_cluster_save, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    public <- trimws(input$cfg_cluster_public)
    kind <- tolower(input$cfg_cluster_kind %||% "slurm")
    head <- tolower(trimws(input$cfg_cluster_head %||% ""))
    ssh_user <- trimws(input$cfg_cluster_ssh_user)
    cluster_color <- toupper(trimws(ksl_or_dash(input$cfg_cluster_color_hex, "#2F6E8F")))
    if (!grepl("^#[0-9A-F]{6}$", cluster_color)) cluster_color <- "#2F6E8F"
    if (!nzchar(public)) {
      showNotification("Display name is required", type = "error")
      return()
    }
    if (kind == "slurm" && !nzchar(head)) {
      showNotification("Head node hostname is required for Slurm groups", type = "error")
      return()
    }

    cfg <- ksl_load_clusters()
    name <- NULL
    if (kind == "slurm") {
      # Build SSH target with username if provided.
      # Passwordless SSH must be set up manually before adding a cluster.
      ssh_target <- head
      if (nzchar(ssh_user)) {
        ssh_target <- paste0(ssh_user, "@", head)
      }

      # Discover the Slurm cluster name via SSH.
      showNotification(sprintf("Discovering Slurm cluster on %s...", head),
                       type = "message", duration = 3)
      name <- tryCatch(
        system2("ssh", c("-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                          ssh_target,
                          "scontrol show config 2>/dev/null | grep -i ^ClusterName | awk '{print $3}'"),
                stdout = TRUE, stderr = TRUE, timeout = 15),
        error = function(e) character(0)
      )
      # Fallback: parse slurm.conf directly
      if (is.null(name) || length(name) == 0 || !nzchar(name[1])) {
        name <- tryCatch(
          system2("ssh", c("-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                            ssh_target,
                            "grep -rm1 ^ClusterName /etc/slurm/slurm.conf /etc/slurm/slurm.conf.d/ 2>/dev/null | head -1 | cut -d= -f2 | tr -d [:space:]"),
                  stdout = TRUE, stderr = TRUE, timeout = 15),
          error = function(e) character(0)
        )
      }
      if (is.null(name) || length(name) == 0 || !nzchar(name[1])) {
        showNotification(sprintf("No Slurm cluster found on %s. Add Slurm head nodes only. OOB management node is configured separately in the Out-of-Band IPMI section.", head),
                         type = "error", duration = 8)
        return()
      }
      name <- name[1]
    } else {
      # Hardware group: use the public name as the internal key
      name <- public
    }

    # Case-insensitive duplicate check
    if (ksl_cluster_exists(name, cfg)) {
      showNotification(sprintf("Group '%s' already configured (case-insensitive match)", name),
                       type = "error", duration = 5)
      return()
    }
    cfg$clusters <- c(cfg$clusters, list(list(
      name = name,
      public_name = public,
      kind = kind,
      head_node = if (kind == "slurm") head else "",
      ssh_username = ssh_user,
      slurm_partitions = list(),
      color = cluster_color,
      naming = list(
        before = as.character(trimws(input$cfg_cluster_naming_before)),
        after = as.character(trimws(input$cfg_cluster_naming_after))
      )
    )))
    ksl_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    ksl_audit_log("cluster_add", target = name, reason = public,
                  result = "success", actor = "user", session_id = session_id)
    showNotification(sprintf("Added %s '%s' (display: %s).",
                             if (kind == "slurm") "cluster" else "hardware group", name, public),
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
            title = sprintf("Edit Group: %s", cl$public_name),
            size = "s",
            easyClose = TRUE,
            tagList(
              div(class = "ksl-muted",
                  sprintf("Group name: %s", cl_name)),
              textInput("cfg_edit_public", "Display name (front end)",
                        value = cl$public_name, width = "200px"),
              selectInput("cfg_edit_kind", "Group type",
                          choices = c("Slurm" = "slurm", "Bare Metal" = "none"),
                          selected = tolower(cl$kind %||% "slurm"), width = "200px"),
              conditionalPanel(
                condition = "input.cfg_edit_kind == 'slurm'",
                textInput("cfg_edit_head", "Head node hostname",
                          value = cl$head_node %||% "", width = "200px")
              ),
              textInput("cfg_edit_ssh_user", "SSH username",
                        value = if (!is.null(cl$ssh_username)) cl$ssh_username else "",
                        width = "200px"),
              div(class = "form-group",
                tags$label(`for` = "cfg_edit_color", "Cluster color"),
                div(class = "ksl-color-picker",
                  tags$input(id = "cfg_edit_color", type = "color",
                    value = if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else "#2F6E8F",
                    class = "ksl-native-color", title = "Choose cluster color",
                    oninput = "$('#cfg_edit_color_hex').val(this.value.toUpperCase()).trigger('change');"),
                  textInput("cfg_edit_color_hex", NULL,
                    value = if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) toupper(cl$color[1]) else "#2F6E8F",
                    width = "120px"),
                  span(class = "ksl-muted", "Applied immediately after Save.")
                )
              ),
              div(class = "form-group",
                tags$label("Node naming convention"),
                div(class = "ksl-muted", "e.g. comp[ t ][number] or comp[number][ t ]"),
                textInput("cfg_edit_naming_before", "Text before number",
                          value = if (!is.null(cl$naming) && !is.null(cl$naming$before)) cl$naming$before else if (!is.null(cl$naming) && !is.null(cl$naming$insert)) cl$naming$insert else if (!is.null(cl$naming) && identical(cl$naming$mode, "insert_t")) "t" else "",
                          width = "100px"),
                textInput("cfg_edit_naming_after", "Text after number",
                          value = if (!is.null(cl$naming) && !is.null(cl$naming$after)) cl$naming$after else "",
                          width = "100px")
              ),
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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    old_name <- session$userData$cfg_editing
    new_public <- trimws(input$cfg_edit_public)
    new_kind <- tolower(input$cfg_edit_kind %||% "slurm")
    new_head <- tolower(trimws(input$cfg_edit_head %||% ""))
    new_ssh_user <- trimws(input$cfg_edit_ssh_user)
    new_color <- toupper(trimws(ksl_or_dash(input$cfg_edit_color_hex, "#2F6E8F")))
    if (!grepl("^#[0-9A-F]{6}$", new_color)) {
      showNotification("Choose a valid group color", type = "error")
      return()
    }
    if (!nzchar(new_public)) {
      showNotification("Display name is required", type = "error")
      return()
    }
    if (new_kind == "slurm" && !nzchar(new_head)) {
      showNotification("Head node hostname is required for Slurm groups", type = "error")
      return()
    }
    cfg <- ksl_load_clusters()
    for (i in seq_along(cfg$clusters)) {
      if (ksl_cluster_identity(cfg$clusters[[i]]$name) == ksl_cluster_identity(old_name)) {
        cfg$clusters[[i]]$public_name <- new_public
        cfg$clusters[[i]]$kind <- new_kind
        if (new_kind == "slurm") {
          cfg$clusters[[i]]$head_node <- new_head
        } else {
          cfg$clusters[[i]]$head_node <- ""
        }
        cfg$clusters[[i]]$ssh_username <- new_ssh_user
        cfg$clusters[[i]]$color <- new_color
        cfg$clusters[[i]]$naming <- list(
          before = as.character(trimws(input$cfg_edit_naming_before)),
          after = as.character(trimws(input$cfg_edit_naming_after))
        )
        if (new_kind == "none") {
          # For hardware groups the internal key follows the public name
          cfg$clusters[[i]]$name <- new_public
        }
        break
      }
    }
    ksl_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    ksl_audit_log("cluster_edit", target = old_name, reason = new_public,
                  result = "success", actor = "user", session_id = session_id)
    showNotification(sprintf("Updated %s '%s' (display: %s)",
                             if (new_kind == "slurm") "cluster" else "group", old_name, new_public),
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
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    cl_name <- session$userData$cfg_removing
    cfg <- ksl_load_clusters()
    cfg$clusters <- Filter(function(c) ksl_cluster_identity(c$name) != ksl_cluster_identity(cl_name),
                           cfg$clusters)
    ksl_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    # Clean up cached Slurm data for this cluster so it disappears immediately
    collection_dir <- file.path(ksl_site()$cache_dir, "collection")
    tryCatch({
      # Remove cluster file (try exact name, then case-insensitive search)
      cl_file <- file.path(collection_dir, "cluster", paste0(cl_name, ".json"))
      if (!file.exists(cl_file)) {
        # Case-insensitive search
        cl_dir <- file.path(collection_dir, "cluster")
        if (dir.exists(cl_dir)) {
          candidates <- list.files(cl_dir, pattern = "\\.json$", full.names = TRUE)
          for (cand in candidates) {
            if (tolower(basename(cand)) == tolower(paste0(cl_name, ".json"))) {
              unlink(cand)
              break
            }
          }
        }
      } else {
        unlink(cl_file)
      }
      # Remove node files belonging to this cluster
      node_dir <- file.path(collection_dir, "slurm_nodes")
      if (dir.exists(node_dir)) {
        node_files <- list.files(node_dir, pattern = "\\.json$", full.names = TRUE)
        for (nf in node_files) {
          tryCatch({
            content <- jsonlite::fromJSON(readLines(nf, warn = FALSE),
                                          simplifyVector = FALSE)
            if (!is.null(content$cluster) &&
                tolower(content$cluster) == tolower(cl_name)) {
              unlink(nf)
            }
          }, error = function(e) NULL)
        }
      }
    }, error = function(e) NULL)
    # Re-merge so the snapshot reflects the removal
    tryCatch(ksl_cache_refresh_now(), error = function(e) NULL)
    ksl_audit_log("cluster_remove", target = cl_name, result = "success",
                  actor = "user", session_id = session_id)
    showNotification(sprintf("Removed cluster '%s' — Slurm data cleaned up.", cl_name),
                     type = "message", duration = 3)
  })

  # --- Initiate: step-by-step checklist with live progress -----------------
  initiate_steps <- reactiveVal(list())
  initiate_running <- reactiveVal(FALSE)

  initiate_step_update <- function(step_id, status, detail = "") {
    steps <- initiate_steps()
    for (i in seq_along(steps)) {
      if (steps[[i]]$id == step_id) {
        steps[[i]]$status <- status
        steps[[i]]$detail <- detail
        break
      }
    }
    initiate_steps(steps)
  }

  output$cfg_initiate_checklist <- renderUI({
    steps <- initiate_steps()
    if (length(steps) == 0) return(NULL)
    items <- lapply(steps, function(s) {
      icon_map <- list(
        pending = icon("circle", class = "ksl-step-pending"),
        running = icon("spinner", class = "ksl-step-running fa-spin"),
        ok = icon("check-circle", class = "ksl-step-ok"),
        fail = icon("times-circle", class = "ksl-step-fail"),
        skip = icon("minus-circle", class = "ksl-step-skip")
      )
      ic <- icon_map[[s$status]]
      if (is.null(ic)) ic <- icon_map[["pending"]]
      cls <- paste0("ksl-checklist-item ksl-checklist-", s$status)
      tagList(
        tags$div(class = cls,
          ic,
          tags$span(class = "ksl-checklist-label", s$label),
          if (nzchar(s$detail)) tags$span(class = "ksl-checklist-detail", s$detail)
        )
      )
    })
    div(class = "ksl-checklist", items)
  })

  observeEvent(input$cfg_initiate, {
    if (!ksl_guard(authenticated, session_role, "operator", session)) return()
    if (initiate_running()) {
      showNotification("Initiation already in progress", type = "warning")
      return()
    }
    if (FALSE) {
    cfg <- ksl_load_clusters()
    clusters <- cfg$clusters
    if (length(clusters) == 0) {
      showNotification("No clusters configured. Add a cluster first.", type = "error")
      return()
    }

    initiate_running(TRUE)
    # Build step list — labels match the user's requested checklist
    steps <- list(
      list(id = "ssh_connect", label = "Verify SSH connectivity to head nodes", status = "pending", detail = ""),
      list(id = "slurm_discover", label = "Discover Slurm cluster names", status = "pending", detail = ""),
      list(id = "slurm_test", label = "Test Slurm scontrol/sinfo", status = "pending", detail = ""),
      list(id = "ipmi_test", label = "Test IPMI lanplus (local ipmitool)", status = "pending", detail = ""),
      list(id = "collect", label = "Trigger data collection", status = "pending", detail = ""),
      list(id = "snapshot", label = "Verify snapshot update", status = "pending", detail = "")
    )
    initiate_steps(steps)

    # Helper: build SSH target from cluster config
    ssh_target <- function(cl) {
      host <- cl$head_node
      user <- if (!is.null(cl$ssh_username) && is.character(cl$ssh_username) &&
                  length(cl$ssh_username) > 0 && nzchar(cl$ssh_username[1])) cl$ssh_username[1] else ""
      if (nzchar(user)) paste0(user, "@", host) else host
    }

    # --- Step 1: Verify SSH connectivity to head nodes ---
    initiate_step_update("ssh_connect", "running")
    ssh_ok <- 0
    ssh_fail <- 0
    ssh_details <- character(0)
    for (cl in clusters) {
      target <- ssh_target(cl)
      res <- tryCatch(
        system2("ssh", c("-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                         target, "echo OK"),
                stdout = TRUE, stderr = TRUE, timeout = 15),
        error = function(e) character(0)
      )
      if (length(res) > 0 && any(grepl("OK", res))) {
        ssh_ok <- ssh_ok + 1
        ssh_details <- c(ssh_details, sprintf("%s: OK", target))
      } else {
        ssh_fail <- ssh_fail + 1
        ssh_details <- c(ssh_details, sprintf("%s: FAILED", target))
      }
    }
    if (ssh_fail == 0) {
      initiate_step_update("ssh_connect", "ok",
                           paste(ssh_details, collapse = ", "))
    } else if (ssh_ok > 0) {
      initiate_step_update("ssh_connect", "fail",
                           sprintf("%d OK, %d failed — check SSH keys", ssh_ok, ssh_fail))
    } else {
      initiate_step_update("ssh_connect", "fail",
                           "No head nodes reachable — check SSH configuration")
      initiate_running(FALSE)
      return()
    }

    # --- Step 2: Discover Slurm cluster names ---
    initiate_step_update("slurm_discover", "running")
    discover_ok <- 0
    discover_details <- character(0)
    for (cl in clusters) {
      target <- ssh_target(cl)
      name <- tryCatch(
        system2("ssh", c("-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                          target,
                          "scontrol show config 2>/dev/null | grep -i ^ClusterName | awk '{print $3}'"),
                stdout = TRUE, stderr = TRUE, timeout = 15),
        error = function(e) character(0)
      )
      if (length(name) > 0 && nzchar(name[1])) {
        discover_ok <- discover_ok + 1
        discover_details <- c(discover_details, sprintf("%s -> %s", target, name[1]))
      } else {
        discover_details <- c(discover_details, sprintf("%s -> not found", target))
      }
    }
    if (discover_ok > 0) {
      initiate_step_update("slurm_discover", "ok",
                           paste(discover_details, collapse = ", "))
    } else {
      initiate_step_update("slurm_discover", "fail",
                           "No Slurm clusters found — ensure SSH works and Slurm is running")
      initiate_running(FALSE)
      return()
    }

    # --- Step 3: Test Slurm scontrol/sinfo ---
    initiate_step_update("slurm_test", "running")
    slurm_ok <- 0
    slurm_nodes <- 0
    for (cl in clusters) {
      target <- ssh_target(cl)
      res <- tryCatch(
        system2("ssh", c("-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                         target, "sinfo -h -o %D 2>/dev/null | head -1"),
                stdout = TRUE, stderr = TRUE, timeout = 15),
        error = function(e) character(0)
      )
      if (length(res) > 0 && nzchar(trimws(res[1]))) {
        slurm_ok <- slurm_ok + 1
        n <- suppressWarnings(as.integer(gsub("[^0-9].*$", "", trimws(res[1]))))
        if (!is.na(n)) slurm_nodes <- slurm_nodes + n
      }
    }
    if (slurm_ok > 0) {
      initiate_step_update("slurm_test", "ok",
                           sprintf("%d cluster(s), ~%d nodes", slurm_ok, slurm_nodes))
    } else {
      initiate_step_update("slurm_test", "fail", "Slurm not responding")
      initiate_running(FALSE)
      return()
    }

    # --- Step 4: Test IPMI lanplus locally (the COPS management node -> ipmitool -> BMC) ---
    initiate_step_update("ipmi_test", "running")
    bmc_map_path <- file.path(getwd(), "config", "bmc_map.txt")
    bmc_test_ip <- ""
    if (file.exists(bmc_map_path)) {
      for (bl in readLines(bmc_map_path, warn = FALSE)) {
        bt <- trimws(bl)
        if (!nzchar(bt) || startsWith(bt, "#")) next
        bp <- strsplit(bt, ":")[[1]]
        if (length(bp) >= 2 && nzchar(trimws(bp[2]))) {
          bmc_test_ip <- trimws(bp[2])
          break
        }
      }
    }
    if (nzchar(bmc_test_ip)) {
      creds_file <- cfg$ipmi$creds_file
      if (!nzchar(creds_file)) creds_file <- KSL_BMC_CREDS
      ipmi_res <- exec_local_bash(ksl_ipmi_cmd(bmc_test_ip, creds_file,
                                               "chassis power status"))
      power_state <- ksl_ipmi_power_state(ipmi_res$stdout, ipmi_res$stderr)
      if (power_state %in% c("on", "off")) {
        power_msg <- trimws(ipmi_res$stdout)
        initiate_step_update("ipmi_test", "ok",
                             sprintf("BMC %s: %s", bmc_test_ip, power_msg))
      } else {
        initiate_step_update("ipmi_test", "skip",
                             sprintf("BMC %s not reachable — collection will still attempt OOB", bmc_test_ip))
      }
    } else {
      initiate_step_update("ipmi_test", "skip", "No BMC IPs in bmc_map.txt")
    }

    # --- Step 5: Trigger data collection ---
    initiate_step_update("collect", "running")
    refresh_requested_at <- Sys.time()
    ksl_cache_refresh_now()
    initiate_step_update("collect", "ok", "Refresh queued in background")

    # --- Step 6: Verify snapshot update ---
    initiate_step_update("snapshot", "running")
    # Reload config so display names propagate
    config_reload(config_reload() + 1)
    # Force re-read of snapshot cache
    info <- ksl_cache_info()
    if (!is.null(info)) {
      data <- ksl_cache_read()
      if (!is.null(data)) {
        raw_snapshot(data)
        cache_mtime(info$mtime)
        snapshot_hash(digest::digest(data, algo = "xxhash64"))
        # Count nodes in the preferred merged snapshot. Cache metadata and the
        # payload must refer to the same path; otherwise an asynchronous
        # refresh can make a legacy empty cache look like the new result.
        snap_nodes <- if (!is.null(data$nodes) && is.list(data$nodes)) length(data$nodes) else 0L
        generated <- ksl_clean_scalar(data$generated_at,
          ksl_clean_scalar(data$meta$completed_at, format(info$mtime, tz = "UTC")))
        refresh_pending <- isTRUE(info$mtime < refresh_requested_at)
        snapshot_detail <- sprintf("%d nodes · generated %s · %s%s",
          snap_nodes, generated, basename(info$path),
          if (refresh_pending) " · background refresh still running" else "")
        initiate_step_update("snapshot", if (snap_nodes > 0) "ok" else "fail",
                             snapshot_detail)
      } else {
        initiate_step_update("snapshot", "fail",
                             "No snapshot data — ensure SSH is functioning properly")
      }
    } else {
      initiate_step_update("snapshot", "fail",
                           "No cache info — ensure SSH is functioning properly")
    }

    initiate_running(FALSE)
    showNotification("Initiation complete", type = "message", duration = 3)
    } else {
      # --- One-button FETCH DATA --------------------------------------------
      script <- file.path(getwd(), "bin", "ksl-fetch-missing")
      if (!file.exists(script)) {
        showNotification("Fetch script not found", type = "error", duration = 5)
        return()
      }
      stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
      base <- file.path(tempdir(), paste0("ksl-fetch-", stamp))
      started <- ksl_start_background(sprintf("Rscript %s --all -vv", shQuote(script)),
                                      paste0(base, ".out"), paste0(base, ".err"),
                                      paste0(base, ".pid"))
      if (!started) {
        showNotification("FETCH DATA could not start", type = "error", duration = 5)
        return()
      }
      showNotification("FETCH DATA started — OOB IPMI test + collection + Slurm refresh running.",
                       type = "message", duration = 5)
    }
  }, ignoreInit = TRUE)

  # --- Config: inventory bulk input -----------------------------------------

  # Get the rack CSV path
  ksl_racks_path <- function() {
    p <- Sys.getenv("KSL_RACKS", "")
    if (!nzchar(p)) p <- file.path(getwd(), "config", "racks.csv")
    p
  }

  # --- Inventory table (single source of truth: racks.csv) ---------------

  # Reactive trigger for inventory table refresh
  inv_table_trigger <- reactiveVal(0)
  # The merge synchronizes latest non-secret cache facts (cluster, high/low BW,
  # BMC IP/user/check) into racks.csv.  Watch its mtime so the open Config page
  # refreshes automatically after collection; no browser reload is required.
  inv_file_version <- reactivePoll(
    2000, session,
    checkFunc = function() {
      path <- ksl_racks_path()
      if (file.exists(path)) file.info(path)$mtime else as.POSIXct(NA)
    },
    valueFunc = function() {
      path <- ksl_racks_path()
      if (file.exists(path)) file.info(path)$mtime else as.POSIXct(NA)
    }
  )

  # Pagination state for inventory table
  inv_page <- reactiveVal(1)
  inv_page_size <- reactiveVal(10)

  # Read racks.csv into a data frame for table display
  inv_frame <- reactive({
    inv_table_trigger()
    layout_trigger()
    inv_file_version()
    racks_path <- ksl_racks_path()
    if (!file.exists(racks_path)) return(NULL)

    # Enrichment: use the merged snapshot nodes (already in memory via
    # raw_snapshot) instead of reading 575 individual JSON files from
    # <COPS_COLLECTION_DIR>/nodes/. The snapshot contains the same
    # high_bw, low_bw, ssh_host, ipmi_ip, bmc_user, bmc_check fields.
    snap <- isolate(raw_snapshot())
    node_hosts <- if (!is.null(snap) && !is.null(snap$nodes)) snap$nodes else list()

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
    cfg <- ksl_load_clusters()
    creds_file <- if (!is.null(cfg$ipmi) && !is.null(cfg$ipmi$creds_file)) cfg$ipmi$creds_file else KSL_BMC_CREDS
    bmc_user <- if (file.exists(creds_file)) {
      tryCatch({
        c <- jsonlite::fromJSON(creds_file, simplifyVector = FALSE)
        if (!is.null(c$username) && nzchar(c$username)) c$username else "root"
      }, error = function(e) "root")
    } else "root"

    parsed <- tryCatch(
      read.csv(racks_path, stringsAsFactors = FALSE, strip.white = TRUE,
               na.strings = c("", "NA"), colClasses = "character"),
      error = function(e) NULL)
    if (is.null(parsed) || nrow(parsed) == 0) return(NULL)

    # Ensure canonical columns and order
    for (col in KSL_INVENTORY_COLUMNS) {
      if (!(col %in% names(parsed))) parsed[[col]] <- ""
    }
    parsed <- parsed[, KSL_INVENTORY_COLUMNS, drop = FALSE]
    # Replace read.csv NA blanks with empty strings so all !nzchar() checks
    # and grepl() calls behave.
    parsed[is.na(parsed)] <- ""

    rows <- list()
    for (i in seq_len(nrow(parsed))) {
      hostname <- trimws(parsed$hostname[i])
      if (is.na(hostname) || !nzchar(hostname)) next
      rack <- trimws(parsed$rack[i])
      ru <- suppressWarnings(as.integer(parsed$ru[i]))
      if (is.na(ru)) next

      kind <- ksl_kind_from_type(parsed$type[i], hostname)
      height <- suppressWarnings(as.integer(parsed$height[i]))
      if (is.na(height) || height < 1) height <- 1
      cluster <- trimws(parsed$cluster[i])
      high_bw <- trimws(parsed$high_bw[i])
      low_bw  <- trimws(parsed$low_bw[i])
      ssh_host <- trimws(parsed$ssh_host[i])

      dev_type <- toupper(trimws(parsed$type[i]))
      if (is.na(dev_type) || !nzchar(dev_type)) {
        if (kind == "headnode") dev_type <- "HEADNODE"
        else if (kind %in% c("switch", "network")) dev_type <- "SWITCH"
        else if (kind == "pdu") dev_type <- "PDU"
        else if (kind == "storage") dev_type <- "RDS"
        else if (kind == "infrastructure") dev_type <- "INFRA"
        else if (kind == "server") {
          if (grepl("gput|dgxt|aisct|aisciit|cradle", hostname, ignore.case = TRUE)) dev_type <- "GPU"
          else if (grepl("smpt", hostname, ignore.case = TRUE)) dev_type <- "SMP"
          else dev_type <- "CPU"
        }
      }

      # Resolve high/low BW and IPMI IP from fetch or derive
      base_name <- hostname
      if (grepl("t[0-9]", hostname)) base_name <- sub("t(?=[0-9])", "", hostname, perl = TRUE)
      host_rec <- node_hosts[[base_name]]
      if (is.null(host_rec)) host_rec <- node_hosts[[hostname]]
      if (!is.null(host_rec)) {
        if (!nzchar(high_bw)) high_bw <- as.character(host_rec$high_bw)[1]
        if (!nzchar(low_bw))  low_bw  <- as.character(host_rec$low_bw)[1]
        if (!nzchar(ssh_host)) ssh_host <- as.character(host_rec$ssh_host)[1]
        if (!nzchar(parsed$bmc_ip[i]))   parsed$bmc_ip[i]   <- as.character(host_rec$ipmi_ip)[1]
        if (!nzchar(parsed$bmc_user[i])) parsed$bmc_user[i] <- as.character(host_rec$bmc_user)[1]
        if (!nzchar(parsed$bmc_check[i])) parsed$bmc_check[i] <- as.character(host_rec$bmc_check)[1]
      } else if (!nzchar(high_bw) && !nzchar(low_bw) && !nzchar(ssh_host)) {
        if (grepl("t[0-9]", hostname)) {
          low_bw <- sub("t(?=[0-9])", "", hostname, perl = TRUE)
        } else if (grepl("^(comp|smp|gpu|cgpu|aisc|aiscii)[0-9]", hostname)) {
          high_bw <- sub("([a-z]+)([0-9])", "\\1t\\2", hostname, perl = TRUE)
        }
      }
      if (!nzchar(parsed$bmc_ip[i])) {
        if (!is.null(bmc_map[[hostname]])) parsed$bmc_ip[i] <- bmc_map[[hostname]]
        else if (!is.null(bmc_map[[low_bw]])) parsed$bmc_ip[i] <- bmc_map[[low_bw]]
      }
      if (!nzchar(parsed$bmc_user[i])) parsed$bmc_user[i] <- bmc_user

      complete <- nzchar(rack) && nzchar(ru) && nzchar(cluster) &&
                  nzchar(parsed$type[i]) && nzchar(parsed$bmc_ip[i]) &&
                  nzchar(parsed$bmc_user[i]) && nzchar(parsed$bmc_check[i])

      rows[[length(rows) + 1]] <- data.frame(
        hostname = hostname,
        rack = rack,
        ru = as.character(ru),
        height = as.character(height),
        cluster = ksl_cluster_display(cluster),
        high_bw = high_bw,
        low_bw = low_bw,
        ssh_host = ssh_host,
        type = dev_type,
        bmc_ip = parsed$bmc_ip[i],
        bmc_user = parsed$bmc_user[i],
        bmc_check = parsed$bmc_check[i],
        complete = complete,
        stringsAsFactors = FALSE, check.names = FALSE)
    }
    if (length(rows) == 0) return(NULL)
    frame <- do.call(rbind, rows)
    frame[order(ksl_natural_key(frame$hostname)), , drop = FALSE]
  })

  # Render the inventory table with Edit/Remove buttons per row
  output$cfg_inventory_table <- renderUI({
    inv_table_trigger()
    inv_page()
    inv_page_size()
    frame <- inv_frame()
    if (is.null(frame) || nrow(frame) == 0) {
      return(div(class = "ksl-empty",
        "No inventory entries. Click 'Add Entry' to create one, ",
        "or 'Bulk Edit' to paste multiple rows at once."))
    }

    # Filter and sort based on user controls.
    display_idx <- seq_len(nrow(frame))

    q <- tolower(input$cfg_inv_search)
    if (!is.null(q) && nzchar(q)) {
      keep <- vapply(seq_len(nrow(frame)), function(i) {
        any(vapply(frame[i, , drop = FALSE], function(x) {
          grepl(q, tolower(as.character(x)), fixed = TRUE)
        }, logical(1)))
      }, logical(1))
      display_idx <- display_idx[keep[display_idx]]
    }

    status <- input$cfg_inv_record_status
    if (identical(status, "complete_only")) {
      display_idx <- display_idx[frame$complete[display_idx]]
    } else if (identical(status, "incomplete_only")) {
      display_idx <- display_idx[!frame$complete[display_idx]]
    }

    # Complete records first (default), then by hostname.
    if (identical(status, "complete_first") || identical(status, "complete_only")) {
      ord <- order(!frame$complete[display_idx], ksl_natural_key(frame$hostname[display_idx]))
    } else {
      ord <- order(ksl_natural_key(frame$hostname[display_idx]))
    }
    display_idx <- display_idx[ord]

    # Pagination: slice the sorted/filtered index to the current page
    ps <- inv_page_size()
    n <- length(display_idx)
    total_pages <- ceiling(n / ps)
    p <- min(inv_page(), total_pages)
    if (p < 1) p <- 1
    lo <- (p - 1) * ps + 1
    hi <- min(p * ps, n)
    page_idx <- display_idx[lo:hi]
    page_frame <- frame[page_idx, , drop = FALSE]

    # Build table rows with Edit/Remove buttons for the current page only.
    # Button IDs use the GLOBAL row index (lo + i - 1) so the edit/remove
    # handlers can find the right device name in the full frame.
    cfg <- ksl_load_clusters()
    cluster_color_map <- sapply(cfg$clusters, function(cl) {
      if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else ksl_cluster_color(cl$name)
    })
    names(cluster_color_map) <- sapply(cfg$clusters, function(cl) cl$public_name)

    body_rows <- lapply(seq_len(nrow(page_frame)), function(i) {
      global_i <- page_idx[i]
      dev      <- ksl_or_dash(page_frame$hostname[i])
      rack     <- ksl_or_dash(page_frame$rack[i])
      ru       <- ksl_or_dash(page_frame$ru[i])
      hgt      <- ksl_or_dash(page_frame$height[i])
      cl       <- ksl_or_dash(page_frame$cluster[i])
      high     <- ksl_or_dash(page_frame$high_bw[i])
      low      <- ksl_or_dash(page_frame$low_bw[i])
      ssh      <- ksl_or_dash(page_frame$ssh_host[i])
      dtype    <- ksl_or_dash(page_frame$type[i])
      bmcip    <- ksl_or_dash(page_frame$bmc_ip[i])
      bmcuser  <- ksl_or_dash(page_frame$bmc_user[i])
      bmc_check <- ksl_or_dash(page_frame$bmc_check[i])
      # Cluster color swatch
      cl_color <- if (cl %in% names(cluster_color_map))
                    cluster_color_map[[cl]] else "#4A5160"
      swatch <- span(class = "ksl-color-swatch",
        style = sprintf("display:inline-block;width:12px;height:12px;background:%s;border:1px solid #333;border-radius:2px;vertical-align:middle;margin-right:4px;", cl_color))
      tags$tr(
        tags$td(tags$strong(dev)),
        tags$td(rack),
        tags$td(ru),
        tags$td(hgt),
        tags$td(swatch, cl),
        tags$td(high),
        tags$td(low),
        tags$td(ssh),
        tags$td(dtype),
        tags$td(bmcip),
        tags$td(bmcuser),
        tags$td(bmc_check),
        tags$td(
          actionButton(paste0("inv_edit_", global_i), "Edit",
                       class = "btn btn-xs btn-default"),
          " ",
          actionButton(paste0("inv_del_", global_i), "Remove",
                       class = "btn btn-xs btn-danger")
        )
      )
    })

    tags$table(class = "table table-condensed ksl-inv-table",
      tags$thead(do.call(tags$tr, c(
        lapply(KSL_INVENTORY_DISPLAY, tags$th),
        list(tags$th("Actions"))))),
      tags$tbody(body_rows)
    )
  })

  # Track which inventory row is being edited
  inv_edit_idx <- reactiveVal(NULL)

  # Add Entry button — opens modal with empty form
  observeEvent(input$cfg_inv_add, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    inv_edit_idx(NULL)
    showModal(modalDialog(
      title = "Add Inventory Entry",
      size = "m",
      easyClose = TRUE,
      footer = tagList(
        modalButton("Cancel"),
        actionButton("inv_save", "Save", class = "btn btn-success")
      ),
      div(class = "ksl-muted",
          "Enter the inventory row below. Fields: HOSTNAME, RACK, RU, HEIGHT, CLUSTER, HIGH-BW, LOW-BW, SSH-HOST, TYPE, BMC IP, BMC USER, BMC Check."),
      br(),
      textInput("inv_form_hostname", "Hostname", value = "",
                placeholder = "e.g. node01"),
      textInput("inv_form_rack", "Rack", value = "", placeholder = "e.g. RACK-01"),
      textInput("inv_form_ru", "RU", value = "", placeholder = "e.g. 36"),
      textInput("inv_form_height", "Height (U)", value = "", placeholder = "e.g. 1"),
      textInput("inv_form_cluster", "Cluster", value = "", placeholder = "e.g. CLUSTER1"),
      textInput("inv_form_high_bw", "High-BW", value = "", placeholder = "e.g. node01"),
      textInput("inv_form_low_bw", "Low-BW", value = "", placeholder = "e.g. node01"),
      textInput("inv_form_ssh_host", "SSH Host", value = "", placeholder = "e.g. node01"),
      textInput("inv_form_type", "Type", value = "", placeholder = "e.g. CPU"),
      textInput("inv_form_bmc_ip", "BMC IP", value = "", placeholder = "e.g. 10.0.0.1"),
      textInput("inv_form_bmc_user", "BMC User", value = "", placeholder = "e.g. root"),
      textInput("inv_form_bmc_check", "BMC Check", value = "", placeholder = "e.g. lanplus / OK / FAIL")
    ))
  })

  # Bulk Edit button — opens modal with full text area
  observeEvent(input$cfg_inv_bulk, {
    inv_edit_idx(NULL)
    # Load current inventory as text
    racks_path <- ksl_racks_path()
    current_text <- ""
    if (file.exists(racks_path)) {
      inventory <- tryCatch(read.csv(racks_path, stringsAsFactors = FALSE,
                                     colClasses = "character", check.names = FALSE),
                            error = function(e) NULL)
      if (!is.null(inventory) && nrow(inventory) > 0) {
        if (!"hostname" %in% names(inventory) && "device" %in% names(inventory))
          inventory$hostname <- inventory$device
        for (column in KSL_INVENTORY_COLUMNS)
          if (!column %in% names(inventory)) inventory[[column]] <- ""
        inventory <- inventory[, KSL_INVENTORY_COLUMNS, drop = FALSE]
        data_lines <- apply(inventory, 1, function(row) paste(row, collapse = ","))
        current_text <- paste(data_lines, collapse = "\n")
      }
    }
    showModal(modalDialog(
      title = "Bulk Edit Inventory",
      size = "l",
      easyClose = TRUE,
      footer = tagList(
        modalButton("Cancel"),
        actionButton("inv_bulk_save", "Replace All", class = "btn btn-success")
      ),
      div(class = "ksl-muted",
          "Edit all inventory rows below. This REPLACES the entire inventory."),
      br(),
      div(class = "ksl-inventory-headers",
        paste(KSL_INVENTORY_DISPLAY, collapse = " | ")),
      div(class = "ksl-inventory-example",
        "node01,RACK-01,24,1,CLUSTER1,node01,node01,CPU,10.0.0.1,root,—"),
      br(),
      div(class = "ksl-muted",
          "Fields are comma-separated. HOSTNAME, RACK and RU are required. ",
          "All other fields may be left blank; use the Fetch Missing Data button to auto-fill."),
      br(),
      textAreaInput("inv_bulk_text", NULL,
        value = current_text, rows = 20, width = "100%",
        placeholder = "node01,RACK-01,24,1,CLUSTER1,node01,node01,CPU,10.0.0.1,root,—")
    ))
  })

  # Refresh button
  observeEvent(input$cfg_inv_refresh, {
    inv_table_trigger(inv_table_trigger() + 1)
    showNotification("Inventory table refreshed", type = "message", duration = 2)
  })

  observeEvent(input$cfg_inv_fetch, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    script <- file.path(getwd(), "bin", "ksl-fetch-missing")
    if (!file.exists(script)) {
      showNotification("Fetch script not found", type = "error", duration = 5)
      return()
    }
    stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
    base <- file.path(tempdir(), paste0("ksl-fetch-", stamp))
    started <- ksl_start_background(sprintf("Rscript %s", shQuote(script)),
                                    paste0(base, ".out"), paste0(base, ".err"),
                                    paste0(base, ".pid"))
    if (!started) {
      showNotification("Fetch Missing Data could not start", type = "error", duration = 5)
      return()
    }
    showNotification("Fetch Missing Data started — fast sources appear first; active refreshes are reused.",
                     type = "message", duration = 5)
  })

  # Poll per-node fetch progress summary
  fetch_progress <- reactivePoll(300, session,
    checkFunc = function() {
      path <- file.path(getwd(), "config", "fetch_progress_summary.json")
      if (file.exists(path)) as.integer(file.info(path)$mtime) else 0
    },
    valueFunc = function() {
      path <- file.path(getwd(), "config", "fetch_progress_summary.json")
      if (!file.exists(path)) return(NULL)
      tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE), error = function(e) NULL)
    })

  ksl_fetch_progress_ui <- function(fp) {
    if (is.null(fp)) return(NULL)

    icon_for <- function(s) {
      if (identical(s, "pending")) return("○")
      if (identical(s, "queued")) return("◌")
      if (identical(s, "connecting") || identical(s, "collecting")) return("●")
      if (identical(s, "completed")) return("✓")
      if (identical(s, "failed")) return("✕")
      if (identical(s, "timeout")) return("!")
      if (identical(s, "unreachable")) return("!")
      "●"
    }
    class_for <- function(s) {
      if (identical(s, "pending")) return("ksl-state-pending")
      if (identical(s, "queued")) return("ksl-state-queued")
      if (identical(s, "connecting") || identical(s, "collecting")) return("ksl-state-active")
      if (identical(s, "completed")) return("ksl-state-ok")
      if (identical(s, "failed")) return("ksl-state-bad")
      if (identical(s, "timeout") || identical(s, "unreachable")) return("ksl-state-warn")
      "ksl-state-active"
    }

    total <- if (!is.null(fp$total) && length(fp$total) > 0) as.integer(fp$total[1]) else 1
    finished <- if (!is.null(fp$finished) && length(fp$finished) > 0) as.integer(fp$finished[1]) else 0
    counts <- if (!is.null(fp$counts)) fp$counts else list(completed = 0, failed = 0, timeout = 0, unreachable = 0)
    completed <- if (!is.null(counts$completed)) as.integer(counts$completed) else 0
    failed <- if (!is.null(counts$failed)) as.integer(counts$failed) else 0
    timeout <- if (!is.null(counts$timeout)) as.integer(counts$timeout) else 0
    unreachable <- if (!is.null(counts$unreachable)) as.integer(counts$unreachable) else 0
    if (total < 1) total <- 1
    if (finished < 0) finished <- 0
    pct <- min(100, finished / total * 100)

    state <- if (!is.null(fp$state)) as.character(fp$state) else "running"
    phase <- ksl_or_dash(if (!is.null(fp$phase)) as.character(fp$phase) else "")
    active <- as.character(unlist(if (!is.null(fp$active)) fp$active else list()))
    active <- active[nzchar(active)]
    latest <- if (!is.null(fp$latest)) fp$latest else list(node = "", state = "", message = "")
    latest_node <- if (!is.null(latest$node)) as.character(latest$node) else ""
    latest_state <- if (!is.null(latest$state)) as.character(latest$state) else ""
    latest_msg <- if (!is.null(latest$message)) as.character(latest$message) else ""
    events <- if (!is.null(fp$events)) fp$events else list()

    title <- if (identical(state, "done")) "Collection Complete" else
              if (identical(state, "failed")) "Collection Failed" else
              if (identical(state, "waiting")) "Collection Waiting" else
              "Collecting node data..."
    bar_color <- if (identical(state, "done")) "#10b981" else
                 if (identical(state, "failed")) "#ef4444" else "#3b82f6"
    bar_text <- if (nzchar(latest_node)) paste(icon_for(latest_state), latest_node, "—", latest_msg) else phase

    active_panel <- if (length(active) > 0) {
      active_text <- if (length(active) > 24) {
        paste(c(active[1:24], sprintf("+ %d more", length(active) - 24)), collapse = ", ")
      } else {
        paste(active, collapse = ", ")
      }
      div(class = "ksl-fetch-activity",
          div(class = "ksl-muted", sprintf("Active (%d)", length(active))),
          div(class = "ksl-fetch-active-list", active_text))
    } else NULL

    latest_panel <- if (nzchar(latest_node) && !latest_state %in% c("pending", "queued", "connecting", "collecting")) {
      div(class = "ksl-fetch-latest",
          tags$span(class = class_for(latest_state), icon_for(latest_state)),
          " ", latest_node, " ", latest_msg)
    } else NULL

    feed <- lapply(events, function(ev) {
      s <- if (!is.null(ev$state)) as.character(ev$state) else ""
      nm <- if (!is.null(ev$node)) as.character(ev$node) else ""
      msg <- if (!is.null(ev$message)) as.character(ev$message) else ""
      ts <- if (!is.null(ev$ts) && nzchar(ev$ts)) substr(as.character(ev$ts), 12, 19) else "--:--:--"
      tags$div(class = "ksl-fetch-feed-row",
               tags$span(class = "ksl-fetch-time", ts),
               tags$span(class = class_for(s), icon_for(s)),
               tags$span(class = "ksl-fetch-node", nm),
               tags$span(class = "ksl-fetch-msg", msg))
    })

    div(class = "ksl-fetch-panel",
        div(class = "ksl-ds-flex-row",
            div(class = paste("ksl-ds-spinner",
                              if (identical(state, "done")) "good" else
                              if (identical(state, "failed")) "bad" else "info")),
            div(class = "ksl-ds-stack-sm",
                div(class = "ksl-section-title ksl-ds-mb-0", title),
                if (nzchar(phase)) div(class = "ksl-ds-text-dim", phase) else NULL,
                div(class = "ksl-ds-text-mute", style = "font-size:11px;",
                    sprintf("%d / %d nodes (%.1f%%)", finished, total, pct))
            )
        ),
        br(),
        div(class = "ksl-ds-flex-row",
            tags$span(class = "ksl-ds-text-dim", bar_text)),
        br(),
        active_panel,
        latest_panel,
        div(class = "ksl-fetch-stats",
            tags$table(class = "ksl-table",
                       tags$tbody(
                         tags$tr(tags$td("Processed"), tags$td(sprintf("%d / %d", finished, total))),
                         tags$tr(tags$td("Successful"), tags$td(completed)),
                         tags$tr(tags$td("Failed"), tags$td(failed)),
                         tags$tr(tags$td("Timeout"), tags$td(timeout)),
                         tags$tr(tags$td("Unreachable"), tags$td(unreachable)),
                         tags$tr(tags$td("Remaining"), tags$td(max(0, total - finished))))
                       )),
        div(class = "ksl-fetch-feed",
            div(class = "ksl-section-title", "Live Activity"),
            div(class = "ksl-fetch-feed-rows", feed)))
  }

  output$cfg_fetch_progress <- renderUI({
    ksl_fetch_progress_ui(fetch_progress())
  })

  # --- Full-screen loading overlay for initial load and refresh -------------
  loading <- reactive({
    if (!isTRUE(authenticated())) return(FALSE)
    is.null(raw_snapshot())
  })

  output$loading_overlay <- renderUI({
    if (!isTRUE(loading())) return(NULL)

    div(class = "ksl-loading-overlay",
        div(class = "ksl-loading-boot",
            div(class = "ksl-loading-brand-mark",
                div(class = "ksl-login-rack-rail"),
                div(class = "ksl-login-server ksl-login-server-red",
                    div(class = "ksl-login-server-fill"),
                    span(class = "ksl-login-slot"),
                    span(class = "ksl-login-led")),
                div(class = "ksl-login-server ksl-login-server-blue",
                    div(class = "ksl-login-server-fill"),
                    span(class = "ksl-login-slot"),
                    span(class = "ksl-login-led"))),
            div(class = "ksl-loading-boot-title", "COPS"),
            div(class = "ksl-loading-boot-status", "Loading COPS...")))
  })

  # Page size selector
  observeEvent(input$cfg_inv_page_size, {
    ps <- input$cfg_inv_page_size
    if (!is.null(ps) && ps > 0) {
      inv_page_size(as.integer(ps))
      inv_page(1)  # reset to first page
    }
  })

  # Previous / Next page buttons
  observeEvent(input$cfg_inv_prev, {
    p <- inv_page()
    if (p > 1) inv_page(p - 1)
  })
  observeEvent(input$cfg_inv_next, {
    p <- inv_page()
    frame <- inv_frame()
    if (is.null(frame)) return()
    total_pages <- ceiling(nrow(frame) / inv_page_size())
    if (p < total_pages) inv_page(p + 1)
  })

  # Reset to page 1 when search or record filter changes.
  observeEvent(input$cfg_inv_search, { inv_page(1) }, ignoreNULL = TRUE, ignoreInit = TRUE)
  observeEvent(input$cfg_inv_record_status, { inv_page(1) }, ignoreNULL = TRUE, ignoreInit = TRUE)

  # Page label (shows current page / total pages)
  output$cfg_inv_page_label <- renderUI({
    inv_table_trigger()
    frame <- inv_frame()
    if (is.null(frame)) return(span("0 / 0"))
    n <- nrow(frame)
    idx <- seq_len(n)

    q <- tolower(input$cfg_inv_search)
    if (!is.null(q) && nzchar(q)) {
      keep <- vapply(seq_len(n), function(i) {
        any(vapply(frame[i, , drop = FALSE], function(x) {
          grepl(q, tolower(as.character(x)), fixed = TRUE)
        }, logical(1)))
      }, logical(1))
      idx <- idx[keep]
    }

    status <- input$cfg_inv_record_status
    if (identical(status, "complete_only")) {
      idx <- idx[frame$complete[idx]]
    } else if (identical(status, "incomplete_only")) {
      idx <- idx[!frame$complete[idx]]
    }

    total_pages <- ceiling(length(idx) / inv_page_size())
    if (total_pages < 1) total_pages <- 1
    p <- min(inv_page(), total_pages)
    span(class = "ksl-inv-page-label", sprintf("Page %d / %d  (%d entries)",
         p, total_pages, length(idx)))
  })

  # Save from Add/Edit modal (single row)
  observeEvent(input$inv_save, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    hostname  <- trimws(input$inv_form_hostname)
    rack      <- trimws(input$inv_form_rack)
    ru        <- suppressWarnings(as.integer(trimws(input$inv_form_ru)))
    height    <- suppressWarnings(as.integer(trimws(input$inv_form_height)))
    type      <- toupper(trimws(input$inv_form_type))
    cluster   <- trimws(input$inv_form_cluster)
    high_bw   <- trimws(input$inv_form_high_bw)
    low_bw    <- trimws(input$inv_form_low_bw)
    ssh_host  <- trimws(input$inv_form_ssh_host)
    bmc_ip    <- trimws(input$inv_form_bmc_ip)
    bmc_user  <- trimws(input$inv_form_bmc_user)
    bmc_check <- trimws(input$inv_form_bmc_check)
    if (!nzchar(hostname)) {
      showNotification("Hostname is required", type = "error")
      return()
    }
    if (!nzchar(rack)) {
      showNotification("Rack is required", type = "error")
      return()
    }
    if (is.na(ru) || ru < 1) {
      showNotification("RU must be >= 1", type = "error")
      return()
    }
    if (is.na(height) || height < 1) {
      height <- 1
    }
    if (!nzchar(type)) {
      showNotification("Type is required", type = "error")
      return()
    }

    racks_path <- ksl_racks_path()
    lines <- if (file.exists(racks_path)) readLines(racks_path, warn = FALSE) else character(0)
    out <- KSL_INVENTORY_HEADER
    edit_idx <- inv_edit_idx()

    for (line in lines) {
      trimmed <- trimws(line)
      if (!nzchar(trimmed) || startsWith(trimmed, "#") ||
          startsWith(trimmed, "rack,") ||
          startsWith(trimmed, "hostname,")) next
      fields <- strsplit(trimmed, ",")[[1]]
      # Skip the row being edited (overwrite)
      if (!is.null(edit_idx) && length(fields) >= 1 && trimws(fields[1]) == edit_idx) next
      out <- c(out, trimmed)
    }
    # Add the new/edited row in canonical 12-column order
    out <- c(out, paste(
      c(hostname, rack, as.integer(ru), as.integer(height), cluster,
        high_bw, low_bw, ssh_host, type, bmc_ip, bmc_user, bmc_check),
      collapse = ","))
    writeLines(out, racks_path)
    layout_trigger(layout_trigger() + 1)
    inv_table_trigger(inv_table_trigger() + 1)
    removeModal()
    showNotification(sprintf("Saved %s: %s U%d (%dU, %s)", hostname, rack, ru, height, type),
                     type = "message", duration = 3)
  })

  # Save from Bulk Edit modal (replace all)
  observeEvent(input$inv_bulk_save, {
    text <- input$inv_bulk_text
    racks_path <- ksl_racks_path()
    header <- KSL_INVENTORY_HEADER
    if (is.null(text) || !nzchar(trimws(text))) {
      # Empty = clear inventory
      writeLines(header, racks_path)
      layout_trigger(layout_trigger() + 1)
      inv_table_trigger(inv_table_trigger() + 1)
      removeModal()
      showNotification("Inventory cleared", type = "message", duration = 3)
      return()
    }
    lines <- strsplit(trimws(text), "\n")[[1]]
    lines <- trimws(lines)
    # Drop comment lines, blank lines, and a pasted header
    lines <- lines[nzchar(lines) &
                   !startsWith(lines, "#") &
                   !startsWith(lines, "rack,") &
                   !startsWith(lines, "hostname,")]
    if (length(lines) == 0) {
      showNotification("No valid rows found", type = "error")
      return()
    }
    n_cols <- length(KSL_INVENTORY_COLUMNS)
    errors <- character(0)
    valid <- character(0)
    for (i in seq_along(lines)) {
      parsed <- tryCatch(read.csv(text = lines[i], header = FALSE,
                                  stringsAsFactors = FALSE, colClasses = "character",
                                  fill = TRUE, check.names = FALSE),
                         error = function(e) NULL)
      if (is.null(parsed) || nrow(parsed) != 1) {
        errors <- c(errors, sprintf("Line %d: invalid CSV", i))
        next
      }
      fields <- trimws(as.character(parsed[1, , drop = TRUE]))
      if (length(fields) < 3) {
        errors <- c(errors, sprintf("Line %d: need at least hostname,rack,ru (got %d fields)", i, length(fields)))
        next
      }
      # Pad to canonical width; do not accept extra fields
      if (length(fields) > n_cols) {
        errors <- c(errors, sprintf("Line %d: too many fields (got %d, expected %d)", i, length(fields), n_cols))
        next
      }
      while (length(fields) < n_cols) fields <- c(fields, "")
      valid <- c(valid, paste(fields, collapse = ","))
    }
    if (length(errors) > 0) {
      showNotification(sprintf("%d error(s) found", length(errors)), type = "error")
      return()
    }
    out <- c(header, valid)
    writeLines(out, racks_path)
    layout_trigger(layout_trigger() + 1)
    inv_table_trigger(inv_table_trigger() + 1)
    removeModal()
    showNotification(sprintf("Replaced inventory with %d entries", length(valid)),
                     type = "message", duration = 3)
  })

  # Per-row Edit buttons (dynamic) — register for all rows in the full frame,
  # not just the current page, so buttons work after page navigation.
  observe({
    frame <- inv_frame()
    if (is.null(frame)) return()
    for (i in seq_len(nrow(frame))) {
      local({
        idx <- i
        dev_name <- frame$hostname[idx]
        rack_val   <- frame$rack[idx]
        ru_val     <- frame$ru[idx]
        hgt_val    <- frame$height[idx]
        type_val   <- frame$type[idx]
        cl_val     <- frame$cluster[idx]
        high_val   <- frame$high_bw[idx]
        low_val    <- frame$low_bw[idx]
        ssh_val    <- frame$ssh_host[idx]
        bmc_ip_val <- frame$bmc_ip[idx]
        bmc_user_val <- frame$bmc_user[idx]
        bmc_check_val <- frame$bmc_check[idx]
        observeEvent(input[[paste0("inv_edit_", idx)]], {
          inv_edit_idx(dev_name)
          showModal(modalDialog(
            title = sprintf("Edit %s", dev_name),
            size = "m",
            easyClose = TRUE,
            footer = tagList(
              modalButton("Cancel"),
              actionButton("inv_save", "Save", class = "btn btn-success")
            ),
            textInput("inv_form_hostname", "Hostname", value = dev_name),
            textInput("inv_form_rack", "Rack", value = as.character(rack_val)),
            textInput("inv_form_ru", "RU", value = as.character(ru_val)),
            textInput("inv_form_height", "Height (U)", value = as.character(hgt_val)),
            textInput("inv_form_cluster", "Cluster", value = as.character(cl_val)),
            textInput("inv_form_high_bw", "High-BW", value = as.character(high_val)),
            textInput("inv_form_low_bw", "Low-BW", value = as.character(low_val)),
            textInput("inv_form_ssh_host", "SSH Host", value = as.character(ssh_val)),
            textInput("inv_form_type", "Type", value = as.character(type_val)),
            textInput("inv_form_bmc_ip", "BMC IP", value = as.character(bmc_ip_val)),
            textInput("inv_form_bmc_user", "BMC User", value = as.character(bmc_user_val)),
            textInput("inv_form_bmc_check", "BMC Check", value = as.character(bmc_check_val))
          ))
        })
        observeEvent(input[[paste0("inv_del_", idx)]], {
          showModal(modalDialog(
            title = sprintf("Remove %s?", dev_name),
            div(class = "ksl-commission-error",
                "This will delete the entry from the inventory (racks.csv)."),
            footer = tagList(
              modalButton("Cancel"),
              actionButton("inv_del_confirm", "Remove",
                           class = "btn btn-sm btn-danger")
            ),
            easyClose = TRUE
          ))
          inv_edit_idx(dev_name)
        })
      })
    }
  })

  # Confirm removal from inventory table
  observeEvent(input$inv_del_confirm, {
    dev_name <- inv_edit_idx()
    if (is.null(dev_name)) {
      removeModal()
      return()
    }
    racks_path <- ksl_racks_path()
    if (!file.exists(racks_path)) {
      removeModal()
      return()
    }
    lines <- readLines(racks_path, warn = FALSE)
    out <- KSL_INVENTORY_HEADER
    for (line in lines) {
      trimmed <- trimws(line)
      if (!nzchar(trimmed) || startsWith(trimmed, "#") ||
          startsWith(trimmed, "rack,") ||
          startsWith(trimmed, "hostname,")) next
      fields <- strsplit(trimmed, ",")[[1]]
      if (length(fields) >= 1 && trimws(fields[1]) == dev_name) next
      out <- c(out, trimmed)
    }
    writeLines(out, racks_path)
    layout_trigger(layout_trigger() + 1)
    inv_table_trigger(inv_table_trigger() + 1)
    inv_edit_idx(NULL)
    removeModal()
    showNotification(sprintf("Removed %s from inventory", dev_name),
                     type = "message", duration = 3)
  })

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
    # Parse each line in the same canonical 15-column format used by the CSV
    n_cols <- length(KSL_INVENTORY_COLUMNS)
    rows <- list()
    bmc_entries <- list()
    errors <- character(0)
    for (i in seq_along(lines)) {
      fields <- strsplit(lines[i], ",")[[1]]
      fields <- trimws(fields)
      if (length(fields) < 3) {
        errors <- c(errors, sprintf("Line %d: need at least hostname,rack,ru (got %d fields)", i, length(fields)))
        next
      }
      if (length(fields) > n_cols) {
        errors <- c(errors, sprintf("Line %d: too many fields (got %d, expected %d)", i, length(fields), n_cols))
        next
      }
      while (length(fields) < n_cols) fields <- c(fields, "")
      device <- fields[1]
      if (!nzchar(device)) {
        errors <- c(errors, sprintf("Line %d: missing hostname", i))
        next
      }
      ru <- suppressWarnings(as.integer(fields[3]))
      if (is.na(ru) || ru < 1 || ru > 50) {
        errors <- c(errors, sprintf("Line %d: invalid RU '%s' for %s", i, fields[3], device))
        next
      }
      height <- suppressWarnings(as.integer(fields[4]))
      if (is.na(height) || height < 1) height <- 1
      dev_type <- toupper(fields[8])
      kind <- ksl_kind_from_type(dev_type, device)
      cluster <- trimws(fields[5])
      ipmi_ip <- trimws(fields[9])
      ipmi_user <- trimws(fields[10])
      rows[[length(rows) + 1]] <- list(
        hostname = device, rack = fields[2], ru = ru,
        height = height, cluster = cluster,
        high_bw = fields[6], low_bw = fields[7], type = dev_type,
        bmc_ip = ipmi_ip, bmc_user = ipmi_user,
        bmc_check = fields[11])
      # Build BMC map entry if IP is provided
      if (nzchar(ipmi_ip)) {
        bmc_entries[[device]] <- ipmi_ip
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
    # Verify the new CSV layout before overwriting the source of truth.
    # Write to a temp file, load it, and only commit if there are no format
    # or overlap issues.
    racks_path <- ksl_racks_path()
    csv_lines <- KSL_INVENTORY_HEADER
    for (r in rows) {
      csv_lines <- c(csv_lines, paste(c(
        r$hostname, r$rack, as.integer(r$ru), as.integer(r$height),
        r$cluster, r$high_bw, r$low_bw, r$type, r$bmc_ip, r$bmc_user,
        r$bmc_check), collapse = ","))
    }
    tmp <- tempfile(pattern = ".racks.verify.", tmpdir = dirname(racks_path))
    on.exit(unlink(tmp), add = TRUE)
    writeLines(csv_lines, tmp)
    verify <- ksl_load_local_racks(tmp)
    if (!verify$configured || length(verify$issues) > 0) {
      output$cfg_inventory_result <- renderUI({
        div(class = "ksl-commission-error",
          tags$ul(lapply(verify$issues, function(e) tags$li(e))))
      })
      showNotification(sprintf("%d layout issue(s) found", length(verify$issues)),
                       type = "error")
      return()
    }
    # No issues — replace the live racks file.
    file.rename(tmp, racks_path)
    on.exit(NULL, add = TRUE)  # cancel tmp unlink now that it is the live file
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
    # Wipe the rack CSV completely — canonical header only, no devices
    writeLines(KSL_INVENTORY_HEADER, racks_path)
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

    creds_file <- KSL_CLUSTERS_CFG$ipmi$creds_file
    if (!nzchar(creds_file)) creds_file <- KSL_BMC_CREDS

    # Build a list of node:ip pairs for the local script
    node_ip_pairs <- sapply(names(test_nodes), function(nm) {
      sprintf("%s|%s", nm, test_nodes[[nm]]$ipmi_ip)
    })
    # Write node list to a temp file — avoids embedding 510 newlines in the
    # command string, which breaks shell quoting (bash: unexpected EOF).
    tmp_nodes <- tempfile(fileext = ".txt")
    writeLines(node_ip_pairs, tmp_nodes)
    on.exit(unlink(tmp_nodes), add = TRUE)

    # Local script reads credentials on the COPS management node and passes them through
    # IPMI_PASSWORD/-E. The Shiny process never receives a secret.
    # Runs ipmitool in parallel (xargs -P 100), outputs "node|ip|OK|detail"
    # Pulls: chassis power status + SDR temperature + SEL count
    # Node list is piped via stdin (from the temp file).
    # timeout 5 per attempt, -P 100 parallel → ~510 nodes in ~30s
    local_script <- paste0(
      'IPMI_PASSWORD=$(python3 -c "import json; print(json.load(open(',
      shQuote(creds_file), "))['password'])\") || exit 1; ",
      'test -n "$IPMI_PASSWORD" || { echo "IPMI credentials are empty" >&2; exit 1; }; export IPMI_PASSWORD; ',
      'USER=$(python3 -c "import json; print(json.load(open(',
      shQuote(creds_file), ")).get('username', 'root'))\") || exit 1; export USER; ",
      'test_one() { ',
      '  local name="$1" ip="$2" out temp sel; ',
      '  out=$(timeout 5 ipmitool -I lanplus -H "$ip" -U "$USER" -E chassis power status 2>&1 | tr -d "\\n" | tr -s " "); ',
      '  if ! echo "$out" | grep -q "Chassis Power is"; then ',
      '    echo "$name|$ip|FAIL|$out"; return; ',
      '  fi; ',
      '  temp=$(timeout 5 ipmitool -I lanplus -H "$ip" -U "$USER" -E sdr 2>/dev/null | grep -iE "temp|inlet|exhaust" | head -3 | tr "\\n" ";" | tr -s " "); ',
      '  sel=$(timeout 5 ipmitool -I lanplus -H "$ip" -U "$USER" -E sel info 2>/dev/null | grep "Entries" | awk "{print \\$3}" | tr -d "\\n"); ',
      '  [ -z "$sel" ] && sel="-"; ',
      '  echo "$name|$ip|OK|$out|SEL=$sel|${temp}"; ',
      '}; ',
      'export -f test_one; ',
      'while IFS="|" read name ip; do echo "$name $ip"; done | ',
      'xargs -P 100 -L 1 bash -c "test_one \"\\$0\" \"\\$1\"" 2>&1'
    )

    result <- tryCatch({
      # Run the script locally on the COPS management node.
      out <- system2("bash", c("-c", shQuote(local_script)), stdin = tmp_nodes,
                     stdout = TRUE, stderr = TRUE, timeout = 600)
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

    output$cfg_test_lanplus_result <- renderUI({
      tagList(
        div(class = "ksl-banner",
          strong(sprintf("Tested %d nodes: %d ON, %d OFF, %d FAILED",
                         length(results), length(on_names), length(off_names), length(fail_names)))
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

  # Number of credential-profile rows currently shown in the Edit IPMI modal.
  # "+ Add profile" appends rows with insertUI so typed values are preserved.
  cfg_ipmi_rows <- reactiveVal(5L)

  ksl_ipmi_profile_row <- function(i, profile = list()) {
    fluidRow(
      column(6, textInput(paste0("cfg_ipmi_user_", i),
                          sprintf("Profile %d username", i),
                          value = if (is.null(profile$username)) "" else profile$username)),
      column(6, passwordInput(paste0("cfg_ipmi_pass_", i), "Password",
                              placeholder = if (!is.null(profile$password) && nzchar(profile$password))
                                "Saved — leave blank to keep" else "Password"))
    )
  }

  observeEvent(input$cfg_edit_ipmi, {
    cfg <- ksl_load_clusters()
    ipmi <- cfg$ipmi
    creds_file <- if (is.null(ipmi$creds_file) || !nzchar(ipmi$creds_file))
      KSL_BMC_CREDS else ipmi$creds_file
    saved <- tryCatch(jsonlite::fromJSON(creds_file, simplifyVector = FALSE),
                      error = function(e) list())
    profiles <- saved$profiles
    if (is.null(profiles) || !length(profiles)) {
      profiles <- list(list(id = "profile_1",
                            username = if (is.null(saved$username)) "root" else saved$username,
                            password = if (is.null(saved$password)) "" else saved$password))
    }
    n_rows <- max(5L, length(profiles))
    cfg_ipmi_rows(n_rows)
    profile_rows <- lapply(seq_len(n_rows), function(i) {
      profile <- if (i <= length(profiles)) profiles[[i]] else list()
      ksl_ipmi_profile_row(i, profile)
    })
    showModal(modalDialog(
      title = "Edit IPMI Settings",
      size = "m",
      easyClose = TRUE,
      tagList(
        div(class = "ksl-muted",
            paste0("IPMI runs locally on ", ksl_site()$mgmt, " via ipmitool. No jumphost or SSH-to-self.")),
        textInput("cfg_ipmi_interface", "Interface",
                  value = ipmi$interface, width = "120px"),
        div(class = "ksl-section-title", "BMC credential profiles (tried in order)"),
        div(id = "cfg_ipmi_profiles", profile_rows),
        actionButton("cfg_ipmi_add_profile", "+ Add profile",
                     class = "btn btn-sm btn-secondary"),
        div(class = "ksl-muted",
            "Usernames are case-sensitive. Leave a saved password blank to keep it; leave an unused row blank. ",
            "Credentials are stored only in the protected file (", creds_file,
            "). A successful profile is remembered per node for faster future fetches."),
        numericInput("cfg_ipmi_timeout", "Timeout (seconds)",
                     value = ipmi$timeout_s, min = 1, width = "120px"),
        numericInput("cfg_ipmi_workers", "Parallel workers",
                     value = ipmi$max_workers, min = 1, max = 100, width = "120px"),
        numericInput("cfg_ipmi_cycle_min", "Collection cycle (minutes)",
                     value = if (!is.null(ipmi$collection_cycle_min)) ipmi$collection_cycle_min else 10,
                     min = 1, width = "120px"),
        actionButton("cfg_ipmi_test", "Test Connection",
                     class = "btn btn-info"),
        uiOutput("cfg_ipmi_test_result")
      ),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("cfg_ipmi_save", "Save", class = "btn btn-success")
      )
    ))
  })

  observeEvent(input$cfg_ipmi_add_profile, {
    i <- cfg_ipmi_rows() + 1L
    cfg_ipmi_rows(i)
    # insertUI (not re-render) so values already typed in other rows survive.
    insertUI(selector = "#cfg_ipmi_profiles", where = "beforeEnd",
             ui = ksl_ipmi_profile_row(i))
  })

  observeEvent(input$cfg_ipmi_save, {
    if (!ksl_guard(authenticated, session_role, "admin", session)) return()
    cfg <- ksl_load_clusters()
    cfg$ipmi$execution <- "local"
    cfg$ipmi$interface <- trimws(input$cfg_ipmi_interface)
    cfg$ipmi$timeout_s <- as.integer(input$cfg_ipmi_timeout)
    cfg$ipmi$max_workers <- as.integer(input$cfg_ipmi_workers)
    cfg$ipmi$collection_cycle_min <- as.integer(input$cfg_ipmi_cycle_min)
    creds_file <- cfg$ipmi$creds_file
    if (!nzchar(creds_file)) creds_file <- KSL_BMC_CREDS
    saved <- tryCatch(jsonlite::fromJSON(creds_file, simplifyVector = FALSE),
                      error = function(e) list())
    old_profiles <- saved$profiles
    if (is.null(old_profiles) || !length(old_profiles)) {
      old_profiles <- list(list(id = "profile_1",
                                username = if (is.null(saved$username)) "root" else saved$username,
                                password = if (is.null(saved$password)) "" else saved$password))
    }
    profiles <- list()
    credentials_changed <- FALSE
    for (i in seq_len(cfg_ipmi_rows())) {
      id <- paste0("profile_", i)
      raw_user <- input[[paste0("cfg_ipmi_user_", i)]]
      username <- trimws(if (is.null(raw_user)) "" else raw_user)
      supplied_password <- input[[paste0("cfg_ipmi_pass_", i)]]
      if (is.null(supplied_password)) supplied_password <- ""
      old <- if (i <= length(old_profiles)) old_profiles[[i]] else list()
      old_password <- if (is.null(old$password)) "" else old$password
      password <- if (nzchar(supplied_password)) supplied_password else old_password
      if (nzchar(username) && nzchar(password)) {
        profiles[[length(profiles) + 1L]] <- list(id = id, username = username, password = password)
      }
      old_username <- if (is.null(old$username)) "" else old$username
      if (!identical(username, old_username) || nzchar(supplied_password)) credentials_changed <- TRUE
    }
    if (!length(profiles)) {
      showNotification("Add at least one BMC username and password.", type = "error", duration = 8)
      return()
    }
    if (credentials_changed) {
      # Write the credential file locally on the COPS management node.
      valid_ids <- vapply(profiles, function(x) x$id, "")
      node_credentials <- saved$node_credentials
      if (is.null(node_credentials)) node_credentials <- list()
      node_credentials <- node_credentials[vapply(node_credentials,
        function(x) length(x) == 1 && x %in% valid_ids, logical(1))]
      credential_data <- list(
        username = profiles[[1]]$username,
        password = profiles[[1]]$password,
        profiles = profiles,
        node_credentials = node_credentials)
      creds_json <- jsonlite::toJSON(credential_data, auto_unbox = TRUE, pretty = TRUE)
      inventory <- ksl_inventory_servers(ksl_read_inventory())
      test_bmc <- if (!is.null(inventory) && nrow(inventory) > 0)
        ksl_clean_scalar(inventory$bmc_ip[1]) else ""
      if (!nzchar(test_bmc)) {
        showNotification("No configured BMC is available to validate the credential.",
                         type = "error", duration = 8)
        return()
      }
      # Write to a temp file, validate against a real BMC locally, then install.
      tmp <- tempfile()
      writeLines(creds_json, tmp)
      Sys.chmod(tmp, mode = "0600")
      on.exit(unlink(tmp), add = TRUE)
      tested <- exec_local_bash(ksl_ipmi_cmd(test_bmc, tmp, "chassis power status"))
      if (tested$status != 0) {
        showNotification("Credential validation failed; the working credential was preserved.",
                         type = "error", duration = 8)
        return()
      }
      # Install the validated credential file atomically.
      creds_dir <- dirname(creds_file)
      if (!dir.exists(creds_dir)) dir.create(creds_dir, recursive = TRUE, mode = "0700")
      ksl_write_json_atomic(jsonlite::fromJSON(creds_json, simplifyVector = FALSE),
                            creds_file)
      Sys.chmod(creds_file, mode = "0600")
      ksl_audit_log("ipmi_config", result = "credentials_updated",
                    actor = "user", session_id = session_id)
    }
    ksl_save_clusters(cfg)
    cycle_file <- ksl_site()$ipmi_cycle_file
    cycle_dir <- dirname(cycle_file)
    if (!dir.exists(cycle_dir)) dir.create(cycle_dir, recursive = TRUE, mode = "0700")
    cycle_min <- as.integer(input$cfg_ipmi_cycle_min)
    if (length(cycle_min) == 0L || is.na(cycle_min) || cycle_min < 1L) cycle_min <- 10L
    writeLines(as.character(cycle_min), cycle_file)
    Sys.chmod(cycle_file, mode = "0644")
    removeModal()
    config_reload(config_reload() + 1)
    showNotification("IPMI settings saved", type = "message", duration = 3)
  })

  # --- IPMI test connection from the settings modal -------------------------
  ipmi_test_result <- reactiveVal(NULL)

  output$cfg_ipmi_test_result <- renderUI({
    res <- ipmi_test_result()
    if (is.null(res)) return(NULL)
    if (isTRUE(res$ok)) {
      span(class = "ksl-ok-label", style = "color:#2E7D4F;font-weight:bold;", "OK")
    } else {
      span(class = "ksl-fail-label", style = "color:#B23434;font-weight:bold;", "Failed")
    }
  })

  observeEvent(input$cfg_ipmi_test, {
    inventory <- ksl_inventory_servers(ksl_read_inventory())
    bmc_ip <- if (!is.null(inventory) && nrow(inventory) > 0)
      ksl_clean_scalar(inventory$bmc_ip[1]) else ""
    if (!nzchar(bmc_ip)) {
      ipmi_test_result(list(ok = FALSE, text = "No configured BMC"))
      return()
    }
    # Run ipmitool locally on the COPS management node.
    res <- exec_local_bash(ksl_ipmi_cmd(bmc_ip, KSL_BMC_CREDS,
                                        "chassis power status"))
    power <- ksl_ipmi_power_state(res$stdout, res$stderr)
    ipmi_test_result(list(ok = power %in% c("on", "off"), text = power))
  })

  # --- Network Topology tab -------------------------------------------------

  output$network_overview <- renderUI({ ksl_network_overview_ui(network_model()) })
  output$network_toolbar <- renderUI({ ksl_network_toolbar_ui(network_model()) })
  output$network_main <- renderUI({ ksl_network_main_ui() })

  output$network_infographic <- renderUI({
    ksl_network_infographic_ui(network_model())
  })

  output$network_subnets_table <- DT::renderDT({
    m <- network_model()
    if (is.null(m) || is.null(m$subnets_df) || nrow(m$subnets_df) == 0) return(DT::datatable(data.frame()))
    DT::datatable(m$subnets_df, rownames = FALSE, filter = "top", selection = "single",
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  output$network_interfaces_table <- DT::renderDT({
    m <- network_model()
    if (is.null(m) || is.null(m$interfaces_df) || nrow(m$interfaces_df) == 0) return(DT::datatable(data.frame()))
    df <- m$interfaces_df
    if (!is.null(input$network_search) && nzchar(input$network_search)) {
      q <- tolower(input$network_search)
      keep <- vapply(seq_len(nrow(df)), function(i) {
        any(vapply(df[i, , drop = FALSE], function(x) grepl(q, tolower(as.character(x)), fixed = TRUE), logical(1)))
      }, logical(1))
      df <- df[keep, , drop = FALSE]
    }
    if (!is.null(input$network_filter_subnet) && nzchar(input$network_filter_subnet)) {
      df <- df[grepl(input$network_filter_subnet, df$IPv4, fixed = TRUE), , drop = FALSE]
    }
    if (!is.null(input$network_filter_node) && nzchar(input$network_filter_node)) {
      df <- df[df$Hostname == input$network_filter_node, , drop = FALSE]
    }
    if (!is.null(input$network_filter_class) && nzchar(input$network_filter_class)) {
      df <- df[df$Type == input$network_filter_class, , drop = FALSE]
    }
    DT::datatable(df, rownames = FALSE, filter = "top", selection = "single",
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  output$network_routes_table <- DT::renderDT({
    m <- network_model()
    if (is.null(m) || is.null(m$routes_df) || nrow(m$routes_df) == 0) return(DT::datatable(data.frame()))
    DT::datatable(m$routes_df, rownames = FALSE, filter = "top", selection = "none",
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  output$network_bmc_table <- DT::renderDT({
    m <- network_model()
    if (is.null(m) || is.null(m$bmc_df) || nrow(m$bmc_df) == 0) return(DT::datatable(data.frame()))
    DT::datatable(m$bmc_df, rownames = FALSE, filter = "top", selection = "none",
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  output$network_findings <- renderUI({
    ksl_network_findings_ui(network_model())
  })

  observeEvent(input$network_subnet_click, {
    m <- network_model()
    if (is.null(m) || is.null(input$network_subnet_click) ||
        !nzchar(as.character(input$network_subnet_click))) return()
    s <- m$subnets[[as.character(input$network_subnet_click)]]
    if (is.null(s)) return()
    showModal(modalDialog(
      title = paste("Subnet:", s$cidr),
      size = "l",
      ksl_network_subnet_detail_ui(s),
      easyClose = TRUE,
      footer = modalButton("Close")
    ))
  })

  output$network_download_csv <- downloadHandler(
    filename = function() sprintf("cops-network-%s.csv", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      m <- network_model()
      if (is.null(m) || is.null(m$interfaces_df) || nrow(m$interfaces_df) == 0) {
        writeLines("no data", file)
      } else {
        write.csv(m$interfaces_df, file, row.names = FALSE)
      }
    }
  )

  output$network_download_json <- downloadHandler(
    filename = function() sprintf("cops-network-%s.json", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      m <- network_model()
      if (is.null(m)) {
        writeLines("{}", file)
      } else {
        json <- list(
          generated_at = m$generated_at,
          summary = m[c("node_count", "reachable", "subnet_count", "total_interfaces", "ipv4_count", "ipv6_count")],
          subnets = m$subnets,
          interfaces = m$interfaces,
          findings = m$findings
        )
        jsonlite::write_json(json, file, auto_unbox = TRUE, pretty = TRUE)
      }
    }
  )

  output$network_download_report <- downloadHandler(
    filename = function() sprintf("cops-network-report-%s.txt", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      writeLines(ksl_network_report(network_model()), file)
    }
  )

  # --- Config > Documentation -----------------------------------------------
  output$docs_view <- renderUI({ ksl_docs_ui() })

  observeEvent(input$docs_open, {
    path <- input$docs_select
    if (is.null(path) || !nzchar(path)) return()
    title <- names(ksl_docs_list())[match(path, vapply(ksl_docs_list(), function(d) d$path, character(1)))]
    if (length(title) == 0L) title <- "Documentation"
    showModal(modalDialog(
      title = title,
      size = "l",
      ksl_doc_reader(path),
      easyClose = TRUE,
      footer = modalButton("Close")
    ))
  })

  # --- Data Center Report export -------------------------------------------
  output$export_report_btn <- downloadHandler(
    filename = function() sprintf("cops-data-center-report-%s.html", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      ksl_report_download(view_data(), file, COPS_VERSION)
    }
  )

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
  if (status %in% c("ok") && length(m$value) > 0 &&
      is.numeric(m$value) && !is.na(m$value[1])) {
    # Include the unit in the text so tables are self-describing.
    unit <- if (length(m$unit) > 0) as.character(m$unit)[1] else NULL
    return(ksl_fmt_num(m$value[1], unit, digits))
  }
  switch(status, "unsupported" = "n/a", "not_collected" = "\u2014",
         toupper(gsub("_", " ", status)))
}

shinyApp(ui, server)
