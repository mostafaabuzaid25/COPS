# =============================================================================
# user_ui.R — User accountability surfaces inside Users & Workloads.
#
#   User Directory  — canonical profile cards, reputation, credit ledger,
#                     notification history, Send Warning / Reset Credit.
#   Warning Center  — editable warning catalog, per-template auto mode,
#                     delivery history with resend.
#
# Follows the cops_workload_* module contract: service calls carry the
# session actor; capability checks render disabled-with-reason controls.
# =============================================================================


# ---------------------------------------------------------------------------
# User Directory
# ---------------------------------------------------------------------------

cops_user_dir_ui <- function(id) {
  ns <- shiny::NS(id)
  # Profile card opens as a node-style modal overlay — nothing is rendered
  # inline, so clicking a username never reflows the page.
  shiny::tagList()
}

cops_user_dir_server <- function(id, authenticated, session_user,
                                 session_token, session_capability_cached,
                                 focus = NULL) {
  shiny::moduleServer(id, function(input, output, session) {
    ns <- session$ns
    who <- function() cops_or_dash(
      if (is.reactive(session_user)) session_user() else session_user, "")
    can_view  <- function() session_capability_cached("user:profile:view")
    can_manage <- function() session_capability_cached("user:profile:manage")
    can_send  <- function() session_capability_cached("user:warning:send")
    can_hist  <- function() session_capability_cached("user:warning:history:view")
    can_reset <- function() session_capability_cached("reputation:credit:reset")
    can_review <- function() session_capability_cached("reputation:incident:review")

    refresh <- shiny::reactiveVal(0)
    selected <- shiny::reactiveVal(NULL)
    # A parent surface (e.g. the violations table Notify action) can focus a
    # profile by pushing the canonical user id through `focus`.
    if (is.reactive(focus))
      shiny::observeEvent(focus(), {
        f <- focus()
        # A list payload (list(cuid, nonce)) re-fires on repeat focus of the
        # same user; a bare cuid is still accepted for older callers.
        cuid <- cops_registry_str(if (is.list(f)) f$cuid %||% "" else f)
        if (nzchar(cuid)) {
          refresh(refresh() + 1L)
          selected(cuid)
        }
      }, ignoreInit = TRUE)
    svc_guard <- function(capability) {
      cops_guard_capability(authenticated, who(), capability, session,
                            session_token = session_token)
    }

    # The card lives in a Bootstrap modal — the same chrome the node
    # drawer uses (Escape/backdrop + footer Close).  Opening a profile
    # pushes the canonical id into `selected`; this observer fires the
    # modal.  A hidden.bs.modal listener (emitted once inside the modal
    # body, same pattern as the node drawer) reports dismissal so
    # re-clicking the same user reopens it.
    shiny::observe({
      cuid <- selected()
      if (is.null(cuid) || !nzchar(cuid)) return()
      session$onFlushed(function() {
        shiny::showModal(shiny::modalDialog(
          title = NULL, size = "xl", easyClose = TRUE,
          footer = shiny::modalButton("Close"),
          div(`data-cops-user-drawer` = cuid,
              shiny::uiOutput(ns("userdir_modal_body")))))
      }, once = TRUE)
    })

    shiny::observeEvent(input$userdir_dismissed, {
      selected(NULL)
    }, ignoreInit = TRUE)

    shiny::observeEvent(input$userdir_close, {
      selected(NULL)
      shiny::removeModal()
    }, ignoreInit = TRUE)

    profile <- shiny::reactive({
      refresh()
      cuid <- selected()
      if (is.null(cuid)) return(NULL)
      res <- tryCatch(cops_svc_users_get(who(), cuid),
                      error = function(e) NULL)
      if (isTRUE(res$ok)) res$data else NULL
    })
    # One catalog fetch per refresh, shared by the send selector and the
    # auto/manual toggle list.
    warn_templates <- shiny::reactive({
      refresh()
      res <- tryCatch(cops_svc_warn_templates(who()),
                      error = function(e) NULL)
      if (isTRUE(res$ok) && is.data.frame(res$data$templates))
        res$data$templates else NULL
    })

    kv <- function(k, v) shiny::tags$tr(
      shiny::tags$th(k), shiny::tags$td(cops_or_dash(as.character(v), "—")))

    output$userdir_modal_body <- shiny::renderUI({
      if (!can_view() || is.null(selected())) return(NULL)
      p <- profile()
      if (is.null(p)) return(NULL)
      u <- p$user
      groups <- tryCatch(jsonlite::fromJSON(cops_or_dash(u$groups_json, "[]")),
                         error = function(e) character(0))
      incidents <- p$incidents
      # The notice can attach to an incident (required for
      # deduction-bearing templates); "none" renders an advisory.
      incident_choices <- c("No incident — advisory notice" = "")
      if (is.data.frame(incidents) && nrow(incidents)) {
        lbl <- paste0(incidents$incident_id, " · ",
                      cops_humanize_id(incidents$status),
                      " · ", cops_humanize_id(cops_or_dash(
                        incidents$policy_name, incidents$policy_id)))
        incident_choices <- c(incident_choices,
                              stats::setNames(incidents$incident_id, lbl))
      }
      credit_val <- cops_credit_clamp(u$reputation_credit)
      credit_cat <- cops_reputation_category(u$reputation_credit)
      tpls <- if (can_send()) warn_templates() else NULL
      tpl_choices <- character(0)
      if (is.data.frame(tpls) && nrow(tpls)) {
        lbl <- vapply(as.character(tpls$name),
                      function(x) tryCatch(cops_humanize_id(x),
                                           error = function(e) x),
                      character(1))
        tpl_choices <- stats::setNames(tpls$template_id, lbl)
      }
      name <- if (exists("cops_uwarn_friendly_name", mode = "function"))
        cops_uwarn_friendly_name(u$display_name, u$network_id)
      else cops_or_dash(u$display_name, u$network_id)
      initials <- toupper(paste0(substr(
        strsplit(trimws(name), "\\s+")[[1L]], 1L, 1L), collapse = ""))
      initials <- substr(initials, 1L, 2L)
      cell <- function(lab, val)
        div(class = "cops-usercard-cell",
            div(class = "cops-usercard-lab", lab),
            div(class = "cops-usercard-val", val))
      tagList(
        tags$script(HTML(paste0(
          "(function(){",
          "if(!window.jQuery||!window.Shiny)return;",
          "jQuery(document).off('hidden.bs.modal.copsUser');",
          "jQuery(document).on('hidden.bs.modal.copsUser',function(e){",
          "var m=e.target;",
          "if(!(m&&m.querySelector&&m.querySelector('[data-cops-user-drawer]')))return;",
          "Shiny.setInputValue('", ns("userdir_dismissed"),
          "',Math.random(),{priority:'event'});});})();"))),
        div(class = "cops-usercard",
          div(class = "cops-usercard-panel cops-usercard-hero",
            div(class = "cops-usercard-hero-left",
              div(class = "cops-usercard-avatar", initials),
              div(class = "cops-usercard-who",
                div(class = "cops-usercard-name", name),
                div(class = "cops-usercard-title",
                    cops_or_dash(u$title, "HPC user")),
                div(class = "cops-usercard-net",
                    shiny::icon("user"), " ",
                    cops_or_dash(u$network_id, "—")))),
            div(class = "cops-usercard-hero-accent")),
          div(class = "cops-usercard-panel",
            div(class = "cops-usercard-sec", "IDENTITY"),
            div(class = "cops-usercard-grid",
              cell("University email",
                   if (nzchar(cops_or_dash(u$email, ""))) u$email
                   else "Pending sync"),
              cell("Unix groups",
                   if (length(groups)) paste(groups, collapse = ", ")
                   else "Pending sync"),
              cell("Department", cops_or_dash(u$department, "Pending sync")))),
          if (can_reset())
          div(class = "cops-usercard-credit",
            div(class = "cops-usercard-credit-top",
              div(class = "cops-usercard-credit-left",
                div(class = "cops-usercard-credit-big",
                  shiny::tags$b(credit_val),
                  shiny::span(class = "cops-usercard-credit-max", " /100")),
                div(class = "cops-usercard-cat-sub", "REPUTATION CREDIT")),
              div(class = "cops-usercard-cat",
                div(class = "cops-usercard-cat-name", credit_cat),
                div(class = "cops-usercard-cat-sub",
                    sprintf("%d%%", credit_val)))),
            div(class = "cops-usercard-bar",
              div(class = "cops-usercard-bar-fill",
                  style = sprintf("width:%d%%;", credit_val))),
            if (is.data.frame(p$credits) && nrow(p$credits)) {
              shiny::tags$table(class = "table cops-table",
                shiny::tags$thead(shiny::tags$tr(
                  shiny::tags$th("When"), shiny::tags$th("Kind"),
                  shiny::tags$th("Delta"), shiny::tags$th("Credit"),
                  shiny::tags$th("Reason"))),
                shiny::tags$tbody(lapply(seq_len(min(nrow(p$credits), 10)),
                  function(i) {
                    r <- p$credits[i, ]
                    shiny::tags$tr(
                      shiny::tags$td(cops_or_dash(r$created_at, "—")),
                      shiny::tags$td(cops_humanize_id(
                        cops_or_dash(r$kind, "—"))),
                      shiny::tags$td(sprintf("%+d", suppressWarnings(
                        as.integer(cops_or_dash(r$points, 0L))))),
                      shiny::tags$td(paste0(cops_or_dash(r$credit_before, "—"),
                        " → ", cops_or_dash(r$credit_after, "—"))),
                      shiny::tags$td(cops_or_dash(r$reason, "—")))})))
            } else div(class = "cops-muted", "No credit transactions."),
            if (can_reset())
              div(class = "cops-usercard-actions",
                shiny::textInput(ns("userdir_credit_reason"), NULL,
                  placeholder = "Reason (required)", width = "170px"),
                shiny::numericInput(ns("userdir_reset_target"), NULL,
                  100, min = 0, max = 100, step = 1, width = "80px"),
                cops_action_button(ns("userdir_reset"), "Reset",
                  class = "cops-usercard-btn",
                  title = "Reset credit to the target value"),
                shiny::numericInput(ns("userdir_adj_delta"), NULL,
                  0, min = -100, max = 100, step = 1, width = "80px"),
                cops_action_button(ns("userdir_adjust"), "Adjust",
                  class = "cops-usercard-btn",
                  title = "Apply a signed credit delta"))),
          div(class = "cops-usercard-panel",
            div(class = "cops-usercard-sec", "VIOLATIONS"),
            shiny::uiOutput(ns("userdir_incidents")),
            div(class = "cops-usercard-sec", "WARNING EMAILS"),
            if (is.data.frame(p$notices) && nrow(p$notices)) {
              shiny::tags$table(class = "table cops-table",
                shiny::tags$thead(shiny::tags$tr(
                  shiny::tags$th("Template"), shiny::tags$th("Status"),
                  shiny::tags$th("When"))),
                shiny::tags$tbody(lapply(seq_len(min(nrow(p$notices), 10)),
                  function(i) {
                    r <- p$notices[i, ]
                    shiny::tags$tr(
                      shiny::tags$td(cops_humanize_id(cops_or_dash(r$template_id, "—"))),
                      shiny::tags$td(cops_humanize_id(cops_or_dash(r$status, "—"))),
                      shiny::tags$td(cops_or_dash(r$created_at, "—")))})))
            } else div(class = "cops-muted", "No warning emails sent."),
            shiny::uiOutput(ns("userdir_auto_toggles"))),
          div(class = "cops-usercard-actions",
            if (can_send())
              shiny::selectInput(ns("userdir_tpl"), NULL,
                choices = tpl_choices, width = "220px")
            ,
            if (can_send())
              shiny::selectInput(ns("userdir_warn_inc"), NULL,
                choices = incident_choices, width = "260px")
            ,
            if (can_send())
              cops_action_button(ns("userdir_go_warn"),
                tagList(shiny::icon("envelope"), " Warning Email"),
                class = "cops-usercard-btn-primary"),
            if (can_send())
              cops_action_button(ns("userdir_go_orient"),
                tagList(shiny::icon("graduation-cap"), " Orientation"),
                class = "cops-usercard-btn",
                title = "Send the usage-policy orientation notice"),
            if (can_manage())
              cops_action_button(ns("userdir_sync"),
                tagList(shiny::icon("arrows-rotate"), " Sync Identity"),
                class = "cops-usercard-btn",
                title = "Re-resolve identity via the node agent and directory")),
          shiny::uiOutput(ns("userdir_send_panel"))))
    })

    output$userdir_incidents <- shiny::renderUI({
      p <- profile()
      if (is.null(p) || !is.data.frame(p$incidents) || !nrow(p$incidents))
        return(div(class = "cops-muted", "No incidents."))
      inc <- p$incidents
      shiny::tags$table(class = "table cops-table",
        shiny::tags$thead(shiny::tags$tr(
          shiny::tags$th("Incident"), shiny::tags$th("Severity"),
          shiny::tags$th("Status"), shiny::tags$th("Policy"),
          shiny::tags$th("Node"), shiny::tags$th("Created"),
          if (can_review()) shiny::tags$th("Review"))),
        shiny::tags$tbody(lapply(seq_len(nrow(inc)), function(i) {
          r <- inc[i, ]
          shiny::tags$tr(
            shiny::tags$td(r$incident_id),
            shiny::tags$td(r$severity),
            shiny::tags$td(cops_humanize_id(cops_or_dash(r$status, "—"))),
            shiny::tags$td(cops_humanize_id(
              cops_or_dash(r$policy_name, r$policy_id))),
            shiny::tags$td(r$node), shiny::tags$td(r$created_at),
            if (can_review()) shiny::tags$td(
              if (identical(r$status, "pending")) {
                act <- paste0("Shiny.setInputValue('", ns("userdir_confirm"),
                  "','", r$incident_id, "',{priority:'event'});return false;")
                shiny::tags$a(href = "#", onclick = act, "Confirm")
              } else if (identical(r$status, "confirmed")) {
                act <- paste0("Shiny.setInputValue('", ns("userdir_overturn"),
                  "','", r$incident_id, "',{priority:'event'});return false;")
                shiny::tags$a(href = "#", onclick = act, "Overturn")
              } else "—"))
        })))
    })

    shiny::observeEvent(input$userdir_confirm, {
      svc_guard("reputation:incident:review")
      cops_svc_incident_confirm(who(), input$userdir_confirm)
      refresh(refresh() + 1)
    })
    shiny::observeEvent(input$userdir_overturn, {
      svc_guard("reputation:incident:review")
      cops_svc_incident_overturn(who(), input$userdir_overturn,
                                 "overturned via profile")
      refresh(refresh() + 1)
    })
    reset_pending <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$userdir_reset, {
      if (!svc_guard("reputation:credit:reset")) return()
      reason <- trimws(cops_or_dash(input$userdir_credit_reason, ""))
      if (!nzchar(reason)) {
        shiny::showNotification("Reset reason is required.", type = "error")
        return()
      }
      u <- profile()$user
      if (is.null(u)) return()
      before <- as.integer(u$reputation_credit)
      target <- cops_credit_clamp(input$userdir_reset_target)
      nonce <- cops_confirm_new_nonce()
      reset_pending(list(cuid = selected(), target = target,
                         reason = reason, nonce = nonce))
      cops_browser_confirm(session,
        title = "Reset reputation credit",
        message = sprintf(paste0(
            "Reset credit for %s from %d/100 to %d/100? The ledger keeps ",
            "the full history and the user receives a reset notice."),
            cops_or_dash(u$network_id, "user"), before, target),
        confirm_label = sprintf("Reset to %d", target),
        severity = "warning",
        confirm_id = session$ns("userdir_reset_confirm"),
        cancel_id = session$ns("userdir_reset_cancel"),
        request_id = nonce)
    }, ignoreInit = TRUE)
    shiny::observeEvent(input$userdir_reset_confirm, {
      st <- reset_pending()
      if (is.null(st) ||
          !identical(cops_or_dash(input$userdir_reset_confirm, ""),
                     st$nonce)) return()
      reset_pending(NULL)
      res <- cops_svc_users_credit_reset(who(), st$cuid,
        target = st$target, reason = st$reason)
      shiny::showNotification(
        if (isTRUE(res$ok))
          paste0("Credit reset to ",
                 res$data$user$reputation_credit, "/100")
        else cops_or_dash(res$error$message, "reset failed"),
        type = if (isTRUE(res$ok)) "message" else "error")
      refresh(refresh() + 1)
    }, ignoreInit = TRUE)
    shiny::observeEvent(input$userdir_reset_cancel, {
      reset_pending(NULL)
    }, ignoreInit = TRUE)

    # --- Manual credit adjustment (+/-) --------------------------------------
    adjust_pending <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$userdir_adjust, {
      if (!svc_guard("reputation:credit:reset")) return()
      reason <- trimws(cops_or_dash(input$userdir_credit_reason, ""))
      if (!nzchar(reason)) {
        shiny::showNotification("Adjustment reason is required.",
                                type = "error")
        return()
      }
      delta <- suppressWarnings(as.integer(input$userdir_adj_delta))
      if (is.na(delta) || delta == 0L) {
        shiny::showNotification("Enter a non-zero credit delta.",
                                type = "error")
        return()
      }
      u <- profile()$user
      if (is.null(u)) return()
      before <- as.integer(u$reputation_credit)
      projected <- cops_credit_clamp(before + delta)
      nonce <- cops_confirm_new_nonce()
      adjust_pending(list(cuid = selected(), delta = delta,
                          reason = reason, nonce = nonce))
      cops_browser_confirm(session,
        title = "Adjust reputation credit",
        message = sprintf(paste0(
            "Adjust credit for %s by %+d (%d/100 -> %d/100)? The ledger ",
            "records the adjustment permanently."),
            cops_or_dash(u$network_id, "user"), delta, before, projected),
        confirm_label = sprintf("Apply %+d", delta),
        severity = "warning",
        confirm_id = session$ns("userdir_adjust_confirm"),
        cancel_id = session$ns("userdir_adjust_cancel"),
        request_id = nonce)
    }, ignoreInit = TRUE)
    shiny::observeEvent(input$userdir_adjust_confirm, {
      st <- adjust_pending()
      if (is.null(st) ||
          !identical(cops_or_dash(input$userdir_adjust_confirm, ""),
                     st$nonce)) return()
      adjust_pending(NULL)
      res <- cops_svc_users_credit_adjust(who(), st$cuid,
        delta = st$delta, reason = st$reason)
      shiny::showNotification(
        if (isTRUE(res$ok))
          sprintf("Credit adjusted %+d -> %d/100", res$data$txn$points,
                  res$data$user$reputation_credit)
        else cops_or_dash(res$error$message, "adjustment failed"),
        type = if (isTRUE(res$ok)) "message" else "error")
      refresh(refresh() + 1)
    }, ignoreInit = TRUE)
    shiny::observeEvent(input$userdir_adjust_cancel, {
      adjust_pending(NULL)
    }, ignoreInit = TRUE)
    # Per-template auto/manual toggles — the auto engine only dispatches
    # templates in "automatic"; manual ones wait for an operator send.
    output$userdir_auto_toggles <- shiny::renderUI({
      if (!can_send() || is.null(selected())) return(NULL)
      tpls <- warn_templates()
      if (!is.data.frame(tpls) || !nrow(tpls)) return(NULL)
      div(class = "cops-usercard-sec", "EMAIL MODE",
        shiny::tags$table(class = "table cops-table",
          shiny::tags$tbody(lapply(seq_len(nrow(tpls)), function(i) {
            r <- tpls[i, ]
            auto <- identical(cops_or_dash(r$auto_mode, "manual"), "automatic")
            act <- paste0("Shiny.setInputValue('", ns("userdir_auto_flip"),
              "','", r$template_id, "',{priority:'event'});return false;")
            shiny::tags$tr(
              shiny::tags$td(cops_humanize_id(cops_or_dash(r$template_id, "—"))),
              shiny::tags$td(shiny::tags$a(href = "#", onclick = act,
                if (auto) "automatic" else "manual")))
          }))))
    })
    shiny::observeEvent(input$userdir_auto_flip, {
      if (!svc_guard("user:warning:auto.manage")) return()
      tid <- input$userdir_auto_flip
      res <- tryCatch(cops_svc_warn_templates(who()), error = function(e) NULL)
      if (!isTRUE(res$ok)) return()
      row <- res$data$templates[res$data$templates$template_id == tid, ]
      if (!nrow(row)) return()
      cur <- cops_or_dash(row$auto_mode[1], "manual")
      nxt <- if (identical(cur, "automatic")) "manual" else "automatic"
      out <- cops_svc_warn_template_save(who(), tid, list(auto_mode = nxt))
      shiny::showNotification(
        if (isTRUE(out$ok)) paste0(tid, ": ", nxt)
        else cops_or_dash(out$error$message, "toggle failed"),
        type = if (isTRUE(out$ok)) "message" else "error")
      refresh(refresh() + 1L)
    }, ignoreInit = TRUE)
    shiny::observeEvent(input$userdir_go_warn, {
      fire_preview()
    }, ignoreInit = TRUE)
    # Orientation is an account-level notice — never attach an incident;
    # the send would otherwise link an unrelated violation in the log.
    shiny::observeEvent(input$userdir_go_orient, {
      shiny::updateSelectInput(session, "userdir_tpl",
                               selected = "user_orientation")
      shiny::updateSelectInput(session, "userdir_warn_inc", selected = "")
      fire_preview("user_orientation", "")
    }, ignoreInit = TRUE)
    # Registry-declared user.profile.manage control — re-runs the
    # directory/node-agent identity chain for this user.
    shiny::observeEvent(input$userdir_sync, {
      if (!svc_guard("user:profile:manage")) return()
      p <- profile()
      u <- if (!is.null(p)) p$user else NULL
      lk <- if (!is.null(p) && is.data.frame(p$links)) p$links else NULL
      node <- if (!is.null(lk) && nrow(lk)) cops_or_dash(lk$node[1], "") else ""
      res <- tryCatch(
        cops_svc_users_sync(who(), cops_or_dash(u$network_id, ""),
                            node = node),
        error = function(e) list(ok = FALSE,
                                 error = list(message = conditionMessage(e))))
      shiny::showNotification(
        if (isTRUE(res$ok))
          sprintf("Identity synced — %s",
                  cops_or_dash(res$data$user$display_name %||%
                               res$data$user$network_id, "updated"))
        else cops_or_dash(res$error$message, "sync failed"),
        type = if (isTRUE(res$ok)) "message" else "error")
      refresh(refresh() + 1L)
    }, ignoreInit = TRUE)
    # --- Send Warning Email: preview → confirm → queue ----------------------
    warn_preview <- shiny::reactiveVal(NULL)
    fire_preview <- function(tpl = input$userdir_tpl,
                             inc = input$userdir_warn_inc) {
      if (!svc_guard("user:warning:send")) return()
      # Bind the preview to this profile + the exact template/incident it
      # rendered so a stale panel can never display or send another
      # user's notice, and Confirm always queues what was previewed.
      cuid <- selected()
      res <- cops_svc_warn_preview(who(), cuid, tpl, incident_id = inc)
      if (isTRUE(res$ok))
        warn_preview(list(cuid = cuid, tpl = tpl, inc = inc,
                          data = res$data$preview))
      else warn_preview(list(cuid = cuid, error = cops_or_dash(
        res$error$message, "preview failed")))
    }
    output$userdir_send_panel <- shiny::renderUI({
      pv <- warn_preview()
      if (is.null(pv) || !identical(pv$cuid, selected())) return(NULL)
      if (!is.null(pv$error))
        return(cops_ds_card("Send Warning Email",
          cops_ds_alert(pv$error, "bad")))
      prev <- pv$data
      cops_ds_card("Send Warning Email — Preview",
          tags$table(class = "table cops-table cops-kv", tags$tbody(
            kv("To", paste0(prev$recipient,
              if (isTRUE(prev$recipient_verified)) " (verified)"
              else " (UNVERIFIED)")),
            kv("Subject", prev$rendered$subject),
            kv("Sendable", if (isTRUE(prev$sendable)) "yes"
               else paste0("no — ", prev$gate_reason)))),
        shiny::tags$pre(class = "cops-pre cops-mail-preview",
                        prev$rendered$text),
        if (isTRUE(prev$sendable))
          cops_action_button(ns("userdir_send_confirm"),
            "Confirm — queue one notice", class = "btn-primary")
        else cops_ds_pill(
          paste0("Blocked: ", cops_or_dash(prev$gate_reason, "gate")), "warn"))
    })
    shiny::observeEvent(input$userdir_send_confirm, {
      if (!svc_guard("user:warning:send")) return()
      pv <- warn_preview()
      if (is.null(pv) || !identical(pv$cuid, selected()) ||
          is.null(pv$data)) return()
      res <- cops_svc_warn_send(who(), selected(), pv$tpl,
                                incident_id = pv$inc)
      warn_preview(NULL)
      if (isTRUE(res$ok)) {
        shiny::showNotification(paste0("Queued ", res$data$message_id),
                                type = "message")
        refresh(refresh() + 1)
      } else {
        shiny::showNotification(cops_or_dash(res$error$message, "send failed"),
                                type = "error")
      }
    })
  })
}

#' Template selectInput choices (id → display name + severity).
cops_user_warning_template_choices <- function() {
  tpls <- tryCatch(cops_user_warning_template_list(),
                   error = function(e) data.frame())
  if (!is.data.frame(tpls) || !nrow(tpls)) return(character(0))
  stats::setNames(tpls$template_id,
                  paste0(tpls$name, " [",
                         cops_display_labels(tolower(tpls$severity)), "]"))
}

# ---------------------------------------------------------------------------
# Warning Center
# ---------------------------------------------------------------------------

cops_user_warn_ui <- function(id) {
  ns <- shiny::NS(id)
  shiny::div(class = "cops-warncenter",
    shiny::uiOutput(ns("warn_body")))
}

cops_user_warn_server <- function(id, authenticated, session_user,
                                  session_token, session_capability_cached) {
  shiny::moduleServer(id, function(input, output, session) {
    ns <- session$ns
    who <- function() cops_or_dash(
      if (is.reactive(session_user)) session_user() else session_user, "")
    can_view <- function() session_capability_cached("user:warning:view")
    can_tpl <- function() session_capability_cached("user:warning:templates:manage")
    can_auto <- function() session_capability_cached("user:warning:auto:manage")
    can_hist <- function() session_capability_cached("user:warning:history:view")
    can_send <- function() session_capability_cached("user:warning:send")
    svc_guard <- function(capability) {
      cops_guard_capability(authenticated, who(), capability, session,
                            session_token = session_token)
    }
    refresh <- shiny::reactiveVal(0)
    editing <- shiny::reactiveVal(NULL)

    tpls_react <- shiny::reactive({
      refresh()
      res <- tryCatch(cops_svc_warn_templates(who()), error = function(e) NULL)
      if (isTRUE(res$ok)) res$data$templates else data.frame()
    })

    output$warn_body <- shiny::renderUI({
      if (!can_view())
        return(cops_ds_card("Warning Center",
          div(class = "cops-muted",
            "You do not have permission to view the warning catalog.")))
      shiny::tagList(
        cops_ds_card("Warning Email Catalog",
          shiny::uiOutput(ns("warn_catalog"))),
        shiny::uiOutput(ns("warn_editor")),
        cops_ds_card("Warning Deliveries",
          shiny::uiOutput(ns("warn_deliveries"))))
    })

    output$warn_catalog <- shiny::renderUI({
      t <- tpls_react()
      if (!is.data.frame(t) || !nrow(t))
        return(div(class = "cops-muted", "No warning templates seeded."))
      shiny::div(class = "cops-table-wrap", tabindex = "0", role = "region",
        `aria-labelledby` = ns("warn_catalog_title"),
      shiny::tags$span(id = ns("warn_catalog_title"), class = "sr-only",
                       "Warning email catalog"),
      shiny::tags$table(class = "table cops-table",
        shiny::tags$thead(shiny::tags$tr(
          shiny::tags$th("Template"), shiny::tags$th("Severity"),
          shiny::tags$th("Deduction"), shiny::tags$th("Auto Email"),
          shiny::tags$th("Version"), shiny::tags$th("Actions"))),
        shiny::tags$tbody(lapply(seq_len(nrow(t)), function(i) {
          r <- t[i, ]
          edit <- paste0("Shiny.setInputValue('", ns("warn_edit"), "','",
                         r$template_id, "',{priority:'event'});return false;")
          shiny::tags$tr(
            shiny::tags$td(tags$b(r$template_id), tags$br(),
              shiny::tags$small(class = "cops-muted", r$name)),
            shiny::tags$td(r$severity),
            shiny::tags$td(as.character(r$default_deduction)),
            shiny::tags$td(cops_humanize_id(cops_or_dash(r$auto_mode, "—"))),
            shiny::tags$td(paste0("v", r$version)),
            shiny::tags$td(shiny::tags$a(href = "#", onclick = edit, "Edit")))
        })))
      )
    })

    shiny::observeEvent(input$warn_edit, { editing(input$warn_edit) })

    output$warn_editor <- shiny::renderUI({
      tid <- editing()
      if (is.null(tid)) return(NULL)
      tpl <- cops_user_warning_template_get(tid)
      if (is.null(tpl)) return(NULL)
      cops_ds_card(paste0("Edit — ", tid),
        shiny::textInput(ns("warn_subject"), "Subject",
                         value = tpl$subject, width = "100%"),
        shiny::textAreaInput(ns("warn_body_text"), "Plaintext body",
          value = tpl$body_text, rows = 14, width = "100%"),
        shiny::textAreaInput(ns("warn_body_html"), "HTML override (blank = auto)",
          value = cops_or_dash(tpl$body_html, ""), rows = 6, width = "100%"),
        div(class = "cops-inline-form",
          shiny::selectInput(ns("warn_auto"), "Automatic Email",
            choices = c("Manual only" = "manual",
                        "Automatic" = "automatic",
                        "Observe only" = "observe"),
            selected = tpl$auto_mode),
          shiny::checkboxInput(ns("warn_manual_on"), "Manual send enabled",
            value = as.integer(tpl$manual_enabled) == 1L),
          shiny::checkboxInput(ns("warn_admin_confirm"),
            "Require admin confirmation",
            value = as.integer(tpl$require_admin_confirm) == 1L),
          cops_action_button(ns("warn_save"), "Save Template",
                              class = "btn-primary")),
        div(class = "cops-muted",
          if (!can_tpl()) "Template editing requires user:warning:templates:manage"
          else if (!can_auto())
            "Auto-mode changes require user:warning:auto:manage"
          else ""))
    })

    shiny::observeEvent(input$warn_save, {
      svc_guard("user:warning:templates:manage")
      fields <- list(
        subject = input$warn_subject,
        body_text = input$warn_body_text,
        body_html = input$warn_body_html,
        manual_enabled = isTRUE(input$warn_manual_on),
        require_admin_confirm = isTRUE(input$warn_admin_confirm))
      if (can_auto()) fields$auto_mode <- input$warn_auto
      res <- cops_svc_warn_template_save(who(), editing(), fields)
      shiny::showNotification(
        if (isTRUE(res$ok)) paste0("Saved v", res$data$template$version)
        else cops_or_dash(res$error$message, "save failed"),
        type = if (isTRUE(res$ok)) "message" else "error")
      refresh(refresh() + 1)
    })

    output$warn_deliveries <- shiny::renderUI({
      if (!can_hist())
        return(div(class = "cops-muted",
          "user:warning:history:view required for delivery history."))
      refresh()
      res <- tryCatch(cops_svc_warn_deliveries(who()), error = function(e) NULL)
      d <- if (isTRUE(res$ok)) res$data$deliveries else data.frame()
      if (!is.data.frame(d) || !nrow(d))
        return(div(class = "cops-muted", "No warning deliveries yet."))
      shiny::div(class = "cops-table-wrap", tabindex = "0", role = "region",
        `aria-labelledby` = ns("warn_deliveries_title"),
      shiny::tags$span(id = ns("warn_deliveries_title"), class = "sr-only",
                       "Warning deliveries"),
      shiny::tags$table(class = "table cops-table",
        shiny::tags$thead(shiny::tags$tr(
          shiny::tags$th("Queued"), shiny::tags$th("Recipient"),
          shiny::tags$th("Template"), shiny::tags$th("Severity"),
          shiny::tags$th("Credit"), shiny::tags$th("Origin"),
          shiny::tags$th("Notice"), shiny::tags$th("Delivery"),
          shiny::tags$th("Status/Reason"))),
        shiny::tags$tbody(lapply(seq_len(min(nrow(d), 50)), function(i) {
          r <- d[i, ]
          resend <- if (can_send() && identical(r$status, "queued")) {
            paste0("Shiny.setInputValue('", ns("warn_resend"), "','",
                   r$notice_id, "',{priority:'event'});return false;")
          }
          shiny::tags$tr(
            shiny::tags$td(r$queued_at), shiny::tags$td(r$recipient),
            shiny::tags$td(r$template_id), shiny::tags$td(r$notice_severity),
            shiny::tags$td(paste0(cops_or_dash(r$credit_before, "—"), " → ",
                                  cops_or_dash(r$credit_after, "—"))),
            shiny::tags$td(cops_humanize_id(cops_or_dash(r$origin, "—"))),
            shiny::tags$td(r$notice_id),
            shiny::tags$td(paste0(cops_humanize_id(
                cops_or_dash(r$delivery_status, r$status)),
              if (!is.na(suppressWarnings(as.integer(r$delivery_attempts))))
                paste0(" (", r$delivery_attempts, " tries)") else "")),
            shiny::tags$td(
              if (!is.null(resend) && nzchar(resend))
                shiny::tags$a(href = "#", onclick = resend, "Resend")
              else cops_or_dash(r$reason, "—")))
        })))
      )
    })

    shiny::observeEvent(input$warn_resend, {
      svc_guard("user:warning:send")
      res <- cops_svc_warn_resend(who(), input$warn_resend,
                                  "administrator resend")
      shiny::showNotification(
        if (isTRUE(res$ok)) paste0("Resent as ", res$data$notice_id)
        else cops_or_dash(res$error$message, "resend failed"),
        type = if (isTRUE(res$ok)) "message" else "error")
      refresh(refresh() + 1)
    })
  })
}
