# R/backup_ui.R — Config > Backup & Restore admin surface.
#
# Displays the backups recorded under the backup root
# (bin/cops-deployment-backup writes <root>/<id>/backup-report.json) and
# offers CREATE / VERIFY / DOWNLOAD MANIFEST.  All backend work flows
# through the API command surface (backup-list / backup-create /
# backup-verify — perm backup.manage); the UI never touches backup files
# directly.  Restore is intentionally NOT a button: it is the root-only,
# confirmation-gated bin/cops-uninstall / reinstall workflow.

#' Backup & Restore panel — lists backup reports with verification status.
cops_backup_ui <- function() {
  cops_config_panel(
    "Deployment backups",
    subtitle = paste("Verified, root-only rollback archives created by",
                     "bin/cops-deployment-backup. Restore is performed by the",
                     "operator via the confirmation-gated uninstall/reinstall",
                     "workflow — never from the browser."),
    icon_name = "box-archive",
    uiOutput("cops_backup_status"),
    uiOutput("cops_backup_table"),
    div(class = "cops-config-panel-footer",
      cops_action_button("cops_backup_refresh", "Refresh",
                   icon = icon("sync"), class = "btn btn-sm btn-default"),
      cops_action_button("cops_backup_create", "Create backup",
                         icon = icon("plus"), class = "btn btn-sm btn-primary"))
  )
}

#' Server side of the Backup & Restore panel.
cops_backup_server <- function(input, output, session,
                               session_user = reactive(""),
                               authorized = function() FALSE) {
  refresh <- reactiveVal(0L)

  backups <- reactive({
    refresh()
    res <- tryCatch(cops_call("backup-list",
                              actor = cops_or_dash(session_user(), "ui")),
                    error = function(e) NULL)
    if (is.null(res) || !isTRUE(res$ok)) return(NULL)
    res$data
  })

  # Admin Center readiness card — mounts only when the flag-ON body is
  # present; NULL output is a no-op on the legacy surface.
  output$cops_backup_readiness <- renderUI({
    cops_admin_backup_readiness(backups(), isTRUE(authorized()))
  })

  output$cops_backup_status <- renderUI({
    if (!isTRUE(authorized())) {
      return(div(class = "cops-banner cops-banner-warn",
                 "Backup administration requires the backup:manage capability."))
    }
    NULL
  })

  output$cops_backup_table <- renderUI({
    b <- backups()
    if (is.null(b)) {
      return(div(class = "cops-muted",
                 "Could not read the backup root (backend unreachable or",
                 " permission denied)."))
    }
    items <- b$backups %||% list()
    if (!length(items)) {
      return(div(class = "cops-muted",
                 sprintf("No backups under %s — create one before any reset.",
                         cops_or_dash(b$root, "/var/backups/cops"))))
    }
    rows <- lapply(items, function(r) {
      bid <- cops_or_dash(r$backup_id, "?")
      ready <- isTRUE(r$rollback_ready)
      tags$tr(
        tags$td(bid),
        tags$td(cops_or_dash(r$created_at, "—")),
        tags$td(cops_or_dash(r$git_commit, "—")),
        tags$td(sprintf("%d files", length(r$files %||% list()))),
        tags$td(if (ready)
          span(class = "cops-pill cops-pill-good", "ROLLBACK READY")
        else
          span(class = "cops-pill cops-pill-bad", "NOT VERIFIED")),
        tags$td(
          cops_action_button(paste0("cops_backup_verify__", bid), "Verify",
                       class = "btn btn-xs btn-default"),
          downloadButton(paste0("cops_backup_manifest__", bid), "Manifest",
                         class = "btn btn-xs btn-default"))
      )
    })
    tagList(
      div(class = "cops-muted",
          sprintf("Backup root: %s", cops_or_dash(b$root, "/var/backups/cops"))),
      tags$table(class = "cops-table",
        tags$thead(tags$tr(
          tags$th("Backup ID"), tags$th("Created"), tags$th("Git commit"),
          tags$th("Content"), tags$th("Validation"), tags$th("Actions"))),
        tags$tbody(rows)))
  })

  observeEvent(input$cops_backup_refresh, refresh(refresh() + 1L),
               ignoreInit = TRUE)

  observeEvent(input$cops_backup_create, {
    if (!isTRUE(authorized())) return()
    res <- tryCatch(cops_call("backup-create",
                              actor = cops_or_dash(session_user(), "ui"),
                              timeout = 600),
                    error = function(e) NULL)
    if (is.null(res) || !isTRUE(res$ok)) {
      showNotification(paste("Backup failed:",
                             cops_or_dash(res$error$message, "backend error")),
                       type = "error", duration = 10)
    } else {
      showNotification(sprintf("Backup %s verified and rollback-ready",
                               cops_or_dash(res$data$backup_id, "")),
                       type = "message", duration = 8)
    }
    refresh(refresh() + 1L)
  }, ignoreInit = TRUE)

  # Per-row Verify buttons register ONCE per input id — without this guard
  # every backups() refresh stacked another once=FALSE observer on the same
  # id, so one click fired backup-verify N times (N = refresh count).
  .obs_seen <- new.env(parent = emptyenv())
  observe({
    b <- backups()
    if (is.null(b)) return()
    for (r in (b$backups %||% list())) {
      bid <- cops_or_dash(r$backup_id, "")
      btn <- paste0("cops_backup_verify__", bid)
      if (isTRUE(.obs_seen[[btn]])) next
      .obs_seen[[btn]] <- TRUE
      local({
        id <- bid; nm <- btn
        observeEvent(input[[nm]], {
          if (!isTRUE(authorized())) return()
          res <- tryCatch(cops_call("backup-verify",
                                    payload = list(backup_id = id),
                                    actor = cops_or_dash(session_user(), "ui")),
                          error = function(e) NULL)
          if (is.null(res) || !isTRUE(res$ok)) {
            showNotification(paste("Verify failed:",
                                   cops_or_dash(res$error$message,
                                                "backend error")),
                             type = "error", duration = 8)
          } else if (isTRUE(res$data$verified)) {
            showNotification(sprintf("Backup %s: manifest verified", id),
                             type = "message", duration = 5)
          } else {
            showNotification(sprintf("Backup %s: verification FAILED", id),
                             type = "error", duration = 8)
          }
          refresh(refresh() + 1L)
        }, ignoreInit = TRUE, once = FALSE)
      })
    }
  })

  # Per-row manifest downloads: register one handler per backup id — once.
  observe({
    b <- backups()
    if (is.null(b)) return()
    for (r in (b$backups %||% list())) {
      bid <- cops_or_dash(r$backup_id, "")
      nm <- paste0("cops_backup_manifest__", bid)
      if (isTRUE(.obs_seen[[nm]])) next
      .obs_seen[[nm]] <- TRUE
      local({
        id <- bid; h <- nm
        output[[h]] <- downloadHandler(
          filename = function() paste0(id, "-backup-report.json"),
          content = function(file) {
            res <- tryCatch(cops_call("backup-verify",
                                      payload = list(backup_id = id),
                                      actor = cops_or_dash(session_user(), "ui")),
                            error = function(e) NULL)
            writeLines(jsonlite::toJSON(
              if (!is.null(res) && isTRUE(res$ok)) res$data else res,
              auto_unbox = TRUE, pretty = TRUE), file)
          },
          contentType = "application/json")
      })
    }
  })
}
