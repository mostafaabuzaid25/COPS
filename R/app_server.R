server <- function(input, output, session) {

  # --- Global action-busy contract -------------------------------------------
  # Monotonic message sequence for the request-correlated busy contract
  # (www/action-busy.js).  session$userData$.cops_action_seq orders
  # cops:action-state messages per session and is shared with module server
  # functions via cops_send_action_state(); .cops_flush_seq numbers the
  # post-flush acknowledgements the client uses to free synchronous
  # (unclaimed) controls.
  session$userData$.cops_action_seq <- 0
  .cops_flush_seq  <- 0L
  # once = FALSE is load-bearing: shiny's onFlushed default (once = TRUE)
  # would fire a single ack after the first flush and then unregister —
  # every later unclaimed pending control (rack slots, PDU rails, plain
  # data-cops-input elements) would leak until the unconfirmed timer
  # flagged it.  The client releases those controls on EVERY flush-ack.
  session$onFlushed(function() {
    .cops_flush_seq <<- .cops_flush_seq + 1L
    tryCatch(
      session$sendCustomMessage("cops:flush-ack", list(seq = .cops_flush_seq)),
      error = function(e) NULL)
  }, once = FALSE)

  # --- Login layer (Linux identity + COPS password) --------------------------
  # COPS authentication uses Linux/SSSD identity, local access policy,
  # emailed temporary passwords, forced first-use change, and Linux groups.
  # HTTPS protects transport; no client certificate or device gate is used.
  request_source_ip <- cops_request_source_ip(session$request)

  authenticated  <- reactiveVal(FALSE)
  auth_ready     <- reactiveVal(FALSE)
  session_user   <- reactiveVal(NULL)
  session_token  <- reactiveVal(NULL)
  # Publish the session token for the API transport layer: cops_call()s
  # issued inside this session's reactives attach it as X-COPS-Session so
  # the backend binds the actor to THIS authenticated session instead of
  # trusting a caller-chosen header.
  session$userData$cops_session_token <- session_token
  # Job-stream channel: browser CopsJobStream subscriptions ride the
  # authenticated Shiny websocket (spec §39-A); REST events?after= stays
  # the fallback (§41).  Deferred until authentication — the login page
  # never subscribes to job events (wired once in the auth observer).
  session_capabilities <- reactiveVal(character(0))
  session_role   <- reactiveVal("viewer")
  auth_mode      <- reactiveVal(cops_auth_mode())
  session_id     <- paste0("s", as.integer(abs(round(rnorm(1) * 1e9)) %% .Machine$integer.max))

  # Session-phase timings land in the diagnostics log so slow startups
  # (auth restore, module wiring, snapshot hydration, first flush) are
  # measurable on real deployments — not only in fixtures.
  session_t0 <- proc.time()[[3L]]
  session_perf <- function(event, details = list()) {
    cops_diag_log("session-perf", event, event, details = c(
      list(sid = session_id,
           ms = round(unname(proc.time()[[3L]] - session_t0) * 1000)),
      details))
  }
  session_perf("session_enter")

  login_page_state <- reactiveVal("login")
  password_change_user_rv <- reactiveVal(NULL)
  password_change_token_rv <- reactiveVal(NULL)
  rules_trigger    <- reactiveVal(0)
  notify_ui_trigger <- reactiveVal(0)
  report_assets_trigger <- reactiveVal(0)
  report_regeneration_state <- reactiveVal(list(status = "idle", message = ""))
  report_regeneration_proc <- reactiveVal(NULL)
  console_grants <- reactiveVal(list())

  revoke_console_session <- function(token) {
    if (is.character(token) && length(token) == 1L && nzchar(token)) {
      tryCatch(cops_console_remove_by_auth_session(token), error = function(e) NULL)
    }
    invisible(NULL)
  }
  track_console_grant <- function(grant) {
    if (is.list(grant) && nzchar(cops_or_dash(grant$session_id, ""))) {
      console_grants(c(console_grants(), list(grant)))
    }
    invisible(grant)
  }
  session_capability_allowed <- function(capability) {
    cops_capability_allowed(authenticated, session_user, capability, session_token)
  }
  # Read-only render gates use the capabilities established by login/session
  # revalidation. Do not fork getent/id processes from every output invalidation;
  # the 15-second auth timer refreshes this cache, while actions and downloads
  # continue to call the fresh backend guard above.
  session_capability_cached <- function(capability) {
    caps <- as.character(session_capabilities() %||% character(0))
    isTRUE(authenticated()) && identical(auth_mode(), "NORMAL") &&
      (identical(caps, "*") || capability %in% caps)
  }

  # --- Agent Management admin page (Target Agent fleet/enrollment/updates) ---
  # Lazy module activation: its observers/API queries register on the first
  # Config open, not for a user who only lands on Racks (init-once below).
  agent_mgmt_ready <- reactiveVal(FALSE)

  # --- VMs kanban board (virt discovery records, not profiles) --------
  vms_fleet_trigger <- reactiveVal(0)
  observeEvent(input$vms_refresh, {
    vms_fleet_trigger(vms_fleet_trigger() + 1)
  }, ignoreInit = FALSE)
  output$vms_board <- renderUI({
    vms_fleet_trigger()
    res <- tryCatch(
      cops_agent_api(function() cops_svc_agent_list(
                       cops_or_dash(session_user(), "")),
                     "agent-list",
                     actor = cops_or_dash(session_user(), "")),
      error = function(e) NULL)
    # Distinguish "API failed" from "fleet empty" — a thrown error or
    # ok=FALSE must not render the enroll-agents empty state during an
    # outage (same cops_ds_alert convention the agent surfaces use).
    if (!isTRUE(res$ok))
      return(cops_ds_alert("agent fleet unavailable — retry", "warn"))
    df <- cops_rows_to_df(res$data$agents)
    cops_vms_board(df)
  })

  session_data_allowed <- function(global_capability = "nodes:view") {
    # Preserve the exact capability strings issued by the backend. Do not
    # reconstruct them from normalized cluster names; this cache gates only
    # presentation and is refreshed by the full backend revalidation timer.
    caps <- as.character(session_capabilities() %||% character(0))
    if ((identical(caps, "*") || global_capability %in% caps) &&
        session_capability_cached(global_capability)) return(TRUE)
    cluster_caps <- caps[grepl("^cluster:[A-Za-z0-9._-]+:(view|operate)$",
                               caps, perl = TRUE)]
    length(cluster_caps) > 0L && any(vapply(cluster_caps,
      session_capability_cached, logical(1)))
  }
  session_data_allowed_fresh <- function(global_capability = "nodes:view") {
    caps <- as.character(session_capabilities() %||% character(0))
    if ((identical(caps, "*") || global_capability %in% caps) &&
        session_capability_allowed(global_capability)) return(TRUE)
    cluster_caps <- caps[grepl("^cluster:[A-Za-z0-9._-]+:(view|operate)$",
                               caps, perl = TRUE)]
    length(cluster_caps) > 0L && any(vapply(cluster_caps,
      session_capability_allowed, logical(1)))
  }

  # First-run setup wizard replaces the login page while the deployment is
  # incomplete (setup state file exists and state != READY).  Token-gated —
  # the token was printed by bin/cops-first-install for the installing
  # operator.  On a READY deployment the same branch offers the post-login
  # "Get Started" checklist instead.
  setup_mode <- isTRUE(tryCatch(cops_setup_required(), error = function(e) FALSE))
  if (setup_mode) {
    cops_setup_wizard_server(input, output, session,
                             session_user = reactive("setup"),
                             session_token = session_token)
  } else {
    # Post-setup onboarding: a persistent, dismissible checklist card on the
    # landing view once the deployment is READY — gated to operators who can
    # actually act on the items (config:admin or the wildcard grant).
    cops_getstarted_server(input, output, session,
                           authenticated = authenticated,
                           session_user = session_user,
                           can_manage = function()
                             session_capability_cached("config:admin"))
  }

  # Bind the login-flow status outputs unconditionally so their client-side
  # uiOutput bindings resolve immediately instead of sitting recalculating
  # until a login attempt re-assigns them.
  output$cops_login_error <- renderUI(NULL)
  output$cops_enroll_status <- renderUI(NULL)
  output$cops_reset_status <- renderUI(NULL)
  output$cops_password_change_status <- renderUI(NULL)

  output$login_page <- renderUI({
    if (!isTRUE(auth_ready())) return(NULL)
    if (isTRUE(authenticated())) return(NULL)
    if (isTRUE(tryCatch(cops_setup_required(), error = function(e) FALSE))) {
      session$sendCustomMessage("cops:ui-ready", list(authenticated = FALSE))
      return(cops_setup_wizard_ui())
    }
    if (!isTRUE(COPS_AUTH_STARTUP_READY)) {
      session$sendCustomMessage("cops:ui-ready", list(authenticated = FALSE))
      return(cops_auth_unavailable_ui())
    }
    # Root-CA delivery is an optional public utility selected by the user. CA
    # availability is deliberately absent from this access decision: a bad or
    # missing CA asset must never replace or disable the normal sign-in form.
    page <- login_page_state()
    ui <- switch(page,
      "login" = cops_login_ui(),
      "enroll" = cops_first_time_password_ui(),
      "reset" = cops_reset_ui(),
      "password_change" = cops_password_change_ui(password_change_user_rv()),
      cops_login_ui()
    )
    session_perf("login_render", list(page = page))
    session$sendCustomMessage("cops:ui-ready", list(authenticated = FALSE))
    ui
  })

  output$main_app <- renderUI({
    if (!isTRUE(auth_ready())) return(NULL)
    if (!isTRUE(authenticated())) return(NULL)
    shell_t0 <- proc.time()[[3L]]
    ui <- cops_main_app_ui()
    session_perf("shell_render",
                 list(render_ms = round(unname(proc.time()[[3L]] - shell_t0) * 1000)))
    # ui-ready fires when the shell has actually flushed to the browser —
    # it means "app bar + nav + Racks skeleton are on screen", not "every
    # data-heavy output finished".  The splash clears at first real paint.
    session$onFlushed(function() {
      session_perf("shell_flushed")
      session$sendCustomMessage("cops:ui-ready", list(authenticated = TRUE))
    }, once = TRUE)
    ui
  })

  # --- Lazy tab bodies -------------------------------------------------------
  # Hidden tab bodies build on first activation only.  req(main_nav) keeps
  # their renderers cold through the authenticated first paint; Shiny keeps
  # the rendered DOM when the operator leaves the tab, so revisits are cheap.
  output$vms_body <- renderUI({
    req(input$main_nav == "VMs")
    cops_vms_workspace_ui()
  })
  output$slurm_body <- renderUI({
    req(input$main_nav == "Slurm")
    t0 <- proc.time()[[3L]]
    on.exit(session_perf("render_slurm",
      list(render_ms = round(unname(proc.time()[[3L]] - t0) * 1000))), add = TRUE)
    cops_clusters_workspace_ui()
  })
  output$network_body <- renderUI({
    req(input$main_nav == "Network Topology")
    cops_network_tab()
  })
  output$workload_body <- renderUI({
    req(input$main_nav == "Workloads")
    if (!session_capability_cached("workload:view"))
      return(div(class = "cops-muted",
        "You do not have permission to view the Users & Workloads workspace."))
    cops_workload_ui("workloads")
  })

  # Module server + workspace-open audit arm on the first tab activation.
  workload_ready <- reactiveVal(FALSE)
  observe({
    if (!identical(input$main_nav, "Workloads") ||
        !isTRUE(authenticated()) ||
        !session_capability_cached("workload:view") ||
        isTRUE(isolate(workload_ready()))) return()
    workload_ready(TRUE)
    tryCatch(cops_audit_log("workload.workspace.open",
                            target = "workloads", result = "ok",
                            actor = cops_or_dash(session_user(), ""),
                            email = FALSE), error = function(e) NULL)
    cops_workload_server("workloads", authenticated, session_user,
                         session_token, session_capability_cached)
  })

  # One-time post-auth wiring: the login page never opens the job stream,
  # and a Racks-only session never initializes the admin subsystems.
  # Deferred past the shell flush: these register tab-scoped outputs and
  # poll subscriptions that the landing DOM does not bind, so running them
  # inline only delays first paint (measured ~0.8s on fixture).
  auth_init_done <- reactiveVal(FALSE)
  observe({
    if (!isTRUE(authenticated()) || isTRUE(isolate(auth_init_done()))) return()
    auth_init_done(TRUE)
    # delay>0 so the first rack-view flush wins the event loop: these
    # registrations are tab-scoped and invisible until the operator navigates
    # away from Racks, so a short deferral costs nothing and shaves the
    # landing critical path.
    cops_later(function() {
      wire_t0 <- proc.time()[[3L]]
      tryCatch(cops_job_stream_wire(session), error = function(e) NULL)
      tryCatch(cops_jobs_active_indicator_wire(session), error = function(e) NULL)
      cops_rule_server(input, output, session, rules_trigger, view_data, session_role,
                       authenticated, session_user, session_token,
                       session_capability_cached)
      cops_custom_rule_server(input, output, session, notify_ui_trigger, view_data,
                              session_role, authenticated, session_user, session_token,
                              session_capability_cached)
      session_perf("auth_wiring",
                   list(wire_ms = round(unname(proc.time()[[3L]] - wire_t0) * 1000)))
    }, delay = 2)
  })

  # The AI assistant shell is app-wide (floating launcher) — it registers at
  # session start, not on first Config open, and hides itself when the
  # provider is disabled or the session lacks ai:use.
  cops_ai_assistant_server(input, output, session,
                           session_capability = session_capability_cached,
                           session_user = session_user,
                           session_token = session_token,
                           context_data = function() {
                             d <- view_data()
                             if (is.list(d)) {
                               # Wire every other app surface the session
                               # can reach: workload findings (violations),
                               # inventory registry rows.  All read-only,
                               # capability-filtered by the same session.
                               extra <- list(
                                 workload_findings = function() {
                                   pg <- cops_workload_findings_page(
                                     params = list(state = "active"))
                                   pg$rows %||% pg$items %||% pg
                                 },
                                 inventory_rows = function()
                                   cops_inventory_rows_revision())
                               for (nm in names(extra)) {
                                 sec <- tryCatch(extra[[nm]](),
                                                 error = function(e) NULL)
                                 if (is.list(sec) && length(sec))
                                   d[[nm]] <- sec
                               }
                             }
                             d
                           })

  # Config-scoped admin subsystems + the agent fleet module initialize on
  # the first Config open — registering them once per session, not per visit.
  observe({
    if (!identical(input$main_nav, "Config") || !isTRUE(authenticated()) ||
        isTRUE(isolate(agent_mgmt_ready()))) return()
    agent_mgmt_ready(TRUE)
    cops_agent_server("agent_mgmt", actor = session_user)
    cops_notify_config_server(input, output, session, notify_ui_trigger,
                              authenticated, session_user, session_token,
                              session_capability_cached)
    cops_security_config_server(input, output, session,
                                authenticated, session_user, session_token,
                                session_capability_cached)
    cops_bmc_creds_server(input, output, session,
                          session_user = session_user,
                          session_token = session_token,
                          authorized = function()
                            session_capability_cached("bmc:creds:manage"))
    cops_backup_server(input, output, session,
                       session_user = session_user,
                       authorized = function()
                         session_capability_cached("backup:manage"))
    cops_ai_server(input, output, session,
                   session_capability = session_capability_cached,
                   session_user = session_user,
                   session_token = session_token)
  })

  # Session token persistence via localStorage (ignore the empty initial value;
  # the token is sent from the browser after the page is fully loaded).
  observeEvent(input$cops_session_token, {
    on.exit({
      auth_ready(TRUE)
      session_perf("auth_token_done")
    }, add = TRUE)
    session_perf("auth_token_received")
    if (!isTRUE(COPS_AUTH_STARTUP_READY)) {
      authenticated(FALSE)
      return()
    }
    tok <- input$cops_session_token
    if (identical(tok, "__COPS_NO_SESSION__")) tok <- ""
    # A session activated synchronously at server start (CAS ?ticket
    # callback, ?cops_auth transfer redeem, or a fresh login) already owns
    # the auth state — the init-time token report is the STALE pre-login
    # localStorage value, and the fresh token echo rides the
    # cops_auth_token message and re-fires this observer.  Never let a
    # stale init value wipe a live session (that wipe/re-auth race showed
    # the login page for seconds after a CAS redirect).
    if (isTRUE(authenticated()) && !is.null(session_token()) &&
        !identical(as.character(tok)[1L] %||% "",
                   as.character(session_token())[1L] %||% "")) {
      return()
    }
    if (!is.character(tok) || !nzchar(tok)) {
      revoke_console_session(session_token())
      session_token(NULL)
      session_user(NULL)
      session_capabilities(character(0))
      session_role("viewer")
      authenticated(FALSE)
      return()
    }

    # Restored-session fast path: token validation + access state +
    # password state + capability set resolve in ONE context pass
    # (one runtime-DB open, one auth-DB open, one getent, one `id`).
    ctx_t0 <- proc.time()[[3L]]
    sc <- cops_auth_session_context(tok, source_ip = session$request$REMOTE_ADDR)
    session_perf("auth_context", list(
      ok = isTRUE(sc$ok),
      reason = if (isTRUE(sc$ok)) "" else as.character(sc$reason %||% "?"),
      ctx_ms = round(unname(proc.time()[[3L]] - ctx_t0) * 1000)))
    if (!isTRUE(sc$ok)) {
      if (identical(sc$reason, "policy_check")) cops_session_revoke(tok, "policy_check")
      revoke_console_session(tok)
      session$sendCustomMessage("cops_auth_clear", list())
      session_token(NULL); session_user(NULL); session_capabilities(character(0))
      session_role("viewer"); authenticated(FALSE)
      return()
    }

    u <- sc$ctx$username
    caps <- sc$ctx$capabilities
    session_token(tok); session_user(u); session_capabilities(caps)
    session_role(cops_capabilities_to_role(caps))
    authenticated(TRUE)
    # ignoreInit = FALSE: the hidden input's DOM value is pre-populated from
    # localStorage before input binding (auth_ui.R), so the token rides the
    # websocket init message and auth starts with the first flush instead of
    # a second round trip after shiny:sessioninitialized.
  }, ignoreInit = FALSE)

  # later::later callbacks run without a reactive domain — showNotification,
  # update*Inputs and friends crash with "attempt to apply non-function"
  # (killing the app) unless the session domain is restored.  Route every
  # deferred callback through cops_later so the domain travels with it.
  cops_later <- function(fn, delay = 0) {
    later::later(function() {
      shiny::withReactiveDomain(session, fn())
    }, delay = delay)
  }

  # A browser normally reports its saved-token state immediately after Shiny
  # initializes. Keep a server fallback so blocked localStorage or an extension
  # can never leave both login_page and main_app empty.
  session$onFlushed(function() {
    cops_later(function() {
      if (!isTRUE(session$isClosed()) && !isTRUE(isolate(auth_ready()))) {
        session_perf("auth_ready_fallback")
        auth_ready(TRUE)
      }
    }, delay = 0.5)
  }, once = TRUE)

  # Refresh auth mode periodically
  auth_mode_timer <- reactiveTimer(15000)
  observe({
    auth_mode_timer()
    isolate({
      mode_now <- cops_auth_mode()
      auth_mode(mode_now)
      if (isTRUE(authenticated())) {
        tok <- session_token()
        row <- if (is.character(tok) && nzchar(tok))
          cops_session_validate(tok, source_ip = request_source_ip) else NULL
        user_now <- session_user()
        valid <- !is.null(row) && is.character(user_now) && nzchar(user_now) &&
          identical(as.character(row$username[1]), user_now) &&
          identical(cops_user_access_state(user_now, ensure = FALSE), "ALLOWED") &&
          isTRUE(cops_auth_user_sessionable(user_now)) &&
          !mode_now %in% c("LOCKDOWN", "MAINTENANCE")
        if (valid) {
          caps <- cops_user_capabilities(user_now)
          valid <- length(caps) > 0L
          if (valid) {
            session_capabilities(caps)
            session_role(cops_capabilities_to_role(caps))
          }
        }
        if (!valid) {
          if (!is.null(tok)) cops_session_revoke(tok, "policy_revalidation")
          revoke_console_session(tok)
          session$sendCustomMessage("cops_auth_clear", list())
          session_token(NULL); session_user(NULL); session_capabilities(character(0))
          session_role("viewer"); authenticated(FALSE)
        }
      }
    })
  })

  # ctx is the auth context resolved during THIS login transaction —
  # reusing it avoids a second getent/id/DB capability resolution.
  activate_authenticated_session <- function(raw_token, username, ctx = NULL) {
    session$sendCustomMessage("cops_auth_token", list(token = raw_token))
    session_token(raw_token); session_user(username)
    caps <- if (!is.null(ctx) && isTRUE(ctx$ok)) ctx$capabilities
            else cops_user_capabilities(username)
    session_capabilities(caps); session_role(cops_capabilities_to_role(caps))
    authenticated(TRUE)
    output$cops_login_error <- renderUI(NULL)
    cops_audit_log("login", result = "success", actor = username, session_id = session_id)
    invisible(TRUE)
  }

  # --- CWRU CAS flow --------------------------------------------------------

  # CAS callback: the IdP redirects back to the app URL with ?ticket=ST-...
  # appended. Validate the ticket server-side (exact service URL match),
  # create a local COPS session, then strip the ticket from the browser URL
  # so it never persists in history, referers or copied links.
  cas_query <- local({
    # clientData members are reactive values — a non-reactive read at server
    # start must go through isolate() or it throws and the ticket is lost.
    q <- tryCatch(
      isolate(as.character(session$clientData$url_search %||% "")[1L]),
      error = function(e) "")
    if (is.null(q) || is.na(q)) q <- ""
    grab <- function(key, decode = TRUE) {
      m <- regmatches(q, regexpr(paste0("(^|[?&])", key, "=([^&]*)"), q, perl = TRUE))
      if (!length(m)) return("")
      v <- sub(paste0("(^|[?&])", key, "="), "", m)
      if (decode) utils::URLdecode(v) else v
    }
    list(ticket = grab("ticket"), cb = grab("cb", decode = FALSE),
         xfer = grab("cops_auth"))
  })
  cas_cb_raw <- cas_query$cb
  cas_return <- local({
    if (!nzchar(cas_cb_raw)) return("")
    target <- utils::URLdecode(cas_cb_raw)
    if (isTRUE(cops_cas_return_allowed(target))) target else ""
  })

  # CAS callback: the IdP redirects back to the canonical service URL with
  # ?ticket=ST-... (and ?cb=<entry-url> when the user arrived through a
  # different reverse-proxy path). Validate the ticket server-side with the
  # exact same service string, then either create the session here
  # (canonical entry) or bounce back to the entry URL with a one-time
  # transfer code that redeems a session on that origin.
  if (nzchar(cas_query$ticket) && isTRUE(COPS_AUTH_STARTUP_READY)) {
    session$sendCustomMessage("cops_clean_url", list())
    service <- cops_cas_service_url_for_callback(cas_cb_raw)
    cas_res <- tryCatch(
      cops_cas_complete_login(cas_query$ticket, service,
                              source_ip = request_source_ip,
                              user_agent = cops_request_value(session$request, "HTTP_USER_AGENT", ""),
                              transfer = nzchar(cas_return)),
      error = function(e) {
        # Diagnostic only — the message is an R error string and never
        # contains the ticket (it lives only inside the tryCatch inputs).
        message("[auth] CAS complete_login error: ", conditionMessage(e))
        "Authentication failed"
      })
    if (is.list(cas_res) && isTRUE(cas_res$ok) && nzchar(cas_res$transfer_code)) {
      session$sendCustomMessage("cops_redirect", list(url = paste0(
        cas_return, if (grepl("?", cas_return, fixed = TRUE)) "&" else "?",
        "cops_auth=", cas_res$transfer_code)))
    } else if (is.character(cas_res) && length(cas_res) == 1L &&
        nchar(cas_res) == 64 && grepl("^[a-f0-9]{64}$", cas_res)) {
      activate_authenticated_session(
        cas_res, attr(cas_res, "cops_auth_ctx")$username,
        ctx = attr(cas_res, "cops_auth_ctx"))
    } else {
      cops_audit_log("cas_login", result = "failed", session_id = session_id)
      output$cops_login_error <- renderUI(div(class = "cops-login-error",
        "CWRU sign-in could not be completed. Try again or contact a COPS administrator."))
    }
  }

  # Cross-origin transfer redemption: the entry URL receives ?cops_auth=<code>
  # after the canonical CAS callback bounces the browser back. Single-use
  # code -> fresh CAS session on this origin.
  if (!nzchar(cas_query$ticket) && nzchar(cas_query$xfer) &&
      isTRUE(COPS_AUTH_STARTUP_READY)) {
    session$sendCustomMessage("cops_clean_url", list())
    xfer_raw <- tryCatch(
      cops_cas_transfer_redeem(cas_query$xfer, source_ip = request_source_ip,
                               user_agent = cops_request_value(session$request, "HTTP_USER_AGENT", "")),
      error = function(e) NULL)
    if (is.character(xfer_raw) && length(xfer_raw) == 1L &&
        nchar(xfer_raw) == 64 && grepl("^[a-f0-9]{64}$", xfer_raw)) {
      activate_authenticated_session(
        xfer_raw, attr(xfer_raw, "cops_auth_ctx")$username,
        ctx = attr(xfer_raw, "cops_auth_ctx"))
    } else {
      cops_audit_log("cas_transfer", result = "failed", session_id = session_id)
      output$cops_login_error <- renderUI(div(class = "cops-login-error",
        "CWRU sign-in could not be completed. Try again or contact a COPS administrator."))
    }
  }

  observeEvent(input$cops_cas_login_btn, {
    service <- cops_cas_service_url(session$clientData)
    if (!nzchar(service)) {
      output$cops_login_error <- renderUI(div(class = "cops-login-error",
        "CAS service URL could not be determined for this deployment."))
      return()
    }
    session$sendCustomMessage("cops_redirect",
                              list(url = cops_cas_login_url(service)))
  }, ignoreInit = TRUE)

  observeEvent(input$cops_login_btn, {
    u <- cops_validate_username(input$cops_login_username)
    if (is.null(u)) {
      output$cops_login_error <- renderUI(div(class = "cops-login-error", "Invalid username"))
      session$sendCustomMessage("cops_login_submit_state", list(pending = FALSE))
      return()
    }
    password <- cops_or_dash(input$cops_login_password, "")
    if (!nzchar(password)) {
      output$cops_login_error <- renderUI(div(class = "cops-login-error", "Enter your password"))
      session$sendCustomMessage("cops_login_submit_state", list(pending = FALSE))
      return()
    }

    res <- cops_auth_login_ctx(u, password,
                          source_ip = request_source_ip,
                          user_agent = if (!is.null(session$request$HTTP_USER_AGENT)) as.character(session$request$HTTP_USER_AGENT)[1] else "")

    if (is.list(res) && identical(res$status, "password_change_required")) {
      password_change_user_rv(as.character(res$username))
      password_change_token_rv(as.character(res$change_token))
      output$cops_login_error <- renderUI(NULL)
      login_page_state("password_change")
    } else if (is.character(res) && length(res) == 1L &&
               nchar(res) == 64 && grepl("^[a-f0-9]{64}$", res)) {
      # The context resolved during THIS login carries the capability set —
      # no second getent/id/DB round trip on session activation.
      activate_authenticated_session(res, u, ctx = attr(res, "cops_auth_ctx"))
    } else {
      output$cops_login_error <- renderUI(div(class = "cops-login-error",
                                              cops_or_dash(res, "Authentication failed")))
      session$sendCustomMessage("cops_login_submit_state", list(pending = FALSE))
      cops_audit_log("login", result = "failed", actor = u, session_id = session_id)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$logout_btn, {
    tok <- session_token()
    actor <- cops_or_dash(session_user(), "user")
    if (!is.null(tok)) cops_session_revoke(tok, "logout")
    revoke_console_session(tok)
    session$sendCustomMessage("cops_auth_clear", list())
    session_token(NULL); session_user(NULL); session_capabilities(character(0))
    session_role("viewer"); authenticated(FALSE)
    cops_audit_log("logout", result = "success", actor = actor,
                  session_id = session_id)
  }, ignoreInit = TRUE)

  # --- Password setup/reset page state ---------------------------------------

  observeEvent(input$cops_enroll_start, { login_page_state("enroll") })
  observeEvent(input$cops_reset_start,  { login_page_state("reset") })
  observeEvent(input$cops_back_to_login,  { login_page_state("login") })
  observeEvent(input$cops_back_to_login3, { login_page_state("login") })
  observeEvent(input$cops_password_change_cancel, {
    password_change_user_rv(NULL); password_change_token_rv(NULL)
    login_page_state("login")
  })

  # --- First-time temporary-password request ---------------------------------

  observeEvent(input$cops_enroll_request, {
    u <- cops_validate_username(input$cops_enroll_username)
    if (is.null(u)) {
      output$cops_enroll_status <- renderUI(div(class = "cops-login-error", "Invalid username"))
      return()
    }
    res <- tryCatch(
      cops_api_auth_temporary_password(u, "initial", source_ip = request_source_ip),
      error = function(e) conditionMessage(e)
    )
    if (identical(res, "REQUEST_ACCEPTED")) {
      output$cops_enroll_status <- renderUI(div(class = "cops-login-success",
        "If this account is eligible, a temporary password or access-review message was sent to its institutional email address."))
    } else {
      output$cops_enroll_status <- renderUI(div(class = "cops-login-error", res))
    }
  }, ignoreInit = TRUE)

  # --- Password-reset temporary-password request -----------------------------

  observeEvent(input$cops_reset_request, {
    u <- cops_validate_username(input$cops_reset_username)
    if (is.null(u)) {
      output$cops_reset_status <- renderUI(div(class = "cops-login-error", "Invalid username"))
      return()
    }
    res <- tryCatch(
      cops_api_auth_temporary_password(u, "reset", source_ip = request_source_ip),
      error = function(e) conditionMessage(e)
    )
    if (identical(res, "REQUEST_ACCEPTED")) {
      output$cops_reset_status <- renderUI(div(class = "cops-login-success",
        "If this account is eligible, a temporary password was sent to its institutional email address."))
    } else {
      output$cops_reset_status <- renderUI(div(class = "cops-login-error", res))
    }
  }, ignoreInit = TRUE)

  # --- Mandatory password change --------------------------------------------

  # Live field validation on the mandatory password-change screen —
  # mirrors the API's rules (15-char minimum, confirm must match) so a
  # mismatch never costs an auth round trip.
  output$cops_password_confirm_msg <- renderUI({
    new <- cops_or_dash(input$cops_password_new, "")
    conf <- cops_or_dash(input$cops_password_confirm, "")
    if (nzchar(new) && nchar(new) < 15)
      return(div(class = "cops-login-error", role = "alert",
                 "Choose at least 15 characters"))
    if (nzchar(conf) && new != conf)
      return(div(class = "cops-login-error", role = "alert",
                 "Passwords do not match"))
    NULL
  })

  observeEvent(input$cops_password_change_submit, {
    token <- password_change_token_rv()
    new_password <- cops_or_dash(input$cops_password_new, "")
    confirmation <- cops_or_dash(input$cops_password_confirm, "")
    if (is.null(token) || !nzchar(new_password) || !nzchar(confirmation)) {
      output$cops_password_change_status <- renderUI(
        div(class = "cops-login-error", "Enter and confirm your new password"))
      return()
    }
    res <- tryCatch(
      cops_api_auth_password_change(
        token, new_password, confirmation,
        source_ip = request_source_ip,
        user_agent = if (!is.null(session$request$HTTP_USER_AGENT))
          as.character(session$request$HTTP_USER_AGENT)[1] else ""
      ),
      error = function(error) conditionMessage(error)
    )
    u <- password_change_user_rv()
    if (is.character(res) && length(res) == 1L && nchar(res) == 64L &&
        grepl("^[a-f0-9]{64}$", res) && !is.null(u)) {
      password_change_token_rv(NULL); password_change_user_rv(NULL)
      activate_authenticated_session(res, u)
    } else {
      output$cops_password_change_status <- renderUI(
        div(class = "cops-login-error", cops_or_dash(res, "Password change failed")))
    }
  }, ignoreInit = TRUE)

  rack_mode <- reactiveVal("overview")
  rack_page <- reactiveVal(1)
  rack_page_size <- reactiveVal(4L)
  rack_pdu_trigger <- reactiveVal(0)
  rack_pdu_selected <- reactiveVal(NULL)

  # --- Cache-first polling -------------------------------------------------
  # The full-cluster snapshot takes ~23s on a configured head node.  A background script
  # (bin/cops-refresh) fetches it periodically and writes to a local JSON file.
  # The Shiny app reads that file on a short timer — never blocking on SSH.

  cops_cache_init()
  cops_diag_init()
  cops_diag_log("startup", "session_init", "Shiny session server starting", "INFO")
  session_perf("session_init")
  # The supervised refresh service owns collection. Starting a refresher from
  # every browser session creates duplicate writers and mixed snapshots.

  # The raw backend payload (before rack merge) is deliberately lazy. Loading
  # the ~50 MB merged snapshot while the login page is being established made
  # first paint wait on fleet data and caused anonymous/expired sessions to
  # reparse every collection update. The authenticated shell can render
  # immediately; the polling observer below hydrates fleet data afterwards.
  raw_snapshot <- reactiveVal(NULL)
  cache_mtime <- reactiveVal(NULL)
  refresh_in_progress <- reactiveVal(FALSE)
  time_machine_trigger <- reactiveVal(0L)
  layout_trigger <- reactiveVal(0)
  retired_trigger <- reactiveVal(0)
  maint_revision <- reactiveVal(0L)
  retired_store_version <- reactivePoll(
    2000, session,
    # Unauthenticated sessions (login page, health probes, stale tabs) do
    # not need retired-record polling.
    checkFunc = function() if (isTRUE(authenticated())) cops_retired_version() else "",
    valueFunc = function() if (isTRUE(authenticated())) cops_retired_version() else NULL
  )
  retired_records <- reactive({
    retired_trigger()
    retired_store_version()
    cops_retired_records()
  })
  info <- cops_cache_info()
  if (!is.null(info)) cache_mtime(info$mtime)
  # Poll the cache file for changes once a second so collector output appears
  # promptly.  The polled gate is only a stat() call; the expensive parse and
  # content hash run solely when the file actually changed.  The hash prevents
  # redundant re-renders when the file was rewritten with identical data
  # (e.g. the same snapshot re-merged).
  snapshot_hash <- reactiveVal("")
  cache_size <- reactiveVal(NULL)

  # --- Optimistic action state ---------------------------------------------
  # Drain/resume/power actions write their expected state here at trigger time
  # so every view reflects the change immediately instead of waiting for the
  # next collection cycle. Each entry carries the action timestamp; when a new
  # backend snapshot loads, an override is dropped only if the node's
  # per-source collected_at is NEWER than the action. Older or equal backend
  # data is ignored, which prevents flicker back to stale values.
  optimistic_states <- reactiveVal(list())

  # Parse both timestamp shapes used by collectors: cops_timestamp() UTC
  # ("...Z") and the legacy local-time "%z" variant written by earlier
  # in-session mutations.
  cops_flex_ts <- function(x) {
    x <- cops_clean_scalar(x)
    if (!nzchar(x)) return(as.POSIXct(NA))
    ts <- cops_parse_timestamp(x)
    if (!is.na(ts)) return(ts)
    suppressWarnings(as.POSIXct(x, format = "%Y-%m-%dT%H:%M:%S%z"))
  }

  cops_mark_optimistic <- function(node, kind, values, previous = NULL) {
    key <- cops_or_dash(node, "")
    if (!nzchar(key)) return(invisible(FALSE))
    ovs <- isolate(optimistic_states())
    if (is.null(ovs[[key]])) ovs[[key]] <- list()
    ovs[[key]][[kind]] <- list(ts = Sys.time(), values = values, previous = previous)
    optimistic_states(ovs)
    invisible(TRUE)
  }

  # --- Global busy state ----------------------------------------------------
  # Any server-delayed action marks the node busy: the registry is the source
  # of truth, mirrored onto the snapshot node (so the rack view and every other
  # view sees it) and onto node_data (so the drawer freezes its controls).
  # Kinds: "slurm", "power", "refresh", "sel", "snapshot".
  busy_nodes <- reactiveVal(list())

  cops_set_busy <- function(node, kind, on = TRUE) {
    key <- cops_or_dash(node, "")
    if (!nzchar(key) || !nzchar(cops_or_dash(kind, ""))) return(invisible(FALSE))
    bz <- isolate(busy_nodes())
    if (on) {
      if (is.null(bz[[key]])) bz[[key]] <- list()
      bz[[key]][[kind]] <- TRUE
    } else {
      if (!is.null(bz[[key]])) bz[[key]][[kind]] <- NULL
      if (!is.null(bz[[key]]) && length(bz[[key]]) == 0L) bz[[key]] <- NULL
    }
    busy_nodes(bz)

    snap <- isolate(raw_snapshot())
    skey <- if (!is.null(snap) && is.list(snap$nodes)) cops_resolve_node(key, snap$nodes) else NULL
    if (!is.null(skey)) {
      cb <- snap$nodes[[skey]]$cops_busy
      if (!is.list(cb)) cb <- list()
      cb[[kind]] <- if (on) TRUE else NULL
      snap$nodes[[skey]]$cops_busy <- if (length(cb)) cb else NULL
      raw_snapshot(snap)
      maint_revision(isolate(maint_revision()) + 1L)
    }
    nd <- isolate(node_data())
    if (!is.null(nd) && identical(isolate(current_node()), key)) {
      cb <- nd$cops_busy
      if (!is.list(cb)) cb <- list()
      cb[[kind]] <- if (on) TRUE else NULL
      nd$cops_busy <- if (length(cb)) cb else NULL
      node_data(nd)
    }
    # Per-control contract (www/action-busy.js): for kinds with a stable
    # owning control, echo the busy claim so the clicked control is marked
    # server-side even before its journal job message lands.  Release is
    # NEVER emitted here — the owning job's terminal transition (or an
    # explicit action-state release) is the only honest unlock.
    if (isTRUE(on)) {
      cid <- switch(kind,
        refresh = "node_refresh",
        snmp    = "pdu_refresh",
        sel     = "sel_refresh_btn",
        "")
      if (nzchar(cid)) cops_action_state(cid, "busy")
    }
    invisible(TRUE)
  }

  # Replace the expected values while keeping the original action timestamp —
  # used when the backend confirms the action so later stale snapshots still
  # cannot revert the label.
  cops_update_optimistic_values <- function(node, kind, values) {
    key <- cops_or_dash(node, "")
    ovs <- isolate(optimistic_states())
    if (is.null(ovs[[key]]) || is.null(ovs[[key]][[kind]])) return(invisible(FALSE))
    ovs[[key]][[kind]]$values <- values
    optimistic_states(ovs)
    invisible(TRUE)
  }

  cops_clear_optimistic <- function(node, kind = NULL) {
    key <- cops_or_dash(node, "")
    ovs <- isolate(optimistic_states())
    if (!nzchar(key) || is.null(ovs[[key]])) return(invisible(FALSE))
    if (is.null(kind)) ovs[[key]] <- NULL else ovs[[key]][[kind]] <- NULL
    if (!is.null(ovs[[key]]) && length(ovs[[key]]) == 0L) ovs[[key]] <- NULL
    optimistic_states(ovs)
    invisible(TRUE)
  }

  # Restore saved pre-action values onto one node record. "slurm" fields live
  # under $slurm; "power" splits between $bmc$power_state and top-level $power.
  cops_restore_prev <- function(nd, kind, prev) {
    if (is.null(nd) || is.null(prev)) return(nd)
    if (identical(kind, "slurm")) {
      if (!is.list(nd$slurm)) return(nd)
      for (f in setdiff(names(prev), "modes_label")) nd$slurm[[f]] <- prev[[f]]
      if (!is.null(prev$modes_label) && is.list(nd$modes$slurm))
        nd$modes$slurm$label <- prev$modes_label
    } else {
      if (is.list(nd$bmc) && !is.null(prev$power_state)) nd$bmc$power_state <- prev$power_state
      if (!is.null(prev$power)) nd$power <- prev$power
      if (!is.null(prev$modes_label) && is.list(nd$modes$power_state))
        nd$modes$power_state$label <- prev$modes_label
    }
    nd
  }

  # Action failed before reaching the backend: restore the pre-action values
  # that were captured at trigger time, then drop the override.
  cops_revert_optimistic <- function(node, kind) {
    key0 <- cops_or_dash(node, "")
    ov <- isolate(optimistic_states())[[key0]]
    entry <- if (!is.null(ov)) ov[[kind]] else NULL
    prev <- if (!is.null(entry)) entry$previous else NULL
    if (!is.null(prev) && length(prev) > 0L) {
      snap <- isolate(raw_snapshot())
      skey <- if (!is.null(snap) && is.list(snap$nodes)) cops_resolve_node(node, snap$nodes) else NULL
      if (!is.null(skey)) {
        snap$nodes[[skey]] <- cops_restore_prev(snap$nodes[[skey]], kind, prev)
        raw_snapshot(snap)
        maint_revision(isolate(maint_revision()) + 1L)
      }
      nd <- isolate(node_data())
      if (!is.null(nd) && identical(isolate(current_node()), node)) {
        node_data(cops_restore_prev(nd, kind, prev))
      }
    }
    cops_clear_optimistic(node, kind)
    cops_set_busy(node, kind, FALSE)
    invisible(TRUE)
  }

  # Fold pending overrides and busy markers into a freshly loaded snapshot. A
  # backend record collected after the action timestamp is authoritative: it
  # clears both the override and that kind's busy marker (confirmation). Older
  # backend data keeps the optimistic label and the busy state, which prevents
  # flicker back to stale values while an action is in flight (spec items 7-8).
  cops_merge_optimistic <- function(data) {
    ovs <- isolate(optimistic_states())
    busy <- isolate(busy_nodes())
    if (is.null(data) || !is.list(data$nodes)) return(data)
    if (length(ovs) == 0L && length(busy) == 0L) return(data)
    changed <- FALSE
    busy_changed <- FALSE
    for (nm in unique(c(names(ovs), names(busy)))) {
      key <- cops_resolve_node(nm, data$nodes)
      if (is.null(key)) {
        ovs[[nm]] <- NULL; busy[[nm]] <- NULL
        changed <- busy_changed <- TRUE
        next
      }
      nd <- data$nodes[[key]]
      ov <- ovs[[nm]]
      bl <- busy[[nm]]
      if (!is.null(ov$slurm) && is.list(nd$slurm)) {
        bts <- cops_flex_ts(nd$slurm$collected_at)
        if (!is.na(bts) && bts > ov$slurm$ts) {
          ov$slurm <- NULL
          changed <- TRUE
          if (!is.null(bl$slurm)) { bl$slurm <- NULL; busy_changed <- TRUE }
        } else {
          for (f in names(ov$slurm$values)) nd$slurm[[f]] <- ov$slurm$values[[f]]
          # Rack tiles render the collector's wrapped modes$slurm$label, not
          # slurm$state, so keep the wrapped label in sync with the override.
          if (is.list(nd$modes$slurm) && !is.null(ov$slurm$values$state)) {
            nd$modes$slurm$label <- ov$slurm$values$state
            nd$modes$slurm$status <- "ok"
          }
        }
      }
      if (!is.null(ov$power) && is.list(nd$bmc)) {
        bts <- cops_flex_ts(nd$bmc$collected_at)
        if (!is.na(bts) && bts > ov$power$ts) {
          ov$power <- NULL
          changed <- TRUE
          if (!is.null(bl$power)) { bl$power <- NULL; busy_changed <- TRUE }
        } else {
          # power_state renders from $bmc; $power is the top-level summary.
          if (!is.null(ov$power$values$power_state)) nd$bmc$power_state <- ov$power$values$power_state
          if (!is.null(ov$power$values$power)) nd$power <- ov$power$values$power
          plabel <- if (!is.null(ov$power$values$power_state)) ov$power$values$power_state
                    else ov$power$values$power
          if (is.list(nd$modes$power_state) && !is.null(plabel)) {
            nd$modes$power_state$label <- plabel
            nd$modes$power_state$status <- "ok"
          }
        }
      }
      if (!is.null(bl) && length(bl)) nd$cops_busy <- bl else nd$cops_busy <- NULL
      data$nodes[[key]] <- nd
      ovs[[nm]] <- if (!is.null(ov) && length(ov)) ov else NULL
      busy[[nm]] <- if (!is.null(bl) && length(bl)) bl else NULL
    }
    if (changed) optimistic_states(ovs)
    if (busy_changed) busy_nodes(busy)
    data
  }

  # --- Background collection status -----------------------------------------
  # The supervised service and FETCH DATA both run in the background; the app
  # never blocks on them. This poll exposes "is a fetch/collection cycle
  # running" plus FETCH DATA's current/total so a thin progress bar can render
  # without freezing any UI.
  # Lease-validated liveness: a lock only counts while its owner's PID, start
  # time, identity and heartbeat all check out.  Stale/reused-PID leases can
  # never pin the UI in SYNC; a live-but-unresponsive collector reports STUCK
  # as an explicit diagnostic state instead of SYNC forever.
  cops_collect_status <- function() cops_collection_status()

  collection_stuck <- reactiveVal(FALSE)

  bg_fetch_status <- reactivePoll(1000, session,
    checkFunc = function() {
      if (!isTRUE(authenticated())) return("")
      path <- cops_config_file("fetch_status.json")
      info <- if (cops_fs_exists(path)) file.info(path) else NULL
      coll <- cops_collect_status()
      lease_sig <- paste(vapply(coll$leases, function(x) {
        paste(x$state, cops_or_dash(x$origin, ""),
              if (!is.null(x$lease)) cops_or_dash(x$lease$heartbeat_at, "") else "")
      }, character(1)), collapse = ",")
      paste(cops_fetch_process_active(), coll$state, coll$foreground,
            coll$background, lease_sig,
            if (!is.null(info)) paste(as.numeric(info$mtime), info$size) else "none",
            sep = "\037")
    },
    valueFunc = function() {
      if (!isTRUE(authenticated())) return(NULL)
      path <- cops_config_file("fetch_status.json")
      st <- if (cops_fs_exists(path)) {
        tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE), error = function(e) NULL)
      } else NULL
      fetch_active <- cops_fetch_process_active()
      coll <- cops_collect_status()
      fetch_stuck <- identical(
        cops_collection_lease_status(cops_fetch_lock_dir())$state, "stuck")
      state <- cops_clean_scalar(st$state, "")
      current <- suppressWarnings(as.integer(st$current)[1])
      total <- suppressWarnings(as.integer(st$total)[1])
      if (is.na(current)) current <- 0L
      if (is.na(total) || total < 1L) total <- 0L
      message <- cops_or_dash(st$message, "Collecting data...")
      updated <- cops_flex_ts(st$updated_at)
      fresh_terminal <- !is.na(updated) &&
        as.numeric(difftime(Sys.time(), updated, units = "secs")) < 8
      # Only INTERACTIVE collection drives SYNC; a scheduled daemon cycle
      # (origin=scheduled) shows up as per-source RUNNING chips instead.
      badge <- cops_snapshot_badge_state(fetch_active, coll, fetch_stuck)
      active <- identical(badge, "sync")
      if (identical(badge, "stuck")) {
        return(list(active = FALSE, stuck = TRUE, state = "stuck",
                    pct = NA_real_,
                    detail = "Collection heartbeat stale — collector may be hung"))
      }
      if (!active && !(state %in% c("done", "failed") && fresh_terminal)) return(NULL)
      # A live interactive lease means a cycle is running even when the last
      # fetch status file still shows a terminal state.
      if (active && !state %in% c("running", "waiting")) state <- "running"
      # Percent is only meaningful while FETCH DATA is publishing counters.
      if (!fetch_active) { current <- 0L; total <- 0L }
      list(
        active = active,
        stuck = FALSE,
        state = state,
        pct = if (total > 0L) min(100, current / total * 100) else NA_real_,
        detail = if (fetch_active) message else "Collection cycle running"
      )
    })

  observe({
    st <- bg_fetch_status()
    active <- isTRUE(!is.null(st) && st$active)
    stuck <- isTRUE(!is.null(st) && st$stuck)
    if (!identical(active, isolate(refresh_in_progress()))) refresh_in_progress(active)
    if (!identical(stuck, isolate(collection_stuck()))) collection_stuck(stuck)
  })

  cache_info <- reactivePoll(
    1000, session,
    checkFunc = function() {
      # Authentication pages do not need fleet data. This also stops stale login
      # tabs and public health probes from loading snapshots in the Shiny event
      # loop whenever the collector publishes a new file.
      if (!isTRUE(authenticated())) return("")
      info <- cops_cache_info()
      if (is.null(info)) return("")
      # mtime has 1s resolution, so a same-second rewrite is caught via size;
      # a same-second same-size republish is caught via the generation marker.
      paste(info$mtime, info$size, cops_or_dash(info$generation, ""),
            sep = "\037")
    },
    valueFunc = function() {
      if (!isTRUE(authenticated())) return()
      info <- cops_cache_info()
      if (is.null(info)) return(NULL)
      cache_size(info$size)
      read_t0 <- proc.time()[[3L]]
      data <- cops_cache_read()
      if (!is.null(data)) {
        session_perf("snapshot_read", list(
          read_ms = round(unname(proc.time()[[3L]] - read_t0) * 1000),
          bytes = unname(info$size), nodes = length(data$nodes),
          check = paste(info$mtime, info$size, cops_or_dash(info$generation, ""),
                        sep = "\u001f")))
        new_hash <- cops_cache_content_id()
        # isolate(): these reads must not become dependencies of the
        # reactivePoll — otherwise the snapshot_hash() write below
        # self-invalidates it and re-parses the snapshot every cycle.
        if (identical(new_hash, isolate(snapshot_hash()))) {
          cache_mtime(info$mtime)
          return(isolate(raw_snapshot()))
        }
        snapshot_hash(new_hash)
        cops_diag_log("cache", "snapshot_loaded",
                      sprintf("Loaded %d nodes from snapshot", length(data$nodes)), "INFO",
                      list(node_count = length(data$nodes), mtime = as.character(info$mtime)),
                      dedupe_key = "snapshot_loaded", min_interval = 900)
      }
      cache_mtime(info$mtime)
      data
    }
  )

  observe({
    # Authentication pages do not need fleet data. This also stops stale login
    # tabs and public health probes from loading snapshots in the Shiny event
    # loop whenever the collector publishes a new file.
    if (!isTRUE(authenticated())) return()
    data <- cache_info()
    if (!is.null(data)) {
      merge_t0 <- proc.time()[[3L]]
      raw_snapshot(cops_merge_optimistic(data))
      session_perf("snapshot_applied",
                   list(merge_ms = round(unname(proc.time()[[3L]] - merge_t0) * 1000)))
    }
  })

  # Release the session's large snapshot reference on logout/revocation. The
  # bounded process cache remains available for a fast subsequent sign-in.
  observeEvent(authenticated(), {
    if (!isTRUE(authenticated())) raw_snapshot(NULL)
  }, ignoreInit = TRUE)

  # Read the local racks file. Re-read only when layout_trigger changes
  # (after edits). No polling — the trigger fires explicitly on save.
  rack_layout <- reactive({
    layout_trigger()  # invalidate on manual trigger after edits
    if (!nzchar(COPS_CONFIG$racks_file) || !cops_fs_exists(COPS_CONFIG$racks_file)) {
      return(NULL)
    }
    cops_load_local_racks(COPS_CONFIG$racks_file)
  })
  rack_layout_id <- reactive({
    layout_trigger()
    cops_cache_file_id(COPS_CONFIG$racks_file)
  })
  rack_pdu_id <- reactive({
    rack_pdu_trigger()
    cops_cache_file_id(cops_rack_pdu_path())
  })

  # Manual Slurm/full refresh cycles were removed: collection is owned by the
  # supervised background cycles only, so the UI never waits on a refresh.

  #' Data to render: raw snapshot merged with local rack layout.
  #' If no snapshot exists yet (fresh install), build a minimal structure
  #' from the rack CSV so the rack view renders immediately.
  view_data <- reactive({
    layout_trigger()  # direct dependency: invalidate on layout edits
    rack_pdu_trigger()  # invalidate after zero-U PDU bay configuration edits
    data <- raw_snapshot()
    if (!is.null(data)) data <- cops_retired_filter_snapshot(data, retired_records())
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
          not_placed = list()
        )
        data <- cops_merge_local_racks(data, local_layout)
      }
      return(cops_filter_snapshot_for_capabilities(data, session_capabilities()))
    }
    if (!is.null(local_layout) && isTRUE(local_layout$configured)) {
      data <- cops_merge_local_racks(data, local_layout)
    }
    cops_filter_snapshot_for_capabilities(data, session_capabilities())
  }) |>
    bindCache(
      snapshot_hash(), rack_layout_id(), rack_pdu_id(), retired_store_version(),
      maint_revision(),
      paste(sort(unique(as.character(session_capabilities()))), collapse = "\037"),
      cache = VIEW_DATA_CACHE
    )

  #' Rule/notification/admin servers are wired lazily above — the
  #' rule engine pair on first authentication, the Config-scoped
  #' subsystems (notify config, security, BMC creds, backup, agent fleet)
  #' on the first Config tab open.  See auth_init_done/agent_mgmt_ready.

  #' Normalized network topology model derived from view_data.
  #'
  #' Cache key is a network-only structural fingerprint so unrelated telemetry
  #' updates do not invalidate the model. The cache is bounded and LRU-evicted.
  # Cold until the Network Topology tab is opened — computing a snapshot id
  # here would force view_data() during server construction (pre-auth) and
  # every Racks landing.  "" is the cheap "not built" sentinel.
  network_structure_id <- reactiveVal("")
  network_flow_structure_id <- reactiveVal("")
  observeEvent(view_data(), {
    if (!identical(input$main_nav, "Network Topology")) return()
    data <- view_data()
    next_id <- cops_network_snapshot_id(data)
    next_flow_id <- cops_network_flow_snapshot_id(data)
    if (!identical(next_id, isolate(network_structure_id()))) network_structure_id(next_id)
    if (!identical(next_flow_id, isolate(network_flow_structure_id()))) network_flow_structure_id(next_flow_id)
  }, ignoreNULL = FALSE)
  # Opening the tab after data already hydrated must still build the ids —
  # view_data() doesn't re-fire for an unchanged snapshot.
  observeEvent(input$main_nav, {
    if (!identical(input$main_nav, "Network Topology") ||
        nzchar(isolate(network_structure_id()))) return()
    data <- isolate(view_data())
    if (is.null(data)) return()
    network_structure_id(cops_network_snapshot_id(data))
    network_flow_structure_id(cops_network_flow_snapshot_id(data))
  }, ignoreInit = TRUE)

  network_model <- reactive({
    req(nzchar(network_structure_id()))
    # Fleet-wide interface/inventory model needs the complete snapshot —
    # the live projection strips network/inventory detail subtrees.
    t0 <- proc.time()[[3L]]
    on.exit(session_perf("network_model",
      list(build_ms = round(unname(proc.time()[[3L]] - t0) * 1000))), add = TRUE)
    cops_network_build(cops_cache_read_full() %||% view_data())
  }) |>
    bindCache(network_structure_id(), cache = NETWORK_MODEL_CACHE)

  network_flow_model <- reactive({
    cops_network_flow_model(network_model())
  }) |>
    bindCache(network_flow_structure_id(), cache = NETWORK_FLOW_CACHE)

  # --- app bar / alerts ----------------------------------------------------

  output$cache_badge <- renderUI({
    req(session_data_allowed("dashboard:view"))
    time_machine_trigger()
    refreshing <- refresh_in_progress()
    stuck <- collection_stuck()
    mtime <- cache_mtime()
    if (is.null(mtime)) return(NULL)
    issues_running <- !is.null(issues_job_pidfile()) && nzchar(issues_job_pidfile())
    spinner <- if (isTRUE(issues_running))
      tags$span(class = "cops-ds-spinner info",
                style = "margin-left: 6px; width: 12px; height: 12px;")
    else NULL
    machine <- cops_snapshot_time_machine_state()
    state <- if (!is.null(machine)) "TIME MACHINE"
             else if (isTRUE(refreshing)) "SYNC"
             else if (isTRUE(stuck)) "STUCK" else "LIVE"
    badge <- span(
      class = paste("cops-refresh-badge", if (!is.null(machine)) "is-time-machine" else if (isTRUE(refreshing)) "is-sync" else if (isTRUE(stuck)) "is-stuck" else "is-live"),
      title = if (!is.null(machine)) paste("Historical COPS snapshot",
                                           cops_format_timestamp_12h(machine$captured_at, fallback = machine$captured_at))
              else if (isTRUE(refreshing)) "Synchronizing the data snapshot"
              else if (isTRUE(stuck)) "Collection heartbeat stale — the collector may be hung"
              else "Live data snapshot",
      state,
      spinner
    )
    tagList(badge, cops_source_freshness_ui(raw_snapshot()))
  })

  # Account menu identity line — rendered once the session principal is
  # known; the menu itself lives in the static shell.
  output$appbar_account <- renderUI({
    req(authenticated())
    who <- cops_or_dash(session_user(), "")
    if (!nzchar(who)) return(NULL)
    span(sprintf("Signed in as %s", who))
  })

  output$time_machine_banner <- renderUI({
    req(session_data_allowed("dashboard:view"))
    time_machine_trigger()
    state <- cops_snapshot_time_machine_state()
    if (is.null(state)) return(NULL)
    div(class = "cops-time-machine-banner",
      div(class = "cops-time-machine-banner-icon", icon("clock-rotate-left")),
      div(class = "cops-time-machine-banner-copy",
        strong("TIME MACHINE VIEW IS ACTIVE"),
        span(sprintf("Showing snapshot %s captured %s. Mutations are disabled while viewing a historical snapshot; live collection and notifications continue separately — no infrastructure state was restored.",
                     cops_or_dash(state$snapshot_id, "unknown"),
                     cops_or_dash(cops_format_timestamp_12h(state$captured_at, fallback = state$captured_at),
                                  "at an unknown time")))),
      cops_action_button("time_machine_return_live", "Return to live", icon = icon("tower-broadcast"),
                   class = "btn btn-sm btn-primary"))
  })

  observeEvent(input$time_machine_return_live, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    pending_action(list(type = "tm_return",
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_tm_return <- function() {
    previous <- cops_snapshot_time_machine_state()
    cops_snapshot_return_live()
    fresh <- cops_cache_read()
    info <- cops_cache_info()
    if (!is.null(fresh) && !is.null(info)) {
      raw_snapshot(fresh)
      cache_mtime(info$mtime)
      cache_size(info$size)
      snapshot_hash(digest::digest(fresh, algo = "xxhash64"))
    }
    time_machine_trigger(isolate(time_machine_trigger()) + 1L)
    cops_audit_log("snapshot_time_machine_return_live",
      target = cops_or_dash(previous$snapshot_id, "live"), result = "success",
      actor = cops_or_dash(session_user(), "user"), session_id = session_id)
    showNotification("Returned COPS to the live collection snapshot", type = "message", duration = 5)
  }

  output$global_alerts <- renderUI({
    req(session_data_allowed("dashboard:view"))
    data <- view_data()
    alerts <- list()

    # Check if any clusters are configured
    cfg <- cops_load_clusters()
    if (length(cfg$clusters) == 0) {
      # Check if we have any data (scenario 1: local IPMI without Slurm)
      has_data <- !is.null(data) && !is.null(data$nodes) && length(data$nodes) > 0
      if (!has_data) {
        alerts <- c(alerts, list(div(class = "cops-banner cops-banner-warn",
          strong("No cluster registered. "),
          "Add a Slurm head node in the Config tab to start polling, ",
          "or configure OOB IPMI access for hardware-only monitoring.")))
      }
    }

    if (is.null(data)) {
      if (length(cfg$clusters) > 0) {
        alerts <- c(alerts, list(div(class = "cops-banner",
          strong("Waiting for first snapshot. "),
          "The background fetcher is connecting to the head node. ",
          "This takes ~20-30s for the full cluster.")))
      }
    } else {
      if (!isTRUE(data$meta$layout_configured)) {
        alerts <- c(alerts, list(div(class = "cops-banner",
          strong("Rack layout not configured. "),
          sprintf("No rack file at %s. ", cops_or_dash(data$meta$layout_path)),
          "The Racks view needs verified rack/RU placement; see ",
          tags$code("config/racks.example.csv"), " for the schema. ",
          "Nodes and Jobs views work without it.")))
      }
      if (length(data$issues) > 0) {
        alerts <- c(alerts, list(div(class = "cops-banner",
          strong("Collection notes: "),
          tags$ul(lapply(data$issues, function(i) tags$li(i))))))
      }
    }
    if (length(alerts) == 0) return(NULL)
    do.call(tagList, alerts)
  })

  # Helper: check if any clusters are registered OR data exists
  has_clusters <- reactive({
    cfg <- cops_load_clusters()
    config_reload()
    if (length(cfg$clusters) > 0) return(TRUE)
    # No clusters configured, but check if we have any data (scenario 1:
    # local IPMI access without Slurm)
    data <- view_data()
    !is.null(data) && !is.null(data$nodes) && length(data$nodes) > 0
  })

  no_cluster_msg <- function() {
    cops_ds_empty(tagList(
      icon("exclamation-triangle"),
      " No cluster registered. ",
      "Go to the Config tab to add a cluster or configure IPMI access."))
  }

  # --- racks ---------------------------------------------------------------

  # Lightweight landing summary — registry aggregates + jobs + snapshot
  # metadata only (cops_landing_summary never parses the fleet snapshot).
  # It feeds the Racks KPI strip until the shared snapshot hydrates.
  landing <- reactivePoll(4000, session,
    checkFunc = function() {
      if (!isTRUE(authenticated())) return("")
      info <- cops_cache_info()
      paste(
        tryCatch(file.info(cops_registry_path())$mtime, error = function(e) ""),
        cops_or_dash(info$generation, ""), sep = "\037")
    },
    valueFunc = function() {
      if (!isTRUE(authenticated())) return(NULL)
      tryCatch(cops_landing_summary(), error = function(e) NULL)
    })
  landing_marked <- reactiveVal(FALSE)
  rack_paint_marked <- reactiveVal(FALSE)
  observe({
    if (isTRUE(landing_marked()) || is.null(landing())) return()
    landing_marked(TRUE)
    session_perf("landing_sent")
    session$sendCustomMessage("cops:landing", list())
  })

  rack_workspace_summary <- reactive({
    req(session_data_allowed("racks:view"))
    data <- view_data()
    if (is.null(raw_snapshot())) {
      # Pre-hydration landing: real rack/asset/RU/job numbers from the
      # registry read model; power fields show "—" until the shared
      # snapshot is parsed (or immediately when it is already cached).
      ld <- landing()
      num <- function(x) if (is.finite(suppressWarnings(as.numeric(x)))) as.numeric(x) else 0
      if (!is.null(ld)) return(list(
        racks = num(ld$racks), assets = num(ld$assets), servers = num(ld$assets),
        used_ru = num(ld$used_ru), total_ru = num(ld$total_ru), free_ru = num(ld$free_ru),
        capacity_percent = if (num(ld$total_ru) > 0) 100 * num(ld$used_ru) / num(ld$total_ru) else NA_real_,
        not_placed = num(ld$not_placed),
        power_reporting = num(ld$power_reporting),
        power_w = ld$power_w, power_coverage = NA_real_,
        power_expected = num(ld$assets),
        powered_on = num(ld$powered_on),
        powered_off = num(ld$powered_off),
        offline = if (is.finite(ld$powered_on)) max(0, num(ld$assets) - num(ld$powered_on)) else num(ld$assets),
        active_placements = num(ld$jobs_active),
        pdu_configured = 0, pdu_bays = 0, pdu_rated = 0))
    }
    # P8: the KPI strip is a deterministic read derivation — key it on the
    # snapshot generation so an unchanged snapshot is served from the LRU
    # instead of re-walking every rack/slot/node.
    gen <- cops_or_dash(data$generation_id,
                        cops_or_dash(data$meta$generation_id, ""))
    cops_read_cache(paste0("rack_summary|", gen), function()
      cops_rack_workspace_summary(data))
  })

  output$racks_kpis <- renderUI({
    summary <- rack_workspace_summary()
    # Four at-a-glance summaries; the full metric set stays one click away
    # in the Capacity and telemetry disclosure.
    tagList(
      cops_summary_strip(
        cops_ds_kpi("Installed assets", format(summary$assets, big.mark = ","),
                    sprintf("%s servers \u00b7 %s not placed",
                            format(summary$servers, big.mark = ","),
                            format(summary$not_placed, big.mark = ",")),
                    if (summary$not_placed > 0L) "warn" else "neutral"),
        cops_ds_kpi("Rack capacity",
                    sprintf("%s / %s RU",
                            format(summary$used_ru, big.mark = ","),
                            format(summary$total_ru, big.mark = ",")),
                    sprintf("%s free \u00b7 %s",
                            format(summary$free_ru, big.mark = ","),
                            if (is.finite(summary$capacity_percent))
                              sprintf("%.1f%% occupied", summary$capacity_percent)
                            else "capacity unknown"),
                    "info"),
        cops_ds_kpi("Reported power",
                    if (summary$power_reporting > 0L)
                      sprintf("%.1f kW", summary$power_w / 1000) else "\u2014",
                    sprintf("%s of %s servers reporting%s",
                            format(summary$power_reporting, big.mark = ","),
                            format(summary$power_expected, big.mark = ","),
                            if (is.finite(summary$power_coverage))
                              sprintf(" \u00b7 %.1f%% coverage", summary$power_coverage)
                            else ""),
                    if (is.finite(summary$power_coverage) &&
                        summary$power_coverage >= 80) "good" else "warn"),
        cops_ds_kpi("Powered on", format(summary$powered_on, big.mark = ","),
                    sprintf("%s off \u00b7 %s offline \u00b7 %s active jobs",
                            format(summary$powered_off, big.mark = ","),
                            format(summary$offline, big.mark = ","),
                            format(summary$active_placements, big.mark = ",")),
                    if (summary$offline > 0L) "warn" else "good")),
      cops_disclosure("Capacity and telemetry",
        div(class = "cops-ds-kpi-grid",
          cops_ds_kpi("Physical racks", format(summary$racks, big.mark = ","),
                      "Configured rack enclosures", "info"),
          cops_ds_kpi("Occupied rack units", format(summary$used_ru, big.mark = ","),
                      if (is.finite(summary$capacity_percent)) sprintf("%.1f%% physical occupancy", summary$capacity_percent) else "No rack capacity",
                      "info"),
          cops_ds_kpi("Free rack units", format(summary$free_ru, big.mark = ","),
                      sprintf("%s total RU", format(summary$total_ru, big.mark = ",")),
                      if (summary$free_ru > 0L) "good" else "warn"),
          cops_ds_kpi("Not placed", format(summary$not_placed, big.mark = ","),
                      "Nodes without rack placement", if (summary$not_placed > 0L) "warn" else "good"),
          cops_ds_kpi("Live rack power",
                      if (summary$power_reporting > 0L) sprintf("%.1f kW", summary$power_w / 1000) else "\u2014",
                      "Sum of reporting server sensors", if (summary$power_reporting > 0L) "info" else "neutral"),
          cops_ds_kpi("Power coverage",
                      if (is.finite(summary$power_coverage)) sprintf("%.1f%%", summary$power_coverage) else "\u2014",
                      sprintf("%s / %s servers reporting",
                              format(summary$power_reporting, big.mark = ","),
                              format(summary$power_expected, big.mark = ",")),
                      if (is.finite(summary$power_coverage) && summary$power_coverage >= 80) "good" else "warn"),
          cops_ds_kpi("Active placements", format(summary$active_placements, big.mark = ","),
                      "Jobs on resolved racked nodes", if (summary$active_placements > 0L) "info" else "neutral"),
          cops_ds_kpi("Vertical PDU bays",
                      sprintf("%s / %s", format(summary$pdu_configured, big.mark = ","),
                              format(summary$pdu_bays, big.mark = ",")),
                      sprintf("%s bays have amperage ratings", format(summary$pdu_rated, big.mark = ",")),
                      if (summary$pdu_configured == summary$pdu_bays && summary$pdu_rated == summary$pdu_bays) "good" else "warn")),
        class = "cops-racks-telemetry"))
  })

  observeEvent(input$rack_prev, {
    p <- rack_page()
    if (p > 1) rack_page(p - 1)
  }, ignoreInit = TRUE)

  observeEvent(input$rack_next, {
    data <- view_data()
    if (is.null(data)) return()
    racks <- cops_rack_filtered_names(data, input$rack_search)
    total_pages <- ceiling(length(racks) / rack_page_size())
    p <- rack_page()
    if (p < total_pages) rack_page(p + 1)
  }, ignoreInit = TRUE)

  observeEvent(input$rack_search, {
    rack_page(1)
  }, ignoreInit = TRUE)

  observeEvent(input$rack_page_size, {
    page_size <- suppressWarnings(as.integer(input$rack_page_size))
    if (is.na(page_size) || !page_size %in% c(2L, 4L, 6L, 8L)) page_size <- 4L
    if (!identical(page_size, rack_page_size())) {
      rack_page_size(page_size)
      rack_page(1)
    }
  }, ignoreInit = TRUE)

  # --- add / remove racks ---------------------------------------------------

  observeEvent(input$rack_add_btn, {
    data <- view_data()
    existing <- if (!is.null(data)) names(data$racks) else character(0)
    showModal(modalDialog(
      title = "Add Rack",
      div(class = "cops-commission",
        div(class = "cops-commission-row",
          tags$label(`for` = "add_rack_name", "Rack name"),
          textInput("add_rack_name", NULL, placeholder = "e.g. KH27",
                    width = "200px")),
        div(class = "cops-commission-row",
          tags$label(`for` = "add_rack_height", "Height (U)"),
          numericInput("add_rack_height", NULL, value = 42, min = 1,
                       max = 52, width = "120px")),
        uiOutput("add_rack_result")
      ),
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("add_rack_confirm", "Add", class = "btn btn-sm btn-success")
      ),
      easyClose = TRUE
    ))
  }, ignoreInit = TRUE)

  output$add_rack_result <- renderUI({ NULL })

  # Every inventory write reports csv_exported — when the registry
  # placement committed but the racks.csv export failed, surface the
  # honest message instead of claiming full success.
  inventory_csv_warn <- function(res) {
    if (!isTRUE(res$csv_exported))
      showNotification(cops_or_dash(res$error,
        "placement saved; racks.csv export FAILED"),
        type = "warning", duration = 8)
  }

  observeEvent(input$add_rack_confirm, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    name <- trimws(cops_or_dash(input$add_rack_name, ""))
    height <- suppressWarnings(as.integer(input$add_rack_height))
    if (is.na(height) || height < 1) height <- 42

    if (!nzchar(name)) {
      output$add_rack_result <- renderUI(
        div(class = "cops-commission-error", "Rack name is required."))
      return()
    }
    # Normalize: uppercase, strip spaces
    name <- toupper(gsub("\\s+", "", name))

    rack_file <- COPS_CONFIG$racks_file
    if (!nzchar(rack_file)) {
      output$add_rack_result <- renderUI(
        div(class = "cops-commission-error", "Racks path not configured."))
      return()
    }

    inventory <- tryCatch(cops_inventory_frame(rack_file),
                          error = function(e) NULL)
    if (is.null(inventory) || !"rack" %in% names(inventory)) {
      output$add_rack_result <- renderUI(
        div(class = "cops-commission-error", "Inventory frame is malformed."))
      return()
    }
    existing_racks <- unique(inventory$rack)
    if (name %in% existing_racks) {
      output$add_rack_result <- renderUI(
        div(class = "cops-commission-error",
            sprintf("Rack %s already exists.", name)))
      return()
    }

    placeholder <- as.list(setNames(rep("", length(COPS_INVENTORY_FILE_COLUMNS)),
                                    COPS_INVENTORY_FILE_COLUMNS))
    placeholder$rack <- name
    placeholder$ru <- as.character(height)
    placeholder$height <- as.character(height)
    res <- cops_inventory_mutate(rack_file, function(frame)
      rbind(frame, as.data.frame(placeholder, stringsAsFactors = FALSE)),
      actor = cops_or_dash(session_user(), "operator"),
      op = "inventory_rack_add")
    if (!isTRUE(res$ok)) {
      output$add_rack_result <- renderUI(
        div(class = "cops-commission-error",
            cops_or_dash(res$error, "Inventory write failed.")))
      return()
    }
    layout_trigger(layout_trigger() + 1)
    removeModal()
    if (!isTRUE(res$csv_exported)) {
      # Registry committed; only the racks.csv export failed — say so.
      showNotification(cops_or_dash(res$error,
        "placement saved; racks.csv export FAILED"), type = "warning",
        duration = 6)
    } else {
      showNotification(sprintf("Added rack %s (%dU)", name, height),
                       type = "message", duration = 3)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$rack_remove_btn, {
    data <- view_data()
    if (is.null(data) || length(data$racks) == 0) return()
    rack_names <- names(data$racks)
    cops_browser_confirm(session,
      title = "Remove Rack",
      confirm_label = "Remove",
      severity = "danger",
      confirm_id = "remove_rack_confirm",
      cancel_id = "remove_rack_cancel",
      capture = "remove_rack_name",
      details = list(Scope = "deletes ALL devices in the rack from the layout CSV"),
      body = tagList(
        div(class = "cops-commission-row",
          tags$label(`for` = "remove_rack_name", "Rack to remove"),
          selectInput("remove_rack_name", NULL, choices = rack_names,
                      width = "200px"))))
  }, ignoreInit = TRUE)

  observeEvent(input$remove_rack_cancel, {
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$remove_rack_confirm, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) {
      cops_confirm_dismiss(session)
      return()
    }
    vals <- cops_confirm_payload(input$remove_rack_confirm)$values
    rack_name <- cops_or_dash(vals$remove_rack_name, "")
    if (!nzchar(rack_name)) {
      cops_confirm_reenable(session)
      showNotification("Select a rack to remove.", type = "error",
                       duration = 4)
      return()
    }

    rack_file <- COPS_CONFIG$racks_file
    if (!nzchar(rack_file)) {
      cops_confirm_reenable(session)
      showNotification("Racks path not configured.", type = "error",
                       duration = 4)
      return()
    }

    inventory <- tryCatch(cops_inventory_frame(rack_file),
                          error = function(e) NULL)
    if (is.null(inventory) || !"rack" %in% names(inventory)) {
      cops_confirm_reenable(session)
      showNotification("Inventory frame is malformed.", type = "error",
                       duration = 4)
      return()
    }
    cops_confirm_dismiss(session)
    removed_count <- sum(!is.na(inventory$rack) & inventory$rack == rack_name)
    res <- cops_inventory_mutate(rack_file, function(f) {
      keep <- !(!is.na(f$rack) & f$rack == rack_name)
      f[keep, , drop = FALSE]
    }, actor = cops_or_dash(session_user(), "operator"),
       op = "inventory_rack_remove")
    if (!isTRUE(res$ok)) {
      showNotification(cops_or_dash(res$error, "Inventory write failed"),
                       type = "error")
      return()
    }
    layout_trigger(layout_trigger() + 1)
    if (!isTRUE(res$csv_exported)) {
      showNotification(cops_or_dash(res$error,
        "placement saved; racks.csv export FAILED"), type = "warning",
        duration = 6)
    } else {
      showNotification(
        sprintf("Removed rack %s (%d device%s deleted)", rack_name,
                removed_count, if (removed_count == 1) "" else "s"),
        type = "message", duration = 3)
    }
  }, ignoreInit = TRUE)

  output$rack_page_label <- renderUI({
    req(session_data_allowed("racks:view"))
    data <- view_data()
    if (is.null(data)) return(NULL)
    racks <- cops_rack_filtered_names(data, input$rack_search)
    n <- length(racks)
    if (n == 0) return(span(class = "cops-page-label", "No matches"))
    total_pages <- ceiling(n / rack_page_size())
    p <- min(rack_page(), total_pages)
    lo <- (p - 1) * rack_page_size() + 1
    hi <- min(p * rack_page_size(), n)
    span(class = "cops-page-label",
         sprintf("Page %d/%d  \u00b7  %s\u2013%s", p, total_pages,
                 racks[lo], racks[hi]))
  })

  output$mode_buttons <- renderUI({
    active <- rack_mode()
    # Reset removed/legacy modes (e.g. old "cluster" mode) to the default.
    if (!(active %in% names(RACK_MODE_LABELS))) {
      rack_mode("overview")
      active <- "overview"
    }
    cops_rack_mode_nav_ui(active)
  })

  lapply(names(RACK_MODE_LABELS), function(mode) {
    observeEvent(input[[paste0("mode_", mode)]], {
      rack_mode(mode)
    }, ignoreInit = TRUE)
  })

  observeEvent(input$rack_pdu_slot_click, {
    if (!session_data_allowed("racks:view")) return()
    payload <- cops_or_dash(input$rack_pdu_slot_click, "")
    parts <- strsplit(payload, "|", fixed = TRUE)[[1]]
    if (length(parts) != 2L) return()
    rack_name <- parts[1]
    slot_number <- suppressWarnings(as.integer(parts[2]))
    if (!is.finite(slot_number) || !(slot_number %in% seq_len(COPS_RACK_PDU_SLOT_COUNT))) return()
    data <- view_data()
    rack <- if (!is.null(data$racks)) data$racks[[rack_name]] else NULL
    pdu <- if (!is.null(rack) && length(rack$pdu_slots) >= slot_number)
      rack$pdu_slots[[slot_number]] else cops_rack_pdu_slots(rack_name)[[slot_number]]
    rack_pdu_selected(pdu)
    can_admin <- session_capability_cached("*")
    device <- cops_or_dash(pdu$device, "")

    # A bound device resolves through the infrastructure resolver —
    # physical class decides the drawer even when SNMP is not yet
    # configured (the drawer then carries the not-configured diagnostic).
    infra_asset <- if (nzchar(device) &&
                       exists("cops_infra_resolve_asset", mode = "function"))
      tryCatch(cops_infra_resolve_asset(device), error = function(e) NULL)
      else NULL
    if (!is.null(infra_asset)) {
      snap <- tryCatch(cops_snmp_read_snapshot(
        cops_or_dash(infra_asset$asset_id, "")), error = function(e) NULL)
      pdu_drawer_asset(infra_asset)
      showModal(modalDialog(
        title = NULL, size = "xl", easyClose = TRUE,
        footer = tagList(
          modalButton("Close"),
          if (can_admin) actionButton(
            "rack_pdu_edit", "Edit bay", icon = icon("edit"),
            class = "btn btn-sm btn-default")),
        cops_pdu_drawer(infra_asset, snap)))
      return()
    }

    show_pdu_bay_config_modal <- function(pdu) {
      amps <- cops_or_dash(pdu$amps, "")
      voltage <- cops_or_dash(pdu$voltage, "")
      phase <- cops_or_dash(pdu$phase, "")
      feed <- cops_or_dash(pdu$feed, "")
      label <- cops_or_dash(pdu$label, "")
      dev <- cops_or_dash(pdu$device, "")
      showModal(modalDialog(
        title = sprintf("%s · Vertical PDU bay %d", rack_name, slot_number),
        div(class = "cops-rack-pdu-summary",
          div(span("Status"), strong(if (nzchar(dev)) "Assigned" else "Available")),
          div(span("Device"), strong(cops_or_dash(dev, "—"))),
          div(span("Rating"), strong(if (nzchar(amps)) paste0(amps, " A") else "Not set")),
          div(span("Source"), strong(tools::toTitleCase(cops_or_dash(pdu$source, "empty"))))
        ),
        if (!can_admin) div(class = "cops-rack-pdu-readonly",
          "PDU bay configuration is read-only for this session. An administrator can record electrical ratings and feed identity."),
        div(class = "cops-rack-pdu-form",
          div(class = "cops-rack-pdu-wide",
            textInput("rack_pdu_device", "PDU asset / hostname", value = dev,
                      placeholder = "e.g. pdu-kh12-a")),
          textInput("rack_pdu_amps", "Rated current (A)", value = amps,
                    placeholder = "30 or 60"),
          textInput("rack_pdu_voltage", "Voltage (V)", value = voltage,
                    placeholder = "208"),
          selectInput("rack_pdu_phase", "Phase", choices = c("Not set" = "", "Single phase" = "1", "Three phase" = "3"),
                      selected = phase),
          textInput("rack_pdu_feed", "Feed / circuit", value = feed,
                    placeholder = "A, B, UPS-A…"),
          div(class = "cops-rack-pdu-wide",
            textInput("rack_pdu_label", "Display label", value = label,
                      placeholder = sprintf("PDU %d", slot_number)))
        ),
        easyClose = TRUE,
        footer = tagList(
          modalButton("Close"),
          if (nzchar(dev)) tags$button(
            type = "button", class = "btn btn-sm btn-default",
            onclick = sprintf("Shiny.setInputValue('node_click','%s',{priority:'event'});$('.modal').modal('hide');",
                              cops_js_string(dev)),
            shiny::icon("server"), "Open asset drawer"
          ),
          if (can_admin) cops_action_button("rack_pdu_reset", "Reset override",
                                      icon = icon("undo"), class = "btn btn-sm btn-default"),
          if (can_admin) cops_action_button("rack_pdu_save", "Save PDU bay",
                                      icon = icon("save"), class = "btn btn-sm btn-primary")
        )
      ))
    }
    show_pdu_bay_config_modal(pdu)
  }, ignoreInit = TRUE)

  # Edit bay from inside the PDU drawer — reopens the config modal for
  # the slot whose drawer is open.
  observeEvent(input$rack_pdu_edit, {
    if (!session_capability_cached("*")) return()
    selected <- rack_pdu_selected()
    if (is.null(selected)) return()
    removeModal()
    # Build the config modal directly (same fields as the slot click).
    rack_name <- selected$rack; slot_number <- as.integer(selected$slot)
    can_admin <- TRUE
    pdu <- selected
    amps <- cops_or_dash(pdu$amps, "")
    voltage <- cops_or_dash(pdu$voltage, "")
    phase <- cops_or_dash(pdu$phase, "")
    feed <- cops_or_dash(pdu$feed, "")
    label <- cops_or_dash(pdu$label, "")
    dev <- cops_or_dash(pdu$device, "")
    showModal(modalDialog(
      title = sprintf("%s · Vertical PDU bay %d", rack_name, slot_number),
      div(class = "cops-rack-pdu-summary",
        div(span("Status"), strong(if (nzchar(dev)) "Assigned" else "Available")),
        div(span("Device"), strong(cops_or_dash(dev, "—"))),
        div(span("Rating"), strong(if (nzchar(amps)) paste0(amps, " A") else "Not set")),
        div(span("Source"), strong(tools::toTitleCase(cops_or_dash(pdu$source, "empty"))))
      ),
      div(class = "cops-rack-pdu-form",
        div(class = "cops-rack-pdu-wide",
          textInput("rack_pdu_device", "PDU asset / hostname", value = dev,
                    placeholder = "e.g. pdu-kh12-a")),
        textInput("rack_pdu_amps", "Rated current (A)", value = amps,
                  placeholder = "30 or 60"),
        textInput("rack_pdu_voltage", "Voltage (V)", value = voltage,
                  placeholder = "208"),
        selectInput("rack_pdu_phase", "Phase", choices = c("Not set" = "", "Single phase" = "1", "Three phase" = "3"),
                    selected = phase),
        textInput("rack_pdu_feed", "Feed / circuit", value = feed,
                  placeholder = "A, B, UPS-A…"),
        div(class = "cops-rack-pdu-wide",
          textInput("rack_pdu_label", "Display label", value = label,
                    placeholder = sprintf("PDU %d", slot_number)))
      ),
      easyClose = TRUE,
      footer = tagList(
        modalButton("Close"),
        cops_action_button("rack_pdu_reset", "Reset override",
                     icon = icon("undo"), class = "btn btn-sm btn-default"),
        cops_action_button("rack_pdu_save", "Save PDU bay",
                     icon = icon("save"), class = "btn btn-sm btn-primary")
      )
    ))
  }, ignoreInit = TRUE)

  observeEvent(input$rack_pdu_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    selected <- rack_pdu_selected()
    if (is.null(selected)) return()
    result <- tryCatch({
      cops_save_rack_pdu_slot(
        selected$rack, selected$slot,
        list(device = input$rack_pdu_device, amps = input$rack_pdu_amps,
             voltage = input$rack_pdu_voltage, phase = input$rack_pdu_phase,
             feed = input$rack_pdu_feed, label = input$rack_pdu_label)
      )
      NULL
    }, error = function(error) conditionMessage(error))
    if (!is.null(result)) {
      showNotification(result, type = "error", duration = 6)
      return()
    }
    rack_pdu_trigger(rack_pdu_trigger() + 1L)
    removeModal()
    showNotification(sprintf("Saved %s vertical PDU bay %s", selected$rack, selected$slot),
                     type = "message", duration = 4)
  }, ignoreInit = TRUE)

  rack_pdu_reset_pending <- reactiveVal(NULL)

  observeEvent(input$rack_pdu_reset, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    selected <- rack_pdu_selected()
    if (is.null(selected)) return()
    nonce <- cops_confirm_new_nonce()
    rack_pdu_reset_pending(list(selected = selected, nonce = nonce))
    cops_browser_confirm(session,
      title = sprintf("Reset %s bay %s?", selected$rack, selected$slot),
      message = "Clear the verified PDU placement? The bay returns to inventory discovery until a PDU is verified again.",
      confirm_label = "Reset Bay",
      severity = "warning",
      confirm_id = "rack_pdu_reset_confirm",
      cancel_id = "rack_pdu_reset_cancel",
      request_id = nonce,
      details = list(Rack = selected$rack, Bay = selected$slot))
  }, ignoreInit = TRUE)

  observeEvent(input$rack_pdu_reset_cancel, {
    rack_pdu_reset_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$rack_pdu_reset_confirm, {
    staged <- rack_pdu_reset_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$rack_pdu_reset_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    rack_pdu_reset_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    selected <- staged$selected
    result <- tryCatch({
      cops_save_rack_pdu_slot(selected$rack, selected$slot,
                              list(device = "", amps = "", voltage = "", phase = "", feed = "", label = ""))
      NULL
    }, error = function(error) conditionMessage(error))
    if (!is.null(result)) {
      showNotification(result, type = "error", duration = 6)
      return()
    }
    rack_pdu_trigger(rack_pdu_trigger() + 1L)
    removeModal()
    showNotification(sprintf("Reset %s PDU bay %s to inventory discovery", selected$rack, selected$slot),
                     type = "message", duration = 4)
  }, ignoreInit = TRUE)

  output$rack_view_context <- renderUI({
    req(session_data_allowed("racks:view"))
    data <- view_data()
    racks <- cops_rack_filtered_names(data, input$rack_search)
    total <- length(racks)
    if (!total) return(span(class = "cops-racks-view-context", "No matching racks"))
    page_size <- rack_page_size()
    pages <- max(1L, ceiling(total / page_size))
    page <- min(rack_page(), pages)
    visible <- min(page_size, total - (page - 1L) * page_size)
    mode_label <- cops_or_dash(RACK_MODE_LABELS[[rack_mode()]], "Rack view")
    span(class = "cops-racks-view-context",
         strong(mode_label), sprintf("%s of %s racks · page %s/%s",
           format(visible, big.mark = ","), format(total, big.mark = ","), page, pages))
  })


  # --- rack PDF export ------------------------------------------------------

  output$rack_pdf_btn <- downloadHandler(
    filename = function() {
      sprintf("rack_layout_%s_%s.pdf", rack_mode(),
              format(Sys.time(), "%Y%m%d_%H%M%S"))
    },
    content = function(file) {
      if (!session_data_allowed_fresh("racks:view")) stop("Not authorized")
      data <- view_data()
      if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
        pdf(file, width = 8.5, height = 11)
        grid::grid.text("No rack data available")
        dev.off()
        return()
      }
      cops_export_racks_pdf(data, rack_mode(), file)
    },
    contentType = "application/pdf"
  )

  output$rack_bw_pdf_btn <- downloadHandler(
    filename = function() {
      sprintf("rack_layout_bw_%s_%s.pdf", rack_mode(),
              format(Sys.time(), "%Y%m%d_%H%M%S"))
    },
    content = function(file) {
      if (!session_data_allowed_fresh("racks:view")) stop("Not authorized")
      data <- view_data()
      if (is.null(data) || is.null(data$racks) || length(data$racks) == 0) {
        pdf(file, width = 8.5, height = 11)
        grid::grid.text("No rack data available")
        dev.off()
        return()
      }
      cops_export_racks_pdf(data, rack_mode(), file, theme = COPS_PDF_THEME_BW)
    },
    contentType = "application/pdf"
  )

  output$rack_view <- renderUI({
    req(session_data_allowed("racks:view"))
    config_reload()  # refresh when cluster colors are edited
    layout_trigger()  # refresh when the rack layout is edited
    cfg_color_preview_trigger()  # refresh when live colour theme changes
    data <- view_data()
    if (is.null(data)) {
      return(cops_ds_empty(
        "No rack layout configured. Apply inventory in the Config tab."))
    }
    # Snapshot file exists but this process hasn't hydrated it yet — show
    # the loading skeleton instead of empty rack cells.  Fresh installs
    # (no cache file at all) still get the layout-only view.
    if (is.null(raw_snapshot()) && !is.null(tryCatch(cops_cache_info(), error = function(e) NULL))) {
      return(div(class = "cops-empty cops-racks-skeleton", role = "status",
                 "Loading current rack state\u2026"))
    }
    # isolate(): a reactive read+write of rack_paint_marked inside this
    # render would self-invalidate and queue a second render that can
    # collide with the in-flight one (client logs "unexpected state").
    if (!isTRUE(isolate(rack_paint_marked())) && !is.null(raw_snapshot())) {
      rack_paint_marked(TRUE)
      session_perf("rack_paint_sent")
      session$sendCustomMessage("cops:first-rack-paint", list())
    }
    if (length(data$racks) == 0) {
      return(cops_ds_empty(
        "No racks configured. Apply inventory data in the Config > Inventory section."))
    }
    racks <- cops_rack_filtered_names(data, input$rack_search)
    if (length(racks) == 0) {
      return(cops_ds_empty(
        sprintf('No racks or nodes match "%s".', cops_or_dash(input$rack_search, ""))))
    }

    n <- length(racks)
    total_pages <- ceiling(n / rack_page_size())
    p <- min(rack_page(), total_pages)
    lo <- (p - 1) * rack_page_size() + 1
    hi <- min(p * rack_page_size(), n)
    page_racks <- racks[lo:hi]
    search_query <- tolower(trimws(cops_or_dash(input$rack_search, "")))
    # One fleet scan for the whole page — cops_render_rack would
    # otherwise rebuild the identical name→label map per rack
    # (rack_page_size × ~541-row fleet query per render).
    agent_states <- if (exists("cops_agent_state_map", mode = "function"))
      cops_agent_state_map() else list()
    rack_divs <- lapply(page_racks, function(rn) {
      cops_render_rack(data$racks[[rn]], data$nodes, rack_mode(),
                       search = search_query, agent_states = agent_states)
    })

    # --- Profile legend: rack slot background colour indicates profile ---
    # Registry-derived — one canonical profile vocabulary everywhere.
    type_items <- lapply(COPS_PROFILE_KEYS, function(k)
      list(type = k, label = cops_profile_label(k)))
    type_legend <- div(class = "cops-type-legend",
      lapply(type_items, function(item) {
        div(class = "cops-type-legend-item",
          span(class = "cops-type-legend-swatch",
               style = sprintf("background:%s;", cops_profile_color(item$type))),
          span(class = "cops-rack-key-label", item$label))
      })
    )

    # --- Cluster legend: right border indicates cluster ---
    cfg <- cops_load_clusters()
    cluster_legend <- if (length(cfg$clusters) > 0) {
      div(class = "cops-cluster-legend",
        lapply(cfg$clusters, function(cl) {
          cl_color <- if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else
            cops_cluster_color(cl$name)
          div(class = "cops-cluster-legend-item",
            span(class = "cops-cluster-legend-dot",
                 style = sprintf("background:%s;", cl_color)),
            span(class = "cops-rack-key-label", cl$public_name))
        })
      )
    } else NULL

    per_page <- suppressWarnings(as.integer(rack_page_size()))
    if (!is.finite(per_page) || per_page < 1L) per_page <- 4L
    # One balanced row: the panel body scrolls horizontally when the page
    # outgrows the viewport, so racks never stack vertically.
    rows <- 1L
    cols <- max(1L, as.integer(ceiling(per_page / rows)))
    overview <- identical(rack_mode(), "overview")
    wrap_class <- paste("cops-rack-view-wrap cops-rack-view-balanced",
                        if (overview) "is-overview" else NULL,
                        if (nzchar(search_query)) "cops-rack-searching" else NULL)
    grid_style <- if (overview) {
      sprintf("grid-template-columns: repeat(%d, minmax(380px, 450px)); justify-content:safe center;", cols)
    } else {
      sprintf("grid-template-columns: repeat(%d, minmax(360px, 1fr));", cols)
    }

    thermal_overlay <- NULL
    if (identical(rack_mode(), "temperature")) {
      thermal_bg <- cops_racks_thermal_background(page_racks, data$racks, data$nodes, cols, rows)
      if (!is.null(thermal_bg)) {
        grid_style <- paste0(grid_style, ";position:relative;")
        thermal_overlay <- div(
          class = "cops-racks-thermal-overlay",
          style = sprintf(
            "position:absolute;inset:0;z-index:2;pointer-events:none;background-image:url('%s');background-size:100%% 100%%;background-repeat:no-repeat;background-position:center;",
            thermal_bg
          )
        )
      }
    }

    mode_legend <- cops_render_legend(rack_mode())
    mode_heading <- switch(rack_mode(),
      overview    = "Overview",
      slurm       = "Slurm State",
      health      = "Health",
      power_state = "Power State",
      temperature = "Temperature",
      power       = "Power",
      cpu         = "CPU",
      gpu         = "GPU",
      "Mode")

    div(class = wrap_class,
      div(class = "cops-rack-grid", style = grid_style, rack_divs, if (!is.null(thermal_overlay)) thermal_overlay else NULL),
      div(class = "cops-rack-legend-overlay cops-rack-keybar",
        div(class = "cops-rack-legend-block cops-rack-legend-right cops-rack-key-card cops-rack-key-mode",
          div(class = "cops-rack-key-head",
            div(class = "cops-rack-key-title",
              span(class = "cops-rack-key-marker is-view"),
              "Active view"),
            span(class = "cops-rack-key-current", mode_heading)),
          mode_legend),
        div(class = "cops-rack-legend-block cops-rack-legend-left cops-rack-key-card",
          div(class = "cops-rack-key-head",
            div(class = "cops-rack-key-title",
              span(class = "cops-rack-key-marker is-type"),
              "Asset types"),
            span(class = "cops-rack-key-count", sprintf("%d types", length(type_items)))),
          type_legend),
        div(class = "cops-rack-legend-block cops-rack-legend-center cops-rack-key-card",
          div(class = "cops-rack-key-head",
            div(class = "cops-rack-key-title",
              span(class = "cops-rack-key-marker is-cluster"),
              "Clusters"),
            span(class = "cops-rack-key-count",
                 sprintf("%d configured", length(cfg$clusters)))),
          if (is.null(cluster_legend))
            div(class = "cops-rack-key-empty", "No cluster colors configured")
          else cluster_legend)
      )
    )
  })

  # --- rack commissioning --------------------------------------------------

  # Placement editor — empty-U clicks open this shared form.  An existing
  # canonical row that is Not placed can be searched and bound here; a
  # manual hostname/BMC still creates an offline/non-agent row.  There is
  # no identity reconciliation step — the row's BMC IP is already its key.
  commission_open <- function(rack, ru, height) {
    layout <- rack_layout()
    rack_opts <- cops_rack_choices(layout)
    showModal(modalDialog(
      title = sprintf("Commission %s / U%d (%dU)", rack, ru, height),
      size = "m",
      easyClose = TRUE,
      cops_commission_modal(rack, ru, height, rack_opts),
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("commission_run", "Commission", class = "btn btn-success")
      )
    ))
  }

  # Server-side search of canonical Not-placed rows — bounded results;
  # selecting a row fills the hostname field (identity already canonical).
  output$commission_row_pick <- renderUI({
    q <- tolower(trimws(cops_or_dash(input$commission_row_search, "")))
    if (!nzchar(q)) return(NULL)
    rows <- tryCatch(cops_inventory_unplaced_search(q, limit = 20L),
                     error = function(e) NULL)
    if (is.null(rows) || !nrow(rows)) {
      return(div(class = "cops-commission-note", "No matching Not-placed rows."))
    }
    # Search results are clickable rows, not an identity dropdown — the
    # operator picks a canonical inventory record and its hostname
    # prefills the placement form.
    tagList(
      lapply(seq_len(nrow(rows)), function(i) {
        hn <- rows$hostname[i]
        asg <- cops_or_dash(rows$bmc_ip_assigned[i], "")
        det <- cops_or_dash(rows$agent_bmc_ip[i], "")
        bmc_txt <- if (nzchar(asg)) sprintf("%s (assigned)", asg)
          else if (nzchar(det)) sprintf("%s (detected)", det)
          else "no BMC"
        tags$button(type = "button", class = "cops-commission-pick",
          `data-host` = hn,
          sprintf("%s — %s", hn, bmc_txt))
      }),
      tags$script(HTML(paste0(
        "$(document).off('click.copsRowPick').on('click.copsRowPick',",
        "'.cops-commission-pick',function(){",
        "$('#commission_base').val(this.dataset.host).trigger('change');",
        "});"))))
  })

  observeEvent(input$rack_commission, {
    payload <- input$rack_commission
    if (is.null(payload) || !nzchar(payload)) return()
    if (!session_capability_cached("inventory:commission")) return()
    parts <- strsplit(payload, "|", fixed = TRUE)[[1]]
    if (length(parts) != 3) return()
    rack <- parts[1]
    ru <- as.integer(parts[2])
    height <- as.integer(parts[3])
    if (is.na(ru) || is.na(height)) return()
    commission_open(rack, ru, height)
  })

  output$commission_custom_profile <- renderUI({
    if (identical(input$commission_profile, "custom"))
      textInput("commission_profile_custom", "Custom profile",
                placeholder = "e.g. storage, network, ups", width = "180px")
    else NULL
  })

  output$edit_ru_custom_profile <- renderUI({
    if (identical(input$edit_ru_profile, "custom"))
      textInput("edit_ru_profile_custom", "Custom profile",
                placeholder = "e.g. storage, network, ups", width = "180px")
    else NULL
  })

  output$edit_ru_custom_group <- renderUI({
    if (identical(input$edit_ru_group, "custom"))
      textInput("edit_ru_group_custom", "Custom group",
                placeholder = "e.g. baremetal, dgx-pods", width = "180px")
    else NULL
  })

  # RU control swaps to a bay selector for vertical zero-U PDUs — only
  # the four explicit bays 1.1-1.4 are valid (never auto-assigned).
  edit_ru_u_init <- reactiveVal("1")
  output$edit_ru_u_ui <- renderUI({
    prof <- tolower(trimws(cops_or_dash(input$edit_ru_profile, "")))
    if (identical(prof, "custom"))
      prof <- tolower(trimws(cops_or_dash(input$edit_ru_profile_custom, "")))
    kind <- if (exists("cops_kind_from_profile", mode = "function")) {
      cops_kind_from_profile(prof,
        cops_or_dash(input$edit_node_name, ""))
    } else "server"
    cur <- cops_or_dash(input$edit_ru_u, "")
    init <- edit_ru_u_init()
    if (identical(kind, "pdu")) {
      bays <- c("1.1", "1.2", "1.3", "1.4")
      selectInput("edit_ru_u", "PDU bay (zero-U)", choices = bays,
                  selected = if (init %in% bays) init else "1.1",
                  width = "120px")
    } else {
      val <- suppressWarnings(as.integer(if (nzchar(as.character(cur)))
                                          cur else init))
      if (is.na(val) || val < 1) val <- 1
      numericInput("edit_ru_u", "RU", value = val, min = 1, width = "120px")
    }
  })

  output$commission_names <- renderUI({
    base <- cops_or_dash(input$commission_base, "")
    if (!nzchar(base)) return(div(class = "cops-commission-note",
      "Type a hostname to see the derived SSH-HOST default."))
    div(class = "cops-commission-names",
      div(class = "cops-commission-row",
        span("SSH-HOST"), span(class = "cops-commission-val", base)))
  })

  # Inline field validation — field-anchored, live, quiet while the
  # field is untouched (empty never errors; the commission_run path
  # re-runs the same checks server-side as the authoritative gate).
  commission_field_err <- function(msg)
    div(class = "cops-commission-error", role = "alert", msg)

  output$commission_base_msg <- renderUI({
    hn <- trimws(cops_or_dash(input$commission_base, ""))
    if (!nzchar(hn)) return(NULL)
    if (grepl("^KH[0-9]", hn))
      return(commission_field_err(
        "KH<digits> names are rack placeholders, not hostnames"))
    if (!grepl("^[A-Za-z0-9._-]{1,64}$", hn))
      return(commission_field_err(
        "Letters, digits, '.', '_' and '-' only (max 64 chars)"))
    NULL
  })

  output$commission_bmc_ip_msg <- renderUI({
    ip <- trimws(cops_or_dash(input$commission_bmc_ip, ""))
    if (!nzchar(ip)) return(NULL)
    if (is.na(cops_bmc_ip_normalize(ip)))
      return(commission_field_err("Not a valid IP address"))
    NULL
  })

  # The one cross-field check the result box never explained well —
  # a device of height H ending at RU must not start below RU 1.
  output$commission_fit_msg <- renderUI({
    ru <- suppressWarnings(as.integer(input$commission_ru)[1L])
    h <- suppressWarnings(as.integer(input$commission_height)[1L])
    if (!is.finite(ru) || !is.finite(h) || h < 1L) return(NULL)
    if (ru - h + 1L < 1L)
      return(commission_field_err(sprintf(
        "A %dU device ending at RU %d would start below RU 1", h, ru)))
    NULL
  })

  observeEvent(input$commission_run, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user,
                               "inventory:commission", session,
                               session_token)) return()
    base <- cops_or_dash(input$commission_base, "")
    if (!nzchar(base)) {
      output$commission_result <- renderUI(div(class = "cops-commission-error",
        "Enter a hostname."))
      return()
    }
    rack <- cops_or_dash(input$commission_rack, "")
    ru <- as.integer(input$commission_ru)[1L]
    height <- as.integer(input$commission_height)[1L]
    node_profile <- cops_or_dash(input$commission_profile, "gpu")
    if (!nzchar(node_profile)) node_profile <- "gpu"
    # Handle custom profile
    if (identical(node_profile, "custom")) {
      node_profile <- tolower(trimws(cops_or_dash(input$commission_profile_custom, "")))
      if (!nzchar(node_profile)) {
        output$commission_result <- renderUI(div(class = "cops-commission-error",
          "Enter a custom profile name."))
        return()
      }
    }

    # Canonical key — a custom entry or legacy token normalizes through
    # the registry before it reaches racks.csv / desired_profile.  `auto`
    # is a detection policy, never a stored asset profile.
    node_profile <- cops_profile_normalize(node_profile)
    if (identical(node_profile, "auto")) {
      output$commission_result <- renderUI(div(class = "cops-commission-error",
        "'auto' is a detection policy, not an asset profile — pick a canonical profile."))
      return()
    }

    if (!nzchar(rack) || is.na(ru) || ru < 1 ||
        is.na(height) || height < 1 || (ru - height + 1) < 1) {
      output$commission_result <- renderUI(div(class = "cops-commission-error",
        "Rack U and height must be positive and fit the rack."))
      return()
    }

    # Replace any existing entry for this node, then append the new one.
    cjob <- cops_job_add("asset", base, "COMMISSION",
      actor = cops_or_dash(session_user(), "operator"),
      idempotency_key = cops_job_idem_key("asset.commission", base),
      control_id = "commission_run")
    rack_file <- COPS_CONFIG$racks_file
    if (nzchar(rack_file)) {
      bmc_in <- trimws(cops_or_dash(input$commission_bmc_ip, ""))
      # Targeted single-asset write — the canonical mutation fast path.
      # Blank BMC/credential cells inherit the asset's stored values
      # (the closure's prev-row carryover); strict_bmc keeps the
      # "not a valid BMC IP" input check; cross-asset BMC claims are
      # refused inside the write transaction.
      res <- cops_inventory_mutate_routed(rack_file,
        list(hostname = base,
          row = list(hostname = base, rack = rack,
            ru = as.character(ru), height = as.character(height),
            profile = node_profile, bmc_ip = bmc_in,
            bmc_user = trimws(cops_or_dash(input$commission_bmc_user, "")),
            bmc_check = trimws(cops_or_dash(input$commission_bmc_check, ""))),
          inherit_blank = c("bmc_ip", "bmc_user", "bmc_check"),
          strict_bmc = TRUE,
          actor = cops_or_dash(session_user(), "operator"),
          op = "inventory_commission",
          create_infra = TRUE), session_token())
      if (!isTRUE(res$ok)) {
        cops_job_update(cjob, status = "failed", progress = 1,
                        message = "could not write inventory")
        output$commission_result <- renderUI(div(class = "cops-commission-error",
          cops_or_dash(res$error, "Could not update inventory.")))
        return()
      }
      if (!isTRUE(res$csv_exported)) {
        # Placement committed to the registry; only the CSV export failed.
        cops_job_update(cjob, status = "done", progress = 1,
          message = cops_or_dash(res$error, "racks.csv export failed"))
        output$commission_result <- renderUI(div(class = "cops-commission-error",
          cops_or_dash(res$error,
            "placement saved; racks.csv export FAILED")))
        layout_trigger(layout_trigger() + 1)
        return()
      }
      layout_trigger(layout_trigger() + 1)
    }

    cops_job_update(cjob, status = "done", progress = 1,
      message = sprintf("commissioned %s at %s U%d", base, rack, ru))
    removeModal()
    showNotification(sprintf("Commissioned %s: %s U%d (%dU, %s)", base, rack, ru, height, node_profile),
                     type = "message", duration = 3)
  })

  # --- node RU editor ------------------------------------------------------

  find_node_rack_slot <- function(data, node_name) {
    # Read the CSV directly for accurate rack/ru/height/kind/cluster/class values.
    rack_file <- COPS_CONFIG$racks_file
    if (!nzchar(rack_file) || !cops_fs_exists(rack_file)) return(NULL)
    inventory <- cops_inventory_frame(rack_file)
    if (is.null(inventory)) return(NULL)
    hit <- which(cops_inventory_match(inventory, node_name))
    if (length(hit)) {
      row <- inventory[hit[1], , drop = FALSE]
      return(list(rack = row$rack, ru = as.integer(row$ru),
                  kind = cops_kind_from_profile(row$profile, row$hostname),
                  height = as.integer(row$height),
                  node_class = tolower(row$profile)))
    }
    NULL
  }

  observeEvent(input$edit_ru, {
    node <- current_node()
    if (is.null(node)) return()
    data <- view_data()
    slot <- find_node_rack_slot(data, node)
    layout <- rack_layout()
    rack_opts <- cops_rack_choices(layout)
    grp_opts <- cops_group_choices()
    grp_cur <- cops_asset_group_lookup(node)
    if (is.null(slot)) {
      showModal(modalDialog(
        title = sprintf("Add to rack: %s", node),
        size = "s",
        easyClose = TRUE,
        cops_edit_ru_modal(node, "", 1, 2, "server", "", rack_opts,
                           grp_cur$cluster, grp_opts),
        footer = tagList(
          modalButton("Cancel"),
          cops_action_button("edit_ru_save", "Save", class = "btn btn-success")
        )
      ))
      updateTextInput(session, "edit_node_name", value = node)
      updateSelectInput(session, "edit_ru_rack",
                        choices = rack_opts, selected = rack_opts[1])
      edit_ru_u_init("1")
      updateNumericInput(session, "edit_ru_height", value = 2)
      updateSelectInput(session, "edit_ru_profile",
                        choices = COPS_PROFILE_CHOICES, selected = "gpu")
      updateSelectInput(session, "edit_ru_group",
        choices = c("(none)" = "", grp_opts, "Custom…" = "custom"),
        selected = if (nzchar(grp_cur$cluster) &&
                       grp_cur$cluster %in% grp_opts) grp_cur$cluster
                   else if (nzchar(grp_cur$cluster)) "custom" else "")
    } else {
      showModal(modalDialog(
        title = sprintf("Edit layout: %s", node),
        size = "s",
        easyClose = TRUE,
        cops_edit_ru_modal(node, slot$rack, slot$ru, slot$height, slot$kind, slot$node_class, rack_opts,
                           grp_cur$cluster, grp_opts),
        footer = tagList(
          modalButton("Cancel"),
          cops_action_button("edit_ru_save", "Save", class = "btn btn-success")
        )
      ))
      updateTextInput(session, "edit_node_name", value = node)
      updateSelectInput(session, "edit_ru_rack",
                        choices = rack_opts, selected = slot$rack)
      edit_ru_u_init(as.character(
        if (nzchar(cops_or_dash(slot$bay, ""))) slot$bay else slot$ru))
      updateNumericInput(session, "edit_ru_height", value = slot$height)
      # Normalize the stored profile once — legacy tokens resolve to their
      # canonical key; unknown non-canonical values fall back to the
      # "custom" free-text escape so nothing is silently reclassified.
      prof_norm <- cops_profile_normalize(slot$node_class)
      prof_val <- if (nzchar(prof_norm) &&
                      prof_norm %in% unlist(COPS_PROFILE_CHOICES)) {
        prof_norm
      } else if (nzchar(slot$node_class)) "custom"
      else "gpu"
      updateSelectInput(session, "edit_ru_profile",
                        choices = COPS_PROFILE_CHOICES, selected = prof_val)
      updateSelectInput(session, "edit_ru_group",
        choices = c("(none)" = "", grp_opts, "Custom…" = "custom"),
        selected = if (nzchar(grp_cur$cluster) &&
                       grp_cur$cluster %in% grp_opts) grp_cur$cluster
                   else if (nzchar(grp_cur$cluster)) "custom" else "")
    }
  })

  output$edit_ru_result <- renderUI({
    # Placeholder; updated by save observer
    div()
  })

  observeEvent(input$edit_ru_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    node <- current_node()
    new_name <- cops_or_dash(input$edit_node_name, "")
    new_rack <- cops_or_dash(input$edit_ru_rack, "")
    new_profile <- cops_or_dash(input$edit_ru_profile, "gpu")
    if (!nzchar(new_profile)) new_profile <- "gpu"
    # Handle custom profile
    if (identical(new_profile, "custom")) {
      new_profile <- tolower(trimws(cops_or_dash(input$edit_ru_profile_custom, "")))
      if (!nzchar(new_profile)) {
        output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
          "Enter a custom profile name."))
        return()
      }
    }
    new_profile <- cops_profile_normalize(new_profile)
    if (identical(new_profile, "auto")) {
      output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
        "'auto' is a detection policy, not an asset profile — pick a canonical profile."))
      return()
    }
    edit_kind <- cops_kind_from_profile(new_profile, new_name)
    is_pdu <- identical(edit_kind, "pdu")
    if (is_pdu) {
      place <- cops_parse_placement(cops_or_dash(input$edit_ru_u, ""), "pdu")
      # A bay is never inferred: the operator must pick 1.1-1.4 explicitly.
      # Blank stays PDU_BAY_REQUIRED in inventory but cannot be "saved" as
      # a placement choice from the edit form.
      if (!isTRUE(place$ok) || !nzchar(place$bay)) {
        output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
          if (nzchar(place$error)) place$error else
            "Select a vertical PDU bay (1.1, 1.2, 1.3 or 1.4)."))
        return()
      }
      new_ru <- place$bay
      new_height <- 0L
    } else {
      new_ru <- suppressWarnings(as.integer(input$edit_ru_u))
      new_height <- as.integer(input$edit_ru_height)
      if (is.na(new_ru) || new_ru < 1 ||
          is.na(new_height) || new_height < 1 ||
          (new_ru - new_height + 1) < 1) {
        output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
          "Node name, rack, rack U, and height must fit the rack."))
        return()
      }
    }

    if (!nzchar(new_name) || !nzchar(new_rack)) {
      output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
        "Node name and rack are required."))
      return()
    }

    # Rewrite the local racks CSV in place.
    rack_file <- COPS_CONFIG$racks_file
    if (!nzchar(rack_file)) {
      output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
        "No local racks file configured (COPS_RACKS)."))
      return()
    }
    if (!cops_fs_exists(rack_file)) {
      output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
        "Racks file not found."))
      return()
    }

    # The original node name is the currently open node. Search the CSV
    # directly (not the reactive data) so we always find the old row even
    # if the reactive hasn't refreshed yet.
    old_name <- node

    # Targeted single-asset write — same canonical write authority,
    # no whole-frame rebuild.  BMC/credential facts carry over via
    # inherit_blank; a rename into a claimed hostname conflicts inside
    # the lock; agent-owned renames are refused by the funnel's guard.
    res <- cops_inventory_mutate_routed(rack_file,
      list(hostname = old_name,
        row = list(hostname = new_name, rack = new_rack,
          ru = as.character(new_ru),
          height = as.character(new_height),
          profile = tolower(new_profile)),
        inherit_blank = c("bmc_ip", "bmc_user", "bmc_check"),
        actor = cops_or_dash(session_user(), "operator"),
        op = "inventory_edit_ru"), session_token())
    if (!isTRUE(res$ok)) {
      output$edit_ru_result <- renderUI(div(class = "cops-commission-error",
        cops_or_dash(res$error, "Could not update inventory.")))
      return()
    }
    # Group assignment — registry write separate from the file-column
    # mutation: `cluster` is derived, never a racks.csv field.  Manual
    # assignment survives refresh (collectors only fill empty cells).
    new_group <- cops_or_dash(input$edit_ru_group, "")
    if (identical(new_group, "custom"))
      new_group <- trimws(cops_or_dash(input$edit_ru_group_custom, ""))
    grp_note <- ""
    lk <- cops_asset_group_lookup(new_name)
    if (!nzchar(lk$asset_id)) {
      if (nzchar(new_group))
        grp_note <- " — group not saved: asset not registered"
    } else {
      gres <- cops_agent_set_group(lk$asset_id, new_group,
        actor = cops_or_dash(session_user(), "operator"))
      if (!isTRUE(gres$ok))
        grp_note <- sprintf(" — group not saved: %s",
                            cops_or_dash(gres$error, "write failed"))
    }
    layout_trigger(layout_trigger() + 1)
    removeModal()
    inventory_csv_warn(res)
    loc <- if (is_pdu) sprintf("bay %s", new_ru) else sprintf("U%d", new_ru)
    showNotification(sprintf("Saved %s: %s %s (%dU, %s)%s", new_name, new_rack, loc, new_height, new_profile, grp_note),
                     type = "message", duration = 3)
  })

  # --- node retirement -----------------------------------------------------

  retire_pending <- reactiveVal(NULL)

  observeEvent(input$retire_node, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    node <- current_node()
    if (is.null(node) || !nzchar(node)) return()
    nd <- isolate(node_data())
    active_jobs <- suppressWarnings(as.integer(cops_or_dash(nd$slurm$active_jobs, "0")))
    if (is.na(active_jobs)) active_jobs <- 0L
    nonce <- cops_confirm_new_nonce()
    retire_pending(list(node = node, nonce = nonce))
    cops_browser_confirm(session,
      title = sprintf("Retire asset %s?", node),
      confirm_label = "Retire asset",
      severity = "danger",
      confirm_id = "retire_confirm",
      cancel_id = "retire_cancel",
      request_id = nonce,
      capture = c("retire_reason", "retire_ack"),
      details = list(
        Node = node,
        Power = cops_or_dash(nd$bmc$power_state, "unknown"),
        `Active jobs` = active_jobs),
      body = tagList(
        div(class = "cops-banner cops-banner-warn",
          strong("This removes the asset from active COPS inventory and collection. "),
          "Its final inventory assignment and complete current node snapshot will remain available in Config > Inventory > Retired Assets."),
        textAreaInput("retire_reason", "Retirement reason", rows = 3,
                      placeholder = "Example: decommissioned after lifecycle replacement"),
        checkboxInput("retire_ack",
          "I understand this does not drain Slurm, stop jobs, or power off the hardware.",
          value = FALSE)))
  }, ignoreInit = TRUE)

  observeEvent(input$retire_cancel, {
    retire_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$retire_confirm, {
    staged <- retire_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$retire_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) {
      retire_pending(NULL)
      cops_confirm_dismiss(session)
      return()
    }
    node <- staged$node
    vals <- cops_confirm_payload(input$retire_confirm)$values
    reason <- trimws(cops_or_dash(vals$retire_reason, ""))
    if (!nzchar(reason)) {
      cops_confirm_reenable(session)
      showNotification("Enter a retirement reason so the asset record remains auditable.",
                       type = "error", duration = 5)
      return()
    }
    if (!isTRUE(vals$retire_ack)) {
      cops_confirm_reenable(session)
      showNotification("Confirm that retirement does not perform scheduler or power actions.",
                       type = "error", duration = 5)
      return()
    }
    retire_pending(NULL)
    cops_confirm_dismiss(session)
    nd <- isolate(node_data())
    if (is.null(nd)) {
      data <- isolate(view_data())
      resolved <- if (!is.null(data) && !is.null(data$nodes)) cops_resolve_node(node, data$nodes) else NULL
      if (!is.null(resolved)) nd <- data$nodes[[resolved]]
    }
    actor <- cops_or_dash(session_user(), "unknown")
    rjob <- cops_job_add("asset", node, "RETIRE", actor = actor,
      idempotency_key = cops_job_idem_key("asset.retire", node),
      control_id = cops_or_dash(input$retire_confirm$source, ""))
    result <- tryCatch(
      cops_retire_asset(node = node, inventory_path = COPS_CONFIG$racks_file,
                        snapshot = nd, actor = actor, reason = reason),
      error = function(error) error
    )
    cops_job_update(rjob,
      status = if (inherits(result, "error")) "failed" else "done",
      progress = 1,
      message = if (inherits(result, "error")) conditionMessage(result)
                else "asset retired")
    if (inherits(result, "error")) {
      cops_audit_log("asset_retire", target = node, reason = reason,
                     result = paste("failed", conditionMessage(result)),
                     actor = actor, session_id = session_id)
      showNotification(paste("Could not retire asset:", conditionMessage(result)),
                       type = "error", duration = 8)
      return()
    }
    cops_audit_log("asset_retire", target = node, reason = reason,
                   result = "success", actor = actor, session_id = session_id)
    # Registry lifecycle: mark the asset retired so it leaves every active
    # scope and stops generating alerts/jobs.  History is preserved.  If the
    # audited API path fails the registry still says "active" — which also
    # blocks a later recommission — so the failure is surfaced, not
    # swallowed.
    reg_ok <- tryCatch({
      res <- cops_resolve_asset(node)
      if (is.null(res)) TRUE else {
        ares <- cops_api_asset_retire(res$asset_id, actor = actor)
        isTRUE(ares$ok)
      }
    }, error = function(e) FALSE)
    if (!isTRUE(reg_ok)) {
      cops_audit_log("asset_retire", target = node,
                     result = "registry lifecycle update failed",
                     actor = actor, session_id = session_id)
      showNotification(
        paste("Inventory retired, but the registry lifecycle update failed —",
              "recommission may need manual repair."),
        type = "warning", duration = 10)
    }
    layout_trigger(layout_trigger() + 1L)
    inv_table_trigger(inv_table_trigger() + 1L)
    retired_trigger(retired_trigger() + 1L)
    isolate({
      current_node(NULL)
      node_data(NULL)
      sel_data(NULL)
    })
    removeModal()
    showNotification(
      sprintf("Retired %s. Archived the final snapshot and removed %d active inventory row%s.",
              node, result$removed_rows, if (result$removed_rows == 1L) "" else "s"),
      type = "message", duration = 7)
  }, ignoreInit = TRUE)

  # --- node drawer ---------------------------------------------------------

  # Track the currently open node name for SEL on-demand loading
  current_node <- reactiveVal(NULL)
  sel_data <- reactiveVal(NULL)
  sel_loading <- reactiveVal(FALSE)
  sel_job <- reactiveVal(NULL)
  sel_clear_job <- reactiveVal(NULL)
  node_refresh_job <- reactiveVal(NULL)
  # The infrastructure asset currently open in the PDU/infra drawer —
  # the REFRESH <CLASS> button polls exactly this asset, never a node.
  pdu_drawer_asset <- reactiveVal(NULL)
  pdu_refresh_job <- reactiveVal(NULL)

  # Track the active node drawer tab so it survives data refreshes.
  # Without this, every cache poll re-renders the tabsetPanel and resets
  # to the first tab ("Overview"), making it impossible to stay on
  # Maintenance, Sensors, SEL, etc.
  node_active_tab <- reactiveVal("Overview")

  observeEvent(input$node_tabs, {
    tab <- input$node_tabs
    if (!is.null(tab) && nzchar(tab)) node_active_tab(tab)
  }, ignoreNULL = TRUE, ignoreInit = TRUE)

  # ?node=X&nodeTab=Y deep link — sent before node_click in the same
  # flush so the drawer renders with this tab already selected.  Charset
  # -bounded here; spec-level validity is enforced by cops_node_drawer's
  # selected_tab fallback to Overview.
  observeEvent(input$cops_node_deep_tab, {
    if (!session_data_allowed("nodes:view")) return()
    tab <- cops_or_dash(input$cops_node_deep_tab, "")
    if (grepl("^[A-Za-z /&_-]{1,40}$", tab)) node_active_tab(tab)
  }, ignoreNULL = TRUE, ignoreInit = TRUE)

  # Drawer dismissed (Escape/backdrop/footer Close — reported by the
  # hidden.bs.modal listener emitted by cops_node_drawer).  Clearing the
  # drawer's session state makes output$node_drawer_live re-render NULL, so
  # the NEXT open's fresh uiOutput bind never receives this drawer's stale
  # cached render (which used to land first, then get swapped mid-click —
  # detaching element handles and dropping DOM state).  node_data(NULL)
  # also stops the telemetry poll through the node_data() observers below.
  observeEvent(input$cops_node_drawer_dismissed, {
    d <- input$cops_node_drawer_dismissed
    dismissed_node <- if (is.list(d)) cops_or_dash(d$node, "") else ""
    # A newer drawer may already be open for a different node (or the same
    # node reopened) — only clear when the dismissed drawer is still the
    # current one, so a late hidden.bs.modal can't blank the live drawer.
    if (!identical(dismissed_node, isolate(current_node()))) return()
    isolate({
      current_node(NULL)
      node_data(NULL)
      sel_data(NULL)
    })
    # node_data(NULL) cannot reach the observeEvent(node_data()) teardown
    # below (ignoreNULL), so stop the in-flight telemetry child and clear the
    # last sample here — otherwise the poll lingers up to the self-kill
    # guard on a drawer that is already closed.
    cops_telemetry_stop()
    topo_telemetry(NULL)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  # Per-node data: snapshot the node data at the moment the drawer is opened.
  # The drawer does NOT re-render on every cache poll — it renders once when
  # a node is clicked and stays stable until the user closes/reopens it.
  # This eliminates the rapid flickering caused by per-second data refreshes
  # replacing the entire tabsetPanel DOM.
  node_data <- reactiveVal(NULL)
  node_data_hash <- reactiveVal("")
  node_history_trigger <- reactiveVal(0L)
  node_history_zoom_metric <- reactiveVal(NULL)
  node_history_zoom_data <- reactiveVal(NULL)
  node_snapshot_capture_proc <- reactiveVal(NULL)
  node_restore_pending <- reactiveVal(NULL)
  topo_selected <- reactiveVal(NULL)
  topo_telemetry <- reactiveVal(NULL)
  topo_proc <- reactiveVal(NULL)
  network_flow_node_target <- reactiveVal(NULL)

  observeEvent(input$cops_network_flow_node_target, {
    if (!session_data_allowed("nodes:view")) return()
    target <- input$cops_network_flow_node_target
    if (is.null(target) || !nzchar(cops_or_dash(target$hostname, ""))) return()
    network_flow_node_target(target)
    # Set this before node_data changes so the drawer's existing restoration
    # observer opens directly on Topology instead of briefly showing Overview.
    node_active_tab("Topology")
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  # --- P7 lazy drawer tabs ---------------------------------------------------
  # Tab bodies render on FIRST activation only — opening the drawer never
  # calculates hidden tabs, and a body is cached for the rest of the
  # drawer session (load-once).  Output ids carry a per-open sequence so
  # a late flush for node A can never land in node B's drawer (stale
  # response cannot overwrite — the DOM ids simply no longer exist).
  # The sequence is owned by node_drawer_live itself: it bumps exactly when
  # the drawer (re)opens for a different node — in the SAME evaluation that
  # builds the drawer — so a separate observer can never interleave a stale
  # prefix, and re-renders for the same node (node_data refresh) keep the
  # ids stable so already-rendered tabs repopulate instead of resetting.
  node_lazy_rendered <- new.env(parent = emptyenv())
  node_drawer_seq <- reactiveVal(0L)
  node_lazy_state <- new.env(parent = emptyenv())
  node_lazy_state$node <- "__none__"

  output$node_drawer_live <- renderUI({
    req(session_data_allowed("nodes:view"))
    node_name <- current_node()
    nd <- node_data()
    if (is.null(node_name) || is.null(nd)) {
      node_lazy_state$node <- NULL
      return(NULL)
    }
    if (!identical(node_lazy_state$node, node_name)) {
      node_lazy_state$node <- node_name
      node_drawer_seq(isolate(node_drawer_seq()) + 1L)
      rm(list = ls(node_lazy_rendered), envir = node_lazy_rendered)
    }
    seq_now <- isolate(node_drawer_seq())
    # The selected tab renders eagerly — mark its lazy key so the tabset's
    # initial input event doesn't build it a second time.
    sel_slug <- cops_node_tab_slug(isolate(node_active_tab()))
    node_lazy_rendered[[paste0("node_lazy_", seq_now, "_", sel_slug)]] <- TRUE
    # topo_telemetry() is isolated: it refreshes on the 1s telemetry poll and
    # must NOT re-render the drawer shell — a renderUI swap detaches every
    # element (tab anchors lose clicks mid-flight, DOM state/marks drop) and
    # resets the tabset to selected_tab.  Live telemetry still reaches the
    # Topology canvas via output$cops_topology_main, which depends on
    # topo_telemetry() itself; lazy bodies read the latest sample at
    # activation via their own isolated read.
    cops_node_drawer(nd, isolate(topo_telemetry()), selected_tab = isolate(node_active_tab()),
                     actor = cops_or_dash(session_user(), ""), lazy = TRUE,
                     lazy_prefix = paste0("node_lazy_", seq_now, "_"))
  })
  # The drawer element is unbound while the modal is closed — by default
  # Shiny suspends it, so renders computed between opens are HELD and the
  # next bind replays the client's stale stored value (previous node's
  # drawer), swapped out mid-interaction by the late delivery.  Keep it
  # active: values stream to the client's output cache immediately, so a
  # fresh bind always replays the latest render (empty after dismiss, the
  # new node's drawer after open).
  outputOptions(output, "node_drawer_live", suspendWhenHidden = FALSE)

  # Fires ONLY on a real tab-selection input event — never on node_data or
  # seq changes.  Assigning an output during the drawer-open flush would
  # emit its value before the placeholder element exists client-side, and
  # Shiny drops values for unbound ids (permanent skeleton).  An input
  # event can only arrive after the tabset is bound, so the element is
  # guaranteed present when the render lands.
  observeEvent(input$node_tabs, {
    tab <- input$node_tabs
    nd <- isolate(node_data())
    if (is.null(tab) || !nzchar(tab) || is.null(nd)) return()
    slug <- cops_node_tab_slug(tab)
    seq <- isolate(node_drawer_seq())
    key <- paste0("node_lazy_", seq, "_", slug)
    if (isTRUE(node_lazy_rendered[[key]])) return()
    node_lazy_rendered[[key]] <- TRUE
    retry_id <- paste0("node_tab_retry_", seq, "_", slug)
    output[[key]] <- renderUI({
      input[[retry_id]]   # Retry button dependency — re-runs build on click
      nd_now <- node_data()   # refresh dep — re-runs while this drawer lives
      if (is.null(nd_now) ||
          !identical(isolate(node_drawer_seq()), seq)) return(NULL)
      spec <- cops_node_tab_specs(nd_now, isolate(topo_telemetry()),
                                  actor = cops_or_dash(session_user(), ""))
      build <- NULL
      for (sp in spec$tabs)
        if (identical(sp$slug, slug)) { build <- sp$build; break }
      if (is.null(build)) return(NULL)
      tryCatch(build(), error = function(e) {
        warning("COPS lazy tab '", slug, "' failed: ", conditionMessage(e))
        div(class = "cops-node-tab-error",
            div(class = "cops-ds-empty",
                "This section failed to load."),
            cops_action_button(retry_id, "Retry",
                         class = "btn btn-default btn-sm"))
      })
    })
    # The placeholder sits in an inactive Bootstrap pane (display:none) —
    # Shiny would suspend the output and never deliver the render while a
    # competing tab event re-hides it.  Opt out: a bound element receives
    # its value whether visible or not.
    outputOptions(output, key, suspendWhenHidden = FALSE)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  node_history_data <- reactive({
    req(session_data_allowed("sensors:view"))
    node_history_trigger()
    invalidateLater(15000, session)
    node <- current_node()
    if (is.null(node) || !nzchar(node)) return(data.frame())
    range <- cops_history_range_seconds(if (is.null(input$node_history_range)) "24h" else input$node_history_range)
    tryCatch(cops_snapshot_node_history(node, as.integer(Sys.time()) - range),
             error = function(e) data.frame())
  })

  node_restore_points <- reactive({
    req(session_capability_cached("*"))
    node_history_trigger()
    invalidateLater(60000, session)
    pts <- tryCatch(cops_snapshot_list(limit = 120L, restorable_only = TRUE),
                    error = function(e) data.frame())
    if (!nrow(pts)) return(pts)
    pts <- pts[!grepl("^pre_restore", pts$reason), , drop = FALSE]
    if (nrow(pts) > 36L) pts <- pts[seq_len(36L), ]
    pts
  })

  output$node_history_summary <- renderUI({
    req(session_data_allowed("sensors:view"))
    history <- node_history_data()
    stats <- if (session_capability_cached("*")) {
      tryCatch(cops_snapshot_storage_stats(), error = function(e) data.frame())
    } else data.frame()
    latest <- if (nrow(history)) history[nrow(history), , drop = FALSE] else NULL
    stat <- function(label, value, note = "") div(class = "cops-node-history-stat",
      div(class = "cops-node-history-stat-label", label),
      div(class = "cops-node-history-stat-value", value),
      if (nzchar(note)) div(class = "cops-node-history-stat-note", note) else NULL)
    value <- function(column, suffix = "") {
      number <- if (!is.null(latest) && column %in% names(latest)) suppressWarnings(as.numeric(latest[[column]][1L])) else NA_real_
      if (!is.finite(number)) "—" else paste0(format(round(number, if (abs(number) < 10) 1 else 0), trim = TRUE), suffix)
    }
    div(class = "cops-node-history-summary",
      stat("Latest CPU", value("cpu_pct", "%"), "OS telemetry"),
      stat("Latest memory", value("memory_pct", "%"), "OS telemetry"),
      stat("Latest power", value("power_w", " W"), "BMC telemetry"),
      stat("Window points", format(nrow(history), big.mark = ","),
           if (nrow(history)) paste("updated", cops_history_time_ago(tail(history$observed_epoch, 1L))) else "history is building"),
      stat("Restore points", if (nrow(stats)) format(stats$restore_points[1L], big.mark = ",") else "—",
           if (nrow(stats)) cops_history_format_bytes(stats$payload_bytes[1L]) else "database unavailable"))
  })

  output$node_history_chart <- renderUI({
    req(session_data_allowed("sensors:view"))
    cops_history_dashboard_ui(node_history_data())
  })

  observeEvent(input$node_history_refresh, {
    if (!session_data_allowed("sensors:view")) return()
    node_history_trigger(isolate(node_history_trigger()) + 1L)
  }, ignoreInit = TRUE)

  # Clicking a live-history card opens a zoomed callout overlay for that
  # metric. It is an in-drawer overlay (not showModal) so closing it returns
  # the user to the Live history tab instead of dropping the whole drawer.
  observeEvent(input$node_history_zoom, {
    if (!session_data_allowed("sensors:view")) return()
    metric <- as.character(input$node_history_zoom)[1L]
    if (is.null(metric) || !nzchar(metric)) return()
    node_history_zoom_data(node_history_data())
    node_history_zoom_metric(metric)
  }, ignoreInit = TRUE)

  observeEvent(input$node_history_zoom_close, {
    node_history_zoom_metric(NULL)
    node_history_zoom_data(NULL)
  }, ignoreInit = TRUE)

  output$node_history_zoom_ui <- renderUI({
    metric <- node_history_zoom_metric()
    if (is.null(metric) || !nzchar(metric)) return(NULL)
    cops_history_zoom_ui(node_history_zoom_data(), metric)
  })

  # Restore points grouped by calendar day for the date + time picker.
  tm_tz <- "America/New_York"
  tm_restore_days <- function() {
    points <- node_restore_points()
    if (is.null(points) || !nrow(points)) return(NULL)
    eps <- suppressWarnings(as.numeric(points$captured_epoch))
    if (!any(is.finite(eps))) {
      eps <- suppressWarnings(as.numeric(vapply(points$captured_at, function(x)
        cops_snapshot_epoch(x, fallback = as.POSIXct(NA, tz = "UTC")), numeric(1))))
    }
    days <- as.Date(as.POSIXct(eps, origin = "1970-01-01", tz = "UTC"), tz = tm_tz)
    keep <- is.finite(eps) & !is.na(days)
    if (!any(keep)) return(NULL)
    list(points = points[keep, , drop = FALSE], days = days[keep], eps = eps[keep])
  }

  # Time-only labels for one calendar day — newest first, no node-count suffix.
  tm_restore_time_choices <- function(pp, day) {
    idx <- which(pp$days == day)
    if (!length(idx)) return(list())
    ord <- idx[order(pp$eps[idx], decreasing = TRUE)]
    labels <- vapply(ord, function(i) {
      format(as.POSIXct(pp$eps[i], origin = "1970-01-01", tz = "UTC"),
             "%I:%M %p", tz = tm_tz)
    }, character(1))
    setNames(as.list(pp$points$snapshot_id[ord]), labels)
  }

  output$time_machine_dropdown <- renderUI({
    # Inside the Snapshots menu an empty render looks like a broken panel —
    # explain capability/empty states instead of rendering nothing.
    if (!session_capability_cached("*")) {
      return(div(class = "cops-menu-note",
                 "Restore points require administrator."))
    }
    time_machine_trigger()
    pp <- tm_restore_days()
    if (is.null(pp)) {
      return(div(class = "cops-menu-note",
                 "No restore points captured yet."))
    }
    days <- sort(unique(pp$days), decreasing = TRUE)
    active <- cops_snapshot_time_machine_state()
    sel_day <- days[1L]
    if (!is.null(active) && active$snapshot_id %in% pp$points$snapshot_id) {
      sel_day <- pp$days[match(active$snapshot_id, pp$points$snapshot_id)]
    }
    day_idx <- which(pp$days == sel_day)
    day_idx <- day_idx[order(pp$eps[day_idx], decreasing = TRUE)]
    selected <- if (!is.null(active) && active$snapshot_id %in% pp$points$snapshot_id[day_idx]) {
      active$snapshot_id
    } else pp$points$snapshot_id[day_idx[1L]]
    cap_proc <- node_snapshot_capture_proc()
    cap_running <- !is.null(cap_proc) &&
      isTRUE(tryCatch(cap_proc$is_alive(), error = function(e) FALSE))
    capture_btn <- cops_action_button("node_snapshot_capture", "CAPTURE", icon = icon("camera"),
                 class = "btn btn-sm btn-default")
    if (cap_running) capture_btn <- tagAppendAttributes(capture_btn, disabled = "disabled")
    div(class = "cops-appbar-time-machine",
        dateInput("tm_restore_date", label = NULL, value = sel_day,
                  min = min(days), max = max(days),
                  format = "M d, yyyy", width = "150px"),
        selectInput("node_restore_snapshot", label = NULL,
                    choices = tm_restore_time_choices(pp, sel_day),
                    selected = selected, width = "210px", selectize = FALSE),
        capture_btn,
        cops_action_button("node_restore_request", "RESTORE", icon = icon("clock-rotate-left"),
                     class = "btn btn-sm btn-warning"))
  })

  # Refill the time dropdown when the calendar day changes.
  observeEvent(input$tm_restore_date, {
    if (!session_capability_cached("*")) return()
    pp <- tm_restore_days()
    if (is.null(pp)) return()
    day <- suppressWarnings(as.Date(input$tm_restore_date))
    if (is.na(day)) return()
    choices <- tm_restore_time_choices(pp, day)
    if (!length(choices)) {
      updateSelectInput(session, "node_restore_snapshot",
                        choices = list("No restore points" = ""))
      return()
    }
    active <- cops_snapshot_time_machine_state()
    sel <- if (!is.null(active) && active$snapshot_id %in% unlist(choices)) {
      active$snapshot_id
    } else choices[[1L]]
    updateSelectInput(session, "node_restore_snapshot",
                      choices = choices, selected = sel)
  }, ignoreInit = TRUE)

  observeEvent(input$node_snapshot_capture, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    if (cops_tm_blocked()) return()
    pending_action(list(type = "snapshot_capture",
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_snapshot_capture <- function(source = "") {
    running <- node_snapshot_capture_proc()
    if (!is.null(running) && isTRUE(tryCatch(running$is_alive(), error = function(e) FALSE))) {
      showNotification("A restore-point capture is already running", type = "warning", duration = 4)
      return()
    }
    proc <- tryCatch(processx::process$new(
      file.path(cops_site()$app_dir, "bin", "cops-snapshot-record"),
      c("manual_restore_point", "force"), wd = cops_site()$app_dir,
      stdout = "|", stderr = "2>&1", supervise = TRUE), error = function(e) NULL)
    if (is.null(proc)) {
      showNotification("Could not start restore-point capture", type = "error", duration = 5)
      return()
    }
    proc$journal_id <- cops_job_add("snapshot",
      cops_or_dash(current_node(), "all"), "CAPTURE RESTORE POINT",
      actor = cops_or_dash(session_user(), ""),
      idempotency_key = cops_job_idem_key("snapshot.capture", "all"),
      control_id = source)
    node_snapshot_capture_proc(proc)
    showNotification("Capturing a compressed restore point in the background", type = "message", duration = 4)
  }

  observe({
    proc <- node_snapshot_capture_proc()
    if (is.null(proc)) return()
    invalidateLater(500, session)
    if (isTRUE(tryCatch(proc$is_alive(), error = function(e) FALSE))) return()
    status <- tryCatch(proc$get_exit_status(), error = function(e) NA_integer_)
    detail <- tryCatch(paste(proc$read_all_output_lines(), collapse = " "), error = function(e) "")
    node_snapshot_capture_proc(NULL)
    if (!is.null(proc$journal_id))
      cops_job_update(proc$journal_id,
        status = if (identical(status, 0L)) "done" else "failed",
        progress = 1,
        message = if (identical(status, 0L)) "restore point captured"
                  else cops_truncate(detail, 180))
    if (identical(status, 0L)) {
      node_history_trigger(isolate(node_history_trigger()) + 1L)
      cops_audit_log("snapshot_restore_point_capture", target = current_node(), result = "success",
                     actor = cops_or_dash(session_user(), "user"), session_id = session_id)
      showNotification("Restore point captured", type = "message", duration = 4)
    } else {
      showNotification(paste("Restore-point capture failed", cops_truncate(detail, 180)), type = "error", duration = 7)
    }
  })

  observeEvent(input$node_restore_request, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    points <- node_restore_points()
    id <- input$node_restore_snapshot
    if (!nrow(points) || is.null(id) || !id %in% points$snapshot_id) {
      showNotification("Select an available restore point", type = "warning", duration = 4)
      return()
    }
    point <- points[match(id, points$snapshot_id), , drop = FALSE]
    nonce <- cops_confirm_new_nonce()
    node_restore_pending(list(id = id, nonce = nonce))
    cops_browser_confirm(session,
      title = "Activate COPS Time Machine",
      confirm_label = "ACTIVATE TIME MACHINE",
      severity = "warning",
      confirm_id = "node_restore_confirm",
      cancel_id = "node_restore_cancel",
      request_id = nonce,
      details = list(
        Captured = cops_format_timestamp_12h(point$captured_at[1L], fallback = point$captured_at[1L]),
        `Fleet nodes` = format(point$node_count[1L], big.mark = ","),
        `Restore ID` = point$snapshot_id[1L]),
      body = tagList(
        div(class = "cops-banner cops-banner-warn",
          strong("This changes the COPS display source for every signed-in operator. "),
          "It does not modify nodes, Slurm, BMC power, firmware, jobs, or the live collector output."),
        p("COPS automatically captures the current live observation as a rollback point before activation. A persistent banner remains visible until an administrator returns to live.")))
  }, ignoreInit = TRUE)

  observeEvent(input$node_restore_cancel, {
    node_restore_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$node_restore_confirm, {
    staged <- node_restore_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$node_restore_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) {
      node_restore_pending(NULL)
      cops_confirm_dismiss(session)
      return()
    }
    id <- staged$id
    if (!nzchar(id)) return()
    node_restore_pending(NULL)
    cops_confirm_dismiss(session)
    rjob2 <- cops_job_add("snapshot", id, "RESTORE",
      actor = cops_or_dash(session_user(), "user"),
      idempotency_key = cops_job_idem_key("snapshot.restore", id),
      control_id = cops_or_dash(input$node_restore_confirm$source, ""))
    result <- tryCatch(cops_snapshot_restore(id, actor = cops_or_dash(session_user(), "user")),
                       error = function(e) e)
    cops_job_update(rjob2,
      status = if (inherits(result, "error")) "failed" else "done",
      progress = 1,
      message = if (inherits(result, "error")) conditionMessage(result)
                else "snapshot restored")
    if (inherits(result, "error")) {
      showNotification(conditionMessage(result), type = "error", duration = 8)
      return()
    }
    historical <- cops_cache_read()
    info <- cops_cache_info()
    if (!is.null(historical) && !is.null(info)) {
      raw_snapshot(historical)
      cache_mtime(info$mtime)
      cache_size(info$size)
      snapshot_hash(digest::digest(historical, algo = "xxhash64"))
    }
    time_machine_trigger(isolate(time_machine_trigger()) + 1L)
    cops_audit_log("snapshot_time_machine_activate", target = result$snapshot_id,
      result = "success", reason = paste("backup", result$backup_snapshot_id),
      actor = cops_or_dash(session_user(), "user"), session_id = session_id)
    showNotification(sprintf("Time Machine active: showing %s (%d nodes)",
                             cops_format_timestamp_12h(result$captured_at, fallback = result$captured_at), result$node_count),
                     type = "warning", duration = 8)
  }, ignoreInit = TRUE)

  output$cops_topology_main <- renderUI({
    req(session_data_allowed("sensors:view"))
    nd <- node_data()
    if (is.null(nd)) return(NULL)
    cops_server_svg(cops_build_layout(nd, topo_telemetry()))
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

  cops_telemetry_stop <- function() {
    proc <- tryCatch(isolate(topo_proc()), error = function(e) NULL)
    if (!is.null(proc)) {
      tryCatch({
        proc$kill()
        proc$wait(0.5)
      }, error = function(e) NULL)
    }
    topo_proc(NULL)
    invisible(NULL)
  }

  # Kill leftover telemetry children when the session ends.
  session$onSessionEnded(function() {
    cops_telemetry_stop()
  })

  # Reclaim orphaned async-job scratch files older than any job's max
  # timeout (600s): a session that died mid-job never saw the terminal
  # transition that normally unlinks them.
  tryCatch({
    stale <- Sys.glob(file.path(
      tempdir(), c("cops-issues-*", "cops-fetch-*")))
    if (length(stale)) {
      age <- as.numeric(difftime(Sys.time(), file.mtime(stale),
                                 units = "secs"))
      unlink(stale[age > 3600])
    }
  }, error = function(e) NULL)

  # --- topology component click -> zoomed detail callout ---------------------

  observeEvent(input$cops_topo_click, {
    click <- input$cops_topo_click
    if (is.null(click) || is.null(click$id)) return()
    nd <- node_data()
    if (is.null(nd)) return()
    id <- suppressWarnings(as.integer(click$id))
    if (is.na(id) || id < 1L) return()
    layout <- cops_build_layout(nd)
    if (is.null(layout$components) || id > length(layout$components)) return()
    comp <- layout$components[[id]]
    if (is.null(comp)) return()
    node_active_tab("Topology")
    shiny::updateTabsetPanel(session, "node_tabs", selected = "Topology")
    topo_selected(comp)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  # A node selected from the network flow opens directly on the matching NIC
  # component detail. Other node entry points retain the normal clean topology.
  observeEvent(node_data(), {
    if (!session_data_allowed("sensors:view")) {
      topo_selected(NULL)
      return()
    }
    target <- isolate(network_flow_node_target())
    nd <- node_data()
    if (is.null(target) || is.null(nd)) {
      topo_selected(NULL)
      return()
    }
    interface_name <- cops_or_dash(target$interface, "")
    layout <- cops_build_layout(nd, topo_telemetry())
    topo_selected(cops_topology_nic_component(layout, interface_name))
    node_active_tab("Topology")
    session$onFlushed(function() {
      shiny::updateTabsetPanel(session, "node_tabs", selected = "Topology")
    }, once = TRUE)
    network_flow_node_target(NULL)
  }, ignoreNULL = TRUE)

  observeEvent(input$cops_topo_callout_close, {
    topo_selected(NULL)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  # --- live telemetry for the open node --------------------------------------
  # Telemetry is offloaded to a background Rscript child via processx that
  # fetches the node's agent /telemetry endpoint — the blocking HTTP call
  # runs in the child so a hung/unreachable agent cannot freeze the Shiny
  # event loop.  No SSH transport.

  telem_timer <- reactiveTimer(1000, session)

  cops_telemetry_start <- function(target, user = "root") {
    if (is.null(target) || !nzchar(target)) return(NULL)
    app_dir <- cops_site()$app_dir
    # Keep the expression fixed and pass the application path as argv.  This
    # works for paths containing quotes/backslashes and avoids turning a
    # deployment-controlled path into executable R source.
    expr <- paste0(
      'args <- commandArgs(TRUE); setwd(args[1]); ',
      'source("R/site.R"); source("R/utils.R"); source("R/api_client.R"); ',
      'source("R/identity/identity_registry.R"); source("R/agent_store.R"); ',
      'source("R/ssh.R"); source("R/collect.R"); source("R/telemetry.R"); ',
      'raw <- cops_telemetry_fetch_cpu(args[2], user = if (length(args) > 2) args[3] else "root", timeout = 15); ',
      'if (is.null(raw)) raw <- ""; cat(raw, "\\n", sep = "")'
    )
    proc <- tryCatch(
      processx::process$new("Rscript", c("--vanilla", "-e", expr, app_dir, target, user),
                            wd = app_dir, supervise = TRUE,
                            stdout = "|", stderr = "|"),
      error = function(e) NULL
    )
    if (!is.null(proc)) {
      cops_later(function() {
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
    cops_telemetry_stop()
    topo_telemetry(NULL)
    if (is.null(nd)) return()
    if (!cops_capability_allowed(authenticated, session_user, "sensors:view",
                                 session_token)) return()
    target <- cops_telemetry_target(nd)
    if (is.null(target) || !nzchar(target)) return()
    proc <- cops_telemetry_start(target, "root")
    if (!is.null(proc)) topo_proc(proc)
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  observe({
    telem_timer()
    if (!session_capability_cached("sensors:view")) {
      cops_telemetry_stop()
      topo_telemetry(NULL)
      return()
    }
    nd <- node_data()
    if (is.null(nd)) return()
    target <- cops_telemetry_target(nd)
    if (is.null(target) || !nzchar(target)) return()
    proc <- tryCatch(topo_proc(), error = function(e) NULL)
    if (is.null(proc)) {
      # Starting a new remote telemetry process is an operation boundary, so
      # revalidate against the backend even though the one-second display poll
      # itself uses the session capability cache.
      if (!cops_capability_allowed(authenticated, session_user, "sensors:view",
                                   session_token)) return()
      proc <- cops_telemetry_start(target, "root")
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
      telem <- cops_telemetry_parse(out, nd, current)
      topo_telemetry(telem)
    }
    # Start the next sample immediately.
    proc <- cops_telemetry_start(target, "root")
    if (!is.null(proc)) topo_proc(proc)
  })

  output$cops_topo_callout <- renderUI({
    req(session_data_allowed("sensors:view"))
    comp <- topo_selected()
    if (is.null(comp)) return(NULL)
    title <- if (nzchar(cops_or_empty(comp$label))) comp$label else toupper(comp$type)
    nd <- node_data()
    telem <- topo_telemetry()
    if (is.null(telem)) telem <- list()
    if (is.null(nd)) return(NULL)
    shiny::div(class = "cops-topology-callout",
      shiny::div(class = "cops-topology-callout-header",
        shiny::strong(title),
        shiny::actionButton("cops_topo_callout_close", "Back to topology",
                            icon = shiny::icon("arrow-left"), class = "btn btn-sm btn-primary")
      ),
      shiny::fluidRow(
        shiny::column(5, shiny::div(class = "cops-topology-zoom", cops_component_svg(comp))),
        shiny::column(7, shiny::div(class = "cops-topology-detail",
                                    cops_component_detail(comp, nd, telem, telem)))
      )
    )
  })

  output$sel_content <- renderUI({
    req(session_data_allowed("sensors:view"))
    if (isTRUE(sel_loading())) {
      return(div(class = "cops-loading", "Collecting SEL data\u2026"))
    }
    if (is.null(current_node())) return(NULL)
    res <- sel_data()
    nd <- node_data()
    # Canonical per-node SEL surface: the unified service reports which
    # source served the data (FreeIPMI OOB primary, legacy agent fallback);
    # the table never changes with the transport.  A NULL result renders
    # the not-loaded state with the refresh control — the surface always
    # exposes its actions.
    tagList(
      cops_sel_source_badge(res),
      cops_render_sel(res, current_node(),
                      busy = isTRUE(if (is.list(nd$cops_busy)) nd$cops_busy$sel else FALSE)))
  })

  observeEvent(input$node_click, {
    if (!session_data_allowed("nodes:view")) return()
    node_name <- cops_validate_node(input$node_click)
    if (is.null(node_name)) {
      showModal(modalDialog(title = "Invalid node", easyClose = TRUE,
        div(class = "cops-banner cops-banner-bad", "Rejected invalid node name.")))
      return()
    }
    flow_target <- input$cops_network_flow_node_target
    if (!is.null(flow_target) &&
        identical(tolower(cops_or_dash(flow_target$hostname, "")), tolower(node_name))) {
      network_flow_node_target(flow_target)
      node_active_tab("Topology")
    }
    sel_data(NULL)
    sel_loading(FALSE)
    showModal(modalDialog(
      title = NULL, size = "l", easyClose = TRUE, footer = modalButton("Close"),
      cops_ds_empty(sprintf("Loading %s\u2026", node_name))
    ))
    # Use view_data() so the local rack layout is merged in.
    data <- view_data()
    # PHYSICAL DEVICE CLASS decides the drawer/provider — a PDU or switch
    # keeps its infrastructure drawer even when a stale node-snapshot row
    # with the same name exists in data$nodes.  Node resolution runs only
    # after infrastructure classification fails.
    infra_asset <- if (exists("cops_infra_resolve_asset", mode = "function"))
      tryCatch(cops_infra_resolve_asset(node_name), error = function(e) NULL)
      else NULL
    if (!is.null(infra_asset)) {
      snap <- tryCatch(cops_snmp_read_snapshot(
        cops_or_dash(infra_asset$asset_id, "")), error = function(e) NULL)
      pdu_drawer_asset(infra_asset)
      showModal(modalDialog(
        title = NULL, size = "xl", easyClose = TRUE,
        footer = modalButton("Close"),
        cops_pdu_drawer(infra_asset, snap)))
      return()
    }
    pdu_drawer_asset(NULL)   # server/unknown path — no REFRESH target
    # Rack clicks carry the rack-CSV (legacy) name; snapshot keys are Slurm
    # names.  Resolve before deciding the node is missing.
    resolved_name <- if (is.null(data)) NULL else cops_resolve_node(node_name, data$nodes)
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
          div(class = "cops-drawer-head",
            div(class = "cops-drawer-title", node_name),
            div(class = "cops-drawer-sub",
              sprintf("%s / U%d (%dU)", slot$rack, slot$ru, slot$height)),
            div(class = "cops-drawer-pills",
              cops_pill("NOT IN SNAPSHOT", "bad"),
              actionButton("edit_ru", "Edit layout", icon = icon("edit"),
                           class = "btn btn-xs btn-default"),
              cops_action_button("retire_node", "Retire asset", icon = icon("archive"),
                           class = "btn btn-xs btn-danger")
            )
          ),
          div(class = "cops-section",
            div(class = "cops-section-title", "Location & Identity"),
            cops_kv("Node", node_name),
            cops_kv("Rack / RU", sprintf("%s / U%d", slot$rack, slot$ru)),
            cops_kv("Height", sprintf("%dU", slot$height)),
            cops_kv("Profile", toupper(cops_or_dash(slot$node_class, slot$kind))),
            cops_kv("Cluster", cops_or_dash(slot$cluster, "unassigned")),
            cops_kv("Status", "Node not found in current snapshot. It may be powered off, undiscovered, or decommissioned.")
          )
        ))
      } else {
        # Not in snapshot or rack layout — if a Target Agent asset claims
        # this name, open its agent drawer instead of erroring.
        agent_detail <- if (exists("cops_agent_for_node", mode = "function"))
          tryCatch(cops_agent_for_node(node_name), error = function(e) NULL)
          else NULL
        if (!is.null(agent_detail)) {
          showModal(modalDialog(
            title = node_name, size = "l", easyClose = TRUE,
            footer = modalButton("Close"),
            cops_agent_detail_ui(agent_detail, show_actions = FALSE)))
          return()
        }
        current_node(node_name)
        node_data(NULL)
        showModal(modalDialog(title = node_name, size = "l", easyClose = TRUE,
          footer = modalButton("Close"),
          div(class = "cops-banner cops-banner-bad",
            strong("Could not load node: "),
            "Node not available in current snapshot and not in rack layout.")))
      }
      return()
    }
    nd <- cops_node_detail_enrich(data$nodes[[resolved_name]], resolved_name)
    # Set current_node and node_data in a single batch — use isolate to
    # prevent intermediate re-renders.  The drawer renders once from this
    # snapshot and stays stable until the user closes/reopens it.
    isolate({
      current_node(resolved_name)
      node_data(nd)
      node_data_hash(digest::digest(nd, algo = "xxhash64"))
      sel_data(cops_sel_from_node(nd))
    })
    # Defer the modal until after this flush: node_drawer_live re-renders
    # with the new node's data first, so the modal's fresh uiOutput bind
    # receives THIS node's render — never the previous drawer's stale
    # cached value (which used to land first and get swapped mid-click).
    session$onFlushed(function() {
      showModal(modalDialog(
        title = NULL, size = "xl", easyClose = TRUE, footer = modalButton("Close"),
        div(`data-cops-drawer-node` = resolved_name,
            uiOutput("node_drawer_live"),
            uiOutput("node_history_zoom_ui"))
      ))
    }, once = TRUE)
  })

  # --- SEL on-demand loading -----------------------------------------------

  # Load SEL when the Refresh button is clicked (not on tab open to avoid
  # duplicate requests when reopening the modal)
  cops_sel_start <- function(node) {
    if (isTRUE(sel_loading())) return(NULL)  # prevent duplicate refresh jobs
    if (is.null(node)) return(NULL)
    sel_loading(TRUE)
    sel_data(NULL)
    # 140s: worst case is OOB leg (60s) + agent leg (70s curl) — the UI
    # must outlast both transports or it reports a false timeout while
    # the fallback is still running.
    job <- cops_sel_async_start(node, timeout = 140,
                                actor = cops_or_dash(session_user(), ""))
    if (is.null(job)) {
      sel_loading(FALSE)
      sel_data(cops_error("invalid_request", "Invalid node name"))
      return(NULL)
    }
    cops_set_busy(node, "sel", TRUE)
    sel_job(job)
    invisible(job)
  }

  # Poll the background SEL job every second and update the UI when it finishes.
  observe({
    invalidateLater(1000, session)
    job <- sel_job()
    if (is.null(job)) return()
    check <- cops_sel_async_check(job)
    if (isTRUE(check$running)) return()
    sel_job(NULL)
    sel_loading(FALSE)
    cops_set_busy(job$node, "sel", FALSE)
    parsed <- cops_sel_async_parse(check)
    # Terminal journal transition releases the requesting control through
    # the action-state contract — never a client timer.
    if (!is.null(job$journal_id))
      cops_job_update(job$journal_id,
        status = if (isTRUE(check$timeout)) "timeout" else
          if (isTRUE(parsed$ok)) "done" else "failed",
        progress = 1,
        message = cops_or_dash(parsed$error$message, "sel refresh finished"))
    sel_data(parsed)
    unlink(c(job$out, job$err, job$pidfile))
  })

  # Poll the background SEL clear job
  observe({
    invalidateLater(1000, session)
    job <- sel_clear_job()
    if (is.null(job)) return()
    check <- cops_sel_async_check(job)
    if (isTRUE(check$running)) return()
    sel_clear_job(NULL)
    sel_loading(FALSE)
    cops_set_busy(job$node, "sel", FALSE)
    parsed <- cops_sel_async_parse(check)
    if (!is.null(job$journal_id))
      cops_job_update(job$journal_id,
        status = if (isTRUE(parsed$ok) &&
                     isTRUE(parsed$data$clear_verified)) "done" else "failed",
        progress = 1,
        message = cops_or_dash(parsed$error$message, "sel clear finished"))
    sel_data(parsed)
    verified <- isTRUE(parsed$ok) && isTRUE(parsed$data$clear_verified)
    cops_audit_log("sel_clear", target = cops_or_dash(job$node, ""),
                  result = if (verified) "success" else "failed",
                  reason = if (verified) "SEL clear verified by live BMC re-read"
                           else cops_or_dash(parsed$error$message, "SEL clear verification failed"),
                  actor = cops_or_dash(session_user(), "user"), session_id = session_id)
    unlink(c(job$out, job$err, job$pidfile))
  })

  # --- per-node refresh ------------------------------------------------------

  observeEvent(input$node_refresh, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "collection:run", session,
                               session_token)) return()
    node <- current_node()
    if (is.null(node) || !is.null(node_refresh_job())) return()
    job <- cops_refresh_node_async_start(node, timeout = 360,
                                         actor = cops_or_dash(session_user(), ""))
    if (is.null(job)) {
      showNotification("Could not start node refresh", type = "error", duration = 5)
      return()
    }
    job$journal_id <- cops_job_add("collection", node, "REFRESH NODE",
      actor = cops_or_dash(session_user(), ""),
      idempotency_key = cops_job_idem_key("node.refresh", node),
      control_id = "node_refresh")
    node_refresh_job(job)
    cops_set_busy(node, "refresh", TRUE)
    showNotification(sprintf("Refresh started for %s", node), type = "message", duration = 3)
  })

  observe({
    invalidateLater(1000, session)
    job <- node_refresh_job()
    if (is.null(job)) return()
    check <- cops_refresh_node_async_check(job)
    if (isTRUE(check$running)) return()
    node_refresh_job(NULL)
    cops_set_busy(job$node, "refresh", FALSE)
    if (!is.null(job$journal_id))
      cops_job_update(job$journal_id,
        status = if (isTRUE(check$done)) "done" else
          if (isTRUE(check$timeout)) "timeout" else "failed",
        progress = 1,
        message = if (isTRUE(check$done)) "node refreshed"
          else "refresh did not complete")
    if (isTRUE(check$timeout)) {
      showNotification(sprintf("Refresh timed out for %s", job$node), type = "error", duration = 5)
    } else if (isTRUE(check$done)) {
      data <- view_data()
      nd <- if (!is.null(data) && !is.null(data$nodes[[job$node]])) data$nodes[[job$node]] else NULL
      if (!is.null(nd)) node_data(cops_node_detail_enrich(nd, job$node))
      showNotification(sprintf("%s refreshed", job$node), type = "message", duration = 3)
    }
    unlink(c(job$out, job$err, job$pidfile))
  })

  # --- Infrastructure drawer refresh (PDU/switch/UPS over SNMP) ----------
  # The REFRESH <CLASS> button polls exactly the asset open in the drawer
  # through the API command surface — never a direct shell from the
  # observer, never the node/agent path.
  observeEvent(input$pdu_refresh, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "collection:run", session,
                               session_token)) return()
    asset <- pdu_drawer_asset()
    if (is.null(asset) || !is.null(pdu_refresh_job())) return()
    asset_id <- cops_or_dash(asset$asset_id, "")
    if (!nzchar(asset_id)) return()
    job <- cops_infra_poll_async_start(asset_id, timeout = 180,
                                       actor = cops_or_dash(session_user(), ""))
    if (is.null(job)) {
      showNotification("Could not start SNMP poll", type = "error", duration = 5)
      return()
    }
    job$journal_id <- cops_job_add("collection", asset_id,
      sprintf("REFRESH %s", toupper(cops_or_dash(asset$device_class, "device"))),
      actor = cops_or_dash(session_user(), ""),
      idempotency_key = cops_job_idem_key("snmp.poll", asset_id),
      control_id = "pdu_refresh")
    pdu_refresh_job(job)
    cops_set_busy(asset_id, "snmp", TRUE)
    showNotification(sprintf("SNMP poll started for %s", asset_id),
                     type = "message", duration = 3)
  })

  observe({
    invalidateLater(1000, session)
    job <- pdu_refresh_job()
    if (is.null(job)) return()
    check <- cops_sel_async_check(job)
    if (isTRUE(check$running)) return()
    pdu_refresh_job(NULL)
    cops_set_busy(job$node, "snmp", FALSE)
    parsed <- if (isTRUE(check$done)) cops_sel_async_parse(check) else NULL
    ok <- isTRUE(check$done) &&
      (is.null(parsed) || isTRUE(parsed$ok %||% parsed$data$ok %||% TRUE))
    if (!is.null(job$journal_id))
      cops_job_update(job$journal_id,
        status = if (ok) "done" else
          if (isTRUE(check$timeout)) "timeout" else "failed",
        progress = 1,
        message = if (ok) "SNMP poll complete"
          else "SNMP poll did not complete")
    if (isTRUE(check$timeout)) {
      showNotification(sprintf("SNMP poll timed out for %s", job$node),
                       type = "error", duration = 5)
    } else if (ok) {
      showNotification(sprintf("%s polled — reopen the drawer for fresh data",
                               job$node), type = "message", duration = 4)
    }
    unlink(c(job$out, job$err, job$pidfile))
  })

  observeEvent(input$sel_refresh_btn, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "collection:run", session,
                               session_token)) return()
    node <- current_node()
    job <- cops_sel_start(node)
    if (is.null(job)) return()
    # Journal the REAL async job: the requesting control stays busy until
    # the poll observer reports the terminal transition above.
    job$journal_id <- cops_job_add("sel", node, "SEL REFRESH",
      actor = cops_or_dash(session_user(), ""),
      idempotency_key = cops_job_idem_key("sel.refresh", node),
      control_id = "sel_refresh_btn")
    sel_job(job)
  }, ignoreInit = TRUE)

  # SEL CSV export
  output$sel_export_btn <- downloadHandler(
    filename = function() {
      node <- current_node()
      sprintf("sel_%s_%s.csv", if (is.null(node)) "node" else node,
              format(Sys.time(), "%Y%m%d_%H%M%S"))
    },
    content = function(file) {
      if (!session_capability_allowed("sensors:view")) stop("Not authorized")
      node <- current_node()
      if (is.null(node)) return()
      result <- cops_api_sel_export(node)
      if (isTRUE(result$ok) && !is.null(result$data$csv)) {
        writeLines(result$data$csv, file)
      } else {
        writeLines("SEL export failed", file)
      }
    },
    contentType = "text/csv"
  )

  # SEL clear — destructive, confirmation-gated.  The capability is the
  # sel.clear permission's capability bridge (bmc:power), the same grant the
  # API boundary enforces on the sel-clear command; a bare "*" was wrong.
  # Execution runs through the unified SEL service (OOB-primary, agent
  # fallback only when the agent provably never executed).
  observeEvent(input$sel_clear_btn, {
    node <- current_node()
    if (is.null(node)) return()
    if (!cops_guard_capability(authenticated, session_user, "bmc:power", session,
                               session_token)) return()
    pending_action(list(type = "sel_clear", node = node,
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  # --- job detail ----------------------------------------------------------

  selected_job_id <- reactiveVal(NULL)
  selected_job_cluster <- reactiveVal(NULL)

  observeEvent(input$job_click, {
    jobid <- cops_validate_jobid(input$job_click)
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
        div(class = "cops-banner cops-banner-bad",
            "Job is not present in the latest active-job snapshot.")))
      return()
    }
    job <- placements[[1]]$job
    job$nodelist <- paste(vapply(placements, function(x) x$node, ""), collapse = ",")
    job$num_nodes <- length(placements)
    job$num_cpus <- job$cpus
    job_cluster <- cops_or_dash(data$nodes[[placements[[1L]]$node]]$cluster, "")
    selected_job_id(jobid)
    selected_job_cluster(job_cluster)
    showModal(modalDialog(
      title = sprintf("Job %s", cops_or_dash(job$job_id)),
      size = "l", easyClose = TRUE, footer = modalButton("Close"),
      cops_section("Job",
        cops_kv("Name", cops_or_dash(job$name)),
        cops_kv("User", cops_or_dash(job$user)),
        cops_kv("Account", cops_or_dash(job$account)),
        cops_kv("Partition", cops_or_dash(job$partition)),
        cops_kv("State", cops_pill(cops_or_dash(job$state),
                                 cops_status_kind(job$state))),
        cops_kv("Runtime", cops_or_dash(job$runtime)),
        cops_kv("Time limit", cops_or_dash(job$time_limit)),
        cops_kv("Nodes", sprintf("%s (%s)", cops_or_dash(job$num_nodes),
                                cops_or_dash(job$nodelist))),
        cops_kv("CPUs", cops_or_dash(job$num_cpus)),
        cops_kv("Memory", cops_or_dash(job$memory)),
        cops_kv("GRES", cops_or_dash(job$gres)),
        cops_kv("TRES", cops_or_dash(job$tres)),
        if (nzchar(cops_or_dash(job$command, ""))) cops_kv("Command", job$command) else NULL,
        if (nzchar(cops_or_dash(job$work_dir, ""))) cops_kv("Working directory", job$work_dir) else NULL),
      if (!nzchar(cops_or_dash(job$command, "")) || !nzchar(cops_or_dash(job$work_dir, "")))
        div(class = "cops-note",
          "Command line and working directory are withheld. They are only shown to users with the ",
          code("jobs:details"), " capability.")
      else NULL,
      uiOutput("job_sbatch_details")
    ))
  })

  output$job_sbatch_details <- renderUI({
    req(selected_job_id())
    if (!isTRUE(session_capability_cached("jobs:details"))) {
      return(div(class = "cops-note",
        "Sbatch parameters and script require the ", code("jobs:details"), " capability."))
    }
    cluster <- selected_job_cluster()
    if (!nzchar(cluster)) {
      return(div(class = "cops-note", "Cluster not known; cannot fetch sbatch details."))
    }
    detail <- cops_exporter_slurm_job_detail(cluster, selected_job_id())
    if (!isTRUE(detail$ok)) {
      return(div(class = "cops-note", detail$output))
    }
    d <- if (is.list(detail$output)) detail$output else list()
    details <- if (is.list(d$details)) d$details else list()
    script <- cops_exporter_slurm_job_script(cluster, selected_job_id())
    # A failed script fetch must not wipe the parameters that succeeded —
    # show the error inside the script section only.
    script_err <- if (!isTRUE(script$ok))
      as.character(script$output %||% "script fetch failed")[1L] else ""
    tagList(
      if (length(details) > 0) cops_section("Sbatch parameters",
        cops_kv("Num nodes", cops_or_dash(details$NumNodes, "—")),
        cops_kv("Num CPUs", cops_or_dash(details$NumCPUs, "—")),
        cops_kv("Num tasks", cops_or_dash(details$NumTasks, "—")),
        cops_kv("CPUs per task", cops_or_dash(details$`CPUs/Task`, "—")),
        cops_kv("Requested TRES", cops_or_dash(details$ReqTRES, "—")),
        cops_kv("Allocated TRES", cops_or_dash(details$AllocTRES, "—")),
        cops_kv("Features", cops_or_dash(details$Features, "—")),
        cops_kv("QoS", cops_or_dash(details$QOS, "—")),
        cops_kv("Priority", cops_or_dash(details$Priority, "—")),
        cops_kv("Submit time", cops_or_dash(details$SubmitTime, "—")),
        cops_kv("Start time", cops_or_dash(details$StartTime, "—")),
        cops_kv("Time limit", cops_or_dash(details$TimeLimit, "—")),
        cops_kv("Over-subscribe", cops_or_dash(details$OverSubscribe, "—")),
        cops_kv("Mail user", cops_or_dash(details$MailUser, "—")),
        cops_kv("Mail type", cops_or_dash(details$MailType, "—"))
      ) else NULL,
      if (nzchar(cops_or_dash(script$output, ""))) cops_section("Sbatch script",
        tags$pre(class = "cops-pre", script$output)
      ) else if (nzchar(script_err)) cops_section("Sbatch script",
        div(class = "cops-note", script_err)
      ) else NULL
    )
  })

  # --- inventory table helpers ----------------------------------------------

  cops_natural_key <- function(x) {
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
    req(session_data_allowed("inventory:view"))
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    # Vector assembly instead of per-row data.frame()+rbind — ~100x cheaper
    # at fleet scale.
    ns <- data$nodes
    ncol_ <- function(f) vapply(ns, function(n) cops_or_dash(n[[f]]), character(1))
    node_names <- ncol_("node")
    bmc_ips <- vapply(seq_along(ns), function(i) {
      ip <- cops_inventory_bmc_ip(node_names[i], ns[[i]])
      if (nzchar(ip)) ip else "—"
    }, character(1))
    frame <- data.frame(
      Node        = node_names,
      Cluster     = vapply(ncol_("cluster"), cops_cluster_display, character(1)),
      Profile     = vapply(ns, function(n) {
        # Profile is a recorded fact (agent-reported runtime role, else the
        # operator-assigned racks.csv profile) — never inferred from the
        # hostname (RULE.md).
        p <- cops_or_dash(n$agent_profile %||% n$profile %||% n$type)
        if (!nzchar(p) || p == "—") "unassigned" else p
      }, character(1)),
      BMC         = vapply(ns, function(n) cops_inventory_status(n$bmc)$label, character(1)),
      `BMC IP`    = bmc_ips,
      Agent       = vapply(ns, function(n) cops_inventory_status(n$ssh)$label, character(1)),
      `Last Updated` = vapply(ns, function(n)
        if (!is.null(n$collected_at)) as.character(n$collected_at)[1L] else "—", character(1)),
      Slurm       = vapply(ns, function(n) cops_or_dash(n$slurm$state), character(1)),
      Health      = vapply(ns, function(n) cops_or_dash(n$health$state), character(1)),
      Rack        = vapply(ns, function(n) cops_or_dash(n$location$rack), character(1)),
      RU          = vapply(ns, function(n) cops_or_dash(n$location$rack_unit), character(1)),
      stringsAsFactors = FALSE, check.names = FALSE)
    selected <- selected_cluster()
    if (!identical(selected, "all") && length(selected) > 0 && nzchar(selected)) {
      keep <- vapply(frame$Cluster, function(x) cops_cluster_identity(x) == selected, logical(1))
      if (length(keep) > 0) frame <- frame[keep, , drop = FALSE]
    }
    frame[order(cops_natural_key(frame$Node)), , drop = FALSE]
  })

  output$inventory_summary <- renderUI({
    req(session_data_allowed("inventory:view"))
    data <- view_data()
    if (is.null(data)) return(cops_ds_empty("No inventory data. Apply inventory in the Config tab."))
    not_placed <- if (is.null(data$not_placed)) 0 else length(data$not_placed)
    # node_count arrives as a JSON number; coerce explicitly.
    total <- suppressWarnings(as.integer(data$meta$node_count))
    if (length(total) == 0 || is.na(total)) total <- length(data$nodes)
    frame <- inventory_frame()
    shown <- if (is.null(frame)) 0L else nrow(frame)
    tagList(
      div(class = "cops-legend",
        span(sprintf("%d nodes", total)),
        span(sprintf("%d racked", max(0, total - not_placed))),
        span(sprintf("%d shown", shown)),
        span(sprintf("%d not in rack layout", not_placed))),
      if (not_placed > 0)
        div(class = "cops-note",
          sprintf("%d node(s) exist in Slurm but are absent from the rack layout. ",
                  not_placed),
          "They are listed here rather than hidden.")
      else NULL)
  })

  output$inventory_table <- DT::renderDT({
    req(session_data_allowed("inventory:view"))
    config_reload()  # refresh when cluster colors are edited
    frame <- inventory_frame()
    if (is.null(frame)) return(DT::datatable(data.frame(Note = character(0))))
    # Link node names to the node drawer. The display copy is transformed here
    # so inventory_table_rows_selected still resolves raw names via
    # inventory_frame() (same row order).
    frame$Node <- cops_cluster_node_links(frame$Node)
    cfg <- cops_load_clusters()
    cluster_colors <- sapply(cfg$clusters, function(cl) {
      if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else cops_cluster_color(cl$name)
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
    dt <- DT::formatStyle(dt, "Agent",
      color = DT::styleEqual(c("\u2713 OK", "\u2717 Failed"), c("#10b981", "#ef4444")),
      fontWeight = "bold")
    dt <- DT::formatStyle(dt, "Cluster",
      color = DT::styleEqual(names(cluster_colors), cluster_colors),
      fontWeight = "bold")
    dt
  })

  retired_inventory_frame <- reactive({
    req(session_capability_cached("inventory:view"))
    records <- retired_records()
    if (!length(records)) return(NULL)
    rows <- lapply(records, function(record) {
      inventory_rows <- if (is.list(record$inventory_rows)) record$inventory_rows else list()
      inventory <- if (length(inventory_rows)) inventory_rows[[1L]] else list()
      snapshot <- if (is.list(record$snapshot)) record$snapshot else list()
      hardware <- if (is.list(snapshot$hardware)) snapshot$hardware else list()
      data.frame(
        RecordKey = cops_retired_text(record$asset_id),
        Asset = cops_retired_text(record$asset_name, "—"),
        Status = "RETIRED",
        `Retired At` = cops_retired_text(record$retirement$retired_at, "—"),
        `Retired By` = cops_retired_text(record$retirement$retired_by, "—"),
        Reason = cops_retired_text(record$retirement$reason, "—"),
        Rack = cops_retired_text(inventory$rack, "—"),
        RU = cops_retired_text(inventory$ru, "—"),
        Cluster = cops_cluster_display(cops_retired_text(inventory$cluster, cops_retired_text(snapshot$cluster, "—"))),
        Profile = cops_retired_text(inventory$profile,
              cops_retired_text(snapshot$profile, cops_retired_text(snapshot$type, "—"))),
        Model = cops_retired_text(hardware$model, cops_retired_text(hardware$product_name, "—")),
        Serial = cops_retired_text(hardware$serial, cops_retired_text(hardware$serial_number, "—")),
        `Final Snapshot` = cops_retired_text(snapshot$collected_at, "—"),
        stringsAsFactors = FALSE, check.names = FALSE
      )
    })
    frame <- do.call(rbind, rows)
    frame[order(frame$`Retired At`, decreasing = TRUE), , drop = FALSE]
  })

  output$retired_inventory_summary <- renderUI({
    req(session_capability_cached("inventory:view"))
    frame <- retired_inventory_frame()
    count <- if (is.null(frame)) 0L else nrow(frame)
    snapshots <- if (is.null(frame)) 0L else
      sum(nzchar(frame[["Final Snapshot"]]) & frame[["Final Snapshot"]] != "—")
    latest <- "No retirements"
    if (!is.null(frame) && nrow(frame) > 0L) {
      retired_at <- suppressWarnings(as.POSIXct(frame[["Retired At"]], tz = "UTC"))
      if (any(!is.na(retired_at))) {
        latest <- format(max(retired_at, na.rm = TRUE), "%b %d, %Y")
      }
    }
    tagList(
      div(class = "cops-asset-retired-summary",
        div(class = "cops-asset-mini-stat",
          span("Archived assets"), strong(format(count, big.mark = ",")),
          tags$small("Removed from active collection")),
        div(class = "cops-asset-mini-stat",
          span("Final snapshots"), strong(format(snapshots, big.mark = ",")),
          tags$small("Preserved evidence records")),
        div(class = "cops-asset-mini-stat",
          span("Latest retirement"), strong(latest),
          tags$small("Most recent lifecycle action"))
      ),
      div(class = "cops-asset-archive-note",
        icon("circle-info"),
        div(
          tags$strong("Protected evidence with editable catalog metadata"),
          tags$span(
            "Select an asset to open its final node drawer. Administrators can correct identity, location, hardware, and lifecycle fields; collected telemetry and operational controls remain preserved and inactive."
          )
        )
      )
    )
  })

  output$retired_inventory_table <- DT::renderDT({
    req(session_capability_cached("inventory:view"))
    frame <- retired_inventory_frame()
    if (is.null(frame)) {
      frame <- data.frame(
        RecordKey = character(0), Asset = character(0), Status = character(0),
        `Retired At` = character(0), `Retired By` = character(0), Reason = character(0),
        Rack = character(0), RU = character(0), Cluster = character(0), Type = character(0),
        Model = character(0), Serial = character(0), `Final Snapshot` = character(0),
        check.names = FALSE
      )
    }
    dt <- DT::datatable(frame, rownames = FALSE, selection = "single",
      options = list(
        pageLength = 20, lengthMenu = c(10, 20, 50, 100), scrollX = TRUE,
        order = list(list(3, "desc")), stateSave = TRUE, autoWidth = TRUE,
        columnDefs = list(
          list(targets = 0, visible = FALSE, searchable = FALSE),
          list(targets = "_all", className = "dt-head-left")
        ),
        language = list(
          search = "Find archived asset:",
          lengthMenu = "Show _MENU_ assets",
          info = "Showing _START_–_END_ of _TOTAL_ retired assets",
          infoEmpty = "No retired assets",
          emptyTable = "No assets have been retired."
        ),
        dom = '<"cops-dt-toolbar"lf>rt<"cops-dt-footer"ip>'
      ),
      class = "compact stripe hover")
    dt <- DT::formatStyle(dt, "Asset", fontWeight = "700")
    DT::formatStyle(dt, "Status", color = "var(--cops-warn)", fontWeight = "800")
  })

  retired_edit_id <- reactiveVal(NULL)
  retired_drawer_record <- reactiveVal(NULL)

  retired_selected_record <- reactive({
    frame <- retired_inventory_frame()
    selected <- input$retired_inventory_table_rows_selected
    if (is.null(frame) || is.null(selected) || length(selected) != 1L ||
        selected[1L] < 1L || selected[1L] > nrow(frame)) return(NULL)
    retired_records()[[frame$RecordKey[selected[1L]]]]
  })

  show_retired_editor <- function(record = NULL) {
    editing <- is.list(record)
    row <- if (editing && is.list(record$inventory_rows) &&
               length(record$inventory_rows)) record$inventory_rows[[1L]] else list()
    snapshot <- if (editing && is.list(record$snapshot)) record$snapshot else list()
    hardware <- if (is.list(snapshot$hardware)) snapshot$hardware else list()
    bmc <- if (is.list(snapshot$bmc)) snapshot$bmc else list()
    retirement <- if (editing && is.list(record$retirement)) record$retirement else list()
    aliases <- if (editing) {
      paste(unique(as.character(unlist(record$aliases, use.names = FALSE))), collapse = "\n")
    } else ""
    retired_at <- cops_retired_text(retirement$retired_at,
                                    format(Sys.Date(), "%Y-%m-%d"))
    if (nchar(retired_at) >= 10L) retired_at <- substr(retired_at, 1L, 10L)

    showModal(modalDialog(
      title = if (editing) paste("Edit retired asset —", record$asset_name) else
        "Add legacy retired asset",
      size = "xl", easyClose = FALSE,
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("retired_form_save",
                     if (editing) "Save retired record" else "Add to retired archive",
                     icon = icon("save"), class = "btn btn-primary")
      ),
      div(class = "cops-retired-editor",
        div(class = "cops-retired-editor-note",
          icon("archive"),
          div(
            strong(if (editing) "Edit preserved asset metadata" else "Record equipment that predates COPS"),
            span("This creates or updates archive metadata only. It does not run collection, scheduler, or power actions.")
          )
        ),
        div(class = "cops-retired-editor-grid",
          div(class = "cops-retired-editor-section",
            div(class = "cops-retired-editor-title", icon("server"), "Identity & aliases"),
            textInput("retired_form_asset_name", "Asset name",
                      value = if (editing) cops_retired_text(record$asset_name) else "",
                      placeholder = "e.g. legacy-gpu01"),
            textAreaInput("retired_form_aliases", "Known aliases", value = aliases,
                          rows = 4, resize = "vertical",
                          placeholder = "One hostname or alias per line"),
            div(class = "cops-retired-form-row",
              textInput("retired_form_profile", "Profile",
                        value = cops_retired_text(row$profile,
              cops_retired_text(snapshot$profile, cops_retired_text(snapshot$type, "UNKNOWN")))),
              textInput("retired_form_cluster", "Cluster / group",
                        value = cops_retired_text(row$cluster, cops_retired_text(snapshot$cluster)))
            )
          ),
          div(class = "cops-retired-editor-section",
            div(class = "cops-retired-editor-title", icon("map-marker-alt"), "Location & lifecycle"),
            div(class = "cops-retired-form-row is-three",
              textInput("retired_form_rack", "Rack", value = cops_retired_text(row$rack)),
              textInput("retired_form_ru", "Rack unit", value = cops_retired_text(row$ru)),
              textInput("retired_form_height", "Height (U)", value = cops_retired_text(row$height, "1"))
            ),
            div(class = "cops-retired-form-row",
              textInput("retired_form_date", "Retirement date", value = retired_at,
                        placeholder = "YYYY-MM-DD"),
              textInput("retired_form_by", "Retired by",
                        value = cops_retired_text(retirement$retired_by, session_user()))
            ),
            textAreaInput("retired_form_reason", "Retirement reason",
                          value = cops_retired_text(retirement$reason), rows = 3,
                          placeholder = "Lifecycle, replacement, disposition, or known context")
          ),
          div(class = "cops-retired-editor-section",
            div(class = "cops-retired-editor-title", icon("microchip"), "Hardware evidence"),
            textInput("retired_form_manufacturer", "Manufacturer",
                      value = cops_retired_text(hardware$manufacturer)),
            textInput("retired_form_model", "Model",
                      value = cops_retired_text(hardware$model, cops_retired_text(hardware$product_name))),
            textInput("retired_form_serial", "Serial number",
                      value = cops_retired_text(hardware$serial, cops_retired_text(hardware$serial_number)))
          ),
          div(class = "cops-retired-editor-section cops-retired-editor-network",
            div(class = "cops-retired-editor-title", icon("network-wired"), "Network & management identity"),
            div(class = "cops-retired-form-row is-three",
              textInput("retired_form_ssh_host", "SSH host", value = cops_retired_text(row$ssh_host))
            ),
            div(class = "cops-retired-form-row is-three",
              textInput("retired_form_bmc_ip", "BMC IP",
                        value = cops_retired_text(row$bmc_ip, cops_retired_text(bmc$address))),
              textInput("retired_form_bmc_user", "BMC user", value = cops_retired_text(row$bmc_user)),
              textInput("retired_form_bmc_check", "BMC method / check", value = cops_retired_text(row$bmc_check))
            )
          )
        )
      )
    ))
  }

  observeEvent(input$retired_add_legacy, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    retired_edit_id(NULL)
    show_retired_editor()
  }, ignoreInit = TRUE)

  observeEvent(input$retired_edit_selected, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    record <- retired_selected_record()
    if (is.null(record)) {
      showNotification("Select a retired asset first", type = "warning", duration = 4)
      return()
    }
    retired_edit_id(cops_retired_text(record$asset_id))
    show_retired_editor(record)
  }, ignoreInit = TRUE)

  observeEvent(input$retired_edit_from_drawer, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    record <- retired_drawer_record()
    if (is.null(record)) return()
    retired_edit_id(cops_retired_text(record$asset_id))
    show_retired_editor(record)
  }, ignoreInit = TRUE)

  observeEvent(input$retired_form_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    fields <- list(
      asset_name = input$retired_form_asset_name,
      aliases = input$retired_form_aliases,
      profile = input$retired_form_profile,
      cluster = input$retired_form_cluster,
      rack = input$retired_form_rack,
      ru = input$retired_form_ru,
      height = input$retired_form_height,
      retired_at = input$retired_form_date,
      retired_by = input$retired_form_by,
      reason = input$retired_form_reason,
      manufacturer = input$retired_form_manufacturer,
      model = input$retired_form_model,
      serial = input$retired_form_serial,
      ssh_host = input$retired_form_ssh_host,
      bmc_ip = input$retired_form_bmc_ip,
      bmc_user = input$retired_form_bmc_user,
      bmc_check = input$retired_form_bmc_check
    )
    snapshot <- isolate(raw_snapshot())
    active_aliases <- if (is.list(snapshot) && is.list(snapshot$nodes)) {
      unique(unlist(lapply(names(snapshot$nodes), function(name) {
        node <- snapshot$nodes[[name]]
        c(name, node$node, node$hostname, node$ssh_host)
      }), use.names = FALSE))
    } else character(0)
    edit_id <- retired_edit_id()
    tryCatch({
      result <- if (is.null(edit_id) || !nzchar(edit_id)) {
        cops_retired_create_legacy(fields, actor = session_user(),
          inventory_path = cops_racks_path(), active_aliases = active_aliases)
      } else {
        cops_retired_update(edit_id, fields, actor = session_user(),
          inventory_path = cops_racks_path(), active_aliases = active_aliases)
      }
      removeModal()
      retired_trigger(isolate(retired_trigger()) + 1L)
      action <- if (is.null(edit_id) || !nzchar(edit_id)) "retired_asset_legacy_create" else
        "retired_asset_record_update"
      cops_audit_log(action, actor = session_user(), session_id = session_id,
                     result = "success", target = result$record$asset_name)
      showNotification(
        if (identical(action, "retired_asset_legacy_create"))
          "Legacy retired asset added" else "Retired asset record updated",
        type = "message", duration = 4)
      retired_edit_id(NULL)
    }, error = function(error) {
      showNotification(conditionMessage(error), type = "error", duration = 7)
    })
  }, ignoreInit = TRUE)

  observeEvent(input$retired_inventory_table_rows_selected, {
    if (!session_capability_cached("inventory:view")) return()
    frame <- retired_inventory_frame()
    selected <- input$retired_inventory_table_rows_selected
    if (is.null(frame) || is.null(selected) || !length(selected)) return()
    key <- frame$RecordKey[selected[1L]]
    record <- retired_records()[[key]]
    if (is.null(record)) return()
    retired_drawer_record(record)
    node <- cops_retired_node(record)
    showModal(modalDialog(
      title = sprintf("Retired asset — %s", record$asset_name),
      size = "xl", easyClose = TRUE,
      footer = tagList(
        modalButton("Close"),
        actionButton("retired_edit_from_drawer", "Edit archived record",
                     icon = icon("pen"), class = "btn btn-primary")
      ),
      cops_node_drawer(node, selected_tab = "Overview", retired = TRUE,
                       retirement_record = record)
    ))
  }, ignoreInit = TRUE)

  # Selecting a row in the Inventory list opens the same drawer as a rack slot and
  # resets any per-node state from the previous selection.
  observeEvent(input$inventory_table_rows_selected, {
    if (!session_data_allowed("inventory:view")) return()
    frame <- inventory_frame()
    if (is.null(frame) || is.null(input$inventory_table_rows_selected)) return()
    node_name <- cops_validate_node(frame$Node[input$inventory_table_rows_selected])
    if (is.null(node_name)) return()
    sel_data(NULL)
    sel_loading(FALSE)
    data <- view_data()
    if (!is.null(data) && !is.null(data$nodes[[node_name]])) {
      nd <- cops_node_detail_enrich(data$nodes[[node_name]], node_name)
      # Batch all reactiveVal updates inside isolate to prevent intermediate
      # re-renders that cause visible flickering.
      isolate({
        current_node(node_name)
        node_data(nd)
        node_data_hash(digest::digest(nd, algo = "xxhash64"))
        sel_data(cops_sel_from_node(nd))
      })
      # Defer to post-flush like the rack-slot open path — the uiOutput bind
      # must only ever see this node's render, not the stale cached drawer.
      session$onFlushed(function() {
        showModal(modalDialog(title = node_name, size = "xl", easyClose = TRUE,
          footer = modalButton("Close"),
          div(`data-cops-drawer-node` = node_name,
              uiOutput("node_drawer_live"),
              uiOutput("node_history_zoom_ui"))))
      }, once = TRUE)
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
          div(class = "cops-drawer-head",
            div(class = "cops-drawer-title", node_name),
            div(class = "cops-drawer-sub",
              sprintf("%s / U%d (%dU)", slot$rack, slot$ru, slot$height)),
            div(class = "cops-drawer-pills",
              cops_pill("NOT IN SNAPSHOT", "bad"),
              actionButton("edit_ru", "Edit layout", icon = icon("edit"),
                           class = "btn btn-xs btn-default"),
              cops_action_button("retire_node", "Retire asset", icon = icon("archive"),
                           class = "btn btn-xs btn-danger")
            )
          ),
          div(class = "cops-section",
            div(class = "cops-section-title", "Location & Identity"),
            cops_kv("Node", node_name),
            cops_kv("Rack / RU", sprintf("%s / U%d", slot$rack, slot$ru)),
            cops_kv("Height", sprintf("%dU", slot$height)),
            cops_kv("Status", "Node not found in current snapshot.")
          )
        ))
      }
    }
  }, ignoreInit = TRUE)

  # --- jobs table ----------------------------------------------------------

  jobs_all_frame <- reactive({
    req(session_data_allowed("jobs:view"))
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    # Flatten node/job pairs into column vectors — building one data.frame
    # per job and rbinding costs ~0.5ms/row; vector assembly is ~100x cheaper
    # at fleet scale.
    job_counts <- vapply(data$nodes, function(n) length(n$jobs), integer(1))
    total <- sum(job_counts)
    if (total == 0) return(NULL)
    node_idx <- rep(seq_along(data$nodes), job_counts)
    job_idx <- sequence(job_counts)
    col <- function(f, default = "") {
      vapply(seq_len(total), function(i)
        cops_or_dash(data$nodes[[node_idx[i]]]$jobs[[job_idx[i]]][[f]], default),
        character(1))
    }
    node_col <- function(f) {
      vapply(seq_len(total), function(i)
        cops_or_dash(data$nodes[[node_idx[i]]][[f]]), character(1))
    }
    frame <- data.frame(
      `Job ID`  = col("job_id"),
      User      = col("user"),
      Account   = col("account"),
      Cluster   = vapply(node_col("cluster"), cops_cluster_display, character(1)),
      Node      = node_col("node"),
      Name      = vapply(col("name"), cops_truncate, character(1), width = 50),
      State     = col("state"),
      Runtime   = col("runtime"),
      `Time Limit` = col("time_limit"),
      `Time Left` = col("time_left"),
      CPUs      = col("cpus"),
      Partition = col("partition"),
      GRES      = col("gres"),
      stringsAsFactors = FALSE, check.names = FALSE)
    unique(frame)
  })

  jobs_frame <- reactive({
    frame <- jobs_all_frame()
    if (is.null(frame)) return(NULL)
    selected <- input$slurm_cluster_filter
    if (is.null(selected) || identical(selected, "all")) return(frame)
    filtered <- frame[frame$Cluster == selected, , drop = FALSE]
    if (!nrow(filtered)) NULL else filtered
  })

  output$jobs_summary <- renderUI({
    req(session_data_allowed("jobs:view"))
    if (!has_clusters()) return(no_cluster_msg())
    frame <- jobs_frame()
    if (is.null(frame)) return(span(class = "cops-cluster-panel-stat", "No running jobs"))
    div(class = "cops-legend",
      span(class = "cops-cluster-panel-stat", sprintf("%d placements", nrow(frame))),
      span(class = "cops-cluster-panel-stat", sprintf("%d jobs", length(unique(frame$`Job ID`)))),
      span(class = "cops-cluster-panel-stat", sprintf("%d users", length(unique(frame$User)))))
  })

  output$jobs_table <- DT::renderDT({
    req(session_data_allowed("jobs:view"))
    t0 <- proc.time()[[3L]]
    on.exit(session_perf("render_jobs_table",
      list(render_ms = round(unname(proc.time()[[3L]] - t0) * 1000))), add = TRUE)
    frame <- jobs_frame()
    if (is.null(frame)) {
      return(DT::datatable(
        data.frame(Status = "No active jobs in the selected cluster scope", check.names = FALSE),
        rownames = FALSE, selection = "none",
        options = list(dom = "t", paging = FALSE, ordering = FALSE),
        class = "compact", escape = TRUE))
    }
    config_reload()
    frame$User <- cops_pill_html(frame$User, "neutral")
    frame$Account <- cops_pill_html(frame$Account, "muted")
    cfg <- cops_load_clusters()
    cluster_colors <- sapply(cfg$clusters, function(cl) {
      if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1]
      else cops_cluster_color(cl$name)
    })
    names(cluster_colors) <- sapply(cfg$clusters, function(cl) cl$public_name)
    badge_colors <- unname(cluster_colors[frame$Cluster])
    badge_colors[is.na(badge_colors)] <- "#4A5160"
    frame$Cluster <- cops_cluster_badge_html(frame$Cluster, badge_colors)
    frame$Node <- cops_cluster_node_links(frame$Node)
    frame$State <- cops_pill_html(frame$State,
      ifelse(frame$State %in% c("RUNNING", "COMPLETING"), "good", "warn"))
    frame$Runtime <- cops_job_runtime_meter_html(
      frame$Runtime, frame$`Time Limit`, frame$`Time Left`)
    frame$`Time Limit` <- ifelse(!is.na(frame$`Time Limit`) & frame$`Time Limit` == "\u2014", "",
                                 cops_pill_html(frame$`Time Limit`, "neutral"))
    frame$`Time Left` <- ifelse(!is.na(frame$`Time Left`) & frame$`Time Left` == "\u2014", "",
                                cops_pill_html(frame$`Time Left`, "good"))
    frame$Partition <- cops_pill_html(frame$Partition, "neutral")
    frame$GRES <- ifelse(!is.na(frame$GRES) & frame$GRES == "\u2014", "",
                         cops_pill_html(frame$GRES, "neutral"))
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
    req(session_data_allowed("nodes:view"))
    config_reload()
    selected <- selected_cluster()
    if (identical(selected, "all") || is.null(selected) || !nzchar(selected)) return(NULL)
    cfg <- cops_load_clusters()
    cl <- NULL
    for (c in cfg$clusters) {
      if (cops_cluster_identity(c$name) == cops_cluster_identity(selected) ||
          identical(cops_or_dash(c$public_name, c$name), selected)) {
        cl <- c
        break
      }
    }
    if (is.null(cl)) return(NULL)
    cc <- if (!is.null(cl$color) && is.character(cl$color) &&
              length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else
           cops_cluster_color(cl$name)
    div(class = "cops-cluster-line",
        style = sprintf("border-top: 2px solid %s; background: %s20;", cc, cc),
        span(class = "cops-cluster-line-name", style = sprintf("color:%s;", cc), cl$public_name))
  })

  # --- Slurm tab: cluster name + color dot indicator (no thick line) -------
  output$slurm_cluster_indicator <- renderUI({
    req(session_data_allowed("jobs:view"))
    config_reload()
    selected <- input$slurm_cluster_filter
    if (is.null(selected) || identical(selected, "all")) return(NULL)
    cfg <- cops_load_clusters()
    cl <- NULL
    for (c in cfg$clusters) {
      if (cops_cluster_identity(c$name) == cops_cluster_identity(selected) ||
          identical(cops_or_dash(c$public_name, c$name), selected)) {
        cl <- c
        break
      }
    }
    if (is.null(cl)) return(NULL)
    cc <- if (!is.null(cl$color) && is.character(cl$color) &&
              length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else
           cops_cluster_color(cl$name)
    div(class = "cops-slurm-cluster-row",
      div(class = "cops-slurm-cluster-indicator",
        span(class = "cops-cluster-dot",
             style = sprintf("background:%s;border:2px solid %s;", cc, cc)),
        span(class = "cops-cluster-indicator-name", style = sprintf("color:%s;", cc), cl$public_name),
        span(class = "cops-cluster-indicator-meta", cl$head_node)))
  })

  # --- Slurm tab (cluster filter + node table) -----------------------------

  observe({
    if (!session_data_allowed("jobs:view")) return()
    config_reload()  # rebuild choices when a cluster is added/renamed/removed
    cfg <- cops_load_clusters()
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

  slurm_all_frame <- reactive({
    req(session_data_allowed("jobs:view"))
    data <- view_data()
    if (is.null(data) || length(data$nodes) == 0) return(NULL)
    cfg <- cops_load_clusters()
    slurm_clusters <- Filter(function(c) tolower(c$kind %||% "slurm") == "slurm", cfg$clusters)
    allowed_display <- vapply(slurm_clusters,
      function(c) cops_or_dash(c$public_name, ""), "")
    # Filter to slurm-cluster nodes first, then assemble columns as vectors —
    # per-row data.frame()+rbind costs ~0.5ms/node at fleet scale.
    # Compare against display name since dropdown values are display names.
    keep <- vapply(data$nodes, function(n) {
      if (identical(tolower(n$cluster), "unassigned")) return(FALSE)
      cops_cluster_display(n$cluster) %in% allowed_display
    }, logical(1))
    ns <- data$nodes[keep]
    # Unsigned / no-cluster / unassigned nodes are not shown in the Slurm tab.
    if (!length(ns)) return(NULL)
    ncol_ <- function(f) vapply(ns, function(n) cops_or_dash(n[[f]]), character(1))
    scol <- function(f) vapply(ns, function(n) cops_or_dash(n$slurm[[f]]), character(1))
    snum <- function(f) vapply(ns, function(n) cops_safe_num(n$slurm[[f]]), numeric(1))
    lst <- function(f) vapply(ns, function(n)
      if (length(n$slurm[[f]]) > 0) paste(n$slurm[[f]], collapse = ", ") else "—",
      character(1))
    data.frame(
      Node      = ncol_("node"),
      Cluster   = vapply(ncol_("cluster"), cops_cluster_display, character(1)),
      Slurm     = scol("state"),
      Base      = scol("state_base"),
      Flags     = lst("state_flags"),
      Reason    = scol("reason"),
      CPUs      = scol("cpu_total"),
      Memory    = vapply(ns, function(n) cops_fmt_num(n$slurm$memory_total_mb, "MB", 0), character(1)),
      Partition = lst("partitions"),
      Jobs      = scol("active_jobs"),
      .CPUAllocated = snum("cpu_allocated"),
      .CPUTotal = snum("cpu_total"),
      .MemoryAllocatedMB = snum("memory_allocated_mb"),
      .MemoryTotalMB = snum("memory_total_mb"),
      .GPUAllocated = snum("gpu_allocated"),
      .GPUTotal = snum("gpu_total"),
      stringsAsFactors = FALSE, check.names = FALSE)
  })

  slurm_frame <- reactive({
    frame <- slurm_all_frame()
    if (is.null(frame)) return(NULL)
    selected <- input$slurm_cluster_filter
    if (!is.null(selected) && !identical(selected, "all")) {
      frame <- frame[frame$Cluster == selected, , drop = FALSE]
    }
    if (!nrow(frame)) return(NULL)
    state_filter <- cops_or_dash(input$slurm_state_filter, "all")
    if (!identical(state_filter, "all")) {
      attention <- mapply(cops_cluster_attention, frame$Slurm, frame$Base, frame$Flags,
                          USE.NAMES = FALSE)
      base <- tolower(as.character(frame$Base))
      keep <- switch(state_filter,
        attention = attention,
        idle = !attention & grepl("idle", base),
        busy = !attention & grepl("alloc|mix", base),
        ready = !attention,
        rep(TRUE, nrow(frame)))
      frame <- frame[keep, , drop = FALSE]
    }
    if (!nrow(frame)) NULL else frame
  })

  observeEvent(input$clusters_card_select, {
    selected <- cops_or_dash(input$clusters_card_select, "")
    if (!nzchar(selected)) return()
    updateSelectInput(session, "slurm_cluster_filter", selected = selected)
  }, ignoreInit = TRUE)

  output$clusters_refresh_status <- renderUI({
    stamp <- cache_mtime()
    if (is.null(stamp)) return(span(class = "cops-clusters-refresh-state", "Awaiting snapshot"))
    span(class = "cops-clusters-refresh-state", shiny::icon("clock"),
         format(stamp, "%I:%M:%S %p"))
  })

  output$clusters_hero_badges <- renderUI({
    config_reload()
    cfg <- cops_load_clusters()
    configured <- Filter(function(cluster) tolower(cluster$kind %||% "slurm") == "slurm",
                         cfg$clusters %||% list())
    nodes <- slurm_all_frame()
    jobs <- jobs_all_frame()
    tagList(
      cops_config_badge(sprintf("%s schedulers", format(length(configured), big.mark = ",")),
                        "layer-group", "info"),
      cops_config_badge(sprintf("%s nodes", format(if (is.null(nodes)) 0L else nrow(nodes), big.mark = ",")),
                        "server", "neutral"),
      cops_config_badge(sprintf("%s job placements", format(if (is.null(jobs)) 0L else nrow(jobs), big.mark = ",")),
                        "tasks", if (is.null(jobs)) "neutral" else "good")
    )
  })

  output$clusters_kpis <- renderUI({
    nodes <- slurm_frame()
    jobs <- jobs_frame()
    node_count <- if (is.null(nodes)) 0L else nrow(nodes)
    attention <- if (is.null(nodes)) logical(0) else
      mapply(cops_cluster_attention, nodes$Slurm, nodes$Base, nodes$Flags, USE.NAMES = FALSE)
    ready <- sum(!attention)
    base <- if (is.null(nodes)) character(0) else tolower(as.character(nodes$Base))
    state_text <- if (is.null(nodes)) character(0) else
      tolower(paste(nodes$Slurm, nodes$Base, nodes$Flags))
    idle <- sum(!attention & grepl("idle", base))
    busy <- sum(!attention & grepl("alloc|mix", base))
    drained <- sum(grepl("drain", state_text))
    placement_count <- if (is.null(jobs)) 0L else nrow(jobs)
    job_count <- if (is.null(jobs)) 0L else length(unique(jobs$`Job ID`))
    user_count <- if (is.null(jobs)) 0L else length(unique(jobs$User))
    capacity <- cops_cluster_capacity(nodes)
    memory_allocated_tb <- capacity$memory_allocated / 1024^2
    memory_total_tb <- capacity$memory_total / 1024^2
    # Six decision signals at a glance; inventory breakdown and derived
    # stats stay one click away in the Capacity detail disclosure —
    # same 12 metrics, inside the density budget (Racks pattern).
    tagList(
      cops_summary_strip(
        cops_ds_kpi("Ready nodes", format(ready, big.mark = ","),
                    "Scheduler-available or occupied", "good"),
        cops_ds_kpi("Needs attention", format(sum(attention), big.mark = ","),
                    "Down, drained, failed, or unknown", if (any(attention)) "warn" else "good"),
        cops_ds_kpi("CPU allocation", cops_cluster_percent_label(capacity$cpu_percent),
                    sprintf("%s / %s cores", format(capacity$cpu_allocated, big.mark = ",", trim = TRUE),
                            format(capacity$cpu_total, big.mark = ",", trim = TRUE)),
                    if (is.finite(capacity$cpu_percent) && capacity$cpu_percent >= 90) "warn" else "info"),
        cops_ds_kpi("Memory allocation", cops_cluster_percent_label(capacity$memory_percent),
                    if (capacity$memory_total > 0)
                      sprintf("%.1f / %.1f TB", memory_allocated_tb, memory_total_tb) else "No scheduler memory totals",
                    if (is.finite(capacity$memory_percent) && capacity$memory_percent >= 90) "warn" else "info"),
        cops_ds_kpi("GPU allocation", cops_cluster_percent_label(capacity$gpu_percent),
                    if (capacity$gpu_total > 0)
                      sprintf("%s / %s GPUs", format(capacity$gpu_allocated, big.mark = ",", trim = TRUE),
                              format(capacity$gpu_total, big.mark = ",", trim = TRUE)) else "No schedulable GPU inventory",
                    if (is.finite(capacity$gpu_percent) && capacity$gpu_percent >= 90) "warn" else "neutral"),
        cops_ds_kpi("Active jobs", format(job_count, big.mark = ","),
                    sprintf("%s placements", format(placement_count, big.mark = ",")), if (job_count > 0L) "info" else "neutral")),
      cops_disclosure("Capacity detail",
        div(class = "cops-ds-kpi-grid",
          cops_ds_kpi("Scheduler nodes", format(node_count, big.mark = ","),
                      "Current selected scope", "info"),
          cops_ds_kpi("Idle nodes", format(idle, big.mark = ","),
                      "Immediately available", if (idle > 0L) "good" else "neutral"),
          cops_ds_kpi("Allocated / mixed", format(busy, big.mark = ","),
                      "Serving active placements", if (busy > 0L) "info" else "neutral"),
          cops_ds_kpi("Drained nodes", format(drained, big.mark = ","),
                      "Drain flags in selected scope", if (drained > 0L) "warn" else "good"),
          cops_ds_kpi("Active users", format(user_count, big.mark = ","),
                      "Distinct scheduler identities", "neutral"),
          cops_ds_kpi("Placement density",
                      if (node_count > 0L) sprintf("%.2f", placement_count / node_count) else "0.00",
                      "Job placements per node", "neutral")))
    )
  })

  output$clusters_cards <- renderUI({
    config_reload()
    t0 <- proc.time()[[3L]]
    on.exit(session_perf("render_cluster_cards",
      list(render_ms = round(unname(proc.time()[[3L]] - t0) * 1000))), add = TRUE)
    cfg <- cops_load_clusters()
    configured <- Filter(function(cluster) tolower(cluster$kind %||% "slurm") == "slurm",
                         cfg$clusters %||% list())
    nodes <- slurm_all_frame()
    jobs <- jobs_all_frame()
    cards <- lapply(configured, function(cluster) {
      display <- cops_or_dash(cluster$public_name, cops_or_dash(cluster$name, "Unknown"))
      node_rows <- if (is.null(nodes)) NULL else nodes[nodes$Cluster == display, , drop = FALSE]
      job_rows <- if (is.null(jobs)) NULL else jobs[jobs$Cluster == display, , drop = FALSE]
      attention <- if (is.null(node_rows) || !nrow(node_rows)) logical(0) else
        mapply(cops_cluster_attention, node_rows$Slurm, node_rows$Base, node_rows$Flags,
               USE.NAMES = FALSE)
      capacity <- cops_cluster_capacity(node_rows)
      color <- if (!is.null(cluster$color) && length(cluster$color) && nzchar(cluster$color[1]))
        cluster$color[1] else cops_cluster_color(cluster$name)
      attempt <- tryCatch(cops_slurm_attempt_state(cluster$name),
                          error = function(e) list(state = "unknown", message = ""))
      list(
        name = display,
        head = cops_or_dash(cluster$head_node, ""),
        color = color,
        collect_state = attempt$state,
        collect_message = attempt$message,
        nodes = if (is.null(node_rows)) 0L else nrow(node_rows),
        ready = sum(!attention),
        attention = sum(attention),
        jobs = if (is.null(job_rows)) 0L else length(unique(job_rows$`Job ID`)),
        users = if (is.null(job_rows)) 0L else length(unique(job_rows$User)),
        cpu_use = cops_cluster_percent_label(capacity$cpu_percent),
        gpu_use = if (capacity$gpu_total > 0)
          sprintf("%s/%s", format(capacity$gpu_allocated, big.mark = ",", trim = TRUE),
                  format(capacity$gpu_total, big.mark = ",", trim = TRUE)) else "—"
      )
    })
    cops_cluster_cards_ui(cards, cops_or_dash(input$slurm_cluster_filter, "all"))
  })

  output$slurm_summary <- renderUI({
    if (!has_clusters()) return(no_cluster_msg())
    frame <- slurm_frame()
    if (is.null(frame)) return(span(class = "cops-cluster-panel-stat", "No matching nodes"))
    counts <- table(frame$Slurm)
    spans <- lapply(names(counts), function(s) {
      span(class = "cops-cluster-panel-stat", sprintf("%s: %d", s, counts[[s]]))
    })
    div(class = "cops-legend", spans)
  })

  output$slurm_table <- DT::renderDT({
    config_reload()  # refresh when cluster colors are edited
    t0 <- proc.time()[[3L]]
    on.exit(session_perf("render_slurm_table",
      list(render_ms = round(unname(proc.time()[[3L]] - t0) * 1000))), add = TRUE)
    frame <- slurm_frame()
    if (is.null(frame)) {
      return(DT::datatable(
        data.frame(Status = "No scheduler nodes match the selected scope", check.names = FALSE),
        rownames = FALSE, selection = "none",
        options = list(dom = "t", paging = FALSE, ordering = FALSE),
        class = "compact", escape = TRUE))
    }
    cfg <- cops_load_clusters()
    frame <- frame[, !startsWith(names(frame), "."), drop = FALSE]
    # Build a display-name -> color map for the Cluster column
    cluster_colors <- sapply(cfg$clusters, function(cl) {
      cc <- if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else cops_cluster_color(cl$name)
      cc
    })
    names(cluster_colors) <- sapply(cfg$clusters, function(cl) cl$public_name)
    frame$Node <- cops_cluster_node_links(frame$Node)
    badge_colors <- unname(cluster_colors[frame$Cluster])
    badge_colors[is.na(badge_colors)] <- "#4A5160"
    frame$Cluster <- cops_cluster_badge_html(frame$Cluster, badge_colors)
    frame$Slurm <- cops_pill_html(frame$Slurm, cops_status_kind_vec(frame$Slurm))
    frame$Base <- cops_pill_html(frame$Base, cops_status_kind_vec(frame$Base))
    frame$Flags <- ifelse(!is.na(frame$Flags) & frame$Flags == "\u2014", "",
                          cops_pill_html(frame$Flags, "neutral"))
    frame$Partition <- ifelse(!is.na(frame$Partition) & frame$Partition == "\u2014", "",
                              cops_pill_html(frame$Partition, "neutral"))
    frame$Jobs <- cops_pill_html(sprintf("%s JOBS", frame$Jobs),
                                 ifelse(frame$Jobs != "0", "neutral", "muted"))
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
    req(input$main_nav == "Hardware Issues")
    req(session_data_allowed("sensors:view"))
    if (!has_clusters()) return(no_cluster_msg())
    issues_refresh_trigger()  # re-render when Refresh is clicked
    t0 <- proc.time()[[3L]]
    on.exit(session_perf("render_issues",
      list(render_ms = round(unname(proc.time()[[3L]] - t0) * 1000))), add = TRUE)
    data <- view_data()
    if (is.null(data)) return(cops_ds_empty("Waiting for data\u2026"))
    summary <- cops_hardware_issues_summary(data)
    if (exists("cops_agent_issues", mode = "function")) {
      summary <- cops_issues_merge_agent(summary, cops_agent_issues())
    }
    cops_hardware_issues_ui(summary)
  })

  # --- Hardware Issues tab: refresh and clear-all ----------------------------
  #
  # Both buttons run a LIVE SEL job (not cache) through the unified SEL
  # service.  Under the out-of-band architecture every read/clear goes
  # through FreeIPMI remote IPMI LAN to each asset's bound BMC — the node
  # OS and Target Agent are never involved.  Clear archives evidence,
  # clears, re-reads, and only then publishes the updated snapshot.
  # Unreachable or unbound BMCs are reported honestly as unavailable.
  # Jobs remain asynchronous so the UI stays responsive.

  issues_refresh_trigger <- reactiveVal(0)
  issues_job_pidfile <- reactiveVal(NULL)
  issues_job_meta <- reactiveVal(NULL)
  issues_clear_pending <- reactiveVal(NULL)
  issues_job_status <- reactiveVal("")

  output$issues_action_buttons <- renderUI({
    running <- nzchar(cops_or_dash(issues_job_pidfile(), ""))
    refresh_btn <- cops_action_button("issues_refresh_btn",
      if (running) "Collecting" else "Refresh SEL",
      icon = shiny::icon("sync"), class = "btn btn-sm btn-primary")
    clear_btn <- cops_action_button("issues_clear_btn", "Clear All SEL",
      icon = shiny::icon("trash"), class = "btn btn-sm btn-danger")
    if (running) {
      refresh_btn <- tagAppendAttributes(refresh_btn, disabled = "disabled")
      clear_btn <- tagAppendAttributes(clear_btn, disabled = "disabled")
    }
    tagList(refresh_btn, clear_btn,
            if (running) span(class = "cops-act-spin",
                              shiny::icon("circle-notch", class = "fa-spin")) else NULL)
  })

  output$issues_action_status <- renderUI({
    input$issues_refresh_btn
    input$issues_clear_btn
    pid <- issues_job_pidfile()
    s <- issues_job_status()
    if (!is.null(pid) && nzchar(pid)) {
      return(div(class = "cops-hardware-job-status is-running",
        shiny::icon("sync", class = "fa-spin"),
        div(strong("Live SEL collection running"),
            span(cops_or_dash(s, "Collecting from all configured nodes…")))
      ))
    }
    if (nzchar(s)) {
      kind <- if (grepl("^Done", s)) "is-good" else if (grepl("^Partial", s)) "is-warn" else if (grepl("^Failed", s)) "is-bad" else "is-info"
      div(class = paste("cops-hardware-job-status", kind),
        shiny::icon(if (kind == "is-good") "check-circle" else if (kind == "is-bad") "times-circle" else if (kind == "is-warn") "exclamation-circle" else "info-circle"),
        span(s)
      )
    } else NULL
  })

  # Shared helper: start a background job and poll for completion.  The
  # actor propagates via COPS_ACTOR so the unified-service OOB fallback
  # re-authorizes oob.sel.* against the real operator, not the service
  # account.  Clear gates on the sel.clear permission's capability bridge
  # (bmc:power) — a bare "*" would restrict it to superusers only.
  start_issues_job <- function(args, label, action = "refresh",
                               control_id = "") {
    capability <- if (identical(action, "clear")) "bmc:power" else "collection:run"
    if (!cops_guard_capability(authenticated, session_user, capability, session,
                               session_token)) return(FALSE)
    active_pidfile <- issues_job_pidfile()
    if (!is.null(active_pidfile) && nzchar(active_pidfile)) {
      showNotification("A live SEL operation is already running.", type = "warning", duration = 4)
      return(FALSE)
    }
    stamp <- format(Sys.time(), "%Y%m%d_%H%M%S")
    out_file <- file.path(tempdir(), sprintf("cops-issues-%s.out", stamp))
    err_file <- file.path(tempdir(), sprintf("cops-issues-%s.err", stamp))
    pidfile <- file.path(tempdir(), sprintf("cops-issues-%s.pid", stamp))
    exit_file <- file.path(tempdir(), sprintf("cops-issues-%s.exit", stamp))
    app_dir <- cops_site()$app_dir
    actor <- cops_or_dash(session_user(), "user")
    cmd <- sprintf("COPS_ACTOR=%s %s %s", shQuote(actor),
                   shQuote(file.path(app_dir, "bin", "cops-sel-live")),
                   trimws(args))
    wrapped_cmd <- sprintf(
      "{ %s; }; cops_rc=$?; printf '%%s\\n' \"$cops_rc\" > %s; exit \"$cops_rc\"",
      cmd, shQuote(exit_file))
    if (!cops_start_background(wrapped_cmd, out_file, err_file, pidfile)) {
      issues_job_status("Failed to start SEL collection")
      return(FALSE)
    }
    issues_job_meta(list(
      action = action, out = out_file, err = err_file, exit = exit_file,
      pidfile = pidfile, actor = actor, control_id = control_id,
      started_at = Sys.time()
    ))
    issues_job_pidfile(pidfile)
    issues_job_status(label)
    # Busy-contract correlation: the request control stays disabled until
    # the background SEL job's terminal transition in the poll observer —
    # never a client timer.
    if (nzchar(cops_or_dash(control_id, "")))
      cops_action_state(control_id, "busy")
    TRUE
  }

  observeEvent(input$issues_refresh_btn, {
    if (cops_tm_blocked()) return()
    start_issues_job("", "Collecting SEL out-of-band via FreeIPMI...", "refresh",
                     control_id = "issues_refresh_btn")
  }, ignoreInit = TRUE)

  observeEvent(input$issues_clear_btn, {
    if (!cops_guard_capability(authenticated, session_user, "bmc:power", session,
                               session_token)) return()
    if (!is.null(issues_job_pidfile())) {
      showNotification("A live SEL operation is already running.", type = "warning", duration = 4)
      return()
    }
    nonce <- cops_confirm_new_nonce()
    issues_clear_pending(nonce)
    cops_browser_confirm(session,
      title = "Clear all reachable SEL logs?",
      message = "COPS will archive current evidence, clear the SEL on each asset's BMC through the authorized out-of-band FreeIPMI control plane, verify each result, and publish a fresh snapshot.",
      confirm_label = "Archive and Clear SEL",
      severity = "danger",
      confirm_id = "issues_clear_confirm",
      cancel_id = "issues_clear_cancel",
      request_id = nonce,
      body = tags$p(tags$strong("Nodes that cannot be cleared or verified will be reported as failures and their prior evidence will be preserved.")))
  }, ignoreInit = TRUE)

  observeEvent(input$issues_clear_cancel, {
    issues_clear_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$issues_clear_confirm, {
    staged_nonce <- issues_clear_pending()
    if (is.null(staged_nonce) ||
        !cops_confirm_ok(input$issues_clear_confirm, staged_nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    issues_clear_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "bmc:power", session,
                               session_token)) return()
    clear_src <- cops_or_dash(
      if (is.list(input$issues_clear_confirm)) input$issues_clear_confirm$source
      else NULL, "")
    if (isTRUE(start_issues_job("--clear", "Archiving, clearing via node agents, verifying, and refreshing SEL...", "clear",
                                control_id = clear_src))) {
      cops_audit_log("sel_clear_all", target = "all", result = "initiated",
                    actor = cops_or_dash(session_user(), "user"), session_id = session_id)
    }
  }, ignoreInit = TRUE)

  # Poll for job completion
  observe({
    pidfile <- issues_job_pidfile()
    if (is.null(pidfile) || !nzchar(pidfile)) return()
    invalidateLater(3000)
    pid <- tryCatch(trimws(readLines(pidfile, warn = FALSE)),
                    error = function(e) "")
    if (nzchar(pid) && cops_fs_exists(file.path("/proc", pid))) {
      return()
    }
    job <- issues_job_meta()
    out_lines <- if (!is.null(job) && cops_fs_exists(job$out))
      tryCatch(readLines(job$out, warn = FALSE), error = function(e) character(0)) else character(0)
    err_lines <- if (!is.null(job) && cops_fs_exists(job$err))
      tryCatch(readLines(job$err, warn = FALSE), error = function(e) character(0)) else character(0)
    exit_code <- if (!is.null(job) && cops_fs_exists(job$exit))
      suppressWarnings(as.integer(trimws(readLines(job$exit, warn = FALSE)[1L]))) else NA_integer_
    result <- cops_sel_live_result(out_lines)
    action <- if (!is.null(job)) cops_or_dash(job$action, "refresh") else "refresh"

    # Finished — force the in-memory view to use the atomically published SEL
    # snapshot immediately instead of waiting for the next cache poll.
    issues_job_pidfile(NULL)
    issues_job_meta(NULL)
    if (!is.null(result)) {
      targets <- result$targets %||% 0L
      succeeded <- result$succeeded %||% 0L
      failed <- result$failed %||% max(0L, targets - succeeded)
      events <- result$events %||% 0L
      if (identical(exit_code, 0L) && failed == 0L) {
        status <- if (identical(action, "clear"))
          sprintf("Done. Clear verified on %d/%d nodes; live snapshot refreshed with %d post-clear SEL records.", succeeded, targets, events)
        else sprintf("Done. Refreshed and verified live SEL on %d/%d nodes (%d records).", succeeded, targets, events)
        audit_result <- "success"
      } else if (succeeded > 0L) {
        status <- if (identical(action, "clear"))
          sprintf("Partial. Clear verified on %d/%d nodes; %d failed or unreachable. Successful nodes are live and failures are marked stale.", succeeded, targets, failed)
        else sprintf("Partial. Refreshed %d/%d nodes; %d failed or unreachable and remain marked stale.", succeeded, targets, failed)
        audit_result <- "partial"
      } else {
        status <- sprintf("Failed. No nodes returned a verified live SEL result (%d targets).", targets)
        audit_result <- "failed"
      }
    } else {
      detail <- cops_or_dash(cops_first_meaningful(c(rev(err_lines), rev(out_lines))), "")
      status <- paste0("Failed. SEL operation did not publish a verified result",
                       if (nzchar(detail)) paste0(": ", detail) else ".")
      audit_result <- "failed"
    }
    issues_job_status(status)
    # Terminal transition releases the request control — the only honest
    # release under the request-correlated busy contract.
    issues_cid <- if (!is.null(job)) cops_or_dash(job$control_id, "") else ""
    if (nzchar(issues_cid))
      cops_action_state(issues_cid,
        switch(audit_result, success = "done", partial = "partial", "failed"),
        message = status)

    fresh <- tryCatch(cops_cache_read(), error = function(e) NULL)
    info <- cops_cache_info()
    if (!is.null(fresh) && !is.null(info)) {
      raw_snapshot(fresh)
      cache_mtime(info$mtime)
      cache_size(info$size)
      snapshot_hash(digest::digest(fresh, algo = "xxhash64"))
    }
    issues_refresh_trigger(issues_refresh_trigger() + 1)

    if (identical(action, "clear")) {
      cops_audit_log("sel_clear_all", target = "all", result = audit_result,
                    reason = status, actor = if (!is.null(job)) job$actor else "user",
                    session_id = session_id)
    }
    if (!is.null(job)) unlink(c(job$out, job$err, job$exit, job$pidfile))

    # Keep the outcome visible long enough for an operator to read it.
    tryCatch(
      cops_later(function() {
        tryCatch(issues_job_status(""), error = function(e) NULL)
      }, delay = 12),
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

  # Fail-closed historical-mode gate: while Time Machine is active every
  # mutation path shows a notice and performs no action.  Applied at the
  # staging points AND at the confirm consumer so a staged action armed
  # before activation can never execute under a historical view.
  cops_tm_blocked <- function() {
    if (!isTRUE(cops_cache_time_machine_active())) return(FALSE)
    showNotification(
      "You are viewing a historical snapshot — mutations are disabled. Return to live first.",
      type = "warning", duration = 6)
    TRUE
  }

  # --- Session job / task queue (Proxmox-style) ------------------------------
  cops_session_jobs <- reactiveVal(list())
  cops_job_counter <- reactiveVal(0L)

  cops_job_next_id <- function() {
    n <- isolate(cops_job_counter()) + 1L
    cops_job_counter(n)
    sprintf("job-%d-%s", n, format(Sys.time(), "%Y%m%d%H%M%OS3"))
  }

  # --- Request-correlated action state (www/action-busy.js) ------------------
  # A control marked data-cops-busy="action" stays disabled until the server
  # says so: cops:action-state carries a monotonic seq so the client can drop
  # stale/duplicate messages, and busy clears ONLY on a terminal state (or an
  # explicit server claim).  Never throws — the journal stays authoritative.
  .cops_action_terminal_states <- c("done", "success", "failed", "timeout",
    "cancelled", "canceled", "rejected", "interrupted", "completed",
    "completed_with_errors", "rolled_back", "partial", "unconfirmed")
  # Session-local alias so every helper below addresses the shared
  # session-scoped emitter (R/utils.R) without passing session around.
  cops_action_state <- function(id, state, job_id = "", message = "") {
    cops_send_action_state(session, id, state, job_id, message)
  }
  cops_action_state_for <- function(status) {
    st <- tolower(cops_or_dash(status, "busy"))
    if (!nzchar(st)) return("busy")
    if (st %in% .cops_action_terminal_states) st else "busy"
  }

  cops_job_add <- function(type, target, command, actor = "",
                         parent_job_id = "", request_id = "",
                         idempotency_key = "", status = "running",
                         control_id = "") {
    # Idempotency / operation lock: an identical active operation returns
    # the existing job instead of forking a duplicate.
    if (nzchar(idempotency_key)) {
      existing <- cops_job_active_find(idempotency_key,
                                       isolate(cops_session_jobs()))
      if (is.null(existing))
        existing <- cops_job_active_find(idempotency_key)  # journal scan
      if (!is.null(existing)) {
        attr(existing, "duplicate") <- TRUE
        if (nzchar(control_id))
          cops_action_state(control_id, "busy",
            job_id = existing$id %||% existing$job_id,
            message = "already running")
        return(existing$id %||% existing$job_id)
      }
    }
    id <- cops_job_next_id()
    jobs <- isolate(cops_session_jobs())
    now <- Sys.time()
    jobs[[id]] <- list(
      id = id, job_id = id, type = type, target = target, command = command,
      actor = cops_or_dash(actor, "unknown"), requested_by = actor,
      parent_job_id = parent_job_id, request_id = request_id,
      idempotency_key = idempotency_key, control_id = control_id,
      status = status, state = status, progress = 0, message = "started",
      created_at = now, started_at = now, updated_at = now
    )
    cops_session_jobs(jobs)
    # Gated: an operator action whose journal row cannot be persisted is
    # refused BEFORE dispatch — an unjournaled operation must never run.
    res <- cops_job_journal_write(jobs[[id]])
    if (!isTRUE(res$ok)) {
      jobs[[id]] <- NULL
      cops_session_jobs(jobs)
      stop(sprintf("job persistence failed — operation not journaled (%s)",
                   res$error %||% "journal write failed"), call. = FALSE)
    }
    # Server correlation: the clicked control stays busy until this job's
    # terminal transition (or an explicit release) — never a blind timer.
    if (nzchar(control_id))
      cops_action_state(control_id, "busy", job_id = id)
    id
  }

  cops_job_update <- function(id, status = NULL, progress = NULL, message = NULL) {
    jobs <- isolate(cops_session_jobs())
    if (!is.null(jobs[[id]])) {
      if (!is.null(status))   { jobs[[id]]$status <- status; jobs[[id]]$state <- status }
      if (!is.null(progress)) jobs[[id]]$progress <- progress
      if (!is.null(message))  jobs[[id]]$message  <- message
      jobs[[id]]$updated_at <- Sys.time()
      cops_session_jobs(jobs)
      if (!isTRUE(cops_job_journal_write(jobs[[id]])$ok)) {
        jobs[[id]]$message <- paste0(jobs[[id]]$message %||% "",
                                     " [journal write FAILED]")
        cops_session_jobs(jobs)
      }
      cid <- cops_or_dash(jobs[[id]]$control_id, "")
      if (nzchar(cid))
        cops_action_state(cid, cops_action_state_for(status),
          job_id = id, message = cops_or_dash(message, ""))
      # Parent rollup: a child transition refreshes the parent's derived
      # progress/status in the journal.
      pid <- jobs[[id]]$parent_job_id
      if (!is.null(pid) && nzchar(pid %||% "")) {
        roll <- cops_job_parent_rollup(pid, cops_job_history(500L))
        pj <- isolate(cops_session_jobs())[[pid]]
        if (!is.null(pj)) {
          pj$progress <- roll$progress; pj$status <- roll$status
          pj$state <- roll$status; pj$updated_at <- Sys.time()
          pj$message <- sprintf("%d/%d", roll$done, roll$total)
          jj <- isolate(cops_session_jobs()); jj[[pid]] <- pj
          cops_session_jobs(jj); cops_job_journal_write(pj)
          pcid <- cops_or_dash(pj$control_id, "")
          if (nzchar(pcid))
            cops_action_state(pcid, "busy", job_id = pid,
              message = pj$message)
        }
      }
    }
  }

  cops_job_finish <- function(id, status, message = "") {
    jobs <- isolate(cops_session_jobs())
    if (!is.null(jobs[[id]])) {
      jobs[[id]]$status   <- status
      jobs[[id]]$progress <- if (status == "done") 1 else 0
      jobs[[id]]$message  <- message
      jobs[[id]]$updated_at <- Sys.time()
      jobs[[id]]$finished_at <- Sys.time()
      cops_session_jobs(jobs)
      if (!isTRUE(cops_job_journal_write(jobs[[id]])$ok)) {
        jobs[[id]]$message <- paste0(jobs[[id]]$message %||% "",
                                     " [journal write FAILED]")
        cops_session_jobs(jobs)
      }
      cid <- cops_or_dash(jobs[[id]]$control_id, "")
      if (nzchar(cid))
        cops_action_state(cid, cops_action_state_for(status),
          job_id = id, message = message)
    }
  }

  stage_power_action <- function(cmd, node = current_node(), oob = FALSE) {
    capability <- if (isTRUE(oob)) paste0("oob:power:", cmd) else "bmc:power"
    if (!cops_guard_capability(authenticated, session_user, capability, session,
                               session_token)) return(invisible(FALSE))
    actor <- cops_or_dash(session_user(), "")
    staged <- cops_power_confirmation_create(node, cmd, actor = actor,
                                             oob = oob)
    cops_audit_log("power_request", target = cops_or_dash(node, ""), reason = cmd,
                   result = if (isTRUE(staged$allowed)) "confirmation_required" else "denied",
                   actor = actor, session_id = session_id, email = FALSE)
    if (!isTRUE(staged$allowed)) {
      power_result(list(ok = FALSE, output = staged$message,
                        interlock_reason = staged$reason))
      showNotification(staged$message, type = "error", duration = 6)
      pending_action(NULL)
      return(invisible(FALSE))
    }
    # staged$nonce (set by cops_power_confirmation_create) doubles as the
    # overlay request_id — the confirm payload echoes it and the dispatch
    # observer + power validator both check it.
    pending_action(staged)
    invisible(TRUE)
  }

  stage_maintenance_action <- function(action, node = current_node()) {
    capability <- if (identical(action, "drain")) "node:drain" else "node:resume"
    if (!cops_guard_capability(authenticated, session_user, capability, session,
                               session_token)) return(invisible(FALSE))
    if (isTRUE(cops_cache_time_machine_active())) {
      maint_result(list(ok = FALSE,
                        output = "Maintenance actions are locked while Time Machine is active"))
      return(invisible(FALSE))
    }
    clean <- cops_validate_node(node)
    if (is.null(clean)) {
      maint_result(list(ok = FALSE, output = "No valid node selected"))
      return(invisible(FALSE))
    }
    pending_action(list(type = "maint", action = action, node = clean,
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
    invisible(TRUE)
  }

  # Drain/resume always stage through the ONE confirm surface
  # (pending_action) — no direct-execute path exists.

  # --- SOL console session state --------------------------------------------
  # The tmux session is keyed on the NODE name (Proxmox-style detachable
  # sandbox).  The Shiny token is no longer used for session naming.
  sol_connected <- reactiveVal(FALSE)
  sol_error <- reactiveVal(NULL)
  sol_already_active <- reactiveVal(FALSE)
  # OOB control plane (FreeIPMI provider) — drawer async job state.
  # OOB SEL is intentionally NOT staged here: SEL read/clear flows through
  # the unified cops_sel service (OOB-primary, agent backend fallback)
  # on the canonical Node SEL / Hardware Issues surfaces.
  oob_stat_job <- reactiveVal(NULL)
  oob_stat_result <- reactiveVal(NULL)
  sol_timer <- reactiveTimer(500)

  observeEvent(input$maint_drain, { stage_maintenance_action("drain") })
  observeEvent(input$maint_resume, { stage_maintenance_action("resume") })

  # Target Agent host actions (graceful OS reboot/shutdown) remain available
  # through the API/service layer (R/services/host_action_service.R) — they
  # are intentionally NOT exposed in the Maintenance UI; the single canonical
  # lifecycle surface is the OOB FreeIPMI power control.

  # Drawer "Update Agent" → a tracked update job through the service
  # layer.  No editable commands.
  agent_update_job <- reactiveVal(NULL)
  observeEvent(input$agent_update_node, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "agent:update",
                               session, session_token)) return()
    node <- current_node()
    det <- tryCatch(cops_agent_for_node(node), error = function(e) NULL)
    if (is.null(det)) {
      showNotification("No Target Agent registered for this node",
                       type = "error", duration = 5)
      return()
    }
    actor <- cops_or_dash(session_user(), "")
    res <- cops_svc_agent_update(det$asset$asset_id,
                                 cops_or_dash(det$asset$desired_version,
                                              "latest"),
                                 actor = actor)
    if (isTRUE(res$ok)) {
      # already_current returns ok with NO job_id — there is nothing to
      # dispatch.  Render a completed card instead of a fake DISPATCHED
      # tracker polling a NULL id forever.
      if (isTRUE(res$data$already_current) ||
          !nzchar(cops_or_dash(res$data$job_id, ""))) {
        agent_update_job(list(
          id = NULL, node = node, state = "COMPLETED",
          detail = cops_or_dash(res$data$message, "already current"),
          channel = cops_or_dash(res$data$channel, ""),
          desired_version = cops_or_dash(res$data$desired_version, ""),
          created_at = format(Sys.time(), tz = "UTC",
                              "%Y-%m-%dT%H:%M:%SZ"),
          done = TRUE))
      } else {
      # Inline tracked job — the drawer card renders live stages; no modal.
      agent_update_job(list(id = res$data$job_id, node = node,
                            state = "DISPATCHED", detail = "",
                            channel = "",
                            desired_version =
                              cops_or_dash(det$asset$desired_version, ""),
                            created_at = format(Sys.time(), tz = "UTC",
                                                "%Y-%m-%dT%H:%M:%SZ"),
                            done = FALSE))
      # Busy-contract correlation: the request control stays disabled until
      # the tracked job's terminal transition below — never a client timer.
      cops_action_state("agent_update_node", "busy",
                        job_id = res$data$job_id)
      }
    } else {
      showNotification(cops_or_dash(res$error$message,
                                    "update request failed"),
                       type = "error", duration = 6)
    }
  })

  # Live stage tracking: poll the job until it lands in a terminal state.
  # Every status call also drives server-side reconcile for this job, so
  # the UI is never waiting on the next refresh tick.
  observe({
    j <- agent_update_job()
    if (is.null(j) || isTRUE(j$done)) return()
    invalidateLater(2500, session)
    st <- tryCatch(cops_svc_agent_update_status(
      j$id, actor = cops_or_dash(session_user(), "")),
      error = function(e) NULL)
    d <- if (isTRUE(st$ok)) st$data else tryCatch({
      con <- cops_registry_db(); cops_registry_init(con)
      on.exit(cops_registry_close(con))
      df <- cops_registry_query(con,
        "SELECT * FROM update_jobs WHERE job_id = ?", list(j$id))
      if (nrow(df)) as.list(df[1L, , drop = FALSE]) else NULL
    }, error = function(e) NULL)
    if (!is.null(d)) {
      done_now <- toupper(cops_or_dash(d$state, "")) %in%
        c("COMPLETED", "SUCCESS", "FAILED", "UNCONFIRMED", "ROLLED_BACK")
      agent_update_job(modifyList(j, list(
        state = cops_or_dash(d$state, j$state),
        detail = cops_or_dash(d$detail, ""),
        channel = cops_or_dash(d$channel, ""),
        desired_version = cops_or_dash(d$desired_version, ""),
        created_at = cops_or_dash(d$created_at, j$created_at),
        dispatched_at = if (!is.na(d$dispatched_at %||% NA))
          d$dispatched_at else "",
        finished_at = if (!is.na(d$finished_at %||% NA))
          d$finished_at else "",
        done = done_now)))
      # Terminal transition releases the request control — the only honest
      # release under the request-correlated busy contract.
      if (isTRUE(done_now))
        cops_action_state("agent_update_node",
                          cops_action_state_for(d$state),
                          job_id = j$id)
    }
  })

  # Inline update-progress card inside the drawer's Agent actions card —
  # no modal; it stays visible while the tracked job runs and after it
  # settles.  With no live-tracked job it shows the asset's latest
  # non-terminal job (failed/unconfirmed history stays visible) — one
  # card either way, never a duplicate.
  output$agent_update_inline <- renderUI({
    j <- agent_update_job()
    if (!is.null(j) && identical(j$node, current_node())) {
      return(tagList(
        cops_agent_update_steps(j$state, cops_or_dash(j$detail, ""),
          job = list(job_id = j$id,
                     desired_version = j$desired_version,
                     channel = j$channel,
                     created_at = j$created_at,
                     dispatched_at = j$dispatched_at,
                     finished_at = j$finished_at)),
        if (identical(j$channel, "manual") && !isTRUE(j$done))
          cops_ds_alert(
            "API dispatch unreachable — manual install via install.sh --migrate in progress (agent migrates to the pip stack).",
            kind = "warn") else NULL,
        if (isTRUE(j$done)) NULL else
          p(class = "cops-muted", style = "margin-top:8px",
            shiny::icon("sync", class = "fa-spin"),
            " Tracking job ", j$id, " — updates every few seconds.")))
    }
    det <- tryCatch(cops_agent_for_node(current_node()),
                    error = function(e) NULL)
    if (is.null(det)) return(NULL)
    jobs <- tryCatch(cops_agent_update_jobs(det$asset$asset_id),
                     error = function(e) NULL)
    if (is.null(jobs) || !is.data.frame(jobs) || !nrow(jobs)) return(NULL)
    j <- as.list(jobs[1L, , drop = FALSE])
    st <- toupper(cops_or_dash(j$state, ""))
    if (!st %in% c("QUEUED", "DISPATCHED", "ACCEPTED", "DOWNLOADING",
                   "INSTALLING", "RESTARTING", "VERIFYING", "FAILED",
                   "UNCONFIRMED", "ROLLED_BACK")) return(NULL)
    cops_agent_update_steps(j$state, cops_or_dash(j$detail, ""), job = j)
  })

  # --- Agent self-removal (agent.uninstall) ----------------------------------
  # Browser-confirm nonce (same contract as update dispatch), then the
  # management dispatch POSTs /api/agent/uninstall to cops-updater :3837.
  # The node deletes itself — there is no completion callback; the UI
  # shows DISPATCHED + explains that the heartbeat going silent is the
  # terminal evidence.
  agent_uninstall_state <- reactiveVal(NULL)
  observeEvent(input$agent_uninstall_node, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "agent:manage",
                               session, session_token)) return()
    node <- current_node()
    det <- tryCatch(cops_agent_for_node(node), error = function(e) NULL)
    if (is.null(det)) {
      showNotification("No Target Agent registered for this node",
                       type = "error", duration = 5)
      return()
    }
    nonce <- cops_confirm_new_nonce()
    agent_uninstall_state(list(nonce = nonce, node = node))
    cops_browser_confirm(session,
      title = sprintf("Remove agent from %s?", node),
      message = paste0(
        "The node stops its agent services, uninstalls the agent and ",
        "updater packages, and deletes all enrollment credentials, ",
        "identity and runtime state. The node drops out of the fleet — ",
        "re-enroll later with the install command if needed."),
      confirm_label = "Remove agent",
      severity = "danger",
      details = list(Target = node,
                     Scope = "package + credentials + state"),
      confirm_id = "agent_uninstall_confirm",
      cancel_id = "agent_uninstall_cancel",
      request_id = nonce)
  })
  observeEvent(input$agent_uninstall_cancel, {
    agent_uninstall_state(NULL)
    cops_confirm_dismiss(session)
  })
  observeEvent(input$agent_uninstall_confirm, {
    staged <- agent_uninstall_state()
    if (is.null(staged) ||
        !cops_confirm_ok(input$agent_uninstall_confirm, staged$nonce))
      return()
    agent_uninstall_state(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "agent:manage",
                               session, session_token)) return()
    res <- cops_svc_agent_uninstall(
      staged$node, actor = cops_or_dash(session_user(), ""))
    if (isTRUE(res$ok)) {
      agent_uninstall_state(list(done = TRUE, node = staged$node,
                                 request_id = res$data$request_id))
    } else {
      showNotification(cops_or_dash(res$error$message,
                                    "uninstall dispatch failed"),
                       type = "error", duration = 7)
    }
  })
  output$agent_uninstall_inline <- renderUI({
    s <- agent_uninstall_state()
    if (is.null(s) || !isTRUE(s$done) ||
        !identical(s$node, current_node())) return(NULL)
    cops_ds_alert(paste0(
      "Removal dispatched (", s$request_id, ") — the node is stopping ",
      "its agent services and deleting its credentials and state. ",
      "Heartbeat silence is the completion signal."),
      kind = "info")
  })

  # Login-profile Activity and hypervisor VM lists load on demand — the
  # drawer must never block on a live agent call at open time.
  observeEvent(input$activity_load, {
    node <- current_node()
    det <- tryCatch(cops_agent_for_node(node), error = function(e) NULL)
    if (is.null(det)) return()
    actor <- cops_or_dash(session_user(), "")
    res <- cops_svc_agent_user_activity(det$asset$asset_id, actor)
    activity_data(if (isTRUE(res$ok)) res$data else
      list(error = res$error$message %||% "unavailable"))
  })
  activity_data <- reactiveVal(NULL)
  output$node_activity_body <- renderUI({
    if (is.null(activity_data())) {
      return(tagList(
        div(class = "cops-ds-empty",
          "Activity is fetched on demand from the node agent."),
        cops_action_button("activity_load", "Load Activity",
                     icon = icon("sync"), class = "btn btn-sm btn-default")))
    }
    d <- activity_data()
    if (!is.null(d$error)) return(cops_ds_alert(d$error, "warn"))
    cops_activity_body(d)
  })

  observeEvent(input$vms_load, {
    node <- current_node()
    det <- tryCatch(cops_agent_for_node(node), error = function(e) NULL)
    if (is.null(det)) return()
    actor <- cops_or_dash(session_user(), "")
    res <- cops_svc_vm_list(det$asset$asset_id, actor)
    vms_data(if (isTRUE(res$ok)) res$data else
      list(error = res$error$message %||% "unavailable"))
  })
  vms_data <- reactiveVal(NULL)
  output$node_vms_body <- renderUI({
    if (is.null(vms_data())) {
      return(tagList(
        div(class = "cops-ds-empty",
          "VM inventory is fetched on demand from the hypervisor agent."),
        cops_action_button("vms_load", "Load VMs",
                     icon = icon("sync"), class = "btn btn-sm btn-default")))
    }
    d <- vms_data()
    if (!is.null(d$error)) return(cops_ds_alert(d$error, "warn"))
    cops_vms_body(d)
  })

  observeEvent(input$cancel_action, {
    pending_action(NULL)
    # Always dismiss — if nothing was staged the pending_action(NULL)
    # transition is a no-op and the observer never fires, which would leave
    # a stale overlay on screen.
    cops_confirm_dismiss(session)
  })

  # The ONE confirm surface: pending_action stages the action server-side;
  # this observer renders it as a real overlay (dimmed backdrop — drawer
  # content never reflows and the drawer stays behind it).  Inline
  # confirmation cards are prohibited.  Cancel clears the staged action;
  # confirm echoes the staged nonce and consumes it in the
  # input$confirm_action observer, which drops the overlay via this same
  # pending_action(NULL) transition.
  observeEvent(pending_action(), {
    act <- pending_action()
    if (is.null(act)) {
      cops_confirm_dismiss(session)
      return(invisible(NULL))
    }
    # Fail closed: Time Machine mode was activated after the action was
    # staged — never show or execute a mutation under a historical view.
    # tm_return is the exempt type: it is the way OUT of historical mode.
    if (!identical(act$type, "tm_return") && cops_tm_blocked()) {
      pending_action(NULL)
      return(invisible(NULL))
    }
    node <- act$node
    if (act$type == "power") {
      labels <- c(on = "Power ON", off = "Power OFF", reset = "Reset",
                  cycle = "Power Cycle")
      plane <- if (isTRUE(act$oob)) "OOB (FreeIPMI)" else "BMC"
      desc <- switch(act$cmd,
        on = sprintf("Power ON %s?", node),
        off = sprintf("Power OFF %s? This will terminate any running OS.", node),
        reset = sprintf("Hard reset %s? Equivalent to pressing the reset button.", node),
        cycle = sprintf("Power cycle %s? The host will power off then on.", node))
      cops_browser_confirm(session,
        title = sprintf("%s — %s", labels[[act$cmd]], node),
        message = desc,
        confirm_label = labels[[act$cmd]],
        severity = if (act$cmd == "on") "warning" else "danger",
        request_id = act$nonce,
        details = list(
          Node = node,
          Plane = plane,
          Evidence = cops_or_dash(act$evidence_id, "staged")))
    } else if (act$type == "sel_clear") {
      # Transport-neutral: the unified SEL service clears through the agent
      # first and falls back to OOB only when the agent provably never
      # executed.  The operator confirms the operation, not the transport.
      cops_browser_confirm(session,
        title = sprintf("Clear SEL — %s", node),
        message = sprintf("Clear the SEL on %s?", node),
        confirm_label = "Clear SEL",
        severity = "danger",
        request_id = act$nonce,
        details = list(
          Node = node,
          Effect = "Erases the system event log",
          Transport = "FreeIPMI OOB first; legacy agent fallback"),
        body = p(class = "cops-muted",
                 "The action is journaled and audited."))
    } else if (act$type == "maint") {
      if (act$action == "drain") {
        reason <- cops_or_dash(input$drain_reason, "maintenance")
        cops_browser_confirm(session,
          title = sprintf("Drain %s", node),
          message = sprintf("Drain %s from Slurm scheduling?", node),
          confirm_label = "Drain",
          severity = "warning",
          request_id = act$nonce,
          details = list(Node = node, Reason = reason))
      } else {
        cops_browser_confirm(session,
          title = sprintf("Resume %s", node),
          message = sprintf("Resume %s to Slurm scheduling?", node),
          confirm_label = "Resume",
          severity = "warning",
          request_id = act$nonce,
          details = list(Node = node))
      }
    } else if (act$type == "job_cancel") {
      cops_browser_confirm(session,
        title = "Cancel job?",
        message = sprintf("Cancel job %s? Queued children are cancelled outright; in-flight work exits at the next chunk boundary — node-side work already committed is never killed.", act$job_id),
        confirm_label = "Cancel job",
        severity = "warning",
        request_id = act$nonce,
        details = list(Job = act$job_id))
    } else if (act$type == "job_retry") {
      cops_browser_confirm(session,
        title = "Retry job?",
        message = sprintf("Submit a fresh job retrying %s?", act$job_id),
        confirm_label = "Retry job",
        severity = "warning",
        request_id = act$nonce,
        details = list(Job = act$job_id))
    } else if (act$type == "install_retry") {
      cops_browser_confirm(session,
        title = "Re-arm install job?",
        message = sprintf("Re-arm install job %s with a fresh bootstrap token? Every previous token for the job is retired.", act$job_id),
        confirm_label = "Re-arm install",
        severity = "warning",
        request_id = act$nonce,
        details = list(Job = act$job_id))
    } else if (act$type == "inv_apply") {
      cops_browser_confirm(session,
        title = "Apply pasted inventory?",
        message = "Replace racks.csv with the pasted rows? This overwrites the physical inventory (the mutation path keeps a backup).",
        confirm_label = "Apply inventory",
        severity = "danger",
        request_id = act$nonce,
        details = list(Scope = "entire physical inventory + BMC map merge"))
    } else if (act$type == "inv_import") {
      cops_browser_confirm(session,
        title = "Import inventory bundle?",
        message = "Import replaces the active inventory with the uploaded bundle's records.",
        confirm_label = "Import bundle",
        severity = "danger",
        request_id = act$nonce,
        details = list(File = cops_or_dash(act$name, "uploaded bundle")))
    } else if (act$type == "snapshot_capture") {
      cops_browser_confirm(session,
        title = "Capture restore point?",
        message = "Record a compressed restore point of the current fleet observation in the background?",
        confirm_label = "Capture",
        severity = "warning",
        request_id = act$nonce)
    } else if (act$type == "profile_set") {
      cops_browser_confirm(session,
        title = sprintf("Set profile — %s", cops_or_dash(act$asset, "asset")),
        message = sprintf("Set profile '%s' on asset %s? The agent reconfigures and restarts; if unreachable the change applies on its next check-in.",
                          cops_or_dash(act$profile, ""), cops_or_dash(act$asset, "")),
        confirm_label = "Set profile",
        severity = "warning",
        request_id = act$nonce,
        details = list(Asset = cops_or_dash(act$asset, ""),
                       Profile = cops_or_dash(act$profile, "")))
    } else if (act$type == "report_regen") {
      cops_browser_confirm(session,
        title = "Regenerate reports?",
        message = "Regenerate the Data Center and Network reports in the background?",
        confirm_label = "Regenerate",
        severity = "warning",
        request_id = act$nonce)
    } else if (act$type == "tm_return") {
      cops_browser_confirm(session,
        title = "Return to live?",
        message = "Switch the COPS display source back to the live collection snapshot for every signed-in operator?",
        confirm_label = "Return to live",
        severity = "warning",
        request_id = act$nonce,
        tm_gate = FALSE)
    }
  }, ignoreInit = TRUE, ignoreNULL = FALSE)

  do_power <- function(act) {
    if (isTRUE(power_running())) {
      showNotification("A power action is already running for this session", type = "warning", duration = 4)
      return()
    }
    actor <- cops_or_dash(session_user(), "")
    decision <- cops_power_confirmation_validate(
      act, current_node = current_node(), actor = actor)
    node <- cops_or_dash(act$node, "")
    cmd <- cops_or_dash(act$cmd, "")
    if (!isTRUE(decision$allowed)) {
      power_result(list(ok = FALSE, output = decision$message,
                        interlock_reason = decision$reason))
      cops_audit_log("power_confirmation", target = node, reason = cmd,
                     result = paste0("denied:", decision$reason), actor = actor,
                     session_id = session_id, email = FALSE)
      return()
    }
    cops_audit_log("power_confirmation", target = node, reason = cmd,
                   result = "confirmed", actor = actor, session_id = session_id,
                   email = FALSE)

    power_running(TRUE)
    power_result(NULL)
    job_id <- cops_job_add("power", node,
      paste0(if (isTRUE(act$oob)) "OOB " else "", toupper(cmd)), actor = actor,
      idempotency_key = cops_job_idem_key(
        paste0(if (isTRUE(act$oob)) "oob.power." else "power.", cmd), node),
      control_id = cops_or_dash(act$source, ""))
    target_state <- switch(cmd, on = "on", off = "off", "on")
    showNotification(paste(toupper(cmd), "power queued for", node), type = "message", duration = 2)

    state <- new.env(parent = emptyenv())
    state$stage <- "send"
    state$cmd <- cmd
    state$node <- node
    state$actor <- actor
    state$job_id <- job_id
    state$target_state <- target_state
    state$attempt <- 1L
    state$current <- NULL
    state$job <- NULL
    state$oob <- isTRUE(act$oob)

    # Optimistic update: show the expected power state immediately; backend
    # snapshots collected after this action reconcile it (see
    # cops_merge_optimistic).
    opt_power <- switch(cmd, on = "on", off = "off", reset = "rebooting", "on")
    prev_power <- NULL
    snap0 <- isolate(raw_snapshot())
    skey0 <- if (!is.null(snap0) && is.list(snap0$nodes)) cops_resolve_node(node, snap0$nodes) else NULL
    if (!is.null(skey0)) {
      prev_power <- list(power_state = cops_or_dash(snap0$nodes[[skey0]]$bmc$power_state, ""),
                         power = cops_or_dash(snap0$nodes[[skey0]]$power, ""),
                         modes_label = if (is.list(snap0$nodes[[skey0]]$modes$power_state))
                           snap0$nodes[[skey0]]$modes$power_state$label else NULL)
      if (is.list(snap0$nodes[[skey0]]$bmc)) snap0$nodes[[skey0]]$bmc$power_state <- opt_power
      snap0$nodes[[skey0]]$power <- opt_power
      if (is.list(snap0$nodes[[skey0]]$modes$power_state)) {
        snap0$nodes[[skey0]]$modes$power_state$label <- opt_power
        snap0$nodes[[skey0]]$modes$power_state$status <- "ok"
      }
      raw_snapshot(snap0)
      maint_revision(isolate(maint_revision()) + 1L)
    }
    cops_mark_optimistic(node, "power",
                         values = list(power_state = opt_power, power = opt_power),
                         previous = prev_power)
    nd0 <- node_data()
    if (!is.null(nd0) && identical(current_node(), node)) {
      if (is.list(nd0$bmc)) nd0$bmc$power_state <- opt_power
      node_data(nd0)
    }
    cops_set_busy(node, "power", TRUE)

    power_step <- function() {
      if (identical(state$stage, "send")) {
        if (is.null(state$job)) {
          j <- cops_api_async_start(
            paste0(if (isTRUE(state$oob)) "oob-power-" else "power-",
                   state$cmd),
            state$node, "power", state$node, 30, state$actor)
          if (is.null(j)) {
            state$current <- list(ok = FALSE,
                                  output = "Failed to launch power request")
            state$stage <- "finish"
            power_step()
            return()
          }
          state$job <- j
          cops_later(power_step, 0.3)
          return()
        }
        r <- cops_api_async_result(state$job)
        if (is.null(r)) {
          cops_later(power_step, 0.5)
          return()
        }
        state$job <- NULL
        if (isTRUE(r$ok)) {
          state$current <- r
          wait_s <- switch(state$cmd, off = 12, reset = 10, cycle = 10, 2)
          cops_job_update(state$job_id, "running", 0.25,
                          paste0("waiting ", wait_s, "s before confirming..."))
          state$stage <- "wait"
          cops_later(power_step, wait_s)
          return()
        }
        if (state$attempt < 12L &&
            grepl("did not respond|timeout|pending|still processing",
                  r$output, ignore.case = TRUE)) {
          state$attempt <- state$attempt + 1L
          cops_job_update(state$job_id, "running", 0.1, "backend is slow; retrying...")
          cops_later(power_step, 5)
          return()
        }
        state$current <- r
        state$stage <- "finish"
        power_step()
        return()
      }
      if (identical(state$stage, "wait")) {
        state$stage <- "confirm"
        state$attempt <- 1L
        cops_job_update(state$job_id, "running", 0.3, "confirming power state...")
        cops_later(power_step, 0)
        return()
      }
      if (identical(state$stage, "confirm")) {
        max_poll <- 60L
        if (state$attempt > max_poll) {
          state$current <- list(
            ok = FALSE,
            output = paste0("Power state did not reach ", state$target_state,
                            " within the polling window. Last state: ",
                            cops_or_dash(state$current$state, "unknown")),
            state = cops_or_dash(state$current$state, "unknown"))
          state$stage <- "finish"
          power_step()
          return()
        }
        if (state$attempt > 1L) {
          if (is.null(state$job)) {
            j <- cops_api_async_start(
              if (isTRUE(state$oob)) "oob-power-stat" else "power-stat",
              state$node, "power", state$node, 10, state$actor)
            if (is.null(j)) {
              current <- list(ok = FALSE,
                              output = "Failed to launch status request")
            } else {
              state$job <- j
              cops_later(power_step, 0.3)
              return()
            }
          } else {
            res <- cops_api_async_result(state$job)
            if (is.null(res)) {
              cops_later(power_step, 0.5)
              return()
            }
            state$job <- NULL
            current <- res
          }
        } else {
          current <- state$current
        }
        if (!isTRUE(current$ok)) {
          cops_job_update(state$job_id, "running", 0.85,
                          "waiting for node to become accessible...")
          state$current <- current
          state$attempt <- state$attempt + 1L
          cops_later(power_step, 3)
          return()
        }
        pct <- 0.3 + 0.6 * (state$attempt / max_poll)
        cops_job_update(state$job_id, "running", pct,
                        paste0("state: ", current$state))
        if (identical(current$state, state$target_state)) {
          current$output <- paste0(toupper(state$cmd), " confirmed; power state is ", current$state)
          state$current <- current
          state$stage <- "finish"
          power_step()
          return()
        }
        if (identical(state$cmd, "reset") && state$attempt > 30L &&
            identical(current$state, "on")) {
          current$output <- paste0("Reset confirmed; power state is ", current$state)
          state$current <- current
          state$stage <- "finish"
          power_step()
          return()
        }
        state$current <- current
        state$attempt <- state$attempt + 1L
        cops_later(power_step, 3)
        return()
      }
      if (identical(state$stage, "finish")) {
        res <- state$current
        power_result(res)
        cops_job_update(state$job_id, if (isTRUE(res$ok)) "done" else "failed",
                        if (isTRUE(res$ok)) 1 else 0.95, res$output)
        cops_audit_log("power_result", target = state$node, reason = state$cmd,
                       result = if (isTRUE(res$ok)) "success" else "failed",
                       actor = state$actor, session_id = session_id, email = FALSE)
        power_running(FALSE)
        if (res$ok) {
          new_state <- cops_or_dash(res$state, if (state$cmd == "reset") "rebooting" else state$cmd)
          # Confirmed by the backend: keep the override so an older snapshot
          # cannot flicker the power label back to the pre-action value.
          cops_update_optimistic_values(state$node, "power",
                                        list(power_state = new_state, power = new_state))
          snap <- isolate(raw_snapshot())
          skey <- if (!is.null(snap) && is.list(snap$nodes)) cops_resolve_node(state$node, snap$nodes) else NULL
          if (!is.null(skey)) {
            if (is.list(snap$nodes[[skey]]$bmc)) snap$nodes[[skey]]$bmc$power_state <- new_state
            snap$nodes[[skey]]$power <- new_state
            if (is.list(snap$nodes[[skey]]$modes$power_state)) {
              snap$nodes[[skey]]$modes$power_state$label <- new_state
              snap$nodes[[skey]]$modes$power_state$status <- "ok"
            }
            raw_snapshot(snap)
            maint_revision(isolate(maint_revision()) + 1L)
          }
          nd <- isolate(node_data())
          if (!is.null(nd) && identical(isolate(current_node()), state$node)) {
            nd$bmc$power_state <- new_state
            node_data(nd)
          }
          cops_set_busy(state$node, "power", FALSE)
          if (isTRUE(cops_notify_rule("power_actions")$enabled)) {
            host_nd <- if (!is.null(skey)) snap$nodes[[skey]] else NULL
            prev_ov <- isolate(optimistic_states())[[state$node]]$power$previous
            tryCatch({
              ev <- cops_notify_event(
                event_type = "IPMI_POWER",
                category = "POWER",
                severity = "WARNING",
                status = "OPEN",
                summary = paste0("Power ", state$cmd, " on ", cops_or_dash(host_nd$hostname, state$node)),
                details = cops_or_dash(res$output, ""),
                hostname = cops_or_dash(host_nd$hostname, state$node),
                cluster = cops_or_dash(host_nd$cluster, ""),
                component = "IPMI",
                previous_value = cops_or_dash(prev_ov$power_state, "unknown"),
                current_value = new_state,
                recommendation = "Verify node power state before further action.",
                snapshot_timestamp = format(Sys.time(), "%Y-%m-%d %H:%M:%S %Z")
              )
              cops_notify_queue_event(ev)
              cops_notify_process_outbox(limit = 5)
            }, error = function(e) {
              cops_notify_log("power notify failed: ", conditionMessage(e))
            })
          }
        } else {
          # The command never took effect — silently restore the pre-action
          # power label and unfreeze the controls.
          cops_revert_optimistic(state$node, "power")
        }
      }
    }
    cops_later(power_step, 0)
  }

  do_maintain <- function(act) {
    if (isTRUE(maint_running())) {
      showNotification("A maintenance action is already running for this session", type = "warning", duration = 4)
      return()
    }
    action <- act$action
    node <- act$node
    actor <- cops_or_dash(session_user(), "")
    if (!identical(node, current_node()) ||
        !identical(as.character(act$requested_by), actor)) {
      maint_result(list(ok = FALSE, output = "Selected node or session changed; action cancelled"))
      return()
    }
    if (cops_is_head_node(node)) {
      maint_result(list(ok = FALSE, output = "Drain/resume is not permitted for head nodes"))
      return()
    }
    cops_audit_log("slurm_maintain", target = node, reason = action,
                  result = "initiated", actor = actor,
                  session_id = session_id, email = FALSE)
    reason <- if (action == "drain") {
      r <- cops_validate_drain_reason(cops_or_dash(input$drain_reason, ""))
      if (is.null(r)) {
        maint_result(list(ok = FALSE, output = "Drain reason contains invalid characters."))
        return()
      }
      if (!nzchar(r)) "maintenance" else r
    } else {
      ""
    }

    data <- cops_cache_read_live()
    key <- if (!is.null(data) && is.list(data$nodes)) cops_resolve_node(node, data$nodes) else NULL
    if (is.null(key)) {
      maint_result(list(ok = FALSE, output = "Node not in trusted inventory"))
      return()
    }
    raw_cluster <- cops_or_dash(data$nodes[[key]]$cluster, "")
    cluster <- cops_cluster_internal(raw_cluster)
    if (is.null(cluster)) {
      maint_result(list(ok = FALSE, output = sprintf("Cluster '%s' has no known Slurm head host",
                                                     if (nzchar(raw_cluster)) raw_cluster else "unknown")))
      return()
    }

    maint_running(TRUE)
    maint_result(NULL)
    job_id <- cops_job_add("slurm", node, toupper(action), actor = actor,
      idempotency_key = cops_job_idem_key(paste0("slurm.", action), node),
      control_id = cops_or_dash(act$source, ""))
    target_drain <- action == "drain"
    showNotification(paste(toupper(action), "Slurm queued for", node), type = "message", duration = 2)

    state <- new.env(parent = emptyenv())
    state$stage <- "precheck"
    state$action <- action
    state$node <- node
    state$key <- key
    state$cluster <- cluster
    state$actor <- actor
    state$reason <- reason
    state$job_id <- job_id
    state$target_drain <- target_drain
    state$attempt <- 1L
    state$r <- NULL
    state$job <- NULL

    # Optimistic update: switch the visible Slurm label to the expected state
    # now. cops_merge_optimistic() keeps it until a backend snapshot collected
    # after this action arrives.
    opt_state <- if (target_drain) "DRAINING" else "IDLE"
    prev_slurm <- NULL
    snap0 <- isolate(raw_snapshot())
    skey0 <- if (!is.null(snap0) && is.list(snap0$nodes)) cops_resolve_node(node, snap0$nodes) else NULL
    if (!is.null(skey0) && is.list(snap0$nodes[[skey0]]$slurm)) {
      prev_slurm <- snap0$nodes[[skey0]]$slurm[c("state", "state_base", "state_flags", "reason")]
      prev_slurm$modes_label <- if (is.list(snap0$nodes[[skey0]]$modes$slurm))
        snap0$nodes[[skey0]]$modes$slurm$label else NULL
      snap0$nodes[[skey0]]$slurm$state <- opt_state
      snap0$nodes[[skey0]]$slurm$state_base <- opt_state
      snap0$nodes[[skey0]]$slurm$state_flags <- character(0)
      snap0$nodes[[skey0]]$slurm$reason <- if (target_drain) reason else ""
      if (is.list(snap0$nodes[[skey0]]$modes$slurm)) {
        snap0$nodes[[skey0]]$modes$slurm$label <- opt_state
        snap0$nodes[[skey0]]$modes$slurm$status <- "ok"
      }
      raw_snapshot(snap0)
      maint_revision(isolate(maint_revision()) + 1L)
    }
    cops_mark_optimistic(node, "slurm",
                         values = list(state = opt_state, state_base = opt_state,
                                       state_flags = character(0),
                                       reason = if (target_drain) reason else ""),
                         previous = prev_slurm)
    nd0 <- node_data()
    if (!is.null(nd0) && identical(current_node(), node)) {
      if (is.list(nd0$slurm)) {
        nd0$slurm$state <- tolower(opt_state)
        nd0$slurm$state_base <- opt_state
        nd0$slurm$state_flags <- character(0)
        if (target_drain) nd0$slurm$reason <- reason
      }
      node_data(nd0)
    }
    cops_set_busy(node, "slurm", TRUE)

    maintain_step <- function() {
      if (identical(state$stage, "precheck")) {
        if (is.null(state$job)) {
          s <- cops_slurm_confirm_state_start(state$key)
          if (!isTRUE(s$started)) {
            current <- s$result
          } else {
            state$job <- s
            cops_later(maintain_step, 0.3)
            return()
          }
        } else {
          current <- cops_slurm_confirm_state_finish(state$job)
          if (is.null(current)) {
            cops_later(maintain_step, 0.5)
            return()
          }
          state$job <- NULL
        }
        if (isTRUE(current$ok)) {
          is_drain <- current$state %in% c("DRAIN", "DRAINED", "DRAINING") ||
                      any(grepl("DRAIN", as.character(current$state_flags)))
          if (state$action == "drain" && is_drain) {
            state$r <- list(ok = FALSE, output = paste0(current$output, " - already drained"))
            state$stage <- "finish"
            maintain_step()
            return()
          }
          if (state$action == "resume" && !is_drain) {
            state$r <- list(ok = FALSE, output = paste0(current$output, " - already resumed"))
            state$stage <- "finish"
            maintain_step()
            return()
          }
        }
        state$stage <- "send"
        state$attempt <- 1L
        cops_job_update(state$job_id, "running", 0.2, "contacting head node...")
        cops_later(maintain_step, 0)
        return()
      }
      if (identical(state$stage, "send")) {
        if (is.null(state$job)) {
          r <- cops_svc_slurm_action_begin(state$cluster, state$key,
                                           state$action, state$reason,
                                           state$actor)
          if (!isTRUE(r$ok)) {
            state$r <- r
            state$stage <- "finish"
            maintain_step()
            return()
          }
          state$job <- r
          cops_later(maintain_step, 0.3)
          return()
        }
        r <- cops_svc_slurm_action_finish(state$job, state$key, state$action,
                                          state$actor)
        if (is.null(r)) {
          cops_later(maintain_step, 0.5)
          return()
        }
        state$job <- NULL
        if (isTRUE(r$ok)) {
          state$r <- r
          state$stage <- "confirm"
          state$attempt <- 1L
          cops_job_update(state$job_id, "running", 0.4, "checking Slurm state...")
          cops_later(maintain_step, 0)
          return()
        }
        if (state$attempt < 12L &&
            grepl("did not respond|timeout|pending|still processing",
                  cops_or_dash(r$output, ""), ignore.case = TRUE)) {
          state$attempt <- state$attempt + 1L
          cops_job_update(state$job_id, "running", 0.25, "head node is slow; retrying...")
          cops_later(maintain_step, 5)
          return()
        }
        state$r <- r
        state$stage <- "finish"
        maintain_step()
        return()
      }
      if (identical(state$stage, "confirm")) {
        max_poll <- 60L
        if (state$attempt > max_poll) {
          state$r <- list(ok = FALSE,
                          output = paste0("Slurm state did not reach ",
                                          if (state$target_drain) "DRAINED" else "IDLE/RESUMED",
                                          " within the polling window"))
          state$stage <- "finish"
          maintain_step()
          return()
        }
        if (is.null(state$job)) {
          s <- cops_slurm_confirm_state_start(state$key)
          if (!isTRUE(s$started)) {
            confirm <- s$result
          } else {
            state$job <- s
            cops_later(maintain_step, 0.3)
            return()
          }
        } else {
          confirm <- cops_slurm_confirm_state_finish(state$job)
          if (is.null(confirm)) {
            cops_later(maintain_step, 0.5)
            return()
          }
          state$job <- NULL
        }
        if (isTRUE(confirm$ok)) {
          is_drain <- confirm$state %in% c("DRAIN", "DRAINED", "DRAINING") ||
                      any(grepl("DRAIN", as.character(confirm$state_flags)))
          reached <- (state$target_drain && is_drain) || (!state$target_drain && !is_drain)
          pct <- 0.4 + 0.55 * (state$attempt / max_poll)
          cops_job_update(state$job_id, "running", pct,
                          paste0("state: ", cops_or_dash(confirm$state, "unknown")))
          if (reached) {
            state$r <- confirm
            state$r$state <- confirm$state
            state$r$state_flags <- confirm$state_flags
            state$r$reason <- confirm$reason
            state$r$output <- paste0(confirm$output,
                                     if (nzchar(confirm$reason)) paste0(" (", confirm$reason, ")") else "")
            state$stage <- "finish"
            maintain_step()
            return()
          }
        } else {
          cops_job_update(state$job_id, "running", 0.85, "waiting for node")
        }
        if (state$attempt == max_poll) {
          state$r <- list(ok = FALSE,
                          output = paste0("Slurm state did not reach ",
                                          if (state$target_drain) "DRAINED" else "IDLE/RESUMED",
                                          " within the polling window"))
          state$stage <- "finish"
          maintain_step()
          return()
        }
        state$attempt <- state$attempt + 1L
        cops_later(maintain_step, 3)
        return()
      }
      if (identical(state$stage, "finish")) {
        res <- if (is.null(state$r)) list(ok = FALSE, output = "Maintenance action did not produce a result") else state$r
        maint_result(res)
        cops_job_update(state$job_id, if (isTRUE(res$ok)) "done" else "failed",
                        if (isTRUE(res$ok)) 1 else 0.95, res$output)
        cops_audit_log("slurm_maintain", target = state$node, reason = state$action,
                       result = if (isTRUE(res$ok)) "success" else "failed",
                       actor = state$actor, session_id = session_id, email = FALSE)
        if (res$ok) {
          new_state <- tolower(cops_or_dash(res$state, if (state$action == "drain") "drain" else "idle"))
          new_state_upper <- toupper(new_state)
          confirmed_flags <- if (!is.null(res$state_flags) && length(res$state_flags) > 0L) as.character(res$state_flags) else character(0)
          confirmed_reason <- if (state$action == "drain") state$reason else cops_or_dash(res$reason, "")
          # Backend confirmed the change: keep the override with the confirmed
          # values so an older snapshot cannot flicker the label back.
          cops_update_optimistic_values(state$node, "slurm",
                                        list(state = new_state_upper,
                                             state_base = new_state_upper,
                                             state_flags = confirmed_flags,
                                             reason = confirmed_reason))
          snap <- isolate(raw_snapshot())
          skey <- if (!is.null(snap) && is.list(snap$nodes)) cops_resolve_node(state$node, snap$nodes) else NULL
          if (!is.null(skey) && is.list(snap$nodes[[skey]]$slurm)) {
            snap$nodes[[skey]]$slurm$state <- new_state_upper
            snap$nodes[[skey]]$slurm$state_base <- new_state_upper
            snap$nodes[[skey]]$slurm$state_flags <- confirmed_flags
            snap$nodes[[skey]]$slurm$reason <- confirmed_reason
            if (is.list(snap$nodes[[skey]]$modes$slurm)) {
              snap$nodes[[skey]]$modes$slurm$label <- new_state_upper
              snap$nodes[[skey]]$modes$slurm$status <- "ok"
            }
            raw_snapshot(snap)
            snapshot_hash(cops_cache_content_id())
            maint_revision(isolate(maint_revision()) + 1L)
          }
          nd <- isolate(node_data())
          if (!is.null(nd) && identical(isolate(current_node()), state$node)) {
            nd$slurm$state <- new_state
            node_data(nd)
          }
          cops_set_busy(state$node, "slurm", FALSE)
          if (isTRUE(cops_notify_rule("maintenance_actions")$enabled)) {
            host_nd <- if (!is.null(skey)) snap$nodes[[skey]] else NULL
            prev_ov <- isolate(optimistic_states())[[state$node]]$slurm$previous
            new_state <- toupper(state$action)
            tryCatch({
              ev <- cops_notify_event(
                event_type = "SLURM_MAINTAIN",
                category = "MAINT",
                severity = if (state$action == "drain") "WARNING" else "INFO",
                status = "OPEN",
                summary = paste0(cops_or_dash(host_nd$hostname, state$node), " ",
                  switch(state$action, drain = "drained", resume = "resumed", paste0(state$action, "ed"))),
                details = state$reason,
                hostname = cops_or_dash(host_nd$hostname, state$node),
                cluster = cops_or_dash(host_nd$cluster, ""),
                previous_value = cops_or_dash(prev_ov$state, ""),
                current_value = new_state,
                recommendation = if (state$action == "drain") "Review Slurm state and drain reason." else "Node has resumed scheduling.",
                snapshot_timestamp = format(Sys.time(), "%Y-%m-%d %H:%M:%S %Z")
              )
              cops_notify_queue_event(ev)
              cops_notify_process_outbox(limit = 5)
            }, error = function(e) {
              cops_notify_log("maintenance notify failed: ", conditionMessage(e))
            })
          }
        } else {
          # The action never took effect — silently restore the pre-action
          # backend values and unfreeze the controls.
          cops_revert_optimistic(state$node, "slurm")
        }
        maint_running(FALSE)
      }
    }
    cops_later(maintain_step, 0)
  }

  # --- SOL console handlers -------------------------------------------------

  # Node changes never auto-attach to a tmux pane. A prior operator's SOL
  # output is sensitive and requires a newly authenticated, session-bound
  # console grant.
  observeEvent(current_node(), {
    sol_connected(FALSE)
    sol_error(NULL)
    sol_already_active(FALSE)
    oob_stat_result(NULL)
  }, ignoreNULL = TRUE, ignoreInit = TRUE)

  output$sol_console_ui <- renderUI({
    req(session_capability_cached("sol:interactive"))
    if (!isTRUE(sol_connected())) {
      if (!is.null(sol_error())) {
        tagList(
          div(class = "cops-error", style = "margin-top:8px;",
              icon("exclamation-triangle"), " ", sol_error()),
          if (isTRUE(sol_already_active()))
            div(style = "margin-top:6px;",
              cops_action_button("oob_sol_deactivate",
                                 "Deactivate existing SOL session",
                                 class = "btn btn-sm btn-warning"))
            else NULL)
      } else {
        NULL
      }
    } else {
      div(class = "cops-sol-status",
        cops_pill("CONNECTED", "good"),
        cops_action_button("sol_disconnect", "Disconnect",
                     class = "btn btn-sm btn-danger"))
    }
  })

  # --- OOB control plane handlers (FreeIPMI provider) ----------------------
  # Every observer below is an explicit operator action: capability-gated at
  # the Shiny boundary, re-authorized at the API boundary, and re-checked in
  # the collector subprocess.  None of them run without a click.

  observeEvent(input$oob_power_stat, {
    if (!cops_guard_capability(authenticated, session_user, "oob:power:status",
                               session, session_token)) return()
    node <- current_node()
    if (is.null(node) || !is.null(oob_stat_job())) return()
    job <- cops_oob_power_stat_async_start(
      node, actor = cops_or_dash(session_user(), ""))
    if (is.null(job)) {
      oob_stat_result(list(ok = FALSE, output = "Could not launch OOB power status"))
      return()
    }
    oob_stat_result(NULL)
    oob_stat_job(job)
    # Busy-contract correlation: keep the request control disabled until the
    # background status job reports terminal below.
    cops_action_state("oob_power_stat", "busy")
  })

  observe({
    invalidateLater(1000, session)
    job <- oob_stat_job()
    if (is.null(job)) return()
    check <- cops_sel_async_check(job)
    if (isTRUE(check$running)) return()
    oob_stat_job(NULL)
    parsed <- cops_oob_async_parse(check)
    oob_stat_result(parsed)
    cops_action_state("oob_power_stat",
                      if (isTRUE(parsed$ok)) "done" else "failed",
                      message = cops_or_dash(parsed$error$message, ""))
    unlink(c(job$out, job$err, job$pidfile))
  })

  observeEvent(input$oob_power_on,    { stage_power_action("on",    oob = TRUE) })
  observeEvent(input$oob_power_off,   { stage_power_action("off",   oob = TRUE) })
  observeEvent(input$oob_power_reset, { stage_power_action("reset", oob = TRUE) })
  observeEvent(input$oob_power_cycle, { stage_power_action("cycle", oob = TRUE) })

  # OPEN BMC — embedded BMC web console (console_type "bmc_web"):
  # Xvfb + Chromium kiosk at https://<verified-bmc>/ exported through
  # x11vnc/websockify into the shared noVNC popup.  The operator stays inside
  # COPS — no unmanaged browser tab, no credentials in the URL.
  launch_embedded_console <- function(node, console_type, capability) {
    if (!cops_guard_capability(authenticated, session_user, capability,
                               session, session_token)) return(invisible(FALSE))
    res <- tryCatch(cops_svc_console_start(node, console_type,
                                          actor = session_user(),
                                          auth_session = session_token()),
                    error = function(e) list(error = conditionMessage(e)))
    if (!is.null(res$error)) {
      showNotification(res$error, type = "error", duration = 5)
      return(invisible(FALSE))
    }
    track_console_grant(res)
    session$sendCustomMessage("open_console_window",
                              list(url = res$viewer_url, session_id = res$session_id,
                                   node = res$node, console_type = res$console_type,
                                   console_label = res$console_label))
    cops_audit_log(paste0("console_", res$console_type, "_open"),
                  target = res$node, result = "initiated",
                  reason = res$session_id,
                  actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
    invisible(TRUE)
  }

  observeEvent(input$oob_bmc_open, {
    node <- current_node()
    if (is.null(node)) return()
    launch_embedded_console(node, "bmc_web", "bmc:web:open")
  })

  # Canonical BMC assignment from the node drawer OOB card (schema v16).
  # The inline input posts through cops_asset_bmc_assign() — the service
  # re-checks asset:bmc:manage, normalizes, collision-checks and audits.
  observeEvent(input$oob_bmc_assign_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user,
                               "asset:bmc:manage", session,
                               session_token)) return()
    node <- current_node()
    if (is.null(node)) return()
    det <- tryCatch(cops_agent_for_node(node), error = function(e) NULL)
    aid <- cops_or_dash(det$asset$asset_id, "")
    if (!nzchar(aid)) {
      det <- tryCatch(cops_resolve_asset(node), error = function(e) NULL)
      aid <- cops_or_dash(det$asset$asset_id, "")
    }
    if (!nzchar(aid)) {
      showNotification("No registry asset bound to this node",
                       type = "error", duration = 5)
      return()
    }
    res <- tryCatch(cops_asset_bmc_assign(
      aid, input$oob_bmc_assign_ip,
      actor = cops_or_dash(session_user(), "operator")),
      error = function(e) list(ok = FALSE, error = conditionMessage(e)))
    if (!isTRUE(res$ok)) {
      showNotification(cops_or_dash(res$error, "BMC assignment failed"),
                       type = "error", duration = 8)
      return()
    }
    showNotification(sprintf("BMC %s %s",
      if (nzchar(cops_or_dash(res$bmc_ip, ""))) res$bmc_ip
      else "assignment cleared",
      if (isTRUE(res$verified)) "(verified by agent)" else ""),
      type = "message", duration = 5)
    inv_table_trigger(inv_table_trigger() + 1L)
  }, ignoreInit = TRUE)

  # VNC CONSOLE — distinct console_type "vnc" through the native-VNC path
  # (cops_console_start_vnc): a real VNC client on the management host, NOT
  # the Chromium BMC-web session.  Requires the explicit VNC capability; a
  # verified BMC address alone never claims VNC support and an
  # unconfigured asset fails with vnc_not_configured rather than silently
  # degrading to bmc_web.
  observeEvent(input$oob_vnc_console, {
    node <- current_node()
    if (is.null(node)) return()
    launch_embedded_console(node, "vnc", "bmc:vnc:open")
  })

  # Deprecated input ids — legacy sessions may still carry them.  "kvm"
  # resolves to the canonical VNC console (never bmc_web); "idrac" maps to
  # the canonical BMC web console.  No external-URL path remains.
  observeEvent(input$oob_idrac_open, {
    node <- current_node()
    if (is.null(node)) return()
    launch_embedded_console(node, "bmc_web", "bmc:web:open")
  })

  observeEvent(input$oob_kvm_console, {
    node <- current_node()
    if (is.null(node)) return()
    launch_embedded_console(node, "kvm", "bmc:vnc:open")
  })

  observeEvent(input$oob_kvm_open, {
    node <- current_node()
    if (is.null(node)) return()
    launch_embedded_console(node, "kvm", "bmc:vnc:open")
  })

  # VNC paste — the console popup's Shift+Insert / PASTE TEXT sends
  # {session_id, text, seq} through this authenticated Shiny session.  The
  # service re-validates session ownership/type and injects keystrokes into
  # the session's own Xvfb VNC viewer via xdotool.  The text is ephemeral:
  # never journaled, audited (byte count only), or echoed back — the popup
  # only receives a status string.
  observeEvent(input$console_vnc_paste, {
    req <- input$console_vnc_paste
    if (!is.list(req)) return()
    sid <- cops_or_dash(as.character(req$session_id)[1L], "")
    if (!nzchar(sid)) return()
    if (!cops_guard_capability(authenticated, session_user, "bmc:vnc:open",
                               session, session_token)) return()
    res <- cops_svc_console_paste(sid, req$text,
                                  actor = cops_or_dash(session_user(), ""),
                                  auth_session = session_token())
    msg <- if (isTRUE(res$ok)) {
      sprintf("Pasted %s characters",
              format(as.integer(res$data$chars %||% res$data$bytes),
                     big.mark = ",", scientific = FALSE))
    } else {
      switch(cops_or_dash(res$error$status, ""),
        console_session_expired   = "Console session expired",
        console_session_forbidden = "Console session expired",
        console_session_closed    = "Console session expired",
        paste_too_large           = "Paste too large",
        paste_busy                = "Paste busy",
        paste_tool_missing        = "Paste unavailable — keystroke tool missing on server",
        console_window_unavailable = "VNC window unavailable",
        cops_or_dash(res$error$message, "Paste failed"))
    }
    session$sendCustomMessage("console_paste_result",
      list(session_id = sid, ok = isTRUE(res$ok), message = msg))
  })

  observeEvent(input$oob_sol_deactivate, {
    if (!cops_guard_capability(authenticated, session_user, "oob:sol:open",
                               session, session_token)) return()
    node <- current_node()
    if (is.null(node)) return()
    res <- cops_oob_sol_deactivate(node,
                                   actor = cops_or_dash(session_user(), ""))
    if (isTRUE(res$ok)) {
      sol_error(NULL)
      sol_already_active(FALSE)
      showNotification("Existing SOL session deactivated — reconnect to open yours",
                       type = "message", duration = 5)
    } else {
      showNotification(cops_or_dash(res$error$message,
                                    "SOL deactivate failed"),
                       type = "error", duration = 6)
    }
  })

  output$oob_action_output <- renderUI({
    res <- oob_stat_result()
    if (is.null(res)) return(NULL)
    cls <- if (isTRUE(res$ok)) "good" else "bad"
    txt <- if (isTRUE(res$ok)) {
      sprintf("Chassis power: %s",
              toupper(cops_or_dash(res$state, res$output)))
    } else {
      cops_or_dash(res$output, res$error$message)
    }
    div(class = paste("cops-ds-alert", cls), txt)
  })

  # --- Detached terminal pop-up window (Proxmox-style) ---------------------
  #
  # The "Open Terminal Window" button opens a separate browser window that
  # displays the SOL console outside the main dashboard.  The parent Shiny
  # session remains the owner of the tmux session and sends captures to the
  # pop-up via a custom message.  The pop-up sends keyboard input back via
  # Shiny input values (sol_popup_send, sol_popup_key, sol_popup_disconnect).

  observeEvent(input$sol_open_window, {
    if (!cops_guard_capability(authenticated, session_user, "sol:interactive", session,
                               session_token)) return()
    node <- current_node()
    if (is.null(node)) {
      showNotification("No node selected", type = "error", duration = 3)
      return()
    }
    res <- tryCatch(cops_svc_console_start(node, "sol", actor = session_user(),
                                          auth_session = session_token()),
                    error = function(e) list(error = conditionMessage(e)))
    if (!is.null(res$error)) {
      sol_error(res$error)
      sol_already_active(grepl("already active", res$error,
                               ignore.case = TRUE))
      showNotification(res$error, type = "error", duration = 5)
      return()
    }
    sol_error(NULL)
    sol_already_active(FALSE)
    sol_connected(TRUE)
    track_console_grant(res)
    session$sendCustomMessage("open_console_window", list(url = res$viewer_url, session_id = res$session_id, node = res$node, console_type = res$console_type))
    cops_audit_log("sol_open", target = res$node, result = "initiated",
                  reason = res$session_id, actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
  })

  # Stream tmux captures to the pop-up window while connected.
  observe({
    sol_timer()
    if (!isTRUE(sol_connected())) return()
    if (!cops_capability_allowed(authenticated, session_user, "sol:interactive",
                                 session_token)) {
      sol_connected(FALSE)
      session$sendCustomMessage("sol_close_window", "")
      return()
    }
    node <- current_node()
    if (is.null(node)) return()
    text <- cops_sol_capture(node)
    if (!is.null(text)) {
      session$sendCustomMessage("sol_update", text)
    }
  })

  # Handle input from the pop-up window: text send.
  # The pop-up appends |seq so Shiny detects repeated sends.
  observeEvent(input$sol_popup_send, {
    if (!cops_guard_capability(authenticated, session_user, "sol:interactive", session,
                               session_token)) return()
    raw <- cops_or_dash(input$sol_popup_send, "")
    if (!nzchar(raw)) return()
    txt <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(txt)) return()
    cops_sol_send(current_node(), txt, literal = TRUE)
  })

  # Handle input from the pop-up window: special keys.
  # The pop-up appends a unique sequence number (separated by |) so
  # that Shiny detects repeated identical keystrokes.  Strip it before use.
  observeEvent(input$sol_popup_key, {
    if (!cops_guard_capability(authenticated, session_user, "sol:interactive", session,
                               session_token)) return()
    raw <- cops_or_dash(input$sol_popup_key, "")
    if (!nzchar(raw)) return()
    key <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(key)) return()
    literal <- key %in% c("~.")
    cops_sol_send(current_node(), key, literal = literal)
  })

  # Handle power-control requests from the SOL console window. The pop-up now
  # performs its own window.confirm, so this executes the staged action directly
  # without waiting for a dashboard confirmation box.
  observeEvent(input$sol_popup_power, {
    raw <- cops_or_dash(input$sol_popup_power, "")
    if (!nzchar(raw)) return()
    if (!cops_guard_capability(authenticated, session_user, "bmc:power", session,
                               session_token)) return()
    cmd <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(cmd)) return()
    if (cmd %in% c("on", "off", "reset")) {
      actor <- cops_or_dash(session_user(), "")
      node <- current_node()
      staged <- cops_power_confirmation_create(node, cmd, actor = actor)
      if (!isTRUE(staged$allowed)) {
        showNotification(staged$message, type = "error", duration = 6)
        return()
      }
      do_power(staged)
    }
  })

  # Handle input from the pop-up window: disconnect
  observeEvent(input$sol_popup_disconnect, {
    if (!cops_guard_capability(authenticated, session_user, "sol:interactive", session,
                               session_token)) return()
    node <- current_node()
    cops_audit_log("sol_disconnect", target = cops_or_dash(node, ""),
                  result = "initiated", actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
    sol_error(NULL)
    tryCatch(cops_sol_stop(node), error = function(e) {
      cops_audit_log("sol_disconnect", target = cops_or_dash(node, ""),
                    result = paste("failed", conditionMessage(e)),
                    actor = "system", session_id = session_id)
      sol_error(conditionMessage(e))
    })
    cops_console_remove_by_node_and_type(node, "sol")
    sol_connected(FALSE)
    session$sendCustomMessage("sol_close_window", "")
  })

  observeEvent(input$sol_disconnect, {
    if (!cops_guard_capability(authenticated, session_user, "sol:interactive", session,
                               session_token)) return()
    node <- current_node()
    cops_audit_log("sol_disconnect", target = cops_or_dash(node, ""),
                  result = "initiated", actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
    sol_error(NULL)
    tryCatch(cops_sol_stop(node), error = function(e) {
      cops_audit_log("sol_disconnect", target = cops_or_dash(node, ""),
                    result = paste("failed", conditionMessage(e)),
                    actor = "system", session_id = session_id)
      sol_error(conditionMessage(e))
    })
    cops_console_remove_by_node_and_type(node, "sol")
    sol_connected(FALSE)
    session$sendCustomMessage("sol_close_window", "")
  })

  # --- noVNC / embedded BMC console -----------------------------------------
  # Deprecated ids (open_kvm/open_idrac, kvm/idrac console types) are kept
  # live as aliases — they all resolve to the generic "bmc" console type.

  # --- Console pop-up toolbar: power and disconnect -------------------------
  # The console pop-up already confirmed with window.confirm; execute directly.
  observeEvent(input$console_popup_power, {
    parts <- strsplit(as.character(input$console_popup_power), "\\|", fixed = FALSE)[[1]]
    if (length(parts) < 3) {
      showNotification("Invalid console power request", type = "error", duration = 3)
      return()
    }
    node <- parts[1]
    cmd <- parts[2]
    ctype <- parts[3]
    if (!ctype %in% c("bmc_web", "bmc", "vnc", "kvm", "idrac") ||
        !cmd %in% c("on", "off", "reset")) {
      showNotification("Invalid console power request", type = "error", duration = 3)
      return()
    }
    if (!cops_guard_capability(authenticated, session_user, "bmc:power", session,
                               session_token)) return()
    actor <- cops_or_dash(session_user(), "")
    staged <- cops_power_confirmation_create(node, cmd, actor = actor)
    if (!isTRUE(staged$allowed)) {
      showNotification(staged$message, type = "error", duration = 6)
      return()
    }
    do_power(staged)
  })

  observeEvent(input$console_popup_disconnect, {
    parts <- strsplit(as.character(input$console_popup_disconnect), "\\|", fixed = FALSE)[[1]]
    if (length(parts) < 2) {
      showNotification("Invalid disconnect request", type = "error", duration = 3)
      return()
    }
    node <- parts[1]
    ctype <- parts[2]
    capability <- switch(ctype, sol = "sol:interactive", ssh = "ssh:interactive",
                         bmc_web = "bmc:console", vnc = "bmc:vnc:open",
                         kvm = "bmc:vnc:open",
                         bmc = "bmc:console", idrac = "bmc:console", "")
    if (!nzchar(capability) ||
        !cops_guard_capability(authenticated, session_user, capability, session,
                               session_token)) return()
    res <- tryCatch(cops_console_remove_by_node_and_type(node, ctype),
                    error = function(e) conditionMessage(e))
    if (is.character(res)) {
      showNotification(res, type = "error", duration = 5)
    } else {
      showNotification("Disconnected", type = "default", duration = 3)
    }
    cops_audit_log("console_disconnect", target = node, result = "initiated",
                  reason = ctype, actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
  })

  # --- SSH Terminal (detached pop-up, same pattern as SOL) ------------------

  ssh_term_connected <- reactiveVal(FALSE)
  ssh_term_timer <- reactiveTimer(500)

  cops_clear_sensitive_session_state <- function() {
    cops_telemetry_stop()
    capture_proc <- tryCatch(isolate(node_snapshot_capture_proc()), error = function(e) NULL)
    if (!is.null(capture_proc)) {
      tryCatch({
        if (capture_proc$is_alive()) capture_proc$kill()
        capture_proc$wait(0.5)
      }, error = function(e) NULL)
    }
    node_snapshot_capture_proc(NULL)

    grants <- isolate(console_grants())
    for (grant in grants) {
      if (identical(cops_or_dash(grant$console_type, ""), "sol")) {
        tryCatch(cops_sol_stop(grant$node), error = function(e) NULL)
      }
      tryCatch(cops_console_stop(grant$session_id), error = function(e) NULL)
    }
    console_grants(list())

    sol_connected(FALSE)
    sol_already_active(FALSE)
    ssh_term_connected(FALSE)
    current_node(NULL)
    node_data(NULL)
    node_data_hash("")
    sel_data(NULL)
    sel_loading(FALSE)
    sel_job(NULL)
    sel_clear_job(NULL)
    oob_stat_job(NULL)
    oob_stat_result(NULL)
    node_refresh_job(NULL)
    topo_selected(NULL)
    topo_telemetry(NULL)
    node_history_zoom_metric(NULL)
    node_history_zoom_data(NULL)
    network_flow_node_target(NULL)
    pending_action(NULL)
    power_result(NULL)
    maint_result(NULL)
    session$sendCustomMessage("sol_close_window", "")
    session$sendCustomMessage("ssh_close_window", "")
    invisible(NULL)
  }

  observeEvent(authenticated(), {
    if (!isTRUE(authenticated())) cops_clear_sensitive_session_state()
  }, ignoreInit = TRUE)

  observeEvent(input$sol_open_ssh, {
    if (!cops_guard_capability(authenticated, session_user, "ssh:interactive", session,
                               session_token)) return()
    node <- current_node()
    if (is.null(node)) {
      showNotification("No node selected", type = "error", duration = 3)
      return()
    }
    res <- tryCatch(cops_svc_console_start(node, "ssh", actor = session_user(),
                                          auth_session = session_token()),
                    error = function(e) list(error = conditionMessage(e)))
    if (!is.null(res$error)) {
      showNotification(res$error, type = "error", duration = 5)
      return()
    }
    track_console_grant(res)
    session$sendCustomMessage("open_console_window", list(url = res$viewer_url, session_id = res$session_id, node = res$node, console_type = res$console_type))
    cops_audit_log("ssh_open", target = res$node, result = "initiated",
                  reason = res$session_id, actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
  })

  # Stream SSH terminal captures to the pop-up window.
  observe({
    ssh_term_timer()
    if (!isTRUE(ssh_term_connected())) return()
    if (!cops_capability_allowed(authenticated, session_user, "ssh:interactive",
                                 session_token)) {
      ssh_term_connected(FALSE)
      session$sendCustomMessage("ssh_close_window", "")
      return()
    }
    node <- current_node()
    if (is.null(node)) return()
    text <- cops_ssh_term_capture(node)
    if (!is.null(text)) {
      session$sendCustomMessage("ssh_update", text)
    }
  })

  observeEvent(input$ssh_popup_send, {
    if (!cops_guard_capability(authenticated, session_user, "ssh:interactive", session,
                               session_token)) return()
    raw <- cops_or_dash(input$ssh_popup_send, "")
    if (!nzchar(raw)) return()
    txt <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(txt)) return()
    cops_ssh_term_send(current_node(), txt, literal = TRUE)
  })

  observeEvent(input$ssh_popup_key, {
    if (!cops_guard_capability(authenticated, session_user, "ssh:interactive", session,
                               session_token)) return()
    raw <- cops_or_dash(input$ssh_popup_key, "")
    if (!nzchar(raw)) return()
    key <- strsplit(raw, "|", fixed = TRUE)[[1]][1]
    if (!nzchar(key)) return()
    cops_ssh_term_send(current_node(), key, literal = FALSE)
  })

  observeEvent(input$ssh_popup_disconnect, {
    if (!cops_guard_capability(authenticated, session_user, "ssh:interactive", session,
                               session_token)) return()
    node <- current_node()
    cops_audit_log("ssh_term_disconnect", target = cops_or_dash(node, ""),
                  result = "initiated", actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
    cops_ssh_term_stop(node)
    cops_console_remove_by_node_and_type(node, "ssh")
    ssh_term_connected(FALSE)
    session$sendCustomMessage("ssh_close_window", "")
  })

  # Session-bound console grants and sensitive node state never survive a
  # browser session or authentication transition.
  session$onSessionEnded(function() {
    revoke_console_session(isolate(session_token()))
    cops_clear_sensitive_session_state()
  })

  observeEvent(input$confirm_action, {
    act <- pending_action()
    if (is.null(act)) return()
    # Fail closed even for actions staged before Time Machine activated:
    # a confirmed mutation must never run under a historical view.
    # tm_return is exempt — it is the way out of historical mode.
    if (!identical(act$type, "tm_return") && cops_tm_blocked()) {
      pending_action(NULL)
      cops_confirm_dismiss(session)
      return()
    }
    # The overlay must echo the staged request nonce — a forged input is a
    # no-op, and a stale confirm from an old overlay is dismissed.
    if (!cops_confirm_ok(input$confirm_action, act$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    # NULL capability = no additional shared guard; the executor keeps the
    # same checks the pre-confirm code path always ran (service-layer
    # authorization is unchanged).
    capability <- switch(act$type,
      power = if (isTRUE(act$oob)) paste0("oob:power:", act$cmd) else "bmc:power",
      sel_clear = "bmc:power",
      maint = if (identical(act$action, "drain")) "node:drain" else "node:resume",
      inv_apply = "*",
      inv_import = "*",
      snapshot_capture = "*",
      tm_return = "*",
      report_regen = "collection:run",
      profile_set = "agent:profile:manage",
      NULL)
    if (!is.null(capability) &&
        !cops_guard_capability(authenticated, session_user, capability, session,
                               session_token)) {
      pending_action(NULL)
      return()
    }
    # Consume the staged request before executing.  This makes the nonce
    # single-use at the Shiny boundary even if a browser replays the input or
    # the executor raises an error.
    pending_action(NULL)
    # Busy-contract correlation: the confirm overlay echoes back the control
    # that staged it (www/confirm-modal.js claimPending).  Journaled jobs
    # keep that control disabled until their terminal transition.
    act$source <- cops_or_dash(
      if (is.list(input$confirm_action)) input$confirm_action$source else NULL,
      "")
    if (act$type == "power") {
      do_power(act)
    } else if (act$type == "sel_clear") {
      # Unified SEL clear: cops-collect sel-clear -> cops_svc_sel_clear()
      # runs exactly one OOB FreeIPMI clear (the provider archives,
      # journals, audits, and verifies).  Journal + audit regardless.
      actor <- cops_or_dash(session_user(), "")
      cops_audit_log("sel_clear", target = act$node, result = "initiated",
                    reason = "confirmed", actor = actor,
                    session_id = session_id)
      job <- cops_sel_async_start_clear(act$node, actor = actor)
      if (is.null(job)) {
        sel_data(cops_error("backend_unreachable",
                            "Could not launch the SEL clear"))
      } else {
        job$journal_id <- cops_job_add("sel", act$node, "SEL CLEAR",
          actor = actor,
          idempotency_key = cops_job_idem_key("sel.clear", act$node),
          control_id = cops_or_dash(act$source, ""))
        sel_loading(TRUE)
        sel_data(NULL)
        cops_set_busy(act$node, "sel", TRUE)
        sel_clear_job(job)
      }
    } else if (act$type == "maint") {
      do_maintain(act)
    } else if (act$type == "job_cancel") {
      do_job_cancel(act$job_id)
    } else if (act$type == "job_retry") {
      do_job_retry(act$job_id)
    } else if (act$type == "install_retry") {
      do_install_retry(act$job_id)
    } else if (act$type == "inv_apply") {
      do_inventory_apply(act$text)
    } else if (act$type == "inv_import") {
      do_inventory_import(act$datapath)
    } else if (act$type == "snapshot_capture") {
      do_snapshot_capture(source = act$source)
    } else if (act$type == "profile_set") {
      do_profile_set(act$asset, act$profile)
    } else if (act$type == "report_regen") {
      do_report_regen(source = act$source)
    } else if (act$type == "tm_return") {
      do_tm_return()
    }
  })

  output$power_action_output <- renderUI({
    res <- power_result()
    # Busy state is job-driven: a refresh reconstructs "in flight" from the
    # active backend journal job, not from the session flag alone.
    node_now <- current_node()
    if (!isTRUE(power_running()) && !is.null(node_now) &&
        !is.null(cops_job_active_for("power", node_now))) {
      power_running(TRUE)
    }
    # Release a recovered busy flag once the backend job goes terminal —
    # the session that launched it may be gone, so the journal is truth.
    # A session-launched job is always in the journal before
    # power_running is set, so this never releases early.
    if (isTRUE(power_running()) && !is.null(node_now) &&
        is.null(cops_job_active_for("power", node_now))) {
      power_running(FALSE)
    }
    if (power_running()) {
      # Poll the journal so a job finished in another session releases the
      # spinner here.
      invalidateLater(2500, session)
      return(div(class = "cops-muted",
                 icon("spinner", class = "fa-spin"),
                 " Running IPMI power command, please wait..."))
    }
    if (is.null(res)) return(div())
    if (isTRUE(res$ok)) {
      div(class = "cops-ok",
          icon("check"),
          cops_or_dash(res$output, "Power action completed."))
    } else {
      div(class = "cops-error",
          icon("exclamation-triangle"),
          res$output)
    }
  })

  output$maint_action_output <- renderUI({
    res <- maint_result()
    if (maint_running()) {
      return(div(class = "cops-muted",
                 icon("spinner", class = "fa-spin"),
                 " Running scontrol, please wait..."))
    }
    if (is.null(res)) return(div())
    if (isTRUE(res$ok)) {
      div(class = "cops-ok",
          icon("check"),
          cops_or_dash(res$output, "Slurm state updated."))
    } else {
      div(class = "cops-error",
          icon("exclamation-triangle"),
          res$output)
    }
  })

  # --- global cluster state --------------------------------------------------

  config_reload <- reactiveVal(0)

  # Live color-scheme state for the settings page (themes + preview colours).
  cfg_color_state <- do.call(reactiveValues, cops_load_color_scheme(COPS_CLUSTERS_CFG))

  # Trigger used to re-render the colour settings UI after theme/reset changes
  # without disturbing manual colour edits.
  cfg_color_preview_trigger <- reactiveVal(0)

  # Single authoritative selected cluster. Identity keys are lowercase;
  # "all" means no cluster filter.
  selected_cluster <- reactiveVal("all")

  # --- config page ----------------------------------------------------------


  # Config page shell is rendered once.  Dynamic subsections are separate
  # uiOutputs with their own reactive dependencies so the active tab, open
  # modals, and form state survive cluster/IPMI changes.
  output$config_view <- renderUI({
    req(input$main_nav == "Config")
    can_open_config <- any(vapply(c(
      "inventory:view", "auth:audit:view", "auth:users:view",
      "notifications:view", "notifications:manage", "*"
    ), session_capability_cached, logical(1)))
    req(can_open_config)
    # Administration Center (Phase A): feature-flagged shell — the legacy
    # tabset below remains the flag-OFF default.
    if (isTRUE(cops_admin_center_enabled())) {
      return(cops_admin_shell_ui())
    }
    div(class = "cops-config-root",
      tabsetPanel(id = "config_tabs", type = "tabs",
        # One unified infrastructure workspace: rack inventory, the agent
        # fleet (enrollment/updates/identity/policies), and the collection
        # pipeline live together — enrollment exists only under Agents.
        tabPanel("Infrastructure",
          tabsetPanel(id = "cfg_infra_tabs", type = "pills",
            tabPanel("Inventory",
              uiOutput("inventory_view")),
            tabPanel("Agents",
              cops_agent_ui("agent_mgmt")),
            tabPanel("BMC Credentials",
              cops_bmc_creds_ui()),
            tabPanel("Collection", cops_config_collection_ui())
          )
        ),
        # Non-default subtabs are lazy placeholders — bodies build on first
        # activation via the input$config_tabs observer below (P7 pattern;
        # the Config landing only pays for Infrastructure).
        tabPanel("Backup & Restore",
          tagList(uiOutput("cfg_lazy_backup"),
                  cops_tab_loading("backup & restore"))),
        tabPanel("Auth Status",
          tagList(uiOutput("cfg_lazy_auth_status"),
                  cops_tab_loading("auth status"))),
        tabPanel("Security",
          tagList(uiOutput("cfg_lazy_security"),
                  cops_tab_loading("security"))),
        tabPanel("Users & Access",
          tagList(uiOutput("cfg_lazy_users"),
                  cops_tab_loading("users & access"))),
        tabPanel("User Activity",
          tagList(uiOutput("cfg_lazy_user_activity"),
                  cops_tab_loading("user activity"))),
        tabPanel("Notifications",
          tagList(uiOutput("cfg_lazy_notifications"),
                  cops_tab_loading("notifications"))),
        tabPanel("API Health",
          tagList(uiOutput("cfg_lazy_api_health"),
                  cops_tab_loading("api health"))),
        tabPanel("AI Provider",
          tagList(uiOutput("cfg_lazy_ai"),
                  cops_tab_loading("ai provider"))),

        tabPanel("Time Machine",
          tagList(uiOutput("cfg_lazy_time_machine"),
                  cops_tab_loading("time machine"))),

        # Retired main-nav REPORTS tab remounted here — same body the
        # Administration Center "reports" section renders (uiOutput suspends
        # while the tab is inactive, so the mount stays lazy).
        tabPanel("Reports",
          tagList(uiOutput("reports_body"),
                  cops_tab_loading("reports"))),

        tabPanel("Color Scheme",
          tagList(uiOutput("cfg_lazy_color_scheme"),
                  cops_tab_loading("color scheme")))
      )
    )
  })

  # Config subtab bodies — load-once, built on first activation only
  # (P7 lazy pattern).  Module server registrations stay eager via the
  # agent_mgmt_ready observer on first Config open; only the tag trees
  # defer, which is what costs ~9s on the cold Config open.
  cfg_lazy_rendered <- new.env(parent = emptyenv())
  cfg_lazy_bodies <- list(
    "Backup & Restore" = "cfg_lazy_backup",
    "Auth Status" = "cfg_lazy_auth_status",
    "Security" = "cfg_lazy_security",
    "Users & Access" = "cfg_lazy_users",
    "User Activity" = "cfg_lazy_user_activity",
    "Notifications" = "cfg_lazy_notifications",
    "API Health" = "cfg_lazy_api_health",
    "AI Provider" = "cfg_lazy_ai",
    "Time Machine" = "cfg_lazy_time_machine",
    "Color Scheme" = "cfg_lazy_color_scheme")
  observeEvent(input$config_tabs, {
    key <- cfg_lazy_bodies[[input$config_tabs]]
    if (is.null(key) || isTRUE(cfg_lazy_rendered[[key]])) return()
    cfg_lazy_rendered[[key]] <- TRUE
    output[[key]] <- renderUI({
      switch(key,
        cfg_lazy_backup = cops_backup_ui(),
        cfg_lazy_auth_status = cops_auth_config_ui(),
        cfg_lazy_security = cops_security_config_ui(),
        cfg_lazy_users = cops_user_access_ui(),
        cfg_lazy_user_activity = cops_activity_audit_ui(),
        cfg_lazy_notifications = cops_notify_config_ui(),
        cfg_lazy_api_health = uiOutput("api_health_body"),
        cfg_lazy_ai = cops_ai_config_ui(),
        cfg_lazy_time_machine = cops_time_machine_ui(),
        cfg_lazy_color_scheme = cops_color_scheme_ui())
    })
  }, ignoreInit = TRUE, ignoreNULL = TRUE)

  # --- Administration Center (Phase A) ---------------------------------------
  # Feature-flagged by cops_admin_center_enabled().  input$admin_section is
  # the section state; the client (cops-url-state.js) mirrors each section's
  # legacy config_tabs value into input$config_tabs so readers that
  # req(input$config_tabs == "<old tab>") keep working unchanged.

  admin_section_key <- reactive({
    key <- cops_or_dash(input$admin_section, "overview")
    if (!key %in% names(COPS_ADMIN_SECTIONS)) "overview" else key
  })

  output$admin_body <- renderUI({
    req(cops_admin_center_enabled())
    sec <- cops_admin_section(admin_section_key())
    cops_admin_section_page(sec, cops_admin_section_body(sec$key))
  })

  output$admin_freshness <- renderUI({
    mt <- cache_mtime()
    if (is.null(mt)) return(span("No snapshot"))
    machine <- cops_snapshot_time_machine_state()
    span(if (!is.null(machine)) "Time machine · " else "Live · ",
         format(mt, "%Y-%m-%d %H:%M"))
  })

  output$admin_pending_bar <- renderUI({
    n <- suppressWarnings(as.integer(input$cops_pending_count %||% 0L))
    if (length(n) == 0L || is.na(n) || n < 0L) n <- 0L
    cops_admin_pending_bar(n)
  })

  # Phase B draft/diff/apply model (R/admin_draft.R + www/admin-pending.js):
  # opted-in controls stage edits server-side, the pending bar's Apply
  # opens a review modal, and confirm dispatches each page's registered
  # EXISTING save path — no backend semantics here.
  cops_admin_draft_server(input, output, session,
    can_apply = function() isTRUE(authenticated()),
    actor = session_user)

  # Overflow "Reload section data" — bumps admin_section re-render by
  # re-emitting the same section (the body outputs refresh themselves).
  observeEvent(input$admin_overflow_refresh, {
    # Section bodies re-render on next invalidation of their own outputs;
    # the overflow item exists as a stable hook for Phase B wiring.
  }, ignoreInit = TRUE)

  output$admin_overview_body <- renderUI({
    card <- function(title, ..., icon_name = "circle-info") {
      cops_config_panel(title, icon_name = icon_name, class = "cops-admin-card",
        div(class = "cops-admin-card-body", ...))
    }

    # Config health — clusters config load is the deployment's core config.
    cfg <- tryCatch(cops_load_clusters(), error = function(e) e)
    config_card <- if (inherits(cfg, "error")) {
      card("Config health", icon_name = "triangle-exclamation",
        cops_ds_pill("ERROR", "bad"),
        div(class = "cops-muted",
            sprintf("Cluster config failed to load: %s",
                    conditionMessage(cfg))))
    } else {
      card("Config health", icon_name = "sliders-h",
        cops_ds_pill("OK", "good"),
        div(class = "cops-muted",
            sprintf("%d hardware chassis group%s configured",
                    length(cfg$clusters %||% list()),
                    if (length(cfg$clusters %||% list()) == 1L) "" else "s")))
    }

    # Backup readiness — last verified archive (or honest unavailable).
    bres <- tryCatch(
      cops_call("backup-list", actor = cops_or_dash(session_user(), "ui")),
      error = function(e) NULL)
    backup_card <- if (is.null(bres) || !isTRUE(bres$ok)) {
      card("Backup readiness", icon_name = "box-archive",
        cops_ds_pill("UNAVAILABLE", "warn"),
        div(class = "cops-muted",
            "Backup backend unreachable or permission denied."))
    } else {
      items <- bres$data$backups %||% list()
      if (!length(items)) {
        card("Backup readiness", icon_name = "box-archive",
          cops_ds_pill("NONE", "warn"),
          div(class = "cops-muted",
              "No deployment backups recorded yet."))
      } else {
        last <- items[[length(items)]]
        card("Backup readiness", icon_name = "box-archive",
          cops_ds_pill("OK", "good"),
          div(class = "cops-muted",
              sprintf("%d backup%s on record — latest %s", length(items),
                      if (length(items) == 1L) "" else "s",
                      cops_or_dash(last$id, last$created_at %||% "unknown"))))
      }
    }

    # API health — the same payload the API Health section renders.
    payload <- tryCatch(cops_api_metrics_payload(), error = function(e) NULL)
    api_card <- if (is.null(payload) || !is.null(payload$error)) {
      card("API health", icon_name = "heart-pulse",
        cops_ds_pill("ERROR", "bad"),
        div(class = "cops-muted", "Metrics payload unavailable."))
    } else {
      card("API health", icon_name = "heart-pulse",
        cops_ds_pill("UP", "good"),
        div(class = "cops-muted",
            sprintf("%s requests · %s errors · uptime %ss",
                    format(payload$requests %||% 0L, big.mark = ","),
                    format(payload$errors %||% 0L, big.mark = ","),
                    payload$uptime_s %||% "?")))
    }

    # Notification health — worker heartbeat snapshot.
    worker <- tryCatch(cops_notify_worker_status_read(),
                       error = function(e) NULL)
    notify_card <- if (is.null(worker)) {
      card("Notification health", icon_name = "bell",
        cops_ds_pill("UNKNOWN", "warn"),
        div(class = "cops-muted", "Worker status unreadable."))
    } else {
      card("Notification health", icon_name = "bell",
        cops_ds_pill(cops_or_dash(worker$status, "UNKNOWN"),
                     if (isTRUE(worker$healthy)) "good" else "warn"),
        div(class = "cops-muted",
            cops_or_dash(worker$detail, "No detail recorded.")))
    }

    # Agent coverage — registered fleet counts.
    fc <- tryCatch(cops_fleet_label_counts(), error = function(e) NULL)
    agent_card <- if (is.null(fc)) {
      card("Agent coverage", icon_name = "server",
        cops_ds_pill("UNAVAILABLE", "warn"),
        div(class = "cops-muted", "Fleet counts unavailable."))
    } else if (!isTRUE(fc$total > 0)) {
      card("Agent coverage", icon_name = "server",
        cops_ds_pill("EMPTY", "neutral"),
        div(class = "cops-muted", "No registered agents yet."))
    } else {
      healthy <- sum(unlist(fc$counts["Healthy"] %||% list(0L)))
      card("Agent coverage", icon_name = "server",
        cops_ds_pill(sprintf("%d", fc$total), "info"),
        div(class = "cops-muted",
            sprintf("%d registered agent%s · %d healthy",
                    fc$total, if (fc$total == 1L) "" else "s", healthy)))
    }

    pending_n <- suppressWarnings(as.integer(input$cops_pending_count %||% 0L))
    if (length(pending_n) == 0L || is.na(pending_n)) pending_n <- 0L
    pending_card <- card("Pending changes", icon_name = "pen-to-square",
      cops_ds_pill(sprintf("%d", pending_n),
                   if (pending_n > 0L) "warn" else "neutral"),
      div(class = "cops-muted",
          if (pending_n > 0L) "Staged edits awaiting apply."
          else "No staged edits — the pending bar appears when pages draft changes."))

    cops_config_workspace(
      "Administration overview",
      "Deployment posture at a glance — every card reads live state; an unavailable source shows its honest status.",
      icon_name = "gauge-high",
      eyebrow = "Administration",
      class = "cops-admin-overview",
      div(class = "cops-admin-card-grid",
        config_card, backup_card, api_card, notify_card, agent_card,
        pending_card))
  })

  # Contrast previews — the EFFECTIVE categorical palettes rendered on dark
  # and light surfaces (real configured colors, not samples).
  output$admin_contrast_preview <- renderUI({
    req(session_capability_cached("*"))
    config_reload()
    cfg_color_preview_trigger()
    sec_labels <- c(slurm = "Slurm states", health = "Health states",
                    profiles = "Profiles")
    chip_row <- function(pal, sec) {
      div(class = "cops-admin-contrast-row",
        lapply(names(pal), function(nm) {
          lab <- if (identical(sec, "profiles"))
            tryCatch(cops_profile_label(nm),
                     error = function(e) cops_display_label(nm))
            else cops_display_label(nm)
          fg <- cops_slot_text_color(pal[[nm]])
          if (isTRUE(cops_admin_contrast_ratio(fg, pal[[nm]]) < 4.5))
            fg <- if (cops_admin_contrast_ratio("#000000", pal[[nm]]) >
                      cops_admin_contrast_ratio("#ffffff", pal[[nm]]))
              "#000000" else "#ffffff"
          div(class = "cops-admin-contrast-chip",
              style = sprintf("background:%s;color:%s;", pal[[nm]], fg),
              span(title = if (!identical(lab, nm)) nm else NULL, lab))
        }))
    }
    blocks <- lapply(names(sec_labels), function(sec) {
      theme <- cfg_color_state[[sec]]$theme
      saved <- as.list(cfg_color_state[[sec]]$colors)
      pal <- cops_categorical_palette(sec, theme, saved)
      div(class = "cops-admin-contrast-sec",
        h4(sprintf("%s · theme %s", sec_labels[[sec]], theme)),
        div(class = "cops-admin-contrast-surfaces",
          div(class = "cops-admin-contrast-surface is-dark",
              span(class = "cops-admin-contrast-tag", "dark"), chip_row(pal, sec)),
          div(class = "cops-admin-contrast-surface is-light",
              span(class = "cops-admin-contrast-tag", "light"), chip_row(pal, sec))))
    })
    cops_config_workspace(
      "Contrast previews",
      "The effective palettes on dark and light surfaces — a readability spot-check, not an editor.",
      icon_name = "circle-half-stroke", eyebrow = "Appearance",
      class = "cops-admin-contrast",
      blocks)
  })

  # API Health panel — in-process metrics + dependency probes, refreshed
  # on demand (no polling loop; admin diagnostics stay operator-driven).
  api_health_refresh <- reactiveVal(0L)
  observeEvent(input$api_health_refresh, {
    api_health_refresh(api_health_refresh() + 1L)
  }, ignoreInit = TRUE)
  output$api_health_body <- renderUI({
    req(session_capability_cached("config:admin"))
    api_health_refresh()
    payload <- tryCatch(cops_api_metrics_payload(),
                        error = function(e)
                          list(error = conditionMessage(e)))
    if (!is.null(payload$error)) {
      # Phase B state kit: name the failed subsystem, give a timestamp,
      # never fabricate the metrics — the raw failure rides a disclosure.
      return(cops_config_workspace(
        "API Health",
        "In-process /api/v1 diagnostics.",
        icon_name = "heart-pulse",
        cops_state_error(
          "In-process metrics subsystem",
          detail = paste0(
            "The /api/v1 metrics payload could not be produced at ",
            format(Sys.time(), "%H:%M:%S"),
            ". Counters, probes, and latencies are unavailable — this is a ",
            "read-path failure, not evidence of API downtime. Retry to ",
            "re-run the payload collector."),
          retry_input = "api_health_refresh",
          raw = payload$error)))
    }
    cops_api_health_ui(payload)
  })

  # Dynamic IPMI summary (updates when config changes but does not rebuild tabs)
  output$cfg_ipmi_summary <- renderUI({
    req(session_capability_cached("*"))
    config_reload()
    cfg <- cops_load_clusters()
    cops_config_panel("Out-of-band hardware collection",
      subtitle = paste0("COPS management services collect BMC hardware data ",
                        "directly over remote IPMI 2.0 LAN using GNU FreeIPMI ",
                        "(bmc-info, ipmi-sensors, ipmi-fru, ipmi-sel, ",
                        "ipmi-dcmi, ipmipower) — never through the node OS, ",
                        "Slurm, or the Target Agent. Read-only; control ",
                        "operations use a separately authorized path."),
      icon_name = "microchip",
      actions = tagList(
        actionButton("cfg_edit_ipmi", "Edit Collection Settings",
                     icon = icon("cog"), class = "btn btn-sm btn-default")
      ),
      div(class = "cops-config-kv-grid",
        cops_ds_kv("Execution", "COPS management collector (out-of-band)"),
        cops_ds_kv("Transport", "FreeIPMI remote IPMI 2.0 LAN"),
        cops_ds_kv("Timeout", sprintf("%ss", cfg$ipmi$timeout_s)),
        cops_ds_kv("Parallel workers", cfg$ipmi$max_workers),
        cops_ds_kv("BMC map (metadata)", cfg$bmc_map_file, wide = TRUE)
      )
    )
  })

  # Dynamic cluster table (updates when cluster list changes)
  output$cfg_cluster_table <- renderUI({
    req(session_capability_cached("*"))
    config_reload()
    cfg <- cops_load_clusters()

    cluster_rows <- lapply(cfg$clusters, function(cl) {
      cl_color <- if (!is.null(cl$color) && is.character(cl$color) && length(cl$color) > 0 && nzchar(cl$color[1])) cl$color[1] else "#4A5160"
      kind <- tolower(cl$kind %||% "slurm")
      type_label <- if (kind == "none") "Bare Metal" else "Slurm"
      head_label <- if (kind == "none") "—" else cl$head_node %||% "—"
      tags$tr(
        tags$td(div(class = "cops-config-cluster-identity",
          span(class = "cops-config-cluster-icon", icon(if (kind == "none") "server" else "cubes")),
          div(strong(cl$public_name), tags$small(cl$name)))),
        tags$td(span(class = "cops-config-type-pill", type_label)),
        tags$td(span(class = "cops-asset-cell is-mono", head_label)),
        tags$td(span(class = "cops-color-swatch",
                     style = sprintf("display:inline-block; width:28px; height:18px; background:%s; border:1px solid #555; border-radius:3px; vertical-align:middle; box-shadow: 0 0 4px %s55;", cl_color, cl_color))),
        tags$td(class = "cops-config-table-actions",
          actionButton(paste0("cfg_edit_", cl$name), "Edit",
                       icon = icon("pen"), class = "btn btn-xs btn-default"),
          cops_action_button(paste0("cfg_remove_", cl$name), "Remove",
                       icon = icon("trash"), class = "btn btn-xs btn-danger")
        )
      )
    })

    if (length(cluster_rows) == 0) {
      cluster_rows <- list(tags$tr(
        tags$td(colspan = 5, class = "cops-muted",
                style = "text-align:center; padding:16px;",
                "No hardware chassis groups configured. Click Add Group to get started.")))
    }

    div(class = "cops-config-table-wrap",
    tags$table(class = "cops-table cops-config-table cops-cluster-table",
      tags$thead(tags$tr(
        tags$th("Group"), tags$th("Type"), tags$th("Head / Access"),
        tags$th("Color"), tags$th("Actions"))),
      tags$tbody(cluster_rows)
    ))
  })

  # --- Config: Time Machine / snapshot history --------------------------------

  output$cfg_time_machine <- renderUI({
    req(session_capability_cached("*"))
    config_reload()
    eff <- cops_snapshot_effective_settings()
    stats <- tryCatch(cops_snapshot_storage_stats(), error = function(e) NULL)
    active <- tryCatch(cops_snapshot_time_machine_state(), error = function(e) NULL)
    src_pill <- function(src) {
      cops_ds_pill(cops_display_label(src),
                   switch(src, "settings file" = "info",
                          "environment" = "warn", "neutral"))
    }
    setting_row <- function(label, value, src) {
      cops_ds_kv(label, tagList(
        span(class = "cops-ds-value-mono", value),
        span(style = "margin-left:10px;", src_pill(src))))
    }
    fmt_stat <- function(x) {
      v <- suppressWarnings(as.numeric(x))
      if (!length(v) || !is.finite(v)) "—" else format(v, big.mark = ",")
    }
    cops_config_panel("Snapshot history & restore points",
      subtitle = paste0("Retention and cadence for the recorded fleet timeline. ",
                        "A set COPS_SNAPSHOT_* environment variable always overrides the saved value."),
      icon_name = "clock-rotate-left",
      actions = tagList(
        actionButton("cfg_tm_edit", "Edit Settings", icon = icon("pen"),
                     class = "btn btn-sm btn-default")),
      cops_ds_kpi_grid(
        cops_ds_kpi("Snapshots recorded", fmt_stat(stats$snapshots)),
        cops_ds_kpi("Restore points", fmt_stat(stats$restore_points)),
        cops_ds_kpi("Metric points", fmt_stat(stats$metric_points)),
        cops_ds_kpi("Payload storage",
                    if (!is.null(stats)) cops_history_format_bytes(stats$payload_bytes) else "—"),
        if (!is.null(active))
          cops_ds_kpi("Time Machine",
                      paste("ACTIVE since", active$activated_at), kind = "warn") else NULL
      ),
      div(class = "cops-config-kv-grid",
        setting_row("History retention", sprintf("%d days", eff$history_days), eff$history_days_src),
        setting_row("Restore-point retention", sprintf("%d days", eff$restore_days), eff$restore_days_src),
        cops_ds_kv("Settings file", eff$settings_path, wide = TRUE),
        cops_ds_kv("History database", eff$db_path, wide = TRUE),
        cops_ds_kv("Restore staging", eff$time_machine_dir, wide = TRUE)),
      tags$details(class = "cops-admin-tm-advanced",
        tags$summary("Advanced"),
        div(class = "cops-config-kv-grid",
          setting_row("Restore-point interval", cops_ds_uptime(eff$restore_interval_s), eff$restore_interval_s_src),
          setting_row("Metric heartbeat", cops_ds_uptime(eff$heartbeat_s), eff$heartbeat_s_src),
          setting_row("Metric row cap", fmt_stat(eff$max_metric_rows), eff$max_metric_rows_src),
          setting_row("Payload byte cap",
                      if (eff$max_payload_bytes > 0L)
                        cops_history_format_bytes(eff$max_payload_bytes) else "unlimited",
                      eff$max_payload_bytes_src),
          setting_row("Prune batch size", fmt_stat(eff$prune_batch), eff$prune_batch_src)))
    )
  })

  observeEvent(input$cfg_tm_edit, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    eff <- cops_snapshot_effective_settings()
    showModal(modalDialog(
      title = "Edit Time Machine Settings",
      size = "m", easyClose = TRUE,
      tagList(
        # Phase B draft scope — edits inside this modal stage drafts instead
        # of relying on a bare Save; Apply reviews then calls the same save.
        div(`data-cops-draft-scope` = "time-machine",
        div(class = "cops-muted",
            "Saved values apply to the app and to the snapshot recorder on the next cycle. ",
            "A COPS_SNAPSHOT_* environment variable, when set, always wins."),
        numericInput("cfg_tm_history_days", "History retention (days)",
                     value = eff$history_days, min = 1, max = 3650, width = "200px"),
        numericInput("cfg_tm_restore_days", "Restore-point retention (days)",
                     value = eff$restore_days, min = 1, max = 365, width = "200px"),
        tags$details(class = "cops-admin-tm-advanced",
          tags$summary("Advanced"),
          numericInput("cfg_tm_restore_interval", "Restore-point interval (seconds)",
                       value = eff$restore_interval_s, min = 60, width = "200px"),
          numericInput("cfg_tm_heartbeat", "Metric heartbeat (seconds)",
                       value = eff$heartbeat_s, min = 30, width = "200px"),
          numericInput("cfg_tm_max_metric_rows", "Metric row cap (per table)",
                       value = eff$max_metric_rows, min = 1, width = "200px"),
          numericInput("cfg_tm_max_payload_bytes", "Payload byte cap (0 = unlimited)",
                       value = eff$max_payload_bytes, min = 0, width = "200px"),
          numericInput("cfg_tm_prune_batch", "Prune batch size",
                       value = eff$prune_batch, min = 1, width = "200px")),
        div(class = "cops-muted",
            sprintf("Saved to %s (mode 0600).", cops_snapshot_settings_path()))
        )
      ),
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("cfg_tm_save", "Save", class = "btn btn-success")
      )
    ))
  }, ignoreInit = TRUE)

  # Shared save core — used by the modal Save button AND the Phase B draft
  # apply handler (staged values arrive as the same named list).
  cops_tm_apply_values <- function(vals) {
    to_int <- function(v) suppressWarnings(as.integer(v))
    history_days <- to_int(vals$history_days)
    restore_days <- to_int(vals$restore_days)
    restore_interval <- to_int(vals$restore_interval)
    heartbeat <- to_int(vals$heartbeat)
    max_metric_rows <- to_int(vals$max_metric_rows)
    max_payload_bytes <- to_int(vals$max_payload_bytes)
    prune_batch <- to_int(vals$prune_batch)
    if (length(history_days) != 1L || is.na(history_days) || history_days < 1L ||
        length(restore_days) != 1L || is.na(restore_days) || restore_days < 1L ||
        length(restore_interval) != 1L || is.na(restore_interval) || restore_interval < 60L ||
        length(heartbeat) != 1L || is.na(heartbeat) || heartbeat < 30L ||
        length(max_metric_rows) != 1L || is.na(max_metric_rows) || max_metric_rows < 1L ||
        length(max_payload_bytes) != 1L || is.na(max_payload_bytes) || max_payload_bytes < 0L ||
        length(prune_batch) != 1L || is.na(prune_batch) || prune_batch < 1L) {
      showNotification(paste("Time Machine values out of range — retention must be ≥ 1 day,",
                             "restore interval ≥ 60s, heartbeat ≥ 30s, row cap ≥ 1,",
                             "byte cap ≥ 0, prune batch ≥ 1."),
                       type = "error", duration = 8)
      return()
    }
    result <- tryCatch(
      cops_snapshot_save_settings(list(
        history_days = history_days,
        restore_days = restore_days,
        restore_interval_s = restore_interval,
        heartbeat_s = heartbeat,
        max_metric_rows = max_metric_rows,
        max_payload_bytes = max_payload_bytes,
        prune_batch = prune_batch,
        updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
        updated_by = cops_or_dash(session_user(), "user"))),
      error = function(e) conditionMessage(e))
    if (is.character(result)) {
      showNotification(paste("Time Machine settings not saved:", result),
                       type = "error", duration = 8)
      return()
    }
    # Apply lowered retention/caps immediately instead of waiting for the
    # next collection cycle.
    tryCatch(cops_snapshot_prune(), error = function(e) NULL)
    cops_audit_log("time_machine_config", result = "settings_updated",
                   actor = cops_or_dash(session_user(), "user"), session_id = session_id)
    removeModal()
    config_reload(config_reload() + 1)
    showNotification("Time Machine settings saved", type = "message", duration = 4)
  }

  observeEvent(input$cfg_tm_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    cops_tm_apply_values(list(
      history_days = input$cfg_tm_history_days,
      restore_days = input$cfg_tm_restore_days,
      restore_interval = input$cfg_tm_restore_interval,
      heartbeat = input$cfg_tm_heartbeat,
      max_metric_rows = input$cfg_tm_max_metric_rows,
      max_payload_bytes = input$cfg_tm_max_payload_bytes,
      prune_batch = input$cfg_tm_prune_batch))
  }, ignoreInit = TRUE)

  # Phase B draft apply: staged Time Machine edits arrive keyed by input id
  # (the review modal replaced the edit modal, so no DOM trigger exists) —
  # translate keys and call the SAME save core the Save button uses.
  cops_draft_register_apply(session, "time-machine",
    source = "settings file (snapshot settings)",
    handler = function(vals, sess) {
      if (cops_tm_blocked()) return()
      if (!cops_guard_capability(authenticated, session_user, "*", sess,
                                 session_token)) return()
      strip <- function(k) sub("^cfg_tm_", "", k)
      mapped <- list()
      for (k in names(vals)) mapped[[strip(k)]] <- vals[[k]]
      cops_tm_apply_values(mapped)
    })

  # --- Auth & Users config outputs -------------------------------------------
  # --- User activity audit (operational JSONL log) ---------------------------

  output$activity_audit_filters <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) return(NULL)
    fluidRow(
      column(4, textInput("activity_audit_user", "Actor", value = "",
                          placeholder = "username")),
      column(4, textInput("activity_audit_action", "Action", value = "",
                          placeholder = "e.g. power_request")),
      column(4, cops_action_button("activity_audit_refresh", "Refresh", class = "btn btn-sm"))
    )
  })

  output$activity_audit_table <- DT::renderDT({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) return(DT::datatable(data.frame(Note = character(0))))
    input$activity_audit_refresh
    df <- cops_audit_read_jsonl(limit = 2000L)
    actor <- trimws(cops_or_dash(input$activity_audit_user, ""))
    action <- trimws(cops_or_dash(input$activity_audit_action, ""))
    if (nzchar(actor))  df <- df[grepl(actor, df$actor, ignore.case = TRUE), , drop = FALSE]
    if (nzchar(action)) df <- df[grepl(action, df$action, ignore.case = TRUE), , drop = FALSE]
    # Node targets become drawer links; everything else is escaped by hand
    # because reason/target columns can carry operator-entered text.
    data <- view_data()
    nodes <- if (!is.null(data) && is.list(data$nodes)) data$nodes else list()
    df$target <- vapply(df$target, function(t) {
      resolved <- if (length(nodes)) cops_resolve_node(t, nodes) else NULL
      if (is.null(resolved)) htmltools::htmlEscape(cops_or_dash(t, ""))
      else cops_cluster_node_link(resolved)
    }, character(1))
    DT::datatable(df, escape = setdiff(names(df), "target"),
                  options = list(pageLength = 25,
                                 order = list(list(0, "desc")),
                                 scrollX = TRUE))
  })

  # --- Auth status & audit (Config > Auth Status) ----------------------------

  output$auth_status_summary <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) return(NULL)
    user <- cops_or_dash(session_user(), "unknown")
    caps <- tryCatch(cops_user_capabilities(user), error = function(e) NULL)
    # Session display is masked: never render a raw session_id or token —
    # "Active session" plus the expiry when the store reports it.
    expiry <- tryCatch({
      ctx <- cops_auth_session_context(session_token(),
                                       source_ip = session$request$REMOTE_ADDR)
      cops_or_dash(ctx$row$expires_at %||% ctx$ctx$expires_at, "")
    }, error = function(e) "")
    tagList(
      cops_ds_kv("Signed in as", user),
      cops_ds_kv("Role", cops_display_label(cops_or_dash(session_role(), "viewer"))),
      cops_ds_kv("Capabilities", if (length(caps)) paste0(length(caps), " granted") else "—"),
      cops_ds_kv("Session", "Active session"),
      if (nzchar(expiry)) cops_ds_kv("Session expires", expiry) else NULL
    )
  })

  output$auth_mail_summary <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) return(NULL)
    mail <- tryCatch(cops_discover_mail(), error = function(e) list(reason = conditionMessage(e)))
    tagList(
      cops_ds_kv("Transport", cops_display_label(cops_or_dash(mail$transport, "unavailable"))),
      cops_ds_kv("Send capable", if (isTRUE(mail$send_capable)) "Yes" else "No"),
      cops_ds_kv("Sendmail", cops_or_dash(mail$sendmail_path, "—")),
      cops_ds_kv("Postfix", paste(if (isTRUE(mail$postfix_active)) "active" else "inactive",
                                  if (isTRUE(mail$postfix_enabled)) "enabled" else "disabled")),
      cops_ds_kv("Detail", cops_or_dash(mail$reason, "—"))
    )
  })

  output$auth_audit_filters <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) return(NULL)
    fluidRow(
      column(4, textInput("auth_audit_user", "Username", value = "",
                          placeholder = "username")),
      column(4, textInput("auth_audit_event", "Event type", value = "",
                          placeholder = "e.g. login")),
      column(4, cops_action_button("auth_audit_refresh", "Refresh", class = "btn btn-sm"))
    )
  })

  output$auth_audit_table <- DT::renderDT({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) return(DT::datatable(data.frame(Note = character(0))))
    input$auth_audit_refresh
    df <- tryCatch(
      cops_auth_audit_query(
        target_user = trimws(cops_or_dash(input$auth_audit_user, "")),
        event = trimws(cops_or_dash(input$auth_audit_event, "")),
        limit = 1000L),
      error = function(e) data.frame(error = conditionMessage(e)))
    DT::datatable(df, escape = TRUE,
                  options = list(pageLength = 25,
                                 order = list(list(0, "desc")),
                                 scrollX = TRUE))
  })

  # --- Admin Center audit surfaces (flag ON only) -----------------------------
  # Shared filter inputs (admin_audit_*) — only one audit section is mounted
  # at a time, so both renderers may read the same ids.

  admin_audit_filters <- function() {
    list(
      actor  = trimws(cops_or_dash(input$admin_audit_actor, "")),
      event  = trimws(cops_or_dash(input$admin_audit_event, "")),
      result = cops_or_dash(input$admin_audit_result, ""),
      days   = cops_or_dash(input$admin_audit_range, ""),
      search = trimws(cops_or_dash(input$admin_audit_search, "")))
  }

  output$admin_auth_audit_fresh <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) {
      return(cops_state_noperm("Audit freshness"))
    }
    last <- tryCatch(cops_auth_audit_query(limit = 1L), error = function(e) NULL)
    if (is.null(last) || !nrow(last)) {
      return(cops_ds_kv("Last event", "unavailable — no audit events recorded"))
    }
    ts <- cops_or_dash(last$timestamp[1], "")
    age <- cops_admin_time_ago(ts)
    cops_ds_dl(
      cops_ds_kv("Last event",
        paste(cops_display_label(cops_or_dash(last$event[1], "event")),
              if (!is.null(age)) paste0("· ", age) else "")),
      cops_ds_kv("Recorded at", ts))
  })

  # renderUI (not renderDT): the surface swaps between cops_state_* shells
  # (noperm / error / empty) and the captioned admin datatable — a DT output
  # can only ever return a datatable.  These audit logs have no /api/v1
  # keyset endpoint, so CopsAdminTable does not apply here.
  output$admin_auth_audit_table <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) {
      return(cops_state_noperm("Authentication audit",
        "Reading the authentication audit log requires the auth:audit:view capability."))
    }
    input$admin_audit_refresh
    f <- admin_audit_filters()
    df <- tryCatch(
      cops_auth_audit_query(target_user = f$actor, event = f$event,
                            result = f$result, days = f$days,
                            limit = 1000L),
      error = function(e) e)
    if (inherits(df, "error")) {
      return(cops_state_error("Authentication audit",
        detail = paste("The audit query failed — no events are shown.",
                       "Retry before acting on this surface."),
        retry_input = "admin_audit_refresh",
        raw = conditionMessage(df)))
    }
    if (nzchar(f$search) && nrow(df)) {
      keep <- grepl(f$search, paste(df$reason, df$target_user, df$source_ip),
                    ignore.case = TRUE)
      df <- df[keep, , drop = FALSE]
    }
    if (!nrow(df)) {
      return(cops_state_empty("Authentication audit",
        "No audit events match the current filters — widen the date range or clear a field."))
    }
    meta <- df$metadata
    details <- vapply(seq_len(nrow(df)), function(i) {
      cops_admin_audit_details_cell(list(
        list("Session", df$session_id[i]),
        list("Source IP", df$source_ip[i]),
        list("Metadata", meta[i])))
    }, character(1))
    out <- data.frame(
      Timestamp = df$timestamp,
      Actor = cops_or_dash(df$actor, "—"),
      Event = vapply(df$event, cops_display_label, character(1)),
      `Target user` = cops_or_dash(df$target_user, "—"),
      Result = vapply(df$result, cops_display_label, character(1)),
      Reason = cops_or_dash(df$reason, "—"),
      Details = details,
      stringsAsFactors = FALSE, check.names = FALSE)
    cops_admin_dt_table(out,
      caption = "Authentication audit events — sign-in and security events, newest first",
      escape = setdiff(names(out), "Details"),
      options = list(order = list(list(0, "desc"))))
  })

  output$admin_activity_audit_table <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:audit:view", session,
                               session_token)) {
      return(cops_state_noperm("Operational activity audit",
        "Reading the operational activity log requires the auth:audit:view capability."))
    }
    input$admin_audit_refresh
    f <- admin_audit_filters()
    df <- tryCatch(cops_audit_read_jsonl(limit = 2000L),
                   error = function(e) e)
    if (inherits(df, "error")) {
      return(cops_state_error("Operational activity audit",
        detail = paste("The activity log could not be read — no events",
                       "are shown. Retry before acting on this surface."),
        retry_input = "admin_audit_refresh",
        raw = conditionMessage(df)))
    }
    if (nrow(df)) {
      if (nzchar(f$actor)) df <- df[grepl(f$actor, df$actor, ignore.case = TRUE), , drop = FALSE]
      if (nzchar(f$event)) df <- df[grepl(f$event, df$action, ignore.case = TRUE), , drop = FALSE]
      if (nzchar(f$result)) df <- df[tolower(df$result) == tolower(f$result), , drop = FALSE]
      if (nzchar(f$days)) {
        d <- suppressWarnings(as.integer(f$days))
        if (!is.na(d) && d > 0L) {
          ts <- suppressWarnings(as.POSIXct(df$timestamp, tz = "UTC"))
          df <- df[!is.na(ts) & ts >= (Sys.time() - d * 86400), , drop = FALSE]
        }
      }
      if (nzchar(f$search)) {
        keep <- grepl(f$search, paste(df$reason, df$target, df$cluster),
                      ignore.case = TRUE)
        df <- df[keep, , drop = FALSE]
      }
    }
    if (!nrow(df)) {
      return(cops_state_empty("Operational activity audit",
        "No recorded actions match the current filters — widen the date range or clear a field."))
    }
    # Node targets become drawer links; everything else is escaped by hand.
    data <- view_data()
    nodes <- if (!is.null(data) && is.list(data$nodes)) data$nodes else list()
    target_cells <- vapply(df$target, function(t) {
      resolved <- if (length(nodes)) cops_resolve_node(t, nodes) else NULL
      if (is.null(resolved)) htmltools::htmlEscape(cops_or_dash(t, "—"))
      else cops_cluster_node_link(resolved)
    }, character(1))
    details <- vapply(seq_len(nrow(df)), function(i) {
      cops_admin_audit_details_cell(list(
        list("Session", df$session_id[i]),
        list("Cluster", df$cluster[i]),
        list("Raw action", df$action[i]),
        list("Raw result", df$result[i])))
    }, character(1))
    out <- data.frame(
      Timestamp = df$timestamp,
      Actor = cops_or_dash(df$actor, "—"),
      Action = vapply(df$action, cops_display_label, character(1)),
      Target = target_cells,
      Result = vapply(df$result, cops_display_label, character(1)),
      Reason = cops_or_dash(df$reason, "—"),
      Details = details,
      stringsAsFactors = FALSE, check.names = FALSE)
    cops_admin_dt_table(out,
      caption = "Operational activity log — console, power, maintenance, SEL, and config actions, newest first",
      escape = setdiff(names(out), c("Target", "Details")),
      options = list(order = list(list(0, "desc"))))
  })

  output$admin_tm_projection <- renderUI({
    req(session_capability_cached("*"))
    config_reload()
    stats <- tryCatch(cops_snapshot_storage_stats(), error = function(e) NULL)
    eff <- tryCatch(cops_snapshot_effective_settings(), error = function(e) NULL)
    if (is.null(stats) || is.null(eff)) {
      return(cops_state_empty("Projected storage",
        "Snapshot storage statistics are unavailable — no estimate is shown."))
    }
    cops_admin_tm_projection(stats, eff)
  })

  # Appearance live preview — current draft palettes (unsaved) rendered as
  # sample widgets; the CVD toggle is preview-only and never mutates state.
  output$admin_appearance_preview <- renderUI({
    req(session_capability_cached("*"))
    cfg_color_preview_trigger()
    slurm_pal <- as.list(cfg_color_state$slurm$colors)
    health_pal <- as.list(cfg_color_state$health$colors)
    profile_pal <- as.list(cfg_color_state$profiles$colors)
    metric_stops <- tryCatch(
      cops_metric_palette("cpu",
                          isolate(cfg_color_state$metrics$cpu$theme %||% "green_red"),
                          n = 12),
      error = function(e) cops_metric_palette("cpu", "green_red", n = 12))
    if (is.null(metric_stops)) metric_stops <- c("#22c55e", "#eab308", "#ef4444")
    cops_admin_appearance_preview(slurm_pal, health_pal, profile_pal,
                                  metric_stops,
                                  cvd = cops_or_dash(input$admin_cvd_mode, "none"))
  })

  # --- Users & Access admin --------------------------------------------------

  auth_user_search_rv <- reactiveVal("")
  auth_user_filter_state_rv <- reactiveVal("all")
  auth_user_detail_rv <- reactiveVal(NULL)
  auth_user_table_refresh <- reactiveVal(0L)
  auth_ca_bulk_pending <- reactiveVal(NULL)


  # Field-anchored format check on the reachable invite/add field.
  output$auth_add_user_msg <- renderUI({
    u <- trimws(cops_or_dash(input$auth_add_user, ""))
    if (!nzchar(u)) return(NULL)
    if (is.null(cops_validate_username(u)))
      return(div(class = "cops-field-error", role = "alert",
                 "Not a valid Linux username"))
    NULL
  })

  observeEvent(input$auth_user_add, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    u <- cops_validate_username(input$auth_add_user)
    if (is.null(u)) {
      showNotification("Invalid username", type = "error", session = session)
      return()
    }
    if (!cops_server_user_exists(u)) {
      showNotification("Linux user not found", type = "error", session = session)
      return()
    }
    state <- cops_user_access_state(u, ensure = TRUE)
    tryCatch({
      if (state == "ALLOWED") {
        sent <- cops_send_https_ca_email(u, reason = "admin_reinvite")
        showNotification(
          if (sent) paste("HTTPS CA re-sent to", u) else paste("Could not email HTTPS CA to", u),
          type = if (sent) "message" else "error", session = session)
      } else {
        ares <- cops_api_auth_admin("user_allow",
          list(username = u, reason = "admin invite"),
          actor = session_user())
        if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                              "user_allow failed"))
        sent <- cops_send_access_approved_email(u)
        showNotification(
          if (sent) paste("Allowed and sent HTTPS CA to", u) else paste("Allowed", u, "but HTTPS CA email failed"),
          type = if (sent) "message" else "error", session = session)
      }
      auth_user_table_refresh(auth_user_table_refresh() + 1L)
      auth_user_detail_rv(NULL)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  observeEvent(input$auth_user_search, {
    auth_user_search_rv(input$auth_user_search)
  })
  observeEvent(input$auth_user_filter_state, {
    auth_user_filter_state_rv(input$auth_user_filter_state)
  })
  observeEvent(input$auth_user_refresh, {
    auth_user_search_rv(input$auth_user_search)
    auth_user_filter_state_rv(input$auth_user_filter_state)
    auth_user_table_refresh(auth_user_table_refresh() + 1L)
  })

  output$auth_user_table <- DT::renderDT({
    if (!cops_guard_capability(authenticated, session_user, "auth:users:view", session,
                               session_token)) return(DT::datatable(data.frame(Note = character(0))))
    auth_user_table_refresh()
    q <- cops_or_dash(auth_user_search_rv(), "")
    f <- cops_or_dash(auth_user_filter_state_rv(), "all")
    df <- cops_user_access_search(q, limit = 100L)
    if (nrow(df) == 0) {
      df <- data.frame(username = character(), state = character(),
                       updated_at = character(), updated_by = character(),
                       stringsAsFactors = FALSE)
    }
    if (f != "all" && "state" %in% names(df) && nrow(df) > 0) {
      df <- df[df$state == f, , drop = FALSE]
    }
    DT::datatable(df[, c("username", "state", "updated_at", "updated_by"), drop = FALSE],
                  selection = "single", options = list(pageLength = 10))
  })

  observeEvent(input$auth_user_table_rows_selected, {
    if (!cops_guard_capability(authenticated, session_user, "auth:users:view", session,
                               session_token)) return()
    df <- cops_user_access_search(isolate(auth_user_search_rv()), limit = 100L)
    f <- isolate(auth_user_filter_state_rv())
    if (f != "all" && "state" %in% names(df) && nrow(df) > 0) {
      df <- df[df$state == f, , drop = FALSE]
    }
    idx <- input$auth_user_table_rows_selected
    if (length(idx) == 1 && idx <= nrow(df)) {
      auth_user_detail_rv(as.list(df[idx, ]))
    } else {
      auth_user_detail_rv(NULL)
    }
  })

  output$auth_user_detail <- renderUI({
    if (!cops_guard_capability(authenticated, session_user, "auth:users:view", session,
                               session_token)) return(NULL)
    d <- auth_user_detail_rv()
    if (is.null(d)) return(p("Select a user."))
    u <- as.character(d$username)
    exists <- cops_server_user_exists(u)
    state <- cops_user_access_state(u)
    groups <- paste(cops_get_server_groups(u), collapse = ", ")
    sessions <- cops_session_count(u)
    credential_state <- cops_password_state(u)
    extra_caps <- cops_user_extra_capabilities(u)
    all_caps <- sort(cops_all_capabilities())

    choice_names <- lapply(all_caps, function(cap) {
      prefix <- sub(":.*$", "", cap)
      suffix <- sub("^[^:]*:", "", cap)
      desc <- tryCatch(cops_capability_description(cap),
                       error = function(e) "")
      HTML(paste0("<span class='cops-capability-prefix'>", prefix, "</span>",
                  suffix,
                  if (nzchar(desc))
                    paste0("<span class='cops-capability-desc'>",
                           htmltools::htmlEscape(desc), "</span>") else ""))
    })

    tagList(
      div(class = "cops-user-detail",
        h4(u),
        div(class = "cops-user-info",
          p(strong("Linux account: "), if (exists) "Found" else "Not found"),
          p(strong("COPS Access: "), state),
          p(strong("Password Credential: "), credential_state),
          p(strong("Groups: "), if (nzchar(groups)) groups else "-"),
          p(strong("Active Sessions: "), sessions)
        )
      ),
      if (session_capability_cached("auth:users:manage")) {
        tagList(
          hr(),
          h5("COPS capabilities (extra)"),
          div(class = "cops-capability-grid",
            checkboxGroupInput("auth_user_caps", NULL,
                               choiceNames = choice_names, choiceValues = all_caps,
                               selected = extra_caps, inline = TRUE)
          ),
          textInput("auth_user_reason", "Reason", value = "", placeholder = "Reason for change"),
          div(class = "cops-ds-flex-row",
            cops_action_button("auth_user_caps_apply", "Apply capabilities",
                         class = "btn btn-primary"),
            cops_action_button("auth_user_invite", if (state == "ALLOWED") "Re-invite" else "Invite / Allow", class = "btn btn-success"),
            if (state == "ALLOWED") cops_action_button("auth_user_send_ca", "Email HTTPS CA", class = "btn btn-primary") else NULL,
            cops_action_button("auth_user_ban", "Ban", class = "btn btn-danger"),
            cops_action_button("auth_user_remove", "Remove", class = "btn btn-warning"),
            cops_action_button("auth_user_revoke", "Revoke Sessions", class = "btn btn-secondary")
          )
        )
      } else NULL
    )
  })

  observeEvent(input$auth_user_invite, {
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    reason <- cops_or_dash(input$auth_user_reason, "admin invite")
    tryCatch({
      ares <- cops_api_auth_admin("user_allow",
        list(username = u, reason = reason), actor = session_user())
      if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                            "user_allow failed"))
      sent <- cops_send_access_approved_email(u)
      showNotification(
        if (sent) paste("Allowed and sent HTTPS CA to", u) else paste("Allowed", u, "but HTTPS CA email failed"),
        type = if (sent) "message" else "error", session = session)
      auth_user_detail_rv(NULL)
      auth_user_table_refresh(auth_user_table_refresh() + 1L)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  observeEvent(input$auth_user_send_ca, {
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token) ||
        !cops_guard_capability(authenticated, session_user, "auth:mail:test", session,
                               session_token)) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    limited <- cops_rate_limit_check(
      c(paste0("https-ca-admin:actor:", session_user()),
        paste0("https-ca-admin:recipient:", u)),
      max_attempts = 3L, window_seconds = 600)
    if (!isTRUE(limited$allowed)) {
      showNotification("CA resend is rate-limited; wait before retrying.",
                       type = "warning", session = session)
      return()
    }
    sent <- cops_send_https_ca_email(u, reason = paste0("admin_selected:", session_user()))
    showNotification(
      if (sent) paste("HTTPS CA sent to", u) else paste("Could not email HTTPS CA to", u),
      type = if (sent) "message" else "error", session = session)
  }, ignoreInit = TRUE)

  auth_user_ban_pending <- reactiveVal(NULL)

  observeEvent(input$auth_user_ban, {
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    nonce <- cops_confirm_new_nonce()
    auth_user_ban_pending(list(username = u, nonce = nonce))
    cops_browser_confirm(session,
      title = sprintf("Ban %s?", u),
      message = sprintf("Ban %s and revoke all active sessions? The user cannot sign in until re-invited.", u),
      confirm_label = "Ban User",
      severity = "danger",
      confirm_id = "auth_user_ban_confirm",
      cancel_id = "auth_user_ban_cancel",
      request_id = nonce,
      details = list(User = u,
                     Reason = cops_or_dash(input$auth_user_reason, "admin ban")))
  })

  observeEvent(input$auth_user_ban_cancel, {
    auth_user_ban_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$auth_user_ban_confirm, {
    staged <- auth_user_ban_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$auth_user_ban_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    auth_user_ban_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    u <- staged$username
    reason <- cops_or_dash(input$auth_user_reason, "admin invite")
    tryCatch({
      ares <- cops_api_auth_admin("user_ban",
        list(username = u, reason = reason), actor = session_user())
      if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                            "user_ban failed"))
      showNotification(paste("Banned", u, "and revoked sessions"), type = "message", session = session)
      auth_user_detail_rv(NULL)
      auth_user_table_refresh(auth_user_table_refresh() + 1L)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  auth_user_remove_pending <- reactiveVal(NULL)

  observeEvent(input$auth_user_remove, {
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    nonce <- cops_confirm_new_nonce()
    auth_user_remove_pending(list(username = u, nonce = nonce))
    cops_browser_confirm(session,
      title = sprintf("Remove %s?", u),
      message = sprintf("Remove %s from COPS access? The account and its grants are deleted.", u),
      confirm_label = "Remove User",
      severity = "danger",
      confirm_id = "auth_user_remove_confirm",
      cancel_id = "auth_user_remove_cancel",
      request_id = nonce,
      details = list(User = u,
                     Reason = cops_or_dash(input$auth_user_reason, "admin remove")))
  })

  observeEvent(input$auth_user_remove_cancel, {
    auth_user_remove_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$auth_user_remove_confirm, {
    staged <- auth_user_remove_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$auth_user_remove_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    auth_user_remove_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    u <- staged$username
    reason <- cops_or_dash(input$auth_user_reason, "admin remove")
    tryCatch({
      ares <- cops_api_auth_admin("user_remove",
        list(username = u, reason = reason), actor = session_user())
      if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                            "user_remove failed"))
      showNotification(paste("Removed", u, "from COPS access"), type = "message", session = session)
      auth_user_detail_rv(NULL)
      auth_user_table_refresh(auth_user_table_refresh() + 1L)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  auth_user_revoke_pending <- reactiveVal(NULL)

  observeEvent(input$auth_user_revoke, {
    if (!cops_guard_capability(authenticated, session_user, "auth:sessions:revoke", session,
                               session_token)) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    nonce <- cops_confirm_new_nonce()
    auth_user_revoke_pending(list(username = u, nonce = nonce))
    cops_browser_confirm(session,
      title = sprintf("Revoke sessions for %s?", u),
      message = sprintf("Immediately sign out %s on every device? The user can sign back in.", u),
      confirm_label = "Revoke Sessions",
      severity = "warning",
      confirm_id = "auth_user_revoke_confirm",
      cancel_id = "auth_user_revoke_cancel",
      request_id = nonce,
      details = list(User = u))
  })

  observeEvent(input$auth_user_revoke_cancel, {
    auth_user_revoke_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$auth_user_revoke_confirm, {
    staged <- auth_user_revoke_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$auth_user_revoke_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    auth_user_revoke_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "auth:sessions:revoke", session,
                               session_token)) return()
    u <- staged$username
    ares <- cops_api_auth_admin("sessions_revoke_user", list(username = u))
    if (isTRUE(ares$ok))
      showNotification(paste("Revoked sessions for", u), type = "message", session = session)
    else
      showNotification(paste("Session revoke failed:", cops_or_dash(ares$error$message, "error")),
                       type = "error", session = session)
  })

  observeEvent(input$auth_user_caps_apply, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    d <- auth_user_detail_rv()
    req(d)
    u <- as.character(d$username)
    reason <- cops_or_dash(input$auth_user_reason, "admin permission change")
    tryCatch({
      caps <- input$auth_user_caps
      if (is.null(caps)) caps <- character(0)
      ares <- cops_api_auth_admin("capabilities_set",
        list(username = u, capabilities = as.list(caps), reason = reason),
        actor = session_user())
      if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                            "capabilities_set failed"))
      showNotification(paste("Updated capabilities for", u), type = "message", session = session)
      auth_user_table_refresh(auth_user_table_refresh() + 1L)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  # --- COPS User Permissions editor -----------------------------------------

  perm_refresh <- reactiveVal(0L)

  observe({
    if (!session_capability_cached("auth:users:manage")) return()
    updateSelectizeInput(session, "perm_capabilities",
                         choices = cops_all_capabilities(),
                         selected = character(0))
    updateSelectizeInput(session, "perm_user_name",
                         choices = cops_linux_user_choices(),
                         selected = character(0),
                         options = list(placeholder = "Choose a Linux user...", create = FALSE))
  })

  output$perm_user_effective <- renderUI({
    if (!session_capability_cached("auth:users:manage")) {
      return(div(class = "cops-muted", "You do not have permission to manage COPS user permissions."))
    }
    u <- cops_or_dash(input$perm_user_name, "")
    if (!nzchar(u)) return(div(class = "cops-muted", "Select a Linux user to see their effective capabilities."))
    if (!cops_server_user_exists(u)) return(div(class = "cops-login-error", "Linux user not found"))

    caps <- cops_user_capabilities(u)
    extra <- cops_user_extra_capabilities(u)
    if (length(caps) == 1 && caps == "*") {
      return(div(strong("Effective: "), cops_pill("Full admin", "good")))
    }
    tagList(
      div(strong("Effective capabilities: "),
          if (length(caps) > 0) paste(caps, collapse = ", ") else "None"),
      div(strong("Application-only (extra): "),
          if (length(extra) > 0) paste(extra, collapse = ", ") else "None")
    )
  })

  output$perm_user_table <- DT::renderDT({
    if (!session_capability_cached("auth:users:view")) return(DT::datatable(data.frame(Note = character(0))))
    perm_refresh()
    q <- cops_or_dash(input$perm_search, "")
    df <- cops_user_capabilities_list(q, limit = 200L)
    if (nrow(df) == 0) df <- data.frame(username = character(), capability = character(),
                                         granted_by = character(), reason = character(),
                                         stringsAsFactors = FALSE)
    DT::datatable(df[, c("username", "capability", "granted_by", "granted_at", "reason"), drop = FALSE],
                  rownames = FALSE, options = list(pageLength = 15, order = list(list(0, "asc"))))
  })

  # Field-anchored username format check — same validator the grant
  # path runs; the existence check stays server-side (getent per
  # keystroke is too heavy).
  output$perm_user_name_msg <- renderUI({
    u <- trimws(cops_or_dash(input$perm_user_name, ""))
    if (!nzchar(u)) return(NULL)
    if (is.null(cops_validate_username(u)))
      return(div(class = "cops-field-error", role = "alert",
                 "Not a valid Linux username"))
    NULL
  })

  observeEvent(input$perm_grant, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    u <- cops_validate_username(input$perm_user_name)
    if (is.null(u)) {
      showNotification("Enter a valid Linux username", type = "error", session = session)
      return()
    }
    if (!cops_server_user_exists(u)) {
      showNotification("Linux user does not exist", type = "error", session = session)
      return()
    }
    caps <- input$perm_capabilities
    if (is.null(caps)) caps <- character(0)
    reason <- cops_or_dash(input$perm_reason, "")
    tryCatch({
      ares <- cops_api_auth_admin("capabilities_set",
        list(username = u, capabilities = as.list(caps), reason = reason),
        actor = session_user())
      if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                            "capabilities_set failed"))
      showNotification(paste("Updated permissions for", u), type = "message", session = session)
      perm_refresh(perm_refresh() + 1L)
      updateTextInput(session, "perm_user_name", value = u)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  perm_clear_pending <- reactiveVal(NULL)

  observeEvent(input$perm_clear, {
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    u <- cops_validate_username(input$perm_user_name)
    if (is.null(u)) {
      showNotification("Enter a valid Linux username", type = "error", session = session)
      return()
    }
    nonce <- cops_confirm_new_nonce()
    perm_clear_pending(list(username = u, nonce = nonce))
    cops_browser_confirm(session,
      title = sprintf("Clear extra permissions for %s?", u),
      message = sprintf("Remove all extra COPS capabilities granted to %s? Built-in role permissions are unaffected.", u),
      confirm_label = "Clear Permissions",
      severity = "warning",
      confirm_id = "perm_clear_confirm",
      cancel_id = "perm_clear_cancel",
      request_id = nonce,
      details = list(User = u))
  })

  observeEvent(input$perm_clear_cancel, {
    perm_clear_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$perm_clear_confirm, {
    staged <- perm_clear_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$perm_clear_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    perm_clear_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "auth:users:manage", session,
                               session_token)) return()
    u <- staged$username
    tryCatch({
      ares <- cops_api_auth_admin("capabilities_set",
        list(username = u, capabilities = list(),
             reason = "Clear all extra COPS permissions"),
        actor = session_user())
      if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                            "capabilities_set failed"))
      updateSelectizeInput(session, "perm_capabilities", selected = character(0))
      showNotification(paste("Cleared application permissions for", u), type = "message", session = session)
      perm_refresh(perm_refresh() + 1L)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  # --- Invitations ----------------------------------------------------------

  invitations_refresh <- reactiveVal(0L)
  invite_code_display <- reactiveVal(NULL)
  invitations_frame <- reactive({
    req(session_capability_cached("auth:enrollment"))
    invitations_refresh()
    cops_invitation_list(cops_or_dash(input$invite_search, ""), limit = 100L)
  })

  output$invite_code_display <- renderUI({
    req(session_capability_cached("auth:enrollment"))
    code <- invite_code_display()
    if (is.null(code)) return(NULL)
    div(class = "cops-ds-alert info",
      p(strong("Invitation code created. Copy it now — it will not be shown again.")),
      code(code),
      p(class = "cops-muted", "For user invitations the code is also emailed. For group invitations, share this code with the group members."))
  })

  output$invitations_table <- DT::renderDT({
    if (!session_capability_cached("auth:enrollment")) return(DT::datatable(data.frame(Note = character(0))))
    df <- invitations_frame()
    if (nrow(df) == 0) df <- data.frame(
      invitation_id = character(), type = character(), target = character(),
      role = character(), created_by = character(), created_at = character(),
      expires_at = character(), max_uses = integer(), use_count = integer(),
      status = character(), stringsAsFactors = FALSE)
    DT::datatable(df[, c("invitation_id", "type", "target", "role", "created_by",
                         "created_at", "expires_at", "max_uses", "use_count", "status"),
                      drop = FALSE],
                  rownames = FALSE, selection = "single",
                  options = list(pageLength = 10, order = list(list(5, "desc"))))
  })

  # Same check for user-type invitations — scoped to type=="user"
  # because the group path doesn't run cops_validate_username and this
  # form shouldn't enforce rules the API doesn't.
  output$invite_target_msg <- renderUI({
    if (!identical(cops_or_dash(input$invite_type, "user"), "user"))
      return(NULL)
    u <- trimws(cops_or_dash(input$invite_target, ""))
    if (!nzchar(u)) return(NULL)
    if (is.null(cops_validate_username(u)))
      return(div(class = "cops-field-error", role = "alert",
                 "Not a valid Linux username"))
    NULL
  })

  observeEvent(input$invite_create, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "auth:enrollment", session,
                               session_token)) return()
    type <- cops_or_dash(input$invite_type, "")
    target <- cops_or_dash(input$invite_target, "")
    reason <- cops_or_dash(input$invite_reason, "")
    actor <- session_user()
    tryCatch({
      if (type == "user") {
        u <- cops_validate_username(target)
        if (is.null(u)) stop("Enter a valid Linux username")
        if (!cops_server_user_exists(u)) stop("Linux user does not exist")
        ares <- cops_api_auth_admin("invitation_create",
          list(username = u, reason = reason), actor = actor)
        if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                              "invitation_create failed"))
        invite_code_display(NULL)
      } else if (type == "group") {
        role <- cops_or_dash(input$invite_role, "viewer")
        max_uses <- as.integer(input$invite_max_uses)
        if (is.na(max_uses) || max_uses < 1) stop("Max uses must be at least 1")
        expiry <- as.integer(input$invite_expiry_minutes)
        if (is.na(expiry) || expiry < 1) stop("Expiry must be at least 1 minute")
        ares <- cops_api_auth_admin("invitation_create_group",
          list(group = target, role = role, max_uses = max_uses,
               expiry_minutes = expiry), actor = actor)
        if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                              "invitation_create_group failed"))
        invite_code_display(cops_or_dash(ares$data$result, ""))
      } else {
        stop("Invalid invitation type")
      }
      invitations_refresh(invitations_refresh() + 1L)
      showNotification("Invitation created", type = "message", session = session)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })

  invite_revoke_pending <- reactiveVal(NULL)

  observeEvent(input$invite_revoke, {
    if (!cops_guard_capability(authenticated, session_user, "auth:enrollment", session,
                               session_token)) return()
    idx <- input$invitations_table_rows_selected
    df <- isolate(invitations_frame())
    if (is.null(idx) || length(idx) == 0 || idx > nrow(df)) {
      showNotification("Select an invitation to revoke", type = "warning", session = session)
      return()
    }
    # Resolve index -> server-side id and put the RESOLVED id in the
    # confirm: the invitations frame can shift between render and click,
    # so the operator must approve the actual target, not a stale index.
    id <- df$invitation_id[idx]
    nonce <- cops_confirm_new_nonce()
    invite_revoke_pending(list(id = id, nonce = nonce))
    cops_browser_confirm(session,
      title = "Revoke invitation?",
      message = sprintf("Revoke invitation %s? The code can no longer be redeemed.", id),
      confirm_label = "Revoke",
      severity = "warning",
      confirm_id = "invite_revoke_confirm",
      cancel_id = "invite_revoke_cancel",
      request_id = nonce,
      details = list(Invitation = id))
  })

  observeEvent(input$invite_revoke_cancel, {
    invite_revoke_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$invite_revoke_confirm, {
    staged <- invite_revoke_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$invite_revoke_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    invite_revoke_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "auth:enrollment", session,
                               session_token)) return()
    id <- staged$id
    tryCatch({
      ares <- cops_api_auth_admin("invitation_revoke",
        list(invitation_id = id), actor = session_user())
      if (!isTRUE(ares$ok)) stop(cops_or_dash(ares$error$message,
                                            "invitation_revoke failed"))
      invitations_refresh(invitations_refresh() + 1L)
      showNotification("Invitation revoked", type = "message", session = session)
    }, error = function(e) {
      showNotification(conditionMessage(e), type = "error", session = session)
    })
  })



  # --- Color scheme editor ---------------------------------------------------

  cops_color_input_id <- function(section, name) {
    paste0("cfg_color_", section, "_", gsub("[^A-Za-z0-9]+", "_", name, perl = TRUE))
  }

  cops_cfg_theme_input_id  <- function(section) paste0("cfg_theme_", section)
  cops_cfg_metric_theme_id <- function(mode)  paste0("cfg_metric_theme_", mode)
  cops_cfg_reset_section_id <- function(section) paste0("cfg_color_reset_", section)
  cops_cfg_reset_metric_id  <- function(mode)  paste0("cfg_color_reset_metric_", mode)

  cops_cfg_color_values <- function(section, defaults) {
    saved <- as.list(isolate(cfg_color_state[[section]]$colors))
    vals <- sapply(names(defaults), function(state) {
      id <- cops_color_input_id(section, state)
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

  # Prefer the palette the JS edit handler ships with each qualifying edit
  # (cfg_color_pending_<sec>): it is a DOM snapshot keyed by canonical
  # state name, immune to Shiny's debounced hex-input delivery.  Fall back
  # to input$ reads when no payload exists (e.g. explicit Custom pick).
  cops_cfg_pending_colors <- function(section, defaults) {
    pending <- input[[paste0("cfg_color_pending_", section)]]
    if (is.list(pending) && length(pending)) {
      res <- defaults
      for (nm in names(pending)) {
        if (nm %in% names(res)) {
          v <- toupper(trimws(as.character(pending[[nm]])[1] %||% ""))
          if (grepl("^#[0-9A-F]{6}$", v)) res[[nm]] <- v
        }
      }
      return(res)
    }
    cops_cfg_color_values(section, defaults)
  }

  cops_cfg_metric_preview_style <- function(mode, theme) {
    stops <- cops_metric_palette(mode, theme, n = 12)
    grad <- paste(stops, collapse = ", ")
    paste0("background: linear-gradient(90deg, ", grad, ");",
           "height: 20px; border-radius: 3px; border: 1px solid var(--cops-border-2);",
           "margin-top: 10px; position: relative;")
  }

  output$cfg_color_scheme <- renderUI({
    config_reload()
    cfg_color_preview_trigger()
    if (!session_capability_cached("*")) {
      return(div(class = "cops-muted", "Color scheme editing requires admin rights."))
    }

    cat_sections <- list(
      list(name = "slurm",    label = "Slurm states"),
      list(name = "health",   label = "Health states"),
      list(name = "profiles", label = "Profiles")
    )

    metric_sections <- list(
      list(name = "cpu",         label = "CPU utilization"),
      list(name = "gpu",         label = "GPU utilization"),
      list(name = "temperature", label = "Temperature"),
      list(name = "power",       label = "Power")
    )

    tagList(
      tags$script(HTML(paste0(
        # A manual edit flips the section theme to Custom and ships the
        # visible palette with the flip — the debounced hex inputs can
        # still be in flight when the theme change reaches the server, so
        # the server must not re-read input$ at flip time.
        "function copsColorFlipCustom(el){",
        "  var s=el.getAttribute('data-section'); if(!s) return;",
        "  var sec=$(el).closest('.cops-color-section');",
        "  var pal={};",
        "  sec.find('.cops-color-hex').each(function(){",
        "    var n=this.getAttribute('data-name'); if(n) pal[n]=this.value;",
        "  });",
        "  if(window.Shiny&&Shiny.setInputValue){",
        "    Shiny.setInputValue('cfg_color_pending_'+s,pal,{priority:'event'});",
        "  }",
        "  var t=$('#cfg_theme_'+s);",
        "  if(t.val()!=='custom'){t.val('custom'); t.trigger('change');}",
        "}",
        "$(document).on('change','.cops-color-section select[id^=cfg_theme_]',function(){",
        "  if(this.value!=='custom')return;",
        "  var sec=$(this).closest('.cops-color-section');",
        "  var pal={};",
        "  sec.find('.cops-color-hex').each(function(){",
        "    var n=this.getAttribute('data-name'); if(n) pal[n]=this.value;",
        "  });",
        "  if(window.Shiny&&Shiny.setInputValue){",
        "    Shiny.setInputValue('cfg_color_pending_'+this.id.replace(/^cfg_theme_/,''),pal,{priority:'event'});",
        "  }",
        "});",
        "$(document).on('input','.cops-color-input',function(){",
        "  var v=this.value.toUpperCase();",
        "  var h=$('#'+this.id+'_hex');",
        "  if((h.val()||'').toUpperCase()!==v){h.val(v).trigger('input').trigger('change');}",
        "  $(this).closest('.cops-color-row').find('.cops-color-swatch').css('background',v);",
        "  var p=this.getAttribute('data-preset');",
        "  if(p&&v!==p){copsColorFlipCustom(this);}",
        "});",
        "$(document).on('input','.cops-color-hex',function(){",
        "  if(!/^#[0-9A-Fa-f]{6}$/.test(this.value))return;",
        "  var v=this.value.toUpperCase();",
        "  var c=$('#'+this.id.replace(/_hex$/,''));",
        "  if((c.val()||'').toUpperCase()!==v){c.val(v).trigger('input').trigger('change');}",
        "  $(this).closest('.cops-color-row').find('.cops-color-swatch').css('background',v);",
        "  var p=this.getAttribute('data-preset');",
        "  if(p&&v!==p){copsColorFlipCustom(this);}",
        "});"
      ))),

      lapply(cat_sections, function(sec) {
        theme <- isolate(cfg_color_state[[sec$name]]$theme)
        saved <- isolate(as.list(cfg_color_state[[sec$name]]$colors))
        defaults <- cops_section_defaults(sec$name)
        current <- cops_categorical_palette(sec$name, theme, saved)
        preset <- if (identical(theme, "custom")) current else cops_categorical_palette(sec$name, theme, as.list(defaults))

        div(class = "cops-color-section",
            div(class = "cops-color-section-head",
                h4(sec$label),
                div(class = "cops-color-section-controls",
                    tags$span(class = "cops-color-theme-label", "Theme:"),
                    selectInput(inputId = cops_cfg_theme_input_id(sec$name), label = NULL,
                                choices = COPS_CATEGORICAL_THEME_CHOICES,
                                selected = theme, width = "180px", selectize = FALSE),
                    cops_action_button(inputId = cops_cfg_reset_section_id(sec$name), label = "Reset",
                                 class = "btn btn-sm btn-default")
                )
            ),
            div(class = "cops-color-grid",
                lapply(names(current), function(state) {
                  id <- cops_color_input_id(sec$name, state)
                  val <- toupper(current[[state]])
                  preset_val <- toupper(preset[[state]])
                  # Profile keys render as human profile names (the raw-key
                  # leak was a noted defect); other sections keep state names.
                  state_label <- if (identical(sec$name, "profiles"))
                    tryCatch(cops_profile_label(state),
                             error = function(e) cops_display_label(state))
                    else state
                  div(class = "cops-color-row",
                      span(class = "cops-color-row-label",
                           title = if (!identical(state_label, state)) state else NULL,
                           state_label),
                      if (isTRUE(cops_admin_center_enabled()))
                        cops_admin_contrast_chip(val) else NULL,
                      span(class = "cops-color-swatch",
                           style = sprintf("display:inline-block;width:24px;height:18px;background:%s;border:1px solid #555;border-radius:3px;vertical-align:middle;", val)),
                      tags$input(id = id, type = "color", value = val,
                                 class = "cops-color-input cops-native-color",
                                 `data-section` = sec$name,
                                 `data-preset`  = preset_val,
                                 style = "width:40px;height:24px;padding:0;border:1px solid var(--cops-border);"),
                      tags$input(id = paste0(id, "_hex"), type = "text", value = val,
                                 class = "shiny-input-text cops-color-hex form-control",
                                 `data-section` = sec$name,
                                 `data-name`    = state,
                                 `data-preset`  = preset_val,
                                 style = "width:90px;display:inline-block;font-family:var(--cops-mono);font-size:11px;margin-left:6px;")
                  )
                })
            )
        )
      }),

      lapply(metric_sections, function(sec) {
        theme <- isolate(cfg_color_state$metrics[[sec$name]]$theme)
        div(class = "cops-color-section",
            div(class = "cops-color-section-head",
                h4(sec$label),
                div(class = "cops-color-section-controls",
                    tags$span(class = "cops-color-theme-label", "Theme:"),
                    selectInput(inputId = cops_cfg_metric_theme_id(sec$name), label = NULL,
                                choices = COPS_METRIC_THEME_CHOICES[[sec$name]],
                                selected = theme, width = "180px", selectize = FALSE),
                    cops_action_button(inputId = cops_cfg_reset_metric_id(sec$name), label = "Reset",
                                 class = "btn btn-sm btn-default")
                )
            ),
            div(class = "cops-metric-preview", style = cops_cfg_metric_preview_style(sec$name, theme),
                div(class = "cops-metric-preview-label cops-metric-preview-0", "0%"),
                div(class = "cops-metric-preview-label cops-metric-preview-100", "100%")
            )
        )
      }),

      br(),
      div(class = "cops-toolbar-left",
          cops_action_button("cfg_color_save", "Save", class = "btn btn-sm btn-success"),
          cops_action_button("cfg_color_reset", "Reset to defaults", class = "btn btn-sm btn-danger")
      ),
      br()
    )
  })

  # --- Theme / Reset observers -------------------------------------------------

  # Categorical sections: theme dropdown sets the live preview.
  lapply(c("slurm", "health", "profiles"), function(section) {
    local({
      sec <- section
      observeEvent(input[[cops_cfg_theme_input_id(sec)]], {
        if (!cops_guard_capability(authenticated, session_user, "*", session,
                                   session_token)) return()
        theme <- input[[cops_cfg_theme_input_id(sec)]]
        if (is.null(theme) || !nzchar(theme)) return()

        current <- isolate(cfg_color_state[[sec]]$theme)
        if (identical(theme, current)) {
          cops_theme_log("theme dropdown ignored for ", sec, " (already ", theme, ")")
          return()
        }

        defaults <- as.list(cops_section_defaults(sec))
        if (identical(theme, "custom")) {
          # Custom means "keep the currently displayed UI colours".
          # Reached when the user picks Custom explicitly or when the JS
          # colour-input handler flips the dropdown after a manual edit.
          # Prefer the palette shipped with the flip (cfg_color_pending_*)
          # — debounced hex inputs can still be in flight when this change
          # arrives, so input$ reads here can be stale.
          cfg_color_state[[sec]]$theme <- "custom"
          cfg_color_state[[sec]]$colors <- cops_cfg_pending_colors(sec, defaults)
          cops_theme_log("set section ", sec, " to Custom from inputs")
        } else {
          # Apply a predefined preset.  Saved colours are intentionally ignored
          # so the theme always wins over any previous custom palette.
          new <- cops_categorical_palette(sec, theme, NULL)
          cfg_color_state[[sec]]$theme <- theme
          cfg_color_state[[sec]]$colors <- as.list(new)[names(defaults)]
          cops_theme_log("applied theme ", theme, " to section ", sec)
        }

        # Push the live palette into the runtime globals so the rack, node
        # drawer and topology update immediately.
        cops_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # Metric sections: theme dropdown updates the live preview.
  lapply(COPS_METRIC_MODES, function(mode) {
    local({
      m <- mode
      observeEvent(input[[cops_cfg_metric_theme_id(m)]], {
        if (!cops_guard_capability(authenticated, session_user, "*", session,
                                   session_token)) return()
        theme <- input[[cops_cfg_metric_theme_id(m)]]
        if (is.null(theme) || !nzchar(theme)) return()

        current <- isolate(cfg_color_state$metrics[[m]]$theme)
        if (identical(theme, current)) return()

        cfg_color_state$metrics[[m]]$theme <- theme
        cops_theme_log("applied metric theme ", theme, " to ", m)
        cops_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # Per-section reset buttons.
  lapply(c("slurm", "health", "profiles"), function(section) {
    local({
      sec <- section
      default_theme <- switch(sec,
                              slurm    = "cops_default",
                              health   = "semantic_dark",
                              profiles = "dark3")
      defaults <- cops_section_defaults(sec)
      observeEvent(input[[cops_cfg_reset_section_id(sec)]], {
        if (!cops_guard_capability(authenticated, session_user, "*", session,
                                   session_token)) return()
        cfg_color_state[[sec]]$theme <- default_theme
        cfg_color_state[[sec]]$colors <- as.list(defaults)
        cops_theme_log("reset section ", sec, " to default theme ", default_theme)
        cops_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # Per-metric reset buttons.
  lapply(COPS_METRIC_MODES, function(mode) {
    local({
      m <- mode
      default_theme <- "green_red"
      observeEvent(input[[cops_cfg_reset_metric_id(m)]], {
        if (!cops_guard_capability(authenticated, session_user, "*", session,
                                   session_token)) return()
        cfg_color_state$metrics[[m]]$theme <- default_theme
        cops_theme_log("reset metric ", m, " to default theme ", default_theme)
        cops_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
        cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)
      }, ignoreInit = TRUE)
    })
  })

  # --- Save / Global reset -----------------------------------------------------

  observeEvent(input$cfg_color_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()

    defaults <- list(
      slurm    = COPS_SLURM_DEFAULTS,
      health   = COPS_HEALTH_DEFAULTS,
      profiles = COPS_PROFILE_DEFAULTS
    )

    # Merge the current UI values into the live state.
    # For predefined themes we keep the exact generated palette (the theme is
    # authoritative).  For custom themes we re-read the colour inputs so any
    # last-second edits are captured.
    for (sec in names(defaults)) {
      current_theme <- isolate(cfg_color_state[[sec]]$theme)
      cfg_color_state[[sec]]$theme <- current_theme
      cfg_color_state[[sec]]$colors <- if (identical(current_theme, "custom")) {
        cops_cfg_pending_colors(sec, defaults[[sec]])
      } else {
        as.list(isolate(cfg_color_state[[sec]]$colors))
      }
    }

    for (m in COPS_METRIC_MODES) {
      cfg_color_state$metrics[[m]]$theme <- isolate(cfg_color_state$metrics[[m]]$theme)
    }

    scheme <- isolate(reactiveValuesToList(cfg_color_state))
    cfg <- cops_load_clusters()
    cfg <- cops_save_color_scheme(cfg, scheme)

    if (isTRUE(cops_save_clusters(cfg))) {
      config_reload(config_reload() + 1)
      cops_audit_log("color_scheme_update", result = "success",
                    actor = cops_or_dash(session_user(), "user"), session_id = session_id)
      showNotification("Color scheme saved", type = "message", duration = 3)
    } else {
      showNotification("Failed to save color scheme", type = "error", duration = 5)
    }
  }, ignoreInit = TRUE)

  cfg_color_reset_pending <- reactiveVal(NULL)

  observeEvent(input$cfg_color_reset_cancel, {
    cfg_color_reset_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_color_reset_confirm, {
    staged <- cfg_color_reset_pending()
    cfg_color_reset_pending(NULL)
    if (is.null(staged) ||
        !cops_confirm_ok(input$cfg_color_reset_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    cops_confirm_dismiss(session)
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    defaults <- cops_default_color_scheme()
    cfg_color_state$slurm    <- defaults$slurm
    cfg_color_state$health   <- defaults$health
    cfg_color_state$profiles <- defaults$profiles
    cfg_color_state$metrics  <- defaults$metrics
    cops_theme_log("global reset to default color scheme")
    cops_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
    cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)

    cfg <- cops_load_clusters()
    cfg <- cops_save_color_scheme(cfg, defaults)
    if (isTRUE(cops_save_clusters(cfg))) {
      config_reload(config_reload() + 1)
      showNotification("Color scheme reset to defaults", type = "message", duration = 3)
    } else {
      showNotification("Failed to reset color scheme", type = "error", duration = 5)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_color_reset, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    # Admin Center: destructive reset goes through the confirm funnel with
    # a readable diff of what each palette becomes.
    if (isTRUE(cops_admin_center_enabled())) {
      defaults <- cops_default_color_scheme()
      nonce <- cops_confirm_new_nonce()
      cfg_color_reset_pending(list(nonce = nonce))
      cops_browser_confirm(session,
        title = "Reset all palettes to defaults",
        message = "Every palette — status, profiles, and all metric ramps — is replaced by its default theme and saved immediately.",
        confirm_label = "Reset all to defaults",
        severity = "danger",
        confirm_id = "cfg_color_reset_confirm",
        cancel_id = "cfg_color_reset_cancel",
        request_id = nonce,
        details = list(
          "Slurm states" = cops_or_dash(defaults$slurm$theme, "default"),
          "Health states" = cops_or_dash(defaults$health$theme, "default"),
          "Profiles" = cops_or_dash(defaults$profiles$theme, "default"),
          "Metric ramps" = "green_red"))
      return()
    }
    defaults <- cops_default_color_scheme()
    cfg_color_state$slurm    <- defaults$slurm
    cfg_color_state$health   <- defaults$health
    cfg_color_state$profiles <- defaults$profiles
    cfg_color_state$metrics  <- defaults$metrics
    cops_theme_log("global reset to default color scheme")
    cops_refresh_color_globals(list(color_scheme = reactiveValuesToList(cfg_color_state)))
    cfg_color_preview_trigger(cfg_color_preview_trigger() + 1)

    cfg <- cops_load_clusters()
    cfg <- cops_save_color_scheme(cfg, defaults)
    if (isTRUE(cops_save_clusters(cfg))) {
      config_reload(config_reload() + 1)
      showNotification("Color scheme reset to defaults", type = "message", duration = 3)
    } else {
      showNotification("Failed to reset color scheme", type = "error", duration = 5)
    }
  }, ignoreInit = TRUE)

  # --- Notification controls -------------------------------------------------
  observeEvent(input$cfg_notify_test, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "notifications:test", session,
                               session_token)) return()
    result <- tryCatch(cops_notify_send_test(), error = function(error) {
      showNotification(conditionMessage(error), type = "error", duration = 7)
      NULL
    })
    if (is.null(result)) return()
    status <- result$status
    label <- if (identical(status, "SENT")) "accepted by local sendmail" else tolower(status)
    detail <- cops_or_dash(result$error_summary, "")
    showNotification(paste0("Test email ", label, " for ", result$recipient,
      if (nzchar(detail)) paste0(": ", detail) else ""),
      type = if (identical(status, "SENT")) "message" else "warning", duration = 7)
    cops_audit_log("notification_test", result = status, actor = session_role(),
                  session_id = session_id, target = result$recipient)
    notify_ui_trigger(isolate(notify_ui_trigger()) + 1L)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_notify_process, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "notifications:manage", session,
                               session_token)) return()
    cops_notify_process_outbox(limit = 100)
    showNotification("Outbox processed", type = "message", duration = 3)
    notify_ui_trigger(isolate(notify_ui_trigger()) + 1L)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_notify_weekly, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "notifications:test", session,
                               session_token)) return()
    weekly <- cops_notify_weekly_report(send = FALSE)
    showNotification(sprintf("Weekly report dry-run: %d Critical, %d High, %d Recovered",
      weekly$critical, weekly$high, weekly$recovered), type = "message", duration = 6)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_notify_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "notifications:manage", session,
                               session_token)) return()
    save_state <- session$userData$notify_save_state
    set_state <- function(ok, errors = list(), detail = character(0)) {
      if (!is.null(save_state)) {
        save_state(list(ok = ok, errors = errors, detail = detail))
      }
    }

    # Build a candidate copy so a failed validation cannot corrupt the active
    # in-memory configuration.
    new_cfg <- COPS_NOTIFICATION_CFG
    new_cfg$enabled <- isTRUE(input$cfg_notify_enabled)
    if (!nzchar(trimws(Sys.getenv("COPS_NOTIFY_TEST_RECIPIENT", "")))) {
      new_cfg$test_recipient <- as.character(input$cfg_notify_test_recipient)[1]
    }
    tz_pick <- cops_or_dash(input$cfg_notify_display_timezone, "")
    if (nzchar(tz_pick) && tz_pick %in% OlsonNames()) {
      new_cfg$display_timezone <- tz_pick
    }
    new_cfg$delivery$max_per_recipient_per_hour <- input$cfg_notify_max_per_hour
    new_cfg$delivery$max_pending_per_recipient <- input$cfg_notify_max_pending

    for (rule in names(new_cfg$rules)) {
      val <- input[[paste0("cfg_notify_rule_", rule)]]
      if (!is.null(val)) new_cfg$rules[[rule]]$enabled <- isTRUE(val)
      preset <- input[[paste0("cfg_notify_rule_", rule, "_preset")]]
      mapped <- if (!is.null(preset)) cops_notify_interval_from_preset(preset) else NULL
      if (!is.null(mapped)) {
        new_cfg$rules[[rule]]$repeat_days <- mapped[1]
        new_cfg$rules[[rule]]$repeat_hours <- mapped[2]
        new_cfg$rules[[rule]]$repeat_minutes <- mapped[3]
      } else {
        for (field in c("repeat_days", "repeat_hours", "repeat_minutes")) {
          pick <- input[[paste0("cfg_notify_rule_", rule, "_", field)]]
          if (!is.null(pick)) {
            new_cfg$rules[[rule]][[field]] <- suppressWarnings(as.integer(pick)[1])
          }
        }
      }
    }

    errors <- list()
    for (group in names(new_cfg$groups)) {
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
      bad <- Filter(Negate(cops_email_valid), unlist(recipients))
      if (length(bad)) {
        errors[[group]] <- sprintf("Invalid recipient address: %s",
                                   paste(bad, collapse = ", "))
      }
      new_cfg$groups[[group]]$enabled <- isTRUE(enabled)
      new_cfg$groups[[group]]$recipients <- recipients
    }
    if (length(errors)) {
      set_state(FALSE, errors = errors)
      showNotification("Notification settings not saved — invalid recipient addresses",
                       type = "error", duration = 7)
      cops_audit_log("notification_config_save", actor = session_role(),
                    session_id = session_id, result = "validation_failed")
      return()
    }

    # Human-readable change list for the aria-live result region.
    changes <- character(0)
    if (!identical(new_cfg$enabled, COPS_NOTIFICATION_CFG$enabled)) {
      changes <- c(changes, if (new_cfg$enabled) "notifications enabled" else "notifications disabled")
    }
    if (!identical(cops_or_dash(new_cfg$display_timezone, ""),
                   cops_or_dash(COPS_NOTIFICATION_CFG$display_timezone, ""))) {
      changes <- c(changes, paste("display timezone", new_cfg$display_timezone))
    }
    for (rule in names(new_cfg$rules)) {
      old <- COPS_NOTIFICATION_CFG$rules[[rule]]; new <- new_cfg$rules[[rule]]
      if (!identical(isTRUE(old$enabled), isTRUE(new$enabled))) {
        changes <- c(changes, sprintf("%s %s", rule,
                                      if (isTRUE(new$enabled)) "enabled" else "disabled"))
      }
      if (!identical(c(old$repeat_days, old$repeat_hours, old$repeat_minutes),
                     c(new$repeat_days, new$repeat_hours, new$repeat_minutes))) {
        changes <- c(changes, sprintf("%s interval %dd/%dh/%dm", rule,
          new$repeat_days %||% 0L, new$repeat_hours %||% 0L, new$repeat_minutes %||% 0L))
      }
    }
    for (group in names(new_cfg$groups)) {
      old <- COPS_NOTIFICATION_CFG$groups[[group]]; new <- new_cfg$groups[[group]]
      if (!identical(unlist(old$recipients %||% list()), unlist(new$recipients %||% list()))) {
        changes <- c(changes, sprintf("%s recipients (%d)", group,
                                      length(new$recipients %||% list())))
      }
      if (!identical(isTRUE(old$enabled), isTRUE(new$enabled))) {
        changes <- c(changes, sprintf("%s group %s", group,
                                      if (isTRUE(new$enabled)) "enabled" else "disabled"))
      }
    }
    if (!length(changes)) changes <- "no changes"

    if (cops_save_notification_config(new_cfg)) {
      set_state(TRUE, detail = changes)
      config_reload(config_reload() + 1)
      notify_ui_trigger(isolate(notify_ui_trigger()) + 1L)
      showNotification("Notification settings saved", type = "message", duration = 3)
      cops_audit_log("notification_config_save", actor = session_role(),
                    session_id = session_id, result = "success")
    } else {
      set_state(FALSE, detail = "Failed to write the notification configuration file")
      showNotification("Failed to save notification settings", type = "error", duration = 5)
    }
  }, ignoreInit = TRUE)

  output$inventory_view <- renderUI({
    req(session_capability_cached("inventory:view"))
    # Administration Center (Phase C): Infra > Assets mounts the rebuilt
    # body — compact strip, saved-filter chips, Bulk tools menu.  The
    # flag-OFF legacy markup below is untouched.
    if (isTRUE(cops_admin_center_enabled()))
      return(cops_admin_assets_ui())
    div(class = "cops-asset-shell",
      div(class = "cops-asset-hero",
        div(class = "cops-asset-hero-copy",
          div(class = "cops-asset-hero-icon", icon("server")),
          div(
            div(class = "cops-asset-eyebrow", "Configuration · Source of truth"),
            tags$h2("Data Center Asset Inventory"),
            tags$p(
              "Manage physical placement, connectivity, access paths, and lifecycle records from one workspace."
            )
          )
        ),
        div(class = "cops-asset-hero-tags",
          span(icon("database"), " Authoritative rack inventory"),
          span(icon("archive"), " Preserved retirement records")
        )
      ),
      uiOutput("cfg_inventory_kpis"),
      div(class = "cops-asset-tabs",
        tabsetPanel(id = "cfg_inventory_asset_tabs", type = "tabs",
          tabPanel("Active Inventory",
            div(class = "cops-asset-panel",
              `data-batch-scope` = "inv_",
              `data-check-input` = "inv_batch_selection",
              div(class = "cops-asset-panel-head",
                div(
                  div(class = "cops-asset-panel-eyebrow", "Active estate"),
                  tags$h3("Managed assets"),
                  tags$p(
                    "Canonical rack inventory — registry placement truth exported to racks.csv (hostname,KH,RU,H). Live agents report hostname, detected BMC, and profile; placement and the canonical BMC assignment remain operator-owned."
                  )
                ),
                div(class = "cops-asset-panel-tools",
                  uiOutput("cfg_inv_csv_sync"),
                  span(class = "cops-asset-panel-chip", icon("circle-check"), " Validated records"))
              ),
              div(class = "cops-asset-toolbar",
                div(class = "cops-asset-actions",
                  actionButton("cfg_inv_add", "Add asset",
                               class = "btn btn-sm btn-primary", icon = icon("plus")),
                  actionButton("cfg_inv_bulk", "Bulk edit",
                               class = "btn btn-sm btn-default", icon = icon("table-list")),
                  cops_action_button("cfg_inv_refresh", "Refresh data",
                               class = "btn btn-sm btn-default", icon = icon("sync")),
                  downloadButton("cfg_inv_export_csv", "Export CSV",
                                 class = "btn btn-sm btn-default",
                                 icon = icon("file-csv")),
                  downloadButton("cfg_inv_export", "Export Bundle",
                                 class = "btn btn-sm btn-default",
                                 icon = icon("download")),
                  actionButton("cfg_inv_import_show", "Import",
                               class = "btn btn-sm btn-default", icon = icon("upload")),
                  actionButton("cfg_inv_csv_import_show", "Import CSV",
                               class = "btn btn-sm btn-default",
                               icon = icon("file-import"),
                               title = "Normalize/repair a CSV inventory — ambiguous rows are quarantined, never guessed")
                ),
                div(class = "cops-asset-filters",
                  div(class = "cops-asset-search",
                    textInput("cfg_inv_search", "Find asset", value = "",
                              placeholder = "Hostname, rack, cluster, IP…")),
                  selectInput("cfg_inv_record_status", "Record health",
                              choices = c("Complete records first" = "complete_first",
                                          "Complete only" = "complete_only",
                                          "Needs attention only" = "incomplete_only",
                                          "All records" = "all"),
                              selected = "complete_first"),
                  selectInput("cfg_inv_placement", "Placement",
                              choices = c("All" = "", "Placed" = "placed",
                                          "Not placed" = "not_placed"),
                              selected = "")
                ),
              ),
              div(class = "cops-asset-table-wrap",
                  `data-profile-input` = "inv_profile_set",
                  uiOutput("cfg_inventory_table")),
              uiOutput("cfg_inventory_result")
            )
          ),
          tabPanel("Retired Assets",
            div(class = "cops-asset-panel cops-asset-panel-retired",
              div(class = "cops-asset-panel-head",
                div(
                  div(class = "cops-asset-panel-eyebrow", "Lifecycle archive"),
                  tags$h3("Retired assets"),
                  tags$p(
                    "Preserved final records for assets removed from active inventory, including legacy equipment that predates COPS."
                  )
                ),
                div(class = "cops-asset-panel-tools",
                  span(class = "cops-asset-panel-chip is-retired", icon("shield-alt"), " Protected archive"),
                  actionButton("retired_add_legacy", "Add legacy asset",
                               icon = icon("plus"), class = "btn btn-sm btn-primary"),
                  actionButton("retired_edit_selected", "Edit selected",
                               icon = icon("pen"), class = "btn btn-sm btn-default")
                )
              ),
              uiOutput("retired_inventory_summary"),
              div(class = "cops-asset-table-wrap cops-retired-table-card",
                DT::DTOutput("retired_inventory_table")
              )
            )
          )
        )
      )
    )
  })

  # --- Config: inventory export / import -----------------------------------

  # Canonical CSV export — exactly racks.csv content after a LOCAL live
  # sync (registry + file only, never a network call).  The artifact is
  # the 4-column contract (hostname,KH,RU,H) — copied verbatim so the
  # download is byte-identical to the controlled export.
  output$cfg_inv_export_csv <- downloadHandler(
    filename = function() {
      paste0("cops-inventory-", format(Sys.time(), "%Y%m%d-%H%M%S"), ".csv")
    },
    content = function(file) {
      if (!session_capability_allowed("inventory:view")) return()
      racks_path <- tryCatch(cops_racks_path(), error = function(e) NULL)
      tryCatch(cops_inventory_live_sync_routed(racks_path, session_token()),
               error = function(e)
                 cops_swallow_log("export live sync", e))
      if (!is.null(racks_path) && file.exists(racks_path)) {
        writeLines(readLines(racks_path, warn = FALSE), file,
                   useBytes = TRUE)
      } else {
        writeLines(COPS_RACKS_CSV_HEADER, file)
      }
    },
    contentType = "text/csv"
  )

  output$cfg_inv_export <- downloadHandler(
    filename = function() {
      paste0("cops-inventory-", format(Sys.time(), "%Y%m%d-%H%M%S"), ".json")
    },
    content = function(file) {
      if (!session_capability_allowed("inventory:view")) return()
      # Force a live-truth pass so the export reflects current agent
      # facts, not a pending coalesced write.
      tryCatch(cops_inventory_live_sync_routed(
        tryCatch(cops_racks_path(), error = function(e) NULL), session_token()),
        error = function(e) NULL)
      json <- cops_inventory_export_bundle()
      writeLines(json, file, useBytes = TRUE)
    },
    contentType = "application/json"
  )


  observeEvent(input$cfg_inv_import_show, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    showModal(modalDialog(
      title = "Import Inventory Bundle",
      size = "m",
      easyClose = TRUE,
      footer = modalButton("Cancel"),
      div(class = "cops-form-note",
          icon("info-circle"),
          div(
            strong("Import an active + retired inventory bundle."),
            " The current racks.csv will be backed up before it is overwritten. Retired records that already exist will be skipped."
          )),
      fileInput("cfg_inv_import_file", "Bundle file (.json)",
                accept = c(".json", "application/json"), multiple = FALSE)
    ))
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_inv_import_file, {
    req(input$cfg_inv_import_file)
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    if (cops_tm_blocked()) return()
    pending_action(list(type = "inv_import",
                        datapath = input$cfg_inv_import_file$datapath,
                        name = cops_or_dash(input$cfg_inv_import_file$name,
                                            "uploaded bundle"),
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_inventory_import <- function(path) {
    ok <- tryCatch({
      result <- cops_inventory_import_bundle(path, actor = cops_or_dash(session_user(), "user"))
      result
    }, error = function(e) {
      list(error = conditionMessage(e))
    })
    removeModal()
    if (!is.null(ok$error)) {
      showNotification(paste("Import failed:", ok$error), type = "error", duration = 8)
    } else {
      showNotification(
        sprintf("Imported %d active rows; %d retired records written, %d skipped.",
                ok$active, ok$retired_written, ok$retired_skipped),
        type = "message", duration = 5)
      inv_table_trigger(inv_table_trigger() + 1L)
      retired_trigger(retired_trigger() + 1L)
      layout_trigger(layout_trigger() + 1L)
      cops_audit_log("inventory_import", actor = cops_or_dash(session_user(), "user"),
                     session_id = session_id, result = "success", target = "bundle")
    }
  }

  # --- CSV import with normalization preview --------------------------------
  # Explicit operator action: paste/upload a CSV, review the per-row
  # KEEP/REPAIR/QUARANTINE/DROP-EMPTY report, then Apply writes racks.csv.
  # QUARANTINE rows are never written — they land in a sidecar report.
  csv_import_state <- reactiveVal(NULL)

  observeEvent(input$cfg_inv_csv_import_show, {
    if (!cops_guard_capability(authenticated, session_user,
                               "inventory:import", session,
                               session_token)) return()
    csv_import_state(NULL)
    showModal(modalDialog(
      title = "Import Inventory CSV",
      size = "l",
      easyClose = TRUE,
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("cfg_inv_csv_apply", "Apply Normalized Rows",
                     class = "btn btn-success")),
      div(class = "cops-muted",
          "Rows are normalized to the canonical schema. Ambiguous rows are ",
          "quarantined — never guessed and never written."),
      fileInput("cfg_inv_csv_file", "CSV file", accept = c(".csv", "text/csv"),
                multiple = FALSE),
      textAreaInput("cfg_inv_csv_text", "…or paste CSV",
                    rows = 8, width = "100%"),
      cops_action_button("cfg_inv_csv_preview", "Preview",
                   class = "btn btn-sm btn-default"),
      uiOutput("cfg_inv_csv_preview_ui")
    ))
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_inv_csv_preview, {
    if (!cops_guard_capability(authenticated, session_user,
                               "inventory:import", session,
                               session_token)) return()
    txt <- cops_or_dash(input$cfg_inv_csv_text, "")
    if (!nzchar(txt) && !is.null(input$cfg_inv_csv_file)) {
      txt <- tryCatch(paste(readLines(input$cfg_inv_csv_file$datapath,
                                      warn = FALSE), collapse = "\n"),
                      error = function(e) "")
    }
    res <- tryCatch(
      cops_inventory_import(strsplit(txt, "\n", fixed = TRUE)[[1]]),
      error = function(e) NULL)
    csv_import_state(res)
  }, ignoreInit = TRUE)

  output$cfg_inv_csv_preview_ui <- renderUI({
    res <- csv_import_state()
    if (is.null(res) || is.null(res$report)) return(NULL)
    rep <- res$report
    rows <- lapply(seq_len(min(nrow(rep), 200L)), function(i) {
      act <- rep$action[i]
      pill <- switch(act,
        KEEP = "cops-pill cops-pill-neutral",
        REPAIR = "cops-pill cops-pill-good",
        QUARANTINE = "cops-pill cops-pill-bad",
        "cops-pill cops-pill-muted")
      tags$tr(
        tags$td(span(class = pill, act)),
        tags$td(tags$code(substr(rep$input_row[i], 1, 80))),
        tags$td(tags$code(substr(rep$normalized[i], 1, 80))),
        tags$td(rep$reason[i]))
    })
    tagList(
      div(class = "cops-muted", sprintf(
        "%d rows: %d keep/repair, %d quarantined (never written), %d dropped",
        nrow(rep), sum(rep$action %in% c("KEEP", "REPAIR")),
        sum(rep$action == "QUARANTINE"), sum(rep$action == "DROP-EMPTY"))),
      div(style = "max-height: 320px; overflow-y: auto;",
        tags$table(class = "cops-table",
          tags$thead(tags$tr(tags$th("Action"), tags$th("Input"),
                             tags$th("Normalized"), tags$th("Reason"))),
          tags$tbody(rows))))
  })

  observeEvent(input$cfg_inv_csv_apply, {
    if (cops_tm_blocked()) return()
    res <- csv_import_state()
    if (is.null(res) || is.null(res$frame) || !nrow(res$frame)) {
      showNotification("Preview the import first — nothing to apply",
                       type = "warning", duration = 5)
      return()
    }
    if (!cops_guard_capability(authenticated, session_user,
                               "inventory:import", session,
                               session_token)) return()
    path <- tryCatch(cops_racks_path(), error = function(e) "")
    # One mutation path: lock + live overlay + backup + atomic write +
    # inventory_rows refresh + audit — imported rows bound to live agents
    # get live identity re-applied inside the same write.
    # v16: external CSV never writes BMC metadata — the imported frame's
    # bmc_* cells are carried forward from the bound row (blank when the
    # hostname binds nothing) inside the mutation closure.
    res_mut <- cops_inventory_mutate(path,
      function(f) cops_inventory_frame_strip_bmc(res$frame, f),
      actor = cops_or_dash(session_user(), "user"),
      op = "inventory_csv_import",
      create_infra = TRUE)
    ok <- isTRUE(res_mut$ok)
    rep <- res$report
    q <- rep[rep$action == "QUARANTINE", , drop = FALSE]
    if (nrow(q)) {
      tryCatch(write.csv(q, paste0(path, ".quarantined.csv"),
                         row.names = FALSE), error = function(e)
        cops_swallow_log("quarantine csv write", e))
    }
    removeModal()
    if (isTRUE(ok)) {
      inventory_csv_warn(res_mut)
      showNotification(sprintf(
        "Imported %d rows (%d quarantined — see %s.quarantined.csv)",
        nrow(res$frame), nrow(q), path), type = "message", duration = 8)
      cops_audit_log("inventory_csv_import",
                     actor = cops_or_dash(session_user(), "user"),
                     session_id = session_id, result = "success",
                     target = sprintf("%d rows", nrow(res$frame)))
      inv_table_trigger(inv_table_trigger() + 1L)
      layout_trigger(layout_trigger() + 1L)
    } else {
      showNotification("Inventory write failed", type = "error", duration = 8)
      cops_audit_log("inventory_csv_import",
                     actor = cops_or_dash(session_user(), "user"),
                     session_id = session_id, result = "error")
    }
    csv_import_state(NULL)
  }, ignoreInit = TRUE)

  # Placeholder for optional inline group form; the Add path currently uses a
  # modal, and the Config shell is now stable so the modal is not dismissed
  # by background config reloads.
  output$cfg_cluster_form <- renderUI({
    req(session_capability_cached("*"))
    NULL
  })

  # --- Config: chassis group patch-assign (ga_hw_*) -------------------------
  # Bulk-assign assets to a hardware group from the chassis-groups panel.
  # Same write path as the layout modal — cops_agent_set_group on the
  # registry's derived `cluster` cell (survives refresh; empty = hand back).

  observe({
    # Re-populate when the section mounts — update messages sent before
    # the chassis panel binds are dropped client-side.
    admin_section_key()
    req(session_capability_cached("*"))
    updateSelectizeInput(session, "ga_hw_members", server = TRUE,
      choices = tryCatch(cops_asset_picker_choices(),
                         error = function(e) character(0)))
    updateSelectInput(session, "ga_hw_group",
      choices = c("(unassign)" = "",
                  tryCatch(cops_group_choices(), error = function(e) character(0)),
                  "Custom…" = "custom"))
  })

  output$ga_hw_custom_ui <- renderUI({
    if (identical(input$ga_hw_group, "custom"))
      textInput("ga_hw_custom", "Custom group",
                placeholder = "e.g. baremetal", width = "160px")
    else NULL
  })

  output$ga_hw_result <- renderUI(NULL)

  observeEvent(input$ga_hw_apply, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    grp <- cops_or_dash(input$ga_hw_group, "")
    if (identical(grp, "custom"))
      grp <- trimws(cops_or_dash(input$ga_hw_custom, ""))
    res <- cops_group_assign_apply(input$ga_hw_members, grp,
      actor = cops_or_dash(session_user(), "operator"))
    if (!isTRUE(res$ok) && !isTRUE(res$assigned > 0)) {
      output$ga_hw_result <- renderUI(div(class = "cops-commission-error",
        cops_or_dash(res$error, paste(res$errors, collapse = "; "))))
      return()
    }
    output$ga_hw_result <- renderUI(
      if (isTRUE(res$failed > 0)) div(class = "cops-commission-error",
        sprintf("%d assigned; %d failed: %s", res$assigned, res$failed,
                paste(res$errors, collapse = "; ")))
      else NULL)
    showNotification(sprintf("Group %s: %d asset(s) assigned",
      if (nzchar(grp)) grp else "(unassigned)", res$assigned),
      type = "message", duration = 3)
    layout_trigger(layout_trigger() + 1)
  }, ignoreInit = TRUE)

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
                    placeholder = paste0("e.g. ", cops_site()$slurm_head_example), width = "240px")
        ),
        div(class = "form-group",
          tags$label(`for` = "cfg_cluster_color", "Cluster color"),
          tags$input(id = "cfg_cluster_color", type = "color", value = "#2F6E8F",
                     class = "cops-native-color", title = "Choose group color",
                     oninput = "$('#cfg_cluster_color_hex').val(this.value.toUpperCase()).trigger('change');"),
          textInput("cfg_cluster_color_hex", NULL, value = "#2F6E8F", width = "120px"),
          div(class = "cops-muted", "Custom color used by rack badges and group indicators.")
        ),
        conditionalPanel(
          condition = "input.cfg_cluster_kind == 'slurm'",
          div(class = "cops-muted",
              "The app will query the Target Agent on the head node and discover the Slurm cluster name via its API. ")
        ),
        conditionalPanel(
          condition = "input.cfg_cluster_kind != 'slurm'",
          div(class = "cops-muted",
              "Nodes in this hardware group are managed through enrolled Target Agents — node identity comes from the agent, never a naming convention.")
        )
      ),
      footer = tagList(
        modalButton("Cancel"),
        uiOutput("cfg_cluster_save_btn")
      )
    ))
  })

  output$cfg_cluster_save_btn <- renderUI({
    req(session_capability_cached("*"))
    public <- trimws(cops_or_dash(input$cfg_cluster_public, ""))
    kind <- tolower(cops_or_dash(input$cfg_cluster_kind, "slurm"))
    head <- tolower(trimws(cops_or_dash(input$cfg_cluster_head, "")))
    color <- toupper(trimws(cops_or_dash(input$cfg_cluster_color_hex, "#2F6E8F")))
    valid <- nzchar(public) &&
      (kind != "slurm" || nzchar(head)) &&
      grepl("^#[0-9A-F]{6}$", color)
    if (!valid) {
      return(HTML('<button type="button" class="btn btn-success" disabled title="Fill the required fields to enable">Add</button>'))
    }
    cops_action_button("cfg_cluster_save", "Add", class = "btn btn-success")
  })

  observeEvent(input$cfg_cluster_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    public <- trimws(input$cfg_cluster_public)
    kind <- tolower(input$cfg_cluster_kind %||% "slurm")
    head <- tolower(trimws(input$cfg_cluster_head %||% ""))
    cluster_color <- toupper(trimws(cops_or_dash(input$cfg_cluster_color_hex, "#2F6E8F")))
    if (!grepl("^#[0-9A-F]{6}$", cluster_color)) cluster_color <- "#2F6E8F"
    if (!nzchar(public)) {
      showNotification("Display name is required", type = "error")
      return()
    }
    if (kind == "slurm" && !nzchar(head)) {
      showNotification("Head node hostname is required for Slurm groups", type = "error")
      return()
    }

    cfg <- cops_load_clusters()
    name <- NULL
    if (kind == "slurm") {
      # Discover the Slurm cluster name via the head node's exporter API —
      # the exporter reads scontrol/slurm.conf locally.  No SSH.
      showNotification(sprintf("Discovering Slurm cluster on %s...", head),
                       type = "message", duration = 3)
      name <- cops_exporter_slurm_cluster_name(head)
      if (is.null(name) || !nzchar(name)) {
        showNotification(sprintf("No Slurm cluster found on %s (is the Target Agent running there?). Add Slurm head nodes only. OOB management node is configured separately in the Out-of-Band IPMI section.", head),
                         type = "error", duration = 8)
        return()
      }
    } else {
      # Hardware group: use the public name as the internal key
      name <- public
    }

    # Case-insensitive duplicate check
    if (cops_cluster_exists(name, cfg)) {
      showNotification(sprintf("Group '%s' already configured (case-insensitive match)", name),
                       type = "error", duration = 5)
      return()
    }
    cfg$clusters <- c(cfg$clusters, list(list(
      name = name,
      public_name = public,
      kind = kind,
      head_node = if (kind == "slurm") head else "",
      slurm_partitions = list(),
      color = cluster_color
    )))
    cops_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    cops_audit_log("cluster_add", target = name, reason = public,
                  result = "success", actor = "user", session_id = session_id)
    showNotification(sprintf("Added %s '%s' (display: %s).",
                             if (kind == "slurm") "cluster" else "hardware group", name, public),
                     type = "message", duration = 5)
  })

  # Edit cluster (per-cluster edit buttons)
  # Observers are tracked in an environment so clusters can be added/removed
  # without piling up duplicate observers, and each observer captures its
  # own cluster via a local binding (not the shared for-loop variable).
  .cfg_edit_observers <- new.env(parent = emptyenv())
  observe({
    config_reload()  # re-register buttons after config changes
    cfg <- cops_load_clusters()
    wanted <- vapply(cfg$clusters, function(c) cops_cluster_identity(c$name), "")
    current <- ls(.cfg_edit_observers, all.names = TRUE)

    # Destroy stale observers for removed clusters
    for (key in current) {
      if (!key %in% wanted) {
        .cfg_edit_observers[[key]]$destroy()
        rm(list = key, envir = .cfg_edit_observers)
      }
    }

    # Create new observers for added clusters
    lapply(cfg$clusters, function(cl) {
      key <- cops_cluster_identity(cl$name)
      if (key %in% ls(.cfg_edit_observers, all.names = TRUE)) return(NULL)
      cl_local <- cl
      cl_name <- cl_local$name
      btn <- paste0("cfg_edit_", cl_name)
      obs <- observeEvent(input[[btn]], {
          showModal(modalDialog(
            title = sprintf("Edit Group: %s", cl_local$public_name),
            size = "s",
            easyClose = TRUE,
            tagList(
              div(class = "cops-muted",
                  sprintf("Group name: %s", cl_name)),
              textInput("cfg_edit_public", "Display name (front end)",
                        value = cl_local$public_name, width = "200px"),
              selectInput("cfg_edit_kind", "Group type",
                          choices = c("Slurm" = "slurm", "Bare Metal" = "none"),
                          selected = tolower(cl_local$kind %||% "slurm"), width = "200px"),
              conditionalPanel(
                condition = "input.cfg_edit_kind == 'slurm'",
                textInput("cfg_edit_head", "Head node hostname",
                          value = cl_local$head_node %||% "", width = "200px")
              ),
              div(class = "form-group",
                tags$label(`for` = "cfg_edit_color", "Cluster color"),
                div(class = "cops-color-picker",
                  tags$input(id = "cfg_edit_color", type = "color",
                    value = if (!is.null(cl_local$color) && is.character(cl_local$color) && length(cl_local$color) > 0 && nzchar(cl_local$color[1])) cl_local$color[1] else "#2F6E8F",
                    class = "cops-native-color", title = "Choose cluster color",
                    oninput = "$('#cfg_edit_color_hex').val(this.value.toUpperCase()).trigger('change');"),
                  textInput("cfg_edit_color_hex", NULL,
                    value = if (!is.null(cl_local$color) && is.character(cl_local$color) && length(cl_local$color) > 0 && nzchar(cl_local$color[1])) toupper(cl_local$color[1]) else "#2F6E8F",
                    width = "120px"),
                  span(class = "cops-muted", "Applied immediately after Save.")
                )
              ),
            ),
            footer = tagList(
              modalButton("Cancel"),
              uiOutput("cfg_edit_save_btn")
            )
          ))
          # Store the original name for the save handler
          session$userData$cfg_editing <- cl_name
      }, ignoreInit = TRUE)
      .cfg_edit_observers[[key]] <- obs
      NULL
    })
  })

  output$cfg_edit_save_btn <- renderUI({
    req(session_capability_cached("*"))
    public <- trimws(cops_or_dash(input$cfg_edit_public, ""))
    kind <- tolower(cops_or_dash(input$cfg_edit_kind, "slurm"))
    head <- tolower(trimws(cops_or_dash(input$cfg_edit_head, "")))
    color <- toupper(trimws(cops_or_dash(input$cfg_edit_color_hex, "#2F6E8F")))
    valid <- nzchar(public) &&
      (kind != "slurm" || nzchar(head)) &&
      grepl("^#[0-9A-F]{6}$", color)
    if (!valid) {
      return(HTML('<button type="button" class="btn btn-success" disabled title="Fill the required fields to enable">Save</button>'))
    }
    cops_action_button("cfg_edit_save", "Save", class = "btn btn-success")
  })

  observeEvent(input$cfg_edit_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    old_name <- session$userData$cfg_editing
    new_public <- trimws(input$cfg_edit_public)
    new_kind <- tolower(input$cfg_edit_kind %||% "slurm")
    new_head <- tolower(trimws(input$cfg_edit_head %||% ""))
    new_color <- toupper(trimws(cops_or_dash(input$cfg_edit_color_hex, "#2F6E8F")))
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
    cfg <- cops_load_clusters()
    for (i in seq_along(cfg$clusters)) {
      if (cops_cluster_identity(cfg$clusters[[i]]$name) == cops_cluster_identity(old_name)) {
        cfg$clusters[[i]]$public_name <- new_public
        cfg$clusters[[i]]$kind <- new_kind
        if (new_kind == "slurm") {
          cfg$clusters[[i]]$head_node <- new_head
        } else {
          cfg$clusters[[i]]$head_node <- ""
        }
        cfg$clusters[[i]]$color <- new_color
        if (new_kind == "none") {
          # For hardware groups the internal key follows the public name
          cfg$clusters[[i]]$name <- new_public
        }
        break
      }
    }
    cops_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    cops_audit_log("cluster_edit", target = old_name, reason = new_public,
                  result = "success", actor = cops_or_dash(session_user(), "user"),
                  session_id = session_id)
    showNotification(sprintf("Updated %s '%s' (display: %s)",
                             if (new_kind == "slurm") "cluster" else "group", old_name, new_public),
                     type = "message", duration = 3)
  })

  # Remove cluster
  .cfg_remove_observers <- new.env(parent = emptyenv())
  observe({
    config_reload()  # re-register buttons after config changes
    cfg <- cops_load_clusters()
    wanted <- vapply(cfg$clusters, function(c) cops_cluster_identity(c$name), "")
    current <- ls(.cfg_remove_observers, all.names = TRUE)
    for (key in current) {
      if (!key %in% wanted) {
        .cfg_remove_observers[[key]]$destroy()
        rm(list = key, envir = .cfg_remove_observers)
      }
    }
    lapply(cfg$clusters, function(cl) {
      key <- cops_cluster_identity(cl$name)
      if (key %in% ls(.cfg_remove_observers, all.names = TRUE)) return(NULL)
      cl_local <- cl
      cl_name <- cl_local$name
      btn <- paste0("cfg_remove_", cl_name)
      obs <- observeEvent(input[[btn]], {
          nonce <- cops_confirm_new_nonce()
          session$userData$cfg_removing <- list(name = cl_name, nonce = nonce)
          cops_browser_confirm(session,
            title = sprintf("Remove cluster '%s'?", cl_name),
            message = "This will remove the cluster from the config. Nodes assigned to this cluster will become unassigned.",
            confirm_label = "Remove",
            severity = "danger",
            confirm_id = "cfg_remove_confirm",
            cancel_id = "cfg_remove_cancel",
            request_id = nonce,
            details = list(Cluster = cl_name))
      }, ignoreInit = TRUE)
      .cfg_remove_observers[[key]] <- obs
      NULL
    })
  })

  observeEvent(input$cfg_remove_cancel, {
    session$userData$cfg_removing <- NULL
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$cfg_remove_confirm, {
    staged <- session$userData$cfg_removing
    if (is.null(staged) ||
        !cops_confirm_ok(input$cfg_remove_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    session$userData$cfg_removing <- NULL
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    cl_name <- staged$name
    cfg <- cops_load_clusters()
    cfg$clusters <- Filter(function(c) cops_cluster_identity(c$name) != cops_cluster_identity(cl_name),
                           cfg$clusters)
    cops_save_clusters(cfg)
    removeModal()
    config_reload(config_reload() + 1)
    # Clean up cached Slurm data for this cluster so it disappears immediately
    collection_dir <- file.path(cops_site()$cache_dir, "collection")
    tryCatch({
      # Remove cluster file (try exact name, then case-insensitive search)
      cl_file <- file.path(collection_dir, "cluster", paste0(cl_name, ".json"))
      if (!cops_fs_exists(cl_file)) {
        # Case-insensitive search
        cl_dir <- file.path(collection_dir, "cluster")
        if (cops_fs_dir_exists(cl_dir)) {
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
      if (cops_fs_dir_exists(node_dir)) {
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
    # The next standard collection cycle re-merges the snapshot; no
    # UI-triggered refresh is launched here.
    cops_audit_log("cluster_remove", target = cl_name, result = "success",
                  actor = "user", session_id = session_id)
    showNotification(sprintf("Removed cluster '%s' — Slurm data cleaned up.", cl_name),
                     type = "message", duration = 3)
  })

  # --- Initiate: step-by-step checklist with live progress -----------------
  initiate_steps <- reactiveVal(list())
  initiate_running <- reactiveVal(FALSE)

  # Queue FETCH DATA and poll in the background. Do not block the session.
  # `request_id` binds this job to the spawned collector's status records —
  # a stale fetch_status.json from a previous run can never finish this job.
  cops_wait_for_fetch <- function(timeout = 3600, request_id = "",
                                  control_id = "") {
    status_path <- cops_config_file("fetch_status.json")
    start <- Sys.time()
    job_id <- cops_job_add("fetch", "all", "FETCH DATA",
      actor = cops_or_dash(session_user(), ""),
      request_id = request_id,
      idempotency_key = cops_job_idem_key("collection.fetch", "all"),
      control_id = control_id)
    job_message <- ""

    o <- observe({
      elapsed <- as.numeric(difftime(Sys.time(), start, units = "secs"))
      if (elapsed > timeout) {
        cops_job_finish(job_id, "failed", "FETCH DATA timed out")
        showNotification("FETCH DATA timed out", type = "error", duration = 5)
        o$destroy()
        return()
      }
      active <- cops_fetch_process_active()
      st <- if (cops_fs_exists(status_path)) {
        tryCatch(jsonlite::fromJSON(status_path, simplifyVector = FALSE),
                 error = function(e) NULL)
      } else NULL
      status_age <- suppressWarnings(as.numeric(
        difftime(Sys.time(), cops_flex_ts(st$updated_at), units = "secs")))
      cls <- cops_fetch_status_classify(st, request_id, active,
                                        status_age = status_age,
                                        elapsed = elapsed)
      job_message <- cls$detail
      if (cls$kind %in% c("starting", "running")) {
        # Boot window before the collector's first record shows "dispatched";
        # once our run_id is reporting, real progress follows.
        cops_job_update(job_id,
                        if (identical(cls$kind, "starting")) "dispatched" else "running",
                        cls$progress, cls$detail)
      } else if (identical(cls$kind, "waiting")) {
        # Legitimate lease contention is queued work, never a failure.
        cops_job_update(job_id, "queued", cls$progress, cls$detail)
      } else if (cls$kind %in% c("stale_waiter", "exited")) {
        cops_job_finish(job_id, "failed", cls$detail)
        showNotification(paste("FETCH DATA failed:", cls$detail),
                         type = "error", duration = 5)
        o$destroy()
        return()
      } else if (cls$kind %in% c("done", "failed")) {
        if (identical(cls$kind, "done")) {
          cops_job_update(job_id, "verifying", 0.97,
                          "Verifying published snapshot")
          info <- isolate(cops_cache_info())
          data <- isolate(cops_cache_read())
          if (!is.null(data)) {
            raw_snapshot(cops_merge_optimistic(data))
            snapshot_hash(cops_cache_content_id())
            cache_mtime(info$mtime)
          }
          job_message <- cops_or_dash(cls$detail, "FETCH DATA complete")
          cops_job_finish(job_id, "done", job_message)
        } else {
          job_message <- cops_or_dash(cls$detail, "FETCH DATA failed")
          cops_job_finish(job_id, "failed", job_message)
        }
        showNotification(job_message, type = if (identical(cls$kind, "done")) "message" else "error", duration = 5)
        o$destroy()
        return()
      }
      invalidateLater(1000, session)
    })
    invisible(TRUE)
  }

  output$cfg_initiate_checklist <- renderUI({
    req(session_capability_cached("*"))
    steps <- initiate_steps()
    if (length(steps) == 0) return(NULL)
    items <- lapply(steps, function(s) {
      icon_map <- list(
        pending = icon("circle", class = "cops-step-pending"),
        running = icon("spinner", class = "cops-step-running fa-spin"),
        ok = icon("check-circle", class = "cops-step-ok"),
        fail = icon("times-circle", class = "cops-step-fail"),
        skip = icon("minus-circle", class = "cops-step-skip")
      )
      ic <- icon_map[[s$status]]
      if (is.null(ic)) ic <- icon_map[["pending"]]
      cls <- paste0("cops-checklist-item cops-checklist-", s$status)
      tagList(
        tags$div(class = cls,
          ic,
          tags$span(class = "cops-checklist-label", s$label),
          if (nzchar(s$detail)) tags$span(class = "cops-checklist-detail", s$detail)
        )
      )
    })
    div(class = "cops-checklist", items)
  })

  observeEvent(input$cfg_initiate, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "collection:run", session,
                               session_token)) return()
    # --- One-button FETCH DATA --------------------------------------------
    # Standardized job engine path: submit returns in <1s and a worker
    # drives the collector — the session only watches the job row.
    # Idempotency key dedupes double-clicks/proxy retries at the store.
    res <- tryCatch(cops_job_submit(
      "collection.full", parameters = list(),
      actor = cops_or_dash(session_user(), ""),
      idempotency_key = cops_job_idem_key("collection.fetch", "all")),
      error = function(e) list(ok = FALSE, message = conditionMessage(e)))
    if (!isTRUE(res$ok)) {
      showNotification(paste("FETCH DATA could not start:",
                             cops_or_dash(res$message, "submit failed")),
                       type = "error", duration = 5)
      return()
    }
    if (isTRUE(res$duplicate))
      showNotification("FETCH DATA is already running",
                       type = "warning", duration = 4)
    # Engine job: correlate the clicked control — busy until the engine row
    # reports a terminal state through cops_observe_job's terminal callback.
    cops_action_state("cfg_initiate", "busy", job_id = res$job_id)
    cops_observe_job(session, res$job_id, on_terminal = function(job) {
      cops_action_state("cfg_initiate",
        cops_action_state_for(cops_or_dash(job$state, job$status)),
        job_id = res$job_id,
        message = cops_or_dash(job$message, ""))
      ok <- identical(tolower(cops_or_dash(job$state, job$status)), "completed") ||
            identical(tolower(cops_or_dash(job$status, "")), "done")
      if (ok) {
        info <- isolate(cops_cache_info())
        data <- isolate(cops_cache_read())
        if (!is.null(data)) {
          raw_snapshot(cops_merge_optimistic(data))
          snapshot_hash(cops_cache_content_id())
          cache_mtime(info$mtime)
        }
      }
      showNotification(
        cops_or_dash(job$message,
                     if (ok) "FETCH DATA complete" else "FETCH DATA failed"),
        type = if (ok) "message" else "error", duration = 5)
    })
  }, ignoreInit = TRUE)

  # --- Enroll a node -------------------------------------------------------
  # The SSH/SCP exporter installer is retired — bootstrap is install.sh +
  # repo key (pip packages, invisible mTLS enrollment).
  # --- Config: inventory bulk input -----------------------------------------

  # Get the rack CSV path
  cops_racks_path <- function() {
    if (exists("COPS_CONFIG") && !is.null(COPS_CONFIG$racks_file) && nzchar(COPS_CONFIG$racks_file)) {
      return(COPS_CONFIG$racks_file)
    }
    p <- Sys.getenv("COPS_RACKS_FILE",
                    Sys.getenv("COPS_RACKS", ""))
    if (!nzchar(p)) p <- cops_site()$racks_file
    cops_or_dash(p, "")
  }

  # Get the BMC map path
  cops_bmc_map_path <- function() {
    s <- if (exists("cops_site")) cops_site() else list()
    p <- if (!is.null(s$bmc_map_file) && nzchar(as.character(s$bmc_map_file[1]))) {
      as.character(s$bmc_map_file[1])
    } else {
      Sys.getenv("COPS_BMC_MAP_FILE",
                 Sys.getenv("COPS_BMC_MAP",
                            file.path(Sys.getenv("COPS_APP_DIR", "/opt/COPS"),
                                      "config", "bmc_map.txt")))
    }
    cops_or_dash(p, "")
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
      path <- cops_racks_path()
      if (cops_fs_exists(path)) file.info(path)$mtime else as.POSIXct(NA)
    },
    valueFunc = function() {
      path <- cops_racks_path()
      if (cops_fs_exists(path)) file.info(path)$mtime else as.POSIXct(NA)
    }
  )

  # Compact estate summary for Config > Inventory. This is intentionally a
  # separate output so live CSV refreshes do not rebuild the enclosing tabset
  # or move the operator between Active Inventory and Retired Assets.
  output$cfg_inventory_kpis <- renderUI({
    req(session_capability_cached("inventory:view"))
    retired <- retired_inventory_frame()

    kpi <- function(label, value, note, icon_name, tone = "accent") {
      div(class = paste("cops-asset-kpi", paste0("is-", tone)),
        div(class = "cops-asset-kpi-icon", icon(icon_name)),
        div(class = "cops-asset-kpi-copy",
          span(label),
          strong(format(value, big.mark = ",")),
          tags$small(note)
        )
      )
    }

    # Whole-estate aggregates — SQL COUNTs on the read models, never the
    # current table page (spec Part 40).
    inv <- tryCatch(cops_inventory_counts(), error = function(e) NULL)
    managed <- if (is.null(inv)) 0L else as.integer(inv$managed)
    complete <- if (is.null(inv)) 0L else as.integer(inv$complete)
    attention <- if (is.null(inv)) 0L else as.integer(inv$attention)
    rack_count <- if (is.null(inv)) 0L else as.integer(inv$racks)
    cluster_count <- if (is.null(inv)) 0L else as.integer(inv$clusters)
    retired_count <- if (is.null(retired)) 0L else nrow(retired)
    completeness <- if (managed > 0L) round(100 * complete / managed) else 0L
    # Placement counters — canonical rows: placed = rack+RU both set.
    states <- tryCatch(cops_inventory_placement_counts(),
                       error = function(e) NULL)
    unplaced_n <- if (is.null(states)) 0L else as.integer(states$not_placed)
    racked_n   <- if (is.null(states)) 0L else as.integer(states$placed)

    div(class = "cops-asset-kpi-grid",
      kpi("Managed assets", managed, "Active source records", "server"),
      kpi("Placed", racked_n, "Rows with rack + RU",
          "link", "good"),
      kpi("Not placed", unplaced_n,
          "Canonical rows awaiting placement", "circle-half-stroke",
          if (unplaced_n > 0L) "warn" else "good"),
      kpi("Complete", complete, sprintf("%d%% record readiness", completeness),
          "circle-check", "good"),
      kpi("Needs attention", attention, "Missing required fields",
          "triangle-exclamation", if (attention > 0L) "warn" else "good"),
      kpi("Physical racks", rack_count, "Distinct rack locations", "layer-group", "info"),
      kpi("Clusters", cluster_count, "Assigned asset groups", "diagram-project", "info"),
      kpi("Retired", retired_count, "Preserved lifecycle records", "archive", "retired")
    )
  })

  # Admin Center Assets strip — one slim status row carrying the same
  # counts the legacy KPI grid shows (never fabricated: SQL aggregates on
  # the read models, "—" when a source is unavailable).
  output$admin_inv_strip <- renderUI({
    inv <- tryCatch(cops_inventory_counts(), error = function(e) NULL)
    plc <- tryCatch(cops_inventory_placement_counts(),
                    error = function(e) NULL)
    fc <- tryCatch(cops_fleet_label_counts(), error = function(e) NULL)
    item <- function(label, value, tone = NULL) {
      span(class = paste("cops-admin-strip-item",
                         if (!is.null(tone)) paste0("is-", tone)),
        strong(value), span(class = "cops-admin-strip-label", label))
    }
    num <- function(x) if (is.null(x)) "—" else
      format(as.integer(x), big.mark = ",")
    managed <- if (is.null(inv)) NULL else as.integer(inv$managed)
    placed <- if (is.null(plc)) NULL else as.integer(plc$placed)
    unplaced <- if (is.null(plc)) NULL else as.integer(plc$not_placed)
    live <- if (is.null(fc)) NULL else as.integer(fc$total)
    attention <- if (is.null(inv)) NULL else as.integer(inv$attention)
    if (is.null(inv) && is.null(plc)) {
      return(cops_state_error("Inventory summary",
        "The inventory read model did not answer — counts are unknown.",
        retry_input = "cfg_inv_refresh"))
    }
    div(class = "cops-admin-strip", role = "status",
        `aria-label` = "Inventory summary",
      item("managed", num(managed)),
      item("placed", num(placed)),
      item("unplaced", num(unplaced),
           if (!is.null(unplaced) && unplaced > 0L) "warn"),
      item("live agents", num(live)),
      item("needs attention", num(attention),
           if (!is.null(attention) && attention > 0L) "warn"))
  })

  # Bind the inventory result slot unconditionally: the bulk-apply/clear
  # handlers below re-assign it with banner content, but a uiOutput that is
  # never assigned sits .recalculating forever — the same settle wedge the
  # login status outputs and the removed cfg_ipmi_form had.
  output$cfg_inventory_result <- renderUI(NULL)

  # Render the inventory table — API-backed paged container.  The browser
  # fetches /api/v1/inventory pages (SQL filters + keyset cursors); the
  # server keeps no full frame for display.  Edit/Remove carry the row's
  # HOSTNAME through the data-cops-input channel — stable identity, not a
  # page position.
  output$cfg_inventory_table <- renderUI({
    req(session_capability_cached("inventory:view"))
    # No inv_table_trigger() here — the observeEvent below fans it out via
    # cops_paged_refresh (same-cursor revalidate).  Depending on it would
    # recreate the table and reset page/filter selection on every mutation.
    admin_mode <- isTRUE(cops_admin_center_enabled())
    cfg <- list(
      kind = "inventory",
      endpoint = "api/v1/inventory",
      limit = 25L,
      pageSizes = c(25L, 50L, 100L),
      sort = "", direction = "",
      tableClass = "cops-inv-table",
      selectable = TRUE,
      # Admin Center: no inline profile mutation in rows — the profile
      # change is a staged action (row menu -> draft -> review -> apply
      # via the existing inv_profile_set -> pending_action path).
      canProfile = !admin_mode &&
        isTRUE(session_capability_cached("agent:profile:manage")),
      profiles = as.list(COPS_AGENT_PROFILES),
      profileLabels = as.list(cops_profile_label_map()),
      canBmcAssign = isTRUE(session_capability_cached("asset:bmc:manage")),
      bmcAssignInput = "inv_bmc_assign",
      editInput = "inv_edit_row",
      delInput = "inv_del_row",
      emptyText = "No active inventory records",
      emptyHint = "Add an asset or use bulk edit to load your rack-layout source of truth.",
      columns = list(
        list(key = "check", label = ""),
        list(key = "host", label = "HOSTNAME", sort = "hostname"),
        list(key = "location", label = "LOCATION", sort = "rack"),
        list(key = "profile", label = "PROFILE", sort = "profile"),
        list(key = "bmc_ip", label = "BMC IP"),
        list(key = "bmc_user", label = "BMC USER"),
        list(key = "bmc_check", label = "BMC Check"),
        list(key = "cluster", label = "CLUSTER", sort = "cluster"),
        list(key = "actions", label = "Actions")),
      bindFilters = list(
        list(param = "q", sel = "#cfg_inv_search", debounce = 280L),
        list(param = "record", sel = "#cfg_inv_record_status"),
        list(param = "placement", sel = "#cfg_inv_placement")))
    # Admin-only table options: shared chrome, row `...` menu with the
    # node drawer first, "Change profile" staged action, mobile cards.
    if (admin_mode) {
      cfg$key <- "admin-assets"
      cfg$caption <- "Managed assets"
      cfg$description <- paste0(
        "Canonical rack inventory — placement and the operator BMC ",
        "assignment are operator-owned; live agents report identity.")
      cfg$detailInput <- "node_click"
      cfg$detailAttr <- "data-host"
      if (isTRUE(session_capability_cached("agent:profile:manage")))
        cfg$profileActionInput <- "admin_inv_profile_open"
    }
    tagList(
      div(id = "cfg_inventory_api_table", class = "cops-asset-table-wrap"),
      tags$script(HTML(sprintf(
        paste0("(function(){var el=document.getElementById(",
               "'cfg_inventory_api_table');",
               "if(!el)return;",
               "var mk=(%s&&window.CopsAdminTable)?window.CopsAdminTable.create:window.CopsPagedTable?window.CopsPagedTable.create:null;",
               "if(!mk)return;",
               "var ctl=mk.call(%s?window.CopsAdminTable:window.CopsPagedTable,el,%s);",
               "if(%s&&ctl){ctl.cfg.card=function(r){",
               "return{title:r.hostname||'—',",
               "status:r.agent_state?String(r.agent_state):'',",
               "fields:[",
               "{label:'Placement',value:(r.rack&&r.ru)?(r.rack+' / U'+r.ru):'Not placed'},",
               "{label:'Profile',value:(r.desired_profile||r.agent_profile||r.profile||'auto')},",
               "{label:'BMC IP',value:(r.bmc_ip_assigned||r.bmc_ip||r.agent_bmc_ip||'')},",
               "{label:'Cluster',value:(r.cluster||'')}],",
               "primaryAction:{label:'View details'}};};}",
               "})();"),
        if (admin_mode) "true" else "false",
        if (admin_mode) "true" else "false",
        jsonlite::toJSON(cfg, auto_unbox = TRUE),
        if (admin_mode) "true" else "false"))))
  })

  # Durable racks.csv outbox state (schema v16): a committed placement
  # write whose export failed (or is queued) surfaces here until the
  # drain succeeds — never a silent stale file.  Polled lightly and
  # re-rendered on every inventory mutation.
  csv_sync_tick <- reactivePoll(5000, session,
    checkFunc = function() {
      st <- tryCatch(cops_csv_sync_status(NULL), error = function(e) NULL)
      if (is.null(st)) return("?")
      paste(st$pending, st$failed, st$processing,
            cops_or_dash(st$last_error, ""), sep = "|")
    },
    valueFunc = function() {
      tryCatch(cops_csv_sync_status(NULL), error = function(e) NULL)
    })
  output$cfg_inv_csv_sync <- renderUI({
    st <- csv_sync_tick()
    inv_table_trigger()   # re-render on mutations too
    if (is.null(st)) return(NULL)
    if (isTRUE(st$failed > 0L)) {
      return(span(class = "cops-asset-panel-chip is-warn",
        icon("triangle-exclamation"),
        sprintf(" racks.csv sync FAILED (%d) — %s", st$failed,
                cops_or_dash(st$last_error, "see reconcile")),
        title = sprintf("last error %s", cops_or_dash(st$last_error_at, ""))))
    }
    if (isTRUE(st$pending > 0L) || isTRUE(st$processing > 0L)) {
      return(span(class = "cops-asset-panel-chip is-warn",
        icon("rotate"),
        sprintf(" racks.csv sync pending (%d)", st$pending + st$processing)))
    }
    span(class = "cops-asset-panel-chip", icon("file-circle-check"),
         " racks.csv in sync")
  })

  # Canonical BMC assignment (schema v16): row-level control on Active
  # Inventory (asset:bmc:manage).  The modal shows the current operator
  # assignment plus the agent-reported address for context; Apply calls
  # cops_asset_bmc_assign() — the service re-checks the capability,
  # normalizes, collision-checks and audits the write.
  inv_bmc_pending <- reactiveVal(NULL)
  observeEvent(input$inv_bmc_assign, {
    if (!session_capability_cached("asset:bmc:manage")) return()
    aid <- cops_or_dash(as.character(input$inv_bmc_assign)[1L], "")
    if (!nzchar(aid)) return()
    a <- tryCatch(cops_registry_get_asset(aid), error = function(e) NULL)
    if (is.null(a)) {
      showNotification("Asset not found", type = "error", duration = 4)
      return()
    }
    inv_bmc_pending(list(asset_id = aid))
    hn <- cops_or_dash(a$inventory_name,
        cops_or_dash(a$canonical_hostname,
                     cops_or_dash(a$os_hostname, aid)))
    kv <- function(lbl, val) div(class = "cops-commission-row",
      style = "display:flex; justify-content:space-between; padding:2px 0;",
      span(class = "cops-muted", lbl), tags$code(
        if (nzchar(cops_or_dash(val, ""))) val else "—"))
    showModal(modalDialog(
      title = sprintf("Assign BMC — %s", hn),
      size = "m",
      easyClose = TRUE,
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("inv_bmc_save", "Save assignment",
                     class = "btn btn-success")),
      div(class = "cops-muted",
          "The assignment is the canonical operator-owned BMC address — ",
          "audited, collision-checked and preserved across heartbeats. ",
          "The agent-reported address below is metadata only."),
      br(),
      kv("Asset", aid),
      kv("Current assignment", cops_or_dash(a$bmc_ip_assigned, "")),
      kv("Agent reported", cops_or_dash(a$agent_bmc_ip, "")),
      kv("Verified", if (nzchar(cops_or_dash(a$bmc_ip_verified_at, "")))
         cops_or_dash(a$bmc_ip_verified_at, "") else "no"),
      textInput("inv_bmc_value", "BMC IP (blank clears the assignment)",
                value = cops_or_dash(a$bmc_ip_assigned,
                                     cops_or_dash(a$agent_bmc_ip, "")),
                placeholder = "e.g. 10.0.0.1"),
      textInput("inv_bmc_reason", "Audit note (optional)", value = "")
    ))
  }, ignoreInit = TRUE)

  observeEvent(input$inv_bmc_save, {
    if (cops_tm_blocked()) return()
    staged <- inv_bmc_pending()
    if (is.null(staged)) return()
    if (!session_capability_cached("asset:bmc:manage")) {
      showNotification("Not permitted: asset:bmc:manage",
                       type = "error", duration = 5)
      return()
    }
    inv_bmc_pending(NULL)
    res <- tryCatch(cops_asset_bmc_assign(
      staged$asset_id, input$inv_bmc_value,
      actor = cops_or_dash(session_user(), "operator"),
      reason = cops_or_dash(input$inv_bmc_reason, "")),
      error = function(e)
        list(ok = FALSE, error = conditionMessage(e)))
    removeModal()
    if (!isTRUE(res$ok)) {
      showNotification(cops_or_dash(res$error, "BMC assignment failed"),
                       type = "error", duration = 8)
      return()
    }
    showNotification(sprintf("BMC %s %s",
      if (nzchar(cops_or_dash(res$bmc_ip, ""))) res$bmc_ip else "assignment cleared",
      if (isTRUE(res$verified)) "(verified by agent)" else ""),
      type = "message", duration = 5)
    inv_table_trigger(inv_table_trigger() + 1L)
  }, ignoreInit = TRUE)

  # Batch profile apply on the Active Inventory table — the shared
  # confirm overlay + per-asset dispatch; selection is client-side.
  inv_batch_stage <- reactiveVal(NULL)
  observeEvent(input$inv_batch_selection, {
    sel <- input$inv_batch_selection
    if (is.null(sel) || !is.list(sel)) return()
    staged <- list(assets = as.character(sel$assets %||% character(0)),
                   profile = cops_or_dash(sel$profile, "auto"),
                   nonce = cops_confirm_new_nonce())
    inv_batch_stage(staged)
    if (!length(staged$assets)) return()
    if (!session_capability_cached("agent:profile:manage")) {
      showNotification("Not permitted: agent:profile:manage",
                       type = "error", duration = 5)
      return()
    }
    cops_browser_confirm(session,
      title = sprintf("Change profile on %d asset%s?",
                      length(staged$assets),
                      if (length(staged$assets) == 1L) "" else "s"),
      message = paste0(
        "This updates the desired profile in inventory and sends a ",
        "profile reconfiguration request to each online agent."),
      confirm_label = sprintf("Apply to %d", length(staged$assets)),
      severity = "warning",
      details = list(`New profile` = toupper(staged$profile)),
      confirm_id = "inv_batch_confirm",
      cancel_id = "inv_batch_cancel",
      request_id = staged$nonce)
  }, ignoreInit = TRUE)

  observeEvent(input$inv_batch_confirm, {
    if (cops_tm_blocked()) return()
    staged <- inv_batch_stage()
    if (is.null(staged) ||
        !cops_confirm_ok(input$inv_batch_confirm, staged$nonce)) {
      cops_confirm_reenable(session); return()
    }
    inv_batch_stage(NULL)
    res <- tryCatch(cops_job_submit(
      "profile.batch",
      parameters = list(asset_ids = staged$assets,
                        profile = staged$profile),
      actor = cops_or_dash(session_user(), "operator"),
      idempotency_key = paste0("profile.batch:", staged$nonce)),
      error = function(e) list(ok = FALSE,
                               error = list(message = conditionMessage(e))))
    if (isTRUE(res$ok)) {
      showNotification(sprintf(
        "Profile %s batch queued (%d asset%s) — job %s",
        toupper(staged$profile), length(staged$assets),
        if (length(staged$assets) == 1L) "" else "s", res$job_id),
        type = "message", duration = 6)
      batch_src <- cops_or_dash(input$inv_batch_confirm$source, "")
      if (nzchar(batch_src))
        cops_action_state(batch_src, "busy", job_id = res$job_id)
      cops_observe_job(session, res$job_id, on_terminal = function(job) {
        st <- tolower(cops_or_dash(job$state, job$status))
        if (nzchar(batch_src))
          cops_action_state(batch_src, cops_action_state_for(st),
            job_id = res$job_id, message = cops_or_dash(job$message, ""))
        showNotification(cops_or_dash(job$message, sprintf(
          "profile batch %s", st)), type = if (st %in% c(
            "completed", "done", "success")) "message" else "warning",
          duration = 8)
        inv_table_trigger(inv_table_trigger() + 1L)
      })
    } else {
      showNotification(sprintf("Batch profile failed: %s",
        cops_or_dash(res$message %||% res$error$message, "error")),
        type = "error", duration = 8)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$inv_batch_cancel, {
    inv_batch_stage(NULL)
  }, ignoreInit = TRUE)

  # Live-agent inventory sync is automatic (dirty-mark coalescing on
  # heartbeat/enroll/profile events + maintenance tick) — there is no
  # manual "Sync live agents" action anymore.

  # Per-row profile dropdown — manual assignment dispatches the agent
  # set-profile action (agent runs `cops-agent setup <profile>` and
  # restarts; the next heartbeat reports the new profile back).
  observeEvent(input$inv_profile_set, {
    req_in <- input$inv_profile_set
    aid <- cops_or_dash(req_in$asset, "")
    prof <- cops_or_dash(req_in$profile, "")
    if (!nzchar(aid) || !nzchar(prof)) return()
    if (cops_tm_blocked()) return()
    pending_action(list(type = "profile_set", asset = aid, profile = prof,
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_profile_set <- function(aid, prof) {
    res <- tryCatch(
      cops_svc_agent_set_profile(aid, prof,
                                 actor = cops_or_dash(session_user(), "user")),
      error = function(e) cops_error("backend_failure", conditionMessage(e)))
    if (isTRUE(res$ok) && isTRUE(res$data$pending)) {
      showNotification(sprintf(
        "Profile '%s' saved as desired — agent is unreachable now; the change applies automatically on its next check-in.", prof),
        type = "warning", duration = 8)
    } else if (isTRUE(res$ok)) {
      showNotification(sprintf("Profile '%s' install dispatched — agent will reconfigure and restart.", prof),
                       type = "message", duration = 6)
    } else {
      showNotification(res$error$message %||% "profile change refused",
                       type = "error", duration = 8)
    }
    inv_table_trigger(inv_table_trigger() + 1L)
  }

  # --- Admin Center: staged profile changes (draft -> review -> apply) ----
  # Rows carry no inline mutation under the Admin Center — the row menu's
  # "Profile" item opens a focused staging dialog; Stage records a draft
  # (page "assets"), the pending bar's Apply reviews the diff, and the
  # registered handler dispatches each change through do_profile_set —
  # the same path inv_profile_set -> pending_action executes.
  if (isTRUE(cops_admin_center_enabled())) {
    cops_draft_register_apply(session, page = "assets",
      source = "inventory",
      handler = function(vals, sess) {
        if (cops_tm_blocked()) return()
        for (fld in names(vals)) {
          aid <- sub("^profile:", "", fld)
          prof <- as.character(vals[[fld]])
          if (nzchar(aid) && nzchar(prof)) do_profile_set(aid, prof)
        }
      })

    inv_profile_stage_target <- reactiveVal(NULL)
    observeEvent(input$admin_inv_profile_open, {
      if (!session_capability_cached("agent:profile:manage")) return()
      raw <- cops_or_dash(as.character(input$admin_inv_profile_open)[1L], "")
      parts <- strsplit(raw, "|", fixed = TRUE)[[1]]
      aid <- cops_or_dash(parts[1L], "")
      host <- cops_or_dash(parts[2L], aid)
      if (!nzchar(aid)) return()
      a <- tryCatch(cops_registry_get_asset(aid), error = function(e) NULL)
      cur <- cops_or_dash(a$desired_profile,
                          cops_or_dash(a$profile, "auto"))
      inv_profile_stage_target(list(asset_id = aid, host = host,
                                    current = cur))
      showModal(modalDialog(
        title = sprintf("Stage profile change — %s", host),
        size = "s", easyClose = TRUE,
        footer = tagList(
          modalButton("Cancel"),
          cops_action_button("admin_inv_profile_stage", "Stage change",
                       class = "btn btn-primary")),
        div(class = "cops-muted",
          "The change is staged — nothing is sent to the agent until ",
          "you review and apply it from the pending-changes bar."),
        selectInput("admin_inv_profile_choice", "New profile",
          choices = stats::setNames(
            COPS_AGENT_PROFILES,
            vapply(COPS_AGENT_PROFILES, cops_agent_profile_label,
                   character(1))),
          selected = if (cur %in% COPS_AGENT_PROFILES) cur else "auto"),
        div(class = "cops-muted",
            sprintf("Current profile: %s", cops_agent_profile_label(cur)))))
    }, ignoreInit = TRUE)

    observeEvent(input$admin_inv_profile_stage, {
      tgt <- inv_profile_stage_target()
      prof <- cops_or_dash(input$admin_inv_profile_choice, "")
      if (is.null(tgt) || !nzchar(prof)) return()
      cops_draft_stage(session, page = "assets",
        field = paste0("profile:", tgt$asset_id),
        value = prof,
        input_id = paste0("profile:", tgt$asset_id),
        current = tgt$current,
        source = "inventory")
      session$sendCustomMessage("cops:pending-sync",
                              list(count = cops_draft_count(session)))
      inv_profile_stage_target(NULL)
      removeModal()
      showNotification(sprintf(
        "Profile change staged for %s — review it in the pending bar.",
        tgt$host), type = "message", duration = 5)
    }, ignoreInit = TRUE)
  }

  # Track which inventory row is being edited
  inv_edit_idx <- reactiveVal(NULL)
  inv_del_pending <- reactiveVal(NULL)
  bulk_live_rows <- reactiveVal(NULL)   # live-bound rows open in Bulk Edit
  inv_form_ru_init <- reactiveVal("")
  # Optimistic-concurrency state for the row editor: the open-time
  # snapshot (row values + live-bound + racks.csv revision), the staged
  # save awaiting the diff-preview confirm, and the rack choices the
  # modal was opened with.
  inv_edit_snapshot <- reactiveVal(NULL)
  inv_save_stage <- reactiveVal(NULL)
  inv_edit_racks <- reactiveVal(character(0))
  # Live BMC keys captured at modal-open — the inline validator below
  # reads this snapshot, never the registry per keystroke.
  inv_modal_live_keys <- reactiveVal(character(0))

  # RU control swaps to a bay selector for vertical zero-U PDUs — the only
  # valid values are the four explicit bays 1.1-1.4 (never auto-assigned).
  output$inv_form_ru_ui <- renderUI({
    prof <- tolower(trimws(cops_or_dash(input$inv_form_profile, "")))
    kind <- if (exists("cops_kind_from_profile", mode = "function")) {
      cops_kind_from_profile(prof,
        cops_or_dash(input$inv_form_hostname, ""))
    } else "server"
    cur <- cops_or_dash(input$inv_form_ru, "")
    init <- inv_form_ru_init()
    val <- if (nzchar(cur)) cur else init
    if (identical(kind, "pdu")) {
      bays <- c("1.1", "1.2", "1.3", "1.4")
      selectInput("inv_form_ru", "PDU bay (zero-U)", choices = bays,
                  selected = if (val %in% bays) val else "1.1")
    } else {
      textInput("inv_form_ru", "RU", value = val, placeholder = "e.g. 36")
    }
  })

  # Ownership captions shared by the Add/Edit modals — the operator must
  # see which fields an agent owns before typing.
  inv_caption_identity <- div(class = "cops-muted cops-inv-field-caption",
    "identity fields are agent-owned on live rows; operator-managed for offline rows")
  inv_caption_placement <- div(class = "cops-muted cops-inv-field-caption",
    "placement is operator-owned — heartbeats never overwrite it")
  inv_caption_bmc_cred <- div(class = "cops-muted cops-inv-field-caption",
    "BMC credential metadata is operator-owned")

  # Rack <select> + conditional new-rack input — `racks` is the sorted
  # unique list captured at modal open.  A leading blank placeholder
  # keeps "pick a rack" an explicit decision — never a silent default.
  inv_rack_inputs <- function(racks, selected = "") {
    choices <- c(stats::setNames("", "Select rack\u2026"),
                 cops_inventory_rack_choices(racks))
    # A stored rack missing from the open-time list still renders — the
    # operator sees the row's truth, never a silently different rack.
    if (nzchar(selected) && !(selected %in% choices))
      choices <- c(choices[1L],
                   stats::setNames(selected, selected),
                   choices[-1L])
    sel <- if (nzchar(selected) && selected %in% choices) selected
      else ""
    tagList(
      selectInput("inv_form_rack", "Rack", choices = choices,
                  selected = sel, selectize = FALSE),
      conditionalPanel(
        sprintf("input.inv_form_rack === '%s'", COPS_INVENTORY_RACK_NEW),
        textInput("inv_form_rack_new", "New rack name", value = "",
                  placeholder = "e.g. KH27")))
  }

  # Canonical profile <select> — keys only, registry labels; `auto` is a
  # detection policy and never a choice.
  inv_profile_input <- function(selected = "") {
    choices <- c(stats::setNames("", "Select profile\u2026"),
                 cops_inventory_profile_choices())
    sel <- cops_profile_normalize(selected)
    if (!nzchar(sel) || !(sel %in% choices)) sel <- ""
    selectInput("inv_form_profile", "Profile", choices = choices,
                selected = sel, selectize = FALSE)
  }

  # Add Entry button — opens modal with empty form
  observeEvent(input$cfg_inv_add, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    inv_edit_idx(NULL)
    inv_edit_snapshot(NULL)
    inv_form_ru_init("")
    # Clear any stale RU left in the input map by a previous modal
    # session — onFlushed lands after the rendered input binds.
    session$onFlushed(function()
      updateTextInput(session, "inv_form_ru", value = ""), once = TRUE)
    # Rack choices come from the canonical registry frame at open — never
    # the browser's cached table, and never the 4-column file (it carries
    # no rack metadata beyond placements).
    frame <- tryCatch(cops_inventory_frame_db(), error = function(e) NULL)
    inv_edit_racks(cops_inventory_rack_names(frame))
    inv_modal_live_keys(cops_inventory_live_keys())
    showModal(modalDialog(
      title = "Add Inventory Entry",
      size = "m",
      easyClose = TRUE,
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("inv_save", "Save", class = "btn btn-success")
      ),
      div(class = "cops-muted",
          "Enter the inventory row below. Cluster, routes and identity are populated live by the enrolled agent."),
      br(),
      textInput("inv_form_hostname", "Hostname", value = "",
                placeholder = "e.g. node01"),
      uiOutput("inv_form_hostname_msg"),
      inv_profile_input(""),
      textInput("inv_form_bmc_ip", "BMC IP", value = "", placeholder = "e.g. 10.0.0.1"),
      uiOutput("inv_form_bmc_ip_msg"),
      inv_caption_identity,
      inv_rack_inputs(inv_edit_racks()),
      uiOutput("inv_form_ru_ui"),
      textInput("inv_form_height", "Height (U)", value = "", placeholder = "e.g. 1"),
      uiOutput("inv_form_height_msg"),
      inv_caption_placement,
      textInput("inv_form_bmc_user", "BMC User", value = "", placeholder = "e.g. root"),
      textInput("inv_form_bmc_check", "BMC Check", value = "", placeholder = "e.g. freeipmi_oob / os_native / unavailable"),
      inv_caption_bmc_cred
    ))
  })

  # Inline field validation for the add/edit modal — field-anchored, live,
  # and quiet while a field is untouched (empty never errors; the Save
  # path re-runs the same checks server-side as the authoritative gate).
  output$inv_form_hostname_msg <- renderUI({
    hn <- trimws(cops_or_dash(input$inv_form_hostname, ""))
    if (!nzchar(hn)) return(NULL)
    if (grepl("^KH[0-9]", hn))
      return(div(class = "cops-field-error", role = "alert",
                 "KH<digits> names are rack placeholders, not hostnames"))
    if (!grepl("^[A-Za-z0-9._-]{1,64}$", hn))
      return(div(class = "cops-field-error", role = "alert",
                 "Letters, digits, '.', '_' and '-' only (max 64 chars)"))
    NULL
  })
  output$inv_form_bmc_ip_msg <- renderUI({
    ip <- trimws(cops_or_dash(input$inv_form_bmc_ip, ""))
    if (!nzchar(ip)) return(NULL)
    nb <- cops_bmc_ip_normalize(ip)
    if (is.na(nb))
      return(div(class = "cops-field-error", role = "alert",
                 "Not a valid IP address"))
    # Mirrors the save gate exactly: only non-live-bound rows may not
    # claim a live agent's BMC key.  Live-bound edit rows render no BMC
    # input at all; add mode and offline-row edits both validate.
    if (!isTRUE(inv_edit_snapshot()$live_bound) &&
        nb %in% inv_modal_live_keys())
      return(div(class = "cops-field-error", role = "alert",
                 "This BMC belongs to a live agent row — edit that row instead"))
    NULL
  })
  output$inv_form_height_msg <- renderUI({
    h <- trimws(cops_or_dash(input$inv_form_height, ""))
    if (!nzchar(h)) return(NULL)
    hv <- suppressWarnings(as.integer(h))
    if (is.na(hv) || hv < 1L)
      return(div(class = "cops-field-error", role = "alert",
                 "Whole-number height in rack units (e.g. 2)"))
    NULL
  })

  # Bulk Edit button — opens modal with full text area
  observeEvent(input$cfg_inv_bulk, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    inv_edit_idx(NULL)
    racks_path <- cops_racks_path()
    # The editor must show canonical truth — force a LOCAL live sync
    # (registry + file only, never a network call) before reading.  The
    # frame comes from the registry projection (4-column racks.csv no
    # longer carries the internal bmc_* cells — a file-derived frame
    # would clear assignments on write-back).
    tryCatch(cops_inventory_live_sync_routed(racks_path, session_token(),
                                             force = TRUE),
             error = function(e)
               cops_swallow_log("edit-modal live sync", e))
    frame <- tryCatch(cops_inventory_frame_db(), error = function(e) NULL)
    # The live claim key is the AGENT-reported BMC (agent_bmc_ip, v16) —
    # the effective bmc_ip may be an operator assignment that
    # legitimately differs from the agent's claim.  Captured before the
    # FILE_COLUMNS subset below drops the extra frame column.
    frame_agent_bmc <- if (!is.null(frame) && nrow(frame)) {
      if ("agent_bmc_ip" %in% names(frame)) frame$agent_bmc_ip
      else frame$bmc_ip
    } else character(0)
    if (!is.null(frame)) {
      for (col in COPS_INVENTORY_FILE_COLUMNS)
        if (!col %in% names(frame)) frame[[col]] <- ""
      frame <- frame[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
    }
    if (is.null(frame)) frame <- as.data.frame(setNames(
      replicate(length(COPS_INVENTORY_FILE_COLUMNS), character(0),
                simplify = FALSE),
      COPS_INVENTORY_FILE_COLUMNS), stringsAsFactors = FALSE)
    # Live-bound rows: identity fields are read-only live values — the
    # agent owns hostname/bmc_ip/profile.  Only placement (rack/RU/
    # height) and BMC credential metadata stay editable, per row.
    live_keys <- cops_inventory_live_keys()
    live_hosts <- cops_inventory_live_hosts()
    row_bmc <- if (length(frame_agent_bmc))
      vapply(frame_agent_bmc, cops_bmc_ip_normalize, character(1))
    else character(0)
    row_hn <- if (nrow(frame)) tolower(trimws(frame$hostname))
    else character(0)
    is_live <- (!is.na(row_bmc) & row_bmc %in% live_keys) |
      (is.na(row_bmc) & row_hn %in% live_hosts)
    live_rows <- frame[is_live, , drop = FALSE]
    edit_rows <- frame[!is_live, , drop = FALSE]
    bulk_live_rows(live_rows)
    current_text <- if (nrow(edit_rows))
      paste(apply(edit_rows, 1, function(row) paste(row, collapse = ",")),
            collapse = "\n") else ""
    live_ui <- NULL
    if (nrow(live_rows)) {
      live_ui <- tagList(
        div(class = "cops-muted",
            sprintf("%d LIVE row(s) — hostname, BMC IP and profile are ",
                    nrow(live_rows)),
            "read-only agent truth; only RACK / RU / HEIGHT / BMC USER / ",
            "BMC CHECK are editable here."),
        div(class = "cops-bulk-live",
          style = "max-height: 300px; overflow-y: auto;",
          lapply(seq_len(nrow(live_rows)), function(i) {
            div(class = "cops-bulk-live-row",
              style = "display:flex; gap:6px; align-items:center; margin:2px 0;",
              tags$code(style = "min-width:16em;", live_rows$hostname[i]),
              tags$code(style = "min-width:10em;", live_rows$bmc_ip[i]),
              cops_pill(live_rows$profile[i], "neutral"),
              textInput(paste0("bulk_live_rack_", i), NULL,
                        value = live_rows$rack[i], width = "7em"),
              textInput(paste0("bulk_live_ru_", i), NULL,
                        value = live_rows$ru[i], width = "5em"),
              textInput(paste0("bulk_live_height_", i), NULL,
                        value = live_rows$height[i], width = "5em"),
              textInput(paste0("bulk_live_bmc_user_", i), NULL,
                        value = live_rows$bmc_user[i], width = "8em"),
              textInput(paste0("bulk_live_bmc_check_", i), NULL,
                        value = live_rows$bmc_check[i], width = "8em"))
          })),
        hr())
    }
    showModal(modalDialog(
      title = "Bulk Edit Inventory",
      size = "l",
      easyClose = TRUE,
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("inv_bulk_save", "Save", class = "btn btn-success")
      ),
      live_ui,
      div(class = "cops-muted",
          "Edit all offline/manual rows below — one CSV row per line. ",
          "HOSTNAME | RACK | RU | HEIGHT | PROFILE | BMC IP | BMC USER | BMC Check"),
      textAreaInput("inv_bulk_text", NULL,
        value = current_text, rows = 16, width = "100%",
        placeholder = "node01,RACK-01,24,1,cpu,10.0.0.1,root,freeipmi_oob")
    ))
  })

  # Re-derive the open node drawer after any inventory/layout mutation —
  # drawer-originated writes (BMC assign, RU edit, CSV import) bumped the
  # table triggers but left node_data() stale until the next poll.  Same
  # derivation as the row-open path, minus the modal show.
  refresh_open_drawer <- function() {
    if (is.null(current_node()) || is.null(node_data()))
      return(invisible(FALSE))
    data <- view_data()
    nd <- if (!is.null(data)) data$nodes[[current_node()]] else NULL
    if (is.null(nd)) return(invisible(FALSE))
    nd <- cops_node_detail_enrich(nd, current_node())
    node_data(nd)
    node_data_hash(digest::digest(nd, algo = "xxhash64"))
    sel_data(cops_sel_from_node(nd))
    invisible(TRUE)
  }

  # Every inventory mutation bumps inv_table_trigger — one observer fans
  # that out to the browser tables so the CURRENT page revalidates
  # (cursor position + selection preserved).
  observeEvent({
    inv_table_trigger()
    layout_trigger()
  }, {
    cops_paged_refresh(session, c("cfg_inventory_api_table"))
    refresh_open_drawer()
  }, ignoreInit = TRUE)

  # Refresh button
  observeEvent(input$cfg_inv_refresh, {
    if (!session_capability_cached("inventory:view")) return()
    inv_table_trigger(inv_table_trigger() + 1)
    showNotification("Inventory table refreshed", type = "message", duration = 2)
  })

  observeEvent(input$cfg_inv_fetch, {
    if (!cops_guard_capability(authenticated, session_user, "collection:run", session,
                               session_token)) return()
    if (initiate_running() || cops_fetch_process_active() ||
        !is.null(cops_job_active_find(
          cops_job_idem_key("collection.fetch", "all")))) {
      showNotification("FETCH DATA is already running", type = "warning")
      return()
    }
    initiate_running(TRUE)
    on.exit(initiate_running(FALSE))
    script <- file.path(cops_site()$app_dir, "bin", "cops-fetch-missing")
    if (!cops_fs_exists(script)) {
      showNotification("Fetch script not found", type = "error", duration = 5)
      return()
    }
    request_id <- cops_collection_run_id()
    stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
    base <- file.path(tempdir(), paste0("cops-fetch-", stamp))
    started <- cops_start_background(sprintf("Rscript %s --request-id %s",
                                    shQuote(script), shQuote(request_id)),
                                    paste0(base, ".out"), paste0(base, ".err"),
                                    paste0(base, ".pid"))
    if (!started) {
      showNotification("Fetch Missing Data could not start", type = "error", duration = 5)
      return()
    }
    cops_wait_for_fetch(request_id = request_id,
                        control_id = "cfg_inv_fetch")
  })


  # Save from Add/Edit modal (single row) — STAGE the validated row, then
  # show the shared confirm overlay with the field diff (Edit) or the new
  # row summary (Add).  The actual cops_inventory_mutate() write runs in
  # the inv_save_confirm observer after the nonce round-trip.
  observeEvent(input$inv_save, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    hostname  <- trimws(cops_or_dash(input$inv_form_hostname, ""))
    ru_raw    <- trimws(cops_or_dash(input$inv_form_ru, ""))
    height    <- suppressWarnings(as.integer(trimws(
      cops_or_dash(input$inv_form_height, ""))))
    profile   <- cops_profile_normalize(
      cops_or_dash(input$inv_form_profile, ""))
    if (identical(profile, "auto")) {
      showNotification(
        "'auto' is a detection policy, not an asset profile — pick a canonical profile.",
        type = "error", duration = 5)
      return()
    }
    bmc_ip    <- trimws(cops_or_dash(input$inv_form_bmc_ip, ""))
    bmc_user  <- trimws(cops_or_dash(input$inv_form_bmc_user, ""))
    bmc_check <- trimws(cops_or_dash(input$inv_form_bmc_check, ""))
    # The rack <select> resolves against the open-time rack set; the
    # __new__ sentinel requires the validated new-rack name.
    rack_res <- cops_inventory_rack_resolve(
      input$inv_form_rack, input$inv_form_rack_new, inv_edit_racks())
    if (!isTRUE(rack_res$ok)) {
      showNotification(rack_res$error, type = "error")
      return()
    }
    rack <- rack_res$rack
    # Live-bound edit: the modal renders no identity inputs — take the
    # SNAPSHOT row's hostname/profile/bmc_ip (server-side values captured
    # at open; the mutate closure re-asserts the canonical row's own
    # live-owned fields at write time).
    live_bound <- FALSE
    stored_row <- NULL
    edit_idx <- inv_edit_idx()
    snapshot <- inv_edit_snapshot()
    if (!is.null(edit_idx) && !is.null(snapshot)) {
      live_bound <- isTRUE(snapshot$live_bound)
      stored_row <- snapshot$fields
      if (live_bound) {
        hostname <- cops_or_dash(stored_row$hostname, edit_idx)
        profile  <- cops_or_dash(stored_row$profile, "auto")
        bmc_ip   <- cops_or_dash(stored_row$bmc_ip, "")
      }
    }
    if (!nzchar(hostname)) {
      showNotification("Hostname is required", type = "error")
      return()
    }
    # An offline/manual row can never claim a live agent's BMC key —
    # that identity belongs to the live row (BMC is the binding key).
    if (!live_bound) {
      nb <- cops_bmc_ip_normalize(bmc_ip)
      if (!is.na(nb) && nb %in% cops_inventory_live_keys()) {
        showNotification(
          "That BMC IP belongs to a live agent row — edit that row instead.",
          type = "error", duration = 6)
        return()
      }
    }
    if (!nzchar(rack)) {
      showNotification("Rack is required", type = "error")
      return()
    }
    if (!nzchar(profile)) {
      showNotification("Profile is required", type = "error")
      return()
    }
    # Central placement rule: `pdu` rows take an explicit bay (1.1-1.4);
    # everything else takes a positive integer RU.  `ru` stays the raw
    # character value written to the CSV.
    kind <- cops_kind_from_profile(profile, hostname)
    place <- cops_parse_placement(ru_raw, kind)
    if (!isTRUE(place$ok)) {
      showNotification(place$error, type = "error")
      return()
    }
    ru <- if (nzchar(place$bay)) place$bay else as.character(place$ru)
    if (is.na(height) || height < 1) {
      height <- 1
    }
    if (identical(kind, "pdu")) height <- 0L

    new_row <- list(hostname = hostname, rack = rack, ru = ru,
      height = as.character(as.integer(height)), profile = profile,
      bmc_ip = bmc_ip, bmc_user = bmc_user, bmc_check = bmc_check)
    is_edit <- !is.null(edit_idx)
    if (is_edit) {
      # Preview diff = what the operator intends to change, limited to
      # the fields the modal actually let them edit (live rows keep
      # identity read-only — no diff is possible there).
      diff_fields <- if (live_bound) COPS_INVENTORY_OPERATOR_FIELDS
                     else COPS_INVENTORY_FILE_COLUMNS
      diffs <- cops_inventory_edit_diff(stored_row %||% list(), new_row,
                                        diff_fields)
      if (!length(diffs)) {
        showNotification("No changes", type = "default", duration = 3)
        return()
      }
      details <- cops_inventory_diff_details(diffs)
      title <- sprintf("Save changes to %s?", hostname)
      message <- "Review the field changes before they are written to racks.csv."
    } else {
      diffs <- list()
      details <- cops_inventory_add_details(new_row)
      title <- sprintf("Add %s to inventory?", hostname)
      message <- "Review the new inventory row before it is written to racks.csv."
    }
    nonce <- cops_confirm_new_nonce()
    inv_save_stage(list(edit = is_edit, edit_hostname = edit_idx,
                        new_row = new_row, snapshot = snapshot,
                        diffs = diffs, height = height,
                        place = place, nonce = nonce))
    cops_browser_confirm(session,
      title = title, message = message,
      confirm_label = "Save", severity = "info",
      details = details,
      confirm_id = "inv_save_confirm",
      cancel_id = "inv_save_cancel",
      request_id = nonce)
  })

  observeEvent(input$inv_save_cancel, {
    inv_save_stage(NULL)
  }, ignoreInit = TRUE)

  # Confirmed row save — validation ran at stage time; this observer
  # replays the open-time snapshot INSIDE the mutate lock so a concurrent
  # heartbeat-sync or second operator can never be silently overwritten.
  observeEvent(input$inv_save_confirm, {
    staged <- inv_save_stage()
    if (is.null(staged) ||
        !cops_confirm_ok(input$inv_save_confirm, staged$nonce)) {
      cops_confirm_reenable(session)
      return()
    }
    inv_save_stage(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    snapshot <- staged$snapshot
    edit_idx <- staged$edit_hostname
    new_row <- staged$new_row
    racks_path <- cops_racks_path()
    live_keys <- cops_inventory_live_keys()
    live_hosts <- cops_inventory_live_hosts()
    # Targeted single-asset write — the canonical mutation fast path.
    # The open-time snapshot is replayed INSIDE the lock as the
    # expected-value/revision check; live-bound identity fields re-assert
    # from the asset record; the add-path duplicate-hostname contract is
    # must_create; live rows re-find their asset by the agent BMC key.
    res <- cops_inventory_mutate_routed(racks_path,
      list(hostname = if (!is.null(edit_idx)) snapshot$hostname
                   else cops_or_dash(new_row$hostname, ""),
        bmc_ip = if (!is.null(edit_idx) && isTRUE(snapshot$live_bound))
          snapshot$bmc_key else NULL,
        row = new_row,
        expected = if (!is.null(edit_idx)) snapshot$fields else NULL,
        expected_fields = if (isTRUE(snapshot$live_bound))
          COPS_INVENTORY_OPERATOR_FIELDS else COPS_INVENTORY_FILE_COLUMNS,
        live_bound = isTRUE(snapshot$live_bound),
        live_keys = live_keys, live_hosts = live_hosts,
        must_create = is.null(edit_idx),
        missing_conflict = TRUE,
        actor = cops_or_dash(session_user(), "operator"),
        op = "inventory_row_save",
        create_infra = TRUE), session_token())
    if (!isTRUE(res$ok)) {
      msg <- cops_or_dash(res$error, "Inventory write failed")
      if (startsWith(msg, "CONFLICT")) {
        # Ownership/concurrency conflict — reopen with FRESH canonical
        # values so the operator sees current truth, never a stale copy.
        showNotification(msg, type = "error", duration = 8)
        if (!is.null(edit_idx))
          inv_open_edit_modal(edit_idx, conflict_msg = msg)
        return()
      }
      showNotification(msg, type = "error")
      return()
    }
    # Row-level audit trail — the file-level "inventory_row_save" entry
    # cops_inventory_mutate() writes stays; this adds the hostname-targeted
    # row entry the History section reads back.
    tryCatch(cops_audit_log("inventory_row_save",
             target = cops_or_dash(new_row$hostname, ""),
             reason = if (isTRUE(staged$edit))
               cops_inventory_diff_reason(staged$diffs) else "added",
             result = "ok",
             actor = cops_or_dash(session_user(), "operator"),
             email = FALSE), error = function(e) NULL)
    layout_trigger(layout_trigger() + 1)
    inv_table_trigger(inv_table_trigger() + 1)
    removeModal()
    inventory_csv_warn(res)
    place <- staged$place
    loc <- if (nzchar(place$bay)) sprintf("bay %s", place$bay)
           else sprintf("U%d", place$ru)
    showNotification(sprintf("Saved %s: %s %s (%sU, %s)",
                             cops_or_dash(new_row$hostname, ""),
                             new_row$rack, loc,
                             cops_or_dash(new_row$height, "1"),
                             new_row$profile),
                     type = "message", duration = 3)
  })

  # Save from Bulk Edit modal — offline rows from the text area plus the
  # live rows' editable placement/credential fields; live identity fields
  # (hostname/bmc_ip/profile) are never taken from the form — the stored
  # BMC-key row keeps its key and the live overlay re-asserts the rest.
  observeEvent(input$inv_bulk_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    text <- cops_or_dash(input$inv_bulk_text, "")
    racks_path <- cops_racks_path()
    live_rows <- bulk_live_rows()
    if (is.null(live_rows)) live_rows <- data.frame(
      hostname = character(0), stringsAsFactors = FALSE)
    lines <- strsplit(trimws(text), "\n", fixed = TRUE)[[1]]
    lines <- trimws(lines)
    # Drop comment lines, blank lines, and a pasted header
    lines <- lines[nzchar(lines) &
                   !startsWith(lines, "#") &
                   !startsWith(lines, "rack,") &
                   !startsWith(lines, "hostname,")]
    n_cols <- length(COPS_INVENTORY_FILE_COLUMNS)
    errors <- character(0)
    parsed_rows <- list()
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
      # Legacy rows carrying the removed `type` column are tolerated —
      # field 5 is dropped.  Anything wider is rejected.
      if (length(fields) == n_cols + 1L) fields <- fields[-5L]
      if (length(fields) > n_cols) {
        errors <- c(errors, sprintf("Line %d: too many fields (got %d, expected %d)", i, length(fields), n_cols))
        next
      }
      while (length(fields) < n_cols) fields <- c(fields, "")
      # Placement sanity through the central parser: blank RU is allowed
      # (unplaced inventory); a non-blank value must parse for its kind —
      # vertical PDUs take bays 1.1-1.4, other kinds an integer RU.
      if (nzchar(fields[3L])) {
        fkind <- cops_kind_from_profile(tolower(fields[5L]), fields[1L])
        fplace <- cops_parse_placement(fields[3L], fkind)
        if (!isTRUE(fplace$ok)) {
          errors <- c(errors, sprintf("Line %d: %s", i, fplace$error))
          next
        }
      }
      # A typed line can never claim a live agent's BMC key — those rows
      # are only editable through the read-only-identity grid above.
      nb <- cops_bmc_ip_normalize(fields[6L])
      if (!is.na(nb) && nb %in% cops_inventory_live_keys()) {
        errors <- c(errors, sprintf(
          "Line %d: BMC IP %s belongs to a live agent row — use the grid above",
          i, fields[6L]))
        next
      }
      parsed_rows[[length(parsed_rows) + 1L]] <- as.list(
        setNames(fields, COPS_INVENTORY_FILE_COLUMNS))
    }
    # Live rows: read the editable placement/credential inputs; identity
    # columns stay the stored live values (the form never carried them).
    live_out <- list()
    for (i in seq_len(nrow(live_rows))) {
      live_out[[length(live_out) + 1L]] <- list(
        hostname = live_rows$hostname[i],
        rack = trimws(cops_or_dash(input[[paste0("bulk_live_rack_", i)]],
                                   live_rows$rack[i])),
        ru = trimws(cops_or_dash(input[[paste0("bulk_live_ru_", i)]],
                                 live_rows$ru[i])),
        height = trimws(cops_or_dash(input[[paste0("bulk_live_height_", i)]],
                                     live_rows$height[i])),
        profile = live_rows$profile[i],
        bmc_ip = live_rows$bmc_ip[i],
        bmc_user = trimws(cops_or_dash(input[[paste0("bulk_live_bmc_user_", i)]],
                                       live_rows$bmc_user[i])),
        bmc_check = trimws(cops_or_dash(input[[paste0("bulk_live_bmc_check_", i)]],
                                        live_rows$bmc_check[i])))
    }
    if (length(errors) > 0) {
      showNotification(sprintf("%d error(s) found", length(errors)),
                       type = "error", duration = 8)
      return()
    }
    # BMC-key uniqueness across the whole write: no two output rows may
    # share a normalized BMC IP.
    if (length(parsed_rows) || length(live_out)) {
      all_bmc <- vapply(c(parsed_rows, live_out), function(r)
        cops_bmc_ip_normalize(cops_or_dash(r$bmc_ip, "")), character(1))
      dup_bmc <- unique(all_bmc[!is.na(all_bmc) & duplicated(all_bmc)])
      if (length(dup_bmc)) {
        showNotification(sprintf("Duplicate BMC IP(s): %s",
                                 paste(dup_bmc, collapse = ", ")),
                         type = "error", duration = 8)
        return()
      }
    }
    if (!length(parsed_rows) && !length(live_out)) {
      # Empty = clear inventory
      res <- cops_inventory_mutate(racks_path, function(f)
        f[0, , drop = FALSE],
        actor = cops_or_dash(session_user(), "operator"),
        op = "inventory_bulk_clear")
      if (!isTRUE(res$ok)) {
        showNotification(cops_or_dash(res$error, "Inventory write failed"),
                         type = "error")
        return()
      }
      layout_trigger(layout_trigger() + 1)
      inv_table_trigger(inv_table_trigger() + 1)
      removeModal()
      inventory_csv_warn(res)
      showNotification("Inventory cleared", type = "message", duration = 3)
      return()
    }
    all_rows <- c(parsed_rows, live_out)
    res <- cops_inventory_mutate(racks_path, function(f) {
      out <- do.call(rbind, lapply(all_rows, function(r)
        as.data.frame(r, stringsAsFactors = FALSE)))
      for (col in COPS_INVENTORY_FILE_COLUMNS)
        if (!col %in% names(out)) out[[col]] <- ""
      out[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
    }, actor = cops_or_dash(session_user(), "operator"),
       op = "inventory_bulk_save",
       create_infra = TRUE)
    if (!isTRUE(res$ok)) {
      showNotification(cops_or_dash(res$error, "Inventory write failed"),
                       type = "error")
      return()
    }
    layout_trigger(layout_trigger() + 1)
    inv_table_trigger(inv_table_trigger() + 1)
    removeModal()
    inventory_csv_warn(res)
    showNotification(sprintf("Saved inventory: %d rows (%d live)",
                             length(all_rows), length(live_out)),
                     type = "message", duration = 4)
  })

  # Per-row Edit/Remove — delegated data-cops-input events carrying the
  # row's HOSTNAME.  The modal fields resolve server-side from the
  # inventory_rows read model; the browser never asserts row values.
  #
  # inv_open_edit_modal() is also the conflict-recovery path: when the
  # mutate-closure snapshot check refuses a save ("CONFLICT: ..."), the
  # modal reopens with FRESH canonical values — the operator sees what
  # changed instead of silently overwriting it.
  inv_open_edit_modal <- function(dev_name, conflict_msg = NULL) {
    row <- tryCatch(cops_inventory_row_routed(dev_name, session_token()),
                    error = function(e) NULL)
    if (is.null(row)) {
      showNotification(sprintf("Inventory row for %s not found.", dev_name),
                       type = "error", duration = 4)
      return(invisible(FALSE))
    }
    inv_edit_idx(dev_name)
    inv_form_ru_init(cops_or_dash(row$ru, ""))
    # Force the fresh canonical RU — the renderUI prefers the live input
    # value, so a prior modal session's stale entry must be overwritten
    # once the rendered input binds (onFlushed, after the flush).
    ru_open <- cops_or_dash(row$ru, "")
    ru_kind <- cops_kind_from_profile(
      cops_profile_normalize(cops_or_dash(row$profile, "")), dev_name)
    session$onFlushed(function() {
      if (identical(ru_kind, "pdu"))
        updateSelectInput(session, "inv_form_ru", selected = ru_open)
      else updateTextInput(session, "inv_form_ru", value = ru_open)
    }, once = TRUE)
    # Live-bound row: hostname/profile/BMC IP are read-only live truth —
    # only placement and BMC credential metadata are editable.  A typo
    # can never replace a live agent's BMC identity.
    live_keys <- cops_inventory_live_keys()
    live_hosts <- cops_inventory_live_hosts()
    # Live-bound keys on the AGENT-REPORTED bmc (v16): the projected
    # bmc_ip may be the operator assignment, which legitimately differs
    # from the agent's claim — assignment ≠ live-binding key.
    row_nbmc <- cops_bmc_ip_normalize(
      cops_or_dash(row$agent_bmc_ip, ""))
    if (is.na(row_nbmc))
      row_nbmc <- cops_bmc_ip_normalize(cops_or_dash(row$bmc_ip, ""))
    live_bound <- (!is.na(row_nbmc) && row_nbmc %in% live_keys) ||
      (is.na(row_nbmc) &&
       tolower(trimws(cops_or_dash(row$hostname, ""))) %in% live_hosts)
    # Open-time snapshot for the optimistic-concurrency check: the
    # operator-editable values + live-bound status + racks.csv revision.
    # The save path replays this inside the mutate lock.
    inv_edit_snapshot(cops_inventory_edit_snapshot(
      row, live_bound,
      revision = tryCatch(
        cops_inventory_revision_fast(cops_racks_path()),
        error = function(e) ""),
      live_keys = live_keys))
    frame <- tryCatch(cops_inventory_frame_db(), error = function(e) NULL)
    inv_edit_racks(cops_inventory_rack_names(frame))
    inv_modal_live_keys(cops_inventory_live_keys())
    id_field <- function(lbl, val) div(class = "cops-commission-row",
      style = "display:flex; justify-content:space-between; padding:2px 0;",
      span(class = "cops-muted", lbl), tags$code(val))
    showModal(modalDialog(
      title = sprintf("Edit %s", dev_name),
      size = "m",
      easyClose = TRUE,
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("inv_save", "Save", class = "btn btn-success")
      ),
      if (!is.null(conflict_msg))
        div(class = "cops-commission-error", conflict_msg) else NULL,
      if (live_bound) tagList(
        div(class = "cops-pill cops-pill-good", "LIVE AGENT"),
        id_field("Hostname", dev_name),
        id_field("Profile", cops_or_dash(row$profile, "")),
        id_field("BMC IP", cops_or_dash(row$bmc_ip, "")),
        inv_caption_identity)
      else tagList(
        textInput("inv_form_hostname", "Hostname", value = dev_name),
        inv_profile_input(cops_or_dash(row$profile, "")),
        textInput("inv_form_bmc_ip", "BMC IP",
                  value = cops_or_dash(row$bmc_ip, "")),
        inv_caption_identity),
      inv_rack_inputs(inv_edit_racks(), cops_or_dash(row$rack, "")),
      uiOutput("inv_form_ru_ui"),
      textInput("inv_form_height", "Height (U)",
                value = cops_or_dash(row$height, "")),
      inv_caption_placement,
      textInput("inv_form_bmc_user", "BMC User",
                value = cops_or_dash(row$bmc_user, "")),
      textInput("inv_form_bmc_check", "BMC Check",
                value = cops_or_dash(row$bmc_check, "")),
      inv_caption_bmc_cred,
      # Row-level mutation history — bounded tail of the JSONL audit
      # log filtered to this hostname; muted "no history" when absent.
      div(id = "inv_history",
        tags$h5(class = "cops-identity-group", "History"),
        cops_inventory_history_ui(dev_name))
    ))
    invisible(TRUE)
  }

  observeEvent(input$inv_edit_row, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    dev_name <- cops_or_dash(as.character(input$inv_edit_row)[1L], "")
    if (!nzchar(dev_name)) return()
    inv_open_edit_modal(dev_name)
  }, ignoreInit = TRUE)

  observeEvent(input$inv_del_row, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    dev_name <- cops_or_dash(as.character(input$inv_del_row)[1L], "")
    if (!nzchar(dev_name)) return()
    nonce <- cops_confirm_new_nonce()
    inv_del_pending(list(name = dev_name, nonce = nonce))
    cops_browser_confirm(session,
      title = sprintf("Remove %s?", dev_name),
      message = "This will delete the entry from the inventory (racks.csv).",
      confirm_label = "Remove",
      severity = "danger",
      confirm_id = "inv_del_confirm",
      cancel_id = "inv_del_cancel",
      request_id = nonce,
      details = list(Asset = dev_name))
  }, ignoreInit = TRUE)

  observeEvent(input$inv_del_cancel, {
    inv_del_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  # Confirm removal from inventory table
  observeEvent(input$inv_del_confirm, {
    staged <- inv_del_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$inv_del_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    inv_del_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    dev_name <- staged$name
    racks_path <- cops_racks_path()
    if (!cops_fs_exists(racks_path)) {
      showNotification("Inventory file not found.", type = "error",
                       duration = 4)
      return()
    }
    res <- cops_inventory_mutate_routed(racks_path,
      list(hostname = dev_name, remove = TRUE,
        actor = cops_or_dash(session_user(), "operator"),
        op = "inventory_row_delete"), session_token())
    if (!isTRUE(res$ok)) {
      showNotification(cops_or_dash(res$error, "Inventory write failed"),
                       type = "error")
      return()
    }
    # Row-level audit — the History section reads hostname-targeted
    # inventory_* entries back from the JSONL log.
    tryCatch(cops_audit_log("inventory_row_delete",
             target = dev_name, reason = "removed", result = "ok",
             actor = cops_or_dash(session_user(), "operator"),
             email = FALSE), error = function(e) NULL)
    layout_trigger(layout_trigger() + 1)
    inv_table_trigger(inv_table_trigger() + 1)
    inventory_csv_warn(res)
    showNotification(sprintf("Removed %s from inventory", dev_name),
                     type = "message", duration = 3)
  })

  # Apply bulk inventory text to racks.csv
  observeEvent(input$cfg_inventory_apply, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    if (cops_tm_blocked()) return()
    text <- input$cfg_inventory_bulk
    if (is.null(text) || !nzchar(trimws(text))) {
      showNotification("Paste inventory data first", type = "error")
      return()
    }
    pending_action(list(type = "inv_apply", text = text,
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_inventory_apply <- function(text) {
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
    # Parse each line in the canonical file format (a legacy `type` column
    # at position 5 is tolerated and dropped).
    n_cols <- length(COPS_INVENTORY_FILE_COLUMNS)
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
      if (length(fields) == n_cols + 1L) fields <- fields[-5L]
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
      profile <- cops_profile_normalize(fields[5])
      if (identical(profile, "auto")) {
        errors <- c(errors, sprintf(
          "Line %d: 'auto' is a detection policy, not an asset profile (%s)",
          i, device))
        next
      }
      ipmi_ip <- trimws(fields[6])
      ipmi_user <- trimws(fields[7])
      rows[[length(rows) + 1]] <- list(
        hostname = device, rack = fields[2], ru = ru,
        height = height, profile = profile,
        bmc_ip = ipmi_ip, bmc_user = ipmi_user,
        bmc_check = fields[8])
      # Build BMC map entry if IP is provided
      if (nzchar(ipmi_ip)) {
        bmc_entries[[device]] <- ipmi_ip
      }
    }
    if (length(errors) > 0) {
      output$cfg_inventory_result <- renderUI({
        div(class = "cops-commission-error",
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
    racks_path <- cops_racks_path()
    csv_lines <- COPS_INVENTORY_HEADER
    for (r in rows) {
      csv_lines <- c(csv_lines, paste(c(
        r$hostname, r$rack, as.integer(r$ru), as.integer(r$height),
        r$profile, r$bmc_ip, r$bmc_user,
        r$bmc_check), collapse = ","))
    }
    tmp <- tempfile(pattern = ".racks.verify.", tmpdir = dirname(racks_path))
    on.exit(unlink(tmp), add = TRUE)
    writeLines(csv_lines, tmp)
    verify <- cops_load_local_racks(tmp)
    if (!verify$configured || length(verify$issues) > 0) {
      output$cfg_inventory_result <- renderUI({
        div(class = "cops-commission-error",
          tags$ul(lapply(verify$issues, function(e) tags$li(e))))
      })
      showNotification(sprintf("%d layout issue(s) found", length(verify$issues)),
                       type = "error")
      return()
    }
    # No issues — replace the live racks file through the one mutation
    # path (lock + live-truth overlay + backup + atomic write + refresh).
    new_frame <- cops_inventory_csv_read(tmp)
    res <- cops_inventory_mutate(racks_path, function(f) new_frame,
      actor = cops_or_dash(session_user(), "operator"),
      op = "inventory_paste_apply",
      create_infra = TRUE)
    if (!isTRUE(res$ok)) {
      showNotification(cops_or_dash(res$error, "Inventory write failed"),
                       type = "error")
      return()
    }
    inventory_csv_warn(res)
    # Update BMC map with new entries (merge with existing)
    bmc_path <- cops_bmc_map_path()
    if (length(bmc_entries) > 0) {
      existing_bmc <- character(0)
      existing_names <- character(0)
      if (cops_fs_exists(bmc_path)) {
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
      div(class = "cops-banner",
        sprintf("Applied %d device(s) to rack layout. ", length(rows)),
        if (length(bmc_entries) > 0) sprintf("%d BMC map entries added. ", length(bmc_entries)) else "",
        "Rack view updated.")
    })
    showNotification(sprintf("Applied %d devices to rack layout", length(rows)),
                     type = "message", duration = 3)
  }

  # Clear all server entries from racks.csv
  inv_clear_pending <- reactiveVal(NULL)

  observeEvent(input$cfg_inventory_clear, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    nonce <- cops_confirm_new_nonce()
    inv_clear_pending(nonce)
    cops_browser_confirm(session,
      title = "Clear ALL inventory?",
      message = "This wipes every device from racks.csv and clears the BMC map. The rack layout becomes empty.",
      confirm_label = "Clear Inventory",
      severity = "danger",
      confirm_id = "inv_clear_confirm",
      cancel_id = "inv_clear_cancel",
      request_id = nonce,
      details = list(Scope = "entire physical inventory + BMC map"))
  })

  observeEvent(input$inv_clear_cancel, {
    inv_clear_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$inv_clear_confirm, {
    staged <- inv_clear_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$inv_clear_confirm, staged)) {
      cops_confirm_dismiss(session)
      return()
    }
    inv_clear_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    racks_path <- cops_racks_path()
    # Wipe the rack CSV completely — canonical header only, no devices
    res <- cops_inventory_mutate(racks_path, function(f)
      f[0, , drop = FALSE],
      actor = cops_or_dash(session_user(), "operator"),
      op = "inventory_clear")
    if (!isTRUE(res$ok)) {
      showNotification(cops_or_dash(res$error, "Inventory write failed"),
                       type = "error")
      return()
    }
    # Clear the BMC map too
    bmc_path <- cops_bmc_map_path()
    if (cops_fs_exists(bmc_path)) writeLines(character(0), bmc_path)
    inventory_csv_warn(res)
    # Clear the BMC map too
    bmc_path <- cops_bmc_map_path()
    if (cops_fs_exists(bmc_path)) writeLines(character(0), bmc_path)
    # Clear the text area
    updateTextAreaInput(session, "cfg_inventory_bulk", value = "")
    # Trigger rack layout reload so rack view disappears
    layout_trigger(layout_trigger() + 1)
    output$cfg_inventory_result <- renderUI({
      div(class = "cops-banner", "Inventory cleared. Rack layout is now empty.")
    })
    showNotification("Inventory cleared — rack view reset to empty", type = "message", duration = 3)
  })



  # --- Config: out-of-band collection summary --------------------------------
  #
  # Summarizes the management-side FreeIPMI collector: dependency health,
  # binding/credential coverage, last-sweep outcome, staleness, and the
  # configured concurrency/rate limits.  All values come from
  # cops_oob_collection_status() — pure metadata, no BMC contact.
  cfg_oob_status <- reactiveVal(list(state = "idle"))
  cfg_oob_job <- reactiveVal(NULL)
  cfg_oob_generation <- 0L
  cfg_oob_stop <- function() {
    cops_admin_collection_status_stop(isolate(cfg_oob_job()))
    cfg_oob_job(NULL)
  }
  session$onSessionEnded(cfg_oob_stop)

  cfg_oob_reset <- function() {
    cfg_oob_generation <<- cfg_oob_generation + 1L
    cfg_oob_stop()
    cfg_oob_status(list(state = "idle"))
  }
  observeEvent(config_reload(), cfg_oob_reset(), ignoreInit = TRUE)
  observeEvent(input$cfg_oob_retry, cfg_oob_reset(), ignoreInit = TRUE)

  observe({
    allowed <- session_capability_cached("*")
    if (!isTRUE(allowed)) {
      cfg_oob_stop()
      cfg_oob_status(list(state = "idle"))
      return()
    }
    # Both legacy Config and Administration mount this same output. Start
    # only when its real binding becomes visible, not for a hidden page.
    if (!identical(session$clientData$output_cfg_oob_summary_hidden, FALSE) ||
        !identical(cfg_oob_status()$state, "idle")) return()
    job <- cops_admin_collection_status_start()
    if (is.null(job)) {
      cfg_oob_status(list(state = "error"))
      return()
    }
    job$generation <- cfg_oob_generation
    cfg_oob_job(job)
    cfg_oob_status(list(state = "loading"))
  })

  observe({
    job <- cfg_oob_job()
    if (is.null(job)) return()
    invalidateLater(250, session)
    if (!isTRUE(session_capability_cached("*"))) {
      cfg_oob_stop()
      cfg_oob_status(list(state = "idle"))
      return()
    }
    alive <- isTRUE(tryCatch(job$proc$is_alive(), error = function(e) FALSE))
    expired <- as.numeric(difftime(Sys.time(), job$started, units = "secs")) > 180
    if (alive && !expired) return()
    exit <- tryCatch(job$proc$get_exit_status(), error = function(e) NULL)
    value <- if (!expired && identical(exit, 0L))
      tryCatch(suppressWarnings(readRDS(job$path)), error = function(e) NULL) else NULL
    cfg_oob_stop()
    # A cancelled generation cannot replace a newer configuration read.
    if (!identical(job$generation, cfg_oob_generation)) return()
    if (is.list(value) && isTRUE(value$ok) && is.list(value$data) &&
        is.list(value$data$coverage) && is.list(value$data$freeipmi) &&
        is.list(value$data$protocol_coverage)) {
      cfg_oob_status(list(state = "ready", data = value$data))
    } else cfg_oob_status(list(state = "error"))
  })

  output$cfg_oob_summary <- renderUI({
    req(session_capability_cached("*"))
    state <- cfg_oob_status()
    if (identical(state$state, "ready"))
      return(cops_admin_collection_status_ui(state$data))
    if (identical(state$state, "error"))
      return(cops_state_error("Out-of-band collection status",
        "Collection status is unavailable. Retry to read the current metadata.",
        retry_input = "cfg_oob_retry"))
    cops_state_loading("Out-of-band collection status",
      "Reading current binding, credential and collector metadata…")
  })


  # --- Config: edit out-of-band collection settings ----------------------------
  #
  # The management-side FreeIPMI collector talks to each asset's bound BMC
  # endpoint over remote IPMI LAN; credentials live in the protected BMC
  # credential profiles (separate pane), never here.  These settings tune
  # the sweep's timeouts, concurrency and cadence only.
  observeEvent(input$cfg_edit_ipmi, {
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    cfg <- cops_load_clusters()
    ipmi <- cfg$ipmi
    showModal(modalDialog(
      title = "Edit Collection Settings",
      size = "m",
      easyClose = TRUE,
      tagList(
        div(class = "cops-muted",
            paste0("BMC hardware data is collected out-of-band by the COPS ",
                   "management services via FreeIPMI over remote IPMI LAN — ",
                   "directly to each asset's bound BMC endpoint. These ",
                   "settings tune sweep timeouts, concurrency and cadence; ",
                   "BMC endpoints and credential profiles are managed under ",
                   "BMC Credentials.")),
        numericInput("cfg_ipmi_timeout", "Timeout (seconds)",
                     value = ipmi$timeout_s, min = 1, width = "120px"),
        numericInput("cfg_ipmi_workers", "Parallel workers",
                     value = ipmi$max_workers, min = 1, max = 100, width = "120px"),
        numericInput("cfg_ipmi_cycle_min", "Collection cycle (minutes)",
                     value = if (!is.null(ipmi$collection_cycle_min)) ipmi$collection_cycle_min else 10,
                     min = 1, width = "120px")
      ),
      footer = tagList(
        modalButton("Cancel"),
        cops_action_button("cfg_ipmi_save", "Save", class = "btn btn-success")
      )
    ))
  })

  observeEvent(input$cfg_ipmi_save, {
    if (cops_tm_blocked()) return()
    if (!cops_guard_capability(authenticated, session_user, "*", session,
                               session_token)) return()
    cfg <- cops_load_clusters()
    cfg$ipmi$execution <- "management_oob"
    cfg$ipmi$interface <- "freeipmi_oob"
    cfg$ipmi$timeout_s <- as.integer(input$cfg_ipmi_timeout)
    cfg$ipmi$max_workers <- as.integer(input$cfg_ipmi_workers)
    cfg$ipmi$collection_cycle_min <- as.integer(input$cfg_ipmi_cycle_min)
    cops_save_clusters(cfg)
    cycle_file <- cops_site()$ipmi_cycle_file
    cycle_dir <- dirname(cycle_file)
    if (!cops_fs_dir_exists(cycle_dir)) dir.create(cycle_dir, recursive = TRUE, mode = "0700")
    cycle_min <- as.integer(input$cfg_ipmi_cycle_min)
    if (length(cycle_min) == 0L || is.na(cycle_min) || cycle_min < 1L) cycle_min <- 10L
    writeLines(as.character(cycle_min), cycle_file)
    Sys.chmod(cycle_file, mode = "0644")
    removeModal()
    config_reload(config_reload() + 1)
    showNotification("Collection settings saved", type = "message", duration = 3)
  })


  # --- Network Topology tab -------------------------------------------------

  output$network_toolbar <- renderUI({
    req(session_data_allowed("nodes:view"))
    cops_network_toolbar_ui(network_model())
  })
  output$network_infographic <- renderUI({
    req(session_data_allowed("nodes:view"))
    cops_network_infographic_ui()
  })
  # Reports live under Config → Reports (legacy config tab + Administration
  # Center "Operations & Recovery" section both mount this one output).  The
  # retired main-nav tab redirects client-side — keep the same read gate and
  # the post-regeneration/poll refresh trigger it relied on.
  output$reports_body <- renderUI({
    req(session_capability_cached("inventory:view"))
    report_assets_trigger()
    invalidateLater(30000, session)
    cops_reports_page_ui()
  })

  output$reports_generation_status <- renderUI({
    req(session_capability_cached("inventory:view"))
    state <- report_regeneration_state()
    status <- cops_or_dash(state$status, "idle")
    if (identical(status, "idle")) return(NULL)
    icon_name <- switch(status,
      running = "rotate", success = "check-circle",
      warning = "circle-info", error = "triangle-exclamation", "circle-info")
    icon_class <- if (identical(status, "running")) "fa-spin" else NULL
    div(class = paste("cops-report-generation-status", paste0("is-", status)),
      shiny::icon(icon_name, class = icon_class),
      span(cops_or_dash(state$message, "Report status unavailable"))
    )
  })

  observeEvent(input$regenerate_reports, {
    if (!cops_guard_capability(authenticated, session_user, "collection:run", session,
                               session_token)) return()
    if (cops_tm_blocked()) return()
    pending_action(list(type = "report_regen",
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_report_regen <- function(source = "") {
    current <- report_regeneration_proc()
    if (!is.null(current) && isTRUE(tryCatch(current$is_alive(), error = function(error) FALSE))) {
      report_regeneration_state(list(
        status = "running",
        message = "Report generation is already running. Downloads remain available while it finishes.",
        started_epoch = Sys.time()
      ))
      return()
    }

    script <- file.path(cops_site()$app_dir, "bin", "cops-report-prewarm")
    if (!cops_fs_exists(script) || file.access(script, 1L) != 0L) {
      report_regeneration_state(list(status = "error", message = "The report generator is unavailable."))
      return()
    }
    proc <- tryCatch(
      processx::process$new(script, wd = cops_site()$app_dir,
        supervise = TRUE, stdout = "|", stderr = "2>&1"),
      error = function(error) NULL
    )
    if (is.null(proc)) {
      report_regeneration_state(list(status = "error", message = "Could not start report generation."))
      return()
    }
    proc$journal_id <- cops_job_add("report", "all", "REGENERATE REPORTS",
      actor = cops_or_dash(session_user(), ""),
      idempotency_key = cops_job_idem_key("report.regenerate", "all"),
      control_id = source)
    report_regeneration_proc(proc)
    report_regeneration_state(list(
      status = "running",
      message = "Regenerating Data Center and Network reports in the background…",
      started_epoch = Sys.time()
    ))
    cops_audit_log("report_regeneration", target = "datacenter,network",
      result = "started", actor = cops_or_dash(session_user(), "user"),
      session_id = session_id, email = FALSE)
  }

  observe({
    proc <- report_regeneration_proc()
    if (is.null(proc)) return()
    invalidateLater(1000, session)
    state <- report_regeneration_state()
    started <- state$started_epoch
    if (!is.null(started) && is.finite(as.numeric(started)) &&
        as.numeric(difftime(Sys.time(), started, units = "secs")) > 300) {
      tryCatch(proc$kill(), error = function(error) NULL)
      report_regeneration_proc(NULL)
      if (!is.null(proc$journal_id))
        cops_job_update(proc$journal_id, status = "timeout", progress = 1,
                        message = "report generation exceeded five minutes")
      report_regeneration_state(list(status = "error", message = "Report generation exceeded five minutes and was stopped."))
      cops_audit_log("report_regeneration", target = "datacenter,network",
        result = "timeout", actor = cops_or_dash(session_user(), "user"),
        session_id = session_id, email = FALSE)
      return()
    }
    if (isTRUE(tryCatch(proc$is_alive(), error = function(error) FALSE))) return()

    output_text <- tryCatch(paste(proc$read_all_output_lines(), collapse = "\n"),
                            error = function(error) "")
    exit_status <- tryCatch(proc$get_exit_status(), error = function(error) NA_integer_)
    report_regeneration_proc(NULL)
    if (!is.null(proc$journal_id))
      cops_job_update(proc$journal_id,
        status = if (identical(exit_status, 0L)) "done" else "failed",
        progress = 1,
        message = cops_truncate(output_text, 180))
    report_assets_trigger(report_assets_trigger() + 1L)
    if (identical(exit_status, 0L) && grepl("skipped: another render is active", output_text, fixed = TRUE)) {
      status <- "warning"
      message <- "Another report generation is already running. Downloads remain available and the page will update automatically."
      audit_result <- "already_running"
    } else if (identical(exit_status, 0L)) {
      status <- "success"
      message <- paste("Both reports regenerated successfully at", format(Sys.time(), "%I:%M %p %Z"))
      audit_result <- "success"
    } else {
      status <- "error"
      message <- "Report generation failed. Existing report downloads are still available."
      audit_result <- paste0("failed_", cops_or_dash(exit_status, "unknown"))
    }
    report_regeneration_state(list(status = status, message = message))
    cops_audit_log("report_regeneration", target = "datacenter,network",
      result = audit_result, actor = cops_or_dash(session_user(), "user"),
      session_id = session_id, email = FALSE)
  })

  network_search <- debounce(reactive(input$network_search), 250)

  observeEvent(list(authenticated(), network_flow_structure_id()), {
    if (!session_data_allowed("nodes:view")) {
      session$sendCustomMessage("cops:flow-model", NULL)
      return()
    }
    session$sendCustomMessage("cops:flow-model", cops_network_flow_payload(network_flow_model()))
  }, ignoreNULL = TRUE)

  # Pull-based re-send: the lazy topology bundle asks for the model once it
  # has bound its handlers (the eager flush above can precede script
  # registration, which would otherwise leave the frame permanently empty).
  observeEvent(input$cops_flow_model_request, {
    if (!session_data_allowed("nodes:view")) return()
    if (!identical(input$main_nav, "Network Topology")) return()
    if (!nzchar(isolate(network_flow_structure_id()))) return()
    flow <- tryCatch(network_flow_model(), error = function(e) NULL)
    session$sendCustomMessage("cops:flow-model",
      if (is.null(flow)) NULL else cops_network_flow_payload(flow))
  }, ignoreInit = TRUE)

  network_flow_focus <- reactive({
    req(session_data_allowed("nodes:view"))
    cops_network_flow_focus(
      network_flow_model(),
      network_search(),
      input$network_filter_subnet,
      input$network_filter_node,
      input$network_filter_class
    )
  })

  observeEvent(network_flow_focus(), {
    if (!session_data_allowed("nodes:view")) return()
    session$sendCustomMessage("cops:flow-focus", network_flow_focus())
  }, ignoreNULL = FALSE)

  observeEvent(input$cops_network_flow_expand, {
    req(session_data_allowed("nodes:view"))
    flow <- network_flow_model()
    cidr <- as.character(input$cops_network_flow_expand)
    req(flow, nzchar(cidr))
    session$sendCustomMessage("cops:flow-nodes", list(
      fingerprint = flow$fingerprint,
      cidr = cidr,
      # Freshness is intentionally read from the live network model, not
      # the structure-keyed flow cache: reachability flips must mark nodes
      # stale without forcing a topology rebuild.
      nodes = cops_network_flow_nodes(flow, cidr,
        evidence = isolate(network_model())$host_evidence)
    ))
  }, ignoreNULL = TRUE)

  outputOptions(output, "network_infographic", suspendWhenHidden = FALSE)

  output$network_tree <- renderUI({
    req(session_data_allowed("nodes:view"), input$main_nav == "Network Topology")
    cops_network_tree_ui(network_model())
  })

  output$network_tree_detail <- renderUI({
    req(session_data_allowed("nodes:view"), input$main_nav == "Network Topology",
        input$cops_network_tree_select)
    m <- network_model()
    id <- as.character(input$cops_network_tree_select)
    if (is.null(m) || !nzchar(id)) return(NULL)
    detail <- cops_network_tree_node_detail(m, id)
    cops_network_tree_detail_ui(detail)
  })

  outputOptions(output, "network_tree", suspendWhenHidden = TRUE)
  outputOptions(output, "network_tree_detail", suspendWhenHidden = TRUE)

  observeEvent(input$cops_network_tree_expand, {
    if (!session_data_allowed("nodes:view")) return()
    m <- network_model()
    req(m, input$main_nav == "Network Topology")
    id <- as.character(input$cops_network_tree_expand)
    children <- if (!nzchar(id)) cops_network_tree_root(m) else cops_network_tree_children(m, id)
    session$sendCustomMessage("cops:tree-children", list(id = id, children = children))
  }, ignoreNULL = TRUE)

  observeEvent(input$cops_network_tree_search, {
    if (!session_data_allowed("nodes:view")) return()
    m <- network_model()
    req(m, input$main_nav == "Network Topology")
    q <- as.character(input$cops_network_tree_search)
    ids <- cops_network_tree_search(m, q)
    session$sendCustomMessage("cops:tree-search", list(query = q, ids = ids))
  }, ignoreNULL = FALSE, ignoreInit = TRUE)

  observeEvent(input$cops_network_tree_expand_all, {
    if (!session_data_allowed("nodes:view")) return()
    m <- network_model()
    req(m, input$main_nav == "Network Topology")
    full <- cops_network_tree_full(m)
    session$sendCustomMessage("cops:tree-children", list(id = "", children = full))
  })

  output$network_subnets_table <- DT::renderDT({
    req(session_data_allowed("nodes:view"))
    m <- network_model()
    if (is.null(m) || is.null(m$subnets_df) || nrow(m$subnets_df) == 0) return(DT::datatable(data.frame(Note = character(0))))
    DT::datatable(m$subnets_df, rownames = FALSE, filter = "top", selection = "single",
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  # Debounce free-text search so every keystroke does not force a full table
  # scan and reactive invalidation.
  output$network_interfaces_table <- DT::renderDT({
    req(session_data_allowed("nodes:view"))
    m <- network_model()
    if (is.null(m) || is.null(m$interfaces_df) || nrow(m$interfaces_df) == 0) return(DT::datatable(data.frame(Note = character(0))))
    df <- m$interfaces_df
    q <- network_search()
    if (!is.null(q) && nzchar(q)) {
      q <- tolower(q)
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
    df$Hostname <- cops_cluster_node_links(df$Hostname)
    DT::datatable(df, rownames = FALSE, filter = "top", selection = "single",
                  escape = FALSE,
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  output$network_routes_table <- DT::renderDT({
    req(session_data_allowed("nodes:view"))
    m <- network_model()
    if (is.null(m) || is.null(m$routes_df) || nrow(m$routes_df) == 0) return(DT::datatable(data.frame(Note = character(0))))
    DT::datatable(m$routes_df, rownames = FALSE, filter = "top", selection = "none",
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  output$network_bmc_table <- DT::renderDT({
    req(session_data_allowed("nodes:view"))
    m <- network_model()
    if (is.null(m) || is.null(m$bmc_df) || nrow(m$bmc_df) == 0) return(DT::datatable(data.frame(Note = character(0))))
    df <- m$bmc_df
    df$Hostname <- cops_cluster_node_links(df$Hostname)
    DT::datatable(df, rownames = FALSE, filter = "top", selection = "none",
                  escape = FALSE,
                  options = list(pageLength = 25, scrollX = TRUE, order = list(list(0, "asc"))))
  })

  output$network_findings <- renderUI({
    req(session_data_allowed("nodes:view"))
    cops_network_findings_ui(network_model())
  })

  observeEvent(input$network_subnet_click, {
    if (!session_data_allowed("nodes:view")) return()
    m <- network_model()
    if (is.null(m) || is.null(input$network_subnet_click) ||
        !nzchar(as.character(input$network_subnet_click))) return()
    s <- m$subnets[[as.character(input$network_subnet_click)]]
    if (is.null(s)) return()
    showModal(modalDialog(
      title = paste("Subnet:", s$cidr),
      size = "l",
      cops_network_subnet_detail_ui(s),
      easyClose = TRUE,
      footer = modalButton("Close")
    ))
  })

  output$network_download_csv <- downloadHandler(
    filename = function() sprintf("cops-network-%s.csv", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      if (!session_data_allowed_fresh("nodes:view")) stop("Not authorized")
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
      if (!session_data_allowed_fresh("nodes:view")) stop("Not authorized")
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
    filename = function() sprintf("cops-network-report-%s.html", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      # The pre-warmed artifact is fleet-wide. Cluster-scoped sessions may
      # export their filtered CSV/JSON model but must never receive this cache.
      if (!session_capability_allowed("nodes:view")) stop("Not authorized")
      cache_file <- cops_network_report_latest_path()
      model <- if (cops_network_report_html_valid(cache_file)) NULL else network_model()
      cops_network_report_download(model, file, COPS_VERSION, cache_file = cache_file)
    },
    contentType = "text/html"
  )

  # --- Main navigation > Documentation --------------------------------------
  docs_active_id <- reactiveVal("documentation-center")

  docs_active <- reactive({
    docs <- cops_docs_catalog()
    doc <- cops_docs_find(docs_active_id(), docs)
    if (is.null(doc) && length(docs)) doc <- docs[[1]]
    doc
  })

  cops_job_progress_bar <- function(pct, status) {
    color <- if (status == "done") "#10b981" else if (status == "failed") "#ef4444" else "#3b82f6"
    tags$div(style = "width: 120px; height: 8px; background: #e5e7eb; border-radius: 4px; overflow: hidden;",
      tags$div(style = sprintf("width: %.0f%%; height: 100%%; background-color: %s;", pct * 100, color))
    )
  }

  jobs_selected <- reactiveVal(NULL)
  jobs_selected_trigger <- reactiveVal(0)

  cops_jobs_table_ui <- function(jobs, selected = NULL) {
    if (length(jobs) == 0) {
      return(div(class = "cops-muted", "No background jobs recorded."))
    }
    fmt_started <- function(x) {
      if (inherits(x, "POSIXt")) return(format(x, "%Y-%m-%d %H:%M:%S"))
      x <- as.character(x %||% "")
      if (!nzchar(x)) "—" else sub("T", " ", sub("\\..*$", "", x))
    }
    rows <- lapply(jobs, function(j) {
      st <- tolower(cops_or_dash(j$status, "unknown"))
      pill_kind <- if (st == "done") "good" else
        if (st %in% c("failed", "cancelled", "timeout")) "bad" else
          if (st %in% c("running", "queued", "pending", "dispatched",
                        "verifying")) "info" else "warn"
      jid <- as.character(j$id %||% j$job_id %||% "")
      row_cls <- paste("cops-job-row",
                       if (!is.null(selected) && identical(jid, selected))
                         "cops-job-selected" else "")
      tags$tr(`data-job-id` = jid, class = row_cls, tabindex = "0",
        `data-cops-input` = "jobs_row", `data-cops-value` = jid,
        tags$td(fmt_started(j$started_at)),
        tags$td(fmt_started(if (nzchar(cops_or_dash(j$finished_at, "")))
          j$finished_at else j$updated_at)),
        tags$td(cops_or_dash(j$actor %||% j$requested_by, "")),
        tags$td(toupper(cops_or_dash(j$type, "job"))),
        tags$td(j$target),
        tags$td(j$command),
        tags$td(cops_pill(toupper(st), pill_kind)),
        tags$td(cops_job_progress_bar(as.numeric(j$progress %||% 0), j$status)),
        tags$td(cops_or_dash(j$message, ""))
      )
    })
    tags$div(class = "cops-job-children-wrap", tabindex = "0",
             role = "region", `aria-labelledby` = "cops_job_children_title",
      tags$table(class = paste("table table-striped table-condensed",
                               "cops-job-children-table"),
      tags$thead(tags$tr(
        tags$th("Started"),
        tags$th("Finished / Updated"),
        tags$th("User"),
        tags$th("Type"),
        tags$th("Target"),
        tags$th("Command"),
        tags$th("Status"),
        tags$th("Progress"),
        tags$th("Message")
      )),
      tags$tbody(rows)
      )
    )
  }

  cops_jobs_detail_ui <- function(job) {
    if (is.null(job)) return(NULL)
    st <- tolower(cops_or_dash(job$status %||% job$state, "unknown"))
    fmt <- function(x) {
      x <- as.character(x %||% "")
      if (!nzchar(x)) "—" else sub("T", " ", sub("\\..*$", "", x))
    }
    dur <- tryCatch({
      s <- as.POSIXct(fmt(job$started_at), tz = "UTC")
      e <- as.POSIXct(fmt(job$finished_at), tz = "UTC")
      if (is.na(e)) e <- Sys.time()
      if (is.na(s)) "—" else sprintf("%.0fs", as.numeric(difftime(e, s, units = "secs")))
    }, error = function(e) "—")
    # agent.install jobs carry their own stage vocabulary in `state` —
    # the timeline shows the install pipeline, not the generic job
    # lifecycle.
    is_install <- identical(as.character(job$type %||% ""), "agent.install")
    if (is_install && exists("COPS_AGENT_INSTALL_STAGES")) {
      cur <- toupper(cops_or_dash(job$state, ""))
      stages <- COPS_AGENT_INSTALL_STAGES
      if (st %in% c("failed", "timeout", "cancelled"))
        stages <- c(stages, "FAILED")
      reached <- which(stages == cur)
      if (!length(reached))
        reached <- which(stages == "WAITING_FOR_NODE")
      if (!length(reached)) reached <- 1L
      # A done install lights every stage, including COMPLETED itself.
      if (st == "done") reached <- length(stages) + 1L
    } else {
      stages <- c("queued", "dispatched", "running", "verifying",
                  if (st %in% c("done", "failed")) st else "done")
      reached <- which(stages == st)
      if (!length(reached)) reached <- length(stages)
    }
    timeline <- tags$div(class = "cops-job-timeline",
      lapply(seq_along(stages), function(i) {
        cls <- if (i < reached) "done" else if (i == reached)
          (if (st %in% c("failed", "cancelled", "timeout")) "failed" else "active")
          else "pending"
        tags$span(class = paste("cops-job-stage", cls), toupper(stages[i]))
      }))
    kids <- cops_jobs_children_db(job$id %||% job$job_id)
    parent <- job$parent_job_id
    log_txt <- cops_or_dash(job$log %||% job$message, "")
    if (exists("cops_job_sanitize", mode = "function"))
      log_txt <- cops_job_sanitize(log_txt)
    # Engine job controls: cancel (cancellable types, active state) and
    # retry (terminal state -> new linked attempt).  Both go through the
    # engine API surface with the session actor.
    jid <- as.character(job$id %||% job$job_id %||% "")
    job_state <- tolower(cops_or_dash(job$state, job$status))
    spec <- tryCatch(cops_job_type(cops_or_dash(job$job_type, "")),
                     error = function(e) NULL)
    active_engine <- nzchar(cops_or_dash(job$job_type, "")) &&
      !(job_state %in% COPS_JOB_TERMINAL_STATES)
    section <- function(title, ..., class = NULL, title_id = NULL)
      div(class = paste("cops-job-section", class),
          div(class = "cops-job-section-title", id = title_id, title), ...)
    cops_ds_card(title = paste("Job", job$id %||% job$job_id), compact = TRUE,
      section("Operation and target",
        cops_ds_dl(list(
          "Type" = toupper(cops_or_dash(job$type, "job")),
          "Target" = job$target,
          "Command" = job$command))),
      section("Identity",
        cops_ds_dl(list(
          "Job ID" = job$id %||% job$job_id,
          "Request ID" = job$request_id,
          "Parent Job" = job$parent_job_id,
          "Requested by" = job$actor %||% job$requested_by))),
      section("Timing",
        cops_ds_dl(list(
          "Created" = fmt(job$created_at),
          "Started" = fmt(job$started_at),
          "Finished" = fmt(job$finished_at),
          "Elapsed" = dur))),
      section("Outcome",
        cops_ds_dl(list(
          "Status" = tags$span(id = "cops-job-detail-state", toupper(st)),
          "Progress" = tags$span(id = "cops-job-detail-prog", {
            pv <- suppressWarnings(as.numeric(job$progress %||% 0))
            if (!is.finite(pv)) "—" else sprintf("%.0f%%", 100 * pv)
          }),
          "Result" = cops_or_dash(job$message, "—")))),
      section("Lifecycle", timeline),
      if (st %in% c("failed", "timeout", "cancelled"))
        div(class = "cops-banner cops-banner-bad",
          strong("Error. "),
          paste(c(if (nzchar(cops_or_dash(job$error_code, "")))
                    paste0("[", job$error_code, "]"),
                  if (nzchar(cops_or_dash(job$exit_code, "")))
                    paste0("exit ", job$exit_code),
                  cops_or_dash(job$message, "")), collapse = " ")),
      # Failed install: a retry mints a NEW bootstrap token on the same
      # job (consumed tokens are never reused) and renders the fresh
      # one-command for the operator.
      if (is_install && st %in% c("failed", "timeout", "cancelled") &&
          session_capability_cached("agent:enroll"))
        section("Recovery",
          cops_action_button("job_install_retry",
            "Retry — generate new install command",
            icon = shiny::icon("rotate-right"),
            class = "btn btn-sm btn-warning"),
          shiny::uiOutput("jobs_install_retry_out")),
      if ((active_engine && !is.null(spec) && isTRUE(spec$cancellable) &&
           session_capability_cached(spec$cap)) ||
          (!active_engine && nzchar(cops_or_dash(job$job_type, "")) &&
           job_state %in% COPS_JOB_TERMINAL_STATES &&
           !is.null(spec) && session_capability_cached(spec$cap)) ||
          (job_state %in% COPS_JOB_TERMINAL_STATES &&
           session_capability_cached("jobs:manage")))
        section("Actions",
          div(class = "cops-ds-form-row",
            if (active_engine && !is.null(spec) && isTRUE(spec$cancellable) &&
                session_capability_cached(spec$cap))
              cops_action_button("job_engine_cancel", "Cancel job",
                icon = shiny::icon("ban"), class = "btn btn-sm btn-danger"),
            if (!active_engine && nzchar(cops_or_dash(job$job_type, "")) &&
                job_state %in% COPS_JOB_TERMINAL_STATES &&
                !is.null(spec) && session_capability_cached(spec$cap))
              cops_action_button("job_engine_retry", "Retry — new attempt",
                icon = shiny::icon("rotate-right"),
                class = "btn btn-sm btn-warning"),
            # Record delete — terminal rows only, jobs:manage.  Journal
            # rows for legacy (non-engine) jobs are deletable too.
            if (job_state %in% COPS_JOB_TERMINAL_STATES &&
                session_capability_cached("jobs:manage"))
              cops_action_button("job_record_delete", "Delete record",
                icon = shiny::icon("trash"), class = "btn btn-sm btn-danger"))),
      if (length(kids))
        section(sprintf("Children (%d)", length(kids)),
          cops_jobs_table_ui(kids),
          class = "cops-job-children",
          title_id = "cops_job_children_title"),
      # Live event stream — recent history server-rendered, deltas pushed
      # over the authenticated WS channel (REST after= fallback client-
      # side).  Only rendered for the open detail panel — never per-row.
      if (nzchar(jid)) section("Events", cops_job_events_ui(jid)),
      if (nzchar(log_txt))
        section("Log",
          tags$pre(class = "cops-job-log", log_txt),
          tags$button(class = "btn btn-default btn-xs",
            onclick = sprintf("navigator.clipboard&&navigator.clipboard.writeText(%s)",
              jsonlite::toJSON(log_txt)), "Copy Log")))
  }

  #' Recent events + live-stream hook for the open job detail panel.
  #' Server renders the newest 50 rows; the browser subscribes for
  #' deltas with last_id — reconnects resume, never reload history.
  cops_job_events_ui <- function(jid) {
    con <- tryCatch(cops_job_db(), error = function(e) NULL)
    ev <- NULL; last_id <- 0L
    if (!is.null(con)) {
      ev <- tryCatch(DBI::dbGetQuery(con,
        paste0("SELECT id, event_type, stage, message, created_at ",
               "FROM job_events WHERE job_id = ? ORDER BY id DESC ",
               "LIMIT 50"), list(jid)), error = function(e) NULL)
      tryCatch(DBI::dbDisconnect(con), error = function(e) NULL)
    }
    if (!is.null(ev) && nrow(ev)) {
      ev <- ev[order(ev$id), , drop = FALSE]
      last_id <- as.integer(ev$id[nrow(ev)])
    }
    esc <- function(x) gsub("<", "&lt;", gsub("&", "&amp;",
                         as.character(x %||% ""), fixed = TRUE),
                            fixed = TRUE)
    rows <- if (!is.null(ev) && nrow(ev))
      paste(vapply(seq_len(nrow(ev)), function(i) sprintf(
        paste0('<div class="cops-job-event cops-job-event-%s" ',
               'data-eid="%s">',
               '<span class="cops-job-event-ts">%s</span>',
               '<span class="cops-job-event-stage">%s</span>',
               '<span class="cops-job-event-msg">%s</span></div>'),
        esc(tolower(cops_or_dash(ev$event_type[i], "progress"))),
        esc(ev$id[i]),
        esc(sub("T", " ", sub("\\..*$", "",
                              cops_or_dash(ev$created_at[i], "")))),
        esc(ev$stage[i]), esc(ev$message[i])), character(1)),
      collapse = "")
    tagList(
      tags$div(id = sprintf("cops-job-events-%s", jid),
               class = "cops-job-events",
               HTML(rows)),
      tags$script(HTML(sprintf(
        paste0("(function(){var jid=%s,last=%d;",
               "var box=document.getElementById('cops-job-events-'+jid);",
               "if(window._copsJobStream&&window._copsJobStream.jobId!==jid){",
               "window._copsJobStream.close();window._copsJobStream=null;}",
               "function add(ev){if(!box)return;var d=document.createElement(",
               "'div');d.className='cops-job-event cops-job-event-'+",
               "String(ev.event||'progress').toLowerCase();",
               "d.setAttribute('data-eid',ev.id||'');",
               "var st=ev.stage||((ev.data&&ev.data.stage)||'');",
               "var m=ev.message||((ev.data&&ev.data.message)||'');",
               "d.innerHTML='<span class=\"cops-job-event-ts\">'+(ev.created_at||'').replace('T',' ').replace(/\\..*$/,'')+'</span>",
               "<span class=\"cops-job-event-stage\">'+st+'</span>",
               "<span class=\"cops-job-event-msg\"></span>';",
               "d.querySelector('.cops-job-event-msg').textContent=m;",
               "box.appendChild(d);box.scrollTop=box.scrollHeight;}",
               "if(window.CopsJobStream&&(!window._copsJobStream||",
               "window._copsJobStream.jobId!==jid)){",
               "window._copsJobStream=CopsJobStream.subscribe(jid,{lastId:last,",
               "onEvent:add,onState:function(st){var el=document.getElementById(",
               "'cops-job-detail-state');if(el)el.textContent=",
               "(st.stage||st.state||'').toUpperCase();var p=document.",
               "getElementById('cops-job-detail-prog');if(p&&",
               "typeof st.progress==='number')p.textContent=Math.round(",
               "st.progress*100)+'%%';},",
               "onTerminal:function(){if(window.Shiny)Shiny.setInputValue(",
               "'jobs_detail_terminal',{job_id:jid,t:Date.now()},",
               "{priority:'event'});}});}})();"),
        jsonlite::toJSON(jid, auto_unbox = TRUE), as.integer(last_id)))))
  }

  observeEvent(input$jobs_row, {
    jobs_selected(input$jobs_row)
    jobs_retry_state(NULL)
  }, ignoreInit = TRUE)

  # Engine cancel/retry from the detail panel — server-side engine calls
  # carry the session actor; the route equivalents enforce the same
  # per-type capability.
  observeEvent(input$job_engine_cancel, {
    req(jobs_selected())
    if (cops_tm_blocked()) return()
    cap <- cops_job_action_cap(jobs_selected())
    if (is.null(cap) ||
        !cops_guard_capability(authenticated, session_user, cap,
                               session, session_token)) return()
    pending_action(list(type = "job_cancel", job_id = jobs_selected(),
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_job_cancel <- function(job_id) {
    cap <- cops_job_action_cap(job_id)
    if (is.null(cap) ||
        !cops_guard_capability(authenticated, session_user, cap,
                               session, session_token)) return()
    res <- tryCatch(cops_job_cancel(job_id,
      actor = cops_or_dash(session_user(), "")), error = function(e)
      list(ok = FALSE, message = conditionMessage(e)))
    showNotification(
      if (isTRUE(res$ok)) sprintf("Job %s — %s", res$job_id, res$state)
        else paste("Cancel refused:", cops_or_dash(res$message, "error")),
      type = if (isTRUE(res$ok)) "message" else "error", duration = 5)
    jobs_selected_trigger(jobs_selected_trigger() + 1L)
  }

  observeEvent(input$job_engine_retry, {
    req(jobs_selected())
    if (cops_tm_blocked()) return()
    cap <- cops_job_action_cap(jobs_selected())
    if (is.null(cap) ||
        !cops_guard_capability(authenticated, session_user, cap,
                               session, session_token)) return()
    pending_action(list(type = "job_retry", job_id = jobs_selected(),
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_job_retry <- function(job_id) {
    cap <- cops_job_action_cap(job_id)
    if (is.null(cap) ||
        !cops_guard_capability(authenticated, session_user, cap,
                               session, session_token)) return()
    res <- tryCatch(cops_job_retry(job_id,
      actor = cops_or_dash(session_user(), "")), error = function(e)
      list(ok = FALSE, message = conditionMessage(e)))
    if (isTRUE(res$ok)) {
      showNotification(sprintf("Retry queued — new job %s", res$job_id),
                       type = "message", duration = 5)
      jobs_selected(res$job_id)
    } else {
      showNotification(paste("Retry refused:",
                             cops_or_dash(res$message, "error")),
                       type = "error", duration = 6)
    }
    jobs_selected_trigger(jobs_selected_trigger() + 1L)
  }

  # Clear all terminal records — bulk purge through the bounded-batch
  # engine helper; confirm overlay per the shared-confirmation rule.
  jobs_clear_pending <- reactiveVal(NULL)
  observeEvent(input$jobs_clear_terminal, {
    if (!cops_guard_capability(authenticated, session_user, "jobs:manage",
                               session, session_token)) return()
    nonce <- cops_confirm_new_nonce()
    jobs_clear_pending(nonce)
    cops_browser_confirm(session,
      title = "Clear all finished job records?",
      message = "Every terminal job record (done, failed, cancelled, timeout, interrupted) and its events are permanently deleted. Queued and running jobs are never touched.",
      confirm_label = "Clear finished records",
      severity = "danger",
      confirm_id = "jobs_clear_confirm",
      cancel_id = "jobs_clear_cancel",
      request_id = nonce,
      body = tags$p(tags$strong(
        "This cannot be undone. Active jobs continue unaffected.")))
  }, ignoreInit = TRUE)

  observeEvent(input$jobs_clear_cancel, {
    jobs_clear_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$jobs_clear_confirm, {
    staged_nonce <- jobs_clear_pending()
    if (is.null(staged_nonce) ||
        !cops_confirm_ok(input$jobs_clear_confirm, staged_nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    jobs_clear_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "jobs:manage",
                               session, session_token)) return()
    res <- tryCatch(cops_jobs_clear_terminal(
      actor = cops_or_dash(session_user(), "")),
      error = function(e) list(ok = FALSE, message = conditionMessage(e)))
    if (isTRUE(res$ok)) {
      showNotification(sprintf("Cleared %d terminal job record rows.",
                               res$purged), type = "message", duration = 5)
      session$sendCustomMessage("cops:paged-refresh",
                                list(id = "jobs_api_table"))
      if (!is.null(jobs_selected())) {
        sel <- tryCatch(cops_job_get(jobs_selected()),
                        error = function(e) NULL)
        if (is.null(sel)) jobs_selected(NULL)
      }
      jobs_selected_trigger(jobs_selected_trigger() + 1L)
    } else {
      showNotification(paste("Clear failed:",
                             cops_or_dash(res$message, "error")),
                       type = "error", duration = 6)
    }
  }, ignoreInit = TRUE)

  # Single-record delete — terminal rows only, confirm overlay.
  job_delete_pending <- reactiveVal(NULL)
  observeEvent(input$job_record_delete, {
    req(jobs_selected())
    if (!cops_guard_capability(authenticated, session_user, "jobs:manage",
                               session, session_token)) return()
    nonce <- cops_confirm_new_nonce()
    job_delete_pending(nonce)
    cops_browser_confirm(session,
      title = "Delete this job record?",
      message = sprintf("Job %s and its events are permanently deleted. Child job rows keep their own history.",
                        jobs_selected()),
      confirm_label = "Delete record",
      severity = "danger",
      confirm_id = "job_record_delete_confirm",
      cancel_id = "job_record_delete_cancel",
      request_id = nonce)
  }, ignoreInit = TRUE)

  observeEvent(input$job_record_delete_cancel, {
    job_delete_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$job_record_delete_confirm, {
    staged_nonce <- job_delete_pending()
    if (is.null(staged_nonce) ||
        !cops_confirm_ok(input$job_record_delete_confirm, staged_nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    job_delete_pending(NULL)
    cops_confirm_dismiss(session)
    if (!cops_guard_capability(authenticated, session_user, "jobs:manage",
                               session, session_token)) return()
    res <- tryCatch(cops_job_delete(jobs_selected(),
      actor = cops_or_dash(session_user(), "")),
      error = function(e) list(ok = FALSE, message = conditionMessage(e)))
    if (isTRUE(res$ok)) {
      showNotification(sprintf("Job record %s deleted.", res$job_id),
                       type = "message", duration = 4)
      jobs_selected(NULL)
      session$sendCustomMessage("cops:paged-refresh",
                                list(id = "jobs_api_table"))
      jobs_selected_trigger(jobs_selected_trigger() + 1L)
    } else {
      showNotification(paste("Delete refused:",
                             cops_or_dash(res$message, "error")),
                       type = "error", duration = 6)
    }
  }, ignoreInit = TRUE)

  # Terminal event from the live stream — one detail re-read seals the
  # panel (timeline, banner, buttons) without a table reload.
  observeEvent(input$jobs_detail_terminal, {
    p <- input$jobs_detail_terminal
    if (is.null(p) || !identical(as.character(p$job_id),
                                 jobs_selected())) return()
    jobs_selected_trigger(jobs_selected_trigger() + 1L)
  }, ignoreInit = TRUE)

  # Install retry: same job, fresh bootstrap token, new command.
  jobs_retry_state <- reactiveVal(NULL)
  observeEvent(input$job_install_retry, {
    req(jobs_selected())
    if (cops_tm_blocked()) return()
    # Re-issues a bootstrap token + fresh install command — enrollment
    # authority, re-checked in the executor after confirm.
    if (!cops_guard_capability(authenticated, session_user, "agent:enroll",
                               session, session_token)) return()
    pending_action(list(type = "install_retry", job_id = jobs_selected(),
                        nonce = cops_confirm_new_nonce(),
                        requested_by = cops_or_dash(session_user(), ""),
                        requested_at = as.numeric(Sys.time())))
  }, ignoreInit = TRUE)

  do_install_retry <- function(job_id) {
    if (!cops_guard_capability(authenticated, session_user, "agent:enroll",
                               session, session_token)) return()
    res <- tryCatch(
      cops_agent_install_retry(job_id,
                               actor = cops_or_dash(session_user(), "")),
      error = function(e) list(ok = FALSE, error = list(
        message = conditionMessage(e))))
    jobs_retry_state(res)
  }
  output$jobs_install_retry_out <- renderUI({
    res <- jobs_retry_state()
    if (is.null(res)) return(NULL)
    if (!isTRUE(res$ok)) {
      return(cops_ds_alert(res$error$message %||% "retry failed", "bad"))
    }
    d <- res$data
    tagList(
      div(class = "cops-ds-code-block", style = "margin-top:8px",
        shiny::tags$pre(class = "cops-agent-bootstrap", d$command)),
      shiny::tags$button(
        class = "btn btn-default btn-xs",
        onclick = sprintf(
          "navigator.clipboard&&navigator.clipboard.writeText(%s)",
          jsonlite::toJSON(d$command, auto_unbox = TRUE)),
        shiny::icon("copy"), " Copy command"),
      shiny::p(class = "cops-muted",
        sprintf("Attempt %d — same job re-armed.  ", d$attempt),
        "Run the install command on the node; its bootstrap session ",
        "binds back to this job by hostname."))
  })

  # Jobs tab shell — rendered ONCE per capability change.  It must NOT
  # depend on cops_session_jobs(): a session-journal write used to flush
  # this whole renderUI, which replaced #jobs_api_table, destroyed the
  # paged-table controller, and refetched page 1 — the visible "flicker".
  # Live regions (KPIs, detail panel) are separate outputs that re-render
  # without touching the table DOM.
  output$jobs_view <- renderUI({
    req(authenticated(), input$main_nav == "Jobs")
    if (!session_capability_cached("jobs:view")) {
      return(cops_ds_alert("Not permitted: jobs:view", "warn"))
    }
    # Filter values cover both engine job_type names and legacy journal
    # `type` strings — the API filter COALESCEs the two columns.
    types <- tryCatch({
      tv <- sort(unique(c(
        names(cops_job_type_registry()),
        cops_job_types(),
        "agent.install", "agent.update")))
      stats::setNames(tv, toupper(tv))
    }, error = function(e) character(0))
    tcfg <- list(
      kind = "jobs",
      endpoint = "api/v1/jobs",
      limit = 50L,
      pageSizes = c(25L, 50L, 100L),
      sort = "started", direction = "desc",
      tableClass = "table-striped cops-jobs-table",
      detailInput = "jobs_row",
      pollMs = 4000L,
      activeStates = as.list(tolower(COPS_JOB_ACTIVE_STATES)),
      emptyText = "No jobs match this filter.",
      emptyHint = "Try clearing the search or widening the state filter.",
      emptyIcon = "clock-rotate-left",
      caption = "Job history",
      columns = list(
        # `secondary` columns collapse first on compact viewports —
        # Started/Target/Status/Progress/Message stay visible.
        list(key = "started", label = "Started", sort = "started",
             width = "140px"),
        list(key = "finished", label = "Finished / Updated",
             sort = "updated", width = "140px", secondary = TRUE),
        list(key = "user", label = "User", sort = "user", width = "90px",
             secondary = TRUE),
        list(key = "type", label = "Type", sort = "type", width = "110px",
             secondary = TRUE),
        list(key = "target", label = "Target", sort = "target",
             width = "120px"),
        list(key = "command", label = "Command", sort = "command",
             width = "150px", secondary = TRUE),
        list(key = "status", label = "Status", sort = "status",
             width = "110px"),
        list(key = "progress", label = "Progress", sort = "progress",
             width = "140px"),
        list(key = "message", label = "Message", sort = "message")),
      bindFilters = list(
        list(param = "q", sel = "#jobs_search", debounce = 280L),
        list(param = "type", sel = "#jobs_type"),
        list(param = "status", sel = "#jobs_status"),
        list(param = "view", sel = "#jobs_view_sel")))
    tagList(
      cops_page_header("Jobs",
        eyebrow = "Operations",
        icon_name = "list-check",
        description = paste0("Inspect queued, running, and finished ",
          "background jobs, their progress, children, and event streams. ",
          "Records persist across sessions and restarts.")),
      uiOutput("jobs_kpis"),
      cops_toolbar(class = "cops-jobs-toolbar", label = "Job filters",
        div(class = "cops-ds-toolbar-group cops-jobs-views",
          `data-cops-view-group` = "1", role = "group",
          `aria-label` = "Job view",
          tags$input(id = "jobs_view_sel", type = "hidden", value = ""),
          tags$button(type = "button", class = "cops-view-btn active",
            `data-cops-view-for` = "jobs_view_sel", `data-cops-view` = "",
            `aria-pressed` = "true", "All"),
          tags$button(type = "button", class = "cops-view-btn",
            `data-cops-view-for` = "jobs_view_sel", `data-cops-view` = "active",
            `aria-pressed` = "false", "Active"),
          tags$button(type = "button", class = "cops-view-btn",
            `data-cops-view-for` = "jobs_view_sel", `data-cops-view` = "failed",
            `aria-pressed` = "false", "Failed"),
          tags$button(type = "button", class = "cops-view-btn",
            `data-cops-view-for` = "jobs_view_sel", `data-cops-view` = "history",
            `aria-pressed` = "false", "History")),
        cops_toolbar_group(class = "cops-jobs-search", grow = TRUE,
          tags$label(class = "sr-only", `for` = "jobs_search", "Search jobs"),
          textInput("jobs_search", NULL, placeholder = "Search jobs\u2026",
                    width = "100%")),
        cops_toolbar_group(
          tags$label(class = "sr-only", `for` = "jobs_type", "Filter by job type"),
          selectInput("jobs_type", NULL, choices = c("All types" = "", types),
                      width = "160px"),
          tags$label(class = "sr-only", `for` = "jobs_status", "Filter by job state"),
          selectInput("jobs_status", NULL,
            choices = c("All states" = "", "queued", "dispatched", "running",
                        "verifying", "done", "partial", "failed",
                        "cancelled", "timeout", "interrupted"),
            width = "150px")),
        if (isTRUE(session_capability_cached("jobs:manage")))
          cops_action_button("jobs_clear_terminal", "Clear finished",
                       class = "cops-ds-btn cops-ds-btn-outline",
                       icon = icon("trash"))),
      div(id = "jobs_api_table"),
      tags$script(HTML(sprintf(
        paste0("(function(){var el=document.getElementById(",
               "'jobs_api_table');",
               "if(el&&window.CopsPagedTable)CopsPagedTable.create(el,%s);",
               "})();"),
        jsonlite::toJSON(tcfg, auto_unbox = TRUE)))),
      uiOutput("jobs_detail_panel"))
  })

  # KPI strip — the only live region that reacts to journal writes; a
  # sibling of the table div so re-rendering never disturbs the paged
  # controller (the old single-renderUI layout caused the visible
  # "ledger flicker" on every job event).
  output$jobs_kpis <- renderUI({
    cops_session_jobs()
    jobs_selected_trigger()  # terminal/cancel/retry also moves counts
    kpis <- tryCatch(cops_job_status_counts(), error = function(e) NULL)
    if (is.null(kpis)) {
      kpis <- list(Active = 0L, Failed = 0L, `Completed Today` = 0L,
                   Queued = 0L)
    }
    div(class = "cops-kpi-row",
      lapply(names(kpis)[names(kpis) != "total"], function(nm)
        div(class = "cops-kpi",
          div(class = "cops-kpi-value", kpis[[nm]]),
          div(class = "cops-kpi-label", nm))))
  })

  # Detail panel — re-reads on selection, stream-terminal, cancel, retry,
  # and record delete.  In-flight progress is live-patched client-side by
  # cops-job-stream.js, so this panel deliberately does NOT subscribe to
  # cops_session_jobs() (that would redraw the whole card per event).
  output$jobs_detail_panel <- renderUI({
    jobs_selected_trigger()
    sel <- jobs_selected()
    sel_job <- if (!is.null(sel) && nzchar(sel))
      tryCatch(cops_job_get(sel), error = function(e) NULL) else NULL
    sel_missing <- !is.null(sel) && nzchar(sel) && is.null(sel_job)
    if (sel_missing)
      return(div(class = "cops-banner cops-banner-warn",
        "Job is no longer available in the journal."))
    if (!is.null(sel_job) &&
        !isTRUE(session_capability_cached("jobs:details")))
      return(div(class = "cops-note",
        "Job details require the ", code("jobs:details"), " capability."))
    cops_jobs_detail_ui(sel_job)
  })

  output$docs_view <- renderUI({
    req(input$main_nav == "Documentation")
    cops_docs_ui()
  })

  observeEvent(input$docs_select_id, {
    doc <- cops_docs_find(input$docs_select_id)
    if (is.null(doc)) return()
    docs_active_id(doc$id)
    session$sendCustomMessage("cops:docs-selected", list(id = doc$id))
  }, ignoreInit = TRUE)

  observeEvent(input$docs_link, {
    payload <- input$docs_link
    current <- docs_active()
    if (is.null(current) || is.null(payload$href)) return()
    target <- cops_docs_resolve_link(current$path, as.character(payload$href)[1])
    if (is.null(target)) return()
    docs_active_id(target$id)
    session$sendCustomMessage("cops:docs-selected", list(id = target$id))
  }, ignoreInit = TRUE)

  output$docs_result_count <- renderUI({
    docs <- cops_docs_search(cops_docs_catalog(), input$docs_search)
    span(class = "cops-doc-result-count", length(docs))
  })

  output$docs_navigation <- renderUI({
    docs <- cops_docs_search(cops_docs_catalog(), input$docs_search)
    active <- docs_active()
    cops_docs_navigation_ui(docs, if (is.null(active)) "" else active$id)
  })

  output$docs_active_label <- renderUI({
    doc <- docs_active()
    if (is.null(doc)) return(NULL)
    tagList(icon(doc$icon), span(doc$title))
  })

  output$docs_reader <- renderUI({
    doc <- docs_active()
    if (is.null(doc)) return(cops_ds_empty("No documentation is available."))
    cops_doc_reader(doc$path, doc)
  })

  output$docs_download <- downloadHandler(
    filename = function() {
      doc <- docs_active()
      if (is.null(doc)) "COPS-documentation.md" else basename(doc$path)
    },
    content = function(file) {
      if (!isTRUE(authenticated())) stop("Not authorized")
      doc <- docs_active()
      if (is.null(doc) || !cops_fs_exists(doc$path)) stop("Documentation file is unavailable")
      if (!file.copy(doc$path, file, overwrite = TRUE)) stop("Unable to prepare Markdown download")
    },
    contentType = "text/markdown; charset=utf-8"
  )

  # --- Data Center Report export -------------------------------------------
  output$export_report_btn <- downloadHandler(
    filename = function() sprintf("cops-data-center-report-%s.html", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      if (!session_capability_allowed("inventory:view")) stop("Not authorized")
      cache_file <- cops_report_latest_path()
      data <- if (cops_report_html_valid(cache_file)) NULL else view_data()
      cops_report_download(data, file, COPS_VERSION, cache_file = cache_file)
    },
    contentType = "text/html"
  )

  output$export_report_pdf_btn <- downloadHandler(
    filename = function() sprintf("cops-data-center-report-%s.pdf", format(Sys.time(), "%Y%m%d_%H%M%S")),
    content = function(file) {
      if (!session_capability_allowed("inventory:view")) stop("Not authorized")
      cops_report_pdf_download(file)
    },
    contentType = "application/pdf"
  )

}
