KSL_CONSOLE_TOKEN_FILE <- "/etc/ksl-hpc-ops/kvm-tokens"
KSL_CONSOLE_TTL <- 3600

#' Start a COPS console session for a node.
#'
#' Currently implemented type is "kvm" (remote iDRAC VNC via noVNC).
#' Returns a list with session_id, viewer_url, node, console_type, target,
#' and expires_at.
ksl_console_start <- function(node, type = "kvm") {
  if (!is.character(node) || !nzchar(node)) {
    stop("Invalid node name")
  }
  if (type != "kvm") {
    stop("Console type '", type, "' is not yet implemented")
  }

  data <- ksl_cache_read()
  n <- if (!is.null(data) && !is.null(data$nodes)) data$nodes[[node]] else NULL
  bmc_ip <- if (!is.null(n)) ksl_or_dash(n$bmc_ip, "") else ""
  if (!nzchar(bmc_ip)) {
    stop("BMC IP not known for node ", node)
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
  cat(session_id, ": ", bmc_ip, ":5901\n", sep = "",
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
    target = paste0(bmc_ip, ":5901"),
    expires_at = as.character(Sys.time() + KSL_CONSOLE_TTL)
  )
}

#' Remove all token file entries for a node.
ksl_console_remove_by_node <- function(node) {
  if (!file.exists(KSL_CONSOLE_TOKEN_FILE)) return(invisible(NULL))
  lines <- readLines(KSL_CONSOLE_TOKEN_FILE)
  keep <- !grepl(node, lines, fixed = TRUE)
  writeLines(lines[keep], KSL_CONSOLE_TOKEN_FILE)
  invisible(NULL)
}

#' Stop a console session by session_id.
ksl_console_stop <- function(session_id) {
  if (!file.exists(KSL_CONSOLE_TOKEN_FILE)) return(invisible(NULL))
  lines <- readLines(KSL_CONSOLE_TOKEN_FILE)
  keep <- !grepl(paste0("^", gsub("([.^$|+?()\\[\\]{*\\}])", "\\\\\\1", session_id), ":"), lines)
  writeLines(lines[keep], KSL_CONSOLE_TOKEN_FILE)
  invisible(NULL)
}

#' Remove console tokens whose session IDs encode expired timestamps.
ksl_console_cleanup <- function() {
  if (!file.exists(KSL_CONSOLE_TOKEN_FILE)) return(invisible(NULL))
  lines <- readLines(KSL_CONSOLE_TOKEN_FILE)
  if (length(lines) == 0) return(invisible(NULL))
  # Each token line looks like: kvm_node_172424_123456: 192.168.x.y:5901
  ts <- sapply(strsplit(sapply(strsplit(lines, ":"), "[", 1), "_"), function(x) {
    t <- x[length(x) - 1]
    suppressWarnings(as.numeric(t) / 1e6)
  })
  cutoff <- as.numeric(Sys.time()) - KSL_CONSOLE_TTL
  keep <- sapply(ts, function(x) !is.na(x) && x >= cutoff)
  writeLines(lines[keep], KSL_CONSOLE_TOKEN_FILE)
  invisible(NULL)
}
