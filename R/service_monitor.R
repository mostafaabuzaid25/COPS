# R/service_monitor.R — lightweight watched-systemd-service collection plane

COPS_SERVICE_STATUS_MAX_AGE_SECONDS <- 150L

cops_service_status_path <- function() {
  root <- Sys.getenv("COPS_COLLECTION_DIR", "")
  if (!nzchar(root) && exists("COPS_COLLECTION_FILE")) {
    root <- dirname(dirname(COPS_COLLECTION_FILE))
  }
  if (!nzchar(root)) root <- "/etc/cops-hpc-ops/collection"
  file.path(root, "services", "watched.json")
}

cops_service_status_read <- function(path = cops_service_status_path()) {
  if (!file.exists(path)) return(NULL)
  tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE), error = function(error) NULL)
}

cops_service_status_write <- function(snapshot, path = cops_service_status_path()) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  text <- jsonlite::toJSON(snapshot, auto_unbox = TRUE, pretty = TRUE, null = "null", na = "null")
  if (exists("cops_write_text_atomic", mode = "function")) {
    cops_write_text_atomic(text, path)
  } else {
    tmp <- tempfile("watched-services-", tmpdir = dirname(path))
    on.exit(unlink(tmp), add = TRUE)
    writeLines(text, tmp, useBytes = TRUE)
    if (!file.rename(tmp, path)) stop("Unable to publish watched-service snapshot")
  }
  invisible(path)
}

cops_service_node_collection_state <- function(node) {
  sources <- node[["sources"]] %||% list()
  ssh_source <- sources[["ssh"]] %||% list()
  ssh <- node[["ssh"]] %||% list()
  bmc <- node[["bmc"]] %||% list()
  power <- tolower(cops_or_dash(node[["power"]], bmc[["power_state"]] %||% "unknown"))
  ssh_state <- tolower(cops_or_dash(ssh_source[["state"]], ssh[["state"]] %||% "missing"))
  ssh_status <- tolower(cops_or_dash(node[["ssh_status"]], ssh[["status"]] %||% "unknown"))
  if (identical(power, "off")) return("NODE_UNREACHABLE")
  if (identical(ssh_state, "stale")) return("COLLECTION_STALE")
  if (ssh_status %in% c("reachable", "ok") && !ssh_state %in% c("failed", "error")) {
    return("COLLECTABLE")
  }
  "NODE_UNREACHABLE"
}

cops_service_watch_plan <- function(data, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  rules <- DBI::dbGetQuery(con,
    "SELECT * FROM notification_rules
     WHERE enabled = 1 AND deleted_at IS NULL AND condition_type = 'service_availability'")
  nodes <- data$nodes %||% list()
  plan <- setNames(vector("list", length(nodes)), names(nodes))
  if (!nrow(rules)) return(list(rules = rules, nodes = list()))
  for (i in seq_len(nrow(rules))) {
    rule <- as.list(rules[i, , drop = FALSE])
    service <- cops_or_dash(rule$service_name, "")
    if (!cops_service_name_valid(service)) next
    scoped <- names(nodes)[vapply(nodes, function(node) {
      isTRUE(cops_rule_node_in_scope(node, rule, nodes))
    }, logical(1))]
    if (identical(cops_or_dash(rule$service_expectation, "selected_scope"), "observed")) {
      rows <- cops_service_catalog_rows(con, service)
      scoped <- intersect(scoped, unique(rows$hostname))
    }
    for (hostname in scoped) plan[[hostname]] <- unique(c(plan[[hostname]], service))
  }
  plan <- plan[lengths(plan) > 0]
  list(rules = rules, nodes = plan)
}

cops_service_monitor_command <- function(services) {
  services <- unique(as.character(services))
  if (!length(services) || !all(vapply(services, cops_service_name_valid, logical(1)))) {
    stop("Watched service set contains an invalid unit name")
  }
  units <- paste(vapply(services, shQuote, ""), collapse = " ")
  paste0(
    "if ! command -v systemctl >/dev/null 2>&1; then printf '__COPS_NO_SYSTEMD__\\n'; exit 0; fi; ",
    "for s in ", units, "; do ",
    "v=$(systemctl show \"$s\" --no-pager --property=LoadState,ActiveState,SubState,UnitFileState,Result 2>/dev/null); ",
    "load=$(printf '%s\\n' \"$v\" | sed -n 's/^LoadState=//p'); ",
    "active=$(printf '%s\\n' \"$v\" | sed -n 's/^ActiveState=//p'); ",
    "sub=$(printf '%s\\n' \"$v\" | sed -n 's/^SubState=//p'); ",
    "file=$(printf '%s\\n' \"$v\" | sed -n 's/^UnitFileState=//p'); ",
    "result=$(printf '%s\\n' \"$v\" | sed -n 's/^Result=//p'); ",
    "printf '__COPS_SVC__\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \"$s\" \"$load\" \"$active\" \"$sub\" \"$file\" \"$result\"; done")
}

# Watched-service queries go over the node exporter HTTP API — no SSH/pdsh.
# Each host is asked once for the watched unit set and the response is
# emitted as "host: __COPS_SVC__\t..." lines identical to the legacy pdsh
# output, so cops_service_monitor_parse() consumes it unchanged.
cops_service_exporter_collect <- function(hosts, services, fanout = 32L,
                                          connect_timeout = 8,
                                          command_timeout = 20) {
  port <- suppressWarnings(as.integer(Sys.getenv("COPS_EXPORTER_PORT", "3835")))
  if (is.na(port) || port < 1L) port <- 3835L
  names_param <- paste(utils::URLencode(services, reserved = TRUE), collapse = ",")

  fetch_host <- function(host) {
    url <- cops_agent_url_for_host(host, sprintf(
      "/api/v1/services?names=%s", names_param), port)
    ca <- cops_agent_ca()
    handle <- curl::new_handle(timeout = command_timeout,
                               connecttimeout = connect_timeout,
                               cainfo = if (!is.null(ca)) ca else NULL)
    resp <- tryCatch(curl::curl_fetch_memory(url, handle = handle),
                     error = function(e) e)
    if (inherits(resp, "error") || resp$status_code != 200L) {
      msg <- if (inherits(resp, "error")) conditionMessage(resp) else
        sprintf("HTTP %d", resp$status_code)
      return(list(host = host, err = msg))
    }
    parsed <- tryCatch(jsonlite::fromJSON(rawToChar(resp$content),
                                          simplifyVector = FALSE),
                       error = function(e) NULL)
    if (is.null(parsed) || !isTRUE(parsed$ok)) {
      status <- if (!is.null(parsed$error$status)) parsed$error$status else ""
      if (identical(status, "unsupported"))
        return(list(host = host, no_systemd = TRUE))
      return(list(host = host, err = cops_or_dash(parsed$error$message,
                                                  "exporter error")))
    }
    list(host = host, services = parsed$data$services %||% list())
  }

  results <- if (requireNamespace("parallel", quietly = TRUE) &&
                 length(hosts) > 1L) {
    parallel::mclapply(hosts, fetch_host,
                       mc.cores = max(1L, min(fanout, 32L)))
  } else {
    lapply(hosts, fetch_host)
  }

  out_lines <- character(0)
  err_lines <- character(0)
  for (r in results) {
    if (is.null(r)) next
    if (isTRUE(r$no_systemd)) {
      out_lines <- c(out_lines, sprintf("%s: __COPS_NO_SYSTEMD__", r$host))
      next
    }
    if (!is.null(r$err)) {
      err_lines <- c(err_lines, sprintf("%s: %s", r$host, r$err))
      next
    }
    for (svc in r$services) {
      out_lines <- c(out_lines, sprintf(
        "%s: __COPS_SVC__\t%s\t%s\t%s\t%s\t%s\t%s",
        r$host, cops_or_dash(svc$name, ""),
        cops_or_dash(svc$load_state, ""),
        cops_or_dash(svc$active_state, ""),
        cops_or_dash(svc$sub_state, ""),
        cops_or_dash(svc$unit_file_state, ""),
        cops_or_dash(svc$result, "")))
    }
  }
  list(status = 0L, stdout = paste(out_lines, collapse = "\n"),
       stderr = paste(err_lines, collapse = "\n"))
}

cops_service_group_pdsh_lines <- function(text) {
  grouped <- list()
  for (line in strsplit(cops_or_dash(text, ""), "\n", fixed = TRUE)[[1]]) {
    if (!nzchar(line)) next
    match <- regmatches(line, regexec("^pdsh@[^:]+: ([^:]+): (.*)$", line))[[1]]
    if (length(match) != 3L) {
      match <- regmatches(line, regexec("^([^:]+): (.*)$", line))[[1]]
    }
    if (length(match) == 3L) grouped[[match[2]]] <- c(grouped[[match[2]]], match[3])
  }
  grouped
}

cops_service_monitor_parse <- function(result, hosts, services, now = Sys.time()) {
  now_text <- format(now, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  nodes <- setNames(vector("list", length(hosts)), hosts)
  for (host in hosts) nodes[[host]] <- list()
  grouped <- cops_service_group_pdsh_lines(
    paste(cops_or_dash(result$stdout, ""), cops_or_dash(result$stderr, ""), sep = "\n"))
  for (host in hosts) {
    lines <- grouped[[host]] %||% character()
    no_systemd <- any(grepl("__COPS_NO_SYSTEMD__", lines, fixed = TRUE))
    for (service in services) {
      matching <- grep(paste0("^__COPS_SVC__\\t", gsub("([.])", "\\\\\\1", service), "\\t"),
                       lines, value = TRUE, perl = TRUE)
      if (!length(matching)) {
        state <- if (no_systemd) "UNKNOWN" else "NODE_UNREACHABLE"
        nodes[[host]][[service]] <- list(service_name = service,
          collection_status = state, normalized_state = state, collected_at = now_text)
        next
      }
      fields <- strsplit(matching[length(matching)], "\t", fixed = TRUE)[[1]]
      fields <- c(fields, rep("", max(0L, 7L - length(fields))))
      normalized <- cops_service_normalize_state(fields[3], fields[4], fields[5], fields[6], fields[7])
      nodes[[host]][[service]] <- list(service_name = service,
        load_state = fields[3], active_state = fields[4], sub_state = fields[5],
        unit_file_state = fields[6], result = fields[7],
        collection_status = "COLLECTED", normalized_state = normalized,
        collected_at = now_text)
    }
  }
  list(generated_at = now_text, duration_seconds = NA_real_, nodes = nodes)
}

# Run at most one fan-out per watched host for every enabled service rule.
# Remote work is deliberately completed before the caller begins its SQLite
# write transaction.  The default collector queries node exporters over HTTP;
# the `collector` seam remains so tests can inject fixtures.
cops_service_monitor_refresh <- function(data, con = NULL, now = Sys.time(),
                                         collector = cops_service_exporter_collect) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_service_catalog_ingest_snapshot(data, con, now)
  plan <- cops_service_watch_plan(data, con)
  if (!nrow(plan$rules) || !length(plan$nodes)) {
    return(list(generated_at = format(now, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
      duration_seconds = 0, nodes = list()))
  }
  all_hosts <- names(plan$nodes)
  nodes <- data$nodes %||% list()
  collectable <- all_hosts[vapply(all_hosts, function(host) {
    identical(cops_service_node_collection_state(nodes[[host]]), "COLLECTABLE")
  }, logical(1))]
  all_services <- sort(unique(unlist(plan$nodes, use.names = FALSE)))
  started <- Sys.time()
  snapshot <- list(generated_at = format(now, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    duration_seconds = 0, nodes = setNames(vector("list", length(all_hosts)), all_hosts))
  for (host in all_hosts) {
    snapshot$nodes[[host]] <- list()
    if (host %in% collectable) next
    collection_state <- cops_service_node_collection_state(nodes[[host]])
    for (service in plan$nodes[[host]]) {
      snapshot$nodes[[host]][[service]] <- list(service_name = service,
        collection_status = collection_state, normalized_state = collection_state,
        collected_at = snapshot$generated_at)
    }
  }
  if (length(collectable)) {
    result <- collector(collectable, all_services,
                        fanout = min(64L, max(1L, length(collectable))),
                        connect_timeout = 8, command_timeout = 20)
    parsed <- cops_service_monitor_parse(result, collectable, all_services, now)
    for (host in collectable) {
      wanted <- plan$nodes[[host]]
      snapshot$nodes[[host]] <- parsed$nodes[[host]][wanted]
    }
  }
  snapshot$duration_seconds <- round(as.numeric(difftime(Sys.time(), started, units = "secs")), 3)
  cops_service_catalog_ingest_status(snapshot, con)
  cops_service_status_write(snapshot)
  snapshot
}
