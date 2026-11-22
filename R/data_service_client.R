# Private typed database transport. Errors never fall back to local SQLite.
COPS_DATA_MAX_REQUEST_BYTES <- 256L * 1024L
COPS_DATA_MAX_RESPONSE_BYTES <- 1024L * 1024L
COPS_DATA_OPERATIONS <- c("inventory.row.read", "inventory.row.save",
                          "inventory.row.remove", "inventory.live.dirty",
                          "inventory.live.sync", "inventory.maintenance")

cops_data_enabled <- function() {
  value <- cops_site()$data_service_url
  is.character(value) && length(value) == 1L && !is.na(value) && nzchar(value)
}

.cops_data_scalar <- function(value) {
  is.character(value) && length(value) == 1L && !is.na(value) && nzchar(value)
}

.cops_data_endpoint <- function(value) {
  if (!.cops_data_scalar(value) || grepl("[[:space:][:cntrl:]]", value)) stop("invalid data service endpoint")
  parts <- regmatches(value, regexec("^(https?)://([A-Za-z0-9.-]+|\\[[0-9A-Fa-f:]+\\])(?::([0-9]+))?(/[A-Za-z0-9_./-]*)?$", value, perl = TRUE))[[1L]]
  if (!length(parts)) stop("invalid data service endpoint")
  if (parts[[2L]] == "http" && parts[[3L]] != "127.0.0.1") stop("unencrypted data service requires loopback")
  if (nzchar(parts[[4L]]) && (as.double(parts[[4L]]) < 1 || as.double(parts[[4L]]) > 65535)) stop("invalid data service port")
  sub("/+$", "", value)
}

.cops_data_token <- function(path) {
  if (!.cops_data_scalar(path) || !startsWith(path, "/") || !file.exists(path) || nzchar(Sys.readlink(path))) stop("invalid data service credential file")
  info <- file.info(path)
  if (isTRUE(info$isdir) || is.na(info$mode) || bitwAnd(as.integer(info$mode), 511L) != 384L ||
      !identical(info$uname, unname(Sys.info()[["effective_user"]])) || info$size > 65L) stop("data service credential must be owner-only")
  token <- trimws(paste(readLines(path, warn = FALSE), collapse = "\n"))
  if (!grepl("^[0-9a-f]{64}$", token)) stop("invalid data service credential")
  token
}

.cops_data_error <- function(code, message) list(ok = FALSE, data = NULL, error = list(code = code, message = message))

.cops_data_daemon_cred <- function(path) {
  if (!.cops_data_scalar(path) || !startsWith(path, "/") || !file.exists(path) || nzchar(Sys.readlink(path))) stop("invalid daemon credential file")
  info <- file.info(path)
  if (isTRUE(info$isdir) || is.na(info$mode) || bitwAnd(as.integer(info$mode), 511L) != 384L ||
      !identical(info$uname, unname(Sys.info()[["effective_user"]])) || info$size > 130L) stop("daemon credential must be owner-only")
  cred <- trimws(paste(readLines(path, warn = FALSE), collapse = "\n"))
  if (!grepl("^[a-z0-9-]{1,64}:[a-f0-9]{64}$", cred)) stop("invalid daemon credential")
  cred
}

cops_data_request <- function(operation, args, session_token) {
  if (!.cops_data_scalar(session_token) || nchar(session_token, type = "bytes") > 4096L || grepl("[[:cntrl:][:space:]]", session_token))
    return(.cops_data_error("invalid_request", "Invalid data service session"))
  .cops_data_send(operation, args, paste0("X-COPS-Session: ", session_token))
}

cops_data_daemon_request <- function(operation, args) {
  cred <- tryCatch(.cops_data_daemon_cred(cops_site()$data_service_daemon_file),
                   error = function(e) NULL)
  if (is.null(cred)) return(.cops_data_error("daemon_unavailable", "Daemon credential unavailable"))
  .cops_data_send(operation, args, paste0("X-COPS-Daemon: ", cred))
}

.cops_data_send <- function(operation, args, auth_header) {
  tryCatch({
    if (!.cops_data_scalar(operation) || !operation %in% COPS_DATA_OPERATIONS) stop("unsupported data service operation")
    if (!is.list(args) || (length(args) && (is.null(names(args)) || any(!nzchar(names(args)))))) stop("operation arguments must be named")
    site <- cops_site()
    endpoint <- .cops_data_endpoint(site$data_service_url)
    token <- .cops_data_token(site$data_service_token_file)
    timeout <- site$data_service_timeout_s
    if (is.null(timeout)) timeout <- 15
    if (!is.numeric(timeout) || length(timeout) != 1L || !is.finite(timeout) || timeout <= 0 || timeout > 60) stop("invalid data service timeout")
    random <- file("/dev/urandom", "rb", raw = TRUE)
    request_id <- tryCatch(paste(sprintf("%02x", as.integer(readBin(random, "raw", n = 16L))), collapse = ""), finally = close(random))
    if (nchar(request_id) != 32L) stop("request identity unavailable")
    body <- jsonlite::toJSON(list(operation = operation, args = if (length(args)) args else structure(list(), names = character()), request_id = request_id), auto_unbox = TRUE, null = "null")
    if (nchar(body, type = "bytes") > COPS_DATA_MAX_REQUEST_BYTES) stop("data service request exceeds size limit")
    handle <- curl::new_handle()
    curl::handle_setopt(handle, customrequest = "POST", postfields = body,
      followlocation = FALSE, maxredirs = 0L, proxy = "", timeout = timeout,
      connecttimeout = min(timeout, 5), ssl_verifypeer = TRUE, ssl_verifyhost = 2L,
      httpheader = c("Content-Type: application/json", "Accept: application/json",
                     paste0("X-COPS-Service: ", token), auth_header))
    if (!is.null(site$data_service_ca_file) && nzchar(site$data_service_ca_file)) curl::handle_setopt(handle, cainfo = site$data_service_ca_file)
    chunks <- list()
    bytes <- 0L
    response <- suppressWarnings(curl::curl_fetch_stream(paste0(endpoint, "/v1/operations"), function(chunk) {
      bytes <<- bytes + length(chunk)
      if (bytes > COPS_DATA_MAX_RESPONSE_BYTES) stop("data service response exceeds size limit")
      chunks[[length(chunks) + 1L]] <<- chunk
      TRUE
    }, handle = handle))
    if (response$status_code >= 300L && response$status_code < 400L) stop("data service redirects are prohibited")
    if (is.null(response$type) || !grepl("^application/json(?:;|$)", response$type, ignore.case = TRUE, perl = TRUE)) stop("invalid data service response type")
    result <- jsonlite::fromJSON(rawToChar(do.call(c, chunks)), simplifyVector = FALSE)
    if (!is.list(result) || !is.logical(result$ok) || length(result$ok) != 1L || is.na(result$ok) ||
        !(identical(result$request_id, request_id) || (!isTRUE(result$ok) && response$status_code >= 400L && is.null(result$request_id)))) stop("invalid data service response envelope")
    if (isTRUE(result$ok) && (response$status_code < 200L || response$status_code >= 300L)) stop("data service response status mismatch")
    result
  }, error = function(e) .cops_data_error("data_service_unavailable", "Database service request failed; no local fallback was used."))
}

cops_data_inventory_row <- function(hostname, session_token) {
  result <- cops_data_request("inventory.row.read", list(hostname = hostname), session_token)
  if (!isTRUE(result$ok)) stop("Database service inventory read failed")
  result$data
}

cops_data_inventory_save <- function(args, session_token) {
  result <- cops_data_request("inventory.row.save", args, session_token)
  if (isTRUE(result$ok)) return(result$data)
  list(ok = FALSE, error = result$error$message, error_code = result$error$code)
}

cops_data_inventory_remove <- function(args, session_token) {
  result <- cops_data_request("inventory.row.remove", args, session_token)
  if (isTRUE(result$ok)) return(result$data)
  list(ok = FALSE, error = result$error$message, error_code = result$error$code)
}

# Transport seam for the canonical inventory writers: when the data service
# is configured the typed remote operation carries the caller's session token
# for fresh server-side authorization; otherwise the local mutation runs.
# Server-injected fields (actor/op/live_keys/live_hosts) are never sent, and a
# remote failure reports ok=FALSE — it never falls back to a local write.
COPS_DATA_SERVER_FIELDS <- c("actor", "op", "live_keys", "live_hosts")

cops_inventory_mutate_routed <- function(path, args, session_token) {
  if (!cops_data_enabled())
    return(do.call(cops_inventory_mutate_asset, c(list(path = path), args)))
  remote <- args[setdiff(names(args), c(COPS_DATA_SERVER_FIELDS, "remove"))]
  if (isTRUE(args$remove))
    return(cops_data_inventory_remove(remote, session_token))
  cops_data_inventory_save(remote, session_token)
}

cops_inventory_row_routed <- function(hostname, session_token) {
  if (cops_data_enabled())
    return(cops_data_inventory_row(hostname, session_token))
  cops_inventory_row_by_hostname(hostname)
}

# Live-truth reconcile seam. Session-scoped triggers (exports, editor open)
# carry the operator session; collector/edge marks and the maintenance pass
# are daemon calls — the owner fixes the actor and capability per daemon name.
cops_inventory_live_dirty_routed <- function() {
  if (cops_data_enabled()) {
    res <- cops_data_daemon_request("inventory.live.dirty", list())
    return(invisible(isTRUE(res$ok)))
  }
  cops_inventory_live_dirty()
}

cops_inventory_live_sync_routed <- function(path = NULL, session_token,
                                            force = TRUE) {
  if (cops_data_enabled()) {
    res <- cops_data_request("inventory.live.sync", list(force = isTRUE(force)),
                             session_token)
    if (!isTRUE(res$ok)) return(invisible(FALSE))
    return(invisible(isTRUE(res$data$changed)))
  }
  if (force) return(invisible(cops_inventory_live_sync(path)))
  invisible(cops_inventory_live_sync_maybe(path))
}

cops_inventory_maintenance_routed <- function(path = NULL) {
  if (cops_data_enabled()) {
    res <- cops_data_daemon_request("inventory.maintenance", list())
    return(invisible(isTRUE(res$ok)))
  }
  cops_inventory_maintenance(path)
}
