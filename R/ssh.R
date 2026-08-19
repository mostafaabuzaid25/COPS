# R/ssh.R — managed SSH connections for the KSL HPC Ops collection architecture
#
# Uses the R 'ssh' package (cran.r-project.org/package=ssh) on the App Host
# (kslpower) to connect to the OOB host (hpcmgmt1) and to cluster login nodes.
#
# All credentials come from the local SSH agent / pre-shared keys.  No
# passwords are handled by this file and no secrets are logged.

requireNamespace("ssh", quietly = TRUE)

# Default private key search order.  We allow the caller to override.
KSL_DEFAULT_SSH_KEYS <- c(
  path.expand("~/.ssh/id_ed25519"),
  path.expand("~/.ssh/id_rsa"),
  path.expand("~/.ssh/id_ecdsa")
)

#' Find a usable private key on disk.
#' Returns the first key that exists, or character(0).
ksl_default_ssh_key <- function() {
  for (k in KSL_DEFAULT_SSH_KEYS) {
    if (file.exists(k)) return(k)
  }
  character(0)
}

#' Build a host spec string for ssh::ssh_connect.
ksl_ssh_hostspec <- function(host, user = "root") {
  if (grepl("@", host, fixed = TRUE)) return(host)
  if (!nzchar(user)) user <- "root"
  sprintf("%s@%s", user, host)
}

#' Connect to the OOB host (hpcmgmt1 by default).
#'
#' @param host     hostname of the OOB execution host, defaults to KSL_XCAT_HOST
#' @param user     SSH user, defaults to "root"
#' @param keyfile  path to private key, or NULL to auto-discover
#' @param timeout  connection timeout in seconds
#' @return         ssh session object or NULL on failure
connect_oob <- function(host = NULL, user = "root", keyfile = NULL, timeout = 10) {
  if (is.null(host)) host <- Sys.getenv("KSL_XCAT_HOST", "hpcmgmt1")
  check_ssh(host, user = user, keyfile = keyfile, timeout = timeout)
}

#' Connect to a cluster login / head node.
#'
#' @param host     hostname or user@hostname
#' @param user     SSH user (ignored if host already contains @)
#' @param keyfile  path to private key, or NULL to auto-discover
#' @param timeout  connection timeout in seconds
#' @return         ssh session object or NULL on failure
connect_cluster <- function(host, user = "root", keyfile = NULL, timeout = 10) {
  if (grepl("@", host, fixed = TRUE)) {
    parts <- strsplit(host, "@", fixed = TRUE)[[1]]
    user <- parts[1]
    host <- parts[2]
  }
  check_ssh(host, user = user, keyfile = keyfile, timeout = timeout)
}

#' Open a managed ssh session to a remote host.
#'
#' @param host     hostname only
#' @param user     SSH user
#' @param keyfile  private key path; if NULL, auto-discover
#' @param timeout  connect timeout in seconds
#' @return         ssh session object or NULL
connect_remote <- function(host, user = "root", keyfile = NULL, timeout = 10) {
  if (is.null(keyfile) || !nzchar(keyfile)) keyfile <- ksl_default_ssh_key()
  if (length(keyfile) == 0) {
    warning("No SSH private key found; tried: ", paste(KSL_DEFAULT_SSH_KEYS, collapse = ", "))
    return(NULL)
  }
  spec <- ksl_ssh_hostspec(host, user)
  tryCatch({
    ssh::ssh_connect(spec, keyfile = keyfile, timeout = timeout)
  }, error = function(e) {
    warning(sprintf("SSH connect to %s failed: %s", spec, conditionMessage(e)))
    NULL
  })
}

#' Alias used elsewhere in the codebase.
check_ssh <- connect_remote

#' Execute a command on a remote host and return a structured result.
#'
#' @param session  ssh session from connect_oob / connect_cluster
#' @param command  shell command to run on the remote side
#' @param timeout  execution timeout in seconds
#' @return         list(status, stdout, stderr)
exec_remote <- function(session, command, timeout = 30) {
  if (is.null(session)) {
    return(list(status = 1, stdout = "", stderr = "no ssh session"))
  }
  tryCatch({
    out <- ssh::ssh_exec_internal(session, command = command, timeout = timeout)
    list(
      status = as.integer(out$status),
      stdout = if (length(out$stdout) > 0) rawToChar(out$stdout) else "",
      stderr = if (length(out$stderr) > 0) rawToChar(out$stderr) else ""
    )
  }, error = function(e) {
    list(status = 1, stdout = "", stderr = conditionMessage(e))
  })
}

#' Run a command and return TRUE only if it exited with status 0.
#' Useful for quick "is this host reachable?" checks.
exec_remote_ok <- function(session, command, timeout = 30) {
  exec_remote(session, command, timeout)$status == 0
}

#' Execute a command on the OOB host directly.
#'
#' @param host     OOB host, defaults to hpcmgmt1
#' @param command  shell command
#' @param user     SSH user
#' @param timeout  seconds
#' @return         list(status, stdout, stderr)
exec_oob <- function(command, host = NULL, user = "root", timeout = 30) {
  session <- connect_oob(host = host, user = user, timeout = 10)
  on.exit(disconnect_remote(session))
  exec_remote(session, command, timeout = timeout)
}

#' Disconnect a managed ssh session.
disconnect_remote <- function(session) {
  if (!is.null(session)) {
    tryCatch(ssh::ssh_disconnect(session), error = function(e) NULL)
  }
  invisible(NULL)
}
