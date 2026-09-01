# R/service_catalog.R — persistent, read-only systemd service discovery catalog

COPS_SERVICE_CATALOG_RETENTION_DAYS <- 180L

# High-value service targets that must remain available in the rule editor even
# before (or between) full discovery cycles. They are still validated against
# live catalog coverage before an enabled rule can be saved.
COPS_SERVICE_RULE_RECOMMENDED <- c(
  "Slurm compute daemon" = "slurmd.service"
)

cops_service_text <- function(value, default = "") {
  if (is.null(value) || length(value) == 0L) return(default)
  if (is.list(value)) {
    measured <- value[["value", exact = TRUE]]
    if (is.null(measured)) return(default)
    value <- measured
  }
  if (length(value) == 0L || is.list(value)) return(default)
  text <- as.character(value[[1L]])
  if (is.na(text) || !nzchar(text)) default else text
}

cops_service_name_valid <- function(service_name) {
  value <- cops_service_text(service_name, "")
  nzchar(value) && nchar(value) <= 255L &&
    grepl("^[A-Za-z0-9][A-Za-z0-9_.@:-]*\\.service$", value, perl = TRUE)
}

cops_service_normalize_state <- function(load_state = "", active_state = "",
                                         sub_state = "", unit_file_state = "",
                                         result = "", collection_status = "COLLECTED") {
  collection_status <- toupper(cops_service_text(collection_status, "UNKNOWN"))
  if (collection_status %in% c("NODE_UNREACHABLE", "COLLECTION_STALE", "UNKNOWN")) {
    return(collection_status)
  }
  load <- tolower(cops_service_text(load_state, ""))
  active <- tolower(cops_service_text(active_state, ""))
  sub <- tolower(cops_service_text(sub_state, ""))
  file_state <- tolower(cops_service_text(unit_file_state, ""))
  result <- tolower(cops_service_text(result, ""))
  if (load %in% c("not-found", "error") || !nzchar(load)) return("NOT_INSTALLED")
  if (file_state == "masked") return("MASKED")
  if (active == "failed" || (nzchar(result) && !result %in% c("success", "done"))) return("FAILED")
  if (active == "active" && sub %in% c("running", "listening", "exited", "mounted")) return("RUNNING")
  if (active == "activating") return("ACTIVATING")
  if (active == "deactivating") return("DEACTIVATING")
  if (active == "reloading") return("RELOADING")
  if (active %in% c("inactive", "dead")) {
    if (file_state %in% c("disabled", "indirect")) return("DISABLED")
    return("STOPPED")
  }
  "UNKNOWN"
}

# Parse the two bounded systemctl listings emitted by the full SSH probe.
cops_parse_service_discovery <- function(text) {
  text <- cops_service_text(text, "")
  if (!nzchar(text) || grepl("__NO_SYSTEMD__", text, fixed = TRUE)) {
    return(list(status = "UNSUPPORTED", services = list()))
  }
  section <- function(start, stop = NULL) {
    pos <- regexpr(start, text, fixed = TRUE)[1]
    if (pos < 0) return("")
    from <- pos + nchar(start)
    to <- nchar(text)
    if (!is.null(stop)) {
      rest <- substr(text, from, nchar(text))
      next_pos <- regexpr(stop, rest, fixed = TRUE)[1]
      if (next_pos > 0) to <- from + next_pos - 2L
    }
    trimws(substr(text, from, to))
  }
  units_text <- section("___UNITS___", "___UNIT_FILES___")
  files_text <- section("___UNIT_FILES___")
  units <- list()
  for (line in strsplit(units_text, "\n", fixed = TRUE)[[1]]) {
    fields <- strsplit(trimws(line), "[[:space:]]+", perl = TRUE)[[1]]
    if (length(fields) < 4L || !cops_service_name_valid(fields[1])) next
    units[[fields[1]]] <- list(
      service_name = fields[1], load_state = fields[2], active_state = fields[3],
      sub_state = fields[4], unit_file_state = "", result = "")
  }
  for (line in strsplit(files_text, "\n", fixed = TRUE)[[1]]) {
    fields <- strsplit(trimws(line), "[[:space:]]+", perl = TRUE)[[1]]
    if (length(fields) < 2L || !cops_service_name_valid(fields[1])) next
    if (is.null(units[[fields[1]]])) {
      units[[fields[1]]] <- list(service_name = fields[1], load_state = "loaded",
        active_state = "inactive", sub_state = "dead", unit_file_state = fields[2], result = "")
    } else {
      units[[fields[1]]]$unit_file_state <- fields[2]
    }
  }
  services <- unname(lapply(units, function(service) {
    service$normalized_state <- cops_service_normalize_state(
      service$load_state, service$active_state, service$sub_state,
      service$unit_file_state, service$result)
    service
  }))
  list(status = "COLLECTED", services = services)
}

cops_service_catalog_source_identity <- function(data) {
  nodes <- data$nodes %||% list()
  tokens <- vapply(names(nodes), function(hostname) {
    node <- nodes[[hostname]]
    discovered <- node$services %||% list(status = "UNKNOWN", services = list())
    sources <- node[["sources"]] %||% list()
    ssh_source <- sources[["ssh"]] %||% list()
    ssh <- node[["ssh"]] %||% list()
    collected_at <- cops_or_dash(ssh_source[["collected_at"]],
      ssh[["collected_at"]] %||% "")
    if (nzchar(collected_at)) {
      return(paste(hostname, collected_at, cops_or_dash(discovered$status, "UNKNOWN"),
                   length(discovered$services %||% list()), sep = "|"))
    }
    details <- vapply(discovered$services %||% list(), function(service) paste(
      cops_or_dash(service$service_name, ""), cops_or_dash(service$load_state, ""),
      cops_or_dash(service$active_state, ""), cops_or_dash(service$sub_state, ""),
      cops_or_dash(service$unit_file_state, ""), cops_or_dash(service$result, ""), sep = ":"), "")
    paste(hostname, cops_or_dash(discovered$status, "UNKNOWN"),
          digest::digest(sort(details), "sha1"), sep = "|")
  }, "")
  digest::digest(sort(tokens), "sha1")
}

cops_service_catalog_ingest_snapshot <- function(data, con = NULL, now = Sys.time()) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  nodes <- data$nodes %||% list()
  now_text <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  source_identity <- cops_service_catalog_source_identity(data)
  already_ingested <- DBI::dbGetQuery(con,
    "SELECT 1 AS found FROM service_catalog_runs WHERE source_identity=? LIMIT 1",
    params = list(source_identity))
  if (nrow(already_ingested)) return(invisible(FALSE))
  started <- Sys.time()
  service_count <- 0L
  DBI::dbWithTransaction(con, {
    for (hostname in names(nodes)) {
      node <- nodes[[hostname]]
      discovered <- node$services %||% list(status = "UNKNOWN", services = list())
      status <- toupper(cops_or_dash(discovered$status, "UNKNOWN"))
      if (!identical(status, "COLLECTED")) {
        DBI::dbExecute(con,
          "UPDATE service_catalog SET collection_status = ? WHERE hostname = ?",
          params = list(status, hostname))
        next
      }
      DBI::dbExecute(con,
        "UPDATE service_catalog SET currently_observed = 0, collection_status = 'COLLECTED' WHERE hostname = ?",
        params = list(hostname))
      for (service in discovered$services %||% list()) {
        name <- cops_or_dash(service$service_name, "")
        if (!cops_service_name_valid(name)) next
        service_count <- service_count + 1L
        normalized <- cops_service_normalize_state(service$load_state, service$active_state,
          service$sub_state, service$unit_file_state, service$result, "COLLECTED")
        last_active <- if (identical(normalized, "RUNNING")) now_text else NA_character_
        DBI::dbExecute(con,
          "INSERT INTO service_catalog (
             hostname, service_name, load_state, active_state, sub_state,
             unit_file_state, result, normalized_state, first_seen, last_seen,
             last_active, currently_observed, collection_status
           ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
           ON CONFLICT(hostname, service_name) DO UPDATE SET
             load_state=excluded.load_state, active_state=excluded.active_state,
             sub_state=excluded.sub_state, unit_file_state=excluded.unit_file_state,
             result=excluded.result, normalized_state=excluded.normalized_state,
             last_seen=excluded.last_seen,
             last_active=coalesce(excluded.last_active, service_catalog.last_active),
             currently_observed=1, collection_status='COLLECTED'",
          params = list(hostname, name, cops_na_text(service$load_state),
            cops_na_text(service$active_state), cops_na_text(service$sub_state),
            cops_na_text(service$unit_file_state), cops_na_text(service$result),
            normalized, now_text, now_text, cops_na_text(last_active), 1L, "COLLECTED"))
      }
    }
    cutoff <- format(now - as.difftime(COPS_SERVICE_CATALOG_RETENTION_DAYS, units = "days"),
                     "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "DELETE FROM service_catalog
       WHERE currently_observed = 0 AND last_seen < ?
         AND service_name NOT IN (
           SELECT service_name FROM notification_rules
           WHERE deleted_at IS NULL AND service_name IS NOT NULL AND service_name != ''
         )", params = list(cutoff))
    DBI::dbExecute(con,
      "INSERT OR IGNORE INTO service_catalog_runs
         (source_identity, discovered_at, node_count, service_count, duration_seconds)
       VALUES (?,?,?,?,?)",
      params = list(source_identity, now_text, length(nodes), service_count,
        round(as.numeric(difftime(Sys.time(), started, units = "secs")), 3)))
    DBI::dbExecute(con,
      "DELETE FROM service_catalog_runs WHERE source_identity NOT IN (
         SELECT source_identity FROM service_catalog_runs ORDER BY discovered_at DESC LIMIT 50
       )")
  })
  invisible(TRUE)
}

# Apply lightweight watched-service results to rows already known by discovery.
# A NOT_INSTALLED result is intentionally not inserted as a discovered service;
# selector coverage therefore continues to mean "observed in inventory".
cops_service_catalog_ingest_status <- function(snapshot, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  if (is.null(snapshot$nodes) || !length(snapshot$nodes)) return(invisible(FALSE))
  DBI::dbWithTransaction(con, {
    for (hostname in names(snapshot$nodes)) {
      for (service_name in names(snapshot$nodes[[hostname]] %||% list())) {
        record <- snapshot$nodes[[hostname]][[service_name]]
        if (!cops_service_name_valid(service_name)) next
        normalized <- toupper(cops_or_dash(record$normalized_state, "UNKNOWN"))
        status <- toupper(cops_or_dash(record$collection_status, "UNKNOWN"))
        checked <- cops_or_dash(record$collected_at, snapshot$generated_at)
        last_active <- if (identical(normalized, "RUNNING")) checked else NA_character_
        DBI::dbExecute(con,
          "UPDATE service_catalog SET load_state=?, active_state=?, sub_state=?,
             unit_file_state=?, result=?, normalized_state=?, collection_status=?,
             last_seen=?, last_active=coalesce(?, last_active)
           WHERE hostname=? AND service_name=?",
          params = list(cops_na_text(record$load_state), cops_na_text(record$active_state),
            cops_na_text(record$sub_state), cops_na_text(record$unit_file_state),
            cops_na_text(record$result), normalized, status, checked,
            cops_na_text(last_active), hostname, service_name))
      }
    }
  })
  invisible(TRUE)
}

cops_service_catalog_rows <- function(con = NULL, service_name = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  if (!is.null(service_name)) {
    return(DBI::dbGetQuery(con,
      "SELECT * FROM service_catalog WHERE service_name = ? ORDER BY hostname",
      params = list(service_name)))
  }
  DBI::dbGetQuery(con, "SELECT * FROM service_catalog ORDER BY service_name, hostname")
}

cops_service_catalog_coverage <- function(rule, data, con = NULL) {
  nodes <- data$nodes %||% list()
  scoped <- names(nodes)[vapply(nodes, function(node) {
    isTRUE(cops_rule_node_in_scope(node, rule, nodes))
  }, logical(1))]
  name <- cops_or_dash(rule$service_name, "")
  if (!cops_service_name_valid(name)) {
    return(list(scope_count = length(scoped), observed_count = 0L,
      hosts = character(), detail = "Select a discovered systemd service."))
  }
  rows <- cops_service_catalog_rows(con, name)
  observed <- intersect(scoped, unique(rows$hostname))
  detail <- paste0("Observed on ", length(observed), " / ", length(scoped), " scoped nodes")
  list(scope_count = length(scoped), observed_count = length(observed), hosts = observed,
       detail = detail)
}

cops_service_catalog_choices <- function(rule, data, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  nodes <- data$nodes %||% list()
  scoped <- names(nodes)[vapply(nodes, function(node) {
    isTRUE(cops_rule_node_in_scope(node, rule, nodes))
  }, logical(1))]
  rows <- if (length(scoped)) {
    placeholders <- paste(rep("?", length(scoped)), collapse = ",")
    DBI::dbGetQuery(con, sprintf(
      "SELECT service_name, count(DISTINCT hostname) AS coverage
         FROM service_catalog WHERE hostname IN (%s)
         GROUP BY service_name ORDER BY coverage DESC, service_name", placeholders),
      params = as.list(scoped))
  } else data.frame(service_name = character(), coverage = integer())

  recommended <- unname(COPS_SERVICE_RULE_RECOMMENDED)
  missing_recommended <- setdiff(recommended, rows$service_name)
  if (length(missing_recommended)) {
    rows <- rbind(data.frame(service_name = missing_recommended, coverage = 0L), rows)
  }
  if (!nrow(rows)) return(character())

  # Pin recommended units before coverage-ranked discovery results. Search can
  # match both the human description and exact systemd unit value.
  priority <- match(rows$service_name, recommended, nomatch = length(recommended) + 1L)
  rows <- rows[order(priority, -as.integer(rows$coverage), rows$service_name), , drop = FALSE]
  description_by_unit <- setNames(names(COPS_SERVICE_RULE_RECOMMENDED),
                                  unname(COPS_SERVICE_RULE_RECOMMENDED))
  labels <- vapply(seq_len(nrow(rows)), function(index) {
    service <- rows$service_name[index]
    coverage <- as.integer(rows$coverage[index])
    description <- if (service %in% names(description_by_unit)) {
      cops_or_dash(unname(description_by_unit[service]), "")
    } else ""
    if (nzchar(description)) {
      sprintf("Recommended · %s · %s · %d / %d nodes",
              service, description, coverage, length(scoped))
    } else {
      sprintf("%s · %d / %d nodes", service, coverage, length(scoped))
    }
  }, "")
  setNames(rows$service_name, labels)
}
