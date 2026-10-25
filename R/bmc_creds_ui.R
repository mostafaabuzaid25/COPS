# R/bmc_creds_ui.R — BMC credential-profile administration UI.
#
# ONE reusable component backing both surfaces that manage the root-only
# BMC credential store:
#   - Config > Infrastructure > BMC Credentials
#   - Setup Wizard > BMC credential profiles (first install)
#
# All writes flow through R/services/bmc_creds_service.R (permission check,
# atomic 0600 write, audit).  Passwords are write-only: the list view shows
# CONFIGURED and the edit field left blank preserves the existing secret.

#' Credential-profiles panel — also mounted standalone by the
#' Administration Center's Hardware access > BMC profiles section.
cops_bmc_creds_profiles_ui <- function() {
  cops_config_panel(
    "Credential profiles",
    subtitle = "Write-only passwords: a saved secret is never shown again. Leave the password field blank to keep the existing secret.",
    icon_name = "key",
    div(class = "cops-config-datatable", uiOutput("bmc_cred_table")),
    div(class = "cops-config-panel-footer",
      actionButton("bmc_cred_add", "Add Profile",
                   icon = icon("plus"), class = "btn btn-sm btn-primary")),
    uiOutput("bmc_cred_form"))
}

#' Asset-bindings panel — also mounted standalone by the Administration
#' Center's Hardware access > Bindings section.
cops_bmc_creds_bindings_ui <- function() {
  cops_config_panel(
    "Asset bindings",
    subtitle = "Map an asset/hostname (or alias) to a credential profile. Out-of-band LANplus Power/SEL/SOL actions resolve the profile through this map.",
    icon_name = "link",
    div(class = "cops-config-datatable", uiOutput("bmc_cred_bindings")),
    div(class = "cops-config-control-grid",
      textInput("bmc_cred_bind_asset", "Asset / host", width = "220px"),
      selectInput("bmc_cred_bind_profile", "Credential profile",
                  choices = c("(none)" = ""), width = "220px"),
      div(class = "cops-config-panel-footer", style = "align-self:end;",
        actionButton("bmc_cred_bind_save", "Bind",
                     icon = icon("link"), class = "btn btn-sm btn-default"))),
    uiOutput("bmc_cred_status"))
}

#' Static UI shell — a standalone panel for the wizard, or a workspace for
#' the config tab (wrap = TRUE).
cops_bmc_creds_ui <- function(wrap = TRUE) {
  body <- tagList(
    cops_bmc_creds_profiles_ui(),
    cops_bmc_creds_bindings_ui())
  if (!wrap) return(body)
  cops_config_workspace(
    "BMC Credentials",
    "Manage OOB credential profiles for the LANplus control plane (Power/SEL/SOL). Secrets live in the root-only store and never reach the browser.",
    icon_name = "key",
    eyebrow = "Out-of-band control plane",
    badges = tagList(
      cops_config_badge("Write-only secrets", "lock", "good"),
      cops_config_badge("Atomic 0600 store", "shield-halved", "info"),
      cops_config_badge("Audited writes", "clipboard-list", "neutral")),
    body)
}

#' Server for the BMC credential UI.  `actor` is the authenticated username
#' reactive (defaults to session_user()); `can_manage` gates write controls.
cops_bmc_creds_server <- function(input, output, session,
                                  session_user = reactive(""),
                                  session_token = reactive(""),
                                  authorized = NULL,
                                  setup_token = reactive(NULL)) {
  stok <- function() {
    t <- tryCatch(setup_token(), error = function(e) NULL)
    if (is.character(t) && nzchar(t)) t else NULL
  }
  creds_tick <- reactiveVal(0L)
  status <- reactiveVal(NULL)
  editing <- reactiveVal(NULL)
  # Server-side stage for the remove confirmation — a forged confirm input
  # with nothing staged is a no-op.
  creds_rm_pending <- reactiveVal(NULL)

  can_manage <- function() {
    if (is.function(authorized)) return(isTRUE(authorized()))
    actor <- cops_or_dash(session_user(), "")
    isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$bmc.creds.manage),
                    error = function(e) FALSE))
  }

  creds <- reactive({
    creds_tick()
    actor <- cops_or_dash(session_user(), "")
    cops_bmc_creds_list(actor, setup_token = stok())
  })

  # Row-button observers register ONCE per input id — without this guard
  # every creds() refresh stacked another once=FALSE observer on the same
  # id, so one click fired the action N times (N = refresh count).
  .obs_seen <- new.env(parent = emptyenv())
  reg_button_observer <- function(input_id, expr) {
    if (isTRUE(.obs_seen[[input_id]])) return(invisible(FALSE))
    .obs_seen[[input_id]] <- TRUE
    observeEvent(input[[input_id]], expr, ignoreInit = TRUE, once = FALSE)
    invisible(TRUE)
  }

  output$bmc_cred_table <- renderUI({
    res <- creds()
    if (!isTRUE(res$ok)) {
      return(div(class = "cops-muted",
                 cops_or_dash(res$error$message, "credential store unavailable")))
    }
    profs <- res$data$profiles
    header <- tags$tr(tags$th("Profile ID"), tags$th("BMC Username"),
                    tags$th("BMC Password"), tags$th("VNC"),
                    tags$th("Vendor Hint"), tags$th("Enabled"), tags$th(""))
    rows <- lapply(profs, function(p) {
      vnc <- p$vnc %||% list()
      vnc_cell <- if (!isTRUE(vnc$enabled)) {
        if (isTRUE(vnc$password_configured) || !is.null(vnc$port))
          cops_pill("DISABLED", "muted") else cops_pill("—", "muted")
      } else if (!isTRUE(vnc$password_configured)) {
        cops_pill(sprintf("NO PASSWORD :%s", cops_or_dash(vnc$port, "?")), "bad")
      } else {
        cops_pill(sprintf("CONFIGURED :%s", cops_or_dash(vnc$port, "?")), "good")
      }
      tags$tr(
        tags$td(span(class = "cops-ds-value-mono", p$id)),
        tags$td(p$username),
        tags$td(if (isTRUE(p$configured))
          cops_pill("CONFIGURED", "good") else cops_pill("EMPTY", "bad")),
        tags$td(vnc_cell),
        tags$td(cops_humanize_id(cops_or_dash(p$vendor_hint, "—"))),
        tags$td(if (isTRUE(p$enabled)) "yes" else "no"),
        tags$td(
          actionButton(paste0("bmc_cred_edit__", p$id), "Edit",
                       class = "btn btn-xs btn-default"),
          actionButton(paste0("bmc_cred_rm__", p$id), "Remove",
                       class = "btn btn-xs btn-danger")))
    })
    tagList(
      div(class = "cops-muted", style = "margin-bottom:6px;",
          sprintf("Store: %s (owner %s, mode %s)",
                  res$data$path, res$data$owner, res$data$mode)),
      tags$table(class = "table table-condensed",
                 tags$thead(header), tags$tbody(rows)))
  })

  # Edit buttons are generated per row — observe each dynamically.
  observeEvent(creds(), {
    res <- creds()
    if (!isTRUE(res$ok)) return()
    for (p in res$data$profiles) {
      local({
        pid <- p$id
        reg_button_observer(paste0("bmc_cred_edit__", pid), {
          editing(pid)
        })
        reg_button_observer(paste0("bmc_cred_rm__", pid), {
          if (!can_manage()) {
            status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
            return()
          }
          res <- creds()
          bound <- 0L
          if (isTRUE(res$ok)) {
            nc <- res$data$node_credentials %||% list()
            bound <- sum(vapply(nc, function(x)
              identical(as.character(x), pid), logical(1)))
          }
          nonce <- cops_confirm_new_nonce()
          creds_rm_pending(list(pid = pid, nonce = nonce))
          cops_browser_confirm(session,
            title = sprintf("Delete credential profile '%s'?", pid),
            message = sprintf("Delete the BMC credential profile '%s'?", pid),
            confirm_label = "Delete Profile",
            severity = "danger",
            confirm_id = "bmc_cred_rm_confirm",
            cancel_id = "bmc_cred_rm_cancel",
            request_id = nonce,
            details = list(
              Profile = pid,
              `Bound assets` = if (bound > 0L)
                sprintf("%d — bound assets lose LANplus/VNC credential resolution", bound)
                else "none",
              Store = "stored BMC and VNC passwords are removed with the profile"))
        })
      })
    }
  }, ignoreNULL = TRUE)

  # Confirm executes the staged removal — the overlay is UX only; the
  # stage, nonce, and permission are re-checked here so a forged or stale
  # confirm input is a no-op.
  observeEvent(input$bmc_cred_rm_confirm, {
    staged <- creds_rm_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$bmc_cred_rm_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    creds_rm_pending(NULL)
    cops_confirm_dismiss(session)
    pid <- staged$pid
    if (!can_manage()) return()
    res <- cops_bmc_creds_remove(cops_or_dash(session_user(), ""), pid,
                                 setup_token = stok())
    status(list(ok = isTRUE(res$ok),
                message = if (isTRUE(res$ok))
                  sprintf("Profile '%s' removed (unbound: %s)",
                          pid, paste(res$data$unbound, collapse = ", "))
                  else cops_or_dash(res$error$message, "remove failed")))
    creds_tick(creds_tick() + 1L)
  }, ignoreInit = TRUE)

  observeEvent(input$bmc_cred_rm_cancel, {
    creds_rm_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  observeEvent(input$bmc_cred_add, {
    editing("")
  })

  output$bmc_cred_form <- renderUI({
    pid <- editing()
    if (is.null(pid)) return(NULL)
    res <- creds()
    cur <- NULL
    if (isTRUE(res$ok) && nzchar(pid)) {
      for (p in res$data$profiles) if (identical(p$id, pid)) cur <- p
    }
    div(class = "cops-config-panel", style = "margin-top:10px;",
      div(class = "cops-config-panel-body",
        tags$h4(if (nzchar(pid)) sprintf("Edit profile '%s'", pid)
                else "New credential profile"),
        div(class = "cops-config-control-grid",
          textInput("bmc_cred_id", "Profile ID", value = pid, width = "220px"),
          textInput("bmc_cred_user", "BMC Username",
                    value = cops_or_dash(cur$username, ""), width = "220px"),
          passwordInput("bmc_cred_pass", "BMC Password",
                        value = "", placeholder =
                          if (nzchar(pid)) "unchanged" else "required",
                        width = "220px"),
          checkboxInput("bmc_cred_vnc_enabled", "VNC Console enabled",
                        value = if (is.null(cur)) FALSE
                                else isTRUE(cur$vnc$enabled)),
          textInput("bmc_cred_vnc_port", "VNC Port",
                    value = cops_or_dash(cur$vnc$port,
                                         cops_bmc_vnc_default_port()),
                    width = "220px"),
          passwordInput("bmc_cred_vnc_pass", "VNC Password",
                        value = "", placeholder =
                          if (nzchar(pid) && isTRUE(cur$vnc$password_configured))
                            "unchanged" else "optional",
                        width = "220px"),
          textInput("bmc_cred_vendor", "Vendor Hint",
                    value = cops_or_dash(cur$vendor_hint, ""),
                    placeholder = "dell / hpe / lenovo / supermicro / generic",
                    width = "220px"),
          checkboxInput("bmc_cred_enabled", "Enabled",
                        value = if (is.null(cur)) TRUE else isTRUE(cur$enabled))),
        div(class = "cops-config-panel-footer",
          actionButton("bmc_cred_profile_save", "Save Profile",
                       icon = icon("check"), class = "btn btn-sm btn-primary"),
          actionButton("bmc_cred_cancel", "Cancel",
                       class = "btn btn-sm btn-default"))))
  })

  observeEvent(input$bmc_cred_cancel, editing(NULL))

  observeEvent(input$bmc_cred_profile_save, {
    if (!can_manage()) {
      status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
      return()
    }
    pid <- cops_or_dash(input$bmc_cred_id, "")
    res <- cops_bmc_creds_upsert(
      cops_or_dash(session_user(), ""), id = pid,
      username = cops_or_dash(input$bmc_cred_user, ""),
      password = cops_or_dash(input$bmc_cred_pass, ""),
      vendor_hint = cops_or_dash(input$bmc_cred_vendor, ""),
      enabled = isTRUE(input$bmc_cred_enabled),
      vnc_enabled = isTRUE(input$bmc_cred_vnc_enabled),
      vnc_port = cops_or_dash(input$bmc_cred_vnc_port, ""),
      vnc_password = cops_or_dash(input$bmc_cred_vnc_pass, ""),
      setup_token = stok())
    status(list(ok = isTRUE(res$ok),
                message = if (isTRUE(res$ok))
                  sprintf("Profile '%s' %s", pid,
                          if (isTRUE(res$data$created)) "created" else "updated")
                  else cops_or_dash(res$error$message, "save failed")))
    if (isTRUE(res$ok)) editing(NULL)
    creds_tick(creds_tick() + 1L)
  })

  output$bmc_cred_bindings <- renderUI({
    res <- creds()
    if (!isTRUE(res$ok)) return(NULL)
    binds <- res$data$node_credentials
    choices <- c("(none)" = "",
                 stats::setNames(vapply(res$data$profiles, `[[`, "", "id"),
                                 vapply(res$data$profiles, `[[`, "", "id")))
    updateSelectInput(session, "bmc_cred_bind_profile", choices = choices)
    if (!length(binds)) {
      return(div(class = "cops-muted", "No asset bindings — profiles are unbound."))
    }
    header <- tags$tr(tags$th("Asset / host"), tags$th("Profile"),
                    tags$th(""))
    rows <- lapply(names(binds), function(a) {
      tags$tr(
        tags$td(span(class = "cops-ds-value-mono", a)),
        tags$td(binds[[a]]),
        tags$td(
          actionButton(paste0("bmc_cred_test__", a), "Test",
                       class = "btn btn-xs btn-default"),
          actionButton(paste0("bmc_cred_test_vnc__", a), "Test VNC",
                       class = "btn btn-xs btn-default"),
          actionButton(paste0("bmc_cred_unbind__", a), "Unbind",
                       class = "btn btn-xs btn-default")))
    })
    tags$table(class = "table table-condensed",
               tags$thead(header), tags$tbody(rows))
  })

  observeEvent(creds(), {
    res <- creds()
    if (!isTRUE(res$ok)) return()
    for (a in names(res$data$node_credentials)) {
      local({
        asset <- a
        reg_button_observer(paste0("bmc_cred_unbind__", asset), {
          if (!can_manage()) {
            status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
            return()
          }
          res <- cops_bmc_creds_bind(cops_or_dash(session_user(), ""),
                                     asset, "", setup_token = stok())
          status(list(ok = isTRUE(res$ok),
                      message = if (isTRUE(res$ok))
                        sprintf("'%s' unbound", asset)
                        else cops_or_dash(res$error$message, "unbind failed")))
          creds_tick(creds_tick() + 1L)
        })
        # TEST is read-only (chassis power status) — never mutating.
        reg_button_observer(paste0("bmc_cred_test__", asset), {
          if (!can_manage()) {
            status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
            return()
          }
          status(list(ok = TRUE,
                      message = sprintf("Testing '%s' (read-only chassis power status)…",
                                        asset)))
          res <- tryCatch(
            cops_bmc_creds_test(cops_or_dash(session_user(), ""), asset,
                                setup_token = stok()),
            error = function(e) list(ok = FALSE,
                                     error = list(message = conditionMessage(e))))
          if (!isTRUE(res$ok)) {
            status(list(ok = FALSE,
                        message = cops_or_dash(res$error$message, "test failed")))
            return()
          }
          label <- switch(res$data$status,
            reachable = "REACHABLE",
            authentication_failed = "AUTHENTICATION FAILED",
            unreachable = "UNREACHABLE",
            timeout = "TIMEOUT",
            toupper(res$data$status))
          status(list(ok = identical(res$data$status, "reachable"),
                      message = sprintf("'%s': %s — %s",
                                        asset, label, res$data$detail)))
        })
        # TEST VNC is read-only: TCP reachability (+ RFB banner when
        # visible) against the configured VNC port — no keyboard/mouse
        # input, never the VNC secret.
        reg_button_observer(paste0("bmc_cred_test_vnc__", asset), {
          if (!can_manage()) {
            status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
            return()
          }
          status(list(ok = TRUE,
                      message = sprintf("Testing VNC on '%s' (read-only TCP probe)…",
                                        asset)))
          res <- tryCatch(
            cops_bmc_creds_test_vnc(cops_or_dash(session_user(), ""), asset,
                                    setup_token = stok()),
            error = function(e) list(ok = FALSE,
                                     error = list(message = conditionMessage(e))))
          if (!isTRUE(res$ok)) {
            status(list(ok = FALSE,
                        message = cops_or_dash(res$error$message, "VNC test failed")))
            return()
          }
          label <- switch(res$data$status,
            reachable = "REACHABLE",
            refused = "CONNECTION REFUSED",
            unreachable = "UNREACHABLE",
            timeout = "TIMEOUT",
            protocol_unsupported = "PROTOCOL UNSUPPORTED",
            vnc_not_configured = "VNC NOT CONFIGURED",
            unavailable = "UNAVAILABLE",
            toupper(res$data$status))
          status(list(ok = identical(res$data$status, "reachable"),
                      message = sprintf("'%s': VNC %s — %s",
                                        asset, label,
                                        cops_or_dash(res$data$detail, ""))))
        })
      })
    }
  }, ignoreNULL = TRUE)

  observeEvent(input$bmc_cred_bind_save, {
    if (!can_manage()) {
      status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
      return()
    }
    res <- cops_bmc_creds_bind(cops_or_dash(session_user(), ""),
                               cops_or_dash(input$bmc_cred_bind_asset, ""),
                               cops_or_dash(input$bmc_cred_bind_profile, ""),
                               setup_token = stok())
    status(list(ok = isTRUE(res$ok),
                message = if (isTRUE(res$ok))
                  sprintf("'%s' bound to '%s'", res$data$asset,
                          cops_or_dash(res$data$profile, "(unbound)"))
                  else cops_or_dash(res$error$message, "bind failed")))
    creds_tick(creds_tick() + 1L)
  })

  output$bmc_cred_status <- renderUI({
    s <- status()
    if (is.null(s)) return(NULL)
    div(class = paste("cops-banner",
                      if (isTRUE(s$ok)) "cops-banner-success"
                      else "cops-banner-warn"),
        s$message)
  })
}
