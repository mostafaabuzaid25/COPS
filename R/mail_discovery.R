# =============================================================================
# mail_discovery.R — READ-ONLY discovery of existing server mail transport
# =============================================================================
#
# COPS observes and uses existing mail. It never installs, configures,
# restarts, or modifies any mail service.

library(processx)

#' Check if a command exists on PATH and is executable.
cops_command_exists <- function(cmd) {
  if (length(cmd) != 1L || is.na(cmd) || !nzchar(cmd)) return(FALSE)
  if (grepl("/", cmd, fixed = TRUE)) {
    return(file.exists(cmd) && !isTRUE(file.info(cmd)$isdir) && file.access(cmd, 1) == 0)
  }
  # 'command' is a shell builtin, not an executable processx can launch.
  nzchar(Sys.which(cmd))
}

#' Discover the local sendmail interface. COPS intentionally has one mail
#' transport so delivery behavior is deterministic and no SMTP credentials are
#' stored in the application.
cops_discover_mail <- function() {
  configured <- Sys.getenv("COPS_SENDMAIL_PATH", "")
  if (!nzchar(configured) && exists("COPS_NOTIFICATION_CFG") &&
      !is.null(COPS_NOTIFICATION_CFG$mail$sendmail_path)) {
    configured <- cops_or_dash(COPS_NOTIFICATION_CFG$mail$sendmail_path, "")
  }
  if (!nzchar(configured)) configured <- "/usr/sbin/sendmail"

  result <- list(
    sendmail_path = NULL,
    configured_path = configured,
    transport = "unavailable",
    send_capable = FALSE,
    ready = FALSE,
    reason = "No mail transport discovered",
    read_only = TRUE
  )

  if (cops_command_exists(configured)) {
    result$sendmail_path <- configured
  }

  # Postfix status via systemctl (read-only)
  postfix_active <- tryCatch({
    res <- processx::run("systemctl", c("is-active", "postfix"), error_on_status = FALSE, timeout = 5)
    res$status == 0
  }, error = function(e) FALSE)
  postfix_enabled <- tryCatch({
    res <- processx::run("systemctl", c("is-enabled", "postfix"), error_on_status = FALSE, timeout = 5)
    res$status == 0
  }, error = function(e) FALSE)
  result$postfix_active <- postfix_active
  result$postfix_enabled <- postfix_enabled

  # The application has no fallback transport by design.
  if (!is.null(result$sendmail_path)) {
    result$transport <- "local_sendmail"
    result$ready <- TRUE
    result$send_capable <- TRUE
    result$reason <- "sendmail interface available"
  } else {
    result$reason <- paste0("Configured sendmail interface is unavailable: ", configured)
  }

  result
}

#' Check whether COPS can send email with the current infrastructure.
cops_mail_available <- function() {
  d <- cops_discover_mail()
  isTRUE(d$ready)
}
