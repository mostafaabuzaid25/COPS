# =============================================================================
# api_client.R — the ONLY place the frontend talks to the backend.
# =============================================================================
#
# Architectural contract (project rules 6 and 62):
#
#   * Shiny NEVER parses raw infrastructure output. It calls ksl_api_* and
#     receives already-normalized objects.
#   * Shiny NEVER runs scontrol / pdsh / ipmitool itself, and is never the
#     privileged execution engine (rule 56.10).
#   * Today the transport is SSH to hpcmaster1 invoking bin/ksl-collect.
#     In Phase 6 the transport becomes HTTPS to FastAPI. Only the private
#     ksl_transport_* functions below change; every caller stays identical.
#
# Security notes:
#   * Commands are built as argument VECTORS for system2(), never as shell
#     strings, so no user input can be interpolated into a shell (rule 56.2).
#   * Node names are validated here as defence-in-depth even though the backend
#     validates again against trusted inventory (rule 75).
#   * StrictHostKeyChecking is never disabled (rule 47).

KSL_CONFIG <- list(
  exec_host    = Sys.getenv("KSL_EXEC_HOST", "hpcmaster1"),
  collector    = Sys.getenv("KSL_COLLECTOR", "/opt/ksl-hpc-api/bin/ksl-collect"),
  racks_file   = Sys.getenv("KSL_RACKS", ""),
  ssh_timeout  = as.numeric(Sys.getenv("KSL_SSH_TIMEOUT", "180")),
  # Phase 6 switch: set KSL_API_BASE to move to the FastAPI transport.
  api_base     = Sys.getenv("KSL_API_BASE", "")
)

JSON_BEGIN <- "---KSL-JSON-BEGIN---"
JSON_END   <- "---KSL-JSON-END---"

# --- validation -------------------------------------------------------------

#' Validate a node name before it is ever passed to a command.
#' Mirrors app/services/validate.py. Returns NULL when invalid.
ksl_valid_node <- function(node) {
  if (is.null(node) || length(node) != 1 || is.na(node)) return(NULL)
  node <- tolower(trimws(as.character(node)))
  if (!nzchar(node)) return(NULL)
  if (nchar(node) > 63) return(NULL)
  if (!grepl("^[a-z0-9][a-z0-9.-]*$", node)) return(NULL)
  if (grepl("\\.\\.", node)) return(NULL)
  node
}

ksl_valid_jobid <- function(jobid) {
  if (is.null(jobid) || length(jobid) != 1 || is.na(jobid)) return(NULL)
  jobid <- trimws(as.character(jobid))
  if (!grepl("^[0-9]{1,18}(_[0-9]{1,10})?$", jobid)) return(NULL)
  jobid
}

# --- transport --------------------------------------------------------------

#' Extract the framed JSON document from mixed output.
#'
#' Every host in this environment prints a multi-line legal login banner on SSH
#' connection, which lands in the middle of stdout. The collector therefore
#' frames its JSON with explicit markers; we slice between them rather than
#' guessing where the banner ends.
ksl_extract_json <- function(lines) {
  if (length(lines) == 0) return(NULL)
  start <- which(trimws(lines) == JSON_BEGIN)
  end   <- which(trimws(lines) == JSON_END)
  if (length(start) == 0 || length(end) == 0) return(NULL)
  start <- start[1]; end <- end[length(end)]
  if (end <= start + 1) return(NULL)
  paste(lines[(start + 1):(end - 1)], collapse = "\n")
}

#' Run the collector on the execution host over SSH.
ksl_transport_ssh <- function(args) {
  ssh_args <- c(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=15",
    # StrictHostKeyChecking deliberately left at the system default (rule 47).
    KSL_CONFIG$exec_host,
    shQuote(KSL_CONFIG$collector),
    vapply(args, shQuote, character(1), USE.NAMES = FALSE)
  )
  out <- suppressWarnings(system2("ssh", args = ssh_args,
                                  stdout = TRUE, stderr = TRUE,
                                  timeout = KSL_CONFIG$ssh_timeout))
  status <- attr(out, "status")
  list(lines = out, status = if (is.null(status)) 0L else status)
}

#' Phase 6 placeholder: HTTPS transport to the FastAPI service.
#' Kept explicit so the migration path is visible rather than implied.
ksl_transport_http <- function(args) {
  stop("HTTP transport not implemented yet; unset KSL_API_BASE to use SSH")
}

# --- public API -------------------------------------------------------------

#' Normalized error object, shaped like the collector's own error envelope so
#' callers handle transport and backend failures identically (rule 46).
ksl_error <- function(status, message, detail = NULL) {
  list(ok = FALSE, data = NULL,
       error = list(status = status, message = message, detail = detail))
}

#' Call the backend and return the parsed envelope.
#'
#' Always returns a list with $ok, $data, $error. Never throws for ordinary
#' infrastructure failure, so the UI can render a normalized message instead of
#' an SSH transcript.
ksl_call <- function(command, args = character(0)) {
  stopifnot(is.character(command), length(command) == 1)
  argv <- c(command, args)
  if (nzchar(KSL_CONFIG$racks_file)) {
    argv <- c(argv, "--racks", KSL_CONFIG$racks_file)
  }

  result <- tryCatch(
    if (nzchar(KSL_CONFIG$api_base)) ksl_transport_http(argv)
    else ksl_transport_ssh(argv),
    error = function(e) list(lines = character(0), status = -1L,
                             message = conditionMessage(e))
  )

  json <- ksl_extract_json(result$lines)

  if (is.null(json)) {
    # No framed payload: transport itself failed. Surface the most useful
    # non-banner line rather than the whole banner.
    detail <- ksl_first_meaningful(result$lines)
    if (identical(result$status, 124L) || identical(result$status, -1L)) {
      return(ksl_error("timeout",
                       sprintf("Backend did not respond within %ss",
                               KSL_CONFIG$ssh_timeout), detail))
    }
    return(ksl_error("backend_unreachable",
                     sprintf("Could not reach the collector on %s",
                             KSL_CONFIG$exec_host), detail))
  }

  parsed <- tryCatch(jsonlite::fromJSON(json, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) {
    return(ksl_error("malformed_response",
                     "Backend returned unparseable JSON"))
  }
  if (isTRUE(parsed$ok)) return(parsed)

  err <- parsed$error
  ksl_error(if (!is.null(err$status)) err$status else "command_failed",
            if (!is.null(err$message)) err$message else "Backend reported an error",
            err$field)
}

#' First line that is not part of the shared SSH login banner.
ksl_first_meaningful <- function(lines) {
  if (length(lines) == 0) return(NULL)
  banner <- c("unauthorized access", "private system", "acceptable use",
              "strictly prohibited", "disciplinary action", "warning!",
              "criminal prosecution", "concurrence with",
              "case western reserve")
  for (raw in lines) {
    line <- trimws(raw)
    if (!nzchar(line)) next
    if (grepl("^\\*+$", line)) next
    low <- tolower(line)
    if (any(vapply(banner, function(b) grepl(b, low, fixed = TRUE),
                   logical(1)))) next
    return(line)
  }
  NULL
}

# --- typed endpoints --------------------------------------------------------
# These mirror the Phase 6 REST routes one-for-one (rule 39), so swapping the
# transport later needs no changes above this line.

#' GET /api/v1/health — collector self-check.
ksl_api_health <- function() ksl_call("health")

#' GET /api/v1/racks — rack layout only (static, cheap).
ksl_api_racks <- function() ksl_call("racks")

#' GET /api/v1/nodes — full normalized cluster snapshot.
ksl_api_cluster <- function(nodes = NULL, include_slow = TRUE) {
  args <- character(0)
  if (!is.null(nodes) && length(nodes) > 0) {
    valid <- Filter(Negate(is.null), lapply(nodes, ksl_valid_node))
    if (length(valid) == 0) {
      return(ksl_error("invalid_request", "No valid node names supplied"))
    }
    args <- c(args, "--nodes", paste(unlist(valid), collapse = ","))
  }
  if (!include_slow) args <- c(args, "--no-slow")
  ksl_call("cluster", args)
}

#' GET /api/v1/nodes/{node} — node detail for the drawer.
ksl_api_node <- function(node) {
  node <- ksl_valid_node(node)
  if (is.null(node)) return(ksl_error("invalid_request", "Invalid node name"))
  ksl_call("node", node)
}

#' GET /api/v1/nodes/{node}/jobs — jobs on one node.
ksl_api_node_jobs <- function(node) {
  node <- ksl_valid_node(node)
  if (is.null(node)) return(ksl_error("invalid_request", "Invalid node name"))
  ksl_call("jobs", node)
}

#' GET /api/v1/jobs/{jobid} — job detail.
#'
#' include_sensitive exposes the job's command line and working directory and
#' must stay role-gated (rule 21); it defaults to FALSE.
ksl_api_job <- function(jobid, include_sensitive = FALSE) {
  jobid <- ksl_valid_jobid(jobid)
  if (is.null(jobid)) return(ksl_error("invalid_request", "Invalid job id"))
  args <- jobid
  if (isTRUE(include_sensitive)) args <- c(args, "--include-sensitive")
  ksl_call("job", args)
}
