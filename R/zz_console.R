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

#' Atomic write of the websockify token file.  websockify reads this
#' file lock-free on every connect; writeLines/cat(append) truncate or
#' grow it in place, so a connect landing mid-write can read a torn
#' line.  Write to a sibling temp file and rename — readers see old or
#' new, never partial (rename is atomic on POSIX and NFS).  Callers
#' hold cops_console_token_lock().
cops_console_write_tokens <- function(lines) {
  f <- cops_site()$console_token_file
  tmp <- paste0(f, ".tmp.", Sys.getpid())
  writeLines(lines, tmp)
  file.rename(tmp, f)
  invisible(f)
}

#' Canonical console types.  Every interactive console is presented through
#' the same COPS grant -> websockify -> noVNC popup shell; the type selects
#' the backend session implementation only.
COPS_CONSOLE_TYPES <- c("ssh", "sol", "bmc_web", "vnc")
# Fleet-wide live-session bound — each console spawns an X11 process
# tree; 8 keeps the fork-bomb surface bounded while leaving headroom
# for normal multi-console work.
COPS_CONSOLE_MAX_SESSIONS <- 8L

#' Deprecated type aliases.  "idrac" and "bmc" are legacy names for the
#' embedded BMC *web* session.  "kvm" is the retired virtual-console name:
#' it resolves to "vnc" and succeeds ONLY when an explicit VNC profile is
#' configured — it never maps to bmc_web and otherwise fails with
#' vnc_not_configured.
COPS_CONSOLE_TYPE_ALIASES <- c(idrac = "bmc_web", bmc = "bmc_web",
                               kvm = "vnc")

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
    vnc     = "VNC Console",
    sol     = "Serial Console",
    ssh     = "SSH Terminal",
    "Console")
}

#' Start a COPS console session for a node.
#'
#' Supported types:
#'   "ssh"     - SSH terminal in an xterm/websockify/noVNC window (interactive)
#'   "sol"     - Serial-over-LAN through the FreeIPMI OOB provider
#'             (R/services/oob_service.R): one controlled tmux PTY running
#'             `ipmiconsole -D LAN_2_0 …`.  Interactive console only —
#'             never a telemetry path, never spawned without an explicit,
#'             authorized user action.
#'   "bmc_web" - embedded BMC web console: Xvfb + Chromium kiosk pointed at
#'             the verified BMC web endpoint, exported through
#'             x11vnc/websockify into the COPS noVNC viewer.  Vendor-neutral —
#'             the operator drives the BMC's own web UI inside the embedded
#'             browser.
#'   "vnc"     - real VNC console: a native VNC client (vncviewer/TigerVNC)
#'             on the management host connects to the asset's configured
#'             BMC VNC endpoint and renders the remote framebuffer on a
#'             dedicated Xvfb display, exported through x11vnc/websockify.
#'             Requires explicit VNC configuration on the bound credential
#'             profile — never inferred from vendor, never bmc_web.
#'
#' Deprecated aliases (accepted, mapped to "bmc_web"):
#'   "idrac", "bmc" - legacy names for the embedded BMC web console.
#'   "kvm"          - retired virtual-console name; maps to "vnc" and fails
#'             with vnc_not_configured when no VNC profile is configured.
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
  # Deprecated aliases normalize to their canonical type; "kvm" maps to the
  # real VNC console and fails honestly when VNC is not configured — it
  # never degrades to the embedded web session.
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
    vnc = "bmc:vnc:open")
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

  # Fleet-wide capacity bound: every console spawns an X11/VNC/xterm
  # process tree on this host, so unbounded opens are the one
  # authenticated fork-bomb path.  The count runs AFTER same-type
  # replacement so re-opening an existing slot is never refused.
  live <- if (file.exists(cops_site()$console_token_file))
    readLines(cops_site()$console_token_file, warn = FALSE) else character(0)
  if (length(live[nzchar(live)]) >= COPS_CONSOLE_MAX_SESSIONS)
    stop(sprintf("Console capacity reached (%d active sessions) — close a console first", COPS_CONSOLE_MAX_SESSIONS))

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
    vnc = cops_console_start_vnc(node, session_id),
    sol = cops_console_start_sol(node, session_id, actor),
    ssh = cops_console_start_ssh(node, session_id)
  )

  cops_console_write_tokens(
    c(if (file.exists(cops_site()$console_token_file))
        readLines(cops_site()$console_token_file, warn = FALSE)
      else character(0), res$token))
  tryCatch(Sys.chmod(cops_site()$console_token_file, mode = "0600"),
           error = function(e) NULL)
  .cops_console_write_session_meta(session_id, res, type)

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

#' VNC console — a REAL VNC session to the asset's BMC endpoint.
#'
#' Resolves the VERIFIED BMC endpoint through cops_oob_endpoint() and the
#' explicit VNC configuration (enabled + port + password) through
#' cops_oob_vnc_config() on the bound credential profile — never inferred
#' from vendor, never a BMC web session.  A native VNC client renders the
#' remote framebuffer on a dedicated Xvfb display exported through
#' x11vnc/websockify into the noVNC viewer.  The VNC secret travels only
#' through a protected per-session password file — never on argv, never to
#' the browser.
cops_console_start_vnc <- function(node, session_id, actor = "") {
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok) || !nzchar(ep$bmc_ip)) {
    stop(paste("VNC console unavailable:",
               cops_or_dash(ep$message, "no verified BMC endpoint for this asset")))
  }
  cfg <- cops_oob_vnc_config(node, ep)
  if (!isTRUE(cfg$available)) {
    stop(paste("VNC console unavailable:",
               cops_or_dash(cfg$reason, "vnc_not_configured"), "-",
               cops_or_dash(cfg$note, "VNC is not configured for this asset")))
  }
  # The secret lives only in this call frame — written to a protected
  # per-session file by the launcher, unlinked on session teardown, and
  # never placed on argv/logs.
  secret <- cops_oob_vnc_lookup(node)$password
  cops_console_start_x_session_vnc(session_id, ep$bmc_ip, cfg$port, secret)
}

#' Deprecated compatibility wrappers — the generic names are
#' cops_console_start_bmc_web()/cops_console_start_vnc().  A legacy "kvm"
#' request reaches the VNC launcher only; it never maps to bmc_web and
#' fails with vnc_not_configured when no VNC profile exists.
cops_console_start_idrac <- function(node, session_id) {
  cops_console_start_bmc_web(node, session_id)
}

cops_console_start_bmc_kvm <- function(node, session_id, actor = "") {
  cops_console_start_vnc(node, session_id, actor = actor)
}

cops_console_start_kvm <- function(node, session_id) {
  cops_console_start_vnc(node, session_id)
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
  # The pane attaches to the COPS-pinned tmux socket dir (cops_tmux_dir) —
  # the session was spawned there by the OOB provider, and a /tmp purge can
  # never strand the attach with "no sessions".
  tmux_env <- paste0("TMUX_TMPDIR=", cops_tmux_dir())
  attach_args <- if (nzchar(cops_tmux_dir()))
    c("-e", "env", tmux_env, "tmux", "attach", "-t", tmux_session)
  else
    c("-e", "tmux", "attach", "-t", tmux_session)
  res <- cops_console_start_x_session(session_id, "xterm", attach_args)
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
  # Certificate lane: when the COPS SSH CA is provisioned the console
  # gets a signed user cert + @cert-authority host verification; without
  # it the args are empty and the legacy key/known_hosts behavior is
  # untouched (honest degrade).
  ssh_args <- character(0)
  if (exists("cops_ssh_console_args", mode = "function")) {
    ssh_args <- tryCatch(cops_ssh_console_args(host),
                         error = function(e) character(0))
  }
  if (!length(ssh_args)) ssh_args <- character(0)
  ssh_args <- ssh_args[nzchar(ssh_args)]
  res <- cops_console_start_x_session(
    session_id, "xterm",
    c("-e", "ssh", ssh_args, host, "-t", "/bin/bash"))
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

#' Resolve the kiosk browser binary for the embedded BMC web console.
#' Candidate order matches cops_bmc_console_runtime_available() —
#' chromium-browser (EL), chromium (Debian), google-chrome — so the
#' capability check and the launcher can never disagree about which binary
#' name the host provides.  Returns the absolute path or NULL.
cops_console_chromium_bin <- function(which_fn = NULL) {
  if (is.null(which_fn)) which_fn <- Sys.which
  for (bin in c("chromium-browser", "chromium", "google-chrome")) {
    path <- tryCatch(which_fn(bin), error = function(e) "")
    if (is.character(path) && length(path) >= 1L && nzchar(path[1L])) {
      return(path[1L])
    }
  }
  NULL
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
  browser <- cops_console_chromium_bin()
  if (is.null(browser)) {
    stop("BMC console unavailable: no Chromium/Chrome browser binary on the management host")
  }
  res <- cops_console_find_resources()
  display <- res$display
  port <- res$port
  log_dir <- cops_site()$console_log_dir
  dir.create(log_dir, showWarnings = FALSE, recursive = TRUE)

  # Per-session Chromium profile dir — doubles as a scoped teardown marker:
  # cops_console_kill_processes() targets chromium argv carrying this
  # exact sid, never a host-wide pattern.  It also keeps concurrent
  # bmc_web sessions off each other's profile singleton lock.
  tok_dir <- dirname(cops_site()$console_token_file)
  dir.create(tok_dir, showWarnings = FALSE, recursive = TRUE)
  chrome_profile <- file.path(tok_dir, paste0(".chromium-", session_id))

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
    "nohup ", shQuote(browser), " --no-sandbox --disable-gpu --disable-dev-shm-usage ",
    "--no-first-run --no-default-browser-check --disable-extensions ",
    tls_flags,
    "--user-data-dir=", chrome_profile, " ",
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


#' Write the per-session credential for the native client's -passwd file.
#' The on-disk format is the standard VNC obfuscation produced by vncpasswd
#' and `x11vnc -storepasswd` and read by TigerVNC's PasswordFile: the
#' password truncated to 8 bytes, NUL-padded, DES-ECB-encrypted under the
#' fixed VNC key e84ad660c4721ae0.  Obfuscation is at-rest hygiene only —
#' confidentiality still comes from the 0600 mode and session-scoped
#' lifetime.  Plaintext reaches openssl over stdin, never argv.
cops_vnc_write_password_file <- function(password, pw_file,
                                        openssl = "openssl") {
  pw <- charToRaw(as.character(password)[1L])
  pw <- c(utils::head(pw, 8L), rep(as.raw(0L), max(0L, 8L - length(pw))))
  in_file <- tempfile(pattern = "vncpw-in-", tmpdir = dirname(pw_file))
  file.create(in_file)
  Sys.chmod(in_file, mode = "0600")
  writeBin(pw, in_file)
  file.create(pw_file)
  Sys.chmod(pw_file, mode = "0600")
  run <- function(extra = character()) {
    rc <- tryCatch(
      system2(openssl,
              c("enc", "-des-ecb", "-K", "e84ad660c4721ae0",
                "-nopad", "-nosalt", extra),
              stdin = in_file, stdout = pw_file, stderr = FALSE),
      error = function(e) -1L)
    identical(as.integer(rc), 0L) &&
      file.exists(pw_file) &&
      identical(file.info(pw_file)$size, 8)
  }
  # OpenSSL 1.x ships DES in the default provider; OpenSSL 3.x may need the
  # legacy provider loaded before enc can select des-ecb.
  ok <- isTRUE(run())
  if (!ok) {
    file.create(pw_file)
    Sys.chmod(pw_file, mode = "0600")
    ok <- isTRUE(run(c("-provider", "default", "-provider", "legacy")))
  }
  unlink(in_file)
  if (!ok || !isTRUE(tryCatch(Sys.chmod(pw_file, mode = "0600"),
                              error = function(e) FALSE))) {
    unlink(pw_file)
    stop("VNC console unavailable: cannot protect the session credential file")
  }
  invisible(pw_file)
}

#' Allocate an Xvfb display, launch the native VNC client against
#' host:port, and export the display through x11vnc — the real-VNC path.
#'
#' The VNC credential is written to a per-session file `.<session_id>.vncpw`
#' inside the console-token directory (already owner-restricted), mode
#' 0600; the client reads it through -passwd so the secret never appears on
#' argv, in logs, or to the browser.  cops_console_kill_processes() unlinks
#' the file and kills this display's vncviewer when the session ends.
#' `spawn`/`sleep`/`listener_probe` are injectable for tests; the real path
#' spawns Xvfb + vncviewer + x11vnc exactly like the BMC Web pipeline —
#' except the framebuffer source is vncviewer, never Chromium.
cops_console_start_x_session_vnc <- function(session_id, host, port, credential,
                                             spawn = NULL, sleep = NULL,
                                             listener_probe = NULL) {
  if (is.null(spawn)) {
    spawn <- function(bin, args, env = NULL, wait = FALSE, log = NULL) {
      system2(bin, args, wait = wait,
              stdout = if (!is.null(log)) log else FALSE,
              stderr = if (!is.null(log)) log else FALSE)
    }
  }
  if (is.null(sleep)) sleep <- Sys.sleep
  res <- cops_console_find_resources()
  display <- res$display
  rfb_port <- res$port
  log_dir <- cops_site()$console_log_dir
  dir.create(log_dir, showWarnings = FALSE, recursive = TRUE)
  dpy <- paste0(":", display)

  # Protected per-session VNC credential — owner-only file inside the
  # console-token directory.  Fails closed: never launch the client with
  # the secret on argv or in a world-readable file.
  tok_dir <- dirname(cops_site()$console_token_file)
  dir.create(tok_dir, showWarnings = FALSE, recursive = TRUE)
  pw_file <- file.path(tok_dir, paste0(".", session_id, ".vncpw"))
  cops_vnc_write_password_file(credential, pw_file)

  spawn("/usr/bin/Xvfb",
        c(dpy, "-ac", "-screen", "0", "1600x900x24", "+extension", "RANDR",
          "-nolisten", "tcp"),
        wait = FALSE, log = file.path(log_dir, "console-Xvfb.log"))

  # Wait until the X11 Unix socket for the display exists and settle.
  x11_socket <- file.path("/tmp/.X11-unix", paste0("X", display))
  for (i in 1:50) {
    if (file.exists(x11_socket)) break
    sleep(0.1)
  }
  sleep(0.5)

  # Native VNC client.  `-display` binds it to THIS session's Xvfb (and
  # makes the process discoverable for scoped cleanup + paste injection);
  # `-passwd` reads the protected file — the secret never touches argv.
  spawn("/usr/bin/vncviewer",
        c("-display", dpy, "-passwd", pw_file,
          paste0(host, "::", as.integer(port))),
        wait = FALSE, log = file.path(log_dir, "console-vncviewer.log"))

  spawn("/usr/bin/x11vnc",
        c("-display", dpy, "-rfbport", as.character(rfb_port),
          "-localhost", "-nopw", "-forever", "-xkb", "-onetile"),
        wait = FALSE, log = file.path(log_dir, "console-x11vnc.log"))

  if (is.null(listener_probe)) {
    listener_probe <- function(port) {
      check <- suppressWarnings(
        system2("ss", c("-lnt"), stdout = TRUE, stderr = FALSE, wait = TRUE))
      any(grepl(paste0(":", port, "\\b"), check, perl = TRUE))
    }
  }
  for (i in 1:20) {
    if (isTRUE(listener_probe(rfb_port))) break
    sleep(0.2)
  }

  list(token = paste0(session_id, ": 127.0.0.1:", rfb_port),
       target = paste0("127.0.0.1:", rfb_port),
       display = display, rfb_port = rfb_port,
       credential_file = pw_file)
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


#' Remove token file entries for a specific node and console type.
#' Different console types for the same node (bmc_web, vnc, sol, ssh) share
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
  cops_console_write_tokens(lines[!removed])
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
  cops_console_write_tokens(lines[keep])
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
  cops_console_write_tokens(lines[!removed])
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
  cops_console_write_tokens(lines[keep])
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
    # vncviewer carries -display on argv — scoped to THIS session's display.
    try(system2("pkill", c("-9", "-f",
                           paste0("[v]ncviewer.*-display :", display, "\\b")),
                stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
  }
  # Chromium for the BMC web console carries no DISPLAY on argv — it is
  # scoped by the per-session --user-data-dir marker instead.  NEVER a
  # host-wide pkill: other sessions (and the operator's own browser) run
  # the same binary name.  The pattern matches any chromium-family binary
  # name ("chromium" is a substring of "chromium-browser") plus the
  # session-unique profile marker.
  sid <- sub(":.*$", "", token_line)
  if (grepl("^[A-Za-z0-9_-]+$", sid)) {
    try(system2("pkill", c("-9", "-f",
                           paste0("[c]hromium.*\\.chromium-", sid)),
                stdout = FALSE, stderr = FALSE, wait = TRUE), silent = TRUE)
  }
  # Remove this session's protected VNC credential file, session meta, and
  # the Chromium profile dir — all scoped by the literal session id.
  if (grepl("^[A-Za-z0-9_-]+$", sid)) {
    tok_dir <- tryCatch(dirname(cops_site()$console_token_file),
                        error = function(e) "")
    if (nzchar(cops_or_dash(tok_dir, ""))) {
      try(unlink(file.path(tok_dir,
                          paste0(".", sid, c(".vncpw", ".meta")))),
          silent = TRUE)
      try(unlink(file.path(tok_dir, paste0(".chromium-", sid)),
                 recursive = TRUE), silent = TRUE)
      try(unlink(file.path(tok_dir, paste0(".", sid, ".paste.lock")),
                 recursive = TRUE), silent = TRUE)
    }
  }
  invisible(NULL)
}

# ---------------------------------------------------------------------------
# VNC text paste — Shift+Insert / PASTE TEXT
#
# The operator's clipboard text is injected as keystrokes into the session's
# own VNC viewer window via xdotool on that session's Xvfb display — never
# the VNC clipboard protocol (many BMC remote consoles do not implement it),
# never the VNC password path, and never a local shell.  The text is
# ephemeral: held in memory only for the injection and never written to
# disk, the Jobs journal, the audit log, or any API response.
# ---------------------------------------------------------------------------

#' Keystroke-injection tool used for VNC paste.
cops_vnc_paste_tool <- function() "xdotool"

#' Whether the injection tool exists on this host.
cops_vnc_paste_available <- function(which_fn = NULL) {
  if (is.null(which_fn)) which_fn <- Sys.which
  path <- tryCatch(which_fn(cops_vnc_paste_tool()), error = function(e) "")
  is.character(path) && length(path) >= 1L && nzchar(path[1L])
}

#' Locate the token-file line for a live session id (NULL when absent).
#' Session ids are [A-Za-z0-9_-] only, so a literal prefix match is safe.
.cops_console_session_line <- function(session_id) {
  tf <- cops_site()$console_token_file
  if (!file.exists(tf)) return(NULL)
  lines <- readLines(tf, warn = FALSE)
  hit <- grepl(paste0("^", session_id, ":"), lines, perl = TRUE)
  if (!any(hit)) NULL else lines[which(hit)[1L]]
}

#' Per-session metadata written at launch: `.<session_id>.meta` JSON inside
#' the console-token directory carrying console_type/display/rfb_port.
#' Paste needs the X display, which is not derivable from the token line.
.cops_console_write_session_meta <- function(session_id, res, type) {
  tok_dir <- dirname(cops_site()$console_token_file)
  meta <- list(console_type = type,
               display = cops_or_dash(res$display, ""),
               rfb_port = cops_or_dash(res$rfb_port, ""),
               created_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"))
  f <- file.path(tok_dir, paste0(".", session_id, ".meta"))
  tryCatch({
    writeLines(jsonlite::toJSON(meta, auto_unbox = TRUE), f)
    Sys.chmod(f, mode = "0600")
  }, error = function(e) cops_swallow_log("console session meta", e))
  invisible(f)
}

.cops_console_session_meta <- function(session_id) {
  tok_dir <- dirname(cops_site()$console_token_file)
  f <- file.path(tok_dir, paste0(".", session_id, ".meta"))
  if (!file.exists(f)) return(NULL)
  tryCatch(jsonlite::fromJSON(f), error = function(e) NULL)
}

#' Ownership: the console session id embeds `_s<auth_key>_` where the key
#' derives from the authenticated login session — a paste request must
#' carry the same auth session, so one operator cannot type into another's
#' console by guessing a session id.
.cops_console_paste_owns <- function(session_id, auth_session) {
  key <- cops_console_auth_key(auth_session)
  !is.null(key) && grepl(paste0("_s", key, "_"), session_id, fixed = TRUE)
}

#' Structured argv runner for xdotool — every argument is passed verbatim
#' through system2 (no shell, no interpolation).  `display` sets the
#' session-scoped DISPLAY so keystrokes can only land in that Xvfb.
.cops_console_xdotool_runner <- function(bin, args, display = "") {
  env <- if (nzchar(cops_or_dash(display, ""))) paste0("DISPLAY=", display) else NULL
  suppressWarnings(
    system2(bin, args, env = env, stdout = TRUE, stderr = TRUE, wait = TRUE))
}

#' Inject `text` as keystrokes into the viewer window on X display
#' `:<display>`.  `runner(bin, args, display=)` must invoke argv directly;
#' `alive()` is consulted between keystroke events — when the session goes
#' away it must return FALSE and injection aborts with
#' console_session_closed.
#'
#' Line endings normalize to \n; newline segments inject as `Return`, tab
#' segments as `Tab`; printable segments go through `xdotool type -- <text>`
#' so the payload is keyboard data only — never flag-bearing or shell input.
.cops_console_vnc_inject <- function(display, text, runner, delay_ms, alive) {
  text <- gsub("\r\n", "\n", text, fixed = TRUE)
  text <- gsub("\r", "\n", text, fixed = TRUE)
  lines <- strsplit(text, "\n", fixed = TRUE)[[1L]]

  # Locate the session's viewer window — scoped to THIS Xvfb display only;
  # on a session display the vncviewer window is the only visible client.
  dpy <- paste0(":", display)
  wids <- runner("xdotool", c("search", "--onlyvisible", "--name", "."),
                 display = dpy)
  wids <- wids[nzchar(trimws(wids))]
  if (length(wids) == 0L) stop("console_window_unavailable")
  runner("xdotool", c("windowactivate", "--sync", wids[1L]), display = dpy)

  delay <- as.character(max(0L, suppressWarnings(
    as.integer(cops_or_dash(delay_ms, 8L)))))
  for (li in seq_along(lines)) {
    if (!isTRUE(alive())) stop("console_session_closed")
    segs <- strsplit(lines[li], "\t", fixed = TRUE)[[1L]]
    for (si in seq_along(segs)) {
      if (nzchar(segs[si])) {
        runner("xdotool", c("type", "--clearmodifiers", "--delay", delay,
                            "--", segs[si]), display = dpy)
      }
      if (si < length(segs)) {
        if (!isTRUE(alive())) stop("console_session_closed")
        runner("xdotool", c("key", "--clearmodifiers", "Tab"), display = dpy)
      }
    }
    if (li < length(lines)) {
      if (!isTRUE(alive())) stop("console_session_closed")
      runner("xdotool", c("key", "--clearmodifiers", "Return"), display = dpy)
    }
  }
  invisible(TRUE)
}

#' Paste text into a live VNC console session — the authenticated entry
#' point for Shift+Insert / PASTE TEXT.
#'
#' Verifies the session exists, is a VNC console, and is owned by the
#' requesting authenticated session; resolves the session's own Xvfb
#' display; serializes one paste at a time per session; injects via
#' xdotool.  Returns list(ok=TRUE, data=list(bytes=<n>)) — byte metadata
#' only, the text is never echoed back or logged.
cops_console_vnc_paste <- function(session_id, text, actor = "",
                                   auth_session = "", runner = NULL,
                                   tool_available = NULL) {
  if (is.null(runner)) runner <- .cops_console_xdotool_runner

  session_id <- cops_or_dash(as.character(session_id)[1L], "")
  if (!nzchar(session_id) || !grepl("^[A-Za-z0-9_-]+$", session_id)) {
    return(cops_error("invalid_request", "Invalid console session id"))
  }
  text <- as.character(text)[1L]
  if (length(text) == 0L || is.na(text)) text <- ""

  max_bytes <- as.numeric(cops_site()$console_paste_max_bytes %||% 16384)
  nbytes <- suppressWarnings(
    nchar(text, type = "bytes", allowNA = TRUE, keepNA = FALSE))
  if (!is.finite(nbytes)) {
    return(cops_error("invalid_request", "Clipboard payload is not valid text"))
  }
  if (nbytes > max_bytes) {
    return(cops_error("paste_too_large",
                      sprintf("Paste exceeds the %d-byte console paste limit",
                              as.integer(max_bytes))))
  }

  # Session must exist (not expired/closed) and be a VNC console —
  # bmc_web, ssh and sol sessions are never paste targets.
  line <- .cops_console_session_line(session_id)
  if (is.null(line)) {
    return(cops_error("console_session_expired",
                      "Console session expired or unknown"))
  }
  stype <- sub("_.*$", "", session_id)
  if (!stype %in% c("vnc", "kvm")) {
    return(cops_error("console_wrong_type",
                      "Paste is only supported for VNC console sessions"))
  }

  # Ownership: session id embeds this login's auth key AND the login
  # session must still be valid and belong to the requesting actor.
  if (!isTRUE(.cops_console_paste_owns(session_id, auth_session))) {
    return(cops_error("console_session_forbidden",
                      "Console session is not owned by this login session"))
  }
  auth_row <- if (exists("cops_session_validate", mode = "function")) {
    tryCatch(cops_session_validate(auth_session, touch = FALSE),
             error = function(e) NULL)
  } else NULL
  if (is.null(auth_row)) {
    return(cops_error("console_session_expired",
                      "Authenticated session is no longer valid"))
  }
  if (!identical(as.character(auth_row$username[1L]), cops_or_dash(actor, ""))) {
    return(cops_error("console_session_forbidden",
                      "Console session is not owned by this actor"))
  }

  if (is.null(tool_available)) tool_available <- cops_vnc_paste_available()
  if (!isTRUE(tool_available)) {
    return(cops_error("paste_tool_missing",
                      sprintf("%s is not installed on the management host",
                              cops_vnc_paste_tool())))
  }

  # Resolve THIS session's X display from its launch metadata.
  meta <- .cops_console_session_meta(session_id)
  display <- suppressWarnings(
    as.integer(cops_or_dash(if (is.null(meta)) "" else meta$display, "")))
  if (is.na(display)) {
    return(cops_error("console_window_unavailable",
                      "The session's X display is not recorded"))
  }

  # One active paste per session — mkdir is an atomic mutex.
  lock_dir <- file.path(dirname(cops_site()$console_token_file),
                        paste0(".", session_id, ".paste.lock"))
  if (!dir.create(lock_dir, showWarnings = FALSE)) {
    return(cops_error("paste_busy",
                      "Another paste operation is in progress for this session"))
  }
  on.exit(unlink(lock_dir, recursive = TRUE, force = TRUE), add = TRUE)

  # Session closure during paste aborts injection immediately.
  alive <- function() !is.null(.cops_console_session_line(session_id))

  delay_ms <- as.integer(cops_site()$console_paste_key_delay_ms %||% 8L)
  node_name <- sub("_s[0-9a-f]{20}_.*$", "", session_id)
  node_name <- sub("^[A-Za-z]+_", "", node_name)
  res <- tryCatch({
    .cops_console_vnc_inject(display, text, runner, delay_ms, alive)
    list(ok = TRUE)
  }, error = function(e) {
    msg <- conditionMessage(e)
    if (identical(msg, "console_session_closed")) {
      cops_error("console_session_closed",
                 "Console session closed during paste")
    } else if (identical(msg, "console_window_unavailable")) {
      cops_error("console_window_unavailable",
                 "VNC viewer window is unavailable")
    } else {
      cops_error("paste_failed",
                 paste("Keystroke injection failed:", msg))
    }
  })

  # Audit metadata only — byte count, never the pasted text.
  tryCatch(
    cops_audit_log("console_vnc_paste", target = node_name,
                   reason = sprintf("%d bytes", as.integer(nbytes)),
                   result = if (isTRUE(res$ok)) "ok"
                            else cops_or_dash(res$error$status, "error"),
                   actor = actor, session_id = auth_session,
                   email = FALSE),
    error = function(e) NULL)

  if (!isTRUE(res$ok)) return(res)
  list(ok = TRUE,
       data = list(bytes = as.integer(nbytes),
                   chars = nchar(text, type = "chars", allowNA = TRUE,
                                 keepNA = FALSE)),
       error = NULL)
}
