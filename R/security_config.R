# =============================================================================
# security_config.R — COPS frontend access-control configuration panel
# =============================================================================
#
# Reads /etc/cops/security.yml and writes Apache/nginx include files on the
# COPS_FND host so operators can set allowed subnets and the internal proxy port
# from Config > Security without editing the frontend by hand.
#
# No secrets are stored here.

#' Path to the live frontend security configuration.
cops_security_config_path <- function() {
  file.path(Sys.getenv("COPS_SECURITY_CONFIG", "/etc/cops/security.yml"))
}

#' Default security settings; derived from cops_site() when possible.
cops_security_defaults <- function() {
  site <- tryCatch(cops_site(), error = function(e) list())
  fnd <- if (!is.null(site$fnd) && nzchar(as.character(site$fnd[1]))) as.character(site$fnd[1]) else "cops"
  list(
    fnd = fnd,
    fnd_user = "root",
    # Vendor-neutral fallback: loopback + RFC1918 supersets only.  Site-
    # specific ranges belong in /etc/cops/security.yml (the admin Security
    # page writes it), never hardcoded per institution.
    allowed_subnets = c(
      "127.0.0.1",
      "10.0.0.0/8",
      "172.16.0.0/12",
      "192.168.0.0/16"
    ),
    internal_proxy_port = 3838L,
    apache_vhost = "/etc/apache2/sites-enabled/cops.conf",
    nginx_vhost = "/etc/nginx/sites-enabled/ksl-hpc",
    frontend_includes = list(
      apache = "/etc/cops/apache-allow.inc",
      nginx_listen = "/etc/cops/nginx-listen.inc"
    ),
    reload_commands = c("systemctl reload apache2", "systemctl reload nginx")
  )
}

#' Load the frontend security configuration.
cops_security_config <- function() {
  path <- cops_security_config_path()
  defaults <- cops_security_defaults()
  if (!file.exists(path)) return(defaults)
  tryCatch({
    cfg <- yaml::read_yaml(path)
    if (!is.list(cfg) || length(cfg) == 0) cfg <- list()
    for (nm in names(defaults)) {
      if (is.null(cfg[[nm]])) cfg[[nm]] <- defaults[[nm]]
    }
    cfg
  }, error = function(e) {
    warning("Failed to load ", path, ": ", conditionMessage(e))
    defaults
  })
}

#' Save the security configuration to /etc/cops/security.yml.
cops_security_save_config <- function(cfg) {
  path <- cops_security_config_path()
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  yaml::write_yaml(cfg, path)
  Sys.chmod(path, mode = "0600")
  invisible(cfg)
}

#' Validate a vector of CIDR strings and return the trimmed, valid set.
cops_security_validate_cidrs <- function(subnets) {
  if (is.null(subnets) || length(subnets) == 0) return(character(0))
  out <- character(0)
  bad <- character(0)
  for (s in subnets) {
    s <- trimws(as.character(s))
    if (!nzchar(s)) next
    ok <- tryCatch({
      if (grepl("/", s, fixed = TRUE)) {
        ipaddress::ip_network(s, strict = FALSE)
      } else {
        ipaddress::ip_address(s)
      }
      TRUE
    }, error = function(e) FALSE)
    if (ok) {
      out <- c(out, s)
    } else {
      bad <- c(bad, s)
    }
  }
  if (length(bad) > 0) {
    stop("Invalid CIDR(s): ", paste(bad, collapse = ", "))
  }
  out
}

#' Generate the Apache <Location/> access-control block.
cops_security_apache_allow_inc <- function(cfg) {
  subnets <- cfg$allowed_subnets
  if (is.null(subnets) || length(subnets) == 0) subnets <- "127.0.0.1"
  lines <- c("<Location />", "  <RequireAny>")
  for (s in subnets) {
    lines <- c(lines, paste0("    Require ip ", s))
  }
  c(lines, "  </RequireAny>", "</Location>")
}

#' Generate the nginx listen directive for the internal proxy.
cops_security_nginx_listen_inc <- function(cfg) {
  port <- as.integer(cfg$internal_proxy_port)
  if (is.na(port) || port <= 0L || port > 65535L) port <- 3838L
  sprintf("listen 127.0.0.1:%d;", port)
}

#' Run a command from PATH using the safe process runner.
#'
#' `cops_safe_process_run` requires an absolute executable path. This helper
#' resolves `cmd` with Sys.which and then delegates to it.
cops_security_run <- function(cmd, args = character(0), timeout = 10) {
  path <- Sys.which(cmd)
  if (!is.character(path) || length(path) != 1 || !nzchar(path)) {
    return(list(status = 1, stdout = "", stderr = paste("command not found:", cmd)))
  }
  cops_safe_process_run(path, args, timeout)
}

#' Apply cfg to the frontend via ssh/scp and reload the frontend.
cops_security_apply <- function(cfg) {
  cfg <- cops_security_save_config(cfg)
  subnets <- cops_security_validate_cidrs(cfg$allowed_subnets)
  cfg$allowed_subnets <- subnets

  remote <- paste0(cfg$fnd_user, "@", cfg$fnd)
  ssh_opts <- c("-o", "BatchMode=yes", "-o", "ConnectTimeout=5")

  tmp <- tempfile("cops-security-")
  on.exit(unlink(tmp, recursive = TRUE), add = TRUE)
  dir.create(tmp, showWarnings = FALSE, recursive = TRUE)

  apache_local <- file.path(tmp, "apache-allow.inc")
  nginx_local <- file.path(tmp, "nginx-listen.inc")
  writeLines(cops_security_apache_allow_inc(cfg), apache_local)
  writeLines(cops_security_nginx_listen_inc(cfg), nginx_local)

  apache_remote <- paste0(remote, ":", cfg$frontend_includes$apache)
  nginx_remote <- paste0(remote, ":", cfg$frontend_includes$nginx_listen)

  scp_apache <- cops_security_run("scp", c(ssh_opts, apache_local, apache_remote), timeout = 15)
  if (scp_apache$status != 0L) {
    return(list(ok = FALSE, message = paste("SCP apache failed:", scp_apache$stderr)))
  }
  scp_nginx <- cops_security_run("scp", c(ssh_opts, nginx_local, nginx_remote), timeout = 15)
  if (scp_nginx$status != 0L) {
    return(list(ok = FALSE, message = paste("SCP nginx failed:", scp_nginx$stderr)))
  }

  remote_files <- paste(cfg$frontend_includes$apache, cfg$frontend_includes$nginx_listen)
  cmds <- list(
    chown = paste("chown root:root", remote_files),
    chmod = paste("chmod 644", remote_files),
    apache_test = "apache2ctl configtest",
    nginx_test = "nginx -t",
    reload_apache = "systemctl reload apache2",
    reload_nginx = "systemctl reload nginx"
  )
  for (nm in names(cmds)) {
    res <- cops_security_run("ssh", c(ssh_opts, remote, cmds[[nm]]), timeout = 30)
    if (res$status != 0L) {
      return(list(ok = FALSE, message = paste("Step", nm, "failed:", res$stderr)))
    }
  }

  list(ok = TRUE, message = "Access control applied and frontend reloaded.")
}

#' Static shell for Config > Security > Frontend access control.
cops_security_config_ui <- function() {
  cops_config_workspace(
    "Frontend access control",
    subtitle = "Restrict browser access to trusted subnets and set the internal proxy port.",
    icon_name = "network-wired",
    eyebrow = "Network boundary",
    cops_config_panel(
      "Allowed subnets",
      uiOutput("security_config_view")
    )
  )
}

#' Server for the security config panel.
cops_security_config_server <- function(input, output, session,
                                        authenticated, session_user, session_token,
                                        cached_authorized = NULL) {
  fresh_authorized <- function(capability) {
    cops_capability_allowed(authenticated, session_user, capability, session_token)
  }
  authorized <- if (is.function(cached_authorized)) cached_authorized else fresh_authorized

  guard <- function(capability) {
    cops_guard_capability(authenticated, session_user, capability, session, session_token)
  }

  security_cfg <- reactiveVal(cops_security_config())
  security_status <- reactiveVal(NULL)
  security_busy <- reactiveVal(FALSE)
  # Per-field validation messages — populated by the save path so a server
  # rejection lands beside the field, not just in a banner.
  security_field_errors <- reactiveVal(list())
  # Candidate ruleset staged by the lockout-review modal.
  security_staged <- reactiveVal(NULL)

  #' Shared apply core — used by the direct Save & Apply observer AND the
  #' admin draft/lockout review path.  Assumes `subnets` already validated.
  security_do_apply <- function(fnd, subnets, port) {
    security_busy(TRUE)
    on.exit(security_busy(FALSE), add = TRUE)
    cfg <- security_cfg()
    cfg$fnd <- trimws(as.character(fnd))
    cfg$allowed_subnets <- subnets
    cfg$internal_proxy_port <- as.integer(port)
    res <- tryCatch(cops_security_apply(cfg), error = function(e) {
      list(ok = FALSE, message = paste("Apply failed:", conditionMessage(e)))
    })
    security_status(res)
    if (isTRUE(res$ok)) security_cfg(cfg)
  }

  #' Validate the raw form values into a candidate cfg or an error map.
  security_parse_form <- function(fnd, subnets_text, port) {
    errors <- list()
    fnd <- trimws(as.character(fnd %||% ""))
    if (!nzchar(fnd)) {
      errors$fnd <- "Frontend host is required."
    }
    port_i <- suppressWarnings(as.integer(port))
    if (is.na(port_i) || port_i < 1L || port_i > 65535L) {
      errors$internal_proxy_port <- "Port must be between 1 and 65535."
    }
    raw_subnets <- unlist(strsplit(as.character(subnets_text %||% ""),
                                   "\n", fixed = TRUE))
    validated <- tryCatch(cops_security_validate_cidrs(raw_subnets),
                          error = function(e) e)
    if (inherits(validated, "error")) {
      errors$allowed_subnets <- conditionMessage(validated)
    }
    list(errors = errors,
         value = if (length(errors)) NULL
                 else list(fnd = fnd, subnets = validated, port = port_i))
  }

  # Phase B/C draft model: the pending-bar Apply reviews the diff, then this
  # handler runs the lockout check against the STAGED ruleset before the
  # real save path runs — network boundary never writes blind.
  cops_draft_register_apply(session, "network-boundary",
    source = "settings file (security.yml)",
    handler = function(vals, sess) {
      if (!guard("security:manage")) return()
      parsed <- security_parse_form(
        cops_or_dash(vals$sec_fnd, isolate(security_cfg()$fnd)),
        cops_or_dash(vals$sec_allowed_subnets,
                     paste(isolate(security_cfg()$allowed_subnets),
                           collapse = "\n")),
        cops_or_dash(vals$sec_internal_proxy_port,
                     isolate(security_cfg()$internal_proxy_port)))
      if (length(parsed$errors)) {
        security_field_errors(parsed$errors)
        security_status(list(ok = FALSE,
          message = "Staged changes contain invalid values — fix the highlighted fields."))
        return()
      }
      security_field_errors(list())
      security_review_apply(parsed$value, sess)
    })

  #' Lockout review modal for a validated candidate — shared by the draft
  #' handler and the direct Save & Apply path under the admin flag.
  security_review_apply <- function(v, sess) {
      src_ip <- cops_admin_source_ip(sess)
      covered <- cops_security_lockout_check(v$subnets, src_ip)
      security_staged(v)
      showModal(modalDialog(
        title = "Apply network boundary",
        size = "m", easyClose = FALSE,
        tagList(
          div(class = "cops-banner cops-banner-warn",
            icon("triangle-exclamation"),
            " This rewrites the frontend access list and reloads the web tier immediately."),
          if (isTRUE(covered)) {
            div(class = "cops-banner cops-banner-ok",
              sprintf("Your current source address %s remains allowed.", src_ip))
          } else if (is.na(covered)) {
            div(class = "cops-banner cops-banner-warn",
              "Your source address could not be determined — coverage cannot be verified. A ruleset that excludes it will lock you out.")
          } else {
            div(class = "cops-banner cops-banner-warn",
              sprintf("LOCKOUT WARNING: your current source address %s is NOT in the new ruleset — applying will lock you out.", src_ip))
          },
          p(class = "cops-muted",
            sprintf("%d allowed entr%s, internal proxy port %d, frontend host %s.",
                    length(v$subnets),
                    if (length(v$subnets) == 1L) "y" else "ies",
                    v$port, v$fnd))),
        footer = tagList(
          modalButton("Keep editing"),
          cops_action_button("sec_lockout_confirm",
                       if (isFALSE(covered)) "Apply anyway — I understand the lockout risk"
                       else "Apply rules",
                       class = paste("btn",
                         if (isFALSE(covered)) "btn-danger" else "btn-primary")))))
  }

  output$security_config_view <- renderUI({
    req(authorized("security:manage"))
    cfg <- security_cfg()
    status <- security_status()
    if (isTRUE(cops_admin_center_enabled())) {
      return(cops_admin_security_ui(cfg, status, security_field_errors(),
                                    source_ip = cops_admin_source_ip(session)))
    }
    div(class = "cops-security-config",
        `data-cops-draft-scope` = "network-boundary",
      div(class = "cops-config-control-grid",
        textInput("sec_fnd", "Frontend host", value = cfg$fnd, width = "100%"),
        numericInput("sec_internal_proxy_port", "Internal proxy port",
                     value = cfg$internal_proxy_port, min = 1L, max = 65535L, width = "160px")
      ),
      textAreaInput("sec_allowed_subnets", "Allowed subnets (one CIDR per line)",
                    value = paste(cfg$allowed_subnets, collapse = "\n"),
                    rows = 8L, width = "100%"),
      if (!is.null(status)) {
        div(class = paste("cops-banner", if (isTRUE(status$ok)) "cops-banner-success" else "cops-banner-warn"),
            status$message)
      },
      div(class = "cops-config-panel-actions",
        cops_action_button("sec_save_apply", "Save & Apply",
                     icon = icon("check"), class = "btn btn-sm btn-primary"),
        cops_action_button("sec_reset", "Reset",
                     icon = icon("rotate-left"), class = "btn btn-sm btn-default")
      )
    )
  })

  observeEvent(input$sec_lockout_confirm, {
    staged <- security_staged()
    security_staged(NULL)
    removeModal()
    if (is.null(staged)) return()
    if (!guard("security:manage")) return()
    security_do_apply(staged$fnd, staged$subnets, staged$port)
  }, ignoreInit = TRUE)

  observeEvent(input$sec_reset, {
    if (!guard("security:manage")) return()
    security_status(NULL)
    security_field_errors(list())
    security_cfg(cops_security_config())
  }, ignoreInit = TRUE)

  observeEvent(input$sec_save_apply, {
    if (!guard("security:manage")) return()
    parsed <- security_parse_form(input$sec_fnd, input$sec_allowed_subnets,
                                  input$sec_internal_proxy_port)
    security_field_errors(parsed$errors)
    if (length(parsed$errors)) {
      security_status(list(ok = FALSE,
        message = paste(parsed$errors, collapse = " ")))
      return()
    }
    v <- parsed$value
    # Under the admin flag, Save & Apply routes through the same lockout
    # review as the draft apply — the network boundary never writes blind.
    if (isTRUE(cops_admin_center_enabled())) {
      security_review_apply(v, session)
      return()
    }
    security_do_apply(v$fnd, v$subnets, v$port)
  }, ignoreInit = TRUE)

  outputOptions(output, "security_config_view", suspendWhenHidden = TRUE)
}
