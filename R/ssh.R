# R/ssh.R — execution layer for the COPS local-first architecture
#
# COPS runs on the COPS management node, which has direct access to BMC subnets, compute
# nodes, and cluster head nodes.  Execution is split into three categories:
#
#   LOCAL EXECUTION      — ipmitool, tmux, local files/cache (system2)
#   NODE FANOUT          — pdsh / xargs -P to many compute nodes at once
#   CLUSTER REMOTE       — ssh to a Slurm head node (configured head nodes) for scheduler commands
#
# The R 'ssh' package is used ONLY for true remote cluster/head-node
# sessions.  Local commands use system2() with argument vectors.  The
# application never SSHes to itself.
#
# All credentials come from the local SSH agent / pre-shared keys.  No
# passwords are handled by this file and no secrets are logged.

requireNamespace("ssh", quietly = TRUE)

# Default private key search order.  We allow the caller to override.
# id_rsa is the established the COPS management node -> head/compute key.  Keep it first so
# a newly-generated id_ed25519 (e.g. for cops) does not break Slurm/SSH
# collection until it is also authorized on the cluster nodes.
COPS_DEFAULT_SSH_KEYS <- c(
  path.expand("~/.ssh/id_rsa"),
  path.expand("~/.ssh/id_ed25519"),
  path.expand("~/.ssh/id_ecdsa")
)

#' Find a usable private key on disk.
#' Returns the first key that exists, or character(0).
cops_default_ssh_key <- function() {
  for (k in COPS_DEFAULT_SSH_KEYS) {
    if (file.exists(k)) return(k)
  }
  character(0)
}

#' Build a host spec string for ssh::ssh_connect.
cops_ssh_hostspec <- function(host, user = "root") {
  if (grepl("@", host, fixed = TRUE)) return(host)
  if (!nzchar(user)) user <- "root"
  sprintf("%s@%s", user, host)
}

# --- CLUSTER REMOTE EXECUTION ----------------------------------------------
# Used for Slurm head-node sessions only (configured head nodes).

#' Connect to a cluster login / head node.
#'
#' @param host     hostname or user@hostname
#' @param user     SSH user (ignored if host already contains @)
#' @param keyfile  path to private key, or NULL to auto-discover
#' @return         ssh session object or NULL on failure
connect_cluster <- function(host, user = "root", keyfile = NULL) {
  if (grepl("@", host, fixed = TRUE)) {
    parts <- strsplit(host, "@", fixed = TRUE)[[1]]
    user <- parts[1]
    host <- parts[2]
  }
  connect_remote(host, user = user, keyfile = keyfile)
}

#' Open a managed ssh session to a remote host.
#'
#' @param host     hostname only
#' @param user     SSH user
#' @param keyfile  private key path; if NULL, auto-discover
#' @param timeout  connect timeout in seconds
#' @return         ssh session object or NULL
connect_remote <- function(host, user = "root", keyfile = NULL) {
  if (is.null(keyfile) || !nzchar(keyfile)) keyfile <- cops_default_ssh_key()
  if (length(keyfile) == 0) {
    warning("No SSH private key found; tried: ", paste(COPS_DEFAULT_SSH_KEYS, collapse = ", "))
    return(NULL)
  }
  spec <- cops_ssh_hostspec(host, user)
  tryCatch({
    # The remote sshd sends a banner to stdout, and libssh prints host-key
    # warnings to the message stream.  Neither can be quieted by the package
    # itself, so we sink both streams and discard the chatter.  Errors are
    # still caught by tryCatch because the exception object is raised
    # regardless of output sinks.
    out_con <- textConnection("out_capture", "w", local = TRUE)
    msg_con <- textConnection("msg_capture", "w", local = TRUE)
    sink(out_con, type = "output")
    sink(msg_con, type = "message")
    on.exit({
      sink(type = "output"); sink(type = "message");
      close(out_con); close(msg_con)
    }, add = TRUE)
    session <- ssh::ssh_connect(spec, keyfile = keyfile, verbose = FALSE)
    on.exit()  # remove the sink cleanup since we are returning normally
    sink(type = "output")
    sink(type = "message")
    close(out_con)
    close(msg_con)
    session
  }, error = function(e) {
    tryCatch(sink(type = "output"), error = function(e) NULL)
    tryCatch(sink(type = "message"), error = function(e) NULL)
    warning(sprintf("SSH connect to %s failed: %s", spec, conditionMessage(e)))
    NULL
  })
}

# Backward-compatible alias used by some callers and tests.
check_ssh <- connect_remote

#' Execute a command on a remote host and return a structured result.
#'
#' @param session  ssh session from connect_cluster / connect_remote
#' @param command  shell command to run on the remote side
#' @param timeout  execution timeout in seconds (informational; the CRAN
#'                 ssh package does not expose a per-command timeout, so
#'                 commands should set their own internal timeouts)
#' @return         list(status, stdout, stderr)
COPS_SSH_BANNER_KEYWORDS <- c("Warning!", "This is a private system",
                             "Unauthorized access", "By continuing",
                             "Acceptable Use", "criminal prosecution",
                             "disciplinary action")

#' Strip SSH login banners from command output.  The banner is sent by the
#' remote sshd before the command starts; it is not part of the command's
#' stderr.  We remove the entire banner block so it does not pollute stdout.
cops_strip_ssh_banner <- function(text) {
  if (is.null(text) || !nzchar(text)) return(text)
  lines <- strsplit(text, "\n")[[1]]
  n <- length(lines)
  # A banner is a contiguous block whose first and last lines are repeated
  # asterisks.  Content between those two lines that is either blank or
  # contains the CWRU warning keywords is treated as banner.
  skip <- rep(FALSE, n)
  i <- 1
  while (i <= n) {
    line <- lines[i]
    if (grepl("^\\*+$", trimws(line))) {
      j <- i
      banner_content <- character(0)
      k <- i + 1
      while (k <= n) {
        if (grepl("^\\*+$", trimws(lines[k]))) {
          j <- k
          break
        }
        banner_content <- c(banner_content, lines[k])
        k <- k + 1
      }
      # Validate that the block looks like a banner.
      has_banner_text <- any(vapply(banner_content, function(ln) {
        any(vapply(COPS_SSH_BANNER_KEYWORDS, function(kw) grepl(kw, ln, fixed = TRUE), logical(1)))
      }, logical(1)))
      all_blank <- all(vapply(banner_content, function(ln) !nzchar(trimws(ln)), logical(1)))
      if (has_banner_text || all_blank) {
        skip[i:j] <- TRUE
        i <- j + 1
        next
      }
    }
    i <- i + 1
  }
  paste(lines[!skip], collapse = "\n")
}

exec_remote <- function(session, command, timeout = NULL) {
  if (is.null(session)) {
    return(list(status = 1, stdout = "", stderr = "no ssh session"))
  }
  tryCatch({
    out <- ssh::ssh_exec_internal(session, command = command, error = FALSE)
    list(
      status = as.integer(out$status),
      stdout = if (length(out$stdout) > 0) cops_strip_ssh_banner(rawToChar(out$stdout)) else "",
      stderr = if (length(out$stderr) > 0) rawToChar(out$stderr) else ""
    )
  }, error = function(e) {
    list(status = 1, stdout = "", stderr = conditionMessage(e))
  })
}

#' Run a command and return TRUE only if it exited with status 0.
exec_remote_ok <- function(session, command, timeout = 30) {
  exec_remote(session, command, timeout)$status == 0
}

#' Disconnect a managed ssh session.
disconnect_remote <- function(session) {
  if (!is.null(session)) {
    tryCatch(ssh::ssh_disconnect(session), error = function(e) NULL)
  }
  invisible(NULL)
}

# --- LOCAL EXECUTION -------------------------------------------------------
# ipmitool, tmux, local file operations, and local helper scripts all run
# directly on the COPS management node via system2().  No SSH-to-self.

#' Execute a command locally and return a structured result.
#'
#' @param command  executable name (e.g. "ipmitool", "tmux", "bash")
#' @param args     character vector of arguments (never a shell string)
#' @param timeout  timeout in seconds passed to system2()
#' @param env      named character vector of environment variables
#' @param wait     if TRUE, wait for completion; if FALSE, return immediately
#' @param stdout   stdout destination (TRUE to capture, FALSE to discard,
#'                 or a file path)
#' @param stderr   stderr destination
#' @return         list(status, stdout, stderr) when wait=TRUE; otherwise
#'                 the process handle from system2()
exec_local <- function(command, args = character(0), timeout = NULL,
                        env = NULL, wait = TRUE,
                        stdout = TRUE, stderr = TRUE) {
  env_arg <- if (!is.null(env) && length(env) > 0) env else NULL
  tryCatch({
    # Build the system2 call, only passing timeout when it's a positive number
    # (some R versions reject timeout = NULL).  system2 does not support
    # timeout with wait=FALSE ("Timeout with background running processes is
    # not supported"), so background launches never get one.
    call_args <- list(command, args = args, stdout = stdout, stderr = stderr,
                      wait = wait, env = env_arg)
    if (isTRUE(wait) && !is.null(timeout) && is.numeric(timeout) && timeout > 0)
      call_args$timeout <- timeout
    out <- do.call(system2, call_args)
    if (!wait) return(out)
    status <- attr(out, "status")
    list(
      status = if (is.null(status)) 0L else as.integer(status),
      stdout = if (isTRUE(stdout)) paste(out, collapse = "\n") else "",
      stderr = if (identical(stderr, TRUE)) "" else ""
    )
  }, error = function(e) {
    list(status = 1L, stdout = "", stderr = conditionMessage(e))
  })
}

#' Execute a bash script locally via "bash -c".
#'
#' Used by the IPMI collector where a multi-line bash script with credential
#' loading and profile loops is the cleanest expression.  The script is
#' shQuote'd so it is passed as a single argument to bash -c (system2 joins
#' args with spaces, so the script MUST be quoted to avoid being split on
#' whitespace).
#'
#' @param script   bash script string
#' @param timeout  timeout in seconds
#' @param env      named character vector of environment variables
#' @return         list(status, stdout, stderr)
exec_local_bash <- function(script, timeout = NULL, env = NULL) {
  exec_local("bash", c("-c", shQuote(script)), timeout = timeout, env = env,
             stdout = TRUE, stderr = TRUE)
}

# --- NODE FANOUT -----------------------------------------------------------
# pdsh and xargs -P are both available locally on the COPS management node.  The collectors
# use xargs -P for IPMI (one ipmitool per BMC) and pdsh/ssh for compute-node
# telemetry.  These wrappers keep the fanout logic in one place.

#' Run a static command against a list of compute nodes via pdsh.
#'
#' pdsh is the preferred scalable fanout for compute-node commands on
#' the COPS management node.  One failed node does not fail the batch — pdsh reports
#' per-node exit codes in its output.
#'
#' @param hosts    character vector of node names (Slurm form)
#' @param command  static command string (never interpolates user input)
#' @param fanout   parallel fanout (default 32)
#' @param connect_timeout  pdsh connect timeout in seconds
#' @param command_timeout  pdsh command timeout in seconds
#' @return         list(status, stdout, stderr) — stdout contains pdsh
#'                 "node: output" lines
exec_pdsh <- function(hosts, command, fanout = 32L,
                      connect_timeout = 10, command_timeout = 30) {
  if (length(hosts) == 0) return(list(status = 0L, stdout = "", stderr = ""))
  host_list <- paste(hosts, collapse = ",")
  # Use bash to export pdsh env before the call.  R's system2 env= argument
  # does not pass through the PDSH_SSH_ARGS whitespace cleanly.
  script <- paste(
    "export PDSH_RCMD_TYPE=ssh",
    'export PDSH_SSH_ARGS="-T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o LogLevel=QUIET"',
    paste("pdsh -b -w", shQuote(host_list), "-f", as.character(fanout),
          "-t", as.character(connect_timeout), "-u", as.character(command_timeout),
          shQuote(command)),
    sep = "; "
  )
  # Wall timeout: per-node limits are enforced by pdsh (-t/-u); the local cap
  # only guards against pdsh itself wedging.  Keep generous headroom so a
  # straggler wave (dead nodes burning the connect timeout) is never killed
  # mid-output.
  exec_local_bash(script, timeout = command_timeout + 2 * connect_timeout + 30)
}

#' Run a single SSH command to one compute node.
#'
#' Used for operations that target one node (e.g. the SSH terminal, or a
#' single-node telemetry refresh).  Uses BatchMode and accept-new host-key
#' verification: a first connection to a private-network node auto-enrols its
#' key, but a CHANGED key for a known host is still rejected.  This is NOT
#' the same as StrictHostKeyChecking=no, which disables all verification.
#'
#' @param host     node name (Slurm form)
#' @param command  static command string
#' @param timeout  timeout in seconds
#' @param tty      if TRUE, allocate a PTY
#' @return         list(status, stdout, stderr)
exec_single_node <- function(host, command, timeout = 30, tty = FALSE) {
  args <- c("-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "StrictHostKeyChecking=accept-new")
  if (tty) args <- c(args, "-tt")
  args <- c(args, host, command)
  exec_local("ssh", args, timeout = timeout)
}

#' Run a focused, safe SSH reachability diagnostic from the COPS management node.
#'
#' Returns a list distinguishing DNS resolution, TCP/22, SSH handshake,
#' authentication and a simple command.  No credentials are logged.
#'
#' @param target     hostname or high-bandwidth target to test
#' @param timeout    connection/command timeout in seconds
#' @return list with diagnostic fields
cops_test_ssh <- function(target, timeout = 15) {
  out <- list(
    target = target,
    resolved_ip = NA_character_,
    dns_status = "unknown",
    tcp_status = "unknown",
    tcp_port_reachable = FALSE,
    ssh_service_reachable = FALSE,
    ssh_authenticated = FALSE,
    ssh_command_usable = FALSE,
    ssh_status = "unknown",
    latency_ms = NA_real_,
    stdout = "",
    stderr = "",
    error_category = ""
  )

  if (!nzchar(target)) {
    out$dns_status <- "no_target"
    out$ssh_status <- "dns_failure"
    return(out)
  }

  # --- DNS resolution --------------------------------------------------------
  dns <- exec_local("getent", c("ahosts", target), timeout = 10)
  if (dns$status == 0 && nzchar(dns$stdout)) {
    first <- strsplit(trimws(dns$stdout), "\n")[[1L]][1L]
    parts <- strsplit(first, "[[:space:]]+")[[1L]]
    out$resolved_ip <- if (length(parts) >= 1) parts[1L] else NA_character_
    out$dns_status <- "ok"
  } else {
    out$dns_status <- "failed"
    out$ssh_status <- "dns_failure"
    out$stderr <- dns$stderr
    out$error_category <- "dns_failure"
    return(out)
  }

  # --- TCP port 22 probe -----------------------------------------------------
  # Prefer bash /dev/tcp (no nc dependency) for a lightweight connect test.
  tcp_script <- sprintf("timeout 3 bash -c '</dev/tcp/%s/22' && echo OPEN || echo CLOSED", shQuote(target))
  tcp <- exec_local_bash(tcp_script, timeout = max(5, timeout))
  tcp_out <- trimws(tcp$stdout)
  if (grepl("OPEN", tcp_out, fixed = TRUE)) {
    out$tcp_status <- "open"
    out$tcp_port_reachable <- TRUE
    out$ssh_service_reachable <- TRUE
  } else {
    out$tcp_status <- "closed_or_filtered"
    out$stderr <- paste(out$stderr, tcp$stderr, sep = "\n")
    # Probe result alone is inconclusive for SSH status; continue to SSH probe
    # so the actual ssh error is captured (refused, timeout, no route, ...).
  }

  # --- SSH handshake / auth / command ----------------------------------------
  t0 <- Sys.time()
  ssh_res <- exec_single_node(target, "hostname", timeout = timeout)
  out$latency_ms <- as.numeric(difftime(Sys.time(), t0, units = "secs")) * 1000
  out$stdout <- ssh_res$stdout
  out$stderr <- ssh_res$stderr

  err <- tolower(ssh_res$stderr)
  if (ssh_res$status == 0) {
    out$ssh_service_reachable <- TRUE
    out$ssh_authenticated <- TRUE
    out$ssh_command_usable <- TRUE
    out$ssh_status <- "reachable"
    out$error_category <- ""
    if (nzchar(ssh_res$stdout)) {
      out$hostname_reported <- trimws(ssh_res$stdout)
    }
  } else if (grepl("permission denied|authentication failed|no supported authentication", err)) {
    out$ssh_service_reachable <- TRUE
    out$ssh_status <- "authentication_failed"
    out$error_category <- "authentication_failed"
  } else if (grepl("host key verification failed|remote host identification has changed", err)) {
    out$ssh_service_reachable <- TRUE
    out$ssh_status <- "host_key_error"
    out$error_category <- "host_key_error"
  } else {
    out$ssh_status <- cops_classify_ssh_error(ssh_res$status, ssh_res$stderr)
    out$error_category <- out$ssh_status
  }

  out
}
