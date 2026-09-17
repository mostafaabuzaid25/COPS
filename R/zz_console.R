#' Console token-file lock.
#'
#' The token file is shared by all Shiny workers.  A directory lock protects
#' every read/modify/write sequence.  It is re-entrant within the same R
#' process so cops_console_start() can call the cleanup helpers without
#' deadlocking.
.cops_console_token_lock <- new.env()
.cops_console_token_lock$depth <- 0L
.cops_console_token_lock$path <- NULL

cops_console_token_lock <- function() {
  if (.cops_console_token_lock$depth > 0L) {
    .cops_console_token_lock$depth <- .cops_console_token_lock$depth + 1L
    return(invisible(TRUE))
  }
  tok <- cops_site()$console_token_file
  if (!nzchar(tok)) stop("Console token file path is not configured")
  lock <- paste0(tok, ".lock")
  if (!dir.create(lock, showWarnings = FALSE)) {
    info <- file.info(lock)
    age <- as.numeric(difftime(Sys.time(), info$mtime, units = "secs"))
    if (!is.na(age) && age > 30) {
      unlink(lock, recursive = TRUE)
      if (!dir.create(lock, showWarnings = FALSE)) stop("Cannot lock console token file: ", lock)
    } else {
      stop("Console token file is locked by another process: ", lock)
    }
  }
  .cops_console_token_lock$path <- lock
  .cops_console_token_lock$depth <- 1L
  invisible(TRUE)
}

cops_console_token_unlock <- function() {
  if (.cops_console_token_lock$depth > 1L) {
    .cops_console_token_lock$depth <- .cops_console_token_lock$depth - 1L
    return(invisible(TRUE))
  }
  if (.cops_console_token_lock$depth == 1L && !is.null(.cops_console_token_lock$path)) {
    unlink(.cops_console_token_lock$path, recursive = TRUE)
  }
  .cops_console_token_lock$depth <- 0L
  .cops_console_token_lock$path <- NULL
  invisible(TRUE)
}

#' Canonical console types.  Every interactive console is presented through
#' the same COPS grant -> websockify -> noVNC popup shell; the type selects
#' the backend session implementation only.
COPS_CONSOLE_TYPES <- c("ssh", "sol", "bmc_web", "kvm")

#' Deprecated type aliases.  "idrac" and "bmc" are legacy names for the
#' embedded BMC *web* session; "kvm" is NOT an alias — it is a distinct
#' console type with its own provider contract.
COPS_CONSOLE_TYPE_ALIASES <- c(idrac = "bmc_web", bmc = "bmc_web")

#' Normalize a caller-supplied console type to its canonical form.
#' Returns NULL for unsupported types.
cops_console_type <- function(type) {
  type <- tolower(cops_or_dash(as.character(type)[1L], ""))
  if (type %in% names(COPS_CONSOLE_TYPE_ALIASES)) {
    type <- unname(COPS_CONSOLE_TYPE_ALIASES[[type]])
  }
  if (!type %in% COPS_CONSOLE_TYPES) return(NULL)
  type
}

#' Operator-facing label for a console type (popup title, audit text).
cops_console_type_label <- function(type) {
  switch(cops_or_dash(cops_console_type(type), "console"),
    bmc_web = "BMC Web",
    kvm     = "KVM Console",
    sol     = "Serial Console",
    ssh     = "SSH Terminal",
    "Console")
}

#' Start a COPS console session for a node.
#'
#' Supported types:
#'   "ssh"     - SSH terminal in an xterm/websockify/noVNC window (interactive)
#'   "sol"     - Serial-over-LAN through the LANplus OOB provider
#'             (R/services/oob_service.R): one controlled tmux PTY running
#'             `ipmitool -I lanplus … sol activate`.  Interactive console only —
#'             never a telemetry path, never spawned without an explicit,
#'             authorized user action.
#'   "bmc_web" - embedded BMC web console: Xvfb + Chromium kiosk pointed at
#'             the verified BMC web endpoint, exported through
#'             x11vnc/websockify into the COPS noVNC viewer.  Vendor-neutral —
#'             the operator drives the BMC's own web UI inside the embedded
#'             browser.
#'   "kvm"     - KVM / virtual console through the asset's declared
#'             BmcKvmProvider (cops_bmc_kvm_provider).  A verified BMC
#'             address alone never claims KVM; unsupported assets fail
#'             honestly rather than silently degrading to bmc_web.
#'
#' Deprecated aliases (accepted, mapped to "bmc_web"):
#'   "idrac", "bmc" - legacy names for the embedded BMC web console.
#'   ("kvm" is a real console type, never an alias.)
#'
#' Returns a list with session_id, viewer_url, node, console_type,
#' console_label, target, and expires_at.
cops_console_auth_key <- function(auth_session) {
  if (!is.character(auth_session) || length(auth_session) != 1L || !nzchar(auth_session)) {
    return(NULL)
  }
  substr(as.character(openssl::sha256(charToRaw(auth_session))), 1L, 20L)
}

cops_console_start <- function(node, type = "bmc_web", actor = "", auth_session = "") {
  if (!is.character(node) || !nzchar(node)) {
    stop("Invalid node name")
  }
  # Deprecated aliases normalize to their canonical type; "kvm" is a real
  # console type and never degrades to the embedded web session.
  raw_type <- cops_or_dash(as.character(type)[1L], "unknown")
  type <- cops_console_type(type)
  if (is.null(type)) {
    stop("Console type '", raw_type, "' is not supported")
  }
  if (!identical(tryCatch(cops_auth_mode(), error = function(e) "LOCKDOWN"),
                 "NORMAL")) {
    stop("Console access is locked by authentication policy")
  }
  capability <- switch(type,
    sol = "sol:interactive",
    ssh = "ssh:interactive",
    bmc_web = "bmc:console",
    kvm = "bmc:console")
  if (!is.character(actor) || length(actor) != 1L || !nzchar(actor) ||
      !isTRUE(tryCatch(cops_is_authorized(actor, capability), error = function(e) FALSE))) {
    stop("Console access is not authorized")
  }
  auth_key <- cops_console_auth_key(auth_session)
  auth_row <- if (!is.null(auth_key) && exists("cops_session_validate", mode = "function")) {
    tryCatch(cops_session_validate(auth_session, touch = FALSE), error = function(e) NULL)
  } else NULL
  if (is.null(auth_key) || is.null(auth_row) ||
      !identical(as.character(auth_row$username[1]), actor)) {
    stop("Console grant is not bound to a valid authenticated session")
  }
  if (isTRUE(cops_cache_time_machine_active())) {
    stop("Console launch is locked while Time Machine is active")
  }

  # Ensure the token directory exists before any locking or file writes.
  dir.create(dirname(cops_site()$console_token_file), showWarnings = FALSE, recursive = TRUE)

  # Serialize the entire read/cleanup/start/append sequence.  The lock is
  # re-entrant so the cleanup helpers can also lock/unlock without
  # deadlocking.  It is released when this function returns, even if an
  # X session fails to start.
  cops_console_token_lock()
  on.exit(cops_console_token_unlock(), add = TRUE)

  # Different console types for the same node can coexist (BMC + SOL + SSH).
  # Clean up any expired tokens, then replace only a previous session
  # of the same type; other open sessions keep running.
  cops_console_cleanup()
  cops_console_remove_by_node_and_type(node, type)

  session_id <- paste0(
    type, "_",
    gsub("[^A-Za-z0-9]", "-", node), "_",
    "s", auth_key, "_",
    as.character(round(as.numeric(Sys.time()) * 1e6)), "_",
    sodium::bin2hex(openssl::rand_bytes(32))
  )

  res <- switch(
    type,
    bmc_web = cops_console_start_bmc_web(node, session_id),
    kvm = cops_console_start_bmc_kvm(node, session_id),
    sol = cops_console_start_sol(node, session_id, actor),
    ssh = cops_console_start_ssh(node, session_id)
  )

  cat(res$token, "\n", sep = "",
      file = cops_site()$console_token_file, append = TRUE)
  tryCatch(Sys.chmod(cops_site()$console_token_file, mode = "0600"),
           error = function(e) NULL)

  # The noVNC iframe path is resolved by the browser against the COPS page URL.
  # This lets the console work through reverse proxies (e.g., Open OnDemand)
  # without hard-coding a hostname or base path.  The internal asset path
  # stays kvm/vnc.html for every console type — the type lives in the
  # session metadata and the popup title.
  viewer_url <- "kvm/vnc.html"

  list(
    session_id = session_id,
    viewer_url = viewer_url,
    node = node,
    console_type = type,
    console_label = cops_console_type_label(type),
    target = res$target,
    expires_at = as.character(Sys.time() + cops_site()$console_ttl)
  )
}

#' Embedded BMC web console — vendor-neutral.
#'
#' Resolves the VERIFIED BMC endpoint through cops_oob_endpoint()
#' (registry/inventory/explicit bindings only — never a derived name), then
#' starts an Xvfb + Chromium kiosk session pointing at https://<bmc>/ and
#' exports it through x11vnc/websockify into the noVNC viewer.  The operator
#' drives the BMC's own web UI — including the vendor's virtual console —
#' inside the embedded browser.
cops_console_start_bmc_web <- function(node, session_id) {
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok) || !nzchar(ep$bmc_ip)) {
    stop(paste("BMC console unavailable:",
               cops_or_dash(ep$message, "no verified BMC endpoint for this asset")))
  }
  res <- cops_console_start_x_session_bmc(session_id, ep$bmc_ip)
  res$target <- paste0("bmc:", ep$bmc_ip)
  res
}

#' KVM console — the vendor virtual console through the BmcKvmProvider
#' contract (cops_bmc_kvm_provider + cops_bmc_kvm_provider_start).  A
#' verified BMC address alone never claims KVM support; a provider whose
#' only mechanism is the BMC web UI is reported kvm_provider_not_implemented
#' rather than silently degrading to the bmc_web launcher.
cops_console_start_bmc_kvm <- function(node, session_id, actor = "") {
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok) || !nzchar(ep$bmc_ip)) {
    stop(paste("KVM console unavailable:",
               cops_or_dash(ep$message, "no verified BMC endpoint for this asset")))
  }
  prov <- cops_bmc_kvm_provider(node, ep)
  cops_bmc_kvm_provider_start(prov, node, ep, session_id)
}

#' Deprecated compatibility wrappers — the generic names are
#' cops_console_start_bmc_web()/cops_console_start_bmc_kvm().  Old session
#' records and out-of-tree callers keep working.
cops_console_start_idrac <- function(node, session_id) {
  cops_console_start_bmc_web(node, session_id)
}

cops_console_start_kvm <- function(node, session_id) {
  cops_console_start_bmc_kvm(node, session_id)
}

cops_console_start_sol <- function(node, session_id, actor = "") {
  # Never expose a prior operator's detachable pane. A new authenticated grant
  # starts a fresh SOL payload for the node.
  tryCatch(cops_sol_stop(node), error = function(e) NULL)
  sol <- cops_sol_start(node, actor = actor)
  if (!isTRUE(sol$ok)) {
    stop(if (!is.null(sol$error)) sol$error else "SOL session failed to start")
  }
  tmux_session <- cops_sol_session_name(node)
  res <- cops_console_start_x_session(session_id, "xterm",
                                     c("-e", "tmux", "attach", "-t", tmux_session))
  res$target <- paste0("sol:", node)
  res
}

cops_console_start_ssh <- function(node, session_id) {
  # Resolve the SSH target from the merged cache the same way the dedicated
  # SSH terminal does.  cops_slurm_name() inserts a 't' before digits and
  # breaks names that are already in Slurm form (e.g. gputt063).
  data <- cops_cache_read_live()
  if (is.null(data) || is.null(data$nodes)) {
    stop("Node cache not available for ", node)
  }
  key <- cops_resolve_node(node, data$nodes)
  if (is.null(key)) {
    stop("Node not in trusted inventory: ", node)
  }
  # Verified SSH route from the Identity Resolver wins; the merged
  # ssh_host alias is the fallback.  Never derived from a Slurm name.
  host <- ""
  if (exists("cops_identity_ssh_host")) {
    host <- tryCatch(cops_identity_ssh_host(node), error = function(e) "")
  }
  if (!nzchar(host)) host <- cops_or_dash(data$nodes[[key]]$ssh_host, "")
  if (!nzchar(host)) host <- key
  if (!nzchar(host)) {
    stop("SSH host not known for node ", node)
  }
  res <- cops_console_start_x_session(session_id, "xterm",
                                     c("-e", "ssh", host, "-t", "/bin/bash"))
  res$target <- paste0("ssh:", host)
  res
}



#' Allocate a virtual display + VNC port, start Xvfb/x11vnc/xterm.
#' Returns a list with token and target.
cops_console_start_x_session <- function(session_id, term, term_args) {
  # Find a free port and an unused Xvfb display number.
  res <- cops_console_find_resources()
  display <- res$display
  port <- res$port
  log_dir <- cops_site()$console_log_dir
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

  # Start x11vnc sharing the display. -onetile keeps MIT-SHM segment use low
  # so repeated console sessions do not exhaust kernel.shmmni.
  system2("/usr/bin/x11vnc",
          c("-display", dpy, "-rfbport", as.character(port),
            "-localhost", "-nopw", "-forever", "-xkb", "-onetile"),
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

#' Allocate a 1920x1080 display for Chromium + x11vnc (embedded BMC web UI).
#'
#' TLS posture: by default Chromium shows its normal certificate warning for
#' self-signed BMC certificates — COPS never silently bypasses BMC TLS.  A
#' site may explicitly opt into --ignore-certificate-errors by setting
#' `bmc_console_insecure_tls: true` in site.yml (or
#' COPS_BMC_CONSOLE_INSECURE_TLS=1) after documenting the policy; the flag
#' is otherwise never emitted.
cops_console_start_x_session_url <- function(session_id, url) {
  res <- cops_console_find_resources()
  display <- res$display
  port <- res$port
  log_dir <- cops_site()$console_log_dir
  dir.create(log_dir, showWarnings = FALSE, recursive = TRUE)

  dpy <- paste0(":", display)

  # Start a 1920x1080 virtual X server.
  system2("/usr/bin/Xvfb",
          c(dpy, "-ac", "-screen", "0", "1920x1080x24", "+extension", "RANDR", "-nolisten", "tcp"),
          wait = FALSE,
          stdout = file.path(log_dir, "console-Xvfb.log"),
          stderr = file.path(log_dir, "console-Xvfb.log"))

  # Wait until the X11 Unix socket for the display exists and settle a moment.
  x11_socket <- file.path("/tmp/.X11-unix", paste0("X", display))
  for (i in 1:50) {
    if (file.exists(x11_socket)) break
    Sys.sleep(0.1)
  }
  Sys.sleep(1)

  # Start Chromium in kiosk mode pointed at the BMC HTTPS login.
  tls_flags <- ""
  insecure <- tryCatch(cops_site()$bmc_console_insecure_tls,
                       error = function(e) NULL)
  if (is.null(insecure) || !nzchar(as.character(insecure)[1L])) {
    insecure <- Sys.getenv("COPS_BMC_CONSOLE_INSECURE_TLS", "")
  }
  if (tolower(as.character(insecure)[1L]) %in% c("1", "true", "yes", "on")) {
    # Explicit site policy only — never a default.  Operators see this flag
    # in the audit trail because it weakens BMC TLS verification.
    tls_flags <- "--ignore-certificate-errors --allow-insecure-localhost "
  }
  chromium_cmd <- paste0(
    "export DISPLAY=", dpy, "; ",
    "export HOME=/root; ",
    "nohup /usr/bin/chromium-browser --no-sandbox --disable-gpu --disable-dev-shm-usage ",
    "--no-first-run --no-default-browser-check --disable-extensions ",
    tls_flags,
    "--window-size=1920,1080 --start-fullscreen --kiosk ",
    "--app=", url, " ",
    "> ", file.path(log_dir, "console-chromium.log"), " 2>&1 &"
  )
  # Wrap the whole command in shQuote because system2 does not automatically
  # quote args, and the semicolons/ampersands would otherwise be parsed by sh.
  system2("/bin/bash", c("-c", shQuote(chromium_cmd)), wait = TRUE,
          stdout = "/dev/null", stderr = "/dev/null")

  # Start x11vnc sharing the display. -onetile keeps MIT-SHM segment use low.
  system2("/usr/bin/x11vnc",
          c("-display", dpy, "-rfbport", as.character(port),
            "-localhost", "-nopw", "-forever", "-xkb", "-onetile"),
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

#' BMC Web launcher — the dashboard entry point https://<bmc>/.  This is the
#' bmc_web console path only; the KVM console never launches through here
#' (its provider start contract targets the vendor console URL via
#' cops_console_start_x_session_url()).
cops_console_start_x_session_bmc <- function(session_id, bmc_ip) {
  cops_console_start_x_session_url(session_id,
                                   sprintf("https://%s/", bmc_ip))
}

#' Deprecated compatibility alias — generic name is
#' cops_console_start_x_session_bmc().
cops_console_start_x_session_idrac <- function(session_id, bmc_ip) {
  cops_console_start_x_session_bmc(session_id, bmc_ip)
}

#' Find an unused Xvfb display number and a free TCP port.
cops_console_find_resources <- function() {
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
cops_console_remove_by_node <- function(node) {
  cops_console_token_lock()
  on.exit(cops_console_token_unlock(), add = TRUE)
  if (!file.exists(cops_site()$console_token_file)) return(invisible(NULL))
  lines <- readLines(cops_site()$console_token_file)
  keep <- !grepl(node, lines, fixed = TRUE)
  removed <- lines[!keep]
  writeLines(lines[keep], cops_site()$console_token_file)
  for (ln in removed) {
    cops_console_kill_processes(ln)
  }
  invisible(NULL)
}

#' Remove token file entries for a specific node and console type.
#' Different console types for the same node (bmc_web, kvm, sol, ssh) share
#' the BMC endpoint but never evict one another — only a same-type re-click
#' replaces an existing session.  The type is normalized first so a removal
#' request for "bmc_web" also clears a legacy "bmc_"-prefixed session (same
#' console surface, old session id) while never touching "kvm_" sessions.
cops_console_remove_by_node_and_type <- function(node, type) {
  cops_console_token_lock()
  on.exit(cops_console_token_unlock(), add = TRUE)
  if (!file.exists(cops_site()$console_token_file)) return(invisible(NULL))
  if (!is.character(node) || length(node) == 0 || !nzchar(node)) return(invisible(NULL))
  if (!is.character(type) || length(type) == 0 || !nzchar(type)) return(invisible(NULL))
  node_key <- gsub("[^A-Za-z0-9]", "-", node)
  # Match the canonical prefix plus every alias that resolves to it.
  prefixes <- unique(c(cops_or_dash(cops_console_type(type), type),
    names(COPS_CONSOLE_TYPE_ALIASES)[
      unname(COPS_CONSOLE_TYPE_ALIASES) %in% cops_console_type(type)]))
  pattern <- paste0("^(", paste(prefixes, collapse = "|"), ")_", node_key, "_")
  lines <- readLines(cops_site()$console_token_file)
  removed <- grepl(pattern, lines, perl = TRUE)
  if (!any(removed)) return(invisible(NULL))
  to_kill <- lines[removed]
  writeLines(lines[!removed], cops_site()$console_token_file)
  for (ln in to_kill) {
    cops_console_kill_processes(ln)
  }
  invisible(NULL)
}

#' Stop a console session by session_id.
cops_console_stop <- function(session_id) {
  cops_console_token_lock()
  on.exit(cops_console_token_unlock(), add = TRUE)
  if (!file.exists(cops_site()$console_token_file)) return(invisible(NULL))
  lines <- readLines(cops_site()$console_token_file)
  # session_id is generated from [A-Za-z0-9_-] characters, so no regex
  # escaping is required; a literal prefix match is sufficient and avoids
  # the previous invalid regex-escape pattern.
  keep <- !grepl(paste0("^", session_id, ":"), lines, perl = TRUE)
  removed <- lines[!keep]
  writeLines(lines[keep], cops_site()$console_token_file)
  # Clean up the x11vnc/Xvfb/xterm for removed x/sol/ssh sessions.
  for (ln in removed) {
    cops_console_kill_processes(ln)
  }
  invisible(NULL)
}

#' Revoke every noVNC/websockify grant issued to one authenticated session.
cops_console_remove_by_auth_session <- function(auth_session) {
  key <- cops_console_auth_key(auth_session)
  if (is.null(key)) return(invisible(FALSE))
  cops_console_token_lock()
  on.exit(cops_console_token_unlock(), add = TRUE)
  if (!file.exists(cops_site()$console_token_file)) return(invisible(FALSE))
  lines <- readLines(cops_site()$console_token_file, warn = FALSE)
  removed <- grepl(paste0("_s", key, "_"), lines, fixed = TRUE)
  if (!any(removed)) return(invisible(FALSE))
  writeLines(lines[!removed], cops_site()$console_token_file)
  for (line in lines[removed]) cops_console_kill_processes(line)
  invisible(TRUE)
}

#' Remove expired console tokens and clean up their processes.
cops_console_cleanup <- function() {
  cops_console_token_lock()
  on.exit(cops_console_token_unlock(), add = TRUE)
  if (!file.exists(cops_site()$console_token_file)) return(invisible(NULL))
  lines <- readLines(cops_site()$console_token_file)
  if (length(lines) == 0) return(invisible(NULL))
  # Each token line looks like: type_node_178424_123456: <console-host>:5901
  ts <- sapply(strsplit(sapply(strsplit(lines, ":"), "[", 1), "_"), function(x) {
    t <- x[length(x) - 1]
    if (length(t) == 0) return(NA_real_)
    suppressWarnings(as.numeric(t) / 1e6)
  })
  cutoff <- as.numeric(Sys.time()) - cops_site()$console_ttl
  keep <- sapply(ts, function(x) !is.na(x) && x >= cutoff)
  removed <- lines[!keep]
  writeLines(lines[keep], cops_site()$console_token_file)
  for (ln in removed) {
    cops_console_kill_processes(ln)
  }
  invisible(NULL)
}

#' Best-effort kill of Xvfb/x11vnc/xterm for a token line.
cops_console_kill_processes <- function(token_line) {
  # token_line: "session_id: target"  e.g. "sol_node01_...: 127.0.0.1:5901"
  target <- sub("^[^:]*:\\s*", "", token_line)
  if (!nzchar(target)) return(invisible(NULL))
  port <- sub(".*:", "", target)
  if (!nzchar(port) || is.na(as.integer(port))) return(invisible(NULL))
  # Find the running x11vnc for this port and parse the display number.
  display <- NULL
  try({
    info <- suppressWarnings(
      system2("pgrep", c("-a", "-f", paste0("[x]11vnc.*-rfbport.*", port)),
              stdout = TRUE, stderr = FALSE, wait = TRUE))
    m <- regmatches(info, regexpr("-display :([0-9]+)", info, perl = TRUE))
    if (length(m) > 0 && !identical(m, character(0))) {
      display <- sub("-display :", "", m[1])
    }
  }, silent = TRUE)
  try(system2("pkill", c("-9", "-f", paste0("[x]11vnc.*-rfbport.*", port)),
              stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
  if (!is.null(display)) {
    try(system2("pkill", c("-9", "-f", paste0("[X]vfb :", display, "\\b")),
                stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
    try(system2("pkill", c("-9", "-f", paste0("[x]term -display :", display)),
                stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
    # Chromium for the BMC console runs on the same X display, but the
    # DISPLAY env is not in the cmdline.  Killing it is best-effort.
    try(system2("pkill", c("-9", "-f", '[c]hromium-browser'),
                stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
  }
  invisible(NULL)
}
