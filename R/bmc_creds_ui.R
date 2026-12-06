# R/bmc_creds_ui.R — BMC credential status UI (agent-provisioned lane).
#
# ONE reusable component backing both surfaces that surface the root-only
# BMC credential store:
#   - Config > Infrastructure > BMC Credentials
#   - Setup Wizard > BMC access (first install)
#
# Credential MODEL: there are no operator-managed profiles.  Each node's
# agent provisions a dedicated `cops` BMC account in-band (local FreeIPMI
# `ipmi-config` over /dev/ipmi*) during install/update, generates a random
# per-node password, and reports the record inside its mTLS-bound
# heartbeat.  Management stores it in the root-only store and the OOB
# FreeIPMI lane (Power/SEL/SOL) authenticates per node with that account.
#
# This UI is intentionally READ-ONLY + VERIFY: it shows which nodes have a
# provisioned account (and legacy profile bindings still honored during
# migration) and can run the read-only `chassis power status` probe per
# node.  Secrets are write-only — never rendered, never in the API.

#' Provisioned-accounts panel — mounted standalone by the Administration
#' Center's Hardware access > BMC profiles section.
cops_bmc_creds_profiles_ui <- function() {
  cops_config_panel(
    "Provisioned BMC accounts",
    uiOutput("bmc_cred_view"),
    uiOutput("bmc_cred_verify_view"),
    subtitle = paste(
      "Per-node accounts the agents provisioned in-band (user `cops`,",
      "administrator privilege, random password). Rotates on each agent",
      "reprovision. Nodes not yet reporting show nothing here until",
      "their next install/update or service restart."))
}

#' Asset-bindings panel — mounted standalone by the Administration
#' Center's Hardware access > Bindings section.
cops_bmc_creds_bindings_ui <- function() {
  cops_config_panel(
    "Credential bindings",
    uiOutput("bmc_cred_bind_view"),
    subtitle = paste(
      "The node-credentials map. Provisioned records are direct",
      "per-node accounts; legacy entries still reference retired",
      "credential profiles and are replaced as agents report their",
      "provisioned account."))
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
    "Per-node BMC accounts provisioned in-band by each agent (FreeIPMI control plane: Power/SEL/SOL). Secrets live in the root-only store and never reach the browser.",
    icon_name = "key",
    eyebrow = "Out-of-band control plane",
    badges = tagList(
      cops_config_badge("Write-only secrets", "lock", "good"),
      cops_config_badge("Agent-provisioned", "robot", "info"),
      cops_config_badge("Atomic 0600 store", "shield-halved", "neutral")),
    body)
}

#' Server for the BMC credential UI.  `actor` is the authenticated username
#' reactive (defaults to session_user()); `authorized` gates the verify
#' action (read-only chassis power probe through the OOB lane).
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

  can_manage <- function() {
    if (is.function(authorized)) return(isTRUE(authorized()))
    actor <- cops_or_dash(session_user(), "")
    isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$bmc.creds.manage),
                    error = function(e) FALSE))
  }

  creds_data <- reactive({
    creds_tick()
    cops_bmc_creds_list(cops_or_dash(session_user(), ""),
                        setup_token = stok())
  })

  .fmt_cell <- function(x) {
    v <- cops_or_dash(x, "")
    if (!nzchar(v) || identical(v, "—")) "—" else v
  }

  output$bmc_cred_view <- renderUI({
    res <- creds_data()
    if (!isTRUE(res$ok)) {
      return(div(class = "cops-muted",
                 cops_or_dash(res$error$message, "credential store unavailable")))
    }
    d <- res$data
    rows <- lapply(d$accounts %||% list(), function(a) {
      tags$tr(
        tags$td(.fmt_cell(a$host)),
        tags$td(code(.fmt_cell(a$username))),
        tags$td(.fmt_cell(a$slot)),
        tags$td(.fmt_cell(a$channel)),
        tags$td(if (isTRUE(a$configured)) "configured" else "—"),
        tags$td(.fmt_cell(a$provisioned_at)),
        tags$td(.fmt_cell(a$updated_at)),
        tags$td(if (is.list(a$vnc) && isTRUE(a$vnc$enabled))
          .fmt_cell(a$vnc$port) else "—"))
    })
    legacy_n <- length(d$legacy_bindings %||% list())
    prov_status <- d$provision_status %||% list()
    failed <- Filter(function(s) identical(s$state, "failed"), prov_status)
    .reason_label <- function(code) {
      lbl <- c(no_inband_device = "no in-band IPMI device (/dev/ipmi*)",
               ipmi_config_missing = "ipmi-config not installed",
               enumerate_failed = "BMC user table unreadable in-band",
               no_user_slot = "no free BMC user slot (User2-16)",
               commit_failed = "commit rejected / post-commit verify failed",
               provision_error = "unexpected provisioning error")
      cops_or_dash(lbl[[code]], code)
    }
    fail_rows <- lapply(failed, function(s) {
      det <- cops_or_dash(s$detail, "")
      tags$tr(
        tags$td(.fmt_cell(s$host)),
        tags$td(.fmt_cell(.reason_label(s$reason)),
                if (nzchar(det)) tags$div(class = "cops-muted",
                                          style = "font-size:0.85em",
                                          .fmt_cell(det))),
        tags$td(code(.fmt_cell(s$reason))),
        tags$td(.fmt_cell(s$attempted_at)),
        tags$td(.fmt_cell(s$updated_at)))
    })
    tagList(
      div(class = "cops-muted cops-inv-field-caption",
          sprintf("%d provisioned account%s · store %s (%s, %s)",
                  length(rows), if (length(rows) == 1) "" else "s",
                  d$path, d$owner, d$mode)),
      if (length(rows)) {
        tags$table(class = "table table-sm cops-config-table",
          tags$thead(tags$tr(
            tags$th("Node"), tags$th("User"), tags$th("Slot"),
            tags$th("Channel"), tags$th("Secret"), tags$th("Provisioned"),
            tags$th("Updated"), tags$th("VNC"))),
          tags$tbody(rows))
      } else {
        div(class = "cops-muted",
            "No provisioned accounts yet — agents report their BMC account on the next install, update, or service restart.")
      },
      if (length(fail_rows)) tagList(
        div(class = "cops-muted cops-inv-field-caption",
            sprintf("%d node%s reported in-band provisioning FAILED — the reason is actionable (driver, tooling, slot, firmware):",
                    length(fail_rows), if (length(fail_rows) == 1) "" else "s")),
        tags$table(class = "table table-sm cops-config-table",
          tags$thead(tags$tr(
            tags$th("Node"), tags$th("Cause"), tags$th("Code"),
            tags$th("Attempted"), tags$th("Reported"))),
          tags$tbody(fail_rows))),
      if (legacy_n) div(class = "cops-muted",
        sprintf("%d node%s still resolve through a retired credential profile (visible under Bindings); they migrate automatically as agents report provisioned accounts.",
                legacy_n, if (legacy_n == 1) "" else "s")))
  })

  output$bmc_cred_bind_view <- renderUI({
    res <- creds_data()
    if (!isTRUE(res$ok)) return(NULL)
    d <- res$data
    prov <- vapply(d$accounts %||% list(), function(a)
      cops_or_dash(a$host, ""), character(1))
    legacy <- d$legacy_bindings %||% list()
    tagList(
      if (length(prov)) tagList(
        div(class = "cops-muted cops-inv-field-caption", "Provisioned (per-node account)"),
        tags$ul(class = "cops-muted", lapply(prov, function(h)
          tags$li(tags$code(h), " → ", tags$code("cops"), " (agent-provisioned)")))),
      if (length(legacy)) tagList(
        div(class = "cops-muted cops-inv-field-caption", "Legacy profile bindings (retiring)"),
        tags$ul(class = "cops-muted", lapply(names(legacy), function(h)
          tags$li(tags$code(h), " → profile ", tags$code(legacy[[h]]))))),
      if (!length(prov) && !length(legacy))
        div(class = "cops-muted", "No credential bindings recorded."))
  })

  # Read-only verify — the allowlisted chassis-power probe against one
  # node through the OOB lane.  Never mutates, never returns the password.
  observeEvent(input$bmc_cred_verify, {
    req(can_manage())
    host <- cops_or_dash(input$bmc_cred_verify_host, "")
    if (!nzchar(host)) return()
    status(list(running = TRUE, host = host))
    res <- tryCatch(
      cops_bmc_creds_test(cops_or_dash(session_user(), ""),
                          asset = host, setup_token = stok()),
      error = function(e) list(ok = FALSE,
                               error = list(message = conditionMessage(e))))
    status(list(running = FALSE, host = host, result = res))
  }, ignoreInit = TRUE)

  output$bmc_cred_verify_view <- renderUI({
    res <- creds_data()
    if (!isTRUE(res$ok) || !length(res$data$accounts %||% list()) ||
        !can_manage()) return(NULL)
    hosts <- vapply(res$data$accounts, function(a)
      cops_or_dash(a$host, ""), character(1))
    st <- status()
    tagList(
      div(class = "cops-config-control-grid",
        selectInput("bmc_cred_verify_host", "Verify node",
                    choices = hosts, width = "220px"),
        div(class = "cops-field",
            actionButton("bmc_cred_verify", "Test reachability",
                         class = "btn-default btn-sm"))),
      if (is.list(st) && nzchar(cops_or_dash(st$host, ""))) {
        if (isTRUE(st$running)) {
          div(class = "cops-muted", sprintf("Probing %s …", st$host))
        } else if (is.list(st$result)) {
          r <- st$result
          good <- isTRUE(r$ok) &&
            identical(r$data$status %||% "", "reachable")
          div(style = sprintf("color:var(--cops-%s)",
                              if (good) "good" else "bad"),
              sprintf("%s: %s", st$host,
                cops_or_dash(r$data$status %||% r$error$message, "unknown")))
        }
      })
  })
}
