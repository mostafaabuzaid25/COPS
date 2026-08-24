# =============================================================================
# auth_server.R — Shiny server functions for COPS auth
# =============================================================================

#' Initialise auth reactive values and observers inside the main server.
#' This function is meant to be called at the top of app.R's server function.
ksl_auth_server_init <- function(input, output, session, env) {
  # env is the server function environment (to share with app.R)
  assign("session_token", reactiveVal(NULL), envir = env)
  assign("session_user",  reactiveVal(NULL), envir = env)
  assign("session_capabilities", reactiveVal(character(0)), envir = env)
  assign("session_role", reactiveVal("viewer"), envir = env)
  assign("authenticated", reactiveVal(FALSE), envir = env)
  assign("auth_mode", reactiveVal("NORMAL"), envir = env)
  assign("session_id", paste0("s", as.integer(abs(round(rnorm(1) * 1e9)) %% .Machine$integer.max)), envir = env)

  # Initialise DB
  tryCatch(ksl_auth_init(), error = function(e) warning(conditionMessage(e)))

  # Periodically refresh auth mode
  auth_timer <- reactiveTimer(15000)
  observe({
    auth_timer()
    isolate({
      m <- tryCatch(ksl_auth_mode(), error = function(e) "LOCKDOWN")
      auth_mode(m)
      if (m == "LOCKDOWN" || m == "MAINTENANCE") {
        # Force logout during maintenance if not already handled
        if (isTRUE(authenticated())) {
          # Sessions are not immediately revoked here; the session token check below handles it.
        }
      }
    })
  })

  # Validate session token whenever it appears or changes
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
      session_token(NULL)
      session_user(NULL)
      session_capabilities(character(0))
      session_role("viewer")
      authenticated(FALSE)
      return()
    }

    # Re-check access state (ban takes effect immediately)
    u <- as.character(row$username[1])
    state <- ksl_user_access_state(u)
    if (state != "ALLOWED" || ksl_auth_mode() %in% c("MAINTENANCE", "LOCKDOWN")) {
      ksl_session_revoke(tok, "policy_check")
      session$sendCustomMessage("ksl_auth_clear", list())
      session_token(NULL)
      session_user(NULL)
      session_capabilities(character(0))
      session_role("viewer")
      authenticated(FALSE)
      return()
    }

    caps <- ksl_user_capabilities(u)
    session_token(tok)
    session_user(u)
    session_capabilities(caps)
    session_role(ksl_capabilities_to_role(caps))
    authenticated(TRUE)
  })

  # Login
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

    res <- ksl_auth_login(u, totp, source_ip = session$request$REMOTE_ADDR,
                          user_agent = session$request$HTTP_USER_AGENT)
    if (nchar(res) == 64 && grepl("^[a-f0-9]{64}$", res)) {
      # looks like a session token (64 hex)
      session$sendCustomMessage("ksl_auth_token", list(token = res))
      session_token(res)
      session_user(u)
      session_capabilities(ksl_user_capabilities(u))
      session_role(ksl_capabilities_to_role(ksl_user_capabilities(u)))
      authenticated(TRUE)
      ksl_audit_log("login", result = "success", actor = u, session_id = get("session_id", env))
      output$ksl_login_error <- renderUI(NULL)
    } else {
      output$ksl_login_error <- renderUI(div(class = "ksl-login-error", res))
      ksl_audit_log("login", result = "failure", actor = u,
                    session_id = get("session_id", env))
    }
  }, ignoreInit = TRUE)

  # Logout
  observeEvent(input$logout_btn, {
    tok <- session_token()
    if (!is.null(tok)) ksl_session_revoke(tok, "logout")
    session$sendCustomMessage("ksl_auth_clear", list())
    session_token(NULL)
    session_user(NULL)
    session_capabilities(character(0))
    session_role("viewer")
    authenticated(FALSE)
    ksl_audit_log("logout", result = "success", actor = ksl_or_dash(session_user(), "user"),
                  session_id = get("session_id", env))
  }, ignoreInit = TRUE)

  # --- Enrollment flow ---
  output$ksl_login_page <- renderUI({
    if (isTRUE(authenticated())) return(NULL)
    page <- "login"
    if (isTRUE(input$ksl_enroll_start) || isTRUE(input$ksl_back_to_login2)) page <- "enroll"
    if (isTRUE(input$ksl_reset_start)  || isTRUE(input$ksl_back_to_login4)) page <- "reset"
    if (page == "login") ksl_login_ui()
    else if (page == "enroll") ksl_enroll_ui()
    else ksl_reset_ui()
  })

  observeEvent(input$ksl_enroll_start, { output$ksl_login_page <- renderUI(ksl_enroll_ui()) })
  observeEvent(input$ksl_reset_start,  { output$ksl_login_page <- renderUI(ksl_reset_ui()) })
  observeEvent(input$ksl_back_to_login, { output$ksl_login_page <- renderUI(ksl_login_ui()) })
  observeEvent(input$ksl_back_to_login3, { output$ksl_login_page <- renderUI(ksl_login_ui()) })

  # Request enrollment
  observeEvent(input$ksl_enroll_request, {
    u <- ksl_validate_username(input$ksl_enroll_username)
    if (is.null(u)) {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-error", "Invalid username"))
      return()
    }
    res <- ksl_auth_request_enrollment(u, "enrollment", source_ip = session$request$REMOTE_ADDR)
    if (grepl("^[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}$", res)) {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-success",
        "If your account is allowed, an enrollment code was sent to ",
        ksl_institutional_email_for(u), "."))
    } else {
      output$ksl_enroll_status <- renderUI(div(class = "ksl-login-error", res))
    }
  })

  # Request reset
  observeEvent(input$ksl_reset_request, {
    u <- ksl_validate_username(input$ksl_reset_username)
    if (is.null(u)) {
      output$ksl_reset_status <- renderUI(div(class = "ksl-login-error", "Invalid username"))
      return()
    }
    res <- ksl_auth_request_enrollment(u, "reset", source_ip = session$request$REMOTE_ADDR)
    if (grepl("^[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}$", res)) {
      output$ksl_reset_status <- renderUI(div(class = "ksl-login-success",
        "If your account is allowed, a reset code was sent to ",
        ksl_institutional_email_for(u), "."))
    } else {
      output$ksl_reset_status <- renderUI(div(class = "ksl-login-error", res))
    }
  })

  # --- Config tab integration ---
  output$config_view <- renderUI({
    if (!isTRUE(authenticated())) return(ksl_login_ui())
    if (!ksl_user_has_capability(session_user(), "auth:users:view") &&
        !ksl_user_has_capability(session_user(), "auth:mail:view")) {
      return(div(class = "ksl-muted", "Config requires authentication-admin privileges."))
    }
    tagList(
      h3("COPS Configuration"),
      tabsetPanel(
        tabPanel("Authentication", ksl_auth_config_ui()),
        tabPanel("Users & Access", ksl_user_access_ui()),
        tabPanel("Color Scheme", uiOutput("cfg_color_scheme")),
        tabPanel("Clusters", uiOutput("cluster_config_ui"))
      )
    )
  })

  # --- Auth status summary ---
  output$auth_status_summary <- renderUI({
    req(authenticated())
    div(
      p(strong("Identity Source: "), "Linux / SSSD"),
      p(strong("Current Mode: "), auth_mode()),
      p(strong("Your User: "), session_user()),
      p(strong("Your Role: "), session_role()),
      p(strong("Your Capabilities: "), paste(session_capabilities(), collapse = ", "))
    )
  })

  # --- Mail summary ---
  output$auth_mail_summary <- renderUI({
    req(authenticated())
    d <- ksl_discover_mail()
    div(
      p(strong("Detected Transport: "), d$transport),
      p(strong("Ready: "), if(d$ready) "Yes" else "No"),
      p(strong("Reason: "), d$reason),
      p(strong("COPS Mail Access: "), "READ ONLY")
    )
  })

  # --- Users & access admin ---
  auth_user_search_rv <- reactiveVal("")
  auth_user_detail_rv <- reactiveVal(NULL)

  observeEvent(input$auth_user_search_btn, {
    auth_user_search_rv(input$auth_user_search)
  })
  observeEvent(input$auth_user_refresh, {
    auth_user_search_rv(input$auth_user_search)
  })

  output$auth_user_table <- DT::renderDT({
    req(ksl_user_has_capability(session_user(), "auth:users:view"))
    q <- isolate(auth_user_search_rv())
    df <- ksl_user_access_search(q, limit = 100L)
    if (nrow(df) == 0) df <- data.frame(username = character(), state = character(),
                                         updated_at = character(), stringsAsFactors = FALSE)
    DT::datatable(df[, c("username", "state", "updated_at", "updated_by")],
                  selection = "single", options = list(pageLength = 10))
  })

  observeEvent(input$auth_user_table_rows_selected, {
    req(authenticated())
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
      p(strong("Linux account: "), if(exists) "Found" else "Not found"),
      p(strong("COPS Access: "), state),
      p(strong("Groups: "), if(nzchar(groups)) groups else "-"),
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
    req(authenticated(), ksl_user_has_capability(session_user(), "auth:users:manage"))
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    ksl_user_allow(u, actor = session_user(), reason = input$auth_user_reason)
    showNotification(paste("Allowed", u), type = "message", session = session)
    auth_user_detail_rv(NULL)
  })

  observeEvent(input$auth_user_ban, {
    req(authenticated(), ksl_user_has_capability(session_user(), "auth:users:manage"))
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    ksl_user_ban(u, actor = session_user(), reason = input$auth_user_reason)
    showNotification(paste("Banned", u, "and revoked sessions"), type = "message", session = session)
    auth_user_detail_rv(NULL)
  })

  observeEvent(input$auth_user_revoke, {
    req(authenticated(), ksl_user_has_capability(session_user(), "auth:sessions:revoke"))
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    ksl_session_revoke_all_user(u, "admin_ui")
    showNotification(paste("Revoked sessions for", u), type = "message", session = session)
    auth_user_detail_rv(NULL)
  })

  # --- Audit log in config ---
  output$auth_audit_filters <- renderUI({
    req(authenticated(), ksl_user_has_capability(session_user(), "auth:audit:view"))
    fluidRow(
      column(4, textInput("auth_audit_user", "User", value = "")),
      column(4, textInput("auth_audit_event", "Event", value = "")),
      column(4, actionButton("auth_audit_refresh", "Refresh", class = "btn btn-sm"))
    )
  })

  output$auth_audit_table <- DT::renderDT({
    req(authenticated(), ksl_user_has_capability(session_user(), "auth:audit:view"))
    input$auth_audit_refresh
    df <- ksl_auth_audit_query(input$auth_audit_user, input$auth_audit_event, limit = 1000L)
    DT::datatable(df, options = list(pageLength = 25, order = list(list(0, 'desc'))))
  })
}
