# Typed data-owner boundary. All persistence remains in canonical COPS helpers.
# Caller supplies an independent, fresh session/capability resolver.
cops_data_domain_app <- function(service_token, inventory_path, authorize) {
  scalar <- function(x, max = 1024L, blank = TRUE) {
    is.character(x) && length(x) == 1L && !is.na(x) &&
      nchar(x, type = "bytes") <= max && (blank || nzchar(x)) &&
      !grepl("[[:cntrl:]]", x)
  }
  object <- function(x) is.list(x) && (length(x) == 0L ||
    (!is.null(names(x)) && all(nzchar(names(x))) && !anyDuplicated(names(x))))
  if (!scalar(service_token, 64L, FALSE) ||
      !grepl("^[a-f0-9]{64}$", service_token)) stop("invalid service token")
  if (!scalar(inventory_path, 4096L, FALSE) || !startsWith(inventory_path, "/"))
    stop("inventory path must be absolute")
  if (!is.function(authorize)) stop("authorization resolver is required")
  token_raw <- charToRaw(service_token)
  token_ok <- function(value) {
    if (!scalar(value, 64L, FALSE) || !grepl("^[a-f0-9]{64}$", value)) return(FALSE)
    # Fixed-size XOR comparison; same repository auth-core approach, with no
    # content-dependent early return after format/length validation.
    diff <- bitwXor(as.integer(token_raw), as.integer(charToRaw(value)))
    sum(diff) == 0L
  }
  response <- function(status, data = NULL, code = NULL, message = NULL,
                       request_id = NULL) {
    list(status = as.integer(status), headers = list(
      "Content-Type" = "application/json", "Cache-Control" = "no-store",
      "X-Content-Type-Options" = "nosniff"), body = jsonlite::toJSON(
        list(ok = status < 400L, data = data,
             error = if (is.null(code)) NULL else list(
               code = code, message = message, status = as.integer(status)),
             request_id = request_id), auto_unbox = TRUE, null = "null",
        dataframe = "rows", na = "null"))
  }
  call <- function(req) {
    id <- NULL
    if (!token_ok(req$HTTP_X_COPS_SERVICE))
      return(response(401L, code = "service_unauthorized", message = "Service authentication required"))
    method <- req$REQUEST_METHOD
    path <- req$PATH_INFO
    if (identical(method, "GET") && identical(path, "/v1/health"))
      return(response(200L, list(service = "cops-data-domain", status = "ready",
                                 scope = "inventory-row")))
    if (!identical(path, "/v1/operations"))
      return(response(404L, code = "not_found", message = "Operation endpoint not found"))
    if (!identical(method, "POST"))
      return(response(405L, code = "method_not_allowed", message = "POST required"))
    bad <- function() response(400L, code = "invalid_request", message = "Invalid typed operation request", request_id = id)
    tryCatch({
      length_header <- req$CONTENT_LENGTH
      if (!is.null(length_header) && nzchar(as.character(length_header))) {
        n <- suppressWarnings(as.numeric(length_header))
        if (length(n) != 1L || !is.finite(n) || n < 0 || n != floor(n) || n > 262144L)
          return(bad())
      }
      content_type <- req$CONTENT_TYPE
      if (!scalar(content_type, 128L, FALSE) ||
          !grepl("^application/json([[:space:]]*;.*)?$", tolower(content_type))) return(bad())
      body <- req$rook.input$read(262145L)
      if (is.raw(body)) body <- rawToChar(body)
      if (!is.character(body) || length(body) != 1L || nchar(body, type = "bytes") > 262144L)
        return(bad())
      payload <- tryCatch(jsonlite::fromJSON(body, simplifyVector = FALSE), error = function(e) NULL)
      if (!object(payload) || !setequal(names(payload), c("operation", "args", "request_id")) ||
          !scalar(payload$request_id, 128L, FALSE) ||
          !grepl("^[A-Za-z0-9][A-Za-z0-9_.:-]*$", payload$request_id)) return(bad())
      id <- payload$request_id
      operation <- payload$operation
      if (!scalar(operation, 64L, FALSE) ||
          !operation %in% c("inventory.row.read", "inventory.row.save",
                            "inventory.row.remove", "inventory.live.dirty",
                            "inventory.live.sync", "inventory.maintenance")) return(bad())
      args <- payload$args
      if (!object(args)) return(bad())
      capability <- switch(operation,
        "inventory.row.read" = "inventory:view",
        "inventory.live.dirty" = c("inventory:view", "inventory:live"),
        "inventory.live.sync" = c("inventory:view", "inventory:live"),
        "inventory.maintenance" = "inventory:live",
        "*")
      auth <- tryCatch(authorize(req, capability), error = function(e) NULL)
      if (is.null(auth))
        return(response(503L, code = "authorization_unavailable", message = "Authorization unavailable", request_id = id))
      if (!scalar(auth$actor, 256L, FALSE) ||
          (!is.null(auth$status) && !identical(as.integer(auth$status), 200L))) {
        status <- if (!is.null(auth$status) && auth$status %in% c(401L, 403L, 503L)) as.integer(auth$status) else 403L
        return(response(status, code = "access_denied", message = "Session or permission denied", request_id = id))
      }
      if (operation == "inventory.live.dirty") {
        if (length(args)) return(bad())
        cops_inventory_live_dirty(inventory_path)
        return(response(200L, list(dirty = TRUE), request_id = id))
      }
      if (operation == "inventory.live.sync") {
        if (any(!names(args) %in% "force") ||
            (!is.null(args$force) && (!is.logical(args$force) ||
             length(args$force) != 1L || is.na(args$force)))) return(bad())
        res <- if (isTRUE(args$force)) cops_inventory_live_sync(inventory_path)
          else cops_inventory_live_sync_maybe(inventory_path)
        if (is.null(res)) return(response(503L, code = "inventory_unavailable",
            message = "Inventory sync unavailable", request_id = id))
        changed <- if (is.list(res)) isTRUE(res$changed) else isTRUE(res)
        return(response(200L, list(changed = changed), request_id = id))
      }
      if (operation == "inventory.maintenance") {
        if (length(args)) return(bad())
        cops_inventory_maintenance(inventory_path)
        return(response(200L, list(done = TRUE), request_id = id))
      }
      if (operation == "inventory.row.read") {
        if (!identical(names(args), "hostname") || !scalar(args$hostname, 255L, FALSE)) return(bad())
        row <- cops_inventory_row_by_hostname(args$hostname)
        return(response(200L, row, request_id = id))
      }
      if (operation == "inventory.row.remove") {
        if (any(!names(args) %in% c("asset_id", "hostname", "expected", "expected_fields"))) return(bad())
        ids <- intersect(c("asset_id", "hostname"), names(args))
        if (!length(ids) || !all(vapply(args[ids], function(x) scalar(x, 255L, FALSE), logical(1)))) return(bad())
        fields <- COPS_INVENTORY_FILE_COLUMNS
        for (key in intersect(c("expected", "expected_fields"), names(args))) {
          if (key == "expected" && !is.null(args$expected) &&
              (!object(args$expected) || any(!names(args$expected) %in% fields) ||
               !all(vapply(args$expected, scalar, logical(1))))) return(bad())
          if (key == "expected_fields" && !is.null(args$expected_fields)) {
            values <- unlist(args$expected_fields, use.names = FALSE)
            if (!is.character(values) || anyNA(values) || any(!values %in% fields)) return(bad())
            args$expected_fields <- values
          }
        }
        args$remove <- TRUE
      } else {
        allowed <- c("asset_id", "hostname", "bmc_ip", "row", "expected", "expected_fields",
                     "live_bound", "must_create", "inherit_blank", "missing_conflict",
                     "strict_bmc", "create_infra")
        if (any(!names(args) %in% allowed) || !object(args$row) ||
            !any(vapply(args[intersect(names(args), c("asset_id", "hostname", "bmc_ip"))],
                        function(x) scalar(x, 255L, FALSE), logical(1)))) return(bad())
        fields <- COPS_INVENTORY_FILE_COLUMNS
        maps <- intersect(c("row", "expected"), names(args))
        for (key in maps) {
          if (!is.null(args[[key]]) && (!object(args[[key]]) ||
              any(!names(args[[key]]) %in% fields) ||
              !all(vapply(args[[key]], scalar, logical(1))))) return(bad())
        }
        for (key in intersect(c("asset_id", "hostname", "bmc_ip"), names(args)))
          if (!scalar(args[[key]], 255L)) return(bad())
        for (key in intersect(c("live_bound", "must_create", "missing_conflict", "strict_bmc", "create_infra"), names(args)))
          if (!is.logical(args[[key]]) || length(args[[key]]) != 1L || is.na(args[[key]])) return(bad())
        for (key in intersect(c("expected_fields", "inherit_blank"), names(args))) {
          values <- unlist(args[[key]], use.names = FALSE)
          if (!is.character(values) || anyNA(values) || any(!values %in% fields)) return(bad())
          args[[key]] <- values
        }
      }
      args$path <- inventory_path
      args$actor <- auth$actor
      args$op <- if (identical(operation, "inventory.row.remove"))
        "inventory_row_delete" else "inventory_row_save"
      args$live_keys <- cops_inventory_live_keys()
      args$live_hosts <- cops_inventory_live_hosts()
      result <- do.call(cops_inventory_mutate_asset, args)
      if (!isTRUE(result$ok)) {
        reason <- result$error
        presentable <- is.character(reason) && length(reason) == 1L &&
          !is.na(reason) && nzchar(reason)
        unavailable <- presentable && grepl("busy|unavailable", reason, ignore.case = TRUE)
        return(response(if (unavailable) 503L else 409L,
          code = if (unavailable) "inventory_unavailable" else "inventory_conflict",
          message = if (unavailable) "Inventory service unavailable"
            else if (presentable) reason else "Inventory row conflicts with current state",
          request_id = id))
      }
      response(200L, result, request_id = id)
    }, error = function(e) response(503L, code = "operation_failed",
        message = "Data operation unavailable", request_id = id))
  }
  list(call = call)
}
