# =============================================================================
# mail_discovery.R — READ-ONLY discovery of existing server mail transport
# =============================================================================
#
# COPS observes and uses existing mail. It never installs, configures,
# restarts, or modifies any mail service.

library(processx)

#' Check if a command exists on PATH and is executable.
ksl_command_exists <- function(cmd) {
  if (grepl("/", cmd, fixed = TRUE)) return(file.exists(cmd) && file.access(cmd, 1) == 0)
  res <- processx::run("command", c("-v", cmd), error_on_status = FALSE, timeout = 5)
  res$status == 0 && nzchar(res$stdout)
}

#' Discover the available mail transport.
ksl_discover_mail <- function() {
  result <- list(
    sendmail_path = NULL,
    mail_cmd_path = NULL,
    mailx_cmd_path = NULL,
    snail_cmd_path = NULL,
    msmtp_cmd_path = NULL,
    postfix = list(active = FALSE, enabled = FALSE, version = ""),
    transport = "disabled",
    ready = FALSE,
    reason = "No mail transport discovered",
    read_only = TRUE
  )

  if (ksl_command_exists("/usr/sbin/sendmail")) {
    result$sendmail_path <- "/usr/sbin/sendmail"
  } else if (ksl_command_exists("sendmail")) {
    res <- processx::run("command", c("-v", "sendmail"), error_on_status = FALSE, timeout = 5)
    if (res$status == 0) result$sendmail_path <- trimws(res$stdout)
  }

  for (cmd in c("mail", "mailx", "s-nail", "msmtp")) {
    exists <- ksl_command_exists(cmd)
    if (exists) {
      res <- processx::run("command", c("-v", cmd), error_on_status = FALSE, timeout = 5)
      path <- if (res$status == 0) trimws(res$stdout) else cmd
      switch(cmd,
        "mail"    = result$mail_cmd_path <- path,
        "mailx"   = result$mailx_cmd_path <- path,
        "s-nail"  = result$snail_cmd_path <- path,
        "msmtp"   = result$msmtp_cmd_path <- path
      )
    }
  }

  # Postfix status via systemctl (read-only)
  active <- tryCatch({
    res <- processx::run("systemctl", c("is-active", "postfix"), error_on_status = FALSE, timeout = 5)
    res$status == 0
  }, error = function(e) FALSE)
  enabled <- tryCatch({
    res <- processx::run("systemctl", c("is-enabled", "postfix"), error_on_status = FALSE, timeout = 5)
    res$status == 0
  }, error = function(e) FALSE)
  version <- ""
  if (ksl_command_exists("postconf")) {
    version <- tryCatch({
      res <- processx::run("postconf", c("-d", "mail_version"), error_on_status = FALSE, timeout = 5)
      if (res$status == 0) trimws(res$stdout) else ""
    }, error = function(e) "")
  }
  result$postfix <- list(active = active, enabled = enabled, version = version)

  # Determine preferred transport
  if (!is.null(result$sendmail_path)) {
    result$transport <- "local_sendmail"
    result$ready <- TRUE
    result$reason <- "sendmail interface available"
  } else if (!is.null(result$mailx_cmd_path) || !is.null(result$mail_cmd_path) || !is.null(result$snail_cmd_path)) {
    result$transport <- "local_mua"
    result$ready <- TRUE
    result$reason <- "local mail command available"
  } else {
    result$reason <- "No sendmail or mail command available; enrollment email disabled"
  }

  result
}

#' Check whether COPS can send email with the current infrastructure.
ksl_mail_available <- function() {
  d <- ksl_discover_mail()
  isTRUE(d$ready)
}
