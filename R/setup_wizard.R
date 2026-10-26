# R/setup_wizard.R — first-run setup wizard (Shiny UI + server).
#
# Rendered INSTEAD of the login page when cops_setup_required() is TRUE
# (R/setup_state.R).  Access is gated by the one-time setup token generated
# by bin/cops-first-install (or bin/cops-setup reopen); the wizard never
# sees a user session and never exposes stored secrets.
#
# Each section writes through the same services/files the normal admin UI
# uses — no parallel implementation.  The administrator bootstrap flows
# through the API (auth-setup-bootstrap, credentialed by the setup token)
# so the unprivileged UI process never writes the authorization DB.

#' The 9 wizard sections (spec V) — order is fixed.
COPS_SETUP_SECTIONS <- c(
  "Site identity", "Management hostname/IP",
  "Administrator bootstrap", "Rack inventory import", "SNMP credentials",
  "BMC credential profiles", "Cluster/Slurm definitions",
  "Email/notifications", "Final validation")

#' Wizard shell — rendered instead of the login page while the deployment
#' is incomplete.
cops_setup_wizard_ui <- function() {
  div(id = "setup_wizard_root", class = "cops-setup-wizard",
    div(class = "cops-config-workspace",
      div(class = "cops-config-hero",
        div(class = "cops-config-hero-copy",
          div(class = "cops-config-eyebrow", "First-time setup"),
          tags$h2("COPS Setup Wizard"),
          tags$p("Complete the initial deployment configuration. The wizard ",
                 "closes permanently when finished — reopening requires the ",
                 "root-only cops-setup maintenance command.")
        )
      ),
      uiOutput("setup_step_ui")
    )
  )
}

# --- section savers -----------------------------------------------------------
# Each helper returns list(ok=TRUE) or cops_error().  They write real
# config through the same services the admin UI uses; an empty section is
# skipped honestly rather than fabricating configuration.

#' Merge keys into config/site.yml (preserves unknown keys).
cops_setup_site_write <- function(kv) {
  kv <- Filter(function(x) nzchar(cops_or_dash(x, "")), kv)
  if (!length(kv)) return(list(ok = TRUE, skipped = TRUE))
  path <- tryCatch(cops_site_config_path(), error = function(e) "")
  if (!nzchar(cops_or_dash(path, ""))) {
    return(cops_error("io_error", "cannot locate site.yml"))
  }
  cfg <- tryCatch(yaml::read_yaml(path), error = function(e) NULL)
  if (!is.list(cfg)) cfg <- list()
  for (k in names(kv)) cfg[[k]] <- as.character(kv[[k]])
  wr <- tryCatch({
    yaml::write_yaml(cfg, path)
    TRUE
  }, error = function(e) conditionMessage(e))
  if (!isTRUE(wr)) return(cops_error("io_error", wr))
  tryCatch(cops_audit_log("setup_site_write", actor = "setup-wizard",
                          result = "ok", reason = paste(names(kv), collapse = ","),
                          email = FALSE), error = function(e) NULL)
  list(ok = TRUE)
}

#' First administrator bootstrap via the API — credentialed by the setup
#' token, creates the account as ALLOWED with the wildcard capability set
#' and issues an initial temporary password (forced change at first
#' sign-in).  The temp password is returned once to the token-holding
#' operator and never logged.
cops_setup_admin_bootstrap <- function(username, setup_token) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(cops_error("invalid_request", "invalid username"))
  res <- tryCatch(
    cops_call("auth-setup-bootstrap",
              payload = list(setup_token = setup_token, username = u)),
    error = function(e) cops_error("backend_unreachable", conditionMessage(e)))
  res
}

#' Apply an inventory import result: KEEP/REPAIR rows are written to
#' racks.csv (via cops_inventory_write, which subsets to canonical columns);
#' QUARANTINE rows are preserved in a sidecar report — never guessed,
#' never silently dropped.
cops_setup_inventory_apply <- function(import_result) {
  if (is.null(import_result) || is.null(import_result$frame) ||
      !nrow(import_result$frame)) {
    return(list(ok = TRUE, skipped = TRUE))
  }
  path <- tryCatch(cops_site()$racks_file, error = function(e) "")
  if (!nzchar(cops_or_dash(path, ""))) path <- file.path("config", "racks.csv")
  res <- tryCatch(cops_inventory_mutate(path,
                    function(f) import_result$frame,
                    actor = "setup-wizard", op = "inventory_import",
                    create_infra = TRUE),
                  error = function(e) list(ok = FALSE,
                                           error = conditionMessage(e)))
  if (!isTRUE(res$ok))
    return(cops_error("io_error",
                      cops_or_dash(res$error, "cannot write inventory")))
  rep <- import_result$report
  quarantined <- rep[rep$action == "QUARANTINE", , drop = FALSE]
  if (nrow(quarantined)) {
    qf <- paste0(path, ".quarantined.csv")
    tryCatch(write.csv(quarantined, qf, row.names = FALSE),
             error = function(e) NULL)
  }
  tryCatch(cops_audit_log("setup_inventory_import", actor = "setup-wizard",
                          result = "ok",
                          reason = sprintf("%d rows written, %d quarantined",
                                           nrow(import_result$frame),
                                           nrow(quarantined)),
                          email = FALSE), error = function(e) NULL)
  list(ok = TRUE)
}

#' Write an SNMP credential entry into the root-only credential store
#' (0600, atomic).  Empty input skips the section.
cops_setup_snmp_save <- function(ref, version, secret) {
  ref <- trimws(cops_or_dash(ref, ""))
  secret <- cops_or_dash(secret, "")
  if (!nzchar(ref) && !nzchar(secret)) return(list(ok = TRUE, skipped = TRUE))
  if (!grepl("^[A-Za-z0-9._-]{1,64}$", ref)) {
    return(cops_error("invalid_request", "invalid credential reference"))
  }
  if (!nzchar(secret)) {
    return(cops_error("invalid_request", "a credential secret is required"))
  }
  path <- tryCatch(cops_site()$snmp_creds_file, error = function(e) "")
  if (!nzchar(cops_or_dash(path, ""))) {
    path <- "/etc/cops-hpc-ops/snmp_creds.json"
  }
  store <- list(credentials = list())
  if (file.exists(path)) {
    store <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
                      error = function(e) NULL)
    if (is.null(store) || is.null(store$credentials)) {
      return(cops_error("io_error", "SNMP credential store is unreadable"))
    }
  }
  store$credentials[[ref]] <- list(
    version = as.character(version)[1L] %||% "2c",
    community = if (identical(as.character(version)[1L], "3")) "" else secret,
    user = if (identical(as.character(version)[1L], "3")) "" else "",
    sec_level = "", auth_proto = "",
    auth_passphrase = if (identical(as.character(version)[1L], "3")) secret else "",
    priv_proto = "", priv_passphrase = "")
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = ".snmp_creds.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(jsonlite::toJSON(store, auto_unbox = TRUE, pretty = TRUE), tmp)
  if (!isTRUE(tryCatch(Sys.chmod(tmp, "0600"), error = function(e) FALSE)) ||
      !file.rename(tmp, path)) {
    return(cops_error("io_error", "cannot write SNMP credential store"))
  }
  tryCatch(cops_audit_log("setup_snmp_cred", actor = "setup-wizard",
                          target = ref, result = "ok", email = FALSE),
           error = function(e) NULL)
  list(ok = TRUE)
}

#' Append a Slurm cluster definition to clusters.json.
cops_setup_cluster_save <- function(name, nodes) {
  name <- trimws(cops_or_dash(name, ""))
  nodes <- trimws(cops_or_dash(nodes, ""))
  if (!nzchar(name) && !nzchar(nodes)) return(list(ok = TRUE, skipped = TRUE))
  if (!grepl("^[A-Za-z0-9._-]{1,64}$", name)) {
    return(cops_error("invalid_request", "invalid cluster name"))
  }
  cfg <- tryCatch(cops_load_clusters(), error = function(e) NULL)
  if (is.null(cfg)) return(cops_error("io_error", "cannot load clusters config"))
  exists <- any(vapply(cfg$clusters %||% list(), function(c)
    identical(tolower(cops_or_dash(c$name, "")), tolower(name)), logical(1)))
  if (exists) {
    return(cops_error("invalid_request",
                      sprintf("cluster '%s' already exists", name)))
  }
  cfg$clusters <- c(cfg$clusters %||% list(), list(list(
    name = name, public_name = name, head_node = "",
    login_node = "", nodes = nodes, kind = "slurm")))
  if (!isTRUE(tryCatch(cops_save_clusters(cfg), error = function(e) FALSE))) {
    return(cops_error("io_error", "cannot save clusters config"))
  }
  tryCatch(cops_audit_log("setup_cluster_save", actor = "setup-wizard",
                          target = name, result = "ok", email = FALSE),
           error = function(e) NULL)
  list(ok = TRUE)
}

#' Store SMTP/notification settings in site.yml keys used by the
#' notification subsystem.
cops_setup_notify_save <- function(smtp, alert_to) {
  kv <- list()
  if (nzchar(trimws(cops_or_dash(smtp, "")))) kv$smtp_host <- trimws(smtp)
  if (nzchar(trimws(cops_or_dash(alert_to, "")))) kv$admin_email <- trimws(alert_to)
  if (!length(kv)) return(list(ok = TRUE, skipped = TRUE))
  cops_setup_site_write(kv)
}

#' Wizard server.  Sections write through real services; the BMC credential
#' panel is the SAME component as Config > Infrastructure > BMC Credentials.
cops_setup_wizard_server <- function(input, output, session,
                                     session_user = reactive("setup"),
                                     session_token = reactive("")) {
  step <- reactiveVal(0L)   # 0 = token gate
  unlocked <- reactiveVal(FALSE)
  setup_tok <- reactiveVal("")
  status <- reactiveVal(NULL)
  inv_report <- reactiveVal(NULL)
  admin_cred <- reactiveVal(NULL)

  # Shared credential component — during setup there is no authenticated
  # user; authorization is the validated setup token, and every write is
  # additionally gated by the service's own permission path being bypassed
  # ONLY while cops_setup_required() holds (see cops_bmc_creds_server's
  # authorized callback below).
  cops_bmc_creds_server(input, output, session,
    session_user = session_user,
    session_token = session_token,
    authorized = function() isTRUE(unlocked()) && cops_setup_required(),
    setup_token = setup_tok)

  observeEvent(input$setup_token_submit, {
    if (cops_setup_token_valid(input$setup_token)) {
      unlocked(TRUE)
      setup_tok(input$setup_token)
      step(1L)
    } else {
      status(list(ok = FALSE, message = "Invalid setup token"))
    }
  })

  output$setup_step_ui <- renderUI({
    if (!isTRUE(unlocked())) {
      return(cops_config_panel(
        "Setup token",
        subtitle = "Enter the one-time setup token printed by bin/cops-first-install.",
        icon_name = "lock",
        div(class = "cops-config-control-grid",
          passwordInput("setup_token", "Setup token", width = "320px"),
          div(class = "cops-config-panel-footer",
            cops_action_button("setup_token_submit", "Continue",
                         class = "btn btn-sm btn-primary"))),
        if (!is.null(status()))
          div(class = "cops-banner cops-banner-warn", status()$message)))
    }
    s <- step()
    sec <- COPS_SETUP_SECTIONS[s]
    body <- switch(s,
      # 1 — Site identity
      tagList(
        textInput("setup_site_name", "Site name", width = "320px"),
        textInput("setup_site_desc", "Description (optional)", width = "420px")),
      # 2 — Management hostname/IP
      tagList(
        textInput("setup_mgmt", "Management hostname", width = "320px"),
        textInput("setup_mgmt_ip", "Management IP", width = "220px")),
      # 3 — Administrator bootstrap — issues the temporary credential in
      # place (the step does NOT advance on create: the operator must see
      # the one-time password before continuing).
      tagList(
        textInput("setup_admin_user", "Administrator username", width = "260px"),
        p(class = "cops-muted",
          "A temporary credential is issued once and must be changed at first sign-in."),
        cops_action_button("setup_admin_create", "Create Administrator",
                     class = "btn btn-sm btn-default"),
        uiOutput("setup_admin_result")),
      # 4 — Rack inventory import
      tagList(
        textAreaInput("setup_inv_csv",
                      "Paste inventory CSV (normalized + repaired; ambiguous rows are quarantined, never guessed)",
                      rows = 8, width = "100%"),
        cops_action_button("setup_inv_preview", "Preview Import",
                     class = "btn btn-sm btn-default"),
        uiOutput("setup_inv_preview_ui")),
      # 5 — SNMP credentials
      tagList(
        textInput("setup_snmp_ref", "Credential reference", width = "220px"),
        selectInput("setup_snmp_version", "SNMP version",
                    choices = c("2c", "3"), width = "120px"),
        passwordInput("setup_snmp_secret", "Community / secret (write-only)",
                      width = "320px"),
        p(class = "cops-muted",
          "Stored in the root-only SNMP credential store — never shown again.")),
      # 6 — BMC credential profiles (shared component)
      cops_bmc_creds_ui(wrap = FALSE),
      # 7 — Cluster/Slurm definitions
      tagList(
        textInput("setup_slurm_cluster", "Cluster name", width = "260px"),
        textInput("setup_slurm_nodes", "Node expression (e.g. compt[1-10])",
                  width = "320px")),
      # 8 — Email/notifications
      tagList(
        textInput("setup_smtp", "SMTP relay host (optional)", width = "320px"),
        textInput("setup_alert_to", "Alert recipient (optional)",
                  width = "320px")),
      # 9 — Final validation
      tagList(
        p("Review and finish. Setup closes permanently after completion."),
        uiOutput("setup_summary_ui")))

    tagList(
      div(class = "cops-config-panel",
        div(class = "cops-config-panel-head",
          div(class = "cops-config-panel-title",
            tags$h3(sprintf("Step %d of %d — %s", s,
                            length(COPS_SETUP_SECTIONS), sec)))),
        div(class = "cops-config-panel-body", body)),
      div(class = "cops-config-panel-footer",
        if (s > 1L) actionButton("setup_back", "Back",
                                 class = "btn btn-sm btn-default"),
        if (s < length(COPS_SETUP_SECTIONS))
          cops_action_button("setup_next", "Save & Continue",
                       class = "btn btn-sm btn-primary")
        else
          cops_action_button("setup_finish", "Complete Setup",
                       class = "btn btn-sm btn-success")),
      if (!is.null(status()))
        div(class = paste("cops-banner",
                          if (isTRUE(status()$ok)) "cops-banner-success"
                          else "cops-banner-warn"), status()$message))
  })

  output$setup_admin_result <- renderUI({
    cred <- admin_cred()
    if (is.null(cred)) return(NULL)
    div(class = "cops-banner cops-banner-success",
        sprintf("Administrator '%s' created. Temporary password: %s",
                cred$username, cred$temporary_password),
        tags$br(),
        span(class = "cops-muted",
             "Shown once — the admin is forced to set a new password at first sign-in."))
  })

  # The bootstrap call is a full API -> collector round-trip — run it
  # through the async background-job path so the Shiny event loop is never
  # blocked, then poll for the framed envelope.
  admin_job <- reactiveVal(NULL)

  observeEvent(input$setup_admin_create, {
    u <- cops_or_dash(input$setup_admin_user, "")
    if (!nzchar(u)) {
      status(list(ok = FALSE, message = "Enter the administrator username"))
      return()
    }
    job <- cops_api_async_start("auth-setup-bootstrap", character(0),
                                "setup-admin", timeout = 120, actor = "setup",
                                payload = list(setup_token = setup_tok(),
                                               username = u))
    if (is.null(job)) {
      status(list(ok = FALSE,
                  message = "backend unreachable — could not start bootstrap"))
      return()
    }
    admin_job(job)
    status(list(ok = TRUE, message = "Creating administrator…"))
    # Busy-contract correlation: the request control stays disabled until
    # the bootstrap job's terminal transition below — never a client timer.
    cops_send_action_state(session, "setup_admin_create", "busy")
  })

  observe({
    job <- admin_job()
    req(job)
    invalidateLater(500)
    check <- cops_sel_async_check(job)
    if (isTRUE(check$running)) return()
    admin_job(NULL)
    res <- cops_sel_async_parse(check)
    cops_send_action_state(session, "setup_admin_create",
                           if (isTRUE(res$ok)) "done" else "failed",
                           message = cops_or_dash(res$error$message, ""))
    if (isTRUE(res$ok)) {
      admin_cred(res$data)
      status(list(ok = TRUE, message = "Administrator created"))
    } else {
      status(list(ok = FALSE,
                  message = cops_or_dash(res$error$message, "bootstrap failed")))
    }
  })

  observeEvent(input$setup_back, {
    status(NULL)
    step(max(1L, step() - 1L))
  })

  observeEvent(input$setup_next, {
    s <- step()
    res <- switch(s,
      cops_setup_site_write(list(
        site_name = cops_or_dash(input$setup_site_name, ""),
        site_desc = cops_or_dash(input$setup_site_desc, ""))),
      cops_setup_site_write(list(
        mgmt = cops_or_dash(input$setup_mgmt, ""),
        fnd = cops_or_dash(input$setup_mgmt_ip, ""))),
      if (is.null(admin_cred()))
        list(ok = FALSE, error = list(
          message = "Create the administrator account before continuing"))
      else list(ok = TRUE),
      cops_setup_inventory_apply(inv_report()),
      cops_setup_snmp_save(
        cops_or_dash(input$setup_snmp_ref, ""),
        cops_or_dash(input$setup_snmp_version, "2c"),
        cops_or_dash(input$setup_snmp_secret, "")),
      list(ok = TRUE),   # BMC creds — saved inline by the shared component
      cops_setup_cluster_save(
        cops_or_dash(input$setup_slurm_cluster, ""),
        cops_or_dash(input$setup_slurm_nodes, "")),
      cops_setup_notify_save(
        cops_or_dash(input$setup_smtp, ""),
        cops_or_dash(input$setup_alert_to, "")),
      list(ok = TRUE))
    if (!isTRUE(res$ok)) {
      status(list(ok = FALSE,
                  message = cops_or_dash(res$error$message %||% res$message,
                                         "save failed")))
      return()
    }
    status(list(ok = TRUE,
                message = sprintf("Step %d %s", s,
                                  if (isTRUE(res$skipped)) "skipped" else "saved")))
    step(s + 1L)
  })

  observeEvent(input$setup_inv_preview, {
    txt <- cops_or_dash(input$setup_inv_csv, "")
    res <- cops_inventory_import(strsplit(txt, "\n", fixed = TRUE)[[1]])
    inv_report(res)
  })

  output$setup_inv_preview_ui <- renderUI({
    rep <- inv_report()
    if (is.null(rep)) return(NULL)
    div(class = "cops-muted",
        sprintf("%d keep/repair, %d quarantined (never written), %d dropped",
                sum(rep$report$action %in% c("KEEP", "REPAIR")),
                sum(rep$report$action == "QUARANTINE"),
                sum(rep$report$action == "DROP-EMPTY")))
  })

  output$setup_summary_ui <- renderUI({
    inv <- tryCatch(cops_read_inventory(), error = function(e) NULL)
    n <- if (is.null(inv) || !is.data.frame(inv)) 0L else nrow(inv)
    st <- cops_setup_state()
    creds <- tryCatch(cops_bmc_creds_list("setup", setup_token = setup_tok()),
                      error = function(e) NULL)
    div(class = "cops-control-grid",
      cops_kv("Site", cops_or_dash(st$site_name, "—")),
      cops_kv("Management", cops_or_dash(st$mgmt, "—")),
      cops_kv("Inventory", sprintf("%d assets", n)),
      cops_kv("BMC profiles",
              if (isTRUE(creds$ok)) as.character(length(creds$data$profiles))
              else "0"))
  })

  observeEvent(input$setup_finish, {
    ok <- cops_setup_complete(actor = "setup-wizard")
    status(list(ok = ok,
                message = if (ok) "Setup complete — sign in to continue."
                          else "could not write setup state"))
    if (ok) {
      session$sendCustomMessage("cops_reload", list())
    }
  })
}
