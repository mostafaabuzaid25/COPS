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

#' Add HTML attributes to the first tag matching `sel` inside a rendered
#' input — used for aria-describedby / data-* hooks Shiny's input
#' constructors don't expose.
.cops_tag_attrs <- function(tag, sel, ...) {
  htmltools::tagQuery(tag)$find(sel)$addAttrs(...)$allTags()
}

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
    subtitle = "Map an asset/hostname (or alias) to a credential profile. Out-of-band FreeIPMI Power/SEL/SOL actions resolve the profile through this map.",
    icon_name = "link",
    div(class = "cops-config-datatable", uiOutput("bmc_cred_bindings")),
    div(class = "cops-config-control-grid",
      textInput("bmc_cred_bind_asset", "Asset / host", width = "220px"),
      selectInput("bmc_cred_bind_profile", "Credential profile",
                  choices = c("(none)" = ""), width = "220px"),
      div(class = "cops-config-panel-footer", style = "align-self:end;",
        cops_action_button("bmc_cred_bind_save", "Bind",
                     icon = icon("link"), class = "btn btn-sm btn-default"),
        cops_action_button("bmc_cred_bind_all", "Bind all matching",
                     icon = icon("link"), class = "btn btn-sm btn-default"))),
    div(class = "cops-muted", style = "margin-top:4px;",
        "Bind all matching treats the asset field as a substring pattern — every fleet asset whose name or alias contains it binds to the selected profile."),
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
    "Manage OOB credential profiles for the FreeIPMI control plane (Power/SEL/SOL). Secrets live in the root-only store and never reach the browser.",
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
  # Server-side stage for the unbind confirmation — the staged asset +
  # nonce are re-checked before the write so a forged confirm is a no-op.
  bmc_unbind_pending <- reactiveVal(NULL)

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
      if (isTRUE(cops_admin_center_enabled())) {
        return(cops_state_error("Credential profiles",
          cops_or_dash(res$error$message,
                       "credential store unavailable")))
      }
      return(div(class = "cops-muted",
                 cops_or_dash(res$error$message, "credential store unavailable")))
    }
    profs <- res$data$profiles

    # Administration Center: card list — display name, bound-asset scope,
    # secret/VNC posture.  Raw profile id stays visible as a technical
    # detail; Edit/Remove keep their existing per-row inputs.
    if (isTRUE(cops_admin_center_enabled())) {
      binds <- res$data$node_credentials %||% list()
      bound_n <- vapply(profs, function(p)
        sum(vapply(binds, function(x) identical(as.character(x), p$id),
                   logical(1))), integer(1))
      if (!length(profs)) {
        return(cops_state_empty("Credential profiles",
          "No credential profiles yet — Add Profile creates the first write-only secret."))
      }
      return(tagList(
        div(class = "cops-muted", style = "margin-bottom:6px;",
            sprintf("Store: %s (owner %s, mode %s)",
                    res$data$path, res$data$owner, res$data$mode)),
        div(class = "cops-admin-card-grid",
          lapply(seq_along(profs), function(i) {
            p <- profs[[i]]
            vnc <- p$vnc %||% list()
            cops_ds_card(
              title = cops_display_label(p$id), compact = TRUE,
              tags$small(class = "cops-muted cops-ds-value-mono", p$id),
              div(class = "cops-ds-kpi-grid",
                cops_ds_kpi("Bound assets", bound_n[i], kind = "neutral"),
                cops_ds_kpi("Secret",
                  if (isTRUE(p$configured)) "CONFIGURED" else "EMPTY",
                  kind = if (isTRUE(p$configured)) "good" else "bad")),
              div(class = "cops-muted",
                sprintf("User %s · VNC %s · %s",
                  cops_or_dash(p$username, "—"),
                  if (isTRUE(vnc$enabled))
                    sprintf(":%s", cops_or_dash(vnc$port, "?")) else "off",
                  if (isTRUE(p$enabled)) "enabled" else "disabled")),
              div(
                actionButton(paste0("bmc_cred_edit__", p$id), "Edit",
                             class = "btn btn-xs btn-default"),
                cops_action_button(paste0("bmc_cred_rm__", p$id), "Remove",
                             class = "btn btn-xs btn-danger")))
          }))))
    }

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
          cops_action_button(paste0("bmc_cred_rm__", p$id), "Remove",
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
                sprintf("%d — bound assets lose OOB/VNC credential resolution", bound)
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
          div(textInput("bmc_cred_id", "Profile ID", value = pid, width = "220px"),
              uiOutput("bmc_cred_id_msg")),
          div(textInput("bmc_cred_user", "BMC Username",
                    value = cops_or_dash(cur$username, ""), width = "220px"),
              uiOutput("bmc_cred_user_msg")),
          tagList(
            .cops_tag_attrs(
              passwordInput("bmc_cred_pass", "BMC Password",
                            value = "", placeholder =
                              if (nzchar(pid)) "unchanged" else "required",
                            width = "220px"),
              "input", `aria-describedby` = "bmc_cred_pass_help"),
            div(id = "bmc_cred_pass_help", class = "cops-muted",
                "Leave blank to keep the existing secret.")),
          checkboxInput("bmc_cred_vnc_enabled", "VNC Console enabled",
                        value = if (is.null(cur)) FALSE
                                else isTRUE(cur$vnc$enabled)),
          conditionalPanel("input.bmc_cred_vnc_enabled",
            textInput("bmc_cred_vnc_port", "VNC Port",
                      value = cops_or_dash(cur$vnc$port,
                                           cops_bmc_vnc_default_port()),
                      width = "220px")),
          conditionalPanel("input.bmc_cred_vnc_enabled",
            tagList(
              .cops_tag_attrs(
                passwordInput("bmc_cred_vnc_pass", "VNC Password",
                              value = "", placeholder =
                                if (nzchar(pid) && isTRUE(cur$vnc$password_configured))
                                  "unchanged" else "optional",
                              width = "220px"),
                "input", `aria-describedby` = "bmc_cred_vnc_pass_help"),
              div(id = "bmc_cred_vnc_pass_help", class = "cops-muted",
                  "Leave blank to keep the existing secret."))),
          textInput("bmc_cred_vendor", "Vendor Hint",
                    value = cops_or_dash(cur$vendor_hint, ""),
                    placeholder = "dell / hpe / lenovo / supermicro / generic",
                    width = "220px"),
          checkboxInput("bmc_cred_enabled", "Enabled",
                        value = if (is.null(cur)) TRUE else isTRUE(cur$enabled))),
        div(class = "cops-config-panel-footer",
          cops_action_button("bmc_cred_profile_save", "Save Profile",
                       icon = icon("check"), class = "btn btn-sm btn-primary"),
          actionButton("bmc_cred_cancel", "Cancel",
                       class = "btn btn-sm btn-default"))))
  })

  observeEvent(input$bmc_cred_cancel, editing(NULL))

  # Field-anchored format checks — same regexes cops_bmc_creds_upsert
  # enforces, so a bad id/user can't survive to the status box.
  output$bmc_cred_id_msg <- renderUI({
    pid <- trimws(cops_or_dash(input$bmc_cred_id, ""))
    if (!nzchar(pid)) return(NULL)
    if (!grepl("^[A-Za-z0-9._-]{1,64}$", pid))
      return(div(class = "cops-field-error", role = "alert",
                 "Letters, digits, '.', '_' and '-' only (max 64 chars)"))
    NULL
  })

  output$bmc_cred_user_msg <- renderUI({
    u <- trimws(cops_or_dash(input$bmc_cred_user, ""))
    if (!nzchar(u)) return(NULL)
    if (!grepl("^[A-Za-z0-9._ -]{1,32}$", u))
      return(div(class = "cops-field-error", role = "alert",
                 "Letters, digits, space, '.', '_' and '-' only (max 32 chars)"))
    NULL
  })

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

  # Admin Center bindings list caps its initial DOM render — large maps
  # page in on demand ("Show remaining"), keeping the section fast.
  bmc_bind_show_all <- reactiveVal(FALSE)
  observeEvent(input$bmc_cred_bind_more, {
    bmc_bind_show_all(TRUE)
  }, ignoreInit = TRUE)

  output$bmc_cred_bindings <- renderUI({
    res <- creds()
    admin <- isTRUE(cops_admin_center_enabled())
    if (!isTRUE(res$ok)) {
      if (admin) return(cops_state_error("Asset bindings",
        "The credential store did not answer — bindings are unknown."))
      return(NULL)
    }
    binds <- res$data$node_credentials
    choices <- c("(none)" = "",
                 stats::setNames(vapply(res$data$profiles, `[[`, "", "id"),
                                 vapply(res$data$profiles, `[[`, "", "id")))
    updateSelectInput(session, "bmc_cred_bind_profile", choices = choices)
    if (!length(binds)) {
      if (admin) return(cops_state_empty("Asset bindings",
        "No asset bindings yet — profiles are unbound. Map an asset below to resolve credentials for out-of-band actions."))
      return(div(class = "cops-muted", "No asset bindings — profiles are unbound."))
    }
    names_sorted <- sort(names(binds))
    cap <- if (admin && !isTRUE(bmc_bind_show_all())) 50L else
      length(names_sorted)
    shown <- utils::head(names_sorted, cap)
    menu_wrap <- function(asset, ...) {
      if (!admin) return(tagList(...))
      tags$details(class = "cops-row-menu",
        tags$summary(class = "btn btn-xs btn-default",
          `aria-haspopup` = "menu", `aria-label` = "Row actions",
          HTML("&#8943;")),
        div(class = "cops-row-menu-list", role = "menu",
          tags$button(type = "button", class = "cops-row-menu-item",
            role = "menuitem", `data-cops-input` = "bmc_cred_view",
            `data-cops-value` = asset, "View details"),
          ...))
    }
    rows <- lapply(shown, function(a) {
      pid <- binds[[a]]
      tags$tr(`data-asset` = a,
        tags$td(span(class = "cops-ds-value-mono", a)),
        tags$td(
          span(cops_display_label(pid)),
          tags$small(class = "cops-muted",
                     paste0(" · ", pid)),
          ),
        tags$td(menu_wrap(a,
          cops_action_button(paste0("bmc_cred_test__", a), "Verify BMC connection",
                       class = "btn btn-xs btn-default cops-row-menu-item",
                       role = "menuitem"),
          cops_action_button(paste0("bmc_cred_test_vnc__", a), "Test VNC",
                       class = "btn btn-xs btn-default cops-row-menu-item",
                       role = "menuitem"),
          cops_action_button(paste0("bmc_cred_unbind__", a), "Unbind",
                       class = "btn btn-xs btn-default cops-row-menu-item",
                       role = "menuitem"))))
    })
    tbl <- tags$table(class = "table table-condensed",
      tags$thead(tags$tr(tags$th("Asset / host"), tags$th("Profile"),
                         tags$th(""))),
      tags$tbody(rows))
    if (!admin) return(tbl)
    remaining <- length(names_sorted) - length(shown)
    div(class = "cops-bmc-bindings",
      div(class = "cops-admin-bind-tools",
        .cops_tag_attrs(
          textInput("bmc_cred_bind_filter", "Search bindings",
                    placeholder = "Asset or profile…", width = "240px"),
          "input", `data-bmc-bind-filter` = "1"),
        span(class = "cops-muted",
          sprintf("%d binding%s", length(binds),
                  if (length(binds) == 1L) "" else "s"))),
      tbl,
      if (remaining > 0L)
        actionButton("bmc_cred_bind_more",
          sprintf("Show remaining %d bindings", remaining),
          class = "btn btn-sm btn-default"))
  })

  observeEvent(creds(), {
    res <- creds()
    if (!isTRUE(res$ok)) return()
    for (a in names(res$data$node_credentials)) {
      local({
        asset <- a
        # Unbind is destructive for the control plane (Power/SEL/SOL lose
        # credential resolution) — it always stages through the shared
        # confirm overlay before the bind write.
        reg_button_observer(paste0("bmc_cred_unbind__", asset), {
          if (!can_manage()) {
            status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
            return()
          }
          res <- creds()
          pid <- if (isTRUE(res$ok))
            cops_or_dash(res$data$node_credentials[[asset]], "") else ""
          nonce <- cops_confirm_new_nonce()
          bmc_unbind_pending(list(asset = asset, nonce = nonce))
          cops_browser_confirm(session,
            title = sprintf("Unbind '%s'?", asset),
            message = sprintf(
              "Remove the credential binding for '%s'? Out-of-band FreeIPMI Power/SEL/SOL actions on this asset will no longer resolve a credential profile.",
              asset),
            confirm_label = "Unbind",
            severity = "danger",
            confirm_id = "bmc_cred_unbind_confirm",
            cancel_id = "bmc_cred_unbind_cancel",
            request_id = nonce,
            details = list(Asset = asset,
              `Current profile` = if (nzchar(pid)) pid else "—"))
        })
        # VERIFY is read-only: authenticates to the selected BMC with the
        # bound credential profile and issues one non-mutating identity
        # request (bmc-info).  It never mutates chassis or BMC state.
        reg_button_observer(paste0("bmc_cred_test__", asset), {
          if (!can_manage()) {
            status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
            return()
          }
          status(list(ok = TRUE,
                      message = sprintf("Verifying '%s' — authenticating to its BMC and running a non-mutating identity request…",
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
            reachable = "Reachable",
            authentication_failed = "Authentication failed",
            unreachable = "Unreachable",
            timeout = "Timeout",
            cops_display_label(res$data$status))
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
            reachable = "Reachable",
            refused = "Connection refused",
            unreachable = "Unreachable",
            timeout = "Timeout",
            protocol_unsupported = "Protocol unsupported",
            vnc_not_configured = "VNC not configured",
            unavailable = "Unavailable",
            cops_display_label(res$data$status))
          status(list(ok = identical(res$data$status, "reachable"),
                      message = sprintf("'%s': VNC %s — %s",
                                        asset, label,
                                        cops_or_dash(res$data$detail, ""))))
        })
      })
    }
  }, ignoreNULL = TRUE)

  # Confirm consumes the staged unbind — same write as before, still
  # permission-gated.
  observeEvent(input$bmc_cred_unbind_confirm, {
    staged <- bmc_unbind_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$bmc_cred_unbind_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    bmc_unbind_pending(NULL)
    cops_confirm_dismiss(session)
    if (!can_manage()) return()
    res <- cops_bmc_creds_bind(cops_or_dash(session_user(), ""),
                               staged$asset, "", setup_token = stok())
    status(list(ok = isTRUE(res$ok),
                message = if (isTRUE(res$ok))
                  sprintf("'%s' unbound", staged$asset)
                  else cops_or_dash(res$error$message, "unbind failed")))
    creds_tick(creds_tick() + 1L)
  }, ignoreInit = TRUE)

  observeEvent(input$bmc_cred_unbind_cancel, {
    bmc_unbind_pending(NULL)
    cops_confirm_dismiss(session)
  }, ignoreInit = TRUE)

  # Row "View details" — read-only resolution summary for one binding.
  observeEvent(input$bmc_cred_view, {
    asset <- cops_or_dash(as.character(input$bmc_cred_view)[1L], "")
    if (!nzchar(asset)) return()
    res <- creds()
    pid <- if (isTRUE(res$ok))
      cops_or_dash(res$data$node_credentials[[asset]], "") else ""
    prof <- NULL
    if (isTRUE(res$ok)) {
      for (p in res$data$profiles) if (identical(p$id, pid)) prof <- p
    }
    showModal(modalDialog(
      title = sprintf("Binding — %s", asset),
      size = "m", easyClose = TRUE, footer = modalButton("Close"),
      cops_ds_dl(
        cops_ds_kv("Asset", span(class = "cops-ds-value-mono", asset)),
        cops_ds_kv("Profile",
          if (nzchar(pid)) tagList(
            cops_display_label(pid),
            tags$small(class = "cops-muted", paste0(" · ", pid)))
          else span(class = "cops-ds-na", "—")),
        cops_ds_kv("BMC username", cops_or_dash(prof$username, "—")),
        cops_ds_kv("Secret",
          if (isTRUE(prof$configured)) "configured (write-only)"
          else "not configured"),
        cops_ds_kv("VNC", if (isTRUE(prof$vnc$enabled))
          sprintf("enabled :%s", cops_or_dash(prof$vnc$port, "?"))
          else "disabled"),
        cops_ds_kv("Profile enabled",
          if (isTRUE(prof$enabled)) "yes" else "no"))))
  }, ignoreInit = TRUE)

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

  observeEvent(input$bmc_cred_bind_all, {
    if (!can_manage()) {
      status(list(ok = FALSE, message = "Permission denied: bmc.creds.manage"))
      return()
    }
    res <- cops_bmc_creds_bind_all(cops_or_dash(session_user(), ""),
      profile_id = cops_or_dash(input$bmc_cred_bind_profile, ""),
      match = cops_or_dash(input$bmc_cred_bind_asset, ""),
      setup_token = stok())
    status(list(ok = isTRUE(res$ok),
                message = if (isTRUE(res$ok))
                  sprintf("%d asset(s) bound to '%s': %s", res$data$count,
                          res$data$profile,
                          paste(utils::head(res$data$bound, 12),
                                collapse = ", "))
                  else cops_or_dash(res$error$message, "bind-all failed")))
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
