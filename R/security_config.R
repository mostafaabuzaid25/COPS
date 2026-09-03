# =============================================================================
# security_config.R — COPS frontend access-control configuration panel
# =============================================================================
#
# Reads /etc/cops/security.yml and writes Apache/nginx include files on the
# COPS_FND host so operators can set allowed subnets and HTTPS-only mode from
# Config > Security without editing the frontend by hand.
#
# No secrets are stored here.

#' Path to the live frontend security configuration.
cops_security_config_path <- function() {
  file.path(Sys.getenv("COPS_SECURITY_CONFIG", "/etc/cops/security.yml"))
}

#' Default security settings; derived from cops_site() when possible.
cops_security_defaults <- function() {
  site <- tryCatch(cops_site(), error = function(e) list())
  fnd <- if (!is.null(site$fnd) && nzchar(as.character(site$fnd[1]))) as.character(site$fnd[1]) else "cops.example.edu"
  list(
    fnd = fnd,
    fnd_user = "root",
    allowed_subnets = c(
      "127.0.0.1",
      "129.22.0.0/16",
      "192.5.110.64/27",
      "192.168.208.0/20",
      "192.168.192.0/20",
      "172.20.0.0/16",
      "10.16.4.0/22"
    ),
    force_https = TRUE,
    public_http_port = 80L,
    public_https_port = 443L,
    internal_proxy_port = 3838L,
    apache_vhost = "/etc/apache2/sites-enabled/cops.case.edu.conf",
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
  host <- if (isTRUE(cfg$force_https)) "127.0.0.1" else "0.0.0.0"
  port <- as.integer(cfg$internal_proxy_port)
  if (is.na(port) || port <= 0L || port > 65535L) port <- 3838L
  sprintf("listen %s:%d;", host, port)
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

#' Best-effort CA certificate path for curl checks against the configured fnd.
cops_security_ca_path <- function() {
  candidates <- c(
    Sys.getenv("SERVER_CA_CERT"),
    Sys.getenv("COPS_SERVER_CA_CERT"),
    "/var/lib/cops-pki/public/cops-root-ca.crt",
    "/var/lib/cops-pki/public/cops-server-root-ca.crt"
  )
  for (p in candidates) {
    if (nzchar(p) && file.exists(p)) return(p)
  }
  ""
}

#' Apply cfg to the frontend via ssh/scp.
#'
#' Returns a list with ok, scp_apache, scp_nginx, reload, http_code, message.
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

  ca <- cops_security_ca_path()
  test_url <- sprintf("https://%s:%d/", cfg$fnd, as.integer(cfg$public_https_port))
  curl_args <- c("-s", "-o", "/dev/null", "-w", "%{http_code}")
  if (nzchar(ca)) curl_args <- c(curl_args, "--cacert", ca)
  curl_args <- c(curl_args, test_url)
  test_res <- cops_security_run("curl", curl_args, timeout = 15)

  ok <- isTRUE(test_res$status == 0L) && isTRUE(trimws(test_res$stdout) == "200")
  list(
    ok = ok,
    http_code = trimws(test_res$stdout),
    message = if (ok) {
      paste0(test_url, " returned 200. Access control applied.")
    } else {
      paste0("HTTPS test failed. status=", test_res$status, " http_code=", trimws(test_res$stdout),
             if (nzchar(test_res$stderr)) paste0("; ", test_res$stderr) else "")
    }
  )
}

#' Static shell for Config > Security > Frontend access control.
cops_security_config_ui <- function() {
  cops_config_panel(
    "Frontend access control",
    subtitle = "Restrict browser access to trusted subnets and force HTTPS-only mode.",
    icon_name = "network-wired",
    uiOutput("security_config_view")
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

  output$security_config_view <- renderUI({
    req(authorized("security:manage"))
    cfg <- security_cfg()
    status <- security_status()
    div(class = "cops-security-config",
      div(class = "cops-config-control-grid",
        textInput("sec_fnd", "Frontend host", value = cfg$fnd, width = "100%"),
        numericInput("sec_public_http_port", "Public HTTP port",
                     value = cfg$public_http_port, min = 1L, max = 65535L, width = "160px"),
        numericInput("sec_public_https_port", "Public HTTPS port",
                     value = cfg$public_https_port, min = 1L, max = 65535L, width = "160px"),
        numericInput("sec_internal_proxy_port", "Internal proxy port",
                     value = cfg$internal_proxy_port, min = 1L, max = 65535L, width = "160px")
      ),
      checkboxInput("sec_force_https", "Force HTTPS-only (bind internal proxy to loopback)",
                      value = cfg$force_https, width = "100%"),
      textAreaInput("sec_allowed_subnets", "Allowed subnets (one CIDR per line)",
                    value = paste(cfg$allowed_subnets, collapse = "\n"),
                    rows = 8L, width = "100%"),
      if (!is.null(status)) {
        div(class = paste("cops-banner", if (isTRUE(status$ok)) "cops-banner-success" else "cops-banner-warn"),
            status$message)
      },
      div(class = "cops-config-panel-actions",
        actionButton("sec_save_apply", "Save & Apply",
                     icon = icon("check"), class = "btn btn-sm btn-primary",
                     disabled = security_busy()),
        actionButton("sec_test", "Test",
                     icon = icon("vial"), class = "btn btn-sm btn-default"),
        actionButton("sec_reset", "Reset",
                     icon = icon("rotate-left"), class = "btn btn-sm btn-default")
      )
    )
  })

  observeEvent(input$sec_reset, {
    if (!guard("security:manage")) return()
    security_status(NULL)
    security_cfg(cops_security_config())
  }, ignoreInit = TRUE)

  observeEvent(input$sec_save_apply, {
    if (!guard("security:manage")) return()
    security_busy(TRUE)
    on.exit(security_busy(FALSE), add = TRUE)

    raw_subnets <- unlist(strsplit(as.character(input$sec_allowed_subnets), "\n", fixed = TRUE))
    validated <- tryCatch(cops_security_validate_cidrs(raw_subnets), error = function(e) e)
    if (inherits(validated, "error")) {
      security_status(list(ok = FALSE, message = conditionMessage(validated)))
      return()
    }

    cfg <- security_cfg()
    cfg$fnd <- trimws(as.character(input$sec_fnd))
    cfg$allowed_subnets <- validated
    cfg$force_https <- isTRUE(input$sec_force_https)
    cfg$public_http_port <- as.integer(input$sec_public_http_port)
    cfg$public_https_port <- as.integer(input$sec_public_https_port)
    cfg$internal_proxy_port <- as.integer(input$sec_internal_proxy_port)

    res <- tryCatch(cops_security_apply(cfg), error = function(e) {
      list(ok = FALSE, message = paste("Apply failed:", conditionMessage(e)))
    })
    security_status(res)
    if (isTRUE(res$ok)) security_cfg(cfg)
  }, ignoreInit = TRUE)

  observeEvent(input$sec_test, {
    if (!guard("security:manage")) return()
    cfg <- security_cfg()
    ca <- cops_security_ca_path()
    port <- as.integer(cfg$public_https_port)
    if (is.na(port) || port <= 0L) port <- 443L
    test_url <- sprintf("https://%s:%d/", cfg$fnd, port)
    curl_args <- c("-s", "-o", "/dev/null", "-w", "%{http_code}")
    if (nzchar(ca)) curl_args <- c(curl_args, "--cacert", ca)
    curl_args <- c(curl_args, test_url)
    res <- cops_security_run("curl", curl_args, timeout = 15)
    ok <- isTRUE(res$status == 0L) && isTRUE(trimws(res$stdout) == "200")
    security_status(list(ok = ok, message = paste0(test_url, " returned ", trimws(res$stdout))))
  }, ignoreInit = TRUE)

  outputOptions(output, "security_config_view", suspendWhenHidden = TRUE)
}
