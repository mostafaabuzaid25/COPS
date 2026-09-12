# R/rule_custom.R — Custom script rules (Bash/Python) with interval scheduling
#
# Custom rules fan out an administrator-authored Bash or Python script to each
# SSH-managed node in the selected scope. Per-node CSV is normalized into one
# result table, stored for the UI, and optionally sent as a branded email.

# ---------------------------------------------------------------------------
# Data access
# ---------------------------------------------------------------------------

cops_custom_rule_id_new <- function() {
  paste0("CUSTOM", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
         paste(sample(c(0:9, letters), 6, TRUE), collapse = ""))
}

cops_custom_rule_interval_seconds <- function(rule) {
  months <- as.integer(rule$interval_months %||% 0)
  days   <- as.integer(rule$interval_days %||% 0)
  hours  <- as.integer(rule$interval_hours %||% 0)
  mins   <- as.integer(rule$interval_minutes %||% 0)
  secs   <- as.integer(rule$interval_seconds %||% 0)
  if (any(is.na(c(months, days, hours, mins, secs)))) return(0L)
  as.integer(secs + mins * 60L + hours * 3600L + days * 86400L + months * 30L * 86400L)
}

cops_custom_rules_list <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  DBI::dbGetQuery(con,
    "SELECT * FROM custom_rules WHERE deleted_at IS NULL ORDER BY name")
}

cops_custom_rule_get <- function(rule_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  row <- DBI::dbGetQuery(con,
    "SELECT * FROM custom_rules WHERE rule_id = ? AND deleted_at IS NULL",
    params = list(rule_id))
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}

cops_custom_rule_validate <- function(rule) {
  rule <- as.list(rule)
  name <- trimws(cops_or_dash(rule$name, ""))
  if (!nzchar(name)) return("Rule name is required.")
  st <- cops_or_dash(rule$script_type, "")
  if (!nzchar(st)) return("Script type is required.")
  if (!st %in% c("bash", "python")) return("Script type must be bash or python.")
  if (!nzchar(cops_or_dash(rule$script_text, ""))) return("Script text is required.")
  ot <- cops_or_dash(rule$output_type, "")
  if (!nzchar(ot)) return("Output type is required.")
  if (!ot %in% c("csv", "txt")) return("Output type must be CSV or text log.")
  iv <- cops_custom_rule_interval_seconds(rule)
  if (iv < 60L) return("Interval must be at least 60 seconds.")
  rg <- cops_or_dash(rule$recipient_group, "")
  if (nzchar(rg)) {
    if (is.null(COPS_NOTIFICATION_CFG$groups[[rg]]) ||
        !isTRUE(COPS_NOTIFICATION_CFG$groups[[rg]]$enabled)) {
      return("Recipient group does not exist or is not enabled.")
    }
  }
  TRUE
}

cops_custom_rule_save <- function(rule, con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  v <- cops_custom_rule_validate(rule)
  if (!isTRUE(v)) stop(v)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  if (is.null(rule$rule_id) || !nzchar(rule$rule_id)) {
    rule$rule_id <- cops_custom_rule_id_new()
    rule$created_at <- now
    rule$created_by <- actor
  } else {
    existing <- cops_custom_rule_get(rule$rule_id, con)
    if (is.null(existing)) stop("Custom rule not found: ", rule$rule_id)
    rule$created_at <- cops_or_dash(existing$created_at, now)
    rule$created_by <- cops_or_dash(existing$created_by, actor)

    old_iv <- cops_custom_rule_interval_seconds(existing)
    new_iv <- cops_custom_rule_interval_seconds(rule)
    if (old_iv != new_iv || is.null(rule$next_run) || !nzchar(cops_or_dash(rule$next_run, ""))) {
      rule$next_run <- if (isTRUE(as.integer(rule$enabled) == 1)) now else NA_character_
    } else {
      rule$next_run <- cops_or_dash(existing$next_run, NA_character_)
    }
    rule$last_run <- cops_or_dash(existing$last_run, NA_character_)
    rule$last_status <- cops_or_dash(existing$last_status, NA_character_)
    rule$last_output <- cops_or_dash(existing$last_output, NA_character_)
  }
  rule$updated_at <- now
  rule$updated_by <- actor

  # Preserve/reset scheduling state when the interval changed.
  if (is.null(rule$last_run)) rule$last_run <- NA_character_
  if (is.null(rule$last_status)) rule$last_status <- NA_character_
  if (is.null(rule$last_output)) rule$last_output <- NA_character_
  if (is.null(rule$next_run) || !nzchar(cops_or_dash(rule$next_run, ""))) {
    rule$next_run <- if (isTRUE(as.integer(rule$enabled) == 1)) now else NA_character_
  }

  DBI::dbExecute(con,
    "INSERT OR REPLACE INTO custom_rules (
      rule_id, name, description, enabled, script_type, script_text, output_type,
      interval_months, interval_days, interval_hours, interval_minutes, interval_seconds,
      dry_run, scope_type, scope_value, recipient_group,
      last_run, last_status, last_output, next_run,
      created_at, created_by, updated_at, updated_by, deleted_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
    params = list(
      rule$rule_id, rule$name, rule$description,
      as.integer(rule$enabled %||% 1),
      rule$script_type, rule$script_text, rule$output_type,
      as.integer(rule$interval_months %||% 0),
      as.integer(rule$interval_days %||% 0),
      as.integer(rule$interval_hours %||% 0),
      as.integer(rule$interval_minutes %||% 0),
      as.integer(rule$interval_seconds %||% 0),
      as.integer(rule$dry_run %||% 0),
      cops_or_dash(rule$scope_type, NA_character_),
      cops_or_dash(rule$scope_value, NA_character_),
      cops_or_dash(rule$recipient_group, NA_character_),
      cops_or_dash(rule$last_run, NA_character_),
      cops_or_dash(rule$last_status, NA_character_),
      cops_or_dash(rule$last_output, NA_character_),
      cops_or_dash(rule$next_run, NA_character_),
      cops_or_dash(rule$created_at, NA_character_),
      cops_or_dash(rule$created_by, NA_character_),
      cops_or_dash(rule$updated_at, NA_character_),
      cops_or_dash(rule$updated_by, NA_character_),
      cops_or_dash(rule$deleted_at, NA_character_)
    )
  )
  cops_custom_rule_get(rule$rule_id, con)
}

cops_custom_rule_delete <- function(rule_id, con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "UPDATE custom_rules SET deleted_at = ?, updated_at = ?, updated_by = ? WHERE rule_id = ?",
    params = list(now, now, actor, rule_id))
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# Scope helpers
# ---------------------------------------------------------------------------

cops_custom_rule_scope_nodes <- function(rule, data = NULL) {
  if (is.null(data) || is.null(data$nodes)) return(character(0))
  nodes <- data$nodes
  scoped <- names(nodes)[vapply(nodes, function(node) {
    isTRUE(cops_rule_node_in_scope(node, rule, nodes))
  }, logical(1))]
  scoped
}

cops_custom_rule_scope_text <- function(rule) {
  st <- cops_or_dash(rule$scope_type, "all")
  sv <- cops_or_dash(rule$scope_value, "")
  if (identical(st, "all")) return("All infrastructure")
  if (nzchar(sv)) paste0(st, " (", sv, ")") else st
}

# ---------------------------------------------------------------------------
# Execution
# ---------------------------------------------------------------------------

cops_custom_rule_shebang <- function(script_type) {
  switch(script_type,
    bash   = "#!/bin/bash\n",
    python = "#!/usr/bin/env python3\n",
    "#!/bin/sh\n")
}

cops_custom_rule_scope_targets <- function(rule, data = NULL) {
  node_names <- cops_custom_rule_scope_nodes(rule, data)
  if (!length(node_names)) {
    return(data.frame(Hostname = character(), Target = character(), stringsAsFactors = FALSE))
  }
  rows <- lapply(node_names, function(hostname) {
    node <- data$nodes[[hostname]]
    target <- cops_or_dash(node$ssh_host, "")
    if (!nzchar(target) && !is.null(node$ssh)) target <- cops_or_dash(node$ssh$target, "")
    if (!nzchar(target)) target <- cops_or_dash(node$high_bw, "")
    if (!nzchar(target)) target <- hostname
    profile <- toupper(cops_or_dash(node$profile %||% node$type, ""))
    ssh_managed <- nzchar(cops_or_dash(node$ssh_host, "")) ||
      profile %in% c("CPU", "GPU", "STORAGE", "HEADNODE", "SMP", "MANAGEMENT",
                     "CLUSTER-HEAD", "CONTROLLER")
    data.frame(Hostname = hostname, Target = target, SSHManaged = ssh_managed,
               stringsAsFactors = FALSE)
  })
  targets <- do.call(rbind, rows)
  valid <- grepl("^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$", targets$Target) &
    grepl("^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$", targets$Hostname)
  targets <- targets[valid & targets$SSHManaged & !duplicated(targets$Target),
                     c("Hostname", "Target"), drop = FALSE]
  rownames(targets) <- NULL
  targets
}

cops_custom_rule_group_pdsh <- function(text) {
  # Bound captured fan-out output before parsing or persisting it.  This is a
  # final application-side guard in addition to command deadlines.
  max_bytes <- 8L * 1024L * 1024L
  raw <- charToRaw(enc2utf8(cops_or_dash(text, "")))
  if (length(raw) > max_bytes) {
    raw <- raw[seq_len(max_bytes)]
    text <- paste0(iconv(rawToChar(raw), from = "UTF-8", to = "UTF-8", sub = ""),
                   "\n[COPS OUTPUT TRUNCATED]")
  }
  grouped <- list()
  for (line in strsplit(cops_or_dash(text, ""), "\n", fixed = TRUE)[[1]]) {
    if (!nzchar(line)) next
    match <- regmatches(line, regexec("^pdsh@[^:]+: ([^:]+): (.*)$", line))[[1]]
    if (length(match) != 3L) match <- regmatches(line, regexec("^([^:]+): ?(.*)$", line))[[1]]
    if (length(match) == 3L) grouped[[match[2]]] <- c(grouped[[match[2]]], match[3])
  }
  grouped
}

# One pdsh call executes the administrator-authored command independently on
# every target. The script is base64 transported so newlines and shell quoting
# cannot change the local pdsh invocation or its host list.
cops_custom_rule_fanout <- function(rule, targets, timeout = NULL, fanout = NULL) {
  if (!nrow(targets)) return(list(nodes = list(), status = 0L, stderr = ""))
  script <- enc2utf8(cops_or_dash(rule$script_text, ""))
  if (nchar(script, type = "bytes") > 65536L) stop("Custom rule script exceeds 64 KiB.")
  timeout <- as.integer(timeout %||% Sys.getenv("COPS_CUSTOM_RULE_TIMEOUT", "60"))
  fanout <- as.integer(fanout %||% Sys.getenv("COPS_CUSTOM_RULE_FANOUT", "32"))
  if (is.na(timeout) || timeout < 5L || timeout > 300L) timeout <- 60L
  if (is.na(fanout) || fanout < 1L || fanout > 128L) fanout <- 32L
  encoded <- openssl::base64_encode(charToRaw(script))
  marker <- paste0("__COPS_CUSTOM_RC_", paste(sample(c(0:9, letters[1:6]), 16L, TRUE), collapse = ""), "__")
  interpreter <- if (identical(cops_or_dash(rule$script_type, "bash"), "python"))
    "/usr/bin/env python3" else "/bin/bash"
  remote <- paste0(
    "__cops_tmp=$(mktemp /tmp/cops-custom.XXXXXX) || exit 125; ",
    "trap 'rm -f \"$__cops_tmp\"' EXIT; ",
    "printf '%s' '", encoded, "' | base64 -d > \"$__cops_tmp\" || exit 126; ",
    interpreter, " \"$__cops_tmp\"; __cops_rc=$?; ",
    "printf '\\n", marker, ",%s\\n' \"$__cops_rc\"; exit \"$__cops_rc\"")
  env <- c(
    "PATH" = Sys.getenv("PATH", "/usr/local/bin:/usr/bin:/bin"),
    "PDSH_RCMD_TYPE" = "ssh",
    "PDSH_SSH_ARGS" = "-T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o LogLevel=QUIET"
  )
  args <- c("-b", "-w", paste(targets$Target, collapse = ","), "-f", as.character(fanout),
            "-t", "10", "-u", as.character(timeout), remote)
  raw <- tryCatch(as.list(processx::run("pdsh", args, timeout = timeout + 55,
    env = env, echo = FALSE, error_on_status = FALSE)),
    error = function(e) list(status = 124L, stdout = "", stderr = conditionMessage(e)))
  grouped <- cops_custom_rule_group_pdsh(paste(raw$stdout, raw$stderr, sep = "\n"))
  nodes <- list()
  for (i in seq_len(nrow(targets))) {
    target <- targets$Target[i]; lines <- grouped[[target]] %||% character(0)
    marker_line <- grep(paste0("^", marker, ",[0-9]+$"), lines, value = TRUE)
    exit_code <- if (length(marker_line)) as.integer(sub("^.*,[ ]*", "", tail(marker_line, 1L))) else 255L
    output <- lines[!grepl(paste0("^", marker, ",[0-9]+$"), lines)]
    # pdsh transport diagnostics become the node error, not fake CSV rows.
    transport <- output[grepl("ssh exited|connect:|timed out|Permission denied|No route|resolve", output, ignore.case = TRUE)]
    if (exit_code == 0L) transport <- character(0)
    nodes[[target]] <- list(exit_code = exit_code,
      stdout = paste(output[!output %in% transport], collapse = "\n"),
      stderr = paste(transport, collapse = "\n"))
  }
  list(nodes = nodes, status = as.integer(raw$status %||% 1L), stderr = raw$stderr)
}

cops_custom_rule_parse_node_csv <- function(text) {
  if (!nzchar(trimws(cops_or_dash(text, "")))) return(data.frame())
  tryCatch(suppressWarnings(utils::read.csv(text = text, header = FALSE,
    stringsAsFactors = FALSE, check.names = FALSE, colClasses = "character",
    fill = TRUE, comment.char = "", na.strings = character(0), strip.white = FALSE,
    nrows = 101L)),
    error = function(e) structure(data.frame(), parse_error = conditionMessage(e)))
}

cops_custom_rule_combine_results <- function(targets, fanout_result) {
  parsed <- vector("list", nrow(targets)); first_rows <- list(); successful <- logical(nrow(targets))
  for (i in seq_len(nrow(targets))) {
    node <- fanout_result$nodes[[targets$Target[i]]] %||%
      list(exit_code = 255L, stdout = "", stderr = "No result returned by fan-out")
    parsed[[i]] <- cops_custom_rule_parse_node_csv(node$stdout)
    if (ncol(parsed[[i]]) > 50L) parsed[[i]] <- parsed[[i]][, seq_len(50L), drop = FALSE]
    if (nrow(parsed[[i]]) > 100L) parsed[[i]] <- parsed[[i]][seq_len(100L), , drop = FALSE]
    successful[i] <- identical(as.integer(node$exit_code), 0L)
    if (successful[i] && nrow(parsed[[i]]) > 0L) first_rows[[length(first_rows) + 1L]] <-
      as.character(unlist(parsed[[i]][1, , drop = TRUE], use.names = FALSE))
  }
  # A header is recognized only when output also has a data row. This keeps a
  # one-line command such as echo "hello,world" as data, not an empty header.
  header <- NULL
  candidates <- which(successful & vapply(parsed, nrow, integer(1)) >= 2L)
  if (length(candidates)) {
    candidate <- as.character(unlist(parsed[[candidates[1]]][1, , drop = TRUE], use.names = FALSE))
    same <- all(vapply(candidates, function(i) identical(
      as.character(unlist(parsed[[i]][1, , drop = TRUE], use.names = FALSE)), candidate), logical(1)))
    label_like <- all(nzchar(candidate)) && length(unique(tolower(candidate))) == length(candidate) &&
      all(grepl("^[A-Za-z_][A-Za-z0-9 _./%()-]*$", candidate))
    if (same && label_like) header <- candidate
  }
  max_cols <- max(c(1L, vapply(parsed, ncol, integer(1))))
  column_names <- if (!is.null(header)) {
    c(header, if (length(header) < max_cols) paste0("Column ", seq.int(length(header) + 1L, max_cols)) else NULL)
  } else paste0("Column ", seq_len(max_cols))
  rows <- list()
  for (i in seq_len(nrow(targets))) {
    node <- fanout_result$nodes[[targets$Target[i]]] %||%
      list(exit_code = 255L, stdout = "", stderr = "No result returned by fan-out")
    frame <- parsed[[i]]
    if (!is.null(header) && nrow(frame) > 0L && identical(
      as.character(unlist(frame[1, , drop = TRUE], use.names = FALSE)), header)) frame <- frame[-1, , drop = FALSE]
    parse_error <- attr(frame, "parse_error") %||% ""
    status <- if (nzchar(parse_error)) "PARSE ERROR" else if (as.integer(node$exit_code) == 0L) "OK" else paste0("ERROR (exit ", node$exit_code, ")")
    error <- trimws(paste(c(node$stderr, parse_error), collapse = " "))
    if (!nrow(frame)) frame <- as.data.frame(as.list(rep("", max_cols)), stringsAsFactors = FALSE)
    while (ncol(frame) < max_cols) frame[[ncol(frame) + 1L]] <- ""
    frame <- frame[, seq_len(max_cols), drop = FALSE]; names(frame) <- column_names
    rows[[length(rows) + 1L]] <- data.frame(Hostname = targets$Hostname[i], Status = status,
      frame, Error = error, stringsAsFactors = FALSE, check.names = FALSE)
  }
  combined <- do.call(rbind, rows); rownames(combined) <- NULL
  if (nrow(combined) > 5000L) combined <- combined[seq_len(5000L), , drop = FALSE]
  combined
}

# Render CSV or text output for COPS branded email, matching the metric rule
# alert style but without triggered/recovered counters.
cops_custom_rule_email <- function(rule, result, node_list = character(0)) {
  esc <- function(x) {
    x <- as.character(x)
    if (exists("cops_escape_html", mode = "function")) {
      cops_escape_html(x)
    } else {
      x <- gsub("&", "&amp;", x, fixed = TRUE)
      x <- gsub("<", "&lt;", x, fixed = TRUE)
      x <- gsub(">", "&gt;", x, fixed = TRUE)
      x
    }
  }

  subject <- paste0("[COPS][CUSTOM] ", gsub("[\r\n]", " ", as.character(rule$name)))
  if (result$status != "OK") subject <- paste0(subject, " — ", result$status)

  scope_text <- cops_custom_rule_scope_text(rule)
  window_text <- paste0(cops_or_dash(result$started_at, "—"), " &ndash; ", cops_or_dash(result$finished_at, "—"))
  desc <- cops_or_dash(rule$description, "")

  # Top dark banner (rule name, description, scope).
  banner <- paste0(
    "<div style=\"background:#0f172a;padding:20px 24px;border-left:5px solid #2563eb\">",
    if (nzchar(desc)) paste0("<div style=\"font-size:12px;font-weight:600;line-height:1.5;color:#93c5fd\">", esc(desc), "</div>") else "",
    "<div style=\"margin-top:9px;font-size:21px;font-weight:700;color:#ffffff\">", esc(rule$name), "</div>",
    "<div style=\"margin-top:6px;font-size:12px;color:#cbd5e1\">Scope: ", esc(scope_text),
    if (length(node_list) > 0) paste0(" (", length(node_list), " nodes)") else "",
    "</div></div>"
  )

  success_count <- as.integer(result$success_count %||% 0L)
  failed_count <- as.integer(result$failed_count %||% 0L)
  # Summary cards make a large fan-out readable without opening the raw log.
  summary <- paste0(
    "<div style=\"padding:20px 24px\"><table class=\"cops-summary\" role=\"presentation\" style=\"width:100%;border-collapse:collapse;margin-bottom:18px\"><tr>",
    "<td style=\"padding:10px 12px;background:#f8fafc;border:1px solid #e2e8f0\"><div style=\"font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:.08em\">Scope</div><div style=\"margin-top:4px;font-weight:700\">", esc(scope_text), "</div></td>",
    "<td style=\"padding:10px 12px;background:#f8fafc;border:1px solid #e2e8f0\"><div style=\"font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:.08em\">Window</div><div style=\"margin-top:4px;font-weight:700\">", window_text, "</div></td>",
    "<td style=\"padding:10px 12px;background:#ecfdf3;border:1px solid #bbf7d0\"><div style=\"font-size:10px;color:#166534;text-transform:uppercase;letter-spacing:.08em\">Succeeded</div><div style=\"margin-top:4px;font-weight:700;color:#15803d\">", success_count, "</div></td>",
    "<td style=\"padding:10px 12px;background:#fff1f2;border:1px solid #fecdd3\"><div style=\"font-size:10px;color:#9f1239;text-transform:uppercase;letter-spacing:.08em\">Failed</div><div style=\"margin-top:4px;font-weight:700;color:#be123c\">", failed_count, "</div></td>",
    "</tr></table>"
  )

  if (identical(result$output_type, "csv") && is.data.frame(result$data) && ncol(result$data) > 0) {
    cells <- function(x) esc(x)

    # Build a display data frame with a leading Hostname column, matching the
    # catalog metric-rule email table layout.
    df <- result$data
    omitted_rows <- max(0L, nrow(df) - 500L)
    if (omitted_rows > 0L) df <- df[seq_len(500L), , drop = FALSE]
    has_host_col <- tolower(cops_or_dash(names(df)[1], "")) == "hostname"
    if (!has_host_col && length(node_list) > 0 && nrow(df) > 0) {
      host_col <- rep_len(node_list, nrow(df))
      df <- data.frame(Hostname = host_col, df, stringsAsFactors = FALSE, check.names = FALSE)
    }
    names(df)[1] <- "Hostname"

    n_cols <- ncol(df)
    n_rest <- max(0, n_cols - 1)
    first_width <- "14%"
    rest_width  <- if (n_rest > 0) paste0(round(86 / n_rest, 1), "%") else "100%"

    col_widths <- c(first_width, if (n_rest > 0) rep(rest_width, n_rest) else NULL)
    ths <- paste0(
      "<th width=\"", col_widths,
      "\" style=\"padding:8px 6px;text-align:left;background:#e2e8f0;font-size:9px;text-transform:uppercase;color:#475569;overflow-wrap:anywhere\">",
      cells(names(df)),
      "</th>",
      collapse = ""
    )

    rows <- vapply(seq_len(nrow(df)), function(i) {
      bg <- if (i %% 2L == 0L) "#f8fafc" else "#ffffff"
      vals <- as.character(unname(unlist(df[i, , drop = TRUE])))
      labels <- names(df)
      cells_html <- paste0(
        "<td data-label=\"", cells(labels), "\" width=\"", col_widths,
        "\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;white-space:normal;overflow-wrap:anywhere;word-break:break-word\"><span class=\"cops-cell-value\"",
        ifelse(tolower(labels) == "hostname", " style=\"font-weight:700;color:#0f172a\"", " style=\"color:#334155\""),
        ">", cells(vals), "</span></td>",
        collapse = ""
      )
      paste0("<tr style=\"background:", bg, "\">", cells_html, "</tr>")
    }, "")
    table_html <- paste0(
      summary,
      "<div style=\"overflow-x:auto\"><table class=\"cops-table\" role=\"table\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" style=\"width:100%;table-layout:fixed;border-collapse:separate;border-spacing:0;border:1px solid #cbd5e1;border-radius:8px;overflow:hidden;font-size:12px\"><thead><tr style=\"background:#e2e8f0\">",
      ths,
      "</tr></thead><tbody>",
      paste(rows, collapse = ""),
      "</tbody></table></div>",
      if (omitted_rows > 0L) paste0("<div style=\"margin-top:12px;font-size:11px;color:#92400e\">",
        omitted_rows, " additional rows were omitted from email; review the stored run result in COPS.</div>") else "",
      "<div style=\"margin-top:16px;font-size:11px;color:#64748b\">CSV output from custom rule.</div></div>"
    )
    email_df <- df
  } else {
    text <- cops_or_dash(result$output_text, result$stdout)
    if (!nzchar(text)) text <- "(no output)"
    text <- esc(text)
    raw <- cops_or_dash(result$output_text, result$stdout)
    if (!nzchar(raw)) raw <- "(no output)"
    host_line <- if (length(node_list) > 0) {
      paste0("Hostnames (", length(node_list), "): ", paste(node_list, collapse = ", "))
    } else {
      "Hostnames: (none)"
    }
    text_lines <- c(
      paste0("Rule: ", rule$name),
      paste0("Scope: ", scope_text),
      host_line,
      if (result$status != "OK") paste0("Status: ", result$status) else NULL,
      "---",
      raw
    )
    text <- esc(paste(text_lines, collapse = "\n"))
    table_html <- paste0(
      summary,
      "<div style=\"padding:20px 24px\"><pre style=\"background:#0f172a;color:#e2e8f0;padding:16px;border-radius:8px;overflow-x:auto;font-size:12px;line-height:1.5;white-space:pre-wrap\">",
      text,
      "</pre></div></div>"
    )
  }

  content <- paste0(banner, table_html)
  body_html <- if (exists("cops_email_html_wrap", mode = "function")) {
    cops_email_html_wrap(content, max_width = 960L, preheader = rule$name)
  } else {
    paste0("<!doctype html><html><body style=\"margin:0;background:#edf2f7;font-family:Arial,Helvetica,sans-serif\"><div style=\"max-width:960px;margin:24px auto;background:#fff;border:1px solid #dbe3ee\">", content, "</div></body></html>")
  }

  body_text <- if (identical(result$output_type, "csv") && is.data.frame(result$data) && ncol(result$data) > 0) {
    if (exists("email_df")) {
      utils::capture.output(write.csv(email_df, row.names = FALSE))
    } else {
      utils::capture.output(write.csv(result$data, row.names = FALSE))
    }
  } else {
    raw <- cops_or_dash(result$output_text, result$stdout)
    if (!nzchar(raw)) raw <- "(no output)"
    c(
      paste0("Rule: ", rule$name),
      paste0("Scope: ", scope_text),
      if (length(node_list) > 0) paste0("Hostnames (", length(node_list), "): ", paste(node_list, collapse = ", ")) else "Hostnames: (none)",
      if (result$status != "OK") paste0("Status: ", result$status) else NULL,
      "---",
      raw
    )
  }
  if (!length(body_text) || all(!nzchar(body_text))) body_text <- "(no output)"

  list(subject = subject, body_text = paste(body_text, collapse = "\n"), body_html = body_html)
}

cops_custom_rule_run <- function(rule, dry_run = NULL, test_mode = FALSE, con = NULL,
                                 data = NULL, fanout_runner = cops_custom_rule_fanout,
                                 claimed = FALSE) {
  rule <- as.list(rule)
  if (is.null(dry_run)) dry_run <- isTRUE(as.integer(rule$dry_run) == 1)
  now <- Sys.time()
  started <- format(now, "%Y-%m-%dT%H:%M:%S%z")

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  if (!dry_run && !test_mode && !isTRUE(claimed)) {
    # Record a "RUNNING" status and advance next_run immediately so a
    # concurrent worker cannot start the same rule again.
    next_run <- format(Sys.time() + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules SET last_run = ?, last_status = 'RUNNING', next_run = ? WHERE rule_id = ?",
      params = list(started, next_run, rule$rule_id))
  }

  targets <- cops_custom_rule_scope_targets(rule, data)
  node_list <- targets$Hostname
  fanout <- if (nrow(targets)) {
    tryCatch(fanout_runner(rule, targets), error = function(e) list(
      nodes = list(), status = 1L, stderr = conditionMessage(e)))
  } else list(nodes = list(), status = 0L, stderr = "No SSH targets matched the selected scope")
  combined <- if (nrow(targets)) cops_custom_rule_combine_results(targets, fanout) else
    data.frame(Hostname = character(), Status = character(), `Column 1` = character(),
               Error = character(), stringsAsFactors = FALSE, check.names = FALSE)
  success_count <- if (nrow(combined)) length(unique(combined$Hostname[combined$Status == "OK"])) else 0L
  failed_count <- max(0L, nrow(targets) - success_count)
  parse_count <- if (nrow(combined)) length(unique(combined$Hostname[combined$Status == "PARSE ERROR"])) else 0L
  overall <- if (!nrow(targets)) "NO_TARGETS" else if (failed_count == 0L && parse_count == 0L) "OK" else
    if (success_count > 0L) "PARTIAL" else if (parse_count > 0L) "PARSE_ERROR" else "ERROR"
  elapsed <- as.numeric(difftime(Sys.time(), now, units = "secs"))
  result <- list(
    rule_id = rule$rule_id,
    started_at = started,
    finished_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
    elapsed_s = elapsed,
    exit_code = as.integer(fanout$status %||% 1L),
    stdout = paste(utils::capture.output(utils::write.csv(combined, row.names = FALSE)), collapse = "\n"),
    stderr = cops_or_dash(fanout$stderr, ""),
    output_type = "csv",
    dry_run = dry_run,
    status = overall,
    parse_error = "",
    scope_count = nrow(targets),
    success_count = success_count,
    failed_count = failed_count,
    data = combined
  )

  # Store valid normalized CSV only. Per-node transport and parse diagnostics
  # already live in the Error column, so appending raw stderr would corrupt the
  # table consumed by the UI and email renderer.
  out <- result$stdout
  result$output_text <- out

  if (!test_mode && !dry_run) {
    next_run <- format(Sys.time() + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules
       SET last_run = ?, last_status = ?, last_output = ?, next_run = ?
       WHERE rule_id = ?",
      params = list(result$finished_at, result$status, out, next_run, rule$rule_id))

    # Queue email if a recipient group is configured.
    rg <- cops_or_dash(rule$recipient_group, "")
    if (nzchar(rg)) {
      email <- cops_custom_rule_email(rule, result, node_list)
      rcpt <- tryCatch(cops_rule_recipients(rule, validate = TRUE), error = function(e) list(recipients = character(0)))
      for (to in rcpt$recipients) {
        tryCatch(cops_notify_queue(to, "custom_rule", email$subject,
                                   email$body_text, email$body_html,
                                   dedupe_key = paste0(rule$rule_id, ":", result$finished_at),
                                   con = con),
                 error = function(e) NULL)
      }
    }
  } else if (!test_mode) {
    # Dry-run scheduled execution records output and advances next_run, but the
    # status is clearly marked so it cannot be mistaken for a live result.
    next_run <- format(now + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules
       SET last_run = ?, last_status = ?, last_output = ?, next_run = ?
       WHERE rule_id = ?",
      params = list(result$finished_at, paste0("DRY_RUN_", result$status), out, next_run, rule$rule_id))
  }

  result
}

# ---------------------------------------------------------------------------
# Scheduling / evaluation
# ---------------------------------------------------------------------------

cops_custom_rules_due <- function(con = NULL, now = Sys.time()) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  now_str <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbGetQuery(con,
    "SELECT * FROM custom_rules
      WHERE deleted_at IS NULL AND enabled = 1
        AND (next_run IS NULL OR next_run <= ?)
      ORDER BY next_run",
    params = list(now_str))
}

cops_custom_rule_claim <- function(rule_id, con, now = Sys.time()) {
  now_str <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  timeout <- suppressWarnings(as.integer(Sys.getenv("COPS_CUSTOM_RULE_TIMEOUT", "60")))
  if (is.na(timeout) || timeout < 5L || timeout > 300L) timeout <- 60L
  stale_str <- format(now - (timeout + 120L), "%Y-%m-%dT%H:%M:%S%z")
  next_run <- format(now + timeout + 120L, "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con, "BEGIN IMMEDIATE")
  committed <- FALSE
  on.exit(if (!committed) try(DBI::dbRollback(con), silent = TRUE), add = TRUE)
  changed <- DBI::dbExecute(con,
    "UPDATE custom_rules SET last_run=?,last_status='RUNNING',next_run=?
       WHERE rule_id=? AND deleted_at IS NULL AND enabled=1
         AND (next_run IS NULL OR next_run<=?)
         AND (last_status IS NULL OR last_status!='RUNNING' OR last_run IS NULL OR last_run<=?)",
    params = list(now_str, next_run, rule_id, now_str, stale_str))
  DBI::dbCommit(con); committed <- TRUE
  identical(as.integer(changed), 1L)
}

cops_custom_rules_evaluate <- function(con = NULL, data = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- Sys.time()
  due <- cops_custom_rules_due(con, now)
  results <- list()
  if (nrow(due) == 0) return(results)

  for (i in seq_len(nrow(due))) {
    rule <- as.list(due[i, , drop = FALSE])
    owner <- cops_or_dash(rule$updated_by, cops_or_dash(rule$created_by, ""))
    execution_authorized <- nzchar(owner) && exists("cops_is_authorized", mode = "function") &&
      isTRUE(tryCatch(cops_is_authorized(owner, "custom-rules:execute"),
                      error = function(e) FALSE))
    if (!execution_authorized) {
      message <- "Rule disabled because its owner no longer has custom-rules:execute"
      DBI::dbExecute(con,
        "UPDATE custom_rules SET enabled=0,last_status='DISABLED_UNAUTHORIZED',last_output=? WHERE rule_id=?",
        params = list(message, rule$rule_id))
      results[[rule$rule_id]] <- list(rule_id = rule$rule_id,
                                      status = "DISABLED_UNAUTHORIZED",
                                      stderr = message,
                                      finished_at = format(Sys.time()))
      next
    }
    claimed <- tryCatch(cops_custom_rule_claim(rule$rule_id, con, now),
                        error = function(e) FALSE)
    if (!isTRUE(claimed)) next
    tryCatch({
      dry <- isTRUE(as.integer(rule$dry_run) == 1)
      results[[rule$rule_id]] <- cops_custom_rule_run(rule, dry_run = dry, con = con,
        data = data, claimed = !dry)
    }, error = function(e) {
      results[[rule$rule_id]] <<- list(rule_id = rule$rule_id, status = "ERROR",
                                       stderr = conditionMessage(e), finished_at = format(Sys.time()))
      DBI::dbExecute(con,
        "UPDATE custom_rules SET last_status = ?, last_output = ? WHERE rule_id = ?",
        params = list("ERROR", conditionMessage(e), rule$rule_id))
    })
  }
  results
}
