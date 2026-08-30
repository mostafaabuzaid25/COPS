# R/rule_custom.R — Custom script rules (Bash/Python) with interval scheduling
#
# Custom rules run user-supplied scripts on a repeating interval. Output is
# captured and stored as either a CSV-formatted table or a plain-text log. When
# a recipient group is configured, the output is also queued as a COPS branded
# email: CSV results are rendered as a table; text results are shown as a
# <pre> code block. Scope selects which nodes the script may target and exposes
# the scoped host list to the script as environment variables.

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
  if (iv < 1L) return("Interval must be at least 1 second.")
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

  subject <- paste0("[COPS][CUSTOM] ", esc(rule$name))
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

  # Summary cards: Scope and Window (no triggered/recovered counts).
  summary <- paste0(
    "<div style=\"padding:20px 24px\"><table class=\"cops-summary\" role=\"presentation\" style=\"width:100%;border-collapse:collapse;margin-bottom:18px\"><tr>",
    "<td style=\"padding:10px 12px;background:#f8fafc;border:1px solid #e2e8f0\"><div style=\"font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:.08em\">Scope</div><div style=\"margin-top:4px;font-weight:700\">", esc(scope_text), "</div></td>",
    "<td style=\"padding:10px 12px;background:#f8fafc;border:1px solid #e2e8f0\"><div style=\"font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:.08em\">Window</div><div style=\"margin-top:4px;font-weight:700\">", window_text, "</div></td>",
    "</tr></table>"
  )

  if (rule$output_type == "csv" && is.data.frame(result$data) && ncol(result$data) > 0) {
    cells <- function(x) esc(x)

    # Build a display data frame that always starts with a Hostname column.
    df <- result$data
    has_host_col <- tolower(cops_or_dash(names(df)[1], "")) == "hostname"
    if (!has_host_col && length(node_list) > 0 && nrow(df) > 0) {
      host_col <- rep_len(node_list, nrow(df))
      df <- data.frame(Hostname = host_col, df, stringsAsFactors = FALSE, check.names = FALSE)
    }
    names(df)[1] <- "Hostname"

    n_cols <- ncol(df)
    n_rest <- max(0, n_cols - 1)
    first_width <- if (n_rest > 0) "22%" else "100%"
    rest_width  <- if (n_rest > 0) paste0(round(78 / n_rest, 1), "%") else "100%"

    ths <- paste0(
      "<th width=\"", c(first_width, if (n_rest > 0) rep(rest_width, n_rest) else NULL),
      "\" style=\"padding:8px 6px;text-align:left;background:#e2e8f0;font-size:9px;text-transform:uppercase;color:#475569;overflow-wrap:anywhere\">",
      cells(names(df)),
      "</th>",
      collapse = ""
    )
    rows <- vapply(seq_len(nrow(df)), function(i) {
      bg <- if (i %% 2L == 0L) "#f8fafc" else "#ffffff"
      vals <- as.character(unname(unlist(df[i, , drop = TRUE])))
      first <- if (length(vals) >= 1) vals[1] else ""
      rest  <- if (length(vals) > 1) vals[-1] else character(0)
      first_html <- if (n_cols >= 1) paste0(
        "<td width=\"", first_width, "\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;color:#0f172a;font-weight:700;overflow-wrap:anywhere\"><span class=\"cops-cell-value\">",
        cells(first),
        "</span></td>") else ""
      rest_html <- if (length(rest) > 0) paste0(
        "<td width=\"", rest_width, "\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;color:#334155;overflow-wrap:anywhere\"><span class=\"cops-cell-value\">",
        cells(rest),
        "</span></td>",
        collapse = ""
      ) else ""
      paste0("<tr style=\"background:", bg, "\">", first_html, rest_html, "</tr>")
    }, "")
    table_html <- paste0(
      summary,
      "<div style=\"overflow-x:auto\"><table class=\"cops-table\" role=\"table\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" style=\"width:100%;table-layout:fixed;border-collapse:separate;border-spacing:0;border:1px solid #cbd5e1;border-radius:8px;overflow:hidden;font-size:12px\"><thead><tr style=\"background:#e2e8f0\">",
      ths,
      "</tr></thead><tbody>",
      paste(rows, collapse = ""),
      "</tbody></table></div>",
      "<div style=\"margin-top:16px;font-size:11px;color:#64748b\">CSV output from custom rule.</div></div>"
    )
  } else {
    text <- cops_or_dash(result$output_text, result$stdout)
    if (!nzchar(text)) text <- "(no output)"
    text <- esc(text)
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

  body_text <- if (rule$output_type == "csv" && is.data.frame(result$data) && ncol(result$data) > 0) {
    utils::capture.output(write.csv(result$data, row.names = FALSE, quote = FALSE))
  } else {
    cops_or_dash(result$output_text, result$stdout)
  }
  if (!length(body_text) || all(!nzchar(body_text))) body_text <- "(no output)"

  list(subject = subject, body_text = paste(body_text, collapse = "\n"), body_html = body_html)
}

cops_custom_rule_run <- function(rule, dry_run = NULL, test_mode = FALSE, con = NULL, data = NULL) {
  rule <- as.list(rule)
  if (is.null(dry_run)) dry_run <- isTRUE(as.integer(rule$dry_run) == 1)
  now <- Sys.time()
  started <- format(now, "%Y-%m-%dT%H:%M:%S%z")

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  if (!dry_run && !test_mode) {
    # Record a "RUNNING" status and advance next_run immediately so a
    # concurrent worker cannot start the same rule again.
    next_run <- format(now + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules SET last_run = ?, last_status = 'RUNNING', next_run = ? WHERE rule_id = ?",
      params = list(started, next_run, rule$rule_id))
  }

  script_type <- cops_or_dash(rule$script_type, "bash")
  script_text <- cops_or_dash(rule$script_text, "")
  output_type <- cops_or_dash(rule$output_type, "txt")

  # Resolve scope and pass the scoped host list to the script.
  node_list <- cops_custom_rule_scope_nodes(rule, data)
  scope_value <- cops_or_dash(rule$scope_value, "")

  dir <- file.path(tempdir(), "cops-custom-rules")
  if (!dir.exists(dir)) dir.create(dir, recursive = TRUE, mode = "0700")
  ext <- if (script_type == "python") ".py" else ".sh"
  tmp <- tempfile(pattern = "cops-custom-", tmpdir = dir, fileext = ext)
  on.exit(unlink(tmp), add = TRUE)

  full_text <- if (grepl("^#!", trimws(script_text))) {
    script_text
  } else {
    paste0(cops_custom_rule_shebang(script_type), script_text)
  }
  writeLines(full_text, tmp, useBytes = TRUE)
  Sys.chmod(tmp, mode = "0700")

  env <- c(
    "PATH" = Sys.getenv("PATH", "/usr/local/bin:/usr/bin:/bin"),
    "HOME" = tempdir(),
    "TMPDIR" = tempdir(),
    "PYTHONUNBUFFERED" = "1",
    "COPS_SCOPE_TYPE" = cops_or_dash(rule$scope_type, "all"),
    "COPS_SCOPE_VALUE" = scope_value,
    "COPS_SCOPE_NODES" = paste(node_list, collapse = ",")
  )
  res <- tryCatch(
    as.list(processx::run(tmp, character(0), timeout = 120, env = env,
                          echo = FALSE, error_on_status = FALSE)),
    error = function(e) list(status = 1, stdout = "", stderr = conditionMessage(e))
  )

  elapsed <- as.numeric(difftime(Sys.time(), now, units = "secs"))
  result <- list(
    rule_id = rule$rule_id,
    started_at = started,
    finished_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
    elapsed_s = elapsed,
    exit_code = res$status,
    stdout = res$stdout,
    stderr = res$stderr,
    output_type = output_type,
    dry_run = dry_run,
    status = if (res$status == 0) "OK" else "ERROR",
    parse_error = "",
    scope_count = length(node_list)
  )

  if (res$status == 0 && output_type == "csv") {
    parsed <- tryCatch(
      suppressWarnings(read.csv(text = res$stdout, stringsAsFactors = FALSE, check.names = FALSE)),
      error = function(e) NULL)
    if (is.null(parsed) || !is.data.frame(parsed) || ncol(parsed) == 0) {
      result$parse_error <- "Output could not be parsed as CSV."
      result$status <- "PARSE_ERROR"
    } else {
      result$data <- parsed
    }
  }

  # Build a concise stored text representation.
  max_output <- 1048576L
  out <- result$stdout
  if (nchar(out) > max_output) out <- paste0(substr(out, 1L, max_output), "\n... [output truncated]")
  if (nzchar(result$stderr)) out <- paste0(out, "\n--- STDERR ---\n", result$stderr)
  if (nzchar(result$parse_error)) out <- paste0(out, "\n--- PARSE ERROR ---\n", result$parse_error)
  if (nchar(out) > max_output) out <- paste0(substr(out, 1L, max_output), "\n... [output truncated]")
  result$output_text <- out

  if (!test_mode && !dry_run) {
    next_run <- format(now + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules
       SET last_run = ?, last_status = ?, last_output = ?, next_run = ?
       WHERE rule_id = ?",
      params = list(result$finished_at, result$status, out, next_run, rule$rule_id))

    # Queue email if a recipient group is configured.
    rg <- cops_or_dash(rule$recipient_group, "")
    if (nzchar(rg) && result$status %in% c("OK", "PARSE_ERROR")) {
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
    tryCatch({
      dry <- isTRUE(as.integer(rule$dry_run) == 1)
      results[[rule$rule_id]] <- cops_custom_rule_run(rule, dry_run = dry, con = con, data = data)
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
