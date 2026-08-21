KSL_CONSOLE_TOKEN_FILE <- "/etc/ksl-hpc-ops/console-tokens"
KSL_CONSOLE_TTL <- 3600

#' Start a COPS console session for a node.
#'
#' Supported types:
#'   "kvm"  - remote iDRAC VNC via noVNC
#'   "sol"  - SOL over LAN in an xterm/websockify/noVNC window
#'   "ssh"  - SSH terminal in an xterm/websockify/noVNC window
#'
#' Returns a list with session_id, viewer_url, node, console_type, target,
#' and expires_at.
ksl_console_start <- function(node, type = "kvm") {
  if (!is.character(node) || !nzchar(node)) {
    stop("Invalid node name")
  }
  if (!type %in% c("kvm", "sol", "ssh")) {
    stop("Console type '", type, "' is not supported")
  }

  # Remove any existing token for this node so a fresh click always wins.
  ksl_console_remove_by_node(node)

  session_id <- paste0(
    type, "_",
    gsub("[^A-Za-z0-9]", "-", node), "_",
    as.character(round(as.numeric(Sys.time()) * 1e6)), "_",
    sample.int(1e6, 1)
  )

  dir.create(dirname(KSL_CONSOLE_TOKEN_FILE), showWarnings = FALSE, recursive = TRUE)

  res <- switch(
    type,
    kvm = ksl_console_start_kvm(node, session_id),
    sol = ksl_console_start_sol(node, session_id),
    ssh = ksl_console_start_ssh(node, session_id)
  )

  cat(res$token, "\n", sep = "",
      file = KSL_CONSOLE_TOKEN_FILE, append = TRUE)

  host <- "kslpower.utech.case.edu"
  viewer_url <- paste0(
    "http://", host, ":3838/kvm/vnc.html",
    "?host=", host,
    "&port=3838",
    "&encrypt=0",
    "&path=kvm%2Fwebsockify%3Ftoken%3D", session_id,
    "&autoconnect=1",
    "&resize=scale",
    "&reconnect=1",
    "&logging=warn"
  )

  list(
    session_id = session_id,
    viewer_url = viewer_url,
    node = node,
    console_type = type,
    target = res$target,
    expires_at = as.character(Sys.time() + KSL_CONSOLE_TTL)
  )
}

ksl_console_start_kvm <- function(node, session_id) {
  data <- ksl_cache_read()
  n <- if (!is.null(data) && !is.null(data$nodes)) data$nodes[[node]] else NULL
  bmc_ip <- if (!is.null(n)) ksl_or_dash(n$bmc_ip, "") else ""
  if (!nzchar(bmc_ip)) {
    stop("BMC IP not known for node ", node)
  }
  list(token = paste0(session_id, ": ", bmc_ip, ":5901"),
       target = paste0(bmc_ip, ":5901"))
}

ksl_console_start_sol <- function(node, session_id) {
  sol <- ksl_sol_start(node)
  if (!isTRUE(sol$ok)) {
    stop(if (!is.null(sol$error)) sol$error else "SOL session failed to start")
  }
  tmux_session <- ksl_sol_session_name(node)
  res <- ksl_console_start_x_session(session_id, "xterm",
                                     c("-e", "tmux", "attach", "-t", tmux_session))
  res$target <- paste0("sol:", node)
  res
}

ksl_console_start_ssh <- function(node, session_id) {
  host <- ksl_slurm_name(node)
  if (!nzchar(host)) {
    stop("SSH host not known for node ", node)
  }
  res <- ksl_console_start_x_session(session_id, "xterm",
                                     c("-e", "ssh", host, "-t", "/bin/bash"))
  res$target <- paste0("ssh:", host)
  res
}

#' Allocate a virtual display + VNC port, start Xvfb/x11vnc/xterm.
#' Returns a list with token and target.
ksl_console_start_x_session <- function(session_id, term, term_args) {
  # Find a free port and an unused Xvfb display number.
  res <- ksl_console_find_resources()
  display <- res$display
  port <- res$port
  log_dir <- "/var/log/ksl-hpc-ops"
  dir.create(log_dir, showWarnings = FALSE, recursive = TRUE)

  dpy <- paste0(":", display)

  # Start the virtual X server with no access control so local xterm can connect.
  system2("/usr/bin/Xvfb",
          c(dpy, "-ac", "-screen", "0", "1280x800x24", "+extension", "RANDR", "-nolisten", "tcp"),
          wait = FALSE,
          stdout = file.path(log_dir, "console-Xvfb.log"),
          stderr = file.path(log_dir, "console-Xvfb.log"))

  # Give Xvfb a moment to set up.
  Sys.sleep(0.5)

  # Start the terminal on the virtual display. -hold keeps the window open
  # so the user can see an error if the shell or tmux command exits early.
  # The 140x53 9x15 geometry fills the 1280x800 Xvfb, and black/white matches
  # a classic terminal look (MobaXterm style).
  system2("/usr/bin/xterm",
          c("-hold", "+sb", "-fn", "9x15", "-geometry", "140x53+0+0",
            "-bg", "black", "-fg", "white", "-cr", "white",
            "-display", dpy, term_args),
          wait = FALSE,
          stdout = file.path(log_dir, "console-xterm.log"),
          stderr = file.path(log_dir, "console-xterm.log"))

  # Start x11vnc sharing the display. Keep options simple: no ncache that can
  # leave the first frame black; rely on standard X DAMAGE instead.
  system2("/usr/bin/x11vnc",
          c("-display", dpy, "-rfbport", as.character(port),
            "-nopw", "-forever", "-xkb"),
          wait = FALSE,
          stdout = file.path(log_dir, "console-x11vnc.log"),
          stderr = file.path(log_dir, "console-x11vnc.log"))

  # Wait for x11vnc to bind.
  for (i in 1:20) {
    check <- system2("ss", c("-lnt"),
                     stdout = TRUE, stderr = FALSE, wait = TRUE)
    if (any(grepl(paste0(":", port, "\\b"), check, perl = TRUE))) break
    Sys.sleep(0.2)
  }

  list(token = paste0(session_id, ": 127.0.0.1:", port),
       target = paste0("127.0.0.1:", port))
}

#' Find an unused Xvfb display number and a free TCP port.
ksl_console_find_resources <- function() {
  for (i in 1:100) {
    display <- sample(100:999, 1)
    # Xvfb :<display> listens on 6000 + display (port 6000 is not used).
    # We only need to avoid a running Xvfb with the same number.
    dpy_used <- system2("pgrep", c("-f", paste0("[X]vfb :", display, "\\b")),
                        stdout = FALSE, stderr = FALSE, wait = TRUE)
    if (identical(as.integer(dpy_used), 0L)) next

    port <- sample(15000:65000, 1)
    port_used <- system2("bash", c("-c", paste0("ss -lnt | grep -q ':", port, " ' && exit 0; exit 1")),
                          stdout = FALSE, stderr = FALSE, wait = TRUE)
    if (!identical(as.integer(port_used), 0L)) {
      return(list(display = display, port = port))
    }
  }
  stop("Could not find free display/port for console session")
}

#' Remove all token file entries for a node.
ksl_console_remove_by_node <- function(node) {
  if (!file.exists(KSL_CONSOLE_TOKEN_FILE)) return(invisible(NULL))
  lines <- readLines(KSL_CONSOLE_TOKEN_FILE)
  keep <- !grepl(node, lines, fixed = TRUE)
  removed <- lines[!keep]
  writeLines(lines[keep], KSL_CONSOLE_TOKEN_FILE)
  for (ln in removed) {
    ksl_console_kill_processes(ln)
  }
  invisible(NULL)
}

#' Stop a console session by session_id.
ksl_console_stop <- function(session_id) {
  if (!file.exists(KSL_CONSOLE_TOKEN_FILE)) return(invisible(NULL))
  lines <- readLines(KSL_CONSOLE_TOKEN_FILE)
  keep <- !grepl(paste0("^", gsub("([.^$|+?()\\[\\]{*\\}])", "\\\\\\1", session_id), ":"), lines)
  removed <- lines[!keep]
  writeLines(lines[keep], KSL_CONSOLE_TOKEN_FILE)
  # Clean up the x11vnc/Xvfb/xterm for removed x/sol/ssh sessions.
  for (ln in removed) {
    ksl_console_kill_processes(ln)
  }
  invisible(NULL)
}

#' Remove expired console tokens and clean up their processes.
ksl_console_cleanup <- function() {
  if (!file.exists(KSL_CONSOLE_TOKEN_FILE)) return(invisible(NULL))
  lines <- readLines(KSL_CONSOLE_TOKEN_FILE)
  if (length(lines) == 0) return(invisible(NULL))
  # Each token line looks like: type_node_178424_123456: 192.168.x.y:5901
  ts <- sapply(strsplit(sapply(strsplit(lines, ":"), "[", 1), "_"), function(x) {
    t <- x[length(x) - 1]
    if (length(t) == 0) return(NA_real_)
    suppressWarnings(as.numeric(t) / 1e6)
  })
  cutoff <- as.numeric(Sys.time()) - KSL_CONSOLE_TTL
  keep <- sapply(ts, function(x) !is.na(x) && x >= cutoff)
  removed <- lines[!keep]
  writeLines(lines[keep], KSL_CONSOLE_TOKEN_FILE)
  for (ln in removed) {
    ksl_console_kill_processes(ln)
  }
  invisible(NULL)
}

#' Best-effort kill of Xvfb/x11vnc/xterm for a token line.
ksl_console_kill_processes <- function(token_line) {
  # token_line: "session_id: target"  e.g. "sol_comp349_...: 127.0.0.1:5901"
  target <- sub("^[^:]*:\\s*", "", token_line)
  if (!nzchar(target)) return(invisible(NULL))
  port <- sub(".*:", "", target)
  if (!nzchar(port) || is.na(as.integer(port))) return(invisible(NULL))
  # Derive the display we would have used from the port.
  display <- (as.integer(port) %% 900) + 100
  try(system2("pkill", c("-9", "-f", paste0("[x]11vnc -display :", display, " -rfbport ", port)),
              stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
  try(system2("pkill", c("-9", "-f", paste0("[X]vfb :", display, "\\b")),
              stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
  try(system2("pkill", c("-9", "-f", paste0("[x]term -display :", display)),
              stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
  invisible(NULL)
}
