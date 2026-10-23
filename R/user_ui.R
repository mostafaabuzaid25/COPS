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

cops_user_badge <- function(ok, yes = "VERIFIED", no = "UNVERIFIED") {
  if (isTRUE(ok)) cops_ds_pill(yes, "good") else cops_ds_pill(no, "warn")
}

# ---------------------------------------------------------------------------
# User Directory
# ---------------------------------------------------------------------------

cops_user_dir_ui <- function(id) {
  ns <- shiny::NS(id)
  shiny::div(class = "cops-userdir",
    shiny::uiOutput(ns("userdir_body")))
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
    can_warn_view <- function() session_capability_cached("user:warning:view")
    can_hist  <- function() session_capability_cached("user:warning:history:view")
    can_reset <- function() session_capability_cached("reputation:credit:reset")
    can_review <- function() session_capability_cached("reputation:incident:review")

    refresh <- shiny::reactiveVal(0)
    selected <- shiny::reactiveVal(NULL)
    # A parent surface (e.g. the violations table Notify action) can focus a
    # profile by pushing the canonical user id through `focus`.
    if (is.reactive(focus))
      shiny::observeEvent(focus(), {
        cuid <- cops_registry_str(focus())
        if (nzchar(cuid)) {
          refresh(refresh() + 1L)
          selected(cuid)
        }
      }, ignoreInit = TRUE)
    svc_guard <- function(capability) {
      cops_guard_capability(authenticated, who(), capability, session,
                            session_token = session_token)
    }

    users_react <- shiny::reactive({
      refresh()
      res <- tryCatch(cops_svc_users_list(who(), input$userdir_search),
                      error = function(e) NULL)
      if (isTRUE(res$ok)) res$data$users else data.frame()
    })

    output$userdir_body <- shiny::renderUI({
      if (!can_view())
        return(cops_ds_card("User Directory",
          div(class = "cops-muted",
            "You do not have permission to view HPC user profiles.")))
      shiny::tagList(
        cops_ds_card("HPC User Directory",
          div(class = "cops-inline-form",
            shiny::textInput(ns("userdir_search"), NULL,
              placeholder = "Search network id, name, or email"),
            shiny::actionButton(ns("userdir_refresh"), "Refresh",
                                icon = shiny::icon("sync")),
            if (can_manage()) shiny::tagList(
              shiny::textInput(ns("userdir_sync_name"), NULL,
                placeholder = "Sync username via node agent"),
              shiny::actionButton(ns("userdir_sync"), "Sync Identity"))),
          shiny::uiOutput(ns("userdir_table"))),
        shiny::uiOutput(ns("userdir_profile")))
    })

    output$userdir_table <- shiny::renderUI({
      u <- users_react()
      if (!is.data.frame(u) || !nrow(u))
        return(div(class = "cops-muted",
          "No canonical users yet — use Sync Identity or confirm a finding."))
      rows <- lapply(seq_len(nrow(u)), function(i) {
        r <- u[i, ]
        sel <- paste0("Shiny.setInputValue('", ns("userdir_pick"), "','",
                      r$canonical_user_id, "',{priority:'event'});return false;")
        shiny::tags$tr(
          shiny::tags$td(shiny::tags$a(href = "#", onclick = sel,
                                       r$network_id)),
          shiny::tags$td(cops_or_dash(r$display_name, "—")),
          shiny::tags$td(cops_or_dash(r$email, "—")),
          shiny::tags$td(cops_user_badge(as.integer(r$email_verified) == 1L)),
          shiny::tags$td(as.character(r$reputation_credit)),
          shiny::tags$td(cops_or_dash(r$directory_source, "—")))
      })
      shiny::tags$table(class = "table cops-table",
        shiny::tags$thead(shiny::tags$tr(
          shiny::tags$th("Network ID"), shiny::tags$th("Name"),
          shiny::tags$th("Email"), shiny::tags$th("Verified"),
          shiny::tags$th("Credit"), shiny::tags$th("Source"))),
        shiny::tags$tbody(rows))
    })

    shiny::observeEvent(input$userdir_pick, {
      selected(input$userdir_pick)
    })

    shiny::observeEvent(input$userdir_sync, {
      svc_guard("user:profile:manage")
      res <- cops_svc_users_sync(who(), input$userdir_sync_name)
      if (isTRUE(res$ok)) {
        selected(res$data$user$canonical_user_id)
        refresh(refresh() + 1)
      }
    })

    profile <- shiny::reactive({
      cuid <- selected()
      if (is.null(cuid)) return(NULL)
      res <- tryCatch(cops_svc_users_get(who(), cuid),
                      error = function(e) NULL)
      if (isTRUE(res$ok)) res$data else NULL
    })

    kv <- function(k, v) shiny::tags$tr(
      shiny::tags$th(k), shiny::tags$td(cops_or_dash(as.character(v), "—")))

    output$userdir_profile <- shiny::renderUI({
      p <- profile()
      if (is.null(p)) return(NULL)
      u <- p$user
      groups <- tryCatch(jsonlite::fromJSON(cops_or_dash(u$groups_json, "[]")),
                         error = function(e) character(0))
      clusters <- tryCatch(jsonlite::fromJSON(cops_or_dash(u$clusters_json, "[]")),
                           error = function(e) character(0))
      cat <- cops_reputation_category(u$reputation_credit)
      incidents <- p$incidents
      credits <- p$credits
      notices <- p$notices
      shiny::tagList(
        cops_ds_card(paste0("User Profile — ", cops_or_dash(u$display_name,
                                                            u$network_id)),
          div(class = "cops-usercard",
            tags$table(class = "table cops-table cops-kv",
              tags$tbody(
                kv("Network ID", u$network_id),
                kv("Canonical user", u$canonical_user_id),
                kv("Email", u$email),
                kv("Email status", if (as.integer(u$email_verified) == 1L)
                     paste0("verified (", cops_or_dash(u$email_source, ""), ")")
                     else "unverified"),
                kv("Title", u$title), kv("Department", u$department),
                kv("UID/GID", paste0(cops_or_dash(u$uid, "?"), "/",
                                     cops_or_dash(u$gid, "?"))),
                kv("Groups", paste(groups, collapse = ", ")),
                kv("Clusters", paste(clusters, collapse = ", ")),
                kv("Directory source", u$directory_source),
                kv("Last sync", u$synced_at),
                kv("Sync status", u$sync_status))),
            div(class = "cops-kpi-row",
              cops_ds_kpi("Reputation credit",
                          paste0(u$reputation_credit, " / 100")),
              cops_ds_kpi("Category", cat),
              cops_ds_kpi("Confirmed violations",
                          as.character(u$confirmed_violations))),
            div(class = "cops-inline-form",
              if (can_send()) shiny::tagList(
                shiny::selectInput(ns("userdir_tpl"), "Template",
                  choices = cops_user_warning_template_choices()),
                shiny::actionButton(ns("userdir_warn"), "Send Warning Email",
                                    class = "btn-primary"))
              else cops_ds_pill("Send disabled — user:warning:send required",
                                "muted"),
              if (can_reset()) shiny::tagList(
                shiny::textInput(ns("userdir_reset_reason"), NULL,
                  placeholder = "Reset reason (required)"),
                shiny::numericInput(ns("userdir_reset_target"), "Target",
                                    100, 0, 100),
                shiny::actionButton(ns("userdir_reset"), "Reset Credit",
                                    class = "btn-warning"))
              else cops_ds_pill(
                "Reset disabled — reputation:credit:reset required", "muted"),
              if (can_manage()) shiny::tagList(
                shiny::textInput(ns("userdir_email"), NULL,
                  placeholder = "Verify email address"),
                shiny::actionButton(ns("userdir_verify"), "Verify Email")))),
          shiny::uiOutput(ns("userdir_send_panel"))),
        cops_ds_card("Incidents",
          shiny::uiOutput(ns("userdir_incidents"))),
        cops_ds_card("Credit history",
          if (is.data.frame(credits) && nrow(credits)) {
            shiny::tags$table(class = "table cops-table",
              shiny::tags$thead(shiny::tags$tr(
                shiny::tags$th("When"), shiny::tags$th("Kind"),
                shiny::tags$th("Δ"), shiny::tags$th("Before"),
                shiny::tags$th("After"), shiny::tags$th("By"),
                shiny::tags$th("Reason"))),
              shiny::tags$tbody(lapply(seq_len(min(nrow(credits), 25)),
                function(i) {
                  r <- credits[i, ]
                  shiny::tags$tr(
                    shiny::tags$td(r$created_at), shiny::tags$td(r$kind),
                    shiny::tags$td(sprintf("%+d", as.integer(r$points))),
                    shiny::tags$td(as.character(r$credit_before)),
                    shiny::tags$td(as.character(r$credit_after)),
                    shiny::tags$td(cops_or_dash(r$actor, "system")),
                    shiny::tags$td(cops_or_dash(r$reason, "—")))})))
          } else div(class = "cops-muted", "No credit transactions.")),
        cops_ds_card("Notification history",
          if (!can_hist()) div(class = "cops-muted",
            "user:warning:history:view required to inspect notices.")
          else if (is.data.frame(notices) && nrow(notices)) {
            shiny::tags$table(class = "table cops-table",
              shiny::tags$thead(shiny::tags$tr(
                shiny::tags$th("Queued"), shiny::tags$th("Template"),
                shiny::tags$th("Severity"), shiny::tags$th("Credit"),
                shiny::tags$th("Origin"), shiny::tags$th("Status"))),
              shiny::tags$tbody(lapply(seq_len(min(nrow(notices), 25)),
                function(i) {
                  r <- notices[i, ]
                  shiny::tags$tr(
                    shiny::tags$td(r$queued_at),
                    shiny::tags$td(r$template_id),
                    shiny::tags$td(r$notice_severity),
                    shiny::tags$td(paste0(
                      cops_or_dash(r$credit_before, "—"), " → ",
                      cops_or_dash(r$credit_after, "—"))),
                    shiny::tags$td(r$origin),
                    shiny::tags$td(r$status))})))
          } else div(class = "cops-muted", "No notices yet.")))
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
            shiny::tags$td(r$severity), shiny::tags$td(r$status),
            shiny::tags$td(cops_or_dash(r$policy_name, r$policy_id)),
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
      reason <- trimws(cops_or_dash(input$userdir_reset_reason, ""))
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
    shiny::observeEvent(input$userdir_verify, {
      svc_guard("user:profile:manage")
      cops_svc_users_verify_email(who(), selected(), input$userdir_email,
                                  verified = TRUE)
      refresh(refresh() + 1)
    })

    # --- Send Warning Email: preview → confirm → queue ----------------------
    warn_preview <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$userdir_warn, {
      svc_guard("user:warning:send")
      res <- cops_svc_warn_preview(who(), selected(), input$userdir_tpl)
      if (isTRUE(res$ok)) warn_preview(res$data$preview)
      else warn_preview(list(error = cops_or_dash(res$error$message,
                                                  "preview failed")))
    })
    output$userdir_send_panel <- shiny::renderUI({
      pv <- warn_preview()
      if (is.null(pv)) return(NULL)
      if (!is.null(pv$error))
        return(cops_ds_card("Send Warning Email",
          div(class = "cops-alert cops-alert-danger", pv$error)))
      cops_ds_card("Send Warning Email — Preview",
        div(class = "cops-kv",
          tags$table(class = "table cops-table", tags$tbody(
            kv("To", paste0(pv$recipient,
              if (isTRUE(pv$recipient_verified)) " (verified)"
              else " (UNVERIFIED)")),
            kv("Subject", pv$rendered$subject),
            kv("Sendable", if (isTRUE(pv$sendable)) "yes"
               else paste0("no — ", pv$gate_reason))))),
        shiny::tags$pre(class = "cops-mail-preview",
                        pv$rendered$text),
        if (isTRUE(pv$sendable))
          shiny::actionButton(ns("userdir_send_confirm"),
            "Confirm — queue one notice", class = "btn-primary")
        else cops_ds_pill(
          paste0("Blocked: ", cops_or_dash(pv$gate_reason, "gate")), "warn"))
    })
    shiny::observeEvent(input$userdir_send_confirm, {
      svc_guard("user:warning:send")
      res <- cops_svc_warn_send(who(), selected(), input$userdir_tpl)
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
                  paste0(tpls$name, " [", tpls$severity, "]"))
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
            shiny::tags$td(r$auto_mode),
            shiny::tags$td(paste0("v", r$version)),
            shiny::tags$td(shiny::tags$a(href = "#", onclick = edit, "Edit")))
        })))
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
          shiny::actionButton(ns("warn_save"), "Save Template",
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
            shiny::tags$td(r$origin),
            shiny::tags$td(r$notice_id),
            shiny::tags$td(paste0(cops_or_dash(r$delivery_status, r$status),
              if (!is.na(suppressWarnings(as.integer(r$delivery_attempts))))
                paste0(" (", r$delivery_attempts, " tries)") else "")),
            shiny::tags$td(
              if (!is.null(resend) && nzchar(resend))
                shiny::tags$a(href = "#", onclick = resend, "Resend")
              else cops_or_dash(r$reason, "—")))
        })))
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
