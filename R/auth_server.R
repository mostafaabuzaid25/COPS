# =============================================================================
# auth_server.R — Shiny server functions for COPS auth
# =============================================================================

#' Initialise auth reactive values and observers inside the main server.
#' This function is meant to be called at the top of app.R's server function.
cops_auth_server_init <- function(input, output, session, env) {
  # env is the server function environment (to share with app.R)
  assign("session_token", reactiveVal(NULL), envir = env)
  assign("session_user",  reactiveVal(NULL), envir = env)
  assign("session_capabilities", reactiveVal(character(0)), envir = env)
  assign("session_role", reactiveVal("viewer"), envir = env)
  assign("authenticated", reactiveVal(FALSE), envir = env)
  assign("auth_mode", reactiveVal("NORMAL"), envir = env)
  assign("session_id", paste0("s", as.integer(abs(round(rnorm(1) * 1e9)) %% .Machine$integer.max)), envir = env)

  # Initialise DB
  tryCatch(cops_auth_init(), error = function(e) warning(conditionMessage(e)))

  # Periodically refresh auth mode
  auth_timer <- reactiveTimer(15000)
  observe({
    auth_timer()
    isolate({
      m <- tryCatch(cops_auth_mode(), error = function(e) "LOCKDOWN")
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
  observeEvent(input$cops_session_token, {
    tok <- input$cops_session_token
    if (!is.character(tok) || !nzchar(tok)) {
      session_token(NULL)
      session_user(NULL)
      session_capabilities(character(0))
      session_role("viewer")
      authenticated(FALSE)
      return()
    }
    row <- cops_session_validate(tok, source_ip = session$request$REMOTE_ADDR)
    if (is.null(row)) {
      session$sendCustomMessage("cops_auth_clear", list())
      session_token(NULL)
      session_user(NULL)
      session_capabilities(character(0))
      session_role("viewer")
      authenticated(FALSE)
      return()
    }

    # Re-check access state (ban takes effect immediately)
    u <- as.character(row$username[1])
    state <- cops_user_access_state(u)
    if (state != "ALLOWED" || cops_auth_mode() %in% c("MAINTENANCE", "LOCKDOWN")) {
      cops_session_revoke(tok, "policy_check")
      session$sendCustomMessage("cops_auth_clear", list())
      session_token(NULL)
      session_user(NULL)
      session_capabilities(character(0))
      session_role("viewer")
      authenticated(FALSE)
      return()
    }

    caps <- cops_user_capabilities(u)
    session_token(tok)
    session_user(u)
    session_capabilities(caps)
    session_role(cops_capabilities_to_role(caps))
    authenticated(TRUE)
  })

  # Login
  observeEvent(input$cops_login_btn, {
    u <- cops_validate_username(input$cops_login_username)
    if (is.null(u)) {
      output$cops_login_error <- renderUI(div(class = "cops-login-error", "Invalid username"))
      return()
    }
    totp <- cops_or_dash(input$cops_login_totp, "")
    if (!grepl("^[0-9]{6}$", totp)) {
      output$cops_login_error <- renderUI(div(class = "cops-login-error", "Enter a 6-digit code"))
      return()
    }

    res <- cops_auth_login(u, totp, source_ip = session$request$REMOTE_ADDR,
                          user_agent = session$request$HTTP_USER_AGENT)
    if (nchar(res) == 64 && grepl("^[a-f0-9]{64}$", res)) {
      # looks like a session token (64 hex)
      session$sendCustomMessage("cops_auth_token", list(token = res))
      session_token(res)
      session_user(u)
      session_capabilities(cops_user_capabilities(u))
      session_role(cops_capabilities_to_role(cops_user_capabilities(u)))
      authenticated(TRUE)
      cops_audit_log("login", result = "success", actor = u, session_id = get("session_id", env))
      output$cops_login_error <- renderUI(NULL)
    } else {
      output$cops_login_error <- renderUI(div(class = "cops-login-error", res))
      cops_audit_log("login", result = "failure", actor = u,
                    session_id = get("session_id", env))
    }
  }, ignoreInit = TRUE)

  # Logout
  observeEvent(input$logout_btn, {
    tok <- session_token()
    if (!is.null(tok)) cops_session_revoke(tok, "logout")
    session$sendCustomMessage("cops_auth_clear", list())
    session_token(NULL)
    session_user(NULL)
    session_capabilities(character(0))
    session_role("viewer")
    authenticated(FALSE)
    cops_audit_log("logout", result = "success", actor = cops_or_dash(session_user(), "user"),
                  session_id = get("session_id", env))
  }, ignoreInit = TRUE)

  # --- Enrollment flow ---
  output$cops_login_page <- renderUI({
    if (isTRUE(authenticated())) return(NULL)
    page <- "login"
    if (isTRUE(input$cops_enroll_start) || isTRUE(input$cops_back_to_login2)) page <- "enroll"
    if (isTRUE(input$cops_reset_start)  || isTRUE(input$cops_back_to_login4)) page <- "reset"
    if (page == "login") cops_login_ui()
    else if (page == "enroll") cops_enroll_ui()
    else cops_reset_ui()
  })

  observeEvent(input$cops_enroll_start, { output$cops_login_page <- renderUI(cops_enroll_ui()) })
  observeEvent(input$cops_https_ca_start, { output$cops_login_page <- renderUI(cops_https_ca_ui()) })
  observeEvent(input$cops_reset_start,  { output$cops_login_page <- renderUI(cops_reset_ui()) })
  observeEvent(input$cops_back_to_login_ca, { output$cops_login_page <- renderUI(cops_login_ui()) })
  observeEvent(input$cops_back_to_login, { output$cops_login_page <- renderUI(cops_login_ui()) })
  observeEvent(input$cops_back_to_login3, { output$cops_login_page <- renderUI(cops_login_ui()) })

  observeEvent(input$cops_https_ca_send, {
    message <- cops_auth_request_https_ca(input$cops_https_ca_username,
                                          source_ip = session$request$REMOTE_ADDR)
    output$cops_https_ca_status <- renderUI(
      div(class = "cops-login-success", message)
    )
  })

  # Request enrollment
  observeEvent(input$cops_enroll_request, {
    u <- cops_validate_username(input$cops_enroll_username)
    if (is.null(u)) {
      output$cops_enroll_status <- renderUI(div(class = "cops-login-error", "Invalid username"))
      return()
    }
    res <- cops_auth_request_enrollment(u, "enrollment", source_ip = session$request$REMOTE_ADDR)
    if (grepl("^[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}$", res)) {
      output$cops_enroll_status <- renderUI(div(class = "cops-login-success",
        "If your account is allowed, an enrollment code was sent to ",
        cops_institutional_email_for(u), "."))
    } else {
      output$cops_enroll_status <- renderUI(div(class = "cops-login-error", res))
    }
  })

  # Request reset
  observeEvent(input$cops_reset_request, {
    u <- cops_validate_username(input$cops_reset_username)
    if (is.null(u)) {
      output$cops_reset_status <- renderUI(div(class = "cops-login-error", "Invalid username"))
      return()
    }
    res <- cops_auth_request_enrollment(u, "reset", source_ip = session$request$REMOTE_ADDR)
    if (grepl("^[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}-[0-9A-Z]{8}$", res)) {
      output$cops_reset_status <- renderUI(div(class = "cops-login-success",
        "If your account is allowed, a reset code was sent to ",
        cops_institutional_email_for(u), "."))
    } else {
      output$cops_reset_status <- renderUI(div(class = "cops-login-error", res))
    }
  })

  # --- Config tab integration ---
  output$config_view <- renderUI({
    if (!isTRUE(authenticated())) return(cops_login_ui())
    if (!cops_user_has_capability(session_user(), "auth:users:view") &&
        !cops_user_has_capability(session_user(), "auth:mail:view")) {
      return(div(class = "cops-muted", "Config requires authentication-admin privileges."))
    }
    tagList(
      h3("COPS Configuration"),
      tabsetPanel(
        tabPanel("Authentication", cops_auth_config_ui()),
        tabPanel("Users & Access", cops_user_access_ui()),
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
    d <- cops_discover_mail()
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
    req(cops_user_has_capability(session_user(), "auth:users:view"))
    q <- isolate(auth_user_search_rv())
    df <- cops_user_access_search(q, limit = 100L)
    if (nrow(df) == 0) {
      df <- data.frame(username = character(), state = character(),
                       updated_at = character(), updated_by = character(),
                       stringsAsFactors = FALSE)
    }
    DT::datatable(df[, c("username", "state", "updated_at", "updated_by")],
                  selection = "single", options = list(pageLength = 10))
  })

  observeEvent(input$auth_user_table_rows_selected, {
    req(authenticated())
    df <- cops_user_access_search(isolate(auth_user_search_rv()), limit = 100L)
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
    exists <- cops_server_user_exists(u)
    state <- cops_user_access_state(u)
    groups <- paste(cops_get_server_groups(u), collapse = ", ")
    sessions <- cops_session_count(u)

    tagList(
      h4(u),
      p(strong("Linux account: "), if(exists) "Found" else "Not found"),
      p(strong("COPS Access: "), state),
      p(strong("Groups: "), if(nzchar(groups)) groups else "-"),
      p(strong("Active Sessions: "), sessions),
      if (cops_user_has_capability(session_user(), "auth:users:manage")) {
        tagList(
          textInput("auth_user_reason", "Reason", value = "", placeholder = "Reason for change"),
          if (state != "ALLOWED") actionButton("auth_user_allow", "Allow User", class = "btn btn-success") else NULL,
          if (state == "ALLOWED") actionButton("auth_user_send_ca", "Email HTTPS CA", class = "btn btn-primary") else NULL,
          if (state != "BANNED") actionButton("auth_user_ban",   "Ban User",   class = "btn btn-danger") else NULL,
          actionButton("auth_user_revoke", "Revoke All Sessions", class = "btn btn-warning")
        )
      } else NULL
    )
  })

  observeEvent(input$auth_user_allow, {
    req(authenticated(), cops_user_has_capability(session_user(), "auth:users:manage"))
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    cops_user_allow(u, actor = session_user(), reason = input$auth_user_reason)
    sent <- cops_send_access_approved_email(u)
    showNotification(if (sent) paste("Allowed and sent HTTPS CA to", u) else paste("Allowed", u, "but HTTPS CA email failed"),
                     type = if (sent) "message" else "error", session = session)
    auth_user_detail_rv(NULL)
  })

  observeEvent(input$auth_user_send_ca, {
    req(authenticated(), cops_user_has_capability(session_user(), "auth:users:manage"))
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    sent <- cops_send_https_ca_email(u, reason = paste0("admin_selected:", session_user()))
    showNotification(if (sent) paste("HTTPS CA sent to", u) else paste("Could not email HTTPS CA to", u),
                     type = if (sent) "message" else "error", session = session)
  })

  observeEvent(input$auth_user_ban, {
    req(authenticated(), cops_user_has_capability(session_user(), "auth:users:manage"))
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    cops_user_ban(u, actor = session_user(), reason = input$auth_user_reason)
    showNotification(paste("Banned", u, "and revoked sessions"), type = "message", session = session)
    auth_user_detail_rv(NULL)
  })

  observeEvent(input$auth_user_revoke, {
    req(authenticated(), cops_user_has_capability(session_user(), "auth:sessions:revoke"))
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    cops_session_revoke_all_user(u, "admin_ui")
    showNotification(paste("Revoked sessions for", u), type = "message", session = session)
    auth_user_detail_rv(NULL)
  })

  # --- Audit log in config ---
  output$auth_audit_filters <- renderUI({
    req(authenticated(), cops_user_has_capability(session_user(), "auth:audit:view"))
    fluidRow(
      column(4, textInput("auth_audit_user", "User", value = "")),
      column(4, textInput("auth_audit_event", "Event", value = "")),
      column(4, actionButton("auth_audit_refresh", "Refresh", class = "btn btn-sm"))
    )
  })

  output$auth_audit_table <- DT::renderDT({
    req(authenticated(), cops_user_has_capability(session_user(), "auth:audit:view"))
    input$auth_audit_refresh
    df <- cops_auth_audit_query(input$auth_audit_user, input$auth_audit_event, limit = 1000L)
    DT::datatable(df, options = list(pageLength = 25, order = list(list(0, 'desc'))))
  })
}
